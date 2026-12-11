#!/usr/bin/env bash
# Focused headless semantic tests for OpenGL 4.6 compute, SSBO, indirect draw,
# DSA readback, depth mip feedback, and Hi-Z dataflow paths.
set -euo pipefail
cd "$(dirname "$0")/.."
run_dir="${1:-build/gl46-indirect}"
mkdir -p "$run_dir"
run_dir="$(cd "$run_dir" && pwd)"
runtime_dir="$run_dir/runtime"
make -j6 lib "build_dir=$runtime_dir" > "$run_dir/build.log" 2>&1
for name in indirect_count_icb depth_range_uniform texture_dsa_gpu_readback sampled_mip_view depth_mip_feedback gpu_buffer_copy persistent_map std430 base_instance dispatch_indirect_gpu hiz_dataflow; do
    xcrun clang -O2 -DMGL_GL_CORE -IMGL/include -IMGL/include/GL \
        -Iexternal/glfw/include "test_regression/${name}_test.c" \
        -L"$runtime_dir" -lmgl -lglfw "-Wl,-rpath,$runtime_dir" \
        -framework Foundation -framework Metal -framework Cocoa \
        -o "$run_dir/test_$name" > "$run_dir/$name-build.log" 2>&1
    if "$run_dir/test_$name" > "$run_dir/$name.log" 2>&1; then
        echo "PASS $name"
    else
        tail -60 "$run_dir/$name.log"
        exit 1
    fi
done
