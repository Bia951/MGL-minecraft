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
#include <ctype.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool mglMSLIdentifierChar(char c)
{
    return (c == '_') ||
           (c >= '0' && c <= '9') ||
           (c >= 'A' && c <= 'Z') ||
           (c >= 'a' && c <= 'z');
}
GLboolean mglSegmentContainsIdentifier(const char *segment,
                                       size_t segment_len,
                                       const char *name)
{
    if (!segment || !name) {
        return GL_FALSE;
    }

    size_t name_len = strlen(name);
    if (name_len == 0 || name_len > segment_len) {
        return GL_FALSE;
    }

    const char *end = segment + segment_len;
    for (const char *cursor = segment; cursor <= end - name_len; cursor++) {
        if (memcmp(cursor, name, name_len) != 0) {
            continue;
        }

        char before = (cursor == segment) ? '\0' : cursor[-1];
        char after = (cursor + name_len == end) ? '\0' : cursor[name_len];
        if (!mglMSLIdentifierChar(before) && !mglMSLIdentifierChar(after)) {
            return GL_TRUE;
        }
    }

    return GL_FALSE;
}

GLboolean mglFindMSLIdentifierBefore(const char *start,
                                     const char *pos,
                                     char *out,
                                     size_t out_size)
{
    if (!start || !pos || !out || out_size == 0) {
        return GL_FALSE;
    }

    const char *p = pos;
    while (p > start && isspace((unsigned char)p[-1])) {
        p--;
    }
    const char *name_end = p;
    while (p > start &&
           (isalnum((unsigned char)p[-1]) || p[-1] == '_')) {
        p--;
    }

    size_t len = (size_t)(name_end - p);
    if (len == 0 || len >= out_size) {
        return GL_FALSE;
    }

    memcpy(out, p, len);
    out[len] = '\0';
    return GL_TRUE;
}

// SPIRV-Cross can introduce a texture parameter named "sampler" even
// after user resources have been renamed in the IR. Check only candidates
// ending in "> sampler", leaving Metal sampler types and other templates alone.
static bool textureParameter(const char *src, const char *close, const char *after)
{
    if (*after != ',' && *after != ')' && strncmp(after, " [[", 3)) return false;
    static const char *const scalars[] = { "<float", "<uint", "<int" };
    static const char *const types[] = {
        "texture1d", "texture1d_array", "texture_buffer", "texture3d",
        "texture2d", "texture2d_array", "texture2d_ms", "texture2d_ms_array",
        "texturecube", "texturecube_array", "depthcube", "depthcube_array",
        "depth2d", "depth2d_array", "depth2d_ms", "depth2d_ms_array"
    };
    for (size_t i = 0; i < sizeof(scalars) / sizeof(*scalars); i++) {
        size_t len = strlen(scalars[i]);
        if ((size_t)(close - src) < len || memcmp(close - len, scalars[i], len)) continue;
        char type[32];
        if (!mglFindMSLIdentifierBefore(src, close - len, type, sizeof(type))) return false;
        for (size_t j = 0; j < sizeof(types) / sizeof(*types); j++)
            if (!strcmp(type, types[j])) return true;
        break;
    }
    return false;
}

typedef enum {
    MATCH_LITERAL,
    MATCH_TEXTURE_PARAMETER,
    MATCH_IDENTIFIER,
    MATCH_METHOD_RECEIVER,
} MatchKind;

static const char *nextMatch(const char *src, const char *cursor, const char *from,
                             size_t length, MatchKind kind)
{
    while ((cursor = strstr(cursor, from)) != NULL) {
        if (kind == MATCH_LITERAL) return cursor;
        if (kind == MATCH_TEXTURE_PARAMETER && textureParameter(src, cursor, cursor + length))
            return cursor;
        char before = cursor == src ? '\0' : cursor[-1];
        char after = cursor[length];
        if (!mglMSLIdentifierChar(before)) {
            if (kind == MATCH_IDENTIFIER && !mglMSLIdentifierChar(after)) return cursor;
            if (kind == MATCH_METHOD_RECEIVER && before != '.' && after == '.') return cursor;
        }
        cursor += length;
    }
    return NULL;
}

// Count and copy with the same non-overlapping match rules. Keep the original
// alive until copying finishes, since the replacement can point into it.
enum { PATCH_ERROR = -1, UNCHANGED = 0, REPLACED = 1 };
static int replaceMatches(char **msl, const char *from, const char *to,
                          MatchKind kind)
{
    if (!msl || !*msl || !from || !*from || !to || !strcmp(from, to)) return UNCHANGED;
    const char *src = *msl;
    size_t length = strlen(from);
    const char *first = nextMatch(src, src, from, length, kind);
    if (!first) return UNCHANGED;

    size_t count = 0;
    const char *match = first;
    do {
        count++;
        match = nextMatch(src, match + length, from, length, kind);
    } while (match);

    // Each match consumes length bytes, so count * length fits within src.
    size_t remaining = strlen(src) - count * length;
    size_t replacement = strlen(to);
    if (replacement > (SIZE_MAX - remaining - 1) / count) {
        fprintf(stderr, "MGL MSL PATCH FAIL: size overflow replacing '%s'\n", from);
        return PATCH_ERROR;
    }
    char *out = malloc(remaining + count * replacement + 1);
    if (!out) {
        fprintf(stderr, "MGL MSL PATCH FAIL: allocation failed replacing '%s'\n", from);
        return PATCH_ERROR;
    }

    const char *cursor = src;
    char *dst = out;
    match = first;
    do {
        size_t prefix = (size_t)(match - cursor);
        memcpy(dst, cursor, prefix);
        dst += prefix;
        memcpy(dst, to, replacement);
        dst += replacement;
        cursor = match + length;
        match = nextMatch(src, cursor, from, length, kind);
    } while (match);
    strcpy(dst, cursor);
    free(*msl);
    *msl = out;
    return REPLACED;
}

void replace_all_substr(char **msl, const char *from, const char *to)
{
    replaceMatches(msl, from, to, MATCH_LITERAL);
}

GLboolean mglReplaceMSLIdentifier(char **msl, const char *from, const char *to)
{
    return replaceMatches(msl, from, to, MATCH_IDENTIFIER) == REPLACED;
}

GLboolean mglInsertStringAt(char **pstr, const char *position, const char *insertion)
{
    if (!pstr || !*pstr || !position || !insertion ||
        position < *pstr || position > *pstr + strlen(*pstr)) {
        return GL_FALSE;
    }

    size_t source_len = strlen(*pstr);
    size_t insertion_len = strlen(insertion);
    if (insertion_len > SIZE_MAX - source_len - 1) return GL_FALSE;
    size_t prefix_len = (size_t)(position - *pstr);
    char *out = (char *)malloc(source_len + insertion_len + 1u);
    if (!out) {
        return GL_FALSE;
    }

    memcpy(out, *pstr, prefix_len);
    memcpy(out + prefix_len, insertion, insertion_len);
    memcpy(out + prefix_len + insertion_len,
           *pstr + prefix_len,
           source_len - prefix_len + 1u);
    free(*pstr);
    *pstr = out;
    return GL_TRUE;
}

// Only a generated pointer declaration (*name[]) needs this Metal workaround.
// A packed uniform or a field with the same spelling still uses ordinary dots.
static GLboolean patchStructArray(char **msl, const SpirvResource *resource)
{
    const char *src = *msl;
    size_t size = strlen(src), length = strlen(resource->name);
    const char *end = src + size, *p = src;
    char *out = NULL;
    size_t count = 0;
    unsigned depth = 0, declarationDepth = UINT_MAX;
    char previous = 0;
    while ((p = mglSkipGLSLSpaceAndComments(p, end)) < end) {
        if (*p == '"') {
            ++p;
            while (p < end && *p != '"') {
                if (*p == '\\' && p + 1 < end) ++p;
                ++p;
            }
            if (p < end) ++p;
            previous = 0;
            continue;
        }
        if (!mglMSLIdentifierChar(*p)) {
            if (*p == '{') ++depth;
            if (*p == '}' && depth) {
                if (depth == declarationDepth) declarationDepth = UINT_MAX;
                --depth;
            }
            if (p[0] == '-' && p[1] == '>') {
                previous = '.';
                p += 2;
            } else {
                previous = *p++;
            }
            continue;
        }
        const char *word = p++;
        while (mglMSLIdentifierChar(*p)) ++p;
        size_t n = (size_t)(p - word);
        char before = previous;
        previous = 0;
        if (n != length || memcmp(word, resource->name, n) || *p != '[') continue;
        if (before == '*' && p[1] == ']') declarationDepth = depth;
        if (declarationDepth == UINT_MAX || before == '.' || p[1] == ']') continue;

        const char *indexStart = mglSkipGLSLSpaceAndComments(p + 1, end);
        if (isdigit((unsigned char)*indexStart)) {
            char *literalEnd;
            unsigned long index = strtoul(indexStart, &literalEnd, 10);
            if (*literalEnd == 'u' || *literalEnd == 'U') ++literalEnd;
            if (*mglSkipGLSLSpaceAndComments(literalEnd, end) == ']' &&
                index >= (unsigned long)resource->gl_array_size) continue;
        }

        size_t brackets = 1;
        const char *tail = indexStart;
        while ((tail = mglSkipGLSLSpaceAndComments(tail, end)) < end) {
            if (*tail == '[') ++brackets;
            if (*tail == ']' && --brackets == 0) break;
            ++tail;
        }
        if (tail == end || tail[1] != '.') continue;

        if (!out) {
            // Each access consumes its own name, two brackets, and dot.
            if (size > SIZE_MAX - size / 4 - 1) return GL_FALSE;
            out = calloc(size + size / 4 + 1, 1);
            if (!out) return GL_FALSE;
        }
        // Record the dot without consuming the index, which can itself access
        // this array. Each marked dot is associated with one opening bracket.
        out[tail + 1 - src] = 1;
        ++count;
    }
    if (out) {
        // Copy backward so expanded text only overwrites marks already read.
        char *dst = out + size + count;
        *dst = '\0';
        for (size_t i = size; i-- > 0;) {
            if (out[i]) {
                *--dst = '>';
                *--dst = '-';
            } else {
                *--dst = src[i];
            }
        }
        free(*msl);
        *msl = out;
    }
    return GL_TRUE;
}

GLboolean mglPatchFixPlainStructPointerArray(MSLPatchContext *ctx, char **msl)
{
    if (!ctx || !ctx->program || ctx->stage < 0 || ctx->stage >= _MAX_SHADER_TYPES ||
        !msl || !*msl) return GL_FALSE;
    const SpirvResourceList *resources =
        &ctx->program->spirv_resources_list[ctx->stage][SPVC_RESOURCE_TYPE_UNIFORM_CONSTANT];
    for (GLuint i = 0; resources->list && i < resources->count; i++) {
        const SpirvResource *res = &resources->list[i];
        if (!res->name || !*res->name || !res->ubo_members || res->gl_array_size <= 1) continue;
        if (!strstr(*msl, "[]")) break;
        if (!patchStructArray(msl, res)) return GL_FALSE;
    }
    return GL_TRUE;
}

GLboolean mglPatchFixSamplerShadowing(MSLPatchContext *ctx, char **msl)
{
    (void)ctx;
    int result = replaceMatches(msl, "> sampler", "> sourceTex", MATCH_TEXTURE_PARAMETER);
    if (result != REPLACED) return result == UNCHANGED;

    // Rename the paired sampler, texture method calls and forwarded arguments.
    // Report allocation failures so the patch pipeline restores its snapshot.
    return replaceMatches(msl, "samplerSmplr", "sourceSmplr", MATCH_IDENTIFIER) != PATCH_ERROR &&
           replaceMatches(msl, "sampler", "sourceTex", MATCH_METHOD_RECEIVER) != PATCH_ERROR &&
           replaceMatches(msl, "(sampler, ", "(sourceTex, ", MATCH_LITERAL) != PATCH_ERROR &&
           replaceMatches(msl, ", sampler, ", ", sourceTex, ", MATCH_LITERAL) != PATCH_ERROR &&
           replaceMatches(msl, "(sampler)", "(sourceTex)", MATCH_LITERAL) != PATCH_ERROR &&
           replaceMatches(msl, ", sampler)", ", sourceTex)", MATCH_LITERAL) != PATCH_ERROR;
}
