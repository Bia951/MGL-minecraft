#import "MGLRenderer_Private.h"
#import "MGLRenderer+Draw_Private.h"
#import "mgl_metal_bridge.h"
#import "mgl_spirv_compile.h"
#import "mgl.h"

extern void mglRecordActivePrimitiveQueryDraw(GLMContext ctx, GLuint64 generated, GLuint64 written);

typedef enum MGLTCSStageInBaseType_t {
    MGLTCSStageInBaseFloat = 0,
    MGLTCSStageInBaseInt,
    MGLTCSStageInBaseUInt
} MGLTCSStageInBaseType;

typedef struct MGLTCSStageInMember_t {
    GLuint attribute;
    NSUInteger offset;
    NSUInteger size;
    NSUInteger componentBytes;
    GLuint components;
    MGLTCSStageInBaseType baseType;
} MGLTCSStageInMember;

static const uint8_t *mglRendererReadableBufferBytes(Buffer *buffer)
{
    if (!buffer) {
        return NULL;
    }
    if (buffer->data.buffer_data && ((uintptr_t)buffer->data.buffer_data >= 0x1000ull)) {
        return (const uint8_t *)(uintptr_t)buffer->data.buffer_data;
    }
    if (buffer->data.mtl_data) {
        id<MTLBuffer> mtlBuffer = (__bridge id<MTLBuffer>)(buffer->data.mtl_data);
        if (mtlBuffer && mtlBuffer.contents) {
            return (const uint8_t *)mtlBuffer.contents;
        }
    }
    return NULL;
}

static bool mglTCSStageInParseAttributeMarker(const char *member, GLuint *outAttribute)
{
    if (!member || !outAttribute) {
        return false;
    }
    const char *marker = strstr(member, "/*mgl_attribute(");
    if (marker) {
        marker += strlen("/*mgl_attribute(");
        char *end = NULL;
        unsigned long value = strtoul(marker, &end, 10);
        if (end && end != marker && value < MAX_ATTRIBS) {
            *outAttribute = (GLuint)value;
            return true;
        }
    }

    const char *attr = strstr(member, "[[attribute(");
    if (attr) {
        attr += strlen("[[attribute(");
        char *end = NULL;
        unsigned long value = strtoul(attr, &end, 10);
        if (end && end != attr && value < MAX_ATTRIBS) {
            *outAttribute = (GLuint)value;
            return true;
        }
    }
    return false;
}

static void mglTCSStageInDescribeMember(const char *member,
                                        NSUInteger *outSize,
                                        NSUInteger *outAlign,
                                        NSUInteger *outComponentBytes,
                                        GLuint *outComponents,
                                        MGLTCSStageInBaseType *outBaseType)
{
    NSUInteger memberSize = 16u;
    NSUInteger memberAlign = 16u;
    NSUInteger componentBytes = 4u;
    GLuint components = 4u;
    MGLTCSStageInBaseType baseType = MGLTCSStageInBaseFloat;

    if (!member) {
        goto done;
    }

    if (strstr(member, "uint") || strstr(member, "uchar") || strstr(member, "ushort")) {
        baseType = MGLTCSStageInBaseUInt;
    } else if (strstr(member, "int") || strstr(member, "char") || strstr(member, "short")) {
        baseType = MGLTCSStageInBaseInt;
    }

    if      (strstr(member, "float4"))  { memberSize = 16; memberAlign = 16; componentBytes = 4; components = 4; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "float3"))  { memberSize = 16; memberAlign = 16; componentBytes = 4; components = 3; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "float2"))  { memberSize =  8; memberAlign =  8; componentBytes = 4; components = 2; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "float"))   { memberSize =  4; memberAlign =  4; componentBytes = 4; components = 1; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "double4")) { memberSize = 32; memberAlign = 32; componentBytes = 8; components = 4; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "double3")) { memberSize = 32; memberAlign = 32; componentBytes = 8; components = 3; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "double2")) { memberSize = 16; memberAlign = 16; componentBytes = 8; components = 2; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "double"))  { memberSize =  8; memberAlign =  8; componentBytes = 8; components = 1; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "half4"))   { memberSize =  8; memberAlign =  8; componentBytes = 2; components = 4; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "half3"))   { memberSize =  8; memberAlign =  8; componentBytes = 2; components = 3; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "half2"))   { memberSize =  4; memberAlign =  4; componentBytes = 2; components = 2; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "half"))    { memberSize =  2; memberAlign =  2; componentBytes = 2; components = 1; baseType = MGLTCSStageInBaseFloat; }
    else if (strstr(member, "4") && (strstr(member, "int") || strstr(member, "char"))) { memberSize = 16; memberAlign = 16; componentBytes = 4; components = 4; }
    else if (strstr(member, "3") && (strstr(member, "int") || strstr(member, "char"))) { memberSize = 16; memberAlign = 16; componentBytes = 4; components = 3; }
    else if (strstr(member, "2") && (strstr(member, "int") || strstr(member, "char"))) { memberSize =  8; memberAlign =  8; componentBytes = 4; components = 2; }
    else if (strstr(member, "int") || strstr(member, "uint") || strstr(member, "char") || strstr(member, "uchar")) { memberSize = 4; memberAlign = 4; componentBytes = 4; components = 1; }
    else if (strstr(member, "short4") || strstr(member, "ushort4")) { memberSize = 8; memberAlign = 8; componentBytes = 2; components = 4; }
    else if (strstr(member, "short3") || strstr(member, "ushort3")) { memberSize = 8; memberAlign = 8; componentBytes = 2; components = 3; }
    else if (strstr(member, "short2") || strstr(member, "ushort2")) { memberSize = 4; memberAlign = 4; componentBytes = 2; components = 2; }
    else if (strstr(member, "short")  || strstr(member, "ushort"))  { memberSize = 2; memberAlign = 2; componentBytes = 2; components = 1; }
    else if (strstr(member, "bool"))   { memberSize = 1; memberAlign = 1; componentBytes = 1; components = 1; baseType = MGLTCSStageInBaseUInt; }

done:
    if (outSize) *outSize = memberSize;
    if (outAlign) *outAlign = memberAlign;
    if (outComponentBytes) *outComponentBytes = componentBytes;
    if (outComponents) *outComponents = components;
    if (outBaseType) *outBaseType = baseType;
}

static NSUInteger mglParseTCSStageInMembers(const char *msl,
                                            MGLTCSStageInMember *members,
                                            NSUInteger capacity,
                                            NSUInteger *outStride)
{
    if (outStride) {
        *outStride = 0u;
    }
    if (!msl) {
        return 0u;
    }

    const char *cursor = msl;
    while ((cursor = strstr(cursor, "struct ")) != NULL) {
        cursor += 7;
        while (*cursor == ' ' || *cursor == '\t') {
            cursor++;
        }
        const char *nameStart = cursor;
        while (*cursor && *cursor != ' ' && *cursor != '\t' &&
               *cursor != '\n' && *cursor != '\r' && *cursor != '{') {
            cursor++;
        }
        size_t nameLen = (size_t)(cursor - nameStart);
        if (nameLen <= 3u || strncmp(nameStart + nameLen - 3u, "_in", 3u) != 0) {
            continue;
        }

        const char *braceStart = strchr(cursor, '{');
        if (!braceStart) {
            continue;
        }
        const char *braceEnd = braceStart + 1;
        int depth = 1;
        while (*braceEnd && depth > 0) {
            if (*braceEnd == '{') depth++;
            else if (*braceEnd == '}') depth--;
            braceEnd++;
        }
        if (depth != 0) {
            continue;
        }

        NSUInteger running = 0u;
        NSUInteger maxAlign = 1u;
        NSUInteger memberCount = 0u;
        const char *p = braceStart + 1;
        while (p < braceEnd - 1) {
            const char *semi = p;
            while (semi < braceEnd - 1 && *semi != ';') {
                semi++;
            }
            if (semi >= braceEnd - 1) {
                break;
            }

            const char *mp = p;
            while (mp < semi && isspace((unsigned char)*mp)) {
                mp++;
            }
            size_t mlen = (size_t)(semi - mp);
            if (mlen > 0u) {
                char member[512];
                if (mlen >= sizeof(member)) {
                    mlen = sizeof(member) - 1u;
                }
                memcpy(member, mp, mlen);
                member[mlen] = '\0';

                NSUInteger arrayCount = 1u;
                char *arr = strchr(member, '[');
                if (arr) {
                    *arr = '\0';
                    unsigned long cnt = strtoul(arr + 1, NULL, 10);
                    if (cnt > 0u) {
                        arrayCount = (NSUInteger)cnt;
                    }
                }

                NSUInteger memberSize = 0u;
                NSUInteger memberAlign = 0u;
                NSUInteger componentBytes = 0u;
                GLuint components = 0u;
                MGLTCSStageInBaseType baseType = MGLTCSStageInBaseFloat;
                mglTCSStageInDescribeMember(member,
                                            &memberSize,
                                            &memberAlign,
                                            &componentBytes,
                                            &components,
                                            &baseType);
                if (memberAlign == 0u) {
                    memberAlign = 1u;
                }
                if (memberAlign > maxAlign) {
                    maxAlign = memberAlign;
                }
                running = (running + memberAlign - 1u) & ~(memberAlign - 1u);

                GLuint attribute = 0u;
                if (mglTCSStageInParseAttributeMarker(mp, &attribute) && memberCount < capacity) {
                    members[memberCount].attribute = attribute;
                    members[memberCount].offset = running;
                    members[memberCount].size = memberSize * arrayCount;
                    members[memberCount].componentBytes = componentBytes;
                    members[memberCount].components = components;
                    members[memberCount].baseType = baseType;
                    memberCount++;
                }

                running += memberSize * arrayCount;
            }
            p = semi + 1;
        }

        running = (running + maxAlign - 1u) & ~(maxAlign - 1u);
        if (outStride) {
            *outStride = running;
        }
        return memberCount;
    }
    return 0u;
}

static void mglWriteTCSStageInComponent(uint8_t *dst,
                                        const MGLTCSStageInMember *member,
                                        NSUInteger component,
                                        double value)
{
    if (!dst || !member || component >= member->components) {
        return;
    }
    uint8_t *componentDst = dst + member->offset + (component * member->componentBytes);
    switch (member->baseType) {
        case MGLTCSStageInBaseInt: {
            int32_t v = (int32_t)value;
            memcpy(componentDst, &v, MIN(member->componentBytes, sizeof(v)));
            break;
        }
        case MGLTCSStageInBaseUInt: {
            uint32_t v = (value < 0.0) ? 0u : (uint32_t)value;
            memcpy(componentDst, &v, MIN(member->componentBytes, sizeof(v)));
            break;
        }
        case MGLTCSStageInBaseFloat:
        default: {
            float v = (float)value;
            memcpy(componentDst, &v, MIN(member->componentBytes, sizeof(v)));
            break;
        }
    }
}

static bool mglShaderSourceContainsAny(const char *src, const char *const *needles, size_t count)
{
    if (!src) {
        return false;
    }
    for (size_t i = 0; i < count; i++) {
        if (needles[i] && strstr(src, needles[i])) {
            return true;
        }
    }
    return false;
}

static bool mglTessControlUnitPassthroughForPatchSize(const char *tcs, GLuint patchVertices)
{
    const char *outer0[] = {
        "gl_TessLevelOuter[0] = 1.0",
        "gl_TessLevelOuter[0]=1.0"
    };
    const char *outer1[] = {
        "gl_TessLevelOuter[1] = 1.0",
        "gl_TessLevelOuter[1]=1.0"
    };
    const char *outer2[] = {
        "gl_TessLevelOuter[2] = 1.0",
        "gl_TessLevelOuter[2]=1.0"
    };
    const char *outer3[] = {
        "gl_TessLevelOuter[3] = 1.0",
        "gl_TessLevelOuter[3]=1.0"
    };
    const char *inner0[] = {
        "gl_TessLevelInner[0] = 1.0",
        "gl_TessLevelInner[0]=1.0"
    };
    const char *inner1[] = {
        "gl_TessLevelInner[1] = 1.0",
        "gl_TessLevelInner[1]=1.0"
    };
    const char *positionCopy[] = {
        "gl_out[gl_InvocationID].gl_Position = gl_in[gl_InvocationID].gl_Position",
        "gl_out[gl_InvocationID].gl_Position=gl_in[gl_InvocationID].gl_Position"
    };

    if (!tcs ||
        !mglShaderSourceContainsAny(tcs, outer0, sizeof(outer0) / sizeof(outer0[0])) ||
        !mglShaderSourceContainsAny(tcs, outer1, sizeof(outer1) / sizeof(outer1[0])) ||
        !mglShaderSourceContainsAny(tcs, positionCopy, sizeof(positionCopy) / sizeof(positionCopy[0]))) {
        return false;
    }

    if (patchVertices >= 3u &&
        (!mglShaderSourceContainsAny(tcs, inner0, sizeof(inner0) / sizeof(inner0[0])) ||
         !mglShaderSourceContainsAny(tcs, outer2, sizeof(outer2) / sizeof(outer2[0])))) {
        return false;
    }
    if (patchVertices >= 4u &&
        (!mglShaderSourceContainsAny(tcs, inner1, sizeof(inner1) / sizeof(inner1[0])) ||
         !mglShaderSourceContainsAny(tcs, outer3, sizeof(outer3) / sizeof(outer3[0])))) {
        return false;
    }

    switch (patchVertices) {
        case 1u:
            return strstr(tcs, "layout(vertices = 1) out") ||
                   strstr(tcs, "layout(vertices=1) out") ||
                   strstr(tcs, "layout (vertices = 1) out") ||
                   strstr(tcs, "layout (vertices=1) out");
        case 2u:
            return strstr(tcs, "layout(vertices = 2) out") ||
                   strstr(tcs, "layout(vertices=2) out") ||
                   strstr(tcs, "layout (vertices = 2) out") ||
                   strstr(tcs, "layout (vertices=2) out");
        case 3u:
            return strstr(tcs, "layout(vertices = 3) out") ||
                   strstr(tcs, "layout(vertices=3) out") ||
                   strstr(tcs, "layout (vertices = 3) out") ||
                   strstr(tcs, "layout (vertices=3) out");
        default:
            return false;
    }
}

static bool mglTessEvalUnitPassthroughForPatchSize(const char *tes, GLuint patchVertices)
{
    if (!tes) {
        return false;
    }

    const char *sideEffectNeedles[] = {
        "imageStore",
        "atomic",
        "barrier(",
        "memoryBarrier",
        "texture(",
        "texelFetch",
        "discard"
    };
    if (mglShaderSourceContainsAny(tes, sideEffectNeedles,
                                   sizeof(sideEffectNeedles) / sizeof(sideEffectNeedles[0]))) {
        return false;
    }

    switch (patchVertices) {
        case 1u:
            return strstr(tes, "gl_Position = gl_in[0].gl_Position") &&
                   !strstr(tes, "gl_TessCoord");
        case 2u:
            return strstr(tes, "gl_Position = mix(gl_in[0].gl_Position, gl_in[1].gl_Position, gl_TessCoord.x)") ||
                   strstr(tes, "gl_Position=mix(gl_in[0].gl_Position,gl_in[1].gl_Position,gl_TessCoord.x)") ||
                   (strstr(tes, "gl_in[0].gl_Position * (1.0 - gl_TessCoord.x)") &&
                    strstr(tes, "gl_in[1].gl_Position * gl_TessCoord.x"));
        case 3u:
            return strstr(tes, "gl_in[0].gl_Position * gl_TessCoord.x") &&
                   strstr(tes, "gl_in[1].gl_Position * gl_TessCoord.y") &&
                   strstr(tes, "gl_in[2].gl_Position * gl_TessCoord.z") &&
                   strstr(tes, "gl_Position =");
        default:
            return false;
    }
}

static bool mglTessellationShadersArePassthrough(Program *program, GLuint patchVertices)
{
    const char *tcs = (program && program->shader_slots[_TESS_CONTROL_SHADER])
        ? program->shader_slots[_TESS_CONTROL_SHADER]->src
        : NULL;
    const char *tes = (program && program->shader_slots[_TESS_EVALUATION_SHADER])
        ? program->shader_slots[_TESS_EVALUATION_SHADER]->src
        : NULL;
    if (!tcs || !tes) {
        return false;
    }

    return mglTessControlUnitPassthroughForPatchSize(tcs, patchVertices) &&
           mglTessEvalUnitPassthroughForPatchSize(tes, patchVertices) &&
           !strstr(tcs, "gl_PrimitiveID") &&
           !strstr(tes, "gl_PrimitiveID") &&
           !strstr(tcs, "gl_Layer") &&
           !strstr(tes, "gl_Layer") &&
           !strstr(tcs, "gl_ViewportIndex") &&
           !strstr(tes, "gl_ViewportIndex");
}

bool mglResolvePassthroughPatchModeForContext(GLMContext drawCtx,
                                                     GLenum *mode,
                                                     const char *label)
{
    if (!drawCtx || !mode || *mode != GL_PATCHES) {
        return false;
    }

    GLuint patchVertices = drawCtx->state.var.patch_vertices;
    GLenum passthroughMode = GL_PATCHES;
    switch (patchVertices) {
        case 1u: passthroughMode = GL_POINTS; break;
        case 2u: passthroughMode = GL_LINES; break;
        case 3u: passthroughMode = GL_TRIANGLES; break;
        default: return false;
    }

    Program *tessProgram = mglResolveProgramForStageFromState(drawCtx, _TESS_CONTROL_SHADER);
    if (!tessProgram) {
        tessProgram = mglResolveProgramForStageFromState(drawCtx, _TESS_EVALUATION_SHADER);
    }
    if (!mglTessellationShadersArePassthrough(tessProgram, patchVertices)) {
        return false;
    }

    static uint64_t s_passthroughTessDrawSkipCount = 0;
    uint64_t hit = ++s_passthroughTessDrawSkipCount;
    if (hit <= 16ull || (hit % 512ull) == 0ull) {
        NSLog(@"MGL INFO: Drawing passthrough tessellation label=%s as primitive mode=0x%x hit=%llu",
              label ? label : "(unknown)",
              (unsigned)passthroughMode,
              (unsigned long long)hit);
    }
    *mode = passthroughMode;
    return true;
}

@implementation MGLRenderer (Tessellation)

#pragma mark Tessellation dispatch

/* Bind stage buffers (UBO, SSBO, atomic counters) to a compute encoder for
 * tessellation stages (TCS/TES) that are dispatched as compute kernels.
 * Uses a local BufferMapList since tessellation stages don't have a
 * persistent one in the context state. */
- (bool) bindTessStageBuffersToComputeEncoder:(id <MTLComputeCommandEncoder>) computeCommandEncoder
                                        stage:(int) stage
{
    if (!computeCommandEncoder) {
        return false;
    }

    BufferMapList stageBufferMap;
    memset(&stageBufferMap, 0, sizeof(stageBufferMap));

    if (![self mapGLBuffersToMTLBufferMap:&stageBufferMap stage:stage]) {
        return false;
    }

    for (GLuint i = 0; i < stageBufferMap.count; i++) {
        BufferMap *map = &stageBufferMap.buffers[i];
        Buffer *ptr = map->buf;
        if (!ptr) {
            continue;
        }
        /* Ensure Metal buffer is created (lazy allocation). */
        if (!ptr->data.mtl_data) {
            [self bindMTLBuffer:ptr];
        }
        if (!ptr->data.mtl_data) {
            continue;
        }

        NSUInteger metalBindingIndex = map->has_metal_binding
            ? (NSUInteger)map->metal_binding_index
            : (NSUInteger)map->buffer_base_index;
        if (metalBindingIndex >= kMGLMaxMetalVertexBufferCount) {
            continue;
        }
        if (map->offset < 0) {
            continue;
        }
        NSUInteger bindOffset = (NSUInteger)map->offset;

        id<MTLBuffer> buffer = (__bridge id<MTLBuffer>)(ptr->data.mtl_data);
        if (!buffer || bindOffset >= buffer.length) {
            continue;
        }

        [computeCommandEncoder setBuffer:buffer offset:bindOffset atIndex:metalBindingIndex];
    }

    Program *stageProgram = mglResolveProgramForStageFromState(ctx, stage);
    if (stageProgram && stageProgram->spirv[stage].needs_buffer_size_buffer &&
        !stageProgram->spirv[stage].uses_argument_buffers)
    {
        uint32_t sizeConstants[31];
        memset(sizeConstants, 0, sizeof(sizeConstants));

        for (GLuint i = 0; i < stageBufferMap.count; i++)
        {
            BufferMap *map = &stageBufferMap.buffers[i];
            if (!map->buf)
                continue;
            NSUInteger metalSlot = map->has_metal_binding
                ? (NSUInteger)map->metal_binding_index
                : (NSUInteger)map->buffer_base_index;
            if (metalSlot >= 31 || metalSlot == MGL_BUFFER_SIZE_BUFFER_INDEX)
                continue;
            GLsizeiptr visibleSize = map->size > 0 ? map->size : (map->buf->size - map->offset);
            if (visibleSize < 0) visibleSize = 0;
            sizeConstants[metalSlot] = (uint32_t)visibleSize;
        }

        id<MTLBuffer> sizeBuffer = [_device newBufferWithBytes:sizeConstants
                                                        length:sizeof(sizeConstants)
                                                       options:MTLResourceStorageModeShared];
        if (sizeBuffer) {
            [computeCommandEncoder setBuffer:sizeBuffer
                                      offset:0
                                     atIndex:MGL_BUFFER_SIZE_BUFFER_INDEX];
        }
    }

    return true;
}

/* Dispatch a tessellation control shader (TCS) as a Metal compute kernel.
 * SPIRV-Cross lowers GL_TESS_CONTROL_SHADER to `kernel void` and writes
 * tessellation factors to buffer(26) and per-patch output to buffer(27).
 * Indirect params (vertexCount, instanceCount) go in buffer(29).
 *
 * For shader_image_size tests the TCS kernel only needs storage images and
 * the tess-factor / indirect-param buffers — it has no vertex input.
 */
- (void)bindPointSizeParamsToComputeEncoder:(id<MTLComputeCommandEncoder>)computeEncoder
                                    program:(Program *)program
                                      stage:(int)stage
{
    if (!computeEncoder || !program || stage < 0 || stage >= _MAX_SHADER_TYPES) {
        return;
    }
    const char *msl = program->spirv[stage].msl_str;
    if (!msl || !strstr(msl, "_mgl_point_size_params")) {
        return;
    }
    GLuint psSlot = program->spirv[stage].point_size_buffer_slot;
    if (psSlot >= kMGLMaxMetalVertexBufferCount) {
        return;
    }
    float pointSizeParams[2] = {
        ctx && ctx->state.var.point_size > 0.0f ? ctx->state.var.point_size : 1.0f,
        ctx && ctx->state.caps.program_point_size ? 1.0f : 0.0f
    };
    [computeEncoder setBytes:pointSizeParams
                      length:sizeof(pointSizeParams)
                     atIndex:psSlot];
}

- (id<MTLBuffer>)newTCSStageInBufferForContext:(GLMContext)drawCtx
                                       program:(Program *)tcsProgram
                                         first:(GLint)first
                                         count:(GLsizei)count
                                     indexType:(GLenum)indexType
                                       indices:(const void *)indices
                                    baseVertex:(GLint)baseVertex
                                  baseInstance:(GLuint)baseInstance
                                 patchVertices:(GLuint)patchVertices
                                    patchCount:(GLuint)patchCount
                                     outStride:(NSUInteger *)outStride
{
    if (outStride) {
        *outStride = 0u;
    }
    if (!drawCtx || !tcsProgram || count <= 0) {
        return nil;
    }

    const char *tcsMsl = tcsProgram->spirv[_TESS_CONTROL_SHADER].msl_str;
    if (!tcsMsl || !strstr(tcsMsl, "_mgl_tcs_in_buffer")) {
        return nil;
    }

    MGLTCSStageInMember members[MAX_ATTRIBS];
    memset(members, 0, sizeof(members));
    NSUInteger tcsInStride = 0u;
    NSUInteger memberCount = mglParseTCSStageInMembers(tcsMsl,
                                                       members,
                                                       MAX_ATTRIBS,
                                                       &tcsInStride);
    if (tcsInStride == 0u) {
        tcsInStride = mglComputeMSLStructSizeBySuffix(tcsMsl, "_in", 3);
    }
    if (tcsInStride == 0u) {
        NSLog(@"MGL TESS WARNING: unable to compute TCS stage_in stride for program %u",
              (unsigned)tcsProgram->name);
        return nil;
    }

    NSUInteger tcsInVertices = (NSUInteger)patchCount * (NSUInteger)MAX(patchVertices, 1u);
    if (tcsInVertices < (NSUInteger)count) {
        tcsInVertices = (NSUInteger)count;
    }
    if (tcsInVertices == 0u || tcsInStride > NSUIntegerMax / tcsInVertices) {
        return nil;
    }

    VertexArray *vao = mglCurrentVAO(drawCtx, "tcs.stage_in");
    if (!vao) {
        return nil;
    }

    const uint8_t *indexBytes = NULL;
    NSUInteger indexOffset = (NSUInteger)(uintptr_t)indices;
    NSUInteger indexStride = 0u;
    uint32_t restartIndex = 0u;
    bool primitiveRestart = false;
    if (indexType != 0u) {
        indexStride = mglGLIndexElementSize(indexType);
        if (indexStride == 0u || indexOffset > NSUIntegerMax - ((NSUInteger)count * indexStride)) {
            return nil;
        }
        Buffer *ebo = getElementBuffer(drawCtx);
        if (!ebo || ![self processBuffer:ebo]) {
            NSLog(@"MGL TESS WARNING: TCS indexed stage_in has no readable element buffer");
            return nil;
        }
        const uint8_t *eboBytes = mglRendererReadableBufferBytes(ebo);
        NSUInteger bytesNeeded = (NSUInteger)count * indexStride;
        if (!eboBytes || indexOffset > (NSUInteger)ebo->size || ((NSUInteger)ebo->size - indexOffset) < bytesNeeded) {
            NSLog(@"MGL TESS WARNING: TCS indexed stage_in element range OOB offset=%lu needed=%lu size=%lld",
                  (unsigned long)indexOffset,
                  (unsigned long)bytesNeeded,
                  (long long)ebo->size);
            return nil;
        }
        indexBytes = eboBytes + indexOffset;
        primitiveRestart = mglPrimitiveRestartIndexForType(drawCtx, indexType, &restartIndex);
    }

    NSUInteger tcsInSize = tcsInStride * tcsInVertices;
    id<MTLBuffer> stageInBuffer = [_device newBufferWithLength:tcsInSize
                                                       options:MTLResourceStorageModeShared];
    if (!stageInBuffer) {
        return nil;
    }
    memset(stageInBuffer.contents, 0, tcsInSize);

    if (memberCount == 0u) {
        if (outStride) {
            *outStride = tcsInStride;
        }
        return stageInBuffer;
    }

    for (NSUInteger v = 0; v < tcsInVertices; v++) {
        if (v >= (NSUInteger)count) {
            continue;
        }

        int64_t vertexIndex64 = (int64_t)first + (int64_t)v;
        if (indexBytes) {
            uint32_t rawIndex = mglReadGLIndexValue(indexBytes, indexType, v);
            if (primitiveRestart && rawIndex == restartIndex) {
                continue;
            }
            vertexIndex64 = (int64_t)rawIndex + (int64_t)baseVertex;
        }
        if (vertexIndex64 < 0) {
            continue;
        }

        uint8_t *dstVertex = (uint8_t *)stageInBuffer.contents + (v * tcsInStride);
        for (NSUInteger m = 0; m < memberCount; m++) {
            const MGLTCSStageInMember *member = &members[m];
            if (member->attribute >= MAX_ATTRIBS ||
                member->offset >= tcsInStride ||
                member->size > tcsInStride - member->offset) {
                continue;
            }

            double values[4] = {0.0, 0.0, 0.0, 1.0};
            const VertexAttrib *attrib = &vao->attrib[member->attribute];
            MGLResolvedVertexAttribBinding resolved = {0};
            bool hasBinding = mglRendererResolveVertexAttribBinding(drawCtx,
                                                                    vao,
                                                                    member->attribute,
                                                                    "tcs.stage_in",
                                                                    &resolved);
            bool useCurrentValue =
                ((vao->enabled_attribs & (0x1u << member->attribute)) == 0u) &&
                !(vao->enabled_attribs == 0u && hasBinding);

            if (useCurrentValue) {
                uint8_t currentBytes[16];
                if (mglRendererBuildCurrentVertexAttribBytes(drawCtx,
                                                             member->attribute,
                                                             attrib,
                                                             currentBytes) > 0u) {
                    for (GLuint c = 0; c < MIN(attrib->size, 4u); c++) {
                        values[c] = mglDecodeVertexAttribComponent(currentBytes,
                                                                   attrib->type,
                                                                   attrib->normalized,
                                                                   c);
                    }
                }
            } else if (hasBinding) {
                Buffer *vbo = resolved.buffer;
                if (vbo && [self processBuffer:vbo]) {
                    const uint8_t *vboBytes = mglRendererReadableBufferBytes(vbo);
                    NSUInteger elementBytes = mglVertexAttribElementBytes(attrib->type, attrib->size);
                    NSUInteger stride = resolved.stride > 0u ? (NSUInteger)resolved.stride : elementBytes;
                    NSUInteger attribIndex = (NSUInteger)vertexIndex64;
                    if (resolved.divisor > 0u) {
                        attribIndex = (NSUInteger)(baseInstance / resolved.divisor);
                    }
                    if (vboBytes && elementBytes > 0u && stride > 0u &&
                        resolved.binding_offset >= 0 && resolved.relativeoffset >= 0) {
                        NSUInteger baseOffset = (NSUInteger)resolved.binding_offset + (NSUInteger)resolved.relativeoffset;
                        if (attribIndex <= (NSUIntegerMax - baseOffset) / stride) {
                            NSUInteger vertexOffset = baseOffset + attribIndex * stride;
                            if (vertexOffset <= (NSUInteger)vbo->size &&
                                ((NSUInteger)vbo->size - vertexOffset) >= elementBytes) {
                                GLboolean effectiveNormalized = attrib->normalized;
                                const uint8_t *src = vboBytes + vertexOffset;
                                for (GLuint c = 0; c < MIN(attrib->size, 4u); c++) {
                                    values[c] = mglDecodeVertexAttribComponent(src,
                                                                               attrib->type,
                                                                               effectiveNormalized,
                                                                               c);
                                }
                            }
                        }
                    }
                }
            }

            for (GLuint c = 0; c < member->components && c < 4u; c++) {
                mglWriteTCSStageInComponent(dstVertex, member, c, values[c]);
            }
        }
    }

    if (outStride) {
        *outStride = tcsInStride;
    }
    return stageInBuffer;
}

-(bool) dispatchTessControlShader:(GLMContext) glm_ctx
                          program:(Program *) tcsProgram
                            first:(GLint) first
                            count:(GLsizei) count
                        indexType:(GLenum) indexType
                          indices:(const void *) indices
                       baseVertex:(GLint) baseVertex
                     instanceCount:(GLsizei) drawInstanceCount
                     baseInstance:(GLuint) baseInstance
{
    if (!tcsProgram || !glm_ctx) {
        return false;
    }

    Shader *tcsShader = tcsProgram->shader_slots[_TESS_CONTROL_SHADER];
    if (!tcsShader || !tcsProgram->spirv[_TESS_CONTROL_SHADER].mtl_function) {
        NSLog(@"MGL TESS WARNING: TCS program %u has no compiled function", tcsProgram->name);
        return false;
    }

    id<MTLFunction> tcsFunc =
        (__bridge id<MTLFunction>)(tcsProgram->spirv[_TESS_CONTROL_SHADER].mtl_function);

    /* Create compute pipeline state for TCS kernel. */
    NSError *err = nil;
    id<MTLComputePipelineState> tcsPipeline = [_device newComputePipelineStateWithFunction:tcsFunc error:&err];
    if (!tcsPipeline) {
        NSLog(@"MGL TESS ERROR: failed to create TCS compute pipeline for program %u: %@",
              tcsProgram->name, err);
        return false;
    }

    /* PASS 1: Pre-resolve all Metal textures that the TCS kernel needs.
     * This must happen BEFORE we open a compute encoder, because lazy
     * Metal texture creation (bindMTLTexture:) may open its own blit
     * encoder on the command buffer, and Metal forbids two encoders
     * on the same command buffer simultaneously.  End any active render
     * encoder first for the same reason. */
    if (_currentRenderEncoder) {
        [_currentRenderEncoder endEncoding];
        _currentRenderEncoder = NULL;
    }

    /* Ensure a writable command buffer exists.  The GL_PATCHES path returns
     * before processGLState() (which normally creates the command buffer),
     * and prior operations (glBufferData, glEndQuery, etc.) may have
     * committed the previous command buffer. */
    if (!_currentCommandBuffer ||
        _currentCommandBuffer.status >= MTLCommandBufferStatusCommitted) {
        if (![self newCommandBuffer]) {
            NSLog(@"MGL TESS ERROR: failed to create command buffer for TCS dispatch");
            return false;
        }
    }

    GLuint tcsImgCount = [self getProgramBindingCount:_TESS_CONTROL_SHADER
                                                  type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE];
    for (GLuint i = 0; i < tcsImgCount; i++) {
        SpirvResource *resource = NULL;
        if (tcsProgram &&
            i < tcsProgram->spirv_resources_list[_TESS_CONTROL_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].count) {
            resource = &tcsProgram->spirv_resources_list[_TESS_CONTROL_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].list[i];
        }
        if (mglShouldSkipStageTextureResource(tcsProgram,
                                              _TESS_CONTROL_SHADER,
                                              SPVC_RESOURCE_TYPE_STORAGE_IMAGE,
                                              resource)) {
            continue;
        }
        GLuint glUnit = resource ? resource->gl_binding
                                 : [self getProgramGLBinding:_TESS_CONTROL_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        if (glUnit >= TEXTURE_UNITS) {
            continue;
        }
        Texture *ptr = STATE(image_units[glUnit].tex);
        if (ptr && !ptr->mtl_data) {
            [self bindMTLTexture:ptr];
        }
    }

    id<MTLComputeCommandEncoder> computeEncoder = mglProfileCompute(_currentCommandBuffer, __func__, __LINE__);
    if (!computeEncoder) {
        NSLog(@"MGL TESS ERROR: failed to create compute encoder for TCS dispatch");
        return false;
    }

    [computeEncoder setComputePipelineState:tcsPipeline];

    /* PASS 2: Bind storage images for TCS stage. */
    for (GLuint i = 0; i < tcsImgCount; i++) {
        SpirvResource *resource = NULL;
        if (tcsProgram &&
            i < tcsProgram->spirv_resources_list[_TESS_CONTROL_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].count) {
            resource = &tcsProgram->spirv_resources_list[_TESS_CONTROL_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].list[i];
        }
        if (mglShouldSkipStageTextureResource(tcsProgram,
                                              _TESS_CONTROL_SHADER,
                                              SPVC_RESOURCE_TYPE_STORAGE_IMAGE,
                                              resource)) {
            continue;
        }
        GLuint metalSlot = resource ? mglMetalResourceSlot(resource)
                                    : [self getProgramBinding:_TESS_CONTROL_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        GLuint glUnit = resource ? resource->gl_binding
                                 : [self getProgramGLBinding:_TESS_CONTROL_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        if (metalSlot >= TEXTURE_UNITS || glUnit >= TEXTURE_UNITS) {
            continue;
        }
        Texture *ptr = STATE(image_units[glUnit].tex);
        id<MTLTexture> texture = nil;
        if (ptr) {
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
        [computeEncoder setTexture:texture atIndex:metalSlot];
    }

    /* Also bind sampled (read-only) images for TCS stage. */
    GLuint tcsSampledCount = [self getProgramBindingCount:_TESS_CONTROL_SHADER
                                                     type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE];
    for (GLuint i = 0; i < tcsSampledCount; i++) {
        SpirvResource *resource = NULL;
        if (tcsProgram &&
            i < tcsProgram->spirv_resources_list[_TESS_CONTROL_SHADER][SPVC_RESOURCE_TYPE_SAMPLED_IMAGE].count) {
            resource = &tcsProgram->spirv_resources_list[_TESS_CONTROL_SHADER][SPVC_RESOURCE_TYPE_SAMPLED_IMAGE].list[i];
        }
        if (mglShouldSkipStageTextureResource(tcsProgram,
                                              _TESS_CONTROL_SHADER,
                                              SPVC_RESOURCE_TYPE_SAMPLED_IMAGE,
                                              resource)) {
            continue;
        }
        GLuint metalSlot = resource ? mglMetalResourceSlot(resource)
                                    : [self getProgramBinding:_TESS_CONTROL_SHADER
                                                        type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                       index:(int)i];
        GLuint glUnit = resource ? resource->gl_binding
                                 : [self getProgramGLBinding:_TESS_CONTROL_SHADER
                                                        type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                       index:(int)i];
        if (metalSlot >= TEXTURE_UNITS || glUnit >= TEXTURE_UNITS) {
            continue;
        }
        Texture *ptr = STATE(active_textures[glUnit]);
        if (ptr && !ptr->mtl_data) {
            [self bindMTLTexture:ptr];
        }
        id<MTLTexture> texture = ptr ? (__bridge id<MTLTexture>)(ptr->mtl_data) : nil;
        [computeEncoder setTexture:texture atIndex:metalSlot];
    }

    /* Bind stage buffers (UBO, SSBO, atomic counters) for TCS. */
    [self bindTessStageBuffersToComputeEncoder:computeEncoder
                                         stage:_TESS_CONTROL_SHADER];
    [self bindPointSizeParamsToComputeEncoder:computeEncoder
                                      program:tcsProgram
                                        stage:_TESS_CONTROL_SHADER];

    /* Create indirect params buffer (buffer 29).
     * spvIndirectParams[0] = vertexCount, [1] = instanceCount. */
    GLuint patchVertices = MAX(1u, (GLuint)STATE(var.patch_vertices));
    GLuint vertexCount = (GLuint)count;
    GLuint instanceCount = (drawInstanceCount > 0) ? (GLuint)drawInstanceCount : 1u;

    /* Create TCS per-vertex output buffer (buffer 28 = spvOut).
     * TCS writes: spvOut[gl_PrimitiveID * outputVertices + invocationID]
     * where outputVertices = tess_control_output_vertices (layout(vertices=N) out).
     * Compute the per-vertex stride from the TCS stage output resources. */
    GLuint tcsOutVertices = tcsProgram->tess_control_output_vertices;
    if (tcsOutVertices == 0) tcsOutVertices = patchVertices;

    /* Compute the per-vertex stride by parsing the MSL output wrapper struct.
     * This includes built-in outputs (gl_Position, gl_PointSize, ...) and
     * Metal alignment padding, which the SPIRV-Cross resource list omits. */
    NSUInteger tcsOutStride = 0;
    const char *tcsMsl = tcsProgram->spirv[_TESS_CONTROL_SHADER].msl_str;
    if (tcsMsl) {
        tcsOutStride = mglComputeMSLOutputStructSize(tcsMsl);
    }
    /* Fallback: sum user-defined outputs from the resource list. */
    if (tcsOutStride == 0 && tcsProgram) {
        SpirvResourceList *outs =
            &tcsProgram->spirv_resources_list[_TESS_CONTROL_SHADER][SPVC_RESOURCE_TYPE_STAGE_OUTPUT];
        for (GLuint i = 0; outs->list && i < outs->count; i++) {
            GLenum gt = outs->list[i].gl_type;
            GLuint comps = 1, bytesPer = 4;
            if (gt == GL_FLOAT_VEC4 || gt == GL_INT_VEC4 || gt == GL_UNSIGNED_INT_VEC4 ||
                gt == GL_BOOL_VEC4) { comps = 4; }
            else if (gt == GL_FLOAT_VEC3 || gt == GL_INT_VEC3 || gt == GL_UNSIGNED_INT_VEC3 ||
                     gt == GL_BOOL_VEC3) { comps = 3; }
            else if (gt == GL_FLOAT_VEC2 || gt == GL_INT_VEC2 || gt == GL_UNSIGNED_INT_VEC2 ||
                     gt == GL_BOOL_VEC2) { comps = 2; }
            else if (gt == GL_FLOAT || gt == GL_INT || gt == GL_UNSIGNED_INT || gt == GL_BOOL) { comps = 1; }
            else if (gt == GL_DOUBLE_VEC4 || gt == GL_DOUBLE_VEC3 || gt == GL_DOUBLE_VEC2) {
                comps = (gt == GL_DOUBLE_VEC4) ? 4 : (gt == GL_DOUBLE_VEC3 ? 3 : 2);
                bytesPer = 8;
            }
            else { comps = 4; }
            tcsOutStride += comps * bytesPer;
        }
    }
    if (tcsOutStride == 0) tcsOutStride = 64;  /* fallback: 4 x float4 */
    _tcsOutputStride = tcsOutStride;
    _tcsOutVertices = tcsOutVertices;

    GLuint patchCountTC = vertexCount / patchVertices;
    if (patchCountTC == 0u) patchCountTC = 1u;
    NSUInteger tcsOutSize = (NSUInteger)patchCountTC * tcsOutVertices * tcsOutStride;
    _tcsOutputBuffer = [_device newBufferWithLength:tcsOutSize
                                            options:MTLResourceStorageModeShared];
    memset(_tcsOutputBuffer.contents, 0, tcsOutSize);
    [computeEncoder setBuffer:_tcsOutputBuffer offset:0 atIndex:28];

    /* Create TCS per-patch output buffer (buffer 27 = spvPatchOut).
     * TCS writes: spvPatchOut[gl_PrimitiveID].
     * The per-patch struct size is harder to compute generically; use a
     * generous estimate based on the patch output resources. */
    NSUInteger tcsPatchStride = 0;
    if (tcsProgram) {
        /* Per-patch outputs share SPVC_RESOURCE_TYPE_STAGE_OUTPUT with
         * per-vertex outputs; SpvDecorationPatch is reflected as is_per_patch. */
        SpirvResourceList *outs =
            &tcsProgram->spirv_resources_list[_TESS_CONTROL_SHADER][SPVC_RESOURCE_TYPE_STAGE_OUTPUT];
        for (GLuint i = 0; outs->list && i < outs->count; i++) {
            if (!outs->list[i].is_per_patch) continue;
            GLenum gt = outs->list[i].gl_type;
            GLuint comps = 1, bytesPer = 4;
            if (gt == GL_FLOAT_VEC4 || gt == GL_INT_VEC4 || gt == GL_UNSIGNED_INT_VEC4) { comps = 4; }
            else if (gt == GL_FLOAT_VEC3 || gt == GL_INT_VEC3 || gt == GL_UNSIGNED_INT_VEC3) { comps = 3; }
            else if (gt == GL_FLOAT_VEC2 || gt == GL_INT_VEC2 || gt == GL_UNSIGNED_INT_VEC2) { comps = 2; }
            else if (gt == GL_FLOAT || gt == GL_INT || gt == GL_UNSIGNED_INT) { comps = 1; }
            else { comps = 4; }
            tcsPatchStride += comps * bytesPer;
        }
    }
    if (tcsPatchStride == 0) tcsPatchStride = 16;  /* fallback: 1 x float4 */
    NSUInteger tcsPatchSize = (NSUInteger)patchCountTC * tcsPatchStride;
    _tcsPatchOutBuffer = [_device newBufferWithLength:tcsPatchSize
                                              options:MTLResourceStorageModeShared];
    memset(_tcsPatchOutBuffer.contents, 0, tcsPatchSize);
    [computeEncoder setBuffer:_tcsPatchOutBuffer offset:0 atIndex:27];

    GLuint indirectParams[2] = { patchVertices, instanceCount };
    id<MTLBuffer> indirectBuf = [_device newBufferWithBytes:indirectParams
                                                     length:sizeof(indirectParams)
                                                    options:MTLResourceStorageModeShared];
    [computeEncoder setBuffer:indirectBuf offset:0 atIndex:29];

    /* Create tessellation factor buffer (buffer 26).
     * MTLQuadTessellationFactorsHalf = 4 edge + 2 inner half-floats = 12 bytes/patch. */
    GLuint patchCount = vertexCount / patchVertices;
    if (patchCount == 0u) patchCount = 1u;
    NSUInteger tessFactorSize = (NSUInteger)patchCount * 12u;
    id<MTLBuffer> tessFactorBuf = [_device newBufferWithLength:tessFactorSize
                                                       options:MTLResourceStorageModeShared];
    memset(tessFactorBuf.contents, 0, tessFactorSize);
    [computeEncoder setBuffer:tessFactorBuf offset:0 atIndex:26];

    if (tcsMsl && strstr(tcsMsl, "_mgl_tcs_in_buffer")) {
        NSUInteger tcsInStride = 0u;
        id<MTLBuffer> tcsStageInBuffer =
            [self newTCSStageInBufferForContext:glm_ctx
                                        program:tcsProgram
                                          first:first
                                          count:count
                                      indexType:indexType
                                        indices:indices
                                     baseVertex:baseVertex
                                   baseInstance:baseInstance
                                  patchVertices:patchVertices
                                     patchCount:patchCount
                                      outStride:&tcsInStride];
        if (!tcsStageInBuffer) {
            NSLog(@"MGL TESS WARNING: failed to pack TCS stage_in buffer for program %u",
                  tcsProgram ? (unsigned)tcsProgram->name : 0u);
            [computeEncoder endEncoding];
            return false;
        }
        [computeEncoder setBuffer:tcsStageInBuffer
                            offset:0
                           atIndex:kMGLTCSStageInReplBufferIndex];
    }

    /* Dispatch: one threadgroup per patch, tcsOutVertices threads per threadgroup (one thread per TCS output vertex = gl_InvocationID). */
    MTLSize threadgroups = MTLSizeMake(patchCount, 1, 1);
    MTLSize threadsPerTG = MTLSizeMake(tcsOutVertices, 1, 1);
    [computeEncoder dispatchThreadgroups:threadgroups
                     threadsPerThreadgroup:threadsPerTG];

    [computeEncoder endEncoding];

    /* Save tess factor buffer for TES drawPatches path. */
    _tessFactorBuffer = tessFactorBuf;

    return true;
}

/* Dispatch a TES (Tessellation Evaluation Shader) when there is no TCS and
 * GL_RASTERIZER_DISCARD is active.  SPIRV-Cross lowers the TES to a Metal
 * post-tessellation vertex function (`[[patch(quad, 0)]] vertex ...`), but
 * macOS 26.5 SDK removed postTessellationVertexFunction / isTessellationEnabled
 * from MTLRenderPipelineDescriptor.  We therefore rewrite the TES MSL to a
 * plain compute kernel (mglFixMSLTesAsComputeKernel in program.c) and dispatch
 * it with a compute pipeline, exactly like TCS.
 *
 * The TES kernel uses gl_PrimitiveID (mapped to threadgroup_position_in_grid)
 * as the patch index.  We dispatch one threadgroup per patch with 1 thread
 * per threadgroup, so each invocation handles one patch. */
-(bool) dispatchTessEvaluationShader:(GLMContext) glm_ctx
                            program:(Program *) tesProgram
                              first:(GLint) first
                              count:(GLsizei) count
{
    if (!tesProgram || !glm_ctx) {
        return false;
    }

    Shader *tesShader = tesProgram->shader_slots[_TESS_EVALUATION_SHADER];
    if (!tesShader || !tesProgram->spirv[_TESS_EVALUATION_SHADER].mtl_function) {
        NSLog(@"MGL TESS WARNING: TES program %u has no compiled function", tesProgram->name);
        return false;
    }

    id<MTLFunction> tesFunc =
        (__bridge id<MTLFunction>)(tesProgram->spirv[_TESS_EVALUATION_SHADER].mtl_function);
    Spirv *tesStage = &tesProgram->spirv[_TESS_EVALUATION_SHADER];
    if (tesStage->point_size_buffer_slot == UINT32_MAX) {
        tesFunc = [self pointSizeFunction:tesFunc
                                 library:(__bridge id<MTLLibrary>)tesStage->mtl_library
                                 program:tesProgram override:mglPointSizeOverride(&glm_ctx->state)];
        if (!tesFunc) return false;
    }

    /* Create compute pipeline state for TES kernel. */
    NSError *err = nil;
    id<MTLComputePipelineState> tesPipeline = [_device newComputePipelineStateWithFunction:tesFunc error:&err];
    if (!tesPipeline) {
        NSLog(@"MGL TESS ERROR: failed to create TES compute pipeline for program %u: %@",
              tesProgram->name, err);
        return false;
    }

    /* PASS 1: Pre-resolve all Metal textures that the TES kernel needs.
     * Must happen before opening any encoder (same reason as TCS). */
    if (_currentRenderEncoder) {
        [_currentRenderEncoder endEncoding];
        _currentRenderEncoder = NULL;
    }

    /* Ensure a writable command buffer exists (same reason as TCS). */
    if (!_currentCommandBuffer ||
        _currentCommandBuffer.status >= MTLCommandBufferStatusCommitted) {
        if (![self newCommandBuffer]) {
            NSLog(@"MGL TESS ERROR: failed to create command buffer for TES dispatch");
            return false;
        }
    }

    GLuint tesImgCount = [self getProgramBindingCount:_TESS_EVALUATION_SHADER
                                                  type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE];
    for (GLuint i = 0; i < tesImgCount; i++) {
        SpirvResource *resource = NULL;
        if (tesProgram &&
            i < tesProgram->spirv_resources_list[_TESS_EVALUATION_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].count) {
            resource = &tesProgram->spirv_resources_list[_TESS_EVALUATION_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].list[i];
        }
        if (mglShouldSkipStageTextureResource(tesProgram,
                                              _TESS_EVALUATION_SHADER,
                                              SPVC_RESOURCE_TYPE_STORAGE_IMAGE,
                                              resource)) {
            continue;
        }
        GLuint glUnit = resource ? resource->gl_binding
                                 : [self getProgramGLBinding:_TESS_EVALUATION_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        if (glUnit >= TEXTURE_UNITS) {
            continue;
        }
        Texture *ptr = STATE(image_units[glUnit].tex);
        if (ptr && !ptr->mtl_data) {
            [self bindMTLTexture:ptr];
        }
    }

    id<MTLComputeCommandEncoder> computeEncoder = mglProfileCompute(_currentCommandBuffer, __func__, __LINE__);
    if (!computeEncoder) {
        NSLog(@"MGL TESS ERROR: failed to create compute encoder for TES dispatch");
        return false;
    }

    [computeEncoder setComputePipelineState:tesPipeline];

    /* PASS 2: Bind storage images for TES stage. */
    for (GLuint i = 0; i < tesImgCount; i++) {
        SpirvResource *resource = NULL;
        if (tesProgram &&
            i < tesProgram->spirv_resources_list[_TESS_EVALUATION_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].count) {
            resource = &tesProgram->spirv_resources_list[_TESS_EVALUATION_SHADER][SPVC_RESOURCE_TYPE_STORAGE_IMAGE].list[i];
        }
        if (mglShouldSkipStageTextureResource(tesProgram,
                                              _TESS_EVALUATION_SHADER,
                                              SPVC_RESOURCE_TYPE_STORAGE_IMAGE,
                                              resource)) {
            continue;
        }
        GLuint metalSlot = resource ? mglMetalResourceSlot(resource)
                                    : [self getProgramBinding:_TESS_EVALUATION_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        GLuint glUnit = resource ? resource->gl_binding
                                 : [self getProgramGLBinding:_TESS_EVALUATION_SHADER
                                                        type:SPVC_RESOURCE_TYPE_STORAGE_IMAGE
                                                       index:(int)i];
        if (metalSlot >= TEXTURE_UNITS || glUnit >= TEXTURE_UNITS) {
            continue;
        }
        Texture *ptr = STATE(image_units[glUnit].tex);
        id<MTLTexture> texture = nil;
        if (ptr) {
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
        [computeEncoder setTexture:texture atIndex:metalSlot];
    }

    /* Also bind sampled (read-only) images for TES stage. */
    GLuint tesSampledCount = [self getProgramBindingCount:_TESS_EVALUATION_SHADER
                                                     type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE];
    for (GLuint i = 0; i < tesSampledCount; i++) {
        SpirvResource *resource = NULL;
        if (tesProgram &&
            i < tesProgram->spirv_resources_list[_TESS_EVALUATION_SHADER][SPVC_RESOURCE_TYPE_SAMPLED_IMAGE].count) {
            resource = &tesProgram->spirv_resources_list[_TESS_EVALUATION_SHADER][SPVC_RESOURCE_TYPE_SAMPLED_IMAGE].list[i];
        }
        if (mglShouldSkipStageTextureResource(tesProgram,
                                              _TESS_EVALUATION_SHADER,
                                              SPVC_RESOURCE_TYPE_SAMPLED_IMAGE,
                                              resource)) {
            continue;
        }
        GLuint metalSlot = resource ? mglMetalResourceSlot(resource)
                                    : [self getProgramBinding:_TESS_EVALUATION_SHADER
                                                        type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                       index:(int)i];
        GLuint glUnit = resource ? resource->gl_binding
                                 : [self getProgramGLBinding:_TESS_EVALUATION_SHADER
                                                        type:SPVC_RESOURCE_TYPE_SAMPLED_IMAGE
                                                       index:(int)i];
        if (metalSlot >= TEXTURE_UNITS || glUnit >= TEXTURE_UNITS) {
            continue;
        }
        Texture *ptr = STATE(active_textures[glUnit]);
        if (ptr && !ptr->mtl_data) {
            [self bindMTLTexture:ptr];
        }
        id<MTLTexture> texture = ptr ? (__bridge id<MTLTexture>)(ptr->mtl_data) : nil;
        [computeEncoder setTexture:texture atIndex:metalSlot];
    }

    /* Bind stage buffers (UBO, SSBO, atomic counters) for TES. */
    [self bindTessStageBuffersToComputeEncoder:computeEncoder
                                         stage:_TESS_EVALUATION_SHADER];
    [self bindPointSizeParamsToComputeEncoder:computeEncoder
                                      program:tesProgram
                                        stage:_TESS_EVALUATION_SHADER];

    /* Dispatch: one threadgroup per patch, 1 thread per threadgroup.
     * gl_PrimitiveID → threadgroup_position_in_grid gives the patch index.
     * TessCoord → thread_position_in_threadgroup is 0 (1 thread per TG). */
    GLuint patchVertices = MAX(1u, (GLuint)STATE(var.patch_vertices));
    GLuint vertexCount = (GLuint)count;
    GLuint patchCount = vertexCount / patchVertices;
    if (patchCount == 0u) patchCount = 1u;

    /* Bind patch info to buffer(28): {patch_vertices_in, tcs_out_vertices}.
     * _mgl_patch_info.x = patch vertices (gl_in.size() replacement)
     * _mgl_patch_info.y = TCS output vertices per patch (for per-patch gl_in indexing) */
    {
        GLuint patchInfo[2] = { patchVertices, _tcsOutVertices };
        if (patchInfo[1] == 0) patchInfo[1] = patchVertices;
        [computeEncoder setBytes:patchInfo length:sizeof(patchInfo) atIndex:28];
    }

    /* Bind TCS output buffer to buffer(30) for TES gl_in.
     * TCS writes per-vertex output to spvOut (buffer 28 in TCS).  TES reads
     * gl_in[...] from buffer(30).  The data layout is: TCS writes
     * spvOut[patchID * outputVertices + invocationID], so TES gl_in should
     * point to the same buffer.  The MSL rewriter changed TES's [[stage_in]]
     * to "device <type> *gl_in [[buffer(30)]]". */
    if (_tcsOutputBuffer) {
        [computeEncoder setBuffer:_tcsOutputBuffer offset:0 atIndex:30];
    }

    /* Bind TCS patch output buffer to buffer(27) for TES patchIn.
     * TCS writes per-patch output to spvPatchOut (buffer 27 in TCS).  TES
     * reads patchIn[...] from buffer(27).  Note: buffer 27 is reused for both
     * TCS spvPatchOut and TES patchIn, which is correct since the data flows
     * TCS → TES. */
    if (_tcsPatchOutBuffer) {
        [computeEncoder setBuffer:_tcsPatchOutBuffer offset:0 atIndex:27];
    }

    /* Bind XFB output buffer to buffer(29) for _mgl_xfb_out.
     * The TES kernel writes captured output fields into this buffer when
     * transform feedback is active with GL_INTERLEAVED_ATTRIBS.  The MSL
     * rewriter (mglFixMSLTesAsComputeKernel Step 6) injects the write code.
     *
     * TODO(gpu-xfb): General VS/GS XFB GPU capture. When
     * spirv[_VERTEX_SHADER].msl_str_capture is non-NULL (compiled by
     * mglCompileMSLCaptureVariant in program.c, gated on MGL_XFB_GPU_CAPTURE),
     * build a rasterization-disabled render pipeline (or compute dispatch)
     * that runs that capture-variant MSL and writes VS outputs to this same
     * buffer(29). The bind logic below would then also apply to the VS path,
     * generalized to N>0 buffers for GL_SEPARATE_ATTRIBS. Not yet wired —
     * non-passthrough VS XFB currently falls through to the GPU render path
     * which captures nothing (honest fail), and the CPU passthrough path in
     * draw_buffers.c handles only true input→output copies. */
    if (tesProgram &&
        tesProgram->transform_feedback_varying_count > 0 &&
        tesProgram->transform_feedback_buffer_mode == GL_INTERLEAVED_ATTRIBS &&
        glm_ctx->state.transform_feedback &&
        glm_ctx->state.transform_feedback->active &&
        !glm_ctx->state.transform_feedback->paused) {
        BufferBaseTarget *xfbSlot =
            &mglStateBufferBaseTargets(&glm_ctx->state, _TRANSFORM_FEEDBACK_BUFFER)[0];
        if (xfbSlot->buf) {
            /* Lazily create Metal buffer backing if not yet created. */
            if (!xfbSlot->buf->data.mtl_data) {
                [self bindMTLBuffer:xfbSlot->buf];
            }
            if (xfbSlot->buf->data.mtl_data) {
                id<MTLBuffer> xfbMTL = (__bridge id<MTLBuffer>)(xfbSlot->buf->data.mtl_data);
                [computeEncoder setBuffer:xfbMTL
                                   offset:xfbSlot->offset
                                  atIndex:29];
                xfbSlot->buf->ever_written = GL_TRUE;
            }
        }
    }

    /* Compute vertsPerPatch from tessellation factors.
     * We dispatch vertsPerPatch threads per threadgroup so each thread
     * writes one XFB entry.  The vertex count formula matches what the
     * CTS counter program expects (primitive count * vertices-per-primitive). */
    GLuint vertsPerPatch = 1;
    if (_tessFactorBuffer) {
        const struct {
            uint16_t edge[4];
            uint16_t inside[2];
        } __attribute__((packed)) *tf = (const void *)_tessFactorBuffer.contents;
        GLenum genMode = tesProgram ? tesProgram->tess_gen_mode : GL_TRIANGLES;
        GLboolean pointMode = tesProgram ? tesProgram->tess_gen_point_mode : GL_FALSE;
        if (patchCount > 0) {
            float edge0 = *(const __fp16 *)&tf[0].edge[0];
            float inside0 = *(const __fp16 *)&tf[0].inside[0];
            float inside1 = *(const __fp16 *)&tf[0].inside[1];
            if (edge0 < 1.0f) edge0 = 1.0f;
            if (inside0 < 1.0f) inside0 = 1.0f;
            if (inside1 < 1.0f) inside1 = 1.0f;
            GLuint primPerPatch = 1;
            if (genMode == GL_QUADS) {
                primPerPatch = 2u * (GLuint)ceilf(inside0) * (GLuint)ceilf(inside1);
            } else if (genMode == GL_TRIANGLES) {
                primPerPatch = (GLuint)ceilf(inside0) * (GLuint)ceilf(inside0);
            } else { /* GL_ISOLINES */
                primPerPatch = (GLuint)ceilf(edge0);
            }
            if (primPerPatch == 0u) primPerPatch = 1u;
            if (pointMode) {
                vertsPerPatch = primPerPatch;
            } else if (genMode == GL_ISOLINES) {
                vertsPerPatch = primPerPatch * 2u;
            } else {
                vertsPerPatch = primPerPatch * 3u;
            }
        }
    }
    if (vertsPerPatch == 0) vertsPerPatch = 1;

    MTLSize threadgroups = MTLSizeMake(patchCount, 1, 1);
    MTLSize threadsPerTG = MTLSizeMake(vertsPerPatch, 1, 1);
    [computeEncoder dispatchThreadgroups:threadgroups
                     threadsPerThreadgroup:threadsPerTG];

    [computeEncoder endEncoding];

    /* Update GL_PRIMITIVES_GENERATED query by reading the tess factor buffer
     * and computing the number of primitives generated per patch.  The TES
     * compute kernel dispatch above only runs TES once per patch (not per
     * tessellated vertex), so we must manually compute the primitive count
     * that the hardware tessellator would have produced.
     *
     * MTLQuadTessellationFactorsHalf = { half edge[4]; half inside[2]; } = 12 B.
     * For triangles: primitives ≈ ceil(inside)² (rough estimate).
     * For quads:      primitives ≈ 2 × ceil(inside0) × ceil(inside1).
     * For isolines:   primitives ≈ ceil(edge[0]). */
    if (_tessFactorBuffer) {
        const struct {
            uint16_t edge[4];
            uint16_t inside[2];
        } __attribute__((packed)) *tessFactors =
            (const void *)_tessFactorBuffer.contents;

        GLenum genMode = tesProgram ? tesProgram->tess_gen_mode : GL_TRIANGLES;
        GLboolean pointMode = tesProgram ? tesProgram->tess_gen_point_mode : GL_FALSE;

        GLuint64 totalPrimitives = 0;
        for (GLuint p = 0; p < patchCount; p++) {
            /* Tessellation factors are half-floats.  Convert to float. */
            float edge[4], inside[2];
            for (int i = 0; i < 4; i++) {
                edge[i] = *(const __fp16 *)&tessFactors[p].edge[i];
                if (edge[i] < 1.0f) edge[i] = 1.0f;
            }
            for (int i = 0; i < 2; i++) {
                inside[i] = *(const __fp16 *)&tessFactors[p].inside[i];
                if (inside[i] < 1.0f) inside[i] = 1.0f;
            }

            GLuint perPatch = 0;
            if (pointMode) {
                /* Point mode: 1 primitive per tessellated point. */
                if (genMode == GL_QUADS) {
                    perPatch = (GLuint)(ceilf(inside[0]) * ceilf(inside[1]));
                } else if (genMode == GL_TRIANGLES) {
                    perPatch = (GLuint)(ceilf(inside[0]) * ceilf(inside[0]));
                } else { /* GL_ISOLINES */
                    perPatch = (GLuint)ceilf(edge[0]);
                }
            } else {
                if (genMode == GL_QUADS) {
                    /* Each quad splits into 2 triangles. */
                    perPatch = 2u * (GLuint)(ceilf(inside[0]) * ceilf(inside[1]));
                } else if (genMode == GL_TRIANGLES) {
                    perPatch = (GLuint)(ceilf(inside[0]) * ceilf(inside[0]));
                } else { /* GL_ISOLINES */
                    /* Each isoline segment is 1 line primitive (2 vertices). */
                    perPatch = (GLuint)ceilf(edge[0]);
                }
            }
            if (perPatch == 0u) perPatch = 1u;
            totalPrimitives += perPatch;
        }

        mglRecordActivePrimitiveQueryDraw(glm_ctx, totalPrimitives, totalPrimitives);
    }

    return true;
}

/* handleTessellationPatchDrawIfNeeded:(GLMContext)drawCtx moved to MGLRenderer+Draw.m */

@end
