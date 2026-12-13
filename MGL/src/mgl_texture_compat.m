/*
 * mgl_texture_compat.m
 * MGL
 *
 * Implementation of the Texture Compatibility Subsystem.
 *
 * See mgl_texture_compat.h for the architectural rationale.  This module
 * owns the pure spec-compliance helpers for translating OpenGL texture
 * semantics to Metal:
 *   - Pixel format classification (depth/stencil, packed, data-kind).
 *   - Mipmap level dimension computation.
 *   - Sampled texture views for restricted mip ranges.
 *   - GL swizzle → Metal swizzle mapping (single-channel R8 expansion).
 *   - RGB → RGBA channel expansion for formats Metal does not support
 *     natively.
 *
 * These helpers do not touch the command buffer or render encoder.
 * Sampled mip views are cached on the GL texture that owns the Metal storage.
 *
 * External dependencies:
 *   - numComponentsForFormat / sizeForInternalFormat (pixel_utils.c) for
 *     GL format introspection.
 *   - Metal framework for MTLPixelFormat / MTLTexture / MTLTextureSwizzle.
 */

#import "mgl_texture_compat.h"
#include "mgl_texture_transfer.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#import "mgl_trace_log.h"
#import "mgl_frame_activity.h"

#import "mgl_environment.h"

/* GL format introspection helpers implemented in pixel_utils.c.  Declared
 * here so this module does not need to include the full MGLRenderer private
 * header. */
GLuint numComponentsForFormat(GLenum format);
GLuint sizeForInternalFormat(GLenum internalformat, GLenum format, GLenum type);

static bool mglTextureMinFilterUsesMipmaps(GLenum minFilter)
{
    switch (minFilter) {
        case GL_NEAREST_MIPMAP_NEAREST:
        case GL_LINEAR_MIPMAP_NEAREST:
        case GL_NEAREST_MIPMAP_LINEAR:
        case GL_LINEAR_MIPMAP_LINEAR:
            return true;
        default:
            return false;
    }
}

MGLTextureDataKind mglTextureDataKindForPixelFormat(MTLPixelFormat pixelFormat)
{
    switch (pixelFormat) {
        case MTLPixelFormatR8Sint:
        case MTLPixelFormatRG8Sint:
        case MTLPixelFormatRGBA8Sint:
        case MTLPixelFormatR16Sint:
        case MTLPixelFormatRG16Sint:
        case MTLPixelFormatRGBA16Sint:
        case MTLPixelFormatR32Sint:
        case MTLPixelFormatRG32Sint:
        case MTLPixelFormatRGBA32Sint:
            return MGLTextureDataKindSint;

        case MTLPixelFormatR8Uint:
        case MTLPixelFormatRG8Uint:
        case MTLPixelFormatRGBA8Uint:
        case MTLPixelFormatR16Uint:
        case MTLPixelFormatRG16Uint:
        case MTLPixelFormatRGBA16Uint:
        case MTLPixelFormatR32Uint:
        case MTLPixelFormatRG32Uint:
        case MTLPixelFormatRGBA32Uint:
        case MTLPixelFormatRGB10A2Uint:
            return MGLTextureDataKindUint;

        case MTLPixelFormatInvalid:
            return MGLTextureDataKindUnknown;

        case MTLPixelFormatDepth16Unorm:
        case MTLPixelFormatDepth32Float:
        case MTLPixelFormatDepth24Unorm_Stencil8:
        case MTLPixelFormatDepth32Float_Stencil8:
            return MGLTextureDataKindDepth;

        default:
            return MGLTextureDataKindFloat;
    }
}

const char *mglTextureDataKindName(MGLTextureDataKind kind)
{
    switch (kind) {
        case MGLTextureDataKindFloat: return "float";
        case MGLTextureDataKindSint:  return "sint";
        case MGLTextureDataKindUint:  return "uint";
        case MGLTextureDataKindDepth: return "depth";
        default:                      return "unknown";
    }
}

NSUInteger mglMetalTextureLevelDimension(NSUInteger base, NSUInteger level)
{
    NSUInteger value = MAX((NSUInteger)1u, base);
    while (level-- > 0u && value > 1u) {
        value >>= 1u;
    }
    return MAX((NSUInteger)1u, value);
}

/* Reuse a bounded set of ranges for the original storage. Mirrors may
 * be replaced independently and retain the ordinary view creation path. */
enum { kSampledMipViewSlots = 4 };

@interface MGLSampledMipViewCache : NSObject {
@public
    id<MTLTexture> source;
    id<MTLTexture> views[kSampledMipViewSlots];
    NSRange ranges[kSampledMipViewSlots];
    NSUInteger nextSlot;
}
@end
@implementation MGLSampledMipViewCache
@end

static BOOL mglSampledMipViewCacheEnabled(void)
{
    static dispatch_once_t once;
    static BOOL enabled;
    dispatch_once(&once, ^{
        enabled = !mglEnvFlagEnabled("MGL_DISABLE_SAMPLED_MIP_VIEW_CACHE") &&
            !mglDrawOptions()->parallelEncode;
    });
    return enabled;
}

id<MTLTexture> mglSampledTextureViewForBaseLevel(Texture *ptr,
                                                 id<MTLTexture> texture)
{
    if (!ptr || !texture) return texture;
    if (ptr->mipmap_levels == 0u) return texture;
    if (ptr->params.base_level >= ptr->mipmap_levels) return texture;

    GLuint baseLevel = ptr->params.base_level;
    if ((NSUInteger)baseLevel >= texture.mipmapLevelCount) {
        return texture;
    }

    GLuint maxLevel = (ptr->params.max_level == 1000u)
        ? (ptr->mipmap_levels - 1u)
        : ptr->params.max_level;
    if (maxLevel < baseLevel) maxLevel = baseLevel;
    if (maxLevel >= ptr->mipmap_levels) maxLevel = ptr->mipmap_levels - 1u;
    if ((NSUInteger)maxLevel >= texture.mipmapLevelCount) maxLevel = (GLuint)texture.mipmapLevelCount - 1u;

    NSUInteger levelCount = maxLevel - baseLevel + 1u;
    if (levelCount == 0u) return texture;
    /* MAX_LEVEL also restricts implicit LOD/gather when BASE_LEVEL is zero.
     * A depth pyramid can sample mip 0 while rendering mip 1 of the same
     * object; exposing the full texture would gather the unwritten mip 1. */
    if (baseLevel == 0u && levelCount == texture.mipmapLevelCount) return texture;

    NSUInteger sliceCount = texture.arrayLength;
    if (texture.textureType == MTLTextureTypeCube ||
        texture.textureType == MTLTextureTypeCubeArray) {
        sliceCount = texture.arrayLength * 6u;
    }

    NSRange levels = NSMakeRange(baseLevel, levelCount);
    BOOL originalBacking = texture == (__bridge id<MTLTexture>)ptr->mtl_data;
    uint64_t auditFrame = originalBacking ? mglBufferSyncAuditFrame() : 0u;
    MGLSampledMipViewCache *cache = nil;
    if (originalBacking && mglSampledMipViewCacheEnabled()) {
        cache = (__bridge MGLSampledMipViewCache *)ptr->mtl_sampled_mip_view_cache;
        if (cache && cache->source == texture) {
            for (NSUInteger slot = 0; slot < kSampledMipViewSlots; ++slot) {
                if (cache->views[slot] && NSEqualRanges(cache->ranges[slot], levels)) {
                    if (auditFrame) fprintf(stderr, "MGL SAMPLE MIP VIEW frame=%llu hit=1\n",
                                            (unsigned long long)auditFrame);
                    return cache->views[slot];
                }
            }
        } else {
            if (ptr->mtl_sampled_mip_view_cache) CFRelease(ptr->mtl_sampled_mip_view_cache);
            cache = [MGLSampledMipViewCache new];
            cache->source = texture;
            ptr->mtl_sampled_mip_view_cache = (void *)CFBridgingRetain(cache);
        }
    }

    id<MTLTexture> levelView = [texture newTextureViewWithPixelFormat:texture.pixelFormat
                                                           textureType:texture.textureType
                                                                levels:levels
                                                                slices:NSMakeRange(0, sliceCount)];
    if (levelView) {
        if (auditFrame) fprintf(stderr, "MGL SAMPLE MIP VIEW frame=%llu hit=0\n",
                                (unsigned long long)auditFrame);
        if (cache) {
            cache->views[cache->nextSlot] = levelView;
            cache->ranges[cache->nextSlot] = levels;
            cache->nextSlot = (cache->nextSlot + 1u) % kSampledMipViewSlots;
        }
        static uint64_t s_sampledBaseViewTraceCount = 0;
        uint64_t hit = ++s_sampledBaseViewTraceCount;
        if (hit <= 256ull || (hit % 1024ull) == 0ull) {
            mglTraceLogExternal("TEX_BASE_VIEW tex=%u target=0x%x minFilter=0x%x mipFilter=%d base=%u max=%u levels=%lu glLevels=%u mips=%u original=%p originalSize=%lux%lu originalLevels=%lu view=%p viewSize=%lux%lu viewLevels=%lu fmt=%lu type=%lu hit=%llu",
                                (unsigned)ptr->name,
                                (unsigned)ptr->target,
                                (unsigned)ptr->params.min_filter,
                                mglTextureMinFilterUsesMipmaps(ptr->params.min_filter) ? 1 : 0,
                                (unsigned)baseLevel,
                                (unsigned)maxLevel,
                                (unsigned long)levelCount,
                                (unsigned)ptr->num_levels,
                                (unsigned)ptr->mipmap_levels,
                                texture,
                                (unsigned long)texture.width,
                                (unsigned long)texture.height,
                                (unsigned long)texture.mipmapLevelCount,
                                levelView,
                                (unsigned long)levelView.width,
                                (unsigned long)levelView.height,
                                (unsigned long)levelView.mipmapLevelCount,
                                (unsigned long)texture.pixelFormat,
                                (unsigned long)texture.textureType,
                                (unsigned long long)hit);
        }
    }
    return levelView ? levelView : texture;
}

NSUInteger mglStoredColorComponentsForTexture(Texture *tex)
{
    if (!tex) {
        return 4;
    }

    GLuint components = numComponentsForFormat(tex->internalformat);
    return components > 0 ? (NSUInteger)components : 4;
}

MTLTextureSwizzle mglMTLSwizzleForGLSwizzle(Texture *tex, GLenum swizzle)
{
    NSUInteger components = mglStoredColorComponentsForTexture(tex);

    switch (swizzle)
    {
        case GL_ZERO: return MTLTextureSwizzleZero;
        case GL_ONE: return MTLTextureSwizzleOne;
        case GL_RED: return components >= 1 ? MTLTextureSwizzleRed : MTLTextureSwizzleZero;
        case GL_GREEN: return components >= 2 ? MTLTextureSwizzleGreen : MTLTextureSwizzleZero;
        case GL_BLUE: return components >= 3 ? MTLTextureSwizzleBlue : MTLTextureSwizzleZero;
        case GL_ALPHA: return components >= 4 ? MTLTextureSwizzleAlpha : MTLTextureSwizzleOne;
        default:
            NSLog(@"MGL ERROR: Unknown swizzle value 0x%x in swizzleTexDesc", swizzle);
            return MTLTextureSwizzleZero;
    }
}

bool mglTextureUploadNeedsSingleChannelSwizzle(const Texture *tex)
{
    if (!tex || !tex->params.swizzled) {
        return false;
    }

    switch (tex->internalformat)
    {
        case GL_R8:
            return true;
        default:
            return false;
    }
}

static uint8_t mglResolveR8SwizzledComponent(GLenum swizzle, uint8_t red)
{

    switch (swizzle)
    {
        case GL_RED: return red;
        case GL_ALPHA:
        case GL_ONE: return 0xff;
        case GL_GREEN:
        case GL_BLUE:
        case GL_ZERO:
        default:
            return 0x00;
    }
}

static bool mglExpandR8(const Texture *tex, MTLPixelFormat format)
{
    return format == MTLPixelFormatRGBA8Unorm && mglTextureUploadNeedsSingleChannelSwizzle(tex);
}

bool mglTextureInternalFormatNeedsRGBA8Expansion(GLenum internalformat,
                                                 MTLPixelFormat pixelFormat)
{
    /* Metal has no RGB8 pixel format, so GL_RGB8-family internal formats are
     * backed by RGBA8 variants.  The CPU data is 3 bytes/pixel (RGB) but Metal
     * expects 4 bytes/pixel (RGBA), so expansion is required. */
    bool isRGBA8Variant =
        (pixelFormat == MTLPixelFormatRGBA8Unorm ||
         pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB ||
         pixelFormat == MTLPixelFormatRGBA8Snorm ||
         pixelFormat == MTLPixelFormatRGBA8Sint ||
         pixelFormat == MTLPixelFormatRGBA8Uint);
    if (!isRGBA8Variant) {
        return false;
    }

    switch (internalformat) {
        /* Packed legacy formats (already handled) */
        case GL_RGB4:
        case GL_RGB5:
        case GL_RGB10:
        case GL_RGB12:
        case GL_RGBA2:
        case GL_RGBA4:
        case GL_RGB5_A1:
        case GL_R3_G3_B2:
        /* 8-bit RGB formats – 3 bytes/pixel in CPU, 4 bytes/pixel in Metal */
        case GL_RGB8:
        case GL_SRGB8:
        case GL_RGB8_SNORM:
        case GL_RGB8I:
        case GL_RGB8UI:
            return true;
        default:
            return false;
    }
}

uint32_t mglReadPackedUploadLE(const uint8_t *src, NSUInteger bytes)
{
    uint32_t value = 0u;
    if (!src) {
        return 0u;
    }
    if (bytes > sizeof(value)) {
        bytes = sizeof(value);
    }
    for (NSUInteger i = 0; i < bytes; i++) {
        value |= ((uint32_t)src[i]) << (i * 8u);
    }
    return value;
}

uint8_t mglExpandUNormBitsTo8(uint32_t value, uint32_t bits)
{
    if (bits == 0u) {
        return 0u;
    }
    if (bits >= 8u) {
        return (uint8_t)(value >> (bits - 8u));
    }
    uint32_t maxv = (1u << bits) - 1u;
    return (uint8_t)((value * 255u + (maxv / 2u)) / maxv);
}

bool mglTextureNeedsChannelExpansion(GLenum internalformat,
                                     MTLPixelFormat pixelFormat)
{
    /* Only handle non-RGBA8 Metal pixel formats */
    bool isRGBA16Variant =
        (pixelFormat == MTLPixelFormatRGBA16Unorm ||
         pixelFormat == MTLPixelFormatRGBA16Snorm ||
         pixelFormat == MTLPixelFormatRGBA16Float ||
         pixelFormat == MTLPixelFormatRGBA16Sint ||
         pixelFormat == MTLPixelFormatRGBA16Uint);
    bool isRGBA32Variant =
        (pixelFormat == MTLPixelFormatRGBA32Float ||
         pixelFormat == MTLPixelFormatRGBA32Sint ||
         pixelFormat == MTLPixelFormatRGBA32Uint);
    if (!isRGBA16Variant && !isRGBA32Variant) {
        return false;
    }

    switch (internalformat) {
        case GL_RGB16:
        case GL_RGB16_SNORM:
        case GL_RGB16F:
        case GL_RGB16I:
        case GL_RGB16UI:
        case GL_RGB32F:
        case GL_RGB32I:
        case GL_RGB32UI:
        case GL_RGB12:
            return true;
        default:
            return false;
    }
}

bool mglTextureRequiresUploadExpansion(const Texture *tex)
{
    if (!tex) return false;
    id<MTLTexture> backing = (__bridge id<MTLTexture>)tex->mtl_data;
    MTLPixelFormat format = backing.pixelFormat;
    return mglExpandR8(tex, format) ||
           mglTextureInternalFormatNeedsRGBA8Expansion(tex->internalformat, format) ||
           mglTextureNeedsChannelExpansion(tex->internalformat, format);
}

static NSUInteger rgba8SourceSize(GLenum internal)
{
    NSUInteger srcPixelBytes = 0u;
    switch (internal) {
        case GL_R3_G3_B2:
            srcPixelBytes = 1u;
            break;
        case GL_RGBA2:
        case GL_RGB4:
        case GL_RGB5:
        case GL_RGBA4:
        case GL_RGB5_A1:
            srcPixelBytes = 2u;
            break;
        case GL_RGB10:
        case GL_RGB12:
            srcPixelBytes = 4u;
            break;
        case GL_RGB8:
        case GL_SRGB8:
        case GL_RGB8_SNORM:
        case GL_RGB8I:
        case GL_RGB8UI:
            srcPixelBytes = 3u;
            break;
        default:
            return 0;
    }
    return srcPixelBytes;
}

static void expandRGBA8Row(GLenum internal, const uint8_t *srcRow, uint8_t *dstRow,
                           NSUInteger width, NSUInteger srcPixelBytes)
{
    for (NSUInteger x = 0; x < width; x++) {
        const uint8_t *srcPixel = srcRow + x * srcPixelBytes;
        uint32_t packed = mglReadPackedUploadLE(srcPixel, srcPixelBytes);
        uint8_t r = 0u;
        uint8_t g = 0u;
        uint8_t b = 0u;
        uint8_t a = 0xffu;

        switch (internal) {
            case GL_RGB8:
            case GL_SRGB8:
            case GL_RGB:
                r = srcPixel[0];
                g = srcPixel[1];
                b = srcPixel[2];
                a = 0xffu;
                break;
            case GL_RGB8_SNORM:
                r = srcPixel[0];
                g = srcPixel[1];
                b = srcPixel[2];
                a = 0x7fu;  /* 1.0 in snorm */
                break;
            case GL_RGB8I:
            case GL_RGB8UI:
                r = srcPixel[0];
                g = srcPixel[1];
                b = srcPixel[2];
                a = 1u;  /* 1 in integer */
                break;
            case GL_R3_G3_B2:
                r = mglExpandUNormBitsTo8((packed >> 5u) & 0x7u, 3u);
                g = mglExpandUNormBitsTo8((packed >> 2u) & 0x7u, 3u);
                b = mglExpandUNormBitsTo8(packed & 0x3u, 2u);
                break;
            case GL_RGB4:
            case GL_RGB5:
                /* CPU data is raw GL_UNSIGNED_SHORT_5_6_5 (unpackTexture
                 * memcpy fallback when mglBuildCPUPixelLayout fails).
                 * R at bits 11-15, G at bits 5-10, B at bits 0-4. */
                r = mglExpandUNormBitsTo8((packed >> 11u) & 0x1fu, 5u);
                g = mglExpandUNormBitsTo8((packed >> 5u) & 0x3fu, 6u);
                b = mglExpandUNormBitsTo8(packed & 0x1fu, 5u);
                break;
            case GL_RGB10:
                r = mglExpandUNormBitsTo8(packed & 0x3ffu, 10u);
                g = mglExpandUNormBitsTo8((packed >> 10u) & 0x3ffu, 10u);
                b = mglExpandUNormBitsTo8((packed >> 20u) & 0x3ffu, 10u);
                break;
            case GL_RGB12:
                r = mglExpandUNormBitsTo8(packed & 0xfffu, 12u);
                g = mglExpandUNormBitsTo8((packed >> 12u) & 0xfffu, 12u);
                b = mglExpandUNormBitsTo8((packed >> 24u) & 0xfffu, 12u);
                break;
            case GL_RGBA2:
                /* GL_RGBA2 stored as 4 bits/component (same as GL_RGBA4)
                 * to preserve precision when CTS uses 4_4_4_4 type.
                 * CPU layout stores R at bit_offset 12, G at 8, B at 4, A at 0. */
            case GL_RGBA4:
                /* CPU layout stores R at bit_offset 12, G at 8, B at 4, A at 0. */
                r = mglExpandUNormBitsTo8((packed >> 12u) & 0xfu, 4u);
                g = mglExpandUNormBitsTo8((packed >> 8u) & 0xfu, 4u);
                b = mglExpandUNormBitsTo8((packed >> 4u) & 0xfu, 4u);
                a = mglExpandUNormBitsTo8(packed & 0xfu, 4u);
                break;
            case GL_RGB5_A1:
                /* CPU layout stores R at bit_offset 11, G at 6, B at 1, A at 0. */
                r = mglExpandUNormBitsTo8((packed >> 11u) & 0x1fu, 5u);
                g = mglExpandUNormBitsTo8((packed >> 6u) & 0x1fu, 5u);
                b = mglExpandUNormBitsTo8((packed >> 1u) & 0x1fu, 5u);
                a = (packed & 0x1u) ? 0xffu : 0x00u;
                break;
            default:
                break;
        }

        uint8_t *out = dstRow + x * 4u;
        out[0] = r;
        out[1] = g;
        out[2] = b;
        out[3] = a;
    }
}

bool mglExpandTextureUpload(const Texture *tex, MTLPixelFormat format, const void *source,
                            NSUInteger available, NSUInteger width, NSUInteger height,
                            NSUInteger depth, NSUInteger *rowPitch, NSUInteger *imagePitch,
                            void **expanded)
{
    *expanded = NULL;
    GLenum internal = tex->internalformat;
    bool swizzle = mglExpandR8(tex, format);
    bool rgba8 = mglTextureInternalFormatNeedsRGBA8Expansion(internal, format);
    if (!swizzle && !rgba8 && !mglTextureNeedsChannelExpansion(internal, format)) return true;

    NSUInteger component = 1;
    uint32_t alpha = 1;
    if (!rgba8 && !swizzle) {
        switch (format) {
            case MTLPixelFormatRGBA16Unorm: component = 2; alpha = 65535; break;
            case MTLPixelFormatRGBA16Snorm: component = 2; alpha = 32767; break;
            case MTLPixelFormatRGBA16Float: component = 2; alpha = 0x3c00; break;
            case MTLPixelFormatRGBA16Sint:
            case MTLPixelFormatRGBA16Uint: component = 2; break;
            case MTLPixelFormatRGBA32Float: component = 4; alpha = 0x3f800000; break;
            case MTLPixelFormatRGBA32Sint:
            case MTLPixelFormatRGBA32Uint: component = 4; break;
            default: return false;
        }
    }
    NSUInteger srcPixel = swizzle ? 1 : (rgba8 ? rgba8SourceSize(internal) : 3 * component);
    NSUInteger dstPixel = 4 * component;
    if (!source || !width || !height || !depth || !srcPixel || width > *rowPitch / srcPixel ||
        height - 1 > NSUIntegerMax / *rowPitch) return false;
    NSUInteger lastRow = (height - 1) * *rowPitch;
    if (lastRow > available || width * srcPixel > available - lastRow) return false;
    NSUInteger span = lastRow + width * srcPixel;
    if (depth > 1 && (*imagePitch < span || depth - 1 > (available - span) / *imagePitch))
        return false;

    if (width > (512UL * 1024 * 1024) / dstPixel / height / depth) return false;
    NSUInteger row = width * dstPixel, image = row * height;
    uint8_t *result = malloc(image * depth);
    if (!result) return false;
    for (NSUInteger z = 0; z < depth; ++z) {
        for (NSUInteger y = 0; y < height; ++y) {
            const uint8_t *src = (const uint8_t *)source + z * *imagePitch + y * *rowPitch;
            uint8_t *dst = result + z * image + y * row;
            if (swizzle) {
                for (NSUInteger x = 0; x < width; ++x) {
                    dst[4*x]   = mglResolveR8SwizzledComponent(tex->params.swizzle_r, src[x]);
                    dst[4*x+1] = mglResolveR8SwizzledComponent(tex->params.swizzle_g, src[x]);
                    dst[4*x+2] = mglResolveR8SwizzledComponent(tex->params.swizzle_b, src[x]);
                    dst[4*x+3] = mglResolveR8SwizzledComponent(tex->params.swizzle_a, src[x]);
                }
            } else if (rgba8) {
                expandRGBA8Row(internal, src, dst, width, srcPixel);
            } else {
                for (NSUInteger x = 0; x < width; ++x) {
                    memcpy(dst + x * dstPixel, src + x * srcPixel, srcPixel);
                    memcpy(dst + x * dstPixel + srcPixel, &alpha, component);
                }
            }
        }
    }
    *expanded = result;
    *rowPitch = row;
    *imagePitch = image;
    return true;
}

/* === Layer pixel format helpers === */

BOOL mglMetalLayerPixelFormatIsSupported(MTLPixelFormat pixelFormat)
{
    switch (pixelFormat) {
        case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB:
            return YES;
        default:
            return NO;
    }
}

MTLPixelFormat mglSRGBPixelFormat(MTLPixelFormat fmt)
{
    switch (fmt) {
        case MTLPixelFormatRGBA8Unorm:   return MTLPixelFormatRGBA8Unorm_sRGB;
        case MTLPixelFormatBGRA8Unorm:   return MTLPixelFormatBGRA8Unorm_sRGB;
        default: return fmt;
    }
}

MTLPixelFormat mglLinearPixelFormat(MTLPixelFormat fmt)
{
    switch (fmt) {
        case MTLPixelFormatRGBA8Unorm_sRGB: return MTLPixelFormatRGBA8Unorm;
        case MTLPixelFormatBGRA8Unorm_sRGB: return MTLPixelFormatBGRA8Unorm;
        default: return fmt;
    }
}
