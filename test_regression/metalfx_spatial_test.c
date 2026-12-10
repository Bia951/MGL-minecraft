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

static GLuint create_input(GLenum format, GLenum channels, const float *data)
{
    GLuint texture;
    glCreateTextures(GL_TEXTURE_2D, 1, &texture);
    glTextureStorage2D(texture, 1, format, 32, 32);
    glTextureSubImage2D(texture, 0, 0, 0, 32, 32, channels, GL_FLOAT, data);
    return texture;
}

static int check_temporal(GLuint source, GLuint upscaled, uint32_t capabilities)
{
    if (!(capabilities & MGL_FX_CAP_TEMPORAL)) return 0;
    uint32_t stream = mglFXCreateTemporal(MGL_FX_ABI_VERSION_1);
    if (!stream) return 1;

    float vectors[32 * 32 * 2] = {0};
    float depth[32 * 32];
    for (size_t i = 0; i < 32u * 32u; ++i) depth[i] = 0.5f;
    GLuint native = create_texture(32, 32, 1);
    GLuint inputs[] = {create_input(GL_R32F, GL_RED, depth),
                       create_input(GL_RG16F, GL_RG, vectors),
                       (capabilities & MGL_FX_CAP_REACTIVE_MASK) ? create_input(GL_R8, GL_RED, vectors) : 0};
    MGLFXTemporalFrame frame = {
        .structSize = sizeof(frame),
        .colorTexture = source,
        .depthTexture = inputs[0],
        .motionTexture = inputs[1],
        .reactiveMaskTexture = inputs[2],
        .motionScaleX = 1, .motionScaleY = 1
    };
    int failed = 0;
    GLuint outputs[] = {native, upscaled};
    for (unsigned pass = 0; pass < 2; ++pass) {
        frame.outputTexture = outputs[pass];
        frame.flags = MGL_FX_TEMPORAL_RESET;
        int status = mglFXUpscaleTemporal(stream, &frame);
        frame.flags = 0;
        if (status == MGL_FX_OK) status = mglFXUpscaleTemporal(stream, &frame);
        unsigned char pixels[64 * 64 * 4] = {0};
        unsigned width = pass ? 64 : 32;
        glGetTextureImage(outputs[pass], 0, GL_RGBA, GL_UNSIGNED_BYTE, width * width * 4, pixels);
        unsigned char *bottom = pixels + ((width / 8) * width + width / 2) * 4;
        unsigned char *top = pixels + ((width * 7 / 8) * width + width / 2) * 4;
        GLenum error = glGetError();
        fprintf(stderr, "temporal %u status=%d bottom=(%u,%u) top=(%u,%u) error=%x\n",
                width, status, bottom[0], bottom[1], top[0], top[1], error);
        failed |= status != MGL_FX_OK || bottom[0] < 220 || bottom[1] > 35 ||
                  top[0] > 35 || top[1] < 220 || error != GL_NO_ERROR;
    }
    failed |= mglFXDestroyTemporal(stream) != MGL_FX_OK;
    failed |= mglFXUpscaleTemporal(stream, &frame) != MGL_FX_INVALID_CONFIGURATION;
    glDeleteTextures(3, inputs);
    glDeleteTextures(1, &native);
    return failed;
}

int main(void)
{
    if (mglFXGetCapabilities(MGL_FX_ABI_VERSION_1)) return 1;
    GLMContext context = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV,
                                         GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
    if (!context || !CppCreateMGLRendererHeadless(context)) return 1;
    MGLsetCurrentContext(context);
    if (mglFXGetCapabilities(0)) return 1;
    uint32_t capabilities = mglFXGetCapabilities(MGL_FX_ABI_VERSION_1);
    if (!(capabilities & MGL_FX_CAP_SPATIAL)) {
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
    failed |= check_temporal(source, output, capabilities);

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
