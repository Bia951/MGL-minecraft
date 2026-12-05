/* GPU request queue: dispatch, copy to a persistent read mapping, reset, then fence. */
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include "MGLContext.h"
#include "MGLRenderer.h"

static GLuint link_compute(const char *code)
{
    GLuint shader = glCreateShader(GL_COMPUTE_SHADER);
    glShaderSource(shader, 1, &code, NULL);
    glCompileShader(shader);
    GLuint program = glCreateProgram();
    glAttachShader(program, shader);
    glLinkProgram(program);
    glDeleteShader(shader);
    GLint linked = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (linked) return program;
    glDeleteProgram(program);
    return 0;
}

static int test_partial_upload(void)
{
    const GLbitfield flags = GL_MAP_WRITE_BIT | GL_MAP_PERSISTENT_BIT;
    uint32_t initial[8] = {0, 1, 2, 3, 4, 5, 6, 7};
    GLuint buffers[2];
    glCreateBuffers(2, buffers);
    glNamedBufferStorage(buffers[0], sizeof(initial), NULL, flags | GL_CLIENT_STORAGE_BIT);
    glNamedBufferStorage(buffers[1], sizeof(initial), initial, 0);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, buffers[1]);
    uint32_t *published = glMapNamedBufferRange(buffers[0], 0, sizeof(initial),
                                                flags | GL_MAP_FLUSH_EXPLICIT_BIT);
    GLuint writer = link_compute(
        "#version 430 core\nlayout(local_size_x=1) in;\n"
        "layout(std430,binding=0) buffer Data { uint data[8]; };\n"
        "void main() {\n"
        "    if (data[6] == 555u) data[5] = data[1] + data[3];\n"
        "    else data[6] = 555u;\n"
        "}\n");
    if (!published || !writer) return 1;

    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, buffers[1]);
    glUseProgram(writer);
    glDispatchCompute(1, 1, 1);
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
    published[0] = 100;
    published[1] = 200;
    glFlushMappedNamedBufferRange(buffers[0], 0, 8);
    published[1] = 999;
    glCopyNamedBufferSubData(buffers[0], buffers[1], 0, 4, 8);
    published[0] = 300;
    published[1] = 400;
    glFlushMappedNamedBufferRange(buffers[0], 0, 8);
    glCopyNamedBufferSubData(buffers[0], buffers[1], 0, 12, 8);
    glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT | GL_BUFFER_UPDATE_BARRIER_BIT);
    glDispatchCompute(1, 1, 1);
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
    glGetNamedBufferSubData(buffers[1], 0, sizeof(initial), initial);

    const uint32_t expected[8] = {0, 100, 200, 300, 400, 400, 555, 7};
    int failed = glGetError() != GL_NO_ERROR ||
                 memcmp(initial, expected, sizeof(initial)) != 0;
    fprintf(stderr, "[%s] partial SSBO uploads preserve published bytes and a GPU-written tail\n",
            failed ? "FAIL" : "PASS");

    glUseProgram(0);
    glDeleteProgram(writer);
    glUnmapNamedBuffer(buffers[0]);
    glDeleteBuffers(2, buffers);
    return failed;
}

static int test_upload_followed_by_cpu_writes(void)
{
    const GLbitfield uploadFlags = GL_MAP_WRITE_BIT | GL_MAP_PERSISTENT_BIT;
    const uint32_t original[] = {10, 20, 30, 40};
    GLuint buffers[2];
    glCreateBuffers(2, buffers);
    glNamedBufferStorage(buffers[0], sizeof(original), NULL, uploadFlags | GL_CLIENT_STORAGE_BIT);
    glNamedBufferStorage(buffers[1], sizeof(original), original,
                         GL_DYNAMIC_STORAGE_BIT | GL_MAP_WRITE_BIT);
    uint32_t *src = glMapNamedBufferRange(buffers[0], 0, sizeof(original),
                                         uploadFlags | GL_MAP_FLUSH_EXPLICIT_BIT);
    if (!src) return 1;
    memcpy(src, original, sizeof(original));
    glFlushMappedNamedBufferRange(buffers[0], 0, sizeof(original));
    const GLsizeiptr word = sizeof(uint32_t);

    glCopyNamedBufferSubData(buffers[0], buffers[1], 0, word, 2 * word);
    const uint32_t replacement = 99;
    glNamedBufferSubData(buffers[1], 2 * word, word, &replacement);

    glCopyNamedBufferSubData(buffers[0], buffers[1], 0, 3 * word, word);
    uint32_t *dst = glMapNamedBufferRange(buffers[1], 3 * word, word, GL_MAP_WRITE_BIT);
    if (!dst) return 1;
    *dst = 111;
    glUnmapNamedBuffer(buffers[1]);

    uint32_t actual[4] = {0};
    const uint32_t expected[4] = {10, 10, 99, 111};
    glGetNamedBufferSubData(buffers[1], 0, sizeof(actual), actual);
    int failed = glGetError() != GL_NO_ERROR || memcmp(actual, expected, sizeof(actual)) != 0;
    fprintf(stderr, "[%s] subdata and write mapping follow queued uploads\n",
            failed ? "FAIL" : "PASS");

    glCopyNamedBufferSubData(buffers[0], buffers[1], 0, 0, sizeof(original));
    glBindBuffer(GL_COPY_WRITE_BUFFER, buffers[1]);
    dst = glMapBuffer(GL_COPY_WRITE_BUFFER, GL_WRITE_ONLY);
    if (!dst) return 1;
    const uint32_t fullReplacement[] = {101, 102, 103, 104};
    memcpy(dst, fullReplacement, sizeof(fullReplacement));
    glUnmapBuffer(GL_COPY_WRITE_BUFFER);
    glGetNamedBufferSubData(buffers[1], 0, sizeof(actual), actual);
    int fullMapFailed = glGetError() != GL_NO_ERROR ||
                        memcmp(actual, fullReplacement, sizeof(actual)) != 0;
    fprintf(stderr, "[%s] full write mapping follows a queued upload\n",
            fullMapFailed ? "FAIL" : "PASS");
    glUnmapNamedBuffer(buffers[0]);
    glDeleteBuffers(2, buffers);
    return failed || fullMapFailed;
}

static int test_compute_upload_replacement(void)
{
    GLuint writer = link_compute(
        "#version 430 core\nlayout(local_size_x=1) in;\n"
        "layout(std430,binding=0) buffer Args { uint groups[4]; };\n"
        "void main() { groups[0] += 2u; }\n");
    GLuint consumer = link_compute(
        "#version 430 core\nlayout(local_size_x=1) in;\n"
        "layout(std430,binding=1) buffer Result { uint count; };\n"
        "void main() { atomicAdd(count, 1u); }\n");
    if (!writer || !consumer) return 1;

    GLuint buffers[3];
    const uint32_t data[] = {1, 1, 1, 0, 4, 1, 1, 0};
    uint32_t total = 0;
    GLbitfield flags = GL_MAP_WRITE_BIT | GL_MAP_PERSISTENT_BIT;
    glCreateBuffers(3, buffers);
    glNamedBufferStorage(buffers[0], sizeof(data), NULL, flags | GL_CLIENT_STORAGE_BIT);
    glNamedBufferStorage(buffers[1], sizeof(data) / 2, NULL, 0);
    glNamedBufferStorage(buffers[2], sizeof(total), &total, 0);
    uint32_t *mapped = glMapNamedBufferRange(buffers[0], 0, sizeof(data),
                                             flags | GL_MAP_FLUSH_EXPLICIT_BIT);
    if (!mapped) return 1;
    memcpy(mapped, data, sizeof(data));
    glFlushMappedNamedBufferRange(buffers[0], 0, sizeof(data));
    glBindBuffer(GL_DISPATCH_INDIRECT_BUFFER, buffers[1]);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, buffers[1]);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, buffers[2]);
    const GLsizeiptr bytes = sizeof(data) / 2;

    glCopyNamedBufferSubData(buffers[0], buffers[1], 0, 0, bytes);
    glUseProgram(writer);
    glDispatchCompute(1, 1, 1);
    glMemoryBarrier(GL_COMMAND_BARRIER_BIT | GL_SHADER_STORAGE_BARRIER_BIT);
    glUseProgram(consumer);
    glDispatchComputeIndirect(0);  /* old backing: 1 uploaded + 2 on GPU */
    glCopyNamedBufferSubData(buffers[0], buffers[1], bytes, 0, bytes);
    glDispatchComputeIndirect(0);  /* replacement backing: 4 uploaded */
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
    glGetNamedBufferSubData(buffers[2], 0, sizeof(total), &total);

    int failed = glGetError() != GL_NO_ERROR || total != 7;
    fprintf(stderr, "[%s] full SSBO upload preserves old GPU indirect dispatch and resets next dispatch: %u\n",
            failed ? "FAIL" : "PASS", total);

    /* A persistent upload buffer can also be writable storage. A later
     * copy must see the GPU write to its published contents. */
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, buffers[0]);
    glUseProgram(writer);
    glDispatchCompute(1, 1, 1);
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT | GL_SHADER_STORAGE_BARRIER_BIT);
    glCopyNamedBufferSubData(buffers[0], buffers[1], 0, 0, bytes);
    glUseProgram(consumer);
    glDispatchComputeIndirect(0);
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
    glGetNamedBufferSubData(buffers[2], 0, sizeof(total), &total);
    int sourceFailed = glGetError() != GL_NO_ERROR || total != 10;
    fprintf(stderr, "[%s] full upload observes writes through a source storage alias: %u\n",
            sourceFailed ? "FAIL" : "PASS", total);
    glUseProgram(0);
    glUnmapNamedBuffer(buffers[0]);
    glDeleteBuffers(3, buffers);
    glDeleteProgram(writer);
    glDeleteProgram(consumer);
    return failed || sourceFailed;
}

static int test_upload_replacement(void)
{
    const char *code =
        "#version 430 core\n"
        "layout(local_size_x=1) in;\n"
        "layout(std140,binding=0) uniform Data { uvec4 value; };\n"
        "layout(std430,binding=1) buffer Result { uint seen; uvec4 first; uvec4 second; };\n"
        "void main() { if (seen == 0u) first = value; else second = value; seen++; }\n";
    GLuint shader = glCreateShader(GL_COMPUTE_SHADER);
    glShaderSource(shader, 1, &code, NULL);
    glCompileShader(shader);
    GLuint program = glCreateProgram();
    glAttachShader(program, shader);
    glLinkProgram(program);
    GLint linked = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) return 1;

    const char *vertex_code =
        "#version 430 core\n"
        "void main() { vec2 p = vec2(gl_VertexID == 1 ? 3.0 : -1.0,"
        " gl_VertexID == 2 ? 3.0 : -1.0); gl_Position = vec4(p,0,1); }\n";
    const char *fragment_code =
        "#version 430 core\n"
        "layout(std140,binding=0) uniform Data { uvec4 value; };\n"
        "layout(location=0) out vec4 color;\n"
        "void main() { color = value.x == 1u ? vec4(1,0,0,1) : vec4(0,1,0,1); }\n";
    GLuint vs = glCreateShader(GL_VERTEX_SHADER), fs = glCreateShader(GL_FRAGMENT_SHADER);
    glShaderSource(vs, 1, &vertex_code, NULL);
    glShaderSource(fs, 1, &fragment_code, NULL);
    glCompileShader(vs);
    glCompileShader(fs);
    GLuint draw = glCreateProgram();
    glAttachShader(draw, vs);
    glAttachShader(draw, fs);
    glLinkProgram(draw);
    glGetProgramiv(draw, GL_LINK_STATUS, &linked);
    if (!linked) return 1;

    GLuint buffers[3];
    uint32_t initial[12] = {0};
    const uint32_t first[4] = {1, 2, 3, 4}, second[4] = {5, 6, 7, 8};
    GLbitfield storage = GL_MAP_WRITE_BIT | GL_MAP_PERSISTENT_BIT;
    glCreateBuffers(3, buffers);
    glNamedBufferStorage(buffers[0], sizeof(initial), initial, storage | GL_CLIENT_STORAGE_BIT);
    glNamedBufferStorage(buffers[1], sizeof(first), initial, 0);
    glNamedBufferStorage(buffers[2], sizeof(initial), initial, 0);
    uint32_t *upload = glMapNamedBufferRange(buffers[0], 0, sizeof(initial),
                                              storage | GL_MAP_FLUSH_EXPLICIT_BIT);
    if (!upload) return 1;
    memcpy(upload + 4, first, sizeof(first));
    memcpy(upload + 8, second, sizeof(second));
    glFlushMappedNamedBufferRange(buffers[0], sizeof(first), 2 * sizeof(first));
    glBindBufferBase(GL_UNIFORM_BUFFER, 0, buffers[1]);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 1, buffers[2]);
    glUseProgram(program);
    glCopyNamedBufferSubData(buffers[0], buffers[1], sizeof(first), 0, sizeof(first));
    glDispatchCompute(1, 1, 1);
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT | GL_SHADER_STORAGE_BARRIER_BIT);
    glCopyNamedBufferSubData(buffers[0], buffers[1], 2 * sizeof(second), 0, sizeof(second));
    glDispatchCompute(1, 1, 1);
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
    uint32_t out[12] = {0};
    glGetNamedBufferSubData(buffers[2], 0, sizeof(out), out);
    int failed = glGetError() != GL_NO_ERROR || out[0] != 2 ||
                 memcmp(out + 4, first, sizeof(first)) ||
                 memcmp(out + 8, second, sizeof(second));
    fprintf(stderr, "[%s] consecutive dispatches observe their own uploaded buffer contents\n",
            failed ? "FAIL" : "PASS");

    GLuint fbo, texture, vao;
    glGenFramebuffers(1, &fbo);
    glGenTextures(1, &texture);
    glGenVertexArrays(1, &vao);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 8, 4, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return 1;
    glBindVertexArray(vao);
    glUseProgram(draw);
    glViewport(0, 0, 4, 4);
    glCopyNamedBufferSubData(buffers[0], buffers[1], sizeof(first), 0, sizeof(first));
    glDrawArrays(GL_TRIANGLES, 0, 3);
    glCopyNamedBufferSubData(buffers[0], buffers[1], 2 * sizeof(second), 0, sizeof(second));
    glViewport(4, 0, 4, 4);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    unsigned char pixels[8 * 4 * 4] = {0};
    glReadPixels(0, 0, 8, 4, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
    const unsigned char *left = pixels + 4 * (2 * 8 + 1);
    const unsigned char *right = pixels + 4 * (2 * 8 + 5);
    int draw_failed = glGetError() != GL_NO_ERROR ||
                      left[0] != 255 || left[1] != 0 || right[0] != 0 || right[1] != 255;
    fprintf(stderr, "[%s] draws before and after copy retain distinct UBO contents\n",
            draw_failed ? "FAIL" : "PASS");

    const char *store_code =
        "#version 430 core\n"
        "layout(std430,binding=3) buffer Tiny { uint value; };\n"
        "layout(location=0) out vec4 color;\n"
        "void main() { atomicAdd(value, 1u); color = vec4(1); }\n";
    GLuint store_shader = glCreateShader(GL_FRAGMENT_SHADER);
    glShaderSource(store_shader, 1, &store_code, NULL);
    glCompileShader(store_shader);
    GLuint store_program = glCreateProgram();
    glAttachShader(store_program, vs);
    glAttachShader(store_program, store_shader);
    glLinkProgram(store_program);
    glGetProgramiv(store_program, GL_LINK_STATUS, &linked);
    if (!linked) return 1;
    GLuint tiny;
    glCreateBuffers(1, &tiny);
    glNamedBufferStorage(tiny, sizeof(uint32_t), NULL, 0);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 3, tiny);
    glCopyNamedBufferSubData(buffers[0], tiny, sizeof(first), 0, sizeof(uint32_t));
    glUseProgram(store_program);
    glViewport(0, 0, 1, 1);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
    uint32_t value = 0;
    glGetNamedBufferSubData(tiny, 0, sizeof(value), &value);
    int store_failed = glGetError() != GL_NO_ERROR || value != first[0] + 1;
    fprintf(stderr, "[%s] fragment store to a four-byte upload destination: %u\n",
            store_failed ? "FAIL" : "PASS", value);
    glDeleteBuffers(1, &tiny);
    glDeleteProgram(store_program);
    glDeleteShader(store_shader);
    glDeleteFramebuffers(1, &fbo);
    glDeleteTextures(1, &texture);
    glDeleteVertexArrays(1, &vao);
    glUseProgram(0);
    glUnmapNamedBuffer(buffers[0]);
    glDeleteBuffers(3, buffers);
    glDeleteProgram(program);
    glDeleteShader(shader);
    glDeleteProgram(draw);
    glDeleteShader(vs);
    glDeleteShader(fs);
    return failed || draw_failed || store_failed;
}

int main(void)
{
    GLMContext ctx = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV,
                                     GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
    if (!ctx || !CppCreateMGLRendererHeadless(ctx)) return 1;
    MGLsetCurrentContext(ctx);

    const char *source =
        "#version 430 core\n"
        "layout(local_size_x=32) in;\n"
        "layout(std430,binding=0) buffer Results { uint values[32]; };\n"
        "void main() { values[gl_LocalInvocationID.x] = 100u + gl_LocalInvocationID.x; }\n";
    GLuint shader = glCreateShader(GL_COMPUTE_SHADER);
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    GLuint program = glCreateProgram();
    glAttachShader(program, shader);
    glLinkProgram(program);
    GLint linked = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) return 1;

    GLuint buffers[2];
    uint32_t zeros[32] = {0};
    GLbitfield readFlags = GL_MAP_READ_BIT | GL_MAP_PERSISTENT_BIT;
    glCreateBuffers(2, buffers);
    glNamedBufferStorage(buffers[0], sizeof(zeros), zeros, 0);
    glNamedBufferStorage(buffers[1], sizeof(zeros), zeros, readFlags);
    const uint32_t *download = glMapNamedBufferRange(buffers[1], 0, sizeof(zeros), readFlags);
    if (!download) return 1;

    glUseProgram(program);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, buffers[0]);
    glDispatchCompute(1, 1, 1);
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
    glCopyNamedBufferSubData(buffers[0], buffers[1], 0, 0, sizeof(zeros));
    glClearNamedBufferSubData(buffers[0], GL_R32UI, 0, sizeof(zeros),
                              GL_RED_INTEGER, GL_UNSIGNED_INT, NULL);

    glMemoryBarrier(GL_CLIENT_MAPPED_BUFFER_BARRIER_BIT);
    GLsync sync = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
    GLenum wait = glClientWaitSync(sync, GL_SYNC_FLUSH_COMMANDS_BIT, 2000000000ull);
    int failed = (wait != GL_ALREADY_SIGNALED && wait != GL_CONDITION_SATISFIED) ||
                 glGetError() != GL_NO_ERROR;
    for (unsigned i = 0; i < 32; i++) {
        if (download[i] != 100u + i) failed = 1;
    }
    fprintf(stderr, "[%s] GPU copy before reset: first=%u last=%u\n",
            failed ? "FAIL" : "PASS", download[0], download[31]);
    glDeleteSync(sync);

    /* A server-side clear of a mapped destination preserves both the
     * mapping address and the bytes outside its target range. */
    glClearNamedBufferSubData(buffers[1], GL_R32UI, sizeof(uint32_t), sizeof(uint32_t),
                              GL_RED_INTEGER, GL_UNSIGNED_INT, NULL);
    glMemoryBarrier(GL_CLIENT_MAPPED_BUFFER_BARRIER_BIT);
    glFinish();
    void *mappedAddress = NULL;
    glGetNamedBufferPointerv(buffers[1], GL_BUFFER_MAP_POINTER, &mappedAddress);
    int clearFailed = glGetError() != GL_NO_ERROR || mappedAddress != download ||
                      download[0] != 100u || download[1] != 0u || download[2] != 102u;
    fprintf(stderr, "[%s] partial clear preserves live read mapping\n",
            clearFailed ? "FAIL" : "PASS");

    glUnmapNamedBuffer(buffers[1]);
    glDeleteBuffers(2, buffers);
    glDeleteProgram(program);
    glDeleteShader(shader);
    int uploadFailed = test_upload_replacement();
    int computeUploadFailed = test_compute_upload_replacement();
    int partialUploadFailed = test_partial_upload();
    int cpuWriteFailed = test_upload_followed_by_cpu_writes();
    return failed || clearFailed || uploadFailed || computeUploadFailed ||
           partialUploadFailed || cpuWriteFailed;
}
