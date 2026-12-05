/* Coordinate sampling decisions depend on the stored texture orientation and
 * its content version. User shader identifiers and UV expressions do not
 * determine framebuffer storage orientation. */
#import "mgl_coordinate.h"

MGLYFlipDecision mglDecideYFlipForSampledRT(Texture *tex, Program *samplingProgram)
{
    (void)samplingProgram;
    if (!tex || !tex->is_render_target) return MGL_YFLIP_USE_ORIGINAL;
    return mglRTWriteAuthorityIsCurrentAndUsesOriginal(tex)
        ? MGL_YFLIP_USE_ORIGINAL : MGL_YFLIP_USE_SAMPLED_COPY;
}

bool mglRTWriteAuthorityIsCurrentAndUsesOriginal(Texture *tex)
{
    if (!tex || !tex->is_render_target) {
        return false;
    }

    GLuint auth_packed = tex->mtl_render_yflip_authority;
    GLuint auth_ver = auth_packed >> 1;
    bool render_uses_original = (auth_packed & 1u) != 0u;

    return (auth_ver == tex->mtl_render_target_write_version) && render_uses_original;
}
