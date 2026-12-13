#import "MGLRenderer_Private.h"
#include "mgl_fx.h"
#include <math.h>

#if __has_include(<MetalFX/MTLFXSpatialScaler.h>)
#import <MetalFX/MTLFXSpatialScaler.h>
#import <MetalFX/MTLFXTemporalScaler.h>

#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 140400
#define MGL_FX_HAS_REACTIVE_MASK 1
#else
#define MGL_FX_HAS_REACTIVE_MASK 0
#endif

static BOOL mglFXValidLevelZero(Texture *texture)
{
    TextureLevel *level = mglTextureLevelForFace(texture, 0, 0);
    return level && level->complete && texture->target == GL_TEXTURE_2D &&
           texture->samples <= 1 && !texture->params.swizzled;
}

static BOOL mglFXValidBacking(id<MTLTexture> texture)
{
    return texture && texture.textureType == MTLTextureType2D &&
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

typedef NS_ENUM(NSUInteger, MGLFXTextureRole) {
    MGLFXColor,
    MGLFXDepth,
    MGLFXMotion,
    MGLFXMask,
    MGLFXOutput,
    MGLFXTextureCount
};

API_AVAILABLE(macos(13.0))
@interface MGLFXTemporalStream : NSObject {
@public
    id<MTLFXTemporalScaler> scaler;
    id<MTLTexture> scratch[MGLFXTextureCount];
    BOOL reversedDepth;
    BOOL hasMask;
    BOOL needsReset;
    BOOL bottomOrigin;
}
@end

@implementation MGLFXTemporalStream
@end

static BOOL mglFXBottomOrigin(Texture *texture)
{
    return !texture->is_render_target || mglRTWriteAuthorityIsCurrentAndUsesOriginal(texture);
}

static void mglFXMarkOutput(Texture *texture, id<MTLTexture> backing, BOOL bottomOrigin)
{
    size_t pixelSize = backing.pixelFormat == MTLPixelFormatRGBA16Float ? 8 : 4;
    mglMarkTextureLevelMetalFilled(texture, 0, backing.width * backing.height * pixelSize);
    texture->mtl_render_yflip_authority =
        (texture->mtl_render_target_write_version << 1) | (bottomOrigin ? 1u : 0u);
    mglMarkTextureGPUWritten(texture, 0, 0, 1);
}

static BOOL mglFXTemporalFormatsMatch(id<MTLTexture> const *textures)
{
    MTLPixelFormat color = textures[MGLFXColor].pixelFormat;
    MTLPixelFormat depth = textures[MGLFXDepth].pixelFormat;
    return (color == MTLPixelFormatRGBA8Unorm || color == MTLPixelFormatRGBA16Float) &&
           textures[MGLFXOutput].pixelFormat == color &&
           (depth == MTLPixelFormatR32Float || depth == MTLPixelFormatDepth32Float) &&
           textures[MGLFXMotion].pixelFormat == MTLPixelFormatRG16Float &&
           (!textures[MGLFXMask] || textures[MGLFXMask].pixelFormat == MTLPixelFormatR8Unorm);
}

@implementation MGLRenderer (FX)

- (BOOL)supportsFXSpatial
{
    if (@available(macOS 13.0, *)) {
        return _device && [MTLFXSpatialScalerDescriptor supportsDevice:_device];
    }
    return NO;
}

- (uint32_t)fxCapabilities
{
    uint32_t capabilities = [self supportsFXSpatial] ? MGL_FX_CAP_SPATIAL : 0;
    if (@available(macOS 13.0, *)) {
        if (_device && [MTLFXTemporalScalerDescriptor supportsDevice:_device]) {
            capabilities |= MGL_FX_CAP_TEMPORAL;
#if MGL_FX_HAS_REACTIVE_MASK
            if (@available(macOS 14.4, *)) capabilities |= MGL_FX_CAP_REACTIVE_MASK;
#endif
        }
    }
    return capabilities;
}

- (uint32_t)createFXTemporal API_AVAILABLE(macos(13.0))
{
    if (!([self fxCapabilities] & MGL_FX_CAP_TEMPORAL)) return 0;
    METAL_LOCK();
    @try {
        if (!_fxTemporalStreams) _fxTemporalStreams = [NSMutableDictionary new];
        do {
            ++_fxNextTemporalStream;
        } while (!_fxNextTemporalStream || _fxTemporalStreams[@(_fxNextTemporalStream)]);
        uint32_t stream = _fxNextTemporalStream;
        _fxTemporalStreams[@(stream)] = [MGLFXTemporalStream new];
        return stream;
    } @catch (NSException *exception) {
        NSLog(@"MGL MetalFX stream: %@", exception.reason);
        return 0;
    } @finally {
        METAL_UNLOCK();
    }
}

- (int32_t)destroyFXTemporal:(uint32_t)name
{
    METAL_LOCK();
    @try {
        BOOL found = _fxTemporalStreams[@(name)] != nil;
        [_fxTemporalStreams removeObjectForKey:@(name)];
        return found ? MGL_FX_OK : MGL_FX_INVALID_CONFIGURATION;
    } @catch (NSException *exception) {
        NSLog(@"MGL MetalFX stream: %@", exception.reason);
        return MGL_FX_ENCODING_FAILED;
    } @finally {
        METAL_UNLOCK();
    }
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

    @try {
#ifdef MGL_TEST_FX_ENCODER_FAILURE
        static dispatch_once_t once;
        __block BOOL fail = NO;
        dispatch_once(&once, ^{ fail = YES; });
        if (fail) [NSException raise:@"MGLTest" format:@"injected MetalFX blit failure"];
#endif
        [blit copyFromTexture:source toTexture:destination];
    } @finally {
        [blit endEncoding];
    }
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
    if (!mglFXValidBacking(source) || !mglFXValidBacking(destination) || source == destination ||
        source.pixelFormat != MTLPixelFormatRGBA8Unorm || destination.pixelFormat != MTLPixelFormatRGBA8Unorm) {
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

    BOOL sourceBottomOrigin = mglFXBottomOrigin(input);
    BOOL destinationBottomOrigin = mglFXBottomOrigin(output);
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

    @try {
        _fxSpatialScaler.colorTexture = fxInput;
        _fxSpatialScaler.outputTexture = fxOutput;
        _fxSpatialScaler.inputContentWidth = fxInput.width;
        _fxSpatialScaler.inputContentHeight = fxInput.height;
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

    mglFXMarkOutput(output, destination, destinationBottomOrigin);
    return MGL_FX_OK;
}

- (int32_t)encodeFXSpatialFrom:(Texture *)input to:(Texture *)output
                     colorMode:(MTLFXSpatialScalerColorProcessingMode)mode API_AVAILABLE(macos(13.0))
{
    METAL_LOCK();
    @try {
        return [self upscaleFXSpatialFrom:input to:output colorMode:mode];
    } @catch (NSException *exception) {
        _fxSpatialScaler = nil;
        NSLog(@"MGL MetalFX: %@", exception.reason);
        return MGL_FX_ENCODING_FAILED;
    } @finally {
        METAL_UNLOCK();
    }
}

- (BOOL)prepareTemporalStream:(MGLFXTemporalStream *)stream
                     textures:(id<MTLTexture> const *)textures
                reversedDepth:(BOOL)reversedDepth API_AVAILABLE(macos(13.0))
{
    id<MTLTexture> color = textures[MGLFXColor];
    id<MTLTexture> output = textures[MGLFXOutput];
    id<MTLTexture> mask = textures[MGLFXMask];
    id<MTLFXTemporalScaler> scaler = stream->scaler;
    if (scaler && scaler.inputWidth == color.width && scaler.inputHeight == color.height &&
        scaler.outputWidth == output.width && scaler.outputHeight == output.height &&
        scaler.colorTextureFormat == color.pixelFormat && scaler.depthTextureFormat == textures[MGLFXDepth].pixelFormat &&
        stream->hasMask == (mask != nil) &&
        stream->reversedDepth == reversedDepth) {
        return YES;
    }

    MTLFXTemporalScalerDescriptor *descriptor = [MTLFXTemporalScalerDescriptor new];
    descriptor.inputWidth = color.width;
    descriptor.inputHeight = color.height;
    descriptor.outputWidth = output.width;
    descriptor.outputHeight = output.height;
    descriptor.colorTextureFormat = color.pixelFormat;
    descriptor.outputTextureFormat = output.pixelFormat;
    descriptor.depthTextureFormat = textures[MGLFXDepth].pixelFormat;
    descriptor.motionTextureFormat = textures[MGLFXMotion].pixelFormat;
    if (mask) {
#if MGL_FX_HAS_REACTIVE_MASK
        if (@available(macOS 14.4, *)) {
            descriptor.reactiveMaskTextureEnabled = YES;
            descriptor.reactiveMaskTextureFormat = mask.pixelFormat;
        } else return NO;
#else
        return NO;
#endif
    }
    stream->scaler = [descriptor newTemporalScalerWithDevice:_device];
    for (NSUInteger role = 0; role < MGLFXTextureCount; ++role) stream->scratch[role] = nil;
    stream->reversedDepth = reversedDepth;
    stream->hasMask = mask != nil;
    stream->needsReset = YES;
    return stream->scaler != nil;
}

- (int32_t)upscaleFXTemporal:(MGLFXTemporalStream *)stream objects:(Texture *const *)objects
                      frame:(const MGLFXTemporalFrame *)frame API_AVAILABLE(macos(13.0))
{
    id<MTLTexture> textures[MGLFXTextureCount] = {nil};
    for (NSUInteger role = 0; role < MGLFXTextureCount; ++role) {
        Texture *object = objects[role];
        if (!object) continue;
        if (![self bindMTLTextureLocked:object]) return MGL_FX_ENCODING_FAILED;
        id<MTLTexture> backing = (__bridge id<MTLTexture>)object->mtl_data;
        if (!mglFXValidBacking(backing)) return MGL_FX_INVALID_TEXTURE;
        textures[role] = mglFXLevelZero(backing);
        if (!textures[role]) return MGL_FX_INVALID_TEXTURE;
    }

    if (!mglFXTemporalFormatsMatch(textures)) return MGL_FX_INVALID_TEXTURE;
    BOOL reversedDepth = (frame->flags & MGL_FX_TEMPORAL_DEPTH_REVERSED) != 0;
    if (![self prepareTemporalStream:stream textures:textures reversedDepth:reversedDepth]) {
        return MGL_FX_INVALID_CONFIGURATION;
    }
    [self endRenderEncodingLocked];
    if (![self ensureWritableCommandBufferLocked:"MetalFX temporal upscale"]) return MGL_FX_ENCODING_FAILED;

    // History stays in the first frame's row order until the next reset.
    BOOL reset = stream->needsReset || (frame->flags & MGL_FX_TEMPORAL_RESET) != 0;
    if (reset) stream->bottomOrigin = mglFXBottomOrigin(objects[MGLFXColor]);
    float ySign = stream->bottomOrigin ? -1.0f : 1.0f;
    id<MTLFXTemporalScaler> scaler = stream->scaler;
    MTLTextureUsage maskUsage = 0;
#if MGL_FX_HAS_REACTIVE_MASK
    if (@available(macOS 14.4, *)) {
        if (objects[MGLFXMask]) maskUsage = scaler.reactiveTextureUsage;
    }
#endif
    MTLTextureUsage usages[] = {scaler.colorTextureUsage, scaler.depthTextureUsage, scaler.motionTextureUsage,
        maskUsage, scaler.outputTextureUsage};
    id<MTLTexture> inputs[MGLFXTextureCount] = {nil};
    for (NSUInteger role = 0; role < MGLFXTextureCount; ++role) {
        id<MTLTexture> texture = textures[role];
        if (!texture) continue;
        BOOL reverseRows = mglFXBottomOrigin(objects[role]) != stream->bottomOrigin;
        BOOL output = role == MGLFXOutput;
        if (!reverseRows && (texture.usage & usages[role]) == usages[role] &&
            (!output || texture.storageMode == MTLStorageModePrivate)) {
            inputs[role] = texture;
            continue;
        }
        if (!stream->scratch[role]) {
            stream->scratch[role] = mglFXScratchTexture(_device, texture, usages[role]);
        }
        id<MTLTexture> staging = stream->scratch[role];
        if (!staging) return MGL_FX_ENCODING_FAILED;
        inputs[role] = staging;
        if (!output) {
            BOOL copied = reverseRows
                ? [self copyComputeImageFromTexture:texture level:0 toTexture:staging level:0]
                : [self blitFXColorFrom:texture to:staging];
            if (!copied) return MGL_FX_ENCODING_FAILED;
        }
    }

    scaler.depthReversed = reversedDepth;
    scaler.reset = reset;
    scaler.motionVectorScaleX = frame->motionScaleX;
    scaler.motionVectorScaleY = ySign * frame->motionScaleY;
    scaler.jitterOffsetX = frame->jitterX;
    scaler.jitterOffsetY = ySign * frame->jitterY;
    scaler.preExposure = 1.0f;
    scaler.inputContentWidth = inputs[MGLFXColor].width;
    scaler.inputContentHeight = inputs[MGLFXColor].height;
    @try {
        scaler.colorTexture = inputs[MGLFXColor];
        scaler.depthTexture = inputs[MGLFXDepth];
        scaler.motionTexture = inputs[MGLFXMotion];
        scaler.outputTexture = inputs[MGLFXOutput];
#if MGL_FX_HAS_REACTIVE_MASK
        if (@available(macOS 14.4, *)) {
            if (objects[MGLFXMask]) scaler.reactiveMaskTexture = inputs[MGLFXMask];
        }
#endif
        [scaler encodeToCommandBuffer:_currentCommandBuffer];
    } @finally {
        scaler.colorTexture = nil;
        scaler.depthTexture = nil;
        scaler.motionTexture = nil;
        scaler.outputTexture = nil;
#if MGL_FX_HAS_REACTIVE_MASK
        if (@available(macOS 14.4, *)) {
            if (objects[MGLFXMask]) scaler.reactiveMaskTexture = nil;
        }
#endif
    }

    id<MTLTexture> destination = textures[MGLFXOutput];
    id<MTLTexture> resolved = inputs[MGLFXOutput];
    BOOL destinationBottom = mglFXBottomOrigin(objects[MGLFXOutput]);
    if (destination != resolved) {
        BOOL copied = destinationBottom != stream->bottomOrigin
            ? [self copyComputeImageFromTexture:resolved level:0 toTexture:destination level:0]
            : [self blitFXColorFrom:resolved to:destination];
        if (!copied) return MGL_FX_ENCODING_FAILED;
    }

    mglFXMarkOutput(objects[MGLFXOutput], destination, destinationBottom);
    return MGL_FX_OK;
}

- (int32_t)encodeFXTemporal:(uint32_t)name objects:(Texture *const *)objects
                     frame:(const MGLFXTemporalFrame *)frame API_AVAILABLE(macos(13.0))
{
    METAL_LOCK();
    MGLFXTemporalStream *stream = nil;
    int32_t status = MGL_FX_INVALID_CONFIGURATION;
    @try {
        stream = _fxTemporalStreams[@(name)];
        if (stream) status = [self upscaleFXTemporal:stream objects:objects frame:frame];
    } @catch (NSException *exception) {
        if (stream) stream->scaler = nil;
        NSLog(@"MGL MetalFX temporal: %@", exception.reason);
        status = MGL_FX_ENCODING_FAILED;
    } @finally {
        if (stream) stream->needsReset = status != MGL_FX_OK;
        METAL_UNLOCK();
    }
    return status;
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
        if (abiVersion == MGL_FX_ABI_VERSION_1) {
            return [mglFXRenderer(MGLgetCurrentContext()) fxCapabilities];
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
            if (input == output || !mglFXValidLevelZero(input) || !mglFXValidLevelZero(output) ||
                input->num_levels != 1 || output->num_levels != 1 ||
                input->internalformat != GL_RGBA8 || output->internalformat != GL_RGBA8) {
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

uint32_t mglFXCreateTemporal(uint32_t abiVersion)
{
#if __has_include(<MetalFX/MTLFXSpatialScaler.h>)
    if (@available(macOS 13.0, *)) {
        @autoreleasepool {
            if (abiVersion == MGL_FX_ABI_VERSION_1) {
                return [mglFXRenderer(MGLgetCurrentContext()) createFXTemporal];
            }
        }
    }
#endif
    return 0;
}

int32_t mglFXDestroyTemporal(uint32_t stream)
{
#if __has_include(<MetalFX/MTLFXSpatialScaler.h>)
    @autoreleasepool {
        MGLRenderer *renderer = mglFXRenderer(MGLgetCurrentContext());
        if (renderer) return [renderer destroyFXTemporal:stream];
    }
#endif
    return MGL_FX_UNSUPPORTED;
}

int32_t mglFXUpscaleTemporal(uint32_t stream, const MGLFXTemporalFrame *frame)
{
#if __has_include(<MetalFX/MTLFXSpatialScaler.h>)
    if (@available(macOS 13.0, *)) {
        @autoreleasepool {
            GLMContext context = MGLgetCurrentContext();
            MGLRenderer *renderer = mglFXRenderer(context);
            if (!renderer) return MGL_FX_UNSUPPORTED;

            if (!stream || !frame || frame->structSize < sizeof(*frame) ||
                (frame->flags & ~(MGL_FX_TEMPORAL_RESET | MGL_FX_TEMPORAL_DEPTH_REVERSED)) != 0 ||
                !isfinite(frame->jitterX) || !isfinite(frame->jitterY) ||
                !isfinite(frame->motionScaleX) || !isfinite(frame->motionScaleY)) {
                return MGL_FX_INVALID_CONFIGURATION;
            }

            uint32_t names[] = {frame->colorTexture, frame->depthTexture, frame->motionTexture,
                                frame->reactiveMaskTexture, frame->outputTexture};
            Texture *objects[MGLFXTextureCount] = {NULL};
            for (NSUInteger role = 0; role < MGLFXTextureCount; ++role) {
                if (role == MGLFXMask && names[role] == 0) continue;
                Texture *texture = findTexture(context, names[role]);
                if (!mglFXValidLevelZero(texture)) return MGL_FX_INVALID_TEXTURE;
                for (NSUInteger other = 0; other < role; ++other) {
                    if (names[other] == names[role]) return MGL_FX_INVALID_TEXTURE;
                }
                objects[role] = texture;
            }
            Texture *color = objects[MGLFXColor];
            Texture *output = objects[MGLFXOutput];
            if (!color->width || !color->height || output->width < color->width || output->height < color->height) {
                return MGL_FX_INVALID_CONFIGURATION;
            }
            for (NSUInteger role = MGLFXDepth; role <= MGLFXMask; ++role) {
                Texture *texture = objects[role];
                if (texture && (texture->width != color->width || texture->height != color->height)) {
                    return MGL_FX_INVALID_CONFIGURATION;
                }
            }

            mglFlushPendingDraws(context);
            return [renderer encodeFXTemporal:stream objects:objects frame:frame];
        }
    }
#endif
    return MGL_FX_UNSUPPORTED;
}
