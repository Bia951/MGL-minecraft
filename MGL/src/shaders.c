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
 *
 * shaders.c
 * MGL
 *
 */

#include "mgl_trace_log.h"
#include <stdbool.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <ctype.h>
#include <glslang_c_interface.h>
#include <glslang_c_shader_types.h>

#include "shaders.h"
#include "glm_context.h"
#include "mgl_metal_ref.h"
#include "mgl_spirv_compile.h"

const glslang_resource_t* glslang_default_resource(void);

#define MGL_MAX_UBO_BINDINGS 512

typedef struct {
    unsigned count;
    bool reserved[MGL_MAX_UBO_BINDINGS];
    char names[MGL_MAX_UBO_BINDINGS][128];
} MGLBlockBindings;

// UBO names retain their assignment across shader stages. SSBO assignments
// belong to a single source and use a separate table.
static MGLBlockBindings uniformBindings;
static pthread_mutex_t uniformBindingLock = PTHREAD_MUTEX_INITIALIZER;

static unsigned blockBinding(MGLBlockBindings *table, const char *name)
{
    for (unsigned i = 0; i < table->count; ++i) {
        if (!strcmp(table->names[i], name)) return i;
    }
    while (table->count < MGL_MAX_UBO_BINDINGS && table->reserved[table->count])
        table->names[table->count++][0] = 0;
    if (table->count < MGL_MAX_UBO_BINDINGS) {
        memcpy(table->names[table->count], name, strlen(name) + 1);
        return table->count++;
    }

    unsigned hash = 2166136261u;
    for (const char *p = name; *p; ++p) {
        hash ^= (unsigned char)*p;
        hash *= 16777619u;
    }
    return hash % 256u;
}

// Only rewrite simple layout lists. Keep expressions, comments and macros
// intact when their contents cannot be split safely at commas.
static bool blockLayout(char *dst, size_t capacity, const char *start, size_t length,
                        const char *packing, bool *explicitBinding, MGLBlockBindings *reserve)
{
    size_t used = 0;
    bool hasPacking = false, hasBinding = false;
    const char *end = start + length;
    while (start < end) {
        while (start < end && isspace((unsigned char)*start)) ++start;
        const char *stop = start;
        while (stop < end && *stop != ',') {
            if (*stop == '(' || *stop == '/') return false;
            ++stop;
        }
        const char *next = stop < end ? stop + 1 : end;
        while (stop > start && isspace((unsigned char)stop[-1])) --stop;
        size_t n = (size_t)(stop - start);
        if (n && !(n == 6 && (!memcmp(start, "packed", 6) || !memcmp(start, "shared", 6)))) {
            if (n == 6 && (!memcmp(start, "std140", 6) || !memcmp(start, "std430", 6)))
                hasPacking = true;
            if (n >= 7 && !memcmp(start, "binding", 7) &&
                (n == 7 || start[7] == '=' || isspace((unsigned char)start[7])))
            {
                hasBinding = true;
                const char *value = start + 7;
                while (value < stop && isspace((unsigned char)*value)) ++value;
                if (reserve && value < stop && *value == '=') {
                    char *tail;
                    unsigned long slot = strtoul(value + 1, &tail, 0);
                    if (tail == stop && tail != value + 1 && slot < MGL_MAX_UBO_BINDINGS)
                        reserve->reserved[slot] = true;
                }
            }
            if (n + 2 >= capacity - used) return false;
            if (used) { dst[used++] = ','; dst[used++] = ' '; }
            memcpy(dst + used, start, n);
            used += n;
        }
        start = next;
    }
    if (!hasPacking) {
        int n = snprintf(dst + used, capacity - used, "%s%s", used ? ", " : "", packing);
        if (n < 0 || (size_t)n >= capacity - used) return false;
        used += (size_t)n;
    }
    dst[used] = 0;
    *explicitBinding = hasBinding;
    return true;
}

static bool patchBlockPass(char *src, size_t capacity, MGLBlockBindings *storage, bool qualified, bool reserveOnly)
{
    bool patched = false;
    const char *end = src + strlen(src);
    const char *cursor = src;
    const char *layout = NULL, *open = NULL, *close = NULL;
    bool indirectLayout = false;
    while ((cursor = mglSkipGLSLSpaceAndComments(cursor, end)) < end) {
        if (*cursor == '#') {
            layout = NULL;
            indirectLayout = false;
            while (cursor < end) {
                const char *nl = memchr(cursor, '\n', end - cursor);
                if (!nl) { cursor = end; break; }
                const char *last = nl > cursor && nl[-1] == '\r' ? nl - 1 : nl;
                bool continued = last > cursor && last[-1] == '\\';
                cursor = nl + 1;
                if (!continued) break;
            }
            continue;
        }
        const char *word;
        size_t len;
        if (!mglReadGLSLIdentifier(&cursor, end, &word, &len)) {
            // A macro may expand to a layout before the storage qualifier.
            indirectLayout = *cursor == ')';
            layout = NULL;
            ++cursor;
            continue;
        }
        if (len == 6 && !memcmp(word, "layout", 6)) {
            const char *paren = mglSkipGLSLSpaceAndComments(cursor, end);
            if (paren == end || *paren != '(') continue;
            open = paren;
            // A previous layout may already supply a binding for this block.
            if (layout) indirectLayout = true;
            layout = word;
            unsigned depth = 1;
            cursor = open + 1;
            while (depth && (cursor = mglSkipGLSLSpaceAndComments(cursor, end)) < end) {
                if (*cursor == '(') ++depth;
                if (*cursor == ')') --depth;
                ++cursor;
            }
            if (depth) break;
            close = cursor - 1;
            continue;
        }
        bool uniform = len == 7 && !memcmp(word, "uniform", 7);
        if (!uniform && !(len == 6 && !memcmp(word, "buffer", 6))) continue;
        const char *prefix = layout;
        layout = NULL;
        if (indirectLayout || qualified != (prefix != NULL)) continue;
        // Leave layouts separated by access qualifiers or macros untouched.
        if (prefix && mglSkipGLSLSpaceAndComments(close + 1, end) != word) continue;

        const char *name;
        size_t nameLen;
        if (!mglReadGLSLIdentifier(&cursor, end, &name, &nameLen) ||
            nameLen >= sizeof(storage->names[0])) continue;
        const char *brace = mglSkipGLSLSpaceAndComments(cursor, end);
        if (brace == end || *brace != '{') continue;

        char qualifiers[256], replacement[288];
        bool explicitBinding;
        if (!blockLayout(qualifiers, sizeof(qualifiers), prefix ? open + 1 : word,
                         prefix ? (size_t)(close - open - 1) : 0,
                         uniform ? "std140" : "std430", &explicitBinding,
                         reserveOnly && !uniform ? storage : NULL) || reserveOnly) continue;

        char *dest = src + ((prefix ? prefix : word) - src);
        const char *tail = prefix ? close + 1 : word;
        size_t room = capacity - (size_t)(end - src) + (size_t)(tail - dest);
        const char *suffix = prefix ? "" : " ";
        int n;
        if (explicitBinding) {
            n = snprintf(replacement, sizeof(replacement), "layout(%s)%s", qualifiers, suffix);
        } else {
            char block[128];
            memcpy(block, name, nameLen);
            block[nameLen] = 0;
            if (uniform) pthread_mutex_lock(&uniformBindingLock);
            MGLBlockBindings *table = uniform ? &uniformBindings : storage;
            unsigned saved = table->count;
            unsigned binding = blockBinding(table, block);
            n = snprintf(replacement, sizeof(replacement), "layout(%s, binding = %u)%s",
                         qualifiers, binding, suffix);
            if (n < 0 || (size_t)n >= sizeof(replacement) || (size_t)n >= room)
                table->count = saved;
            if (uniform) pthread_mutex_unlock(&uniformBindingLock);
        }
        if (n < 0 || (size_t)n >= sizeof(replacement) || (size_t)n >= room) continue;
        ptrdiff_t delta = n - (tail - dest);
        if (delta) memmove(dest + n, tail, (size_t)(end - tail) + 1);
        memcpy(dest, replacement, (size_t)n);
        cursor = brace + delta;
        end += delta;
        patched = true;
    }
    return patched;
}

bool mglPatchBlockBindings(char *src, size_t capacity)
{
    if (!src || !capacity || strnlen(src, capacity) == capacity) return false;
    MGLBlockBindings storage;
    storage.count = 0;
    memset(storage.reserved, 0, sizeof(storage.reserved));
    patchBlockPass(src, capacity, &storage, true, true);
    // Preserve the allocation order for programs mixing bare and qualified blocks.
    bool patched = patchBlockPass(src, capacity, &storage, true, false);
    return patchBlockPass(src, capacity, &storage, false, false) || patched;
}

static void mgl_ensure_420pack_extension(char *src, size_t src_capacity)
{
    const char *ext_line = "#extension GL_ARB_shading_language_420pack : require\n";
    size_t ext_len = strlen(ext_line);
    char *version_line;
    char *newline;
    size_t used;

    if (!src || src_capacity == 0) {
        return;
    }
    if (!strstr(src, "binding = ")) {
        return;
    }
    if (strstr(src, "GL_ARB_shading_language_420pack")) {
        return;
    }

    version_line = strstr(src, "#version");
    if (!version_line) {
        return;
    }
    newline = strchr(version_line, '\n');
    if (!newline) {
        return;
    }

    used = strlen(src);
    if (used + ext_len + 1 >= src_capacity) {
        return;
    }

    memmove(newline + 1 + ext_len, newline + 1, strlen(newline + 1) + 1);
    memcpy(newline + 1, ext_line, ext_len);
}

static void mgl_upgrade_version_for_bindings(char *src)
{
    char *version_line;
    int version = 0;
    char profile[32] = {0};
    char replacement[64];
    char *newline;
    size_t old_len;
    size_t new_len;

    if (!src) {
        return;
    }
    if (!strstr(src, "binding = ")) {
        return;
    }

    version_line = strstr(src, "#version");
    if (!version_line) {
        return;
    }

    if (sscanf(version_line, "#version %d %31s", &version, profile) < 1) {
        return;
    }
    if (version >= 420) {
        return;
    }

    newline = strchr(version_line, '\n');
    if (!newline) {
        return;
    }

    bool is_es = (profile[0] != '\0' && strcmp(profile, "es") == 0);
    if (is_es) {
        snprintf(replacement, sizeof(replacement), "#version 320 es");
    } else {
        snprintf(replacement, sizeof(replacement), "#version 420 core");
    }
    old_len = (size_t)(newline - version_line);
    new_len = strlen(replacement);

    if (new_len <= old_len) {
        memset(version_line, ' ', old_len);
        memcpy(version_line, replacement, new_len);
    } else {
        size_t rest = strlen(newline);
        memmove(version_line + new_len, newline, rest + 1);
        memcpy(version_line, replacement, new_len);
    }
}

static int mgl_is_identifier_char(int c)
{
    return c == '_' || isalnum((unsigned char)c);
}

static void mgl_replace_glsl_identifier_with_shorter(char *src,
                                                     const char *needle,
                                                     const char *replacement)
{
    size_t needle_len;
    size_t replacement_len;
    char *cursor;

    if (!src || !needle || !replacement) {
        return;
    }

    needle_len = strlen(needle);
    replacement_len = strlen(replacement);
    if (needle_len == 0 || replacement_len > needle_len) {
        return;
    }

    cursor = src;
    while ((cursor = strstr(cursor, needle)) != NULL) {
        int before = cursor == src ? 0 : cursor[-1];
        int after = cursor[needle_len];
        if (mgl_is_identifier_char(before) || mgl_is_identifier_char(after)) {
            cursor += needle_len;
            continue;
        }

        memcpy(cursor, replacement, replacement_len);
        if (replacement_len < needle_len) {
            memmove(cursor + replacement_len,
                    cursor + needle_len,
                    strlen(cursor + needle_len) + 1);
        }
        cursor += replacement_len;
    }
}

static void mgl_downgrade_derivative_control_intrinsics(char *src)
{
    if (!src || (!strstr(src, "Fine") && !strstr(src, "Coarse"))) {
        return;
    }

    mgl_replace_glsl_identifier_with_shorter(src, "dFdxFine", "dFdx");
    mgl_replace_glsl_identifier_with_shorter(src, "dFdyFine", "dFdy");
    mgl_replace_glsl_identifier_with_shorter(src, "fwidthFine", "fwidth");
    mgl_replace_glsl_identifier_with_shorter(src, "dFdxCoarse", "dFdx");
    mgl_replace_glsl_identifier_with_shorter(src, "dFdyCoarse", "dFdy");
    mgl_replace_glsl_identifier_with_shorter(src, "fwidthCoarse", "fwidth");
}

static void mgl_replace_identifier(char *src, size_t src_capacity,
                                   const char *needle, const char *replacement);

static void mgl_replace_cull_distance_limits(GLMContext ctx, char *src, size_t src_capacity)
{
    if (!ctx || !src || src_capacity == 0) {
        return;
    }

    char value[32];
    if (ctx->state.var.max_cull_distances > 0 &&
        mglHasGLSLIdentifier(src, "gl_MaxCullDistances")) {
        snprintf(value, sizeof(value), "%u", ctx->state.var.max_cull_distances);
        mgl_replace_identifier(src, src_capacity, "gl_MaxCullDistances", value);
    }
    if (ctx->state.var.max_combined_clip_and_cull_distances > 0 &&
        mglHasGLSLIdentifier(src, "gl_MaxCombinedClipAndCullDistances")) {
        snprintf(value, sizeof(value), "%u",
                 ctx->state.var.max_combined_clip_and_cull_distances);
        mgl_replace_identifier(src, src_capacity,
                               "gl_MaxCombinedClipAndCullDistances", value);
    }
}

/* In-place replacement of an identifier with another (possibly longer) name.
 * Whole-word match; skips member access (foo.bar) so built-in block members
 * are left alone. Grows the buffer in place if replacement is longer. */
static void mgl_replace_identifier(char *src, size_t src_capacity,
                                   const char *needle, const char *replacement)
{
    size_t needle_len;
    size_t replacement_len;
    long diff;
    char *cursor;

    if (!src || !needle || !replacement || src_capacity == 0) {
        return;
    }

    needle_len = strlen(needle);
    replacement_len = strlen(replacement);
    if (needle_len == 0) {
        return;
    }

    diff = (long)replacement_len - (long)needle_len;

    cursor = src;
    while ((cursor = strstr(cursor, needle)) != NULL) {
        int before = cursor == src ? 0 : cursor[-1];
        int after = cursor[needle_len];
        if (mgl_is_identifier_char(before) || mgl_is_identifier_char(after)) {
            cursor += needle_len;
            continue;
        }
        if (before == '.') {
            cursor += needle_len;
            continue;
        }

        if (diff > 0) {
            size_t tail_len = strlen(cursor + needle_len);
            size_t used = (size_t)(cursor - src) + needle_len + tail_len + 1;
            if (used + (size_t)diff > src_capacity) {
                cursor += needle_len;
                continue;
            }
            memmove(cursor + replacement_len,
                    cursor + needle_len,
                    tail_len + 1);
        } else if (diff < 0) {
            size_t tail_len = strlen(cursor + needle_len);
            memmove(cursor + replacement_len,
                    cursor + needle_len,
                    tail_len + 1);
        }

        memcpy(cursor, replacement, replacement_len);
        cursor += replacement_len;
    }
}

/* Remove a `#extension NAME : ...` directive (blanked to preserve line numbers). */
static bool mgl_strip_extension(char *src, const char *ext_name)
{
    if (!src || !ext_name || !*ext_name) {
        return false;
    }
    bool found = false;
    char *cursor = src;
    size_t ext_len = strlen(ext_name);

    while ((cursor = strstr(cursor, "#extension")) != NULL) {
        char *line_start = cursor;
        char *p = cursor + 10;
        while (*p && isspace((unsigned char)*p)) {
            p++;
        }
        if (strncmp(p, ext_name, ext_len) == 0) {
            char next = p[ext_len];
            if (next == '\0' || isspace((unsigned char)next) || next == ':') {
                char *line_end = strchr(line_start, '\n');
                if (line_end) {
                    memset(line_start, ' ', (size_t)(line_end - line_start));
                    cursor = line_end + 1;
                } else {
                    memset(line_start, ' ', strlen(line_start));
                    cursor = line_start + strlen(line_start);
                }
                found = true;
                continue;
            }
        }
        char *line_end = strchr(cursor, '\n');
        if (line_end) {
            cursor = line_end + 1;
        } else {
            break;
        }
    }
    return found;
}

/* Neutralise `#ifndef macro_name` by replacing with `#if 0`. */
static void mgl_neutralise_ifndef(char *src, const char *macro_name)
{
    if (!src || !macro_name || !*macro_name) {
        return;
    }
    char pattern[128];
    snprintf(pattern, sizeof(pattern), "#ifndef %s", macro_name);
    char *p = src;
    while ((p = strstr(p, pattern)) != NULL) {
        memset(p, ' ', strlen(pattern));
        memcpy(p, "#if 0", 5);
        p += strlen(pattern);
    }
}

/* Neutralise `#if !macro_name` / `#if ! macro_name` guards by replacing with
 * `#if 0`.  After stripping an #extension directive, the macro is no longer
 * defined, so a `#if !MACRO` guard would take the (wrong) "true" branch and
 * surface a deliberately-broken #error/message.  Blank to the same length so
 * column numbers in any subsequent compile diagnostics are preserved. */
static void mgl_neutralise_if_not(char *src, const char *macro_name)
{
    if (!src || !macro_name || !*macro_name) {
        return;
    }
    /* Build "#if !" then optional spaces then the macro name (whole word). */
    char prefix[160];
    int n = snprintf(prefix, sizeof(prefix), "#if !");
    if (n <= 0 || (size_t)n >= sizeof(prefix)) {
        return;
    }
    char *p = src;
    while ((p = strstr(p, prefix)) != NULL) {
        /* Skip spaces between '!' and the macro name. */
        char *q = p + n;
        while (*q == ' ' || *q == '\t') {
            q++;
        }
        /* Whole-word match of macro_name. */
        size_t mlen = strlen(macro_name);
        if (strncmp(q, macro_name, mlen) != 0) {
            p += n;
            continue;
        }
        /* The char after the macro must not be an identifier char (else we
         * matched a prefix of a longer name). */
        char after = q[mlen];
        if ((after >= 'A' && after <= 'Z') ||
            (after >= 'a' && after <= 'z') ||
            (after >= '0' && after <= '9') ||
            after == '_') {
            p += n;
            continue;
        }
        /* Blank the matched region ("#if !MACRO") and write "#if 0". */
        size_t region = (size_t)(q + mlen - p);
        memset(p, ' ', region);
        memcpy(p, "#if 0", 5);
        p += region;
    }
}

static void mgl_upgrade_version_at_least(char *src, int min_version)
{
    if (!src) {
        return;
    }
    char *version_line = strstr(src, "#version");
    if (!version_line) {
        return;
    }
    int version = 0;
    char profile[32] = {0};
    if (sscanf(version_line, "#version %d %31s", &version, profile) < 1) {
        return;
    }
    if (version >= min_version) {
        return;
    }
    char *newline = strchr(version_line, '\n');
    if (!newline) {
        return;
    }
    bool is_es = (profile[0] != '\0' && strcmp(profile, "es") == 0);
    char replacement[64];
    snprintf(replacement, sizeof(replacement), "#version %d%s",
             min_version, is_es ? " es" : " core");
    size_t old_len = (size_t)(newline - version_line);
    size_t new_len = strlen(replacement);
    if (new_len <= old_len) {
        memset(version_line, ' ', old_len);
        memcpy(version_line, replacement, new_len);
    } else {
        size_t rest = strlen(newline);
        memmove(version_line + new_len, newline, rest + 1);
        memcpy(version_line, replacement, new_len);
    }
}

static void mgl_inject_after_version(char *src, size_t src_capacity,
                                      const char *text,
                                      bool skip_preprocessor)
{
    if (!src || !text || src_capacity == 0) {
        return;
    }

    size_t text_len = strlen(text);
    if (text_len == 0) {
        return;
    }

    size_t src_len = strlen(src);
    if (src_len + text_len + 1 > src_capacity) {
        return;
    }

    char *version_line = strstr(src, "#version");
    char *insert_point;
    if (version_line) {
        char *newline = strchr(version_line, '\n');
        if (newline) {
            insert_point = newline + 1;
        } else {
            insert_point = version_line + strlen(version_line);
        }
    } else {
        insert_point = src;
    }

    if (skip_preprocessor) {
        while (*insert_point) {
            char *line_start = insert_point;
            char *p = line_start;
            while (*p == ' ' || *p == '\t') {
                p++;
            }
            if (*p == '#' || *p == '\n' || *p == '\0') {
                char *nl = strchr(line_start, '\n');
                if (nl) {
                    insert_point = nl + 1;
                } else {
                    insert_point = line_start + strlen(line_start);
                    break;
                }
            } else {
                break;
            }
        }
    }

    size_t tail_len = strlen(insert_point);
    memmove(insert_point + text_len, insert_point, tail_len + 1);
    memcpy(insert_point, text, text_len);
}

static const glslang_resource_t *mgl_glslang_resource(GLMContext ctx)
{
    static glslang_resource_t resource;
    static bool initialized = false;

    if (!initialized) {
        resource = *glslang_default_resource();
        /* max_atomic_counter_bindings has no glGet-able equivalent; use a
         * fixed high value. All other limits are synced per-call below. */
        resource.max_atomic_counter_bindings = MAX_BINDABLE_BUFFERS;
        initialized = true;
    }

    /* Apply per-context limits on every call so gl_Max* builtins track the
     * values reported by glGetIntegerv. This ensures CTS limits tests pass
     * because shader builtins and GL limits agree. */
    if (ctx) {
        /* Clip / cull distances */
        resource.max_clip_distances = ctx->state.var.max_clip_distances;
        if (ctx->state.var.max_cull_distances) {
            resource.max_cull_distances = ctx->state.var.max_cull_distances;
        }
        if (ctx->state.var.max_combined_clip_and_cull_distances) {
            resource.max_combined_clip_and_cull_distances =
                ctx->state.var.max_combined_clip_and_cull_distances;
        }

        /* Image uniform limits */
        resource.max_image_samples = ctx->state.var.max_image_samples;
        resource.max_samples = ctx->state.var.max_samples;
        resource.max_vertex_image_uniforms = ctx->state.var.max_vertex_image_uniforms;
        resource.max_tess_control_image_uniforms = ctx->state.var.max_tess_control_image_uniforms;
        resource.max_tess_evaluation_image_uniforms = ctx->state.var.max_tess_evaluation_image_uniforms;
        resource.max_geometry_image_uniforms = ctx->state.var.max_geometry_image_uniforms;
        resource.max_fragment_image_uniforms = ctx->state.var.max_fragment_image_uniforms;
        resource.max_combined_image_uniforms = ctx->state.var.max_combined_image_uniforms;

        /* Draw buffers, vertex attribs, texture units, uniforms, varyings */
        resource.max_draw_buffers = ctx->state.var.max_draw_buffers;
        resource.max_vertex_attribs = ctx->state.max_vertex_attribs;
        resource.max_texture_image_units = ctx->state.var.max_texture_image_units;
        resource.max_vertex_texture_image_units = ctx->state.var.max_vertex_texture_image_units;
        resource.max_combined_texture_image_units = ctx->state.var.max_combined_texture_image_units;
        resource.max_fragment_uniform_components = ctx->state.var.max_fragment_uniform_components;
        resource.max_vertex_uniform_components = ctx->state.var.max_vertex_uniform_components;
        resource.max_varying_floats = ctx->state.var.max_varying_floats;
        resource.max_varying_components = ctx->state.var.max_varying_components;
        resource.max_vertex_uniform_vectors = ctx->state.var.max_vertex_uniform_vectors;
        resource.max_varying_vectors = ctx->state.var.max_varying_vectors;
        resource.max_fragment_uniform_vectors = ctx->state.var.max_fragment_uniform_vectors;
        resource.max_geometry_uniform_components = ctx->state.var.max_geometry_uniform_components;

        /* Atomic counters and buffers */
        resource.max_compute_atomic_counter_buffers = ctx->state.var.max_compute_atomic_counter_buffers;
        resource.max_vertex_atomic_counter_buffers = ctx->state.var.max_vertex_atomic_counter_buffers;
        resource.max_tess_control_atomic_counter_buffers = ctx->state.var.max_tess_control_atomic_counter_buffers;
        resource.max_tess_evaluation_atomic_counter_buffers = ctx->state.var.max_tess_evaluation_atomic_counter_buffers;
        resource.max_geometry_atomic_counter_buffers = ctx->state.var.max_geometry_atomic_counter_buffers;
        resource.max_fragment_atomic_counter_buffers = ctx->state.var.max_fragment_atomic_counter_buffers;
        resource.max_combined_atomic_counter_buffers = ctx->state.var.max_combined_atomic_counter_buffers;
        resource.max_compute_atomic_counters = ctx->state.var.max_compute_atomic_counters;
        resource.max_vertex_atomic_counters = ctx->state.var.max_vertex_atomic_counters;
        resource.max_tess_control_atomic_counters = ctx->state.var.max_tess_control_atomic_counters;
        resource.max_tess_evaluation_atomic_counters = ctx->state.var.max_tess_evaluation_atomic_counters;
        resource.max_geometry_atomic_counters = ctx->state.var.max_geometry_atomic_counters;
        resource.max_fragment_atomic_counters = ctx->state.var.max_fragment_atomic_counters;
        resource.max_combined_atomic_counters = ctx->state.var.max_combined_atomic_counters;

        /* Compute work group size */
        resource.max_compute_work_group_size_x = ctx->state.var.max_compute_work_group_size[0];
        resource.max_compute_work_group_size_y = ctx->state.var.max_compute_work_group_size[1];
        resource.max_compute_work_group_size_z = ctx->state.var.max_compute_work_group_size[2];
    }

    return &resource;
}

const char *getShaderTypeStr(GLuint type)
{
    static const char *types[] = {"VERTEX_SHADER", "FRAGMENT_SHADER",
        "GEOMETRY_SHADER", "TESS_CONTROL_SHADER", "TESS_EVALUATION_SHADER",
        "COMPUTE_SHADER", "MAX_SHADER_TYPES", NULL};

    if (type >= _MAX_SHADER_TYPES)
        return "UNKNOWN_SHADER";

    return types[type];
};

GLuint glShaderTypeToGLMType(GLuint type)
{
    switch(type) {
        case GL_VERTEX_SHADER: return _VERTEX_SHADER;
        case GL_FRAGMENT_SHADER: return _FRAGMENT_SHADER;
        case GL_GEOMETRY_SHADER: return _GEOMETRY_SHADER;
        case GL_TESS_CONTROL_SHADER: return _TESS_CONTROL_SHADER;
        case GL_TESS_EVALUATION_SHADER: return _TESS_EVALUATION_SHADER;
        case GL_COMPUTE_SHADER: return _COMPUTE_SHADER;
        default:
            // CRITICAL FIX: Handle unknown shader types gracefully instead of crashing
            fprintf(stderr, "MGL ERROR: Unknown shader type 0x%x, defaulting to vertex shader\n", type);
            return _VERTEX_SHADER;
    }
}

glslang_stage_t getGLSLStage(GLuint type)
{
    switch(type) {
        case GL_VERTEX_SHADER: return GLSLANG_STAGE_VERTEX;
        case GL_FRAGMENT_SHADER: return GLSLANG_STAGE_FRAGMENT;
        case GL_GEOMETRY_SHADER: return GLSLANG_STAGE_GEOMETRY;
        case GL_TESS_CONTROL_SHADER: return GLSLANG_STAGE_TESSCONTROL;
        case GL_TESS_EVALUATION_SHADER: return GLSLANG_STAGE_TESSEVALUATION;
        case GL_COMPUTE_SHADER: return GLSLANG_STAGE_COMPUTE;
        default:
            // CRITICAL FIX: Handle unknown shader types gracefully instead of crashing
            fprintf(stderr, "MGL ERROR: Unknown GLSL shader type 0x%x, defaulting to vertex\n", type);
            return GLSLANG_STAGE_VERTEX;
    }

    return 0;
}

void initGLSLInput(GLMContext ctx, GLuint type, const char *src, glslang_input_t *input, char **out_modified_src)
{
    /* out_modified_src receives the heap-allocated mutable source copy (if
     * one was created) so the caller can free it after glslang is done with
     * input->code.  NULL means input->code points at the caller's src buffer
     * and no extra free is needed. */
    if (out_modified_src) {
        *out_modified_src = NULL;
    }
    input->language = GLSLANG_SOURCE_GLSL;
    input->stage = getGLSLStage(type);
    input->client = GLSLANG_CLIENT_OPENGL;
    input->target_language = GLSLANG_TARGET_SPV;
    input->target_language_version = GLSLANG_TARGET_SPV_1_0;

    /* Detect and upgrade GLSL version from source
     * GLSL 1.40 (OpenGL 3.1) shaders from virglrenderer need upgrading to 3.30
     * for glslang's SPIR-V compatibility with desktop OpenGL
     *
     * Default to 330 (minimum for SPIR-V) instead of 460 to be more permissive
     */
    int glsl_version = 330; /* Default to GLSL 3.30 - minimum for SPIR-V */
    int original_version = 330;
    bool is_es_profile = false;
    const char *version_str = strstr(src, "#version");
    char profile_str[32] = {0};
    if (version_str) {
        int scanned_version;
        if (sscanf(version_str, "#version %d %31s", &scanned_version, profile_str) >= 1) {
            original_version = scanned_version;
            glsl_version = scanned_version;
            if (profile_str[0] != '\0' && strcmp(profile_str, "es") == 0) {
                is_es_profile = true;
            }
            if (!is_es_profile && glsl_version < 330) {
                glsl_version = 330;
            }
        }
    }

    /* Translate ES GLSL versions to desktop GLSL equivalents.
     * glslang's OpenGL client does not fully support ES profile shaders
     * with SPIR-V output, so we upgrade ES sources to the equivalent
     * desktop version and strip ES-only extension directives. */
    bool es_translated = false;
    if (is_es_profile) {
        es_translated = true;
        int desktop_version = 450;
        if (glsl_version >= 320) {
            desktop_version = 460;
        } else if (glsl_version >= 310) {
            desktop_version = 450;
        } else if (glsl_version >= 300) {
            desktop_version = 330;
        } else {
            desktop_version = 330;
        }
        glsl_version = desktop_version;
        is_es_profile = false;
    }

    /* Set client_version to match GLSL version for SPIR-V targeting
     * This prevents "forced to be (450, core)" error when using GLSL 330 shaders
     * Must be set AFTER version detection above
     *
     * Note: glslang only exposes GLSLANG_TARGET_OPENGL_450, so we use that
     * as the SPIR-V target for all modern GLSL versions
     */
    if (glsl_version < 330) {
        /* Legacy GLSL - still target 450 for SPIR-V but shader will be upgraded */
        input->client_version = GLSLANG_TARGET_OPENGL_450;
    } else if (glsl_version == 330) {
        /* GLSL 3.30 shaders - target OpenGL 3.30 for SPIR-V */
        input->client_version = 330;  /* Use numeric value directly */
    } else {
        /* GLSL 4.00+ - target OpenGL 4.50 for SPIR-V */
        input->client_version = GLSLANG_TARGET_OPENGL_450;
    }

    /* Build a mutable source copy for compatibility rewrites.
     * Allocated as a local — the caller frees it via out_modified_src once
     * glslang no longer needs input->code. */
    char *modified_src = NULL;
    size_t modified_src_size = 0;
    size_t src_len = strlen(src);
    modified_src_size = src_len + 32768;
    modified_src = (char *)malloc(modified_src_size);

    if (!modified_src) {
        fprintf(stderr, "[MGL] ERROR: Failed to allocate modified_src\n");
        input->code = src;
    } else {
        strcpy(modified_src, src);

        /* glslang omits the GL state uniform in SPIR-V mode. Preserve its
         * runtime semantics through an internal uniform supplied at binding. */
        if (mglHasGLSLIdentifier(modified_src, "gl_DepthRange") ||
            mglHasGLSLIdentifier(modified_src, "gl_DepthRangeParameters")) {
            mgl_replace_identifier(modified_src, modified_src_size, "gl_DepthRangeParameters",
                "mgl_DepthRangeParameters");
            mgl_replace_identifier(modified_src, modified_src_size, "gl_DepthRange",
                "mgl_DepthRangeParameters(mgl_DepthRange.x, mgl_DepthRange.y, mgl_DepthRange.z)");
            mgl_inject_after_version(modified_src, modified_src_size,
                "\nstruct mgl_DepthRangeParameters { float near; float far; float diff; };\n"
                "uniform vec3 mgl_DepthRange;\n", true);
        }

        if (original_version < glsl_version) {
            fprintf(stderr, "[MGL] Upgrading GLSL shader from version %d to %d%s\n",
                    original_version, glsl_version, is_es_profile ? " (es)" : "");

            /* Find and replace #version line */
            char *version_line = strstr(modified_src, "#version");
            if (!version_line) {
                fprintf(stderr, "[MGL] WARNING: #version not found in source\n");
            } else {
                char *newline = strchr(version_line, '\n');
                if (!newline) {
                    fprintf(stderr, "[MGL] WARNING: newline not found after #version\n");
                } else {
                    char version_buf[64];
                    snprintf(version_buf, sizeof(version_buf), "#version %d%s",
                             glsl_version, is_es_profile ? " es" : " core");
                    size_t old_len = (size_t)(newline - version_line);
                    size_t new_len = strlen(version_buf);

                    if (new_len <= old_len) {
                        memset(version_line, ' ', old_len);
                        memcpy(version_line, version_buf, new_len);
                    } else {
                        size_t rest_of_src = strlen(newline);
                        memmove(version_line + new_len, newline, rest_of_src + 1);
                        memcpy(version_line, version_buf, new_len);
                    }
                }
            }
        }

        /* Inject explicit UBO bindings for desktop GLSL sources that omit them.
         * Newer glslang/SPIR-V paths may require these at parse time. */
        if (mglPatchBlockBindings(modified_src, modified_src_size)) {
            mgl_upgrade_version_for_bindings(modified_src);
            mgl_ensure_420pack_extension(modified_src, modified_src_size);
        }
        mgl_downgrade_derivative_control_intrinsics(modified_src);
        mgl_replace_cull_distance_limits(ctx, modified_src, modified_src_size);

        /* GL_ARB_cull_distance is commented out in glslang's Versions.h,
         * so it is not recognized.  It is core in GLSL 4.50, so strip the
         * directive and upgrade the shader version to 4.50. */
        if (mgl_strip_extension(modified_src, "GL_ARB_cull_distance")) {
            mgl_upgrade_version_at_least(modified_src, 450);
            if (glsl_version < 450) {
                glsl_version = 450;
            }
            input->client_version = GLSLANG_TARGET_OPENGL_450;
            /* Shaders may guard against the extension being absent with
             * #ifndef GL_ARB_cull_distance / #error / #endif.  Since we
             * stripped the #extension directive, the macro is no longer
             * defined and the #error would fire.  glslang reserves names
             * beginning with "GL_" so we cannot #define it ourselves.
             * Instead, neutralise the #ifndef so the guard never triggers. */
            mgl_neutralise_ifndef(modified_src, "GL_ARB_cull_distance");
        }

        /* Metal does not support gl_CullDistance as a built-in.  SPIRV-Cross
         * generates incorrect Metal code for gl_CullDistance arrays (it
         * flattens them into individual members but still references the
         * array form).  Replace gl_CullDistance with a regular user-defined
         * output/inout variable so SPIRV-Cross treats it as a normal
         * varying instead of a built-in.  Cull distance functionality will
         * not actually cull primitives, but the shader will compile and
         * clip distance tests will work correctly.
         *
         * Skip the replacement for shaders that explicitly redeclare the
         * gl_PerVertex block (tessellation/geometry passthrough shaders).
         * In those blocks, gl_CullDistance is a built-in member and cannot
         * be renamed to a user-defined name without causing "block
         * redeclaration has extra members" errors. */
        if (modified_src && mglHasGLSLIdentifier(modified_src, "gl_CullDistance") &&
            !mglHasGLSLIdentifier(modified_src, "gl_PerVertex")) {
            mgl_replace_identifier(modified_src, modified_src_size, "gl_CullDistance", "mgl_CullDistance");

            /* gl_CullDistance is a built-in in GLSL, implicitly declared.
             * After renaming to mgl_CullDistance it's a user-defined
             * variable that must be explicitly declared.  If the shader
             * didn't redeclare gl_CullDistance (relying on the implicit
             * built-in declaration), inject the missing declaration. */
            if (mglHasGLSLIdentifier(modified_src, "mgl_CullDistance") &&
                !strstr(modified_src, "float mgl_CullDistance[")) {
                const char *decl = (type == GL_VERTEX_SHADER)
                    ? "out float mgl_CullDistance[8];\n"
                    : "in float mgl_CullDistance[8];\n";
                mgl_inject_after_version(modified_src, modified_src_size, decl, true);
            }
        }

        /* When translating ES shaders to desktop GLSL, strip ES-only
         * extension directives that are already built-in in desktop GLSL. */
        if (es_translated) {
            static const char *es_extensions[] = {
                "GL_OES_sample_variables",
                "GL_OES_shader_image_atomic",
                "GL_OES_texture_buffer",
                "GL_OES_geometry_shader",
                "GL_OES_gpu_shader5",
                "GL_OES_texture_storage_multisample_2d_array",
                "GL_OES_shader_storage_multisample_2d_array",
                "GL_OES_EGL_image_external",
                "GL_OES_EGL_image_external_essl3",
                "GL_OES_standard_derivatives",
                "GL_OES_texture_3D",
                "GL_EXT_shader_io_blocks",
                "GL_EXT_geometry_shader",
                "GL_EXT_gpu_shader5",
                "GL_EXT_texture_buffer",
                "GL_EXT_primitive_bounding_box",
                "GL_EXT_blend_minmax",
                "GL_ANDROID_extension_pack_es31a",
                "GL_NV_shader_noperspective_interpolation",
                NULL
            };
            for (int i = 0; es_extensions[i]; i++) {
                if (mgl_strip_extension(modified_src, es_extensions[i])) {
                    /* After stripping the #extension directive the macro is
                     * no longer defined, so any `#ifndef` / `#if !` guard
                     * that tests for the extension would take the wrong
                     * branch and surface a deliberately-broken #error.
                     * Neutralise both guard forms, exactly as the
                     * GL_ARB_cull_distance path does. */
                    mgl_neutralise_ifndef(modified_src, es_extensions[i]);
                    mgl_neutralise_if_not(modified_src, es_extensions[i]);
                }
            }
        }

        if (!is_es_profile && strstr(modified_src, "#version 420") != NULL && glsl_version < 420) {
            glsl_version = 420;
        }

        input->code = modified_src;
        if (out_modified_src) {
            *out_modified_src = modified_src;
        }
    }

    input->default_version = glsl_version;
    input->default_profile = is_es_profile ? GLSLANG_ES_PROFILE : GLSLANG_CORE_PROFILE;
    /* Use relaxed OpenGL-style validation at shader compile stage.
     * Program-level link/map_io will assign/validate resource interfaces.
     * This avoids forcing explicit layout(binding=...) in vanilla MC GLSL 330.
     */
    input->messages = GLSLANG_MSG_RELAXED_ERRORS_BIT;
    input->resource = mgl_glslang_resource(ctx);

    input->force_default_version_and_profile = 0;
}

Shader *newShader(GLMContext ctx, GLenum type, GLuint shader)
{
    Shader *ptr;
    char shader_type_name[128];

    ptr = (Shader *)malloc(sizeof(Shader));
    // CRITICAL SECURITY FIX: Check malloc result instead of using assert()
    if (!ptr) {
        fprintf(stderr, "MGL SECURITY ERROR: Failed to allocate memory for shader\n");
        STATE(error) = GL_OUT_OF_MEMORY;
        return NULL;
    }

    bzero(ptr, sizeof(Shader));

    ptr->name = shader;
    ptr->type = type;
    ptr->glm_type = glShaderTypeToGLMType(type);

    snprintf(shader_type_name, sizeof(shader_type_name), "%s_%d", getShaderTypeStr(ptr->glm_type), shader);
    ptr->mtl_shader_type_name = strdup(shader_type_name);
    /* If strdup fails (OOM), ptr->mtl_shader_type_name stays NULL.  This is
     * safe: the field is only ever passed to free() in the shader teardown
     * path and is never dereferenced, so a NULL value is a harmless no-op. */

    return ptr;
}

Shader *getShader(GLMContext ctx, GLenum type, GLuint shader)
{
    Shader *ptr;

    ptr = (Shader *)searchHashTable(&STATE(shader_table), shader);

    if (!ptr)
    {
        ptr = newShader(ctx, type, shader);

        insertHashElement(&STATE(shader_table), shader, ptr);
    }

    return ptr;
}

int isShader(GLMContext ctx, GLuint shader)
{
    Shader *ptr;

    ptr = (Shader *)searchHashTable(&STATE(shader_table), shader);

    if (ptr && !ptr->delete_status)
        return 1;

    return 0;
}

Shader *findShader(GLMContext ctx, GLuint shader)
{
    Shader *ptr;

    ptr = (Shader *)searchHashTable(&STATE(shader_table), shader);

    return ptr;
}

GLuint mglCreateShader(GLMContext ctx, GLenum type)
{
    GLuint shader;

    switch(type)
    {
        case GL_VERTEX_SHADER:
        case GL_FRAGMENT_SHADER:
        case GL_GEOMETRY_SHADER:
        case GL_COMPUTE_SHADER:
        case GL_TESS_CONTROL_SHADER:
        case GL_TESS_EVALUATION_SHADER:
            break;

        default:
            ERROR_RETURN(GL_INVALID_ENUM);
    }

    shader = getNewName(&STATE(shader_table));

    getShader(ctx, type, shader);

    return shader;
}

void mglFreeShader(GLMContext ctx, Shader *ptr)
{
    if (ptr->compiled_glsl_shader)
    {
        glslang_shader_delete(ptr->compiled_glsl_shader);
    }

    mglSafeReleaseMetalObj((void **)&ptr->mtl_data.function);
    mglSafeReleaseMetalObj((void **)&ptr->mtl_data.library);
    mglSafeReleaseMetalObj((void **)&ptr->mtl_data.zero_to_one_function);
    mglSafeReleaseMetalObj((void **)&ptr->mtl_data.zero_to_one_library);
    mglSafeReleaseMetalObj((void **)&ptr->mtl_data.upper_left_function);
    mglSafeReleaseMetalObj((void **)&ptr->mtl_data.upper_left_library);
    mglSafeReleaseMetalObj((void **)&ptr->mtl_data.upper_left_zero_to_one_function);
    mglSafeReleaseMetalObj((void **)&ptr->mtl_data.upper_left_zero_to_one_library);

    free((void *)ptr->mtl_shader_type_name);
    free((void *)ptr->src);
    if (ptr->log) free(ptr->log);

    free(ptr);
}

void mglDeleteShader(GLMContext ctx, GLuint shader)
{
    Shader *ptr;

    /* OpenGL spec: A value of 0 for shader will be silently ignored. */
    if (shader == 0) {
        return;
    }

    ptr = findShader(ctx, shader);

    ERROR_CHECK_RETURN(ptr, GL_INVALID_VALUE);

    ptr->delete_status = GL_TRUE;

    if (ptr->refcount == 0)
    {
        deleteHashElement(&STATE(shader_table), shader);
        mglFreeShader(ctx, ptr);
    }
}

GLboolean mglIsShader(GLMContext ctx, GLuint shader)
{
    return isShader(ctx, shader);
}

void mglShaderSource(GLMContext ctx, GLuint shader, GLsizei count, const GLchar *const*string, const GLint *length)
{
    size_t len;
    GLchar *src;
    Shader *ptr;

    ERROR_CHECK_RETURN(shader != 0, GL_INVALID_VALUE);
    ERROR_CHECK_RETURN(count >= 0, GL_INVALID_VALUE);

    ptr = findShader(ctx, shader);

    ERROR_CHECK_RETURN(ptr, GL_INVALID_VALUE);

    if (count>1)
    {
        // compute storage requirement
        len = 0;
        if (!length) {
            for(int i=0; i<count; i++)
            {
                len += strlen(string[i]);
            }
        }
        else {
            for(int i=0; i<count; i++)
            {
                len += length[i];
            }
        }   
        ERROR_CHECK_RETURN(len, GL_INVALID_VALUE);

        // allocate storage
        src = (GLchar *)malloc(len+1); // +1 for NULL
        ERROR_CHECK_RETURN(src, GL_OUT_OF_MEMORY);

        if (!length) {        
            // string[i] are null-terminated
            *src = 0;
            for(int i=0; i<count; ++i)
            {
                strlcat(src, string[i], len+1);
            }
            if (strlen(src) != (size_t)len) {
                fprintf(stderr,
                        "MGL WARNING: shader source length mismatch expected=%zu actual=%zu\n",
                        (size_t)len,
                        strlen(src));
            }
        } else {
            // CRITICAL SECURITY FIX: Prevent buffer overflow in shader source concatenation
            // string[i] may not be null-terminated - we must validate bounds carefully
            size_t cum_len = 0;
            for(int i=0; i<count; ++i)
            {
                // CRITICAL: Check if adding this string would exceed buffer bounds
                if (cum_len + length[i] > (size_t)len) {
                    // SECURITY: Truncate safely instead of overflowing buffer
                    fprintf(stderr, "MGL SECURITY ERROR: Shader source concatenation would overflow buffer, truncating safely\n");
                    // Copy only what fits
                    size_t safe_copy_len = ((size_t)len > cum_len) ? ((size_t)len - cum_len) : 0;
                    if (safe_copy_len > 0) {
                        strncpy(&src[cum_len], string[i], safe_copy_len);
                    }
                    cum_len = len; // Force termination at end
                    break;
                }

                // CRITICAL: Validate source pointer and length before copy
                if (!string[i]) {
                    fprintf(stderr, "MGL SECURITY ERROR: NULL string pointer in shader source concatenation\n");
                    continue; // Skip this string
                }

                strncpy(&src[cum_len], string[i], length[i]);
                cum_len += length[i];
            }
            // CRITICAL: Ensure null termination regardless of truncation
            src[cum_len < (size_t)len ? cum_len : (size_t)len] = '\0';
        }
    }
    else
    {
        ERROR_CHECK_RETURN(string, GL_INVALID_VALUE);

        src = strdup(*string);
        if (!src) {
            mglDispatchError(ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
            return;
        }
        len = strlen(src);

        ERROR_CHECK_RETURN(len, GL_INVALID_VALUE);
    }

    ptr->src_len = len;
    ptr->src = src;
    ptr->dirty_bits |= DIRTY_SHADER;
}

void mglCompileShader(GLMContext ctx, GLuint shader)
{
    Shader *ptr;
    glslang_input_t glsl_input;
    glslang_shader_t *glsl_shader;
    int err;

    ERROR_CHECK_RETURN(shader != 0, GL_INVALID_VALUE);

    ptr = findShader(ctx, shader);

    ERROR_CHECK_RETURN(ptr, GL_INVALID_OPERATION);

    char *modified_src = NULL;  /* freed on every exit path */
    initGLSLInput(ctx, ptr->type, ptr->src, &glsl_input, &modified_src);

    glsl_shader = glslang_shader_create(&glsl_input);
    if (glsl_shader == NULL)
    {
        // CRITICAL FIX: Handle shader creation failure gracefully instead of crashing
        fprintf(stderr, "MGL ERROR: Failed to create GLSL shader for type 0x%x\n", ptr->type);

        // Set error state for the shader - only set log message
        if (!ptr->log) {
            char *msg = strdup("GLSL shader creation failed - insufficient memory or unsupported shader type");
            if (msg) {
                ptr->log = msg;
            }
            /* If strdup also fails, ptr->log stays NULL — callers tolerate it. */
        }
        free(modified_src);
        return;
    }
    if (ptr->log)
    {
        free(ptr->log);
        ptr->log = NULL;
    }

    /* Use OpenGL semantics (not Vulkan rules) and auto-map bindings/locations
     * so Minecraft GLSL 330 shaders without explicit layout(binding=...) work.
     */
    /* IMPORTANT: do not auto-map bindings per-shader here.
     * Per-shader auto binding assignment can diverge between VS/FS and then fail
     * at program link with "Layout binding qualifier must match".
     * We resolve bindings/locations at program level via glslang_program_map_io().
     */
    int options = GLSLANG_SHADER_AUTO_MAP_LOCATIONS;

    /* Detect if this is a legacy GLSL shader that needs location auto-assignment */
    int shader_version = 330; /* Default */
    const char *version_str = strstr(ptr->src, "#version");
    if (version_str) {
        sscanf(version_str, "#version %d", &shader_version);
    }

    if (shader_version < 330) {
        fprintf(stderr, "[MGL] Enabling compatibility mode for legacy GLSL %d shader\n", shader_version);
    }
    glslang_shader_set_options(glsl_shader, options);

    err = glslang_shader_preprocess(glsl_shader, &glsl_input);
    if (!err)
    {
        // PROPER FIX: Enhanced error logging with proper formatting
        const char *preprocessed = glslang_shader_get_preprocessed_code(glsl_shader);
        const char *info_log = glslang_shader_get_info_log(glsl_shader);
        const char *debug_log = glslang_shader_get_info_debug_log(glsl_shader);

        fprintf(stderr, "MGL SHADER ERROR: glslang_shader_preprocess failed with error: %d\n", err);
        fprintf(stderr, "MGL SHADER ERROR: Shader type: %s\n", getShaderTypeStr(ptr->glm_type));
        fprintf(stderr, "MGL SHADER ERROR: Preprocessed code:\n%s\n", preprocessed ? preprocessed : "(null)");
        fprintf(stderr, "MGL SHADER ERROR: Info log:\n%s\n", info_log ? info_log : "(null)");
        fprintf(stderr, "MGL SHADER ERROR: Debug log:\n%s\n", debug_log ? debug_log : "(null)");

        size_t len;
        const char *preprocessed_log = preprocessed ? preprocessed : "";
        const char *info_log_safe = info_log ? info_log : "";
        const char *debug_log_safe = debug_log ? debug_log : "";

        len = 1024;
        len += strlen(preprocessed_log);
        len += strlen(info_log_safe);
        len += strlen(debug_log_safe);

        ptr->log = (char *)malloc(len);
        if (ptr->log) {
            ptr->log[0] = 0;
            snprintf(ptr->log, len,
                    "glslang_shader_preprocess failed err: %d\n"
                    "glslang_shader_get_preprocessed_code:\n%s\n"
                    "glslang_shader_get_info_log:%s\n"
                    "glslang_shader_get_info_debug_log:\n%s\n",
                    err,
                    preprocessed_log,
                    info_log_safe,
                    debug_log_safe);
        } else {
            char *fallback = strdup("glslang_shader_preprocess failed and log allocation failed");
            if (fallback) {
                ptr->log = fallback;
            }
            /* If strdup also fails, ptr->log stays NULL — callers must tolerate that. */
        }

        free(modified_src);
        return;
    }

    err = glslang_shader_parse(glsl_shader, &glsl_input);
    if (!err)
    {
        // PROPER FIX: Enhanced parse error logging
        const char *preprocessed = glslang_shader_get_preprocessed_code(glsl_shader);
        const char *info_log = glslang_shader_get_info_log(glsl_shader);
        const char *debug_log = glslang_shader_get_info_debug_log(glsl_shader);

        fprintf(stderr, "MGL SHADER ERROR: glslang_shader_parse failed with error: %d\n", err);
        fprintf(stderr, "MGL SHADER ERROR: Shader type: %s\n", getShaderTypeStr(ptr->glm_type));
        fprintf(stderr, "MGL SHADER ERROR: Preprocessed code:\n%s\n", preprocessed ? preprocessed : "(null)");
        fprintf(stderr, "MGL SHADER ERROR: Info log:\n%s\n", info_log ? info_log : "(null)");
        fprintf(stderr, "MGL SHADER ERROR: Debug log:\n%s\n", debug_log ? debug_log : "(null)");

        size_t len;
        const char *preprocessed_log = preprocessed ? preprocessed : "";
        const char *info_log_safe = info_log ? info_log : "";
        const char *debug_log_safe = debug_log ? debug_log : "";

        len = 1024;
        len += strlen(preprocessed_log);
        len += strlen(info_log_safe);
        len += strlen(debug_log_safe);

        ptr->log = (char *)malloc(len);
        if (ptr->log) {
            ptr->log[0] = 0;
            snprintf(ptr->log, len,
                    "glslang_shader_parse failed err: %d\n"
                    "glslang_shader_get_preprocessed_code:\n%s\n"
                    "glslang_shader_get_info_log:%s\n"
                    "glslang_shader_get_info_debug_log:\n%s\n",
                    err,
                    preprocessed_log,
                    info_log_safe,
                    debug_log_safe);
        } else {
            char *fallback = strdup("glslang_shader_parse failed and log allocation failed");
            if (fallback) {
                ptr->log = fallback;
            }
            /* If strdup also fails, ptr->log stays NULL — callers must tolerate that. */
        }

        free(modified_src);
        return;
    }

    if (ptr->compiled_glsl_shader) {
        ptr->dirty_bits |= DIRTY_SHADER;
    }

    ptr->compiled_glsl_shader = glsl_shader;
    free(modified_src);
}

void mglGetShaderiv(GLMContext ctx, GLuint shader, GLenum pname, GLint *params)
{
    Shader *ptr;

    ptr = findShader(ctx, shader);

    ERROR_CHECK_RETURN(ptr, GL_INVALID_VALUE);

    switch(pname)
    {
        case GL_SHADER_TYPE:
            switch(ptr->glm_type)
            {
                case _VERTEX_SHADER: *params = GL_VERTEX_SHADER; break;
                case _FRAGMENT_SHADER: *params = GL_FRAGMENT_SHADER; break;
                case _GEOMETRY_SHADER: *params = GL_GEOMETRY_SHADER; break;
                case _COMPUTE_SHADER: *params = GL_COMPUTE_SHADER; break;
                case _TESS_CONTROL_SHADER: *params = GL_TESS_CONTROL_SHADER; break;
                case _TESS_EVALUATION_SHADER: *params = GL_TESS_EVALUATION_SHADER; break;
                default:
                    // CRITICAL FIX: Handle unknown shader types gracefully instead of crashing
                    fprintf(stderr, "MGL ERROR: Unknown internal shader type %d, defaulting to vertex\n", ptr->glm_type);
                    *params = GL_VERTEX_SHADER;
            }
            break;

        case GL_DELETE_STATUS:
            *params = GL_FALSE;
            break;

        case GL_COMPILE_STATUS:
            if (ptr->log)
            {
                *params = GL_FALSE;
            }
            else
            {
                *params = GL_TRUE;
            }
            break;

        case GL_INFO_LOG_LENGTH:
            *params = ptr->log ? (GLint)strlen(ptr->log) : 0;
            break;

        case GL_SHADER_SOURCE_LENGTH:
            *params = (GLint)ptr->src_len;
            break;

        case GL_COMPLETION_STATUS_KHR: /* GL_ARB/KHR_parallel_shader_compile */
            /* MGL compiles shaders synchronously, so every shader is always
             * complete by the time this query is issued. */
            *params = GL_TRUE;
            break;

        default:
            ERROR_RETURN(GL_INVALID_ENUM);
            break;
    }
}

void mglGetShaderInfoLog(GLMContext ctx, GLuint shader, GLsizei bufSize, GLsizei *length, GLchar *infoLog)
{
    Shader *ptr;

    ptr = findShader(ctx, shader);

    ERROR_CHECK_RETURN(ptr, GL_INVALID_VALUE);

    if (ptr->log)
    {
        if (length)
        {
            *length = (GLsizei)strlen(ptr->log);
        }

        if (infoLog)
        {
            if (bufSize >= strlen(ptr->log))
            {
                memcpy(infoLog, ptr->log, strlen(ptr->log));
            }
        }
    }
}

void mglGetShaderSource(GLMContext ctx, GLuint shader, GLsizei bufSize, GLsizei *length, GLchar *source)
{
    Shader *ptr;

    ptr = findShader(ctx, shader);

    ERROR_CHECK_RETURN(ptr, GL_INVALID_VALUE);

    if (ptr->src)
    {
        if (length)
        {
            *length = (GLsizei)ptr->src_len;
        }

        if (source)
        {
            if (bufSize >= (GLsizei)ptr->src_len)
            {
                memcpy(source, ptr->src, ptr->src_len);
            }
        }
    }

}
