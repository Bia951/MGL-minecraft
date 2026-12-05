/* Generic GL workload benchmarks. See benchmark/README.md for provenance,
 * timing boundaries, capability requirements and reproducible commands. */
#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <mach/mach_time.h>
#define GLFW_INCLUDE_NONE
#include <GLFW/glfw3.h>
#include <GL/glcorearb.h>

/* No direct GL symbols: the identical workload uses the selected GLFW backend. */
#define CORE_GL(X) \
 X(PFNGLGETERRORPROC, glGetError) \
 X(PFNGLGETSTRINGPROC, glGetString) \
 X(PFNGLGETSTRINGIPROC, glGetStringi) \
 X(PFNGLGETINTEGERVPROC, glGetIntegerv) \
 X(PFNGLCLEARCOLORPROC, glClearColor) \
 X(PFNGLCLEARDEPTHPROC, glClearDepth) \
 X(PFNGLCLEARPROC, glClear) \
 X(PFNGLVIEWPORTPROC, glViewport) \
 X(PFNGLENABLEPROC, glEnable) \
 X(PFNGLDISABLEPROC, glDisable) \
 X(PFNGLDEPTHMASKPROC, glDepthMask) \
 X(PFNGLCOLORMASKPROC, glColorMask) \
 X(PFNGLDEPTHFUNCPROC, glDepthFunc) \
 X(PFNGLBLENDFUNCPROC, glBlendFunc) \
 X(PFNGLFLUSHPROC, glFlush) \
 X(PFNGLFINISHPROC, glFinish) \
 X(PFNGLGENVERTEXARRAYSPROC, glGenVertexArrays) \
 X(PFNGLBINDVERTEXARRAYPROC, glBindVertexArray) \
 X(PFNGLDELETEVERTEXARRAYSPROC, glDeleteVertexArrays) \
 X(PFNGLGENBUFFERSPROC, glGenBuffers) \
 X(PFNGLBINDBUFFERPROC, glBindBuffer) \
 X(PFNGLBINDBUFFERRANGEPROC, glBindBufferRange) \
 X(PFNGLBINDBUFFERBASEPROC, glBindBufferBase) \
 X(PFNGLBUFFERDATAPROC, glBufferData) \
 X(PFNGLBUFFERSUBDATAPROC, glBufferSubData) \
 X(PFNGLCOPYBUFFERSUBDATAPROC, glCopyBufferSubData) \
 X(PFNGLMAPBUFFERRANGEPROC, glMapBufferRange) \
 X(PFNGLFLUSHMAPPEDBUFFERRANGEPROC, glFlushMappedBufferRange) \
 X(PFNGLUNMAPBUFFERPROC, glUnmapBuffer) \
 X(PFNGLDELETEBUFFERSPROC, glDeleteBuffers) \
 X(PFNGLENABLEVERTEXATTRIBARRAYPROC, glEnableVertexAttribArray) \
 X(PFNGLVERTEXATTRIBPOINTERPROC, glVertexAttribPointer) \
 X(PFNGLGENTEXTURESPROC, glGenTextures) \
 X(PFNGLBINDTEXTUREPROC, glBindTexture) \
 X(PFNGLDELETETEXTURESPROC, glDeleteTextures) \
 X(PFNGLTEXIMAGE2DPROC, glTexImage2D) \
 X(PFNGLTEXSUBIMAGE2DPROC, glTexSubImage2D) \
 X(PFNGLTEXPARAMETERIPROC, glTexParameteri) \
 X(PFNGLGETTEXIMAGEPROC, glGetTexImage) \
 X(PFNGLGENERATEMIPMAPPROC, glGenerateMipmap) \
 X(PFNGLDRAWBUFFERSPROC, glDrawBuffers) \
 X(PFNGLTEXBUFFERPROC, glTexBuffer) \
 X(PFNGLACTIVETEXTUREPROC, glActiveTexture) \
 X(PFNGLGENSAMPLERSPROC, glGenSamplers) \
 X(PFNGLBINDSAMPLERPROC, glBindSampler) \
 X(PFNGLSAMPLERPARAMETERIPROC, glSamplerParameteri) \
 X(PFNGLDELETESAMPLERSPROC, glDeleteSamplers) \
 X(PFNGLCREATESHADERPROC, glCreateShader) \
 X(PFNGLSHADERSOURCEPROC, glShaderSource) \
 X(PFNGLCOMPILESHADERPROC, glCompileShader) \
 X(PFNGLGETSHADERIVPROC, glGetShaderiv) \
 X(PFNGLGETSHADERINFOLOGPROC, glGetShaderInfoLog) \
 X(PFNGLDELETESHADERPROC, glDeleteShader) \
 X(PFNGLCREATEPROGRAMPROC, glCreateProgram) \
 X(PFNGLATTACHSHADERPROC, glAttachShader) \
 X(PFNGLLINKPROGRAMPROC, glLinkProgram) \
 X(PFNGLGETPROGRAMIVPROC, glGetProgramiv) \
 X(PFNGLGETPROGRAMINFOLOGPROC, glGetProgramInfoLog) \
 X(PFNGLUSEPROGRAMPROC, glUseProgram) \
 X(PFNGLDELETEPROGRAMPROC, glDeleteProgram) \
 X(PFNGLGETUNIFORMLOCATIONPROC, glGetUniformLocation) \
 X(PFNGLUNIFORM1IPROC, glUniform1i) \
 X(PFNGLUNIFORM4FPROC, glUniform4f) \
 X(PFNGLUNIFORMMATRIX4FVPROC, glUniformMatrix4fv) \
 X(PFNGLGETUNIFORMBLOCKINDEXPROC, glGetUniformBlockIndex) \
 X(PFNGLUNIFORMBLOCKBINDINGPROC, glUniformBlockBinding) \
 X(PFNGLGENFRAMEBUFFERSPROC, glGenFramebuffers) \
 X(PFNGLBINDFRAMEBUFFERPROC, glBindFramebuffer) \
 X(PFNGLDELETEFRAMEBUFFERSPROC, glDeleteFramebuffers) \
 X(PFNGLFRAMEBUFFERTEXTURE2DPROC, glFramebufferTexture2D) \
 X(PFNGLCHECKFRAMEBUFFERSTATUSPROC, glCheckFramebufferStatus) \
 X(PFNGLBLITFRAMEBUFFERPROC, glBlitFramebuffer) \
 X(PFNGLDRAWARRAYSPROC, glDrawArrays) \
 X(PFNGLDRAWELEMENTSBASEVERTEXPROC, glDrawElementsBaseVertex) \
 X(PFNGLDRAWELEMENTSINSTANCEDBASEVERTEXPROC, glDrawElementsInstancedBaseVertex) \
 X(PFNGLMULTIDRAWELEMENTSBASEVERTEXPROC, glMultiDrawElementsBaseVertex) \
 X(PFNGLREADPIXELSPROC, glReadPixels) \
 X(PFNGLGENQUERIESPROC, glGenQueries) \
 X(PFNGLDELETEQUERIESPROC, glDeleteQueries) \
 X(PFNGLBEGINQUERYPROC, glBeginQuery) \
 X(PFNGLENDQUERYPROC, glEndQuery) \
 X(PFNGLGETQUERYOBJECTUI64VPROC, glGetQueryObjectui64v)
#define MODERN_GL(X) \
 X(PFNGLBUFFERSTORAGEPROC, glBufferStorage) \
 X(PFNGLCREATEBUFFERSPROC, glCreateBuffers) \
 X(PFNGLNAMEDBUFFERSTORAGEPROC, glNamedBufferStorage) \
 X(PFNGLMAPNAMEDBUFFERRANGEPROC, glMapNamedBufferRange) \
 X(PFNGLFLUSHMAPPEDNAMEDBUFFERRANGEPROC, glFlushMappedNamedBufferRange) \
 X(PFNGLUNMAPNAMEDBUFFERPROC, glUnmapNamedBuffer) \
 X(PFNGLDISPATCHCOMPUTEPROC, glDispatchCompute) \
 X(PFNGLMEMORYBARRIERPROC, glMemoryBarrier)
#define DECLARE(type, name) type name;
static struct {
CORE_GL(DECLARE)
MODERN_GL(DECLARE)
DECLARE(PFNGLFENCESYNCPROC, glFenceSync)
DECLARE(PFNGLCLIENTWAITSYNCPROC, glClientWaitSync)
DECLARE(PFNGLDELETESYNCPROC, glDeleteSync)
} gl;
#undef DECLARE

static GLFWwindow *window;
static mach_timebase_info_data_t timebase;
static int size = 256, draws = 128, calls = 10000, samples = 7, batches = 8, warmup = 4;
static int query_span, has_storage, has_dsa, has_compute, failures, skipped, passed;
static int visible, quick;
static double warmup_seconds=3.0, measure_seconds=10.0;
static int mesh_grid=1, texture_size=1, taps=1, tiles=1, passes=1;
static int size_set, draws_set, grid_set, texture_set, taps_set, tiles_set, passes_set;
static GLsizei mesh_vertices=6;
static const char *selected;
static const float identity[16] = {1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1};
static uint64_t now_ns(void)
{
    return (uint64_t)((double)mach_absolute_time() * timebase.numer / timebase.denom);
}
static void die(const char *message)
{
    fprintf(stderr, "FAIL: %s\n", message);
    exit(1);
}
static void *allocate(size_t bytes)
{
    void *p = calloc(1, bytes);
    if (!p) die("allocation failed");
    return p;
}
static int check_errors(const char *stage)
{
    int ok = 1;
    GLenum error;
    while ((error = gl.glGetError()) != GL_NO_ERROR) {
        fprintf(stderr, "FAIL: %s GL error 0x%x\n", stage, error);
        ok = 0;
    }
    return ok;
}
static int extension(const char *name)
{
    GLint n = 0;
    gl.glGetIntegerv(GL_NUM_EXTENSIONS, &n);
    for (GLint i = 0; i < n; ++i)
        if (!strcmp((const char *)gl.glGetStringi(GL_EXTENSIONS, i), name)) return 1;
    return 0;
}
static int load_gl(void)
{
#define LOAD(type, name) \
    gl.name = (type)glfwGetProcAddress(#name); \
    if (!gl.name) { fprintf(stderr, "Missing required entry point %s\n", #name); return 0; }
    CORE_GL(LOAD)
    LOAD(PFNGLFENCESYNCPROC, glFenceSync)
    LOAD(PFNGLCLIENTWAITSYNCPROC, glClientWaitSync)
    LOAD(PFNGLDELETESYNCPROC, glDeleteSync)
#undef LOAD
#define OPTIONAL(type, name) gl.name = (type)glfwGetProcAddress(#name);
    MODERN_GL(OPTIONAL)
#undef OPTIONAL
    GLint major, minor;
    gl.glGetIntegerv(GL_MAJOR_VERSION, &major);
    gl.glGetIntegerv(GL_MINOR_VERSION, &minor);
    has_storage = ((major > 4 || (major == 4 && minor >= 4)) ||
                   extension("GL_ARB_buffer_storage")) && gl.glBufferStorage;
    has_dsa = ((major > 4 || (major == 4 && minor >= 5)) ||
               extension("GL_ARB_direct_state_access")) && gl.glCreateBuffers &&
               gl.glNamedBufferStorage && gl.glMapNamedBufferRange &&
               gl.glFlushMappedNamedBufferRange && gl.glUnmapNamedBuffer;
    has_compute = (major > 4 || (major == 4 && minor >= 3)) &&
                  gl.glDispatchCompute && gl.glMemoryBarrier;
    return check_errors("load GL");
}
static GLuint shader(GLenum type, const char *source)
{
    GLuint sh = gl.glCreateShader(type);
    gl.glShaderSource(sh, 1, &source, NULL);
    gl.glCompileShader(sh);
    GLint ok;
    gl.glGetShaderiv(sh, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[8192];
        gl.glGetShaderInfoLog(sh, sizeof(log), NULL, log);
        fprintf(stderr, "%s\n", log);
        die("shader compilation");
    }
    return sh;
}
static GLuint program(const char *vs, const char *fs)
{
    GLuint sh[2], p = gl.glCreateProgram();
    int n = fs ? 2 : 1;
    sh[0] = shader(fs ? GL_VERTEX_SHADER : GL_COMPUTE_SHADER, vs);
    if (fs) sh[1] = shader(GL_FRAGMENT_SHADER, fs);
    for (int i = 0; i < n; ++i) gl.glAttachShader(p, sh[i]);
    gl.glLinkProgram(p);
    GLint ok;
    gl.glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) {
        char log[8192];
        gl.glGetProgramInfoLog(p, sizeof(log), NULL, log);
        fprintf(stderr, "%s\n", log);
        die("program link");
    }
    for (int i = 0; i < n; ++i) gl.glDeleteShader(sh[i]);
    return p;
}
static GLint location(GLuint p, const char *name)
{
    GLint loc = gl.glGetUniformLocation(p, name);
    if (loc < 0) { fprintf(stderr, "Missing active uniform %s\n", name); die("reflection"); }
    return loc;
}
static const char *vs =
    "#version 330 core\n"
    "layout(location=0) in vec3 aPosition; layout(location=1) in vec2 aUV;\n"
    "uniform mat4 uMatrix; out vec2 vUV;\n"
    "void main(){gl_Position=uMatrix*vec4(aPosition,1);vUV=aUV;}\n";
static const char *instanced_vs =
    "#version 330 core\n"
    "layout(location=0) in vec3 aPosition; uniform mat4 uMatrix;\n"
    "void main(){vec3 p=aPosition;p.xy=p.xy*0.5+vec2(\n"
    "(gl_InstanceID&1)==0?-0.5:0.5,(gl_InstanceID&2)==0?-0.5:0.5);\n"
    "gl_Position=uMatrix*vec4(p,1); }\n";
static const char *solid_fs =
    "#version 330 core\n"
    "uniform vec4 uTint; out vec4 outColor; void main(){outColor=uTint;}\n";
static const char *alternate_fs =
    "#version 330 core\nuniform vec4 uTint; out vec4 outColor;\n"
    "void main(){outColor=uTint*vec4(1,0.5,1,1); }\n";
static const char *sample_fs =
    "#version 330 core\n"
    "in vec2 vUV; uniform sampler2D uTex0,uTex1,uTex2,uTex3;\n"
    "uniform vec4 uTint; layout(std140) uniform Params {vec4 blockTint;};\n"
    "out vec4 outColor; void main(){outColor=uTint*blockTint*\n"
    "(texture(uTex0,vUV)+texture(uTex1,vUV)+texture(uTex2,vUV)+texture(uTex3,vUV))*0.25;}\n";
static const char *post_fs =
    "#version 330 core\n"
    "in vec2 vUV; uniform sampler2D uSource; out vec4 outColor;\n"
    "void main(){outColor=vec4(texture(uSource,vUV).rgb,1);}\n";
static const char *mip_fs =
    "#version 330 core\nin vec2 vUV; uniform sampler2D uSource; out vec4 outColor;\n"
    "void main(){outColor=vec4(textureLod(uSource,vUV,2.0).rgb,1); }\n";
static const char *mrt_fs =
    "#version 330 core\nuniform vec4 uTint;\n"
    "layout(location=0) out vec4 first; layout(location=1) out vec4 second;\n"
    "void main(){first=uTint;second=vec4(uTint.b,uTint.r,uTint.g,1); }\n";
static const char *mrt_post_fs =
    "#version 330 core\nin vec2 vUV; uniform sampler2D uFirst,uSecond;\n"
    "out vec4 outColor; void main(){outColor=(texture(uFirst,vUV)+texture(uSecond,vUV))*0.5; }\n";
static const char *depth_fs =
    "#version 330 core\n"
    "in vec2 vUV; uniform sampler2D uSource; out vec4 outColor;\n"
    "void main(){outColor=vec4(vec3(texture(uSource,vUV).r),1);}\n";
static const char *texel_fs =
    "#version 330 core\n"
    "uniform isamplerBuffer uTable; uniform int uIndex; out vec4 outColor;\n"
    "void main(){outColor=vec4(float(texelFetch(uTable,uIndex).r)/255.0,0.5,0.75,1);}\n";
static const char *compute_cs =
    "#version 430 core\nlayout(local_size_x=1) in;\n"
    "layout(std430,binding=0) buffer Data {vec4 value;};\n"
    "uniform vec4 uTint; void main(){value=uTint;}\n";
static const char *compute_vs =
    "#version 430 core\nlayout(location=0) in vec3 aPosition;\n"
    "uniform mat4 uMatrix; void main(){gl_Position=uMatrix*vec4(aPosition,1);}\n";
static const char *ssbo_fs =
    "#version 430 core\nlayout(std430,binding=0) readonly buffer Data {vec4 value;};\n"
    "out vec4 outColor; void main(){outColor=value;}\n";

typedef enum {
    API_BIND, API_STATE, API_UNIFORM, API_QUERY, EMPTY_DRAW,
    ARRAYS, INDEXED, INSTANCED, MULTI, DRAW_FLUSH, PIPELINE,
    UNIFORM_SAME, UNIFORM_CHANGE, RES_SAME, RES_CHANGE,
    UBO_RANGE, UBO_UPDATE, MAP_RANGE, PERSISTENT, PERSISTENT_COHERENT,
    PERSISTENT_DSA, BUFFER_COPY, TEXTURE_UPLOAD, BUFFER_UPLOAD,
    TEXEL_SMALL, TEXEL_LARGE, COLOR_REUSE, COLOR_WRITE, COLOR_MASKED, CLEAR_MASKED, DEPTH_WRITE,
    COLOR_BLIT, DEPTH_BLIT, MRT_WRITE, MIP_WRITE, COMPUTE_DRAW, MIXED, PRESENT, SCENE_CPU, SCENE_GEOMETRY, SCENE_FILL, SCENE_MIXED
} Kind;
typedef struct {const char *name; Kind kind; const char *unit;} Case;
static const Case cases[] = {
    {"api-bind",API_BIND,"bind group"}, {"api-state",API_STATE,"toggle pair"},
    {"api-uniform",API_UNIFORM,"setter pair"}, {"api-query",API_QUERY,"query pair"},
    {"empty-draw",EMPTY_DRAW,"empty draw"}, {"draw-arrays",ARRAYS,"draw"},
    {"draw-indexed",INDEXED,"draw"}, {"draw-instanced",INSTANCED,"4-instance draw"},
    {"multi-basevertex",MULTI,"logical draw"}, {"draw-flush",DRAW_FLUSH,"draw+flush"},
    {"pipeline-draw",PIPELINE,"switch+draw"},
    {"uniform-same",UNIFORM_SAME,"update+draw"}, {"uniform-change",UNIFORM_CHANGE,"update+draw"},
    {"resources-same",RES_SAME,"bind+draw"}, {"resources-change",RES_CHANGE,"bind+draw"},
    {"ubo-range",UBO_RANGE,"range+draw"}, {"ubo-update",UBO_UPDATE,"upload+draw"},
    {"map-range",MAP_RANGE,"map+draw"}, {"persistent-flush",PERSISTENT,"write+draw"},
    {"persistent-coherent",PERSISTENT_COHERENT,"write+draw"},
    {"persistent-dsa",PERSISTENT_DSA,"write+draw"}, {"buffer-copy",BUFFER_COPY,"copy+draw"},
    {"texture-upload",TEXTURE_UPLOAD,"4MiB upload"}, {"buffer-upload",BUFFER_UPLOAD,"1MiB upload"},
    {"texel-1k",TEXEL_SMALL,"fetch+draw"}, {"texel-56k",TEXEL_LARGE,"fetch+draw"},
    {"color-reuse",COLOR_REUSE,"sample draw"}, {"color-write",COLOR_WRITE,"write+sample"},
    {"color-masked",COLOR_MASKED,"masked write+sample"},
    {"clear-masked",CLEAR_MASKED,"masked clear+sample"},
    {"depth-write",DEPTH_WRITE,"write+sample"}, {"color-blit",COLOR_BLIT,"write+blit+sample"},
    {"depth-blit",DEPTH_BLIT,"write+blit+sample"},
    {"mrt-write",MRT_WRITE,"MRT write+sample"}, {"mip-write",MIP_WRITE,"write+mips+sample"},
    {"compute-draw",COMPUTE_DRAW,"dispatch+barrier+draw"},
    {"mixed",MIXED,"pass chain"}, {"present",PRESENT,"chain (1 swap/batch)"},
    {"scene-cpu",SCENE_CPU,"frame"}, {"scene-geometry",SCENE_GEOMETRY,"frame"},
    {"scene-fill",SCENE_FILL,"frame"}, {"scene-mixed",SCENE_MIXED,"frame"}
};
#define CASE_COUNT (sizeof(cases)/sizeof(cases[0]))
#define RING 3
#define MULTI_COUNT 4

typedef struct {
    Kind kind;
    GLuint vao, vertex, index, prog[3], fbo[3], color[3], depth[3];
    GLint matrix[3], tint[3], table_index, scene_params;
    GLuint textures[8], samplers[2], ubo[RING], staging, table, table_texture;
    GLuint upload_texture, upload_buffer;
    unsigned char *upload_data;
    unsigned char *mapped[RING];
    GLsync fence[RING];
    size_t stride, ubo_bytes;
    int slot, table_size, sampled, output, query_failed, probe_x, probe_y;
    float expected[4];
} Scene;
static int is_persistent(Kind k)
{
    return k == PERSISTENT || k == PERSISTENT_COHERENT || k == PERSISTENT_DSA;
}
static int is_scene(Kind k) {return k>=SCENE_CPU && k<=SCENE_MIXED;}
static int uses_samples(Kind k)
{
    return (k >= RES_SAME && k <= BUFFER_COPY) || k == MIXED || k == PRESENT || is_scene(k);
}
static int postprocess(Kind k)
{
    return k >= COLOR_REUSE && k <= MIP_WRITE;
}
static void texture_params(void)
{
    gl.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    gl.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    gl.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    gl.glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
}
static void make_targets(Scene *s)
{
    gl.glGenFramebuffers(3, s->fbo);
    gl.glGenTextures(3, s->color);
    gl.glGenTextures(3, s->depth);
    for (int i = 0; i < 3; ++i) {
        gl.glBindTexture(GL_TEXTURE_2D, s->color[i]);
        gl.glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA8,size,size,0,GL_RGBA,GL_UNSIGNED_BYTE,NULL);
        texture_params();
        gl.glBindTexture(GL_TEXTURE_2D, s->depth[i]);
        gl.glTexImage2D(GL_TEXTURE_2D,0,GL_DEPTH_COMPONENT24,size,size,0,GL_DEPTH_COMPONENT,GL_UNSIGNED_INT,NULL);
        texture_params();
        gl.glBindFramebuffer(GL_FRAMEBUFFER, s->fbo[i]);
        gl.glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,s->color[i],0);
        gl.glFramebufferTexture2D(GL_FRAMEBUFFER,GL_DEPTH_ATTACHMENT,GL_TEXTURE_2D,s->depth[i],0);
        if (gl.glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) die("incomplete FBO");
        gl.glClearColor(0,0,0,1);
        gl.glClearDepth(1);
        gl.glClear(GL_COLOR_BUFFER_BIT|GL_DEPTH_BUFFER_BIT);
    }
}
static void bind_program(Scene *s, int i)
{
    gl.glUseProgram(s->prog[i]);
    gl.glUniformMatrix4fv(s->matrix[i],1,GL_FALSE,identity);
}
static void tint(Scene *s, int p, float r, float g, float b)
{
    gl.glUniform4f(s->tint[p],r,g,b,1);
    s->expected[0]=r; s->expected[1]=g; s->expected[2]=b; s->expected[3]=1;
}
static void bind_resources(Scene *s, int offset)
{
    for (int j = 0; j < 4; ++j) {
        gl.glActiveTexture(GL_TEXTURE0+j);
        gl.glBindTexture(GL_TEXTURE_2D,s->textures[(offset+j)%8]);
        gl.glBindSampler(j,s->samplers[offset&1]);
    }
}
static void expected_sample(Scene *s, int offset, const float *block)
{
    float red = 0;
    for (int j=0;j<4;++j) red += (32+24*((offset+j)%8))/255.0f/4;
    s->expected[0]=red*block[0];
    s->expected[1]=160/255.0f*block[1];
    s->expected[2]=96/255.0f*block[2];
    s->expected[3]=1;
}
static void draw_indexed(void)
{
    /* Six offscreen vertices and an index prefix make both offsets nonzero. */
    gl.glDrawElementsBaseVertex(GL_TRIANGLES,mesh_vertices,GL_UNSIGNED_INT,
        (const void *)((size_t)mesh_vertices*sizeof(GLuint)),mesh_vertices);
}
static void draw_fullscreen(void)
{
    gl.glDrawElementsBaseVertex(GL_TRIANGLES,6,GL_UNSIGNED_INT,
        (const void *)((size_t)mesh_vertices*sizeof(GLuint)),6*mesh_vertices);
}
static unsigned char scene_texel(int texture, int x, int y, int component)
{
    /* Mirror rows: a high-entropy, repeatable workload independent of Y origin. */
    unsigned row=(unsigned)(y<texture_size/2?y:texture_size-1-y);
    uint32_t hash=(uint32_t)x*1664525u ^ row*1013904223u ^ (uint32_t)(texture+1)*2246822519u;
    hash^=hash>>16; hash*=3266489917u; hash^=hash>>13;
    return component==3?255:(unsigned char)(hash>>(8*component));
}
/* Keep the CPU reference independent of GLSL, including the RGBA8 stores. */
static void scene_material(Kind kind, float u, float v, int tile, int material,
                           unsigned batch, float *color)
{
    float x=((tile%tiles)+u)/tiles, y=((tile/tiles)+v)/tiles;
    float phase=(batch%1024)*0.03125f, m=material/7.0f;
    float light, accent;
    if(kind==SCENE_FILL) {
        float wave=0.5f+0.5f*cosf(12*x+5*y+phase+6*m);
        float ribbon=powf(wave,6);
        float halo=1.0f/(1+12*((x-0.5f)*(x-0.5f)+(y-0.5f)*(y-0.5f)));
        light=0.22f+0.5f*halo; accent=ribbon;
    } else {
        float edge=fminf(fminf(u,1-u),fminf(v,1-v));
        float bevel=fminf(edge*12,1);
        float relief=0.5f+0.5f*cosf(9*x+phase)*cosf(9*y-phase);
        float facet=(floorf(u*8)+floorf(v*8))/14;
        light=0.26f+0.32f*bevel+0.22f*relief;
        if(kind!=SCENE_CPU) light*=0.7f+0.3f*facet;
        accent=powf(0.5f+0.5f*cosf(11*x-7*y+phase+2*m),12);
        accent*=edge<0.045f?1.0f:0.22f;
    }
    const float cool[3]={0.18f,0.62f,0.82f}, warm[3]={0.95f,0.48f,0.16f};
    for(int c=0;c<3;++c) {
        float palette=cool[c]*(1-m*0.65f)+warm[c]*(m*0.65f);
        color[c]=color[c]*(0.36f+light*palette*0.64f)+accent*warm[c]*0.16f;
    }
}
static float rgba8(float value) {return floorf(fminf(value,1)*255+0.5f)/255;}
static void expected_scene(Scene *s, unsigned batch, int probe)
{
    int populated=draws<tiles*tiles?draws:tiles*tiles;
    int tile=(populated-1)*(probe/2)/3, tx=tile%tiles, ty=tile/tiles;
    int final_draw=tile+(draws-1-tile)/(tiles*tiles)*(tiles*tiles);
    s->probe_x=(int)((tx+(probe&1?0.97:0.31))*size/tiles);
    /* With fractional tile widths, floor(position) can place the pixel center
     * across the right edge. Keep the edge probe strictly inside this tile. */
    int last_x=(int)ceil((tx+1)*(double)size/tiles-0.5)-1;
    if(s->probe_x>last_x) s->probe_x=last_x;
    s->probe_y=(int)((ty+(probe&1?0.37:0.69))*size/tiles);
    float u=(s->probe_x+0.5f)*tiles/size-tx;
    float v=(s->probe_y+0.5f)*tiles/size-ty;
    int offset=(int)(((unsigned)final_draw+batch)%8);
    float colors[8][4]={{0}};
    int first=s->kind==SCENE_FILL?0:offset, last=s->kind==SCENE_FILL?7:offset;
    for(int o=first;o<=last;++o) {
        colors[o][3]=1;
        for(int t=0;t<taps;++t) {
            float x=u+0.000731f+t*0.017f, y=v+0.000913f+t*0.031f;
            x-=floorf(x); y-=floorf(y);
            int ix=(int)(x*texture_size), iy=(int)(y*texture_size);
            for(int j=0;j<4;++j) for(int c=0;c<3;++c)
                colors[o][c]+=scene_texel((o+j)%8,ix,iy,c)/(255.0f*4*taps);
        }
        scene_material(s->kind,u,v,tile,o,batch,colors[o]);
    }
    memcpy(s->expected,colors[offset],sizeof(s->expected));
    if(s->kind==SCENE_FILL) {
        memset(s->expected,0,sizeof(s->expected));
        int layers=(draws+tiles*tiles-1)/(tiles*tiles);
        /* RGBA8 blend storage quantizes after each contributing layer. */
        for(int i=tile;i<draws;i+=tiles*tiles) for(int c=0;c<4;++c) {
            float value=s->expected[c]+colors[((unsigned)i+batch)%8][c]/layers;
            s->expected[c]=rgba8(value);
        }
    } else if(s->kind==SCENE_MIXED) {
        const float scale[3]={0.97f,0.99f,1.01f}, bias[3]={0.003f,0.004f,0.003f};
        for(int c=0;c<3;++c) s->expected[c]=rgba8(s->expected[c]);
        for(int pass=1;pass<passes;++pass) for(int c=0;c<3;++c)
            s->expected[c]=rgba8(s->expected[c]*scale[c]+bias[c]);
    }
}
static void wait_slot(Scene *s, int slot)
{
    if (!s->fence[slot]) return;
    GLenum result = gl.glClientWaitSync(s->fence[slot],GL_SYNC_FLUSH_COMMANDS_BIT,5000000000ull);
    if (result != GL_ALREADY_SIGNALED && result != GL_CONDITION_SATISFIED) die("mapped ring fence wait");
    gl.glDeleteSync(s->fence[slot]);
    s->fence[slot]=NULL;
}
static void setup(Scene *s, Kind kind)
{
    memset(s,0,sizeof(*s));
    s->kind=kind; s->output=2; s->sampled=uses_samples(kind);
    gl.glDisable(GL_BLEND); gl.glDisable(GL_DEPTH_TEST); gl.glDisable(GL_CULL_FACE);
    gl.glDisable(GL_SCISSOR_TEST); gl.glDepthMask(GL_TRUE);
    gl.glViewport(0,0,size,size);
    gl.glActiveTexture(GL_TEXTURE0);
    make_targets(s);
    if(kind==MRT_WRITE) {
        const GLenum targets[2]={GL_COLOR_ATTACHMENT0,GL_COLOR_ATTACHMENT1};
        gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[0]);
        gl.glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT1,GL_TEXTURE_2D,s->color[1],0);
        gl.glDrawBuffers(2,targets);
        if(gl.glCheckFramebufferStatus(GL_FRAMEBUFFER)!=GL_FRAMEBUFFER_COMPLETE) die("incomplete MRT FBO");
    }
    if(kind==MIP_WRITE) {
        gl.glBindTexture(GL_TEXTURE_2D,s->color[0]);
        gl.glTexParameteri(GL_TEXTURE_2D,GL_TEXTURE_MIN_FILTER,GL_NEAREST_MIPMAP_NEAREST);
        gl.glGenerateMipmap(GL_TEXTURE_2D);
    }
    /* A quad duplicated offscreen/onscreen. Position + UV, no special layouts. */
    const float quad[6][5] = {{-1,-1,0,0,0},{1,-1,0,1,0},{1,1,0,1,1},
                             {-1,-1,0,0,0},{1,1,0,1,1},{-1,1,0,0,1}};
    mesh_vertices=6*mesh_grid*mesh_grid;
    float (*vertices)[5]=allocate((size_t)(6*mesh_vertices+6)*5*sizeof(float));
    for(int group=0;group<6;++group) for(int y=0;y<mesh_grid;++y) for(int x=0;x<mesh_grid;++x)
        for(int j=0;j<6;++j) {
            int index=group*mesh_vertices+(y*mesh_grid+x)*6+j;
            float u=(x+quad[j][3])/mesh_grid, v=(y+quad[j][4])/mesh_grid;
            vertices[index][0]=2*u-1; vertices[index][1]=2*v-1;
            if(kind==SCENE_GEOMETRY || kind==SCENE_MIXED)
                vertices[index][2]=0.16f*sinf(u*6.2831853f)*sinf(v*6.2831853f);
            vertices[index][3]=u; vertices[index][4]=v;
            if(group==0) vertices[index][0]+=4;
            if(group>=2) {
                vertices[index][0]=vertices[index][0]*0.5f+(((group-2)&1)?0.5f:-0.5f);
                vertices[index][1]=vertices[index][1]*0.5f+(((group-2)&2)?0.5f:-0.5f);
            }
        }
    memcpy(vertices+6*mesh_vertices,quad,sizeof(quad));
    GLuint *indices=allocate((size_t)2*mesh_vertices*sizeof(GLuint));
    for(int i=0;i<2*mesh_vertices;++i) indices[i]=(GLuint)(i%mesh_vertices);
    gl.glGenVertexArrays(1,&s->vao); gl.glBindVertexArray(s->vao);
    gl.glGenBuffers(1,&s->vertex); gl.glBindBuffer(GL_ARRAY_BUFFER,s->vertex);
    gl.glBufferData(GL_ARRAY_BUFFER,(size_t)(6*mesh_vertices+6)*5*sizeof(float),vertices,GL_STATIC_DRAW);
    free(vertices);
    gl.glEnableVertexAttribArray(0); gl.glVertexAttribPointer(0,3,GL_FLOAT,GL_FALSE,5*sizeof(float),0);
    gl.glEnableVertexAttribArray(1); gl.glVertexAttribPointer(1,2,GL_FLOAT,GL_FALSE,5*sizeof(float),(void *)(3*sizeof(float)));
    gl.glGenBuffers(1,&s->index); gl.glBindBuffer(GL_ELEMENT_ARRAY_BUFFER,s->index);
    gl.glBufferData(GL_ELEMENT_ARRAY_BUFFER,(size_t)2*mesh_vertices*sizeof(GLuint),indices,GL_STATIC_DRAW);
    free(indices);

    char scene_fs[4096];
    snprintf(scene_fs,sizeof(scene_fs),
        "#version 330 core\n#define TAPS %d\n#define TILES %d\n#define STYLE %d\n"
        "in vec2 vUV; uniform sampler2D uTex0,uTex1,uTex2,uTex3;\n"
        "uniform vec4 uTint,uScene; layout(std140) uniform Params {vec4 blockTint;};\n"
        "out vec4 outColor; void main(){vec4 sum=vec4(0);\n"
        "for(int t=0;t<TAPS;++t){vec2 uv=fract(vUV+vec2(0.000731,0.000913)+float(t)*vec2(0.017,0.031));\n"
        "sum+=texture(uTex0,uv)+texture(uTex1,uv)+texture(uTex2,uv)+texture(uTex3,uv); }\n"
        "vec2 p=(uScene.xy+vUV)/float(TILES); float m=uScene.z,phase=uScene.w;\n"
        "float light,accent;\n"
        "#if STYLE == 2\n"
        "float wave=0.5+0.5*cos(12.0*p.x+5.0*p.y+phase+6.0*m);\n"
        "float halo=1.0/(1.0+12.0*dot(p-0.5,p-0.5));\n"
        "light=0.22+0.5*halo;accent=pow(wave,6.0);\n"
        "#else\n"
        "float edge=min(min(vUV.x,1.0-vUV.x),min(vUV.y,1.0-vUV.y));\n"
        "float bevel=min(edge*12.0,1.0);\n"
        "float relief=0.5+0.5*cos(9.0*p.x+phase)*cos(9.0*p.y-phase);\n"
        "float facet=(floor(vUV.x*8.0)+floor(vUV.y*8.0))/14.0;\n"
        "light=0.26+0.32*bevel+0.22*relief;\n"
        "#if STYLE != 0\nlight*=0.7+0.3*facet;\n#endif\n"
        "accent=pow(0.5+0.5*cos(11.0*p.x-7.0*p.y+phase+2.0*m),12.0);\n"
        "accent*=edge<0.045?1.0:0.22;\n#endif\n"
        "vec3 warm=vec3(0.95,0.48,0.16);\n"
        "vec3 palette=mix(vec3(0.18,0.62,0.82),warm,m*0.65);\n"
        "vec3 shaded=(sum.rgb/(4.0*float(TAPS)))*(0.36+light*palette*0.64)+accent*warm*0.16;\n"
        "outColor=uTint*blockTint*vec4(shaded,sum.a/(4.0*float(TAPS)));}\n",taps,tiles,kind-SCENE_CPU);
    const char *fragment = is_scene(kind)?scene_fs:(s->sampled ? sample_fs : solid_fs);
    if(postprocess(kind)) fragment=(kind==DEPTH_WRITE || kind==DEPTH_BLIT)?depth_fs:post_fs;
    if(kind==MRT_WRITE) fragment=mrt_post_fs;
    if(kind==MIP_WRITE) fragment=mip_fs;
    if(kind==TEXEL_SMALL || kind==TEXEL_LARGE) fragment=texel_fs;
    if(kind==COMPUTE_DRAW) fragment=ssbo_fs;
    s->prog[0]=program(kind==COMPUTE_DRAW?compute_vs:(kind==INSTANCED?instanced_vs:vs),fragment);
    if(kind==PIPELINE) s->prog[1]=program(vs,alternate_fs);
    if(postprocess(kind) || kind==MIXED || kind==PRESENT) s->prog[2]=program(vs,kind==MRT_WRITE?mrt_fs:solid_fs);
    if(kind==SCENE_MIXED) s->prog[2]=program(vs,
        "#version 330 core\nin vec2 vUV; uniform sampler2D uSource; out vec4 outColor;\n"
        "void main(){vec3 c=texture(uSource,vUV).rgb;\n"
        "outColor=vec4(c*vec3(0.97,0.99,1.01)+vec3(0.003,0.004,0.003),1);}\n");
    if(is_scene(kind)) s->scene_params=location(s->prog[0],"uScene");
    if(kind==COMPUTE_DRAW) s->prog[1]=program(compute_cs,NULL);
    for(int p=0;p<3;++p) {
        if(!s->prog[p]) continue;
        gl.glUseProgram(s->prog[p]);
        if(!(kind==COMPUTE_DRAW && p==1)) {
            s->matrix[p]=location(s->prog[p],"uMatrix");
            gl.glUniformMatrix4fv(s->matrix[p],1,GL_FALSE,identity);
        }
        s->tint[p]=gl.glGetUniformLocation(s->prog[p],"uTint");
        if(s->tint[p]>=0) gl.glUniform4f(s->tint[p],1,1,1,1);
    }
    if(kind==SCENE_MIXED) {
        gl.glUseProgram(s->prog[2]); gl.glUniform1i(location(s->prog[2],"uSource"),0);
    }
    if(postprocess(kind)) {
        gl.glUseProgram(s->prog[0]);
        if(kind==MRT_WRITE) {
            gl.glUniform1i(location(s->prog[0],"uFirst"),0);
            gl.glUniform1i(location(s->prog[0],"uSecond"),1);
        } else gl.glUniform1i(location(s->prog[0],"uSource"),0);
    }
    if(kind==TEXEL_SMALL || kind==TEXEL_LARGE) {
        s->table_size=(kind==TEXEL_SMALL)?1024:57344;
        GLint *data=allocate(s->table_size*sizeof(GLint));
        for(int i=0;i<s->table_size;++i) data[i]=32+i%192;
        gl.glGenBuffers(1,&s->table); gl.glBindBuffer(GL_TEXTURE_BUFFER,s->table);
        gl.glBufferData(GL_TEXTURE_BUFFER,s->table_size*sizeof(GLint),data,GL_STATIC_DRAW);
        free(data);
        gl.glGenTextures(1,&s->table_texture); gl.glBindTexture(GL_TEXTURE_BUFFER,s->table_texture);
        gl.glTexBuffer(GL_TEXTURE_BUFFER,GL_R32I,s->table);
        gl.glUseProgram(s->prog[0]); gl.glUniform1i(location(s->prog[0],"uTable"),0);
        s->table_index=location(s->prog[0],"uIndex");
    }
    if(s->sampled) {
        gl.glGenTextures(8,s->textures);
        for(int i=0;i<8;++i) {
            unsigned char *pixels=allocate((size_t)texture_size*texture_size*4);
            for(int y=0;y<texture_size;++y) for(int x=0;x<texture_size;++x) for(int c=0;c<4;++c)
                pixels[((size_t)y*texture_size+x)*4+c]=is_scene(kind)?scene_texel(i,x,y,c):
                    (unsigned char)(c==0?32+24*i:c==1?160:c==2?96:255);
            gl.glBindTexture(GL_TEXTURE_2D,s->textures[i]);
            gl.glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA8,texture_size,texture_size,0,GL_RGBA,GL_UNSIGNED_BYTE,pixels);
            texture_params(); free(pixels);
        }
        gl.glGenSamplers(2,s->samplers);
        for(int j=0;j<2;++j) {
            gl.glSamplerParameteri(s->samplers[j],GL_TEXTURE_MIN_FILTER,(j && !is_scene(kind))?GL_LINEAR:GL_NEAREST);
            gl.glSamplerParameteri(s->samplers[j],GL_TEXTURE_MAG_FILTER,(j && !is_scene(kind))?GL_LINEAR:GL_NEAREST);
        }
        gl.glUseProgram(s->prog[0]);
        const char *names[]={"uTex0","uTex1","uTex2","uTex3"};
        for(int j=0;j<4;++j) gl.glUniform1i(location(s->prog[0],names[j]),j);
        GLuint block=gl.glGetUniformBlockIndex(s->prog[0],"Params");
        if(block==GL_INVALID_INDEX) die("missing active uniform block");
        gl.glUniformBlockBinding(s->prog[0],block,0);
        GLint alignment=0; gl.glGetIntegerv(GL_UNIFORM_BUFFER_OFFSET_ALIGNMENT,&alignment);
        if(alignment<=0) die("invalid UBO alignment");
        s->stride=((16+(size_t)alignment-1)/(size_t)alignment)*(size_t)alignment;
        s->ubo_bytes=s->stride*(size_t)draws;
        unsigned char *data=allocate(s->ubo_bytes);
        const float white[4]={1,1,1,1};
        for(int i=0;i<draws;++i) memcpy(data+s->stride*i,white,sizeof(white));
        if(kind==PERSISTENT_DSA) gl.glCreateBuffers(RING,s->ubo); else gl.glGenBuffers(RING,s->ubo);
        for(int j=0;j<RING;++j) {
            gl.glBindBuffer(GL_UNIFORM_BUFFER,s->ubo[j]);
            if(is_persistent(kind)) {
                GLbitfield storage=GL_MAP_WRITE_BIT|GL_MAP_PERSISTENT_BIT;
                GLbitfield access=storage;
                if(kind==PERSISTENT_COHERENT) {storage|=GL_MAP_COHERENT_BIT;access|=GL_MAP_COHERENT_BIT;}
                else access|=GL_MAP_FLUSH_EXPLICIT_BIT;
                if(kind==PERSISTENT_DSA) {
                    gl.glNamedBufferStorage(s->ubo[j],s->ubo_bytes,data,storage);
                    s->mapped[j]=gl.glMapNamedBufferRange(s->ubo[j],0,s->ubo_bytes,access);
                } else {
                    gl.glBufferStorage(GL_UNIFORM_BUFFER,s->ubo_bytes,data,storage);
                    s->mapped[j]=gl.glMapBufferRange(GL_UNIFORM_BUFFER,0,s->ubo_bytes,access);
                }
                if(!s->mapped[j]) die("persistent map returned NULL");
            } else gl.glBufferData(GL_UNIFORM_BUFFER,s->ubo_bytes,data,GL_DYNAMIC_DRAW);
        }
        free(data);
        gl.glBindBufferRange(GL_UNIFORM_BUFFER,0,s->ubo[0],0,16);
        gl.glGenBuffers(1,&s->staging); gl.glBindBuffer(GL_COPY_READ_BUFFER,s->staging);
        gl.glBufferData(GL_COPY_READ_BUFFER,16,white,GL_STREAM_DRAW);
        bind_resources(s,0);
    }
    if(kind==TEXTURE_UPLOAD || kind==BUFFER_UPLOAD) {
        size_t bytes=kind==TEXTURE_UPLOAD?4*1024*1024:1024*1024;
        s->upload_data=allocate(bytes); memset(s->upload_data,73,bytes);
        if(kind==TEXTURE_UPLOAD) {
            gl.glGenTextures(1,&s->upload_texture); gl.glBindTexture(GL_TEXTURE_2D,s->upload_texture);
            gl.glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA8,1024,1024,0,GL_RGBA,GL_UNSIGNED_BYTE,s->upload_data);
            texture_params();
            s->prog[2]=program(vs,post_fs);
            gl.glUseProgram(s->prog[2]); s->matrix[2]=location(s->prog[2],"uMatrix");
            gl.glUniform1i(location(s->prog[2],"uSource"),0);
        } else {
            gl.glGenBuffers(1,&s->upload_buffer); gl.glBindBuffer(GL_ARRAY_BUFFER,s->upload_buffer);
            gl.glBufferData(GL_ARRAY_BUFFER,bytes,s->upload_data,GL_DYNAMIC_DRAW);
        }
    }
    if(kind==COMPUTE_DRAW) {
        const float initial[4]={0,0,0,0};
        gl.glGenBuffers(1,&s->table); gl.glBindBuffer(GL_SHADER_STORAGE_BUFFER,s->table);
        gl.glBufferData(GL_SHADER_STORAGE_BUFFER,16,initial,GL_DYNAMIC_DRAW);
        gl.glBindBufferBase(GL_SHADER_STORAGE_BUFFER,0,s->table);
        s->tint[1]=location(s->prog[1],"uTint");
    }
    gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[2]);
    bind_program(s,0);
    if(postprocess(kind)) {
        gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[0]);
        if(kind==COLOR_MASKED || kind==CLEAR_MASKED) {
            /* Prime the sampled copy from a known source clear before the
             * measured masked draw. No synchronization separates these ops. */
            gl.glClearColor(0.25f,0.5f,0.75f,1.0f);
            gl.glClear(GL_COLOR_BUFFER_BIT);
        } else {
            bind_program(s,2); tint(s,2,0.25f,0.5f,0.75f); draw_indexed();
        }
        gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[2]); bind_program(s,0);
        if(kind==COLOR_MASKED || kind==CLEAR_MASKED) {
            gl.glActiveTexture(GL_TEXTURE0);
            gl.glBindTexture(GL_TEXTURE_2D,s->color[0]);
            draw_indexed();
        }
    }
}

/* Each batch has calls API groups, draws operations, or 4*draws multi draws. */
static void workload(Scene *s, unsigned batch)
{
    Kind k=s->kind;
    gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[2]); s->output=2;
    gl.glBindVertexArray(s->vao); gl.glActiveTexture(GL_TEXTURE0);
    gl.glDisable(GL_DEPTH_TEST); gl.glDisable(GL_BLEND);
    bind_program(s,0);
    if(s->tint[0]>=0) tint(s,0,0.25f,0.5f,0.75f);
    if(s->sampled) {
        if(is_persistent(k)) wait_slot(s,s->slot);
        gl.glBindBuffer(GL_UNIFORM_BUFFER,s->ubo[s->slot]);
        gl.glBindBufferRange(GL_UNIFORM_BUFFER,0,s->ubo[s->slot],0,16);
        bind_resources(s,0);
        gl.glUniform4f(s->tint[0],1,1,1,1);
    }
    if(is_scene(k)) {
        gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[k==SCENE_MIXED?0:2]);
        gl.glClearColor(0,0,0,k==SCENE_FILL?0:1); gl.glClear(GL_COLOR_BUFFER_BIT|GL_DEPTH_BUFFER_BIT);
        if(k==SCENE_FILL) {
            float gain=1.0f/((draws+tiles*tiles-1)/(tiles*tiles));
            gl.glUniform4f(s->tint[0],gain,gain,gain,gain);
            gl.glEnable(GL_BLEND); gl.glBlendFunc(GL_ONE,GL_ONE);
        }
        if(k==SCENE_GEOMETRY || k==SCENE_MIXED) {gl.glEnable(GL_DEPTH_TEST);gl.glDepthFunc(GL_LEQUAL);}
    }
    int iterations=k<=EMPTY_DRAW?calls:draws;
    for(int i=0;i<iterations;++i) {
        float color[4]={(64+((i+batch)%2)*64)/255.0f,0.5f,0.75f,1};
        const float white[4]={1,1,1,1};
        switch(k) {
        case API_BIND:
            gl.glUseProgram(s->prog[0]); gl.glBindVertexArray(s->vao);
            gl.glBindBuffer(GL_ARRAY_BUFFER,s->vertex); break;
        case API_STATE: gl.glEnable(GL_DEPTH_TEST); gl.glDisable(GL_DEPTH_TEST); break;
        case API_UNIFORM:
            gl.glUniform4f(s->tint[0],color[0],color[1],color[2],1);
            gl.glUniformMatrix4fv(s->matrix[0],1,GL_FALSE,identity); break;
        case API_QUERY: {
            /* GL_VIEWPORT returns FOUR GLint values. */
            GLint viewport[4]; gl.glGetIntegerv(GL_VIEWPORT,viewport);
            if(gl.glGetError()!=GL_NO_ERROR || viewport[0]!=0 || viewport[1]!=0 ||
               viewport[2]!=size || viewport[3]!=size) s->query_failed=1;
            break;
        }
        case EMPTY_DRAW: gl.glDrawArrays(GL_TRIANGLES,0,0); break;
        case ARRAYS: gl.glDrawArrays(GL_TRIANGLES,mesh_vertices,mesh_vertices); break;
        case INDEXED: draw_indexed(); break;
        case INSTANCED:
            gl.glDrawElementsInstancedBaseVertex(GL_TRIANGLES,mesh_vertices,GL_UNSIGNED_INT,(void *)((size_t)mesh_vertices*sizeof(GLuint)),4,mesh_vertices); break;
        case MULTI: {
            const GLsizei counts[MULTI_COUNT]={mesh_vertices,mesh_vertices,mesh_vertices,mesh_vertices};
            const void *offsets[MULTI_COUNT]={(void *)((size_t)mesh_vertices*sizeof(GLuint)),(void *)((size_t)mesh_vertices*sizeof(GLuint)),
                                             (void *)((size_t)mesh_vertices*sizeof(GLuint)),(void *)((size_t)mesh_vertices*sizeof(GLuint))};
            const GLint bases[MULTI_COUNT]={2*mesh_vertices,3*mesh_vertices,4*mesh_vertices,5*mesh_vertices};
            gl.glMultiDrawElementsBaseVertex(GL_TRIANGLES,counts,GL_UNSIGNED_INT,offsets,MULTI_COUNT,bases); break;
        }
        case DRAW_FLUSH: draw_indexed(); gl.glFlush(); break;
        case PIPELINE:
            s->output=i&1; gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[s->output]);
            bind_program(s,i&1); tint(s,i&1,color[0],color[1],color[2]); draw_indexed();
            if(i&1) s->expected[1]*=0.5f;
            break;
        case UNIFORM_SAME: case UNIFORM_CHANGE:
            if(k==UNIFORM_SAME) color[0]=64/255.0f;
            tint(s,0,color[0],color[1],color[2]);
            gl.glUniformMatrix4fv(s->matrix[0],1,GL_FALSE,identity); draw_indexed(); break;
        case RES_SAME: case RES_CHANGE: {
            int offset=k==RES_CHANGE?(i+batch)%8:0;
            bind_resources(s,offset); draw_indexed(); expected_sample(s,offset,white); break;
        }
        case UBO_RANGE: case UBO_UPDATE: case MAP_RANGE:
        case PERSISTENT: case PERSISTENT_COHERENT: case PERSISTENT_DSA: case BUFFER_COPY: {
            size_t offset=s->stride*i;
            const float *value=k==UBO_RANGE?white:color;
            if(k==UBO_UPDATE) gl.glBufferSubData(GL_UNIFORM_BUFFER,offset,16,value);
            if(k==MAP_RANGE) {
                void *ptr=gl.glMapBufferRange(GL_UNIFORM_BUFFER,offset,16,GL_MAP_WRITE_BIT|GL_MAP_INVALIDATE_RANGE_BIT);
                if(!ptr) die("map range returned NULL");
                memcpy(ptr,value,16);
                if(!gl.glUnmapBuffer(GL_UNIFORM_BUFFER)) die("unmap reported corrupt data");
            }
            if(is_persistent(k)) {
                memcpy(s->mapped[s->slot]+offset,value,16);
                if(k==PERSISTENT) gl.glFlushMappedBufferRange(GL_UNIFORM_BUFFER,offset,16);
                if(k==PERSISTENT_DSA) gl.glFlushMappedNamedBufferRange(s->ubo[s->slot],offset,16);
            }
            if(k==BUFFER_COPY) {
                gl.glBindBuffer(GL_COPY_READ_BUFFER,s->staging);
                gl.glBufferSubData(GL_COPY_READ_BUFFER,0,16,value);
                gl.glBindBuffer(GL_COPY_WRITE_BUFFER,s->ubo[s->slot]);
                gl.glCopyBufferSubData(GL_COPY_READ_BUFFER,GL_COPY_WRITE_BUFFER,0,offset,16);
            }
            gl.glBindBufferRange(GL_UNIFORM_BUFFER,0,s->ubo[s->slot],offset,16);
            draw_indexed(); expected_sample(s,0,value); break;
        }
        case TEXTURE_UPLOAD:
            gl.glBindTexture(GL_TEXTURE_2D,s->upload_texture);
            /* Change bytes each operation, not just re-upload identical data. */
            s->upload_data[0]=(unsigned char)(i+batch);
            gl.glTexSubImage2D(GL_TEXTURE_2D,0,0,0,1024,1024,GL_RGBA,GL_UNSIGNED_BYTE,s->upload_data); break;
        case BUFFER_UPLOAD:
            gl.glBindBuffer(GL_ARRAY_BUFFER,s->upload_buffer);
            s->upload_data[0]=(unsigned char)(i+batch);
            gl.glBufferSubData(GL_ARRAY_BUFFER,0,1024*1024,s->upload_data); break;
        case TEXEL_SMALL: case TEXEL_LARGE: {
            int index=(int)(((uint64_t)batch*131+(uint64_t)i*(s->table_size/draws+1))%(unsigned)s->table_size);
            gl.glBindTexture(GL_TEXTURE_BUFFER,s->table_texture); gl.glUniform1i(s->table_index,index);
            draw_indexed(); s->expected[0]=(32+index%192)/255.0f;
            s->expected[1]=0.5f; s->expected[2]=0.75f; s->expected[3]=1; break;
        }
        case COLOR_REUSE: case COLOR_WRITE: case COLOR_MASKED: case CLEAR_MASKED:
        case DEPTH_WRITE: case COLOR_BLIT: case DEPTH_BLIT:
        case MRT_WRITE: case MIP_WRITE: {
            int depth=k==DEPTH_WRITE || k==DEPTH_BLIT;
            if(k!=COLOR_REUSE) {
                gl.glActiveTexture(GL_TEXTURE0); gl.glBindTexture(GL_TEXTURE_2D,0);
                gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[0]);
                if(k==CLEAR_MASKED) {
                    gl.glColorMask(GL_FALSE,GL_FALSE,GL_FALSE,GL_FALSE);
                    gl.glDepthMask(GL_FALSE);
                    gl.glClearColor(0.9f,0.1f,0.2f,1.0f);
                    gl.glClear(GL_COLOR_BUFFER_BIT|GL_DEPTH_BUFFER_BIT);
                    gl.glColorMask(GL_TRUE,GL_TRUE,GL_TRUE,GL_TRUE);
                    gl.glDepthMask(GL_TRUE);
                } else {
                    bind_program(s,2);
                    if(k==COLOR_MASKED) {
                        tint(s,2,0.9f,0.1f,0.2f);
                        gl.glColorMask(GL_FALSE,GL_FALSE,GL_FALSE,GL_FALSE);
                        draw_indexed();
                        gl.glColorMask(GL_TRUE,GL_TRUE,GL_TRUE,GL_TRUE);
                    } else {
                        tint(s,2,color[0],color[1],color[2]);
                    }
                    if(depth) {
                        float matrix[16]; memcpy(matrix,identity,sizeof(matrix));
                        matrix[14]=((i+batch)%2)?0.5f:-0.5f;
                        gl.glUniformMatrix4fv(s->matrix[2],1,GL_FALSE,matrix);
                        gl.glEnable(GL_DEPTH_TEST);gl.glDepthFunc(GL_ALWAYS);
                    }
                    if(k!=COLOR_MASKED) draw_indexed();
                }
                gl.glDisable(GL_DEPTH_TEST);
            }
            int source=0;
            if(k==COLOR_BLIT || k==DEPTH_BLIT) {
                gl.glBindFramebuffer(GL_READ_FRAMEBUFFER,s->fbo[0]);
                gl.glBindFramebuffer(GL_DRAW_FRAMEBUFFER,s->fbo[1]);
                gl.glBlitFramebuffer(0,0,size,size,0,0,size,size,depth?GL_DEPTH_BUFFER_BIT:GL_COLOR_BUFFER_BIT,GL_NEAREST);
                source=1;
            }
            gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[2]); bind_program(s,0);
            gl.glActiveTexture(GL_TEXTURE0);
            gl.glBindTexture(GL_TEXTURE_2D,depth?s->depth[source]:s->color[source]);
            if(k==MIP_WRITE) gl.glGenerateMipmap(GL_TEXTURE_2D);
            if(k==MRT_WRITE) {
                gl.glActiveTexture(GL_TEXTURE1); gl.glBindTexture(GL_TEXTURE_2D,s->color[1]);
            }
            draw_indexed();
            if(k==MRT_WRITE) {
                s->expected[0]=(color[0]+color[2])*0.5f;
                s->expected[1]=(color[1]+color[0])*0.5f;
                s->expected[2]=(color[2]+color[1])*0.5f;
            }
            if(depth) s->expected[0]=s->expected[1]=s->expected[2]=((i+batch)%2)?0.75f:0.25f;
            if(k==COLOR_REUSE || k==COLOR_MASKED || k==CLEAR_MASKED) {
                s->expected[0]=0.25f;s->expected[1]=0.5f;s->expected[2]=0.75f;
            }
            s->expected[3]=1; break;
        }
        case COMPUTE_DRAW:
            gl.glUseProgram(s->prog[1]); gl.glUniform4f(s->tint[1],color[0],color[1],color[2],1);
            gl.glDispatchCompute(1,1,1); gl.glMemoryBarrier(GL_SHADER_STORAGE_BARRIER_BIT);
            bind_program(s,0); draw_indexed(); memcpy(s->expected,color,sizeof(color)); break;
        case SCENE_CPU: case SCENE_GEOMETRY: case SCENE_FILL: case SCENE_MIXED: {
            int tile=i%(tiles*tiles);
            int material=(int)(((unsigned)i+batch)%8);
            float matrix[16]; memcpy(matrix,identity,sizeof(matrix));
            matrix[0]=matrix[5]=1.0f/tiles;
            matrix[12]=2.0f*((tile%tiles)+0.5f)/tiles-1;
            matrix[13]=2.0f*((tile/tiles)+0.5f)/tiles-1;
            /* Each layer moves closer, so every depth-tested layer passes;
             * Z relief does not shrink XY coverage or clip any geometry. */
            if(k==SCENE_GEOMETRY || k==SCENE_MIXED)
                matrix[14]=0.4f-0.8f*(i/(tiles*tiles))/(float)((draws+tiles*tiles-1)/(tiles*tiles));
            gl.glUniformMatrix4fv(s->matrix[0],1,GL_FALSE,matrix);
            gl.glUniform4f(s->scene_params,tile%tiles,tile/tiles,material/7.0f,(batch%1024)*0.03125f);
            bind_resources(s,material); draw_indexed(); break;
        }
        case MIXED: case PRESENT: {
            /* Indexed, sampled geometry -> color/depth sample -> blended overlay. */
            gl.glActiveTexture(GL_TEXTURE0); gl.glBindTexture(GL_TEXTURE_2D,0);
            gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[0]); bind_program(s,2);
            gl.glEnable(GL_DEPTH_TEST); gl.glDepthFunc(GL_ALWAYS);
            float matrix[16]; memcpy(matrix,identity,sizeof(matrix));
            matrix[14]=((i+batch)%2)?0.5f:-0.5f;
            gl.glUniformMatrix4fv(s->matrix[2],1,GL_FALSE,matrix);
            tint(s,2,color[0],color[1],color[2]); draw_indexed(); gl.glDisable(GL_DEPTH_TEST);
            gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[2]); bind_program(s,0);
            bind_resources(s,(i+batch)%8);
            gl.glActiveTexture(GL_TEXTURE0); gl.glBindTexture(GL_TEXTURE_2D,s->color[0]);
            gl.glActiveTexture(GL_TEXTURE1); gl.glBindTexture(GL_TEXTURE_2D,s->depth[0]);
            gl.glUniform4f(s->tint[0],1,1,1,1);
            draw_indexed();
            float sum[3]={color[0]+(((i+batch)%2)?0.75f:0.25f),color[1],color[2]};
            for(int j=2;j<4;++j) {
                sum[0]+=(32+24*(((i+batch)%8+j)%8))/255.0f;
                sum[1]+=160/255.0f; sum[2]+=96/255.0f;
            }
            for(int j=0;j<3;++j) s->expected[j]=sum[j]*0.25f;
            s->expected[3]=1;
            /* GL depth sampler noncomparison returns (d,0,0,1). */
            gl.glEnable(GL_BLEND); gl.glBlendFunc(GL_SRC_ALPHA,GL_ONE_MINUS_SRC_ALPHA);
            bind_program(s,2); gl.glUniform4f(s->tint[2],0.25f,0.5f,0.75f,0.5f); draw_indexed();
            gl.glDisable(GL_BLEND);
            s->expected[0]=0.25f*0.5f+s->expected[0]*0.5f;
            s->expected[1]=0.5f*0.5f+s->expected[1]*0.5f;
            s->expected[2]=0.75f*0.5f+s->expected[2]*0.5f;
            s->expected[3]=0.75f;
            break;
        }
        }
    }
    if(is_scene(k)) {
        gl.glDisable(GL_DEPTH_TEST); gl.glDisable(GL_BLEND);
        if(k==SCENE_MIXED) {
            int source=0;
            for(int pass=1;pass<passes;++pass) {
                int dest=source==0?2:0;
                gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[dest]); bind_program(s,2);
                gl.glActiveTexture(GL_TEXTURE0); gl.glBindSampler(0,s->samplers[0]);
                gl.glBindTexture(GL_TEXTURE_2D,s->color[source]); draw_fullscreen(); source=dest;
            }
            s->output=source;
        }
    }
    if(is_persistent(k)) {
        s->fence[s->slot]=gl.glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE,0);
        if(!s->fence[s->slot]) die("failed to create mapped ring fence");
    }
    if(is_persistent(k) || k==UBO_UPDATE || k==MAP_RANGE || k==BUFFER_COPY)
        s->slot=(s->slot+1)%RING;
    if(k==PRESENT) {
        gl.glBindFramebuffer(GL_READ_FRAMEBUFFER,s->fbo[2]);
        gl.glBindFramebuffer(GL_DRAW_FRAMEBUFFER,0);
        int w,h; glfwGetFramebufferSize(window,&w,&h);
        gl.glBlitFramebuffer(0,0,size,size,0,0,w,h,GL_COLOR_BUFFER_BIT,GL_NEAREST);
        glfwSwapBuffers(window);
    }
}

static int validate(Scene *s, const char *name)
{
    /* Validate changing values on two successive batches outside all timings. */
    for(unsigned batch=0;batch<2;++batch) {
        gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[2]); gl.glClearColor(0,0,0,0); gl.glClear(GL_COLOR_BUFFER_BIT);
        workload(s,batch); gl.glFinish();
        if(!check_errors(name)) return 0;
        if(s->query_failed) {fprintf(stderr,"FAIL: %s viewport/error query\n",name);return 0;}
        if(s->kind<=EMPTY_DRAW) continue;
        if(s->kind==BUFFER_UPLOAD) {
            gl.glBindBuffer(GL_ARRAY_BUFFER,s->upload_buffer);
            unsigned char *ptr=gl.glMapBufferRange(GL_ARRAY_BUFFER,0,16,GL_MAP_READ_BIT);
            if(!ptr) return 0;
            int ok=ptr[0]==s->upload_data[0] && ptr[15]==73;
            if(!gl.glUnmapBuffer(GL_ARRAY_BUFFER) || !ok) {fprintf(stderr,"FAIL: %s buffer contents\n",name);return 0;}
            continue;
        }
        if(s->kind==TEXTURE_UPLOAD) {
            unsigned char *readback=allocate(4*1024*1024);
            gl.glActiveTexture(GL_TEXTURE0); gl.glBindTexture(GL_TEXTURE_2D,s->upload_texture);
            gl.glGetTexImage(GL_TEXTURE_2D,0,GL_RGBA,GL_UNSIGNED_BYTE,readback);
            int equal=memcmp(readback,s->upload_data,4*1024*1024)==0;
            free(readback);
            if(!equal) {fprintf(stderr,"FAIL: %s uploaded bytes\n",name);return 0;}
            gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[2]); bind_program(s,2);
            gl.glActiveTexture(GL_TEXTURE0); gl.glBindTexture(GL_TEXTURE_2D,s->upload_texture);
            draw_indexed();
            s->expected[0]=s->expected[1]=s->expected[2]=73/255.0f; s->expected[3]=1;
        }
        if(s->kind==MIP_WRITE) {
            int edge=size>>2;
            unsigned char *mip=allocate((size_t)edge*edge*4);
            gl.glActiveTexture(GL_TEXTURE0); gl.glBindTexture(GL_TEXTURE_2D,s->color[0]);
            gl.glGetTexImage(GL_TEXTURE_2D,2,GL_RGBA,GL_UNSIGNED_BYTE,mip);
            int equal=1;
            for(int c=0;c<4;++c)
                if(abs((int)mip[c]-(int)lroundf(s->expected[c]*255))>3) equal=0;
            free(mip);
            if(!equal) {fprintf(stderr,"FAIL: %s generated mip readback\n",name);return 0;}
        }
        gl.glBindFramebuffer(GL_FRAMEBUFFER,s->fbo[s->output]);
        int probes=is_scene(s->kind)?8:(s->kind==MULTI || s->kind==INSTANCED)?4:1;
        for(int probe=0;probe<probes;++probe) {
            if(is_scene(s->kind)) expected_scene(s,batch,probe);
            unsigned char pixel[4]={0};
            int x=is_scene(s->kind)?s->probe_x:probes==1?size/2:((probe&1)?size*3/4:size/4);
            int y=is_scene(s->kind)?s->probe_y:probes==1?size/2:((probe&2)?size*3/4:size/4);
            gl.glReadPixels(x,y,1,1,GL_RGBA,GL_UNSIGNED_BYTE,pixel);
            for(int j=0;j<4;++j) {
                int expected=(int)lroundf(s->expected[j]*255);
                if(abs((int)pixel[j]-expected)>3) {
                    fprintf(stderr,"FAIL: %s batch=%u probe=(%d,%d) pixel=(%u,%u,%u,%u) expected=(%.0f,%.0f,%.0f,%.0f)\n",
                        name,batch,x,y,pixel[0],pixel[1],pixel[2],pixel[3],s->expected[0]*255,
                        s->expected[1]*255,s->expected[2]*255,s->expected[3]*255);
                    return 0;
                }
            }
        }
        if(!check_errors(name)) return 0;
    }
    return 1;
}
static void cleanup(Scene *s)
{
    gl.glFinish();
    for(int j=0;j<RING;++j) {
        wait_slot(s,j);
        if(s->mapped[j]) {
            if(s->kind==PERSISTENT_DSA) gl.glUnmapNamedBuffer(s->ubo[j]);
            else {gl.glBindBuffer(GL_UNIFORM_BUFFER,s->ubo[j]);gl.glUnmapBuffer(GL_UNIFORM_BUFFER);}
        }
    }
    gl.glUseProgram(0); gl.glBindVertexArray(0); gl.glBindFramebuffer(GL_FRAMEBUFFER,0);
    for(int j=0;j<4;++j) {gl.glActiveTexture(GL_TEXTURE0+j);gl.glBindSampler(j,0);gl.glBindTexture(GL_TEXTURE_2D,0);}
    gl.glActiveTexture(GL_TEXTURE0); gl.glBindTexture(GL_TEXTURE_BUFFER,0);
    gl.glBindBufferBase(GL_UNIFORM_BUFFER,0,0);
    if(has_compute) gl.glBindBufferBase(GL_SHADER_STORAGE_BUFFER,0,0);
    gl.glDeleteVertexArrays(1,&s->vao); gl.glDeleteBuffers(1,&s->vertex); gl.glDeleteBuffers(1,&s->index);
    for(int p=0;p<3;++p) if(s->prog[p]) gl.glDeleteProgram(s->prog[p]);
    gl.glDeleteBuffers(RING,s->ubo); gl.glDeleteBuffers(1,&s->staging); gl.glDeleteBuffers(1,&s->table);
    gl.glDeleteBuffers(1,&s->upload_buffer);
    gl.glDeleteFramebuffers(3,s->fbo); gl.glDeleteTextures(3,s->color); gl.glDeleteTextures(3,s->depth);
    gl.glDeleteTextures(8,s->textures); gl.glDeleteTextures(1,&s->table_texture); gl.glDeleteTextures(1,&s->upload_texture);
    gl.glDeleteSamplers(2,s->samplers); free(s->upload_data);
}
static int compare_double(const void *a,const void *b)
{
    double x=*(const double *)a,y=*(const double *)b;
    return (x>y)-(x<y);
}
static void poll_events(void)
{
    glfwPollEvents();
    if(glfwWindowShouldClose(window)) {
        fprintf(stderr,"Benchmark cancelled.\n"); gl.glFinish();
        glfwDestroyWindow(window); glfwTerminate(); exit(130);
    }
}
static void preview(Scene *s, const char *name, const char *stage)
{
    if(!visible) return;
    char title[256]; snprintf(title,sizeof(title),"GL benchmark | %s | %s",name,stage);
    glfwSetWindowTitle(window,title);
    gl.glBindFramebuffer(GL_DRAW_FRAMEBUFFER,0);
    if(s->kind<=EMPTY_DRAW || s->kind==BUFFER_UPLOAD) {
        gl.glClearColor(0.08f,0.08f,0.08f,1); gl.glClear(GL_COLOR_BUFFER_BIT);
    } else {
        gl.glBindFramebuffer(GL_READ_FRAMEBUFFER,s->fbo[s->output]);
        int w,h; glfwGetFramebufferSize(window,&w,&h);
        gl.glBlitFramebuffer(0,0,size,size,0,0,w,h,GL_COLOR_BUFFER_BIT,GL_NEAREST);
    }
    glfwSwapBuffers(window); gl.glFinish(); poll_events();
}
typedef struct {uint64_t submit_ns, completed_ns;} ChunkTime;
static ChunkTime run_chunk(Scene *s, unsigned *batch, int count)
{
    uint64_t begin=now_ns();
    for(int b=0;b<count;++b) {workload(s,(*batch)++);gl.glFlush();}
    uint64_t submitted=now_ns(); gl.glFinish(); uint64_t end=now_ns();
    return (ChunkTime){submitted-begin,end-begin};
}
static void run_case(const Case *c)
{
    Kind k=c->kind;
    if((is_persistent(k)&&!has_storage) || (k==PERSISTENT_DSA&&!has_dsa) || (k==COMPUTE_DRAW&&!has_compute)) {
        printf("SKIP %-23s unsupported capability\n",c->name); ++skipped; return;
    }
    fprintf(stderr,"Running %s: warmup >= %.2fs, measure >= %.2fs ...\n",c->name,warmup_seconds,measure_seconds);
    Scene s; setup(&s,k);
    if(!check_errors(c->name) || !validate(&s,c->name)) {++failures;cleanup(&s);return;}
    preview(&s,c->name,"warmup");
    unsigned batch=2;
    uint64_t warm_start=now_ns();
    do {run_chunk(&s,&batch,warmup);poll_events();}
    while((now_ns()-warm_start)/1e9<warmup_seconds);
    double warmed=(now_ns()-warm_start)/1e9;
    preview(&s,c->name,"measuring");
    double *submit=allocate(samples*sizeof(double)), *complete=allocate(samples*sizeof(double));
    double wall_sum=0, total_operations=0;
    uint64_t total_chunks=0, minimum_ns=(uint64_t)ceil(measure_seconds*1e9/samples);
    double operations=(double)(is_scene(k)?1:k<=EMPTY_DRAW?calls:draws)*batches*(k==MULTI?MULTI_COUNT:1);
    for(int sample=0;sample<samples;++sample) {
        poll_events(); gl.glFinish();
        uint64_t submit_ns=0, completed_ns=0, chunks=0;
        do {
            ChunkTime t=run_chunk(&s,&batch,batches);
            submit_ns+=t.submit_ns; completed_ns+=t.completed_ns; ++chunks;
            poll_events();
        } while(completed_ns<minimum_ns);
        double ops=operations*chunks;
        submit[sample]=submit_ns/1000.0/ops; complete[sample]=completed_ns/1000.0/ops;
        wall_sum+=completed_ns/1e9; total_operations+=ops; total_chunks+=chunks;
        char stage[64]; snprintf(stage,sizeof(stage),"sample %d/%d",sample+1,samples);
        preview(&s,c->name,stage);
    }
    int ok=check_errors(c->name);
    if(ok) ok=validate(&s,c->name);
    GLuint64 span_ns=0;
    int measured_span=ok && query_span && k>EMPTY_DRAW && k!=PRESENT;
    if(measured_span) {
        GLuint q; gl.glGenQueries(1,&q); gl.glFinish();
        gl.glBeginQuery(GL_TIME_ELAPSED,q); workload(&s,batch++); gl.glEndQuery(GL_TIME_ELAPSED);
        gl.glGetQueryObjectui64v(q,GL_QUERY_RESULT,&span_ns); gl.glDeleteQueries(1,&q);
        if(!check_errors("query span")) ok=0;
    }
    preview(&s,c->name,ok?"PASS":"FAIL"); cleanup(&s);
    if(!check_errors("cleanup")) ok=0;
    if(ok) {
        qsort(submit,samples,sizeof(double),compare_double); qsort(complete,samples,sizeof(double),compare_double);
        int p95=(int)ceil(samples*0.95)-1;
        double sm=(submit[(samples-1)/2]+submit[samples/2])*0.5;
        double cm=(complete[(samples-1)/2]+complete[samples/2])*0.5;
        printf("PASS %-23s submit_us/%s=%.3f completed_us/%s=%.3f sample_p95=%.3f throughput=%.1f ops/s\n",
            c->name,c->unit,sm,c->unit,cm,complete[p95],total_operations/wall_sum);
        printf("     warmup_s=%.3f measured_s=%.3f chunks=%llu operations=%.0f\n",warmed,wall_sum,
            (unsigned long long)total_chunks,total_operations);
        if(k==TEXTURE_UPLOAD || k==BUFFER_UPLOAD)
            printf("     completed_MiB/s=%.1f\n",total_operations*(k==TEXTURE_UPLOAD?4:1)/wall_sum);
        if(measured_span) printf("     serialized_query_span_ms=%.3f (backend query interval; includes synchronization effects)\n",span_ns/1e6);
        ++passed;
    } else ++failures;
    free(submit); free(complete);
}
static void run_configured_case(const Case *c)
{
    int saved[]={size,draws,mesh_grid,texture_size,taps,tiles,passes};
    if(is_scene(c->kind) && !quick) {
        int cpu=c->kind==SCENE_CPU, geom=c->kind==SCENE_GEOMETRY, fill=c->kind==SCENE_FILL;
        if(!size_set) size=cpu?512:1024;
        if(!draws_set) draws=cpu?4096:geom?256:fill?16:1024;
        if(!grid_set) mesh_grid=geom?32:(!cpu&&!fill)?8:1;
        if(!texture_set) texture_size=(cpu||geom)?512:1024;
        if(!taps_set) taps=fill?8:(!cpu&&!geom)?4:1;
        if(!tiles_set) tiles=cpu?32:fill?1:16;
        if(!passes_set) passes=c->kind==SCENE_MIXED?4:1;
    }
    if(is_scene(c->kind) && tiles>size/4) die("--tiles must leave at least 4 pixels per tile");
    int reads=is_scene(c->kind)?4*taps:uses_samples(c->kind)?4:
        c->kind==MRT_WRITE?2:postprocess(c->kind)||c->kind==TEXEL_SMALL||c->kind==TEXEL_LARGE?1:0;
    printf("CASE %s target=%dx%d draws/batch=%d triangles/draw=%d texture=%dx%d sampler_reads/fragment=%d tiles=%dx%d passes=%d\n",
        c->name,size,size,draws,2*mesh_grid*mesh_grid,texture_size,texture_size,reads,
        tiles,tiles,c->kind==SCENE_MIXED?passes:1);
    if(is_scene(c->kind)) {
        int post_draws=c->kind==SCENE_MIXED?passes-1:0;
        unsigned long long triangles=(unsigned long long)draws*2*mesh_grid*mesh_grid;
        double fragments=(double)draws*size*size/(tiles*tiles);
        printf("     frame_geometry_draws=%d frame_triangles=%llu material_textures=8 post_draws=%d\n",
            draws,triangles,post_draws);
        printf("     frame_total_draws=%d frame_total_triangles=%llu nominal_main_coverage=%.3fx "
               "nominal_texture_reads/frame=%.0f post_reads/fragment=%d validation_probes=8\n",
            draws+post_draws,triangles+2*post_draws,(double)draws/(tiles*tiles),
            fragments*4*taps+(double)post_draws*size*size,post_draws?1:0);
    }
    fflush(stdout); run_case(c);
    size=saved[0];draws=saved[1];mesh_grid=saved[2];texture_size=saved[3];taps=saved[4];tiles=saved[5];passes=saved[6];
}
static void usage(const char *name)
{
    printf("Usage: %s [--list] [--case NAME] [--quick] [--draws N] [--size N]\n"
           "       [--samples N] [--batches N] [--warmup N] [--calls N] [--query-span]\n"
           "       [--seconds N] [--warmup-seconds N] [--visible]\n"
           "       [--mesh-grid N] [--texture-size N] [--taps N] [--tiles N] [--passes N]\n"
           "Defaults: warmup >= 3s, measure >= 10s PER CASE; scene cases have larger presets.\n"
           "--quick: tiny workloads, no minimum duration. --visible previews outside timing.\n"
           "submit: CPU wall time through batch flushes, including backpressure.\n"
           "completed: same work plus final GPU drain; neither is pure GPU time.\n"
           "query-span is optional, serialized, excluded from throughput timings.\n",name);
}
static int number(const char *value,int maximum)
{
    char *end; errno=0; long n=strtol(value,&end,10);
    if(errno || !*value || *end || n<1 || n>maximum) die("invalid numeric option");
    return (int)n;
}
static double duration(const char *value)
{
    char *end; errno=0; double n=strtod(value,&end);
    if(errno || !*value || *end || !isfinite(n) || n<0 || n>3600) die("invalid duration (0..3600 seconds)");
    return n;
}
static void glfw_error(int code,const char *message)
{
    fprintf(stderr,"GLFW %d: %s\n",code,message);
}
int main(int argc,char **argv)
{
    int list=0;
    for(int i=1;i<argc;++i) {
        const char *arg=argv[i];
        if(!strcmp(arg,"--help") || !strcmp(arg,"-h")) {usage(argv[0]);return 0;}
        if(!strcmp(arg,"--list")) {list=1;continue;}
        if(!strcmp(arg,"--visible")) {visible=1;continue;}
        if(!strcmp(arg,"--query-span")) {query_span=1;continue;}
        if(!strcmp(arg,"--quick")) {quick=1;draws=8;calls=1000;size=64;samples=3;batches=2;warmup=2;warmup_seconds=measure_seconds=0;mesh_grid=1;taps=1;texture_size=32;tiles=2;passes=2;continue;}
        if(i+1>=argc) die("missing option value");
        const char *value=argv[++i];
        if(!strcmp(arg,"--case")) selected=value;
        else if(!strcmp(arg,"--draws")) {draws=number(value,100000);draws_set=1;}
        else if(!strcmp(arg,"--calls")) calls=number(value,10000000);
        else if(!strcmp(arg,"--size")) {size=number(value,4096);size_set=1;}
        else if(!strcmp(arg,"--seconds")) measure_seconds=duration(value);
        else if(!strcmp(arg,"--warmup-seconds")) warmup_seconds=duration(value);
        else if(!strcmp(arg,"--mesh-grid")) {mesh_grid=number(value,128);grid_set=1;}
        else if(!strcmp(arg,"--texture-size")) {texture_size=number(value,4096);texture_set=1;}
        else if(!strcmp(arg,"--taps")) {taps=number(value,64);taps_set=1;}
        else if(!strcmp(arg,"--tiles")) {tiles=number(value,128);tiles_set=1;}
        else if(!strcmp(arg,"--passes")) {passes=number(value,32);passes_set=1;}
        else if(!strcmp(arg,"--samples")) samples=number(value,1000);
        else if(!strcmp(arg,"--batches")) batches=number(value,10000);
        else if(!strcmp(arg,"--warmup")) warmup=number(value,10000);
        else die("unknown option");
    }
    if(size<4) die("--size must be at least 4");
    int found=!selected;
    for(size_t i=0;i<CASE_COUNT;++i) {
        if(selected && !strcmp(selected,cases[i].name)) found=1;
        if(list) printf("%-23s %s\n",cases[i].name,cases[i].unit);
    }
    if(!found) die("unknown case; use --list");
    if(list) return 0;
    mach_timebase_info(&timebase);
    glfwSetErrorCallback(glfw_error);
    if(!glfwInit()) return 1;
    glfwWindowHint(GLFW_VISIBLE,visible?GLFW_TRUE:GLFW_FALSE);
    /* Apple system GL maxes out at 4.1; optional 4.3+ cases are explicit skips. */
    glfwWindowHint(GLFW_CONTEXT_VERSION_MAJOR,4); glfwWindowHint(GLFW_CONTEXT_VERSION_MINOR,1);
    glfwWindowHint(GLFW_OPENGL_PROFILE,GLFW_OPENGL_CORE_PROFILE);
    glfwWindowHint(GLFW_OPENGL_FORWARD_COMPAT,GLFW_TRUE);
    int window_size=visible && size<640?640:size;
    window=glfwCreateWindow(window_size,window_size,"GL workload benchmark",NULL,NULL);
    if(!window) {glfwTerminate();return 1;}
    glfwMakeContextCurrent(window); glfwSwapInterval(0);
    if(!load_gl()) {glfwDestroyWindow(window);glfwTerminate();return 1;}
#ifdef __MGL_BENCHMARK_SYSTEM_GL__
    printf("Backend: System Apple OpenGL\n");
#else
    printf("Backend: MGL\n");
#endif
    printf("Renderer: %s\nVersion: %s\n",gl.glGetString(GL_RENDERER),gl.glGetString(GL_VERSION));
    printf("draws=%d calls=%d size=%d samples=%d batches=%d warmup_batches=%d storage=%d dsa=%d compute=%d\n",
        draws,calls,size,samples,batches,warmup,has_storage,has_dsa,has_compute);
#ifndef __MGL_BENCHMARK_SYSTEM_GL__
    const char *flags[]={"MGL_RESOURCE_BINDING_PLAN","MGL_PACKED_UNIFORM_REUSE",
        "MGL_NATIVE_DEPTH_SAMPLING","MGL_ARGUMENT_BUFFERS","MGL_PARALLEL_ENCODE",
        "MGL_SPARSE_VERTEX_SIGNATURE","MGL_EARLY_SAMPLE_PREFLIGHT","MGL_EARLY_PIPELINE_CACHE",
        "MGL_REUSE_PIPELINE_DESCRIPTORS",
        "MGL_GPU_PROFILE","MGL_TRACE_LOG","MGL_PERF_SUMMARY",NULL};
    for(int i=0;flags[i];++i)
        printf("%s=%s\n",flags[i],getenv(flags[i])?getenv(flags[i]):"<unset; renderer default>");
#endif
    printf("minimum_warmup_s=%.3f minimum_measure_s=%.3f visible=%d\n",warmup_seconds,measure_seconds,visible);
    printf("submit includes flush/backpressure; completed includes final GPU drain.\n"
           "sample_p95 is across sample averages, not per-frame latency.\n");
    fflush(stdout);
    for(size_t i=0;i<CASE_COUNT;++i)
        if(!selected || !strcmp(selected,cases[i].name)) {run_configured_case(&cases[i]);fflush(stdout);}
    printf("Results: %d passed, %d failed, %d skipped\n",passed,failures,skipped);
    glfwDestroyWindow(window); glfwTerminate();
    return failures?1:0;
}
