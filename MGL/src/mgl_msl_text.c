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
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

bool mglMSLIdentifierChar(char c)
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

typedef enum {
    MATCH_LITERAL,
    MATCH_IDENTIFIER,
    MATCH_BEFORE_CHAR,
} MatchKind;

static const char *nextMatch(const char *src, const char *cursor, const char *from,
                             size_t length, MatchKind kind, char required)
{
    while ((cursor = strstr(cursor, from))) {
        if (kind == MATCH_LITERAL) return cursor;
        char before = cursor == src ? '\0' : cursor[-1];
        char after = cursor[length];
        if (!mglMSLIdentifierChar(before)) {
            if (kind == MATCH_IDENTIFIER && !mglMSLIdentifierChar(after)) return cursor;
            if (kind == MATCH_BEFORE_CHAR && before != '.' && after == required) return cursor;
        }
        cursor += length;
    }
    return NULL;
}

// Count and copy with the same non-overlapping match rules. Keep the original
// alive until copying finishes, since the replacement can point into it.
static GLboolean replaceMatches(char **msl, const char *from, const char *to,
                                MatchKind kind, char required)
{
    if (!msl || !*msl || !from || !*from || !to || !strcmp(from, to)) return GL_FALSE;
    const char *src = *msl;
    size_t length = strlen(from);
    const char *first = nextMatch(src, src, from, length, kind, required);
    if (!first) return GL_FALSE;

    size_t count = 0;
    const char *match = first;
    do {
        count++;
        match = nextMatch(src, match + length, from, length, kind, required);
    } while (match);

    // Each match consumes length bytes, so count * length fits within src.
    size_t remaining = strlen(src) - count * length;
    size_t replacement = strlen(to);
    if (replacement > (SIZE_MAX - remaining - 1) / count) {
        fprintf(stderr, "MGL MSL PATCH FAIL: size overflow replacing '%s'\n", from);
        return GL_FALSE;
    }
    char *out = malloc(remaining + count * replacement + 1);
    if (!out) {
        fprintf(stderr, "MGL MSL PATCH FAIL: allocation failed replacing '%s'\n", from);
        return GL_FALSE;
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
        match = nextMatch(src, cursor, from, length, kind, required);
    } while (match);
    strcpy(dst, cursor);
    free(*msl);
    *msl = out;
    return GL_TRUE;
}

void replace_all_substr(char **msl, const char *from, const char *to)
{
    replaceMatches(msl, from, to, MATCH_LITERAL, 0);
}

GLboolean mglReplaceMSLIdentifier(char **msl, const char *from, const char *to)
{
    return replaceMatches(msl, from, to, MATCH_IDENTIFIER, 0);
}

GLboolean mglReplaceMSLIdentifierBeforeChar(char **msl, const char *from,
                                           const char *to, char required)
{
    return replaceMatches(msl, from, to, MATCH_BEFORE_CHAR, required);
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

size_t count_substr(const char *str, const char *needle)
{
    if (!str || !needle || !*needle) return 0;
    size_t count = 0, length = strlen(needle);
    while ((str = strstr(str, needle))) {
        count++;
        str += length;
    }
    return count;
}
