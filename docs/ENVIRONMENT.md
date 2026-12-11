# Environment Variables & Runtime Switches

MGL reads configuration from process environment variables. For profiling and selected renderer switches, you can also:

- Place `MGL_NAME=VALUE` entries (one per line) in an `mgl.env` file beside `libmgl.dylib` (process environment takes precedence).
- Pass Java system properties (`-DMGL_NAME=VALUE`) when running under a JVM.

> **Important:** Some diagnostic flags (such as `MGL_VERIFY_VBO_STALE`) check for variable *existence* rather than numeric value, meaning `=0` still enables them. For formal performance measurements, **unset** all trace, capture, audit, profiling, and verification variables.

---

## 1. Trace Logging

Trace output (`MGL TRACE`, `MGL DUMP`, shader interface dumps) writes to `mgl-trace-<pid>.log` next to `libmgl.dylib`. `MGL ERROR` and `MGL WARNING` remain on the standard log path.

| Variable | Default | Description |
| --- | --- | --- |
| `MGL_TRACE_LOG` | off | Enable trace file output (`1`). |
| `MGL_TRACE_LOG_STDERR` | off | Mirror trace output to `stderr` (`1`). |
| `MGL_TRACE_LOG_DRAW` | off | Log draw calls and deferred draw-replay diagnostics (`1`). |
| `MGL_TRACE_LOG_RESOURCES` | off | Log detailed buffer, texture, and sampler binding diagnostics (`1`). |
| `MGL_TRACE_LOG_GUI` | off | Log GUI-related diagnostics (`1`). |
| `MGL_TRACE_LOG_PROGRAMS` | unset | Restrict detailed tracing to specific program IDs (comma, space, semicolon, or colon separated, e.g. `91,92,93`). |

---

## 2. Profiling & Diagnostics

Disable all flags in this section during formal A/B performance comparisons. See [GPU_PROFILING.md](GPU_PROFILING.md) for usage and interpretation.

| Variable | Default | Description |
| --- | --- | --- |
| `MGL_GPU_PROFILE` | `0` | `1`: sample vertex/fragment and compute/blit encoder timestamps via Metal counter sets. `2`: record command buffer `GPUStartTime`/`GPUEndTime` only. |
| `MGL_GPU_PROFILE_INTERVAL` | `30` | Swap-bucket sampling cadence (positive integer; invalid values fall back to `30`). Use `1` for short hidden benchmark diagnostics. |
| `MGL_PRESENT_TIMELINE` | `0` | Emit up to 8192 `MGL PRESENT TIMELINE` events correlating drawable acquisition, commit, completion, and presentation. |
| `MGL_PRESENT_TIMELINE_START_FILE` | unset | Absolute path to a trigger file; timeline events are emitted only while the file exists. |
| `MGL_GLFW_FRAME_STATS` | `0` | Emit `[GLFW frame stats]` lines from modified GLFW roughly every 5 seconds. |
| `MGL_RT_SAMPLE_COPY_AUDIT` | `0` | Log sampled-copy updates and binding decisions every 30th swap bucket (capped at 200,000 events). Summarize with `tools/analyze_sampled_copy_audit.py`. |
| `MGL_BUFFER_SYNC_AUDIT` | `0` | Log buffer copies, depth mip copies, and indirect-count readback syncs every 60th swap bucket after bucket 299. |
| `MGL_SAMPLE_FLIP_TRACE` | `0` | Report SPIR-V candidate/rewrite counts for `MGL_RT_SAMPLE_FLIP`. |

---

## 3. Default-On Renderer Optimizations

These optimizations are enabled by default. Set the corresponding variable to disable them for A/B comparison or regression isolation.

| Variable | Default | Disable With | Behavior |
| --- | --- | --- | --- |
| `MGL_SPARSE_VERTEX_SIGNATURE` | on | `0` | Hash only configured vertex attributes and buffer layout slots in the PSO cache key, avoiding allocation of unused Metal descriptor objects. |
| `MGL_EARLY_SAMPLE_PREFLIGHT` | on | `0` | Prepare sampled resource uploads and color/depth mirrors before opening a new framebuffer render encoder, avoiding premature encoder splits. |
| `MGL_DEFER_DRAWABLE_ACQUIRE` | on | `0` | Defer `CAMetalLayer` drawable acquisition until the default framebuffer is touched or swap presents. |
| `MGL_DEPTH_READ_DIRTY_MIPS` | on | `0` | Reuse float-sampling mirrors for depth textures across mip-window changes and update only dirty mip levels. |
| `MGL_COPY_UPLOAD_REPLACE` | on | `0` | Satisfy whole-buffer uploads to small unmapped UBOs by replacing their Metal backing from flushed persistent upload storage. |
| `MGL_COPY_COMPUTE_UPLOAD_REPLACE` | on | `0` | Same backing-replacement path for destinations used as SSBOs or compute dispatch arguments (partial copies and aliased targets still use synchronous copies). |
| `MGL_INDIRECT_COUNT_COMPLETED_WRITER` | on | `0` | Read indexed triangle draw counts from shared Metal storage without a synchronous flush once the last tracked compute writer has completed. |
| `MGL_MASK_INDEXED_INDIRECT_COUNT` | on | `0` | Use a Metal compute pass to mask out-of-range commands (up to 1024 commands) for pending tracked compute writers on indexed triangle indirect-count draws. |
| `MGL_DISABLE_SAMPLED_MIP_VIEW_CACHE` | off (cache on) | `1` | Disable per-texture caching of sampled Metal mip views on the ordinary encoding path. |
| `MGL_DISABLE_GPU_COLOR_COPY_TEX_SUB_IMAGE` | off (blit on) | `1` | Fall back to CPU readback instead of ordered Metal blit for compatible single-sample 2D RGBA8/BGRA8 framebuffer texture copies. |

---

## 4. Opt-In Experimental Flags

These features default to **off** and are intended for targeted testing or A/B evaluation.

| Variable | Default | Description |
| --- | --- | --- |
| `MGL_EMPTY_FENCE_REUSE` | `0` | Allow consecutive `glFenceSync` calls with no intervening GPU commands to retain the previously submitted command buffers instead of committing empty ones. Invalidation is tracked via an atomic generation counter advanced before every encoder request, present, or event wait. Verify with `make test-mapped-vertex` (both `0` and `1`). |
| `MGL_RT_SAMPLE_FLIP` | `0` | Bind original 2D render-target storage directly (skipping the sampled mirror) when a fragment resource is accessed exclusively via supported integer `texelFetch` operations, flipping the row via a private SPIR-V transform. Resources with normalized sampling always keep the mirror to preserve OpenGL 4.6 §8.14.2 `NEAREST` boundary semantics. |
| `MGL_DEPTH_READ_DIRECT_MIPS` | `0` | Attempt direct mip load/store kernels for depth mirrors on Apple7+ GPUs instead of per-mip views. Marked `direct=1` in `MGL_BUFFER_SYNC_AUDIT`. |
| `MGL_ARGUMENT_BUFFERS` | auto | Override automatic argument buffer selection (e.g. `0` to force direct binding). |
