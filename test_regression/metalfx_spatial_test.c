#include <stdio.h>
#include <stdlib.h>
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include "MGLContext.h"
#include "MGLRenderer.h"
#include "mgl_fx.h"

static GLuint create_texture(GLsizei width, GLsizei height, int immutable)
{
    GLuint texture;
    glCreateTextures(GL_TEXTURE_2D, 1, &texture);
    if (immutable) {
        glTextureStorage2D(texture, 1, GL_RGBA8, width, height);
    } else {
        glBindTexture(GL_TEXTURE_2D, texture);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAX_LEVEL, 0);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
        glBindTexture(GL_TEXTURE_2D, 0);
    }
    return texture;
}

static GLuint attach(GLuint texture)
{
    GLuint framebuffer;
    glCreateFramebuffers(1, &framebuffer);
    glNamedFramebufferTexture(framebuffer, GL_COLOR_ATTACHMENT0, texture, 0);
    return framebuffer;
}

static int check_rows(GLuint source, GLuint destination)
{
    int status = mglFXUpscaleSpatial(MGL_FX_ABI_VERSION_1, source, destination,
                                     MGL_FX_COLOR_PERCEPTUAL);
    if (status != MGL_FX_OK) {
        fprintf(stderr, "MetalFX returned %d\n", status);
        return 1;
    }

    unsigned char pixels[64 * 64 * 4] = {0};
    glGetTextureImage(destination, 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
    unsigned char *bottom = pixels + (8 * 64 + 32) * 4;
    unsigned char *top = pixels + (56 * 64 + 32) * 4;
    GLenum error = glGetError();
    fprintf(stderr, "bottom=(%u,%u) top=(%u,%u) GL error=0x%x\n",
            bottom[0], bottom[1], top[0], top[1], error);
    return error != GL_NO_ERROR || bottom[0] < 240 || bottom[1] > 15 ||
           top[0] > 15 || top[1] < 240 || bottom[3] < 240 || top[3] < 240;
}

int main(void)
{
    if (mglFXGetCapabilities(MGL_FX_ABI_VERSION_1)) return 1;
    GLMContext context = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV,
                                         GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
    if (!context || !CppCreateMGLRendererHeadless(context)) return 1;
    MGLsetCurrentContext(context);
    if (mglFXGetCapabilities(0)) return 1;
    if (!(mglFXGetCapabilities(MGL_FX_ABI_VERSION_1) & MGL_FX_CAP_SPATIAL)) {
        fprintf(stderr, "SKIP: MetalFX spatial is unavailable\n");
        return 77;
    }

    GLuint source = create_texture(32, 32, 0);
    GLuint output = create_texture(64, 64, 1);
    GLuint render_output = create_texture(64, 64, 0);
    GLuint input_fbo = attach(source);
    GLuint output_fbo = attach(render_output);

    glBindFramebuffer(GL_FRAMEBUFFER, input_fbo);
    glViewport(0, 0, 32, 32);
    glClearColor(0, 1, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glEnable(GL_SCISSOR_TEST);
    glScissor(0, 0, 32, 16);
    glClearColor(1, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glDisable(GL_SCISSOR_TEST);

    int failed = mglFXUpscaleSpatial(1, source, source, 0) != MGL_FX_INVALID_TEXTURE ||
                 mglFXUpscaleSpatial(1, source, output, 9) != MGL_FX_INVALID_CONFIGURATION;
    // Exercise both a top-origin FBO output and a bottom-origin plain texture.
    failed |= check_rows(source, render_output);
    failed |= check_rows(source, output);

    GLint framebuffer;
    glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &framebuffer);
    failed |= (GLuint)framebuffer != input_fbo;
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &output_fbo);
    glDeleteFramebuffers(1, &input_fbo);
    glDeleteTextures(1, &render_output);
    glDeleteTextures(1, &output);
    glDeleteTextures(1, &source);
    destroyGLMContext(context);
    return failed ? EXIT_FAILURE : EXIT_SUCCESS;
}
