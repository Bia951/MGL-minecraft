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
 * fence.c
 * MGL
 *
 */

#include <strings.h>
#include <time.h>

#include "glm_context.h"
#include "draw_command.h"
#include "mgl_trace_log.h"

Sync *newSync(GLMContext ctx)
{
    Sync *ptr;

    ptr = (Sync *)malloc(sizeof(Sync));
    // CRITICAL SECURITY FIX: Check malloc result instead of using assert()
    if (!ptr) {
        fprintf(stderr, "MGL SECURITY ERROR: Failed to allocate memory for Sync\n");
        return NULL;
    }

    bzero(ptr, sizeof(Sync));

    ptr->name = STATE(sync_name)++;

    return ptr;
}

int isSync(GLMContext ctx, GLsync sync)
{
    if (sync->name < STATE(sync_name))
        return 1;

    return 0;
}

static uint64_t mglElapsedMonotonicNanoseconds(struct timespec start,
                                              struct timespec end)
{
    time_t seconds = end.tv_sec - start.tv_sec;
    long nanoseconds = end.tv_nsec - start.tv_nsec;
    if (nanoseconds < 0) {
        seconds--;
        nanoseconds += 1000000000L;
    }
    if (seconds < 0) {
        return 0u;
    }

    uint64_t sec = (uint64_t)seconds;
    uint64_t nsec = (uint64_t)nanoseconds;
    if (sec > (UINT64_MAX - nsec) / 1000000000ull) {
        return UINT64_MAX;
    }
    return sec * 1000000000ull + nsec;
}

GLsync mglFenceSync(GLMContext ctx, GLenum condition, GLbitfield flags)
{
    Sync *ptr;

    /* GL 4.6 §5.3: condition must be GL_SYNC_GPU_COMMANDS_COMPLETE */
    if (condition != GL_SYNC_GPU_COMMANDS_COMPLETE)
    {
        ERROR_RETURN(GL_INVALID_ENUM);
        return NULL;
    }

    /* GL 4.6 §5.3: flags must be zero */
    if (flags != 0)
    {
        ERROR_RETURN(GL_INVALID_VALUE);
        return NULL;
    }

    ptr = newSync(ctx);

    ctx->mtl_funcs.mtlGetSync(ctx, ptr);

    return ptr;
}


GLboolean mglIsSync(GLMContext ctx, GLsync sync)
{
    if (sync == NULL)
    {
        return false;
    }

    return isSync(ctx, sync);
}

void mglDeleteSync(GLMContext ctx, GLsync sync)
{
    if (isSync(ctx, sync) == GL_FALSE)
    {
        // CRITICAL FIX: Handle invalid sync gracefully instead of crashing
        fprintf(stderr, "MGL ERROR: Attempting to delete invalid sync object %p\n", sync);
        return;
    }

    /* Release the fence's retained Metal resources WITHOUT blocking. Per the
     * GL spec, glDeleteSync does not require a GPU wait. Metal retains in-flight
     * command buffers internally, so releasing our reference here is safe and
     * avoids a leak without stalling on GPU completion. */
    mglTraceLogExternal("MGL TRACE DeleteSync sync=%u cb=%p prior=%p",
                        sync->name, sync->mtl_command_buffer, sync->mtl_prior_command_buffer);

    if (ctx->mtl_funcs.mtlReleaseSync) {
        ctx->mtl_funcs.mtlReleaseSync(ctx, sync);
    } else if (sync->mtl_command_buffer || sync->mtl_event || sync->mtl_prior_command_buffer) {
        /* Fallback: blocking release if the non-blocking entry is unavailable. */
        ctx->mtl_funcs.mtlWaitForSync(ctx, sync);
    }

    free(sync);
}

GLenum  mglClientWaitSync(GLMContext ctx, GLsync sync, GLbitfield flags, GLuint64 timeout)
{
    if (flags & ~GL_SYNC_FLUSH_COMMANDS_BIT)
    {
        // CRITICAL FIX: Handle invalid flags gracefully instead of crashing
        fprintf(stderr, "MGL ERROR: Invalid sync flags 0x%x, only GL_SYNC_FLUSH_COMMANDS_BIT allowed\n", flags);
        return GL_INVALID_VALUE;
    }

    if (isSync(ctx, sync) == GL_FALSE)
    {
        // CRITICAL FIX: Handle invalid sync gracefully instead of crashing
        fprintf(stderr, "MGL ERROR: Invalid sync object %p passed to client wait sync\n", sync);
        return GL_INVALID_VALUE;
    }

    /* GL_ALREADY_SIGNALED: the fence had already completed at call time, so no
     * wait is performed. mtlGetSyncStatus reports GL_SIGNALED when the retained
     * command buffer has completed or when there is no CB to wait on. */
    if (ctx->mtl_funcs.mtlGetSyncStatus &&
        ctx->mtl_funcs.mtlGetSyncStatus(ctx, sync) == GL_SIGNALED)
    {
        mglTraceLogExternal("MGL TRACE ClientWaitSync sync=%u timeout=%llu result=ALREADY_SIGNALED cb=%p prior=%p",
                            sync->name, (unsigned long long)timeout,
                            sync->mtl_command_buffer, sync->mtl_prior_command_buffer);
        return GL_ALREADY_SIGNALED;
    }

    /* timeout == 0 is a non-blocking probe: return immediately without waiting. */
    if (timeout == 0)
    {
        mglTraceLogExternal("MGL TRACE ClientWaitSync sync=%u timeout=0 result=TIMEOUT_EXPIRED cb=%p prior=%p",
                            sync->name,
                            sync->mtl_command_buffer, sync->mtl_prior_command_buffer);
        return GL_TIMEOUT_EXPIRED;
    }

    /* Finite timeout: mtlWaitForSync blocks via waitUntilCompleted (which has no
     * timeout), so to honor a bounded timeout we poll the non-blocking status
     * with short sleeps up to the timeout, returning GL_TIMEOUT_EXPIRED if the
     * fence does not complete in time. */
    if (ctx->mtl_funcs.mtlGetSyncStatus)
    {
        const uint64_t poll_interval_ns = 50000; /* 50 us */
        struct timespec start_time;
        clock_gettime(CLOCK_MONOTONIC, &start_time);

        for (;;)
        {
            if (ctx->mtl_funcs.mtlGetSyncStatus(ctx, sync) == GL_SIGNALED)
            {
                struct timespec now;
                clock_gettime(CLOCK_MONOTONIC, &now);
                uint64_t elapsed_ns = mglElapsedMonotonicNanoseconds(start_time, now);
                mglTraceLogExternal("MGL TRACE ClientWaitSync sync=%u timeout=%llu result=CONDITION_SATISFIED pollNs=%llu cb=%p prior=%p",
                                    sync->name, (unsigned long long)timeout,
                                    (unsigned long long)elapsed_ns,
                                    sync->mtl_command_buffer, sync->mtl_prior_command_buffer);
                return GL_CONDITION_SATISFIED;
            }

            struct timespec now;
            clock_gettime(CLOCK_MONOTONIC, &now);
            uint64_t elapsed_ns = mglElapsedMonotonicNanoseconds(start_time, now);
            if (elapsed_ns >= timeout) {
                break;
            }

            uint64_t remaining_ns = timeout - elapsed_ns;
            uint64_t sleep_ns = remaining_ns < poll_interval_ns
                ? remaining_ns : poll_interval_ns;
            struct timespec sleep_time = {
                .tv_sec = (time_t)(sleep_ns / 1000000000ull),
                .tv_nsec = (long)(sleep_ns % 1000000000ull)
            };
            nanosleep(&sleep_time, NULL);
            /* EINTR returns to the loop so both status and the real deadline
             * are checked again; requested sleep is never counted as elapsed. */
        }

        /* Final completion check at/after the monotonic deadline. */
        if (ctx->mtl_funcs.mtlGetSyncStatus(ctx, sync) == GL_SIGNALED)
        {
            mglTraceLogExternal("MGL TRACE ClientWaitSync sync=%u timeout=%llu result=CONDITION_SATISFIED final=1 cb=%p prior=%p",
                                sync->name, (unsigned long long)timeout,
                                sync->mtl_command_buffer, sync->mtl_prior_command_buffer);
            return GL_CONDITION_SATISFIED;
        }

        mglTraceLogExternal("MGL TRACE ClientWaitSync sync=%u timeout=%llu result=TIMEOUT_EXPIRED cb=%p prior=%p",
                            sync->name, (unsigned long long)timeout,
                            sync->mtl_command_buffer, sync->mtl_prior_command_buffer);
        return GL_TIMEOUT_EXPIRED;
    }

    /* Fallback (no status query available): block until the fence completes.
     *
     * MGL_SYNC_STRICT: fence wait 已通过 mtlWaitForSync (waitUntilCompleted)
     * 完成保守同步，无需额外 strict 分支。 */
    ctx->mtl_funcs.mtlWaitForSync(ctx, sync);
    return GL_CONDITION_SATISFIED;
}

void mglWaitSync(GLMContext ctx, GLsync sync, GLbitfield flags, GLuint64 timeout)
{
    if (isSync(ctx, sync) == GL_FALSE)
    {
        // CRITICAL FIX: Handle invalid sync gracefully instead of crashing
        fprintf(stderr, "MGL ERROR: Invalid sync object %p passed to wait sync\n", sync);
        return;
    }

    if (timeout != GL_TIMEOUT_IGNORED) {
        // CRITICAL FIX: Handle invalid timeout gracefully instead of crashing
        fprintf(stderr, "MGL ERROR: Server wait sync timeout must be GL_TIMEOUT_IGNORED, got 0x%llx\n", timeout);
        // Continue with GL_TIMEOUT_IGNORED behavior
    }

    /* mtlWaitForSync now blocks via waitUntilCompleted on the retained command
     * buffer, satisfying the GL spec requirement that glWaitSync block until the
     * fence's insertion-point-prior commands have completed on the GPU.
     *
     * MGL_SYNC_STRICT: fence wait 已通过 mtlWaitForSync (waitUntilCompleted)
     * 完成保守同步，无需额外 strict 分支。 */
    ctx->mtl_funcs.mtlWaitForSync(ctx, sync);
}

void mglGetSynciv(GLMContext ctx, GLsync sync, GLenum pname, GLsizei count, GLsizei *length, GLint *values)
{
    if (isSync(ctx, sync) == GL_FALSE)
    {
        // CRITICAL FIX: Handle invalid sync gracefully instead of crashing
        fprintf(stderr, "MGL ERROR: Invalid sync object %p passed to get sync iv\n", sync);
        if (length) *length = 0;
        return;
    }

    // CRITICAL FIX: count is the number of elements the caller allocated in values.
    // Per OpenGL spec, only one value is returned per pname. length is an OUTPUT parameter.
    if (!count || count < 0) {
        fprintf(stderr, "MGL ERROR: Invalid count %d in get sync iv\n", count);
        if (length) *length = 0;
        return;
    }
    if (!values) {
        fprintf(stderr, "MGL ERROR: NULL values pointer in get sync iv\n");
        if (length) *length = 0;
        return;
    }

    // Only write one value per pname per the OpenGL spec
    switch(pname)
    {
        case GL_OBJECT_TYPE:
            *values = GL_SYNC_FENCE;
            break;

        case GL_SYNC_STATUS:
            /* Non-blocking status query. Report GL_SIGNALED when the retained
             * command buffer has completed (or there is no CB to wait on);
             * otherwise GL_UNSIGNALED. Does not block. Falls back to the
             * void*-null check if the backend status entry is unavailable. */
            if (ctx->mtl_funcs.mtlGetSyncStatus) {
                *values = ctx->mtl_funcs.mtlGetSyncStatus(ctx, sync);
            } else {
                *values = (sync->mtl_command_buffer == NULL && sync->mtl_event == NULL)
                          ? GL_SIGNALED : GL_UNSIGNALED;
            }
            break;

        case GL_SYNC_CONDITION:
            *values = GL_SYNC_GPU_COMMANDS_COMPLETE;
            break;

        case GL_SYNC_FLAGS:
            *values = 0;
            break;

        default:
            // CRITICAL FIX: Handle unknown sync parameters gracefully instead of crashing
            fprintf(stderr, "MGL ERROR: Unknown sync parameter 0x%x in get sync iv\n", pname);
            *values = 0;
            break;
    }

    if (length) *length = 1;
}

void mglTextureBarrier(GLMContext ctx)
{
    if (!ctx) {
        return;
    }

    if (ctx->mtl_funcs.mtlMemoryBarrier) {
        ctx->mtl_funcs.mtlMemoryBarrier(ctx);
    } else {
        mglFlushCommandBuffer(ctx);
    }
}

static bool mglHasPersistentReadShadow(const Buffer *buffer)
{
    return buffer && buffer->mapped && !buffer->shared_persistent_read &&
        (buffer->access_flags & GL_MAP_PERSISTENT_BIT) &&
        (buffer->access_flags & GL_MAP_READ_BIT) && buffer->mapped_length > 0;
}

static void mglCheckPersistentReadShadow(GLuint name, void *data, void *user)
{
    (void)name;
    bool *found = user;
    if (!*found && mglHasPersistentReadShadow(data)) *found = true;
}

static void mglRefreshPersistentReadMapping(GLuint name, void *data, void *user)
{
    (void)name;
    Buffer *buffer = data;
    GLMContext ctx = user;
    if (!mglHasPersistentReadShadow(buffer) || !ctx->mtl_funcs.mtlMapUnmapBuffer) return;
    /* The map address remains stable; refresh its CPU shadow after the
     * command buffer has completed. This also covers unbound copy targets. */
    ctx->mtl_funcs.mtlMapUnmapBuffer(ctx, buffer,
        (size_t)buffer->mapped_offset, (size_t)buffer->mapped_length,
        GL_READ_ONLY, true);
}

void mglMemoryBarrier(GLMContext ctx, GLbitfield barriers)
{
    const GLbitfield valid_barriers =
        GL_VERTEX_ATTRIB_ARRAY_BARRIER_BIT |
        GL_ELEMENT_ARRAY_BARRIER_BIT |
        GL_UNIFORM_BARRIER_BIT |
        GL_TEXTURE_FETCH_BARRIER_BIT |
        GL_SHADER_IMAGE_ACCESS_BARRIER_BIT |
        GL_COMMAND_BARRIER_BIT |
        GL_PIXEL_BUFFER_BARRIER_BIT |
        GL_TEXTURE_UPDATE_BARRIER_BIT |
        GL_BUFFER_UPDATE_BARRIER_BIT |
        GL_CLIENT_MAPPED_BUFFER_BARRIER_BIT |
        GL_FRAMEBUFFER_BARRIER_BIT |
        GL_TRANSFORM_FEEDBACK_BARRIER_BIT |
        GL_ATOMIC_COUNTER_BARRIER_BIT |
        GL_SHADER_STORAGE_BARRIER_BIT;

    if (barriers != GL_ALL_BARRIER_BITS && (barriers & ~valid_barriers))
    {
        // extra bits...
        ERROR_RETURN(GL_INVALID_VALUE);
    }

    if (!ctx) {
        return;
    }

    if (barriers == 0) {
        return;
    }

    bool needsReadShadowRefresh = false;
    if (barriers & GL_CLIENT_MAPPED_BUFFER_BARRIER_BIT) {
        mglHashTableForEach(&ctx->state.buffer_table, mglCheckPersistentReadShadow, &needsReadShadowRefresh);
    }
    /* A shared persistent mapping becomes readable after the client's
     * subsequent fence or glFinish. Shadow mappings still need a refresh. */
    if (ctx->sync_strict || barriers == GL_ALL_BARRIER_BITS || needsReadShadowRefresh) {
        mglFlushCommandBuffer(ctx);
        if (ctx->mtl_funcs.mtlFlush) {
            ctx->mtl_funcs.mtlFlush(ctx, true);
        }
    } else if (ctx->mtl_funcs.mtlMemoryBarrier) {
        ctx->mtl_funcs.mtlMemoryBarrier(ctx);
    } else {
        /* Preserve correctness if a backend has not installed the nonblocking
         * encoder-boundary entry point. */
        mglFlushCommandBuffer(ctx);
        if (ctx->mtl_funcs.mtlFlush) {
            ctx->mtl_funcs.mtlFlush(ctx, true);
        }
    }

    if (needsReadShadowRefresh) {
        mglHashTableForEach(&ctx->state.buffer_table, mglRefreshPersistentReadMapping, ctx);
    }

    /* Storage image (imageStore) writes go directly to the GPU Metal texture.
     * Without marking the texture/level as metal_data_authoritative, subsequent
     * glGetTexImage calls read stale CPU cached data (lvl->data) instead of
     * the GPU-written pixels.  Per the GL 4.6 spec, GL_SHADER_IMAGE_ACCESS_BARRIER_BIT
     * and GL_TEXTURE_UPDATE_BARRIER_BIT both guarantee that later texture reads
     * observe prior shader image writes, so flip the authoritative flag on
     * every currently-bound image unit's texture here.  The flag is cleared
     * again by any subsequent CPU-side texture upload (glTexSubImage/glTexImage). */
    GLbitfield image_relevant_bits =
        GL_SHADER_IMAGE_ACCESS_BARRIER_BIT | GL_TEXTURE_UPDATE_BARRIER_BIT;
    if (barriers == GL_ALL_BARRIER_BITS || (barriers & image_relevant_bits))
    {
        GLuint max_units = ctx->state.var.max_image_units;
        for (GLuint i = 0; i < max_units && i < TEXTURE_UNITS; i++) {
            ImageUnit *iu = &ctx->state.image_units[i];
            Texture *tex = iu->tex;
            if (!tex || !tex->faces[0].levels) {
                continue;
            }
            if (iu->level >= (GLint)tex->num_levels) {
                continue;
            }
            tex->metal_data_authoritative = GL_TRUE;
            tex->faces[0].levels[iu->level].metal_data_authoritative = GL_TRUE;
        }
    }
}

void mglMemoryBarrierByRegion(GLMContext ctx, GLbitfield barriers)
{

    if (barriers != GL_ALL_BARRIER_BITS &&
        (barriers & ~(GL_ATOMIC_COUNTER_BARRIER_BIT | GL_FRAMEBUFFER_BARRIER_BIT | GL_SHADER_IMAGE_ACCESS_BARRIER_BIT | GL_SHADER_STORAGE_BARRIER_BIT | GL_TEXTURE_FETCH_BARRIER_BIT | GL_UNIFORM_BARRIER_BIT)))
    {
        ERROR_RETURN(GL_INVALID_VALUE);
        return;
    }

    mglMemoryBarrier(ctx, barriers);
}
