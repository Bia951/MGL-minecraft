/* gl_DepthRange must reflect current GL state even without a program rebind. */
#include <math.h>
#include <stdio.h>
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include "MGLContext.h"
#include "MGLRenderer.h"

static GLuint shader(GLenum type, const char *src) {
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &src, NULL);
    glCompileShader(s);
    GLint ok = 0;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[4096]; glGetShaderInfoLog(s, sizeof(log), NULL, log);
        fprintf(stderr, "compile failed: %s\n", log);
        return 0;
    }
    return s;
}

int main(void) {
    GLMContext ctx = createGLMContext(GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV,
                                    GL_DEPTH_COMPONENT, GL_FLOAT, 0, 0);
    if (!ctx || !CppCreateMGLRendererHeadless(ctx)) return 1;
    MGLsetCurrentContext(ctx);
    GLuint vs = shader(GL_VERTEX_SHADER, "#version 460 core\n"
        "void main(){vec2 p=vec2(gl_VertexID==1?3.0:-1.0,gl_VertexID==2?3.0:-1.0);"
        "gl_Position=vec4(p,0,1);}\n");
    GLuint fs = shader(GL_FRAGMENT_SHADER, "#version 460 core\n"
        "layout(location=0) uniform float scale;\n"
        "layout(location=0) out vec4 colour;\n"
        "void main(){gl_DepthRangeParameters r=gl_DepthRange; colour=vec4(r.near,r.far,r.diff,scale);}\n");
    if (!vs || !fs) return 1;
    GLuint p = glCreateProgram(); glAttachShader(p, vs); glAttachShader(p, fs); glLinkProgram(p);
    GLint ok; glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) { char log[4096]; glGetProgramInfoLog(p,sizeof(log),NULL,log); fprintf(stderr,"link failed: %s\n",log); return 1; }
    glUseProgram(p); glUniform1f(glGetUniformLocation(p,"scale"),0.75f);
    GLuint tex,fbo,vao;
    glGenTextures(1,&tex); glBindTexture(GL_TEXTURE_2D,tex);
    glTexImage2D(GL_TEXTURE_2D,0,GL_RGBA32F,1,1,0,GL_RGBA,GL_FLOAT,NULL);
    glGenFramebuffers(1,&fbo); glBindFramebuffer(GL_FRAMEBUFFER,fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER,GL_COLOR_ATTACHMENT0,GL_TEXTURE_2D,tex,0);
    if(glCheckFramebufferStatus(GL_FRAMEBUFFER)!=GL_FRAMEBUFFER_COMPLETE) return 1;
    glGenVertexArrays(1,&vao); glBindVertexArray(vao); glViewport(0,0,1,1);
    const double ranges[][2]={{0,1},{0.2,0.7},{0.8,0.2},{-1,2}};
    int fail=0;
    for(unsigned i=0;i<sizeof(ranges)/sizeof(ranges[0]);i++) {
        glDepthRange(ranges[i][0],ranges[i][1]); glDrawArrays(GL_TRIANGLES,0,3);
        float pixel[4]={0}; glReadPixels(0,0,1,1,GL_RGBA,GL_FLOAT,pixel);
        float n=fmin(1,fmax(0,ranges[i][0])),f=fmin(1,fmax(0,ranges[i][1]));
        int pass=fabsf(pixel[0]-n)<1e-5f && fabsf(pixel[1]-f)<1e-5f && fabsf(pixel[2]-(f-n))<1e-5f && fabsf(pixel[3]-0.75f)<1e-5f;
        fprintf(stderr,"[%s] depth range %.2f %.2f -> %.4f %.4f %.4f %.4f\n",pass?"PASS":"FAIL",ranges[i][0],ranges[i][1],pixel[0],pixel[1],pixel[2],pixel[3]);
        fail+=!pass;
    }
    glDeleteVertexArrays(1,&vao); glDeleteFramebuffers(1,&fbo); glDeleteTextures(1,&tex);
    glDeleteProgram(p); glDeleteShader(vs); glDeleteShader(fs);
    return fail || glGetError()!=GL_NO_ERROR;
}
