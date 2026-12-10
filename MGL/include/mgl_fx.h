#ifndef MGL_FX_H
#define MGL_FX_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Optional, experimental MGL extension for any application using an MGL
 * context. These entry points supplement the OpenGL API. A caller must
 * check for symbol availability, then query the ABI and capabilities. */
#define MGL_FX_ABI_VERSION_1 1u
#define MGL_FX_CAP_SPATIAL    (1u << 0)

/* Stable integer values for C and foreign function interfaces. */
enum {
    MGL_FX_OK = 0,
    MGL_FX_UNSUPPORTED = 1,
    MGL_FX_INVALID_TEXTURE = 2,
    MGL_FX_INVALID_CONFIGURATION = 3,
    MGL_FX_ENCODING_FAILED = 4
};

enum {
    MGL_FX_COLOR_PERCEPTUAL = 0,
    MGL_FX_COLOR_LINEAR = 1
};

/*
 * Both functions use the MGL context current on the calling thread.
 * An unknown ABI version, absent context, or unavailable device returns zero
 * capabilities. Resolve these symbols with the same loader as GL functions.
 */
uint32_t mglFXGetCapabilities(uint32_t abiVersion);

/*
 * Upscale the color of one allocated texture into another. ABI 1 accepts
 * distinct single-level, single-sample GL_TEXTURE_2D objects with GL_RGBA8
 * storage. Output dimensions must be at least the input dimensions, with
 * at least one axis enlarged. The color mode describes the stored values,
 * e.g. use PERCEPTUAL for an already tone-mapped sRGB-encoded image in RGBA8.
 *
 * A successful return means the work was encoded in the GL command stream.
 * The call leaves GL bindings intact and returns its own status code.
 */
int32_t mglFXUpscaleSpatial(uint32_t abiVersion, uint32_t inputTexture,
                            uint32_t outputTexture, uint32_t colorMode);

#ifdef __cplusplus
}
#endif

#endif
