# MGL

## OpenGL 4.6 and ES 3.x on Metal

MGL is an implementation of OpenGL 4.6 Core and OpenGL ES 3.x on top of Apple Metal for macOS.

## Supported Functionality

- Vertex Arrays (VAOs) and Buffers (VBOs, EBOs, UBOs, SSBOs, PBOs, mapped buffers, fences)
- Textures (1D/2D/3D/array/cube/rectangle/multisample, compressed formats, mipmaps) and Samplers
- Shaders and Programs (Vertex, Fragment, Compute, Tessellation)
- Transform Feedback
- Framebuffer Objects (FBOs), Renderbuffers, and Drawbuffers (MRT)
- Alpha Blending, Depth Testing, and Stencil Testing
- Direct, Element, Instanced, Multi-Draw, Indirect, and Conditional Rendering
- Uniforms, UBOs, and SSBOs
- Optional MetalFX spatial and temporal upscaling C API (`MGL/include/mgl_fx.h`, macOS 13.0+)

## GLFW Support

A modified version of GLFW is maintained in `external/glfw` to create MGL-backed Metal contexts in place of the default macOS OpenGL context. `make` builds it as `build/libglfw.dylib` linked against `libmgl.dylib`.

## How MGL Works

### Dispatch & State Machine

Each OpenGL entry point starts in `MGL/src/gl_core.c` (or `MGL/src/gl_es.c` for ES), looks up the current `GLMContext`, and dispatches through `ctx->dispatch.*` into the `mgl*` implementation in `MGL/src/`.

`mgl*` functions validate parameters, update the GL state machine, and mark dirty bits on `STATE(dirty_bits)`.

### Mapping OpenGL State to Metal

State changes are evaluated lazily on GPU-issuing commands (draws, compute dispatches, copies, clears, blits). Those paths cross from C into the Objective-C Metal backend (`MGL/src/MGLRenderer.m` and its categories such as `MGLRenderer+RenderPass.m`, `MGLRenderer+FX.m`, etc.) via `ctx->mtl_funcs.*`.

Before encoding a command, `processGLState` flushes dirty GL state into Metal objects (`MTLRenderPipelineState`, `MTLDepthStencilState`, `MTLRenderCommandEncoder`, vertex/fragment/compute buffers, textures, and samplers).

### Shader Pipeline (GLSL to Metal)

GLSL shaders are compiled and translated to Metal Shading Language (MSL) at compile/link time:

```text
GLSL
  -> glslang (preprocess & compile)
  -> SPIR-V (reflection & optional SPIRV-Tools optimization)
  -> SPIRV-Cross (MSL code generation)
  -> Metal shader library
```

## Build

### Requirements

- macOS (optional MetalFX support requires macOS 13.0+ and is weakly linked via `-weak_framework MetalFX`)
- Xcode Command Line Tools
- Homebrew
- CMake

### 1. Clone

```bash
git clone https://github.com/Bia951/MGL-minecraft.git
cd MGL-minecraft
```

### 2. Build external dependencies

```bash
make install-pkgdeps
cd external
./clone_external.sh
./build_external.sh
cd ..
```

`external/clone_external.sh` clones `OpenGL-Registry`, `r58Playz/SPIRV-Cross` (`uniform-constants` branch), `SPIRV-Headers`, `SPIRV-Tools`, `ezxml`, and `glslang`. `external/glfw` is maintained directly in this repository.

### 3. Build MGL

```bash
make
```

The default target (`make lib`) builds:

| Artifact | Description |
| --- | --- |
| `build/libmgl.dylib` | OpenGL 4.6 Core dynamic library (also symlinked as `./libmgl.dylib`) |
| `build/libmgl_es.dylib` | OpenGL ES 3.x dynamic library (also symlinked as `./libmgl_es.dylib`) |
| `build/libglfw.dylib` | Modified GLFW dynamic library bound to MGL |

## Usage

Link against `libmgl.dylib` (and `libglfw.dylib` for GLFW-based applications), or override dynamic library loading at runtime.

For LWJGL / JVM applications:

```text
-Dorg.lwjgl.opengl.libname="/path/to/build/libmgl.dylib"
-Dorg.lwjgl.glfw.libname="/path/to/build/libglfw.dylib"
-Dorg.lwjgl.opengles.libname="/path/to/build/libmgl_es.dylib"
```

## Testing & Verification

`Makefile` targets:

```bash
make test-regression          # Build headless draw-pipeline regression suite
make test-mapped-vertex       # Build mapped VBO and fence synchronization test
make test-upstream-api        # Build & run headless GL API regression tests
make test-renderer-invariants # Build & run renderer invariant tests
make test-packed-uniforms     # Build & run packed uniform tests
make test-point-size          # Build & run point-size saturation tests
make test-draw-variants       # Build & run draw-path variant tests
make test-metalfx             # Build & run MetalFX C API tests
make bench                    # Build generic GL benchmark harness (MGL)
make bench-system             # Build generic GL benchmark harness (system Apple OpenGL)
```

Runner scripts:

```bash
scripts/test_gl46_indirect.sh
scripts/check_glfw_abi.sh
scripts/run_regression_tests.sh
scripts/stress_loop.sh 50
```

To build with AddressSanitizer and UndefinedBehaviorSanitizer, copy `config.mk.example` to `config.mk` and follow the instructions in that file.

## Debugging

Enable internal trace logging with `MGL_TRACE_LOG=1`. Logs are written next to `libmgl.dylib` as `mgl-trace-<pid>.log` and are not echoed to `stderr` unless `MGL_TRACE_LOG_STDERR=1` is set.

```bash
MGL_TRACE_LOG=1 MGL_TRACE_LOG_DRAW=1 MGL_TRACE_LOG_PROGRAMS=91,92
```

See [docs/ENVIRONMENT.md](docs/ENVIRONMENT.md) for all runtime environment variables and [docs/GPU_PROFILING.md](docs/GPU_PROFILING.md) for GPU profiling documentation.

## License

Apache License 2.0 — see [LICENSE](LICENSE).

## Acknowledgements

- [openglonmetal/MGL](https://github.com/openglonmetal/MGL)
- [53453450/MGL-minecraft](https://github.com/53453450/MGL-minecraft)
- [Khronos Group](https://www.khronos.org/) — OpenGL Registry, glslang, SPIRV-Cross, SPIRV-Tools, VK-GL-CTS
- [GLFW](https://www.glfw.org/)
- [apitrace](https://github.com/apitrace/apitrace)
