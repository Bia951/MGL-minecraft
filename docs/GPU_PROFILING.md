# GPU timing diagnostics

`MGL_GPU_PROFILE` is disabled by default:

- `1`: sample render vertex/fragment boundaries and compute/blit encoder boundaries using the device's timestamp counter set. Render descriptor copies prevent sampling attachments from leaking into later passes. Parallel render encoders are sampled as a single parent pass.
- `2`: record command buffer `GPUStartTime` / `GPUEndTime` only, without counter attachments or clock sampling. Use this to check the overhead of mode 1.

Both modes sample command buffers whose first encoder is created at a swap count divisible by 30. Results are read asynchronously after completion; no diagnostic GPU waits are introduced. The `frame` field is that first-encoder swap count, not an application frame ID. Independently submitted upload/readback buffers may share that bucket.

`MGL GPU PASS` identifies the encoder creation site, target dimensions, and current GL context program/FBO. Utility copy/clear pipelines are identified by the site; their context program is not their Metal pipeline identity. Each command buffer has up to 2048 counter samples; additional encoders beyond that limit remain unmeasured.

Render `ms` is the envelope of its four stage timestamps. Vertex and fragment stages, and command buffer intervals, can overlap. Do not sum their envelopes to estimate a frame's GPU cost. Raw `vs_begin` / `vs_end` / `fs_begin` / `fs_end` permit interval unions. These intervals can still include scheduling/dependency waits and do not measure shader ALU utilization.

Counter intervals are converted with two CPU/GPU clock pairs. Metal's CPU timestamps are already nanoseconds; they must not be multiplied by the Mach timebase. See [Apple's timestamp conversion documentation](https://developer.apple.com/documentation/metal/converting-gpu-timestamps-into-cpu-time).

Profiling can affect scheduling and sampled frames. Compare mode 1 with mode 2 and normal performance summaries in the actual application before drawing conclusions.

## Frame-rate measurement scope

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
