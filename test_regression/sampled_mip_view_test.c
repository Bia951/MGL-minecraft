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

static int check_incomplete_sampling(void)
{
    GLuint texture, sampler;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    fill_level(0, 4, 55);
    glGenSamplers(1, &sampler);
    glSamplerParameteri(sampler, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glSamplerParameteri(sampler, GL_TEXTURE_MAG_FILTER, GL_NEAREST);

    int failed = 0;
    const GLubyte expected[] = {0, 55, 0};
    for (unsigned i = 0; i < sizeof(expected); ++i) {
        if (i == 1) fill_level(2, 1, 133);
        glBindSampler(0, i == 1 ? sampler : 0);
        glDrawArrays(GL_TRIANGLES, 0, 3);
        GLubyte pixel[4] = {0};
        glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
        GLenum error = glGetError();
        failed |= error != GL_NO_ERROR || pixel[0] != expected[i] ||
                  pixel[1] != 0 || pixel[2] != 0 || pixel[3] != 255;
        fprintf(stderr, "incomplete mip chain sampler override=%u actual=%u expected=%u error=0x%x\n",
                i == 1, pixel[0], expected[i], error);
    }
    /* This compressed format shares the RGBA8 Metal backing but does not
     * match the base level's GL internal format. */
    glTexImage2D(GL_TEXTURE_2D, 1, GL_COMPRESSED_RGBA_BPTC_UNORM, 2, 2, 0,
                 GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    failed |= check(0, 1, 0);
    fill_level(1, 2, 93);
    failed |= check(0, 1, 55);
    glDeleteSamplers(1, &sampler);
    glDeleteTextures(1, &texture);
    return failed;
}

static int check_sparse_mip_framebuffer(void)
{
    GLuint texture, framebuffer;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 8, 8, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glTexImage2D(GL_TEXTURE_2D, 2, GL_RGBA8, 2, 2, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glCreateFramebuffers(1, &framebuffer);
    glNamedFramebufferTexture(framebuffer, GL_COLOR_ATTACHMENT0, texture, 0);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    GLenum status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    glClearColor(1, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    GLubyte pixel[4] = {0};
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    GLenum error = glGetError();
    int failed = status != GL_FRAMEBUFFER_COMPLETE || error != GL_NO_ERROR ||
                 pixel[0] != 255 || pixel[1] != 0 || pixel[2] != 0 || pixel[3] != 255;
    fprintf(stderr, "sparse mip FBO status=0x%x red=%u expected=255 error=0x%x\n",
            status, pixel[0], error);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    return failed;
}

static int check_rectangle_sampling(GLuint vertexShader)
{
    GLuint texture, sampler;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_RECTANGLE, texture);
    const GLubyte data[] = {73, 0, 0, 255};
    glTexImage2D(GL_TEXTURE_RECTANGLE, 0, GL_RGBA8, 1, 1, 0, GL_RGBA,
                 GL_UNSIGNED_BYTE, data);
    const GLuint fragmentShader = compile(GL_FRAGMENT_SHADER,
        "#version 450 core\nlayout(binding=0) uniform sampler2DRect t;"
        "layout(location=0) out vec4 colour;"
        "void main(){colour=texture(t,vec2(0.5));}");
    GLuint program = glCreateProgram();
    glAttachShader(program, vertexShader);
    glAttachShader(program, fragmentShader);
    glLinkProgram(program);
    GLint linked = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    int failed = !linked;
    if (linked) {
        glUseProgram(program);
        glGenSamplers(1, &sampler);
        glSamplerParameteri(sampler, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glSamplerParameteri(sampler, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glSamplerParameteri(sampler, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glBindSampler(0, sampler);
        const GLenum wrap[] = {GL_REPEAT, GL_CLAMP_TO_EDGE};
        for (unsigned i = 0; i < sizeof(wrap) / sizeof(wrap[0]); ++i) {
            glSamplerParameteri(sampler, GL_TEXTURE_WRAP_T, wrap[i]);
            glDrawArrays(GL_TRIANGLES, 0, 3);
            GLubyte pixel[4] = {0};
            glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
            const GLubyte expected = i == 0 ? 0 : 73;
            GLenum error = glGetError();
            failed |= error != GL_NO_ERROR || pixel[0] != expected ||
                      pixel[1] != 0 || pixel[2] != 0 || pixel[3] != 255;
            fprintf(stderr, "rectangle wrap=0x%x actual=%u expected=%u error=0x%x\n",
                    wrap[i], pixel[0], expected, error);
        }
        glBindSampler(0, 0);
        glDeleteSamplers(1, &sampler);
        glUseProgram(0);
    }
    glDeleteProgram(program);
    glDeleteShader(fragmentShader);
    glDeleteTextures(1, &texture);
    return failed;
}

static int check_render_target_sampling(GLuint destinationFramebuffer, GLuint vertexShader)
{
    GLuint texture, framebuffer, sampler, program;
    glCreateTextures(GL_TEXTURE_2D, 1, &texture);
    glTextureStorage2D(texture, 1, GL_RGBA8, 4, 4);
    glTextureParameteri(texture, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glTextureParameteri(texture, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTextureParameteri(texture, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glCreateFramebuffers(1, &framebuffer);
    glNamedFramebufferTexture(framebuffer, GL_COLOR_ATTACHMENT0, texture, 0);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glViewport(0, 0, 4, 4);
    glEnable(GL_SCISSOR_TEST);
    const GLfloat rows[] = {20.0f, 100.0f, 180.0f, 220.0f};
    for (GLint row = 0; row < 4; ++row) {
        glScissor(0, row, 4, 1);
        glClearColor(rows[row] / 255.0f, 0, 0, 1);
        glClear(GL_COLOR_BUFFER_BIT);
    }
    glDisable(GL_SCISSOR_TEST);
    glBindFramebuffer(GL_FRAMEBUFFER, destinationFramebuffer);
    glViewport(0, 0, 1, 1);
    glBindTextureUnit(0, texture);

    const GLuint fragmentShader = compile(GL_FRAGMENT_SHADER,
        "#version 450 core\nlayout(binding=0) uniform sampler2D t;"
        "layout(location=0) out vec4 colour;"
        "void main(){colour=textureLod(t,vec2(0.5,0.3125),0);}");
    program = glCreateProgram();
    glAttachShader(program, vertexShader);
    glAttachShader(program, fragmentShader);
    glLinkProgram(program);
    GLint linked = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) return 1;
    glUseProgram(program);
    glGenSamplers(1, &sampler);
    glSamplerParameteri(sampler, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
    glSamplerParameteri(sampler, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glSamplerParameteri(sampler, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    glBindSampler(0, sampler);

    GLubyte pixel[4] = {0};
    glDrawArrays(GL_TRIANGLES, 0, 3);
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    int failed = glGetError() != GL_NO_ERROR || pixel[0] != 80u;
    fprintf(stderr, "linear render-target sample actual=%u expected=80\n", pixel[0]);

    glSamplerParameteri(sampler, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glSamplerParameteri(sampler, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    failed |= glGetError() != GL_NO_ERROR || pixel[0] != 100u;
    fprintf(stderr, "nearest sampler override actual=%u expected=100\n", pixel[0]);

    glBindSampler(0, 0);
    glDeleteSamplers(1, &sampler);
    glUseProgram(0);
    glDeleteProgram(program);
    glDeleteShader(fragmentShader);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    return failed;
}

static int check_sampler_array(GLuint vs)
{
    const GLuint fs = compile(GL_FRAGMENT_SHADER,
        "#version 450 core\nlayout(binding=0) uniform sampler1DArray t[2];"
        "uniform sampler1DArray extra;"
        "layout(location=0) out vec4 colour;"
        "void main(){vec2 uv=vec2(0.5,0); colour=vec4(textureLod(t[0],uv,0).r,"
        "textureLod(t[1],uv,0).r,textureLod(extra,uv,0).r,1);}");
    GLuint program = glCreateProgram();
    glAttachShader(program, vs);
    glAttachShader(program, fs);
    glLinkProgram(program);
    GLint linked = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) return 1;
    glUseProgram(program);
    GLint units[] = {3, 5};
    GLint base = glGetUniformLocation(program, "t[0]");
    GLint second = glGetUniformLocation(program, "t[1]");
    GLint extra = glGetUniformLocation(program, "extra");
    int failed = base < 0 || second != base + 1 || extra < 0 || extra == base || extra == second;
    glUniform1iv(base, 2, units);
    glUniform1i(extra, units[0]);
    GLint value = -1;
    glGetUniformiv(program, second, &value);
    failed |= value != units[1];

    // Leave a different 2D array active on each unit. Both GL targets
    // lower to texture2d_array in Metal.
    GLuint textures[4];
    glGenTextures(4, textures);
    for (int i = 0; i < 2; i++) {
        glActiveTexture(GL_TEXTURE0 + units[i]);
        GLubyte pixel[] = { (GLubyte)(41 + 11 * i), 0, 0, 255 };
        glBindTexture(GL_TEXTURE_1D_ARRAY, textures[2*i]);
        glTexParameteri(GL_TEXTURE_1D_ARRAY, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexImage2D(GL_TEXTURE_1D_ARRAY, 0, GL_RGBA8, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
        pixel[0] = 180;
        glBindTexture(GL_TEXTURE_2D_ARRAY, textures[2*i+1]);
        glTexParameteri(GL_TEXTURE_2D_ARRAY, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexImage3D(GL_TEXTURE_2D_ARRAY, 0, GL_RGBA8, 1, 1, 1, 0, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    }
    glDrawArrays(GL_TRIANGLES, 0, 3);
    GLubyte result[4] = {0};
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, result);
    fprintf(stderr, "sampler array actual=%u,%u,%u expected=41,52,41\n", result[0], result[1], result[2]);
    failed |= result[0] != 41 || result[1] != 52 || result[2] != 41;
    glUseProgram(0);
    glLinkProgram(program);
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    glGetUniformiv(program, glGetUniformLocation(program, "t[1]"), &value);
    failed |= !linked || value != 1 || glGetError() != GL_NO_ERROR;
    glActiveTexture(GL_TEXTURE0);
    glDeleteTextures(4, textures);
    glDeleteProgram(program);
    glDeleteShader(fs);
    return failed;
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
    failed |= check_incomplete_sampling();
    failed |= check_rectangle_sampling(vs);
    failed |= check_render_target_sampling(fbo, vs);
    failed |= check_sampler_array(vs);
    failed |= check_sparse_mip_framebuffer();
    glDeleteShader(vs);
    glUseProgram(0);
    glDeleteProgram(program);
    glDeleteVertexArrays(1, &vao);
    glDeleteFramebuffers(1, &fbo);
    glDeleteTextures(1, &dst);
    glDeleteTextures(1, &source);
    return failed;
}
