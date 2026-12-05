/* A sampled mip range must follow the current GL texture storage. */
#include <stdio.h>
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include "MGLContext.h"
#include "MGLRenderer.h"

static GLuint compile(GLenum type, const char *source)
{
    GLuint shader = glCreateShader(type);
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    return shader;
}

static void fill_level(GLint level, GLsizei size, GLubyte red)
{
    GLubyte data[8 * 8 * 4];
    for (int i = 0; i < size * size; i++) {
        data[i * 4] = red;
        data[i * 4 + 1] = 0;
        data[i * 4 + 2] = 0;
        data[i * 4 + 3] = 255;
    }
    glTexImage2D(GL_TEXTURE_2D, level, GL_RGBA8, size, size, 0, GL_RGBA, GL_UNSIGNED_BYTE, data);
}

static int check(GLint base, GLint max, GLubyte expected)
{
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_BASE_LEVEL, base);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, max);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    GLubyte pixel[4] = {0};
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    GLenum error = glGetError();
    fprintf(stderr, "base=%d max=%d actual=%u expected=%u error=0x%x\n",
            base, max, pixel[0], expected, error);
    return error != GL_NO_ERROR || pixel[0] != expected;
}

int main(void)
{
    GLMContext ctx = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV,
        GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
    if (!ctx || !CppCreateMGLRendererHeadless(ctx)) return 1;
    MGLsetCurrentContext(ctx);
    GLuint dst, fbo, source, vao;
    glCreateTextures(GL_TEXTURE_2D, 1, &dst);
    glTextureStorage2D(dst, 1, GL_RGBA8, 1, 1);
    glCreateFramebuffers(1, &fbo);
    glNamedFramebufferTexture(fbo, GL_COLOR_ATTACHMENT0, dst, 0);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glViewport(0, 0, 1, 1);
    glGenTextures(1, &source);
    glBindTexture(GL_TEXTURE_2D, source);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    fill_level(0, 4, 55);
    fill_level(1, 2, 133);
    GLuint program = glCreateProgram();
    GLuint vs = compile(GL_VERTEX_SHADER,
        "#version 450 core\n"
        "void main(){const vec2 p[3]=vec2[3](vec2(-1,-1),vec2(3,-1),vec2(-1,3));"
        "gl_Position=vec4(p[gl_VertexID],0,1);}");
    GLuint fs = compile(GL_FRAGMENT_SHADER,
        "#version 450 core\nlayout(binding=0) uniform sampler2D t;"
        "layout(location=0) out vec4 colour;"
        "void main(){colour=textureLod(t,vec2(0.25),0);}");
    glAttachShader(program, vs);
    glAttachShader(program, fs);
    glLinkProgram(program);
    glDeleteShader(vs);
    glDeleteShader(fs);
    GLint linked;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) return 2;
    glUseProgram(program);
    glGenVertexArrays(1, &vao);
    glBindVertexArray(vao);
    int failed = check(1, 1, 133);
    failed |= check(0, 0, 55);
    failed |= check(1, 1, 133);
    failed |= check(1, 1, 133);
    // Changing the level-0 extent forces a fresh Metal backing without changing the GL name.
    fill_level(0, 8, 79);
    fill_level(1, 4, 213);
    failed |= check(1, 1, 213);
    failed |= check(1, 1, 213);
    failed |= check(0, 0, 79);
    glUseProgram(0);
    glDeleteProgram(program);
    glDeleteVertexArrays(1, &vao);
    glDeleteFramebuffers(1, &fbo);
    glDeleteTextures(1, &dst);
    glDeleteTextures(1, &source);
    return failed;
}
