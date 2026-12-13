/*
 * mgl_frame_activity.m
 * MGL
 *
 * Implementation of the Frame Activity Breadcrumb Subsystem.
 * See mgl_frame_activity.h for the API contract.
 *
 * Owns the 19 process-global atomic counters/snapshots used by the
 * black-screen / beachball watchdog.  The snapshot/reset helpers live in the
 * header (inline) so the swap path can read + clear the per-frame counters
 * without a function call.
 */

#import <Foundation/Foundation.h>
#import "mgl_frame_activity.h"

#include <stdatomic.h>
#include <stdlib.h>

#import "mgl_environment.h"
#import <QuartzCore/CAMediaTiming.h>
#include <unistd.h>

int mglPerfSummaryEnabled(void) { return mglDiagnostics()->perfSummary; }
int mglPerfLockTimingEnabled(void) { return mglDiagnostics()->perfLockTiming; }
uint64_t mglPerfSummaryInterval(void) { return mglDiagnostics()->perfSummaryInterval; }

uint64_t mglBufferSyncAuditFrame(void)
{
    if (!mglDiagnostics()->bufferSyncAudit) return 0;
    uint64_t frame = MGL_FRAME_LOAD(g_mglSwapCallCount);
    return frame >= 300 && frame % 60 == 0 ? frame : 0;
}

os_log_t mglSignpostLog = OS_LOG_DEFAULT;
int mglSignpostEnabled(void) { return mglDiagnostics()->signpost; }

/* Bounded presentation diagnostics. No waits or counter attachments are added.
 * CACurrentMediaTime, Metal GPU times and drawable.presentedTime use host seconds.
 * An optional trigger file keeps initialization/warmup outside the capture. */
int mglPresentTimelineEnabled(void)
{
    const MGLDiagnostics *options = mglDiagnostics();
    const char *trigger = options->timelineTrigger;
    return options->presentTimeline && (!trigger || access(trigger, F_OK) == 0);
}

void mglPresentTimeline(const char *event, const char *format, ...)
{
    static unsigned int events;
    unsigned int index = __atomic_fetch_add(&events, 1u, __ATOMIC_RELAXED);
    if (index >= 8192u) return;
    char fields[768];
    va_list args;
    va_start(args, format);
    vsnprintf(fields, sizeof(fields), format, args);
    va_end(args);
    fprintf(stderr, "MGL PRESENT TIMELINE event=%s t=%.9f seq=%u %s\n",
            event, CACurrentMediaTime(), index, fields);
}

void mglPackedArenaRecordEvent(int reused, unsigned long capacity)
{
    const MGLDiagnostics *options = mglDiagnostics();
    if (!options->traceArena && !options->perfSummary) return;
    static _Atomic(uint64_t) reuseCount = 0;
    static _Atomic(uint64_t) allocationCount = 0;
    uint64_t reuse = atomic_load_explicit(&reuseCount, memory_order_relaxed);
    uint64_t allocations = atomic_load_explicit(&allocationCount, memory_order_relaxed);
    if (reused) reuse = atomic_fetch_add_explicit(&reuseCount, 1u, memory_order_relaxed) + 1u;
    else allocations = atomic_fetch_add_explicit(&allocationCount, 1u, memory_order_relaxed) + 1u;
    uint64_t total = reuse + allocations;
    if (total <= 8u || (total % 256u) == 0u) {
        if (options->perfSummary) {
            NSLog(@"MGL PERF: packed_arena event=%s reuse=%llu new=%llu capacity=%lu",
                  reused ? "reuse" : "new",
                  (unsigned long long)reuse,
                  (unsigned long long)allocations,
                  (unsigned long)capacity);
        } else {
            fprintf(stderr, "MGL PACKED ARENA event=%s reuse=%llu new=%llu capacity=%lu\n",
                        reused ? "reuse" : "new",
                        (unsigned long long)reuse,
                        (unsigned long long)allocations,
                        (unsigned long)capacity);
        }
    }
}

void mglPlainUniformCacheRecordEvent(int hit)
{
    const MGLDiagnostics *options = mglDiagnostics();
    if (!options->traceArena && !options->perfSummary) return;
    static _Atomic(uint64_t) hitCount = 0;
    static _Atomic(uint64_t) missCount = 0;
    uint64_t hits = atomic_load_explicit(&hitCount, memory_order_relaxed);
    uint64_t misses = atomic_load_explicit(&missCount, memory_order_relaxed);
    if (hit) hits = atomic_fetch_add_explicit(&hitCount, 1u, memory_order_relaxed) + 1u;
    else misses = atomic_fetch_add_explicit(&missCount, 1u, memory_order_relaxed) + 1u;
    uint64_t total = hits + misses;
    if (total <= 8u || (total % 65536u) == 0u) {
        if (options->perfSummary) {
            NSLog(@"MGL PERF: plain_uniform_arena_cache event=%s hits=%llu misses=%llu",
                  hit ? "hit" : "miss",
                  (unsigned long long)hits,
                  (unsigned long long)misses);
        } else {
            fprintf(stderr, "MGL PLAIN UNIFORM ARENA CACHE event=%s hits=%llu misses=%llu\n",
                        hit ? "hit" : "miss",
                        (unsigned long long)hits,
                        (unsigned long long)misses);
        }
    }
}

/* === Last draw-call metadata === */

__thread int g_mglRecordingBufferBindings = 0;

_Atomic uint64_t g_mglLastDrawArraysCall       = 0;
_Atomic double   g_mglLastDrawArraysSeconds    = 0.0;
_Atomic uint64_t g_mglLastDrawElementsCall     = 0;
_Atomic double   g_mglLastDrawElementsSeconds  = 0.0;
_Atomic GLuint   g_mglLastDrawArraysProgram    = 0;
_Atomic GLuint   g_mglLastDrawArraysMode       = 0;
_Atomic GLsizei  g_mglLastDrawArraysCount      = 0;
_Atomic GLuint   g_mglLastDrawElementsProgram  = 0;
_Atomic GLuint   g_mglLastDrawElementsMode     = 0;
_Atomic GLsizei  g_mglLastDrawElementsCount    = 0;

/* === Per-frame counters === */

_Atomic uint64_t g_mglDrawArraysSinceSwap          = 0;
_Atomic uint64_t g_mglDrawElementsSinceSwap        = 0;
_Atomic uint64_t g_mglDrawArrayVerticesSinceSwap   = 0;
_Atomic uint64_t g_mglDrawElementIndicesSinceSwap  = 0;
_Atomic uint64_t g_mglDrawArraysSkippedSinceSwap   = 0;
_Atomic uint64_t g_mglDrawElementsSkippedSinceSwap = 0;
_Atomic uint64_t g_mglProcessDrawCallsSinceSwap    = 0;

/* === Swap path metadata === */

_Atomic uint64_t g_mglSwapCallCount   = 0;
_Atomic double   g_mglLastSwapSeconds = 0.0;

/* === Performance counters === */

_Atomic uint64_t g_mglDrawDirectSinceSwap        = 0;
_Atomic uint64_t g_mglDrawMDISinceSwap           = 0;
_Atomic uint64_t g_mglDrawStreamMergedSinceSwap  = 0;
_Atomic uint64_t g_mglDrawSkippedSinceSwap       = 0;
_Atomic uint64_t g_mglBatchesDirectSinceSwap     = 0;
_Atomic uint64_t g_mglBatchesMDISinceSwap        = 0;
_Atomic uint64_t g_mglBatchesStreamMergedSinceSwap = 0;
_Atomic uint64_t g_mglPipelineCacheHitsSinceSwap    = 0;
_Atomic uint64_t g_mglPipelineCacheMissesSinceSwap  = 0;
_Atomic uint64_t g_mglPipelineCacheEvictionsSinceSwap = 0;
_Atomic uint64_t g_mglShaderCompilesSinceSwap      = 0;
_Atomic double   g_mglShaderCompileTimeSinceSwap   = 0.0;
_Atomic uint64_t g_mglSetVertexBufferCallsSinceSwap    = 0;
_Atomic uint64_t g_mglSetFragmentBufferCallsSinceSwap  = 0;
_Atomic uint64_t g_mglSetRenderPipelineStateCallsSinceSwap = 0;
_Atomic uint64_t g_mglSetVertexBufferSkipsSinceSwap    = 0;
_Atomic uint64_t g_mglSetFragmentBufferSkipsSinceSwap  = 0;
_Atomic uint64_t g_mglSetRenderPipelineStateSkipsSinceSwap = 0;
_Atomic uint64_t g_mglEncoderCreationsSinceSwap        = 0;
_Atomic uint64_t g_mglEncoderFBORotationsSinceSwap     = 0;
_Atomic uint64_t g_mglParallelGroupsSinceSwap          = 0;
_Atomic uint64_t g_mglParallelGroupBatchesSinceSwap     = 0;
_Atomic uint64_t g_mglLargestParallelGroupSinceSwap     = 0;
_Atomic uint64_t g_mglParallelEncodeEligibleBatchesSinceSwap = 0;
_Atomic uint64_t g_mglMergeRejectStateDiffersSinceSwap   = 0;
_Atomic uint64_t g_mglMergeRejectBufferHazardSinceSwap   = 0;
_Atomic uint64_t g_mglMergeRejectUnsafeBuiltinSinceSwap  = 0;
_Atomic uint64_t g_mglMergeRejectExcludedLayoutSinceSwap = 0;
_Atomic uint64_t g_mglMergeRejectAppendFailedSinceSwap   = 0;
_Atomic double   g_mglLockWaitTimeSinceSwap   = 0.0;
_Atomic double   g_mglLockHoldTimeSinceSwap   = 0.0;

/* === Stage 1 CPU audit counters === */

_Atomic uint64_t g_mglDepthStencilStateCreatesSinceSwap   = 0;
_Atomic uint64_t g_mglDepthStencilStateSkipsSinceSwap     = 0;
_Atomic uint64_t g_mglSnapshotBytesAllocatedSinceSwap     = 0;
_Atomic uint64_t g_mglSnapshotAllocationCountSinceSwap    = 0;
_Atomic uint64_t g_mglReplayMemcpyCountSinceSwap          = 0;
_Atomic uint64_t g_mglHazardActiveBindingsSinceSwap       = 0;
_Atomic uint64_t g_mglHazardRangeCountSinceSwap           = 0;
_Atomic uint64_t g_mglHazardOverflowFlushesSinceSwap      = 0;
_Atomic uint64_t g_mglPSODedupHitsSinceSwap               = 0;
_Atomic uint64_t g_mglPSODedupMissesSinceSwap             = 0;
_Atomic uint64_t g_mglFlushTotalSinceSwap                 = 0;
_Atomic uint64_t g_mglFlushReasonBindTextureSinceSwap     = 0;
_Atomic uint64_t g_mglFlushReasonBindBufferSinceSwap      = 0;
_Atomic uint64_t g_mglFlushReasonTexWriteSinceSwap        = 0;
_Atomic uint64_t g_mglFlushReasonBufferRangeSinceSwap     = 0;
_Atomic uint64_t g_mglFlushReasonActiveTexWarSinceSwap    = 0;
_Atomic uint64_t g_mglFlushReasonCapacitySinceSwap        = 0;
_Atomic uint64_t g_mglFlushReasonOtherSinceSwap           = 0;
_Atomic uint64_t g_mglSameKeyRestoreSkipsSinceSwap        = 0;
_Atomic uint64_t g_mglSameKeyOracleWouldSkipSinceSwap     = 0;
_Atomic uint64_t g_mglDirtyKeyDeltaNarrowSinceSwap        = 0;
_Atomic uint64_t g_mglBatchesReplayedSinceSwap            = 0;

#include <mach/mach_time.h>

void mglPrintPerfSummary(double frame_interval_ms)
{
    if (!mglPerfSummaryEnabled()) return;
    static _Atomic uint64_t s_perf_summary_print_count = 0;
    uint64_t hit = atomic_fetch_add_explicit(&s_perf_summary_print_count, 1, memory_order_relaxed) + 1;
    uint64_t interval = mglPerfSummaryInterval();
    if (interval > 1 && (hit % interval) != 0) {
        return;
    }

    MGLPerfCounters c = mglSnapshotPerfCounters();

    /* One concise line per frame */
    NSLog(@"MGL PERF: frame=%.1fms | draws: dir=%llu mdi=%llu sm=%llu skip=%llu | "
          @"batches: d=%llu m=%llu sm=%llu | pipe: hit=%llu miss=%llu evict=%llu | "
          @"shaders: %llu/%.1fms | enc: vb=%llu(%llu skip) fb=%llu(%llu skip) ps=%llu(%llu skip) | "
          @"encoder: new=%llu fboRot=%llu | "
          @"pgrp: g=%llu batches=%llu max=%llu elig=%llu | "
          @"merge rej: sd=%llu bh=%llu ub=%llu el=%llu af=%llu | "
          @"lock: wait=%.1fms hold=%.1fms | "
          @"ds: creates=%llu skips=%llu | "
          @"snap: bytes=%llu allocs=%llu | "
          @"replay: memcpy=%llu same_key_skip=%llu delta_narrow=%llu batches=%llu oracle=%llu | "
          @"hazard: active=%llu ranges=%llu overflow=%llu | "
          @"pso_dedup: hits=%llu misses=%llu",
          frame_interval_ms,
          c.draw_direct, c.draw_mdi, c.draw_stream_merged, c.draw_skipped,
          c.batches_direct, c.batches_mdi, c.batches_stream_merged,
          c.pipeline_cache_hits, c.pipeline_cache_misses, c.pipeline_cache_evictions,
          c.shader_compiles, c.shader_compile_time * 1000.0,
          c.set_vertex_buffer_calls, c.set_vertex_buffer_skips,
          c.set_fragment_buffer_calls, c.set_fragment_buffer_skips,
          c.set_render_pipeline_state_calls, c.set_render_pipeline_state_skips,
          c.encoder_creations, c.encoder_fbo_rotations,
          c.parallel_groups, c.parallel_group_batches, c.largest_parallel_group,
          c.parallel_encode_eligible_batches,
          c.merge_reject_state_differs, c.merge_reject_buffer_hazard,
          c.merge_reject_unsafe_builtin, c.merge_reject_excluded_layout,
          c.merge_reject_append_failed,
          c.lock_wait_time * 1000.0, c.lock_hold_time * 1000.0,
          c.ds_state_creates, c.ds_state_skips,
          c.snapshot_bytes_allocated, c.snapshot_allocation_count,
          c.replay_memcpy_count, c.same_key_restore_skips, c.dirty_key_delta_narrow,
          c.batches_replayed, c.same_key_oracle_would_skip,
          c.hazard_active_bindings, c.hazard_range_count, c.hazard_overflow_flushes,
          c.pso_dedup_hits, c.pso_dedup_misses);
    NSLog(@"MGL PERF2: flush: total=%llu bindTex=%llu bindBuf=%llu texW=%llu bufR=%llu war=%llu cap=%llu other=%llu",
          c.flush_total, c.flush_bind_texture, c.flush_bind_buffer, c.flush_tex_write,
          c.flush_buffer_range, c.flush_active_tex_war, c.flush_capacity, c.flush_other);

    if (frame_interval_ms > 33.0) {
        NSLog(@"MGL PERF SLOW FRAME: %.1fms — see counters above for breakdown", frame_interval_ms);
    }
}
