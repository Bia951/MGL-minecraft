#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#import "MGLRenderer.h"
#import "mgl_msl_compat.h"
#include <assert.h>
#include "mgl_spirv_compile.h"
#include "mgl_ir_postprocess.h"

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
    free(p);
}

static void checkBindings(GLMContext ctx)
{
    GLuint name;
    glCreateVertexArrays(1, &name);
    glBindVertexArray(name);
    VertexArray *live = mglCurrentVAO(ctx, __func__);
    assert(live && live->name == name);
    VertexArray snapshot = *live;
    ctx->trusted_replay_vao = &snapshot;
    STATE(vao) = &snapshot;
    assert(mglCurrentVAO(ctx, __func__) == &snapshot);
    ctx->trusted_replay_vao = NULL;
    STATE(vao) = (VertexArray *)(uintptr_t)1;
    glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, 0);
    assert(glGetError() == GL_INVALID_OPERATION);
    assert(STATE(vao) == (VertexArray *)(uintptr_t)1 && STATE_VAR(vertex_array_binding) == name);
    STATE(vao) = live;
    live->magic = 0;
    assert(!mglCurrentVAO(ctx, __func__) && glGetError() == GL_INVALID_OPERATION);
    assert(STATE(vao) == live);
    live->magic = MGL_VAO_MAGIC;
    glDeleteVertexArrays(1, &name);
    assert(!STATE(vao) && !STATE_VAR(vertex_array_binding));
}

static void checkReflection(GLMContext ctx)
{
    GLuint vs = glCreateShader(GL_VERTEX_SHADER), fs = glCreateShader(GL_FRAGMENT_SHADER);
    GLuint program = glCreateProgram();
    const char *frag = "#version 450 core\nout vec4 c; void main(){c=vec4(1);}";
    glShaderSource(fs, 1, &frag, NULL);
    glCompileShader(fs);
    glAttachShader(program, vs);
    glAttachShader(program, fs);
    const char *sources[] = {
        "#version 450 core\nlayout(location=3) in vec4 p; void main(){gl_Position=p+vec4(gl_VertexID);}",
        "#version 450 core\n// gl_VertexID gl_PrimitiveID\nlayout(location=1) in vec4 p;"
        "layout(location=6) uniform mat4 m[2]; layout(location=8) uniform vec4 d;"
        "struct S {mat2 rot; vec2 offset;}; layout(location=10) uniform S data[2];"
        "void main(){gl_Position=m[0]*m[1]*p+d+vec4(data[1].rot*p.xy, data[0].offset);}"
    };
    for (unsigned i = 0; i < 2; ++i) {
        glShaderSource(vs, 1, &sources[i], NULL);
        glCompileShader(vs);
        glLinkProgram(program);
        GLint ok = GL_FALSE;
        glGetProgramiv(program, GL_LINK_STATUS, &ok);
        assert(ok);
        Program *p = searchHashTable(&STATE(program_table), program);
        assert(p && p->uses_vertex_id == (i == 0) && !p->uses_primitive_id);
        assert(p->vertexAttribUsageMask == (i ? 2u : 8u));
    }
    assert(glGetUniformLocation(program, "m[0]") == 6);
    assert(glGetUniformLocation(program, "m[1]") == 7);
    assert(glGetUniformLocation(program, "d") == 8);
    assert(glGetUniformLocation(program, "data[0].offset") == 11);
    assert(glGetUniformLocation(program, "data[1].rot") == 12);
    glDeleteProgram(program);
    glDeleteShader(vs);
    glDeleteShader(fs);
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
    free(probe);
    spvc_context_destroy(context);
    glDeleteProgram(program);
}

int main(void)
{
    @autoreleasepool {
        checkLayout();
        checkPatchDetection();
        GLMContext ctx = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
        if (!ctx || !CppCreateMGLRendererHeadless(ctx)) return 2;
        MGLsetCurrentContext(ctx);
        checkBindings(ctx);
        checkReflection(ctx);
        checkStrideRepair(ctx);
        assert(glGetError() == GL_NO_ERROR);
        destroyGLMContext(ctx);
        puts("renderer invariants: PASS");
    }
}
