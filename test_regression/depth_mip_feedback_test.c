/* Depth pyramid rendered into successive mips with textureGather feedback. */
#include <stdio.h>
#include <math.h>
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include "MGLContext.h"
#include "MGLRenderer.h"
static GLuint shader(GLenum t,const char*s){GLuint v=glCreateShader(t);glShaderSource(v,1,&s,NULL);glCompileShader(v);return v;}
int main(void){GLMContext ctx=createGLMContext(GL_BGRA,GL_UNSIGNED_INT_8_8_8_8_REV,GL_DEPTH_COMPONENT,GL_FLOAT,0,0);if(!ctx||!CppCreateMGLRendererHeadless(ctx))return 1;MGLsetCurrentContext(ctx);
 GLuint p=glCreateProgram(),vs=shader(GL_VERTEX_SHADER,"#version 450 core\nlayout(location=0)out vec2 uv;void main(){vec2 c=vec2[](vec2(0,0),vec2(1,0),vec2(1,1),vec2(0,1))[gl_VertexID];uv=c;gl_Position=vec4(c*2-1,0,1);}"),fs=shader(GL_FRAGMENT_SHADER,"#version 450 core\nlayout(location=0)in vec2 uv;layout(binding=0)uniform sampler2D src;void main(){vec4 d=textureGather(src,uv,0);gl_FragDepth=max(max(d.x,d.y),max(d.z,d.w));}");glAttachShader(p,vs);glAttachShader(p,fs);glLinkProgram(p);GLint ok=0;glGetProgramiv(p,GL_LINK_STATUS,&ok);if(!ok)return 1;
 GLuint t[2],fbo,vao,samp;glCreateTextures(GL_TEXTURE_2D,2,t);glTextureStorage2D(t[0],1,GL_DEPTH_COMPONENT24,32,32);glTextureStorage2D(t[1],6,GL_DEPTH_COMPONENT24,32,32);
 glCreateFramebuffers(1,&fbo);glNamedFramebufferTexture(fbo,GL_DEPTH_ATTACHMENT,t[0],0);glNamedFramebufferDrawBuffer(fbo,GL_NONE);glNamedFramebufferReadBuffer(fbo,GL_NONE);glBindFramebuffer(GL_FRAMEBUFFER,fbo);glClearDepth(1);glClear(GL_DEPTH_BUFFER_BIT);
 glGenSamplers(1,&samp);glSamplerParameteri(samp,GL_TEXTURE_MIN_FILTER,GL_NEAREST_MIPMAP_NEAREST);glSamplerParameteri(samp,GL_TEXTURE_MAG_FILTER,GL_NEAREST);glSamplerParameteri(samp,GL_TEXTURE_WRAP_S,GL_CLAMP_TO_EDGE);glSamplerParameteri(samp,GL_TEXTURE_WRAP_T,GL_CLAMP_TO_EDGE);glBindSampler(0,samp);glBindTextureUnit(0,t[0]);glGenVertexArrays(1,&vao);glBindVertexArray(vao);glUseProgram(p);glEnable(GL_DEPTH_TEST);glDepthFunc(GL_ALWAYS);glDepthMask(GL_TRUE);
 for(int m=0;m<6;m++){glNamedFramebufferTexture(fbo,GL_DEPTH_ATTACHMENT,t[1],m);glViewport(0,0,32>>m,32>>m);glDrawArrays(GL_TRIANGLE_FAN,0,4);glTextureBarrier();glMemoryBarrier(GL_TEXTURE_FETCH_BARRIER_BIT|GL_FRAMEBUFFER_BARRIER_BIT);glTextureParameteri(t[1],GL_TEXTURE_BASE_LEVEL,m);glTextureParameteri(t[1],GL_TEXTURE_MAX_LEVEL,m);if(!m)glBindTextureUnit(0,t[1]);}
 glTextureParameteri(t[1],GL_TEXTURE_BASE_LEVEL,0);glTextureParameteri(t[1],GL_TEXTURE_MAX_LEVEL,1000);int failures=0;
 for(int m=0;m<6;m++){float v[1024]={0};int n=(32>>m)*(32>>m);glGetTextureImage(t[1],m,GL_DEPTH_COMPONENT,GL_FLOAT,n*4,v);int good=glGetError()==GL_NO_ERROR;for(int j=0;j<n;j++)if(!isfinite(v[j])||fabsf(v[j]-1)>1e-5)good=0;fprintf(stderr,"[%s] depth feedback mip %d first=%g last=%g\n",good?"PASS":"FAIL",m,v[0],v[n-1]);failures+=!good;}
 /* Keep the sampling window fixed while overwriting one level at a time. */
 GLuint lodProgram=glCreateProgram();
 GLuint lodShader=shader(GL_FRAGMENT_SHADER,
   "#version 450 core\nlayout(location=0)in vec2 uv;"
   "layout(binding=0)uniform sampler2D src;layout(location=0)uniform int mip;"
   "void main(){gl_FragDepth=textureLod(src,uv,float(mip)).r;}");
 glAttachShader(lodProgram,vs);glAttachShader(lodProgram,lodShader);glLinkProgram(lodProgram);
 glGetProgramiv(lodProgram,GL_LINK_STATUS,&ok);if(!ok)return 1;
 glUseProgram(lodProgram);
 float expect[2]={1.0f,1.0f};
 for(int step=0;step<3;step++){
   if(step){
     int mip=step-1;
     expect[mip]=step==1?0.25f:0.75f;
     glNamedFramebufferTexture(fbo,GL_DEPTH_ATTACHMENT,t[1],mip);
     glClearDepth(expect[mip]);glClear(GL_DEPTH_BUFFER_BIT);
     glMemoryBarrier(GL_TEXTURE_FETCH_BARRIER_BIT|GL_FRAMEBUFFER_BARRIER_BIT);
   }
   glNamedFramebufferTexture(fbo,GL_DEPTH_ATTACHMENT,t[0],0);
   glViewport(0,0,1,1);
   for(int mip=0;mip<2;mip++){
     glUniform1i(0,mip);glDrawArrays(GL_TRIANGLE_FAN,0,4);
     float value=0.0f;
     glReadPixels(0,0,1,1,GL_DEPTH_COMPONENT,GL_FLOAT,&value);
     int good=glGetError()==GL_NO_ERROR&&fabsf(value-expect[mip])<1e-5f;
     fprintf(stderr,"[%s] fixed depth window step %d mip %d got=%g expected=%g\n",
             good?"PASS":"FAIL",step,mip,value,expect[mip]);
     failures+=!good;
   }
 }
 /* Growing the visible range must expose the mip that was previously hidden. */
 for(int mip=0;mip<2;mip++){
   glTextureParameteri(t[1],GL_TEXTURE_MAX_LEVEL,mip);
   glUniform1i(0,mip);glDrawArrays(GL_TRIANGLE_FAN,0,4);
   float value=0.0f;
   glReadPixels(0,0,1,1,GL_DEPTH_COMPONENT,GL_FLOAT,&value);
   int good=glGetError()==GL_NO_ERROR&&fabsf(value-expect[mip])<1e-5f;
   fprintf(stderr,"[%s] depth window expansion mip %d got=%g expected=%g\n",
           good?"PASS":"FAIL",mip,value,expect[mip]);
   failures+=!good;
 }
 return failures?1:0;}
