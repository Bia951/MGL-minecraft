#include <stdint.h>
#include <stdio.h>
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include "MGLContext.h"
#include "MGLRenderer.h"

// Each group of three vertex IDs covers one pixel. Instance 1 draws four
// pixels to the right. Green checks baseInstance independently of instance ID.
static const char *vs =
    "#version 460 core\n"
    "flat out int base;\n"
    "void main() {\n"
    "  int i = gl_VertexID % 3;\n"
    "  int x = gl_VertexID / 3 + 4 * gl_InstanceID;\n"
    "  float dx = i == 0 ? 0.0 : (i == 1 ? 1.0 : 0.5);\n"
    "  gl_Position = vec4((x + dx) / 4.0 - 1.0, i == 2 ? 1.0 : -1.0, 0, 1);\n"
    "  base = gl_BaseInstance;\n"
    "}\n";
static const char *fs =
    "#version 460 core\n"
    "flat in int base; layout(location=0) out vec4 color;\n"
    "void main() { color = vec4(1, float(base) / 255.0, 0, 1); }\n";

static int attach(GLuint program, GLenum type, const char *source)
{
    GLuint shader = glCreateShader(type);
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    GLint ok = 0;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
    if (ok) {
        glAttachShader(program, shader);
    } else {
        char log[2048];
        glGetShaderInfoLog(shader, sizeof(log), NULL, log);
        fprintf(stderr, "%s\n", log);
    }
    glDeleteShader(shader);
    return ok;
}

static int check(const char *name, unsigned mask, unsigned base)
{
    GLubyte pixels[8][4] = {0};
    glReadPixels(0, 0, 8, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    GLenum error = glGetError();
    int pass = error == GL_NO_ERROR;
    for (unsigned i = 0; i < 8; i++) {
        int lit = (mask >> i) & 1;
        if (pixels[i][0] != (lit ? 255 : 0) || pixels[i][1] != (lit ? base : 0)) {
            fprintf(stderr, "%s pixel %u got (%u,%u) expected (%u,%u)\n", name, i,
                    pixels[i][0], pixels[i][1], lit ? 255 : 0, lit ? base : 0);
            pass = 0;
        }
    }
    if (error) fprintf(stderr, "%s GL error 0x%x\n", name, error);
    glClear(GL_COLOR_BUFFER_BIT);
    return pass;
}

static GLuint make_program(const char *vertex)
{
    GLuint program = glCreateProgram();
    if (!attach(program, GL_VERTEX_SHADER, vertex) || !attach(program, GL_FRAGMENT_SHADER, fs)) return 0;
    glLinkProgram(program);
    GLint linked = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) {
        char log[2048];
        glGetProgramInfoLog(program, sizeof(log), NULL, log);
        fprintf(stderr, "%s\n", log);
        return 0;
    }
    return program;
}

int main(void)
{
    GLMContext ctx = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV,
                                      GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
    if (!ctx || !CppCreateMGLRendererHeadless(ctx)) return 2;
    MGLsetCurrentContext(ctx);
    GLuint program = make_program(vs);
    if (!program) return 2;
    glUseProgram(program);
    GLuint vao, ebo, fbo, tex;
    glGenTextures(1, &tex);
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA8, 8, 1);
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return 2;
    glGenVertexArrays(1, &vao);
    glBindVertexArray(vao);
    const GLushort indices[] = {0, 0, 3, 4, 5, 0xffff, 9, 10, 11};
    const void *offset = (const void *)(uintptr_t)(2 * sizeof(GLushort));
    glGenBuffers(1, &ebo);
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, ebo);
    glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof(indices), indices, GL_STATIC_DRAW);
    glViewport(0, 0, 8, 1);
    glClearColor(0, 0, 0, 0);
    glClear(GL_COLOR_BUFFER_BIT);
    int pass = 1;
    glDrawArraysInstanced(GL_TRIANGLES, 6, 3, 2);
    pass &= check("arrays", 0x44, 0);
    glDrawArraysInstancedBaseInstance(GL_TRIANGLES, 3, 3, 2, 7);
    pass &= check("arrays base instance", 0x22, 7);
    glDrawRangeElements(GL_TRIANGLES, 3, 5, 3, GL_UNSIGNED_SHORT, offset);
    pass &= check("range", 0x02, 0);
    glDrawElementsInstanced(GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, offset, 2);
    pass &= check("instanced", 0x22, 0);
    glDrawElementsBaseVertex(GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, offset, -3);
    pass &= check("base vertex", 0x01, 0);
    glDrawRangeElementsBaseVertex(GL_TRIANGLES, 3, 5, 3, GL_UNSIGNED_SHORT, offset, 6);
    pass &= check("range base vertex", 0x08, 0);
    glDrawElementsInstancedBaseVertex(GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, offset, 2, 3);
    pass &= check("instanced base vertex", 0x44, 0);
    glDrawElementsInstancedBaseInstance(GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, offset, 2, 5);
    pass &= check("base instance", 0x22, 5);
    glDrawElementsInstancedBaseVertexBaseInstance(GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, offset, 2, -3, 9);
    pass &= check("both bases", 0x11, 9);
    glDrawArraysInstancedBaseInstance(GL_TRIANGLE_FAN, 3, 3, 2, 7);
    pass &= check("array fan", 0x22, 7);
    glDrawElementsInstancedBaseVertexBaseInstance(GL_TRIANGLE_FAN, 3, GL_UNSIGNED_SHORT, offset, 2, 3, 9);
    pass &= check("indexed fan", 0x44, 9);
    glEnable(GL_PRIMITIVE_RESTART_FIXED_INDEX);
    glDrawElementsInstancedBaseVertexBaseInstance(GL_TRIANGLES, 7, GL_UNSIGNED_SHORT, offset, 2, -3, 5);
    pass &= check("restart", 0x55, 5);
    glDisable(GL_PRIMITIVE_RESTART_FIXED_INDEX);

    const GLsizei counts[] = {3, 3};
    const GLint first[] = {3, 9}, bases[] = {-3, -6};
    const void *offsets[] = {offset, (const void *)(uintptr_t)(6 * sizeof(GLushort))};
    glMultiDrawArrays(GL_TRIANGLES, first, counts, 2);
    pass &= check("multi arrays", 0x0a, 0);
    glMultiDrawElements(GL_TRIANGLES, counts, GL_UNSIGNED_SHORT, offsets, 2);
    pass &= check("multi elements", 0x0a, 0);
    glMultiDrawElementsBaseVertex(GL_TRIANGLES, counts, GL_UNSIGNED_SHORT, offsets, 2, bases);
    pass &= check("multi base vertex", 0x03, 0);

    // Pad the commands and start at a nonzero byte offset.
    const GLuint commands[] = {
        0, 3, 1, 3, 7, 0, 0, 3, 1, 9, 7, 0, 0,
        3, 1, 2, 0, 5, 0, 3, 1, 6, (GLuint)-3, 5, 0
    };
    GLuint indirect;
    glGenBuffers(1, &indirect);
    glBindBuffer(GL_DRAW_INDIRECT_BUFFER, indirect);
    glBufferData(GL_DRAW_INDIRECT_BUFFER, sizeof(commands), commands, GL_STATIC_DRAW);
    const void *arrays = (const void *)(uintptr_t)sizeof(GLuint);
    const void *elements = (const void *)(uintptr_t)(13 * sizeof(GLuint));
    glDrawArraysIndirect(GL_TRIANGLES, arrays);
    pass &= check("indirect arrays offset", 0x02, 7);
    glMultiDrawArraysIndirect(GL_TRIANGLES, arrays, 2, 24);
    pass &= check("indirect arrays stride", 0x0a, 7);
    glDrawElementsIndirect(GL_TRIANGLES, GL_UNSIGNED_SHORT, elements);
    pass &= check("indirect elements offset", 0x02, 5);
    glMultiDrawElementsIndirect(GL_TRIANGLES, GL_UNSIGNED_SHORT, elements, 2, 24);
    pass &= check("indirect elements stride", 0x06, 5);

    // A shader that never reads gl_BaseInstance still needs zero-based IDs.
    GLuint implicit = make_program(
        "#version 460 core\n"
        "flat out int base;\n"
        "void main() {\n"
        "  int x = gl_VertexID + 4 * gl_InstanceID;\n"
        "  gl_Position = vec4((x + 0.5) / 4.0 - 1.0, 0, 0, 1);\n"
        "  base = 0;\n"
        "}\n");
    if (!implicit) return 2;
    glUseProgram(implicit);
    glDrawArraysInstancedBaseInstance(GL_POINTS, 0, 1, 2, 4);
    pass &= check("implicit base", 0x11, 0);
    glPolygonMode(GL_FRONT_AND_BACK, GL_POINT);
    glDrawArraysInstancedBaseInstance(GL_TRIANGLES, 1, 3, 2, 4);
    pass &= check("array polygon points", 0xee, 0);
    glDrawElementsInstancedBaseVertexBaseInstance(GL_TRIANGLES, 3, GL_UNSIGNED_SHORT, offset, 2, -3, 4);
    pass &= check("indexed polygon points", 0x77, 0);
    glPolygonMode(GL_FRONT_AND_BACK, GL_FILL);
    glDrawArraysInstancedBaseInstance(GL_LINE_LOOP, 1, 3, 2, 4);
    pass &= check("array loop", 0xee, 0);
    glDrawElementsInstancedBaseVertexBaseInstance(GL_LINE_LOOP, 3, GL_UNSIGNED_SHORT, offset, 2, -3, 4);
    pass &= check("indexed loop", 0x77, 0);
    glDrawArraysIndirect(GL_LINE_LOOP, arrays);
    pass &= check("indirect array loop", 0x38, 0);
    glDrawElementsIndirect(GL_LINE_LOOP, GL_UNSIGNED_SHORT, elements);
    pass &= check("indirect indexed loop", 0x38, 0);
    glBindBuffer(GL_DRAW_INDIRECT_BUFFER, 0);
    glDeleteBuffers(1, &indirect);
    const GLubyte bytes[] = {0, 0, 3, 4, 5};
    glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof(bytes), bytes, GL_STATIC_DRAW);
    glDrawElementsInstancedBaseVertexBaseInstance(GL_POINTS, 3, GL_UNSIGNED_BYTE,
                                                  (const void *)(uintptr_t)2, 2, -3, 4);
    pass &= check("byte index offset", 0x77, 0);
    glDeleteProgram(implicit);

    GLuint cull = make_program(
        "#version 460 core\n"
        "layout(location=0) in float x; layout(location=1) in float culldistance_data;\n"
        "flat out int base; out float gl_CullDistance[1];\n"
        "void main() {\n"
        "  gl_Position = vec4(x, 0, 0, 1);\n"
        "  gl_CullDistance[0] = culldistance_data; base = 0;\n"
        "}\n");
    if (!cull) return 2;
    glUseProgram(cull);
    const float vertices[] = {-0.875f, -1, -0.625f, 1};
    GLuint vbo;
    glGenBuffers(1, &vbo);
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(vertices), vertices, GL_STATIC_DRAW);
    glVertexAttribPointer(0, 1, GL_FLOAT, GL_FALSE, 2 * sizeof(float), NULL);
    glVertexAttribPointer(1, 1, GL_FLOAT, GL_FALSE, 2 * sizeof(float), (const void *)sizeof(float));
    glEnableVertexAttribArray(0);
    glEnableVertexAttribArray(1);
    glDrawArraysInstanced(GL_POINTS, 0, 2, 2);
    pass &= check("instanced cull distance", 0x02, 0);
    glDrawArrays(GL_POINTS, 0, 2);
    pass &= check("cull distance", 0x02, 0);
    const GLint starts[] = {0, 1};
    const GLsizei lengths[] = {1, 1};
    glMultiDrawArrays(GL_POINTS, starts, lengths, 2);
    pass &= check("multi cull distance", 0x02, 0);
    const GLushort pointIndices[] = {1, 0};
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, ebo);
    glBufferData(GL_ELEMENT_ARRAY_BUFFER, sizeof(pointIndices), pointIndices, GL_STATIC_DRAW);
    glDrawElements(GL_POINTS, 2, GL_UNSIGNED_SHORT, NULL);
    pass &= check("indexed cull distance", 0x02, 0);
    glDrawElementsInstanced(GL_POINTS, 2, GL_UNSIGNED_SHORT, NULL, 2);
    pass &= check("indexed instanced cull distance", 0x02, 0);
    glDeleteBuffers(1, &vbo);
    glDeleteProgram(cull);

    glDeleteVertexArrays(1, &vao);
    glDeleteBuffers(1, &ebo);
    glDeleteFramebuffers(1, &fbo);
    glDeleteTextures(1, &tex);
    glUseProgram(0);
    glDeleteProgram(program);
    fprintf(stderr, "draw variants %s\n", pass ? "PASS" : "FAIL");
    return !pass;
}
