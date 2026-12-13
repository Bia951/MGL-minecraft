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

static GLuint create_storage(GLenum format, GLsizei size, GLsizei levels)
{
    GLuint texture;
    glCreateTextures(GL_TEXTURE_2D, 1, &texture);
    glTextureStorage2D(texture, levels, format, size, size);
    return texture;
}

static void upload(GLuint texture, unsigned size, GLenum channels, const float *data)
{
    glTextureSubImage2D(texture, 0, 0, 0, size, size, channels, GL_FLOAT, data);
}

static void draw_split(GLuint input_fbo, unsigned split)
{
    glBindFramebuffer(GL_FRAMEBUFFER, input_fbo);
    glViewport(0, 0, 32, 32);
    glClearColor(0, 1, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glEnable(GL_SCISSOR_TEST);
    glScissor(0, 0, 32, split);
    glClearColor(1, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glDisable(GL_SCISSOR_TEST);
}

static int check_draw_after_failure(uint32_t capabilities);

static int check_temporal(uint32_t capabilities, int hdr)
{
    uint32_t stream = mglFXCreateTemporal(MGL_FX_ABI_VERSION_1);
    if (!stream) return 1;

    float vectors[32 * 32 * 2] = {0};
    float depth[32 * 32];
    float color[32 * 32 * 4];
    GLenum format = hdr ? GL_RGBA16F : GL_RGBA8;
    GLuint source = create_storage(format, 32, 1);
    GLuint rendered = create_storage(format, 32, 1);
    GLuint input_fbo = attach(rendered);
    GLuint depth_texture = create_storage(hdr ? GL_DEPTH_COMPONENT32F : GL_R32F, 32, 1);
    GLuint motion = create_storage(GL_RG16F, 32, 1);
    GLuint mask = (capabilities & MGL_FX_CAP_REACTIVE_MASK) ? create_storage(GL_R8, 32, 1) : 0;
    if (mask) upload(mask, 32, GL_RED, vectors);
    MGLFXTemporalFrame frame = {
        .structSize = sizeof(frame),
        .colorTexture = source,
        .depthTexture = depth_texture,
        .motionTexture = motion,
        .reactiveMaskTexture = mask,
        .motionScaleX = 1, .motionScaleY = 1
    };
    int failed;
    frame.outputTexture = source;
    failed = mglFXUpscaleTemporal(stream, &frame) != MGL_FX_INVALID_TEXTURE;
    const float magnitude = hdr ? 2.0f : 1.0f;
    // Keep one stream when switching output size to exercise automatic reset.
    for (unsigned pass = 0; pass < 2; ++pass) {
        unsigned width = pass ? 64 : 32;
        GLuint output = create_storage(format, width, 2);
        GLuint copy = create_storage(format, width, 1);
        float pixels[64 * 64 * 4] = {0};
        upload(output, width, GL_RGBA, pixels);
        upload(copy, width, GL_RGBA, pixels);
        const float marker[4] = {0, 0, 1, 1};
        glClearTexImage(output, 1, GL_RGBA, GL_FLOAT, marker);
        frame.outputTexture = output;
        for (unsigned sample = 0; sample < 3; ++sample) {
            unsigned split = 14 + 2 * sample;
            for (unsigned index = 0; index < 32u * 32u; ++index) {
                int lower = index / 32 < split;
                color[4 * index] = lower ? magnitude : 0;
                color[4 * index + 1] = lower ? 0 : magnitude;
                color[4 * index + 2] = 0;
                color[4 * index + 3] = 1;
                depth[index] = lower ? 0.4f : 0.6f;
                vectors[2 * index + 1] = sample ? (lower ? 2.0f : -0.5f) : 0;
            }
            // Switch row order mid-history, then start the resized stream with a rendered input.
            if (!hdr && ((pass == 0 && sample == 1) || (pass == 1 && sample != 1))) {
                draw_split(input_fbo, split);
                glBindFramebuffer(GL_FRAMEBUFFER, 0);
                frame.colorTexture = rendered;
            } else {
                upload(source, 32, GL_RGBA, color);
                frame.colorTexture = source;
            }
            upload(depth_texture, 32, hdr ? GL_DEPTH_COMPONENT : GL_RED, depth);
            upload(motion, 32, GL_RG, vectors);
            frame.flags = !pass && !sample ? MGL_FX_TEMPORAL_RESET : 0;
            frame.jitterX = sample & 1 ? 0.25f : -0.125f;
            frame.jitterY = sample & 1 ? -0.25f : 0.375f;
            int status = mglFXUpscaleTemporal(stream, &frame);
#ifdef MGL_TEST_FX_ENCODER_FAILURE
            if (!hdr && !pass && !sample) {
                failed |= status != MGL_FX_ENCODING_FAILED;
                failed |= check_draw_after_failure(0);
                status = mglFXUpscaleTemporal(stream, &frame);
            }
#endif
            if (status != MGL_FX_OK) {
                fprintf(stderr, "temporal hdr=%d width=%u sample=%u status=%d\n", hdr, width, sample, status);
                failed = 1;
                break;
            }
        }
        glCopyImageSubData(output, GL_TEXTURE_2D, 0, 0, 0, 0,
                           copy, GL_TEXTURE_2D, 0, 0, 0, 0, width, width, 1);
        glGetTextureImage(copy, 0, GL_RGBA, GL_FLOAT, sizeof(pixels), pixels);
        const float *bottom = pixels + ((width / 8) * width + width / 2) * 4;
        const float *top = pixels + ((width * 7 / 8) * width + width / 2) * 4;
        const float *center = pixels + ((width / 2) * width + width / 2) * 4;
        int rows_ok = center[0] > center[1] && bottom[0] > magnitude * 0.8f && bottom[1] < 0.2f &&
                      top[0] < 0.2f && top[1] > magnitude * 0.8f;
        fprintf(stderr, "temporal hdr=%d width=%u bottom=(%.3f,%.3f) top=(%.3f,%.3f)\n",
                hdr, width, bottom[0], bottom[1], top[0], top[1]);
        glGetTextureImage(output, 1, GL_RGBA, GL_FLOAT, sizeof(pixels), pixels);
        failed |= !rows_ok || pixels[0] != 0 || pixels[1] != 0 ||
                  pixels[2] != 1 || pixels[3] != 1 || glGetError() != GL_NO_ERROR;
        // Partial writes must not resurrect the pre-FX CPU shadow.
        glTextureSubImage2D(output, 0, 0, 0, 1, 1, GL_RGBA, GL_FLOAT, marker);
        glClearTexSubImage(output, 0, 1, 0, 0, 1, 1, 1, GL_RGBA, GL_FLOAT, marker);
        glClearTexImage(output, 1, GL_RGBA, GL_FLOAT, marker);
        glCopyImageSubData(output, GL_TEXTURE_2D, 0, 0, 0, 0,
                           copy, GL_TEXTURE_2D, 0, 0, 0, 0, width, width, 1);
        glGetTextureImage(copy, 0, GL_RGBA, GL_FLOAT, sizeof(pixels), pixels);
        if (pixels[2] != 1 || pixels[6] != 1 || bottom[0] < magnitude * 0.8f ||
            top[1] < magnitude * 0.8f || glGetError() != GL_NO_ERROR) {
            fprintf(stderr, "partial write mismatch blue=(%g,%g) red=%g green=%g\n",
                    pixels[2], pixels[6], bottom[0], top[1]);
            failed = 1;
        }
        glDeleteTextures(1, &copy);
        glDeleteTextures(1, &output);
    }
    failed |= mglFXDestroyTemporal(stream) != MGL_FX_OK;
    failed |= mglFXDestroyTemporal(stream) != MGL_FX_INVALID_CONFIGURATION;
    stream = mglFXCreateTemporal(MGL_FX_ABI_VERSION_1);
    failed |= !stream || mglFXDestroyTemporal(stream) != MGL_FX_OK;
    glDeleteFramebuffers(1, &input_fbo);
    GLuint inputs[] = {source, depth_texture, motion, mask, rendered};
    glDeleteTextures(5, inputs);
    return failed;
}

static int check_draw_after_failure(uint32_t capabilities)
{
    GLuint texture = create_texture(32, 32, 0);
    GLuint framebuffer = attach(texture), vao;
    glCreateVertexArrays(1, &vao);
    glBindVertexArray(vao);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glViewport(0, 0, 32, 32);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    const char *const sources[] = {
        "#version 450 core\nvoid main(){const vec2 p[3]=vec2[3](vec2(-1,-1),"
        "vec2(3,-1),vec2(-1,3));gl_Position=vec4(p[gl_VertexID],0,1);}",
        "#version 450 core\nlayout(location=0) out vec4 c;void main(){c=vec4(0,0,1,1);}"
    };
    GLuint shaders[] = {glCreateShader(GL_VERTEX_SHADER), glCreateShader(GL_FRAGMENT_SHADER)};
    GLuint program = glCreateProgram();
    for (unsigned stage = 0; stage < 2; ++stage) {
        glShaderSource(shaders[stage], 1, &sources[stage], NULL);
        glCompileShader(shaders[stage]);
        glAttachShader(program, shaders[stage]);
    }
    glLinkProgram(program);
    GLint linked = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    glUseProgram(program);

    int failed = !linked;
    if (capabilities & MGL_FX_CAP_TEMPORAL) {
        uint32_t stream = mglFXCreateTemporal(MGL_FX_ABI_VERSION_1);
        const MGLFXTemporalFrame frame = {.structSize = sizeof(frame), .colorTexture = texture,
            .depthTexture = texture, .motionTexture = texture, .outputTexture = texture};
        failed |= !stream || mglFXUpscaleTemporal(stream, &frame) != MGL_FX_INVALID_TEXTURE;
        if (stream) failed |= mglFXDestroyTemporal(stream) != MGL_FX_OK;
    } else if (capabilities & MGL_FX_CAP_SPATIAL) {
        failed |= mglFXUpscaleSpatial(MGL_FX_ABI_VERSION_1, texture, texture,
                                      MGL_FX_COLOR_PERCEPTUAL) != MGL_FX_INVALID_TEXTURE;
    }
    glDrawArrays(GL_TRIANGLES, 0, 3);
    unsigned char pixel[4] = {0};
    glReadPixels(16, 16, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, pixel);
    GLenum draw_error = glGetError();
    if (failed || pixel[0] || pixel[1] || pixel[2] != 255 || pixel[3] != 255 || draw_error) {
        fprintf(stderr, "post-failure draw linked=%d rgba=(%u,%u,%u,%u) error=%x\n",
                linked, pixel[0], pixel[1], pixel[2], pixel[3], draw_error);
        failed = 1;
    }
    glUseProgram(0);
    glDeleteProgram(program);
    for (unsigned stage = 0; stage < 2; ++stage) glDeleteShader(shaders[stage]);
    glDeleteVertexArrays(1, &vao);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    return failed;
}

static int check_spatial(void)
{
    GLuint source = create_texture(32, 32, 0);
    GLuint output = create_texture(64, 64, 1);
    GLuint render_output = create_texture(64, 64, 0);
    GLuint input_fbo = attach(source);
    GLuint output_fbo = attach(render_output);

    draw_split(input_fbo, 16);

    int failed = mglFXUpscaleSpatial(1, source, source, 0) != MGL_FX_INVALID_TEXTURE;
    failed |= mglFXUpscaleSpatial(1, source, output, 9) != MGL_FX_INVALID_CONFIGURATION;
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
    return failed;
}

static GLMContext create_context(void)
{
    GLMContext context = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV,
                                         GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
    if (context && CppCreateMGLRendererHeadless(context)) return context;
    if (context) destroyGLMContext(context);
    return NULL;
}

int main(void)
{
    const uint32_t abi = MGL_FX_ABI_VERSION_1;
    if (mglFXGetCapabilities(abi)) return EXIT_FAILURE;
    GLMContext context = create_context();
    if (!context) return EXIT_FAILURE;
    MGLsetCurrentContext(context);
    uint32_t capabilities = mglFXGetCapabilities(abi);
    int failed = mglFXGetCapabilities(0) != 0;
    if (!(capabilities & (MGL_FX_CAP_SPATIAL | MGL_FX_CAP_TEMPORAL))) {
        fprintf(stderr, "SKIP: MetalFX spatial and temporal are unavailable\n");
        destroyGLMContext(context);
        return failed ? EXIT_FAILURE : 77;
    }

#ifdef MGL_TEST_FX_ENCODER_FAILURE
    if (!(capabilities & MGL_FX_CAP_TEMPORAL)) {
        destroyGLMContext(context);
        return 77;
    }
#else
    if (capabilities & MGL_FX_CAP_SPATIAL) failed |= check_spatial();
#endif
    if (capabilities & MGL_FX_CAP_TEMPORAL) failed |= check_temporal(capabilities, 0);
    failed |= check_draw_after_failure(capabilities);

    uint32_t owned_stream = (capabilities & MGL_FX_CAP_TEMPORAL) ? mglFXCreateTemporal(abi) : 0;
    failed |= (capabilities & MGL_FX_CAP_TEMPORAL) && !owned_stream;
    GLMContext second = create_context();
    if (second) {
        MGLsetCurrentContext(second);
        uint32_t second_caps = mglFXGetCapabilities(abi);
        failed |= second_caps != capabilities;
        if (owned_stream) failed |= mglFXDestroyTemporal(owned_stream) != MGL_FX_INVALID_CONFIGURATION;
        if (second_caps & MGL_FX_CAP_TEMPORAL) failed |= check_temporal(second_caps, 1);
        if (second_caps & MGL_FX_CAP_SPATIAL) failed |= check_spatial();
        MGLsetCurrentContext(context);
        destroyGLMContext(second);
    } else {
        failed = 1;
    }
    MGLsetCurrentContext(context);
    if (owned_stream) failed |= mglFXDestroyTemporal(owned_stream) != MGL_FX_OK;
    destroyGLMContext(context);
    return failed ? EXIT_FAILURE : EXIT_SUCCESS;
}
