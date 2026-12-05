/* Reproduces the buffer upload and reuse pattern used by streaming chunk meshes.
 * Build: make test-mapped-vertex
 * Run: DYLD_LIBRARY_PATH=build build/test_mapped_vertex
 */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <stdlib.h>
#include "mgl_types_sync.h"
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include "MGLContext.h"
#include "MGLRenderer.h"

typedef struct Vertex {
    float x, y;
    float r, g, b;
} Vertex;

static GLuint shader(GLenum type, const char *source)
{
    GLuint handle = glCreateShader(type);
    glShaderSource(handle, 1, &source, NULL);
    glCompileShader(handle);
    GLint ok = 0;
    glGetShaderiv(handle, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[2048] = {0};
        glGetShaderInfoLog(handle, sizeof(log), NULL, log);
        fprintf(stderr, "shader compile failed: %s\n", log);
        return 0;
    }
    return handle;
}

static GLuint program(void)
{
    const char *vs = "#version 330 core\n"
                     "layout(location=3) in vec2 position;\n"
                     "layout(location=7) in vec3 color;\n"
                     "out vec3 vertexColor;\n"
                     "void main() { gl_Position=vec4(position,0,1); vertexColor=color; }\n";
    const char *fs = "#version 330 core\n"
                     "in vec3 vertexColor; out vec4 fragmentColor;\n"
                     "void main() { fragmentColor=vec4(vertexColor,1); }\n";
    GLuint vert = shader(GL_VERTEX_SHADER, vs);
    GLuint frag = shader(GL_FRAGMENT_SHADER, fs);
    if (!vert || !frag) return 0;
    GLuint handle = glCreateProgram();
    glAttachShader(handle, vert);
    glAttachShader(handle, frag);
    glLinkProgram(handle);
    GLint ok = 0;
    glGetProgramiv(handle, GL_LINK_STATUS, &ok);
    glDeleteShader(vert);
    glDeleteShader(frag);
    if (!ok) {
        char log[2048] = {0};
        glGetProgramInfoLog(handle, sizeof(log), NULL, log);
        fprintf(stderr, "program link failed: %s\n", log);
        return 0;
    }
    return handle;
}

static void triangle(Vertex *vertices, float center, float red, float green)
{
    const float xy[3][2] = {{-0.28f,-0.30f}, {0.28f,-0.30f}, {0.0f,0.30f}};
    for (int i = 0; i < 3; ++i) {
        vertices[i] = (Vertex){center + xy[i][0], xy[i][1], red, green, 0.0f};
    }
}

static int expect_color(const unsigned char *pixels, int x, int y,
                        int red, int green, const char *label)
{
    const unsigned char *p = pixels + ((y * 64 + x) * 4);
    int ok = red ? (p[0] > 200 && p[1] < 40) :
                   (p[1] > 200 && p[0] < 40);
    fprintf(stderr, "%s: %s (rgba=%u,%u,%u,%u)\n", label,
            ok ? "PASS" : "FAIL", p[0], p[1], p[2], p[3]);
    return ok;
}

static int expect_rgb(const unsigned char *pixels, int x, int y,
                      int red, int green, int blue, const char *label)
{
    const unsigned char *p = pixels + ((y * 64 + x) * 4);
    int ok = (red ? p[0] > 200 : p[0] < 40) &&
             (green ? p[1] > 200 : p[1] < 40) &&
             (blue ? p[2] > 200 : p[2] < 40);
    fprintf(stderr, "%s: %s (rgba=%u,%u,%u,%u)\n", label,
            ok ? "PASS" : "FAIL", p[0], p[1], p[2], p[3]);
    return ok;
}

static int check_layout_pixels(unsigned char *pixels,
                               int left_r, int left_g, int left_b,
                               int right_r, int right_g, int right_b,
                               const char *label)
{
    glClear(GL_COLOR_BUFFER_BIT);
    glDrawArrays(GL_TRIANGLES, 0, 6);
    glFinish();
    glReadPixels(0, 0, 64, 64, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    int ok = expect_rgb(pixels, 16, 30, left_r, left_g, left_b, label);
    ok &= expect_rgb(pixels, 47, 30, right_r, right_g, right_b, label);
    GLenum error = glGetError();
    if (error != GL_NO_ERROR) fprintf(stderr, "%s: GL error 0x%x\n", label, error);
    return ok && error == GL_NO_ERROR;
}

static int test_vertex_layout_switch(GLuint vao, unsigned char *pixels)
{
    Vertex shared[7] = {{0}};
    triangle(&shared[1], -0.48f, 1.0f, 0.0f);
    triangle(&shared[4], 0.48f, 0.0f, 1.0f);
    GLuint shared_vbo, position_vbo, color_vbo;
    glGenBuffers(1, &shared_vbo);
    glBindVertexArray(vao);
    glBindBuffer(GL_ARRAY_BUFFER, shared_vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(shared), shared, GL_STATIC_DRAW);
    glEnableVertexAttribArray(3);
    glVertexAttribPointer(3, 2, GL_FLOAT, GL_FALSE, sizeof(Vertex), (void *)(uintptr_t)sizeof(Vertex));
    glEnableVertexAttribArray(7);
    glVertexAttribPointer(7, 3, GL_FLOAT, GL_FALSE, sizeof(Vertex), (void *)(uintptr_t)(sizeof(Vertex) + 8));
    int ok = check_layout_pixels(pixels, 1, 0, 0, 0, 1, 0,
                                 "sparse shared VBO with prefix offset");

    float positions[2 + 12] = {0};
    Vertex left[3], right[3];
    triangle(left, -0.48f, 0.0f, 0.0f);
    triangle(right, 0.48f, 0.0f, 0.0f);
    for (int i = 0; i < 3; ++i) {
        positions[2 + i * 2] = left[i].x;
        positions[2 + i * 2 + 1] = left[i].y;
        positions[2 + 6 + i * 2] = right[i].x;
        positions[2 + 6 + i * 2 + 1] = right[i].y;
    }
    float colors[8 + 6 * 4] = {0};
    const float separate_colors[6][4] = {
        {0,0,1,0}, {0,0,1,0}, {0,0,1,0},
        {1,1,0,0}, {1,1,0,0}, {1,1,0,0}
    };
    memcpy((char *)colors + 8, separate_colors, sizeof(separate_colors));
    glGenBuffers(1, &position_vbo);
    glBindBuffer(GL_ARRAY_BUFFER, position_vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(positions), positions, GL_STATIC_DRAW);
    glVertexAttribPointer(3, 2, GL_FLOAT, GL_FALSE, 2 * sizeof(float), (void *)(uintptr_t)8);
    glGenBuffers(1, &color_vbo);
    glBindBuffer(GL_ARRAY_BUFFER, color_vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(colors), colors, GL_STATIC_DRAW);
    glVertexAttribPointer(7, 3, GL_FLOAT, GL_FALSE, 4 * sizeof(float), (void *)(uintptr_t)8);
    ok &= check_layout_pixels(pixels, 0, 0, 1, 1, 1, 0,
                              "sparse separate VBOs with distinct stride and offset");

    glDisableVertexAttribArray(7);
    glVertexAttrib3f(7, 0.0f, 1.0f, 1.0f);
    ok &= check_layout_pixels(pixels, 0, 1, 1, 0, 1, 1,
                              "disabled sparse color uses current value");

    glBindBuffer(GL_ARRAY_BUFFER, shared_vbo);
    glEnableVertexAttribArray(7);
    glVertexAttribPointer(3, 2, GL_FLOAT, GL_FALSE, sizeof(Vertex), (void *)(uintptr_t)sizeof(Vertex));
    glVertexAttribPointer(7, 3, GL_FLOAT, GL_FALSE, sizeof(Vertex), (void *)(uintptr_t)(sizeof(Vertex) + 8));
    ok &= check_layout_pixels(pixels, 1, 0, 0, 0, 1, 0,
                              "return to sparse shared VBO layout");
    glDeleteBuffers(1, &shared_vbo);
    glDeleteBuffers(1, &position_vbo);
    glDeleteBuffers(1, &color_vbo);
    return ok;
}

/* Consecutive fences must retain independent lifetimes and cover newly encoded
 * render and mipmap work. Inspect backing identity only for the opt-in path. */
static int test_consecutive_fences(GLuint vao, unsigned char *pixels)
{
    const char *flag = getenv("MGL_EMPTY_FENCE_REUSE");
    int reuse = flag && strcmp(flag, "1") == 0;
    Vertex vertices[6];
    triangle(vertices, -0.48f, 0.0f, 1.0f);
    triangle(vertices + 3, 0.48f, 1.0f, 0.0f);
    GLuint vbo;
    glGenBuffers(1, &vbo);
    glBindVertexArray(vao);
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(vertices), vertices, GL_STATIC_DRAW);
    glVertexAttribPointer(3, 2, GL_FLOAT, GL_FALSE, sizeof(Vertex), (void *)0);
    glVertexAttribPointer(7, 3, GL_FLOAT, GL_FALSE, sizeof(Vertex), (void *)(uintptr_t)8);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    /* The fence may need to preserve an earlier independently submitted CB. */
    glFlush();
    GLsync first = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    GLsync second = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    GLsync third = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    int ok = first && second && third;
    if (!ok) return 0;
    if (reuse) {
        int same = ((Sync *)first)->mtl_command_buffer &&
                   ((Sync *)first)->mtl_command_buffer == ((Sync *)second)->mtl_command_buffer &&
                   ((Sync *)first)->mtl_command_buffer == ((Sync *)third)->mtl_command_buffer;
        fprintf(stderr, "consecutive fence backing reuse: %s\n", same ? "PASS" : "FAIL");
        ok &= same;
    }
    glDeleteSync(first);
    glDeleteSync(second);
    GLenum wait = glClientWaitSync(third, GL_SYNC_FLUSH_COMMANDS_BIT, 5000000000ull);
    ok &= wait == GL_ALREADY_SIGNALED || wait == GL_CONDITION_SATISFIED;
    glDrawArrays(GL_TRIANGLES, 3, 3);
    GLsync after_draw = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    if (!after_draw) return 0;
    if (reuse) {
        int different = ((Sync *)third)->mtl_command_buffer != ((Sync *)after_draw)->mtl_command_buffer;
        fprintf(stderr, "draw invalidates fence reuse: %s\n", different ? "PASS" : "FAIL");
        ok &= different;
    }
    glDeleteSync(third);
    wait = glClientWaitSync(after_draw, GL_SYNC_FLUSH_COMMANDS_BIT, 5000000000ull);
    ok &= wait == GL_ALREADY_SIGNALED || wait == GL_CONDITION_SATISFIED;
    glReadPixels(0, 0, 64, 64, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    ok &= expect_color(pixels, 16, 30, 0, 1, "duplicate fence survives earlier sync deletion");
    ok &= expect_color(pixels, 47, 30, 1, 0, "new draw is covered by later fence");
    glDeleteSync(after_draw);

    GLsync before_clear = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    glClearColor(0, 0, 1, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    GLsync after_clear = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    if (!before_clear || !after_clear) return 0;
    if (reuse) ok &= ((Sync *)before_clear)->mtl_command_buffer != ((Sync *)after_clear)->mtl_command_buffer;
    glDeleteSync(before_clear);
    wait = glClientWaitSync(after_clear, GL_SYNC_FLUSH_COMMANDS_BIT, 5000000000ull);
    ok &= wait == GL_ALREADY_SIGNALED || wait == GL_CONDITION_SATISFIED;
    glReadPixels(0, 0, 64, 64, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    ok &= expect_rgb(pixels, 32, 32, 0, 0, 1, "clear-only work invalidates fence reuse");
    glDeleteSync(after_clear);

    GLuint texture;
    unsigned char blue[4 * 4 * 4];
    for (unsigned i = 0; i < sizeof(blue); i += 4) {
        blue[i] = blue[i + 1] = 0; blue[i + 2] = blue[i + 3] = 255;
    }
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexStorage2D(GL_TEXTURE_2D, 2, GL_RGBA8, 4, 4);
    glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 4, 4, GL_RGBA, GL_UNSIGNED_BYTE, blue);
    GLsync before_mips = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    glGenerateMipmap(GL_TEXTURE_2D);
    GLsync after_mips = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    if (!before_mips || !after_mips) return 0;
    if (reuse) ok &= ((Sync *)before_mips)->mtl_command_buffer != ((Sync *)after_mips)->mtl_command_buffer;
    glDeleteSync(before_mips);
    wait = glClientWaitSync(after_mips, GL_SYNC_FLUSH_COMMANDS_BIT, 5000000000ull);
    ok &= wait == GL_ALREADY_SIGNALED || wait == GL_CONDITION_SATISFIED;
    unsigned char mip[2 * 2 * 4] = {0};
    glGetTexImage(GL_TEXTURE_2D, 1, GL_RGBA, GL_UNSIGNED_BYTE, mip);
    int mip_ok = 1;
    for (unsigned i = 0; i < sizeof(mip); i += 4)
        mip_ok &= mip[i] == 0 && mip[i + 1] == 0 && mip[i + 2] == 255 && mip[i + 3] == 255;
    fprintf(stderr, "mipmap work after fence: %s\n", mip_ok ? "PASS" : "FAIL");
    ok &= mip_ok;
    glDeleteSync(after_mips);

    GLsync before_upload = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    GLuint pbo;
    glGenBuffers(1, &pbo);
    glBindBuffer(GL_PIXEL_UNPACK_BUFFER, pbo);
    for (unsigned i = 0; i < sizeof(blue); i += 4) {
        blue[i] = blue[i + 2] = 0; blue[i + 1] = blue[i + 3] = 255;
    }
    glBufferData(GL_PIXEL_UNPACK_BUFFER, sizeof(blue), blue, GL_STREAM_DRAW);
    extern uint64_t mglFenceWorkSerial(void);
    uint64_t before_serial = mglFenceWorkSerial();
    glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 4, 4, GL_RGBA, GL_UNSIGNED_BYTE, (void *)0);
    uint64_t after_serial = mglFenceWorkSerial();
    GLsync after_upload = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    if (!before_upload || !after_upload) return 0;
    if (reuse && before_serial != after_serial)
        ok &= ((Sync *)before_upload)->mtl_command_buffer != ((Sync *)after_upload)->mtl_command_buffer;
    glDeleteSync(before_upload);
    wait = glClientWaitSync(after_upload, GL_SYNC_FLUSH_COMMANDS_BIT, 5000000000ull);
    ok &= wait == GL_ALREADY_SIGNALED || wait == GL_CONDITION_SATISFIED;
    glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
    unsigned char uploaded[sizeof(blue)];
    glGetTexImage(GL_TEXTURE_2D, 0, GL_RGBA, GL_UNSIGNED_BYTE, uploaded);
    int upload_ok = memcmp(uploaded, blue, sizeof(blue)) == 0;
    fprintf(stderr, "PBO upload after fence: %s (new GPU encoder=%d)\n",
            upload_ok ? "PASS" : "FAIL", before_serial != after_serial);
    ok &= upload_ok;
    glDeleteSync(after_upload);
    glDeleteBuffers(1, &pbo);
    glDeleteTextures(1, &texture);
    glDeleteBuffers(1, &vbo);
    glClearColor(0, 0, 0, 1);
    return ok && glGetError() == GL_NO_ERROR;
}

int main(void)
{
    GLMContext ctx = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV,
                                     GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
    if (!ctx || !CppCreateMGLRendererHeadless(ctx)) return 1;
    MGLsetCurrentContext(ctx);

    GLuint fbo, texture, vao, vbo;
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 64, 64, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return 2;
    glViewport(0, 0, 64, 64);
    glClearColor(0, 0, 0, 1);

    GLuint prog = program();
    if (!prog) return 3;
    glUseProgram(prog);
    glGenVertexArrays(1, &vao);
    glBindVertexArray(vao);
    glGenBuffers(1, &vbo);
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glEnableVertexAttribArray(3);
    glVertexAttribPointer(3, 2, GL_FLOAT, GL_FALSE, sizeof(Vertex), (void *)0);
    glEnableVertexAttribArray(7);
    glVertexAttribPointer(7, 3, GL_FLOAT, GL_FALSE, sizeof(Vertex), (void *)(uintptr_t)8);

    /* Nonpersistent map/unmap must publish CPU shadow data to Metal. */
    glBufferData(GL_ARRAY_BUFFER, sizeof(Vertex) * 3, NULL, GL_STREAM_DRAW);
    Vertex *mapped = glMapBufferRange(GL_ARRAY_BUFFER, 0, sizeof(Vertex) * 3,
                                      GL_MAP_WRITE_BIT | GL_MAP_INVALIDATE_BUFFER_BIT);
    if (!mapped) return 4;
    triangle(mapped, -0.48f, 0.0f, 1.0f);
    if (!glUnmapBuffer(GL_ARRAY_BUFFER)) return 5;
    glClear(GL_COLOR_BUFFER_BIT);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    glFinish();
    unsigned char pixels[64 * 64 * 4];
    glReadPixels(0, 0, 64, 64, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    int ok = expect_color(pixels, 16, 30, 0, 1, "nonpersistent map/unmap VBO");
    glDeleteBuffers(1, &vbo);

    /* A fence must include deferred draws before the persistent ring is reused. */
    glGenBuffers(1, &vbo);
    glBindBuffer(GL_ARRAY_BUFFER, vbo);
    glVertexAttribPointer(3, 2, GL_FLOAT, GL_FALSE, sizeof(Vertex), (void *)0);
    glVertexAttribPointer(7, 3, GL_FLOAT, GL_FALSE, sizeof(Vertex), (void *)(uintptr_t)8);
    glBufferStorage(GL_ARRAY_BUFFER, sizeof(Vertex) * 3, NULL,
                    GL_MAP_WRITE_BIT | GL_MAP_PERSISTENT_BIT | GL_CLIENT_STORAGE_BIT);
    mapped = glMapBufferRange(GL_ARRAY_BUFFER, 0, sizeof(Vertex) * 3,
                              GL_MAP_WRITE_BIT | GL_MAP_PERSISTENT_BIT |
                              GL_MAP_FLUSH_EXPLICIT_BIT);
    if (!mapped) return 6;
    glClear(GL_COLOR_BUFFER_BIT);
    triangle(mapped, -0.48f, 0.0f, 1.0f);
    glFlushMappedBufferRange(GL_ARRAY_BUFFER, 0, sizeof(Vertex) * 3);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    GLsync fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    GLenum wait = glClientWaitSync(fence, GL_SYNC_FLUSH_COMMANDS_BIT, 5000000000ull);
    if (wait != GL_ALREADY_SIGNALED && wait != GL_CONDITION_SATISFIED) {
        fprintf(stderr, "fence wait failed: 0x%x\n", wait);
        return 7;
    }
    glDeleteSync(fence);
    triangle(mapped, 0.48f, 1.0f, 0.0f);
    glFlushMappedBufferRange(GL_ARRAY_BUFFER, 0, sizeof(Vertex) * 3);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    glFinish();
    glReadPixels(0, 0, 64, 64, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    ok &= expect_color(pixels, 16, 30, 0, 1, "persistent VBO before fence");
    ok &= expect_color(pixels, 47, 30, 1, 0, "persistent VBO after fence");
    GLenum error = glGetError();
    if (error != GL_NO_ERROR) fprintf(stderr, "GL error: 0x%x\n", error);
    ok &= error == GL_NO_ERROR;
    glUnmapBuffer(GL_ARRAY_BUFFER);
    glDeleteBuffers(1, &vbo);
    ok &= test_vertex_layout_switch(vao, pixels);
    ok &= test_consecutive_fences(vao, pixels);
    glDeleteVertexArrays(1, &vao);
    glDeleteProgram(prog);
    glDeleteFramebuffers(1, &fbo);
    glDeleteTextures(1, &texture);
    return ok ? 0 : 8;
}
