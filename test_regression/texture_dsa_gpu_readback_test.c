/* DSA readback must observe GPU writes, including the atlas-baking pattern. */
#include <stdio.h>
#include <string.h>
#define GL_GLEXT_PROTOTYPES 1
#include <GL/glcorearb.h>
#include "MGLContext.h"
#include "MGLRenderer.h"
static int failures;
static void check_pixels(const char *name, const unsigned char *pixels, int count) {
    int ok=glGetError()==GL_NO_ERROR;
    for(int i=0;i<count;i++) if(pixels[4*i]!=51 || pixels[4*i+1]!=102 || pixels[4*i+2]!=153 || pixels[4*i+3]!=255) ok=0;
    fprintf(stderr,"[%s] %s first=%u,%u,%u,%u\n",ok?"PASS":"FAIL",name,pixels[0],pixels[1],pixels[2],pixels[3]);failures+=!ok;
}

static int check_partial_framebuffer_copy(GLuint fbo)
{
    GLuint textures[2];
    const GLfloat black[] = {0, 0, 0, 1};
    const GLfloat red[] = {1, 0, 0, 1};
    glCreateTextures(GL_TEXTURE_2D, 2, textures);
    for (int i = 0; i < 2; i++)
        glTextureStorage2D(textures[i], 1, GL_RGBA8, 6, 5);

    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glNamedFramebufferTexture(fbo, GL_COLOR_ATTACHMENT0, textures[1], 0);
    glViewport(0, 0, 6, 5);
    glClearBufferfv(GL_COLOR, 0, black);
    glNamedFramebufferTexture(fbo, GL_COLOR_ATTACHMENT0, textures[0], 0);
    glClearBufferfv(GL_COLOR, 0, red);
    glReadBuffer(GL_COLOR_ATTACHMENT0);
    glBindTexture(GL_TEXTURE_2D, textures[1]);
    glCopyTexSubImage2D(GL_TEXTURE_2D, 0, 2, 1, 1, 1, 3, 3);

    GLubyte pixels[5][6][4] = {0};
    glGetTextureImage(textures[1], 0, GL_RGBA, GL_UNSIGNED_BYTE, sizeof(pixels), pixels);
    int failed = glGetError() != GL_NO_ERROR;
    for (int y = 0; y < 5; y++) {
        for (int x = 0; x < 6; x++) {
            const GLubyte expected[] = {x >= 2 && x < 5 && y >= 1 && y < 4 ? 255 : 0, 0, 0, 255};
            failed |= memcmp(pixels[y][x], expected, sizeof(expected)) != 0;
        }
    }
    glNamedFramebufferTexture(fbo, GL_COLOR_ATTACHMENT0, 0, 0);
    glDeleteTextures(2, textures);
    fprintf(stderr, "[%s] partial framebuffer copy preserves surrounding texels\n",
            failed ? "FAIL" : "PASS");
    return failed;
}

int main(void) {
    GLMContext ctx=createGLMContext(GL_BGRA,GL_UNSIGNED_INT_8_8_8_8_REV,GL_DEPTH_COMPONENT,GL_FLOAT,0,0);
    if(!ctx || !CppCreateMGLRendererHeadless(ctx)) return 1;
    MGLsetCurrentContext(ctx);
    GLuint textures[2],fbo;glCreateTextures(GL_TEXTURE_2D,2,textures);
    for(int i=0;i<2;i++)glTextureStorage2D(textures[i],2,GL_RGBA8,4,4);
    glCreateFramebuffers(1,&fbo);glNamedFramebufferTexture(fbo,GL_COLOR_ATTACHMENT0,textures[0],0);
    glBindFramebuffer(GL_FRAMEBUFFER,fbo);glViewport(0,0,4,4);
    const GLfloat colour[]={0.2f,0.4f,0.6f,1.0f};glClearBufferfv(GL_COLOR,0,colour);
    /* The bakery explicitly sets PACK_ROW_LENGTH before DSA readback. */
    glPixelStorei(GL_PACK_ROW_LENGTH,4);unsigned char pixels[64];memset(pixels,0,sizeof(pixels));
    glGetTextureImage(textures[0],0,GL_RGBA,GL_UNSIGNED_BYTE,sizeof(pixels),pixels);
    check_pixels("full image after framebuffer clear",pixels,16);
    glPixelStorei(GL_PACK_ROW_LENGTH,0);memset(pixels,0,sizeof(pixels));
    glGetTextureSubImage(textures[0],0,1,1,0,2,2,1,GL_RGBA,GL_UNSIGNED_BYTE,16,pixels);
    check_pixels("subimage after framebuffer clear",pixels,4);
    glCopyImageSubData(textures[0],GL_TEXTURE_2D,0,0,0,0,textures[1],GL_TEXTURE_2D,0,0,0,0,4,4,1);
    memset(pixels,0,sizeof(pixels));glGetTextureImage(textures[1],0,GL_RGBA,GL_UNSIGNED_BYTE,sizeof(pixels),pixels);
    check_pixels("full image after GPU copy",pixels,16);
    glGenerateTextureMipmap(textures[0]);memset(pixels,0,sizeof(pixels));
    glGetTextureImage(textures[0],1,GL_RGBA,GL_UNSIGNED_BYTE,16,pixels);
    check_pixels("derived mip after GPU generation",pixels,4);
    failures += check_partial_framebuffer_copy(fbo);
    glNamedFramebufferTexture(fbo, GL_COLOR_ATTACHMENT0, textures[0], 0);
    /* Resize sequence: delete an attached color texture, then replace depth
     * before attaching the replacement color texture. */
    glBindFramebuffer(GL_FRAMEBUFFER,fbo);glDeleteTextures(1,&textures[0]);textures[0]=0;
    GLuint depth;glCreateTextures(GL_TEXTURE_2D,1,&depth);glTextureStorage2D(depth,1,GL_DEPTH_COMPONENT24,8,8);
    glNamedFramebufferTexture(fbo,GL_DEPTH_ATTACHMENT,depth,0);
    GLenum status=glCheckNamedFramebufferStatus(fbo,GL_FRAMEBUFFER);
    fprintf(stderr,"[%s] framebuffer after color deletion/depth resize status=0x%x\n",status==GL_FRAMEBUFFER_COMPLETE?"PASS":"FAIL",status);
    failures+=status!=GL_FRAMEBUFFER_COMPLETE;
    glDeleteFramebuffers(1,&fbo);glDeleteTextures(2,textures);glDeleteTextures(1,&depth);
    return failures?1:0;
}
