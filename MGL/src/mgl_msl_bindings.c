/*
 * Copyright (C) Michael Larson on 1/6/2022
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 * http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#include "mgl_spirv_compile.h"
#include "mgl_buffer_slots.h"
#include "mgl_ir_postprocess.h"
#include "mgl_spirv_resource.h"
#include "mgl_trace_log.h"
#include <ctype.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    MGLMSLBindingKind kind;
    GLuint index;
    GLint count;
    const char *type, *name, *digits;
    size_t typeLength, nameLength;
} Binding;

typedef struct {
    const char *open, *close;
    Binding entries[512];
    size_t count;
    bool used[kMGLMaxMetalVertexBufferCount];
} BindingMap;

static const char *skipLiteral(const char *p, const char *end)
{
    char quote = *p++;
    while (p < end && *p != quote) {
        if (*p == '\\' && p + 1 < end) ++p;
        ++p;
    }
    return p < end ? p + 1 : end;
}

// SPIRV-Cross emits a single top-level entry function per stage. A field,
// helper parameter or macro body can also contain a stage keyword.
static const char *entryOpen(const char *msl, const char *end)
{
    const char *p = msl;
    unsigned depth = 0;
    while ((p = mglSkipGLSLSpaceAndComments(p, end)) < end) {
        if (*p == '#') {
            while (p < end && (*p != '\n' || p[-1] == '\\')) ++p;
            continue;
        }
        if (*p == '"' || *p == '\'') {
            p = skipLiteral(p, end);
            continue;
        }
        if (*p == '{' || *p == '(') ++depth;
        if ((*p == '}' || *p == ')') && depth) --depth;
        const char *word;
        size_t n;
        if (!mglReadGLSLIdentifier(&p, end, &word, &n)) {
            ++p;
            continue;
        }
        if (depth) continue;
        if ((n == 6 && (!memcmp(word, "kernel", 6) || !memcmp(word, "vertex", 6))) ||
            (n == 8 && !memcmp(word, "fragment", 8))) {
            if (!mglReadGLSLIdentifier(&p, end, &word, &n)) continue;
            while ((p = mglSkipGLSLSpaceAndComments(p, end)) < end) {
                if (*p == '(') return p;
                if (*p == ';' || *p == '{') break;
                ++p;
            }
        }
    }
    return NULL;
}

static const char *parameterClose(const char *open, const char *end)
{
    if (!open) return NULL;
    unsigned depth = 1;
    const char *p = open + 1;
    while ((p = mglSkipGLSLSpaceAndComments(p, end)) < end) {
        if (*p == '"' || *p == '\'') {
            p = skipLiteral(p, end);
            continue;
        }
        if (*p == '(') ++depth;
        if (*p == ')' && !--depth) return p;
        ++p;
    }
    return NULL;
}

const char *mglFindMSLEntryParameterClose(const char *msl)
{
    if (!msl) return NULL;
    const char *end = msl + strlen(msl);
    return parameterClose(entryOpen(msl, end), end);
}

static const char *const attributes[] = {
    [MGL_MSL_BINDING_TEXTURE] = "[[texture(",
    [MGL_MSL_BINDING_BUFFER] = "[[buffer(",
    [MGL_MSL_BINDING_SAMPLER] = "[[sampler("
};

// Nested commas in array<texture2d<float, access::sample>, N> belong to the type.
static bool nextBinding(const char **cursor, const char *end, Binding *out)
{
    const char *p = *cursor;
    const char *type = NULL, *name = NULL;
    size_t typeLength = 0, nameLength = 0;
    unsigned angles = 0, parens = 0;
    GLint count = 1;
    while ((p = mglSkipGLSLSpaceAndComments(p, end)) < end) {
        if (*p == '"' || *p == '\'') {
            p = skipLiteral(p, end);
            continue;
        }
        if (*p == '(') ++parens;
        if (*p == ')' && parens) --parens;
        if (*p == '<') ++angles;
        if (*p == '>' && angles) --angles;
        if (*p == ',' && !parens) {
            if (!angles) {
                type = name = NULL;
                typeLength = nameLength = 0;
                count = 1;
            } else if (angles == 1 && nameLength == 5 && name && !memcmp(name, "array", 5)) {
                char *tail;
                long n = strtol(p + 1, &tail, 10);
                if (tail < end && n > 0 && n <= INT_MAX) count = (GLint)n;
            }
        }
        if (!angles && !parens && *p == '[' && p[1] == '[' && name) {
            for (unsigned k = 0; k < sizeof(attributes) / sizeof(*attributes); ++k) {
                size_t len = strlen(attributes[k]);
                if ((size_t)(end - p) < len || memcmp(p, attributes[k], len)) continue;
                const char *digits = p + len;
                if (!isdigit((unsigned char)*digits)) break;
                char *tail;
                unsigned long slot = strtoul(digits, &tail, 10);
                if (slot >= TEXTURE_UNITS || tail >= end || *tail != ')') break;
                // SPIRV-Cross can append ", raster_order_group(0)" in this attribute.
                const char *finish = tail + 1;
                if (finish < end && *finish == ',') {
                    while (end - finish >= 2 && !(finish[0] == ']' && finish[1] == ']')) ++finish;
                }
                if (end - finish < 2 || memcmp(finish, "]]", 2)) break;
                *out = (Binding){k, (GLuint)slot, count, type, name, digits, typeLength, nameLength};
                *cursor = finish + 2;
                return true;
            }
        }
        const char *word;
        size_t n;
        if (!angles && !parens && mglReadGLSLIdentifier(&p, end, &word, &n)) {
            type = name;
            typeLength = nameLength;
            name = word;
            nameLength = n;
            continue;
        }
        ++p;
    }
    return false;
}

static bool matches(const char *token, size_t length, const char *name)
{
    return token && strlen(name) == length && !memcmp(token, name, length);
}

static bool blockName(const Binding *entry, const char *name)
{
    // Reflected UBOs can be named for the block type instead of the instance.
    return entry->kind == MGL_MSL_BINDING_BUFFER && matches(entry->type, entry->typeLength, name);
}

bool mglMSLHasBinding(const char *msl, MGLMSLBindingKind kind, GLuint slot, const char *name)
{
    if (!msl) return false;
    const char *end = msl + strlen(msl);
    const char *open = entryOpen(msl, end);
    const char *close = parameterClose(open, end);
    if (!close) return false;
    const char *cursor = open + 1;
    Binding entry;
    while (nextBinding(&cursor, close, &entry)) {
        if (entry.kind == kind && entry.index == slot &&
            (!name || matches(entry.name, entry.nameLength, name) || blockName(&entry, name))) return true;
    }
    return false;
}

void mglMSLTextureTypeSpans(const char *msl, MGLMSLTypeSpan slots[TEXTURE_UNITS])
{
    memset(slots, 0, TEXTURE_UNITS * sizeof(*slots));
    if (!msl) return;
    const char *end = msl + strlen(msl);
    const char *open = entryOpen(msl, end);
    const char *close = parameterClose(open, end);
    if (!close) return;
    const char *cursor = open + 1;
    Binding entry;
    while (nextBinding(&cursor, close, &entry)) {
        if (entry.kind == MGL_MSL_BINDING_TEXTURE && entry.type)
            slots[entry.index] = (MGLMSLTypeSpan){entry.type, entry.name};
    }
}

static bool buildMap(const char *msl, BindingMap *map)
{
    map->count = 0;
    memset(map->used, 0, sizeof(map->used));
    const char *end = msl + strlen(msl);
    const char *open = entryOpen(msl, end);
    const char *close = parameterClose(open, end);
    if (!close) return false;
    map->open = open;
    map->close = close;
    const char *cursor = open + 1;
    Binding entry;
    while (nextBinding(&cursor, close, &entry)) {
        if (map->count == sizeof(map->entries) / sizeof(*map->entries)) return false;
        map->entries[map->count++] = entry;
        if (entry.kind == MGL_MSL_BINDING_BUFFER && entry.index < kMGLMaxMetalVertexBufferCount)
            map->used[entry.index] = true;
    }
    return true;
}

static const Binding *findBinding(const BindingMap *map, MGLMSLBindingKind kind, const char *name)
{
    if (!name || !*name) return NULL;
    const Binding *block = NULL;
    for (size_t i = 0; i < map->count; ++i) {
        const Binding *entry = &map->entries[i];
        if (entry->kind != kind) continue;
        if (matches(entry->name, entry->nameLength, name)) return entry;
        if (!block && blockName(entry, name)) block = entry;
    }
    return block;
}

// The emitted block type can be renamed by either compiler. Use SPIRV-Cross's
// per-variable index, excluding internal arguments that can share it before repair.
static const Binding *directBlock(const BindingMap *map, GLuint slot)
{
    for (size_t i = 0; i < map->count; ++i) {
        const Binding *b = &map->entries[i];
        if (b->kind != MGL_MSL_BINDING_BUFFER || b->index != slot) continue;
        if (matches(b->name, b->nameLength, "spvBufferSizeConstants") ||
            matches(b->name, b->nameLength, MGL_FRAG_COORD_PARAMS_MSL_NAME)) continue;
        return b;
    }
    return NULL;
}

// SPIRV-Cross expands a block array into adjacent parameters named
// instance_0 ... instance_N. Validate the complete group before editing it.
static bool blockArray(const BindingMap *map, const Binding *first, GLuint count)
{
    if (count == 1) return true;
    if (count > kMGLMaxMetalVertexBufferCount || count > (size_t)(map->entries + map->count - first) ||
        first->nameLength < 3 || !first->type) return false;
    size_t prefix = first->nameLength - 2;
    for (GLuint i = 0; i < count; ++i) {
        const Binding *item = first + i;
        char suffix[16];
        int n = snprintf(suffix, sizeof(suffix), "_%u", i);
        if (item->kind != MGL_MSL_BINDING_BUFFER || item->index != first->index + i ||
            item->typeLength != first->typeLength || memcmp(item->type, first->type, first->typeLength) ||
            item->nameLength != prefix + n || memcmp(item->name, first->name, prefix) ||
            memcmp(item->name + prefix, suffix, n)) return false;
    }
    return true;
}

static bool rewriteRange(char **msl, BindingMap *map, const Binding *first, GLuint count, GLuint next)
{
    // Index widths may change. Build one replacement and refresh all spans.
    char *updated = NULL;
    size_t size = 0;
    FILE *out = open_memstream(&updated, &size);
    if (!out) return false;
    const char *cursor = *msl;
    bool ok = true;
    for (GLuint i = 0; ok && i < count; ++i) {
        const char *digits = first[i].digits;
        size_t len = (size_t)(digits - cursor);
        ok = fwrite(cursor, 1, len, out) == len && fprintf(out, "%u", next + i) > 0;
        cursor = digits + strspn(digits, "0123456789");
    }
    if (ok) ok = fputs(cursor, out) >= 0;
    if (fclose(out) != 0 || !ok || !buildMap(updated, map)) {
        free(updated);
        return false;
    }
    free(*msl);
    *msl = updated;
    return true;
}

static bool remapBuffer(MSLPatchContext *ctx, char **msl, BindingMap *map, const Binding *entry,
                        const SpirvResource *res, int type, GLuint *slot)
{
    GLuint count = mglStageBufferResourceElementCount(type, res);
    if (!blockArray(map, entry, count)) return false;
    bool sizes = ctx->program->spirv[ctx->stage].needs_buffer_size_buffer &&
                 !ctx->program->spirv[ctx->stage].uses_argument_buffers;
    bool conflict = false, pointOnly = true;
    for (GLuint i = 0; i < count; ++i) {
        GLuint s = *slot + i;
        if ((sizes && s == MGL_BUFFER_SIZE_BUFFER_INDEX) ||
            mglBufferSlotConflictsForProgram(ctx->program, ctx->stage, s)) {
            conflict = true;
            if (ctx->stage != _VERTEX_SHADER || s != kMGLPointSizeBufferIndex) pointOnly = false;
        }
    }
    if (!conflict) return true;

    GLuint used = 0;
    for (GLuint s = 0; s < kMGLMaxMetalVertexBufferCount; ++s)
        if (mglBufferSlotConflictsForProgram(ctx->program, ctx->stage, s)) used |= 1u << s;
    for (const Binding *b = map->entries; b < map->entries + map->count; ++b)
        if ((b < entry || b >= entry + count) && b->kind == MGL_MSL_BINDING_BUFFER &&
            b->index < kMGLMaxMetalVertexBufferCount) used |= 1u << b->index;
    GLuint next = mglFindBufferRange(ctx->stage, used, count);
    if (next == kMGLMaxMetalVertexBufferCount) {
        // Point-size injection can choose a different slot or a function constant.
        if (pointOnly) return true;
        fprintf(stderr, "MGL RESOURCE CONFLICT: program=%u stage=%d no range for '%s' slot=%u count=%u\n",
                ctx->program->name, ctx->stage, res->name, *slot, count);
        return false;
    }
    if (mglAssertNoMSLBindingRewriteEnabled())
        fprintf(stderr, "MGL ASSERT: string-level buffer binding rewrite required after IR pre-map: "
                "program=%u stage=%d buffer '%s' at slot %u\n", ctx->program->name, ctx->stage, res->name, *slot);
    if (!rewriteRange(msl, map, entry, count, next)) return false;
    *slot = next;
    return true;
}

GLboolean mglPatchApplyResourceBindings(MSLPatchContext *ctx, char **msl)
{
    if (!ctx || !ctx->program || !msl || !*msl ||
        ctx->stage < 0 || ctx->stage >= _MAX_SHADER_TYPES) return GL_FALSE;
    BindingMap map;
    if (!buildMap(*msl, &map)) return GL_FALSE;
    Program *program = ctx->program;
    int stage = ctx->stage;
    static const struct { MGLMSLBindingKind kind; int type; } groups[] = {
        { MGL_MSL_BINDING_TEXTURE, SPVC_RESOURCE_TYPE_UNIFORM_CONSTANT },
        { MGL_MSL_BINDING_TEXTURE, SPVC_RESOURCE_TYPE_SAMPLED_IMAGE },
        { MGL_MSL_BINDING_TEXTURE, SPVC_RESOURCE_TYPE_SEPARATE_IMAGE },
        { MGL_MSL_BINDING_TEXTURE, SPVC_RESOURCE_TYPE_STORAGE_IMAGE },
        { MGL_MSL_BINDING_BUFFER, SPVC_RESOURCE_TYPE_UNIFORM_BUFFER },
        { MGL_MSL_BINDING_BUFFER, SPVC_RESOURCE_TYPE_UNIFORM_CONSTANT },
        { MGL_MSL_BINDING_BUFFER, SPVC_RESOURCE_TYPE_STORAGE_BUFFER },
        { MGL_MSL_BINDING_BUFFER, SPVC_RESOURCE_TYPE_ATOMIC_COUNTER },
        { MGL_MSL_BINDING_BUFFER, SPVC_RESOURCE_TYPE_PUSH_CONSTANT },
        { MGL_MSL_BINDING_SAMPLER, SPVC_RESOURCE_TYPE_SEPARATE_SAMPLERS },
    };
    for (size_t g = 0; g < sizeof(groups) / sizeof(*groups); ++g) {
        MGLMSLBindingKind kind = groups[g].kind;
        int type = groups[g].type;
        SpirvResourceList *list = &program->spirv_resources_list[stage][type];
        for (GLuint i = 0; i < list->count; ++i) {
            SpirvResource *res = &list->list[i];
            if (kind == MGL_MSL_BINDING_BUFFER && res->uses_argument_buffer) continue;
            const Binding *entry = res->has_direct_block_slot
                ? directBlock(&map, res->binding) : findBinding(&map, kind, res->name);
            if (!entry) continue;
            if (kind == MGL_MSL_BINDING_TEXTURE && entry->count > res->gl_array_size)
                res->gl_array_size = entry->count;
            GLuint slot = entry->index;
            if (kind == MGL_MSL_BINDING_BUFFER &&
                !remapBuffer(ctx, msl, &map, entry, res, type, &slot)) return GL_FALSE;
            if (res->binding != slot && mglTraceEnvFlagEnabled("MGL_DEBUG_RESOURCE_ABI"))
                fprintf(stderr, "MGL RESOURCE FIX: program=%u stage=%d type=%d %s binding %u -> %u (gl=%u)\n",
                        program->name, stage, type, res->name, res->binding, slot, res->gl_binding);
            res->binding = slot;
        }
    }

    // Uniform constants may have been resolved as either textures or buffers.
    // Set sampler units only after both groups have their final bindings.
    for (size_t g = 0; g < sizeof(groups) / sizeof(*groups); ++g) {
        if (groups[g].kind == MGL_MSL_BINDING_BUFFER) continue;
        int type = groups[g].type;
        SpirvResourceList *list = &program->spirv_resources_list[stage][type];
        for (GLuint i = 0; i < list->count; ++i)
            mglApplyDefaultSamplerUnit(program, stage, type, &list->list[i]);
    }
    return GL_TRUE;
}

GLboolean mglPatchInjectAtomicCounterArgs(MSLPatchContext *ctx, char **msl)
{
    if (!ctx || !ctx->program || !msl || !*msl ||
        ctx->stage < 0 || ctx->stage >= _MAX_SHADER_TYPES) return GL_FALSE;
    const SpirvResourceList *atomics =
        &ctx->program->spirv_resources_list[ctx->stage][SPVC_RESOURCE_TYPE_ATOMIC_COUNTER];
    if (!atomics->count) return GL_TRUE;

    BindingMap map;
    if (!atomics->list || !buildMap(*msl, &map)) return GL_FALSE;
    bool comma = mglSkipGLSLSpaceAndComments(map.open + 1, map.close) != map.close;

    // The map borrows spans of *msl. Finish every lookup before replacing it.
    char *args = NULL;
    size_t size = 0;
    FILE *stream = open_memstream(&args, &size);
    if (!stream) return GL_FALSE;
    GLuint slot = 0;
    bool ok = true;
    for (GLuint i = 0; i < atomics->count; ++i) {
        const SpirvResource *res = &atomics->list[i];
        if (!res->name || !*res->name || findBinding(&map, MGL_MSL_BINDING_BUFFER, res->name))
            continue;

        while (slot < kMGLMaxMetalVertexBufferCount &&
               (map.used[slot] || mglBufferSlotConflictsForProgram(ctx->program, ctx->stage, slot)))
            ++slot;
        if (slot == kMGLMaxMetalVertexBufferCount) {
            fprintf(stderr, "MGL: no Metal buffer slot for atomic counter %s\n", res->name);
            ok = false;
            break;
        }
        // Indexed counters require pointers. Scalars are passed by reference.
        if (fprintf(stream, "%sdevice atomic_uint%c %s [[buffer(%u)]]",
                    comma ? ", " : "", res->gl_array_size > 1 ? '*' : '&', res->name, slot) < 0) {
            ok = false;
            break;
        }
        ++slot;
        comma = true;
    }
    if (fclose(stream) != 0) ok = false;
    if (ok && size) ok = mglInsertStringAt(msl, map.close, args);
    free(args);
    if (!ok) return GL_FALSE;
    replace_all_substr(msl, "(thread atomic_uint*)&", "(device atomic_uint*)&");
    return GL_TRUE;
}

GLboolean mglInjectMSLPointSizeParams(char **msl_ptr, GLuint *out_slot)
{
    if (!msl_ptr || !*msl_ptr) return GL_FALSE;

    BindingMap map;
    if (!buildMap(*msl_ptr, &map)) {
        if (out_slot) *out_slot = kMGLPointSizeBufferIndex;
        return GL_FALSE;
    }
    const Binding *injected = findBinding(&map, MGL_MSL_BINDING_BUFFER, "_mgl_point_size_params");
    if (injected) {
        if (injected->index >= kMGLMaxMetalVertexBufferCount) return GL_FALSE;
        if (out_slot) *out_slot = injected->index;
        return GL_TRUE;
    }

    bool has_existing_params = mglSkipGLSLSpaceAndComments(map.open + 1, map.close) != map.close;
    GLuint point_size_slot = kMGLPointSizeBufferIndex;
    if (map.used[point_size_slot]) {
        GLuint limit = strstr(*msl_ptr, "[[attribute(") ? kMGLVertexAttribBufferBase : kMGLBufferSlot_TCSStageInRepl;
        point_size_slot = 0;
        while (point_size_slot < limit && map.used[point_size_slot]) ++point_size_slot;
        if (point_size_slot == limit) {
            // All eligible slots are taken. Use the function constant instead.
            if (out_slot) *out_slot = UINT32_MAX;
            return GL_TRUE;
        }
    }
    char param[128];
    snprintf(param, sizeof(param),
             "%sconstant float2& _mgl_point_size_params [[buffer(%u)]]",
             has_existing_params ? ", " : "",
             (unsigned)point_size_slot);
    GLboolean ok = mglInsertStringAt(msl_ptr, map.close, param) ? GL_TRUE : GL_FALSE;
    if (ok && out_slot) *out_slot = point_size_slot;
    return ok;
}
