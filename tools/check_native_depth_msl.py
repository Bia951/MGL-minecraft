#!/usr/bin/env python3
"""Offline compiler/ABI checks. No GL API/context/device/window/game is used.
The temporary C adapter only constructs compiler input records and invokes the
same reflection/compatibility passes as link, then the private variant compiler.
"""
import os
import pathlib
import subprocess
import tempfile
ROOT = pathlib.Path(__file__).resolve().parents[1]
HARNESS = r'''
#include "glm_context.h"
#include "mgl_spirv_compile.h"
#include "mgl_vertex_attrib_query.h"
#include "resource_limits_c.h"
#include <stdlib.h>
#include <string.h>
static void *read_file(const char *path, size_t *n) {
    FILE *f = fopen(path, "rb"); if (!f) return NULL;
    fseek(f, 0, SEEK_END); *n = ftell(f); rewind(f);
    void *p = calloc(1, *n + 1); if (p) fread(p, 1, *n, f);
    fclose(f); return p;
}
static int vertex_main(int argc, char **argv) {
    if (argc != 6) return 20;
    size_t source_size, bytes;
    char *source = read_file(argv[2], &source_size);
    glslang_input_t input = {0};
    input.language = GLSLANG_SOURCE_GLSL;
    input.stage = GLSLANG_STAGE_VERTEX;
    input.client = GLSLANG_CLIENT_OPENGL;
    input.client_version = GLSLANG_TARGET_OPENGL_450;
    input.target_language = GLSLANG_TARGET_SPV;
    input.target_language_version = GLSLANG_TARGET_SPV_1_0;
    input.code = source;
    input.default_version = 450;
    input.default_profile = GLSLANG_CORE_PROFILE;
    input.messages = GLSLANG_MSG_DEFAULT_BIT;
    input.resource = glslang_default_resource();
    glslang_initialize_process();
    glslang_shader_t *compiled = glslang_shader_create(&input);
    if (!compiled || !glslang_shader_preprocess(compiled, &input)) return 21;
    GLMContext ctx = calloc(1, sizeof(*ctx));
    Program *p = calloc(1, sizeof(*p));
    Shader *s = calloc(1, sizeof(*s));
    if (!ctx || !p || !s) return 22;
    ctx->state.program = p;
    p->name = 1; s->name = 1; s->glm_type = _VERTEX_SHADER;
    s->src = source; s->src_len = source_size; s->compiled_glsl_shader = compiled;
    p->shader_slots[_VERTEX_SHADER] = s;
    p->attached_shader_mask = 1u << _VERTEX_SHADER;
    p->spirv[_VERTEX_SHADER].ir = read_file(argv[3], &bytes);
    p->spirv[_VERTEX_SHADER].size = bytes / 4;
    char *bindings = strdup(argv[5]);
    for (char *entry = strtok(bindings, ","); entry; entry = strtok(NULL, ",")) {
        char *eq = strchr(entry, '='); if (!eq) return 23; *eq++ = 0;
        long loc = strtol(eq, NULL, 10);
        if (loc < 0 || loc >= MAX_ATTRIBS) return 24;
        p->attrib_location_names[loc] = strdup(entry);
    }
    char *msl = parseSPIRVShaderToMetal(ctx, p, _VERTEX_SHADER);
    SpirvResourceList *list = &p->spirv_resources_list[_VERTEX_SHADER][SPVC_RESOURCE_TYPE_STAGE_INPUT];
    FILE *out = fopen(argv[4], "w"); if (!out) return 25;
    for (GLuint i = 0; i < list->count; i++) {
        SpirvResource *r = &list->list[i];
        fprintf(out, "%s %u %u %d %u\n", r->name, r->location, r->gl_type,
                r->gl_array_size, mglVertexAttribLocationSpan(r));
    }
    fclose(out);
    return msl ? 0 : 7;
}
int main(int argc, char **argv) {
    if (argc > 1 && !strcmp(argv[1], "vertex")) return vertex_main(argc, argv);
    if (argc != 6) return 1;
    GLMContext ctx = calloc(1, sizeof(*ctx));
    Program *p = calloc(1, sizeof(*p));
    Shader *s = calloc(1, sizeof(*s));
    if (!ctx || !p || !s) return 2;
    initHashTable(&ctx->state.buffer_table, 64);
    ctx->state.program = p;
    p->name = 1; s->name = 1; s->glm_type = _FRAGMENT_SHADER;
    p->shader_slots[_FRAGMENT_SHADER] = s;
    size_t bytes, source_size;
    s->src = read_file(argv[1], &source_size); s->src_len = source_size;
    p->spirv[_FRAGMENT_SHADER].ir = read_file(argv[2], &bytes);
    p->spirv[_FRAGMENT_SHADER].size = bytes / 4;
    p->spirv[_FRAGMENT_SHADER].msl_str = parseSPIRVShaderToMetal(ctx, p, _FRAGMENT_SHADER);
    if (!p->spirv[_FRAGMENT_SHADER].msl_str) return 3;
    applyMSLUniformBufferPacking(p, _FRAGMENT_SHADER);
    Program *before = malloc(sizeof(*p)); memcpy(before, p, sizeof(*p));
    Shader shader_before = *s;
    bytes = p->spirv[_FRAGMENT_SHADER].size * sizeof(uint32_t);
    uint32_t *ir_before = malloc(bytes); memcpy(ir_before, p->spirv[_FRAGMENT_SHADER].ir, bytes);
    SpirvUBOMember **member_copies[_MAX_SPIRV_RES] = {0};
    GLuint **binding_copies[_MAX_SPIRV_RES] = {0};
    SpirvResource *copies[_MAX_SPIRV_RES] = {0};
    for (int type = 0; type < _MAX_SPIRV_RES; type++) {
        SpirvResourceList *list = &p->spirv_resources_list[_FRAGMENT_SHADER][type];
        if (list->count) { copies[type] = malloc(list->count * sizeof(SpirvResource));
            memcpy(copies[type], list->list, list->count * sizeof(SpirvResource)); }
        member_copies[type] = calloc(list->count, sizeof(SpirvUBOMember *));
        binding_copies[type] = calloc(list->count, sizeof(GLuint *));
        for (GLuint i = 0; i < list->count; i++) {
            SpirvResource *r = &list->list[i];
            if (r->ubo_members && r->ubo_member_count) {
                size_t n = r->ubo_member_count * sizeof(SpirvUBOMember);
                member_copies[type][i] = malloc(n); memcpy(member_copies[type][i], r->ubo_members, n);
            }
            if (r->ubo_array_bindings && r->ubo_array_size) {
                size_t n = r->ubo_array_size * sizeof(GLuint);
                binding_copies[type][i] = malloc(n); memcpy(binding_copies[type][i], r->ubo_array_bindings, n);
            }
        }
    }
    // Reflection order is toolchain-defined; find the actual 'a' bit.
    SpirvResourceList *images = &p->spirv_resources_list[_FRAGMENT_SHADER][SPVC_RESOURCE_TYPE_SAMPLED_IMAGE];
    uint64_t mask = 0;
    for (GLuint i = 0; i < images->count && i < 64; i++)
        if (images->list[i].name && !strcmp(images->list[i].name, "a")) mask |= UINT64_C(1) << i;
    if (!mask) return 4;
    uint64_t flip_mask = atoi(argv[5]) ? mask : 0;
    if (atoi(argv[5]) == 3) {
        for (GLuint i = 0; i < images->count && i < 64; i++)
            if (images->list[i].name && !strcmp(images->list[i].name, "b")) flip_mask |= UINT64_C(1) << i;
    }
    char *variant = mglNativeDepthMSL(ctx, p, mask, flip_mask);
    if (memcmp(p, before, sizeof(*p)) || memcmp(s, &shader_before, sizeof(*s)) ||
        memcmp(ir_before, p->spirv[_FRAGMENT_SHADER].ir, bytes)) return 5;
    for (int type = 0; type < _MAX_SPIRV_RES; type++) {
        SpirvResourceList *list = &p->spirv_resources_list[_FRAGMENT_SHADER][type];
        if (list->count && memcmp(copies[type], list->list, list->count * sizeof(SpirvResource))) return 6;
        for (GLuint i = 0; i < list->count; i++) {
            SpirvResource *r = &list->list[i];
            if (member_copies[type][i] && memcmp(member_copies[type][i], r->ubo_members,
                r->ubo_member_count * sizeof(SpirvUBOMember))) return 6;
            if (binding_copies[type][i] && memcmp(binding_copies[type][i], r->ubo_array_bindings,
                r->ubo_array_size * sizeof(GLuint))) return 6;
        }
    }
    if (atoi(argv[5]) == 2) {
        if (variant || !p->spirv[_FRAGMENT_SHADER].uses_argument_buffers) return 10;
        variant = strdup(p->spirv[_FRAGMENT_SHADER].msl_str);
    }
    if (!variant) return 7;
    FILE *f = fopen(argv[3], "w"); if (!f) return 8; fputs(variant, f); fclose(f);
    f = fopen(argv[4], "w"); if (!f) return 9; fputs(p->spirv[_FRAGMENT_SHADER].msl_str, f); fclose(f);
    // The short-lived adapter process owns all remaining compiler inputs.
    free(variant);
    return 0;
}
'''
HEADER = '''#version 450
layout(binding=0) uniform sampler2D a;
layout(binding=1) uniform sampler2D b;
layout(location=0) in vec2 uv;
layout(location=0) out vec4 color;
'''
CASES = {
    "sample": "void main(){color=texture(a,uv)+texture(b,uv);}",
    "bias": "void main(){color=texture(a,uv,0.5)+texture(b,uv);}",
    "queries": "void main(){color=texture(a,uv)+texture(b,uv)+vec4(vec2(textureSize(a,1)),float(textureQueryLevels(a)),0);}",
    "lod": "void main(){color=textureLod(a,uv,1)+texture(b,uv);}",
    "grad": "void main(){color=textureGrad(a,uv,dFdx(uv),dFdy(uv))+texture(b,uv);}",
    "fetch": "void main(){color=texelFetch(a,ivec2(uv),1)+texture(b,uv);}",
    "ubo": "layout(std140,binding=3) uniform Params{mat4 m; vec3 v; float f;};\nvoid main(){color=(texture(a,uv)+texture(b,uv))*m[0]+vec4(v,f);}",
    "plain": "layout(location=3) uniform float scale;\nvoid main(){color=(texture(a,uv)+texture(b,uv))*scale;}",
    "initializer": "layout(location=3) uniform float scale=2.0;\nvoid main(){color=(texture(a,uv)+texture(b,uv))*scale;}",
}
REJECTED = {
    "gather": "void main(){color=textureGather(a,uv)+texture(b,uv);}",
    "offset": "void main(){color=textureOffset(a,uv,ivec2(1))+texture(b,uv);}",
    "projection": "void main(){color=textureProj(a,vec3(uv,1))+texture(b,uv);}",
    "helper": "vec4 sample_it(sampler2D s,vec2 p){return texture(s,p);}\nvoid main(){color=sample_it(a,uv)+texture(b,uv);}",
}

# The optimized sample-flip pass inlines opaque-resource helpers first.
# Once inlined, native depth must accept this fixture and still compile Metal.
flip_setting = os.environ.get("MGL_RT_SAMPLE_FLIP", "").lower()
if flip_setting and flip_setting not in ("0", "false", "no", "off"):
    CASES["inlined_helper"] = REJECTED.pop("helper")

def run(*args, env=None):
    if env is None:
        env = dict(os.environ, MGL_ARGUMENT_BUFFERS="0")
    proc = subprocess.run([str(a) for a in args], capture_output=True, text=True, env=env)
    if proc.returncode:
        raise RuntimeError(f"{args}: exit {proc.returncode}\n{proc.stdout}\n{proc.stderr}")
    return proc

with tempfile.TemporaryDirectory(prefix="mgl-depth-msl-") as tmp:
    tmp = pathlib.Path(tmp)
    c = tmp / "compiler_adapter.c"
    exe = tmp / "compiler_adapter"
    c.write_text(HARNESS)
    run("clang", "-DMGL_GL_CORE", c, "-o", exe, "-I" + str(ROOT / "MGL/include"),
        "-I" + str(ROOT / "MGL/include/GL"),
        "-I" + str(ROOT / "external/glslang/glslang/Include"),
        "-I" + str(ROOT / "external/glslang/glslang/Public"),
        "-I" + str(ROOT / "external/SPIRV-Cross"),
        "-I" + str(ROOT / "external/SPIRV-Tools/include"),
        "-L" + str(ROOT / "build"), "-lmgl", "-Wl,-rpath," + str(ROOT / "build"))
    for name, body in CASES.items():
        source = tmp / (name + ".frag")
        spirv = source.with_suffix(".spv")
        source.write_text(HEADER + body)
        run(ROOT / "external/glslang/build/StandAlone/glslang", "-G", "-o", spirv, source)
        for flip in ((0, 1, 3) if name in ("sample", "grad", "fetch") else (0, 1)):
            variant = tmp / f"{name}-{flip}.metal"
            base = tmp / f"{name}-base.metal"
            run(exe, source, spirv, variant, base, flip)
            text = variant.read_text()
            assert "depth2d<float>" in text and "texture2d<float>" in text
            for metal in (variant, base):
                run("xcrun", "-sdk", "macosx", "metal", "-std=metal3.1", "-c", metal,
                    "-o", metal.with_suffix(".air"))
        print("PASS", name)
    for name, body in REJECTED.items():
        source = tmp / (name + ".frag")
        spirv = source.with_suffix(".spv")
        source.write_text(HEADER + body)
        run(ROOT / "external/glslang/build/StandAlone/glslang", "-G", "-o", spirv, source)
        for flip in (0, 1):
            proc = subprocess.run([str(exe), str(source), str(spirv), str(tmp / "unused.metal"),
                                   str(tmp / "unused-base.metal"), str(flip)], capture_output=True, text=True)
            assert proc.returncode == 7, (name, proc.returncode, proc.stdout, proc.stderr)
        print("PASS fallback", name)
    argument_cases = {
        "argument_ubo": CASES["ubo"],
        "argument_arrays": "layout(std140,binding=3) uniform Params{vec4 factor;} p[3]; layout(std430,binding=10) buffer Store{vec4 values[];} s[2];\nvoid main(){color=texture(a,uv)+texture(b,uv)+p[1].factor+s[1].values[s[1].values.length()-1];}",
        "argument_ssbo": "layout(std430,binding=2) buffer Store{vec4 values[];} s;\nvoid main(){color=texture(a,uv)+texture(b,uv)+s.values[s.values.length()-1];}",
    }
    for name, body in argument_cases.items():
        source = tmp / (name + ".frag")
        spirv = source.with_suffix(".spv")
        metal = source.with_suffix(".metal")
        source.write_text(HEADER + body)
        run(ROOT / "external/glslang/build/StandAlone/glslang", "-G", "-o", spirv, source)
        run(exe, source, spirv, metal, tmp / "argument-base.metal", 2,
            env=dict(os.environ, MGL_ARGUMENT_BUFFERS="1"))
        assert "spvDescriptorSetBuffer" in metal.read_text()
        run("python3", ROOT / "tools/check_argument_buffer_msl.py", metal)
        run("xcrun", "-sdk", "macosx", "metal", "-std=metal3.1", "-c", metal, "-o", metal.with_suffix(".air"))
        print("PASS", name, "ABI and native-depth rejection")
    vertex_cases = {
        "vertex_api_binding": (
            "in vec2 position; in vec3 normal; void main(){gl_Position=vec4(position+normal.xy,0,1);}",
            "position=4", {"position": (4, 0x8B50), "normal": (1, 0x8B51)}),
        "vertex_explicit_macro": (
            "#define ATTR_LOC 2\nlayout(location=ATTR_LOC) in vec3 color; void main(){gl_Position=vec4(color,1);}",
            "color=5", {"color": (2, 0x8B51)}),
        "vertex_matrix_array_relocate": (
            "in mat3 basis; in vec2 uv[2]; in float loose; void main(){gl_Position=vec4(basis*vec3(uv[0],loose),1);}",
            "loose=1", None),
        "vertex_matrix_array_reflection": (
            "in mat3 Color[2]; in float UV2; void main(){gl_Position=vec4(Color[0]*vec3(UV2),1);}",
            "Color=4", None),
    }
    for name, (body, bindings, expected) in vertex_cases.items():
        source = tmp / (name + ".vert")
        spirv = source.with_suffix(".spv")
        output = source.with_suffix(".locations")
        source.write_text("#version 450\n" + body)
        run(ROOT / "external/glslang/build/StandAlone/glslang", "-G", "--auto-map-locations", "-o", spirv, source)
        if name == "vertex_matrix_array_reflection":
            proc = subprocess.run([str(exe), "vertex", str(source), str(spirv), str(output), bindings],
                                  capture_output=True, text=True)
            assert proc.returncode == 7, (proc.returncode, proc.stdout, proc.stderr)
        else:
            run(exe, "vertex", source, spirv, output, bindings)
        reflected = {}
        for line in output.read_text().splitlines():
            name_part, location, gl_type, array_size, span = line.split()
            reflected[name_part] = (int(location), int(gl_type), int(array_size), int(span))
        if expected:
            for attr, result in expected.items():
                assert reflected.get(attr, ())[:2] == result, (name, attr, reflected)
        elif name == "vertex_matrix_array_relocate":
            assert reflected.get("loose", ())[:3] == (1, 0x1406, 1), reflected
            assert reflected.get("basis", (0,))[0] >= 5, reflected
            assert reflected.get("uv", ())[:3] == (3, 0x8B50, 2), reflected
        else:
            assert reflected.get("Color") == (4, 0x8B5B, 2, 6), reflected
            assert reflected.get("UV2", ())[:2] and reflected["UV2"][1] == 0x1406, reflected
        print("PASS", name, reflected)
    overlap = tmp / "vertex_pinned_overlap.vert"
    overlap_spv = overlap.with_suffix(".spv")
    overlap.write_text("#version 450\nin mat3 basis; in vec2 uv; void main(){gl_Position=vec4(basis*vec3(uv,1),1);}")
    run(ROOT / "external/glslang/build/StandAlone/glslang", "-G", "--auto-map-locations", "-o", overlap_spv, overlap)
    proc = subprocess.run([str(exe), "vertex", str(overlap), str(overlap_spv),
                           str(tmp / "overlap.locations"), "basis=0,uv=2"], capture_output=True, text=True)
    assert proc.returncode == 7, (proc.returncode, proc.stdout, proc.stderr)
    print("PASS vertex_pinned_overlap rejected")
print("PASS private MSL ABI checks, reflection immutability, and Metal compilation")
