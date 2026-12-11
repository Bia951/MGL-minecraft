# OpenGL Path Benchmark Harness

`benchmark/mgl_benchmark.c` measures renderer performance using fixed, generic OpenGL workloads covering common draw, state, buffer, texture, compute, and render-target patterns. It does not replay application traces or hardcode application-specific shaders, resource IDs, or vertex layouts into the renderer.

---

## Building & Running

### MGL Backend

```bash
make bench
build/mgl_benchmark --list
build/mgl_benchmark --quick                  # Sanity & correctness check only (not for performance conclusions)
build/mgl_benchmark --case resources-change
build/mgl_benchmark --case depth-write --draws 256 --size 1024 --samples 9 --batches 16
```

### System Apple OpenGL 4.1 Baseline

The same source can be compiled against Apple's system OpenGL framework using native Homebrew GLFW (never MGL's modified GLFW):

```bash
make bench-system
# Or specify a custom native GLFW prefix containing include/GLFW and lib/libglfw.dylib:
make bench-system system_glfw_prefix=/path/to/native-glfw
build/mgl_benchmark_system --quick
```

Do not set `DYLD_LIBRARY_PATH` to MGL's `build/` directory when running `mgl_benchmark_system`. Cases requiring features absent in Apple OpenGL 4.1 (buffer storage, DSA, compute) report `SKIP`.

---

## CLI Options

Defaults: **3 s** minimum warmup, **10 s** measurement split across **7 samples** (`draws=128`, `calls=10000`, `size=256`, `batches=8`, `warmup=4`). A full 42-case run takes at least ~9 minutes.

| Flag | Description |
| --- | --- |
| `--case <name>` | Run a single case (use `--list` to view all names). |
| `--quick` | Reduce workload size and remove minimum durations for fast verification. Place overrides *after* `--quick`. |
| `--warmup-seconds <S>` / `--seconds <S>` | Minimum warmup and total measurement duration per case. |
| `--samples <N>` | Number of measurement samples. |
| `--warmup <N>` / `--batches <N>` | Batches per warmup chunk / measurement chunk. |
| `--draws <N>` / `--calls <N>` | Draws per batch / API call groups for API-only cases. |
| `--size <N>` | Square offscreen target dimension (minimum 4). |
| `--visible` | Open a preview window updated outside the timed region. Close window to abort. Keep preview settings identical in A/B runs. |
| `--query-span` | Run an extra serialized timer-query pass after normal timing (`serialized_query_span_ms`). Not pure GPU time and excluded from throughput. |

### Scene Stress Overrides

For `scene-*` workloads (applied only when explicitly specified):

- `--mesh-grid N`: `N×N` grid (`2N²` triangles) per draw.
- `--texture-size N`: Material texture dimension.
- `--taps N`: `4N` texture reads per fragment (`1..64`).
- `--tiles N`: Partition geometry into `N×N` tiles (at least 4×4 pixels per tile).
- `--passes N`: Total passes for `scene-mixed` (including the geometry pass).

To verify a full scene preset without altering its workload scale, shorten durations explicitly instead of using `--quick`:

```bash
build/mgl_benchmark --case scene-mixed --seconds 0 --warmup-seconds 0 --samples 1 --batches 1 --warmup 1
```

---

## Timing Semantics & Measurement Rules

Each case creates its own resources, compiles shaders, verifies pixel/buffer output before and after timing, warms up, and measures multiple samples. Each chunk runs `batches` batches (`glFlush` per batch, `glFinish` at chunk end) so in-flight work stays bounded without synchronizing after every draw.

- **`submit_us/<unit>`**: Median sample CPU wall time from call start through batch `glFlush` return (includes GL calls, encoding, implicit sync, and backpressure — not pure CPU compute).
- **`completed_us/<unit>`**: Same work plus final `glFinish` wait (not pure GPU time).
- **`sample_p95`**: Empirical P95 across sample averages (not per-frame P95).
- **`throughput`**: Total logical operations divided by total completed seconds.
- **Upload MiB/s**: Calculated from requested API bytes (`1 MiB = 1024²` bytes); driver coalescing of unconsumed overwrites means this is not raw bus bandwidth.
- **Normalization**: `multi-draw` normalizes per logical draw (4 draws per GL call); `instanced` normalizes per 4-instance draw; `present` amortizes one blit+swap across `draws` chains per batch; `scene-*` normalizes per synthetic `frame` (not application FPS).

Any GL error, shader/FBO failure, or readback mismatch fails the run with a non-zero exit code.

### A/B Discipline

Unset all trace, capture, audit, profiling, and verification variables (see [../docs/ENVIRONMENT.md](../docs/ENVIRONMENT.md)) and interleave runs as **A / B / B / A**. The harness prints active MGL switch values at startup for reproducibility.

---

## Composite Scene Workloads

Four synthetic stress presets target different bottlenecks. They do not claim to replicate any specific application's call distribution.

| Case | Target | Geo Draws / Frame | Tris / Draw | Frag Taps | Textures | Total Draws | Total Tris | Main Coverage | Nominal Tex Reads (Main + Post) |
| --- | --- | ---: | ---: | ---: | --- | ---: | ---: | ---: | --- |
| `scene-cpu` | 512² | 4096 | 2 | 4 | 8×512² RGBA8 | 4096 | 8,192 | 4× | 4,194,304 + 0 |
| `scene-geometry` | 1024² | 256 | 2048 | 4 | 8×512² RGBA8 | 256 | 524,288 | 1× | 4,194,304 + 0 |
| `scene-fill` | 1024² | 16 | 2 | 32 | 8×1024² RGBA8 | 16 | 32 | 16× | 536,870,912 + 0 |
| `scene-mixed` | 1024² | 1024 | 128 | 16 | 8×1024² RGBA8 | 1027 | 131,078 | 4× | 67,108,864 + 3,145,728 |

`nominal_main_coverage` and `nominal_texture_reads/frame` are theoretical values (excluding helper invocations and cache effects).

---

## Microbenchmark Cases

| Cases | Coverage |
| --- | --- |
| `api-*`, `empty-draw` | Redundant bindings, depth state toggles, uniform setters, queries, zero-vertex draws (labeled separately from draw throughput). |
| `draw-arrays`, `draw-indexed`, `draw-instanced`, `multi-basevertex` | Array, indexed (nonzero offset/baseVertex), instanced, and CPU multi-draw covering distinct screen regions. |
| `draw-flush`, `pipeline-draw` | Per-draw flush; program + FBO switches across distinct fragment shaders. |
| `uniform-same`, `uniform-change` | Repeated vs. changing plain uniform values consumed by draws. |
| `resources-same`, `resources-change` | Same vs. rotating 4× (texture + sampler) bindings plus UBO, all sampled in shader. |
| `ubo-range`, `ubo-update`, `map-range` | Nonzero aligned UBO range switches, `glBufferSubData`, and `glMapBufferRange`/`glUnmapBuffer` updates. |
| `persistent-flush`, `persistent-coherent`, `persistent-dsa` | Triple-buffered persistent mappings with explicit flush, coherent writes, and DSA flush, fenced before reuse. |
| `buffer-copy` | Staging upload -> `glCopyBufferSubData` -> UBO range -> draw. |
| `texture-upload`, `buffer-upload` | 4 MiB texture / 1 MiB buffer uploads with full/range readback verification outside timing. |
| `texel-1k`, `texel-56k` | `R32I` texel buffer reads across 1,024 / 57,344 texels with varying nonzero indices. |
| `color-reuse`, `color-write`, `color-masked`, `clear-masked`, `depth-write` | Sampled render-target reuse vs. rewrite, write-mask no-op boundaries (`color-masked`, `clear-masked`), and stale depth mirror detection. |
| `color-blit`, `depth-blit` | Render -> FBO blit -> sample. |
| `mrt-write`, `mip-write` | Dual color attachment write+sample; render -> `glGenerateMipmap` -> explicit mip 2 sample. |
| `compute-draw` | Compute SSBO write -> `glMemoryBarrier` -> fragment SSBO read. |
| `mixed`, `present` | Combined color/depth write + multi-resource UBO/texture sampling + alpha blend (`present` adds blit + swap). |
