/*
 * mgl_texture_debug.c
 * MGL
 *
 * Debug / utility helpers extracted from textures.c as part of the
 * God Object decomposition (Task 8).  See mgl_texture_debug.h for the
 * public interface.
 */

#include "mgl_texture_debug.h"

#include <mach/mach_time.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <inttypes.h>
#include <limits.h>

#include "mgl_pixel_format.h"
#include "mgl_trace_log.h"
#include "utils.h"

#ifndef MGL_VERBOSE_TEXTURE_UPLOAD_LOGS
#define MGL_VERBOSE_TEXTURE_UPLOAD_LOGS 0
#endif

#ifndef MGL_VERBOSE_TEXTURE_BIND_LOGS
#define MGL_VERBOSE_TEXTURE_BIND_LOGS 0
#endif

void mglDumpBytesToStderr(const char *label,
                                 const uint8_t *bytes,
                                 size_t length,
                                 size_t base_offset)
{
    if (!label) {
        label = "dump";
    }

    if (!bytes || length == 0) {
        fprintf(stderr, "MGL DUMP %s empty\n", label);
        return;
    }

    const size_t row = 16u;
    for (size_t off = 0; off < length; off += row) {
        size_t n = (length - off) < row ? (length - off) : row;
        char hex[3 * 16 + 1];
        char ascii[16 + 1];
        size_t hp = 0;

        for (size_t i = 0; i < n; i++) {
            uint8_t b = bytes[off + i];
            int wrote = snprintf(hex + hp, sizeof(hex) - hp, "%02x", b);
            if (wrote <= 0) {
                break;
            }
            hp += (size_t)wrote;
            if (i + 1 < n && hp + 1 < sizeof(hex)) {
                hex[hp++] = ' ';
            }
            ascii[i] = (b >= 32u && b <= 126u) ? (char)b : '.';
        }
        hex[hp] = '\0';
        ascii[n] = '\0';

        fprintf(stderr,
                "MGL DUMP %s +0x%zx: %-47s |%s|\n",
                label,
                base_offset + off,
                hex,
                ascii);
    }
}

uint64_t mglHashBytesSampled(const void *data, size_t len)
{
    if (!data || len == 0) {
        return 0ull;
    }

    const uint8_t *bytes = (const uint8_t *)data;
    size_t head = len < 1024u ? len : 1024u;
    uint64_t hash = 1469598103934665603ull;

    for (size_t i = 0; i < head; i++) {
        hash ^= (uint64_t)bytes[i];
        hash *= 1099511628211ull;
    }

    if (len > head) {
        const uint8_t *tail = bytes + (len - head);
        for (size_t i = 0; i < head; i++) {
            hash ^= (uint64_t)tail[i];
            hash *= 1099511628211ull;
        }
    }

    hash ^= (uint64_t)len;
    hash *= 1099511628211ull;
    return hash;
}

bool mglTextureRectByteRange(TextureLevel *level,
                                    size_t pixel_size,
                                    size_t xoffset,
                                    size_t yoffset,
                                    size_t zoffset,
                                    size_t width,
                                    size_t height,
                                    size_t depth,
                                    size_t *byte_offset_out,
                                    size_t *byte_span_out)
{
    if (!level || !level->data || pixel_size == 0u ||
        width == 0u || height == 0u || depth == 0u ||
        level->pitch == 0u || level->height == 0u) {
        return false;
    }

    size_t row_bytes = 0u;
    size_t x_bytes = 0u;
    size_t y_bytes = 0u;
    size_t image_pitch = 0u;
    size_t z_bytes = 0u;
    size_t xy_bytes = 0u;
    size_t base_offset = 0u;
    size_t trailing_rows = height - 1u;
    size_t trailing_slices = depth - 1u;
    size_t trailing_row_bytes = 0u;
    size_t trailing_slice_bytes = 0u;
    size_t trailing_bytes = 0u;

    if (!mglMulSizeT(width, pixel_size, &row_bytes) ||
        !mglMulSizeT(xoffset, pixel_size, &x_bytes) ||
        !mglMulSizeT(yoffset, level->pitch, &y_bytes) ||
        !mglMulSizeT(level->pitch, (size_t)level->height, &image_pitch) ||
        !mglMulSizeT(zoffset, image_pitch, &z_bytes) ||
        !mglAddSizeT(x_bytes, y_bytes, &xy_bytes) ||
        !mglAddSizeT(xy_bytes, z_bytes, &base_offset) ||
        !mglMulSizeT(trailing_rows, level->pitch, &trailing_row_bytes) ||
        !mglMulSizeT(trailing_slices, image_pitch, &trailing_slice_bytes) ||
        !mglAddSizeT(trailing_row_bytes, trailing_slice_bytes, &trailing_bytes) ||
        !mglAddSizeT(trailing_bytes, row_bytes, &trailing_bytes)) {
        return false;
    }

    if (base_offset > level->data_size || trailing_bytes > level->data_size - base_offset) {
        return false;
    }

    if (byte_offset_out) {
        *byte_offset_out = base_offset;
    }
    if (byte_span_out) {
        *byte_span_out = trailing_bytes;
    }
    return true;
}

uint64_t mglHashTextureRect(const uint8_t *base,
                                   size_t dst_pitch,
                                   size_t dst_image_pitch,
                                   size_t row_bytes,
                                   size_t height,
                                   size_t depth)
{
    if (!base || row_bytes == 0u || height == 0u || depth == 0u) {
        return 0ull;
    }

    uint64_t hash = 1469598103934665603ull;
    size_t total = 0u;

    for (size_t z = 0u; z < depth; z++) {
        const uint8_t *slice = base + z * dst_image_pitch;
        for (size_t y = 0u; y < height; y++) {
            const uint8_t *row = slice + y * dst_pitch;
            for (size_t i = 0u; i < row_bytes; i++) {
                hash ^= (uint64_t)row[i];
                hash *= 1099511628211ull;
            }
            total += row_bytes;
        }
    }

    hash ^= (uint64_t)total;
    hash *= 1099511628211ull;
    return hash;
}

bool mglShouldTraceTextureUpload(Texture *tex,
                                        GLuint unpack_name,
                                        GLsizei width,
                                        GLsizei height,
                                        GLsizei depth,
                                        size_t required_bytes)
{
    if (MGL_VERBOSE_TEXTURE_UPLOAD_LOGS) {
        return true;
    }

    if (!mglTraceLogIsEnabled()) {
        return false;
    }

    if (required_bytes >= (1024u * 1024u)) {
        return true;
    }

    if (width >= 512 && height >= 512) {
        return true;
    }

    if (depth > 1 && width >= 128 && height >= 128) {
        return true;
    }

    if (unpack_name != 0u) {
        static unsigned s_pbo_trace_count = 0u;
        return __atomic_fetch_add(&s_pbo_trace_count, 1u, __ATOMIC_RELAXED) < 64u;
    }

    return false;
}

bool mglMulSizeT(size_t a, size_t b, size_t *out)
{
    if (!out) {
        return false;
    }
    if (a == 0u || b == 0u) {
        *out = 0u;
        return true;
    }
    if (a > (SIZE_MAX / b)) {
        return false;
    }
    *out = a * b;
    return true;
}

bool mglAddSizeT(size_t a, size_t b, size_t *out)
{
    if (!out) {
        return false;
    }
    if (a > (SIZE_MAX - b)) {
        return false;
    }
    *out = a + b;
    return true;
}

void mglTraceTextureUnitState(GLMContext ctx,
                                     const char *api,
                                     GLuint unit,
                                     GLenum target,
                                     GLuint texture,
                                     Texture *bound)
{
    static uint64_t s_texture_unit_trace_count = 0;

    if ((!MGL_VERBOSE_TEXTURE_BIND_LOGS && !mglTraceLogIsEnabled()) ||
        !ctx || unit >= TEXTURE_UNITS) {
        return;
    }

    Texture *unit_active = STATE(active_textures[unit]);
    Texture *unit_buffer = STATE(texture_units[unit].textures[_TEXTURE_BUFFER_TARGET]);
    Texture *unit_2d = STATE(texture_units[unit].textures[_TEXTURE_2D]);
    Texture *unit_cube = STATE(texture_units[unit].textures[_TEXTURE_CUBE_MAP]);
    Texture *observed = bound ? bound : unit_active;
    GLenum observed_format = observed ? observed->internalformat : 0u;
    bool depth_or_stencil = mglTextureFormatLooksDepthOrStencil(observed_format);
    bool dynamic_render_target_texture = observed && observed->is_render_target;
    bool interesting = unit == 0 || target == GL_TEXTURE_BUFFER || texture == 0 ||
                       dynamic_render_target_texture || depth_or_stencil;

    if (!interesting) {
        return;
    }

    uint64_t hit = ++s_texture_unit_trace_count;
    if (!dynamic_render_target_texture && !depth_or_stencil &&
        hit > 512 && (hit % 512) != 0) {
        return;
    }

    if (MGL_VERBOSE_TEXTURE_BIND_LOGS) {
        fprintf(stderr,
                "MGL TRACE TexUnit.%s hit=%llu unit=%u activeUnit=%u target=0x%x texture=%u bound=%u "
                "state(active=%u texBuffer=%u tex2D=%u cube=%u maskWord=0x%x internal=0x%x depthStencil=%d dynamicRT=%d)\n",
                api ? api : "?",
                (unsigned long long)hit,
                unit,
                STATE(active_texture),
                target,
                texture,
                mglTraceTextureNameC(bound),
                mglTraceTextureNameC(unit_active),
                mglTraceTextureNameC(unit_buffer),
                mglTraceTextureNameC(unit_2d),
                mglTraceTextureNameC(unit_cube),
                STATE(active_texture_mask[unit / 32]),
                observed_format,
                depth_or_stencil ? 1 : 0,
                dynamic_render_target_texture ? 1 : 0);
    } else {
        mglTraceLogExternal("TEX_UNIT_%s hit=%llu unit=%u activeUnit=%u target=0x%x texture=%u bound=%u state(active=%u texBuffer=%u tex2D=%u cube=%u maskWord=0x%x internal=0x%x depthStencil=%d dynamicRT=%d)",
                            api ? api : "?",
                            (unsigned long long)hit,
                            unit,
                            STATE(active_texture),
                            target,
                            texture,
                            mglTraceTextureNameC(bound),
                            mglTraceTextureNameC(unit_active),
                            mglTraceTextureNameC(unit_buffer),
                            mglTraceTextureNameC(unit_2d),
                            mglTraceTextureNameC(unit_cube),
                            STATE(active_texture_mask[unit / 32]),
                            observed_format,
                            depth_or_stencil ? 1 : 0,
                            dynamic_render_target_texture ? 1 : 0);
    }
}

/* page_size_align is defined in buffers.c; declared in mgl_texture_debug.h. */
