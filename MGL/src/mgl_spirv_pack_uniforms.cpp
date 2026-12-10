#include "mgl_spirv_pack_uniforms.h"

#include <spirv-tools/libspirv.hpp>
#include <spirv/unified1/spirv.h>

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <initializer_list>
#include <new>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace {

struct Instruction {
    const uint32_t *words;

    SpvOp opcode() const { return static_cast<SpvOp>(words[0] & 0xffffu); }
    uint32_t size() const { return words[0] >> 16; }
    uint32_t operator[](size_t i) const { return words[i]; }
};

struct Uniform {
    uint32_t pointer_type;
    uint32_t value_type;
    std::string name;
    bool used = false;
    bool excluded = false;
    uint32_t index_id = 0;
};

using Uniforms = std::unordered_map<uint32_t, Uniform>;

static bool isPackableValue(Instruction type)
{
    if (type.opcode() == SpvOpTypeInt || type.opcode() == SpvOpTypeFloat)
        return type[2] == 32;
    return type.opcode() == SpvOpTypeBool;
}

/* Default-block arrays use a contiguous upload at the base location.
 * The plain-struct binder expects a separate upload at each member array
 * location, so keep default-block arrays on their original binding path. */
static bool isPackableType(uint32_t id,
                           const std::unordered_map<uint32_t, Instruction> &types)
{
    auto findType = [&types](uint32_t typeId) {
        auto found = types.find(typeId);
        return found == types.end() ? Instruction{nullptr} : found->second;
    };
    Instruction type = findType(id);
    if (type.words && type.opcode() == SpvOpTypeMatrix)
        type = findType(type[2]);
    if (type.words && type.opcode() == SpvOpTypeVector)
        type = findType(type[2]);
    return type.words && isPackableValue(type);
}

static bool isAccessChain(SpvOp opcode)
{
    return opcode == SpvOpAccessChain || opcode == SpvOpInBoundsAccessChain;
}

static spv_result_t inspectUses(void *userdata, const spv_parsed_instruction_t *inst)
{
    auto &uniforms = *static_cast<Uniforms *>(userdata);
    const auto opcode = static_cast<SpvOp>(inst->opcode);
    for (uint16_t i = 0; i < inst->num_operands; ++i) {
        const auto &operand = inst->operands[i];
        if (operand.type != SPV_OPERAND_TYPE_ID)
            continue;
        auto found = uniforms.find(inst->words[operand.offset]);
        if (found == uniforms.end())
            continue;
        Uniform &uniform = found->second;
        if (opcode == SpvOpName)
            continue;
        if (opcode == SpvOpDecorate) {
            const uint32_t decoration = inst->words[2];
            uniform.excluded |= decoration != SpvDecorationLocation &&
                decoration != SpvDecorationDescriptorSet &&
                decoration != SpvDecorationBinding &&
                decoration != SpvDecorationRelaxedPrecision;
            continue;
        }
        if ((isAccessChain(opcode) || opcode == SpvOpLoad) && operand.offset == 3) {
            uniform.used = true;
            continue;
        }
        if ((opcode == SpvOpCopyMemory || opcode == SpvOpCopyMemorySized) && operand.offset == 2) {
            uniform.used = true;
            continue;
        }
        /* Preserve a separate variable if its address has a use outside
         * this lowering's load, access-chain and memory-copy cases. */
        uniform.excluded = true;
    }
    return SPV_SUCCESS;
}

static void emit(std::vector<uint32_t> &out, SpvOp opcode,
                 std::initializer_list<uint32_t> operands)
{
    out.push_back(((operands.size() + 1u) << 16u) | opcode);
    out.insert(out.end(), operands);
}

static void emitName(std::vector<uint32_t> &out, SpvOp opcode,
                     std::initializer_list<uint32_t> operands, const std::string &name)
{
    const size_t name_words = name.size() / sizeof(uint32_t) + 1u;
    out.push_back(((operands.size() + 1u + name_words) << 16u) | opcode);
    out.insert(out.end(), operands);
    const size_t name_offset = out.size();
    out.resize(name_offset + name_words, 0);
    std::memcpy(out.data() + name_offset, name.c_str(), name.size() + 1u);
}

static uint32_t packUniforms(uint32_t **words, size_t *word_count,
                             bool (*keep_separate)(const char *, void *), void *userdata)
{
    constexpr size_t module_header_size = 5;
    constexpr size_t loose_uniform_slot_threshold = 20;
    const uint32_t *input = *words;
    if (*word_count <= module_header_size || input[0] != SpvMagicNumber)
        return 0;

    std::unordered_map<uint32_t, std::string> names;
    std::unordered_map<uint32_t, Instruction> types;
    std::vector<Instruction> variables;
    const uint32_t *annotations = nullptr;
    const uint32_t *functions = nullptr;
    uint32_t index_type = 0;

    for (size_t offset = module_header_size; offset < *word_count;) {
        Instruction inst{input + offset};
        if (!inst.size() || inst.size() > *word_count - offset)
            return 0;
        offset += inst.size();
        const SpvOp opcode = inst.opcode();
        if (opcode == SpvOpFunction) {
            functions = inst.words;
            break;
        }
        if (!annotations && (opcode == SpvOpDecorate || opcode == SpvOpMemberDecorate ||
                             opcode == SpvOpDecorationGroup || opcode == SpvOpTypeVoid))
            annotations = inst.words;
        if (opcode == SpvOpName && inst.size() >= 3) {
            const char *begin = reinterpret_cast<const char *>(inst.words + 2);
            const auto *end = static_cast<const char *>(
                std::memchr(begin, 0, (inst.size() - 2u) * sizeof(uint32_t)));
            if (end) names.emplace(inst[1], std::string(begin, end));
        }
        if (opcode == SpvOpTypeBool || opcode == SpvOpTypeInt || opcode == SpvOpTypeFloat ||
            opcode == SpvOpTypeVector || opcode == SpvOpTypeMatrix ||
            opcode == SpvOpTypeArray || opcode == SpvOpTypePointer) {
            types.emplace(inst[1], inst);
            if (!index_type && opcode == SpvOpTypeInt && inst[2] == 32)
                index_type = inst[1];
        }
        if (opcode == SpvOpVariable && inst[3] == SpvStorageClassUniformConstant)
            variables.push_back(inst);
    }
    if (!annotations || !functions || variables.size() <= loose_uniform_slot_threshold)
        return 0;

    Uniforms candidates;
    for (Instruction inst : variables) {
        auto pointer = types.find(inst[1]);
        auto name = names.find(inst[2]);
        if (pointer == types.end() || pointer->second.opcode() != SpvOpTypePointer ||
            name == names.end() || name->second.empty())
            continue;
        const uint32_t value_type = pointer->second[3];
        if (!isPackableType(value_type, types))
            continue;
        const bool separate = inst.size() != 4 ||
            (keep_separate && keep_separate(name->second.c_str(), userdata));
        candidates.emplace(inst[2], Uniform{inst[1], value_type, name->second, false, separate});
    }
    if (candidates.size() <= loose_uniform_slot_threshold)
        return 0;

    spvtools::Context context(SPV_ENV_OPENGL_4_5);
    if (spvBinaryParse(context.CContext(), &candidates, input, *word_count,
                       nullptr, inspectUses, nullptr) != SPV_SUCCESS)
        return 0;

    std::vector<Uniform *> members;
    size_t active_uniforms = 0;
    for (Instruction inst : variables) {
        auto found = candidates.find(inst[2]);
        if (found == candidates.end() || !found->second.used)
            continue;
        ++active_uniforms;
        if (!found->second.excluded) members.push_back(&found->second);
    }
    if (active_uniforms <= loose_uniform_slot_threshold ||
        members.size() < 2 || members.size() > UINT16_MAX - 2u)
        return 0;

    uint32_t next_id = input[3];
    const uint32_t struct_id = next_id++;
    const uint32_t pointer_id = next_id++;
    const uint32_t packed_id = next_id++;
    std::string packed_name = "mgl_uniforms_" + std::to_string(packed_id);
    while (std::any_of(names.begin(), names.end(), [&packed_name](const auto &entry) {
               return entry.second == packed_name;
           })) {
        packed_name += "_";
    }
    const bool needs_index_type = index_type == 0;
    if (needs_index_type) index_type = next_id++;
    for (Uniform *member : members) member->index_id = next_id++;
    auto packedUniform = [&candidates](uint32_t id) -> const Uniform * {
        auto found = candidates.find(id);
        return found != candidates.end() && found->second.index_id ? &found->second : nullptr;
    };

    std::vector<uint32_t> out(input, input + module_header_size);
    out.reserve(*word_count + members.size() * 12u);
    for (const uint32_t *pos = input + module_header_size; pos < input + *word_count;) {
        Instruction inst{pos};
        pos += inst.size();
        if (inst.words == annotations) {
            emitName(out, SpvOpName, {packed_id}, packed_name);
            for (uint32_t i = 0; i < members.size(); ++i)
                emitName(out, SpvOpMemberName, {struct_id, i}, members[i]->name);
        }
        if (inst.words == functions) {
            if (needs_index_type) emit(out, SpvOpTypeInt, {index_type, 32, 0});
            for (uint32_t i = 0; i < members.size(); ++i)
                emit(out, SpvOpConstant, {index_type, members[i]->index_id, i});
            out.push_back(((members.size() + 2u) << 16u) | SpvOpTypeStruct);
            out.push_back(struct_id);
            for (const Uniform *member : members) out.push_back(member->value_type);
            emit(out, SpvOpTypePointer, {pointer_id, SpvStorageClassUniformConstant, struct_id});
            emit(out, SpvOpVariable, {pointer_id, packed_id, SpvStorageClassUniformConstant});
        }
        const SpvOp opcode = inst.opcode();
        if ((opcode == SpvOpName || opcode == SpvOpDecorate) && packedUniform(inst[1]))
            continue;
        if (opcode == SpvOpVariable && packedUniform(inst[2]))
            continue;
        if (isAccessChain(opcode)) {
            if (const Uniform *uniform = packedUniform(inst[3])) {
                out.push_back(((inst.size() + 1u) << 16u) | opcode);
                out.insert(out.end(), {inst[1], inst[2], packed_id, uniform->index_id});
                out.insert(out.end(), inst.words + 4, pos);
                continue;
            }
        }
        uint32_t source_operand = 0;
        if (opcode == SpvOpLoad) source_operand = 3;
        if (opcode == SpvOpCopyMemory || opcode == SpvOpCopyMemorySized) source_operand = 2;
        if (source_operand) {
            if (const Uniform *uniform = packedUniform(inst[source_operand])) {
                const uint32_t access_id = next_id++;
                emit(out, SpvOpAccessChain,
                     {uniform->pointer_type, access_id, packed_id, uniform->index_id});
                const size_t instruction_offset = out.size();
                out.insert(out.end(), inst.words, pos);
                out[instruction_offset + source_operand] = access_id;
                continue;
            }
        }
        out.insert(out.end(), inst.words, pos);
    }

    out[3] = next_id;
    auto *result = static_cast<uint32_t *>(std::malloc(out.size() * sizeof(uint32_t)));
    if (!result) return 0;
    std::memcpy(result, out.data(), out.size() * sizeof(uint32_t));
    std::free(*words);
    *words = result;
    *word_count = out.size();
    return packed_id;
}

} // namespace

uint32_t mglPackDefaultUniformsSPIRV(uint32_t **words, size_t *word_count,
                                    bool (*keep_separate)(const char *, void *), void *userdata)
{
    if (!words || !*words || !word_count) return 0;
    try {
        return packUniforms(words, word_count, keep_separate, userdata);
    } catch (const std::bad_alloc &) {
        return 0;
    }
}
