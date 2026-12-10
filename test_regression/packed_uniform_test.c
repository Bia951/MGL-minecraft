#include <stdio.h>
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include "MGLContext.h"
#include "MGLRenderer.h"

static GLuint compile(GLenum stage, const char *source)
{
    GLuint shader = glCreateShader(stage);
    glShaderSource(shader, 1, &source, NULL);
    glCompileShader(shader);
    GLint ok = GL_FALSE;
    glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
    if (ok) return shader;

    char log[4096];
    glGetShaderInfoLog(shader, sizeof(log), NULL, log);
    fprintf(stderr, "%s\n", log);
    glDeleteShader(shader);
    return 0;
}

static GLuint link_program(const char *vertex, const char *fragment, const char *compute)
{
    GLuint program = glCreateProgram();
    const GLenum stages[] = {GL_VERTEX_SHADER, GL_FRAGMENT_SHADER, GL_COMPUTE_SHADER};
    const char *sources[] = {vertex, fragment, compute};
    for (unsigned i = 0; i < sizeof(stages) / sizeof(stages[0]); ++i) {
        if (!sources[i]) continue;
        GLuint shader = compile(stages[i], sources[i]);
        if (!shader) {
            glDeleteProgram(program);
            return 0;
        }
        glAttachShader(program, shader);
        glDeleteShader(shader);
    }
    glLinkProgram(program);
    GLint linked = GL_FALSE;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (linked) return program;

    char log[4096];
    glGetProgramInfoLog(program, sizeof(log), NULL, log);
    fprintf(stderr, "%s\n", log);
    glDeleteProgram(program);
    return 0;
}

/* Keep every generated uniform active so the test exceeds Metal's buffer
 * slot count in the fragment and compute stages. */
static void append_uniforms(char *source, size_t capacity, size_t used,
                            const char *expression, int count, const char *end)
{
    for (int i = 0; i < count; ++i)
        used += (size_t)snprintf(source + used, capacity - used, "uniform float u%d;\n", i);
    used += (size_t)snprintf(source + used, capacity - used, "%s", expression);
    for (int i = 0; i < count; ++i)
        used += (size_t)snprintf(source + used, capacity - used, " + u%d", i);
    snprintf(source + used, capacity - used, "%s", end);
}

static int test_draw(int vertex_uniforms)
{
    char vertex[4096], fragment[4096];
    size_t used = (size_t)snprintf(vertex, sizeof(vertex), "#version 450 core\n"
        "uniform float sharedValue; uniform float weights[2];\n"
        "layout(location=0) out float fromVertex;\n");
    append_uniforms(vertex, sizeof(vertex), used,
        "void main() { gl_Position=vec4(gl_VertexID==1?3.0:-1.0,gl_VertexID==2?3.0:-1.0,"
        "0,1); fromVertex=sharedValue + weights[1]", vertex_uniforms, "; }");
    used = (size_t)snprintf(fragment, sizeof(fragment), "#version 450 core\n"
        "uniform float sharedValue; uniform float weights[2];\n"
        "float reuseName() { float fixedValue = 0.0625; return fixedValue; }\n"
        "#define FIXED_LOCATION 200\n"
        "layout(location=FIXED_LOCATION) uniform float fixedValue;\n"
        "uniform float initialValue = 0.0625; uniform\tmat3   rotation;\n"
        "struct Payload { float value; };\n"
        "float local() { Payload sharedValue; sharedValue.value=0.125; return sharedValue.value; }\n"
        "layout(location=0) in float fromVertex; layout(location=0) out vec4 color;\n");
    append_uniforms(fragment, sizeof(fragment), used,
        "void main() { color=vec4(fromVertex, sharedValue + weights[0], rotation[2][1]+local(),"
        " initialValue+fixedValue+reuseName()", 40, "); }");

    GLuint program = link_program(vertex, fragment, NULL);
    if (!program) return 0;
    glUseProgram(program);
    GLint count, block = -2, type = 0, offset = -2;
    glGetProgramiv(program, GL_ACTIVE_UNIFORMS, &count);
    const char *name = "sharedValue";
    GLuint index = GL_INVALID_INDEX;
    glGetUniformIndices(program, 1, &name, &index);
    if (index != GL_INVALID_INDEX) {
        glGetActiveUniformsiv(program, 1, &index, GL_UNIFORM_BLOCK_INDEX, &block);
        glGetActiveUniformsiv(program, 1, &index, GL_UNIFORM_TYPE, &type);
        glGetActiveUniformsiv(program, 1, &index, GL_UNIFORM_OFFSET, &offset);
    }
    GLint fixed = glGetUniformLocation(program, "fixedValue");
    GLint weights = glGetUniformLocation(program, "weights");
    const GLfloat array[] = {0.0625f, 0.125f};
    const GLfloat matrix[] = {1, 0, 0, 0, 1, 0, 0, 0.25f, 1};
    glUniform1f(glGetUniformLocation(program, "sharedValue"), 0.25f);
    glUniform1fv(weights, 2, array);
    glUniform1f(fixed, 0.125f);
    glUniformMatrix3fv(glGetUniformLocation(program, "rotation"), 1, GL_FALSE, matrix);
    glUniform1f(glGetUniformLocation(program, "u39"), 0.25f);
    if (vertex_uniforms) glUniform1f(glGetUniformLocation(program, "u24"), 0.125f);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    GLfloat pixel[4] = {0};
    glReadPixels(0, 0, 1, 1, GL_RGBA, GL_FLOAT, pixel);

    int pass = count == 45 && fixed == 200 && weights >= 0 &&
        type == GL_FLOAT && block == -1 && offset == -1 &&
        glGetError() == GL_NO_ERROR &&
        pixel[0] == (vertex_uniforms ? 0.5f : 0.375f) &&
        pixel[1] == 0.3125f && pixel[2] == 0.375f &&
        pixel[3] == (vertex_uniforms ? 0.625f : 0.5f);
    fprintf(stderr, "packed uniforms draw (%d extra vertex uniforms): %s, active=%d pixel=%g,%g,%g,%g\n",
            vertex_uniforms, pass ? "PASS" : "FAIL", count, pixel[0], pixel[1], pixel[2], pixel[3]);
    glUseProgram(0);
    glDeleteProgram(program);
    return pass;
}

static int test_compute(void)
{
    char compute[4096];
    size_t used = (size_t)snprintf(compute, sizeof(compute), "#version 450 core\n"
        "layout(local_size_x=1) in; layout(std430, binding=0) buffer Result { float value; };\n"
        "uniform bool useOffset;\n");
    append_uniforms(compute, sizeof(compute), used,
        "void main() { value=(useOffset ? 0.125 : 0.0)", 40, "; }");
    GLuint program = link_program(NULL, NULL, compute);
    if (!program) return 0;
    glUseProgram(program);

    GLuint ssbo;
    GLfloat result = 0;
    glGenBuffers(1, &ssbo);
    glBindBuffer(GL_SHADER_STORAGE_BUFFER, ssbo);
    glBufferData(GL_SHADER_STORAGE_BUFFER, sizeof(result), &result, GL_DYNAMIC_READ);
    glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, ssbo);
    glUniform1f(glGetUniformLocation(program, "u0"), 0.25f);
    glUniform1f(glGetUniformLocation(program, "u39"), 0.5f);
    glUniform1i(glGetUniformLocation(program, "useOffset"), GL_TRUE);
    glDispatchCompute(1, 1, 1);
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
    glGetBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, sizeof(result), &result);
    int pass = glGetError() == GL_NO_ERROR && result == 0.875f;
    fprintf(stderr, "packed uniforms compute: %s, result=%g\n", pass ? "PASS" : "FAIL", result);
    glDeleteBuffers(1, &ssbo);
    glUseProgram(0);
    glDeleteProgram(program);
    return pass;
}

int main(void)
{
    GLMContext ctx = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV,
                                     GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
    if (!ctx || !CppCreateMGLRendererHeadless(ctx)) return 1;
    MGLsetCurrentContext(ctx);
    GLuint texture, framebuffer, vao;
    glGenTextures(1, &texture);
    glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA32F, 1, 1, 0, GL_RGBA, GL_FLOAT, NULL);
    glGenFramebuffers(1, &framebuffer);
    glBindFramebuffer(GL_FRAMEBUFFER, framebuffer);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return 1;
    glGenVertexArrays(1, &vao);
    glBindVertexArray(vao);
    glViewport(0, 0, 1, 1);

    int mixed = test_draw(0);
    int both = test_draw(25);
    int compute = test_compute();
    glDeleteVertexArrays(1, &vao);
    glDeleteFramebuffers(1, &framebuffer);
    glDeleteTextures(1, &texture);
    return !(mixed && both && compute);
}
