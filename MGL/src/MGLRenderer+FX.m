#import "MGLRenderer_Private.h"
#include "mgl_fx.h"

#if __has_include(<MetalFX/MTLFXSpatialScaler.h>)
#import <MetalFX/MTLFXSpatialScaler.h>

static BOOL mglFXValidTexture(Texture *texture)
{
    return texture && texture->target == GL_TEXTURE_2D && texture->internalformat == GL_RGBA8 &&
           texture->num_levels == 1 && texture->faces[0].levels &&
           texture->samples <= 1 && !texture->params.swizzled;
}

static BOOL mglFXValidBacking(id<MTLTexture> texture)
{
    return texture && texture.textureType == MTLTextureType2D &&
           texture.pixelFormat == MTLPixelFormatRGBA8Unorm &&
           !texture.framebufferOnly && texture.storageMode != MTLStorageModeMemoryless &&
           texture.hazardTrackingMode != MTLHazardTrackingModeUntracked;
}

static id<MTLTexture> mglFXLevelZero(id<MTLTexture> texture)
{
    // MGL may reserve backing mips beyond the only level defined in GL.
    if (texture.mipmapLevelCount == 1) return texture;
    return [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2D
        levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 1)];
}

static id<MTLTexture> mglFXScratchTexture(id<MTLDevice> device, id<MTLTexture> model,
                                         MTLTextureUsage usage)
{
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:model.pixelFormat
        width:model.width height:model.height mipmapped:NO];
    descriptor.storageMode = MTLStorageModePrivate;
    descriptor.hazardTrackingMode = MTLHazardTrackingModeTracked;
    descriptor.usage = usage;
    return [device newTextureWithDescriptor:descriptor];
}

@implementation MGLRenderer (FX)

- (BOOL)supportsFXSpatial
{
    if (@available(macOS 13.0, *)) {
        return _device && [MTLFXSpatialScalerDescriptor supportsDevice:_device];
    }
    return NO;
}

- (BOOL)prepareFXScalerFrom:(id<MTLTexture>)source to:(id<MTLTexture>)destination
                 colorMode:(MTLFXSpatialScalerColorProcessingMode)mode API_AVAILABLE(macos(13.0))
{
    if (_fxSpatialScaler && _fxSpatialScaler.inputWidth == source.width &&
        _fxSpatialScaler.inputHeight == source.height &&
        _fxSpatialScaler.outputWidth == destination.width &&
        _fxSpatialScaler.outputHeight == destination.height &&
        _fxSpatialScaler.colorProcessingMode == mode) {
        return YES;
    }

    MTLFXSpatialScalerDescriptor *descriptor = [MTLFXSpatialScalerDescriptor new];
    descriptor.colorTextureFormat = source.pixelFormat;
    descriptor.outputTextureFormat = destination.pixelFormat;
    descriptor.inputWidth = source.width;
    descriptor.inputHeight = source.height;
    descriptor.outputWidth = destination.width;
    descriptor.outputHeight = destination.height;
    descriptor.colorProcessingMode = mode;
    _fxSpatialScaler = [descriptor newSpatialScalerWithDevice:_device];
    _fxSpatialInput = nil;
    _fxSpatialOutput = nil;
    return _fxSpatialScaler != nil;
}

- (BOOL)blitFXColorFrom:(id<MTLTexture>)source to:(id<MTLTexture>)destination
{
    id<MTLBlitCommandEncoder> blit = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
    if (!blit) return NO;

    [blit copyFromTexture:source toTexture:destination];
    [blit endEncoding];
    return YES;
}

- (int32_t)upscaleFXSpatialFrom:(Texture *)input to:(Texture *)output
                     colorMode:(MTLFXSpatialScalerColorProcessingMode)mode API_AVAILABLE(macos(13.0))
{
    if (![self bindMTLTextureLocked:input] || ![self bindMTLTextureLocked:output]) {
        return MGL_FX_ENCODING_FAILED;
    }

    id<MTLTexture> source = (__bridge id<MTLTexture>)input->mtl_data;
    id<MTLTexture> destination = (__bridge id<MTLTexture>)output->mtl_data;
    if (!mglFXValidBacking(source) || !mglFXValidBacking(destination) || source == destination) {
        return MGL_FX_INVALID_TEXTURE;
    }
    source = mglFXLevelZero(source);
    destination = mglFXLevelZero(destination);
    if (!source || !destination) return MGL_FX_INVALID_TEXTURE;
    if (![self prepareFXScalerFrom:source to:destination colorMode:mode]) {
        return MGL_FX_INVALID_CONFIGURATION;
    }

    [self endRenderEncodingLocked];
    if (![self ensureWritableCommandBufferLocked:"MetalFX spatial upscale"]) {
        return MGL_FX_ENCODING_FAILED;
    }

    BOOL sourceBottomOrigin = !input->is_render_target || mglRTWriteAuthorityIsCurrentAndUsesOriginal(input);
    BOOL destinationBottomOrigin = !output->is_render_target || mglRTWriteAuthorityIsCurrentAndUsesOriginal(output);
    BOOL flipOutput = sourceBottomOrigin != destinationBottomOrigin;
    MTLTextureUsage inputUsage = _fxSpatialScaler.colorTextureUsage;
    MTLTextureUsage outputUsage = _fxSpatialScaler.outputTextureUsage;
    id<MTLTexture> fxInput = source;
    id<MTLTexture> fxOutput = destination;
    if ((source.usage & inputUsage) != inputUsage) {
        if (!_fxSpatialInput) _fxSpatialInput = mglFXScratchTexture(_device, source, inputUsage);
        fxInput = _fxSpatialInput;
        if (!fxInput || ![self blitFXColorFrom:source to:fxInput]) return MGL_FX_ENCODING_FAILED;
    }
    if (flipOutput || destination.storageMode != MTLStorageModePrivate ||
        (destination.usage & outputUsage) != outputUsage) {
        if (!_fxSpatialOutput) {
            _fxSpatialOutput = mglFXScratchTexture(_device, destination, outputUsage | MTLTextureUsageShaderRead);
        }
        fxOutput = _fxSpatialOutput;
        if (!fxOutput) return MGL_FX_ENCODING_FAILED;
    }

    _fxSpatialScaler.colorTexture = fxInput;
    _fxSpatialScaler.outputTexture = fxOutput;
    _fxSpatialScaler.inputContentWidth = fxInput.width;
    _fxSpatialScaler.inputContentHeight = fxInput.height;
    @try {
        [_fxSpatialScaler encodeToCommandBuffer:_currentCommandBuffer];
    } @finally {
        _fxSpatialScaler.colorTexture = nil;
        _fxSpatialScaler.outputTexture = nil;
    }

    if (flipOutput) {
        if (![self copyComputeImageFromTexture:fxOutput level:0 toTexture:destination level:0]) {
            return MGL_FX_ENCODING_FAILED;
        }
    } else if (fxOutput != destination && ![self blitFXColorFrom:fxOutput to:destination]) {
        return MGL_FX_ENCODING_FAILED;
    }

    mglMarkTextureLevelMetalFilled(output, 0, destination.width * destination.height * 4);
    output->mtl_render_yflip_authority =
        (output->mtl_render_target_write_version << 1) | (destinationBottomOrigin ? 1u : 0u);
    output->metal_data_authoritative = GL_TRUE;
    output->faces[0].levels[0].metal_data_authoritative = GL_TRUE;
    return MGL_FX_OK;
}

- (int32_t)encodeFXSpatialFrom:(Texture *)input to:(Texture *)output
                     colorMode:(MTLFXSpatialScalerColorProcessingMode)mode API_AVAILABLE(macos(13.0))
{
    METAL_LOCK();
    @try {
        return [self upscaleFXSpatialFrom:input to:output colorMode:mode];
    } @catch (NSException *exception) {
        NSLog(@"MGL MetalFX: %@", exception.reason);
        return MGL_FX_ENCODING_FAILED;
    } @finally {
        METAL_UNLOCK();
    }
}

@end

static MGLRenderer *mglFXRenderer(GLMContext context)
{
    return context ? (__bridge MGLRenderer *)context->mtl_funcs.mtlObj : nil;
}
#endif

uint32_t mglFXGetCapabilities(uint32_t abiVersion)
{
#if __has_include(<MetalFX/MTLFXSpatialScaler.h>)
    @autoreleasepool {
        if (abiVersion == MGL_FX_ABI_VERSION_1 && [mglFXRenderer(MGLgetCurrentContext()) supportsFXSpatial]) {
            return MGL_FX_CAP_SPATIAL;
        }
    }
#endif
    return 0;
}

int32_t mglFXUpscaleSpatial(uint32_t abiVersion, uint32_t inputTexture, uint32_t outputTexture,
                            uint32_t colorMode)
{
#if __has_include(<MetalFX/MTLFXSpatialScaler.h>)
    if (@available(macOS 13.0, *)) {
        @autoreleasepool {
            GLMContext context = MGLgetCurrentContext();
            MGLRenderer *renderer = mglFXRenderer(context);
            if (abiVersion != MGL_FX_ABI_VERSION_1 || ![renderer supportsFXSpatial]) {
                return MGL_FX_UNSUPPORTED;
            }

            Texture *input = findTexture(context, inputTexture);
            Texture *output = findTexture(context, outputTexture);
            if (input == output || !mglFXValidTexture(input) || !mglFXValidTexture(output)) {
                return MGL_FX_INVALID_TEXTURE;
            }
            if (colorMode > MGL_FX_COLOR_LINEAR || !input->width || !input->height ||
                output->width < input->width || output->height < input->height ||
                (output->width == input->width && output->height == input->height)) {
                return MGL_FX_INVALID_CONFIGURATION;
            }

            mglFlushPendingDraws(context);
            MTLFXSpatialScalerColorProcessingMode mode = colorMode == MGL_FX_COLOR_LINEAR
                ? MTLFXSpatialScalerColorProcessingModeLinear : MTLFXSpatialScalerColorProcessingModePerceptual;
            return [renderer encodeFXSpatialFrom:input to:output colorMode:mode];
        }
    }
#endif
    return MGL_FX_UNSUPPORTED;
}
