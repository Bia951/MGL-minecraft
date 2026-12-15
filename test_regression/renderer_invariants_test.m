#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#import "MGLRenderer+Draw_Private.h"
#import "mgl_msl_compat.h"
#include <assert.h>
#include "mgl_spirv_compile.h"
#include "mgl_spirv_optimize.h"
#include "mgl_ir_postprocess.h"
#include "shaders.h"

static void checkLayout(void)
{
    MGLMSLMemberLayout m;
    assert(mglParseMSLMemberTypeLayout("char int4_value", &m) && m.size == 1 && m.align == 1);
    assert(mglParseMSLMemberTypeLayout("uchar4 float4_value", &m) && m.size == 4 && m.align == 4);
    assert(mglParseMSLMemberTypeLayout("metal::packed_float3 p", &m) && m.size == 12 && m.align == 4);
    assert(mglParseMSLMemberTypeLayout("float3x2 m", &m) && m.size == 24 && m.align == 8);
    assert(!mglParseMSLMemberTypeLayout("unknown float4", &m));
    assert(mglComputeMSLOutputStructSize(
        "struct main0_out { spvUnsafeArray<float2, 1> uv; float2x2 matrix; float4 position; };") == 48);
    assert(!mglComputeMSLOutputStructSize("struct a_out { float4 a[18446744073709551615]; };"));
    assert(mglComputeMSLOutputStructSize(
        "struct main0_out { metal::array<metal::float2, 3> p; };") == 24);
    MGLMSLStageInput inputs[3];
    NSUInteger n;
    const char *src = "struct main0_in { char4 unused; float2x3 m /*mgl_attribute(2)*/;"
                      "half2 c [[attribute(5)]]; };";
    assert(mglMSLStageInputLayout(src, inputs, 3, &n) == 64 && n == 3);
    assert(inputs[0].attribute == 2 && inputs[0].offset == 16);
    assert(inputs[1].attribute == 3 && inputs[1].offset == 32);
    assert(inputs[2].attribute == 5 && inputs[2].offset == 48);
    assert(mglMSLStageInputLayout(src, inputs, 2, &n) == 0 && n == 0);
}

static void checkReservedSlots(void)
{
    Program *p = calloc(1, sizeof(*p));
    assert(p);
    Shader vs = {.src = "/* gl_CullDistance */ float my_gl_CullDistance;"};
    Shader fs = {.src = "// gl_FragCoord\nvec4 gl_FragCoordCopy;"};
    p->shader_slots[_VERTEX_SHADER] = &vs;
    p->shader_slots[_FRAGMENT_SHADER] = &fs;
    assert(!mglHasCullDistanceOutput(NULL));
    p->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_STAGE_OUTPUT].count = 1;
    assert(!mglHasCullDistanceOutput(p));
    SpirvResource output = {.name = "my_mgl_CullDistance"};
    p->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_STAGE_OUTPUT] =
        (SpirvResourceList){.list = &output, .count = 1};
    assert(!mglHasCullDistanceOutput(p));
    for (GLuint slot = 28; slot <= 30; ++slot)
        assert(!mglBufferSlotConflictsForProgram(p, _VERTEX_SHADER, slot));
    vs.src = "/* gl_PerVertex */ out float gl_CullDistance[2];";
    fs.src = "void main(){ vec4 p = gl_FragCoord; }";
    for (GLuint slot = 28; slot <= 31; ++slot) {
        assert(mglBufferSlotConflictsForProgram(p, _VERTEX_SHADER, slot) == (slot != 30));
        assert(mglBufferSlotConflictsForProgram(p, _FRAGMENT_SHADER, slot) == (slot >= 30));
    }
    vs.src = "out gl_PerVertex { float gl_CullDistance[2]; };";
    assert(!mglBufferSlotConflictsForProgram(p, _VERTEX_SHADER, 28));
    output.name = "mgl_CullDistance";
    assert(mglHasCullDistanceOutput(p));
    assert(mglBufferSlotConflictsForProgram(p, _VERTEX_SHADER, 28));
    free(p);
}

static void checkPatchDetection(void)
{
    Program *p = calloc(1, sizeof(*p));
    assert(p);
    Shader control = {.src = "#version 450\nlayout(vertices=2) out; void main() {"
        "gl_out[gl_InvocationID].gl_Position = gl_in[gl_InvocationID].gl_Position;"
        "if (gl_InvocationID == 0) { gl_TessLevelOuter[0]=1.0; gl_TessLevelOuter[1]=1.0; } }"};
    Shader eval = {.src = "void main(){ /* imageStore */ gl_Position = "
        "mix(gl_in[0].gl_Position, gl_in[1].gl_Position, gl_TessCoord.x); }"};
    p->shader_slots[_TESS_CONTROL_SHADER] = &control;
    p->shader_slots[_TESS_EVALUATION_SHADER] = &eval;
    p->tess_control_output_vertices = 2;
    p->tess_gen_mode = GL_ISOLINES;
    assert(mglUnitPatchPassthrough(p));
    eval.src = "void main(){gl_Position=mix(gl_in[0].gl_Position,gl_in[1].gl_Position,gl_TessCoord.x);"
               "gl_Position.x+=1.0;}";
    assert(!mglUnitPatchPassthrough(p));
    control.src = "layout(vertices=3) out; void main(){"
        "gl_out[gl_InvocationID].gl_Position=gl_in[gl_InvocationID].gl_Position;"
        "if(gl_InvocationID==0){gl_TessLevelOuter[0]=1.0;gl_TessLevelOuter[1]=1.0;"
        "gl_TessLevelOuter[2]=1.0;gl_TessLevelInner[0]=1.0;}}";
    eval.src = "void main(){gl_Position=gl_in[0].gl_Position*gl_TessCoord.x+"
        "gl_in[1].gl_Position*gl_TessCoord.y+gl_in[2].gl_Position*gl_TessCoord.z;}";
    p->tess_control_output_vertices = 3;
    p->tess_gen_mode = GL_TRIANGLES;
    p->tess_gen_spacing = GL_EQUAL;
    p->tess_gen_vertex_order = GL_CCW;
    assert(mglUnitPatchPassthrough(p));
    p->tess_gen_vertex_order = GL_CW;
    assert(!mglUnitPatchPassthrough(p));
    free(p);
}

static void checkInstanceInterface(void)
{
    unsigned *words = NULL;
    size_t count = 0;
    assert(!mglLowerInstanceID(NULL, &count));
    assert(!mglLowerInstanceID(&words, NULL));
    assert(!mglLowerInstanceID(&words, &count));

    // The entry-point name "main" uses a separate NUL word.
    const unsigned module[] = {
        SpvMagicNumber, 0x00010300u, 0, 10, 0,
        (7u << 16) | SpvOpEntryPoint, SpvExecutionModelVertex, 1, 0x6e69616du, 0, 2, 3,
        (4u << 16) | SpvOpDecorate, 2, SpvDecorationBuiltIn, SpvBuiltInInstanceId,
        (4u << 16) | SpvOpDecorate, 3, SpvDecorationBuiltIn, SpvBuiltInBaseInstance,
        (4u << 16) | SpvOpVariable, 4, 2, SpvStorageClassInput,
        (4u << 16) | SpvOpVariable, 4, 3, SpvStorageClassInput,
        (4u << 16) | SpvOpLoad, 5, 6, 2,
    };
    for (unsigned listed = 0; listed <= 1; ++listed) {
        count = sizeof(module) / sizeof(*module) - !listed;
        words = malloc(count * sizeof(*words));
        assert(words);
        if (listed) {
            memcpy(words, module, sizeof(module));
        } else {
            memcpy(words, module, 11 * sizeof(*words));
            words[5] -= 1u << 16;
            memcpy(words + 11, module + 12, (count - 11) * sizeof(*words));
        }
        assert(mglLowerInstanceID(&words, &count));
        assert(words[5] >> 16 == 7 && words[10] == 2 && words[11] == 3);
        free(words);
    }
}

static void checkBindings(GLMContext ctx)
{
    GLuint name;
    glCreateVertexArrays(1, &name);
    glBindVertexArray(name);
    VertexArray *live = mglCurrentVAO(ctx, __func__);
    assert(live && live->name == name);
    GLuint buffers[2] = {0};
    glCreateBuffers(2, buffers);
    const GLintptr offsets[] = {-1, 0};
    const GLsizei strides[] = {16, 16};
    glVertexArrayVertexBuffers(name, 0, 2, buffers, offsets, strides);
    assert(glGetError() == GL_INVALID_VALUE && glGetError() == GL_NO_ERROR);
    assert(!live->bindings[0].buffer && live->bindings[1].buffer->name == buffers[1]);
    glBindVertexBuffers(MGL_MAX_VERTEX_ATTRIB_BINDINGS - 1, 2, NULL, NULL, NULL);
    assert(glGetError() == GL_INVALID_OPERATION && glGetError() == GL_NO_ERROR);
    glBindVertexBuffers(0, 2, NULL, NULL, NULL);
    glDeleteBuffers(2, buffers);
    VertexArray snapshot = *live;
    ctx->trusted_replay_vao = &snapshot;
    STATE(vao) = &snapshot;
    assert(mglCurrentVAO(ctx, __func__) == &snapshot);
    MGLStateKey key = {.vao_name = name};
    MGLRenderer *renderer = (__bridge MGLRenderer *)ctx->mtl_funcs.mtlObj;
    [renderer restoreStateFromKey:&key context:ctx];
    assert(!ctx->trusted_replay_vao && mglCurrentVAO(ctx, __func__) == live);
    assert(glGetError() == GL_NO_ERROR);
    STATE(vao) = (VertexArray *)(uintptr_t)1;
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, 0);
    assert(glGetError() == GL_INVALID_OPERATION);
    assert(STATE(vao) == (VertexArray *)(uintptr_t)1 && STATE_VAR(vertex_array_binding) == name);
    STATE(vao) = live;
    live->magic = 0;
    glVertexAttribFormat(0, 4, GL_FLOAT, GL_FALSE, 0);
    assert(glGetError() == GL_INVALID_OPERATION && glGetError() == GL_NO_ERROR);
    assert(!mglCurrentVAO(ctx, __func__) && glGetError() == GL_INVALID_OPERATION);
    assert(STATE(vao) == live);
    live->magic = MGL_VAO_MAGIC;
    glDeleteVertexArrays(1, &name);
    assert(!STATE(vao) && !STATE_VAR(vertex_array_binding));
    STATE(vao) = mglGetOrCreateDefaultVAO(ctx);
    assert(STATE(vao));
    glVertexAttribFormat(0, 4, GL_FLOAT, GL_FALSE, 0);
    assert(glGetError() == GL_INVALID_OPERATION && glGetError() == GL_NO_ERROR);
    glBindVertexBuffer(0, 0, 0, 16);
    assert(glGetError() == GL_INVALID_OPERATION && glGetError() == GL_NO_ERROR);
    STATE(vao) = NULL;
}

static void checkBlockBindings(void)
{
    const char *layout =
        "// layout(std140) buffer B { int ignored; };\n"
        "layout(std430 /* std140 */) buffer B { int std140Value; };"
        "layout(std140) layout(binding=1) readonly buffer C /* gap */ { int c; };"
        "layout(row_major) uniform U { /* column_major */ mat4 a;"
        "layout(column_major) mat4 b; mat4 c; };";
    assert(!mglGLSLBlockUsesStd140(layout, "B") && mglGLSLBlockUsesStd140(layout, "C"));
    assert(mglGLSLDeclaresRowMajorUBOMember(layout, "U", "a"));
    assert(!mglGLSLDeclaresRowMajorUBOMember(layout, "U", "b"));
    assert(mglGLSLDeclaresRowMajorUBOMember(layout, "U", "c"));
    char source[1024] =
        "// buffer Ignored { int x; };\n"
        "/* layout(std140) uniform Ignored { int y; }; */\n"
        "uniform sampler2D sampler_buffer;\n"
        "buffer Bare { int a; };\n"
        "layout (shared) buffer /* gap */ Data { int b; };\n"
        "layout(std140, binding = 9) uniform Explicit { float c; };\n"
        "layout(binding = 7) ACCESS restrict buffer Qualified { int d; };\n"
        "layout(binding = 5) layout(std430) buffer Split { int e; };\n";
    assert(mglPatchBlockBindings(source, sizeof(source)));
    assert(strstr(source, "// buffer Ignored { int x; };"));
    assert(strstr(source, "/* layout(std140) uniform Ignored { int y; }; */"));
    assert(strstr(source, "\nuniform sampler2D sampler_buffer;"));
    assert(strstr(source, "layout(std430, binding = 0) buffer /* gap */ Data"));
    assert(strstr(source, "layout(std430, binding = 1) buffer Bare"));
    assert(strstr(source, "layout(std140, binding = 9) uniform Explicit"));
    assert(strstr(source, "layout(binding = 7) ACCESS restrict buffer Qualified"));
    assert(strstr(source, "layout(binding = 5) layout(std430) buffer Split"));
    char directives[512] =
        "#if defined(A)\nlayout(shared) buffer First { int a; };\n#endif\n"
        "#define PACK \\\n layout(std140)\nbuffer Second { int b; };\n"
        "layout(binding=0) buffer Last { int c; };";
    assert(mglPatchBlockBindings(directives, sizeof(directives)));
    assert(strstr(directives, "layout(std430, binding = 1) buffer First"));
    assert(strstr(directives, "#define PACK \\\n layout(std140)\nlayout(std430, binding = 2) buffer Second"));
    char again[sizeof(source)];
    strcpy(again, source);
    mglPatchBlockBindings(again, sizeof(again));
    assert(!strcmp(source, again));
    char small[] = "buffer Bare { int x; };";
    assert(!mglPatchBlockBindings(small, sizeof(small)));
    assert(!strcmp(small, "buffer Bare { int x; };"));
}

static void checkMSLBindings(void)
{
    Program *p = calloc(1, sizeof(*p));
    assert(p);
    MSLPatchContext ctx = {p, _VERTEX_SHADER};
    SpirvResource buffers[] = {{.name = "first"}, {.name = "Scene"}};
    SpirvResource tex[] = {
        {.name = "layers", .has_image_type = GL_TRUE, .image_dim = SpvDimBuffer},
        {.name = "depthcubeLabel"}, {.name = "shadow"},
    };
    p->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_UNIFORM_BUFFER] =
        (SpirvResourceList){2, buffers};
    p->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_SAMPLED_IMAGE] =
        (SpirvResourceList){3, tex};
    char *msl = NULL;
    int len = asprintf(&msl,
        "// kernel void fake(constant int& first [[buffer(6)]])\n"
        "#define STAGE kernel void fake2(int a)\n"
        "struct Input { float3 vertex [[attribute(0)]]; };\n"
        "float helper(float fragment) { return clamp(fragment, 0.0, 1.0); }\n"
        "vertex V main0(constant int& first [[buffer(0)]], %2100s"
        "constant Scene& scene [[buffer(15)]],\n"
        "array<texture2d<uint, access::read>, 4> layers [[texture(7)]], "
        "texture3d< /* uint */ int, access::read> depthcubeLabel [[texture(11)]], "
        "depth2d_ms_array<float> shadow [[texture(12)]], "
        "constant float& actual [[buffer(1), raster_order_group(0)]]) { return {}; }", "");
    assert(len > 2048);
    assert(mglPatchApplyResourceBindings(&ctx, &msl));
    assert(buffers[0].binding == 0 && buffers[1].binding == 2);
    assert(strstr(msl, "Scene& scene [[buffer(2)]]"));
    assert(tex[0].binding == 7 && tex[0].gl_array_size == 4);
    p->spirv[_VERTEX_SHADER].msl_str = msl;
    assert(mglStageMSLHasNamedBufferArgument(p, _VERTEX_SHADER, "Scene", 2));
    assert(!mglStageMSLHasNamedBufferArgument(p, _VERTEX_SHADER, "first", 2));
    assert(!mglStageMSLHasNamedBufferArgument(p, _VERTEX_SHADER, "first", 6));
    assert(mglStageMSLHasNamedTextureArgument(p, _VERTEX_SHADER, "layers", 7));
    mglBuildResourceBindingPlan(p);
    assert(mglDeclaredTextureType(&tex[0]) == MTLTextureTypeTextureBuffer);
    assert(tex[0].binding_plan_texture_type == MTLTextureType2D);
    assert(tex[0].binding_plan_texture_kind == MGLTextureDataKindUint);
    assert(tex[1].binding_plan_texture_type == MTLTextureType3D);
    assert(tex[1].binding_plan_texture_kind == MGLTextureDataKindSint);
    assert(tex[2].binding_plan_texture_type == MTLTextureType2DMultisampleArray);
    assert(tex[2].binding_plan_texture_kind == MGLTextureDataKindDepth);
    p->spirv[_VERTEX_SHADER].msl_str = "vertex V main0(texture2d<float> layers [[texture(7)]]) {}";
    mglBuildResourceBindingPlan(p);
    assert(tex[0].binding_plan_texture_kind == MGLTextureDataKindFloat);
    free(msl);
    free(p);
}

static void checkBlockArraySlots(void)
{
    Program *p = calloc(1, sizeof(*p));
    assert(p);
    MSLPatchContext ctx = {p, _VERTEX_SHADER};
    GLuint bindings[] = {8, 3};
    SpirvResource pair = {.name = "Pair", .gl_binding = 8, .ubo_array_size = 2,
                          .ubo_array_bindings = bindings};
    p->spirv_resources_list[ctx.stage][SPVC_RESOURCE_TYPE_UNIFORM_BUFFER] =
        (SpirvResourceList){1, &pair};
    // The first free slot is isolated. A two-element block needs slots 3 and 4.
    for (unsigned base = 14; base <= 15; ++base) {
        char *msl = NULL;
        assert(asprintf(&msl, "vertex V main0(constant int& x [[buffer(0)]], "
            "constant int& y [[buffer(2)]], constant Pair* values_0 [[buffer(%u)]], "
            "constant Pair* values_1 [[buffer(%u), raster_order_group(0)]]) {}",
            base, base + 1) > 0);
        for (int pass = 0; pass < 2; ++pass) {
            assert(mglPatchApplyResourceBindings(&ctx, &msl));
            assert(pair.binding == 3 && pair.gl_binding == 8);
            assert(bindings[0] == 8 && bindings[1] == 3);
            assert(strstr(msl, "values_0 [[buffer(3)]]"));
            assert(strstr(msl, "values_1 [[buffer(4), raster_order_group(0)]]"));
        }
        free(msl);
    }
    free(p);
}

static void checkInjectedParams(void)
{
    Program *p = calloc(1, sizeof(*p));
    assert(p);
    MSLPatchContext patch = {.program = p, .stage = _VERTEX_SHADER};
    char *vs = strdup("struct V { float4 pos [[position]]; };\n"
        "vertex V main0(float user_mgl_point_size_params [[buffer(15)]]) { V out; return out; }");
    assert(mglPatchInjectPointSizeBuiltin(&patch, &vs));
    assert(strstr(vs, "constant float2& _mgl_point_size_params [[buffer("));
    assert(p->spirv[_VERTEX_SHADER].point_size_buffer_slot != 15);
    assert(p->pointSizeStageUsageMask == (1u << _VERTEX_SHADER));
    free(vs);

    patch.stage = _FRAGMENT_SHADER;
    char *fs = strdup("fragment float4 main0(float4 gl_FragCoord [[position]]) {"
                      "float user_mglFragCoordParams = 0; return gl_FragCoord; }");
    assert(mglPatchFragCoordOriginFix(&patch, &fs));
    assert(p->usesFragCoordParams && strstr(fs, "gl_FragCoord.y = _mglFragCoordParams.x"));
    free(fs);

    patch.stage = _COMPUTE_SHADER;
    SpirvResource counters[] = {{.name = "total"}, {.name = "counts", .gl_array_size = 3}};
    p->spirv_resources_list[_COMPUTE_SHADER][SPVC_RESOURCE_TYPE_ATOMIC_COUNTER] =
        (SpirvResourceList){2, counters};
    p->spirv[_COMPUTE_SHADER].argument_buffer_set_mask = 1u << 1;
    char *cs = strdup("kernel void f(constant int& x [[buffer(0)]]) {}");
    assert(mglPatchInjectAtomicCounterArgs(&patch, &cs));
    assert(strstr(cs, "device atomic_uint& total [[buffer(2)]], device atomic_uint* counts [[buffer(3)]]"));
    free(cs);
    free(p);
}

static void checkStructArrayAccess(void)
{
    Program *p = calloc(1, sizeof(*p));
    assert(p);
    MSLPatchContext ctx = {p, _VERTEX_SHADER};
    SpirvUBOMember member = {0};
    char name[160];
    memset(name, 'a', sizeof(name) - 1);
    name[sizeof(name) - 1] = 0;
    SpirvResource res = {.name = name, .gl_array_size = 66, .ubo_members = &member};
    p->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_UNIFORM_CONSTANT] =
        (SpirvResourceList){.list = &res, .count = 1};
    char *source, *expected;
    const char *pattern = "void f(){ constant S* %s[] = {}; %s[65]%sx; prefix%s[0].x; obj.%s[1].x; "
                          "%s[66].x; /* %s[0].x */ } void g(){ %s[0].x; }";
    assert(asprintf(&source, pattern, name, name, ".", name, name, name, name, name) > 0);
    assert(asprintf(&expected, pattern, name, name, "->", name, name, name, name, name) > 0);
    assert(mglPatchFixPlainStructPointerArray(&ctx, &source));
    assert(!strcmp(source, expected));
    free(source);
    free(expected);
    free(p);
}

static void checkReflection(GLMContext ctx)
{
    GLuint vs = glCreateShader(GL_VERTEX_SHADER), fs = glCreateShader(GL_FRAGMENT_SHADER);
    GLuint program = glCreateProgram();
    const char *frag[] = {
        "#version 450 core\nout vec4 c; void main(){c=gl_FragCoord;}",
        "#version 450 core\nout vec4 c; void main(){c=vec4(1);}"
    };
    glAttachShader(program, vs);
    glAttachShader(program, fs);
    const char *sources[] = {
        "#version 450 core\nlayout(location=3) in vec4 p; void main(){gl_Position=p+vec4(gl_VertexID);}",
        "#version 450 core\n// gl_VertexID gl_PrimitiveID\nlayout(location=1) in vec4 p;"
        "layout(location=6) uniform mat4 m[2]; layout(location=8) uniform vec4 d;"
        "struct S {mat2 rot; vec2 offset;}; layout(location=10) uniform S data[2];"
        "void main(){gl_Position=m[0]*m[1]*p+d+vec4(data[1].rot*p.xy, data[int(p.x) & 1].offset);}"
    };
    for (unsigned i = 0; i < 2; ++i) {
        glShaderSource(fs, 1, &frag[i], NULL);
        glCompileShader(fs);
        glShaderSource(vs, 1, &sources[i], NULL);
        glCompileShader(vs);
        glLinkProgram(program);
        GLint ok = GL_FALSE;
        glGetProgramiv(program, GL_LINK_STATUS, &ok);
        assert(ok);
        Program *p = searchHashTable(&STATE(program_table), program);
        assert(p && p->uses_vertex_id == (i == 0) && !p->uses_primitive_id);
        if (i) assert(strstr(p->spirv[_VERTEX_SHADER].msl_str, "]->offset"));
        assert(p->vertexAttribUsageMask == (i ? 2u : 8u));
        assert(p->usesFragCoordParams == (i == 0));
        assert(p->pointSizeStageUsageMask == (1u << _VERTEX_SHADER));
        if (!i) {
            p->tess_gen_spacing = GL_FRACTIONAL_EVEN;
            p->tess_gen_vertex_order = GL_CW;
        } else {
            assert(!p->tess_gen_spacing && !p->tess_gen_vertex_order);
        }
    }
    assert(glGetUniformLocation(program, "m[0]") == 6);
    assert(glGetUniformLocation(program, "m[1]") == 7);
    assert(glGetUniformLocation(program, "d") == 8);
    assert(glGetUniformLocation(program, "data[0].offset") == 11);
    assert(glGetUniformLocation(program, "data[1].rot") == 12);
    assert(glGetUniformLocation(program, "data[1].offset") == 13);
    glDeleteProgram(program);
    glDeleteShader(vs);
    glDeleteShader(fs);
}

static void checkReflectedBlocks(GLMContext ctx)
{
    const char *src = "#version 450 core\nlayout(local_size_x=1) in;\n"
        "// uniform Named { float f; } fake[9];\n"
        "#define ONE (2 - 1)\n"
        "layout(std140,binding=2) uniform Named /* gap */ { float f; } obj[ONE];"
        "layout(std140,binding=3) uniform Bare { float g; };"
        "layout(std430,binding=0) buffer Output { float value; };"
        "void main(){value=obj[0].f+g;}";
    GLuint program = glCreateShaderProgramv(GL_COMPUTE_SHADER, 1, &src);
    Program *p = searchHashTable(&STATE(program_table), program);
    assert(p && p->spirv[_COMPUTE_SHADER].msl_str);
    SpirvResourceList blocks = p->spirv_resources_list[_COMPUTE_SHADER][SPVC_RESOURCE_TYPE_UNIFORM_BUFFER];
    assert(blocks.count == 2);
    for (GLuint i = 0; i < blocks.count; ++i) {
        const SpirvResource *r = &blocks.list[i];
        bool named = !strcmp(r->name, "Named");
        assert(r->ubo_array_size == 1 && r->ubo_is_array == named);
        assert(r->ubo_has_instance_name == named);
        assert(r->ubo_member_count == 1);
        assert(!strcmp(r->ubo_members[0].query_name, named ? "Named.f" : "g"));
    }
    glDeleteProgram(program);
}

static void checkComputeBlockSlots(void)
{
    // Force discrete bindings. The size table for result.length() lives at
    // slot 25. Depending on access order, pairData[1] or Output occupies it
    // too. The length_squared block type is renamed by an earlier MSL pass.
    const char *sources[] = {
        "#version 450 core\nlayout(local_size_x=1) in;"
        "layout(std430,binding=0) buffer Output { uint result[]; };"
        "layout(std140,binding=0) uniform Pad { uvec4 a; } pad[23];"
        "layout(std140,binding=23) uniform length_squared { uvec4 b; } pairData[2];"
        "void main(){result[0]=result.length()+pad[22].a.x+pairData[0].b.x*10u+pairData[1].b.x;}",
        "#version 450 core\nlayout(local_size_x=1) in;"
        "layout(std430,binding=0) buffer Output { uint result[]; };"
        "layout(std140,binding=0) uniform Pad { uvec4 a; } pad[25];"
        "void main(){uint v=pad[24].a.x; result[0]=v+result.length();}"
    };
    setenv("MGL_ARGUMENT_BUFFERS", "0", 1);
    GLuint buffers[4];
    glGenBuffers(4, buffers);
    for (GLuint i = 0; i < 3; ++i) {
        GLuint data[4] = {i + 1};
        glBindBuffer(GL_UNIFORM_BUFFER, buffers[i]);
        glBufferData(GL_UNIFORM_BUFFER, sizeof(data), data, GL_STATIC_DRAW);
    }
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, buffers[3]);
    glBufferData(GL_SHADER_STORAGE_BUFFER, 4 * sizeof(GLuint), NULL, GL_DYNAMIC_READ);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, buffers[3]);
    for (int i = 0; i < 2; ++i) {
        GLuint program = glCreateShaderProgramv(GL_COMPUTE_SHADER, 1, &sources[i]);
        GLint linked = 0;
        glGetProgramiv(program, GL_LINK_STATUS, &linked);
        assert(linked);
        glUseProgram(program);
        for (GLuint j = 0; j < 25; ++j) glBindBufferBase(GL_UNIFORM_BUFFER, j, buffers[0]);
        if (!i) {
            glBindBufferBase(GL_UNIFORM_BUFFER, 23, buffers[1]);
            glBindBufferBase(GL_UNIFORM_BUFFER, 29, buffers[2]);
            GLuint index = glGetUniformBlockIndex(program, "length_squared[1]");
            assert(index != GL_INVALID_INDEX);
            glUniformBlockBinding(program, index, 29);
        }
        glDispatchCompute(1, 1, 1);
        glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
        GLuint result = 0;
        glGetBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, sizeof(result), &result);
        assert(glGetError() == GL_NO_ERROR && result == (i ? 5 : 28));
        glUseProgram(0);
        glDeleteProgram(program);
    }
    glDeleteBuffers(4, buffers);

    // No free range can fit beyond the 31 direct Metal slots.
    const char *full = "#version 450 core\nlayout(local_size_x=1) in;"
        "layout(std430,binding=0) buffer Output { uint result[]; };"
        "layout(std140,binding=0) uniform Pad { uvec4 a; } pad[30];"
        "void main(){result[0]=result.length()+pad[29].a.x;}";
    GLuint program = glCreateShaderProgramv(GL_COMPUTE_SHADER, 1, &full);
    GLint linked = GL_TRUE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    assert(program && !linked);
    glDeleteProgram(program);
}

static void checkStrideRepair(GLMContext ctx)
{
    const char *src = "#version 450 core\nlayout(local_size_x=1) in;"
        "layout(std140,binding=0) buffer S { float marker[2]; ivec2 values[2]; } data;"
        "void main(){data.values[0]=data.values[1]+ivec2(data.marker[1]);}";
    GLuint program = glCreateShaderProgramv(GL_COMPUTE_SHADER, 1, &src);
    Program *p = searchHashTable(&STATE(program_table), program);
    assert(p && p->spirv[_COMPUTE_SHADER].ir);
    Spirv *stage = &p->spirv[_COMPUTE_SHADER];
    spvc_context context;
    spvc_parsed_ir ir;
    spvc_compiler compiler;
    assert(spvc_context_create(&context) == SPVC_SUCCESS);
    assert(spvc_context_parse_spirv(context, stage->ir, stage->size, &ir) == SPVC_SUCCESS);
    assert(spvc_context_create_compiler(context, SPVC_BACKEND_MSL, ir,
        SPVC_CAPTURE_MODE_TAKE_OWNERSHIP, &compiler) == SPVC_SUCCESS);

    spvc_resources resources;
    const spvc_reflected_resource *ssbo;
    size_t count;
    assert(spvc_compiler_create_shader_resources(compiler, &resources) == SPVC_SUCCESS);
    assert(spvc_resources_get_resource_list_for_type(resources, SPVC_RESOURCE_TYPE_STORAGE_BUFFER,
        &ssbo, &count) == SPVC_SUCCESS && count == 1);
    spvc_type block = spvc_compiler_get_type_handle(compiler, ssbo->base_type_id);
    unsigned values = spvc_type_get_member_type(block, 1);

    // Force a reserved slot collision and reproduce the old glslang ivec2 stride.
    Program *probe = calloc(1, sizeof(*probe));
    SpirvResource buffer = {._id = ssbo->id, .name = "data"};
    probe->spirv[_COMPUTE_SHADER].argument_buffer_set_mask = 1;
    probe->spirv_resources_list[_COMPUTE_SHADER][SPVC_RESOURCE_TYPE_STORAGE_BUFFER] =
        (SpirvResourceList){.count = 1, .list = &buffer};
    for (int disabled = 1; disabled >= 0; --disabled) {
        setenv("MGL_DISABLE_IR_REMAP", disabled ? "1" : "0", 1);
        spvc_compiler_set_decoration(compiler, values, SpvDecorationArrayStride, 8);
        mglRunIRPostprocessPipeline(ctx, probe, _COMPUTE_SHADER, compiler);
        assert((buffer.binding == 0) == disabled);
        assert(spvc_compiler_get_decoration(compiler, values, SpvDecorationArrayStride) == 16);
    }
    // A reserved tail must move the entire range past another array.
    GLuint clients[] = {6, 9};
    SpirvResource blocks[] = {
        {._id = ssbo->id, .name = "pair", .binding = 6, .gl_binding = 6,
         .ubo_array_size = 2, .ubo_array_bindings = clients},
        {._id = ssbo->base_type_id, .name = "occupied", .ubo_array_size = 3}
    };
    probe->spirv[_VERTEX_SHADER].argument_buffer_set_mask = 1u << 7;
    probe->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_UNIFORM_BUFFER] =
        (SpirvResourceList){2, blocks};
    spvc_compiler_set_decoration(compiler, ssbo->id, SpvDecorationBinding, 6);
    assert(mglRunIRPostprocessPipeline(ctx, probe, _VERTEX_SHADER, compiler));
    assert(blocks[0].binding == 3 && blocks[0].gl_binding == 6 && clients[1] == 9);
    assert(spvc_compiler_get_decoration(compiler, ssbo->id, SpvDecorationBinding) == 3);
    free(probe);
    spvc_context_destroy(context);
    glDeleteProgram(program);
}

int main(void)
{
    @autoreleasepool {
        checkLayout();
        checkReservedSlots();
        checkPatchDetection();
        checkInstanceInterface();
        GLMContext ctx = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
        if (!ctx || !CppCreateMGLRendererHeadless(ctx)) return 2;
        MGLsetCurrentContext(ctx);
        checkBindings(ctx);
        checkBlockBindings();
        checkMSLBindings();
        checkBlockArraySlots();
        checkInjectedParams();
        checkStructArrayAccess();
        checkReflection(ctx);
        checkStrideRepair(ctx);
        checkReflectedBlocks(ctx);
        checkComputeBlockSlots();
        assert(glGetError() == GL_NO_ERROR);
        destroyGLMContext(ctx);
        puts("renderer invariants: PASS");
    }
}
