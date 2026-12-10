#ifndef MGL_FX_H
#define MGL_FX_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Optional, experimental MGL extension for any application using an MGL
 * context. These entry points supplement the OpenGL API. A caller must
 * check for symbol availability, then query the ABI and capabilities. */
#define MGL_FX_ABI_VERSION_1     1u
#define MGL_FX_CAP_SPATIAL       (1u << 0)
#define MGL_FX_CAP_TEMPORAL      (1u << 1)
#define MGL_FX_CAP_REACTIVE_MASK (1u << 2)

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
 * These entry points use the MGL context current on the calling thread.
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

enum {
    MGL_FX_TEMPORAL_RESET = 1u << 0,
    MGL_FX_TEMPORAL_DEPTH_REVERSED = 1u << 1
};

typedef struct MGLFXTemporalFrame {
    uint32_t structSize;
    uint32_t colorTexture;
    uint32_t depthTexture;
    uint32_t motionTexture;
    uint32_t outputTexture;
    uint32_t reactiveMaskTexture;
    uint32_t flags;
    float jitterX;
    float jitterY;
    float motionScaleX;
    float motionScaleY;
} MGLFXTemporalFrame;

/* A stream owns the history for one continuously rendered view. A stream
 * belongs to the current context and holds no references to GL texture names.
 * Creation returns zero on failure. Destroy in the owning context. */
uint32_t mglFXCreateTemporal(uint32_t abiVersion);
int32_t mglFXDestroyTemporal(uint32_t stream);

/* All textures have distinct names and single-sample 2D storage. The operation
 * reads and writes level zero. Other mip levels remain as supplied by the caller.
 * Use GL_RGBA8 or GL_RGBA16F for color and output (same format), GL_R32F
 * or GL_DEPTH_COMPONENT32F for depth, and GL_RG16F for motion. Use zero
 * for an absent mask, or GL_R8 when MGL_FX_CAP_REACTIVE_MASK is available.
 * A mask value of 1 favors the current frame over temporal history.
 * Inputs have the same size. Output may equal or exceed input dimensions.
 *
 * Supply jitter in input pixels using MetalFX's upper-left convention.
 * After applying the scales, motion describes current-to-previous displacement
 * in input pixels, positive right and down, excluding projection jitter.
 * Set RESET when history no longer corresponds to the current view.
 * Changes to dimensions, formats or depth convention reset history too.
 * Return semantics and GL binding guarantees match the spatial call.
 */
int32_t mglFXUpscaleTemporal(uint32_t stream, const MGLFXTemporalFrame *frame);

#ifdef __cplusplus
}
#endif

#endif
