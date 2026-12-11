# MGL (Metal-GL)

[![License](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-macOS-lightgrey.svg)]()
[![OpenGL](https://img.shields.io/badge/OpenGL-4.6-green.svg)]()
[![Metal](https://img.shields.io/badge/Metal-3.0-orange.svg)]()

**MGL** is a general-purpose OpenGL 4.6 and OpenGL ES 3.x driver backed by Apple Metal, allowing OpenGL applications to run on macOS without modifying their rendering code.

> **Project note:** This repository is a fork of [openglonmetal/MGL](https://github.com/openglonmetal/MGL) developed primarily through AI-assisted coding. If you prefer not to use AI-generated code, this project is not for you.

## Overview

Apple deprecated OpenGL on macOS at WWDC 2018, leaving the system driver frozen at OpenGL 4.1 with a `GL_MAX_VERTEX_ATTRIBS` limit of 16. MGL translates modern OpenGL 4.6 features — including compute shaders, SSBOs, DSA, indirect parameters, and `GL_MAX_VERTEX_ATTRIBS = 30` — onto Apple Metal.

**Current priority:** GL46CTS specification conformance. Complex real-world workloads (such as Minecraft with modern shader/rendering mods) are used as integration tests and may regress intermittently while conformance fixes land.

---

## Requirements

- macOS 14 or newer (Apple Silicon / ARM64)
- Xcode Command Line Tools
- Homebrew
- CMake

## Quick Start

### 1. Clone the repository

```bash
git clone https://github.com/53453450/MGL-minecraft.git
cd MGL-minecraft
```

### 2. Install and build external dependencies

```bash
make install-pkgdeps
cd external
./clone_external.sh
./build_external.sh
cd ..
```

### 3. Build MGL

```bash
make
```

### Build Outputs

Artifacts are written to `build/`:

| Artifact | Description |
| --- | --- |
| `build/libmgl.dylib` | OpenGL 4.6 Core dynamic library |
| `build/libmgl_es.dylib` | OpenGL ES 3.x dynamic library |
| `build/libglfw.dylib` | Modified GLFW library bound to MGL |

---

## Usage

Link against `libmgl.dylib` (and `libglfw.dylib` for GLFW-based applications), or override dynamic library loading at runtime.

### Example: LWJGL / JVM Applications

Pass the following JVM arguments to route LWJGL through MGL:

```text
-Dorg.lwjgl.opengl.libname="/path/to/build/libmgl.dylib"
-Dorg.lwjgl.glfw.libname="/path/to/build/libglfw.dylib"
-Dorg.lwjgl.opengles.libname="/path/to/build/libmgl_es.dylib"
```

---

## Architecture Overview

```text
MGL-minecraft/
├── MGL/
│   ├── include/          # OpenGL, MGL, and optional MetalFX C headers
│   └── src/              # C / C++ / Objective-C Metal backend & GL state
├── external/             # glslang, SPIRV-Cross, SPIRV-Tools, modified GLFW
├── benchmark/            # Generic GL workload benchmark harness
├── test_regression/      # Headless draw, API, VBO, compute, and MetalFX tests
├── test_mgl/             # Local smoke and functional tests
├── MGL_Golden_Images/    # Image regression baselines
├── scripts/              # Regression, stress, ABI, and GL 4.6 indirect test runners
├── tools/                # Offline SPIR-V/MSL/binding inspection and audit utilities
├── docs/                 # Profiling and environment variable documentation
├── config.mk.example     # Optional local build overlay (ASan / UBSan)
└── Makefile              # Primary build and test entry point
```

### Shader Pipeline

GLSL shaders are translated to Metal Shading Language (MSL) at compile/link time:

```text
GLSL (140 / 330 / 420 / 450 / 460)
  -> glslang (preprocess & compile)
  -> SPIR-V (reflection & optional private transforms)
  -> SPIRV-Cross (MSL code generation)
  -> Metal shader library
```

Legacy shaders (140/330) are upgraded where needed, with automatic UBO/SSBO binding assignment and extension compatibility handling.

### State Management & Rendering

- **Dirty-bit synchronization:** GL state mutations mark dirty bits (`STATE(dirty_bits)`) and flush to Metal lazily before draw/dispatch via `processGLState()`.
- **Metal backend (`MGLRenderer.m`):** Manages command buffers, render/compute/blit encoders, pipeline state caching, and render-target/depth sampling mirrors.
- **MetalFX upscaling (optional):** MGL exposes an experimental C API for spatial upscaling, temporal upscaling, and native-resolution temporal antialiasing. See [MGL/include/mgl_fx.h](MGL/include/mgl_fx.h) for ABI, texture format, and motion-vector contracts.

---

## Testing & Verification

Common `Makefile` targets:

```bash
make test-regression      # Build headless draw-pipeline regression suite
make test-mapped-vertex   # Build mapped VBO and fence synchronization tests
make test-upstream-api    # Build & run headless GL API conformance tests
make test-packed-uniforms # Build & run packed uniform tests
make test-point-size      # Build & run point-size saturation tests
make test-metalfx         # Build & run MetalFX C API tests
make bench                # Build generic GL benchmark harness
```

Additional runner scripts:

```bash
scripts/test_gl46_indirect.sh   # 11 headless compute / SSBO / indirect / Hi-Z tests
scripts/check_glfw_abi.sh       # Verify exported GLFW 3.4 symbols in libglfw.dylib
scripts/stress_loop.sh 50       # Repeat regression suite to catch nondeterminism
```

### Sanitizers (ASan / UBSan)

Copy `config.mk.example` to `config.mk` to instrument both `libmgl.dylib` and the test host with AddressSanitizer and UndefinedBehaviorSanitizer. Both binaries must be instrumented together; see `config.mk.example` for the exact invocation.

---

## Debugging

Enable internal trace logging with `MGL_TRACE_LOG=1`. Logs are written next to `libmgl.dylib` as `mgl-trace-<pid>.log` and are not echoed to `stderr` by default.

```bash
MGL_TRACE_LOG=1 MGL_TRACE_LOG_DRAW=1 MGL_TRACE_LOG_PROGRAMS=91,92
```

For the complete list of trace, profiling, and renderer environment variables, see [docs/ENVIRONMENT.md](docs/ENVIRONMENT.md).

---

## Documentation

- [docs/README.md](docs/README.md) — Documentation index
- [docs/ENVIRONMENT.md](docs/ENVIRONMENT.md) — Runtime environment variables and renderer switches
- [docs/GPU_PROFILING.md](docs/GPU_PROFILING.md) — GPU timing, frame statistics, and measurement methodology
- [benchmark/README.md](benchmark/README.md) — Generic GL benchmark harness and workload definitions

---

## Acknowledgements

- [Khronos Group](https://www.khronos.org/) — SPIRV-Cross, glslang, SPIRV-Tools, VK-GL-CTS
- [GLFW](https://www.glfw.org/) — Window and context management
- [openglonmetal/MGL](https://github.com/openglonmetal/MGL) — Upstream MGL framework
- [Hexeption/MCP-Reborn](https://github.com/Hexeption/MCP-Reborn)
- [apitrace](https://github.com/apitrace/apitrace)

## License

Apache License 2.0 — see [LICENSE](LICENSE).
