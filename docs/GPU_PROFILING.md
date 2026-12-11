# GPU Profiling & Measurement Methodology

This guide covers MGL's built-in timing and diagnostic tools, how to interpret their output, and the rules required for valid performance comparisons.

For the full list of switches and renderer flags, see [ENVIRONMENT.md](ENVIRONMENT.md).

---

## 1. GPU Timestamp Profiling (`MGL_GPU_PROFILE`)

Disabled by default. Two modes are available:

- `MGL_GPU_PROFILE=1`: Samples render vertex/fragment stage boundaries and compute/blit encoder boundaries via Metal's timestamp counter set. Render descriptor copies prevent counter attachments from leaking into subsequent passes. Parallel render encoders are sampled as a single parent pass.
- `MGL_GPU_PROFILE=2`: Records only command buffer `GPUStartTime` and `GPUEndTime`, with no counter attachments or clock sampling. Use mode 2 to isolate the overhead of mode 1.

### Sampling Rules & Caveats

- **Cadence:** Command buffers are sampled when their first encoder falls in a swap bucket selected by `MGL_GPU_PROFILE_INTERVAL` (default `30`). Results are read asynchronously after completion with no extra GPU waits.
- **Hidden benchmarks:** Set `MGL_GPU_PROFILE_INTERVAL=1` for short hidden-window runs so every swap bucket is captured. Because this perturbs scheduling, use it only for pass-order/count verification and never for formal timing.
- **2048-sample limit:** Metal allows at most 2048 counter samples per command buffer; encoders beyond that limit are left unmeasured.
- **Do not sum stage envelopes:** Render `ms` is the envelope of `vs_begin`, `vs_end`, `fs_begin`, and `fs_end`. Vertex/fragment stages and separate command buffers can overlap on the GPU. Use raw timestamps to compute interval unions if needed. Intervals also include scheduling and dependency waits and do not measure ALU utilization.
- **Clock conversion:** Metal CPU timestamps are already in nanoseconds and are converted using two CPU/GPU clock pairs without applying Mach timebase scaling (see [Apple's timestamp conversion documentation](https://developer.apple.com/documentation/metal/converting-gpu-timestamps-into-cpu-time)).
- **Pass identity:** `MGL GPU PASS` reports the encoder creation site, target dimensions, and current GL context program/FBO. For utility copy/clear passes, the site identifies the actual Metal pipeline rather than the GL context's bound program.

---

## 2. Presentation Timeline (`MGL_PRESENT_TIMELINE`)

Set `MGL_PRESENT_TIMELINE=1` to emit up to 8192 `MGL PRESENT TIMELINE` events across drawable acquisition (`ensureDrawableAvailableLocked:`), queued presentation, command-buffer commit/completion, and drawable presentation.

- Set `MGL_PRESENT_TIMELINE_START_FILE=/abs/path/to/trigger` to gate capture dynamically so startup and warmup can be excluded without restarting.
- `commit_begin` tags each submission boundary: `present`, `fence`, `flush_submit`, `flush_finish`, `texture_readback`, `parallel_group`, or `unspecified`.
- Timestamps (`t`, `GPUStartTime`, `GPUEndTime`, `presentedTime`) are in host seconds. Callbacks may arrive out of order; correlate events using commit sequence numbers and drawable IDs rather than raw command-buffer pointer addresses (which Metal reuses).
- Alternate drawable acquisition sites and direct upload/readback commits outside the common commit helper are not covered.

---

## 3. Resource & Sync Audits

### Sampled-Copy Audit (`MGL_RT_SAMPLE_COPY_AUDIT=1`)

Records sampled-copy updates and vertex/fragment binding decisions every 30th swap bucket (capped at 200,000 events). Summarize with:

```bash
python3 tools/analyze_sampled_copy_audit.py app.log
```

Overlapping mip copies without a recorded binding are candidates for investigation, not proof of wasted GPU work: bindings may be cached, and a binding does not prove a shader executed a read.

### Buffer & Depth Sync Audit (`MGL_BUFFER_SYNC_AUDIT=1`)

Logs buffer copies, depth mip copies (`MGL DEPTH MIP COPY`), and indirect-count readback paths (`indirect_count_completed`, `indexed_count_bounds`, `indexed_count_gpu_mask`) every 60th swap bucket after bucket 299.

`finish_ns` measures the full synchronous Metal flush call (CPU submission, GPU wait, and bookkeeping). It is not pure GPU time and does not predict net frame-time savings, because adjacent waits can absorb deferred work.

---

## 4. Completed GLFW Swap Statistics (`MGL_GLFW_FRAME_STATS=1`)

When using MGL's modified `libglfw.dylib`, setting `MGL_GLFW_FRAME_STATS=1` prints `[GLFW frame stats]` lines roughly every 5 seconds.

- Compute average rate over a measurement window as **`sum(frames) / sum(elapsed_seconds)`** after excluding menus, loading, and warmup.
- Frame-interval histogram buckets are 0.25 ms wide; reported percentiles are upper bounds.

---

## 5. Measurement Discipline & Metric Boundaries

Keep the following metrics strictly separate:

| Metric | What It Measures | What It Is Not |
| --- | --- | --- |
| `renderer_swap_hz` (`MGL PERF`) | Process-global swap-boundary cadence (every 30 calls, including `GL_NONE` no-present paths) | Not application FPS or confirmed display presents |
| `[GLFW frame stats]` | Completed public GLFW swap calls | Not display presentation or application FPS |
| `MGL_GPU_PROFILE` | Sampled encoder/command-buffer intervals (including waits) | Not shader ALU utilization or additive frame time |
| Application frame counter | Application-level completed render loop iterations | Not directly comparable to synthetic microbenchmarks |

### Checklist for Valid A/B Comparisons

1. **Unset** all profiling, trace, capture, audit, and verification environment variables.
2. Interleave runs in **A / B / B / A** order to detect thermal throttling or background drift.
3. Keep scene, camera, resolution, shader settings, and simulation state identical across runs.
4. Do not extrapolate synthetic microbenchmark gains directly to real-world application FPS.
