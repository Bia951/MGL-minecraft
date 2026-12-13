/*
 * mgl_texture_debug.h
 * MGL
 *
 * Texture transfer bounds, diagnostic hashes, byte dumps and binding traces.
 */

#ifndef mgl_texture_debug_h
#define mgl_texture_debug_h

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <mach/vm_types.h>
#include <time.h>

#include "glm_context.h"

/* ---------------------------------------------------------------------------
 * Inline helpers (kept inline because they are used on hot paths).
 * ------------------------------------------------------------------------- */

/* High-resolution monotonic timestamp in milliseconds. */
static inline double mglTextureNowMs(void)
{
    return (double)clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000000.0;
}

/* Texture name accessor (NULL-safe) used by trace call sites. */
static inline GLuint mglTraceTextureNameC(Texture *tex)
{
    return tex ? tex->name : 0u;
}

/* ---------------------------------------------------------------------------
 * Diagnostics and utility functions.
 * ------------------------------------------------------------------------- */

void mglDumpBytesToStderr(const char *label,
                          const uint8_t *bytes,
                          size_t length,
                          size_t base_offset);

uint64_t mglHashBytesSampled(const void *data, size_t len);

bool mglTextureRectByteRange(TextureLevel *level,
                             size_t pixel_size,
                             size_t xoffset,
                             size_t yoffset,
                             size_t zoffset,
                             size_t width,
                             size_t height,
                             size_t depth,
                             size_t *byte_offset_out,
                             size_t *byte_span_out);

uint64_t mglHashTextureRect(const uint8_t *base,
                            size_t dst_pitch,
                            size_t dst_image_pitch,
                            size_t row_bytes,
                            size_t height,
                            size_t depth);

bool mglShouldTraceTextureUpload(Texture *tex,
                                 GLuint unpack_name,
                                 GLsizei width,
                                 GLsizei height,
                                 GLsizei depth,
                                 size_t required_bytes);

bool mglMulSizeT(size_t a, size_t b, size_t *out);

bool mglAddSizeT(size_t a, size_t b, size_t *out);

void mglTraceTextureUnitState(GLMContext ctx,
                              const char *api,
                              GLuint unit,
                              GLenum target,
                              GLuint texture,
                              Texture *bound);

size_t page_size_align(size_t size);

#endif /* mgl_texture_debug_h */
