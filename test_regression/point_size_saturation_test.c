#include <stdio.h>
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include "MGLContext.h"
#include "MGLRenderer.h"

static GLuint compile(GLenum stage, const char *source)
{
    GLuint shader = glCreateShader(stage);
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    GLint ok = GL_FALSE;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
    if (ok) return shader;
    char log[4096];
    glGetShaderInfoLog(shader, sizeof(log), NULL, log);
    fprintf(stderr, "%s\n", log);
    return 0;
}

static const unsigned bufferSlots = 31;

static GLuint point_program(int writesSize)
{
    char source[4096];
    size_t used = (size_t)snprintf(source, sizeof(source), "#version 450 core\n");
    for (unsigned i = 0; i < bufferSlots; ++i) {
        used += (size_t)snprintf(source+used, sizeof(source)-used,
            "layout(std140,binding=%u) uniform Block%u { vec4 value%u; };\n", i, i, i);
    }
    used += (size_t)snprintf(source+used, sizeof(source)-used,
        "void main() { %s gl_Position=vec4(gl_VertexID==0?-0.5:0.5,0.0,0.0,1.0)",
        writesSize ? "gl_PointSize=4.0;" : "");
    for (unsigned i = 0; i < bufferSlots; ++i)
        used += (size_t)snprintf(source+used, sizeof(source)-used, " + value%u", i);
    snprintf(source+used, sizeof(source)-used, "; }");
    GLuint vs = compile(GL_VERTEX_SHADER, source);
    GLuint fs = compile(GL_FRAGMENT_SHADER, "#version 450 core\n"
        "layout(location=0) out vec4 color; void main() { color=vec4(1,gl_FragCoord.y/16.0,0,1); }");
    if (!vs || !fs) return 0;
    GLuint program = glCreateProgram();
    glAttachShader(program, vs);
    glAttachShader(program, fs);
    glLinkProgram(program);
    GLint linked = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    glDeleteShader(vs);
    glDeleteShader(fs);
    if (linked) return program;
    char log[4096];
    glGetProgramInfoLog(program, sizeof(log), NULL, log);
    fprintf(stderr, "%s\n", log);
    return 0;
}

static int check_coverage(int left, int right)
{
    unsigned char pixels[16][32][4] = {0};
    glReadPixels(0, 0, 32, 16, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    int lit[2] = {0,0};
    for (unsigned y = 0; y < 16; ++y) {
        for (unsigned x = 0; x < 32; ++x) {
            if (pixels[y][x][0] > 128) ++lit[x >= 16];
        }
    }
    GLenum error = glGetError();
    fprintf(stderr, "coverage=%d,%d expected=%d,%d error=0x%x\n", lit[0], lit[1], left, right, error);
    return error == GL_NO_ERROR && lit[0] == left && lit[1] == right;
}

int main(void)
{
    GLMContext ctx = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV,
                                      GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
    if (!ctx || !CppCreateMGLRendererHeadless(ctx)) return 2;
    MGLsetCurrentContext(ctx);
    GLuint program = point_program(1);
    if (!program) return 2;
    glUseProgram(program);

    GLuint ubo, texture, fbo, vao;
    const GLfloat zeros[4] = {0};
    glGenBuffers(1, &ubo);
    glBindBuffer(GL_UNIFORM_BUFFER, ubo);
    glBufferData(GL_UNIFORM_BUFFER, sizeof(zeros), zeros, GL_STATIC_DRAW);
    for (unsigned i = 0; i < bufferSlots; ++i) glBindBufferBase(GL_UNIFORM_BUFFER, i, ubo);
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexStorage2D(GL_TEXTURE_2D, 1, GL_RGBA8, 32, 16);
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return 2;
    glGenVertexArrays(1, &vao);
    glBindVertexArray(vao);
    glViewport(0, 0, 32, 16);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glPointSize(2);
    glDrawArrays(GL_POINTS, 0, 1);
    glPointSize(6);
    glDrawArrays(GL_POINTS, 1, 1);
    int pass = check_coverage(4,36);

    glClear(GL_COLOR_BUFFER_BIT);
    glEnable(GL_PROGRAM_POINT_SIZE);
    glPointSize(10);
    glDrawArrays(GL_POINTS, 0, 2);
    pass &= check_coverage(16,16);

    glClear(GL_COLOR_BUFFER_BIT);
    glDisable(GL_PROGRAM_POINT_SIZE);
    glClipControl(GL_UPPER_LEFT, GL_ZERO_TO_ONE);
    glPointSize(2);
    glDrawArrays(GL_POINTS, 0, 2);
    pass &= check_coverage(4,4);

    GLuint fixedSizeProgram = point_program(0);
    if (!fixedSizeProgram) return 2;
    glUseProgram(fixedSizeProgram);
    glClear(GL_COLOR_BUFFER_BIT);
    glPointSize(6);
    glDrawArrays(GL_POINTS, 0, 2);
    pass &= check_coverage(36,36);

    glDeleteVertexArrays(1, &vao);
    glDeleteFramebuffers(1, &fbo);
    glDeleteTextures(1, &texture);
    glDeleteBuffers(1, &ubo);
    glUseProgram(0);
    glDeleteProgram(fixedSizeProgram);
    glDeleteProgram(program);
    return !pass;
}
