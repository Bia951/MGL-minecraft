#import "MGLRenderer_Private.h"
#import "mgl_resolved_texture_bindings.h"
#import "MGLRenderer+ArgumentBuffer_Private.h"
#import "MGLRenderer+Draw_Private.h"
#import "mgl_frame_activity.h"
#import "mgl_byte_hash.h"

@implementation MGLRenderer (TextureBindings)

static const NSUInteger kMaxFragmentSamplerSlots = 16;

#define MGL_ABORT_TBIND_IF_ENCODER_CLOSED() do { \
    if (!_currentRenderEncoder) { \
        if (ctx) { \
            ctx->state.dirty_bits |= (DIRTY_TEX | DIRTY_TEX_BINDING | DIRTY_RENDER_STATE); \
        } \
        return false; \
    } \
} while (0)

- (bool) bindTexturesToCurrentRenderEncoder
{
    id<MTLRenderCommandEncoder> bindingEncoder = _currentRenderEncoder;
    static uint64_t s_bindTexturesCallCount = 0;
    uint64_t bindCall = ++s_bindTexturesCallCount;
    bool traceBind = mglShouldTraceCall(bindCall);
    GLuint vertexSampledCount = 0;
    GLuint vertexBoundTextures = 0;
    GLuint vertexFallbackTextures = 0;
    GLuint boundSampledTextures = 0;
    GLuint nilSampledTextures = 0;
    GLuint fallbackSampledTextures = 0;
    GLuint boundSampledSamplers = 0;
    Program *vertexProgram = NULL;
    Program *fragmentProgram = NULL;
    GLuint vertexProgramName = 0u;
    GLuint fragmentProgramName = 0u;

    if (!_currentRenderEncoder) {
        // No active render encoder yet (or it was rotated). Texture/sampler binding
        // can be deferred until the next encoder is created.
        return true;
    }

    /*
     * This array is the per-draw sampler snapshot used later by replay logging
     * and by the RT-sampled-copy cull bypass decision.  Do not let bindings from
     * the previous program survive in slots the current program does not touch.
     */
    if (mglTraceLogIsEnabled()) {
        mglTraceFragmentTextureTraceBindings("CLEAR",
                                             "bind_textures_begin",
                                             _fragmentTextureTraceBindings,
                                             TEXTURE_UNITS,
                                             ctx ? mglCurrentRenderProgramKey(ctx) : 0u,
                                             _pipelineProgramName);
    }
    memset(_fragmentTextureTraceBindings, 0, sizeof(_fragmentTextureTraceBindings));


    vertexProgram = mglResolveProgramForStageFromState(ctx, _VERTEX_SHADER);
    fragmentProgram = mglResolveProgramForStageFromState(ctx, _FRAGMENT_SHADER);
    vertexProgramName = vertexProgram ? vertexProgram->name : mglCurrentRenderProgramKey(ctx);
    fragmentProgramName = fragmentProgram ? fragmentProgram->name : mglCurrentRenderProgramKey(ctx);

    id<MTLSamplerState> defaultSampler = [self fallbackSamplerState];
    if (defaultSampler) {
        NSUInteger warmupCount = TEXTURE_UNITS;
        if (warmupCount > kMaxFragmentSamplerSlots) {
            warmupCount = kMaxFragmentSamplerSlots;
        }
        for (NSUInteger s = 0; s < warmupCount; s++) {
            [self setVertexSamplerStateIfNeeded:defaultSampler atIndex:s];
            [self setFragmentSamplerStateIfNeeded:defaultSampler atIndex:s];
        }
    }


    GLuint sampledCount = 0;
    GLuint separateSamplerCount = 0;
    GLuint boundSeparateSamplers = 0;

    // Metal validates every active stage resource. Bind vertex-stage sampled
    // images as well, even though most Minecraft pipelines only sample in FS.
    vertexSampledCount = [self getProgramBindingCount:_VERTEX_SHADER type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE];
    if (![self bindVertexSampledTexturesToEncoder:vertexProgram
                                  vertexProgramName:vertexProgramName
                                     defaultSampler:defaultSampler
                                            bindCall:bindCall
                                          traceBind:traceBind
                                  vertexSampledCount:vertexSampledCount
                                         boundCount:&vertexBoundTextures
                                      fallbackCount:&vertexFallbackTextures]) {
        return false;
    }

    // Bind sampled images (texture + sampler).
    if (![self bindFragmentSampledTexturesToEncoder:fragmentProgram
                                  fragmentProgramName:fragmentProgramName
                                     vertexProgramName:vertexProgramName
                                        defaultSampler:defaultSampler
                                               bindCall:bindCall
                                             traceBind:traceBind
                                  boundSampledTextures:&boundSampledTextures
                                    nilSampledTextures:&nilSampledTextures
                               fallbackSampledTextures:&fallbackSampledTextures
                                 boundSampledSamplers:&boundSampledSamplers
                                            sampledCount:&sampledCount]) {
        return false;
    }

    /* Vertex/Fragment-stage storage image binding. */
    if (![self bindStorageImagesToEncoder:vertexProgram
                          fragmentProgram:fragmentProgram]) {
        return false;
    }

    // Bind separate samplers explicitly.
    [self bindSeparateSamplersAndArrayTextures:vertexProgram
                              fragmentProgram:fragmentProgram
                        fragmentProgramName:fragmentProgramName
                          vertexProgramName:vertexProgramName
                             defaultSampler:defaultSampler
                                    bindCall:bindCall
                                  traceBind:traceBind
                         separateSamplerCount:&separateSamplerCount
                           boundSeparateSamplers:&boundSeparateSamplers];

    BOOL interestingTextureBind =
        (sampledCount > 0 && boundSampledTextures == 0) ||
        fallbackSampledTextures > 0 ||
        vertexFallbackTextures > 0;
    BOOL logTextureSummary = traceBind;
    if (interestingTextureBind) {
        static uint64_t s_interestingTextureSummaryCount = 0;
        uint64_t hit = ++s_interestingTextureSummaryCount;
        if (hit <= 64ull || (hit % 512ull) == 0ull) {
            logTextureSummary = YES;
        }
    }
    if (logTextureSummary) {
        GLuint programName = mglCurrentRenderProgramKey(ctx);
        MGLTraceNSLog(@"MGL TRACE texbind.summary call=%llu program=%u vertexSampled=%u vertexBoundTex=%u vertexFallback=%u sampled=%u boundTex=%u nilTex=%u fallbackTex=%u sampledSamplers=%u separateSamplers=%u boundSeparate=%u",
              (unsigned long long)bindCall,
              (unsigned)programName,
              (unsigned)vertexSampledCount,
              (unsigned)vertexBoundTextures,
              (unsigned)vertexFallbackTextures,
              (unsigned)sampledCount,
              (unsigned)boundSampledTextures,
              (unsigned)nilSampledTextures,
              (unsigned)fallbackSampledTextures,
              (unsigned)boundSampledSamplers,
              (unsigned)separateSamplerCount,
              (unsigned)boundSeparateSamplers);
    }

    /* A sampled-copy refresh may close and recreate the encoder while
     * retaining a non-nil encoder pointer. Earlier bindings belong to the
     * old encoder; the caller must replay the complete texture set. */
    return _currentRenderEncoder == bindingEncoder;
}

- (bool)bindVertexSampledTexturesToEncoder:(Program *)vertexProgram
                          vertexProgramName:(GLuint)vertexProgramName
                             defaultSampler:(id<MTLSamplerState>)defaultSampler
                                    bindCall:(uint64_t)bindCall
                                  traceBind:(bool)traceBind
                          vertexSampledCount:(GLuint)vertexSampledCount
                                 boundCount:(GLuint *)boundCount
                              fallbackCount:(GLuint *)fallbackCount
{
    GLuint vertexBoundTextures = *boundCount;
    GLuint vertexFallbackTextures = *fallbackCount;

    for (GLuint i = 0; i < vertexSampledCount; i++)
    {
        GLuint spirvBinding = [self getProgramBinding:_VERTEX_SHADER type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE index:(int)i];
        GLuint glBinding = [self getProgramGLBinding:_VERTEX_SHADER type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE index:(int)i];
        if (spirvBinding >= TEXTURE_UNITS || glBinding >= TEXTURE_UNITS) {
            continue;
        }
        Program *currentProgram = vertexProgram;
        SpirvResource *sampledResource = NULL;
        const char *sampledName = "";
        if (currentProgram &&
            i < currentProgram->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_SAMPLED_IMAGE].count) {
            sampledResource = &currentProgram->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_SAMPLED_IMAGE].list[i];
            sampledName = sampledResource->name;
        }
        if (mglShouldSkipStageTextureResource(currentProgram,
                                              _VERTEX_SHADER,
                                              SPVC_RESOURCE_TYPE_SAMPLED_IMAGE,
                                              sampledResource)) {
            continue;
        }
        GLuint textureUnit = [self textureUnitForSampledResource:sampledResource
                                                    metalBinding:spirvBinding
                                                           stage:_VERTEX_SHADER];
        MTLTextureType expectedType = [self getProgramExpectedTextureType:_VERTEX_SHADER
                                                                      type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                                     index:(int)i];
        MTLTextureType lookupType = [self getProgramDeclaredTextureType:_VERTEX_SHADER
                                                                    type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                                   index:(int)i];
        MGLTextureDataKind expectedKind = [self getProgramExpectedTextureDataKind:_VERTEX_SHADER
                                                                             type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                                            index:(int)i];
        Texture *ptr = [self textureForSampledResource:sampledResource
                                          metalBinding:spirvBinding
                                                  stage:_VERTEX_SHADER
                                           expectedType:(lookupType ? lookupType : expectedType)];
        id<MTLTexture> texture = nil;
        id<MTLSamplerState> sampler = defaultSampler;
        BOOL usedTypeFallback = NO;

        if (ptr) {
            RETURN_FALSE_ON_FAILURE([self bindMTLTexture:ptr]);
            MGL_ABORT_TBIND_IF_ENCODER_CLOSED();
            if (ptr->mtl_data) {
                texture = (__bridge id<MTLTexture>)(ptr->mtl_data);
                texture = mglSampledTextureViewForBaseLevel(ptr, texture);
                if (expectedKind == MGLTextureDataKindFloat && mglMetalPixelFormatHasDepth(texture.pixelFormat)) {
                    texture = mglSampledTextureViewForBaseLevel(ptr, [self depthReadTextureForObject:ptr program:currentProgram]);
                } else if (expectedKind == MGLTextureDataKindDepth) {
                    texture = mglSampledTextureViewForBaseLevel(ptr, [self depthCompareTextureForObject:ptr program:currentProgram]);
                }
            }
            if (texture && expectedType != 0 && texture.textureType != expectedType) {
                static uint64_t s_vertexTypeMismatchLogCount = 0;
                uint64_t hit = ++s_vertexTypeMismatchLogCount;
                if (hit <= 32ull || (hit % 512ull) == 0ull) {
                    NSLog(@"MGL TEX TYPE MISMATCH vertex binding=%u program=%u glTex=%u glTarget=0x%x mtlType=%lu expected=%lu hit=%llu",
                          (unsigned)spirvBinding,
                          (unsigned)vertexProgramName,
                          (unsigned)ptr->name,
                          (unsigned)ptr->target,
                          (unsigned long)texture.textureType,
                          (unsigned long)expectedType,
                          (unsigned long long)hit);
                }
                Program *dumpProgram = currentProgram;
                if (mglTraceLogIsEnabled()) {
                    mglWriteProgramMSLDump(dumpProgram,
                                           [NSString stringWithFormat:@"tex-type-mismatch-vertex-binding-%u", spirvBinding]);
                }
                texture = [self fallbackSampledTextureForExpectedType:expectedType dataKind:expectedKind];
                usedTypeFallback = YES;
            }
            if (texture &&
                !mglTexturePixelFormatCompatibleWithExpectedDataKind(texture.pixelFormat, expectedKind)) {
                static uint64_t s_vertexDataKindMismatchLogCount = 0;
                uint64_t hit = ++s_vertexDataKindMismatchLogCount;
                if (hit <= 32ull || (hit % 512ull) == 0ull) {
                    NSLog(@"MGL TEX DATA MISMATCH vertex binding=%u program=%u glTex=%u glTarget=0x%x format=%lu actualKind=%s expectedKind=%s expectedType=%lu hit=%llu",
                          (unsigned)spirvBinding,
                          (unsigned)vertexProgramName,
                          (unsigned)ptr->name,
                          (unsigned)ptr->target,
                          (unsigned long)texture.pixelFormat,
                          mglTextureDataKindName(mglTextureDataKindForPixelFormat(texture.pixelFormat)),
                          mglTextureDataKindName(expectedKind),
                          (unsigned long)expectedType,
                          (unsigned long long)hit);
                }
                Program *dumpProgram = currentProgram;
                if (mglTraceLogIsEnabled()) {
                    mglWriteProgramMSLDump(dumpProgram,
                                           [NSString stringWithFormat:@"tex-data-mismatch-vertex-binding-%u", spirvBinding]);
                }
                texture = [self fallbackSampledTextureForExpectedType:expectedType dataKind:expectedKind];
                usedTypeFallback = YES;
            }

            if (textureUnit < TEXTURE_UNITS && STATE(texture_samplers[textureUnit])) {
                Sampler *glSampler = STATE(texture_samplers[textureUnit]);
                if (glSampler->dirty_bits && glSampler->mtl_data) {
                    mglSafeReleaseMetalObj((void **)&glSampler->mtl_data);
                }
                if (glSampler->mtl_data == NULL) {
                    glSampler->mtl_data = (void *)CFBridgingRetain([self createMTLSamplerForTexParam:&glSampler->params target:ptr->target]);
                    glSampler->dirty_bits = 0;
                }
                sampler = (__bridge id<MTLSamplerState>)(glSampler->mtl_data);
                mglTraceLogExternal("VERT_SAMPLER_RESOLVE program=%u binding=%u unit=%u source=glSampler samplerName=%u minFilter=0x%x magFilter=0x%x wrapS=0x%x wrapT=0x%x minLod=%.3f maxLod=%.3f glTex=%u base=%u max=%u texSize=%ux%u boundSize=%lux%lu boundLevels=%lu",
                                    (unsigned)vertexProgramName,
                                    (unsigned)spirvBinding,
                                    (unsigned)textureUnit,
                                    (unsigned)glSampler->name,
                                    (unsigned)glSampler->params.min_filter,
                                    (unsigned)glSampler->params.mag_filter,
                                    (unsigned)glSampler->params.wrap_s,
                                    (unsigned)glSampler->params.wrap_t,
                                    (double)glSampler->params.min_lod,
                                    (double)glSampler->params.max_lod,
                                    (unsigned)ptr->name,
                                    (unsigned)ptr->params.base_level,
                                    (unsigned)ptr->params.max_level,
                                    (unsigned)ptr->width,
                                    (unsigned)ptr->height,
                                    (unsigned long)(texture ? texture.width : 0u),
                                    (unsigned long)(texture ? texture.height : 0u),
                                    (unsigned long)(texture ? texture.mipmapLevelCount : 0u));
            } else if (ptr->params.mtl_data) {
                sampler = (__bridge id<MTLSamplerState>)(ptr->params.mtl_data);
                mglTraceLogExternal("VERT_SAMPLER_RESOLVE program=%u binding=%u unit=%u source=texParamsFallback samplerName=0 minFilter=0x%x magFilter=0x%x wrapS=0x%x wrapT=0x%x minLod=%.3f maxLod=%.3f glTex=%u base=%u max=%u texSize=%ux%u boundSize=%lux%lu boundLevels=%lu",
                                    (unsigned)vertexProgramName,
                                    (unsigned)spirvBinding,
                                    (unsigned)textureUnit,
                                    (unsigned)ptr->params.min_filter,
                                    (unsigned)ptr->params.mag_filter,
                                    (unsigned)ptr->params.wrap_s,
                                    (unsigned)ptr->params.wrap_t,
                                    (double)ptr->params.min_lod,
                                    (double)ptr->params.max_lod,
                                    (unsigned)ptr->name,
                                    (unsigned)ptr->params.base_level,
                                    (unsigned)ptr->params.max_level,
                                    (unsigned)ptr->width,
                                    (unsigned)ptr->height,
                                    (unsigned long)(texture ? texture.width : 0u),
                                    (unsigned long)(texture ? texture.height : 0u),
                                    (unsigned long)(texture ? texture.mipmapLevelCount : 0u));
            }
        }

        /* Y-Flip Subsystem: unified decision for sampling a render target.
         *
         * NOTE: lazy refresh from bindTexturesToCurrentRenderEncoder was
         * removed — it re-enters the Metal render encoder during a flush and
         * crashes AGX.  See the fragment counterpart above. */
        if (!usedTypeFallback && ptr && ptr->is_render_target &&
            !mglRendererGLInternalFormatLooksDepthOrStencil(ptr->internalformat)) {
            MGLYFlipDecision yflip = mglDecideYFlipForSampledRT(ptr, currentProgram);
            if (mglTraceRTYFlipDiagnosticsEnabled()) {
                mglTraceLog("RT_YFLIP_DECISION stage=vertex program=%u name=%s binding=%u unit=%u tex=%u label=\"%s\" decision=%s(%d) authority=0x%x rtVer=%u copyVer=%u hasCopy=%d",
                            (unsigned)vertexProgramName,
                            sampledName ? sampledName : "",
                            (unsigned)spirvBinding,
                            (unsigned)textureUnit,
                            (unsigned)ptr->name,
                            mglTraceTextureLabel(ptr),
                            mglYFlipDecisionName(yflip),
                            (int)yflip,
                            (unsigned)ptr->mtl_render_yflip_authority,
                            (unsigned)ptr->mtl_render_target_write_version,
                            (unsigned)ptr->mtl_gl_sampled_write_version,
                            ptr->mtl_gl_sampled_data ? 1 : 0);
            }

            if (yflip == MGL_YFLIP_USE_SAMPLED_COPY) {
                BOOL boundSampledCopy = NO;
                if (ptr->mtl_gl_sampled_data &&
                    ptr->mtl_gl_sampled_write_version == ptr->mtl_render_target_write_version &&
                    mglTextureCanUseGLSampledRenderTargetCopy(ptr)) {
                    id<MTLTexture> sampledCopy = (__bridge id<MTLTexture>)(ptr->mtl_gl_sampled_data);
                    if (sampledCopy &&
                        (expectedType == 0 || sampledCopy.textureType == expectedType) &&
                        mglTexturePixelFormatCompatibleWithExpectedDataKind(sampledCopy.pixelFormat, expectedKind)) {
                        if (mglTraceLogIsEnabled()) {
                            mglTraceLog("RT_SAMPLE_COPY_BIND stage=vertex program=%u name=%s binding=%u unit=%u tex=%u label=\"%s\" original=%p copy=%p size=%lux%lu originalLevels=%lu copyLevels=%lu glLevels=%u mips=%u base=%u max=%u version=%u",
                                        (unsigned)vertexProgramName,
                                        sampledName ? sampledName : "",
                                        (unsigned)spirvBinding,
                                        (unsigned)textureUnit,
                                        (unsigned)ptr->name,
                                        mglTraceTextureLabel(ptr),
                                        texture,
                                        sampledCopy,
                                        (unsigned long)sampledCopy.width,
                                        (unsigned long)sampledCopy.height,
                                        (unsigned long)(texture ? texture.mipmapLevelCount : 0u),
                                        (unsigned long)sampledCopy.mipmapLevelCount,
                                        (unsigned)ptr->num_levels,
                                        (unsigned)ptr->mipmap_levels,
                                        (unsigned)ptr->params.base_level,
                                        (unsigned)ptr->params.max_level,
                                        (unsigned)ptr->mtl_gl_sampled_write_version);
                        }
                        texture = mglSampledTextureViewForBaseLevel(ptr, sampledCopy);
                        boundSampledCopy = YES;
                    }
                }
                if (!boundSampledCopy && mglTextureCanUseGLSampledRenderTargetCopy(ptr)) {
                    id<MTLTexture> repairedCopy =
                        [self freshGLSampledRenderTargetCopyForSampling:ptr
                                                                  source:texture
                                                                   stage:"vertex"
                                                                 program:vertexProgramName
                                                                 binding:spirvBinding
                                                                    unit:textureUnit
                                                            expectedType:expectedType
                                                            expectedKind:expectedKind];
                    if (repairedCopy) {
                        texture = mglSampledTextureViewForBaseLevel(ptr, repairedCopy);
                        boundSampledCopy = YES;
                    }
                }
                if (boundSampledCopy) mglAuditGLSampledCopy(ptr, "bind", 0u, "sample_binding");
                if (!boundSampledCopy && ptr->mtl_gl_sampled_data &&
                    !mglTextureCanUseGLSampledRenderTargetCopy(ptr)) {
                    mglLogSkippedGLSampledRenderTargetCopy(ctx,
                                                           currentProgram,
                                                           ptr,
                                                           "vertex",
                                                           sampledName,
                                                           spirvBinding,
                                                           textureUnit,
                                                           "target-gate");
                } else if (!boundSampledCopy && mglTraceLogIsEnabled()) {
                    BOOL hasCopy = (ptr->mtl_gl_sampled_data != NULL);
                    BOOL verMatch = (ptr->mtl_gl_sampled_write_version == ptr->mtl_render_target_write_version);
                    BOOL canUse = mglTextureCanUseGLSampledRenderTargetCopy(ptr);
                    mglTraceLog("RT_SAMPLE_COPY_GATE_MISS stage=vertex program=%u name=%s binding=%u unit=%u tex=%u label=\"%s\" isRT=%d hasCopy=%d verMatch=%d writeVer=%u rtVer=%u canUse=%d expectedType=%lu",
                                (unsigned)vertexProgramName,
                                sampledName ? sampledName : "",
                                (unsigned)spirvBinding,
                                (unsigned)textureUnit,
                                (unsigned)ptr->name,
                                mglTraceTextureLabel(ptr),
                                1, hasCopy ? 1 : 0, verMatch ? 1 : 0,
                                (unsigned)ptr->mtl_gl_sampled_write_version,
                                (unsigned)ptr->mtl_render_target_write_version,
                                canUse ? 1 : 0,
                                (unsigned long)expectedType);
                }
            } else {
                /* MGL_YFLIP_USE_ORIGINAL:
                 * keep the original texture; no copy needed. */
                static uint64_t s_vertexRTSampleCopySkipExistingFlipLogCount = 0;
                uint64_t hit = ++s_vertexRTSampleCopySkipExistingFlipLogCount;
                if (mglTraceLogIsEnabled() && (hit <= 32ull || (hit % 512ull) == 0ull)) {
                    mglTraceLog("RT_SAMPLE_COPY_SKIP_EXISTING_YFLIP hit=%llu stage=vertex program=%u name=%s binding=%u tex=%u label=\"%s\" decision=%s(%d)",
                                (unsigned long long)hit,
                                (unsigned)vertexProgramName,
                                sampledName ? sampledName : "",
                                (unsigned)spirvBinding,
                                (unsigned)(ptr ? ptr->name : 0u),
                                mglTraceTextureLabel(ptr),
                                mglYFlipDecisionName(yflip),
                                (int)yflip);
                }
            }
        }

        if (!texture) {
            texture = [self fallbackSampledTextureForExpectedType:expectedType dataKind:expectedKind];
            if (texture) {
                vertexFallbackTextures++;
                static uint64_t s_vertexFallbackLogCount = 0;
                uint64_t hit = ++s_vertexFallbackLogCount;
                if (hit <= 32ull || (hit % 512ull) == 0ull) {
                    NSLog(@"MGL TEX FALLBACK vertex sampled binding=%u program=%u name=%s unit=%u glTex=%u kind=%s size=%lux%lu hit=%llu",
                          (unsigned)spirvBinding,
                          (unsigned)vertexProgramName,
                          sampledName ? sampledName : "",
                          (unsigned)textureUnit,
                          ptr ? (unsigned)ptr->name : 0u,
                          "generic",
                          (unsigned long)texture.width,
                          (unsigned long)texture.height,
                          (unsigned long long)hit);
                }
            }
        }

        [self setVertexTextureIfNeeded:texture atIndex:spirvBinding];
        if (sampler && spirvBinding < kMaxFragmentSamplerSlots) {
            [self setVertexSamplerStateIfNeeded:sampler atIndex:spirvBinding];
        }
        Program *focusedTextureProgram = currentProgram;
        if (mglProgramNeedsBindingTrace(focusedTextureProgram)) {
            static uint64_t s_focusedVertexTextureBindLogs = 0;
            if (mglShouldLogFocusedBinding(&s_focusedVertexTextureBindLogs)) {
                TextureLevel *level0 = mglTraceTextureBaseLevel(ptr);
                NSLog(@"MGL TBIND focused stage=vertex program=%u resource=%s metalTextureSlot=%u samplerUnit=%u glTex=%u target=0x%x mtl=%p mtlType=%lu size=%lux%lu level0=%ux%u init(ever=%u full=%u source=%u)",
                      (unsigned)focusedTextureProgram->name,
                      sampledName ? sampledName : "",
                      (unsigned)spirvBinding,
                      (unsigned)textureUnit,
                      ptr ? (unsigned)ptr->name : 0u,
                      ptr ? (unsigned)ptr->target : 0u,
                      texture,
                      (unsigned long)(texture ? texture.textureType : 0),
                      (unsigned long)(texture ? texture.width : 0),
                      (unsigned long)(texture ? texture.height : 0),
                      level0 ? (unsigned)level0->width : 0u,
                      level0 ? (unsigned)level0->height : 0u,
                      level0 ? (unsigned)level0->ever_written : 0u,
                      level0 ? (unsigned)level0->has_initialized_data : 0u,
                      level0 ? (unsigned)level0->last_init_source : 0u);
            }
        }
        static uint64_t s_traceFileVertexTextureBindLogs = 0;
        if (mglProgramNeedsTraceLog(focusedTextureProgram) &&
            mglShouldLogTraceFileBindingForProgram(focusedTextureProgram, &s_traceFileVertexTextureBindLogs)) {
            TextureLevel *level0 = mglTraceTextureBaseLevel(ptr);
            int expectedIndex = [self textureIndexForExpectedMetalType:(lookupType ? lookupType : expectedType)];
            Texture *unitActive = textureUnit < TEXTURE_UNITS ? STATE(active_textures[textureUnit]) : NULL;
            Texture *unitExpected = (textureUnit < TEXTURE_UNITS &&
                                     expectedIndex >= 0 &&
                                     expectedIndex < _MAX_TEXTURE_TYPES)
                ? STATE(texture_units[textureUnit].textures[expectedIndex])
                : NULL;
            Texture *unit2D = textureUnit < TEXTURE_UNITS ? STATE(texture_units[textureUnit].textures[_TEXTURE_2D]) : NULL;
            Texture *unitCube = textureUnit < TEXTURE_UNITS ? STATE(texture_units[textureUnit].textures[_TEXTURE_CUBE_MAP]) : NULL;
            mglTraceLog("TBIND stage=vertex program=%u resource=%s metalTextureSlot=%u samplerUnit=%u resUnit=%d explicit=%d glTex=%u target=0x%x fallback=%d expectedType=%lu lookupType=%lu expectedIndex=%d unit(active=%u expected=%u tex2D=%u cube=%u) mtl=%p mtlType=%lu size=%lux%lu level0=%ux%u init(ever=%u full=%u source=%u)",
                        (unsigned)focusedTextureProgram->name,
                        sampledName ? sampledName : "",
                        (unsigned)spirvBinding,
                        (unsigned)textureUnit,
                        sampledResource ? (int)sampledResource->sampler_unit : -1,
                        (sampledResource && sampledResource->sampler_unit_explicit) ? 1 : 0,
                        ptr ? (unsigned)ptr->name : 0u,
                        ptr ? (unsigned)ptr->target : 0u,
                        usedTypeFallback ? 1 : 0,
                        (unsigned long)expectedType,
                        (unsigned long)lookupType,
                        expectedIndex,
                        mglTraceTextureName(unitActive),
                        mglTraceTextureName(unitExpected),
                        mglTraceTextureName(unit2D),
                        mglTraceTextureName(unitCube),
                        texture,
                        (unsigned long)(texture ? texture.textureType : 0),
                        (unsigned long)(texture ? texture.width : 0),
                        (unsigned long)(texture ? texture.height : 0),
                        level0 ? (unsigned)level0->width : 0u,
                        level0 ? (unsigned)level0->height : 0u,
                        level0 ? (unsigned)level0->ever_written : 0u,
                        level0 ? (unsigned)level0->has_initialized_data : 0u,
                        level0 ? (unsigned)level0->last_init_source : 0u);
        }
        if (ptr && ptr->target == GL_TEXTURE_BUFFER && mglTraceLogIsEnabled()) {
            static uint64_t s_vertexTexelBufferBindLogs = 0;
            uint64_t hit = ++s_vertexTexelBufferBindLogs;
            if (hit <= 32ull || (hit % 512ull) == 0ull) {
                Texture *unitActive = textureUnit < TEXTURE_UNITS ? STATE(active_textures[textureUnit]) : NULL;
                Texture *unitBuffer = textureUnit < TEXTURE_UNITS ? STATE(texture_units[textureUnit].textures[_TEXTURE_BUFFER_TARGET]) : NULL;
                mglTraceLog("MGL TEXBUFFER BIND vertex hit=%llu program=%u binding=%u unit=%u ptrTex=%u active=%u bufferSlot=%u expectedType=%lu lookupType=%lu mtlTex=%p mtlType=%lu size=%lux%lu format=%lu sampler=%p",
                      (unsigned long long)hit,
                      (unsigned)vertexProgramName,
                      (unsigned)spirvBinding,
                      (unsigned)textureUnit,
                      (unsigned)ptr->name,
                      mglTraceTextureName(unitActive),
                      mglTraceTextureName(unitBuffer),
                      (unsigned long)expectedType,
                      (unsigned long)lookupType,
                      texture,
                      (unsigned long)(texture ? texture.textureType : 0),
                      (unsigned long)(texture ? texture.width : 0),
                      (unsigned long)(texture ? texture.height : 0),
                      (unsigned long)(texture ? texture.pixelFormat : 0),
                      sampler);
            }
        }
        if (ptr && ptr->target != GL_TEXTURE_BUFFER) {
            Program *sampleProgram = currentProgram;
            GLuint sampleProgramName = sampleProgram ? sampleProgram->name : vertexProgramName;
            TextureLevel *sampleLevel0 = mglTraceTextureBaseLevel(ptr);
            BOOL focusedVertexSample =
                (sampleLevel0 &&
                 (sampleLevel0->suspicious_zero_upload ||
                  !sampleLevel0->ever_written ||
                  !sampleLevel0->has_initialized_data));
            if (focusedVertexSample) {
                static uint64_t s_vertexSampleDetailLogCount = 0;
                uint64_t hit = ++s_vertexSampleDetailLogCount;
                if (hit <= 128ull || (hit % 512ull) == 0ull) {
                    int expectedIndex = [self textureIndexForExpectedMetalType:expectedType];
                    Texture *unitActive = textureUnit < TEXTURE_UNITS ? STATE(active_textures[textureUnit]) : NULL;
                    Texture *unitExpected = (expectedIndex >= 0 && expectedIndex < _MAX_TEXTURE_TYPES)
                        ? STATE(texture_units[textureUnit].textures[expectedIndex])
                        : NULL;
                    uint64_t levelDataHash = (sampleLevel0 && sampleLevel0->data && sampleLevel0->data_size > 0)
                        ? mglTraceHashBytes((const void *)(uintptr_t)sampleLevel0->data, sampleLevel0->data_size)
                        : 0ull;

                    MGLTraceNSLog(@"MGL TRACE texbind.sample-detail call=%llu hit=%llu stage=vertex program=%u name=%s binding=%u "
                          "unit=%u expectedType=%lu expectedIndex=%d ptrTex=%u ptr=%p target=0x%x fallback=%d mtlTex=%p mtlType=%lu mtlSize=%lux%lu "
                          "unit(active=%u expected=%u) "
                          "l0=%ux%ux%u bytes=%lu init(ever=%u full=%u zero=%u source=%u upload=%lu src=%p hash=0x%016llx dataHash=0x%016llx)",
                          (unsigned long long)bindCall,
                          (unsigned long long)hit,
                          sampleProgramName,
                          sampledName ? sampledName : "",
                          (unsigned)spirvBinding,
                          (unsigned)textureUnit,
                          (unsigned long)expectedType,
                          expectedIndex,
                          mglTraceTextureName(ptr),
                          ptr,
                          ptr ? (unsigned)ptr->target : 0u,
                          usedTypeFallback ? 1 : 0,
                          texture,
                          (unsigned long)(texture ? texture.textureType : 0),
                          (unsigned long)(texture ? texture.width : 0),
                          (unsigned long)(texture ? texture.height : 0),
                          mglTraceTextureName(unitActive),
                          mglTraceTextureName(unitExpected),
                          sampleLevel0 ? (unsigned)sampleLevel0->width : 0u,
                          sampleLevel0 ? (unsigned)sampleLevel0->height : 0u,
                          sampleLevel0 ? (unsigned)sampleLevel0->depth : 0u,
                          (unsigned long)(sampleLevel0 ? sampleLevel0->data_size : 0u),
                          sampleLevel0 ? (unsigned)sampleLevel0->ever_written : 0u,
                          sampleLevel0 ? (unsigned)sampleLevel0->has_initialized_data : 0u,
                          sampleLevel0 ? (unsigned)sampleLevel0->suspicious_zero_upload : 0u,
                          sampleLevel0 ? (unsigned)sampleLevel0->last_init_source : 0u,
                          (unsigned long)(sampleLevel0 ? sampleLevel0->last_upload_size : 0u),
                          sampleLevel0 ? (void *)sampleLevel0->last_src_ptr : NULL,
                          (unsigned long long)(sampleLevel0 ? sampleLevel0->last_src_hash : 0ull),
                          (unsigned long long)levelDataHash);
                }
            }
        }
        if (texture) {
            vertexBoundTextures++;
            if (usedTypeFallback) {
                vertexFallbackTextures++;
            }
        }
    }

    *boundCount = vertexBoundTextures;
    *fallbackCount = vertexFallbackTextures;
    return true;
}

- (bool)bindFragmentSampledTexturesToEncoder:(Program *)fragmentProgram
                          fragmentProgramName:(GLuint)fragmentProgramName
                             vertexProgramName:(GLuint)vertexProgramName
                                defaultSampler:(id<MTLSamplerState>)defaultSampler
                                       bindCall:(uint64_t)bindCall
                                     traceBind:(bool)traceBind
                          boundSampledTextures:(GLuint *)boundSampledTexturesPtr
                            nilSampledTextures:(GLuint *)nilSampledTexturesPtr
                       fallbackSampledTextures:(GLuint *)fallbackSampledTexturesPtr
                         boundSampledSamplers:(GLuint *)boundSampledSamplersPtr
                                    sampledCount:(GLuint *)sampledCount
{
    GLuint boundSampledTextures = *boundSampledTexturesPtr;
    GLuint nilSampledTextures = *nilSampledTexturesPtr;
    GLuint fallbackSampledTextures = *fallbackSampledTexturesPtr;
    GLuint boundSampledSamplers = *boundSampledSamplersPtr;

    // Bind sampled images (texture + sampler).
    *sampledCount = [self getProgramBindingCount:_FRAGMENT_SHADER type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE];
    for (GLuint i = 0; i < *sampledCount; i++)
    {
        GLuint spirvBinding = [self getProgramBinding:_FRAGMENT_SHADER type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE index:(int)i];
        GLuint glBinding = [self getProgramGLBinding:_FRAGMENT_SHADER type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE index:(int)i];
        if (spirvBinding >= TEXTURE_UNITS || glBinding >= TEXTURE_UNITS) {
            continue;
        }
        Program *sampleProgram = fragmentProgram;
        SpirvResource *sampledResource = NULL;
        const char *sampledName = "";
        if (sampleProgram &&
            i < sampleProgram->spirv_resources_list[_FRAGMENT_SHADER][SPVC_RESOURCE_TYPE_SAMPLED_IMAGE].count) {
            sampledResource = &sampleProgram->spirv_resources_list[_FRAGMENT_SHADER][SPVC_RESOURCE_TYPE_SAMPLED_IMAGE].list[i];
            sampledName = sampledResource->name;
        }
        if (mglShouldSkipStageTextureResource(sampleProgram,
                                              _FRAGMENT_SHADER,
                                              SPVC_RESOURCE_TYPE_SAMPLED_IMAGE,
                                              sampledResource)) {
            continue;
        }
        GLuint textureUnit = [self textureUnitForSampledResource:sampledResource
                                                    metalBinding:spirvBinding
                                                           stage:_FRAGMENT_SHADER];

        MTLTextureType expectedType = [self getProgramExpectedTextureType:_FRAGMENT_SHADER
                                                                      type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                                     index:(int)i];
        MTLTextureType lookupType = [self getProgramDeclaredTextureType:_FRAGMENT_SHADER
                                                                    type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                                   index:(int)i];
        MGLTextureDataKind expectedKind = [self getProgramExpectedTextureDataKind:_FRAGMENT_SHADER
                                                                             type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                                            index:(int)i];
        Texture *ptr = [self textureForSampledResource:sampledResource
                                          metalBinding:spirvBinding
                                                  stage:_FRAGMENT_SHADER
                                           expectedType:(lookupType ? lookupType : expectedType)];
        id<MTLTexture> texture = nil;
        id<MTLSamplerState> sampler = nil;
        id<MTLTexture> directTextureForTrace = nil;
        id<MTLTexture> sampledCopyForTrace = nil;
        BOOL usedFallbackTexture = NO;
        BOOL suppressMissingTextureFallback = NO;
        BOOL usedSampledCopyForTrace = NO;

        BOOL nativeDepthSelected = _nativeDepthReady && i < 64u &&
            ((_nativeDepthMask & (UINT64_C(1) << i)) != 0u);
        if (nativeDepthSelected) {
            if (textureUnit != _nativeDepthTextureUnits[i] ||
                ![self nativeDepthBindingAtResourceIndex:i program:sampleProgram texture:ptr]) {
                _nativeDepthBindingRejected = YES;
                return false;
            }
            texture = _nativeDepthTextures[i];
            sampler = _nativeDepthSamplers[i];
            directTextureForTrace = texture;
        } else if (ptr) {
            int flipIndex = mglSampleFlipResourceIndex(sampleProgram, sampledResource);
            BOOL directFlip = flipIndex >= 0 &&
                _pipelineSampleFlipProgramInstance == sampleProgram->msl_texture_cache_instance_id &&
                _pipelineSampleFlipProgramGeneration == sampleProgram->msl_texture_cache_generation &&
                ((_pipelineSampleFlipMask >> flipIndex) & 1u);
            if (directFlip) {
                RETURN_FALSE_ON_FAILURE([self bindMTLTexture:ptr]);
                MGL_ABORT_TBIND_IF_ENCODER_CLOSED();
            } else {
                RETURN_FALSE_ON_FAILURE([self bindMTLTexture:ptr]);
                MGL_ABORT_TBIND_IF_ENCODER_CLOSED();
                if (ptr->mtl_data) {
                    texture = mglSampledTextureViewForBaseLevel(ptr, (__bridge id<MTLTexture>)ptr->mtl_data);
                    if (expectedKind == MGLTextureDataKindFloat && mglMetalPixelFormatHasDepth(texture.pixelFormat)) {
                        texture = mglSampledTextureViewForBaseLevel(ptr, [self depthReadTextureForObject:ptr program:sampleProgram]);
                    } else if (expectedKind == MGLTextureDataKindDepth) {
                        texture = mglSampledTextureViewForBaseLevel(ptr, [self depthCompareTextureForObject:ptr program:sampleProgram]);
                    }
                }
            }
            if (directFlip && ptr->mtl_data) {
                texture = [self sampleFlipTextureViewForObject:ptr];
                if (texture && expectedKind == MGLTextureDataKindFloat &&
                    !mglMetalPixelFormatHasDepth(texture.pixelFormat)) {
                    const MGLSpirvSampleFlipResource *entry =
                        &sampleProgram->spirv[_FRAGMENT_SHADER].sample_flip_resources[flipIndex];
                    mglAuditGLSampledCopy(ptr, "direct", 0u,
                        entry->sample_ops ? "normalized_sampling" : "integer_texel_fetch");
                }
                if (directFlip && mglEnvFlagEnabled("MGL_SAMPLE_FLIP_TRACE")) {
                    static unsigned traceCount;
                    if (traceCount++ < 64u) NSLog(@"MGL SAMPLE FLIP DIRECT program=%u resource=%u texture=%u format=%lu levels=%lu",
                        sampleProgram->name, sampledResource->_id, ptr->name,
                        (unsigned long)texture.pixelFormat, (unsigned long)texture.mipmapLevelCount);
                }
                if (expectedKind == MGLTextureDataKindFloat && mglMetalPixelFormatHasDepth(texture.pixelFormat)) {
                    texture = mglSampledTextureViewForBaseLevel(ptr, [self depthReadTextureForObject:ptr program:sampleProgram]);
                } else if (expectedKind == MGLTextureDataKindDepth && !directFlip) {
                    texture = mglSampledTextureViewForBaseLevel(ptr, [self depthCompareTextureForObject:ptr program:sampleProgram]);
                }
            }
            if (![self resolveFragmentSampledYFlipAndSampler:ptr
                                                      texture:&texture
                                                      sampler:&sampler
                                                  sampledName:sampledName
                                                 spirvBinding:spirvBinding
                                                   textureUnit:textureUnit
                                                  expectedType:expectedType
                                                  expectedKind:expectedKind
                                          fragmentProgramName:fragmentProgramName
                                           vertexProgramName:vertexProgramName
                                                 sampleProgram:sampleProgram
                                               sampledResource:sampledResource
                                             usedFallbackTexture:&usedFallbackTexture
                                        usedSampledCopyForTrace:&usedSampledCopyForTrace
                                           directTextureForTrace:&directTextureForTrace
                                           sampledCopyForTrace:&sampledCopyForTrace]) {
                return false;
            }
        }

        if (!texture && !suppressMissingTextureFallback) {
            texture = [self fallbackSampledTextureForExpectedType:expectedType dataKind:expectedKind];
            if (texture) {
                usedFallbackTexture = YES;
                usedSampledCopyForTrace = NO;
                mglFocusLoadingProgram(fragmentProgramName,
                                       "sample-fallback",
                                       bindCall);
                fallbackSampledTextures++;
                static uint64_t s_fragmentFallbackLogCount = 0;
                uint64_t hit = ++s_fragmentFallbackLogCount;
                if (hit <= 32ull || (hit % 512ull) == 0ull) {
                    NSLog(@"MGL TEX FALLBACK fragment sampled binding=%u program=%u glTex=%u hit=%llu",
                          (unsigned)spirvBinding,
                          (unsigned)fragmentProgramName,
                          ptr ? (unsigned)ptr->name : 0u,
                          (unsigned long long)hit);
                }
            }
        } else if (!texture && suppressMissingTextureFallback) {
            static uint64_t s_fragmentFallbackSuppressedLogCount = 0;
            uint64_t hit = ++s_fragmentFallbackSuppressedLogCount;
            if (hit <= 64ull || (hit % 512ull) == 0ull) {
                NSLog(@"MGL TEX FALLBACK SUPPRESSED fragment sampled binding=%u program=%u name=%s glTex=%u unit=%u reason=insampler-current-target-no-copy hit=%llu",
                      (unsigned)spirvBinding,
                      (unsigned)fragmentProgramName,
                      sampledName ? sampledName : "",
                      ptr ? (unsigned)ptr->name : 0u,
                      (unsigned)textureUnit,
                      (unsigned long long)hit);
            }
        }

	        if (!sampler) {
	            sampler = defaultSampler;
	        }
        if (usedFallbackTexture && expectedKind == MGLTextureDataKindDepth) {
            sampler = defaultSampler;
        }

                GLuint sampleProgramName = sampleProgram ? sampleProgram->name : fragmentProgramName;
                TextureLevel *sampleLevel0 = mglTraceTextureBaseLevel(ptr);
	        BOOL focusedSample =
		            mglIsFocusedLoadingProgram(sampleProgramName) &&
		            (bindCall <= 2048ull || ((bindCall % 512ull) == 0ull));
                BOOL guiRTSample =
                    ptr &&
                    mglTextureCanUseGLSampledRenderTargetCopy(ptr);
                BOOL suspiciousSample =
                    usedFallbackTexture ||
                    guiRTSample ||
		    focusedSample ||
		            (sampleLevel0 &&
		             (sampleLevel0->suspicious_zero_upload ||
		              !sampleLevel0->ever_written ||
		              !sampleLevel0->has_initialized_data));
        if (suspiciousSample) {
            static uint64_t s_fragmentSampleDetailLogCount = 0;
            uint64_t hit = ++s_fragmentSampleDetailLogCount;
            if (hit <= 256ull || (hit % 512ull) == 0ull) {
	                int expectedIndex = [self textureIndexForExpectedMetalType:expectedType];
	                Texture *unitActive = textureUnit < TEXTURE_UNITS ? STATE(active_textures[textureUnit]) : NULL;
	                Texture *unitExpected = (expectedIndex >= 0 && expectedIndex < _MAX_TEXTURE_TYPES)
	                    ? STATE(texture_units[textureUnit].textures[expectedIndex])
	                    : NULL;
	                Texture *unit2D = textureUnit < TEXTURE_UNITS ? STATE(texture_units[textureUnit].textures[_TEXTURE_2D]) : NULL;
	                Texture *unitCube = textureUnit < TEXTURE_UNITS ? STATE(texture_units[textureUnit].textures[_TEXTURE_CUBE_MAP]) : NULL;
	                MTLTextureType actualType = texture ? texture.textureType : 0;
	                uint64_t levelDataHash = (sampleLevel0 && sampleLevel0->data && sampleLevel0->data_size > 0)
	                    ? mglTraceHashBytes((const void *)(uintptr_t)sampleLevel0->data, sampleLevel0->data_size)
	                    : 0ull;

	                MGLTraceNSLog(@"MGL TRACE texbind.sample-detail call=%llu hit=%llu stage=fragment program=%u name=%s binding=%u "
	                      "unit=%u expectedType=%lu expectedIndex=%d ptrTex=%u ptr=%p target=0x%x fallback=%d mtlTex=%p mtlType=%lu mtlSize=%lux%lu "
	                      "unit(active=%u expected=%u tex2D=%u cube=%u) "
	                      "l0=%ux%ux%u bytes=%lu init(ever=%u full=%u zero=%u source=%u upload=%lu src=%p hash=0x%016llx dataHash=0x%016llx)",
	                      (unsigned long long)bindCall,
	                      (unsigned long long)hit,
		                      sampleProgramName,
                          sampledName ? sampledName : "",
	                      (unsigned)spirvBinding,
	                      (unsigned)textureUnit,
	                      (unsigned long)expectedType,
	                      expectedIndex,
	                      mglTraceTextureName(ptr),
	                      ptr,
	                      ptr ? (unsigned)ptr->target : 0u,
	                      usedFallbackTexture ? 1 : 0,
	                      texture,
	                      (unsigned long)actualType,
	                      (unsigned long)(texture ? texture.width : 0),
	                      (unsigned long)(texture ? texture.height : 0),
	                      mglTraceTextureName(unitActive),
	                      mglTraceTextureName(unitExpected),
	                      mglTraceTextureName(unit2D),
	                      mglTraceTextureName(unitCube),
	                      sampleLevel0 ? (unsigned)sampleLevel0->width : 0u,
	                      sampleLevel0 ? (unsigned)sampleLevel0->height : 0u,
	                      sampleLevel0 ? (unsigned)sampleLevel0->depth : 0u,
	                      (unsigned long)(sampleLevel0 ? sampleLevel0->data_size : 0u),
	                      sampleLevel0 ? (unsigned)sampleLevel0->ever_written : 0u,
	                      sampleLevel0 ? (unsigned)sampleLevel0->has_initialized_data : 0u,
	                      sampleLevel0 ? (unsigned)sampleLevel0->suspicious_zero_upload : 0u,
	                      sampleLevel0 ? (unsigned)sampleLevel0->last_init_source : 0u,
	                      (unsigned long)(sampleLevel0 ? sampleLevel0->last_upload_size : 0u),
	                      sampleLevel0 ? (void *)sampleLevel0->last_src_ptr : NULL,
	                      (unsigned long long)(sampleLevel0 ? sampleLevel0->last_src_hash : 0ull),
	                      (unsigned long long)levelDataHash);
	            }

                if (guiRTSample) {
                    static uint64_t s_guiRTSampleLogCount = 0;
	                    uint64_t atlasHit = ++s_guiRTSampleLogCount;
                    if (atlasHit <= 128ull || (atlasHit % 256ull) == 0ull) {
                            int atlasExpectedIndex = [self textureIndexForExpectedMetalType:expectedType];
                            Texture *atlasUnitActive = textureUnit < TEXTURE_UNITS ? STATE(active_textures[textureUnit]) : NULL;
                            Texture *atlasUnitExpected = (atlasExpectedIndex >= 0 && atlasExpectedIndex < _MAX_TEXTURE_TYPES)
                                ? STATE(texture_units[textureUnit].textures[atlasExpectedIndex])
                                : NULL;
                            Texture *atlasUnit2D = textureUnit < TEXTURE_UNITS ? STATE(texture_units[textureUnit].textures[_TEXTURE_2D]) : NULL;
                            Texture *atlasUnitCube = textureUnit < TEXTURE_UNITS ? STATE(texture_units[textureUnit].textures[_TEXTURE_CUBE_MAP]) : NULL;
	                        id<MTLTexture> rpColor0 = _renderPassDescriptor ? _renderPassDescriptor.colorAttachments[0].texture : nil;
	                        id<MTLTexture> rpDepth = _renderPassDescriptor ? _renderPassDescriptor.depthAttachment.texture : nil;
                        mglTraceLog("RT_SAMPLE_COPY_SAMPLE hit=%llu bindCall=%llu program=%u stateProgram=%u current=%u pipeline=%u vs=%u fs=%u pipelineProgram=%u name=%s binding=%u unit=%u "
                                    "rtTex=%u label=\"%s\" fallback=%d useCopy=%d ptr=%p mtl=%p direct=%p copy=%p fmt=%lu type=%lu size=%lux%lu "
                                    "unit(active=%u expected=%u tex2D=%u cube=%u) "
                                    "l0(ever=%u full=%u zero=%u source=%u upload=%lu) "
                                    "drawFbo=%u rpFbo=%u rpColor=%p rpDepth=%p depthTest=%d blend=%d",
                                    (unsigned long long)atlasHit,
                                    (unsigned long long)bindCall,
                                    sampleProgramName,
                                    (unsigned)(ctx ? ctx->state.program_name : 0u),
                                    (unsigned)(ctx ? ctx->state.var.current_program : 0u),
                                    (unsigned)(ctx ? ctx->state.var.program_pipeline_binding : 0u),
                                    (unsigned)vertexProgramName,
                                    (unsigned)fragmentProgramName,
                                    (unsigned)_pipelineProgramName,
                                    sampledName ? sampledName : "",
                                    (unsigned)spirvBinding,
                                    (unsigned)textureUnit,
                                    (unsigned)mglTraceTextureName(ptr),
                                    mglTraceTextureLabel(ptr),
                                    usedFallbackTexture ? 1 : 0,
                                    usedSampledCopyForTrace ? 1 : 0,
                                    ptr,
                                    texture,
                                    directTextureForTrace,
                                    sampledCopyForTrace,
                                    (unsigned long)(texture ? texture.pixelFormat : MTLPixelFormatInvalid),
                                    (unsigned long)(texture ? texture.textureType : 0),
                                    (unsigned long)(texture ? texture.width : 0),
                                    (unsigned long)(texture ? texture.height : 0),
                                    mglTraceTextureName(atlasUnitActive),
                                    mglTraceTextureName(atlasUnitExpected),
                                    mglTraceTextureName(atlasUnit2D),
                                    mglTraceTextureName(atlasUnitCube),
                                    sampleLevel0 ? (unsigned)sampleLevel0->ever_written : 0u,
                                    sampleLevel0 ? (unsigned)sampleLevel0->has_initialized_data : 0u,
                                    sampleLevel0 ? (unsigned)sampleLevel0->suspicious_zero_upload : 0u,
                                    sampleLevel0 ? (unsigned)sampleLevel0->last_init_source : 0u,
                                    (unsigned long)(sampleLevel0 ? sampleLevel0->last_upload_size : 0u),
                                    (unsigned)(ctx && ctx->state.framebuffer ? ctx->state.framebuffer->name : 0u),
                                    (unsigned)_renderPassFramebufferName,
                                    rpColor0,
                                    rpDepth,
                                    ctx && ctx->state.caps.depth_test ? 1 : 0,
                                    ctx && ctx->state.caps.blend ? 1 : 0);
                    }
                }

		            if (texture && sampleLevel0 &&
		                (sampleLevel0->suspicious_zero_upload ||
		                 !sampleLevel0->ever_written ||
		                 !sampleLevel0->has_initialized_data)) {
		                static uint64_t s_fragmentSampleReadbackCount = 0;
		                uint64_t rbHit = ++s_fragmentSampleReadbackCount;
		                if (rbHit <= 32ull || (rbHit % 512ull) == 0ull) {
	                    [self traceSampledTextureReadback:texture
	                                                glTex:ptr
	                                                level:sampleLevel0
	                                              program:sampleProgramName
	                                              binding:spirvBinding
	                                                stage:@"fragment"
		                                               reason:(sampleLevel0->suspicious_zero_upload ? @"zero-level" :
		                                                       (!sampleLevel0->ever_written ? @"never-written" : @"not-initialized"))
		                                                  hit:rbHit];
		                }
		            }
	        }

        [self setFragmentTextureIfNeeded:texture atIndex:spirvBinding];
        if (spirvBinding < TEXTURE_UNITS) {
            MGLFragmentTextureTraceBinding *traceBinding = &_fragmentTextureTraceBindings[spirvBinding];
            memset(traceBinding, 0, sizeof(*traceBinding));
            traceBinding->gl_texture_name = ptr ? ptr->name : 0u;
            traceBinding->sampler_unit = textureUnit;
            traceBinding->metal_binding = spirvBinding;
            traceBinding->program_name = sampleProgramName;
            traceBinding->rt_write_version = ptr ? ptr->mtl_render_target_write_version : 0u;
            traceBinding->sampled_write_version = ptr ? ptr->mtl_gl_sampled_write_version : 0u;
            traceBinding->gl_texture_ptr = ptr;
            traceBinding->mtl_texture_ptr = (__bridge void *)texture;
            traceBinding->direct_mtl_texture_ptr = (__bridge void *)(directTextureForTrace ? directTextureForTrace : texture);
            traceBinding->sampled_copy_ptr = (__bridge void *)sampledCopyForTrace;
            traceBinding->width = texture ? texture.width : 0u;
            traceBinding->height = texture ? texture.height : 0u;
            traceBinding->pixel_format = texture ? texture.pixelFormat : MTLPixelFormatInvalid;
            traceBinding->texture_type = texture ? texture.textureType : 0u;
            traceBinding->used_sampled_copy = usedSampledCopyForTrace ? 1u : 0u;
            traceBinding->used_fallback = usedFallbackTexture ? 1u : 0u;
        }
        Program *focusedTextureProgram = sampleProgram;
        if (mglProgramNeedsBindingTrace(focusedTextureProgram)) {
            static uint64_t s_focusedFragmentTextureBindLogs = 0;
            if (mglShouldLogFocusedBinding(&s_focusedFragmentTextureBindLogs)) {
                TextureLevel *level0 = mglTraceTextureBaseLevel(ptr);
                NSLog(@"MGL TBIND focused stage=fragment program=%u resource=%s metalTextureSlot=%u samplerUnit=%u glTex=%u target=0x%x mtl=%p mtlType=%lu size=%lux%lu level0=%ux%u init(ever=%u full=%u source=%u)",
                      (unsigned)focusedTextureProgram->name,
                      sampledName ? sampledName : "",
                      (unsigned)spirvBinding,
                      (unsigned)textureUnit,
                      ptr ? (unsigned)ptr->name : 0u,
                      ptr ? (unsigned)ptr->target : 0u,
                      texture,
                      (unsigned long)(texture ? texture.textureType : 0),
                      (unsigned long)(texture ? texture.width : 0),
                      (unsigned long)(texture ? texture.height : 0),
                      level0 ? (unsigned)level0->width : 0u,
                      level0 ? (unsigned)level0->height : 0u,
                      level0 ? (unsigned)level0->ever_written : 0u,
                      level0 ? (unsigned)level0->has_initialized_data : 0u,
                      level0 ? (unsigned)level0->last_init_source : 0u);
            }
        }
        static uint64_t s_traceFileFragmentTextureBindLogs = 0;
        if (mglProgramNeedsTraceLog(focusedTextureProgram) &&
            mglShouldLogTraceFileBindingForProgram(focusedTextureProgram, &s_traceFileFragmentTextureBindLogs)) {
            TextureLevel *level0 = mglTraceTextureBaseLevel(ptr);
            int expectedIndex = [self textureIndexForExpectedMetalType:(lookupType ? lookupType : expectedType)];
            Texture *unitActive = textureUnit < TEXTURE_UNITS ? STATE(active_textures[textureUnit]) : NULL;
            Texture *unitExpected = (textureUnit < TEXTURE_UNITS &&
                                     expectedIndex >= 0 &&
                                     expectedIndex < _MAX_TEXTURE_TYPES)
                ? STATE(texture_units[textureUnit].textures[expectedIndex])
                : NULL;
            Texture *unit2D = textureUnit < TEXTURE_UNITS ? STATE(texture_units[textureUnit].textures[_TEXTURE_2D]) : NULL;
            Texture *unitCube = textureUnit < TEXTURE_UNITS ? STATE(texture_units[textureUnit].textures[_TEXTURE_CUBE_MAP]) : NULL;
            mglTraceLog("TBIND stage=fragment program=%u resource=%s metalTextureSlot=%u samplerUnit=%u resUnit=%d explicit=%d glTex=%u target=0x%x fallback=%d expectedType=%lu lookupType=%lu expectedIndex=%d unit(active=%u expected=%u tex2D=%u cube=%u) mtl=%p mtlType=%lu size=%lux%lu level0=%ux%u init(ever=%u full=%u source=%u)",
                        (unsigned)focusedTextureProgram->name,
                        sampledName ? sampledName : "",
                        (unsigned)spirvBinding,
                        (unsigned)textureUnit,
                        sampledResource ? (int)sampledResource->sampler_unit : -1,
                        (sampledResource && sampledResource->sampler_unit_explicit) ? 1 : 0,
                        ptr ? (unsigned)ptr->name : 0u,
                        ptr ? (unsigned)ptr->target : 0u,
                        usedFallbackTexture ? 1 : 0,
                        (unsigned long)expectedType,
                        (unsigned long)lookupType,
                        expectedIndex,
                        mglTraceTextureName(unitActive),
                        mglTraceTextureName(unitExpected),
                        mglTraceTextureName(unit2D),
                        mglTraceTextureName(unitCube),
                        texture,
                        (unsigned long)(texture ? texture.textureType : 0),
                        (unsigned long)(texture ? texture.width : 0),
                        (unsigned long)(texture ? texture.height : 0),
                        level0 ? (unsigned)level0->width : 0u,
                        level0 ? (unsigned)level0->height : 0u,
                        level0 ? (unsigned)level0->ever_written : 0u,
                        level0 ? (unsigned)level0->has_initialized_data : 0u,
                        level0 ? (unsigned)level0->last_init_source : 0u);
        }
        if (texture && !usedFallbackTexture) {
            boundSampledTextures++;
        } else if (usedFallbackTexture) {
            // Keep nilTex as the original GL binding failure count, while Metal receives fallback texture.
            nilSampledTextures++;
        } else {
            nilSampledTextures++;
        }
        if (sampler && spirvBinding < kMaxFragmentSamplerSlots) {
            [self setFragmentSamplerStateIfNeeded:sampler atIndex:spirvBinding];
            boundSampledSamplers++;
        }

        if (traceBind && i < 6) {
            TextureLevel *level0 = NULL;
            if (ptr && ptr->faces[0].levels) {
                level0 = &ptr->faces[0].levels[0];
            }
            uint32_t cpuFirstTexel = 0u;
            bool cpuFirstTexelValid = false;
            if (level0 && level0->data && level0->data_size >= sizeof(cpuFirstTexel) &&
                ((uintptr_t)level0->data >= 0x1000ull)) {
                memcpy(&cpuFirstTexel, (const void *)level0->data, sizeof(cpuFirstTexel));
                cpuFirstTexelValid = true;
            }

            MGLTraceNSLog(@"MGL TRACE texbind.sampled call=%llu idx=%u binding=%u glTex=%u target=0x%x internal=0x%x "
                  "l0=%ux%ux%u l0bytes=%lu l0first=0x%08x(valid=%d) "
                  "l0src(source=%u upload=%lu srcPtr=%p hash=0x%016llx init(ever=%u full=%u zero=%u)) "
                  "mtlTex=%p size=%lux%lu sampler=%p fallback=%d",
                  (unsigned long long)bindCall,
                  (unsigned)i,
                  (unsigned)spirvBinding,
                  ptr ? (unsigned)ptr->name : 0u,
                  ptr ? (unsigned)ptr->target : 0u,
                  ptr ? (unsigned)ptr->internalformat : 0u,
                  level0 ? (unsigned)level0->width : 0u,
                  level0 ? (unsigned)level0->height : 0u,
                  level0 ? (unsigned)level0->depth : 0u,
                  (unsigned long)(level0 ? level0->data_size : 0u),
                  (unsigned)cpuFirstTexel,
                  cpuFirstTexelValid ? 1 : 0,
                  (unsigned)(level0 ? level0->last_init_source : 0u),
                  (unsigned long)(level0 ? level0->last_upload_size : 0u),
                  (void *)(level0 ? level0->last_src_ptr : NULL),
                  (unsigned long long)(level0 ? level0->last_src_hash : 0ull),
                  (unsigned)(level0 ? level0->ever_written : 0u),
                  (unsigned)(level0 ? level0->has_initialized_data : 0u),
                  (unsigned)(level0 ? level0->suspicious_zero_upload : 0u),
                  texture,
                  (unsigned long)(texture ? texture.width : 0),
                  (unsigned long)(texture ? texture.height : 0),
                  sampler,
                  usedFallbackTexture ? 1 : 0);
        }
    }

    *boundSampledTexturesPtr = boundSampledTextures;
    *nilSampledTexturesPtr = nilSampledTextures;
    *fallbackSampledTexturesPtr = fallbackSampledTextures;
    *boundSampledSamplersPtr = boundSampledSamplers;
    return true;
}

- (bool)resolveFragmentSampledYFlipAndSampler:(Texture *)ptr
                                       texture:(id<MTLTexture> *)texturePtr
                                       sampler:(id<MTLSamplerState> *)samplerPtr
                                   sampledName:(const char *)sampledName
                                spirvBinding:(GLuint)spirvBinding
                                  textureUnit:(GLuint)textureUnit
                                 expectedType:(MTLTextureType)expectedType
                                 expectedKind:(MGLTextureDataKind)expectedKind
                         fragmentProgramName:(GLuint)fragmentProgramName
                          vertexProgramName:(GLuint)vertexProgramName
                                sampleProgram:(Program *)sampleProgram
                              sampledResource:(SpirvResource *)sampledResource
                            usedFallbackTexture:(BOOL *)usedFallbackTexturePtr
                       usedSampledCopyForTrace:(BOOL *)usedSampledCopyForTracePtr
                          directTextureForTrace:(id<MTLTexture> *)directTextureForTracePtr
                          sampledCopyForTrace:(id<MTLTexture> *)sampledCopyForTracePtr
{
    id<MTLTexture> texture = *texturePtr;
    id<MTLSamplerState> sampler = *samplerPtr;
    BOOL usedFallbackTexture = *usedFallbackTexturePtr;
    BOOL usedSampledCopyForTrace = *usedSampledCopyForTracePtr;
    id<MTLTexture> directTextureForTrace = *directTextureForTracePtr;
    id<MTLTexture> sampledCopyForTrace = *sampledCopyForTracePtr;

    int sampleFlipIndex = mglSampleFlipResourceIndex(sampleProgram, sampledResource);
    BOOL shaderFlipsSample = sampleFlipIndex >= 0 &&
        _pipelineSampleFlipProgramInstance == sampleProgram->msl_texture_cache_instance_id &&
        _pipelineSampleFlipProgramGeneration == sampleProgram->msl_texture_cache_generation &&
        ((_pipelineSampleFlipMask >> sampleFlipIndex) & 1u);

    /* Y-Flip Subsystem: unified decision for sampling a render target.
     *
     * NOTE: lazy refresh from bindTexturesToCurrentRenderEncoder was
     * removed — updateGLSampledRenderTargetCopyForTexture creates its
     * own render encoder, which re-enters the encoder while a flush
     * triggered by mglBindBufferRange is mid-process and crashes AGX
     * (MTLReportFailure -> SIGABRT).  Refresh is left to the
     * end_render_pass / blit_framebuffer paths, which run outside an
     * active encoder and are encoder-safe. */
    if (texture &&
        !usedFallbackTexture &&
        ptr &&
        ptr->is_render_target &&
        !mglRendererGLInternalFormatLooksDepthOrStencil(ptr->internalformat)) {
        MGLYFlipDecision yflip = mglDecideYFlipForSampledRT(ptr, sampleProgram);
        if (mglTraceRTYFlipDiagnosticsEnabled()) {
            mglTraceLog("RT_YFLIP_DECISION stage=fragment program=%u stateProgram=%u current=%u pipeline=%u vs=%u fs=%u pipelineProgram=%u name=%s binding=%u unit=%u tex=%u label=\"%s\" decision=%s(%d) authority=0x%x rtVer=%u copyVer=%u hasCopy=%d",
                        (unsigned)fragmentProgramName,
                        (unsigned)(ctx ? ctx->state.program_name : 0u),
                        (unsigned)(ctx ? ctx->state.var.current_program : 0u),
                        (unsigned)(ctx ? ctx->state.var.program_pipeline_binding : 0u),
                        (unsigned)vertexProgramName,
                        (unsigned)fragmentProgramName,
                        (unsigned)_pipelineProgramName,
                        sampledName ? sampledName : "",
                        (unsigned)spirvBinding,
                        (unsigned)textureUnit,
                        (unsigned)ptr->name,
                        mglTraceTextureLabel(ptr),
                        mglYFlipDecisionName(yflip),
                        (int)yflip,
                        (unsigned)ptr->mtl_render_yflip_authority,
                        (unsigned)ptr->mtl_render_target_write_version,
                        (unsigned)ptr->mtl_gl_sampled_write_version,
                        ptr->mtl_gl_sampled_data ? 1 : 0);
        }

        if (yflip == MGL_YFLIP_USE_SAMPLED_COPY && !shaderFlipsSample) {
            BOOL boundSampledCopy = NO;
            if (ptr->mtl_gl_sampled_data &&
                ptr->mtl_gl_sampled_write_version == ptr->mtl_render_target_write_version &&
                mglTextureCanUseGLSampledRenderTargetCopy(ptr)) {
                directTextureForTrace = texture;
                id<MTLTexture> sampledCopy = (__bridge id<MTLTexture>)(ptr->mtl_gl_sampled_data);

                if (sampledCopy &&
                    (expectedType == 0 || sampledCopy.textureType == expectedType) &&
                    mglTexturePixelFormatCompatibleWithExpectedDataKind(sampledCopy.pixelFormat, expectedKind)) {
                    sampledCopyForTrace = sampledCopy;
                    if (mglTraceLogIsEnabled()) {
                        mglTraceLog("RT_SAMPLE_COPY_BIND stage=fragment program=%u stateProgram=%u current=%u pipeline=%u vs=%u fs=%u pipelineProgram=%u name=%s binding=%u unit=%u tex=%u label=\"%s\" original=%p copy=%p size=%lux%lu originalLevels=%lu copyLevels=%lu glLevels=%u mips=%u base=%u max=%u version=%u",
                                    (unsigned)fragmentProgramName,
                                    (unsigned)(ctx ? ctx->state.program_name : 0u),
                                    (unsigned)(ctx ? ctx->state.var.current_program : 0u),
                                    (unsigned)(ctx ? ctx->state.var.program_pipeline_binding : 0u),
                                    (unsigned)vertexProgramName,
                                    (unsigned)fragmentProgramName,
                                    (unsigned)_pipelineProgramName,
                                    sampledName ? sampledName : "",
                                    (unsigned)spirvBinding,
                                    (unsigned)textureUnit,
                                    (unsigned)ptr->name,
                                    mglTraceTextureLabel(ptr),
                                    texture,
                                    sampledCopy,
                                    (unsigned long)sampledCopy.width,
                                    (unsigned long)sampledCopy.height,
                                    (unsigned long)(texture ? texture.mipmapLevelCount : 0u),
                                    (unsigned long)sampledCopy.mipmapLevelCount,
                                    (unsigned)ptr->num_levels,
                                    (unsigned)ptr->mipmap_levels,
                                    (unsigned)ptr->params.base_level,
                                    (unsigned)ptr->params.max_level,
                                    (unsigned)ptr->mtl_gl_sampled_write_version);
                    }
                    if (mglTraceLogIsEnabled()) {
                        mglWriteProgramMSLDump(sampleProgram,
                                               [NSString stringWithFormat:@"tex-rt-sample-copy-fragment-binding-%u-program-%u",
                                                                          (unsigned)spirvBinding,
                                                                          (unsigned)(sampleProgram ? sampleProgram->name : fragmentProgramName)]);
                    }
                    texture = mglSampledTextureViewForBaseLevel(ptr, sampledCopy);
                    usedSampledCopyForTrace = YES;
                    boundSampledCopy = YES;
                }
            }
            if (!boundSampledCopy && mglTextureCanUseGLSampledRenderTargetCopy(ptr)) {
                directTextureForTrace = texture;
                id<MTLTexture> repairedCopy =
                    [self freshGLSampledRenderTargetCopyForSampling:ptr
                                                              source:texture
                                                               stage:"fragment"
                                                             program:fragmentProgramName
                                                             binding:spirvBinding
                                                                unit:textureUnit
                                                        expectedType:expectedType
                                                        expectedKind:expectedKind];
                if (repairedCopy) {
                    texture = mglSampledTextureViewForBaseLevel(ptr, repairedCopy);
                    sampledCopyForTrace = repairedCopy;
                    usedSampledCopyForTrace = YES;
                    boundSampledCopy = YES;
                }
            }
            if (boundSampledCopy) mglAuditGLSampledCopy(ptr, "bind", 0u, "sample_binding");
            if (!boundSampledCopy && ptr->mtl_gl_sampled_data &&
                !mglTextureCanUseGLSampledRenderTargetCopy(ptr)) {
                mglLogSkippedGLSampledRenderTargetCopy(ctx,
                                                       sampleProgram,
                                                       ptr,
                                                       "fragment",
                                                       sampledName,
                                                       spirvBinding,
                                                       textureUnit,
                                                       "target-gate");
            } else if (!boundSampledCopy && mglTraceLogIsEnabled()) {
                BOOL hasCopy = (ptr->mtl_gl_sampled_data != NULL);
                BOOL verMatch = (ptr->mtl_gl_sampled_write_version == ptr->mtl_render_target_write_version);
                BOOL canUse = mglTextureCanUseGLSampledRenderTargetCopy(ptr);
                mglTraceLog("RT_SAMPLE_COPY_GATE_MISS stage=fragment program=%u stateProgram=%u name=%s binding=%u unit=%u tex=%u label=\"%s\" isRT=%d hasCopy=%d verMatch=%d writeVer=%u rtVer=%u canUse=%d expectedType=%lu",
                            (unsigned)fragmentProgramName,
                            (unsigned)(ctx ? ctx->state.program_name : 0u),
                            sampledName ? sampledName : "",
                            (unsigned)spirvBinding,
                            (unsigned)textureUnit,
                            (unsigned)ptr->name,
                            mglTraceTextureLabel(ptr),
                            ptr->is_render_target ? 1 : 0,
                            hasCopy ? 1 : 0,
                            verMatch ? 1 : 0,
                            (unsigned)ptr->mtl_gl_sampled_write_version,
                            (unsigned)ptr->mtl_render_target_write_version,
                            canUse ? 1 : 0,
                            (unsigned long)expectedType);
            }
        } else {
            /* MGL_YFLIP_USE_ORIGINAL:
             * keep the original texture; no copy needed. */
            static uint64_t s_rtSampleCopySkipExistingFlipLogCount = 0;
            uint64_t hit = ++s_rtSampleCopySkipExistingFlipLogCount;
            if (mglTraceLogIsEnabled() && (hit <= 32ull || (hit % 512ull) == 0ull)) {
                mglTraceLog("RT_SAMPLE_COPY_SKIP_EXISTING_YFLIP hit=%llu stage=fragment program=%u name=%s binding=%u tex=%u label=\"%s\" decision=%s(%d)",
                            (unsigned long long)hit,
                            (unsigned)fragmentProgramName,
                            sampledName ? sampledName : "",
                            (unsigned)spirvBinding,
                            (unsigned)(ptr ? ptr->name : 0u),
                            mglTraceTextureLabel(ptr),
                            mglYFlipDecisionName(yflip),
                            (int)yflip);
            }
        }
    }
    if (texture && expectedType != 0 && texture.textureType != expectedType) {
        static uint64_t s_fragmentTypeMismatchLogCount = 0;
        uint64_t hit = ++s_fragmentTypeMismatchLogCount;
        if (hit <= 32ull || (hit % 512ull) == 0ull) {
            NSLog(@"MGL TEX TYPE MISMATCH fragment binding=%u program=%u glTex=%u glTarget=0x%x mtlType=%lu expected=%lu hit=%llu",
                  (unsigned)spirvBinding,
                  (unsigned)fragmentProgramName,
                  (unsigned)ptr->name,
                  (unsigned)ptr->target,
                  (unsigned long)texture.textureType,
                  (unsigned long)expectedType,
                  (unsigned long long)hit);
        }
        Program *dumpProgram = sampleProgram;
        if (mglTraceLogIsEnabled()) {
            mglWriteProgramMSLDump(dumpProgram,
                                   [NSString stringWithFormat:@"tex-type-mismatch-fragment-binding-%u", spirvBinding]);
        }
        texture = [self fallbackSampledTextureForExpectedType:expectedType dataKind:expectedKind];
        usedFallbackTexture = YES;
        usedSampledCopyForTrace = NO;
    }
    if (texture &&
        !mglTexturePixelFormatCompatibleWithExpectedDataKind(texture.pixelFormat, expectedKind)) {
        static uint64_t s_fragmentDataKindMismatchLogCount = 0;
        uint64_t hit = ++s_fragmentDataKindMismatchLogCount;
        if (hit <= 32ull || (hit % 512ull) == 0ull) {
            NSLog(@"MGL TEX DATA MISMATCH fragment binding=%u program=%u glTex=%u glTarget=0x%x format=%lu actualKind=%s expectedKind=%s expectedType=%lu hit=%llu",
                  (unsigned)spirvBinding,
                  (unsigned)fragmentProgramName,
                  (unsigned)ptr->name,
                  (unsigned)ptr->target,
                  (unsigned long)texture.pixelFormat,
                  mglTextureDataKindName(mglTextureDataKindForPixelFormat(texture.pixelFormat)),
                  mglTextureDataKindName(expectedKind),
                  (unsigned long)expectedType,
                  (unsigned long long)hit);
        }
        Program *dumpProgram = sampleProgram;
        if (mglTraceLogIsEnabled()) {
            mglWriteProgramMSLDump(dumpProgram,
                                   [NSString stringWithFormat:@"tex-data-mismatch-fragment-binding-%u", spirvBinding]);
        }

        texture = [self fallbackSampledTextureForExpectedType:expectedType dataKind:expectedKind];
        usedFallbackTexture = YES;
        usedSampledCopyForTrace = NO;
    }

    if (textureUnit < TEXTURE_UNITS && STATE(texture_samplers[textureUnit])) {
        Sampler *glSampler = STATE(texture_samplers[textureUnit]);
        if (glSampler->dirty_bits && glSampler->mtl_data) {
            mglSafeReleaseMetalObj((void **)&glSampler->mtl_data);
        }
        if (glSampler->mtl_data == NULL) {
            glSampler->mtl_data = (void *)CFBridgingRetain([self createMTLSamplerForTexParam:&glSampler->params target:ptr->target]);
            glSampler->dirty_bits = 0;
        }
        sampler = (__bridge id<MTLSamplerState>)(glSampler->mtl_data);
        mglTraceLogExternal("FRAG_SAMPLER_RESOLVE program=%u binding=%u unit=%u source=glSampler samplerName=%u minFilter=0x%x magFilter=0x%x wrapS=0x%x wrapT=0x%x minLod=%.3f maxLod=%.3f glTex=%u base=%u max=%u texSize=%ux%u boundSize=%lux%lu boundLevels=%lu",
                            (unsigned)fragmentProgramName,
                            (unsigned)spirvBinding,
                            (unsigned)textureUnit,
                            (unsigned)glSampler->name,
                            (unsigned)glSampler->params.min_filter,
                            (unsigned)glSampler->params.mag_filter,
                            (unsigned)glSampler->params.wrap_s,
                            (unsigned)glSampler->params.wrap_t,
                            (double)glSampler->params.min_lod,
                            (double)glSampler->params.max_lod,
                            (unsigned)ptr->name,
                            (unsigned)ptr->params.base_level,
                            (unsigned)ptr->params.max_level,
                            (unsigned)ptr->width,
                            (unsigned)ptr->height,
                            (unsigned long)(texture ? texture.width : 0u),
                            (unsigned long)(texture ? texture.height : 0u),
                            (unsigned long)(texture ? texture.mipmapLevelCount : 0u));
    } else {
        sampler = (__bridge id<MTLSamplerState>)(ptr->params.mtl_data);
        mglTraceLogExternal("FRAG_SAMPLER_RESOLVE program=%u binding=%u unit=%u source=texParamsFallback samplerName=0 minFilter=0x%x magFilter=0x%x wrapS=0x%x wrapT=0x%x minLod=%.3f maxLod=%.3f glTex=%u base=%u max=%u texSize=%ux%u boundSize=%lux%lu boundLevels=%lu",
                            (unsigned)fragmentProgramName,
                            (unsigned)spirvBinding,
                            (unsigned)textureUnit,
                            (unsigned)ptr->params.min_filter,
                            (unsigned)ptr->params.mag_filter,
                            (unsigned)ptr->params.wrap_s,
                            (unsigned)ptr->params.wrap_t,
                            (double)ptr->params.min_lod,
                            (double)ptr->params.max_lod,
                            (unsigned)ptr->name,
                            (unsigned)ptr->params.base_level,
                            (unsigned)ptr->params.max_level,
                            (unsigned)ptr->width,
                            (unsigned)ptr->height,
                            (unsigned long)(texture ? texture.width : 0u),
                            (unsigned long)(texture ? texture.height : 0u),
                            (unsigned long)(texture ? texture.mipmapLevelCount : 0u));
    }

    *texturePtr = texture;
    *samplerPtr = sampler;
    *usedFallbackTexturePtr = usedFallbackTexture;
    *usedSampledCopyForTracePtr = usedSampledCopyForTrace;
    *directTextureForTracePtr = directTextureForTrace;
    *sampledCopyForTracePtr = sampledCopyForTrace;
    return true;
}

- (bool)bindStorageImagesToEncoder:(Program *)vertexProgram
                    fragmentProgram:(Program *)fragmentProgram
{
    /* Vertex-stage storage image binding (two-pass, same pattern as fragment). */
    GLuint vertexStorageImageCount = [self getProgramBindingCount:_VERTEX_SHADER
                                                            type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE];
    for (GLuint i = 0; i < vertexStorageImageCount; i++)
    {
        SpirvResource *resource = NULL;
        if (vertexProgram &&
            i < vertexProgram->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].count) {
            resource = &vertexProgram->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].list[i];
        }
        if (mglShouldSkipStageTextureResource(vertexProgram,
                                              _VERTEX_SHADER,
                                              SPVC_RESOURCE_TYPE_STORAGE_IMAGE,
                                              resource)) {
            continue;
        }
        GLuint glUnit = resource ? (resource->sampler_unit >= 0 ? (GLuint)resource->sampler_unit : resource->gl_binding)
                                 : [self getProgramGLBinding:_VERTEX_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        if (glUnit >= TEXTURE_UNITS) {
            continue;
        }
        Texture *ptr = STATE(image_units[glUnit].tex);
        if (ptr) {
            RETURN_FALSE_ON_FAILURE([self bindMTLTexture:ptr]);
        }
    }
    if (!_currentRenderEncoder) {
        RETURN_FALSE_ON_FAILURE([self restoreRenderEncoderAfterTextureUploadForDraw:"vs-storage-image-bind"]);
    }
    for (GLuint i = 0; i < vertexStorageImageCount; i++)
    {
        SpirvResource *resource = NULL;
        if (vertexProgram &&
            i < vertexProgram->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].count) {
            resource = &vertexProgram->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].list[i];
        }
        if (mglShouldSkipStageTextureResource(vertexProgram,
                                              _VERTEX_SHADER,
                                              SPVC_RESOURCE_TYPE_STORAGE_IMAGE,
                                              resource)) {
            continue;
        }
        GLuint metalSlot = resource ? mglMetalResourceSlot(resource)
                                    : [self getProgramBinding:_VERTEX_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        GLuint glUnit = resource ? (resource->sampler_unit >= 0 ? (GLuint)resource->sampler_unit : resource->gl_binding)
                                 : [self getProgramGLBinding:_VERTEX_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        if (metalSlot >= TEXTURE_UNITS || glUnit >= TEXTURE_UNITS) {
            continue;
        }
        Texture *ptr = STATE(image_units[glUnit].tex);
        id<MTLTexture> texture = nil;
        if (ptr) {
            MGL_ABORT_TBIND_IF_ENCODER_CLOSED();
            texture = (__bridge id<MTLTexture>)(ptr->mtl_data);
            GLuint imgLevel = STATE(image_units[glUnit].level);
            if (imgLevel > 0u && texture) {
                NSUInteger sliceCount = texture.arrayLength;
                if (texture.textureType == MTLTextureTypeCube ||
                    texture.textureType == MTLTextureTypeCubeArray) {
                    sliceCount = texture.arrayLength * 6u;
                }
                id<MTLTexture> levelView = [texture newTextureViewWithPixelFormat:texture.pixelFormat
                                                                       textureType:texture.textureType
                                                                            levels:NSMakeRange(imgLevel, 1)
                                                                            slices:NSMakeRange(0, sliceCount)];
                if (levelView) {
                    texture = levelView;
                }
            }
        }
        [self setVertexTextureIfNeeded:texture atIndex:metalSlot];
    }

    GLuint fragmentStorageImageCount = [self getProgramBindingCount:_FRAGMENT_SHADER
                                                               type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE];
    /* Two-pass storage image binding:
     *
     * Pass 1: Pre-resolve every storage image's Metal texture via
     * bindMTLTexture.  This may trigger texture (re)creation and CPU→GPU
     * blit uploads, which close _currentRenderEncoder (Metal does not allow
     * a render encoder and a blit encoder on the same command buffer
     * simultaneously).  We do NOT touch _currentRenderEncoder here.
     *
     * Pass 2: Bind the now-resolved Metal textures to the (possibly
     * restored) render encoder.  If pass 1 closed the encoder, restore it
     * first so every setFragmentTexture:atIndex: call has a valid encoder.
     *
     * Without the two-pass split, MGL_ABORT_TBIND_IF_ENCODER_CLOSED would
     * abort the loop on the first texture that needs a blit upload, leaving
     * the remaining storage images unbound and the shader reading stale/
     * default data. */
    for (GLuint i = 0; i < fragmentStorageImageCount; i++)
    {
        SpirvResource *resource = NULL;
        if (fragmentProgram &&
            i < fragmentProgram->spirv_resources_list[_FRAGMENT_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].count) {
            resource = &fragmentProgram->spirv_resources_list[_FRAGMENT_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].list[i];
        }
        if (mglShouldSkipStageTextureResource(fragmentProgram,
                                              _FRAGMENT_SHADER,
                                              SPVC_RESOURCE_TYPE_STORAGE_IMAGE,
                                              resource)) {
            continue;
        }

        GLuint glUnit = resource ? (resource->sampler_unit >= 0 ? (GLuint)resource->sampler_unit : resource->gl_binding)
                                 : [self getProgramGLBinding:_FRAGMENT_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        if (glUnit >= TEXTURE_UNITS) {
            continue;
        }

        Texture *ptr = STATE(image_units[glUnit].tex);
        if (ptr) {
            RETURN_FALSE_ON_FAILURE([self bindMTLTexture:ptr]);
        }
    }

    /* Restore render encoder if any pass-1 bindMTLTexture closed it. */
    if (!_currentRenderEncoder) {
        RETURN_FALSE_ON_FAILURE([self restoreRenderEncoderAfterTextureUploadForDraw:"storage-image-bind"]);
    }

    for (GLuint i = 0; i < fragmentStorageImageCount; i++)
    {
        SpirvResource *resource = NULL;
        if (fragmentProgram &&
            i < fragmentProgram->spirv_resources_list[_FRAGMENT_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].count) {
            resource = &fragmentProgram->spirv_resources_list[_FRAGMENT_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].list[i];
        }
        if (mglShouldSkipStageTextureResource(fragmentProgram,
                                              _FRAGMENT_SHADER,
                                              SPVC_RESOURCE_TYPE_STORAGE_IMAGE,
                                              resource)) {
            continue;
        }

        GLuint metalSlot = resource ? mglMetalResourceSlot(resource)
                                    : [self getProgramBinding:_FRAGMENT_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        GLuint glUnit = resource ? (resource->sampler_unit >= 0 ? (GLuint)resource->sampler_unit : resource->gl_binding)
                                 : [self getProgramGLBinding:_FRAGMENT_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        if (metalSlot >= TEXTURE_UNITS || glUnit >= TEXTURE_UNITS) {
            continue;
        }

        Texture *ptr = STATE(image_units[glUnit].tex);
        id<MTLTexture> texture = nil;
        if (ptr) {
            MGL_ABORT_TBIND_IF_ENCODER_CLOSED();
            texture = (__bridge id<MTLTexture>)(ptr->mtl_data);

            /* Create a mipmap-level-specific texture view so that imageSize()
             * in the shader returns the dimensions at the bound level, not
             * level 0.  Metal's get_width()/get_height() on a view created
             * with levels={N,1} returns the size at level N (the view's
             * level 0 maps to the original's level N).  Without this view,
             * glBindImageTexture's <level> parameter is silently ignored
             * and all imageSize queries return level-0 dimensions. */
            GLuint imgLevel = STATE(image_units[glUnit].level);
            if (imgLevel > 0u && texture) {
                /* Cube and cube-array textures pack 6 face-slices per cube;
                 * the view's slice count must be a multiple of 6 for these
                 * types.  Other types use arrayLength directly. */
                NSUInteger sliceCount = texture.arrayLength;
                if (texture.textureType == MTLTextureTypeCube ||
                    texture.textureType == MTLTextureTypeCubeArray) {
                    sliceCount = texture.arrayLength * 6u;
                }
                id<MTLTexture> levelView = [texture newTextureViewWithPixelFormat:texture.pixelFormat
                                                                       textureType:texture.textureType
                                                                            levels:NSMakeRange(imgLevel, 1)
                                                                            slices:NSMakeRange(0, sliceCount)];
                if (levelView) {
                    texture = levelView;
                }
            }
        }

        [self setFragmentTextureIfNeeded:texture atIndex:metalSlot];
    }
    return true;
}

- (void)bindSeparateSamplersAndArrayTextures:(Program *)vertexProgram
                              fragmentProgram:(Program *)fragmentProgram
                        fragmentProgramName:(GLuint)fragmentProgramName
                          vertexProgramName:(GLuint)vertexProgramName
                             defaultSampler:(id<MTLSamplerState>)defaultSampler
                                    bindCall:(uint64_t)bindCall
                                  traceBind:(bool)traceBind
                         separateSamplerCount:(GLuint *)separateSamplerCount
                           boundSeparateSamplers:(GLuint *)boundSeparateSamplers
{
    // Bind separate samplers explicitly.
    *separateSamplerCount = [self getProgramBindingCount:_FRAGMENT_SHADER type:SPVC_RESOURCE_TYPE_SEPARATE_SAMPLERS];
    *boundSeparateSamplers = 0;
    for (GLuint i = 0; i < *separateSamplerCount; i++)
    {
        GLuint spirvBinding = [self getProgramBinding:_FRAGMENT_SHADER type:SPVC_RESOURCE_TYPE_SEPARATE_SAMPLERS index:(int)i];
        GLuint glBinding = [self getProgramGLBinding:_FRAGMENT_SHADER type:SPVC_RESOURCE_TYPE_SEPARATE_SAMPLERS index:(int)i];
        if (spirvBinding >= TEXTURE_UNITS || glBinding >= TEXTURE_UNITS) {
            continue;
        }
        Program *sampleProgram = fragmentProgram;
        SpirvResource *samplerResource = NULL;
        if (sampleProgram &&
            i < sampleProgram->spirv_resources_list[_FRAGMENT_SHADER][SPVC_RESOURCE_TYPE_SEPARATE_SAMPLERS].count) {
            samplerResource = &sampleProgram->spirv_resources_list[_FRAGMENT_SHADER][SPVC_RESOURCE_TYPE_SEPARATE_SAMPLERS].list[i];
        }
        if (mglShouldSkipStageSamplerResource(sampleProgram,
                                              _FRAGMENT_SHADER,
                                              SPVC_RESOURCE_TYPE_SEPARATE_SAMPLERS,
                                              samplerResource)) {
            continue;
        }
        GLuint textureUnit = [self textureUnitForSampledResource:samplerResource
                                                    metalBinding:spirvBinding
                                                           stage:_FRAGMENT_SHADER];

        id<MTLSamplerState> sampler = nil;
        if (textureUnit < TEXTURE_UNITS && STATE(texture_samplers[textureUnit])) {
            Sampler *glSampler = STATE(texture_samplers[textureUnit]);
            if (glSampler->dirty_bits && glSampler->mtl_data) {
                mglSafeReleaseMetalObj((void **)&glSampler->mtl_data);
            }
            if (glSampler->mtl_data == NULL) {
                glSampler->mtl_data = (void *)CFBridgingRetain([self createMTLSamplerForTexParam:&glSampler->params target:GL_TEXTURE_2D]);
                glSampler->dirty_bits = 0;
            }
            sampler = (__bridge id<MTLSamplerState>)(glSampler->mtl_data);
        }

        if (!sampler) {
            sampler = defaultSampler;
        }
        if (sampler && spirvBinding < kMaxFragmentSamplerSlots) {
            [self setFragmentSamplerStateIfNeeded:sampler atIndex:spirvBinding];
            boundSeparateSamplers++;
        }

        if (traceBind && i < 6) {
            MGLTraceNSLog(@"MGL TRACE texbind.separateSampler call=%llu idx=%u binding=%u unit=%u sampler=%p",
                  (unsigned long long)bindCall,
                  (unsigned)i,
                  (unsigned)spirvBinding,
                  (unsigned)textureUnit,
                  sampler);
        }
    }

    Program *arrayPrograms[] = { vertexProgram, fragmentProgram };
    int arrayStages[] = { _VERTEX_SHADER, _FRAGMENT_SHADER };
    for (NSUInteger programIndex = 0; programIndex < 2; programIndex++) {
        Program *arrayProgram = arrayPrograms[programIndex];
        int arrayStage = arrayStages[programIndex];
        if (!arrayProgram) {
            continue;
        }

        SpirvResourceList *arrayResources =
            &arrayProgram->spirv_resources_list[arrayStage][SPVC_RESOURCE_TYPE_SAMPLED_IMAGE];
        for (GLuint resourceIndex = 0; arrayResources->list && resourceIndex < arrayResources->count; resourceIndex++) {
            SpirvResource *resource = &arrayResources->list[resourceIndex];
            if (resource->gl_array_size <= 1) {
                continue;
            }

            MTLTextureType expectedType = [self getProgramExpectedTextureType:arrayStage
                                                                         type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                                        index:(int)resourceIndex];
            MGLTextureDataKind expectedKind = [self getProgramExpectedTextureDataKind:arrayStage
                                                                              type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                                             index:(int)resourceIndex];
            for (GLint element = 1; element < resource->gl_array_size; element++) {
                GLuint metalSlot = mglMetalResourceSlotForElement(resource, element);
                if (metalSlot >= TEXTURE_UNITS) {
                    break;
                }

                GLuint textureUnit = [self textureUnitForSampledResource:NULL
                                                             metalBinding:metalSlot
                                                                    stage:arrayStage];
                Texture *arrayTexture = [self textureForSampledResource:NULL
                                                            metalBinding:metalSlot
                                                                    stage:arrayStage
                                                             expectedType:expectedType];
                id<MTLTexture> metalTexture = nil;
                id<MTLSamplerState> metalSampler = defaultSampler;
                if (arrayTexture && [self bindMTLTexture:arrayTexture]) {
                    metalTexture = (__bridge id<MTLTexture>)(arrayTexture->mtl_data);
                    if (textureUnit < TEXTURE_UNITS && STATE(texture_samplers[textureUnit])) {
                        Sampler *glSampler = STATE(texture_samplers[textureUnit]);
                        if (glSampler->mtl_data == NULL) {
                            glSampler->mtl_data = (void *)CFBridgingRetain(
                                [self createMTLSamplerForTexParam:&glSampler->params target:arrayTexture->target]);
                            glSampler->dirty_bits = 0;
                        }
                        metalSampler = (__bridge id<MTLSamplerState>)(glSampler->mtl_data);
                    } else if (arrayTexture->params.mtl_data) {
                        metalSampler = (__bridge id<MTLSamplerState>)(arrayTexture->params.mtl_data);
                    }
                }
                if (arrayTexture) {
                    metalTexture = mglSampledTextureViewForBaseLevel(arrayTexture, metalTexture);
                }
                if (!metalTexture) {
                    metalTexture = [self fallbackSampledTextureForExpectedType:expectedType
                                                                      dataKind:expectedKind];
                    metalSampler = defaultSampler;
                }

                if (arrayStage == _VERTEX_SHADER) {
                    [self setVertexTextureIfNeeded:metalTexture atIndex:metalSlot];
                    if (metalSampler && metalSlot < kMaxFragmentSamplerSlots) {
                        [self setVertexSamplerStateIfNeeded:metalSampler atIndex:metalSlot];
                    }
                } else {
                    [self setFragmentTextureIfNeeded:metalTexture atIndex:metalSlot];
                    if (metalSampler && metalSlot < kMaxFragmentSamplerSlots) {
                        [self setFragmentSamplerStateIfNeeded:metalSampler atIndex:metalSlot];
                    }
                }
            }
        }
    }
}

@end
