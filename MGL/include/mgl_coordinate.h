/* GL-to-Metal sampled texture orientation. */
#ifndef MGL_COORDINATE_H
#define MGL_COORDINATE_H
#include "glm_context.h"
#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    MGL_YFLIP_USE_ORIGINAL = 0,
    MGL_YFLIP_USE_SAMPLED_COPY,
} MGLYFlipDecision;

/* Use original storage only when its GL-origin authority matches the current
 * write version. Framebuffer writes invalidate it; uploads/copies record their
 * actual storage orientation. No user shader-name or UV-pattern inference. */
MGLYFlipDecision mglDecideYFlipForSampledRT(Texture *tex, Program *samplingProgram);
bool mglRTWriteAuthorityIsCurrentAndUsesOriginal(Texture *tex);
#ifdef __cplusplus
}
#endif
#endif
