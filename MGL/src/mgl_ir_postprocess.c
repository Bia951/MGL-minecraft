/*
 * mgl_ir_postprocess.c
 * MGL
 *
 * Implementation of the IR-level postprocessing subsystem.
 * See mgl_ir_postprocess.h for the architectural rationale and
 * docs/IR_LEVEL_POSTPROCESS_TODO.md for the design roadmap.
 *
 * This module is the single source of truth for:
 *   - Buffer-slot conflict detection (mglBufferSlotConflictsForProgram),
 *     shared by the IR pre-mapping path and the MSL string fallback so the
 *     two cannot drift.
 *   - The IR pass pipeline that runs between SPIRV-Cross reflection and
 *     spvc_compiler_compile.
 *
 * External dependencies:
 *   - Program / SpirvResource types (glm_context.h).
 *   - Reserved-slot predicates (mgl_buffer_slots.h).
 *   - SPIRV-Cross C API (spirv_cross_c.h) for decoration edits.
 */

#include "mgl_ir_postprocess.h"
#include "mgl_spirv_compile.h"
#include "mgl_buffer_slots.h"
#include "mgl_environment.h"

#include <stdlib.h>
#include <string.h>
#include <stdio.h>

GLboolean mglAssertNoMSLBindingRewriteEnabled(void)
{
    return mglEnvFlagEnabled("MGL_ASSERT_NO_MSL_BINDING_REWRITE");
}

/* === Path-detection helpers ===
 *
 * These compute the cached flags stored on MGLIRPatchContext.  They are also
 * used implicitly by mglBufferSlotConflictsForProgram so the unified
 * predicate stays consistent with the cached flags. */

static GLboolean mglProgramHasTessellation(Program *pptr)
{
    return (pptr->shader_slots[_TESS_CONTROL_SHADER] ||
            pptr->shader_slots[_TESS_EVALUATION_SHADER]) ? GL_TRUE : GL_FALSE;
}

GLboolean mglHasCullDistanceOutput(const Program *program)
{
    if (!program) return GL_FALSE;
    const SpirvResourceList *outputs =
        &program->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_STAGE_OUTPUT];
    if (!outputs->list) return GL_FALSE;
    for (GLuint i = 0; i < outputs->count; ++i) {
        const char *name = outputs->list[i].name;
        if (name && !strcmp(name, "mgl_CullDistance")) return GL_TRUE;
    }
    return GL_FALSE;
}

// Other stages can request slots before reflection completes. Mirror the
// rename condition in shaders.c without matching comments or longer names.
static GLboolean mglVSUsesCullDistance(Program *program)
{
    if (mglHasCullDistanceOutput(program)) return GL_TRUE;
    const Shader *vs = program->shader_slots[_VERTEX_SHADER];
    return vs && mglHasGLSLIdentifier(vs->src, "gl_CullDistance") &&
                 !mglHasGLSLIdentifier(vs->src, "gl_PerVertex");
}

static GLboolean mglFSUsesFragCoord(Program *program)
{
    for (GLuint i = 0; i < program->builtin_program_input_count[_FRAGMENT_SHADER]; ++i) {
        const char *name = program->builtin_program_inputs[_FRAGMENT_SHADER][i].name;
        if (name && !strcmp(name, "gl_FragCoord")) return GL_TRUE;
    }
    const Shader *fs = program->shader_slots[_FRAGMENT_SHADER];
    return fs && mglHasGLSLIdentifier(fs->src, "gl_FragCoord");
}

// The IR pass has already inspected the shaders. Standalone MSL queries
// only inspect the shader relevant to the requested slot.
static GLboolean slotConflicts(Program *program, int stage, GLuint slot,
                               const MGLIRPatchContext *cached)
{
    if (slot >= kMGLMaxMetalVertexBufferCount) return GL_TRUE;
    if (stage >= 0 && stage < _MAX_SHADER_TYPES &&
        (program->spirv[stage].argument_buffer_set_mask & (1u << slot))) return GL_TRUE;
    return mglBufferSlotIsReserved(slot) || mglBufferSlotIsReservedForStage(slot, stage) ||
        (mglBufferSlotIsReservedForTessellation(slot) &&
         (cached ? cached->has_tessellation : mglProgramHasTessellation(program))) ||
        (mglBufferSlotIsReservedForCullDistance(slot) &&
         (cached ? cached->vs_uses_cull_distance : mglVSUsesCullDistance(program))) ||
        (mglBufferSlotIsReservedForFragCoordFixup(slot) &&
         (cached ? cached->fs_uses_frag_coord : mglFSUsesFragCoord(program)));
}

GLboolean mglBufferSlotConflictsForProgram(Program *program, int stage, GLuint slot)
{
    return program && slotConflicts(program, stage, slot, NULL);
}

/* === IR passes === */

/* --- std140 ArrayStride helpers (moved from program.c) ---
 *
 * These compute the correct std140/std430 ArrayStride for a single array
 * element and detect types affected by a glslang bug that emits the natural
 * (std430) stride instead of the std140 rounded stride.  Used by
 * ir_fix_std140_array_strides to repair SSBO member strides at IR level
 * before spvc_compiler_compile. */

static unsigned compute_std140_stride(spvc_basetype bt, unsigned vecsize,
                                      unsigned cols, spvc_bool row_major)
{
    if (bt != SPVC_BASETYPE_FP32 && bt != SPVC_BASETYPE_INT32 &&
        bt != SPVC_BASETYPE_UINT32)
        return 0;
    if (cols <= 1)
        return 16;
    unsigned num_vectors = row_major ? vecsize : cols;
    return num_vectors * 16;
}

static unsigned compute_std430_stride(spvc_basetype bt, unsigned vecsize,
                                      unsigned cols, spvc_bool row_major)
{
    if (bt != SPVC_BASETYPE_FP32 && bt != SPVC_BASETYPE_INT32 &&
        bt != SPVC_BASETYPE_UINT32)
        return 0;
    if (cols <= 1)
    {
        unsigned natural = vecsize * 4;
        unsigned align = (vecsize >= 3) ? 16 : natural;
        return (natural + align - 1) / align * align;
    }
    unsigned vector_components = row_major ? cols : vecsize;
    unsigned num_vectors = row_major ? vecsize : cols;
    unsigned natural = vector_components * 4;
    unsigned align = (vector_components >= 3) ? 16 : natural;
    unsigned matrix_stride = (natural + align - 1) / align * align;
    return num_vectors * matrix_stride;
}

static GLboolean is_glslang_bug_affected(spvc_basetype bt, unsigned vecsize,
                                         unsigned cols, spvc_bool row_major)
{
    if (bt != SPVC_BASETYPE_FP32 && bt != SPVC_BASETYPE_INT32 &&
        bt != SPVC_BASETYPE_UINT32)
        return GL_FALSE;
    if (cols <= 1)
        return (bt != SPVC_BASETYPE_FP32 && vecsize == 2) ? GL_TRUE : GL_FALSE;
    unsigned vector_components = row_major ? cols : vecsize;
    return (vector_components == 2) ? GL_TRUE : GL_FALSE;
}

static void ir_reflect_active_builtins(MGLIRPatchContext *ctx)
{
    ctx->has_tessellation = mglProgramHasTessellation(ctx->program);
    ctx->vs_uses_cull_distance = mglVSUsesCullDistance(ctx->program);
    ctx->fs_uses_frag_coord = mglFSUsesFragCoord(ctx->program);
}

/* Pass 2: Build the reserved-slot bitmap for this program/stage.
 * No IR mutation — populates ctx->reserved_slot_mask. */
static void ir_reserve_internal_slots(MGLIRPatchContext *ctx)
{
    ctx->reserved_slot_mask = 0;
    for (GLuint s = 0; s < kMGLMaxMetalVertexBufferCount; s++) {
        if (slotConflicts(ctx->program, ctx->stage, s, ctx)) {
            ctx->reserved_slot_mask |= (1u << s);
        }
    }

    if (ctx->debug_remap) {
        fprintf(stderr,
                "MGL IR DEBUG: program=%u stage=%d reserved slots:",
                ctx->program->name, ctx->stage);
        for (GLuint s = 0; s < kMGLMaxMetalVertexBufferCount; s++) {
            if (ctx->reserved_slot_mask & (1u << s)) {
                fprintf(stderr, " %u", s);
            }
        }
        fprintf(stderr, " (tess=%d cull=%d fragcoord=%d)\n",
                ctx->has_tessellation, ctx->vs_uses_cull_distance,
                ctx->fs_uses_frag_coord);
    }
}

/* Helper: classify a resource as buffer-backed (eligible for IR remap).
 * Plain UNIFORM_CONSTANT resources are intentionally excluded here.  With
 * MSL argument buffers disabled, SPIRV-Cross emits many non-sampler uniforms
 * as ordinary MSL parameters that do not occupy [[buffer(N)]] slots.  Treating
 * those as buffer-backed makes slot 0 look falsely occupied. */
static GLboolean irResourceIsBufferBacked(SpirvResource *res, int res_type)
{
    if (!res) return GL_FALSE;
    if (res->uses_argument_buffer) return GL_FALSE;
    switch (res_type) {
        case SPVC_RESOURCE_TYPE_UNIFORM_BUFFER:
        case SPVC_RESOURCE_TYPE_STORAGE_BUFFER:
        case SPVC_RESOURCE_TYPE_ATOMIC_COUNTER:
        case SPVC_RESOURCE_TYPE_PUSH_CONSTANT:
            return GL_TRUE;
        default:
            return GL_FALSE;
    }
}

/* Pass 3: Pre-map conflicting buffer bindings to free Metal slots.
 * Destructive IR edit — calls spvc_compiler_set_decoration. */
static void ir_pre_map_buffer_bindings(MGLIRPatchContext *ctx)
{
    Program *pptr = ctx->program;
    int stage = ctx->stage;
    spvc_compiler compiler = ctx->compiler;

    const int buffer_resource_types[] = {
        SPVC_RESOURCE_TYPE_UNIFORM_BUFFER,
        SPVC_RESOURCE_TYPE_STORAGE_BUFFER,
        SPVC_RESOURCE_TYPE_ATOMIC_COUNTER,
        SPVC_RESOURCE_TYPE_PUSH_CONSTANT
    };

    /* Build used-slot map.  This includes:
     *   - Slots already occupied by user buffers (their current Metal slot).
     *   - Slots reserved by MGL (from the reserved_slot_mask).
     * This prevents the free-slot search from picking a reserved slot or
     * a slot already taken by another user buffer. */
    GLboolean used_slots[kMGLMaxMetalVertexBufferCount] = {0};

    /* Mark reserved slots as used so the free-slot search skips them
     * without needing a separate conflict check on every candidate. */
    for (GLuint s = 0; s < kMGLMaxMetalVertexBufferCount; s++) {
        if (ctx->reserved_slot_mask & (1u << s)) {
            used_slots[s] = GL_TRUE;
        }
    }

    /* Mark slots occupied by existing user buffers.  Use res->binding (the
     * current Metal slot) rather than gl_binding, since a prior pass could
     * have already moved it.  At entry, res->binding == gl_binding, but
     * using res->binding is robust against future pass insertion. */
    for (size_t t = 0; t < sizeof(buffer_resource_types) / sizeof(buffer_resource_types[0]); t++) {
        int res_type = buffer_resource_types[t];
        SpirvResourceList *resources = &pptr->spirv_resources_list[stage][res_type];
        for (GLuint i = 0; i < resources->count; i++) {
            SpirvResource *res = &resources->list[i];
            if (!irResourceIsBufferBacked(res, res_type)) {
                continue;
            }
            GLuint current = res->binding;
            if (current < kMGLMaxMetalVertexBufferCount) {
                used_slots[current] = GL_TRUE;
            }
        }
    }

    /* Remap pass. */
    for (size_t t = 0; t < sizeof(buffer_resource_types) / sizeof(buffer_resource_types[0]); t++) {
        int res_type = buffer_resource_types[t];
        SpirvResourceList *resources = &pptr->spirv_resources_list[stage][res_type];
        for (GLuint i = 0; i < resources->count; i++) {
            SpirvResource *res = &resources->list[i];
            if (!irResourceIsBufferBacked(res, res_type)) {
                continue;
            }

            /* Current Metal slot: read the actual SpvDecorationBinding from
             * the IR (source of truth for what MSL will emit).  Falls back
             * to res->binding if the decoration read fails. */
            GLuint current_slot = res->binding;
            if (spvc_compiler_has_decoration(compiler, res->_id, SpvDecorationBinding)) {
                current_slot = spvc_compiler_get_decoration(compiler, res->_id,
                                                            SpvDecorationBinding);
            }

            if (current_slot < kMGLMaxMetalVertexBufferCount &&
                !(ctx->reserved_slot_mask & (1u << current_slot))) {
                continue; /* no conflict — nothing to do */
            }

            /* Find a free slot in the low user-buffer range.
             *
             * Vertex shaders must stop before kMGLVertexAttribBufferBase (16)
             * so vertex-stage UBOs are never assigned to vertex attribute
             * slots 16-24, which Metal uses for stage_in vertex buffer
             * bindings.  Slot 15 (kMGLPointSizeBufferIndex, point-size
             * emulation) is still excluded for VS — it is reserved via
             * mglBufferSlotIsReservedForStage, so used_slots[15] is set by
             * the reserved_slot_mask and skipped by the search below.
             * Non-vertex stages can use 0..24; 25 is SPIRV-Cross's
             * runtime-sized SSBO size buffer. */
            const GLuint free_limit =
                (stage == _VERTEX_SHADER) ? (GLuint)kMGLVertexAttribBufferBase
                                          : (GLuint)MGL_BUFFER_SIZE_BUFFER_INDEX;
            GLuint free_slot = kMGLMaxMetalVertexBufferCount;
            for (GLuint s = 0; s < free_limit; s++) {
                if (!used_slots[s]) {
                    free_slot = s;
                    break;
                }
            }

            if (free_slot >= kMGLMaxMetalVertexBufferCount) {
                fprintf(stderr,
                        "MGL IR PRE-REMAP: no free slot for program=%u stage=%d "
                        "%s buffer '%s' (id=%u) at slot %u "
                        "(will try string-level fallback)\n",
                        pptr->name, stage,
                        res_type == SPVC_RESOURCE_TYPE_UNIFORM_BUFFER ? "UBO" :
                        res_type == SPVC_RESOURCE_TYPE_STORAGE_BUFFER ? "SSBO" :
                        res_type == SPVC_RESOURCE_TYPE_ATOMIC_COUNTER ? "atomic" :
                        res_type == SPVC_RESOURCE_TYPE_PUSH_CONSTANT ? "push" : "buffer",
                        res->name ? res->name : "(null)",
                        (unsigned)res->_id,
                        (unsigned)current_slot);
                continue;
            }

            /* Remap at IR level.  spvc_compiler_compile will emit
             * [[buffer(free_slot)]] instead of [[buffer(current_slot)]]. */
            spvc_compiler_set_decoration(compiler, res->_id,
                                         SpvDecorationBinding, free_slot);

            /* Update reflection: binding (Metal slot) changes to free_slot.
             * gl_binding (GL client binding point) is PRESERVED so GL-side
             * buffer binding lookups (glUniformBlockBinding etc.) keep
             * working.
             *
             * Arrayed UBO/SSBO note: ubo_array_bindings[] holds the GL
             * client bindings for each array element (gl_binding + ai).
             * These are GL-side and MUST NOT be touched — Metal sees the
             * whole array as a single [[buffer(free_slot)]].  The runtime
             * buffer lookup uses gl_binding/ubo_array_bindings to find the
             * GL buffer, then maps it to the Metal slot via res->binding. */
            res->binding = free_slot;
            used_slots[free_slot] = GL_TRUE;
            /* Note: used_slots[current_slot] is intentionally left set.
             * current_slot is a reserved MGL slot (outside [0,24] search
             * range), so leaving it marked prevents no false free-slot hit.
             * If the free-slot search range is ever extended to include
             * reserved slots, clear it here: used_slots[current_slot] = GL_FALSE; */

            ctx->remapped_count++;

            if (ctx->debug_remap) {
                fprintf(stderr,
                        "MGL IR PRE-REMAP: program=%u stage=%d %s buffer '%s' "
                        "(id=%u) gl_binding=%u remapped slot %u -> %u\n",
                        pptr->name, stage,
                        res_type == SPVC_RESOURCE_TYPE_UNIFORM_BUFFER ? "UBO" :
                        res_type == SPVC_RESOURCE_TYPE_STORAGE_BUFFER ? "SSBO" :
                        res_type == SPVC_RESOURCE_TYPE_ATOMIC_COUNTER ? "atomic" :
                        res_type == SPVC_RESOURCE_TYPE_PUSH_CONSTANT ? "push" : "buffer",
                        res->name ? res->name : "(null)",
                        (unsigned)res->_id,
                        (unsigned)res->gl_binding,
                        (unsigned)current_slot,
                        (unsigned)free_slot);
            }
        }
    }
}

/* Pass 4: Validate that no two user buffers share a Metal slot after
 * remapping.  Diagnostic only — no IR mutation. */
static void ir_validate_binding_uniqueness(MGLIRPatchContext *ctx)
{
    Program *pptr = ctx->program;
    int stage = ctx->stage;

    const int buffer_resource_types[] = {
        SPVC_RESOURCE_TYPE_UNIFORM_BUFFER,
        SPVC_RESOURCE_TYPE_STORAGE_BUFFER,
        SPVC_RESOURCE_TYPE_ATOMIC_COUNTER,
        SPVC_RESOURCE_TYPE_PUSH_CONSTANT
    };

    /* Track which resource name occupies each slot. */
    const char *slot_owner[kMGLMaxMetalVertexBufferCount] = {0};

    for (size_t t = 0; t < sizeof(buffer_resource_types) / sizeof(buffer_resource_types[0]); t++) {
        int res_type = buffer_resource_types[t];
        SpirvResourceList *resources = &pptr->spirv_resources_list[stage][res_type];
        for (GLuint i = 0; i < resources->count; i++) {
            SpirvResource *res = &resources->list[i];
            if (!irResourceIsBufferBacked(res, res_type)) {
                continue;
            }
            GLuint slot = res->binding;
            if (slot >= kMGLMaxMetalVertexBufferCount) {
                continue;
            }
            if (slot_owner[slot]) {
                fprintf(stderr,
                        "MGL IR VALIDATE: program=%u stage=%d DUPLICATE Metal slot %u "
                        "shared by '%s' and '%s'\n",
                        pptr->name, stage, slot,
                        slot_owner[slot], res->name ? res->name : "(null)");
            } else {
                slot_owner[slot] = res->name ? res->name : "(null)";
            }
        }
    }

    /* Also verify no user buffer landed on a reserved slot. */
    for (GLuint s = 0; s < kMGLMaxMetalVertexBufferCount; s++) {
        if (slot_owner[s] && (ctx->reserved_slot_mask & (1u << s))) {
            fprintf(stderr,
                    "MGL IR VALIDATE: program=%u stage=%d user buffer '%s' "
                    "still on reserved slot %u after remap\n",
                    pptr->name, stage, slot_owner[s], s);
        }
    }
}

/* Pass 5: Fix std140 ArrayStride for SSBO members affected by a glslang bug.
 *
 * In std140 SSBO blocks, glslang emits ArrayStride using the vector's natural
 * size (std430 rule) instead of the std140 rounded size (16) for:
 *   - int/uint vec2 direct arrays (float vec2 is correct)
 *   - matrices whose stored vector has 2 components
 *
 * This causes SPIRV-Cross to generate wrong .length() calculations and
 * incorrect data access patterns.  We detect std140 blocks by looking for
 * "definite std140" indicator members, then fix bug-affected members.
 *
 * Layout detection is heuristic, not definitive: SPIR-V does not record
 * whether a block was declared with std140 or std430 layout rules.  The
 * detection works by scanning SSBO members for one whose actual ArrayStride
 * matches the "definite std140" pattern (matches compute_std140_stride AND
 * differs from compute_std430_stride).  When such an indicator is found, the
 * whole shader is treated as std140.  Ambiguous cases — strides that match
 * both layouts, or shaders that mix layouts across blocks — may be
 * misclassified.  This is acceptable because the stride rewrite below only
 * touches glslang-bug-affected member types (see is_glslang_bug_affected);
 * misclassification of non-affected types is harmless since their strides
 * are left unchanged.
 *
 * ArrayStride is a type-level decoration (OpDecorate on the array type), so
 * we use spvc_compiler_set_decoration on the member's type ID.
 *
 * Destructive IR edit — calls spvc_compiler_set_decoration. */
static void ir_fix_std140_array_strides(MGLIRPatchContext *ctx)
{
    spvc_compiler compiler = ctx->compiler;
    Program *pptr = ctx->program;

    /* Use the resources snapshot cached on the context by
     * mglRunIRPostprocessPipeline.  NULL means reflection failed at
     * pipeline start — treat as "no resources" so a
     * reflection failure does not block compilation. */
    spvc_resources resources = ctx->resources;
    if (!resources) {
        return; /* no resources — nothing to fix */
    }

    const spvc_reflected_resource *ssbo_list = NULL;
    size_t ssbo_count = 0;
    spvc_resources_get_resource_list_for_type(resources,
                                               SPVC_RESOURCE_TYPE_STORAGE_BUFFER,
                                               &ssbo_list, &ssbo_count);
    if (ssbo_count == 0) {
        return;
    }

    /* Pass 1: Check if the shader has any "definite std140" indicator. */
    GLboolean shader_has_std140 = GL_FALSE;
    for (size_t si = 0; si < ssbo_count && !shader_has_std140; si++)
    {
        spvc_type struct_type = spvc_compiler_get_type_handle(compiler,
            ssbo_list[si].type_id);
        if (!struct_type || spvc_type_get_basetype(struct_type) != SPVC_BASETYPE_STRUCT)
            struct_type = spvc_compiler_get_type_handle(compiler,
                ssbo_list[si].base_type_id);
        if (!struct_type || spvc_type_get_basetype(struct_type) != SPVC_BASETYPE_STRUCT)
            continue;

        unsigned num_members = spvc_type_get_num_member_types(struct_type);
        for (unsigned mi = 0; mi < num_members; mi++)
        {
            spvc_type member_type = spvc_compiler_get_type_handle(compiler,
                spvc_type_get_member_type(struct_type, mi));
            if (!member_type)
                continue;
            if (spvc_type_get_num_array_dimensions(member_type) == 0)
                continue;

            spvc_basetype bt = spvc_type_get_basetype(member_type);
            unsigned vecsize = spvc_type_get_vector_size(member_type);
            unsigned cols = spvc_type_get_columns(member_type);

            unsigned stride = 0;
            if (spvc_compiler_type_struct_member_array_stride(
                    compiler, struct_type, mi, &stride) != SPVC_SUCCESS)
                continue;

            spvc_bool row_major = spvc_compiler_has_member_decoration(
                compiler, ssbo_list[si].base_type_id, mi,
                SpvDecorationRowMajor);

            unsigned std140_stride = compute_std140_stride(bt, vecsize, cols, row_major);
            unsigned std430_stride = compute_std430_stride(bt, vecsize, cols, row_major);

            /* "Definite std140" = actual stride matches the correct std140
             * value AND differs from std430.  Bug-affected types are
             * never used as indicators here because their buggy std140
             * stride equals std430, so a matching stride is ambiguous. */
            if (std140_stride > 0 && std430_stride > 0 &&
                std140_stride != std430_stride &&
                stride == std140_stride)
            {
                shader_has_std140 = GL_TRUE;
                break;
            }
        }
    }

    if (!shader_has_std140) {
        return;
    }

    /* Pass 2: Fix strides in std140 blocks. */
    int fixed_count = 0;
    for (size_t si = 0; si < ssbo_count; si++)
    {
        spvc_type_id struct_id = ssbo_list[si].type_id;
        spvc_type struct_type = spvc_compiler_get_type_handle(compiler, struct_id);
        if (!struct_type || spvc_type_get_basetype(struct_type) != SPVC_BASETYPE_STRUCT)
        {
            struct_id = ssbo_list[si].base_type_id;
            struct_type = spvc_compiler_get_type_handle(compiler, struct_id);
        }
        if (!struct_type || spvc_type_get_basetype(struct_type) != SPVC_BASETYPE_STRUCT)
            continue;

        /* Skip blocks that are definitely std430 (have a member whose
         * stride matches std430 and differs from std140).  This catches
         * the Output buffer and any explicitly std430 blocks. */
        GLboolean block_is_std430 = GL_FALSE;
        unsigned num_members = spvc_type_get_num_member_types(struct_type);
        for (unsigned mi = 0; mi < num_members; mi++)
        {
            spvc_type member_type = spvc_compiler_get_type_handle(compiler,
                spvc_type_get_member_type(struct_type, mi));
            if (!member_type)
                continue;
            if (spvc_type_get_num_array_dimensions(member_type) == 0)
                continue;

            spvc_basetype bt = spvc_type_get_basetype(member_type);
            unsigned vecsize = spvc_type_get_vector_size(member_type);
            unsigned cols = spvc_type_get_columns(member_type);

            unsigned stride = 0;
            if (spvc_compiler_type_struct_member_array_stride(
                    compiler, struct_type, mi, &stride) != SPVC_SUCCESS)
                continue;

            spvc_bool row_major = spvc_compiler_has_member_decoration(
                compiler, ssbo_list[si].base_type_id, mi,
                SpvDecorationRowMajor);

            /* Bug-affected types have buggy std140 stride == std430
             * stride, so they cannot distinguish the two layouts.
             * Skip them when looking for std430 indicators. */
            if (is_glslang_bug_affected(bt, vecsize, cols, row_major))
                continue;

            unsigned std140_stride = compute_std140_stride(bt, vecsize, cols, row_major);
            unsigned std430_stride = compute_std430_stride(bt, vecsize, cols, row_major);

            /* "Definite std430" = actual matches std430 AND differs from std140. */
            if (std140_stride > 0 && std430_stride > 0 &&
                std140_stride != std430_stride &&
                stride == std430_stride)
            {
                block_is_std430 = GL_TRUE;
                break;
            }
        }

        if (block_is_std430)
            continue;

        /* Fix any member whose stride doesn't match the correct std140 value. */
        for (unsigned mi = 0; mi < num_members; mi++)
        {
            spvc_type_id member_type_id = spvc_type_get_member_type(struct_type, mi);
            if (!member_type_id)
                continue;

            spvc_type member_type = spvc_compiler_get_type_handle(compiler, member_type_id);
            if (!member_type)
                continue;
            if (spvc_type_get_num_array_dimensions(member_type) == 0)
                continue;

            spvc_basetype bt = spvc_type_get_basetype(member_type);
            unsigned vecsize = spvc_type_get_vector_size(member_type);
            unsigned cols = spvc_type_get_columns(member_type);

            unsigned stride = 0;
            if (spvc_compiler_type_struct_member_array_stride(
                    compiler, struct_type, mi, &stride) != SPVC_SUCCESS)
                continue;

            spvc_bool row_major = spvc_compiler_has_member_decoration(
                compiler, ssbo_list[si].base_type_id, mi,
                SpvDecorationRowMajor);

            /* Only fix members affected by the glslang bug.  Other
             * members in std140 blocks already have correct strides,
             * and fixing them could harm undetected std430 blocks. */
            if (!is_glslang_bug_affected(bt, vecsize, cols, row_major))
                continue;

            /* Matrices with 2-component stored vectors are also
             * bug-affected, but correcting their stride causes
             * SPIRV-Cross to fail with "cannot represent in MSL"
             * because MSL cannot express std140's vec4-padding of
             * 2-component matrix vectors.  Skip them — these tests
             * remain failing, same as the baseline. */
            if (cols > 1)
                continue;

            unsigned std140_stride = compute_std140_stride(bt, vecsize, cols, row_major);
            if (std140_stride == 0)
                continue;

            if (stride != std140_stride)
            {
                spvc_compiler_set_decoration(compiler, member_type_id,
                                             SpvDecorationArrayStride,
                                             std140_stride);
                fixed_count++;

                if (ctx->debug_remap) {
                    fprintf(stderr,
                            "MGL IR STD140: program=%u stage=%d SSBO '%s' "
                            "member %u stride %u -> %u\n",
                            pptr->name, ctx->stage,
                            ssbo_list[si].name ? ssbo_list[si].name : "(null)",
                            mi, stride, std140_stride);
                }
            }
        }
    }

    if (fixed_count > 0 && ctx->debug_remap) {
        fprintf(stderr,
                "MGL IR STD140: program=%u stage=%d fixed %d member strides\n",
                pptr->name, ctx->stage, fixed_count);
    }
}

/* === Pipeline runner === */

GLboolean mglRunIRPostprocessPipeline(GLMContext ctx, Program *pptr, int stage,
                                       spvc_compiler compiler)
{
    if (!pptr || stage < 0 || stage >= _MAX_SHADER_TYPES || !compiler) {
        return GL_TRUE; /* nothing to do — let compile proceed */
    }

    MGLIRPatchContext ictx;
    memset(&ictx, 0, sizeof(ictx));
    ictx.ctx = ctx;
    ictx.program = pptr;
    ictx.stage = stage;
    ictx.compiler = compiler;

    /* Create the shader-resources snapshot once and cache it on the
     * context for all passes.  ir_fix_std140_array_strides (pass 5) is the
     * only pass that needs it today; caching avoids a redundant
     * spvc_compiler_create_shader_resources call per pipeline run.  On
     * failure we leave ictx.resources NULL — passes treat NULL as "no
     * resources", so a reflection failure here does not
     * block compilation.  (Note: this snapshot is taken before any
     * destructive decoration edits; passes must query decoration values
     * live on the compiler rather than trusting the snapshot.) */
    {
        spvc_resources cached = NULL;
        if (spvc_compiler_create_shader_resources(compiler, &cached) != SPVC_SUCCESS) {
            cached = NULL;
        }
        ictx.resources = cached;
    }

    ictx.debug_remap = mglEnvFlagEnabled("MGL_DEBUG_IR_REMAP");
    ir_reflect_active_builtins(&ictx);
    ir_reserve_internal_slots(&ictx);
    if (!mglEnvFlagEnabled("MGL_DISABLE_IR_REMAP")) {
        ir_pre_map_buffer_bindings(&ictx);
    } else if (ictx.debug_remap) {
        fprintf(stderr,
                "MGL IR DEBUG: program=%u stage=%d binding remap DISABLED via env "
                "(std140 fix still runs)\n",
                pptr->name, stage);
    }

    /* Binding conflicts can fall back to MSL rewriting. They must never
     * suppress the independent SSBO layout repair. */
    ir_validate_binding_uniqueness(&ictx);
    ir_fix_std140_array_strides(&ictx);

    if (ictx.debug_remap) {
        fprintf(stderr,
                "MGL IR PIPELINE: program=%u stage=%d complete, %d bindings remapped\n",
                pptr->name, stage, ictx.remapped_count);
    }

    return GL_TRUE;
}
