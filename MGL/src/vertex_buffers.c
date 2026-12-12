/*
 * Copyright (C) Michael Larson on 1/6/2022
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 * http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 *
 * vertex_buffers.c
 * MGL
 *
 */

#include <assert.h>
#include <strings.h>

#include "glm_context.h"

extern Buffer *findBuffer(GLMContext ctx, GLuint buffer);
extern Buffer *getBuffer(GLMContext ctx, GLenum target, GLuint buffer);
extern VertexArray *getVAO(GLMContext ctx, GLuint vao);

static void bindVertexBuffer(GLMContext ctx, VertexArray *vao, GLuint bindingindex,
                             GLuint buffer, GLintptr offset, GLsizei stride)
{
    ERROR_CHECK_RETURN(bindingindex < MGL_MAX_VERTEX_ATTRIB_BINDINGS, GL_INVALID_VALUE);
    ERROR_CHECK_RETURN(offset >= 0, GL_INVALID_VALUE);
    ERROR_CHECK_RETURN(stride >= 0, GL_INVALID_VALUE);

    Buffer *buf = NULL;
    if (buffer != 0)
    {
        buf = findBuffer(ctx, buffer);
        if (!buf)
        {
            buf = getBuffer(ctx, GL_ARRAY_BUFFER, buffer);
        }
        ERROR_CHECK_RETURN(buf, GL_INVALID_OPERATION);
        buf->upload_replace_exposed = GL_TRUE;
    }

    GLboolean changed =
        vao->bindings[bindingindex].buffer != buf ||
        vao->bindings[bindingindex].offset != offset ||
        vao->bindings[bindingindex].stride != stride;
    if (!changed)
        return;

    mglFlushPendingDrawsForVertexArray(ctx, vao);

    vao->bindings[bindingindex].buffer = buf;
    vao->bindings[bindingindex].offset = offset;
    vao->bindings[bindingindex].stride = stride;

    vao->dirty_bits |= DIRTY_VAO_BUFFER_BASE;
    if (ctx->state.vao == vao) {
        ctx->state.dirty_bits |= DIRTY_VAO;
    }
}

static void bindVertexBuffers(GLMContext ctx, VertexArray *vao, GLuint first, GLsizei count,
                              const GLuint *buffers, const GLintptr *offsets, const GLsizei *strides)
{
    ERROR_CHECK_RETURN(count >= 0, GL_INVALID_VALUE);
    ERROR_CHECK_RETURN(first < MGL_MAX_VERTEX_ATTRIB_BINDINGS, GL_INVALID_VALUE);
    ERROR_CHECK_RETURN((GLuint)count <= MGL_MAX_VERTEX_ATTRIB_BINDINGS - first, GL_INVALID_OPERATION);
    ERROR_CHECK_RETURN(!buffers || (offsets && strides), GL_INVALID_VALUE);

    // Multi-bind validates each tuple independently and never creates buffers.
    for (GLsizei i = 0; i < count; ++i) {
        GLuint buffer = buffers ? buffers[i] : 0;
        if (buffer && !findBuffer(ctx, buffer)) {
            ERROR_RETURN(GL_INVALID_OPERATION);
            continue;
        }
        bindVertexBuffer(ctx, vao, first + i, buffer,
                         buffers ? offsets[i] : 0, buffers ? strides[i] : 0);
    }
}

void mglBindVertexBuffer(GLMContext ctx, GLuint bindingindex, GLuint buffer, GLintptr offset, GLsizei stride)
{
    ERROR_CHECK_RETURN(STATE_VAR(vertex_array_binding) != 0, GL_INVALID_OPERATION);
    VertexArray *vao = mglCurrentVAO(ctx, __func__);
    if (!vao) return;
    bindVertexBuffer(ctx, vao, bindingindex, buffer, offset, stride);
}

void mglBindVertexBuffers(GLMContext ctx, GLuint first, GLsizei count, const GLuint *buffers, const GLintptr *offsets, const GLsizei *strides)
{
    ERROR_CHECK_RETURN(STATE_VAR(vertex_array_binding) != 0, GL_INVALID_OPERATION);
    VertexArray *vao = mglCurrentVAO(ctx, __func__);
    if (!vao) return;
    bindVertexBuffers(ctx, vao, first, count, buffers, offsets, strides);
}

void mglVertexArrayVertexBuffer(GLMContext ctx, GLuint vaobj, GLuint bindingindex, GLuint buffer, GLintptr offset, GLsizei stride)
{
    VertexArray *vao = vaobj ? getVAO(ctx, vaobj) : NULL;
    ERROR_CHECK_RETURN(vao, GL_INVALID_OPERATION);
    bindVertexBuffer(ctx, vao, bindingindex, buffer, offset, stride);
}

void mglVertexArrayVertexBuffers(GLMContext ctx, GLuint vaobj, GLuint first, GLsizei count, const GLuint *buffers, const GLintptr *offsets, const GLsizei *strides)
{
    VertexArray *vao = vaobj ? getVAO(ctx, vaobj) : NULL;
    ERROR_CHECK_RETURN(vao, GL_INVALID_OPERATION);
    bindVertexBuffers(ctx, vao, first, count, buffers, offsets, strides);
}
