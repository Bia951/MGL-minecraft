#include "mgl_spirv_compile.h"
#include <ctype.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

const char *mglSkipGLSLSpaceAndComments(const char *p, const char *end)
{
    for (;;) {
        while (p < end && isspace((unsigned char)*p)) p++;
        if (end - p > 1 && p[0] == '/' && p[1] == '/') {
            p += 2;
            while (p < end && *p != '\n') p++;
        } else if (end - p > 1 && p[0] == '/' && p[1] == '*') {
            const char *close = p + 2;
            while (end - close > 1 && !(close[0] == '*' && close[1] == '/')) close++;
            p = end - close > 1 ? close + 2 : end;
        } else {
            return p;
        }
    }
}

GLboolean mglReadGLSLIdentifier(const char **cursor, const char *end,
                                const char **word, size_t *length)
{
    const char *p = mglSkipGLSLSpaceAndComments(*cursor, end);
    if (p == end || !(isalpha((unsigned char)*p) || *p == '_')) return GL_FALSE;
    *word = p++;
    while (p < end && (isalnum((unsigned char)*p) || *p == '_')) p++;
    *length = (size_t)(p - *word);
    *cursor = p;
    return GL_TRUE;
}

GLboolean mglShaderSourceHasToken(const char *start, const char *end, const char *token)
{
    if (!start || !end || !token || start >= end) return GL_FALSE;
    size_t n = strlen(token);
    const char *p = start;
    while ((p = mglSkipGLSLSpaceAndComments(p, end)) < end) {
        const char *word;
        size_t length;
        if (!mglReadGLSLIdentifier(&p, end, &word, &length)) {
            ++p;
        } else if (length == n && !memcmp(word, token, n)) {
            return GL_TRUE;
        }
    }
    return GL_FALSE;
}

bool mglHasGLSLIdentifier(const char *src, const char *name)
{
    return src && mglShaderSourceHasToken(src, src + strlen(src), name);
}

// The fallback only sees source declarations. SPIR-V decorations take
// precedence for matrix order, but don't encode the block's packing name.
static bool blockQualifier(const char *src, const char *block, const char *member)
{
    if (!src || !block || !*block || (member && !*member)) return false;
    const char *end = src + strlen(src), *p = src;
    size_t blockLength = strlen(block), memberLength = member ? strlen(member) : 0;
    unsigned depth = 0;
    bool storage = false, inside = false, value = false, inherited = false;
    while ((p = mglSkipGLSLSpaceAndComments(p, end)) < end) {
        if (*p == '#') {
            while (p < end && (*p != '\n' || p[-1] == '\\')) ++p;
            continue;
        }
        const char *word;
        size_t n;
        if (!mglReadGLSLIdentifier(&p, end, &word, &n)) {
            if (*p == '}' && inside) return inherited;
            if (*p == ';' || *p == '{' || *p == '}') {
                storage = false;
                value = inherited;
                depth = 0;
            } else if (depth && *p == '(') ++depth;
            else if (depth && *p == ')') --depth;
            ++p;
            continue;
        }
        if (depth) {
            if (depth != 1) continue;
            if (member) {
                if (n == 9 && !memcmp(word, "row_major", 9)) value = true;
                if (n == 12 && !memcmp(word, "column_major", 12)) value = false;
            } else {
                if (n == 6 && !memcmp(word, "std140", 6)) value = true;
                if (n == 6 && !memcmp(word, "std430", 6)) value = false;
            }
        } else if (n == 6 && !memcmp(word, "layout", 6)) {
            p = mglSkipGLSLSpaceAndComments(p, end);
            if (p < end && *p == '(') { ++p; depth = 1; }
        } else if (inside) {
            if (n == memberLength && !memcmp(word, member, n)) return value;
        } else if ((n == 7 && !memcmp(word, "uniform", 7)) ||
                   (n == 6 && !memcmp(word, "buffer", 6))) {
            storage = true;
        } else if (storage && n == blockLength && !memcmp(word, block, n)) {
            p = mglSkipGLSLSpaceAndComments(p, end);
            if (p == end || *p != '{') continue;
            if (!member) return value;
            inside = true;
            inherited = value;
            ++p;
        }
    }
    return false;
}

GLboolean mglGLSLDeclaresRowMajorUBOMember(const char *src, const char *block, const char *member)
{
    return member && blockQualifier(src, block, member);
}

bool mglGLSLBlockUsesStd140(const char *src, const char *block)
{
    return blockQualifier(src, block, NULL);
}

// glslang can synthesize location and binding decorations. In particular,
// an unqualified array and layout(binding=0) both reflect binding zero.
static GLint uniformQualifier(const char *src, const char *name, const char *key)
{
    if (!src || !name || !strstr(src, key)) return -1;
    size_t nameLen = strcspn(name, "["), keyLen = strlen(key);
    const char *end = src + strlen(src), *p = src;
    GLint value = -1;
    bool uniform = false;
    unsigned layoutDepth = 0;
    while ((p = mglSkipGLSLSpaceAndComments(p, end)) < end) {
        if (*p == '#') {
            while (p < end && (*p != '\n' || p[-1] == '\\')) ++p;
            continue;
        }
        const char *word;
        size_t n;
        if (!mglReadGLSLIdentifier(&p, end, &word, &n)) {
            if (*p == ';' || *p == '{' || *p == '}') {
                uniform = false;
                layoutDepth = 0;
                value = -1;
            } else if (layoutDepth && *p == '(') ++layoutDepth;
            else if (layoutDepth && *p == ')') --layoutDepth;
            ++p;
            continue;
        }
        if (layoutDepth) {
            if (layoutDepth != 1 || n != keyLen || memcmp(word, key, n)) continue;
            p = mglSkipGLSLSpaceAndComments(p, end);
            if (p == end || *p != '=') continue;
            p = mglSkipGLSLSpaceAndComments(p + 1, end);
            // Only presence matters for binding. SPIR-V supplies its value.
            if (!strcmp(key, "binding")) value = 0;
            else if (p < end && isdigit((unsigned char)*p)) {
                unsigned long loc = strtoul(p, NULL, 0);
                if (loc <= INT_MAX) value = (GLint)loc;
            }
        } else if (n == 6 && !memcmp(word, "layout", 6)) {
            p = mglSkipGLSLSpaceAndComments(p, end);
            if (p < end && *p == '(') {
                layoutDepth = 1;
                ++p;
            }
        } else if (n == 7 && !memcmp(word, "uniform", 7)) {
            uniform = true;
        } else if (uniform && n == nameLen && !memcmp(word, name, n)) {
            return value;
        }
    }
    return -1;
}

GLint mglFindExplicitUniformLocation(const char *src, const char *name)
{
    return uniformQualifier(src, name, "location");
}

bool mglUniformHasExplicitBinding(const char *src, const char *name)
{
    return uniformQualifier(src, name, "binding") >= 0;
}

/* Reflection supplies the patch size and primitive. Only accelerate complete
 * identity bodies. Extra statements or preprocessing require normal dispatch. */
static bool mainBody(const char *src, char *out, size_t capacity)
{
    if (!src) return false;
    const char *end = src + strlen(src);
    const char *p = src;
    bool body = false;
    size_t n = 0;
    while ((p = mglSkipGLSLSpaceAndComments(p, end)) < end) {
        if (*p == '#') {
            if (body || (strncmp(p, "#version", 8) && strncmp(p, "#extension", 10)))
                return false;
            while (p < end && *p != '\n') ++p;
        } else if (!body) {
            const char *word;
            size_t length;
            if (!mglReadGLSLIdentifier(&p, end, &word, &length)) {
                ++p;
            } else if (length == 4 && !memcmp(word, "main", 4)) {
                body = true;
            }
        } else {
            if (n + 1 >= capacity) return false;
            out[n++] = *p++;
        }
    }
    if (!body || !n || out[n - 1] != '}') return false;
    out[n - 1] = 0;
    size_t prefix = !strncmp(out, "(){", 3) ? 3 : !strncmp(out, "(void){", 7) ? 7 : 0;
    if (!prefix) return false;
    memmove(out, out + prefix, n - prefix);
    return true;
}

static bool consume(const char **cursor, const char *statement)
{
    size_t n = strlen(statement);
    if (strncmp(*cursor, statement, n)) return false;
    *cursor += n;
    return true;
}

GLboolean mglUnitPatchPassthrough(const Program *program)
{
    if (!program) return GL_FALSE;
    const GLuint size = program->tess_control_output_vertices;
    const Shader *control = program->shader_slots[_TESS_CONTROL_SHADER];
    const Shader *evaluation = program->shader_slots[_TESS_EVALUATION_SHADER];
    if (!control || !evaluation || size < 1 || size > 3 ||
        program->attached_shader_counts[_TESS_CONTROL_SHADER] > 1 ||
        program->attached_shader_counts[_TESS_EVALUATION_SHADER] > 1 ||
        (size == 1) != !!program->tess_gen_point_mode ||
        (size == 2 && program->tess_gen_mode != GL_ISOLINES) ||
        (size == 3 && (program->tess_gen_mode != GL_TRIANGLES ||
                       program->tess_gen_vertex_order == GL_CW)) ||
        program->tess_gen_spacing == GL_FRACTIONAL_EVEN)
        return GL_FALSE;

    char tcs[1024], tes[512];
    if (!mainBody(control->src, tcs, sizeof(tcs)) ||
        !mainBody(evaluation->src, tes, sizeof(tes))) return GL_FALSE;

    const char *p = tcs;
    static const char *const statements[] = {
        "gl_out[gl_InvocationID].gl_Position=gl_in[gl_InvocationID].gl_Position;",
        "gl_TessLevelOuter[0]=1.0;", "gl_TessLevelOuter[1]=1.0;",
        "gl_TessLevelOuter[2]=1.0;", "gl_TessLevelInner[0]=1.0;"
    };
    unsigned seen = 0;
    bool guarded = false;
    while (*p) {
        if (!guarded && consume(&p, "if(gl_InvocationID==0){")) {
            guarded = true;
            continue;
        }
        if (guarded && consume(&p, "}")) {
            guarded = false;
            continue;
        }
        unsigned i = 0;
        while (i < 5 && !consume(&p, statements[i])) ++i;
        if (i == 5 || (i == 0 && guarded) || (seen & (1u << i))) return GL_FALSE;
        seen |= 1u << i;
    }
    unsigned required = size == 3 ? 31u : 7u;
    if (guarded || (seen & required) != required) return GL_FALSE;

    if (size == 1) return !strcmp(tes, "gl_Position=gl_in[0].gl_Position;");
    if (size == 2)
        return !strcmp(tes, "gl_Position=mix(gl_in[0].gl_Position,gl_in[1].gl_Position,gl_TessCoord.x);") ||
               !strcmp(tes, "gl_Position=gl_in[0].gl_Position*(1.0-gl_TessCoord.x)+gl_in[1].gl_Position*gl_TessCoord.x;");
    return !strcmp(tes, "gl_Position=gl_in[0].gl_Position*gl_TessCoord.x+gl_in[1].gl_Position*gl_TessCoord.y+gl_in[2].gl_Position*gl_TessCoord.z;");
}
