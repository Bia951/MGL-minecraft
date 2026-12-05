// MGLRenderer+Blit.m
// Blit/copy/resolve operations extracted from MGLRenderer.m

#import "MGLRenderer_Private.h"
#import "MGLRenderer+Blit_Private.h"
#include <errno.h>
#include <stdlib.h>

/* Shared state for mtlBlitFramebuffer color blit helpers.
 * Filled after attachment resolution and clip computation, then
 * passed to the integer / scaled / direct-copy helpers. */
typedef struct MGLBlitColorState {
    GLMContext glm_ctx;
    Framebuffer *readfbo;
    Framebuffer *drawfbo;
    GLenum filter;
    FBOAttachment *readFBOAttachment;
    FBOAttachment *drawFBOAttachment;
    Texture *readTextureObject;
    Texture *drawTextureObject;
    MGLMetalAttachmentSubresource readSubresource;
    MGLMetalAttachmentSubresource drawSubresource;
    id<MTLTexture> readtexid;
    id<MTLTexture> drawtexid;
    NSUInteger srcTexW, srcTexH, dstTexW, dstTexH;
    BOOL needsFormatConversionBlit;
    BOOL needsRenderTargetSyncBlit;
    BOOL didMsaaResolve;
    BOOL blitNeedsFlip;
    BOOL needsScaledBlit;
    BOOL srcXForward, srcYForward, dstXForward, dstYForward;
    double srcMinX, srcMaxX, srcMinY, srcMaxY;
    double dstMinX, dstMaxX, dstMinY, dstMaxY;
    double srcW, srcH, dstW, dstH;
    NSInteger copySrcX, copySrcY, copyDstX, copyDstY, copyW, copyH;
    NSInteger srcMetalY, dstMetalY;
    double scaledDstMetalY;
} MGLBlitColorState;

typedef struct MGLSampledCopyMRTItem {
    Texture *texture;
    __unsafe_unretained id<MTLTexture> source;
    __unsafe_unretained id<MTLTexture> destination;
    NSUInteger mipLevels;
    uint32_t copyMask;
    uint32_t copiedMask;
    uint32_t mipMask;
} MGLSampledCopyMRTItem;

typedef struct MGLSampledCopyMRTTask {
    NSUInteger itemIndex;
    NSUInteger level;
    NSUInteger width;
    NSUInteger height;
} MGLSampledCopyMRTTask;

/* Exact storage sizes for formats supported by the raw texture-buffer copy.
 * Compressed, packed depth/stencil and stencil formats retain native row blits. */
static NSUInteger mglCopyImageRawPixelSize(MTLPixelFormat format)
{
    switch (format) {
        case MTLPixelFormatR8Unorm: case MTLPixelFormatR8Snorm:
        case MTLPixelFormatR8Uint: case MTLPixelFormatR8Sint: return 1u;
        case MTLPixelFormatR16Unorm: case MTLPixelFormatR16Snorm:
        case MTLPixelFormatR16Uint: case MTLPixelFormatR16Sint:
        case MTLPixelFormatR16Float: case MTLPixelFormatRG8Unorm:
        case MTLPixelFormatRG8Snorm: case MTLPixelFormatRG8Uint:
        case MTLPixelFormatRG8Sint: return 2u;
        case MTLPixelFormatR32Float: case MTLPixelFormatR32Uint:
        case MTLPixelFormatR32Sint: case MTLPixelFormatRG16Unorm:
        case MTLPixelFormatRG16Snorm: case MTLPixelFormatRG16Uint:
        case MTLPixelFormatRG16Sint: case MTLPixelFormatRG16Float:
        case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatRGBA8Snorm: case MTLPixelFormatRGBA8Uint:
        case MTLPixelFormatRGBA8Sint: case MTLPixelFormatBGRA8Unorm:
        case MTLPixelFormatBGRA8Unorm_sRGB: case MTLPixelFormatRGB10A2Unorm:
        case MTLPixelFormatRGB10A2Uint: case MTLPixelFormatRG11B10Float:
        case MTLPixelFormatRGB9E5Float: case MTLPixelFormatDepth32Float: return 4u;
        case MTLPixelFormatRG32Float: case MTLPixelFormatRG32Uint:
        case MTLPixelFormatRG32Sint: case MTLPixelFormatRGBA16Unorm:
        case MTLPixelFormatRGBA16Snorm: case MTLPixelFormatRGBA16Uint:
        case MTLPixelFormatRGBA16Sint: case MTLPixelFormatRGBA16Float: return 8u;
        case MTLPixelFormatRGBA32Float: case MTLPixelFormatRGBA32Uint:
        case MTLPixelFormatRGBA32Sint: return 16u;
        default: return 0u;
    }
}

typedef struct MGLSampledCopyVerifyLevel {
    NSUInteger level;
    NSUInteger width;
    NSUInteger height;
    NSUInteger activeBytes;
    NSUInteger rowBytes;
    NSUInteger bytesPerImage;
    NSUInteger sourceOffset;
    NSUInteger destinationOffset;
} MGLSampledCopyVerifyLevel;

static void mglVerifySampledCopyIfSelected(id<MTLDevice> device,
                                                   id<MTLCommandBuffer> commandBuffer,
                                                   id<MTLTexture> source,
                                                   id<MTLTexture> destination,
                                                   NSUInteger mipLevels,
                                                   uint32_t copiedMask)
{
    if ((!mglEnvFlagEnabled("MGL_RT_SAMPLE_COMPUTE_VERIFY") &&
         !mglEnvFlagEnabled("MGL_RT_SAMPLE_COPY_VERIFY")) ||
        !device || !commandBuffer || !source || !destination || copiedMask == 0u) {
        return;
    }

    static struct {
        MTLPixelFormat format;
        NSUInteger width;
        NSUInteger height;
        uint32_t verifiedMask;
    } selected[8];
    static NSUInteger selectedCount = 0u;
    BOOL shouldVerify = NO;
    NSUInteger selectedIndex = NSUIntegerMax;
    uint32_t verifyMask = 0u;
    @synchronized ([MGLRenderer class]) {
        BOOL known = NO;
        for (NSUInteger i = 0; i < selectedCount; i++) {
            if (selected[i].format == source.pixelFormat &&
                selected[i].width == source.width &&
                selected[i].height == source.height) {
                known = YES;
                selectedIndex = i;
                verifyMask = copiedMask & ~selected[i].verifiedMask;
                break;
            }
        }
        if (!known && selectedCount < (sizeof(selected) / sizeof(selected[0]))) {
            selectedIndex = selectedCount;
            selected[selectedCount].format = source.pixelFormat;
            selected[selectedCount].width = source.width;
            selected[selectedCount].height = source.height;
            selected[selectedCount].verifiedMask = 0u;
            selectedCount++;
            verifyMask = copiedMask;
            shouldVerify = YES;
        }
        if (known && verifyMask != 0u) shouldVerify = YES;
    }
    if (!shouldVerify) return;

    NSUInteger bytesPerPixel = mglCopyImageRawPixelSize(source.pixelFormat);
    MGLSampledCopyVerifyLevel levels[32];
    NSUInteger levelCount = 0u;
    NSUInteger totalBytesPerHalf = 0u;
    NSUInteger limit = MIN(mipLevels, 32u);
    for (NSUInteger level = 0; level < limit; level++) {
        if ((verifyMask & ((uint32_t)1u << level)) == 0u) continue;
        NSUInteger width = MAX((NSUInteger)1u, source.width >> level);
        NSUInteger height = MAX((NSUInteger)1u, source.height >> level);
        NSUInteger destinationWidth = MAX((NSUInteger)1u, destination.width >> level);
        NSUInteger destinationHeight = MAX((NSUInteger)1u, destination.height >> level);
        if (width != destinationWidth || height != destinationHeight ||
            level >= source.mipmapLevelCount || level >= destination.mipmapLevelCount ||
            bytesPerPixel == 0u || width > NSUIntegerMax / bytesPerPixel) {
            NSLog(@"MGL RT-SAMPLE COPY VERIFY skipped fmt=%lu size=%lux%lu reason=unsupported-level-%lu",
                  (unsigned long)source.pixelFormat,
                  (unsigned long)source.width, (unsigned long)source.height,
                  (unsigned long)level);
            return;
        }
        NSUInteger activeBytes = width * bytesPerPixel;
        if (activeBytes > NSUIntegerMax - 255u) {
            NSLog(@"MGL RT-SAMPLE COPY VERIFY skipped fmt=%lu size=%lux%lu reason=row-overflow",
                  (unsigned long)source.pixelFormat,
                  (unsigned long)source.width, (unsigned long)source.height);
            return;
        }
        NSUInteger rowBytes = (activeBytes + 255u) & ~(NSUInteger)255u;
        if (height == 0u || rowBytes > NSUIntegerMax / height) {
            NSLog(@"MGL RT-SAMPLE COPY VERIFY skipped fmt=%lu size=%lux%lu reason=image-overflow",
                  (unsigned long)source.pixelFormat,
                  (unsigned long)source.width, (unsigned long)source.height);
            return;
        }
        NSUInteger bytesPerImage = rowBytes * height;
        if (totalBytesPerHalf > NSUIntegerMax - bytesPerImage) {
            NSLog(@"MGL RT-SAMPLE COPY VERIFY skipped fmt=%lu size=%lux%lu reason=buffer-overflow",
                  (unsigned long)source.pixelFormat,
                  (unsigned long)source.width, (unsigned long)source.height);
            return;
        }
        MGLSampledCopyVerifyLevel *record = &levels[levelCount++];
        record->level = level;
        record->width = width;
        record->height = height;
        record->activeBytes = activeBytes;
        record->rowBytes = rowBytes;
        record->bytesPerImage = bytesPerImage;
        record->sourceOffset = totalBytesPerHalf;
        record->destinationOffset = 0u;
        totalBytesPerHalf += bytesPerImage;
    }
    if (levelCount == 0u || totalBytesPerHalf > NSUIntegerMax / 2u ||
        totalBytesPerHalf * 2u > device.maxBufferLength) {
        NSLog(@"MGL RT-SAMPLE COPY VERIFY skipped fmt=%lu size=%lux%lu reason=buffer-limit",
              (unsigned long)source.pixelFormat,
              (unsigned long)source.width, (unsigned long)source.height);
        return;
    }
    for (NSUInteger i = 0; i < levelCount; i++) {
        levels[i].destinationOffset = totalBytesPerHalf + levels[i].sourceOffset;
    }

    id<MTLBuffer> verification = [device newBufferWithLength:totalBytesPerHalf * 2u
                                                      options:MTLResourceStorageModeShared];
    if (!verification || !verification.contents) {
        NSLog(@"MGL RT-SAMPLE COPY VERIFY skipped fmt=%lu size=%lux%lu reason=buffer-allocation",
              (unsigned long)source.pixelFormat,
              (unsigned long)source.width, (unsigned long)source.height);
        return;
    }
    id<MTLBlitCommandEncoder> blit = mglProfileBlit(commandBuffer, __func__, __LINE__);
    if (!blit) {
        NSLog(@"MGL RT-SAMPLE COPY VERIFY skipped fmt=%lu size=%lux%lu reason=blit-encoder",
              (unsigned long)source.pixelFormat,
              (unsigned long)source.width, (unsigned long)source.height);
        return;
    }
    for (NSUInteger i = 0; i < levelCount; i++) {
        const MGLSampledCopyVerifyLevel *record = &levels[i];
        MTLSize size = MTLSizeMake(record->width, record->height, 1u);
        MTLOrigin origin = MTLOriginMake(0u, 0u, 0u);
        [blit copyFromTexture:source sourceSlice:0 sourceLevel:record->level
                 sourceOrigin:origin sourceSize:size toBuffer:verification
            destinationOffset:record->sourceOffset
       destinationBytesPerRow:record->rowBytes
     destinationBytesPerImage:record->bytesPerImage];
        [blit copyFromTexture:destination sourceSlice:0 sourceLevel:record->level
                 sourceOrigin:origin sourceSize:size toBuffer:verification
            destinationOffset:record->destinationOffset
       destinationBytesPerRow:record->rowBytes
     destinationBytesPerImage:record->bytesPerImage];
    }
    [blit endEncoding];

    NSData *levelData = [NSData dataWithBytes:levels
                                      length:levelCount * sizeof(levels[0])];
    NSUInteger verifyWidth = source.width;
    NSUInteger verifyHeight = source.height;
    MTLPixelFormat verifyFormat = source.pixelFormat;
    [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (completed.status != MTLCommandBufferStatusCompleted || !verification.contents) {
            NSLog(@"MGL WARNING: RT sampled compute verify readback unavailable fmt=%lu size=%lux%lu status=%ld",
                  (unsigned long)verifyFormat,
                  (unsigned long)verifyWidth, (unsigned long)verifyHeight,
                  (long)completed.status);
            return;
        }
        const uint8_t *bytes = verification.contents;
        const MGLSampledCopyVerifyLevel *records = levelData.bytes;
        NSUInteger recordsCount = levelData.length / sizeof(records[0]);
        for (NSUInteger i = 0; i < recordsCount; i++) {
            const MGLSampledCopyVerifyLevel *record = &records[i];
            BOOL matched = YES;
            NSUInteger mismatchRow = 0u;
            for (NSUInteger row = 0; row < record->height; row++) {
                const uint8_t *sourceRow = bytes + record->sourceOffset +
                    (record->height - 1u - row) * record->rowBytes;
                const uint8_t *destinationRow = bytes + record->destinationOffset +
                    row * record->rowBytes;
                if (memcmp(sourceRow, destinationRow, record->activeBytes) != 0) {
                    matched = NO;
                    mismatchRow = row;
                    break;
                }
            }
            if (matched) {
                NSLog(@"MGL RT-SAMPLE COPY VERIFY bit-exact fmt=%lu size=%lux%lu level=%lu",
                      (unsigned long)verifyFormat,
                      (unsigned long)record->width, (unsigned long)record->height,
                      (unsigned long)record->level);
            } else {
                NSLog(@"MGL ERROR: RT-SAMPLE COPY VERIFY mismatch fmt=%lu size=%lux%lu level=%lu row=%lu",
                      (unsigned long)verifyFormat,
                      (unsigned long)record->width, (unsigned long)record->height,
                      (unsigned long)record->level, (unsigned long)mismatchRow);
            }
        }
    }];
    @synchronized ([MGLRenderer class]) {
        if (selectedIndex < selectedCount &&
            selected[selectedIndex].format == verifyFormat &&
            selected[selectedIndex].width == verifyWidth &&
            selected[selectedIndex].height == verifyHeight) {
            selected[selectedIndex].verifiedMask |= verifyMask;
        }
    }
}

@implementation MGLRenderer (Blit)
- (BOOL)canComputeSampledCopyForTexture:(id<MTLTexture>)source
{
    if (_sampledCopyComputePipelineFailed || !mglEnvFlagEnabled("MGL_RT_SAMPLE_COMPUTE") ||
        source.sampleCount != 1 || !(source.usage & MTLTextureUsageShaderRead)) return NO;
    /* Writable, unpacked float/normalized color formats. sRGB, packed color,
     * depth/stencil and integer resources retain their existing paths. */
    switch (source.pixelFormat) {
        case MTLPixelFormatR8Unorm: case MTLPixelFormatRG8Unorm:
        case MTLPixelFormatRGBA8Unorm:
        case MTLPixelFormatR16Unorm: case MTLPixelFormatRG16Unorm:
        case MTLPixelFormatRGBA16Unorm:
            return mglEnvFlagEnabledDefaultOn("MGL_RT_SAMPLE_COMPUTE_UNORM");
        case MTLPixelFormatR16Float: case MTLPixelFormatRG16Float:
        case MTLPixelFormatRGBA16Float:
        case MTLPixelFormatR32Float: case MTLPixelFormatRG32Float:
        case MTLPixelFormatRGBA32Float: return YES;
        default: return NO;
    }
}

- (uint32_t)computeSampledCopyFromTexture:(id<MTLTexture>)source
                              toTexture:(id<MTLTexture>)destination
                              mipLevels:(NSUInteger)mipLevels
                                   mask:(uint32_t)mask
{
    if (_sampledCopyComputePipelineFailed) return 0u;
    if (!_sampledCopyComputePipeline) {
        NSString *code = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void mgl_sampled_copy_flip(texture2d<float, access::read> src [[texture(0)]], "
            "texture2d<float, access::write> dst [[texture(1)]], "
            "uint2 p [[thread_position_in_grid]]) { "
            "uint w = dst.get_width(), h = dst.get_height(); "
            "if (p.x >= w || p.y >= h) return; "
            "dst.write(src.read(uint2(p.x, h - 1u - p.y)), p); }";
        NSError *error = nil;
        id<MTLLibrary> library = [_device newLibraryWithSource:code options:nil error:&error];
        id<MTLFunction> function = [library newFunctionWithName:@"mgl_sampled_copy_flip"];
        if (function) _sampledCopyComputePipeline = [_device newComputePipelineStateWithFunction:function error:&error];
        if (!_sampledCopyComputePipeline) {
            _sampledCopyComputePipelineFailed = YES;
            NSLog(@"MGL ERROR: sampled-copy compute pipeline: %@", error);
            return 0u;
        }
    }
    id<MTLComputeCommandEncoder> encoder = mglProfileCompute(_currentCommandBuffer, __func__, __LINE__);
    if (!encoder) return 0u;
    [encoder setComputePipelineState:_sampledCopyComputePipeline];
    NSUInteger columns = _sampledCopyComputePipeline.threadExecutionWidth;
    NSUInteger rows = MIN((NSUInteger)8u, _sampledCopyComputePipeline.maxTotalThreadsPerThreadgroup / columns);
    uint32_t copiedMask = 0u;
    for (NSUInteger level = 0; level < mipLevels; level++) {
        if (!(mask & ((uint32_t)1u << level))) continue;
        /* Level-zero views also work on Mac GPUs which cannot write a
         * nonzero mip LOD directly from a compute shader. */
        id<MTLTexture> srcLevel = source, dstLevel = destination;
        if (mipLevels > 1u) {
            srcLevel = [source newTextureViewWithPixelFormat:source.pixelFormat
                textureType:MTLTextureType2D levels:NSMakeRange(level, 1u) slices:NSMakeRange(0u, 1u)];
            dstLevel = [destination newTextureViewWithPixelFormat:destination.pixelFormat
                textureType:MTLTextureType2D levels:NSMakeRange(level, 1u) slices:NSMakeRange(0u, 1u)];
            if (!srcLevel || !dstLevel) continue;
        }
        NSUInteger width = dstLevel.width, height = dstLevel.height;
        [encoder setTexture:srcLevel atIndex:0];
        [encoder setTexture:dstLevel atIndex:1];
        [encoder dispatchThreadgroups:MTLSizeMake((width + columns - 1u) / columns,
                                                  (height + rows - 1u) / rows, 1)
            threadsPerThreadgroup:MTLSizeMake(columns, rows, 1)];
        copiedMask |= (uint32_t)1u << level;
    }
    [encoder endEncoding];
    static uint64_t calls = 0;
    if (mglPerfSummaryEnabled() && (++calls <= 8u || calls % 4096u == 0u)) {
        NSLog(@"MGL PERF: sampled_copy_compute call=%llu fmt=%lu size=%lux%lu levels=%lu mask=0x%x",
              (unsigned long long)calls, (unsigned long)source.pixelFormat,
              (unsigned long)source.width, (unsigned long)source.height,
              (unsigned long)mipLevels, copiedMask);
    }
    return copiedMask;
}

- (BOOL)copyComputeImageFromTexture:(id<MTLTexture>)source
                              level:(NSUInteger)sourceLevel
                          toTexture:(id<MTLTexture>)destination
                              level:(NSUInteger)destinationLevel
{
    /* An 8-bit RGBA UNORM channel round-trips exactly through float.
     * Copy it texture-to-texture in one encoder. The raw path preserves
     * bits for formats that need it or textures without shader-write usage. */
    if (source.pixelFormat == MTLPixelFormatRGBA8Unorm &&
        source.pixelFormat == destination.pixelFormat && source.sampleCount == 1u &&
        destination.sampleCount == 1u && (source.usage & MTLTextureUsageShaderRead) &&
        (destination.usage & MTLTextureUsageShaderWrite)) {
        NSRange slice = NSMakeRange(0u, 1u);
        id<MTLTexture> src = sourceLevel == 0u ? source :
            [source newTextureViewWithPixelFormat:source.pixelFormat textureType:MTLTextureType2D
                levels:NSMakeRange(sourceLevel, 1u) slices:slice];
        id<MTLTexture> dst = destinationLevel == 0u ? destination :
            [destination newTextureViewWithPixelFormat:destination.pixelFormat textureType:MTLTextureType2D
                levels:NSMakeRange(destinationLevel, 1u) slices:slice];
        if (src && dst && ([self computeSampledCopyFromTexture:src toTexture:dst mipLevels:1u mask:1u] & 1u)) {
            return YES;
        }
    }

    NSUInteger bytesPerPixel = mglCopyImageRawPixelSize(source.pixelFormat);
    if (!bytesPerPixel) return NO;
    MTLSize size = MTLSizeMake(MAX((NSUInteger)1u, source.width >> sourceLevel),
                              MAX((NSUInteger)1u, source.height >> sourceLevel), 1u);
    MTLOrigin zero = MTLOriginMake(0, 0, 0);
    return [self copyImageFlippedRowsFromTexture:source level:sourceLevel origin:zero
        toTexture:destination level:destinationLevel origin:zero size:size
        bytesPerPixel:bytesPerPixel];
}

/* Reverse physical rows without interpreting texels: NaN payloads, integer
 * values, sRGB bytes and depth bits all pass through unchanged. The two
 * private buffers are reused on our serial queue with tracked GPU hazards. */
- (BOOL)copyImageFlippedRowsFromTexture:(id<MTLTexture>)source
                                level:(NSUInteger)sourceLevel
                               origin:(MTLOrigin)sourceOrigin
                            toTexture:(id<MTLTexture>)destination
                                level:(NSUInteger)destinationLevel
                               origin:(MTLOrigin)destinationOrigin
                                 size:(MTLSize)size
                        bytesPerPixel:(NSUInteger)bytesPerPixel
{
    if (!_copyImageRowFlipPipeline) {
        NSString *code = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void mgl_copy_image_flip(device const uchar* src [[buffer(0)]], "
            "device uchar* dst [[buffer(1)]], constant uint4& p [[buffer(2)]], "
            "uint2 g [[thread_position_in_grid]]) { "
            "uint x = g.x * 16u; if (x >= p.y || g.y >= p.z) return; "
            "uint s = (p.z - 1u - g.y) * p.x + x, d = g.y * p.x + x; "
            "if (x + 16u <= p.y) "
            "*reinterpret_cast<device uint4*>(dst + d) = *reinterpret_cast<device const uint4*>(src + s); "
            "else for (uint i = 0; i < p.y - x; i++) dst[d+i] = src[s+i]; }";
        NSError *error = nil;
        id<MTLLibrary> library = [self newMetalLibraryWithSource:code options:nil
            label:@"copy_image_raw_row_flip" error:&error];
        id<MTLFunction> function = [library newFunctionWithName:@"mgl_copy_image_flip"];
        if (function) _copyImageRowFlipPipeline = [_device newComputePipelineStateWithFunction:function error:&error];
        if (!_copyImageRowFlipPipeline) {
            NSLog(@"MGL ERROR: CopyImage row flip pipeline: %@", error);
            return NO;
        }
    }
    if (size.width > (NSUIntegerMax - 255u) / bytesPerPixel) return NO;
    NSUInteger activeBytes = size.width * bytesPerPixel;
    NSUInteger rowBytes = (activeBytes + 255u) & ~(NSUInteger)255u;
    if (size.height > NSUIntegerMax / rowBytes || rowBytes > UINT32_MAX ||
        size.height > UINT32_MAX || rowBytes * size.height > UINT32_MAX) return NO;
    NSUInteger bufferBytes = rowBytes * size.height;
    if (!_copyImageRowFlipSourceBuffer || _copyImageRowFlipSourceBuffer.length < bufferBytes) {
        id<MTLBuffer> input = [_device newBufferWithLength:bufferBytes
            options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked];
        id<MTLBuffer> output = [_device newBufferWithLength:bufferBytes
            options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeTracked];
        if (!input || !output) return NO;
        input.label = @"CopyImage row flip input";
        output.label = @"CopyImage row flip output";
        _copyImageRowFlipSourceBuffer = input;
        _copyImageRowFlipDestinationBuffer = output;
    }

    id<MTLBlitCommandEncoder> blit = nil;
    id<MTLComputeCommandEncoder> compute = nil;
    @try {
        blit = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
        if (!blit) return NO;
        [blit copyFromTexture:source sourceSlice:0 sourceLevel:sourceLevel
            sourceOrigin:sourceOrigin sourceSize:size toBuffer:_copyImageRowFlipSourceBuffer
            destinationOffset:0 destinationBytesPerRow:rowBytes destinationBytesPerImage:bufferBytes];
        [blit endEncoding]; blit = nil;

        compute = mglProfileCompute(_currentCommandBuffer, __func__, __LINE__);
        if (!compute) return NO;
        vector_uint4 params = {(uint32_t)rowBytes, (uint32_t)activeBytes,
                              (uint32_t)size.height, 0u};
        [compute setComputePipelineState:_copyImageRowFlipPipeline];
        [compute setBuffer:_copyImageRowFlipSourceBuffer offset:0 atIndex:0];
        [compute setBuffer:_copyImageRowFlipDestinationBuffer offset:0 atIndex:1];
        [compute setBytes:&params length:sizeof(params) atIndex:2];
        NSUInteger laneCount = _copyImageRowFlipPipeline.threadExecutionWidth;
        NSUInteger rows = MIN((NSUInteger)8u, _copyImageRowFlipPipeline.maxTotalThreadsPerThreadgroup / laneCount);
        NSUInteger columns = (activeBytes + 15u) / 16u;
        [compute dispatchThreadgroups:MTLSizeMake((columns + laneCount - 1u) / laneCount,
                                                  (size.height + rows - 1u) / rows, 1)
            threadsPerThreadgroup:MTLSizeMake(laneCount, rows, 1)];
        [compute endEncoding]; compute = nil;

        blit = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
        if (!blit) return NO;
        [blit copyFromBuffer:_copyImageRowFlipDestinationBuffer sourceOffset:0
            sourceBytesPerRow:rowBytes sourceBytesPerImage:bufferBytes sourceSize:size
            toTexture:destination destinationSlice:0 destinationLevel:destinationLevel
            destinationOrigin:destinationOrigin];
        [blit endEncoding]; blit = nil;
    } @catch (NSException *exception) {
        [compute endEncoding];
        [blit endEncoding];
        NSLog(@"MGL ERROR: CopyImage raw row flip: %@", exception);
        return NO;
    }
    /* Opt-in validation in the real workload: read both texture regions and
     * compare active bytes with reversed rows. No image capture or standalone
     * test program is needed, and steady-state runs do not enter this path. */
    static unsigned verifiedCopies = 0u;
    if (mglEnvFlagEnabled("MGL_COPYIMAGE_VERIFY") && verifiedCopies < 3u) {
        id<MTLBuffer> verification = [_device newBufferWithLength:bufferBytes * 2u
            options:MTLResourceStorageModeShared];
        if (!verification) return NO;
        id<MTLBlitCommandEncoder> verifyBlit = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
        if (!verifyBlit) return NO;
        [verifyBlit copyFromTexture:source sourceSlice:0 sourceLevel:sourceLevel
            sourceOrigin:sourceOrigin sourceSize:size toBuffer:verification
            destinationOffset:0 destinationBytesPerRow:rowBytes destinationBytesPerImage:bufferBytes];
        [verifyBlit copyFromTexture:destination sourceSlice:0 sourceLevel:destinationLevel
            sourceOrigin:destinationOrigin sourceSize:size toBuffer:verification
            destinationOffset:bufferBytes destinationBytesPerRow:rowBytes destinationBytesPerImage:bufferBytes];
        [verifyBlit endEncoding];
        [self flushCommandBuffer:YES];
        const uint8_t *bytes = verification.contents;
        for (NSUInteger row = 0; row < size.height; row++) {
            if (memcmp(bytes + (size.height - 1u - row) * rowBytes,
                       bytes + bufferBytes + row * rowBytes, activeBytes) != 0) {
                NSLog(@"MGL ERROR: CopyImage raw flip byte mismatch row=%lu fmt=%lu size=%lux%lu",
                    (unsigned long)row, (unsigned long)source.pixelFormat,
                    (unsigned long)size.width, (unsigned long)size.height);
                return NO;
            }
        }
        verifiedCopies++;
        NSLog(@"MGL COPYIMAGE VERIFY bit-exact copy=%u fmt=%lu size=%lux%lu srcLevel=%lu dstLevel=%lu",
            verifiedCopies, (unsigned long)source.pixelFormat,
            (unsigned long)size.width, (unsigned long)size.height,
            (unsigned long)sourceLevel, (unsigned long)destinationLevel);
    }
    return YES;
}

- (id<MTLSamplerState>)scaledBlitSamplerForFilter:(GLuint)filter
{
    BOOL wantsNearest = (filter == GL_NEAREST);
    id<MTLSamplerState> cached = wantsNearest ? _scaledBlitNearestSampler : _scaledBlitLinearSampler;
    if (cached) {
        return cached;
    }

    MTLSamplerDescriptor *desc = [[MTLSamplerDescriptor alloc] init];
    desc.minFilter = wantsNearest ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    desc.magFilter = wantsNearest ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    desc.mipFilter = MTLSamplerMipFilterNotMipmapped;
    desc.sAddressMode = MTLSamplerAddressModeClampToEdge;
    desc.tAddressMode = MTLSamplerAddressModeClampToEdge;
    desc.rAddressMode = MTLSamplerAddressModeClampToEdge;

    id<MTLSamplerState> sampler = [_device newSamplerStateWithDescriptor:desc];
    if (!sampler) {
        NSLog(@"MGL ERROR: failed to create scaled blit sampler filter=0x%x", filter);
        return nil;
    }

    if (wantsNearest) {
        _scaledBlitNearestSampler = sampler;
    } else {
        _scaledBlitLinearSampler = sampler;
    }

    return sampler;
}

- (id<MTLRenderPipelineState>)scaledBlitPipelineForPixelFormat:(MTLPixelFormat)pixelFormat
{
    if (pixelFormat == MTLPixelFormatInvalid || pixelFormat == 0) {
        pixelFormat = MTLPixelFormatBGRA8Unorm;
    }

    if (!_scaledBlitPipelineCache) {
        _scaledBlitPipelineCache = [[NSMutableDictionary alloc] initWithCapacity:4];
    }

    NSNumber *key = @((NSUInteger)pixelFormat);
    id<MTLRenderPipelineState> cached = _scaledBlitPipelineCache[key];
    if (cached) {
        return cached;
    }

    static NSString *source =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct MGLScaledBlitParams { float4 uvRect; float forceOpaqueAlpha; float3 _padding; };\n"
         "struct MGLScaledBlitVOut { float4 position [[position]]; float2 uv; };\n"
         "vertex MGLScaledBlitVOut mgl_scaled_blit_vs(uint vid [[vertex_id]], constant MGLScaledBlitParams& p [[buffer(0)]]) {\n"
         "    float2 pos[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };\n"
         "    float2 uv[4] = { float2(p.uvRect.x, p.uvRect.w), float2(p.uvRect.z, p.uvRect.w), float2(p.uvRect.x, p.uvRect.y), float2(p.uvRect.z, p.uvRect.y) };\n"
         "    MGLScaledBlitVOut o;\n"
         "    o.position = float4(pos[vid], 0.0, 1.0);\n"
         "    o.uv = uv[vid];\n"
         "    return o;\n"
         "}\n"
         "fragment float4 mgl_scaled_blit_fs(MGLScaledBlitVOut in [[stage_in]], constant MGLScaledBlitParams& p [[buffer(0)]], texture2d<float> src [[texture(0)]], sampler s [[sampler(0)]]) {\n"
         "    float4 color = src.sample(s, in.uv);\n"
         "    if (p.forceOpaqueAlpha > 0.5) { color.a = 1.0; }\n"
         "    return color;\n"
         "}\n";

    NSError *error = nil;
    id<MTLLibrary> library = [self newMetalLibraryWithSource:source
                                                     options:nil
                                                       label:@"MGL scaled blit"
                                                       error:&error];
    if (!library) {
        NSLog(@"MGL ERROR: scaled blit shader compile failed: %@", error);
        return nil;
    }

    id<MTLFunction> vs = [library newFunctionWithName:@"mgl_scaled_blit_vs"];
    id<MTLFunction> fs = [library newFunctionWithName:@"mgl_scaled_blit_fs"];
    if (!vs || !fs) {
        NSLog(@"MGL ERROR: scaled blit shader functions missing vs=%@ fs=%@", vs, fs);
        return nil;
    }

    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.label = @"MGL scaled blit";
    desc.vertexFunction = vs;
    desc.fragmentFunction = fs;
    desc.colorAttachments[0].pixelFormat = pixelFormat;
    desc.rasterSampleCount = 1;
    mglEnableIndirectCommandBuffersForPipeline(desc);

    id<MTLRenderPipelineState> pipeline = [_device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pipeline) {
        NSLog(@"MGL ERROR: scaled blit pipeline create failed pixelFormat=%lu error=%@",
              (unsigned long)pixelFormat,
              error);
        return nil;
    }

    _scaledBlitPipelineCache[key] = pipeline;
    NSLog(@"MGL INFO: created scaled blit pipeline pixelFormat=%lu", (unsigned long)pixelFormat);
    return pipeline;
}

- (id<MTLRenderPipelineState>)sampledCopyMRTPipelineForFormats:(const MTLPixelFormat *)formats
                                                           count:(NSUInteger)count
{
    if (!formats || count == 0u || count > MAX_COLOR_ATTACHMENTS) return nil;

    uint8_t keyBytes[1u + sizeof(MTLPixelFormat) * MAX_COLOR_ATTACHMENTS] = {0};
    keyBytes[0] = (uint8_t)count;
    memcpy(keyBytes + 1u, formats, count * sizeof(MTLPixelFormat));
    NSData *key = [NSData dataWithBytes:keyBytes
                                 length:1u + count * sizeof(MTLPixelFormat)];
    if (!_sampledCopyMRTPipelineCache) {
        _sampledCopyMRTPipelineCache = [[NSCache alloc] init];
        _sampledCopyMRTPipelineCache.countLimit = 128u;
    }
    id<MTLRenderPipelineState> cached = [_sampledCopyMRTPipelineCache objectForKey:key];
    if (cached) return cached;

    static NSString *vertexSource =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct MGLSampledCopyParams { float4 uvRect; float forceOpaqueAlpha; float3 _padding; };\n"
         "struct MGLSampledCopyVOut { float4 position [[position]]; float2 uv; };\n"
         "vertex MGLSampledCopyVOut mgl_sampled_copy_vs(uint vid [[vertex_id]], constant MGLSampledCopyParams& p [[buffer(0)]]) {\n"
         "    float2 pos[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };\n"
         "    float2 uv[4] = { float2(p.uvRect.x, p.uvRect.w), float2(p.uvRect.z, p.uvRect.w), float2(p.uvRect.x, p.uvRect.y), float2(p.uvRect.z, p.uvRect.y) };\n"
         "    MGLSampledCopyVOut o; o.position = float4(pos[vid], 0.0, 1.0); o.uv = uv[vid]; return o;\n"
         "}\n";
    NSMutableString *source = [NSMutableString stringWithString:vertexSource];
    [source appendString:@"struct MGLSampledCopyMRTOut {\n"];
    for (NSUInteger i = 0; i < count; i++) {
        [source appendFormat:@"    float4 color%lu [[color(%lu)]];\n",
                             (unsigned long)i, (unsigned long)i];
    }
    [source appendString:@"};\n"
                       "fragment MGLSampledCopyMRTOut mgl_sampled_copy_mrt_fs(MGLSampledCopyVOut in [[stage_in]], constant MGLSampledCopyParams& p [[buffer(0)]], sampler s [[sampler(0)]], "];
    for (NSUInteger i = 0; i < count; i++) {
        [source appendFormat:@"texture2d<float> src%lu [[texture(%lu)]]%@",
                             (unsigned long)i, (unsigned long)i,
                             i + 1u < count ? @", " : @") {\n"];
    }
    [source appendString:@"    MGLSampledCopyMRTOut out;\n"];
    for (NSUInteger i = 0; i < count; i++) {
        [source appendFormat:@"    float4 color%lu = src%lu.sample(s, in.uv);\n"
                             "    if (p.forceOpaqueAlpha > 0.5) { color%lu.a = 1.0; }\n"
                             "    out.color%lu = color%lu;\n",
                             (unsigned long)i, (unsigned long)i,
                             (unsigned long)i,
                             (unsigned long)i, (unsigned long)i];
    }
    [source appendString:@"    return out;\n}\n"];

    NSError *error = nil;
    id<MTLLibrary> library = [self newMetalLibraryWithSource:source
                                                     options:nil
                                                       label:@"MGL sampled-copy MRT"
                                                       error:&error];
    id<MTLFunction> vs = [library newFunctionWithName:@"mgl_sampled_copy_vs"];
    id<MTLFunction> fs = [library newFunctionWithName:@"mgl_sampled_copy_mrt_fs"];
    if (!vs || !fs) {
        NSLog(@"MGL ERROR: sampled-copy MRT functions missing count=%lu error=%@",
              (unsigned long)count, error);
        return nil;
    }

    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.label = @"MGL sampled-copy MRT";
    desc.vertexFunction = vs;
    desc.fragmentFunction = fs;
    desc.rasterSampleCount = 1u;
    for (NSUInteger i = 0; i < count; i++) {
        desc.colorAttachments[i].pixelFormat = formats[i];
    }
    mglEnableIndirectCommandBuffersForPipeline(desc);
    id<MTLRenderPipelineState> pipeline = [_device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pipeline) {
        NSLog(@"MGL ERROR: sampled-copy MRT pipeline failed count=%lu error=%@",
              (unsigned long)count, error);
        return nil;
    }
    [_sampledCopyMRTPipelineCache setObject:pipeline forKey:key];
    return pipeline;
}

- (id<MTLRenderPipelineState>)scaledDepthBlitPipelineForPixelFormat:(MTLPixelFormat)pixelFormat
{
    if (pixelFormat == MTLPixelFormatInvalid || pixelFormat == 0) {
        return nil;
    }

    if (!_scaledDepthBlitPipelineCache) {
        _scaledDepthBlitPipelineCache = [[NSMutableDictionary alloc] initWithCapacity:4];
    }

    NSNumber *key = @((NSUInteger)pixelFormat);
    id<MTLRenderPipelineState> cached = _scaledDepthBlitPipelineCache[key];
    if (cached) {
        return cached;
    }

    static NSString *source =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct MGLScaledBlitParams { float4 uvRect; float forceOpaqueAlpha; float3 _padding; };\n"
         "struct MGLScaledBlitVOut { float4 position [[position]]; float2 uv; };\n"
         "struct MGLScaledDepthBlitFOut { float depth [[depth(any)]]; };\n"
         "vertex MGLScaledBlitVOut mgl_scaled_depth_blit_vs(uint vid [[vertex_id]], constant MGLScaledBlitParams& p [[buffer(0)]]) {\n"
         "    float2 pos[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };\n"
         "    float2 uv[4] = { float2(p.uvRect.x, p.uvRect.w), float2(p.uvRect.z, p.uvRect.w), float2(p.uvRect.x, p.uvRect.y), float2(p.uvRect.z, p.uvRect.y) };\n"
         "    MGLScaledBlitVOut o;\n"
         "    o.position = float4(pos[vid], 0.0, 1.0);\n"
         "    o.uv = uv[vid];\n"
         "    return o;\n"
         "}\n"
         "fragment MGLScaledDepthBlitFOut mgl_scaled_depth_blit_fs(MGLScaledBlitVOut in [[stage_in]], depth2d<float> srcDepth [[texture(0)]], sampler s [[sampler(0)]]) {\n"
         "    MGLScaledDepthBlitFOut out;\n"
         "    out.depth = srcDepth.sample(s, in.uv);\n"
         "    return out;\n"
         "}\n";

    NSError *error = nil;
    id<MTLLibrary> library = [self newMetalLibraryWithSource:source
                                                     options:nil
                                                       label:@"MGL scaled depth blit"
                                                       error:&error];
    if (!library) {
        NSLog(@"MGL ERROR: scaled depth blit shader compile failed: %@", error);
        return nil;
    }

    id<MTLFunction> vs = [library newFunctionWithName:@"mgl_scaled_depth_blit_vs"];
    id<MTLFunction> fs = [library newFunctionWithName:@"mgl_scaled_depth_blit_fs"];
    if (!vs || !fs) {
        NSLog(@"MGL ERROR: scaled depth blit shader functions missing vs=%@ fs=%@", vs, fs);
        return nil;
    }

    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.label = @"MGL scaled depth blit";
    desc.vertexFunction = vs;
    desc.fragmentFunction = fs;
    desc.depthAttachmentPixelFormat = pixelFormat;
    /* For packed depth+stencil formats, the stencil attachment pixel format
     * must also be set so Metal can match the render pass configuration
     * (which sets both depth and stencil attachments to the same texture). */
    if (mglMetalPixelFormatIsPackedDepthStencil(pixelFormat)) {
        desc.stencilAttachmentPixelFormat = pixelFormat;
    }
    desc.rasterSampleCount = 1;
    mglEnableIndirectCommandBuffersForPipeline(desc);

    id<MTLRenderPipelineState> pipeline = [_device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pipeline) {
        NSLog(@"MGL ERROR: scaled depth blit pipeline create failed depthPixelFormat=%lu error=%@",
              (unsigned long)pixelFormat,
              error);
        return nil;
    }

    _scaledDepthBlitPipelineCache[key] = pipeline;
    NSLog(@"MGL INFO: created scaled depth blit pipeline depthPixelFormat=%lu", (unsigned long)pixelFormat);
    return pipeline;
}

- (id<MTLComputePipelineState>)msaaIntegerResolvePipelineForSigned:(BOOL)signedInteger
{
    if (!_msaaIntegerResolvePipelineCache) {
        _msaaIntegerResolvePipelineCache = [[NSMutableDictionary alloc] initWithCapacity:2];
    }

    NSNumber *key = @(signedInteger ? 1u : 0u);
    id<MTLComputePipelineState> cached = _msaaIntegerResolvePipelineCache[key];
    if (cached) {
        return cached;
    }

    NSString *entryName = signedInteger ? @"mgl_msaa_resolve_int" : @"mgl_msaa_resolve_uint";
    static NSString *source =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct MGLMSAAIntegerResolveParams { uint2 srcOrigin; uint2 dstOrigin; uint2 size; uint2 _padding; };\n"
         "kernel void mgl_msaa_resolve_uint(texture2d_ms<uint, access::read> src [[texture(0)]], texture2d<uint, access::write> dst [[texture(1)]], constant MGLMSAAIntegerResolveParams& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
         "    if (gid.x >= p.size.x || gid.y >= p.size.y) return;\n"
         "    uint2 srcCoord = p.srcOrigin + gid;\n"
         "    uint2 dstCoord = p.dstOrigin + gid;\n"
         "    // GL requires GL_NEAREST for integer/MSAA blits; choose sample 0 deterministically.\n"
         "    dst.write(src.read(srcCoord, 0), dstCoord);\n"
         "}\n"
         "kernel void mgl_msaa_resolve_int(texture2d_ms<int, access::read> src [[texture(0)]], texture2d<int, access::write> dst [[texture(1)]], constant MGLMSAAIntegerResolveParams& p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
         "    if (gid.x >= p.size.x || gid.y >= p.size.y) return;\n"
         "    uint2 srcCoord = p.srcOrigin + gid;\n"
         "    uint2 dstCoord = p.dstOrigin + gid;\n"
         "    // GL requires GL_NEAREST for integer/MSAA blits; choose sample 0 deterministically.\n"
         "    dst.write(src.read(srcCoord, 0), dstCoord);\n"
         "}\n";

    NSError *error = nil;
    id<MTLLibrary> library = [self newMetalLibraryWithSource:source
                                                     options:nil
                                                       label:@"MGL MSAA integer resolve"
                                                       error:&error];
    if (!library) {
        NSLog(@"MGL ERROR: MSAA integer resolve shader compile failed: %@", error);
        return nil;
    }

    id<MTLFunction> function = [library newFunctionWithName:entryName];
    if (!function) {
        NSLog(@"MGL ERROR: MSAA integer resolve shader function missing %@", entryName);
        return nil;
    }

    id<MTLComputePipelineState> pipeline = [_device newComputePipelineStateWithFunction:function
                                                                                 error:&error];
    if (!pipeline) {
        NSLog(@"MGL ERROR: MSAA integer resolve pipeline create failed signed=%d error=%@",
              signedInteger ? 1 : 0,
              error);
        return nil;
    }

    _msaaIntegerResolvePipelineCache[key] = pipeline;
    return pipeline;
}

- (BOOL)resolveIntegerMultisampleTexture:(id<MTLTexture>)sourceTexture
                               toTexture:(id<MTLTexture>)destTexture
                                srcOrigin:(MTLOrigin)srcOrigin
                                dstOrigin:(MTLOrigin)dstOrigin
                                     size:(MTLSize)size
                                   reason:(const char *)reason
{
    if (!sourceTexture || !destTexture ||
        sourceTexture.sampleCount <= 1u ||
        destTexture.sampleCount > 1u ||
        sourceTexture.pixelFormat != destTexture.pixelFormat ||
        !mglMetalPixelFormatIsIntegerColor(sourceTexture.pixelFormat) ||
        size.width == 0u || size.height == 0u) {
        return NO;
    }

    id<MTLComputePipelineState> pipeline =
        [self msaaIntegerResolvePipelineForSigned:mglMetalPixelFormatIsSignedIntegerColor(sourceTexture.pixelFormat)];
    if (!pipeline) {
        return NO;
    }

    if (![self ensureWritableCommandBuffer:"blitFramebuffer.msaaIntegerResolve"]) {
        mglDispatchError(ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return NO;
    }

    id<MTLComputeCommandEncoder> encoder = mglProfileCompute(_currentCommandBuffer, __func__, __LINE__);
    if (!encoder) {
        NSLog(@"MGL WARN: failed to create MSAA integer resolve encoder for %s",
              reason ? reason : "unknown");
        return NO;
    }

    MGLMSAAIntegerResolveParams params;
    params.srcOrigin = (vector_uint2){(uint32_t)srcOrigin.x, (uint32_t)srcOrigin.y};
    params.dstOrigin = (vector_uint2){(uint32_t)dstOrigin.x, (uint32_t)dstOrigin.y};
    params.size = (vector_uint2){(uint32_t)size.width, (uint32_t)size.height};
    params._padding = (vector_uint2){0u, 0u};

    [encoder setComputePipelineState:pipeline];
    [encoder setTexture:sourceTexture atIndex:0];
    [encoder setTexture:destTexture atIndex:1];
    [encoder setBytes:&params length:sizeof(params) atIndex:0];

    MTLSize threads = MTLSizeMake(size.width, size.height, 1u);
    NSUInteger w = MIN((NSUInteger)16u, pipeline.maxTotalThreadsPerThreadgroup);
    NSUInteger h = MAX((NSUInteger)1u, MIN((NSUInteger)16u, pipeline.maxTotalThreadsPerThreadgroup / w));
    MTLSize threadgroup = MTLSizeMake(w, h, 1u);
    [encoder dispatchThreads:threads threadsPerThreadgroup:threadgroup];
    [encoder endEncoding];

    return YES;
}

- (id<MTLTexture>)resolvedReadbackTextureForMultisampleTexture:(id<MTLTexture>)sourceTexture
                                                   sourceLevel:(NSUInteger)sourceLevel
                                                   sourceSlice:(NSUInteger)sourceSlice
                                               sourceDepthPlane:(NSUInteger)sourceDepthPlane
                                                        reason:(const char *)reason
{
    if (!sourceTexture || sourceTexture.sampleCount <= 1u) {
        return sourceTexture;
    }

    if (sourceLevel != 0u ||
        sourceDepthPlane != 0u ||
        (sourceTexture.textureType != MTLTextureType2DMultisample &&
         sourceTexture.textureType != MTLTextureType2DMultisampleArray)) {
        NSLog(@"MGL WARNING: readPixels cannot resolve MSAA texture for %s level=%lu slice=%lu depth=%lu type=%lu",
              reason ? reason : "unknown",
              (unsigned long)sourceLevel,
              (unsigned long)sourceSlice,
              (unsigned long)sourceDepthPlane,
              (unsigned long)sourceTexture.textureType);
        mglDispatchError(ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return nil;
    }

    MTLTextureDescriptor *desc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:sourceTexture.pixelFormat
                                                          width:sourceTexture.width
                                                         height:sourceTexture.height
                                                      mipmapped:NO];
    desc.textureType = MTLTextureType2D;
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModePrivate;

    id<MTLTexture> resolvedTexture = [_device newTextureWithDescriptor:desc];
    if (!resolvedTexture) {
        NSLog(@"MGL WARNING: readPixels failed to allocate MSAA resolve texture for %s fmt=%lu size=%lux%lu samples=%lu",
              reason ? reason : "unknown",
              (unsigned long)sourceTexture.pixelFormat,
              (unsigned long)sourceTexture.width,
              (unsigned long)sourceTexture.height,
              (unsigned long)sourceTexture.sampleCount);
        mglDispatchError(ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
        return nil;
    }

    if (![self ensureWritableCommandBuffer:"readPixels.msaaResolve"]) {
        mglDispatchError(ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return nil;
    }

    MTLRenderPassDescriptor *resolvePass = [MTLRenderPassDescriptor renderPassDescriptor];
    if (mglMetalPixelFormatIsDepthOrStencil(sourceTexture.pixelFormat)) {
        resolvePass.depthAttachment.texture = sourceTexture;
        resolvePass.depthAttachment.slice = sourceSlice;
        resolvePass.depthAttachment.level = sourceLevel;
        resolvePass.depthAttachment.depthPlane = sourceDepthPlane;
        resolvePass.depthAttachment.loadAction = MTLLoadActionLoad;
        resolvePass.depthAttachment.storeAction = MTLStoreActionMultisampleResolve;
        resolvePass.depthAttachment.resolveTexture = resolvedTexture;
        resolvePass.depthAttachment.resolveSlice = 0u;
        resolvePass.depthAttachment.resolveLevel = 0u;
        resolvePass.depthAttachment.resolveDepthPlane = 0u;
        resolvePass.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterSample0;
    } else {
        resolvePass.colorAttachments[0].texture = sourceTexture;
        resolvePass.colorAttachments[0].slice = sourceSlice;
        resolvePass.colorAttachments[0].level = sourceLevel;
        resolvePass.colorAttachments[0].depthPlane = sourceDepthPlane;
        resolvePass.colorAttachments[0].loadAction = MTLLoadActionLoad;
        resolvePass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
        resolvePass.colorAttachments[0].resolveTexture = resolvedTexture;
        resolvePass.colorAttachments[0].resolveSlice = 0u;
        resolvePass.colorAttachments[0].resolveLevel = 0u;
        resolvePass.colorAttachments[0].resolveDepthPlane = 0u;
    }

    id<MTLRenderCommandEncoder> resolveEncoder =
        mglProfileRender(_currentCommandBuffer, resolvePass, __func__, __LINE__, ctx ? ctx->state.program_name : 0, ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0);
    if (!resolveEncoder) {
        NSLog(@"MGL WARNING: readPixels failed to create MSAA resolve encoder for %s",
              reason ? reason : "unknown");
        mglDispatchError(ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return nil;
    }
    [resolveEncoder endEncoding];

    return resolvedTexture;
}

- (id<MTLTexture>)depthFloatTextureForDepthStencilReadback:(id<MTLTexture>)sourceTexture
                                                    reason:(const char *)reason
{
    if (!sourceTexture ||
        sourceTexture.sampleCount > 1u ||
        !mglMetalPixelFormatIsPackedDepthStencil(sourceTexture.pixelFormat)) {
        return sourceTexture;
    }

    MTLTextureDescriptor *desc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                          width:sourceTexture.width
                                                         height:sourceTexture.height
                                                      mipmapped:NO];
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> depthTexture = [_device newTextureWithDescriptor:desc];
    if (!depthTexture) {
        mglDispatchError(ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
        return nil;
    }

    id<MTLRenderPipelineState> pipeline =
        [self scaledDepthBlitPipelineForPixelFormat:MTLPixelFormatDepth32Float];
    id<MTLSamplerState> sampler = [self scaledBlitSamplerForFilter:GL_NEAREST];
    if (!pipeline || !sampler) {
        NSLog(@"MGL WARNING: readPixels DS depth extract unavailable for %s pipeline=%p sampler=%p",
              reason ? reason : "unknown",
              pipeline,
              sampler);
        mglDispatchError(ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return nil;
    }

    if (![self ensureWritableCommandBuffer:"readPixels.depthStencilExtract"]) {
        mglDispatchError(ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return nil;
    }

    MGLScaledBlitParams params;
    params.uvRect = (vector_float4){0.0f, 0.0f, 1.0f, 1.0f};
    params.forceOpaqueAlpha = 0.0f;
    params._padding = (vector_float3){0.0f, 0.0f, 0.0f};

    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.depthAttachment.texture = depthTexture;
    pass.depthAttachment.loadAction = MTLLoadActionDontCare;
    pass.depthAttachment.storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> encoder =
        mglProfileRender(_currentCommandBuffer, pass, __func__, __LINE__, ctx ? ctx->state.program_name : 0, ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0);
    if (!encoder) {
        mglDispatchError(ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return nil;
    }

    [encoder setRenderPipelineState:pipeline];
    [encoder setDepthStencilState:[self clearRectDepthState]];
    [encoder setVertexBytes:&params length:sizeof(params) atIndex:0];
    [encoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
    [encoder setFragmentTexture:sourceTexture atIndex:0];
    [encoder setFragmentSamplerState:sampler atIndex:0];
    [encoder setViewport:(MTLViewport){
        .originX = 0.0,
        .originY = 0.0,
        .width = (double)sourceTexture.width,
        .height = (double)sourceTexture.height,
        .znear = 0.0,
        .zfar = 1.0
    }];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [encoder endEncoding];

    return depthTexture;
}

- (BOOL)textureCanUseGLSampledRenderTargetCopy:(Texture *)tex
                                        source:(id<MTLTexture>)source
{
    if (!tex || !source || !tex->is_render_target) {
        return NO;
    }

    if (tex->target != GL_TEXTURE_2D ||
        tex->width == 0u ||
        tex->height == 0u ||
        source.textureType != MTLTextureType2D ||
        source.mipmapLevelCount == 0u ||
        source.width == 0u ||
        source.height == 0u ||
        mglMetalPixelFormatIsDepthOrStencil(source.pixelFormat) ||
        mglTextureDataKindForPixelFormat(source.pixelFormat) != MGLTextureDataKindFloat) {
        return NO;
    }

    /* Apply sampled-copy protection to all 2D float render targets
     * regardless of size.  The previous size-based gating was a
     * Minecraft-specific heuristic that broke on larger render targets. */
    if (!mglTextureCanUseGLSampledRenderTargetCopy(tex)) {
        return NO;
    }

    return YES;
}

- (void)releaseGLSampledRenderTargetCopyForTexture:(Texture *)tex
{
    if (!tex) {
        return;
    }

    if (tex->mtl_gl_sampled_data) {
        mglSafeReleaseMetalObj((void **)&tex->mtl_gl_sampled_data);
    }

    for (unsigned orientation = 0; orientation < 2; orientation++) {
        mglSafeReleaseMetalObj(&tex->mtl_depth_read_data[orientation]);
        tex->mtl_depth_read_version[orientation] = 0;
    }
    mglSafeReleaseMetalObj(&tex->mtl_depth_compare_data);
    tex->mtl_depth_compare_version = 0u;
    tex->mtl_gl_sampled_width = 0u;
    tex->mtl_gl_sampled_height = 0u;
    tex->mtl_gl_sampled_format = 0u;
    tex->mtl_gl_sampled_levels = 0u;
    tex->mtl_gl_sampled_write_version = 0u;
    tex->mtl_gl_sampled_dirty_mip_mask = 0u;
}

/* Lazy refresh the Y-flipped sampled copy for `tex` if it is stale
 * (mtl_gl_sampled_write_version != mtl_render_target_write_version) and it
 * is safe to do so — i.e. the texture is NOT a color/depth attachment of
 * the currently-active render pass (Metal forbids reading a texture that
 * is being written in the same pass).
 *
 * UNUSED / DANGEROUS: callers inside bindTexturesToCurrentRenderEncoder
 * were removed because updateGLSampledRenderTargetCopyForTexture creates
 * its own renderCommandEncoder, which re-enters the Metal encoder during
 * a flush triggered by mglBindBufferRange and crashes AGX
 * (MTLReportFailure -> SIGABRT).  Retained as a helper in case a future
 * caller outside an active flush wants lazy refresh; it must never be
 * called from bindTexturesToCurrentRenderEncoder / processGLState /
 * flushDrawBuffer paths. */
- (BOOL)lazyRefreshGLSampledRenderTargetCopyForTexture:(Texture *)tex
                                                 stage:(const char *)stage
                                               program:(GLuint)programName
                                               binding:(GLuint)binding
                                                  unit:(GLuint)unit
{
    if (!tex || !tex->mtl_data) {
        return NO;
    }
    if (!mglTextureCanUseGLSampledRenderTargetCopy(tex)) {
        return NO;
    }
    if (tex->mtl_render_target_write_version == 0u) {
        return NO;
    }
    /* Already fresh — nothing to do. */
    if (tex->mtl_gl_sampled_data &&
        tex->mtl_gl_sampled_write_version == tex->mtl_render_target_write_version) {
        return YES;
    }
    /* Stale (or no copy yet): safe to refresh only if the texture is not an
     * attachment of the active render pass.  Reading a render-pass
     * attachment mid-pass is a Metal read-after-write hazard. */
    if (mglTextureIsAttachmentOfFramebuffer(_renderPassFramebuffer, tex)) {
        if (mglTraceLogIsEnabled()) {
            mglTraceLog("RT_SAMPLE_COPY_LAZY_SKIP stage=%s program=%u binding=%u unit=%u tex=%u writeVer=%u rtVer=%u reason=current-pass-attachment",
                        stage ? stage : "",
                        (unsigned)programName,
                        (unsigned)binding,
                        (unsigned)unit,
                        (unsigned)tex->name,
                        (unsigned)tex->mtl_gl_sampled_write_version,
                        (unsigned)tex->mtl_render_target_write_version);
        }
        return NO;
    }
    id<MTLTexture> source = (__bridge id<MTLTexture>)(tex->mtl_data);
    BOOL ok = [self updateGLSampledRenderTargetCopyForTexture:tex
                                                       source:source
                                                       reason:"lazy_sample_copy_refresh"];
    if (mglTraceLogIsEnabled()) {
        mglTraceLog("RT_SAMPLE_COPY_LAZY_REFRESH stage=%s program=%u binding=%u unit=%u tex=%u ok=%d writeVer=%u rtVer=%u",
                    stage ? stage : "",
                    (unsigned)programName,
                    (unsigned)binding,
                    (unsigned)unit,
                    (unsigned)tex->name,
                    ok ? 1 : 0,
                    (unsigned)tex->mtl_gl_sampled_write_version,
                    (unsigned)tex->mtl_render_target_write_version);
    }
    return ok && tex->mtl_gl_sampled_data &&
                tex->mtl_gl_sampled_write_version == tex->mtl_render_target_write_version;
}

- (id<MTLTexture>)freshGLSampledRenderTargetCopyForSampling:(Texture *)tex
                                                     source:(id<MTLTexture>)source
                                                      stage:(const char *)stage
                                                    program:(GLuint)programName
                                                    binding:(GLuint)binding
                                                       unit:(GLuint)unit
                                               expectedType:(MTLTextureType)expectedType
                                               expectedKind:(MGLTextureDataKind)expectedKind
{
    if (!tex || !source || !mglTextureCanUseGLSampledRenderTargetCopy(tex)) {
        return nil;
    }
    id<MTLTexture> baseTexture = (__bridge id<MTLTexture>)tex->mtl_data;
    if (![self textureCanUseGLSampledRenderTargetCopy:tex source:baseTexture]) {
        return nil;
    }
    if (tex->mtl_render_target_write_version == 0u) {
        return nil;
    }

    id<MTLTexture> sampledCopy = tex->mtl_gl_sampled_data
        ? (__bridge id<MTLTexture>)(tex->mtl_gl_sampled_data)
        : nil;
    if (sampledCopy &&
        tex->mtl_gl_sampled_write_version == tex->mtl_render_target_write_version &&
        (expectedType == 0 || sampledCopy.textureType == expectedType) &&
        mglTexturePixelFormatCompatibleWithExpectedDataKind(sampledCopy.pixelFormat, expectedKind)) {
        return sampledCopy;
    }

    BOOL isFbAttachment = mglTextureIsAttachmentOfFramebuffer(_renderPassFramebuffer, tex);

    if ([self currentRenderPassUsesTexture:source] && !isFbAttachment) {
        /* The texture is used by the current render pass in a non-attachment
         * role (e.g. bound to another sampler).  We cannot safely end and
         * restore the pass in this case because the texture might be written
         * by the pass itself. */
        if (mglTraceLogIsEnabled()) {
            mglTraceLog("RT_SAMPLE_COPY_REPAIR_SKIP stage=%s program=%u binding=%u unit=%u tex=%u label=\"%s\" reason=current-pass-uses-texture writeVer=%u rtVer=%u",
                        stage ? stage : "",
                        (unsigned)programName,
                        (unsigned)binding,
                        (unsigned)unit,
                        (unsigned)tex->name,
                        mglTraceTextureLabel(tex),
                        (unsigned)tex->mtl_gl_sampled_write_version,
                        (unsigned)tex->mtl_render_target_write_version);
        }
        return nil;
    }

    /* If the texture is a color/depth attachment of the current framebuffer,
     * we CAN still repair: end the render pass (storeAction=Store preserves
     * the content), blit a copy, then restore the render pass with
     * loadAction=Load.  Previously this case returned nil, causing shaders
     * that sample from the FBO color attachment (e.g. Forge EarlyDisplay)
     * to read stale or undefined data — manifesting as missing UI elements. */
    if (isFbAttachment) {
        if (mglTraceLogIsEnabled()) {
            mglTraceLog("RT_SAMPLE_COPY_REPAIR_ATTEMPT stage=%s program=%u binding=%u unit=%u tex=%u label=\"%s\" reason=fb-attachment writeVer=%u rtVer=%u",
                        stage ? stage : "",
                        (unsigned)programName,
                        (unsigned)binding,
                        (unsigned)unit,
                        (unsigned)tex->name,
                        mglTraceTextureLabel(tex),
                        (unsigned)tex->mtl_gl_sampled_write_version,
                        (unsigned)tex->mtl_render_target_write_version);
        }
    }

    BOOL hadRenderEncoder = (_currentRenderEncoder != nil);
    if (hadRenderEncoder) {
        [self endRenderEncodingLocked];
    }

    sampledCopy = tex->mtl_gl_sampled_data
        ? (__bridge id<MTLTexture>)(tex->mtl_gl_sampled_data)
        : nil;
    if (!(sampledCopy &&
          tex->mtl_gl_sampled_write_version == tex->mtl_render_target_write_version &&
          (expectedType == 0 || sampledCopy.textureType == expectedType) &&
          mglTexturePixelFormatCompatibleWithExpectedDataKind(sampledCopy.pixelFormat, expectedKind))) {
        source = tex->mtl_data ? (__bridge id<MTLTexture>)(tex->mtl_data) : nil;
        if (source) {
            [self updateGLSampledRenderTargetCopyForTexture:tex
                                                     source:source
                                                     reason:"sample_gate_miss_repair"];
        }
        sampledCopy = tex->mtl_gl_sampled_data
            ? (__bridge id<MTLTexture>)(tex->mtl_gl_sampled_data)
            : nil;
    }

    if (hadRenderEncoder && !_currentRenderEncoder) {
        if (![self restoreRenderEncoderAfterTextureUploadForDraw:"sample_gate_miss_repair"]) {
            return nil;
        }
    }

    BOOL fresh =
        sampledCopy &&
        tex->mtl_gl_sampled_write_version == tex->mtl_render_target_write_version &&
        (expectedType == 0 || sampledCopy.textureType == expectedType) &&
        mglTexturePixelFormatCompatibleWithExpectedDataKind(sampledCopy.pixelFormat, expectedKind);
    if (mglTraceLogIsEnabled()) {
        mglTraceLog("RT_SAMPLE_COPY_REPAIR stage=%s program=%u binding=%u unit=%u tex=%u label=\"%s\" ok=%d copy=%p writeVer=%u rtVer=%u expectedType=%lu",
                    stage ? stage : "",
                    (unsigned)programName,
                    (unsigned)binding,
                    (unsigned)unit,
                    (unsigned)tex->name,
                    mglTraceTextureLabel(tex),
                    fresh ? 1 : 0,
                    sampledCopy,
                    (unsigned)tex->mtl_gl_sampled_write_version,
                    (unsigned)tex->mtl_render_target_write_version,
                    (unsigned long)expectedType);
    }
    return fresh ? sampledCopy : nil;
}

- (BOOL)updateGLSampledRenderTargetCopyForTexture:(Texture *)tex
                                           source:(id<MTLTexture>)source
                                           reason:(const char *)reason
{
    if (![self textureCanUseGLSampledRenderTargetCopy:tex source:source]) {
        return NO;
    }

    if (tex->mtl_render_target_write_version == 0u) {
        return NO;
    }

    NSUInteger copyLevelCount = mglGLSampledCopyLevelCount(tex, source);
    if (mglGLSampledCopyIsFresh(tex, source)) return YES;

    BOOL needsNewCopy =
        tex->mtl_gl_sampled_data == NULL ||
        tex->mtl_gl_sampled_width != (GLuint)source.width ||
        tex->mtl_gl_sampled_height != (GLuint)source.height ||
        tex->mtl_gl_sampled_format != (GLuint)source.pixelFormat ||
        tex->mtl_gl_sampled_levels != (GLuint)copyLevelCount;
    BOOL useCompute = [self canComputeSampledCopyForTexture:source];
    if (needsNewCopy) {
        [self releaseGLSampledRenderTargetCopyForTexture:tex];

        /* Mirror the GL-visible mip window, not the whole Metal backing
         * allocation.  MC 1.21.11 can attach a render target with full mip
         * backing while sampling a view with MAX_LEVEL=0; copying every
         * backing level on each end_render_pass is needlessly expensive.
         * Mipmapped RT atlases that really expose levels 0..N still get an
         * N+1-level copy so textureLod / auto-mip sampling stay flipped. */
        BOOL copyMipmapped = (copyLevelCount > 1u);
        MTLTextureDescriptor *desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:source.pixelFormat
                                                               width:source.width
                                                              height:source.height
                                                           mipmapped:copyMipmapped];
        /* When mipmapped, Metal derives mipmapLevelCount from the dimensions
         * (e.g. 12 for a 2048x2048 texture).  Pin it to the GL copy window so
         * texture views keep absolute mip indices without forcing every
         * backing level through the Y-flip pass. */
        if (copyMipmapped) {
            desc.mipmapLevelCount = copyLevelCount;
        }
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        if (useCompute) desc.usage |= MTLTextureUsageShaderWrite;
        desc.storageMode = MTLStorageModePrivate;

        id<MTLTexture> copy = [_device newTextureWithDescriptor:desc];
        if (!copy && useCompute) {
            desc.usage &= ~MTLTextureUsageShaderWrite;
            copy = [_device newTextureWithDescriptor:desc];
        }
        if (!copy) {
            static uint64_t s_copyCreateFailCount = 0;
            uint64_t hit = ++s_copyCreateFailCount;
            if (hit <= 32ull || (hit % 512ull) == 0ull) {
                NSLog(@"MGL RT-SAMPLE-COPY create failed tex=%u size=%lux%lu fmt=%lu reason=%s hit=%llu",
                      (unsigned)tex->name,
                      (unsigned long)source.width,
                      (unsigned long)source.height,
                      (unsigned long)source.pixelFormat,
                      reason ? reason : "(null)",
                      (unsigned long long)hit);
            }
            return NO;
        }

        tex->mtl_gl_sampled_data = (void *)CFBridgingRetain(copy);
        tex->mtl_gl_sampled_width = (GLuint)source.width;
        tex->mtl_gl_sampled_height = (GLuint)source.height;
        tex->mtl_gl_sampled_format = (GLuint)source.pixelFormat;
        tex->mtl_gl_sampled_levels = (GLuint)copyLevelCount;
    }

    id<MTLTexture> destination = (__bridge id<MTLTexture>)(tex->mtl_gl_sampled_data);
    if (!destination) return NO;

    if (![self ensureWritableCommandBuffer:reason ? reason : "rt_sample_copy"]) {
        return NO;
    }

    // Sampled render-target copy: flip rows once so that Metal row 0 (top, which
    // is what Metal's texture::sample sees at v=0) holds GL row 0 (bottom).
    //
    // Metal and GL disagree on the texture Y origin: Metal's clip space puts
    // gl_Position.y=+1 at the TOP (Metal row 0), and Metal's sampler reads v=0
    // at the TOP (row 0) too — so render and sample are internally consistent
    // in Metal and NO flip would be needed if a GL app sampled with v=0 meaning
    // "top".  But GL apps sample with v=0 meaning "bottom" (GL lower-left
    // origin), so a render target rendered by a GL shader then sampled by a GL
    // shader comes out Y-inverted: the GL sampler's "bottom" (v≈0) hits the
    // Metal "top" (row 0), which the GL renderer wrote at its "top".
    //
    // Flipping the copy once makes Metal row 0 hold the GL renderer's "bottom",
    // restoring GL sampling semantics for every consumer.  This applies to ALL
    // sampled 2D float render targets — the lightmap (16x16, sampled by
    // block.vsh's texture(Sampler2, UV2/256+0.5/16)), the screen/GUI targets
    // (sampled by the post chain), etc.
    //
    // The previous size-based gating (small RT -> "no flip", large RT -> "flip")
    // was a Minecraft-specific heuristic whose polarity was inverted relative to
    // its own comment: uvRect={0,1,1,0} (the "large RT" path) actually FLIPS
    // rows, and uvRect={0,0,1,1} (the "small RT" lightmap path) is IDENTITY —
    // so the lightmap was never flipped, inverting its brightness.  MC 1.21.8+
    // renders the lightmap on the GPU (so it's now a render target and hits
    // this path), which is why the symptom appears only there.
    //
    // uvRect={0,1,1,0} with the blit VS below:
    //   pos[0]=(-1,-1)[dest row 15] -> uv=(0,0)[src row 0, top]
    //   pos[2]=(-1,+1)[dest row 0]  -> uv=(0,1)[src row 15, bottom]
    // i.e. dest row 0 = src row 15 -> one row flip.
    BOOL yFlipCopy = YES;

    MGLScaledBlitParams params;
    params.uvRect = yFlipCopy
        ? (vector_float4){0.0f, 1.0f, 1.0f, 0.0f}
        : (vector_float4){0.0f, 0.0f, 1.0f, 1.0f};
    params.forceOpaqueAlpha = 0.0f;
    params._padding = (vector_float3){0.0f, 0.0f, 0.0f};

    /* Y-flip blit each mip level independently.  MC 1.21.11's terrain atlas
     * is a 5-level mipmapped RT whose mip 1-4 are NOT box-filtered downscales
     * of level 0 — they are independently rendered by the sprite-animation
     * pass (program 80) sampling a custom-mipped source atlas (986), so each
     * mip level carries distinct, MipmapStrategy-filtered content (important
     * for cutout alpha coverage on leaves etc.).  generateMipmapsForTexture
     * would box-filter the flipped level 0 and overwrite those custom mip
     * levels, corrupting them.  Instead, blit each source mip level into the
     * matching destination mip level with a Y-flipped uvRect, using level
     * views so the fragment shader's auto-mip sampler reads exactly the
     * intended source level. */
    NSUInteger mipLevels = MAX(copyLevelCount, 1u);
    if (mipLevels > destination.mipmapLevelCount) {
        mipLevels = destination.mipmapLevelCount;
    }
    if (mipLevels > (NSUInteger)source.mipmapLevelCount) {
        mipLevels = (NSUInteger)source.mipmapLevelCount;
    }
    uint32_t mipMask = mipLevels >= 32u
        ? UINT32_MAX
        : (((uint32_t)1u << mipLevels) - 1u);
    uint32_t copyMask = needsNewCopy
        ? mipMask
        : (tex->mtl_gl_sampled_dirty_mip_mask & mipMask);
    if (copyMask == 0u &&
        tex->mtl_gl_sampled_write_version != tex->mtl_render_target_write_version) {
        copyMask = mipMask;
    }
    uint32_t copiedMask = 0u;
    if (useCompute && (destination.usage & MTLTextureUsageShaderWrite)) {
        copiedMask = [self computeSampledCopyFromTexture:source toTexture:destination
                                             mipLevels:mipLevels mask:copyMask];
    }
    id<MTLRenderPipelineState> pipeline = nil;
    id<MTLSamplerState> sampler = nil;
    if (copyMask & ~copiedMask) {
        pipeline = [self scaledBlitPipelineForPixelFormat:destination.pixelFormat];
        sampler = [self scaledBlitSamplerForFilter:GL_NEAREST];
        if (!pipeline || !sampler) {
            static uint64_t s_copySetupFailCount = 0;
            uint64_t hit = ++s_copySetupFailCount;
            if (hit <= 32ull || (hit % 512ull) == 0ull) {
                NSLog(@"MGL RT-SAMPLE-COPY setup failed tex=%u dst=%p pipeline=%p sampler=%p reason=%s hit=%llu",
                      (unsigned)tex->name, destination, pipeline, sampler,
                      reason ? reason : "(null)", (unsigned long long)hit);
            }
            tex->mtl_gl_sampled_dirty_mip_mask |= copyMask;
            return NO;
        }
    }
    for (NSUInteger lvl = 0u; lvl < mipLevels; lvl++) {
        if (copiedMask & ((uint32_t)1u << lvl)) continue;
        if ((copyMask & ((uint32_t)1u << lvl)) == 0u) {
            continue;
        }
        @autoreleasepool {
            id<MTLTexture> srcLvl = source;
            id<MTLTexture> dstLvl = destination;
            BOOL directDestinationMip = mglEnvFlagEnabled("MGL_RT_SAMPLE_DIRECT_MIP");
            NSUInteger destinationLevel = directDestinationMip ? lvl : 0u;
            NSUInteger levelWidth = MAX((NSUInteger)1u, destination.width >> lvl);
            NSUInteger levelHeight = MAX((NSUInteger)1u, destination.height >> lvl);
            if (mipLevels > 1u) {
                srcLvl = [source newTextureViewWithPixelFormat:source.pixelFormat
                                                   textureType:MTLTextureType2D
	                                                    levels:NSMakeRange(lvl, 1u)
	                                                    slices:NSMakeRange(0, 1u)];
                /* A render attachment can address its mip directly;
                 * source sampling still needs a single-level view. */
                if (!directDestinationMip) {
                    dstLvl = [destination newTextureViewWithPixelFormat:destination.pixelFormat
                                                            textureType:MTLTextureType2D
                                                                 levels:NSMakeRange(lvl, 1u)
                                                                 slices:NSMakeRange(0, 1u)];
                }
                if (!srcLvl || !dstLvl) {
                    static uint64_t s_levelViewFailCount = 0;
                    uint64_t hit = ++s_levelViewFailCount;
                    if (hit <= 32ull || (hit % 512ull) == 0ull) {
                        NSLog(@"MGL RT-SAMPLE-COPY level view failed tex=%u lvl=%lu hit=%llu",
                              (unsigned)tex->name,
                              (unsigned long)lvl,
                              (unsigned long long)hit);
                    }
                    continue;
                }
            }

            MTLRenderPassDescriptor *copyPass = [MTLRenderPassDescriptor renderPassDescriptor];
            copyPass.colorAttachments[0].texture = dstLvl;
            copyPass.colorAttachments[0].level = destinationLevel;
            copyPass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            copyPass.colorAttachments[0].storeAction = MTLStoreActionStore;
            copyPass.renderTargetWidth = levelWidth;
            copyPass.renderTargetHeight = levelHeight;

            id<MTLRenderCommandEncoder> copyEncoder = mglProfileRender(_currentCommandBuffer, copyPass, __func__, __LINE__, ctx ? ctx->state.program_name : 0, ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0);
            if (!copyEncoder) {
                static uint64_t s_copyEncoderFailCount = 0;
                uint64_t hit = ++s_copyEncoderFailCount;
                if (hit <= 32ull || (hit % 512ull) == 0ull) {
                    NSLog(@"MGL RT-SAMPLE-COPY encoder failed tex=%u lvl=%lu reason=%s hit=%llu",
                          (unsigned)tex->name,
                          (unsigned long)lvl,
                          reason ? reason : "(null)",
                          (unsigned long long)hit);
                }
                continue;
            }

            [copyEncoder setRenderPipelineState:pipeline];
            [copyEncoder setVertexBytes:&params length:sizeof(params) atIndex:0];
            [copyEncoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
            [copyEncoder setFragmentTexture:srcLvl atIndex:0];
            [copyEncoder setFragmentSamplerState:sampler atIndex:0];
            [copyEncoder setViewport:(MTLViewport){
                .originX = 0.0,
                .originY = 0.0,
                .width = (double)levelWidth,
                .height = (double)levelHeight,
                .znear = 0.0,
                .zfar = 1.0
            }];
            [copyEncoder setScissorRect:(MTLScissorRect){
                .x = 0,
                .y = 0,
                .width = levelWidth,
                .height = levelHeight
            }];
            [copyEncoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [copyEncoder endEncoding];
            copiedMask |= (uint32_t)1u << lvl;
        }
    }

    mglVerifySampledCopyIfSelected(_device, _currentCommandBuffer,
                                  source, destination, mipLevels, copiedMask);
    tex->mtl_gl_sampled_dirty_mip_mask |= copyMask;
    tex->mtl_gl_sampled_dirty_mip_mask &= ~copiedMask;
    if ((tex->mtl_gl_sampled_dirty_mip_mask & mipMask) == 0u) {
        tex->mtl_gl_sampled_write_version = tex->mtl_render_target_write_version;
    }
    mglAuditGLSampledCopy(tex, "copy", copiedMask, reason);

    if (mglTraceLogIsEnabled()) {
        mglTraceLog("RT_SAMPLE_COPY_UPDATED tex=%u label=\"%s\" lightmap=%d yFlip=%d src=%p dst=%p size=%lux%lu fmt=%lu srcLevels=%lu dstLevels=%lu glLevels=%u mips=%u base=%u max=%u writeVersion=%u reason=%s",
                    (unsigned)tex->name,
                    mglTraceTextureLabel(tex),
                    0,
                    yFlipCopy ? 1 : 0,
                    source,
                    destination,
                    (unsigned long)destination.width,
                    (unsigned long)destination.height,
                    (unsigned long)destination.pixelFormat,
                    (unsigned long)source.mipmapLevelCount,
                    (unsigned long)destination.mipmapLevelCount,
                    (unsigned)tex->num_levels,
                    (unsigned)tex->mipmap_levels,
                    (unsigned)tex->params.base_level,
                    (unsigned)tex->params.max_level,
                    (unsigned)tex->mtl_gl_sampled_write_version,
                    reason ? reason : "(null)");
    }

    return (copiedMask & copyMask) == copyMask;
}

- (BOOL)updateGLSampledRenderTargetCopiesForTextures:(Texture * const *)textures
                                                count:(NSUInteger)count
{
    if (!textures && count != 0u) return NO;
    if (!mglEnvFlagEnabled("MGL_RT_SAMPLE_MRT")) {
        for (NSUInteger i = 0; i < count; i++) {
            Texture *tex = textures[i];
            id<MTLTexture> source = tex && tex->mtl_data
                ? (__bridge id<MTLTexture>)tex->mtl_data : nil;
            if (![self updateGLSampledRenderTargetCopyForTexture:tex
                                                           source:source
                                                           reason:"sampled_copy_mrt_disabled"]) {
                return NO;
            }
        }
        return YES;
    }

    if (count == 0u) return YES;
    if (count > NSUIntegerMax / sizeof(MGLSampledCopyMRTItem) ||
        count > NSUIntegerMax / (32u * sizeof(MGLSampledCopyMRTTask))) {
        return NO;
    }
    MGLSampledCopyMRTItem *items = calloc(count, sizeof(*items));
    MGLSampledCopyMRTTask *tasks = calloc(count * 32u, sizeof(*tasks));
    BOOL *taskDone = calloc(count * 32u, sizeof(*taskDone));
    if (!items || !tasks || !taskDone) {
        free(items);
        free(tasks);
        free(taskDone);
        return NO;
    }

    NSUInteger itemCount = 0u;
    NSUInteger taskCount = 0u;
    BOOL ok = YES;
    for (NSUInteger i = 0; i < count && ok; i++) {
        Texture *tex = textures[i];
        id<MTLTexture> source = tex && tex->mtl_data
            ? (__bridge id<MTLTexture>)tex->mtl_data : nil;
        if (!tex || !source || ![self textureCanUseGLSampledRenderTargetCopy:tex source:source] ||
            tex->mtl_render_target_write_version == 0u) {
            ok = NO;
            break;
        }
        if (mglGLSampledCopyIsFresh(tex, source)) continue;

        /* Preserve the existing exact per-texture compute route; MRT only
         * combines the raster path's fullscreen color copies. */
        if ([self canComputeSampledCopyForTexture:source] ||
            source.sampleCount != 1u || source.textureType != MTLTextureType2D ||
            mglCopyImageRawPixelSize(source.pixelFormat) == 0u) {
            ok = [self updateGLSampledRenderTargetCopyForTexture:tex
                                                           source:source
                                                           reason:"sampled_copy_mrt_legacy_path"];
            continue;
        }

        NSUInteger mipLevels = mglGLSampledCopyLevelCount(tex, source);
        if (mipLevels == 0u || mipLevels > 32u) {
            ok = NO;
            break;
        }
        BOOL needsNewCopy = tex->mtl_gl_sampled_data == NULL ||
            tex->mtl_gl_sampled_width != (GLuint)source.width ||
            tex->mtl_gl_sampled_height != (GLuint)source.height ||
            tex->mtl_gl_sampled_format != (GLuint)source.pixelFormat ||
            tex->mtl_gl_sampled_levels != (GLuint)mipLevels;
        if (needsNewCopy) {
            [self releaseGLSampledRenderTargetCopyForTexture:tex];
            BOOL mipmapped = (mipLevels > 1u);
            MTLTextureDescriptor *desc =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:source.pixelFormat
                                                                   width:source.width
                                                                  height:source.height
                                                               mipmapped:mipmapped];
            if (mipmapped) desc.mipmapLevelCount = mipLevels;
            desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            desc.storageMode = MTLStorageModePrivate;
            id<MTLTexture> copy = [_device newTextureWithDescriptor:desc];
            if (!copy) {
                NSLog(@"MGL ERROR: sampled-copy MRT destination allocation failed tex=%u fmt=%lu size=%lux%lu",
                      (unsigned)tex->name, (unsigned long)source.pixelFormat,
                      (unsigned long)source.width, (unsigned long)source.height);
                ok = NO;
                break;
            }
            tex->mtl_gl_sampled_data = (void *)CFBridgingRetain(copy);
            tex->mtl_gl_sampled_width = (GLuint)source.width;
            tex->mtl_gl_sampled_height = (GLuint)source.height;
            tex->mtl_gl_sampled_format = (GLuint)source.pixelFormat;
            tex->mtl_gl_sampled_levels = (GLuint)mipLevels;
        }

        id<MTLTexture> destination = (__bridge id<MTLTexture>)tex->mtl_gl_sampled_data;
        if (!destination || destination.mipmapLevelCount < mipLevels) {
            ok = NO;
            break;
        }
        uint32_t mipMask = mipLevels == 32u
            ? UINT32_MAX : (((uint32_t)1u << mipLevels) - 1u);
        uint32_t copyMask = needsNewCopy
            ? mipMask : (tex->mtl_gl_sampled_dirty_mip_mask & mipMask);
        if (copyMask == 0u &&
            tex->mtl_gl_sampled_write_version != tex->mtl_render_target_write_version) {
            copyMask = mipMask;
        }
        if (copyMask == 0u) continue;

        MGLSampledCopyMRTItem *item = &items[itemCount++];
        item->texture = tex;
        item->source = source;
        item->destination = destination;
        item->mipLevels = mipLevels;
        item->copyMask = copyMask;
        item->mipMask = mipMask;
        for (NSUInteger level = 0; level < mipLevels; level++) {
            if ((copyMask & ((uint32_t)1u << level)) == 0u) continue;
            MGLSampledCopyMRTTask *task = &tasks[taskCount++];
            task->itemIndex = itemCount - 1u;
            task->level = level;
            task->width = MAX((NSUInteger)1u, destination.width >> level);
            task->height = MAX((NSUInteger)1u, destination.height >> level);
        }
    }

    NSUInteger encoderCount = 0u;
    if (ok && taskCount > 0u && ![self ensureWritableCommandBuffer:"sampled_copy_mrt"]) {
        ok = NO;
    }
    id<MTLSamplerState> sampledCopySampler = taskCount > 0u
        ? [self scaledBlitSamplerForFilter:GL_NEAREST] : nil;
    if (taskCount > 0u && !sampledCopySampler) ok = NO;

    const MGLScaledBlitParams params = {
        .uvRect = {0.0f, 1.0f, 1.0f, 0.0f},
        .forceOpaqueAlpha = 0.0f,
        ._padding = {0.0f, 0.0f, 0.0f}
    };
    BOOL directDestinationMip = mglEnvFlagEnabled("MGL_RT_SAMPLE_DIRECT_MIP");
    for (NSUInteger first = 0; ok && first < taskCount; first++) {
        if (taskDone[first]) continue;
        NSUInteger group[MAX_COLOR_ATTACHMENTS] = {first};
        NSUInteger groupCount = 1u;
        MGLSampledCopyMRTTask *firstTask = &tasks[first];
        for (NSUInteger candidate = first + 1u;
             candidate < taskCount && groupCount < 2u;
             candidate++) {
            if (taskDone[candidate]) continue;
            if (tasks[candidate].width == firstTask->width &&
                tasks[candidate].height == firstTask->height) {
                group[groupCount++] = candidate;
            }
        }

        @autoreleasepool {
            MTLPixelFormat formats[MAX_COLOR_ATTACHMENTS];
            id<MTLTexture> sourceViews[MAX_COLOR_ATTACHMENTS] = { nil };
            id<MTLTexture> destinationViews[MAX_COLOR_ATTACHMENTS] = { nil };
            for (NSUInteger attachment = 0; attachment < groupCount; attachment++) {
                MGLSampledCopyMRTTask *task = &tasks[group[attachment]];
                MGLSampledCopyMRTItem *item = &items[task->itemIndex];
                formats[attachment] = item->destination.pixelFormat;
                sourceViews[attachment] = item->source;
                if (item->mipLevels > 1u) {
                    sourceViews[attachment] = [item->source
                        newTextureViewWithPixelFormat:item->source.pixelFormat
                                         textureType:MTLTextureType2D
                                              levels:NSMakeRange(task->level, 1u)
                                              slices:NSMakeRange(0u, 1u)];
                    if (!directDestinationMip) {
                        destinationViews[attachment] = [item->destination
                            newTextureViewWithPixelFormat:item->destination.pixelFormat
                                             textureType:MTLTextureType2D
                                                  levels:NSMakeRange(task->level, 1u)
                                                  slices:NSMakeRange(0u, 1u)];
                    } else {
                        destinationViews[attachment] = item->destination;
                    }
                } else {
                    destinationViews[attachment] = item->destination;
                }
                if (!sourceViews[attachment] || !destinationViews[attachment]) {
                    NSLog(@"MGL ERROR: sampled-copy MRT mip view failed tex=%u level=%lu",
                          (unsigned)item->texture->name, (unsigned long)task->level);
                    ok = NO;
                    break;
                }
            }
            if (ok) {
                id<MTLRenderPipelineState> pipeline =
                    [self sampledCopyMRTPipelineForFormats:formats count:groupCount];
                if (!pipeline) {
                    ok = NO;
                } else {
                    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                    for (NSUInteger attachment = 0; attachment < groupCount; attachment++) {
                        MGLSampledCopyMRTTask *task = &tasks[group[attachment]];
                        MGLSampledCopyMRTItem *item = &items[task->itemIndex];
                        pass.colorAttachments[attachment].texture = destinationViews[attachment];
                        pass.colorAttachments[attachment].level =
                            (item->mipLevels > 1u && directDestinationMip) ? task->level : 0u;
                        pass.colorAttachments[attachment].loadAction = MTLLoadActionDontCare;
                        pass.colorAttachments[attachment].storeAction = MTLStoreActionStore;
                    }
                    pass.renderTargetWidth = firstTask->width;
                    pass.renderTargetHeight = firstTask->height;
                    id<MTLRenderCommandEncoder> encoder =
                        mglProfileRender(_currentCommandBuffer, pass, __func__, __LINE__,
                                         ctx ? ctx->state.program_name : 0,
                                         ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0);
                    if (!encoder) {
                        ok = NO;
                    } else {
                        [encoder setRenderPipelineState:pipeline];
                        [encoder setVertexBytes:&params length:sizeof(params) atIndex:0];
                        [encoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
                        for (NSUInteger attachment = 0; attachment < groupCount; attachment++) {
                            [encoder setFragmentTexture:sourceViews[attachment] atIndex:attachment];
                        }
                        [encoder setFragmentSamplerState:sampledCopySampler atIndex:0];
                        [encoder setViewport:(MTLViewport){
                            .originX = 0.0, .originY = 0.0,
                            .width = (double)firstTask->width,
                            .height = (double)firstTask->height,
                            .znear = 0.0, .zfar = 1.0
                        }];
                        [encoder setScissorRect:(MTLScissorRect){
                            .x = 0, .y = 0,
                            .width = firstTask->width,
                            .height = firstTask->height
                        }];
                        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                        [encoder endEncoding];
                        encoderCount++;
                        for (NSUInteger attachment = 0; attachment < groupCount; attachment++) {
                            MGLSampledCopyMRTTask *task = &tasks[group[attachment]];
                            items[task->itemIndex].copiedMask |= (uint32_t)1u << task->level;
                            taskDone[group[attachment]] = YES;
                        }
                    }
                }
            }
        }
    }

    if (ok) {
        for (NSUInteger i = 0; i < itemCount; i++) {
            MGLSampledCopyMRTItem *item = &items[i];
            if (item->copiedMask != item->copyMask) {
                ok = NO;
                break;
            }
        }
    }
    if (ok) {
        for (NSUInteger i = 0; i < itemCount; i++) {
            MGLSampledCopyMRTItem *item = &items[i];
            mglVerifySampledCopyIfSelected(_device, _currentCommandBuffer,
                                           item->source, item->destination,
                                           item->mipLevels, item->copiedMask);
            item->texture->mtl_gl_sampled_dirty_mip_mask &= ~item->copiedMask;
            if ((item->texture->mtl_gl_sampled_dirty_mip_mask & item->mipMask) == 0u) {
                item->texture->mtl_gl_sampled_write_version =
                    item->texture->mtl_render_target_write_version;
            }
            mglAuditGLSampledCopy(item->texture, "copy", item->copiedMask, "sampled_copy_mrt");
        }
    }

    if (mglEnvFlagEnabled("MGL_RT_SAMPLE_MRT_TRACE")) {
        static uint64_t traceCalls = 0u;
        static uint64_t logicalCopies = 0u;
        static uint64_t renderEncoders = 0u;
        uint64_t call = ++traceCalls;
        logicalCopies += taskCount;
        renderEncoders += encoderCount;
        if (call <= 32u) {
            NSLog(@"MGL RT-SAMPLE MRT call=%llu ok=%d inputs=%lu logicalCopies=%lu encoders=%lu cumulativeCopies=%llu cumulativeEncoders=%llu",
                  (unsigned long long)call, ok ? 1 : 0, (unsigned long)count,
                  (unsigned long)taskCount, (unsigned long)encoderCount,
                  (unsigned long long)logicalCopies, (unsigned long long)renderEncoders);
        }
    }

    free(items);
    free(tasks);
    free(taskDone);
    return ok;
}

- (id<MTLRenderPipelineState>)clearRectPipelineForColorFormat:(MTLPixelFormat)colorFormat
                                                  depthFormat:(MTLPixelFormat)depthFormat
                                                  writesColor:(BOOL)writesColor
                                                  writesDepth:(BOOL)writesDepth
{
    if (!writesColor && !writesDepth) {
        return nil;
    }
    if (writesColor && colorFormat == MTLPixelFormatInvalid) {
        return nil;
    }
    if (writesDepth && depthFormat == MTLPixelFormatInvalid) {
        return nil;
    }

    if (!_clearRectPipelineCache) {
        _clearRectPipelineCache = [[NSMutableDictionary alloc] initWithCapacity:8];
    }

    NSString *key = [NSString stringWithFormat:@"%lu:%lu:%d:%d",
                     (unsigned long)colorFormat,
                     (unsigned long)depthFormat,
                     writesColor ? 1 : 0,
                     writesDepth ? 1 : 0];
    id<MTLRenderPipelineState> cached = _clearRectPipelineCache[key];
    if (cached) {
        return cached;
    }

    NSError *error = nil;
    NSString *source =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct MGLClearRectParams { float4 color; float depth; float3 _padding; };\n"
         "struct MGLClearRectVOut { float4 position [[position]]; };\n"
         "vertex MGLClearRectVOut mgl_clear_rect_vs(uint vid [[vertex_id]], constant MGLClearRectParams& p [[buffer(0)]]) {\n"
         "    float2 pos[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };\n"
         "    MGLClearRectVOut o;\n"
         "    o.position = float4(pos[vid & 3u], p.depth, 1.0);\n"
         "    return o;\n"
         "}\n"
         "fragment float4 mgl_clear_rect_fs(MGLClearRectVOut in [[stage_in]], constant MGLClearRectParams& p [[buffer(0)]]) {\n"
         "    return p.color;\n"
         "}\n";

    id<MTLLibrary> library = [self newMetalLibraryWithSource:source
                                                     options:nil
                                                       label:@"MGL scissored clear"
                                                       error:&error];
    if (!library) {
        NSLog(@"MGL ERROR: scissored clear shader compile failed: %@", error);
        return nil;
    }

    id<MTLFunction> vs = [library newFunctionWithName:@"mgl_clear_rect_vs"];
    id<MTLFunction> fs = writesColor ? [library newFunctionWithName:@"mgl_clear_rect_fs"] : nil;
    if (!vs || (writesColor && !fs)) {
        NSLog(@"MGL ERROR: scissored clear shader functions missing vs=%@ fs=%@", vs, fs);
        return nil;
    }

    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.label = @"MGL scissored clear";
    desc.vertexFunction = vs;
    desc.fragmentFunction = fs;
    desc.rasterSampleCount = 1;
    if (colorFormat != MTLPixelFormatInvalid) {
        desc.colorAttachments[0].pixelFormat = colorFormat;
        desc.colorAttachments[0].writeMask = writesColor ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
    }
    if (writesDepth) {
        desc.depthAttachmentPixelFormat = depthFormat;
    }
    mglEnableIndirectCommandBuffersForPipeline(desc);

    id<MTLRenderPipelineState> pipeline = [_device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!pipeline) {
        NSLog(@"MGL ERROR: scissored clear pipeline create failed color=%lu depth=%lu writesColor=%d writesDepth=%d error=%@",
              (unsigned long)colorFormat,
              (unsigned long)depthFormat,
              writesColor ? 1 : 0,
              writesDepth ? 1 : 0,
              error);
        return nil;
    }

    _clearRectPipelineCache[key] = pipeline;
    return pipeline;
}

- (id<MTLDepthStencilState>)clearRectDepthState
{
    if (_clearRectDepthState) {
        return _clearRectDepthState;
    }

    MTLDepthStencilDescriptor *desc = [[MTLDepthStencilDescriptor alloc] init];
    desc.depthCompareFunction = MTLCompareFunctionAlways;
    desc.depthWriteEnabled = YES;
    _clearRectDepthState = [_device newDepthStencilStateWithDescriptor:desc];
    return _clearRectDepthState;
}

- (id<MTLTexture>)depthCompareTextureForObject:(Texture *)object program:(Program *)program
{
    if (!object || !object->mtl_data) {
        return nil;
    }

    id<MTLTexture> source = (__bridge id<MTLTexture>)object->mtl_data;
    if (!source ||
        source.pixelFormat != MTLPixelFormatDepth32Float ||
        source.sampleCount != 1u ||
        (source.textureType != MTLTextureType2D && source.textureType != MTLTextureType2DArray)) {
        return source;
    }

    if (!object->is_render_target ||
        mglDecideYFlipForSampledRT(object, program) != MGL_YFLIP_USE_SAMPLED_COPY) {
        return source;
    }

    NSUInteger copyLevelCount = mglGLSampledCopyLevelCount(object, source);
    id<MTLTexture> cached = (__bridge id<MTLTexture>)object->mtl_depth_compare_data;
    if (cached &&
        object->mtl_depth_compare_version == object->mtl_render_target_write_version &&
        cached.width == source.width &&
        cached.height == source.height &&
        cached.textureType == source.textureType &&
        cached.arrayLength == source.arrayLength &&
        cached.mipmapLevelCount == copyLevelCount) {
        return cached;
    }

    /* Preflight must refresh a missing/stale mirror before binding it. */
    return nil;
}

- (BOOL)updateDepthCompareCopyForTexture:(Texture *)object
{
    if (!object || !object->mtl_data || !object->is_render_target || _currentRenderEncoder) {
        return NO;
    }

    id<MTLTexture> source = (__bridge id<MTLTexture>)object->mtl_data;
    if (!source ||
        source.pixelFormat != MTLPixelFormatDepth32Float ||
        source.sampleCount != 1u ||
        (source.textureType != MTLTextureType2D && source.textureType != MTLTextureType2DArray) ||
        source.mipmapLevelCount == 0u) {
        return NO;
    }
    NSUInteger copyLevelCount = mglGLSampledCopyLevelCount(object, source);

    id<MTLTexture> destination = (__bridge id<MTLTexture>)object->mtl_depth_compare_data;
    BOOL shapeMatches = destination &&
        destination.width == source.width &&
        destination.height == source.height &&
        destination.textureType == source.textureType &&
        destination.arrayLength == source.arrayLength &&
        destination.mipmapLevelCount == copyLevelCount &&
        destination.pixelFormat == MTLPixelFormatDepth32Float;
    if (shapeMatches &&
        object->mtl_depth_compare_version == object->mtl_render_target_write_version) {
        return YES;
    }

    if (!shapeMatches) {
        mglSafeReleaseMetalObj(&object->mtl_depth_compare_data);
        object->mtl_depth_compare_version = 0u;

        MTLTextureDescriptor *descriptor =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                               width:source.width
                                                              height:source.height
                                                           mipmapped:copyLevelCount > 1u];
        descriptor.textureType = source.textureType;
        descriptor.arrayLength = source.arrayLength;
        descriptor.mipmapLevelCount = copyLevelCount;
        descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        descriptor.storageMode = MTLStorageModePrivate;
        destination = [_device newTextureWithDescriptor:descriptor];
        if (!destination) {
            return NO;
        }
        object->mtl_depth_compare_data = (void *)CFBridgingRetain(destination);
    }

    id<MTLRenderPipelineState> pipeline =
        [self scaledDepthBlitPipelineForPixelFormat:MTLPixelFormatDepth32Float];
    id<MTLSamplerState> sampler = [self scaledBlitSamplerForFilter:GL_NEAREST];
    if (!pipeline || !sampler ||
        ![self ensureWritableCommandBuffer:"depth_compare_copy_end_pass"]) {
        return NO;
    }

    id<MTLRenderCommandEncoder> encoder = nil;
    for (NSUInteger level = 0; level < copyLevelCount; level++) {
        NSUInteger levelWidth = mglMetalTextureLevelDimension(source.width, level);
        NSUInteger levelHeight = mglMetalTextureLevelDimension(source.height, level);
        NSUInteger sliceCount = source.textureType == MTLTextureType2DArray
            ? source.arrayLength : 1u;
        for (NSUInteger slice = 0; slice < sliceCount; slice++) {
            @autoreleasepool {
                id<MTLTexture> input = source;
                if (source.textureType == MTLTextureType2DArray || source.mipmapLevelCount > 1u) {
                    input = [source newTextureViewWithPixelFormat:source.pixelFormat
                                                      textureType:MTLTextureType2D
                                                           levels:NSMakeRange(level, 1u)
                                                           slices:NSMakeRange(slice, 1u)];
                }
                if (!input) {
                    if (encoder) [encoder endEncoding];
                    return NO;
                }

                MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
                pass.depthAttachment.texture = destination;
                pass.depthAttachment.level = level;
                pass.depthAttachment.slice = slice;
                pass.depthAttachment.loadAction = MTLLoadActionDontCare;
                pass.depthAttachment.storeAction = MTLStoreActionStore;
                encoder = mglProfileRender(_currentCommandBuffer, pass, __func__, __LINE__, ctx ? ctx->state.program_name : 0, ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0);
                if (!encoder) {
                    return NO;
                }

                /* The fullscreen depth draw writes the same values while
                 * mirroring rows, preserving compare-sampler texture format. */
                MGLScaledBlitParams params = {0};
                params.uvRect = (vector_float4){0.0f, 1.0f, 1.0f, 0.0f};
                [encoder setRenderPipelineState:pipeline];
                [encoder setDepthStencilState:[self clearRectDepthState]];
                [encoder setVertexBytes:&params length:sizeof(params) atIndex:0];
                [encoder setFragmentTexture:input atIndex:0];
                [encoder setFragmentSamplerState:sampler atIndex:0];
                [encoder setViewport:(MTLViewport){0.0, 0.0,
                    (double)levelWidth, (double)levelHeight, 0.0, 1.0}];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [encoder endEncoding];
                encoder = nil;
            }
        }
    }

    object->mtl_depth_compare_version = object->mtl_render_target_write_version;
    if (mglEnvFlagEnabled("MGL_CAPTURE_DEPTH_READ")) {
        static unsigned traceCount;
        if (traceCount++ < 16u) {
            NSLog(@"MGL DEPTH COMPARE COPY texture=%u version=%u format=%lu size=%lux%lu levels=%lu slices=%lu",
                  object->name, object->mtl_depth_compare_version,
                  (unsigned long)destination.pixelFormat,
                  (unsigned long)destination.width, (unsigned long)destination.height,
                  (unsigned long)destination.mipmapLevelCount, (unsigned long)destination.arrayLength);
        }
    }
    return YES;
}

/* Depth/stencil blit path for mtlBlitFramebuffer.
 * Handles GL_DEPTH_BUFFER_BIT / GL_STENCIL_BUFFER_BIT via Metal render-pass
 * resolve (MSAA), MTLBlitCommandEncoder (same-size), or scaled depth shader.
 * Returns the updated mask with completed depth/stencil bits cleared. */
- (GLbitfield)blitFramebufferDepthStencil:(GLMContext)glm_ctx
                                    srcX0:(GLint)srcX0 srcY0:(GLint)srcY0 srcX1:(GLint)srcX1 srcY1:(GLint)srcY1
                                    dstX0:(GLint)dstX0 dstY0:(GLint)dstY0 dstX1:(GLint)dstX1 dstY1:(GLint)dstY1
                                     mask:(GLbitfield)mask filter:(GLenum)filter
{
    GLbitfield depthStencilMask = mask & (GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT);
    if (depthStencilMask != 0u && glm_ctx->state.readbuffer && glm_ctx->state.framebuffer) {
        Framebuffer *depthReadFBO = glm_ctx->state.readbuffer;
        Framebuffer *depthDrawFBO = glm_ctx->state.framebuffer;
        FBOAttachment *depthReadAttachment =
            (depthStencilMask & GL_DEPTH_BUFFER_BIT) ? &depthReadFBO->depth : &depthReadFBO->stencil;
        FBOAttachment *depthDrawAttachment =
            (depthStencilMask & GL_DEPTH_BUFFER_BIT) ? &depthDrawFBO->depth : &depthDrawFBO->stencil;
        Texture *depthReadObject = [self framebufferAttachmentTexture:depthReadAttachment];
        Texture *depthDrawObject = [self framebufferAttachmentTexture:depthDrawAttachment];

        if (depthReadObject && depthDrawObject &&
            [self bindMTLTexture:depthReadObject] &&
            [self bindMTLTexture:depthDrawObject]) {
            id<MTLTexture> depthReadTexture = (__bridge id<MTLTexture>)depthReadObject->mtl_data;
            id<MTLTexture> depthDrawTexture = (__bridge id<MTLTexture>)depthDrawObject->mtl_data;
            MGLMetalAttachmentSubresource depthReadSubresource =
                mglMetalAttachmentSubresourceForAttachment(depthReadAttachment);
            MGLMetalAttachmentSubresource depthDrawSubresource =
                mglMetalAttachmentSubresourceForAttachment(depthDrawAttachment);
            GLint srcWidth = srcX1 - srcX0;
            GLint srcHeight = srcY1 - srcY0;
            GLint dstWidth = dstX1 - dstX0;
            GLint dstHeight = dstY1 - dstY0;

            if (depthReadTexture && depthDrawTexture &&
                srcWidth > 0 && srcHeight > 0 &&
                srcWidth == dstWidth && srcHeight == dstHeight &&
                depthReadTexture.pixelFormat == depthDrawTexture.pixelFormat &&
                depthReadTexture.sampleCount > 1u && depthDrawTexture.sampleCount <= 1u &&
                depthReadSubresource.level == 0u && depthDrawSubresource.level == 0u &&
                depthReadSubresource.depthPlane == 0u && depthDrawSubresource.depthPlane == 0u &&
                srcX0 == 0 && srcY0 == 0 && dstX0 == 0 && dstY0 == 0 &&
                (NSUInteger)srcWidth <= depthReadTexture.width &&
                (NSUInteger)srcHeight <= depthReadTexture.height &&
                (NSUInteger)dstWidth <= depthDrawTexture.width &&
                (NSUInteger)dstHeight <= depthDrawTexture.height) {
                [self endRenderEncoding];
                if ([self ensureWritableCommandBuffer:"mtlBlitFramebuffer.depthMsaaResolve"]) {
                    if (depthStencilMask & GL_DEPTH_BUFFER_BIT) {
                        [self mglApplyPendingFBODepthClearForReadback:depthReadFBO
                                                           attachment:depthReadAttachment
                                                           textureObj:depthReadObject
                                                           mtlTexture:depthReadTexture];
                    }

                    MTLRenderPassDescriptor *resolvePass = [MTLRenderPassDescriptor renderPassDescriptor];
                    BOOL resolvedAny = NO;
                    if (depthStencilMask & GL_DEPTH_BUFFER_BIT) {
                        resolvePass.depthAttachment.texture = depthReadTexture;
                        resolvePass.depthAttachment.slice = depthReadSubresource.slice;
                        resolvePass.depthAttachment.loadAction = MTLLoadActionLoad;
                        resolvePass.depthAttachment.storeAction = MTLStoreActionMultisampleResolve;
                        resolvePass.depthAttachment.resolveTexture = depthDrawTexture;
                        resolvePass.depthAttachment.resolveSlice = depthDrawSubresource.slice;
                        resolvePass.depthAttachment.depthResolveFilter = MTLMultisampleDepthResolveFilterSample0;
                        resolvedAny = YES;
                    }
                    if ((depthStencilMask & GL_STENCIL_BUFFER_BIT) &&
                        mglMetalPixelFormatIsPackedDepthStencil(depthReadTexture.pixelFormat)) {
                        resolvePass.stencilAttachment.texture = depthReadTexture;
                        resolvePass.stencilAttachment.slice = depthReadSubresource.slice;
                        resolvePass.stencilAttachment.loadAction = MTLLoadActionLoad;
                        resolvePass.stencilAttachment.storeAction = MTLStoreActionMultisampleResolve;
                        resolvePass.stencilAttachment.resolveTexture = depthDrawTexture;
                        resolvePass.stencilAttachment.resolveSlice = depthDrawSubresource.slice;
                        resolvePass.stencilAttachment.stencilResolveFilter = MTLMultisampleStencilResolveFilterSample0;
                        resolvedAny = YES;
                    }

                    if (resolvedAny) {
                        id<MTLRenderCommandEncoder> resolveEncoder =
                            mglProfileRender(_currentCommandBuffer, resolvePass, __func__, __LINE__, ctx ? ctx->state.program_name : 0, ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0);
                        if (resolveEncoder) {
                            [resolveEncoder endEncoding];
                            mglMarkTextureLevelRenderTargetWritten(depthDrawObject, depthDrawAttachment->level);
                            if (depthStencilMask & GL_DEPTH_BUFFER_BIT) {
                                mask &= ~GL_DEPTH_BUFFER_BIT;
                            }
                            if ((depthStencilMask & GL_STENCIL_BUFFER_BIT) &&
                                mglMetalPixelFormatIsPackedDepthStencil(depthReadTexture.pixelFormat)) {
                                mask &= ~GL_STENCIL_BUFFER_BIT;
                            }
                        }
                    }
                }
            }

            if (depthReadTexture && depthDrawTexture &&
                srcWidth > 0 && srcHeight > 0 &&
                depthReadTexture.pixelFormat == depthDrawTexture.pixelFormat &&
                depthReadTexture.sampleCount == 1u && depthDrawTexture.sampleCount == 1u) {
                BOOL depthIsScaled = (srcWidth != dstWidth) || (srcHeight != dstHeight);

                if (!depthIsScaled) {
                    /* Same-size depth blit via MTLBlitCommandEncoder */
                    GLint copyDstX0 = dstX0;
                    GLint copyDstY0 = dstY0;
                    GLint copyDstX1 = dstX1;
                    GLint copyDstY1 = dstY1;
                    if (glm_ctx->state.caps.scissor_test) {
                        GLint scissorX0 = glm_ctx->state.var.scissor_box[0];
                        GLint scissorY0 = glm_ctx->state.var.scissor_box[1];
                        GLint scissorX1 = scissorX0 + glm_ctx->state.var.scissor_box[2];
                        GLint scissorY1 = scissorY0 + glm_ctx->state.var.scissor_box[3];
                        copyDstX0 = MAX(copyDstX0, scissorX0);
                        copyDstY0 = MAX(copyDstY0, scissorY0);
                        copyDstX1 = MIN(copyDstX1, scissorX1);
                        copyDstY1 = MIN(copyDstY1, scissorY1);
                    }

                    GLint copyWidth = copyDstX1 - copyDstX0;
                    GLint copyHeight = copyDstY1 - copyDstY0;
                    GLint copySrcX = srcX0 + (copyDstX0 - dstX0);
                    GLint copySrcY = srcY0 + (copyDstY0 - dstY0);
                    if (copyWidth > 0 && copyHeight > 0 &&
                        copySrcX >= 0 && copySrcY >= 0 &&
                        copySrcX + copyWidth <= (GLint)depthReadTexture.width &&
                        copySrcY + copyHeight <= (GLint)depthReadTexture.height &&
                        copyDstX0 >= 0 && copyDstY0 >= 0 &&
                        copyDstX1 <= (GLint)depthDrawTexture.width &&
                        copyDstY1 <= (GLint)depthDrawTexture.height) {
                        [self endRenderEncoding];
                        if ([self ensureWritableCommandBuffer:"mtlBlitFramebuffer.depthStencil"]) {
                            if (depthStencilMask & GL_DEPTH_BUFFER_BIT) {
                                [self mglApplyPendingFBODepthClearForReadback:depthReadFBO
                                                                   attachment:depthReadAttachment
                                                                   textureObj:depthReadObject
                                                                   mtlTexture:depthReadTexture];
                                [self mglApplyPendingFBODepthClearForReadback:depthDrawFBO
                                                                   attachment:depthDrawAttachment
                                                                   textureObj:depthDrawObject
                                                                   mtlTexture:depthDrawTexture];
                            }
                            id<MTLBlitCommandEncoder> depthBlit = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
                            if (depthBlit) {
                                NSUInteger sourceMetalY =
                                    depthReadTexture.height - (NSUInteger)(copySrcY + copyHeight);
                                NSUInteger destinationMetalY =
                                    depthDrawTexture.height - (NSUInteger)(copyDstY0 + copyHeight);
                                [depthBlit copyFromTexture:depthReadTexture
                                             sourceSlice:depthReadSubresource.slice
                                             sourceLevel:depthReadSubresource.level
                                            sourceOrigin:MTLOriginMake((NSUInteger)copySrcX,
                                                                       sourceMetalY,
                                                                       depthReadSubresource.depthPlane)
                                              sourceSize:MTLSizeMake((NSUInteger)copyWidth,
                                                                     (NSUInteger)copyHeight,
                                                                     1u)
                                               toTexture:depthDrawTexture
                                        destinationSlice:depthDrawSubresource.slice
                                        destinationLevel:depthDrawSubresource.level
                                       destinationOrigin:MTLOriginMake((NSUInteger)copyDstX0,
                                                                       destinationMetalY,
                                                                       depthDrawSubresource.depthPlane)];
                                [depthBlit endEncoding];
                                mglMarkTextureLevelRenderTargetWritten(depthDrawObject, depthDrawAttachment->level);
                            }
                        }
                    }
                } else {
                    /* Scaled depth blit via render pass with depth-writing shader.
                     * Only GL_NEAREST is supported (GL_LINEAR for depth is not allowed
                     * by the GL spec; filter must be GL_NEAREST when depth/stencil is
                     * in the mask). */
                    if (filter == GL_NEAREST &&
                        depthReadSubresource.level == 0u &&
                        depthReadSubresource.slice == 0u &&
                        depthReadSubresource.depthPlane == 0u &&
                        depthReadTexture.textureType == MTLTextureType2D &&
                        depthDrawSubresource.level == 0u &&
                        depthDrawSubresource.slice == 0u &&
                        depthDrawSubresource.depthPlane == 0u &&
                        depthDrawTexture.textureType == MTLTextureType2D) {
                        /* Apply pending depth clears before the scaled blit so the
                         * source texture reflects any lazy glClear operations. */
                        if (depthStencilMask & GL_DEPTH_BUFFER_BIT) {
                            [self endRenderEncoding];
                            if ([self ensureWritableCommandBuffer:"mtlBlitFramebuffer.depthScaledClear"]) {
                                [self mglApplyPendingFBODepthClearForReadback:depthReadFBO
                                                                   attachment:depthReadAttachment
                                                                   textureObj:depthReadObject
                                                                   mtlTexture:depthReadTexture];
                                [self mglApplyPendingFBODepthClearForReadback:depthDrawFBO
                                                                   attachment:depthDrawAttachment
                                                                   textureObj:depthDrawObject
                                                                   mtlTexture:depthDrawTexture];
                            }
                        }

                        id<MTLRenderPipelineState> depthPipeline =
                            [self scaledDepthBlitPipelineForPixelFormat:depthDrawTexture.pixelFormat];
                        id<MTLSamplerState> sampler = [self scaledBlitSamplerForFilter:GL_NEAREST];
                        if (depthPipeline && sampler) {
                            [self endRenderEncoding];
                            if ([self ensureWritableCommandBuffer:"mtlBlitFramebuffer.depthScaled"]) {
                                MTLRenderPassDescriptor *scaledDepthPass =
                                    [MTLRenderPassDescriptor renderPassDescriptor];
                                scaledDepthPass.depthAttachment.texture = depthDrawTexture;
                                scaledDepthPass.depthAttachment.loadAction = MTLLoadActionLoad;
                                scaledDepthPass.depthAttachment.storeAction = MTLStoreActionStore;

                                /* For packed depth+stencil formats, also set the stencil
                                 * attachment to the same texture so Metal preserves the
                                 * stencil component during the render pass. */
                                BOOL isPackedDepthStencil =
                                    mglMetalPixelFormatIsPackedDepthStencil(depthDrawTexture.pixelFormat);
                                if (isPackedDepthStencil) {
                                    scaledDepthPass.stencilAttachment.texture = depthDrawTexture;
                                    scaledDepthPass.stencilAttachment.loadAction = MTLLoadActionLoad;
                                    scaledDepthPass.stencilAttachment.storeAction = MTLStoreActionStore;
                                }

                                id<MTLRenderCommandEncoder> depthEncoder =
                                    mglProfileRender(_currentCommandBuffer, scaledDepthPass, __func__, __LINE__, ctx ? ctx->state.program_name : 0, ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0);
                                if (depthEncoder) {
                                    [depthEncoder setRenderPipelineState:depthPipeline];
                                    [depthEncoder setDepthStencilState:[self clearRectDepthState]];

                                    /* Compute UVs for the source region in Metal's
                                     * texture coordinate space (Y-flipped). */
                                    NSUInteger srcTexW = depthReadTexture.width;
                                    NSUInteger srcTexH = depthReadTexture.height;
                                    float invSrcW = srcTexW ? (1.0f / (float)srcTexW) : 0.0f;
                                    float invSrcH = srcTexH ? (1.0f / (float)srcTexH) : 0.0f;
                                    float srcMinXf = (float)srcX0;
                                    float srcMaxXf = (float)srcX1;
                                    float srcMinYf = (float)srcY0;
                                    float srcMaxYf = (float)srcY1;
                                    float uvLeft = MAX(0.0f, MIN(1.0f, srcMinXf * invSrcW));
                                    float uvRight = MAX(0.0f, MIN(1.0f, srcMaxXf * invSrcW));
                                    /* Metal Y is top-down; GL Y is bottom-up.
                                     * uvTop maps to the top of the source region in
                                     * Metal space, which is (srcTexH - srcMaxY). */
                                    float uvTop = MAX(0.0f, MIN(1.0f, (float)((double)srcTexH - srcMaxYf) * invSrcH));
                                    float uvBottom = MAX(0.0f, MIN(1.0f, (float)((double)srcTexH - srcMinYf) * invSrcH));

                                    MGLScaledBlitParams params;
                                    params.uvRect = (vector_float4){
                                        uvLeft,
                                        uvTop,
                                        uvRight,
                                        uvBottom
                                    };
                                    params.forceOpaqueAlpha = 0.0f;
                                    params._padding = (vector_float3){0.0f, 0.0f, 0.0f};

                                    [depthEncoder setVertexBytes:&params length:sizeof(params) atIndex:0];
                                    [depthEncoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
                                    [depthEncoder setFragmentTexture:depthReadTexture atIndex:0];
                                    [depthEncoder setFragmentSamplerState:sampler atIndex:0];

                                    /* Set viewport to the destination region in
                                     * Metal's coordinate space (Y-flipped). */
                                    float dstMinXf = (float)dstX0;
                                    float dstMaxXf = (float)dstX1;
                                    float dstMinYf = (float)dstY0;
                                    float dstMaxYf = (float)dstY1;
                                    NSUInteger dstTexW = depthDrawTexture.width;
                                    NSUInteger dstTexH = depthDrawTexture.height;
                                    double dstMinXd = fmin(dstMinXf, dstMaxXf);
                                    double dstMaxXd = fmax(dstMinXf, dstMaxXf);
                                    double dstMinYd = fmin(dstMinYf, dstMaxYf);
                                    double dstMaxYd = fmax(dstMinYf, dstMaxYf);
                                    double dstWd = dstMaxXd - dstMinXd;
                                    double dstHd = dstMaxYd - dstMinYd;
                                    double scaledDstMetalY = (double)dstTexH - dstMaxYd;

                                    /* Scissor rect to limit writes to the
                                     * destination region. */
                                    NSInteger scissorX0 = (NSInteger)floor(dstMinXd + 0.00001);
                                    NSInteger scissorX1 = (NSInteger)ceil(dstMaxXd - 0.00001);
                                    NSInteger scissorY0 = (NSInteger)floor(scaledDstMetalY + 0.00001);
                                    NSInteger scissorY1 = (NSInteger)ceil(scaledDstMetalY + dstHd - 0.00001);
                                    scissorX0 = MAX((NSInteger)0, MIN(scissorX0, (NSInteger)dstTexW));
                                    scissorX1 = MAX((NSInteger)0, MIN(scissorX1, (NSInteger)dstTexW));
                                    scissorY0 = MAX((NSInteger)0, MIN(scissorY0, (NSInteger)dstTexH));
                                    scissorY1 = MAX((NSInteger)0, MIN(scissorY1, (NSInteger)dstTexH));
                                    if (glm_ctx && glm_ctx->state.caps.scissor_test) {
                                        NSInteger glScissorX0 = glm_ctx->state.var.scissor_box[0];
                                        NSInteger glScissorY0 = glm_ctx->state.var.scissor_box[1];
                                        NSInteger glScissorX1 = glScissorX0 + glm_ctx->state.var.scissor_box[2];
                                        NSInteger glScissorY1 = glScissorY0 + glm_ctx->state.var.scissor_box[3];
                                        NSInteger metalScissorY0 = (NSInteger)dstTexH - glScissorY1;
                                        NSInteger metalScissorY1 = (NSInteger)dstTexH - glScissorY0;
                                        scissorX0 = MAX(scissorX0, glScissorX0);
                                        scissorX1 = MIN(scissorX1, glScissorX1);
                                        scissorY0 = MAX(scissorY0, metalScissorY0);
                                        scissorY1 = MIN(scissorY1, metalScissorY1);
                                    }
                                    if (scissorX1 > scissorX0 && scissorY1 > scissorY0) {
                                        [depthEncoder setViewport:(MTLViewport){
                                            .originX = dstMinXd,
                                            .originY = scaledDstMetalY,
                                            .width = dstWd,
                                            .height = dstHd,
                                            .znear = 0.0,
                                            .zfar = 1.0
                                        }];
                                        [depthEncoder setScissorRect:(MTLScissorRect){
                                            .x = (NSUInteger)scissorX0,
                                            .y = (NSUInteger)scissorY0,
                                            .width = (NSUInteger)(scissorX1 - scissorX0),
                                            .height = (NSUInteger)(scissorY1 - scissorY0)
                                        }];
                                        [depthEncoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                                    }
                                    [depthEncoder endEncoding];
                                    mglMarkTextureLevelRenderTargetWritten(depthDrawObject, depthDrawAttachment->level);
                                }
                            }
                        } else {
                            static uint64_t s_scaledDepthBlitSkipCount = 0;
                            uint64_t hit = ++s_scaledDepthBlitSkipCount;
                            if (hit <= 32ull || (hit % 512ull) == 0ull) {
                                NSLog(@"MGL WARN: mtlBlitFramebuffer scaled depth blit unavailable pipeline=%p sampler=%p hit=%llu",
                                      depthPipeline, sampler, (unsigned long long)hit);
                            }
                        }
                    }
                }
            }
        }
    }
    return mask;
}

/* Resolve read/draw framebuffer attachments for mtlBlitFramebuffer.
 * Fills the MGLBlitColorState struct with source/destination textures,
 * attachments, and subresources.  Returns NO on early-exit (missing
 * attachment / texture); YES on success. */
- (BOOL)resolveBlitFramebufferAttachments:(GLMContext)glm_ctx
                                    srcX0:(GLint)srcX0 srcY0:(GLint)srcY0 srcX1:(GLint)srcX1 srcY1:(GLint)srcY1
                                    dstX0:(GLint)dstX0 dstY0:(GLint)dstY0 dstX1:(GLint)dstX1 dstY1:(GLint)dstY1
                                outState:(MGLBlitColorState *)st
                       outReadAttachment:(GLenum *)outReadAttachment
{
    Framebuffer * readfbo, * drawfbo;
    GLenum readAttachment, drawAttachment;
    FBOAttachment *readFBOAttachment = NULL;
    Texture *readTextureObject = NULL;
    FBOAttachment *drawFBOAttachment = NULL;
    Texture *drawTextureObject = NULL;
    MGLMetalAttachmentSubresource readSubresource = {0u, 0u, 0u};
    MGLMetalAttachmentSubresource drawSubresource = {0u, 0u, 0u};
    //int readtex, drawtex;

    readfbo = glm_ctx->state.readbuffer;
    drawfbo = glm_ctx->state.framebuffer;

    if (drawfbo == NULL) {
        NSUInteger requestedDrawableWidth = (NSUInteger)MAX(0, MAX(dstX0, dstX1));
        NSUInteger requestedDrawableHeight = (NSUInteger)MAX(0, MAX(dstY0, dstY1));
        BOOL resized = [self mglEnsureLayerDrawableSizeAtLeastWidth:requestedDrawableWidth
                                                              height:requestedDrawableHeight
                                                              reason:"blitFramebuffer.defaultDraw"];
        if (_deferDrawableAcquireEnabled) {
            if (resized) {
                /* mglEnsureLayerDrawableSizeAtLeastWidth has already synced the
                 * view and applied the larger requested size. Do not call the
                 * ordinary ensure helper here: it would sync back to view size. */
                _drawable = [_layer nextDrawable];
            } else if (!_drawable || !_drawable.texture) {
                if (![self ensureDrawableAvailableLocked:"blitFramebuffer.defaultDraw"]) {
                    return NO;
                }
            }
        } else if (resized) {
            _drawable = [_layer nextDrawable];
        }
    }

    /* The default read buffer is also a drawable-backed texture. This branch
     * matters when blitting from the default framebuffer into a user FBO. */
    if (readfbo == NULL && _deferDrawableAcquireEnabled &&
        (!_drawable || !_drawable.texture) &&
        ![self ensureDrawableAvailableLocked:"blitFramebuffer.defaultRead"]) {
        return NO;
    }

    id<MTLTexture> readtexid;

    if (readfbo==NULL) {
        if (!_drawable || !_drawable.texture) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer has no drawable source texture");
            return NO;
        }
        readtexid = _drawable.texture;
    } else {
        readAttachment = glm_ctx->state.read_buffer;
        if (readAttachment == GL_NONE) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer skipped color blit with GL_READ_BUFFER=GL_NONE");
            return NO;
        }
        if (!isColorAttachment(glm_ctx, readAttachment) &&
            readAttachment != GL_DEPTH_ATTACHMENT &&
            readAttachment != GL_STENCIL_ATTACHMENT &&
            readAttachment != GL_DEPTH_STENCIL_ATTACHMENT)
        {
            // OpenGL compatibility enums (e.g. GL_FRONT/GL_BACK) are not valid
            // FBO attachment enums. For user FBO blits, treat them as COLOR_ATTACHMENT0.
            readAttachment = GL_COLOR_ATTACHMENT0;
        }

        readFBOAttachment = getFBOAttachment(glm_ctx, readfbo, readAttachment);
        if (!readFBOAttachment) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer read attachment missing");
            return NO;
        }
        readSubresource = mglMetalAttachmentSubresourceForAttachment(readFBOAttachment);
        if (readFBOAttachment->textarget == GL_RENDERBUFFER)
        {
            readTextureObject = readFBOAttachment->buf.rbo->tex;
        }
        else
        {
            readTextureObject = readFBOAttachment->buf.tex;
        }
        if (!readTextureObject) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer read texture object missing");
            return NO;
        }
        if (!readTextureObject->mtl_data || readTextureObject->dirty_bits) {
            if (![self bindMTLTexture:readTextureObject]) {
                NSLog(@"MGL WARN: mtlBlitFramebuffer failed to bind read texture to Metal");
                return NO;
            }
        }
        readtexid = (__bridge id<MTLTexture>)(readTextureObject->mtl_data);
        if (!readtexid) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer read MTL texture missing");
            return NO;
        }
    }


    id<MTLTexture> drawtexid;
    if (drawfbo==NULL) {
        if (!_drawable || !_drawable.texture) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer has no drawable destination texture");
            return NO;
        }
        drawtexid = _drawable.texture;
    } else {
        drawAttachment = glm_ctx->state.draw_buffer;
        if (drawAttachment == GL_NONE) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer skipped color blit with GL_DRAW_BUFFER=GL_NONE");
            return NO;
        }
        if (!isColorAttachment(glm_ctx, drawAttachment) &&
            drawAttachment != GL_DEPTH_ATTACHMENT &&
            drawAttachment != GL_STENCIL_ATTACHMENT &&
            drawAttachment != GL_DEPTH_STENCIL_ATTACHMENT)
        {
            drawAttachment = GL_COLOR_ATTACHMENT0;
        }

        drawFBOAttachment = getFBOAttachment(glm_ctx, drawfbo, drawAttachment);
        if (!drawFBOAttachment) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer draw attachment missing");
            return NO;
        }
        drawSubresource = mglMetalAttachmentSubresourceForAttachment(drawFBOAttachment);
        if (drawFBOAttachment->textarget == GL_RENDERBUFFER)
        {
            drawTextureObject = drawFBOAttachment->buf.rbo->tex;
        }
        else
        {
            drawTextureObject = drawFBOAttachment->buf.tex;
        }
        if (!drawTextureObject) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer draw texture object missing");
            return NO;
        }
        drawTextureObject->is_render_target = true;
        if (!drawTextureObject->mtl_data || drawTextureObject->dirty_bits) {
            if (![self bindMTLTexture:drawTextureObject]) {
                NSLog(@"MGL WARN: mtlBlitFramebuffer failed to bind draw texture to Metal");
                return NO;
            }
        }
        drawtexid = (__bridge id<MTLTexture>)(drawTextureObject->mtl_data);
        if (!drawtexid) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer draw MTL texture missing");
            return NO;
        }
    }

    st->readfbo = readfbo;
    st->drawfbo = drawfbo;
    st->readFBOAttachment = readFBOAttachment;
    st->drawFBOAttachment = drawFBOAttachment;
    st->readTextureObject = readTextureObject;
    st->drawTextureObject = drawTextureObject;
    st->readSubresource = readSubresource;
    st->drawSubresource = drawSubresource;
    st->readtexid = readtexid;
    st->drawtexid = drawtexid;
    *outReadAttachment = readAttachment;
    return YES;
}

/* Multisample resolve for mtlBlitFramebuffer color blit.
 * When the source is multisample and the destination is single-sample,
 * resolves the source to a temporary single-sample texture.
 * Updates *readtexidPtr / *readSubresourcePtr to the resolved texture.
 * Returns NO on failure (caller should return); YES on success. */
- (BOOL)blitFramebufferResolveMsaaSource:(id<MTLTexture> *)readtexidPtr
                                drawtexid:(id<MTLTexture>)drawtexid
                        readSubresource:(MGLMetalAttachmentSubresource *)readSubresourcePtr
                                  srcTexW:(NSUInteger)srcTexW srcTexH:(NSUInteger)srcTexH
                       readTextureObject:(Texture *)readTextureObject
                       outDidMsaaResolve:(BOOL *)outDidMsaaResolve
{
    id<MTLTexture> readtexid = *readtexidPtr;
    MGLMetalAttachmentSubresource readSubresource = *readSubresourcePtr;
    BOOL didMsaaResolve = NO;
    if (readtexid.sampleCount > 1u &&
        drawtexid.sampleCount <= 1u &&
        !mglMetalPixelFormatIsIntegerColor(readtexid.pixelFormat)) {
        MTLTextureDescriptor *resolveDesc = [[MTLTextureDescriptor alloc] init];
        resolveDesc.textureType = MTLTextureType2D;
        resolveDesc.pixelFormat = readtexid.pixelFormat;
        resolveDesc.width = srcTexW;
        resolveDesc.height = srcTexH;
        resolveDesc.mipmapLevelCount = 1;
        resolveDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> resolveTex = [_device newTextureWithDescriptor:resolveDesc];
        if (!resolveTex) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer failed to create MSAA resolve texture srcSamples=%lu",
                  (unsigned long)readtexid.sampleCount);
            return NO;
        }

        MTLRenderPassDescriptor *resolvePass = [MTLRenderPassDescriptor renderPassDescriptor];
        resolvePass.colorAttachments[0].texture = readtexid;
        resolvePass.colorAttachments[0].slice = readSubresource.slice;
        resolvePass.colorAttachments[0].level = readSubresource.level;
        resolvePass.colorAttachments[0].loadAction = MTLLoadActionLoad;
        resolvePass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
        resolvePass.colorAttachments[0].resolveTexture = resolveTex;
        resolvePass.colorAttachments[0].resolveSlice = 0;
        resolvePass.colorAttachments[0].resolveLevel = 0;

        id<MTLRenderCommandEncoder> resolveEncoder =
            mglProfileRender(_currentCommandBuffer, resolvePass, __func__, __LINE__, ctx ? ctx->state.program_name : 0, ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0);
        [resolveEncoder endEncoding];

        /* Synchronize the resolved texture so the subsequent blit/shader can
         * read it on a tile-based Apple GPU without stale tile memory. */
        id<MTLBlitCommandEncoder> syncBlit = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
        if (syncBlit) {
            [syncBlit synchronizeTexture:resolveTex slice:0 level:0];
            [syncBlit endEncoding];
        }

        static uint64_t s_msaaResolveLogCount = 0;
        uint64_t msaaHit = ++s_msaaResolveLogCount;
        if (msaaHit <= 8ull || (msaaHit % 256ull) == 0ull) {
            MGLTraceNSLog(@"MGL TRACE blitFramebuffer.msaaResolve hit=%llu srcSamples=%lu srcTex=%lux%lu srcObj=%u",
                  (unsigned long long)msaaHit,
                  (unsigned long)readtexid.sampleCount,
                  (unsigned long)srcTexW, (unsigned long)srcTexH,
                  readTextureObject ? (unsigned)readTextureObject->name : 0u);
        }

        /* Replace the source with the resolved single-sample texture. The
         * resolved texture has the same dimensions, so srcTexW/srcTexH remain
         * valid. Reset the subresource to {0,0,0} (fresh 2D texture). */
        readtexid = resolveTex;
        readSubresource.level = 0u;
        readSubresource.slice = 0u;
        readSubresource.depthPlane = 0u;
        didMsaaResolve = YES;
    }
    *readtexidPtr = readtexid;
    *readSubresourcePtr = readSubresource;
    *outDidMsaaResolve = didMsaaResolve;
    return YES;
}

/* Integer-color blit paths for mtlBlitFramebuffer.
 * Handles MSAA-resolve and direct-blit for integer pixel formats via
 * resolveIntegerMultisampleTexture: or MTLBlitCommandEncoder.
 * Returns YES if a path was taken (caller should return). */
- (BOOL)blitFramebufferIntegerColorWithState:(MGLBlitColorState *)st
{
    id<MTLTexture> readtexid = st->readtexid;
    id<MTLTexture> drawtexid = st->drawtexid;
    MGLMetalAttachmentSubresource readSubresource = st->readSubresource;
    MGLMetalAttachmentSubresource drawSubresource = st->drawSubresource;
    NSInteger copyW = st->copyW;
    NSInteger copyH = st->copyH;
    NSInteger copySrcX = st->copySrcX;
    NSInteger srcMetalY = st->srcMetalY;
    NSInteger copyDstX = st->copyDstX;
    NSInteger dstMetalY = st->dstMetalY;
    NSUInteger srcTexW = st->srcTexW;
    NSUInteger srcTexH = st->srcTexH;
    NSUInteger dstTexW = st->dstTexW;
    NSUInteger dstTexH = st->dstTexH;
    Texture *readTextureObject = st->readTextureObject;
    Texture *drawTextureObject = st->drawTextureObject;
    FBOAttachment *drawFBOAttachment = st->drawFBOAttachment;
    BOOL blitNeedsFlip = st->blitNeedsFlip;
    double srcW = st->srcW;
    double srcH = st->srcH;
    double dstW = st->dstW;
    double dstH = st->dstH;
    if (readtexid.sampleCount > 1u &&
        drawtexid.sampleCount <= 1u &&
        mglMetalPixelFormatIsIntegerColor(readtexid.pixelFormat)) {
        if (copyW <= 0 || copyH <= 0 ||
            copySrcX < 0 || srcMetalY < 0 || copyDstX < 0 || dstMetalY < 0 ||
            copySrcX + copyW > (NSInteger)srcTexW ||
            srcMetalY + copyH > (NSInteger)srcTexH ||
            copyDstX + copyW > (NSInteger)dstTexW ||
            dstMetalY + copyH > (NSInteger)dstTexH) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer integer MSAA resolve invalid src=(%ld,%ld %ldx%ld) dst=(%ld,%ld) srcTex=%lux%lu dstTex=%lux%lu",
                  (long)copySrcX, (long)srcMetalY, (long)copyW, (long)copyH,
                  (long)copyDstX, (long)dstMetalY,
                  (unsigned long)srcTexW,
                  (unsigned long)srcTexH,
                  (unsigned long)dstTexW,
                  (unsigned long)dstTexH);
            return YES;
        }

        BOOL resolvedInteger =
            [self resolveIntegerMultisampleTexture:readtexid
                                         toTexture:drawtexid
                                         srcOrigin:MTLOriginMake((NSUInteger)copySrcX,
                                                                 (NSUInteger)srcMetalY,
                                                                 readSubresource.depthPlane)
                                         dstOrigin:MTLOriginMake((NSUInteger)copyDstX,
                                                                 (NSUInteger)dstMetalY,
                                                                 drawSubresource.depthPlane)
                                              size:MTLSizeMake((NSUInteger)copyW,
                                                               (NSUInteger)copyH,
                                                               1u)
                                            reason:"blitFramebuffer.integerMsaa"];
        if (!resolvedInteger) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer integer MSAA resolve failed fmt=%lu",
                  (unsigned long)readtexid.pixelFormat);
            return YES;
        }
        if (drawTextureObject && drawFBOAttachment) {
            mglMarkTextureLevelRenderTargetWritten(drawTextureObject, drawFBOAttachment->level);
        }
        return YES;
    }

    if (readtexid.sampleCount <= 1u &&
        drawtexid.sampleCount <= 1u &&
        readtexid.pixelFormat == drawtexid.pixelFormat &&
        mglMetalPixelFormatIsIntegerColor(readtexid.pixelFormat) &&
        !blitNeedsFlip &&
        mglNearlyEqual(srcW, dstW) &&
        mglNearlyEqual(srcH, dstH)) {
        if (copyW <= 0 || copyH <= 0 ||
            copySrcX < 0 || srcMetalY < 0 || copyDstX < 0 || dstMetalY < 0 ||
            copySrcX + copyW > (NSInteger)srcTexW ||
            srcMetalY + copyH > (NSInteger)srcTexH ||
            copyDstX + copyW > (NSInteger)dstTexW ||
            dstMetalY + copyH > (NSInteger)dstTexH) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer integer direct blit invalid src=(%ld,%ld %ldx%ld) dst=(%ld,%ld) srcTex=%lux%lu dstTex=%lux%lu",
                  (long)copySrcX, (long)srcMetalY, (long)copyW, (long)copyH,
                  (long)copyDstX, (long)dstMetalY,
                  (unsigned long)srcTexW,
                  (unsigned long)srcTexH,
                  (unsigned long)dstTexW,
                  (unsigned long)dstTexH);
            return YES;
        }

        id<MTLBlitCommandEncoder> integerBlit = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
        if (!integerBlit) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer failed to create integer direct blit encoder");
            return YES;
        }
        if (readTextureObject && readTextureObject->is_render_target) {
            [integerBlit synchronizeTexture:readtexid
                                      slice:readSubresource.slice
                                      level:readSubresource.level];
        }
        [integerBlit copyFromTexture:readtexid
                         sourceSlice:readSubresource.slice
                         sourceLevel:readSubresource.level
                        sourceOrigin:MTLOriginMake((NSUInteger)copySrcX,
                                                   (NSUInteger)srcMetalY,
                                                   readSubresource.depthPlane)
                          sourceSize:MTLSizeMake((NSUInteger)copyW,
                                                 (NSUInteger)copyH,
                                                 1u)
                           toTexture:drawtexid
                    destinationSlice:drawSubresource.slice
                    destinationLevel:drawSubresource.level
                   destinationOrigin:MTLOriginMake((NSUInteger)copyDstX,
                                                  (NSUInteger)dstMetalY,
                                                  drawSubresource.depthPlane)];
        [integerBlit endEncoding];
        if (drawTextureObject && drawFBOAttachment) {
            mglMarkTextureLevelRenderTargetWritten(drawTextureObject, drawFBOAttachment->level);
        }
        return YES;
    }
    return NO;
}

/* Scaled / format-converted / Y-flipped color blit for mtlBlitFramebuffer.
 * Uses a render pass with a scaled-blit shader pipeline.
 * Returns YES if the scaled blit was performed (caller should return). */
- (BOOL)blitFramebufferScaledColorWithState:(MGLBlitColorState *)st
{
    GLMContext glm_ctx = st->glm_ctx;
    Framebuffer *drawfbo = st->drawfbo;
    GLenum filter = st->filter;
    FBOAttachment *drawFBOAttachment = st->drawFBOAttachment;
    Texture *drawTextureObject = st->drawTextureObject;
    MGLMetalAttachmentSubresource readSubresource = st->readSubresource;
    MGLMetalAttachmentSubresource drawSubresource = st->drawSubresource;
    id<MTLTexture> readtexid = st->readtexid;
    id<MTLTexture> drawtexid = st->drawtexid;
    NSUInteger srcTexW = st->srcTexW;
    NSUInteger srcTexH = st->srcTexH;
    NSUInteger dstTexW = st->dstTexW;
    NSUInteger dstTexH = st->dstTexH;
    BOOL srcXForward = st->srcXForward;
    BOOL srcYForward = st->srcYForward;
    BOOL dstXForward = st->dstXForward;
    BOOL dstYForward = st->dstYForward;
    double srcMinX = st->srcMinX;
    double srcMaxX = st->srcMaxX;
    double srcMinY = st->srcMinY;
    double srcMaxY = st->srcMaxY;
    double dstMinX = st->dstMinX;
    double dstMaxX = st->dstMaxX;
    double dstMinY = st->dstMinY;
    double dstMaxY = st->dstMaxY;
    double srcW = st->srcW;
    double srcH = st->srcH;
    double dstW = st->dstW;
    double dstH = st->dstH;
    double scaledDstMetalY = st->scaledDstMetalY;
    BOOL needsScaledBlit = st->needsScaledBlit;
    if (needsScaledBlit) {
        if (readtexid == drawtexid) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer scaled self-blit unsupported texture=%p, skipping", readtexid);
            return YES;
        }
        if (readSubresource.level != 0u ||
            readSubresource.slice != 0u ||
            readSubresource.depthPlane != 0u ||
            readtexid.textureType != MTLTextureType2D) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer scaled source subresource/type unsupported level=%lu slice=%lu depth=%lu type=%lu, skipping",
                  (unsigned long)readSubresource.level,
                  (unsigned long)readSubresource.slice,
                  (unsigned long)readSubresource.depthPlane,
                  (unsigned long)readtexid.textureType);
            return YES;
        }

        id<MTLRenderPipelineState> pipeline = [self scaledBlitPipelineForPixelFormat:drawtexid.pixelFormat];
        id<MTLSamplerState> sampler = [self scaledBlitSamplerForFilter:filter];
        if (!pipeline || !sampler) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer scaled path unavailable pipeline=%p sampler=%p", pipeline, sampler);
            return YES;
        }

        float invSrcW = srcTexW ? (1.0f / (float)srcTexW) : 0.0f;
        float invSrcH = srcTexH ? (1.0f / (float)srcTexH) : 0.0f;
        float uvLeft = MAX(0.0f, MIN(1.0f, (float)srcMinX * invSrcW));
        float uvRight = MAX(0.0f, MIN(1.0f, (float)srcMaxX * invSrcW));
        float uvTop = MAX(0.0f, MIN(1.0f, (float)((double)srcTexH - srcMaxY) * invSrcH));
        float uvBottom = MAX(0.0f, MIN(1.0f, (float)((double)srcTexH - srcMinY) * invSrcH));
        if (srcXForward != dstXForward) {
            float tmp = uvLeft;
            uvLeft = uvRight;
            uvRight = tmp;
        }
        if (srcYForward != dstYForward) {
            float tmp = uvTop;
            uvTop = uvBottom;
            uvBottom = tmp;
        }
        MGLScaledBlitParams params;
        params.uvRect = (vector_float4){
            uvLeft,
            uvTop,
            uvRight,
            uvBottom
        };
        params.forceOpaqueAlpha = (drawfbo == NULL && drawtexid == (_drawable ? _drawable.texture : nil)) ? 1.0f : 0.0f;
        params._padding = (vector_float3){0.0f, 0.0f, 0.0f};

        MTLRenderPassDescriptor *scaledPass = [MTLRenderPassDescriptor renderPassDescriptor];
        scaledPass.colorAttachments[0].texture = drawtexid;
        scaledPass.colorAttachments[0].level = drawSubresource.level;
        scaledPass.colorAttachments[0].slice = drawSubresource.slice;
        scaledPass.colorAttachments[0].depthPlane = drawSubresource.depthPlane;
        scaledPass.colorAttachments[0].loadAction = MTLLoadActionLoad;
        scaledPass.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> encoder = mglProfileRender(_currentCommandBuffer, scaledPass, __func__, __LINE__, ctx ? ctx->state.program_name : 0, ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0);
        if (!encoder) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer failed to create scaled render encoder");
            return YES;
        }

        [encoder setRenderPipelineState:pipeline];
        [encoder setVertexBytes:&params length:sizeof(params) atIndex:0];
        [encoder setFragmentBytes:&params length:sizeof(params) atIndex:0];
        [encoder setFragmentTexture:readtexid atIndex:0];
        [encoder setFragmentSamplerState:sampler atIndex:0];

        double scaledDstMetalBottom = scaledDstMetalY + dstH;
        NSInteger scissorX0 = (NSInteger)floor(dstMinX + 0.00001);
        NSInteger scissorX1 = (NSInteger)ceil(dstMaxX - 0.00001);
        NSInteger scissorY0 = (NSInteger)floor(scaledDstMetalY + 0.00001);
        NSInteger scissorY1 = (NSInteger)ceil(scaledDstMetalBottom - 0.00001);
        scissorX0 = MAX((NSInteger)0, MIN(scissorX0, (NSInteger)dstTexW));
        scissorX1 = MAX((NSInteger)0, MIN(scissorX1, (NSInteger)dstTexW));
        scissorY0 = MAX((NSInteger)0, MIN(scissorY0, (NSInteger)dstTexH));
        scissorY1 = MAX((NSInteger)0, MIN(scissorY1, (NSInteger)dstTexH));
        if (glm_ctx && glm_ctx->state.caps.scissor_test) {
            NSInteger glScissorX0 = glm_ctx->state.var.scissor_box[0];
            NSInteger glScissorY0 = glm_ctx->state.var.scissor_box[1];
            NSInteger glScissorX1 = glScissorX0 + glm_ctx->state.var.scissor_box[2];
            NSInteger glScissorY1 = glScissorY0 + glm_ctx->state.var.scissor_box[3];
            NSInteger metalScissorY0 = (NSInteger)dstTexH - glScissorY1;
            NSInteger metalScissorY1 = (NSInteger)dstTexH - glScissorY0;
            scissorX0 = MAX(scissorX0, glScissorX0);
            scissorX1 = MIN(scissorX1, glScissorX1);
            scissorY0 = MAX(scissorY0, metalScissorY0);
            scissorY1 = MIN(scissorY1, metalScissorY1);
        }
        if (scissorX1 <= scissorX0 || scissorY1 <= scissorY0) {
            [encoder endEncoding];
            NSLog(@"MGL WARN: mtlBlitFramebuffer scaled scissor is empty after clipping, skipping draw");
            return YES;
        }

        [encoder setViewport:(MTLViewport){
            .originX = dstMinX,
            .originY = scaledDstMetalY,
            .width = dstW,
            .height = dstH,
            .znear = 0.0,
            .zfar = 1.0
        }];
        [encoder setScissorRect:(MTLScissorRect){
            .x = (NSUInteger)scissorX0,
            .y = (NSUInteger)scissorY0,
            .width = (NSUInteger)(scissorX1 - scissorX0),
            .height = (NSUInteger)(scissorY1 - scissorY0)
        }];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [encoder endEncoding];
        if (drawfbo == NULL) {
            _defaultDrawableWrittenSinceLastSwap = YES;
        }
        if (drawTextureObject && drawFBOAttachment) {
            mglMarkTextureLevelRenderTargetWritten(drawTextureObject, drawFBOAttachment->level);
        }
        return YES;
    }
    return NO;
}

/* Direct MTLBlitCommandEncoder color copy for mtlBlitFramebuffer.
 * Same-size, same-format, no-flip blit via copyFromTexture:toTexture:. */
- (void)blitFramebufferDirectColorCopyWithState:(MGLBlitColorState *)st
{
    Framebuffer *drawfbo = st->drawfbo;
    FBOAttachment *drawFBOAttachment = st->drawFBOAttachment;
    Texture *readTextureObject = st->readTextureObject;
    Texture *drawTextureObject = st->drawTextureObject;
    MGLMetalAttachmentSubresource readSubresource = st->readSubresource;
    MGLMetalAttachmentSubresource drawSubresource = st->drawSubresource;
    id<MTLTexture> readtexid = st->readtexid;
    id<MTLTexture> drawtexid = st->drawtexid;
    NSUInteger srcTexW = st->srcTexW;
    NSUInteger srcTexH = st->srcTexH;
    NSUInteger dstTexW = st->dstTexW;
    NSUInteger dstTexH = st->dstTexH;
    NSInteger copyW = st->copyW;
    NSInteger copyH = st->copyH;
    NSInteger copySrcX = st->copySrcX;
    NSInteger copySrcY = st->copySrcY;
    NSInteger copyDstX = st->copyDstX;
    NSInteger copyDstY = st->copyDstY;
    NSInteger srcMetalY = st->srcMetalY;
    NSInteger dstMetalY = st->dstMetalY;
    // start blit encoder
    id<MTLBlitCommandEncoder> blitCommandEncoder;
    blitCommandEncoder = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
    if (!blitCommandEncoder) {
        NSLog(@"MGL WARN: mtlBlitFramebuffer failed to create blit encoder");
        return;
    }
    if (copyW <= 0 || copyH <= 0 ||
        copySrcX < 0 || copySrcY < 0 || copyDstX < 0 || copyDstY < 0 ||
        srcMetalY < 0 || dstMetalY < 0 ||
        copySrcX + copyW > (NSInteger)srcTexW ||
        copySrcY + copyH > (NSInteger)srcTexH ||
        copyDstX + copyW > (NSInteger)dstTexW ||
        copyDstY + copyH > (NSInteger)dstTexH) {
        [blitCommandEncoder endEncoding];
        NSLog(@"MGL WARN: mtlBlitFramebuffer direct copy invalid after clipping src=(%ld,%ld %ldx%ld) dst=(%ld,%ld) srcTex=%lux%lu dstTex=%lux%lu",
              (long)copySrcX, (long)copySrcY, (long)copyW, (long)copyH,
              (long)copyDstX, (long)copyDstY,
              (unsigned long)srcTexW, (unsigned long)srcTexH,
              (unsigned long)dstTexW, (unsigned long)dstTexH);
        return;
    }

    // If the source is a render target, ensure all GPU writes are visible
    // before the blit encoder reads it.  Without this synchronizeTexture
    // call, a tile-based Apple GPU may read stale tile memory when the
    // texture was recently written by a preceding render pass.
    if (readTextureObject && readTextureObject->is_render_target) {
        [blitCommandEncoder synchronizeTexture:readtexid
                                         slice:readSubresource.slice
                                         level:readSubresource.level];
    }

    [blitCommandEncoder
        copyFromTexture:readtexid sourceSlice:readSubresource.slice sourceLevel:readSubresource.level
           sourceOrigin:MTLOriginMake((NSUInteger)copySrcX, (NSUInteger)srcMetalY, readSubresource.depthPlane)
             sourceSize:MTLSizeMake((NSUInteger)copyW, (NSUInteger)copyH, 1u)
              toTexture:drawtexid destinationSlice:drawSubresource.slice destinationLevel:drawSubresource.level
      destinationOrigin:MTLOriginMake((NSUInteger)copyDstX, (NSUInteger)dstMetalY, drawSubresource.depthPlane)];
    [blitCommandEncoder endEncoding];
    if (drawfbo == NULL) {
        _defaultDrawableWrittenSinceLastSwap = YES;
    }
    if (drawTextureObject && drawFBOAttachment) {
        mglMarkTextureLevelRenderTargetWritten(drawTextureObject, drawFBOAttachment->level);
    }
}

-(void)mtlBlitFramebuffer:(GLMContext)glm_ctx srcX0:(GLint)srcX0 srcY0:(GLint)srcY0 srcX1:(GLint)srcX1 srcY1:(GLint)srcY1 dstX0:(GLint)dstX0 dstY0:(GLint)dstY0 dstX1:(GLint)dstX1 dstY1:(GLint)dstY1 mask:(GLbitfield)mask filter:(GLenum)filter
{
    if (!glm_ctx || ((uintptr_t)glm_ctx < 0x1000)) {
        NSLog(@"MGL ERROR: mtlBlitFramebuffer called with invalid glm_ctx=%p", glm_ctx);
        return;
    }

    if (srcX1 == srcX0 || srcY1 == srcY0 || dstX1 == dstX0 || dstY1 == dstY0) {
        NSLog(@"MGL WARN: mtlBlitFramebuffer ignored empty rect src=(%d,%d)-(%d,%d) dst=(%d,%d)-(%d,%d)",
              srcX0, srcY0, srcX1, srcY1,
              dstX0, dstY0, dstX1, dstY1);
        return;
    }

    ctx = glm_ctx;

    mask = [self blitFramebufferDepthStencil:glm_ctx
                                       srcX0:srcX0 srcY0:srcY0 srcX1:srcX1 srcY1:srcY1
                                       dstX0:dstX0 dstY0:dstY0 dstX1:dstX1 dstY1:dstY1
                                         mask:mask filter:filter];

    if ((mask & GL_COLOR_BUFFER_BIT) == 0u) {
        if ((mask & (GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT)) != 0u) {
            static uint64_t s_depthStencilOnlyBlitWarnCount = 0;
            uint64_t hit = ++s_depthStencilOnlyBlitWarnCount;
            if (hit <= 32ull || (hit % 512ull) == 0ull) {
                NSLog(@"MGL WARN: mtlBlitFramebuffer depth/stencil-only blit is not implemented; skipping mask=0x%x hit=%llu",
                      mask,
                      (unsigned long long)hit);
            }
        }
        return;
    }

    if ((mask & (GL_DEPTH_BUFFER_BIT | GL_STENCIL_BUFFER_BIT)) != 0u) {
        static uint64_t s_depthStencilBlitWarnCount = 0;
        uint64_t hit = ++s_depthStencilBlitWarnCount;
        if (hit <= 32ull || (hit % 512ull) == 0ull) {
            NSLog(@"MGL WARN: mtlBlitFramebuffer only copies color; depth/stencil bits in mask=0x%x ignored hit=%llu",
                  mask,
                  (unsigned long long)hit);
        }
    }

    // Keep renderer ivar state consistent with the call site context.
    ctx = glm_ctx;

    MGLBlitColorState st;
    memset(&st, 0, sizeof(st));
    st.glm_ctx = glm_ctx;
    st.filter = filter;
    GLenum readAttachment = GL_NONE;
    if (![self resolveBlitFramebufferAttachments:glm_ctx
                                            srcX0:srcX0 srcY0:srcY0 srcX1:srcX1 srcY1:srcY1
                                            dstX0:dstX0 dstY0:dstY0 dstX1:dstX1 dstY1:dstY1
                                        outState:&st
                               outReadAttachment:&readAttachment]) {
        return;
    }
    Framebuffer *readfbo = st.readfbo;
    Framebuffer *drawfbo = st.drawfbo;
    FBOAttachment *readFBOAttachment = st.readFBOAttachment;
    Texture *readTextureObject = st.readTextureObject;
    FBOAttachment *drawFBOAttachment = st.drawFBOAttachment;
    Texture *drawTextureObject = st.drawTextureObject;
    MGLMetalAttachmentSubresource readSubresource = st.readSubresource;
    MGLMetalAttachmentSubresource drawSubresource = st.drawSubresource;
    id<MTLTexture> readtexid = st.readtexid;
    id<MTLTexture> drawtexid = st.drawtexid;

    // end encoding on current render encoder
    [self endRenderEncoding];

    if (![self ensureWritableCommandBuffer:"mtlBlitFramebuffer"]) {
        NSLog(@"MGL WARN: mtlBlitFramebuffer could not obtain writable command buffer");
        return;
    }

    if (readfbo &&
        readFBOAttachment &&
        readTextureObject &&
        readtexid &&
        isColorAttachment(glm_ctx, readAttachment) &&
        (readFBOAttachment->clear_bitmask & GL_COLOR_BUFFER_BIT)) {
        MTLRenderPassDescriptor *clearPass = [MTLRenderPassDescriptor renderPassDescriptor];
        clearPass.colorAttachments[0].texture = readtexid;
        clearPass.colorAttachments[0].level = readSubresource.level;
        clearPass.colorAttachments[0].slice = readSubresource.slice;
        clearPass.colorAttachments[0].depthPlane = readSubresource.depthPlane;
        clearPass.colorAttachments[0].loadAction = MTLLoadActionClear;
        clearPass.colorAttachments[0].storeAction = MTLStoreActionStore;
        clearPass.colorAttachments[0].clearColor =
            MTLClearColorMake(readFBOAttachment->clear_color[0],
                              readFBOAttachment->clear_color[1],
                              readFBOAttachment->clear_color[2],
                              readFBOAttachment->clear_color[3]);

        id<MTLRenderCommandEncoder> clearEncoder = mglProfileRender(_currentCommandBuffer, clearPass, __func__, __LINE__, ctx ? ctx->state.program_name : 0, ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0);
        if (clearEncoder) {
            [clearEncoder endEncoding];
            readFBOAttachment->clear_bitmask &= ~GL_COLOR_BUFFER_BIT;
            mglMarkTextureLevelRenderTargetWritten(readTextureObject, readFBOAttachment->level);
            MGLTraceNSLog(@"MGL TRACE blitFramebuffer.appliedPendingReadClear fbo=%u attachment=0x%x tex=%u rgba=(%.3f,%.3f,%.3f,%.3f)",
                  (unsigned)readfbo->name,
                  (unsigned)readAttachment,
                  (unsigned)readTextureObject->name,
                  readFBOAttachment->clear_color[0],
                  readFBOAttachment->clear_color[1],
                  readFBOAttachment->clear_color[2],
                  readFBOAttachment->clear_color[3]);
        } else {
            NSLog(@"MGL WARN: mtlBlitFramebuffer failed to apply pending read clear fbo=%u attachment=0x%x",
                  (unsigned)readfbo->name,
                  (unsigned)readAttachment);
        }
    }

    // Validate and clamp blit coordinates to avoid Metal validation aborts
    if (!readtexid || !drawtexid) {
        NSLog(@"MGL WARN: mtlBlitFramebuffer missing source/destination Metal textures");
        return;
    }

    // Read back the source of the final framebuffer blit alongside the
    // drawable capture, so a frozen source can be distinguished from a bad copy.
    static uint64_t s_captureDefaultBlit = 0;
    static uint64_t s_captureSwapFrameTarget = 0;
    static dispatch_once_t s_captureSwapFrameTargetOnce;
    BOOL captureSwapSourceThisCall = NO;
    BOOL logDefaultBlitThisCall = NO;
    if (getenv("MGL_CAPTURE_SWAP_FRAMES") && drawfbo == NULL) {
        uint64_t captureCall = ++s_captureDefaultBlit;
        dispatch_once(&s_captureSwapFrameTargetOnce, ^{
            const char *targetText = getenv("MGL_CAPTURE_SWAP_FRAME");
            if (targetText && targetText[0] != '-') {
                char *end = NULL;
                errno = 0;
                unsigned long long parsed = strtoull(targetText, &end, 10);
                if (errno == 0 && end != targetText && *end == '\0' && parsed > 0ull) {
                    s_captureSwapFrameTarget = (uint64_t)parsed;
                }
            }
        });

        if (s_captureSwapFrameTarget > 0ull) {
            captureSwapSourceThisCall = (captureCall == s_captureSwapFrameTarget);
            logDefaultBlitThisCall = captureSwapSourceThisCall;
        } else {
            captureSwapSourceThisCall = (captureCall % 300ull) == 0ull && captureCall <= 9000ull;
            logDefaultBlitThisCall = captureCall <= 5ull || (captureCall <= 9000ull && captureCall % 300ull <= 2ull);
        }
    }
    if (captureSwapSourceThisCall &&
        readtexid.pixelFormat == MTLPixelFormatRGBA8Unorm && readSubresource.level == 0 &&
        readtexid.textureType == MTLTextureType2D) {
        NSUInteger captureWidth = readtexid.width;
        NSUInteger captureHeight = readtexid.height;
        NSUInteger captureRowBytes = (captureWidth * 4u + 255u) & ~255u;
        id<MTLBuffer> captureBuffer = [_device newBufferWithLength:captureRowBytes * captureHeight
                                                           options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> captureEncoder = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
        [captureEncoder copyFromTexture:readtexid sourceSlice:readSubresource.slice
                             sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                              sourceSize:MTLSizeMake(captureWidth, captureHeight, 1)
                                toBuffer:captureBuffer destinationOffset:0
                       destinationBytesPerRow:captureRowBytes
                     destinationBytesPerImage:captureRowBytes * captureHeight];
        [captureEncoder endEncoding];
        uint64_t captureCall = s_captureDefaultBlit;
        [_currentCommandBuffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
            if (cb.status != MTLCommandBufferStatusCompleted) return;
            NSString *path = [NSString stringWithFormat:@"/Volumes/HDData/Development/mgl-diagnostics/mgl-blit-source-%llu-%lux%lu.rgba",
                              (unsigned long long)captureCall,
                              (unsigned long)captureWidth, (unsigned long)captureHeight];
            FILE *file = fopen(path.fileSystemRepresentation, "wb");
            if (!file) return;
            const uint8_t *bytes = captureBuffer.contents;
            for (NSUInteger row = 0; row < captureHeight; row++) {
                fwrite(bytes + row * captureRowBytes, 1, captureWidth * 4u, file);
            }
            fclose(file);
            NSLog(@"MGL captured blit source call=%llu path=%@", (unsigned long long)captureCall, path);
        }];
    }
    if (logDefaultBlitThisCall) {
        NSLog(@"MGL default blit call=%llu self=%p drawable=%p source=%p destination=%p commandBuffer=%p",
              (unsigned long long)s_captureDefaultBlit, self, _drawable,
              readtexid, drawtexid, _currentCommandBuffer);
    }

    BOOL needsFormatConversionBlit = NO;
    if (readtexid.pixelFormat != drawtexid.pixelFormat) {
        BOOL rgbaBgraPair =
            ((readtexid.pixelFormat == MTLPixelFormatRGBA8Unorm && drawtexid.pixelFormat == MTLPixelFormatBGRA8Unorm) ||
             (readtexid.pixelFormat == MTLPixelFormatBGRA8Unorm && drawtexid.pixelFormat == MTLPixelFormatRGBA8Unorm));

        if (rgbaBgraPair) {
            needsFormatConversionBlit = YES;
            static uint64_t s_rgbaBgraBlitLogCount = 0;
            uint64_t hit = ++s_rgbaBgraBlitLogCount;
            if (hit <= 8ull || (hit % 512ull) == 0ull) {
                NSLog(@"MGL INFO: mtlBlitFramebuffer using shader conversion for RGBA/BGRA pair (src=%lu dst=%lu hit=%llu)",
                      (unsigned long)readtexid.pixelFormat,
                      (unsigned long)drawtexid.pixelFormat,
                      (unsigned long long)hit);
            }
        } else {
            NSLog(@"MGL WARN: mtlBlitFramebuffer pixel format mismatch (src=%lu dst=%lu), skipping blit",
                  (unsigned long)readtexid.pixelFormat, (unsigned long)drawtexid.pixelFormat);
            return;
        }
    }

    // When the source texture is a render target and its sampled copy isn't
    // current, force the blit through the render-pass (scaled) path to ensure
    // proper Metal synchronization.  On tile-based Apple GPUs a
    // MTLBlitCommandEncoder may read stale tile memory if the render target
    // was recently written by a preceding render pass, leading to intermittent
    // GUI icon / entity rendering errors.
    BOOL needsRenderTargetSyncBlit = NO;
    if (readTextureObject &&
        readTextureObject->is_render_target &&
        readTextureObject->mtl_render_target_write_version > 0u) {
        if (readTextureObject->mtl_gl_sampled_write_version !=
            readTextureObject->mtl_render_target_write_version) {
            needsRenderTargetSyncBlit = YES;
            static uint64_t s_rtSyncBlitLogCount = 0;
            uint64_t hit = ++s_rtSyncBlitLogCount;
            if (hit <= 32ull || (hit % 256ull) == 0ull) {
                NSLog(@"MGL RT-SYNC-BLIT read-tex=%u rtVer=%u sampledVer=%u size=%lux%lu hit=%llu",
                      (unsigned)readTextureObject->name,
                      (unsigned)readTextureObject->mtl_render_target_write_version,
                      (unsigned)readTextureObject->mtl_gl_sampled_write_version,
                      (unsigned long)readtexid.width,
                      (unsigned long)readtexid.height,
                      (unsigned long long)hit);
            }
        }
    }

    if (readSubresource.level >= readtexid.mipmapLevelCount ||
        drawSubresource.level >= drawtexid.mipmapLevelCount) {
        NSLog(@"MGL WARN: mtlBlitFramebuffer invalid mip level read=%lu/%lu draw=%lu/%lu, skipping",
              (unsigned long)readSubresource.level,
              (unsigned long)readtexid.mipmapLevelCount,
              (unsigned long)drawSubresource.level,
              (unsigned long)drawtexid.mipmapLevelCount);
        return;
    }

    NSUInteger srcTexW = mglMetalTextureLevelDimension(readtexid.width, readSubresource.level);
    NSUInteger srcTexH = mglMetalTextureLevelDimension(readtexid.height, readSubresource.level);
    NSUInteger dstTexW = mglMetalTextureLevelDimension(drawtexid.width, drawSubresource.level);
    NSUInteger dstTexH = mglMetalTextureLevelDimension(drawtexid.height, drawSubresource.level);

    /* Multisample resolve: Metal's copyFromTexture and shader sampling cannot
     * directly read from a multisample texture. When the source is multisample
     * and the destination is single-sample, resolve the source to a temporary
     * single-sample texture first, then continue the blit with the resolved
     * texture as the source. This implements the GL spec's multisample→single-
     * sample blit path (glBlitFramebuffer from an MSAA FBO to a non-MSAA FBO). */
    BOOL didMsaaResolve = NO;
    if (![self blitFramebufferResolveMsaaSource:&readtexid
                                        drawtexid:drawtexid
                                readSubresource:&readSubresource
                                          srcTexW:srcTexW srcTexH:srcTexH
                               readTextureObject:readTextureObject
                               outDidMsaaResolve:&didMsaaResolve]) {
        return;
    }

    MGLBlitAxis axisX = { (double)srcX0, (double)srcX1, (double)dstX0, (double)dstX1 };
    MGLBlitAxis axisY = { (double)srcY0, (double)srcY1, (double)dstY0, (double)dstY1 };
    if (!mglClipBlitAxis(&axisX, (double)srcTexW, (double)dstTexW) ||
        !mglClipBlitAxis(&axisY, (double)srcTexH, (double)dstTexH)) {
        NSLog(@"MGL WARN: mtlBlitFramebuffer clipped region is empty srcTex=%lux%lu dstTex=%lux%lu req src=(%d,%d)-(%d,%d) dst=(%d,%d)-(%d,%d)",
              (unsigned long)srcTexW,
              (unsigned long)srcTexH,
              (unsigned long)dstTexW,
              (unsigned long)dstTexH,
              srcX0, srcY0, srcX1, srcY1,
              dstX0, dstY0, dstX1, dstY1);
        return;
    }

    BOOL srcXForward = axisX.src1 >= axisX.src0;
    BOOL srcYForward = axisY.src1 >= axisY.src0;
    BOOL dstXForward = axisX.dst1 >= axisX.dst0;
    BOOL dstYForward = axisY.dst1 >= axisY.dst0;
    BOOL blitNeedsFlip = (srcXForward != dstXForward) || (srcYForward != dstYForward);

    double srcMinX = fmin(axisX.src0, axisX.src1);
    double srcMaxX = fmax(axisX.src0, axisX.src1);
    double srcMinY = fmin(axisY.src0, axisY.src1);
    double srcMaxY = fmax(axisY.src0, axisY.src1);
    double dstMinX = fmin(axisX.dst0, axisX.dst1);
    double dstMaxX = fmax(axisX.dst0, axisX.dst1);
    double dstMinY = fmin(axisY.dst0, axisY.dst1);
    double dstMaxY = fmax(axisY.dst0, axisY.dst1);
    double srcW = fabs(axisX.src1 - axisX.src0);
    double srcH = fabs(axisY.src1 - axisY.src0);
    double dstW = fabs(axisX.dst1 - axisX.dst0);
    double dstH = fabs(axisY.dst1 - axisY.dst0);

    if (srcW <= 0.0 || srcH <= 0.0 || dstW <= 0.0 || dstH <= 0.0) {
        NSLog(@"MGL WARN: mtlBlitFramebuffer empty clipped region src=%.3fx%.3f dst=%.3fx%.3f, skipping",
              srcW, srcH, dstW, dstH);
        return;
    }

    BOOL needsScaledBlit =
        (needsFormatConversionBlit ||
         needsRenderTargetSyncBlit ||
         (glm_ctx && glm_ctx->state.caps.scissor_test) ||
         blitNeedsFlip ||
         !mglNearlyEqual(srcW, dstW) ||
         !mglNearlyEqual(srcH, dstH));

    NSInteger copySrcX = (NSInteger)floor(srcMinX + 0.00001);
    NSInteger copySrcY = (NSInteger)floor(srcMinY + 0.00001);
    NSInteger copyDstX = (NSInteger)floor(dstMinX + 0.00001);
    NSInteger copyDstY = (NSInteger)floor(dstMinY + 0.00001);
    NSInteger copyW = (NSInteger)ceil(srcMaxX - 0.00001) - copySrcX;
    NSInteger copyH = (NSInteger)ceil(srcMaxY - 0.00001) - copySrcY;
    NSInteger srcMetalY = (NSInteger)srcTexH - (copySrcY + copyH);
    NSInteger dstMetalY = (NSInteger)dstTexH - (copyDstY + copyH);

    double scaledDstMetalY = (double)dstTexH - dstMaxY;

    static uint64_t s_blitDiagCount = 0;
    uint64_t blitDiag = ++s_blitDiagCount;
    BOOL traceBlitToFile = mglTraceLogIsEnabled() && mglEnvFlagEnabled("MGL_TRACE_BLIT");
    BOOL traceBlit = (kMGLSwapPresentDiagnostics || traceBlitToFile) &&
        (blitDiag <= 24ull || (blitDiag % 120ull) == 0ull || needsScaledBlit);
    if (traceBlit) {
        const char *fmt =
            "MGL TRACE blitFramebuffer call=%llu readFBO=%p drawFBO=%p mask=0x%x filter=0x%x "
            "srcReq=(%d,%d)-(%d,%d) dstReq=(%d,%d)-(%d,%d) "
            "copy srcGL=(%.3f,%.3f %.3fx%.3f) dstGL=(%.3f,%.3f %.3fx%.3f) srcMTL=(%ld,%ld) dstMTL=(%ld,%ld) scaled=%d flip=%d "
            "srcObj=%u dstObj=%u srcRT=%d dstRT=%d srcAuth=0x%x dstAuth=0x%x srcRtVer=%u dstRtVer=%u srcCopyVer=%u dstCopyVer=%u "
            "srcTex=%p fmt=%lu %lux%lu dstTex=%p fmt=%lu %lux%lu drawBuf=0x%x readBuf=0x%x";
        if (traceBlitToFile) {
            mglTraceLog(fmt,
                        (unsigned long long)blitDiag,
                        readfbo,
                        drawfbo,
                        mask,
                        (unsigned)filter,
                        srcX0, srcY0, srcX1, srcY1,
                        dstX0, dstY0, dstX1, dstY1,
                        srcMinX, srcMinY, srcW, srcH,
                        dstMinX, dstMinY, dstW, dstH,
                        (long)copySrcX, (long)srcMetalY,
                        (long)copyDstX, (long)dstMetalY,
                        needsScaledBlit ? 1 : 0,
                        blitNeedsFlip ? 1 : 0,
                        readTextureObject ? (unsigned)readTextureObject->name : 0u,
                        drawTextureObject ? (unsigned)drawTextureObject->name : 0u,
                        (readTextureObject && readTextureObject->is_render_target) ? 1 : 0,
                        (drawTextureObject && drawTextureObject->is_render_target) ? 1 : 0,
                        readTextureObject ? (unsigned)readTextureObject->mtl_render_yflip_authority : 0u,
                        drawTextureObject ? (unsigned)drawTextureObject->mtl_render_yflip_authority : 0u,
                        readTextureObject ? (unsigned)readTextureObject->mtl_render_target_write_version : 0u,
                        drawTextureObject ? (unsigned)drawTextureObject->mtl_render_target_write_version : 0u,
                        readTextureObject ? (unsigned)readTextureObject->mtl_gl_sampled_write_version : 0u,
                        drawTextureObject ? (unsigned)drawTextureObject->mtl_gl_sampled_write_version : 0u,
                        readtexid,
                        (unsigned long)readtexid.pixelFormat,
                        (unsigned long)srcTexW,
                        (unsigned long)srcTexH,
                        drawtexid,
                        (unsigned long)drawtexid.pixelFormat,
                        (unsigned long)dstTexW,
                        (unsigned long)dstTexH,
                        (unsigned)(glm_ctx ? glm_ctx->state.draw_buffer : 0u),
                        (unsigned)(glm_ctx ? glm_ctx->state.read_buffer : 0u));
        } else {
            MGLTraceNSLog(@"MGL TRACE blitFramebuffer call=%llu readFBO=%p drawFBO=%p mask=0x%x filter=0x%x "
                  "srcReq=(%d,%d)-(%d,%d) dstReq=(%d,%d)-(%d,%d) "
                  "copy srcGL=(%.3f,%.3f %.3fx%.3f) dstGL=(%.3f,%.3f %.3fx%.3f) srcMTL=(%ld,%ld) dstMTL=(%ld,%ld) scaled=%d flip=%d "
                  "srcObj=%u dstObj=%u srcRT=%d dstRT=%d srcAuth=0x%x dstAuth=0x%x srcRtVer=%u dstRtVer=%u srcCopyVer=%u dstCopyVer=%u "
                  "srcTex=%p fmt=%lu %lux%lu dstTex=%p fmt=%lu %lux%lu drawBuf=0x%x readBuf=0x%x",
                  (unsigned long long)blitDiag,
                  readfbo,
                  drawfbo,
                  mask,
                  (unsigned)filter,
                  srcX0, srcY0, srcX1, srcY1,
                  dstX0, dstY0, dstX1, dstY1,
                  srcMinX, srcMinY, srcW, srcH,
                  dstMinX, dstMinY, dstW, dstH,
                  (long)copySrcX, (long)srcMetalY,
                  (long)copyDstX, (long)dstMetalY,
                  needsScaledBlit ? 1 : 0,
                  blitNeedsFlip ? 1 : 0,
                  readTextureObject ? (unsigned)readTextureObject->name : 0u,
                  drawTextureObject ? (unsigned)drawTextureObject->name : 0u,
                  (readTextureObject && readTextureObject->is_render_target) ? 1 : 0,
                  (drawTextureObject && drawTextureObject->is_render_target) ? 1 : 0,
                  readTextureObject ? (unsigned)readTextureObject->mtl_render_yflip_authority : 0u,
                  drawTextureObject ? (unsigned)drawTextureObject->mtl_render_yflip_authority : 0u,
                  readTextureObject ? (unsigned)readTextureObject->mtl_render_target_write_version : 0u,
                  drawTextureObject ? (unsigned)drawTextureObject->mtl_render_target_write_version : 0u,
                  readTextureObject ? (unsigned)readTextureObject->mtl_gl_sampled_write_version : 0u,
                  drawTextureObject ? (unsigned)drawTextureObject->mtl_gl_sampled_write_version : 0u,
                  readtexid,
                  (unsigned long)readtexid.pixelFormat,
                  (unsigned long)srcTexW,
                  (unsigned long)srcTexH,
                  drawtexid,
                  (unsigned long)drawtexid.pixelFormat,
                  (unsigned long)dstTexW,
                  (unsigned long)dstTexH,
                  (unsigned)(glm_ctx ? glm_ctx->state.draw_buffer : 0u),
                  (unsigned)(glm_ctx ? glm_ctx->state.read_buffer : 0u));
        }
    }

    /* Fill shared state for color blit helpers. */
    st.glm_ctx = glm_ctx;
    st.readfbo = readfbo;
    st.drawfbo = drawfbo;
    st.filter = filter;
    st.readFBOAttachment = readFBOAttachment;
    st.drawFBOAttachment = drawFBOAttachment;
    st.readTextureObject = readTextureObject;
    st.drawTextureObject = drawTextureObject;
    st.readSubresource = readSubresource;
    st.drawSubresource = drawSubresource;
    st.readtexid = readtexid;
    st.drawtexid = drawtexid;
    st.srcTexW = srcTexW;
    st.srcTexH = srcTexH;
    st.dstTexW = dstTexW;
    st.dstTexH = dstTexH;
    st.needsFormatConversionBlit = needsFormatConversionBlit;
    st.needsRenderTargetSyncBlit = needsRenderTargetSyncBlit;
    st.didMsaaResolve = didMsaaResolve;
    st.blitNeedsFlip = blitNeedsFlip;
    st.needsScaledBlit = needsScaledBlit;
    st.srcXForward = srcXForward;
    st.srcYForward = srcYForward;
    st.dstXForward = dstXForward;
    st.dstYForward = dstYForward;
    st.srcMinX = srcMinX;
    st.srcMaxX = srcMaxX;
    st.srcMinY = srcMinY;
    st.srcMaxY = srcMaxY;
    st.dstMinX = dstMinX;
    st.dstMaxX = dstMaxX;
    st.dstMinY = dstMinY;
    st.dstMaxY = dstMaxY;
    st.srcW = srcW;
    st.srcH = srcH;
    st.dstW = dstW;
    st.dstH = dstH;
    st.copySrcX = copySrcX;
    st.copySrcY = copySrcY;
    st.copyDstX = copyDstX;
    st.copyDstY = copyDstY;
    st.copyW = copyW;
    st.copyH = copyH;
    st.srcMetalY = srcMetalY;
    st.dstMetalY = dstMetalY;
    st.scaledDstMetalY = scaledDstMetalY;

    if ([self blitFramebufferIntegerColorWithState:&st]) {
        return;
    }

    if ([self blitFramebufferScaledColorWithState:&st]) {
        return;
    }

    [self blitFramebufferDirectColorCopyWithState:&st];
}


/* Copy from a matching framebuffer attachment through the Metal queue.
 * Return NO when the caller needs the BGRA8 readback and conversion path. */
-(BOOL)mtlCopyTexSubImageViaTextureBlit:(GLMContext)glm_ctx
                                    tex:(Texture *)tex
                           destTexture:(id<MTLTexture>)destTexture
                                  slice:(NSUInteger)slice
                                 level:(NSUInteger)level
                               xoffset:(NSInteger)xoffset
                               yoffset:(NSInteger)yoffset
                                    x:(NSInteger)x
                                    y:(NSInteger)y
                                width:(NSUInteger)width
                               height:(NSUInteger)height
{
    if (!glm_ctx || !tex || !destTexture || width == 0u || height == 0u) {
        return NO;
    }

    MTLPixelFormat destFormat = destTexture.pixelFormat;
    BOOL destIsDepth = mglMetalPixelFormatIsDepthOrStencil(destFormat);

    /* Resolve the source framebuffer attachment. For depth destinations we
     * read from the depth attachment; for color destinations we read from
     * the current read buffer's color attachment. */
    Framebuffer *fbo = glm_ctx->state.readbuffer;
    if (!fbo) {
        /* Default framebuffer: not supported via this path. */
        return NO;
    }

    FBOAttachment *srcAttachment = NULL;
    if (destIsDepth) {
        srcAttachment = &fbo->depth;
    } else {
        GLenum readBuffer = glm_ctx->state.read_buffer;
        if (readBuffer < GL_COLOR_ATTACHMENT0 ||
            readBuffer >= GL_COLOR_ATTACHMENT0 + MAX_COLOR_ATTACHMENTS) {
            return NO;
        }
        GLuint attachmentIndex = (GLuint)(readBuffer - GL_COLOR_ATTACHMENT0);
        if (((fbo->color_attachment_bitfield >> attachmentIndex) & 1u) == 0u) {
            return NO;
        }
        srcAttachment = &fbo->color_attachments[attachmentIndex];
    }

    Texture *srcTexObj = [self framebufferAttachmentTexture:srcAttachment];
    if (!srcTexObj) {
        return NO;
    }
    srcTexObj->is_render_target = true;
    if (![self bindMTLTexture:srcTexObj] || !srcTexObj->mtl_data) {
        return NO;
    }
    id<MTLTexture> srcTexture = (__bridge id<MTLTexture>)(srcTexObj->mtl_data);
    if (!srcTexture) {
        return NO;
    }

    BOOL colorGPU = destFormat == MTLPixelFormatRGBA8Unorm || destFormat == MTLPixelFormatBGRA8Unorm;
    if (srcTexture.pixelFormat != destFormat ||
        (colorGPU && (srcTexture == destTexture || srcTexture.sampleCount != 1u ||
         destTexture.sampleCount != 1u || srcTexture.textureType != MTLTextureType2D ||
         destTexture.textureType != MTLTextureType2D || srcTexObj->params.swizzled ||
         tex->params.swizzled))) return NO;

    if ([srcTexture isFramebufferOnly]) {
        return NO;
    }

    if (level >= destTexture.mipmapLevelCount) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_VALUE);
        return YES; /* Consumed the call; report an error. */
    }

    NSUInteger destinationSlices = destTexture.arrayLength;
    if (destTexture.textureType == MTLTextureTypeCube) destinationSlices = 6u;
    if (destTexture.textureType == MTLTextureTypeCubeArray) destinationSlices *= 6u;
    if (destTexture.textureType == MTLTextureType3D) {
        destinationSlices = mglMetalTextureLevelDimension(destTexture.depth, level);
    }
    if (slice >= destinationSlices) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_VALUE);
        return YES;
    }

    NSUInteger destLevelWidth = mglMetalTextureLevelDimension(destTexture.width, level);
    NSUInteger destLevelHeight = mglMetalTextureLevelDimension(destTexture.height, level);
    if ((NSUInteger)xoffset > destLevelWidth ||
        (NSUInteger)yoffset > destLevelHeight ||
        width > destLevelWidth - (NSUInteger)xoffset ||
        height > destLevelHeight - (NSUInteger)yoffset) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_VALUE);
        return YES;
    }

    MGLMetalAttachmentSubresource srcSubresource =
        mglMetalAttachmentSubresourceForAttachment(srcAttachment);

    /* GL rows increase from the bottom. Uploaded textures keep that order,
     * while ordinary framebuffer writes use Metal's top-origin order. Preserve
     * the destination's existing orientation for partial updates. */
    NSUInteger srcLevelWidth = mglMetalTextureLevelDimension(srcTexture.width, srcSubresource.level);
    NSUInteger srcLevelHeight = mglMetalTextureLevelDimension(srcTexture.height, srcSubresource.level);
    if (x < 0 || y < 0 || (NSUInteger)x > srcLevelWidth ||
        (NSUInteger)y > srcLevelHeight || width > srcLevelWidth - (NSUInteger)x ||
        height > srcLevelHeight - (NSUInteger)y) {
        /* Pixels outside the read framebuffer are undefined in GL. Leave the
         * generic readback path to handle clipping rather than issuing an
         * out-of-bounds Metal copy. */
        return NO;
    }
    /* End any active render encoder so the blit encoder can run. */
    [self endRenderEncoding];
    if (![self ensureWritableCommandBuffer:"mtlCopyTexSubImageViaTextureBlit"]) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return YES;
    }

    /* Apply any pending FBO clear so the source texture has authoritative
     * data before the blit reads from it. */
    if (destIsDepth) {
        [self mglApplyPendingFBODepthClearForReadback:fbo
                                            attachment:srcAttachment
                                            textureObj:srcTexObj
                                            mtlTexture:srcTexture];
    } else {
        GLenum readBuffer = glm_ctx->state.read_buffer;
        [self mglApplyPendingFBOColorClearForReadback:fbo
                                            attachment:srcAttachment
                                            textureObj:srcTexObj
                                            mtlTexture:srcTexture
                                       attachmentEnum:readBuffer];
    }

    BOOL sourceBottomOrigin = mglRTWriteAuthorityIsCurrentAndUsesOriginal(srcTexObj);
    BOOL destinationBottomOrigin = !tex->is_render_target ||
        mglRTWriteAuthorityIsCurrentAndUsesOriginal(tex);
    NSUInteger srcY = sourceBottomOrigin ? (NSUInteger)y :
        srcLevelHeight - ((NSUInteger)y + height);
    NSUInteger dstY = destinationBottomOrigin ? (NSUInteger)yoffset :
        destLevelHeight - ((NSUInteger)yoffset + height);
    BOOL reverseRows = sourceBottomOrigin != destinationBottomOrigin;

    /* The linear color fast path uses a single rectangular Metal copy.
     * Its source rows must match the readback path's top-origin convention. */
    if (colorGPU && (reverseRows || sourceBottomOrigin)) return NO;

    /* Depth32 can reverse rows in one render pass, without a staging texture.
     * Packed and integer formats use exact row blits to retain every bit. */
    BOOL copied = NO;
    if (reverseRows && destFormat == MTLPixelFormatDepth32Float &&
        srcTexture.textureType == MTLTextureType2D &&
        destTexture.textureType == MTLTextureType2D &&
        srcTexture.sampleCount == 1u && destTexture.sampleCount == 1u &&
        srcSubresource.level == 0u && level == 0u && srcTexture != destTexture) {
        id<MTLRenderPipelineState> pipeline = [self scaledDepthBlitPipelineForPixelFormat:destFormat];
        id<MTLSamplerState> sampler = [self scaledBlitSamplerForFilter:GL_NEAREST];
        if (pipeline && sampler) {
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.depthAttachment.texture = destTexture;
            pass.depthAttachment.loadAction = MTLLoadActionLoad;
            pass.depthAttachment.storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> encoder = mglProfileRender(_currentCommandBuffer, pass, __func__, __LINE__, ctx ? ctx->state.program_name : 0, ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0);
            if (encoder) {
                MGLScaledBlitParams params = {0};
                params.uvRect = (vector_float4){
                    (float)x / srcLevelWidth,
                    (float)(srcY + height) / srcLevelHeight,
                    (float)(x + width) / srcLevelWidth,
                    (float)srcY / srcLevelHeight
                };
                [encoder setRenderPipelineState:pipeline];
                [encoder setDepthStencilState:[self clearRectDepthState]];
                [encoder setVertexBytes:&params length:sizeof(params) atIndex:0];
                [encoder setFragmentTexture:srcTexture atIndex:0];
                [encoder setFragmentSamplerState:sampler atIndex:0];
                [encoder setViewport:(MTLViewport){(double)xoffset, (double)dstY,
                    (double)width, (double)height, 0.0, 1.0}];
                [encoder setScissorRect:(MTLScissorRect){(NSUInteger)xoffset, dstY, width, height}];
                [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [encoder endEncoding];
                copied = YES;
            }
        }
    }

    if (!copied) {
        id<MTLBlitCommandEncoder> blitEncoder = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
        if (!blitEncoder) {
            mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
            return YES;
        }
        BOOL blitEnded = NO;
        @try {
            NSUInteger rows = reverseRows ? height : 1u;
            for (NSUInteger row = 0u; row < rows; row++) {
                [blitEncoder copyFromTexture:srcTexture
                    sourceSlice:srcSubresource.slice sourceLevel:srcSubresource.level
                    sourceOrigin:MTLOriginMake((NSUInteger)x, srcY + (reverseRows ? height - 1u - row : 0u), srcSubresource.depthPlane)
                    sourceSize:MTLSizeMake(width, reverseRows ? 1u : height, 1u)
                    toTexture:destTexture destinationSlice:destTexture.textureType == MTLTextureType3D ? 0u : slice
                    destinationLevel:level
                    destinationOrigin:MTLOriginMake((NSUInteger)xoffset, dstY + row,
                        destTexture.textureType == MTLTextureType3D ? slice : 0u)];
            }
            [blitEncoder endEncoding];
            blitEnded = YES;
        } @catch (NSException *exception) {
            if (!blitEnded) {
                @try { [blitEncoder endEncoding]; } @catch (NSException *endException) { }
            }
            mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
            return YES;
        }
    }

    mglMarkTextureLevelMetalFilled(tex, (GLuint)level, 0);
    tex->mtl_render_yflip_authority = (tex->mtl_render_target_write_version << 1) |
        (destinationBottomOrigin ? 1u : 0u);
    tex->dirty_bits &= ~(DIRTY_TEXTURE_DATA | DIRTY_TEXTURE_LEVEL);
    glm_ctx->state.dirty_bits |= DIRTY_TEX | DIRTY_TEX_BINDING;
    if (colorGPU && mglBufferSyncAuditFrame()) {
        fprintf(stderr, "MGL COPY TEX gpu size=%lux%lu\n",
                (unsigned long)width, (unsigned long)height);
    }
    return YES;
}

-(void)mtlCopyTexSubImage:(GLMContext)glm_ctx
                      tex:(Texture *)tex
                    slice:(NSUInteger)slice
            mipmapLevel:(NSUInteger)level
                  xoffset:(NSInteger)xoffset
                  yoffset:(NSInteger)yoffset
                        x:(NSInteger)x
                        y:(NSInteger)y
                    width:(NSUInteger)width
                   height:(NSUInteger)height
{
    ctx = glm_ctx;

    if (!tex || width == 0u || height == 0u) {
        return;
    }
    if ((NSInteger)level < 0 || xoffset < 0 || yoffset < 0) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_VALUE);
        return;
    }

    /* Bind the destination texture so we can inspect its Metal pixel format. */
    if (!tex->mtl_data && ![self bindMTLTexture:tex]) {
        NSLog(@"MGL ERROR: mtlCopyTexSubImage failed to bind destination texture %u", tex->name);
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return;
    }
    id<MTLTexture> destTexture = tex->mtl_data ? (__bridge id<MTLTexture>)(tex->mtl_data) : nil;
    if (!destTexture) {
        NSLog(@"MGL ERROR: mtlCopyTexSubImage destination texture %u has no Metal texture", tex->name);
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return;
    }

    /* Copy compatible FBO attachments without a synchronous readback. Other
     * formats and the default framebuffer use the conversion path below. */
    BOOL destIsPlainBGRA8 =
        (destTexture.pixelFormat == MTLPixelFormatBGRA8Unorm ||
         destTexture.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB ||
         destTexture.pixelFormat == MTLPixelFormatRGBA8Unorm ||
         destTexture.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB);
    BOOL destIsLinearRGBA8 = destTexture.pixelFormat == MTLPixelFormatRGBA8Unorm ||
        destTexture.pixelFormat == MTLPixelFormatBGRA8Unorm;
    if (!destIsPlainBGRA8 ||
        (destIsLinearRGBA8 && !mglEnvFlagEnabled("MGL_DISABLE_GPU_COLOR_COPY_TEX_SUB_IMAGE"))) {
        BOOL blitted = [self mtlCopyTexSubImageViaTextureBlit:glm_ctx
                                                          tex:tex
                                                  destTexture:destTexture
                                                        slice:slice
                                                          level:level
                                                       xoffset:xoffset
                                                       yoffset:yoffset
                                                            x:x
                                                            y:y
                                                        width:width
                                                       height:height];
        if (blitted) {
            return;
        }
        /* Fall through to the BGRA8 path if the blit was not applicable. */
    }
    if (mglBufferSyncAuditFrame()) {
        fprintf(stderr, "MGL COPY TEX cpu size=%lux%lu format=%lu usage=%lu read_fbo=%u\n",
                (unsigned long)width, (unsigned long)height, (unsigned long)destTexture.pixelFormat,
                (unsigned long)destTexture.usage,
                glm_ctx->state.readbuffer ? glm_ctx->state.readbuffer->name : 0u);
    }

    if (width > (NSUInteger)(SIZE_MAX / 4u)) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
        return;
    }
    size_t bgraRowBytes = (size_t)width * 4u;
    if (height > 0u && bgraRowBytes > SIZE_MAX / (size_t)height) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
        return;
    }
    size_t bgraSize = bgraRowBytes * (size_t)height;

    NSMutableData *bgraReadback = [NSMutableData dataWithLength:bgraSize];
    NSMutableData *uploadData = [NSMutableData dataWithLength:bgraSize];
    if (!bgraReadback || !uploadData) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
        return;
    }

    /*
     * Reuse the readPixels read-buffer resolver so default/FBO, clipping, clears,
     * and GL bottom-left row order all follow the same path as glReadPixels.
     */
    [self mtlReadDrawable:glm_ctx
               pixelBytes:bgraReadback.mutableBytes
              bytesPerRow:bgraRowBytes
            bytesPerImage:bgraSize
               fromRegion:MTLRegionMake2D(x, y, width, height)];

    id<MTLTexture> texture = destTexture;
    if (!mglMetalReadbackFormatIsBGRA8Compatible(texture.pixelFormat)) {
        NSLog(@"MGL ERROR: mtlCopyTexSubImage unsupported destination Metal format=%lu texture=%u",
              (unsigned long)texture.pixelFormat,
              tex->name);
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return;
    }
    if (level >= texture.mipmapLevelCount) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_VALUE);
        return;
    }

    NSUInteger levelWidth = mglMetalTextureLevelDimension(texture.width, level);
    NSUInteger levelHeight = mglMetalTextureLevelDimension(texture.height, level);
    NSUInteger levelDepth = mglMetalTextureLevelDimension(texture.depth, level);
    if ((NSUInteger)xoffset > levelWidth ||
        (NSUInteger)yoffset > levelHeight ||
        width > levelWidth - (NSUInteger)xoffset ||
        height > levelHeight - (NSUInteger)yoffset) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_VALUE);
        return;
    }

    MTLTextureType textureType = texture.textureType;
    NSUInteger destinationSlice = slice;
    NSUInteger copyDepth = 1u;
    MTLOrigin destinationOrigin = MTLOriginMake((NSUInteger)xoffset, 0u, 0u);
    if (textureType == MTLTextureType3D) {
        if (slice >= levelDepth) {
            mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_VALUE);
            return;
        }
        destinationSlice = 0u;
        destinationOrigin = MTLOriginMake((NSUInteger)xoffset, 0u, slice);
    } else {
        NSUInteger maxDestinationSlices = texture.arrayLength;
        if (textureType == MTLTextureTypeCube) {
            maxDestinationSlices = 6u;
        } else if (textureType == MTLTextureTypeCubeArray) {
            maxDestinationSlices = texture.arrayLength * 6u;
        }
        if (destinationSlice >= maxDestinationSlices) {
            mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_VALUE);
            return;
        }
    }

    BOOL destinationBottomOrigin = !tex->is_render_target ||
        mglRTWriteAuthorityIsCurrentAndUsesOriginal(tex);
    NSUInteger destinationY = (NSUInteger)yoffset;
    if (!destinationBottomOrigin) {
        destinationY = levelHeight - ((NSUInteger)yoffset + height);
    }
    destinationOrigin.y = destinationY;

    if (!mglMetalCopyGLBGRA8RowsToBGRA8CompatibleTextureBytes((const uint8_t *)bgraReadback.bytes,
                                                              bgraRowBytes,
                                                              (uint8_t *)uploadData.mutableBytes,
                                                              bgraRowBytes,
                                                              width,
                                                              height,
                                                              texture.pixelFormat,
                                                              !destinationBottomOrigin)) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return;
    }

    id<MTLBuffer> uploadBuffer = [_device newBufferWithBytes:uploadData.bytes
                                                      length:bgraSize
                                                     options:MTLResourceStorageModeShared];
    if (!uploadBuffer) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
        return;
    }

    bool uploaded = [self copyTextureUploadWithDedicatedCommandBuffer:uploadBuffer
                                                         sourceOffset:0u
                                                    sourceBytesPerRow:bgraRowBytes
                                                  sourceBytesPerImage:bgraSize
                                                            sourceSize:MTLSizeMake(width, height, copyDepth)
                                                             toTexture:texture
                                                      destinationSlice:destinationSlice
                                                      destinationLevel:level
                                                     destinationOrigin:destinationOrigin
                                                                reason:"copy_tex_sub_image"];
    if (!uploaded) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return;
    }

    mglMarkTextureLevelMetalFilled(tex, (GLuint)level, bgraSize);
    tex->mtl_render_yflip_authority = (tex->mtl_render_target_write_version << 1) |
        (destinationBottomOrigin ? 1u : 0u);
    tex->dirty_bits &= ~(DIRTY_TEXTURE_DATA | DIRTY_TEXTURE_LEVEL);
    if (glm_ctx) {
        glm_ctx->state.dirty_bits |= DIRTY_TEX | DIRTY_TEX_BINDING;
    }
}

#pragma mark C interface to mtlCopyImageSubData

/* CPU-to-CPU copy path for mtlCopyImageSubData.
 * Raw memcpy between matching-format textures that both have CPU data.
 * Returns YES if the copy succeeded (caller should return). */
- (BOOL)copyImageSubDataCpuToCpu:(GLMContext)glm_ctx
                          srcTex:(Texture *)srcTex
                      srcTexture:(id<MTLTexture>)srcTexture
                         srcType:(MTLTextureType)srcType
                        srcLevel:(GLint)srcLevel
                            srcX:(GLint)srcX srcY:(GLint)srcY srcZ:(GLint)srcZ
                          dstTex:(Texture *)dstTex
                      dstTexture:(id<MTLTexture>)dstTexture
                         dstType:(MTLTextureType)dstType
                        dstLevel:(GLint)dstLevel
                            dstX:(GLint)dstX dstY:(GLint)dstY dstZ:(GLint)dstZ
                           width:(GLsizei)width height:(GLsizei)height depth:(GLsizei)depth
{
    /* CPU-to-CPU copy path.
     * Only for same Metal pixel format — raw bit copy between different
     * formats would corrupt CPU data (the bits would be interpreted
     * incorrectly during CPU-path readback).  Different-format copies
     * fall through to the Metal format-conversion path below, which
     * sets metal_data_authoritative so the direct Metal readback paths
     * (identity operations for matching format/type) are used.
     * Avoids Metal blit entirely, so no metal_data_authoritative flag
     * is needed — this prevents "wrong mipmap level" and "modified
     * contents" errors.  Requires both textures to have CPU data and
     * source must not be metal_data_authoritative (otherwise CPU data
     * is stale). */
    if (!srcTex->metal_data_authoritative && !srcTex->is_render_target &&
        srcTex->faces && dstTex->faces &&
        (NSUInteger)srcLevel < srcTex->num_levels &&
        (NSUInteger)dstLevel < dstTex->num_levels) {

            GLuint srcPixelSize = sizeForInternalFormat(srcTex->internalformat, 0, 0);
            GLuint dstPixelSize = sizeForInternalFormat(dstTex->internalformat, 0, 0);
            if (srcPixelSize > 0 && srcPixelSize == dstPixelSize &&
                srcTexture.pixelFormat == dstTexture.pixelFormat) {
                NSUInteger copyWidth = MAX((NSUInteger)width, 1u);
                NSUInteger copyHeight = MAX((NSUInteger)height, 1u);
                NSUInteger rowBytes = copyWidth * srcPixelSize;
                NSUInteger numSlices = MAX((NSUInteger)depth, 1u);

                bool cpuCopyOK = true;
                for (NSUInteger s = 0; s < numSlices && cpuCopyOK; s++) {
                    /* Determine src face/level */
                    GLuint srcFace = 0;
                    if (srcType == MTLTextureTypeCube || srcType == MTLTextureTypeCubeArray) {
                        srcFace = ((GLuint)srcZ + s) % 6;
                    }
                    TextureLevel *srcLvl = (srcFace < 6 && srcTex->faces[srcFace].levels) ?
                        &srcTex->faces[srcFace].levels[srcLevel] : NULL;

                    /* Determine dst face/level */
                    GLuint dstFace = 0;
                    if (dstType == MTLTextureTypeCube || dstType == MTLTextureTypeCubeArray) {
                        dstFace = ((GLuint)dstZ + s) % 6;
                    }
                    TextureLevel *dstLvl = (dstFace < 6 && dstTex->faces[dstFace].levels) ?
                        &dstTex->faces[dstFace].levels[dstLevel] : NULL;

                    if (!srcLvl || !dstLvl || !srcLvl->data || !dstLvl->data ||
                        srcLvl->width <= 0 || dstLvl->width <= 0) {
                        cpuCopyOK = false;
                        break;
                    }

                    /* For 3D and 2D-array textures, slices are depth planes
                     * within one level.  For cube textures, each slice is a
                     * separate face.  For 2D/rectangle, there is only one
                     * slice. */
                    size_t srcSlicePitch = srcLvl->pitch * MAX(srcLvl->height, 1u);
                    size_t dstSlicePitch = dstLvl->pitch * MAX(dstLvl->height, 1u);
                    bool srcSliced = (srcType == MTLTextureType3D ||
                                      srcType == MTLTextureType2DArray);
                    bool dstSliced = (dstType == MTLTextureType3D ||
                                      dstType == MTLTextureType2DArray);
                    size_t srcSliceOff = srcSliced ?
                        ((NSUInteger)srcZ + s) * srcSlicePitch : 0;
                    size_t dstSliceOff = dstSliced ?
                        ((NSUInteger)dstZ + s) * dstSlicePitch : 0;

                    /* Copy region row by row */
                    for (NSUInteger y = 0; y < copyHeight; y++) {
                        size_t srcOff = srcSliceOff +
                                        ((NSUInteger)srcY + y) * srcLvl->pitch +
                                        (NSUInteger)srcX * srcPixelSize;
                        size_t dstOff = dstSliceOff +
                                        ((NSUInteger)dstY + y) * dstLvl->pitch +
                                        (NSUInteger)dstX * dstPixelSize;
                        if (srcOff + rowBytes > srcLvl->data_size ||
                            dstOff + rowBytes > dstLvl->data_size) {
                            cpuCopyOK = false;
                            break;
                        }
                        memcpy((uint8_t *)(uintptr_t)dstLvl->data + dstOff,
                               (const uint8_t *)(uintptr_t)srcLvl->data + srcOff,
                               rowBytes);
                    }

                    /* Update Metal texture for this slice.
                     * For Private storage textures (e.g. renderbuffers),
                     * replaceRegion doesn't work — use a blit-from-buffer
                     * instead. */
                    if (cpuCopyOK) {
                        NSUInteger mtlSlice = 0;
                        MTLRegion region;
                        if (dstType == MTLTextureType3D) {
                            mtlSlice = 0;
                            region = MTLRegionMake3D((NSUInteger)dstX,
                                                      (NSUInteger)dstY,
                                                      (NSUInteger)dstZ + s,
                                                      copyWidth, copyHeight, 1);
                        } else {
                            mtlSlice = (dstType == MTLTextureTypeCube ||
                                        dstType == MTLTextureTypeCubeArray) ?
                                dstFace : ((NSUInteger)dstZ + s);
                            region = MTLRegionMake2D((NSUInteger)dstX,
                                                      (NSUInteger)dstY,
                                                      copyWidth, copyHeight);
                        }
                        if (dstTexture.storageMode != MTLStorageModePrivate) {
                            /* For CPU-backed RGB8-family / RGB16 / RGB32 family destinations,
                             * CPU bpp (3/6/12) != Metal bpp (4/8/16).  The CPU memcpy
                             * above preserved the CPU layout, so expand the copied
                             * region to Metal texel layout before replaceRegion,
                             * otherwise N-byte rows are uploaded to a 4/8/16-byte
                             * Metal texture (pixel shift / stripes).  Mirrors the
                             * private-storage sibling below. */
                            NSUInteger dstMetalBpp = mglMetalReadbackBytesPerPixel(dstTexture.pixelFormat);
                            size_t dstCpuBpp = (dstLvl->width > 0) ?
                                (dstLvl->pitch / dstLvl->width) : 0;

                            const void *upSrcPtr = (const uint8_t *)(uintptr_t)dstLvl->data + dstSliceOff;
                            NSUInteger upBytesPerRow = dstLvl->pitch;
                            NSUInteger upBytesPerImage = dstSlicePitch;
                            void *expandedData = NULL;
                            if (dstMetalBpp > 0 && dstCpuBpp != dstMetalBpp) {
                                if (mglTextureInternalFormatNeedsRGBA8Expansion(
                                        dstTex->internalformat, dstTexture.pixelFormat)) {
                                    NSUInteger expandedBPR = 0, expandedBPI = 0;
                                    expandedData = mglCreateRGBA8ExpandedUpload(
                                        dstTex, (const uint8_t *)upSrcPtr,
                                        copyWidth, copyHeight, upBytesPerRow,
                                        &expandedBPR, &expandedBPI);
                                    if (expandedData) {
                                        upSrcPtr = expandedData;
                                        upBytesPerRow = expandedBPR;
                                        upBytesPerImage = expandedBPI;
                                    }
                                } else if (mglTextureNeedsChannelExpansion(
                                        dstTex->internalformat, dstTexture.pixelFormat)) {
                                    NSUInteger expandedBPR = 0, expandedBPI = 0;
                                    expandedData = mglCreateChannelExpandedUpload(
                                        dstTex, dstTexture.pixelFormat,
                                        (const uint8_t *)upSrcPtr,
                                        copyWidth, copyHeight, upBytesPerRow,
                                        &expandedBPR, &expandedBPI);
                                    if (expandedData) {
                                        upSrcPtr = expandedData;
                                        upBytesPerRow = expandedBPR;
                                        upBytesPerImage = expandedBPI;
                                    }
                                }
                            }
                            @try {
                                [dstTexture replaceRegion:region
                                              mipmapLevel:(NSUInteger)dstLevel
                                                    slice:mtlSlice
                                                withBytes:upSrcPtr
                                              bytesPerRow:upBytesPerRow
                                            bytesPerImage:upBytesPerImage];
                            } @catch (NSException *exception) {
                                NSLog(@"MGL WARNING: CPU-to-CPU Metal update failed: %@",
                                      exception);
                                cpuCopyOK = false;
                            }
                            free(expandedData);
                        } else {
                            /* Private storage: blit from a staging buffer.
                             * For bpp mismatch formats (CPU bpp != Metal bpp),
                             * expand CPU data to Metal format before blitting,
                             * otherwise sourceBytesPerRow won't match the
                             * Metal texture's expected row stride. */
                            NSUInteger dstMetalBpp = mglMetalReadbackBytesPerPixel(dstTexture.pixelFormat);
                            size_t dstCpuBpp = (dstLvl->width > 0) ?
                                (dstLvl->pitch / dstLvl->width) : 0;

                            const void *srcPtr = (const uint8_t *)(uintptr_t)dstLvl->data + dstSliceOff;
                            NSUInteger srcBytesPerRow = dstLvl->pitch;
                            NSUInteger srcImageBytes = srcBytesPerRow * copyHeight;

                            void *expandedData = NULL;
                            if (dstMetalBpp > 0 && dstCpuBpp != dstMetalBpp) {
                                if (mglTextureInternalFormatNeedsRGBA8Expansion(
                                        dstTex->internalformat, dstTexture.pixelFormat)) {
                                    NSUInteger expandedBPR = 0, expandedBPI = 0;
                                    expandedData = mglCreateRGBA8ExpandedUpload(
                                        dstTex, (const uint8_t *)srcPtr,
                                        copyWidth, copyHeight, srcBytesPerRow,
                                        &expandedBPR, &expandedBPI);
                                    if (expandedData) {
                                        srcPtr = expandedData;
                                        srcBytesPerRow = expandedBPR;
                                        srcImageBytes = expandedBPI;
                                    }
                                } else if (mglTextureNeedsChannelExpansion(
                                        dstTex->internalformat, dstTexture.pixelFormat)) {
                                    NSUInteger expandedBPR = 0, expandedBPI = 0;
                                    expandedData = mglCreateChannelExpandedUpload(
                                        dstTex, dstTexture.pixelFormat,
                                        (const uint8_t *)srcPtr,
                                        copyWidth, copyHeight, srcBytesPerRow,
                                        &expandedBPR, &expandedBPI);
                                    if (expandedData) {
                                        srcPtr = expandedData;
                                        srcBytesPerRow = expandedBPR;
                                        srcImageBytes = expandedBPI;
                                    }
                                }
                            }

                            id<MTLBuffer> stagingBuf = [_device newBufferWithBytes:srcPtr
                                                                            length:srcImageBytes
                                                                           options:MTLResourceStorageModeShared];
                            if (stagingBuf) {
                                id<MTLBlitCommandEncoder> uploadEncoder = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
                                if (uploadEncoder) {
                                    [uploadEncoder copyFromBuffer:stagingBuf
                                                    sourceOffset:0
                                               sourceBytesPerRow:srcBytesPerRow
                                             sourceBytesPerImage:srcImageBytes
                                                      sourceSize:MTLSizeMake(copyWidth, copyHeight, 1)
                                                        toTexture:dstTexture
                                                 destinationSlice:mtlSlice
                                                 destinationLevel:(NSUInteger)dstLevel
                                                destinationOrigin:region.origin];
                                    [uploadEncoder endEncoding];
                                } else {
                                    cpuCopyOK = false;
                                }
                            } else {
                                cpuCopyOK = false;
                            }
                            free(expandedData);
                        }
                    }
                }

                if (cpuCopyOK) {
                    /* CPU data is now authoritative for dst level */
                    if (dstTex->faces[0].levels) {
                        dstTex->faces[0].levels[dstLevel].metal_data_authoritative = GL_FALSE;
                    }
                    mglInvalidateSampledCopiesForTextureLevel(dstTex, (GLuint)dstLevel);
                    return YES;
                }
            }
        }
    return NO;
}

/* Metal-to-Metal format-conversion copy for mtlCopyImageSubData.
 * Reads source via getBytes and writes destination via replaceRegion when
 * source and destination have different Metal pixel formats.
 * Returns YES if formats differ and the path was taken (caller should
 * return); NO if formats match (caller should continue). */
- (BOOL)copyImageSubDataFormatConversion:(GLMContext)glm_ctx
                                  srcTex:(Texture *)srcTex
                              srcTexture:(id<MTLTexture>)srcTexture
                                 srcType:(MTLTextureType)srcType
                                srcLevel:(GLint)srcLevel
                                    srcX:(GLint)srcX srcY:(GLint)srcY srcZ:(GLint)srcZ
                                  dstTex:(Texture *)dstTex
                              dstTexture:(id<MTLTexture>)dstTexture
                                 dstType:(MTLTextureType)dstType
                                dstLevel:(GLint)dstLevel
                                    dstX:(GLint)dstX dstY:(GLint)dstY dstZ:(GLint)dstZ
                                   width:(GLsizei)width height:(GLsizei)height depth:(GLsizei)depth
{
    /* Metal-to-Metal copy path for format conversion cases (different
     * Metal pixel formats).  Read source pixels from Metal via getBytes,
     * then write to destination Metal via replaceRegion.  GL CopyImageSubData
     * does raw memcpy of pixel data, so format reinterpretation is OK.
     * This path has proper render pass synchronization, which the blit
     * path lacks for renderbuffer sources. */
    if (srcTexture.pixelFormat != dstTexture.pixelFormat) {
        if (dstTexture.storageMode != MTLStorageModePrivate) {
            NSUInteger srcMetalBpp = mglMetalReadbackBytesPerPixel(srcTexture.pixelFormat);
            NSUInteger dstMetalBpp = mglMetalReadbackBytesPerPixel(dstTexture.pixelFormat);
            if (srcMetalBpp > 0 && dstMetalBpp > 0 && srcMetalBpp == dstMetalBpp) {
                /* Ensure any pending render passes are flushed before reading
                 * from the source (especially important for renderbuffers). */
                [self endRenderEncoding];
                [self synchronizeRenderPassForTextureReadback:srcTexture reason:"copyImageSubData.formatConv"];
                [self flushCommandBuffer: YES];
                NSUInteger copyWidth = MAX((NSUInteger)width, 1u);
                NSUInteger copyHeight = MAX((NSUInteger)height, 1u);
                NSUInteger numSlices = MAX((NSUInteger)depth, 1u);
                NSUInteger rowBytes = copyWidth * srcMetalBpp;
                NSUInteger imageBytes = rowBytes * copyHeight;
                void *stagingBuf = malloc(imageBytes);
                bool metalCopyOK = (stagingBuf != NULL);

                for (NSUInteger s = 0; s < numSlices && metalCopyOK; s++) {
                    /* Read source slice.  Prefer CPU data when available
                     * (metal_data_authoritative == false) to avoid AGX
                     * getBytes bugs on 3D and 2D-array textures. */
                    NSUInteger srcMtlSlice = 0;
                    MTLRegion srcRegion;
                    if (srcType == MTLTextureType3D) {
                        srcMtlSlice = 0;
                        srcRegion = MTLRegionMake3D((NSUInteger)srcX,
                                                     (NSUInteger)srcY,
                                                     (NSUInteger)srcZ + s,
                                                     copyWidth, copyHeight, 1);
                    } else if (srcType == MTLTextureTypeCube ||
                               srcType == MTLTextureTypeCubeArray) {
                        srcMtlSlice = ((NSUInteger)srcZ + s) % 6;
                        srcRegion = MTLRegionMake2D((NSUInteger)srcX,
                                                     (NSUInteger)srcY,
                                                     copyWidth, copyHeight);
                    } else {
                        srcMtlSlice = (NSUInteger)srcZ + s;
                        srcRegion = MTLRegionMake2D((NSUInteger)srcX,
                                                     (NSUInteger)srcY,
                                                     copyWidth, copyHeight);
                    }

                    bool srcReadFromCPU = false;
                    if (!srcTex->metal_data_authoritative && srcTex->faces &&
                        (NSUInteger)srcLevel < srcTex->num_levels) {
                        GLuint srcFace = 0;
                        if (srcType == MTLTextureTypeCube ||
                            srcType == MTLTextureTypeCubeArray) {
                            srcFace = ((GLuint)srcZ + s) % 6;
                        }
                        TextureLevel *srcLvl = (srcFace < 6 && srcTex->faces[srcFace].levels) ?
                            &srcTex->faces[srcFace].levels[srcLevel] : NULL;
                        if (srcLvl && srcLvl->data && srcLvl->pitch > 0 &&
                            srcLvl->width > 0) {
                            size_t srcCpuBpp = srcLvl->pitch / srcLvl->width;
                            if (srcCpuBpp == srcMetalBpp) {
                                size_t srcCpuPitch = srcLvl->pitch;
                                size_t srcCpuImgSize = srcCpuPitch * MAX(srcLvl->height, 1u);
                                size_t srcCpuOff = 0;
                                if (srcType == MTLTextureType3D) {
                                    srcCpuOff = ((NSUInteger)srcZ + s) * srcCpuImgSize +
                                                (NSUInteger)srcY * srcCpuPitch +
                                                (NSUInteger)srcX * srcCpuBpp;
                                } else if (srcType == MTLTextureType2DArray ||
                                           srcType == MTLTextureTypeCubeArray) {
                                    /* 2D array: all slices in one TextureLevel */
                                    GLuint arraySlice = (srcType == MTLTextureTypeCubeArray) ?
                                        ((GLuint)srcZ + s) / 6 : ((GLuint)srcZ + s);
                                    srcCpuOff = arraySlice * srcCpuImgSize +
                                                (NSUInteger)srcY * srcCpuPitch +
                                                (NSUInteger)srcX * srcCpuBpp;
                                } else {
                                    srcCpuOff = (NSUInteger)srcY * srcCpuPitch +
                                                (NSUInteger)srcX * srcCpuBpp;
                                }
                                size_t lastRowEnd = srcCpuOff + (copyHeight > 0 ? (copyHeight - 1) * srcCpuPitch : 0) + rowBytes;
                                if (lastRowEnd <= srcLvl->data_size) {
                                    for (NSUInteger y = 0; y < copyHeight; y++) {
                                        memcpy((uint8_t *)stagingBuf + y * rowBytes,
                                               (const uint8_t *)(uintptr_t)srcLvl->data + srcCpuOff + y * srcCpuPitch,
                                               rowBytes);
                                    }
                                    srcReadFromCPU = true;
                                }
                            }
                        }
                    }

                    if (!srcReadFromCPU) {
                    @try {
                        [srcTexture getBytes:stagingBuf
                                  bytesPerRow:rowBytes
                                bytesPerImage:imageBytes
                                   fromRegion:srcRegion
                                  mipmapLevel:(NSUInteger)srcLevel
                                        slice:srcMtlSlice];
                    } @catch (NSException *exception) {
                        NSLog(@"MGL WARNING: format conv renderbuffer readback failed: %@",
                              exception);
                        metalCopyOK = false;
                        break;
                    }
                    }

                    /* Write to destination Metal via replaceRegion */
                    @try {
                        NSUInteger dstMtlSlice = 0;
                        MTLRegion dstRegion;
                        if (dstType == MTLTextureType3D) {
                            dstMtlSlice = 0;
                            dstRegion = MTLRegionMake3D((NSUInteger)dstX,
                                                         (NSUInteger)dstY,
                                                         (NSUInteger)dstZ + s,
                                                         copyWidth, copyHeight, 1);
                        } else if (dstType == MTLTextureTypeCube ||
                                   dstType == MTLTextureTypeCubeArray) {
                            dstMtlSlice = ((NSUInteger)dstZ + s) % 6;
                            dstRegion = MTLRegionMake2D((NSUInteger)dstX,
                                                         (NSUInteger)dstY,
                                                         copyWidth, copyHeight);
                        } else {
                            dstMtlSlice = (NSUInteger)dstZ + s;
                            dstRegion = MTLRegionMake2D((NSUInteger)dstX,
                                                         (NSUInteger)dstY,
                                                         copyWidth, copyHeight);
                        }
                        [dstTexture replaceRegion:dstRegion
                                      mipmapLevel:(NSUInteger)dstLevel
                                            slice:dstMtlSlice
                                        withBytes:stagingBuf
                                      bytesPerRow:rowBytes
                                    bytesPerImage:imageBytes];
                    } @catch (NSException *exception) {
                        NSLog(@"MGL WARNING: format conv renderbuffer Metal update failed: %@",
                              exception);
                        metalCopyOK = false;
                        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
                    }

                    /* Also update dst CPU data if available */
                    if (dstTex->faces && (NSUInteger)dstLevel < dstTex->num_levels) {
                        GLuint dstFace = 0;
                        if (dstType == MTLTextureTypeCube || dstType == MTLTextureTypeCubeArray) {
                            dstFace = ((GLuint)dstZ + s) % 6;
                        }
                        TextureLevel *curDstLvl = (dstFace < 6 && dstTex->faces[dstFace].levels) ?
                            &dstTex->faces[dstFace].levels[dstLevel] : NULL;
                        if (curDstLvl && curDstLvl->data && curDstLvl->pitch > 0 &&
                            curDstLvl->width > 0) {
                            size_t dstCpuBpp = curDstLvl->pitch / curDstLvl->width;
                            if (dstCpuBpp == dstMetalBpp) {
                                size_t dstSlicePitch = curDstLvl->pitch * MAX(curDstLvl->height, 1u);
                                bool dstSliced = (dstType == MTLTextureType3D ||
                                                  dstType == MTLTextureType2DArray);
                                size_t dstSliceOff = dstSliced ?
                                    ((NSUInteger)dstZ + s) * dstSlicePitch : 0;
                                for (NSUInteger y = 0; y < copyHeight; y++) {
                                    size_t dstOff = dstSliceOff +
                                                    ((NSUInteger)dstY + y) * curDstLvl->pitch +
                                                    (NSUInteger)dstX * dstMetalBpp;
                                    if (dstOff + rowBytes <= curDstLvl->data_size) {
                                        memcpy((uint8_t *)(uintptr_t)curDstLvl->data + dstOff,
                                               (const uint8_t *)stagingBuf + y * rowBytes,
                                               rowBytes);
                                    }
                                }
                            }
                        }
                    }
                }
                free(stagingBuf);
                if (metalCopyOK) {
                    /* Do NOT set metal_data_authoritative = GL_TRUE here.
                     *
                     * Previously, this code set the destination level's
                     * metal_data_authoritative flag to force glGetTexImage
                     * to read from Metal.  However, this causes failures
                     * for destination textures whose Metal data may not be
                     * fully initialized (e.g., RGB9_E5 2D-array textures
                     * where replaceRegion only updates the copied region,
                     * leaving non-copied regions with stale Metal data).
                     *
                     * glCopyImageSubData does a raw bit copy.  The CPU data
                     * was updated above with the source's raw bits at the
                     * copy region, and non-copied regions retain their
                     * original values from glTexImage*.  This is correct
                     * for both memcmp and float-epsilon comparisons used
                     * by CTS.  Keeping CPU data authoritative avoids AGX
                     * Metal readback bugs on 3D and certain packed formats. */
                    mglInvalidateSampledCopiesForTextureLevel(dstTex, (GLuint)dstLevel);
                    return YES;
                }
            }
        }

        /* For format conversion (different Metal pixel formats), there is
         * no blit path alternative — silently skip. */
        return YES;
    }
    return NO;
}

/* 3D-texture-destination fallback for mtlCopyImageSubData.
 * Uses a buffer-mediated read-modify-write copy to avoid AGX driver bugs
 * with 3D texture blits.  Returns YES if the fallback was attempted
 * (caller should return — including error paths); NO to fall through to
 * the standard blit path. */
- (BOOL)copyImageSubData3DFallback:(GLMContext)glm_ctx
                            srcTex:(Texture *)srcTex
                        srcTexture:(id<MTLTexture>)srcTexture
                           srcType:(MTLTextureType)srcType
                          srcLevel:(GLint)srcLevel
                              srcX:(GLint)srcX srcY:(GLint)srcY srcZ:(GLint)srcZ
                            dstTex:(Texture *)dstTex
                        dstTexture:(id<MTLTexture>)dstTexture
                           dstType:(MTLTextureType)dstType
                          dstLevel:(GLint)dstLevel
                              dstX:(GLint)dstX dstY:(GLint)dstY dstZ:(GLint)dstZ
                             width:(GLsizei)width height:(GLsizei)height depth:(GLsizei)depth
{
    /* Fallback for 3D texture destinations: AGX drivers have a bug where
     * copyFromTexture:toTexture: triggers "slice OOB" assertions when the
     * destination is a 3D texture.  Use a buffer-mediated copy instead:
     *   1. Read source region into a staging buffer (getBytes for shared
     *      textures, or blit-to-buffer for private textures)
     *   2. Write staging buffer to 3D destination via replaceRegion
     * This bypasses the buggy blit path entirely.  Private 3D destinations
     * cannot use replaceRegion and fall through to the blit path below.
     * Driver bug is tracked via MGLCapabilityHasBug(MGL_BUG_3D_GETBYTES_SLICE_OOB). */
    if (MGLCapabilityHasBug(&_capability, MGL_BUG_3D_GETBYTES_SLICE_OOB) &&
        dstType == MTLTextureType3D &&
        dstTexture.storageMode != MTLStorageModePrivate) {
        NSUInteger bpp = mglMetalReadbackBytesPerPixel(srcTexture.pixelFormat);
        if (bpp == 0u) {
            mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
            return YES;
        }

        /* The read-modify-write approach uses CPU data as the base and
         * writes it back via replaceRegion.  When CPU bpp matches Metal
         * bpp, the data can be used directly.  When they differ (e.g.
         * GL_RGB12 → RGBA16Unorm), we convert source data to CPU format
         * for the RMW, then expand back to Metal format for replaceRegion. */
        TextureLevel *earlyDstLevelInfo = NULL;
        if (dstTex->faces && dstTex->faces[0].levels &&
            (NSUInteger)dstLevel < dstTex->num_levels) {
            earlyDstLevelInfo = &dstTex->faces[0].levels[dstLevel];
        }
        if (!earlyDstLevelInfo || !earlyDstLevelInfo->data ||
            dstTex->metal_data_authoritative) {
            /* No CPU data or Metal is authoritative — can't do RMW */
            return NO;  /* fall through to blit path */
        }
        bool bppMismatch = false;
        size_t cpuBpp = 0;
        {
            size_t earlyPitch = earlyDstLevelInfo->pitch;
            if (earlyPitch == 0) {
                earlyPitch = (size_t)earlyDstLevelInfo->width * bpp;
            }
            cpuBpp = (earlyDstLevelInfo->width > 0) ?
                (earlyPitch / earlyDstLevelInfo->width) : 0;
            if (cpuBpp == 0) {
                return NO;  /* fall through to blit path */
            }
            if (cpuBpp != (size_t)bpp) {
                bppMismatch = true;
            }
        }

        NSUInteger copyWidth = MAX((NSUInteger)width, 1u);
        NSUInteger copyHeight = MAX((NSUInteger)height, 1u);
        NSUInteger copyDepth3D = MAX((NSUInteger)depth, 1u);
        NSUInteger rowBytes = copyWidth * bpp;
        NSUInteger imageBytes = rowBytes * copyHeight;
        NSUInteger totalBytes = imageBytes * copyDepth3D;

        void *stagingBytes = malloc(totalBytes);
        if (!stagingBytes) {
            mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
            return YES;
        }

        /* Read from source into staging buffer.
         * Prefer CPU data when available (metal_data_authoritative == false)
         * to avoid Metal getBytes/blit issues with certain texture types.
         * Fall back to Metal readback for Private textures or when Metal
         * data is authoritative (e.g. renderbuffers). */
        bool srcReadFromCPU = false;
        if (!srcTex->metal_data_authoritative && srcTex->faces &&
            srcTex->faces[0].levels &&
            (NSUInteger)srcLevel < srcTex->num_levels) {
            TextureLevel *srcLevelInfo = &srcTex->faces[0].levels[srcLevel];
            if (srcLevelInfo->data && srcLevelInfo->width > 0 &&
                srcLevelInfo->height > 0 && srcLevelInfo->pitch > 0) {
                size_t srcBpp = srcLevelInfo->pitch / srcLevelInfo->width;
                if (srcBpp == bpp) {
                    /* Read source pixels from CPU data */
                    size_t srcPitch = srcLevelInfo->pitch;
                    size_t srcImageBytes = srcPitch * srcLevelInfo->height;
                    if (srcType == MTLTextureType3D) {
                        /* 3D source: srcZ is depth origin */
                        for (NSUInteger z = 0; z < copyDepth3D; z++) {
                            for (NSUInteger y = 0; y < copyHeight; y++) {
                                NSUInteger srcOff = ((NSUInteger)srcZ + z) * srcImageBytes +
                                                    ((NSUInteger)srcY + y) * srcPitch +
                                                    (NSUInteger)srcX * bpp;
                                NSUInteger dstOff = z * imageBytes + y * rowBytes;
                                if (srcOff + rowBytes <= srcImageBytes * srcLevelInfo->depth &&
                                    dstOff + rowBytes <= totalBytes) {
                                    memcpy((uint8_t *)stagingBytes + dstOff,
                                           (const uint8_t *)srcLevelInfo->data + srcOff,
                                           rowBytes);
                                }
                            }
                        }
                    } else {
                        /* Non-3D source (2D array, cube, etc.): srcZ is slice */
                        for (NSUInteger z = 0; z < copyDepth3D; z++) {
                            NSUInteger face = 0;
                            if (srcType == MTLTextureTypeCube ||
                                srcType == MTLTextureTypeCubeArray) {
                                face = (NSUInteger)srcZ + z;
                            }
                            TextureLevel *sliceLevel = (face < 6 && srcTex->faces[face].levels) ?
                                &srcTex->faces[face].levels[srcLevel] : srcLevelInfo;
                            if (!sliceLevel || !sliceLevel->data) {
                                srcReadFromCPU = false;
                                break;
                            }
                            size_t sPitch = sliceLevel->pitch;
                            size_t sBpp = (sliceLevel->width > 0) ?
                                (sPitch / sliceLevel->width) : 0;
                            if (sBpp != bpp) {
                                srcReadFromCPU = false;
                                break;
                            }
                            /* For 2D array, all slices are in one
                             * TextureLevel; add slice offset. */
                            size_t srcSliceOff = 0;
                            if (srcType == MTLTextureType2DArray) {
                                srcSliceOff = ((NSUInteger)srcZ + z) *
                                    sPitch * MAX(sliceLevel->height, 1u);
                            }
                            for (NSUInteger y = 0; y < copyHeight; y++) {
                                NSUInteger srcOff = srcSliceOff +
                                    ((NSUInteger)srcY + y) * sPitch +
                                    (NSUInteger)srcX * bpp;
                                NSUInteger dstOff = z * imageBytes + y * rowBytes;
                                if (srcOff + rowBytes <= sliceLevel->data_size &&
                                    dstOff + rowBytes <= totalBytes) {
                                    memcpy((uint8_t *)stagingBytes + dstOff,
                                           (const uint8_t *)sliceLevel->data + srcOff,
                                           rowBytes);
                                }
                            }
                        }
                    }
                    srcReadFromCPU = true;
                }
            }
        }

        if (!srcReadFromCPU) {
        /* Read from source Metal texture.
         * For 3D sources, read the entire 3D region in one call.
         * For non-3D sources (2D array, cube, etc.), loop over slices
         * and read each slice separately. */
        @try {
            if (srcType == MTLTextureType3D) {
                MTLRegion srcRegion = MTLRegionMake3D((NSUInteger)srcX, (NSUInteger)srcY,
                                                      (NSUInteger)srcZ, copyWidth,
                                                      copyHeight, copyDepth3D);
                if (srcTexture.storageMode != MTLStorageModePrivate) {
                    [srcTexture getBytes:stagingBytes
                             bytesPerRow:rowBytes
                           bytesPerImage:imageBytes
                              fromRegion:srcRegion
                             mipmapLevel:(NSUInteger)srcLevel
                                   slice:0];
                } else {
                    id<MTLBuffer> stagingBuffer =
                        [_device newBufferWithLength:totalBytes
                                             options:MTLResourceStorageModeShared];
                    if (!stagingBuffer) {
                        free(stagingBytes);
                        mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
                        return YES;
                    }
                    id<MTLBlitCommandEncoder> readEncoder =
                        mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
                    if (!readEncoder) {
                        free(stagingBytes);
                        mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
                        return YES;
                    }
                    [readEncoder copyFromTexture:srcTexture
                                      sourceSlice:0
                                      sourceLevel:(NSUInteger)srcLevel
                                     sourceOrigin:srcRegion.origin
                                       sourceSize:srcRegion.size
                                         toBuffer:stagingBuffer
                                    destinationOffset:0
                               destinationBytesPerRow:rowBytes
                             destinationBytesPerImage:imageBytes];
                    [readEncoder endEncoding];
                    [self flushCommandBuffer:YES];
                    memcpy(stagingBytes, [stagingBuffer contents], totalBytes);
                }
            } else {
                /* Non-3D source (2D array, cube, rectangle, etc.):
                 * Read each slice separately and place at the correct offset. */
                for (NSUInteger z = 0; z < copyDepth3D; z++) {
                    NSUInteger sliceOffset = z * imageBytes;
                    NSUInteger srcSlice = (NSUInteger)srcZ + z;
                    MTLRegion sliceRegion = MTLRegionMake3D((NSUInteger)srcX, (NSUInteger)srcY,
                                                            0, copyWidth, copyHeight, 1u);
                    if (srcTexture.storageMode != MTLStorageModePrivate) {
                        [srcTexture getBytes:(uint8_t *)stagingBytes + sliceOffset
                                 bytesPerRow:rowBytes
                               bytesPerImage:imageBytes
                                  fromRegion:sliceRegion
                                 mipmapLevel:(NSUInteger)srcLevel
                                       slice:srcSlice];
                    } else {
                        id<MTLBuffer> sliceBuffer =
                            [_device newBufferWithLength:imageBytes
                                                 options:MTLResourceStorageModeShared];
                        if (!sliceBuffer) {
                            free(stagingBytes);
                            mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
                            return YES;
                        }
                        id<MTLBlitCommandEncoder> readEncoder =
                            mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
                        if (!readEncoder) {
                            free(stagingBytes);
                            mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
                            return YES;
                        }
                        [readEncoder copyFromTexture:srcTexture
                                          sourceSlice:srcSlice
                                          sourceLevel:(NSUInteger)srcLevel
                                         sourceOrigin:sliceRegion.origin
                                           sourceSize:sliceRegion.size
                                             toBuffer:sliceBuffer
                                        destinationOffset:0
                                   destinationBytesPerRow:rowBytes
                                 destinationBytesPerImage:imageBytes];
                        [readEncoder endEncoding];
                        [self flushCommandBuffer:YES];
                        memcpy((uint8_t *)stagingBytes + sliceOffset,
                               [sliceBuffer contents], imageBytes);
                    }
                }
            }
        } @catch (NSException *exception) {
            free(stagingBytes);
            NSLog(@"MGL ERROR: mtlCopyImageSubData 3D fallback read failed: %@",
                  exception);
            mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
            return YES;
        }
        } /* end if (!srcReadFromCPU) */

        /* For bpp mismatch formats, convert staging from Metal format to
         * CPU storage format so the RMW merge uses matching pixel sizes. */
        if (bppMismatch) {
            GLenum cpuFormat = 0, cpuType = 0;
            if (mglGetCPUFormatTypeForInternalFormat(dstTex->internalformat,
                                                      &cpuFormat, &cpuType)) {
                NSUInteger cpuRowBytes = copyWidth * (NSUInteger)cpuBpp;
                NSUInteger cpuImageBytes = cpuRowBytes * copyHeight;
                NSUInteger cpuTotalBytes = cpuImageBytes * copyDepth3D;
                void *cpuStaging = malloc(cpuTotalBytes);
                if (cpuStaging) {
                    bool convOK = true;
                    for (NSUInteger z = 0; z < copyDepth3D && convOK; z++) {
                        const uint8_t *metalSrc = (const uint8_t *)stagingBytes + z * imageBytes;
                        uint8_t *cpuDst = (uint8_t *)cpuStaging + z * cpuImageBytes;
                        if (!mglMetalCopyBGRA8CompatibleTextureBytesToGL(
                                metalSrc, rowBytes, cpuDst, cpuRowBytes,
                                copyWidth, copyHeight, srcTexture.pixelFormat,
                                cpuFormat, cpuType, NO)) {
                            convOK = false;
                        }
                    }
                    if (convOK) {
                        free(stagingBytes);
                        stagingBytes = cpuStaging;
                        rowBytes = cpuRowBytes;
                        imageBytes = cpuImageBytes;
                        totalBytes = cpuTotalBytes;
                        bpp = (NSUInteger)cpuBpp;
                    } else {
                        free(cpuStaging);
                        free(stagingBytes);
                        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
                        return YES;
                    }
                }
            }
        }

        /* Write to 3D destination via CPU-data read-modify-write.
         * AGX drivers have bugs where replaceRegion with non-zero origin,
         * getBytes, copyFromTexture:toTexture:, and copyFromBuffer:toTexture:
         * all trigger "slice OOB" assertions on 3D textures.  The only safe
         * Metal write path for 3D textures is replaceRegion with origin
         * (0,0,0).  So we use the CPU-side level data as the base, merge the
         * source pixels into it, and write the entire level back. */
        {
            /* Early checks already verified: dstLevelInfo exists, has data,
             * metal_data_authoritative == false, and cpuBpp == bpp. */
            TextureLevel *dstLevelInfo = &dstTex->faces[0].levels[dstLevel];
            GLuint levelWidth = dstLevelInfo->width;
            GLuint levelHeight = dstLevelInfo->height;
            GLuint levelDepth = dstLevelInfo->depth;
            size_t levelPitch = dstLevelInfo->pitch;
            if (levelPitch == 0) {
                levelPitch = (size_t)levelWidth * bpp;
            }
            size_t levelImageBytes = levelPitch * levelHeight;
            size_t fullTotalBytes = levelImageBytes * levelDepth;

            void *fullLevelBytes = malloc(fullTotalBytes);
            if (!fullLevelBytes) {
                free(stagingBytes);
                mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
                return YES;
            }

            /* Copy CPU data as the base */
            memcpy(fullLevelBytes, (const void *)dstLevelInfo->data, fullTotalBytes);

            /* Merge source pixels into the full level buffer */
            for (NSUInteger z = 0; z < copyDepth3D; z++) {
                for (NSUInteger y = 0; y < copyHeight; y++) {
                    NSUInteger srcOff = z * imageBytes + y * rowBytes;
                    NSUInteger dstOff = ((NSUInteger)dstZ + z) * levelImageBytes +
                                        ((NSUInteger)dstY + y) * levelPitch +
                                        (NSUInteger)dstX * bpp;
                    if (dstOff + rowBytes <= fullTotalBytes &&
                        srcOff + rowBytes <= totalBytes) {
                        memcpy((uint8_t *)fullLevelBytes + dstOff,
                               (uint8_t *)stagingBytes + srcOff,
                               rowBytes);
                    }
                }
            }

            /* Write the full level back with origin (0,0,0).
             * For bpp mismatch, expand CPU data to Metal format first. */
            @try {
                MTLRegion fullRegion = MTLRegionMake3D(0, 0, 0, levelWidth, levelHeight, levelDepth);
                if (bppMismatch) {
                    NSUInteger expandedBPR = 0, expandedBPI = 0;
                    void *expandedData = NULL;
                    if (mglTextureInternalFormatNeedsRGBA8Expansion(
                            dstTex->internalformat, dstTexture.pixelFormat)) {
                        expandedData = mglCreateRGBA8ExpandedUpload(
                            dstTex, (const uint8_t *)fullLevelBytes,
                            levelWidth, levelHeight * levelDepth,
                            levelPitch, &expandedBPR, &expandedBPI);
                    } else if (mglTextureNeedsChannelExpansion(
                            dstTex->internalformat, dstTexture.pixelFormat)) {
                        expandedData = mglCreateChannelExpandedUpload(
                            dstTex, dstTexture.pixelFormat,
                            (const uint8_t *)fullLevelBytes,
                            levelWidth, levelHeight * levelDepth,
                            levelPitch, &expandedBPR, &expandedBPI);
                    }
                    if (expandedData) {
                        [dstTexture replaceRegion:fullRegion
                                      mipmapLevel:(NSUInteger)dstLevel
                                        withBytes:expandedData
                                      bytesPerRow:expandedBPR];
                        free(expandedData);
                    } else {
                        [dstTexture replaceRegion:fullRegion
                                      mipmapLevel:(NSUInteger)dstLevel
                                        withBytes:fullLevelBytes
                                      bytesPerRow:levelPitch];
                    }
                } else {
                    [dstTexture replaceRegion:fullRegion
                                  mipmapLevel:(NSUInteger)dstLevel
                                    withBytes:fullLevelBytes
                                  bytesPerRow:levelPitch];
                }
            } @catch (NSException *exception) {
                free(stagingBytes);
                free(fullLevelBytes);
                NSLog(@"MGL ERROR: mtlCopyImageSubData 3D replaceRegion failed: %@",
                      exception);
                mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
                return YES;
            }

            /* Update CPU data to reflect the merged result */
            memcpy((void *)dstLevelInfo->data, fullLevelBytes, fullTotalBytes);

            free(fullLevelBytes);
            free(stagingBytes);
            /* Do NOT set metal_data_authoritative = GL_TRUE here.
             * The AGX driver corrupts 3D texture readback (getBytes
             * triggers "slice OOB"), so subsequent glGetTexImage calls
             * must read from CPU data instead.  The Metal texture was
             * updated via replaceRegion for sampling, but CPU data
             * remains the authoritative source. */
            mglInvalidateSampledCopiesForTextureLevel(dstTex, (GLuint)dstLevel);
            return YES;
        }

        /* If we get here, the 3D fallback didn't work (e.g., no CPU data or
         * Metal data is authoritative).  Fall through to the blit path. */
    }

    if (dstType == MTLTextureType3D) {
        /* 3D destination with Private storage or no CPU data: fall through
         * to the blit path.  This may trigger AGX "slice OOB" assertions,
         * but there is no safe alternative for Private 3D textures. */
    }
    return NO;
}

/* Post-blit CPU readback for mtlCopyImageSubData.
 * Reads the blitted region back from the destination Metal texture to CPU
 * data so that CPU data remains authoritative.  Handles both matching-bpp
 * and format-converting (bpp mismatch) readback paths.
 * Returns YES if readback succeeded (readbackDone). */
- (BOOL)copyImageSubDataPostBlitReadback:(Texture *)dstTex
                              dstTexture:(id<MTLTexture>)dstTexture
                                 dstType:(MTLTextureType)dstType
                               dstLevel:(GLint)dstLevel
                                   dstX:(GLint)dstX dstY:(GLint)dstY dstZ:(GLint)dstZ
                                  width:(GLsizei)width height:(GLsizei)height depth:(GLsizei)depth
{
    /* After blit, read back the blitted region from dst Metal to dst CPU
     * so that CPU data is authoritative.  This avoids the need for the
     * metal_data_authoritative flag, which causes "modified contents
     * outside of copied region" / "wrong layer" errors when non-blitted
     * regions of the same level have stale Metal data.
     *
     * Skip readback for 3D destinations (AGX getBytes bug on 3D textures,
     * tracked via MGLCapabilityHasBug(MGL_BUG_3D_GETBYTES_SLICE_OOB))
     * and fall back to per-level authoritative instead. */
    bool readbackDone = false;
    bool skip3DReadback = MGLCapabilityHasBug(&_capability, MGL_BUG_3D_GETBYTES_SLICE_OOB);
    NSUInteger dstLevelHeight = MAX((NSUInteger)1u,
                                    dstTexture.height >> (NSUInteger)dstLevel);
    BOOL dstBottomOrigin = NO;
    NSUInteger dstPhysicalY = 0u;
    if ((!skip3DReadback || dstType != MTLTextureType3D) &&
        dstTexture.storageMode != MTLStorageModePrivate &&
        dstTex->faces && (NSUInteger)dstLevel < dstTex->num_levels) {

        /* Check that dst has CPU data for this level */
        TextureLevel *dstLvl0 = (dstTex->faces[0].levels) ?
            &dstTex->faces[0].levels[dstLevel] : NULL;
        if (dstLvl0 && dstLvl0->data && dstLvl0->pitch > 0 && dstLvl0->width > 0) {
            NSUInteger dstMetalBpp = mglMetalReadbackBytesPerPixel(dstTexture.pixelFormat);
            size_t dstCpuBpp = dstLvl0->pitch / dstLvl0->width;
            if (dstMetalBpp > 0 && dstCpuBpp == dstMetalBpp) {
                [self synchronizeRenderPassForTextureReadback:dstTexture
                                                       reason:"copyImageSubData.blitReadback"];
                [self flushCommandBuffer: YES];
                dstBottomOrigin = !dstTex->is_render_target ||
                    mglRTWriteAuthorityIsCurrentAndUsesOriginal(dstTex);
                dstPhysicalY = dstBottomOrigin
                    ? (NSUInteger)dstY
                    : dstLevelHeight - ((NSUInteger)dstY + (NSUInteger)height);

                NSUInteger copyWidth = MAX((NSUInteger)width, 1u);
                NSUInteger copyHeight = MAX((NSUInteger)height, 1u);
                NSUInteger numSlices = MAX((NSUInteger)depth, 1u);
                NSUInteger rowBytes = copyWidth * dstMetalBpp;
                NSUInteger imageBytes = rowBytes * copyHeight;
                void *stagingBuf = malloc(imageBytes);

                if (stagingBuf) {
                    bool readbackOK = true;
                    for (NSUInteger s = 0; s < numSlices && readbackOK; s++) {
                        NSUInteger dstMtlSlice = 0;
                        GLuint dstFace = 0;
                        MTLRegion dstRegion;

                        if (dstType == MTLTextureTypeCube ||
                            dstType == MTLTextureTypeCubeArray) {
                            dstMtlSlice = ((NSUInteger)dstZ + s) % 6;
                            dstFace = (GLuint)dstMtlSlice;
                            dstRegion = MTLRegionMake2D((NSUInteger)dstX,
                                                        dstPhysicalY,
                                                        copyWidth, copyHeight);
                        } else if (dstType == MTLTextureType2DArray) {
                            dstMtlSlice = (NSUInteger)dstZ + s;
                            dstFace = 0;
                            dstRegion = MTLRegionMake2D((NSUInteger)dstX,
                                                        dstPhysicalY,
                                                        copyWidth, copyHeight);
                        } else {
                            dstMtlSlice = 0;
                            dstFace = 0;
                            dstRegion = MTLRegionMake2D((NSUInteger)dstX,
                                                        dstPhysicalY,
                                                        copyWidth, copyHeight);
                        }

                        @try {
                            [dstTexture getBytes:stagingBuf
                                      bytesPerRow:rowBytes
                                    bytesPerImage:imageBytes
                                       fromRegion:dstRegion
                                      mipmapLevel:(NSUInteger)dstLevel
                                            slice:dstMtlSlice];
                        } @catch (NSException *exception) {
                            NSLog(@"MGL WARNING: blit readback getBytes failed: %@",
                                  exception);
                            readbackOK = false;
                            break;
                        }

                        /* Update dst CPU data for this slice */
                        TextureLevel *curDstLvl = (dstFace < 6 &&
                            dstTex->faces[dstFace].levels) ?
                            &dstTex->faces[dstFace].levels[dstLevel] : NULL;
                        if (curDstLvl && curDstLvl->data && curDstLvl->pitch > 0 &&
                            curDstLvl->width > 0) {
                            size_t curCpuBpp = curDstLvl->pitch / curDstLvl->width;
                            if (curCpuBpp == dstMetalBpp) {
                                size_t slicePitch = curDstLvl->pitch *
                                                    MAX(curDstLvl->height, 1u);
                                size_t dstSliceOff = 0;
                                if (dstType == MTLTextureType2DArray) {
                                    dstSliceOff = ((NSUInteger)dstZ + s) * slicePitch;
                                }
                                for (NSUInteger y = 0; y < copyHeight; y++) {
                                    NSUInteger cpuRow = dstBottomOrigin ? y : copyHeight - 1u - y;
                                    size_t dstOff = dstSliceOff +
                                        ((NSUInteger)dstY + cpuRow) * curDstLvl->pitch +
                                        (NSUInteger)dstX * dstMetalBpp;
                                    if (dstOff + rowBytes <= curDstLvl->data_size) {
                                        memcpy((uint8_t *)(uintptr_t)curDstLvl->data + dstOff,
                                               (const uint8_t *)stagingBuf + y * rowBytes,
                                               rowBytes);
                                    }
                                }
                            }
                        }
                    }
                    free(stagingBuf);

                    if (readbackOK) {
                        /* CPU data is now correct — clear authoritative flag */
                        for (int f = 0; f < 6; f++) {
                            if (dstTex->faces[f].levels) {
                                dstTex->faces[f].levels[dstLevel].metal_data_authoritative = GL_FALSE;
                            }
                        }
                        readbackDone = true;
                    }
                }
            }
        }
    }

    /* Format-converting readback fallback for bpp mismatch cases (e.g.
     * R3_G3_B2, RGB12, RGB32F where CPU bpp != Metal bpp).  Read the
     * blitted region from dst Metal and convert to CPU storage format
     * so that CPU data is authoritative without setting per-texture
     * metal_data_authoritative (which would corrupt non-blitted levels). */
    if (!readbackDone &&
        dstType != MTLTextureType3D &&
        dstTexture.storageMode != MTLStorageModePrivate &&
        dstTex->faces && (NSUInteger)dstLevel < dstTex->num_levels) {

        GLenum cpuFormat = 0, cpuType = 0;
        if (mglGetCPUFormatTypeForInternalFormat(dstTex->internalformat,
                                                  &cpuFormat, &cpuType)) {
            TextureLevel *dstLvl0 = (dstTex->faces[0].levels) ?
                &dstTex->faces[0].levels[dstLevel] : NULL;
            if (dstLvl0 && dstLvl0->data && dstLvl0->pitch > 0 &&
                dstLvl0->width > 0) {
                NSUInteger dstMetalBpp = mglMetalReadbackBytesPerPixel(dstTexture.pixelFormat);
                NSUInteger cpuBpp = (NSUInteger)sizeForFormatType(cpuFormat, cpuType);
                if (dstMetalBpp > 0 && cpuBpp > 0) {
                    [self synchronizeRenderPassForTextureReadback:dstTexture
                                                           reason:"copyImageSubData.fmtConvReadback"];
                    [self flushCommandBuffer: YES];
                    dstBottomOrigin = !dstTex->is_render_target ||
                        mglRTWriteAuthorityIsCurrentAndUsesOriginal(dstTex);
                    dstPhysicalY = dstBottomOrigin
                        ? (NSUInteger)dstY
                        : dstLevelHeight - ((NSUInteger)dstY + (NSUInteger)height);

                    NSUInteger copyWidth = MAX((NSUInteger)width, 1u);
                    NSUInteger copyHeight = MAX((NSUInteger)height, 1u);
                    NSUInteger numSlices = MAX((NSUInteger)depth, 1u);
                    NSUInteger metalRowBytes = copyWidth * dstMetalBpp;
                    NSUInteger metalImageBytes = metalRowBytes * copyHeight;
                    NSUInteger cpuRowBytes = copyWidth * cpuBpp;
                    void *metalStaging = malloc(metalImageBytes);
                    void *cpuStaging = malloc(cpuRowBytes * copyHeight);

                    if (metalStaging && cpuStaging) {
                        bool fmtReadbackOK = true;
                        for (NSUInteger s = 0; s < numSlices && fmtReadbackOK; s++) {
                            NSUInteger dstMtlSlice = 0;
                            MTLRegion dstRegion;
                            if (dstType == MTLTextureTypeCube ||
                                dstType == MTLTextureTypeCubeArray) {
                                dstMtlSlice = ((NSUInteger)dstZ + s) % 6;
                                dstRegion = MTLRegionMake2D((NSUInteger)dstX,
                                                            dstPhysicalY,
                                                            copyWidth, copyHeight);
                            } else if (dstType == MTLTextureType2DArray) {
                                dstMtlSlice = (NSUInteger)dstZ + s;
                                dstRegion = MTLRegionMake2D((NSUInteger)dstX,
                                                            dstPhysicalY,
                                                            copyWidth, copyHeight);
                            } else {
                                dstMtlSlice = 0;
                                dstRegion = MTLRegionMake2D((NSUInteger)dstX,
                                                            dstPhysicalY,
                                                            copyWidth, copyHeight);
                            }

                            @try {
                                [dstTexture getBytes:metalStaging
                                          bytesPerRow:metalRowBytes
                                        bytesPerImage:metalImageBytes
                                           fromRegion:dstRegion
                                          mipmapLevel:(NSUInteger)dstLevel
                                                slice:dstMtlSlice];
                            } @catch (NSException *exception) {
                                NSLog(@"MGL WARNING: fmt-conv readback getBytes failed: %@",
                                      exception);
                                fmtReadbackOK = false;
                                break;
                            }

                            /* Convert from Metal format to CPU format */
                            if (!mglMetalCopyBGRA8CompatibleTextureBytesToGL(
                                    (const uint8_t *)metalStaging,
                                    metalRowBytes,
                                    (uint8_t *)cpuStaging,
                                    cpuRowBytes,
                                    copyWidth, copyHeight,
                                    dstTexture.pixelFormat,
                                    cpuFormat, cpuType, NO)) {
                                NSLog(@"MGL WARNING: fmt-conv readback conversion failed for fmt=0x%x",
                                      (unsigned)dstTex->internalformat);
                                fmtReadbackOK = false;
                                break;
                            }

                            /* Write to dst CPU data for this slice */
                            GLuint dstFace = 0;
                            if (dstType == MTLTextureTypeCube ||
                                dstType == MTLTextureTypeCubeArray) {
                                dstFace = (GLuint)(((NSUInteger)dstZ + s) % 6);
                            }
                            TextureLevel *curDstLvl = (dstFace < 6 &&
                                dstTex->faces[dstFace].levels) ?
                                &dstTex->faces[dstFace].levels[dstLevel] : NULL;
                            if (curDstLvl && curDstLvl->data && curDstLvl->pitch > 0 &&
                                curDstLvl->width > 0) {
                                size_t curCpuBpp = curDstLvl->pitch / curDstLvl->width;
                                if (curCpuBpp == cpuBpp) {
                                    size_t slicePitch = curDstLvl->pitch *
                                                        MAX(curDstLvl->height, 1u);
                                    size_t dstSliceOff = 0;
                                    if (dstType == MTLTextureType2DArray) {
                                        dstSliceOff = ((NSUInteger)dstZ + s) * slicePitch;
                                    }
                                    for (NSUInteger y = 0; y < copyHeight; y++) {
                                        NSUInteger cpuRow = dstBottomOrigin ? y : copyHeight - 1u - y;
                                        size_t dstOff = dstSliceOff +
                                            ((NSUInteger)dstY + cpuRow) * curDstLvl->pitch +
                                            (NSUInteger)dstX * cpuBpp;
                                        if (dstOff + cpuRowBytes <= curDstLvl->data_size) {
                                            memcpy((uint8_t *)(uintptr_t)curDstLvl->data + dstOff,
                                                   (const uint8_t *)cpuStaging + y * cpuRowBytes,
                                                   cpuRowBytes);
                                        }
                                    }
                                }
                            }
                        }

                        if (fmtReadbackOK) {
                            for (int f = 0; f < 6; f++) {
                                if (dstTex->faces[f].levels) {
                                    dstTex->faces[f].levels[dstLevel].metal_data_authoritative = GL_FALSE;
                                }
                            }
                            readbackDone = true;
                        }
                    }
                    free(metalStaging);
                    free(cpuStaging);
                }
            }
        }
    }
    return readbackDone ? YES : NO;
}

-(void)mtlCopyImageSubData:(GLMContext)glm_ctx
                 srcTexture:(Texture *)srcTex
                  srcLevel:(GLint)srcLevel
                      srcX:(GLint)srcX
                      srcY:(GLint)srcY
                      srcZ:(GLint)srcZ
                 dstTexture:(Texture *)dstTex
                  dstLevel:(GLint)dstLevel
                      dstX:(GLint)dstX
                      dstY:(GLint)dstY
                      dstZ:(GLint)dstZ
                     width:(GLsizei)width
                    height:(GLsizei)height
                    depth:(GLsizei)depth
{
    ctx = glm_ctx;

    if (!srcTex || !dstTex || width <= 0 || height <= 0 || depth <= 0) {
        return;
    }

    /* Ensure both textures have Metal backing and all pending CPU data
     * uploads are flushed.  Always call bindMTLTexture (not just when
     * mtl_data is NULL) so that dirty bits from recent glTexImage*D
     * calls are processed — otherwise non-blitted mip levels may be
     * missing from the Metal texture, causing readback to return stale
     * or zero data after metal_data_authoritative is set. */
    if (![self bindMTLTexture:srcTex]) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return;
    }
    if (![self bindMTLTexture:dstTex]) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return;
    }

    id<MTLTexture> srcTexture = (__bridge id<MTLTexture>)(srcTex->mtl_data);
    id<MTLTexture> dstTexture = (__bridge id<MTLTexture>)(dstTex->mtl_data);
    if (!srcTexture || !dstTexture) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
        return;
    }

    MTLTextureType srcType = srcTexture.textureType;
    MTLTextureType dstType = dstTexture.textureType;

    if ([self copyImageSubDataCpuToCpu:glm_ctx
                                srcTex:srcTex
                            srcTexture:srcTexture
                               srcType:srcType
                              srcLevel:srcLevel
                                  srcX:srcX srcY:srcY srcZ:srcZ
                                dstTex:dstTex
                            dstTexture:dstTexture
                               dstType:dstType
                              dstLevel:dstLevel
                                  dstX:dstX dstY:dstY dstZ:dstZ
                                 width:width height:height depth:depth]) {
        return;
    }

    if ([self copyImageSubDataFormatConversion:glm_ctx
                                        srcTex:srcTex
                                    srcTexture:srcTexture
                                       srcType:srcType
                                      srcLevel:srcLevel
                                          srcX:srcX srcY:srcY srcZ:srcZ
                                        dstTex:dstTex
                                    dstTexture:dstTexture
                                       dstType:dstType
                                      dstLevel:dstLevel
                                          dstX:dstX dstY:dstY dstZ:dstZ
                                         width:width height:height depth:depth]) {
        return;
    }

    if ((NSUInteger)srcLevel >= srcTexture.mipmapLevelCount ||
        (NSUInteger)dstLevel >= dstTexture.mipmapLevelCount) {
        mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_VALUE);
        return;
    }

    RETURN_ON_FAILURE([self processGLState: false]);
    [self endRenderEncoding];
    RETURN_ON_FAILURE([self ensureWritableCommandBuffer:"mtlCopyImageSubData"]);

    if ([self copyImageSubData3DFallback:glm_ctx
                                    srcTex:srcTex
                                srcTexture:srcTexture
                                   srcType:srcType
                                  srcLevel:srcLevel
                                      srcX:srcX srcY:srcY srcZ:srcZ
                                    dstTex:dstTex
                                dstTexture:dstTexture
                                   dstType:dstType
                                  dstLevel:dstLevel
                                      dstX:dstX dstY:dstY dstZ:dstZ
                                     width:width height:height depth:depth]) {
        return;
    }

    /* For cube / cube-array / 2D-array / 1D-array targets, srcZ selects
     * the slice.  For 3D textures, srcZ is the depth origin. */
    NSUInteger srcSlice = 0;
    NSUInteger dstSlice = 0;
    NSUInteger srcDepthPlane = 0;
    NSUInteger dstDepthPlane = 0;
    NSUInteger copyDepth = MAX((NSUInteger)depth, 1u);

    if (srcType == MTLTextureType3D) {
        srcDepthPlane = (NSUInteger)srcZ;
        srcSlice = 0;
    } else {
        srcSlice = (NSUInteger)srcZ;
        srcDepthPlane = 0;
    }

    if (dstType == MTLTextureType3D) {
        dstDepthPlane = (NSUInteger)dstZ;
        dstSlice = 0;
    } else {
        dstSlice = (NSUInteger)dstZ;
        dstDepthPlane = 0;
    }

    /* Determine iteration count and per-blit depth.
     * 3D → 3D: single blit with full depth (sourceSize.z = copyDepth).
     * All other combinations: loop over depth, copying one slice/plane
     * per iteration (sourceSize.z = 1). */
    NSUInteger iterations;
    NSUInteger srcSizeDepth;

    if (srcType == MTLTextureType3D && dstType == MTLTextureType3D) {
        iterations = 1u;
        srcSizeDepth = copyDepth;
    } else {
        iterations = copyDepth;
        srcSizeDepth = 1u;
    }

    /* Debug: read source renderbuffer data before blit to verify it has content */
    if (srcTex->is_render_target || dstTex->is_render_target) {
        [self synchronizeRenderPassForTextureReadback:srcTexture reason:"copyImageSubData.srcCheck"];
        [self endRenderEncoding];
    }

    /* Resolve origins after pending render-pass clears have been recorded.
     * CopyImageSubData coordinates name GL texel rows.  RTs can use either
     * GL-bottom-origin storage or Metal-top-origin storage; ordinary textures
     * are stored in GL-bottom-origin order. */
    BOOL srcBottomOrigin = !srcTex->is_render_target ||
        mglRTWriteAuthorityIsCurrentAndUsesOriginal(srcTex);
    BOOL dstBottomOrigin = !dstTex->is_render_target ||
        mglRTWriteAuthorityIsCurrentAndUsesOriginal(dstTex);
    NSUInteger srcLevelHeight = MAX((NSUInteger)1u, srcTexture.height >> (NSUInteger)srcLevel);
    NSUInteger dstLevelHeight = MAX((NSUInteger)1u, dstTexture.height >> (NSUInteger)dstLevel);
    NSUInteger sourcePhysicalY = srcBottomOrigin
        ? (NSUInteger)srcY
        : srcLevelHeight - ((NSUInteger)srcY + (NSUInteger)height);
    NSUInteger destinationPhysicalY = dstBottomOrigin
        ? (NSUInteger)dstY
        : dstLevelHeight - ((NSUInteger)dstY + (NSUInteger)height);

    if (mglEnvFlagEnabled("MGL_TRACE_COPYIMAGE") ||
        (mglEnvFlagEnabled("MGL_CAPTURE_DEPTH_READ") &&
         (mglMetalPixelFormatHasDepth(srcTexture.pixelFormat) ||
          mglMetalPixelFormatHasDepth(dstTexture.pixelFormat)))) {
        static unsigned s_depthCopyTraceCount = 0;
        if (s_depthCopyTraceCount < 16u) {
            s_depthCopyTraceCount++;
            NSLog(@"MGL COPYIMAGE trace=%u src=%u dst=%u srcOrigin=%@ dstOrigin=%@ srcRT=%d dstRT=%d srcAuth=0x%x dstAuth=0x%x srcVer=%u dstVer=%u srcLevel=%d dstLevel=%d srcGLY=%d dstGLY=%d srcPhysicalY=%lu dstPhysicalY=%lu width=%d height=%d depth=%d srcFmt=%lu dstFmt=%lu",
                  s_depthCopyTraceCount,
                  (unsigned)srcTex->name,
                  (unsigned)dstTex->name,
                  srcBottomOrigin ? @"GL-bottom" : @"Metal-top",
                  dstBottomOrigin ? @"GL-bottom" : @"Metal-top",
                  srcTex->is_render_target ? 1 : 0,
                  dstTex->is_render_target ? 1 : 0,
                  (unsigned)srcTex->mtl_render_yflip_authority,
                  (unsigned)dstTex->mtl_render_yflip_authority,
                  (unsigned)srcTex->mtl_render_target_write_version,
                  (unsigned)dstTex->mtl_render_target_write_version,
                  (int)srcLevel,
                  (int)dstLevel,
                  (int)srcY,
                  (int)dstY,
                  (unsigned long)sourcePhysicalY,
                  (unsigned long)destinationPhysicalY,
                  (int)width,
                  (int)height,
                  (int)depth,
                  (unsigned long)srcTexture.pixelFormat,
                  (unsigned long)dstTexture.pixelFormat);
        }
    }

    NSUInteger rawPixelSize = mglCopyImageRawPixelSize(srcTexture.pixelFormat);
    BOOL useRawFlip = srcBottomOrigin != dstBottomOrigin &&
        srcType == MTLTextureType2D && dstType == MTLTextureType2D &&
        srcTexture.sampleCount == 1u && dstTexture.sampleCount == 1u &&
        srcTexture.pixelFormat == dstTexture.pixelFormat && rawPixelSize != 0u &&
        srcTexture != dstTexture && !srcTexture.framebufferOnly && !dstTexture.framebufferOnly &&
        srcTexture.storageMode != MTLStorageModeMemoryless && dstTexture.storageMode != MTLStorageModeMemoryless &&
        depth == 1 && height >= 32 && mglEnvFlagEnabledDefaultOn("MGL_COPYIMAGE_GPU_FLIP");
    if (useRawFlip) {
        if (![self copyImageFlippedRowsFromTexture:srcTexture level:(NSUInteger)srcLevel
            origin:MTLOriginMake((NSUInteger)srcX, sourcePhysicalY, 0)
            toTexture:dstTexture level:(NSUInteger)dstLevel
            origin:MTLOriginMake((NSUInteger)dstX, destinationPhysicalY, 0)
            size:MTLSizeMake((NSUInteger)width, (NSUInteger)height, 1)
            bytesPerPixel:rawPixelSize]) {
            mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
            return;
        }
    } else {
        id<MTLBlitCommandEncoder> blitEncoder = mglProfileBlit(_currentCommandBuffer, __func__, __LINE__);
        if (!blitEncoder) {
            NSLog(@"MGL ERROR: mtlCopyImageSubData failed to create blit encoder");
            mglDispatchError(glm_ctx, __FUNCTION__, GL_OUT_OF_MEMORY);
            return;
        }

        @try {
            for (NSUInteger i = 0; i < iterations; i++) {
                NSUInteger curSrcSlice = srcSlice;
                NSUInteger curSrcDepth = srcDepthPlane;
                NSUInteger curDstSlice = dstSlice;
                NSUInteger curDstDepth = dstDepthPlane;

                if (srcType == MTLTextureType3D && dstType != MTLTextureType3D) {
                    /* 3D -> 2D/array: read depth plane i from src */
                    curSrcDepth = srcDepthPlane + i;
                    curSrcSlice = 0;
                    curDstSlice = dstSlice + i;
                } else if (srcType != MTLTextureType3D && dstType == MTLTextureType3D) {
                    /* 2D/array -> 3D: read slice i from src, write to dst depth */
                    curSrcSlice = srcSlice + i;
                    curDstDepth = dstDepthPlane + i;
                    curDstSlice = 0;
                } else if (srcType != MTLTextureType3D && dstType != MTLTextureType3D) {
                    /* 2D/array -> 2D/array: copy slice i to slice i */
                    curSrcSlice = srcSlice + i;
                    curDstSlice = dstSlice + i;
                }
                /* For 3D → 3D, single blit with srcSizeDepth = copyDepth */

                if (srcBottomOrigin == dstBottomOrigin) {
                    [blitEncoder copyFromTexture:srcTexture
                                      sourceSlice:curSrcSlice
                                      sourceLevel:(NSUInteger)srcLevel
                                     sourceOrigin:MTLOriginMake((NSUInteger)srcX,
                                                                sourcePhysicalY,
                                                                curSrcDepth)
                                       sourceSize:MTLSizeMake((NSUInteger)width,
                                                              (NSUInteger)height,
                                                              srcSizeDepth)
                                         toTexture:dstTexture
                                  destinationSlice:curDstSlice
                                  destinationLevel:(NSUInteger)dstLevel
                                 destinationOrigin:MTLOriginMake((NSUInteger)dstX,
                                                                 destinationPhysicalY,
                                                                 curDstDepth)];
                } else {
                    /* Metal blits preserve row order.  Copy one physical row at a
                     * time to map matching GL rows when source and destination
                     * storage origins differ. */
                    for (NSUInteger row = 0; row < (NSUInteger)height; row++) {
                        NSUInteger srcRowY = srcBottomOrigin
                            ? (NSUInteger)srcY + row
                            : srcLevelHeight - 1u - ((NSUInteger)srcY + row);
                        NSUInteger dstRowY = dstBottomOrigin
                            ? (NSUInteger)dstY + row
                            : dstLevelHeight - 1u - ((NSUInteger)dstY + row);
                        [blitEncoder copyFromTexture:srcTexture
                                          sourceSlice:curSrcSlice
                                          sourceLevel:(NSUInteger)srcLevel
                                         sourceOrigin:MTLOriginMake((NSUInteger)srcX,
                                                                    srcRowY,
                                                                    curSrcDepth)
                                           sourceSize:MTLSizeMake((NSUInteger)width, 1u, srcSizeDepth)
                                             toTexture:dstTexture
                                      destinationSlice:curDstSlice
                                      destinationLevel:(NSUInteger)dstLevel
                                     destinationOrigin:MTLOriginMake((NSUInteger)dstX,
                                                                     dstRowY,
                                                                     curDstDepth)];
                    }
                }
            }
            [blitEncoder endEncoding];
        } @catch (NSException *exception) {
            @try {
                [blitEncoder endEncoding];
            } @catch (NSException *endException) {
                NSLog(@"MGL WARNING: mtlCopyImageSubData failed to end blit encoder: %@",
                      endException);
            }
            NSLog(@"MGL ERROR: mtlCopyImageSubData blit failed: %@", exception);
            mglDispatchError(glm_ctx, __FUNCTION__, GL_INVALID_OPERATION);
            return;
        }

    }

    mglInvalidateSampledCopiesForTextureLevel(dstTex, (GLuint)dstLevel);

    /* Keep GPU copies in order on the current command buffer. CPU readback
     * below synchronizes and waits when it actually needs the copied bytes;
     * a GPU-only destination does not require a separate submission here. */

    bool readbackDone = [self copyImageSubDataPostBlitReadback:dstTex
                                                        dstTexture:dstTexture
                                                           dstType:dstType
                                                          dstLevel:dstLevel
                                                              dstX:dstX dstY:dstY dstZ:dstZ
                                                             width:width height:height depth:depth];

    /* Fallback: set per-texture authoritative for 3D destinations or
     * readback failure (e.g. bpp mismatch between CPU and Metal formats).
     * For 3D destinations with bpp mismatch, use per-level authoritative
     * instead of per-texture — the 3D texture's CPU data was uploaded to
     * Metal with format expansion at creation time, so non-blitted regions
     * can be correctly read back from Metal.  Per-level avoids corrupting
     * other mipmap levels ("wrong mipmap level" error). */
    if (!readbackDone) {
        if (dstType == MTLTextureType3D &&
            dstTex->faces && (NSUInteger)dstLevel < dstTex->num_levels &&
            dstTex->faces[0].levels) {
            dstTex->faces[0].levels[dstLevel].metal_data_authoritative = GL_TRUE;
        } else {
            dstTex->metal_data_authoritative = GL_TRUE;
        }
    }
}

@end
