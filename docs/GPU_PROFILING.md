# GPU timing diagnostics

`MGL_GPU_PROFILE` is disabled by default:

- `1`: sample render vertex/fragment boundaries and compute/blit encoder boundaries using the device's timestamp counter set. Render descriptor copies prevent sampling attachments from leaking into later passes. Parallel render encoders are sampled as a single parent pass.
- `2`: record command buffer `GPUStartTime` / `GPUEndTime` only, without counter attachments or clock sampling. Use this to check the overhead of mode 1.

Both modes sample command buffers whose first encoder is created in swap buckets selected by `MGL_GPU_PROFILE_INTERVAL` (default `30`). Results are read asynchronously after completion; no diagnostic GPU waits are introduced. The `frame` field is that first-encoder swap count, not an application frame ID. Independently submitted upload/readback buffers may share that bucket.

`MGL_GPU_PROFILE_INTERVAL` controls this swap-bucket interval. It must be a
positive integer; the default is `30`, and invalid or non-positive values use
`30`. It is read only when GPU profiling is enabled. For a short hidden
benchmark diagnostic, set `MGL_GPU_PROFILE_INTERVAL=1` so every first-encoder
swap bucket is sampled. This interval value `1` is distinct from
`MGL_GPU_PROFILE=1`, which selects stage-boundary counter sampling. For Java,
both settings are available as `-DMGL_GPU_PROFILE=2 -DMGL_GPU_PROFILE_INTERVAL=1`
(or use profile mode `1` when stage timings are needed). The 2048
counter-sample limit per command buffer still applies.

`MGL GPU PASS` identifies the encoder creation site, target dimensions, and current GL context program/FBO. Utility copy/clear pipelines are identified by the site; their context program is not their Metal pipeline identity. Each command buffer has up to 2048 counter samples; additional encoders beyond that limit remain unmeasured.

Render `ms` is the envelope of its four stage timestamps. Vertex and fragment stages, and command buffer intervals, can overlap. Do not sum their envelopes to estimate a frame's GPU cost. Raw `vs_begin` / `vs_end` / `fs_begin` / `fs_end` permit interval unions. These intervals can still include scheduling/dependency waits and do not measure shader ALU utilization.

Counter intervals are converted with two CPU/GPU clock pairs. Metal's CPU timestamps are already nanoseconds; they must not be multiplied by the Mach timebase. See [Apple's timestamp conversion documentation](https://developer.apple.com/documentation/metal/converting-gpu-timestamps-into-cpu-time).

Profiling can affect scheduling and sampled frames. Use interval `1` only for
short diagnostics where every swap bucket is needed. Disable profiling for
formal performance comparisons; compare mode 1 with mode 2 and normal
performance summaries in the actual application before drawing conclusions.

## Consecutive fence experiment

`MGL_EMPTY_FENCE_REUSE=1` is opt-in and defaults off. After normal deferred-draw
replay, state processing and encoder closure, a fence may retain the same
submitted command buffers as a preceding fence when no new GPU command has
been encoded. Each GL Sync keeps independent retained references to both the
original fence buffer and its earlier in-flight buffer. The fresh writable
command buffer remains available for later GL commands.

A process-wide atomic generation changes before every render/parallel/compute/
blit encoder request, drawable presentation, or Metal event wait. Encoder
requests on independent upload/readback buffers also invalidate reuse. Failed
encoder requests conservatively invalidate it. This generation is only a
change detector; it does not synchronize command queues or contexts. New Metal
command-encoding entry points must advance it before encoding. The legacy
shared-event sync path always uses the original fence implementation.

Reuse also requires empty deferred draw batches, no open render encoder, a
writable current command buffer, and valid submitted cached buffers belonging
to the current queue. Errors or queue changes reject reuse. GPU timing is not
used to decide eligibility. The cache is accessed under the renderer lock;
unlocked recovery paths do not mutate it. Up to two command buffers remain
retained until a later fence refreshes the cache or the renderer is destroyed.

`make test-mapped-vertex` includes consecutive-fence lifetime, prior submission,
new draw, clear-only, mipmap and PBO-upload checks. Run the test with the flag
both `0` and `1`; these checks are separate from real-game performance evidence.

## Presentation timeline

`MGL_PRESENT_TIMELINE=1` enables a bounded diagnostic in the common drawable
acquisition and command-buffer commit paths. It defaults off and emits at most
8192 `MGL PRESENT TIMELINE` events. Optionally set
`MGL_PRESENT_TIMELINE_START_FILE` to an absolute path: events begin only while
that file exists, so loading and warmup can be excluded without restarting.
Both keys also accept Java `-D` properties. A completion/presentation callback
registered during capture may emit after the trigger file is removed.

Events correlate drawable acquisition, queued presentation, command-buffer
commit/completion, and drawable presentation using command-buffer identities,
commit sequence numbers and drawable IDs. `commit_begin` also reports its
semantic boundary: `present`, `fence`, `flush_submit`, `flush_finish`,
`texture_readback`, `parallel_group`, or `unspecified` for an unclassified caller.
These are renderer submission sites, not a trace of every application GL call.
CPU event `t`, Metal `GPUStartTime` /
`GPUEndTime`, and drawable `presentedTime` use host seconds. Callback arrival
can lag or reorder; use GPU/presentation timestamps for alignment. Command
buffer pointers may be reused: correlate them with their commit sequence and
time, rather than treating pointer identity as permanent.

No extra GPU waits or timestamp counter attachments are added. Logging and
callbacks still affect scheduling, so this is not a formal FPS measurement.
The acquisition events cover `ensureDrawableAvailableLocked:`; alternate
acquisition sites and direct upload/readback commits outside the common commit
helper are not covered. Missing GPU intervals do not prove an idle GPU, and
GPU intervals include dependency/scheduling waits. Disable this diagnostic for
performance comparisons.

## Direct integer-fetch sampling experiment

`MGL_RT_SAMPLE_FLIP=1` is opt-in. The runtime may bind original 2D render-target
storage for fragment resources whose accesses are exclusively integer
`texelFetch` operations supported by the private SPIR-V transform. The private
function constant reflects the integer row using the selected mip's height.
Mixed fetch/normalized-sampling resources keep the sampled mirror for all uses.

Normalized `1-v` reflection does not preserve exact `NEAREST` texel selection
at repeating texture boundaries; the runtime therefore excludes any resource
with normalized sample operations. See OpenGL 4.6 section 8.14.2 and the
`rtt_sample` boundary probes. IR acceptance alone is not runtime eligibility:
resource shape, active attachments, component swizzles and stored orientation
also gate direct access. Unsupported combinations keep the existing path.

`MGL_SAMPLE_FLIP_TRACE=1` reports IR candidate/rewrite counts. Together with
`MGL_RT_SAMPLE_COPY_AUDIT=1`, the audit records `direct` and `fallback` decisions
and their storage formats. Direct binding events are not counts of copies
saved. Disable both diagnostics when measuring costs.

## Sampled-copy audit

`MGL_RT_SAMPLE_COPY_AUDIT=1` records successful sampled-copy updates and vertex/
fragment sampled-copy binding decisions in swap buckets divisible by 30. It is
separate from GPU profiling, defaults off, and stops after 200,000 events.
The log includes storage identities, content versions, copied mip masks and
update reasons; no shader names or fixed resource IDs select the path.

Use `python3 tools/analyze_sampled_copy_audit.py game.log` to summarize it.
Overlapping mip copies without an observed binding are candidates for further
inspection, not proof of unused GPU work: bindings can be cached, and a recorded
binding does not prove an executed shader read. Sampling boundaries are unknown;
the analyzer never carries an unused-copy conclusion across frame boundaries.
Disable the audit for timing comparisons.

## Frame-rate measurement scope

MGL reuses the float-sampling mirror of a depth texture when its visible mip
window changes. Each sampling orientation tracks its own dirty mip levels.
Metal texture views expose the same mip range as the ordinary copy path.
Set `MGL_DEPTH_READ_DIRTY_MIPS=0` to disable incremental copies and mirror
reuse. `MGL_BUFFER_SYNC_AUDIT=1` records the copied level mask as
`MGL DEPTH MIP COPY` in sampled swap buckets.

`MGL_DEPTH_READ_DIRECT_MIPS=1` tries direct mip loads and stores on Apple7
and later GPU families. The kernel binds the source and destination
backings once per sampling orientation. Sampler-visible mip ranges still
use the same texture views. The depth-copy audit marks direct loads and
stores with `direct=1`.

`MGL_BUFFER_SYNC_AUDIT=1` logs successful buffer copies and indirect-count
readback synchronization every 60th renderer swap bucket after bucket 299.
`finish_ns` measures the synchronous Metal flush call including CPU submission,
GPU wait and renderer bookkeeping. It is not GPU execution time or a prediction
of how many milliseconds an optimization will save; adjacent waits can absorb
work that was previously waited on here. Disable the audit for cadence tests.

Small, unmapped UBOs can receive whole uploads by replacing their Metal
backing from published, explicitly flushed persistent upload storage.
Upload sources exposed to GPU writes, strict synchronization, and parallel
encoding use the synchronous copy path. Set `MGL_COPY_UPLOAD_REPLACE=0`
to disable replacement for UBOs.

The same approach applies when a destination has been used as an SSBO or
compute dispatch argument. Previously encoded GPU writes keep their old
backing, and the next dispatch sees the uploaded bytes. Partial copies and
destinations exposed through other backing aliases use the synchronous
copy path. Set `MGL_COPY_COMPUTE_UPLOAD_REPLACE=0` to disable replacement
for these destinations.

MGL can read an indexed triangle draw count from shared Metal storage once
its last tracked compute writer has completed. The read still flushes
deferred draw encoding first. Potential graphics writers and buffer aliases
that can write outside tracked compute bindings exclude that buffer. Unknown
or incomplete writers use the synchronous flush. The buffer audit reports
shortcut hits as `path=indirect_count_completed`. Its offset and value
identify the count. Set `MGL_INDIRECT_COUNT_COMPLETED_WRITER=0` to disable
the shortcut. The audit also records the supplied limit and the GPU count
as `path=indexed_count_bounds` for indexed indirect-count draws.

MGL tries GPU masking for a pending tracked compute writer on an eligible
indexed triangle draw with up to 1024 commands. Metal compute copies the
in-range commands and zeros the tail.
The draw uses the ordinary Metal indirect command path and its original
render pipeline. The audit records successful submissions as
`path=indexed_count_gpu_mask`. The completed-writer shortcut runs first.
Set `MGL_MASK_INDEXED_INDIRECT_COUNT=0` to disable GPU masking.

Historical numbers called FPS in this document were derived from timestamped
`MGL PERF` summaries, with 30 swap-boundary calls per emitted summary. They
measure renderer swap cadence, not Minecraft's F3 frame counter or completed
GPU presents. The summary counter is process-global and also runs on the normal
GL_NONE no-present path. A one-to-one mapping to application frames has not been
verified. Treat those values as comparative diagnostics, not proof that the
application or display achieved that frame rate. The measurement helper now
labels its output `renderer_swap_hz` rather than `fps`.

Minecraft 26.1.2 updates its F3 counter after `RenderSystem.flipFrame` and the
frame limiter, using completed `renderFrame` calls. Different averaging windows
can produce short-term differences, but sustained discrepancies require a
same-window comparison rather than assuming that explanation. Frozen/on and
unfrozen/off results must also be kept distinct. In particular, the reported
60.18 value was a frozen/on swap-cadence measurement, not a confirmed F3 result.

## Completed GLFW swap statistics

Enable `MGL_GLFW_FRAME_STATS=1`, or `-DMGL_GLFW_FRAME_STATS=1` in Java,
with the modified GLFW library. `[GLFW frame stats]` lines report completed
public GLFW swaps about every five seconds. For a measurement window, divide
**sum of frames by sum of elapsed seconds** after excluding menus, loading and
warmup. This is neither actual screen presentation nor Minecraft F3 FPS.

Frame-interval histogram buckets are 0.25 ms wide; percentile results from
these buckets are upper bounds. Keep frozen simulation and ordinary gameplay
results separate. Use the same camera, resolution, shader settings, time and
weather in each comparison, and repeat baselines to detect drift.

## Experiments and evidence

Sampled Metal mip views are reused by default on the ordinary encoding path.
The cache is bounded per GL texture and cleared when its Metal storage changes.
Set `MGL_DISABLE_SAMPLED_MIP_VIEW_CACHE=1` for a comparison with per-bind view
creation. The parallel encoding path uses per-bind creation.

Compatible linear RGBA8 and BGRA8 framebuffer texture copies can use an
ordered Metal blit instead of reading pixels back to the CPU. This path
requires separate single-sample 2D textures with matching formats and the
same top-origin row order. Set `MGL_DISABLE_GPU_COLOR_COPY_TEX_SUB_IMAGE=1`
to compare against the readback path.

- [Historical GPU and submission experiments](history/gpu-experiments-2026-10.md)
  preserve implementation notes, diagnostics and the limitations of old results.
- The sibling `../mgl-diagnostics/README.md` indexes local reports, measurements,
  tools and archived captures. These are local evidence, not repository assets.
- The generic workload harness is described in `benchmark/README.md` in a
  checkout with the benchmark changes. Synthetic frame costs are not game FPS.

Disable GPU profiling, capture, trace and copy verification for final performance
comparisons. Resource binding plans, packed uniform reuse and native depth
sampling remain separate opt-in experiments; argument buffers are a separate
mechanism selected according to resource requirements.
