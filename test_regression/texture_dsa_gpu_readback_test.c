/* DSA readback must observe GPU writes, including the atlas-baking pattern. */
#include <stdio.h>
#include <string.h>
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include "MGLContext.h"
#include "MGLRenderer.h"
static int failures;
static void check_pixels(const char *name, const unsigned char *pixels, int count) {
    int ok=glGetError()==GL_NO_ERROR;
    for(int i=0;i<count;i++) if(pixels[4*i]!=51 || pixels[4*i+1]!=102 || pixels[4*i+2]!=153 || pixels[4*i+3]!=255) ok=0;
    fprintf(stderr,"[%s] %s first=%u,%u,%u,%u\n",ok?"PASS":"FAIL",name,pixels[0],pixels[1],pixels[2],pixels[3]);failures+=!ok;
}

static int check_partial_framebuffer_copy(GLuint fbo)
{
    GLuint textures[2];
    const GLfloat black[] = {0, 0, 0, 1};
    const GLfloat red[] = {1, 0, 0, 1};
    glCreateTextures(GL_TEXTURE_2D, 2, textures);
    for (int i = 0; i < 2; i++)
        glTextureStorage2D(textures[i], 1, GL_RGBA8, 6, 5);

    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glNamedFramebufferTexture(fbo, GL_COLOR_ATTACHMENT0, textures[1], 0);
    glViewport(0, 0, 6, 5);
    glClearBufferfv(GL_COLOR, 0, black);
    glNamedFramebufferTexture(fbo, GL_COLOR_ATTACHMENT0, textures[0], 0);
    glClearBufferfv(GL_COLOR, 0, red);
    glReadBuffer(GL_COLOR_ATTACHMENT0);
    glBindTexture(GL_TEXTURE_2D, textures[1]);
    glCopyTexSubImage2D(GL_TEXTURE_2D, 0, 2, 1, 1, 1, 3, 3);

    GLubyte pixels[5][6][4] = {0};
    glGetTextureImage(textures[1], 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
    int failed = glGetError() != GL_NO_ERROR;
    for (int y = 0; y < 5; y++) {
        for (int x = 0; x < 6; x++) {
            const GLubyte expected[] = {x >= 2 && x < 5 && y >= 1 && y < 4 ? 255 : 0, 0, 0, 255};
            failed |= memcmp(pixels[y][x], expected, sizeof(expected)) != 0;
        }
    }
    const GLubyte green[] = {0,255,0,255};
    glClearTexSubImage(textures[1], 0, 2,1,0, 1,1,1, GL_RGBA, GL_UNSIGNED_BYTE, green);
    glGetTextureImage(textures[1], 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
    failed |= glGetError() || memcmp(pixels[1][2], green, 4) || pixels[3][2][0] != 255;
    glNamedFramebufferTexture(fbo, GL_COLOR_ATTACHMENT0, 0, 0);
    glDeleteTextures(2, textures);
    fprintf(stderr, "[%s] partial framebuffer copy preserves surrounding texels\n",
            failed ? "FAIL" : "PASS");
    return failed;
}

static GLuint link_compute(const char *source)
{
    GLuint shader = glCreateShader(GL_COMPUTE_SHADER);
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    GLint compiled = GL_FALSE;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
    if (!compiled) {
        char log[2048] = {0};
        glGetShaderInfoLog(shader, sizeof(log), NULL, log);
        fprintf(stderr, "compute shader compile failed: %s\n", log);
        glDeleteShader(shader);
        return 0;
    }
    GLuint program = glCreateProgram();
    glAttachShader(program, shader);
    glLinkProgram(program);
    GLint linked = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) {
        char log[2048] = {0};
        glGetProgramInfoLog(program, sizeof(log), NULL, log);
        fprintf(stderr, "compute program link failed: %s\n", log);
        glDeleteProgram(program);
        program = 0;
    }
    glDeleteShader(shader);
    return program;
}

static void check_unpack_conversion(void)
{
    // Sample the Metal backing, since a direct read can use the CPU shadow.
    GLuint program = link_compute(
        "#version 450 core\n"
        "layout(local_size_x=1, local_size_y=1) in;\n"
        "layout(binding=0) uniform sampler2D src;\n"
        "layout(rgba8,binding=1) uniform writeonly image2D dst;\n"
        "void main(){ivec2 p=ivec2(gl_GlobalInvocationID.xy);"
        "imageStore(dst,p,texelFetch(src,p,0));}\n");
    if (!program) { ++failures; return; }
    const struct { GLenum storage, format; const char *name; } cases[] = {
        {GL_RGBA8, GL_RGBA, "direct RGBA8"},
        {GL_RGBA8, GL_BGRA, "BGRA to RGBA8"},
        {GL_RGB8, GL_RGBA, "RGBA to RGB8"},
        {GL_RGB16F, GL_RGBA, "RGBA to RGB16F"},
        {GL_RGB32F, GL_RGBA, "RGBA to RGB32F"},
    };
    GLuint dst, pbo;
    glCreateBuffers(1, &pbo);
    glCreateTextures(GL_TEXTURE_2D, 1, &dst);
    glTextureStorage2D(dst, 1, GL_RGBA8, 3, 2);
    glUseProgram(program);
    glBindImageTexture(1, dst, 0, GL_FALSE, 0, GL_WRITE_ONLY, GL_RGBA8);
    for (size_t i = 0; i < sizeof(cases)/sizeof(cases[0]); ++i) {
        GLuint src;
        glCreateTextures(GL_TEXTURE_2D, 1, &src);
        glTextureStorage2D(src, 1, cases[i].storage, 3, 2);
        glBindTextureUnit(0, src);
        GLubyte input[2][5][4] = {0};
        for (int y = 0; y < 2; ++y) {
            for (int x = 1; x <= 3; ++x) {
                int bgra = cases[i].format == GL_BGRA;
                input[y][x][0] = bgra ? 153 : 51;
                input[y][x][1] = 102 + 10 * i + y * 3 + x;
                input[y][x][2] = bgra ? 51 : 153;
                input[y][x][3] = cases[i].storage == GL_RGBA8 ? 255 : 17;
            }
        }
        glNamedBufferData(pbo, sizeof(input), input, GL_STATIC_DRAW);
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, pbo);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, 5);
        glTextureSubImage2D(src, 0, 0, 0, 3, 2, cases[i].format, GL_UNSIGNED_BYTE, (void *)4);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
        glDispatchCompute(3, 2, 1);
        glMemoryBarrier(GL_TEXTURE_UPDATE_BARRIER_BIT);
        GLubyte pixels[24] = {0};
        glGetTextureImage(dst, 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
        int ok = glGetError() == GL_NO_ERROR;
        for (int j = 0; j < 6; ++j) {
            const GLubyte expected[] = {51, 103 + 10 * i + j, 153, 255};
            ok &= memcmp(pixels + 4 * j, expected, 4) == 0;
        }
        fprintf(stderr, "[%s] PBO %s first=%u,%u,%u,%u\n", ok ? "PASS" : "FAIL",
                cases[i].name, pixels[0], pixels[1], pixels[2], pixels[3]);
        failures += !ok;
        glDeleteTextures(1, &src);
    }
    // GL permits a byte offset that Metal cannot use for an RGBA8 blit.
    GLuint unaligned;
    glCreateTextures(GL_TEXTURE_2D, 1, &unaligned);
    glTextureStorage2D(unaligned, 1, GL_RGBA8, 3, 2);
    GLubyte bytes[25], readback[24];
    for (int i = 0; i < 25; ++i) bytes[i] = 7 * i;
    glNamedBufferData(pbo, sizeof(bytes), bytes, GL_STATIC_DRAW);
    glBindBuffer(GL_PIXEL_UNPACK_BUFFER, pbo);
    glTextureSubImage2D(unaligned, 0, 0, 0, 3, 2, GL_RGBA, GL_UNSIGNED_BYTE, (void *)1);
    glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
    glBindTextureUnit(0, unaligned);
    glDispatchCompute(3, 2, 1);
    glMemoryBarrier(GL_TEXTURE_UPDATE_BARRIER_BIT);
    glGetTextureImage(dst, 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(readback), readback);
    int valid = !glGetError() && !memcmp(bytes + 1, readback, sizeof(readback));
    fprintf(stderr, "[%s] byte-offset PBO upload\n", valid ? "PASS" : "FAIL");
    failures += !valid;
    glDeleteTextures(1, &unaligned);

    GLuint writer = link_compute(
        "#version 450 core\nlayout(local_size_x=1) in;\n"
        "layout(std430,binding=0) buffer Output { uint words[]; };\n"
        "void main(){words[gl_GlobalInvocationID.x]=0xff996633u;}\n");
    if (writer) {
        GLuint rgb;
        glCreateTextures(GL_TEXTURE_2D, 1, &rgb);
        glTextureStorage2D(rgb, 1, GL_RGB8, 3, 2);
        glNamedBufferData(pbo, 24, bytes, GL_DYNAMIC_DRAW);
        glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, pbo);
        glUseProgram(writer);
        glDispatchCompute(6, 1, 1);
        glMemoryBarrier(GL_PIXEL_BUFFER_BARRIER_BIT);
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, pbo);
        glTextureSubImage2D(rgb, 0, 0, 0, 3, 2, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
        glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, 0);
        glUseProgram(program);
        glBindTextureUnit(0, rgb);
        glDispatchCompute(3, 2, 1);
        glMemoryBarrier(GL_TEXTURE_UPDATE_BARRIER_BIT);
        glGetTextureImage(dst, 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(readback), readback);
        valid = !glGetError();
        for (int j = 0; j < 6; ++j)
            valid &= !memcmp(readback + 4*j, (GLubyte[]){51,102,153,255}, 4);
        fprintf(stderr, "[%s] GPU-written PBO converted to RGB8\n", valid ? "PASS" : "FAIL");
        failures += !valid;
        glDeleteProgram(writer);
        glDeleteTextures(1, &rgb);
    } else ++failures;
    // R8 swizzles use RGBA backing. Check initial data and an in-place update.
    GLuint red;
    glCreateTextures(GL_TEXTURE_2D, 1, &red);
    glBindTextureUnit(0, red);
    glTextureParameteri(red, GL_TEXTURE_SWIZZLE_G, GL_RED);
    glTextureParameteri(red, GL_TEXTURE_SWIZZLE_B, GL_ONE);
    glTextureStorage2D(red, 1, GL_R8, 3, 2);
    const GLubyte rows[2][4] = {{5, 6, 7, 0}, {8, 9, 10, 0}};
    glTextureSubImage2D(red, 0, 0, 0, 3, 2, GL_RED, GL_UNSIGNED_BYTE, rows);
    for (int pass = 0; pass < 2; ++pass) {
        const GLubyte patch = 77;
        if (pass) glTextureSubImage2D(red, 0, 1, 1, 1, 1, GL_RED, GL_UNSIGNED_BYTE, &patch);
        glDispatchCompute(3, 2, 1);
        glMemoryBarrier(GL_TEXTURE_UPDATE_BARRIER_BIT);
        GLubyte pixels[6][4] = {0};
        glGetTextureImage(dst, 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
        int ok = glGetError() == GL_NO_ERROR;
        for (int j = 0; j < 6; ++j) {
            GLubyte v = pass && j == 4 ? patch : 5 + j;
            ok &= !memcmp(pixels[j], (GLubyte[]){v, v, 255, 255}, 4);
        }
        fprintf(stderr, "[%s] R8 swizzle pass=%d center=%u,%u,%u,%u\n", ok ? "PASS" : "FAIL",
                pass, pixels[4][0], pixels[4][1], pixels[4][2], pixels[4][3]);
        failures += !ok;
    }
    glDeleteTextures(1, &red);
    glUseProgram(0);
    glDeleteProgram(program);
    glDeleteTextures(1, &dst);
    void *mapping = glMapNamedBufferRange(pbo, 0, 4, GL_MAP_WRITE_BIT);
    glNamedBufferData(pbo, 16, NULL, GL_DYNAMIC_DRAW);
    GLint mapped = 1;
    glGetNamedBufferParameteriv(pbo, GL_BUFFER_MAPPED, &mapped);
    int reallocated = mapping && !mapped && glGetError() == GL_NO_ERROR;
    fprintf(stderr, "[%s] reallocation unmaps mutable buffer\n", reallocated ? "PASS" : "FAIL");
    failures += !reallocated;
    glDeleteBuffers(1, &pbo);
    glCreateBuffers(1, &pbo);
    glNamedBufferStorage(pbo, 16, NULL, 0);
    failures += glGetError() != GL_NO_ERROR;
    glNamedBufferData(pbo, 32, NULL, GL_STATIC_DRAW);
    failures += glGetError() != GL_INVALID_OPERATION;
    glDeleteBuffers(1, &pbo);
}

static void check_rgb_layers(GLenum target)
{
    char shader[512];
    const char *kind = target == GL_TEXTURE_3D ? "sampler3D" : "sampler2DArray";
    snprintf(shader, sizeof(shader),
        "#version 450 core\n"
        "layout(local_size_x=1, local_size_y=1) in;\n"
        "layout(binding=0) uniform %s src;\n"
        "layout(rgba8,binding=1) uniform writeonly image2D dst;\n"
        "void main(){ivec2 p=ivec2(gl_GlobalInvocationID.xy);"
        "imageStore(dst,p,texelFetch(src,ivec3(p.x,p.y%%3,p.y/3),0));}\n", kind);
    GLuint program = link_compute(shader);
    if (!program) { ++failures; return; }
    glUseProgram(program);
    GLenum formats[] = {GL_RGB8, GL_RGB16F, GL_RGB32F};
    for (int i = 0; i < 3; ++i) {
        GLuint src, dst;
        glCreateTextures(target, 1, &src);
        glBindTexture(target, src);
        glTextureParameteri(src, GL_TEXTURE_MAX_LEVEL, 0);
        glCreateTextures(GL_TEXTURE_2D, 1, &dst);
        glTextureStorage2D(dst, 1, GL_RGBA8, 4, 9);
        glBindTextureUnit(0, src);
        glBindImageTexture(1, dst, 0, GL_FALSE, 0, GL_WRITE_ONLY, GL_RGBA8);
        GLubyte data[9][4][4], pixels[9][4][4] = {0};
        for (int y = 0; y < 9; ++y)
            for (int x = 0; x < 4; ++x)
                memcpy(data[y][x], (GLubyte[]){20*y, 51*x, 153, 255}, 4);
        glTexImage3D(target, 0, formats[i], 4, 3, 3, 0, GL_RGBA, GL_UNSIGNED_BYTE, data);
        glDispatchCompute(4, 9, 1);
        glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT | GL_TEXTURE_UPDATE_BARRIER_BIT);
        glGetTextureImage(dst, 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
        int initial = glGetError() == GL_NO_ERROR && !memcmp(data, pixels, sizeof(data));
        fprintf(stderr, "[%s] %s 0x%x initial layers\n", initial ? "PASS" : "FAIL", kind, formats[i]);
        failures += !initial;
        GLubyte patch[2][4] = {{3, 5, 7, 255}, {13, 15, 17, 255}};
        glTextureSubImage3D(src, 0, 1, 1, 1, 1, 1, 2, GL_RGBA, GL_UNSIGNED_BYTE, patch);
        memcpy(data[4][1], patch[0], 4);
        memcpy(data[7][1], patch[1], 4);
        glDispatchCompute(4, 9, 1);
        glMemoryBarrier(GL_TEXTURE_UPDATE_BARRIER_BIT);
        glGetTextureImage(dst, 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
        int ok = glGetError() == GL_NO_ERROR && !memcmp(data, pixels, sizeof(data));
        fprintf(stderr, "[%s] %s 0x%x patched layers %u,%u\n",
                ok ? "PASS" : "FAIL", kind, formats[i], pixels[4][1][0], pixels[7][1][0]);
        failures += !ok;
        glDeleteTextures(1, &src);
        glDeleteTextures(1, &dst);
    }
    glUseProgram(0);
    glDeleteProgram(program);
}

static int check_cube_array_mip_gpu_copy(void)
{
    /* Write one mip and face in cube 1 on the GPU, then copy it into a
     * different cube/face. The destination copy is deliberately smaller than
     * the mip so surrounding texels must retain their CPU-uploaded value. */
    const char *computeSource =
        "#version 450 core\n"
        "layout(local_size_x=1, local_size_y=1) in;\n"
        "layout(rgba8, binding=0) uniform writeonly image2D targetImage;\n"
        "void main() { ivec2 p=ivec2(gl_GlobalInvocationID.xy);\n"
        "  if (p.x >= 1 && p.x < 3 && p.y >= 1 && p.y < 3)\n"
        "    imageStore(targetImage,p,vec4(0.8,0.4,0.2,1.0)); }\n";
    GLuint program = link_compute(computeSource);
    if (!program) return 1;

    GLuint textures[2];
    glCreateTextures(GL_TEXTURE_CUBE_MAP_ARRAY, 2, textures);
    for (int t = 0; t < 2; ++t)
        glTextureStorage3D(textures[t], 2, GL_RGBA8, 8, 8, 12);

    GLubyte initial[4 * 4 * 12 * 4];
    memset(initial, 23, sizeof(initial));
    memset(initial + 7 * 64, 29, 64);
    glTextureSubImage3D(textures[0], 1, 0, 0, 0, 4, 4, 12,
                        GL_RGBA, GL_UNSIGNED_BYTE, initial);
    memset(initial, 17, sizeof(initial));
    glTextureSubImage3D(textures[1], 1, 0, 0, 0, 4, 4, 12,
                        GL_RGBA, GL_UNSIGNED_BYTE, initial);

    GLubyte pixels[4 * 4 * 4] = {0};
    glCopyImageSubData(textures[0], GL_TEXTURE_CUBE_MAP_ARRAY, 1, 0, 0, 7,
                       textures[1], GL_TEXTURE_CUBE_MAP_ARRAY, 1, 0, 0, 8, 4, 4, 1);
    glGetTextureSubImage(textures[1], 1, 0, 0, 8, 4, 4, 1,
                         GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
    int failed = glGetError() != GL_NO_ERROR;
    for (size_t i = 0; i < sizeof(pixels); ++i) failed |= pixels[i] != 29;
    fprintf(stderr, "[%s] cube-array CPU copy layer 7 to 8\n", failed ? "FAIL" : "PASS");

    glUseProgram(program);
    glBindImageTexture(0, textures[0], 1, GL_FALSE, 7, GL_WRITE_ONLY, GL_RGBA8);
    glDispatchCompute(4, 4, 1);
    glBindImageTexture(0, 0, 0, GL_FALSE, 0, GL_READ_ONLY, GL_RGBA8);
    glMemoryBarrier(GL_SHADER_IMAGE_ACCESS_BARRIER_BIT | GL_TEXTURE_UPDATE_BARRIER_BIT);
    glClearTexImage(textures[0], 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glCopyImageSubData(textures[0], GL_TEXTURE_CUBE_MAP_ARRAY, 1, 1, 1, 7,
                       textures[1], GL_TEXTURE_CUBE_MAP_ARRAY, 1, 0, 0, 1,
                       2, 2, 1);

    memset(pixels, 0, sizeof(pixels));
    glGetTextureSubImage(textures[1], 1, 0, 0, 1, 4, 4, 1,
                         GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
    failed |= glGetError() != GL_NO_ERROR;
    const GLubyte changed[4] = {204, 102, 51, 255};
    const GLubyte untouched[4] = {17, 17, 17, 17};
    for (int y = 0; y < 4; ++y) {
        for (int x = 0; x < 4; ++x) {
            const GLubyte *expected = (x < 2 && y < 2) ? changed : untouched;
            const GLubyte *pixel = &pixels[(y * 4 + x) * 4];
            if (memcmp(pixel, expected, 4)) {
                if (!failed) fprintf(stderr, "cube (%d,%d) got %u,%u,%u,%u expected red %u\n",
                    x, y, pixel[0], pixel[1], pixel[2], pixel[3], expected[0]);
                failed = 1;
            }
        }
    }
    glGetTextureSubImage(textures[1], 1, 0, 0, 8, 4, 4, 1,
                         GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
    for (size_t i = 0; i < sizeof(pixels); ++i) failed |= pixels[i] != 29;
    failed |= glGetError() != GL_NO_ERROR;
    fprintf(stderr, "[%s] cube-array cross-cube mip imageStore copy preserves outside region\n",
            failed ? "FAIL" : "PASS");
    GLuint cube;
    glCreateTextures(GL_TEXTURE_CUBE_MAP, 1, &cube);
    glTextureStorage2D(cube, 1, GL_RGBA8, 4, 4);
    glClearTexImage(cube, 0, GL_RGBA, GL_UNSIGNED_BYTE, untouched);
    glBindImageTexture(0, cube, 0, GL_FALSE, 3, GL_WRITE_ONLY, GL_RGBA8);
    glDispatchCompute(4, 4, 1);
    glBindImageTexture(0, 0, 0, GL_FALSE, 0, GL_READ_ONLY, GL_RGBA8);
    glMemoryBarrier(GL_TEXTURE_UPDATE_BARRIER_BIT);
    glClearTexSubImage(cube, 0, 0,0,3, 1,1,1, GL_RGBA, GL_UNSIGNED_BYTE, changed);
    GLubyte faces[2][64] = {0};
    glGetTextureSubImage(cube, 0, 0,0,2, 4,4,2, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(faces), faces);
    int ok = !glGetError() && !memcmp(faces[0], untouched, 4) && !memcmp(faces[1], changed, 4) &&
        !memcmp(faces[1] + 20, changed, 4) && !memcmp(faces[1] + 60, untouched, 4);
    fprintf(stderr, "[%s] cube CPU and GPU faces with partial clear\n", ok ? "PASS" : "FAIL");
    failed |= !ok;
    GLubyte allFaces[6][64];
    glGetTextureImage(cube, 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(allFaces), allFaces);
    ok = !glGetError() && !memcmp(&allFaces[2], faces, sizeof(faces));
    for (int face = 0; face < 6; ++face) {
        if (face == 3) continue;
        for (int i = 0; i < 64; ++i) ok &= allFaces[face][i] == 17;
    }
    fprintf(stderr, "[%s] full cube matches mixed CPU/GPU face read\n", ok ? "PASS" : "FAIL");
    failed |= !ok;
    glDeleteTextures(1, &cube);

    GLuint array;
    glCreateTextures(GL_TEXTURE_1D_ARRAY, 1, &array);
    glTextureStorage2D(array, 1, GL_RGBA8, 4, 4);
    glClearTexImage(array, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    GLubyte rows[32];
    memset(rows, 17, 16);
    memset(rows + 16, 29, 16);
    glBindImageTexture(0, array, 0, GL_FALSE, 0, GL_WRITE_ONLY, GL_RGBA8);
    glDispatchCompute(1, 1, 1);
    glMemoryBarrier(GL_TEXTURE_UPDATE_BARRIER_BIT);
    glTextureSubImage2D(array, 0, 0,1, 4,2, GL_RGBA, GL_UNSIGNED_BYTE, rows);
    glDispatchCompute(1, 1, 1);
    glMemoryBarrier(GL_TEXTURE_UPDATE_BARRIER_BIT);
    glGetTextureSubImage(array, 0, 0,1,0, 4,2,1, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
    ok = !glGetError() && !memcmp(pixels, rows, sizeof(rows));
    fprintf(stderr, "[%s] 1D array subimage layers 1 and 2\n", ok ? "PASS" : "FAIL");
    failed |= !ok;
    glGetTextureImage(array, 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
    ok = !glGetError() && !memcmp(pixels + 16, rows, sizeof(rows));
    for (int i = 0; i < 16; ++i) ok &= pixels[i] == 0 && pixels[48+i] == 0;
    fprintf(stderr, "[%s] full 1D array preserves untouched layers\n", ok ? "PASS" : "FAIL");
    failed |= !ok;
    glDeleteTextures(1, &array);
    glUseProgram(0);
    glDeleteProgram(program);
    glDeleteTextures(2, textures);
    return failed;
}

static void check_packed_readback(void)
{
    GLuint tex;
    glCreateTextures(GL_TEXTURE_2D, 1, &tex);
    glTextureStorage2D(tex, 2, GL_R32F, 4, 4);
    const GLfloat value = 0.625f;
    glClearTexImage(tex, 0, GL_RED, GL_FLOAT, &value);
    glGenerateTextureMipmap(tex);
    glPixelStorei(GL_PACK_ROW_LENGTH, 4);
    glPixelStorei(GL_PACK_SKIP_PIXELS, 1);
    // Only indices 1,2,5,6 belong to the image. The final row needs no padding.
    GLfloat out[10];
    for (int i = 0; i < 10; ++i) out[i] = -1;
    glGetTextureImage(tex, 1, GL_RED, GL_FLOAT, 7 * sizeof(GLfloat) - 1, out);
    int ok = glGetError() == GL_INVALID_OPERATION;
    for (int i = 0; i < 10; ++i) ok &= out[i] == -1;
    glGetTextureImage(tex, 1, GL_RED, GL_FLOAT, 7 * sizeof(GLfloat), out);
    ok &= !glGetError();
    for (int i = 0; i < 10; ++i)
        ok &= out[i] == ((i == 1 || i == 2 || i == 5 || i == 6) ? value : -1);
    fprintf(stderr, "[%s] generated R32F mip preserves pack gaps and tail\n", ok ? "PASS" : "FAIL");
    failures += !ok;
    glPixelStorei(GL_PACK_ROW_LENGTH, 0);
    glPixelStorei(GL_PACK_SKIP_PIXELS, 0);
    glDeleteTextures(1, &tex);
}

static void check_mip_range(void)
{
    GLuint tex;
    glCreateTextures(GL_TEXTURE_2D, 1, &tex);
    glTextureStorage2D(tex, 4, GL_RGBA8, 8, 8);
    GLubyte colors[][4] = {{19,19,19,19}, {53,53,53,53}, {79,79,79,79}, {99,99,99,99}};
    for (int i = 0; i < 4; i++) glClearTexImage(tex, i, GL_RGBA, GL_UNSIGNED_BYTE, colors[i]);
    // Binding a writable image without dispatching must not discard the pending clear.
    glBindImageTexture(0, tex, 1, GL_FALSE, 0, GL_WRITE_ONLY, GL_RGBA8);
    glMemoryBarrier(GL_TEXTURE_UPDATE_BARRIER_BIT);
    glBindImageTexture(0, 0, 0, GL_FALSE, 0, GL_READ_ONLY, GL_RGBA8);
    glTextureParameteri(tex, GL_TEXTURE_BASE_LEVEL, 1);
    glTextureParameteri(tex, GL_TEXTURE_MAX_LEVEL, 2);
    glGenerateTextureMipmap(tex);
    GLubyte p[4];
    int ok = glGetError() == GL_NO_ERROR;
    for (int i = 0; i < 4; i++) {
        glGetTextureSubImage(tex, i, 0,0,0, 1,1,1, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(p), p);
        ok &= !memcmp(p, colors[i == 2 ? 1 : i], 4) && glGetError() == GL_NO_ERROR;
    }
    fprintf(stderr, "[%s] mip base 1 max 2\n", ok ? "PASS" : "FAIL");
    failures += !ok;
    glDeleteTextures(1, &tex);
    glCreateTextures(GL_TEXTURE_2D, 1, &tex);
    glBindTexture(GL_TEXTURE_2D, tex);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_R32UI, 4, 4, 0, GL_RED_INTEGER, GL_UNSIGNED_INT, NULL);
    glGenerateTextureMipmap(tex);
    failures += glGetError() != GL_INVALID_OPERATION;
    GLint width = -1;
    glGetTextureLevelParameteriv(tex, 1, GL_TEXTURE_WIDTH, &width);
    failures += width != 0 || glGetError() != GL_NO_ERROR;
    glDeleteTextures(1, &tex);
    glCreateTextures(GL_TEXTURE_RECTANGLE, 1, &tex);
    glTextureStorage2D(tex, 1, GL_RGBA8, 4, 4);
    glGenerateTextureMipmap(tex);
    failures += glGetError() != GL_INVALID_OPERATION;
    glDeleteTextures(1, &tex);
}

static void check_mip_dimensions(void)
{
    const struct { GLenum target; GLint height, depth, mipHeight, mipDepth; } cases[] = {
        {GL_TEXTURE_1D_ARRAY, 7, 1, 7, 1},
        {GL_TEXTURE_2D_ARRAY, 8, 5, 4, 5},
        {GL_TEXTURE_CUBE_MAP_ARRAY, 8, 12, 4, 12},
        {GL_TEXTURE_3D, 8, 6, 4, 3},
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        GLuint tex;
        glCreateTextures(cases[i].target, 1, &tex);
        if (cases[i].target == GL_TEXTURE_1D_ARRAY)
            glTextureStorage2D(tex, 2, GL_RGBA8, 8, cases[i].height);
        else
            glTextureStorage3D(tex, 2, GL_RGBA8, 8, cases[i].height, cases[i].depth);
        if (cases[i].depth > 1) {
            GLubyte data[12][8][8][4];
            for (int z = 0; z < cases[i].depth; ++z)
                memset(data[z], 10 + z * 20, sizeof(data[z]));
            glTextureSubImage3D(tex, 0, 0, 0, 0, 8, 8, cases[i].depth, GL_RGBA, GL_UNSIGNED_BYTE, data);
        }
        for (int pass = 0; pass < 2; ++pass) {
            if (pass) glGenerateTextureMipmap(tex);
            GLint w = 0, h = 0, d = 0, levels = 0;
            glGetTextureParameteriv(tex, GL_TEXTURE_IMMUTABLE_LEVELS, &levels);
            glGetTextureLevelParameteriv(tex, 1, GL_TEXTURE_WIDTH, &w);
            glGetTextureLevelParameteriv(tex, 1, GL_TEXTURE_HEIGHT, &h);
            glGetTextureLevelParameteriv(tex, 1, GL_TEXTURE_DEPTH, &d);
            GLenum error = glGetError();
            int ok = !error && levels == 2 && w == 4 && h == cases[i].mipHeight && d == cases[i].mipDepth;
            fprintf(stderr, "[%s] mip target=%x generated=%d levels=%d size=%dx%dx%d error=%x\n",
                    ok ? "PASS" : "FAIL", cases[i].target, pass, levels, w, h, d, error);
            failures += !ok;
        }
        if (cases[i].depth > 1) {
            // Arrays keep the last layer intact. Volumes average the last two planes.
            GLubyte pixels[4 * 4 * 4] = {0};
            GLuint copy;
            glCreateTextures(GL_TEXTURE_2D, 1, &copy);
            glTextureStorage2D(copy, 1, GL_RGBA8, 4, 4);
            glCopyImageSubData(tex, cases[i].target, 1, 0, 0, cases[i].mipDepth - 1,
                               copy, GL_TEXTURE_2D, 0, 0, 0, 0, 4, 4, 1);
            glGetTextureImage(copy, 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
            int expected = cases[i].target == GL_TEXTURE_3D ? 100 : 10 + 20 * (cases[i].depth - 1);
            int ok = glGetError() == GL_NO_ERROR;
            for (size_t j = 0; j < sizeof(pixels); ++j) ok &= pixels[j] == expected;
            fprintf(stderr, "[%s] generated mip target=%x last plane=%u expected=%d\n",
                    ok ? "PASS" : "FAIL", cases[i].target, pixels[0], expected);
            failures += !ok;
            GLubyte planes[12][4 * 4 * 4] = {{0}};
            glGetTextureImage(tex, 1, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(planes), planes);
            ok = !glGetError();
            for (int z = 0; z < cases[i].mipDepth; ++z) {
                int color = cases[i].target == GL_TEXTURE_3D ? 20 + 40 * z : 10 + 20 * z;
                for (size_t j = 0; j < sizeof(planes[z]); ++j) ok &= planes[z][j] == color;
            }
            fprintf(stderr, "[%s] full generated mip target=%x\n", ok ? "PASS" : "FAIL", cases[i].target);
            failures += !ok;
            glDeleteTextures(1, &copy);
        }
        glDeleteTextures(1, &tex);
    }

    GLuint single;
    glCreateTextures(GL_TEXTURE_2D_ARRAY, 1, &single);
    glBindTexture(GL_TEXTURE_2D_ARRAY, single);
    // Eight layers do not give a 2x2 texture a third mip.
    glTexStorage3D(GL_TEXTURE_2D_ARRAY, 3, GL_RGBA8, 2, 2, 8);
    int ok = glGetError() == GL_INVALID_OPERATION;
    glTexStorage3D(GL_TEXTURE_2D_ARRAY, 1, GL_RGBA8, 2, 2, 8);
    glGenerateMipmap(GL_TEXTURE_2D_ARRAY);
    GLint count = 0;
    glGetTextureParameteriv(single, GL_TEXTURE_IMMUTABLE_LEVELS, &count);
    ok &= glGetError() == GL_NO_ERROR && count == 1;
    glTexStorage3D(GL_TEXTURE_2D_ARRAY, 2, GL_RGBA8, 2, 2, 8);
    ok &= glGetError() == GL_INVALID_OPERATION;
    fprintf(stderr, "[%s] bound array mip limit and immutable storage\n", ok ? "PASS" : "FAIL");
    failures += !ok;
    glDeleteTextures(1, &single);
}

int main(void) {
    GLMContext ctx=createGLMContext(GL_BGRA,GL_UNSIGNED_INT_8_8_8_8_REV,GL_DEPTH_COMPONENT,GL_FLOAT,0,0);
    if(!ctx || !CppCreateMGLRendererHeadless(ctx)) return 1;
    MGLsetCurrentContext(ctx);
    GLuint textures[2],fbo;glCreateTextures(GL_TEXTURE_2D,2,textures);
    for(int i=0;i<2;i++)glTextureStorage2D(textures[i],2,GL_RGBA8,4,4);
    glCreateFramebuffers(1,&fbo);glNamedFramebufferTexture(fbo,GL_COLOR_ATTACHMENT0,textures[0],0);
    glBindFramebuffer(GL_FRAMEBUFFER,fbo);glViewport(0,0,4,4);
    const GLfloat colour[]={0.2f,0.4f,0.6f,1.0f};glClearBufferfv(GL_COLOR,0,colour);
    /* The bakery explicitly sets PACK_ROW_LENGTH before DSA readback. */
    glPixelStorei(GL_PACK_ROW_LENGTH,4);unsigned char pixels[64];memset(pixels,0,sizeof(pixels));
    glGetTextureImage(textures[0],0,GL_RGBA,GL_UNSIGNED_BYTE,sizeof(pixels),pixels);
    check_pixels("full image after framebuffer clear",pixels,16);
    glPixelStorei(GL_PACK_ROW_LENGTH,0);memset(pixels,0,sizeof(pixels));
    glGetTextureSubImage(textures[0],0,1,1,0,2,2,1,GL_RGBA,GL_UNSIGNED_BYTE,16,pixels);
    check_pixels("subimage after framebuffer clear",pixels,4);
    glCopyImageSubData(textures[0],GL_TEXTURE_2D,0,0,0,0,textures[1],GL_TEXTURE_2D,0,0,0,0,4,4,1);
    memset(pixels,0,sizeof(pixels));glGetTextureImage(textures[1],0,GL_RGBA,GL_UNSIGNED_BYTE,sizeof(pixels),pixels);
    check_pixels("full image after GPU copy",pixels,16);
    glGenerateTextureMipmap(textures[0]);memset(pixels,0,sizeof(pixels));
    glGetTextureImage(textures[0],1,GL_RGBA,GL_UNSIGNED_BYTE,16,pixels);
    check_pixels("derived mip after GPU generation",pixels,4);
    failures += check_partial_framebuffer_copy(fbo);
    check_packed_readback();
    check_mip_range();
    check_mip_dimensions();
    check_unpack_conversion();
    check_rgb_layers(GL_TEXTURE_3D);
    check_rgb_layers(GL_TEXTURE_2D_ARRAY);
    failures += check_cube_array_mip_gpu_copy();
    glNamedFramebufferTexture(fbo, GL_COLOR_ATTACHMENT0, textures[0], 0);
    /* Resize sequence: delete an attached color texture, then replace depth
     * before attaching the replacement color texture. */
    glBindFramebuffer(GL_FRAMEBUFFER,fbo);glDeleteTextures(1,&textures[0]);textures[0]=0;
    GLuint depth;glCreateTextures(GL_TEXTURE_2D,1,&depth);glTextureStorage2D(depth,1,GL_DEPTH_COMPONENT24,8,8);
    glNamedFramebufferTexture(fbo,GL_DEPTH_ATTACHMENT,depth,0);
    GLenum status=glCheckNamedFramebufferStatus(fbo,GL_FRAMEBUFFER);
    fprintf(stderr,"[%s] framebuffer after color deletion/depth resize status=0x%x\n",status==GL_FRAMEBUFFER_COMPLETE?"PASS":"FAIL",status);
    failures+=status!=GL_FRAMEBUFFER_COMPLETE;
    glDeleteFramebuffers(1,&fbo);glDeleteTextures(2,textures);glDeleteTextures(1,&depth);
    return failures?1:0;
}
