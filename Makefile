-include config.mk

SHELL := /bin/bash
.DEFAULT_GOAL := lib

# Find the macOS SDK through the installed Command Line Tools.
SDK_ROOT = $(shell xcrun --sdk macosx --show-sdk-path)
APPLE_CLANG = $(shell xcrun --find clang)
APPLE_CLANGXX = $(shell xcrun --find clang++)

# lets only install from external, devs complained about brew and we want the latest build from spirv
spirv_cross_include_path ?= ./external/SPIRV-Cross
spirv_cross_config_include_path ?= ./external/SPIRV-Cross
spirv_cross_lib_path ?= ./external/SPIRV-Cross/build

spirv_tools_include_path ?= ./external/SPIRV-Tools/include
spirv_tools_path ?= ./external/SPIRV-Tools/build

glslang_include_path ?= ./external/glslang/glslang/Include


#glslang_path ?= glslang
#glslang_include_path ?= $(glslang_path)/build/include/glslang $(glslang_path)/glslang/Include
#glslang_lib_path ?= $(glslang_path)/build/glslang $(glslang_path)/build/OGLCompilersDLL $(glslang_path)/build/glslang/OSDependent/Unix $(glslang_path)/build/StandAlone $(glslang_path)/build/SPIRV

# build dirs
build_dir ?= build
build_core_dir := $(build_dir)/core
build_es_dir := $(build_dir)/es

CFLAGS += -Wall #-Wunused-parameter #-Wextra
CFLAGS += -gfull
CFLAGS += -O2
#CFLAGS += -00
# Disable AddressSanitizer for production - causes crashes when loaded via dlopen()
#CFLAGS += -fsanitize=address
#LIBS += -fsanitize=address
CFLAGS += -arch $(shell uname -m)
LIBS += -arch $(shell uname -m)

LIBS += -F$(SDK_ROOT)/System/Library/Frameworks
LIBS += -framework Metal -framework OpenGL -framework Foundation
ifneq ($(wildcard $(SDK_ROOT)/System/Library/Frameworks/MetalFX.framework),)
LIBS += -weak_framework MetalFX
endif

CFLAGS += -I$(spirv_cross_include_path)
CFLAGS += -I$(spirv_cross_config_include_path)
CFLAGS += -I$(spirv_tools_include_path)
CFLAGS += -I$(glslang_include_path)

# lets only install from external, devs complained about brew
# CFLAGS += $(shell pkg-config --cflags SPIRV-Tools)
# CFLAGS += $(shell pkg-config --cflags glm)

CFLAGS += -IMGL/include
CFLAGS += -IMGL/include/GL # "glcorearb.h"
CFLAGS += -IMGL/src        # "mgl_safety.h" lives in MGL/src/, used by MGLRenderer_Private.h
CFLAGS += -IMGL/SPIRV/SPIRV-Cross
CFLAGS += -DENABLE_OPT=0 -DSPIRV_CROSS_C_API_MSL=1 -DSPIRV_CROSS_C_API_GLSL=1 -DSPIRV_CROSS_C_API_CPP=1 -DSPIRV_CROSS_C_API_REFLECT=1

# MGL's SPIRV-Tools optimizer helper is C++17 (the bundled SPIRV-Tools
# requires C++17). Keep its include path and deployment target aligned with
# the C compilation above.
CXXFLAGS += -Wall -gfull -O2 -arch $(shell uname -m) -std=c++17
CXXFLAGS += -I$(spirv_tools_include_path) -IMGL/include
CXXFLAGS += -I./external/SPIRV-Tools/external/SPIRV-Headers/include

# GLFW configuration for shared library build
CFLAGS += -I./external/glfw/include -I./external/glfw/src
CXXFLAGS += -I./external/glfw/include -I./external/glfw/src

# macOS specific compile definitions for GLFW
CFLAGS += -D_COCOA -D_GLFW_COCOA
CXXFLAGS += -D_COCOA -D_GLFW_COCOA

# GL_CORE SPECIFIC FLAGS
CFLAGS_GL_CORE := $(CFLAGS) -DMGL_GL_CORE
CXXFLAGS_GL_CORE := $(CXXFLAGS) -DMGL_GL_CORE

# GL_ES SPECIFIC FLAGS
CFLAGS_GL_ES := $(CFLAGS) -DMGL_GL_ES
CXXFLAGS_GL_ES := $(CXXFLAGS) -DMGL_GL_ES

# Add CoreFoundation framework headers for GLFW Objective-C compilation
GLFW_FRAMEWORKS = -framework Cocoa -framework CoreFoundation -framework CoreGraphics \
                  -framework IOKit -framework Foundation -framework QuartzCore \
                  -framework Metal -framework OpenGL

# GLFW sources for shared library build - macOS specific configuration
GLFW_SRC_DIR = external/glfw/src
GLFW_C_SOURCES = $(GLFW_SRC_DIR)/context.c \
                $(GLFW_SRC_DIR)/init.c \
                $(GLFW_SRC_DIR)/input.c \
                $(GLFW_SRC_DIR)/monitor.c \
                $(GLFW_SRC_DIR)/vulkan.c \
                $(GLFW_SRC_DIR)/window.c \
                $(GLFW_SRC_DIR)/osmesa_context.c \
                $(GLFW_SRC_DIR)/egl_context.c \
                $(GLFW_SRC_DIR)/posix_thread.c \
                $(GLFW_SRC_DIR)/posix_module.c \
                $(GLFW_SRC_DIR)/cocoa_time.c \
                $(GLFW_SRC_DIR)/platform.c

GLFW_M_SOURCES = $(GLFW_SRC_DIR)/cocoa_init.m \
                $(GLFW_SRC_DIR)/cocoa_joystick.m \
                $(GLFW_SRC_DIR)/cocoa_monitor.m \
                $(GLFW_SRC_DIR)/cocoa_window.m \
                $(GLFW_SRC_DIR)/mgl_context.m

# Simplified GLFW object paths - use a flat structure for easier building
GLFW_BUILD_DIR = $(build_dir)/glfw
GLFW_C_OBJS = $(GLFW_C_SOURCES:$(GLFW_SRC_DIR)/%.c=$(GLFW_BUILD_DIR)/%.o)

GLFW_M_OBJS = $(GLFW_M_SOURCES:$(GLFW_SRC_DIR)/%.m=$(GLFW_BUILD_DIR)/%.o)
glfw_objs = $(GLFW_C_OBJS) $(GLFW_M_OBJS)

ifneq ($(SDK_ROOT),)
CFLAGS_GL_CORE += -isysroot $(SDK_ROOT)
CFLAGS_GL_ES += -isysroot $(SDK_ROOT)
endif

LIBS += -L$(spirv_cross_lib_path) -lspirv-cross-core -lspirv-cross-c -lspirv-cross-cpp -lspirv-cross-msl -lspirv-cross-glsl -lspirv-cross-hlsl -lspirv-cross-reflect
# Use static libraries from external/glslang instead of homebrew
LIBS += external/glslang/build/glslang/libglslang.a external/glslang/build/glslang/libMachineIndependent.a external/glslang/build/glslang/libGenericCodeGen.a external/glslang/build/glslang/OSDependent/Unix/libOSDependent.a external/glslang/build/glslang/libglslang-default-resource-limits.a external/glslang/build/SPIRV/libSPIRV.a
LIBS += -L/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/lib
LIBS += -lc++

# add all the SPIRV libs
SPIRV_LIBS := $(wildcard external/SPIRV-Cross/build/libspirv*.a)
LIBS += $(SPIRV_LIBS)

GLSL_LIBS := $(wildcard external/glslang/build/glslang/lib*.a)
LIBS += $(GLSL_LIBS)

# SPIRV-Tools
LIBS += external/SPIRV-Tools/build/source/lint/libSPIRV-Tools-lint.a
LIBS += external/SPIRV-Tools/build/source/reduce/libSPIRV-Tools-reduce.a
LIBS += external/SPIRV-Tools/build/source/diff/libSPIRV-Tools-diff.a
LIBS += external/SPIRV-Tools/build/source/libSPIRV-Tools.a
LIBS += external/SPIRV-Tools/build/source/link/libSPIRV-Tools-link.a
LIBS += external/SPIRV-Tools/build/source/opt/libSPIRV-Tools-opt.a


# --
# no need to tweak after this line, hopefully

default: lib

help:
	@printf '%s\n' \
		'Build targets:' \
		'  make                  Build libmgl.dylib, libmgl_es.dylib, and libglfw.dylib.' \
		'  make lib              Build the runtime dylibs.' \
		'  make bench            Build the MGL benchmark.' \
		'  make test-regression  Build the headless regression suite.' \
		'  make test-mapped-vertex  Build the mapped VBO and fence regression test.' \
		'  make clean            Remove local build outputs.'

brew_prefix := $(shell brew --prefix)

# mgl
#mgl_srcs_c := $(wildcard MGL/src/*.c)
mgl_srcs_c := $(filter-out %/gl_core.c  %/gl_es.c, $(wildcard MGL/src/*.c))
mgl_srcs_cpp := $(wildcard MGL/src/*.cpp)

mgl_srcs_objc := $(wildcard MGL/src/*.m)

mgl_core_c := MGL/src/gl_core.c
mgl_es_c := MGL/src/gl_es.c

mgl_core_obj := $(mgl_core_c:.c=.o)
mgl_core_obj := $(addprefix $(build_core_dir)/,$(mgl_core_obj))

mgl_es_obj := $(mgl_es_c:.c=.o)
mgl_es_obj := $(addprefix $(build_es_dir)/,$(mgl_es_obj))

# core objs
mgl_core_objs := $(mgl_srcs_c:.c=.o) $(mgl_srcs_cpp:.cpp=.o)
mgl_core_objs := $(addprefix $(build_core_dir)/,$(mgl_core_objs))

mgl_core_objs := $(mgl_srcs_c:.c=.o) $(mgl_srcs_cpp:.cpp=.o)
mgl_core_objs := $(addprefix $(build_core_dir)/,$(mgl_core_objs))

mgl_core_arc_objs := $(mgl_srcs_objc:.m=.o)
mgl_core_arc_objs := $(addprefix $(build_core_dir)/arc/,$(mgl_core_arc_objs))

# es objs
mgl_es_objs := $(mgl_srcs_c:.c=.o) $(mgl_srcs_cpp:.cpp=.o)
mgl_es_objs := $(addprefix $(build_es_dir)/,$(mgl_es_objs))

mgl_es_objs := $(mgl_srcs_c:.c=.o) $(mgl_srcs_cpp:.cpp=.o)
mgl_es_objs := $(addprefix $(build_es_dir)/,$(mgl_es_objs))

mgl_es_arc_objs := $(mgl_srcs_objc:.m=.o)
mgl_es_arc_objs := $(addprefix $(build_es_dir)/arc/,$(mgl_es_arc_objs))


# Define the directories and repositories
EXT_DIRS = ./external/OpenGL-Registry \
           ./external/SPIRV-Cross \
           ./external/SPIRV-Headers \
           ./external/SPIRV-Tools \
           ./external/glslang \
           ./external/ezxml

REPOS = https://github.com/KhronosGroup/OpenGL-Registry.git \
        https://github.com/KhronosGroup/SPIRV-Cross.git \
        https://github.com/KhronosGroup/SPIRV-Headers.git \
        https://github.com/KhronosGroup/SPIRV-Tools.git \
        https://github.com/KhronosGroup/glslang.git \
        https://github.com/lxfontes/ezxml.git

# Simplified index_of function - find position of directory in EXT_DIRS
define index_of
$(strip $(1))
endef

# Function to get the corresponding repository URL for a directory
# Simplified mapping for common directories
define get_repo_url
$(if $(filter $(1),./external/OpenGL-Registry),https://github.com/KhronosGroup/OpenGL-Registry.git, \
$(if $(filter $(1),./external/SPIRV-Cross),https://github.com/KhronosGroup/SPIRV-Cross.git, \
$(if $(filter $(1),./external/SPIRV-Headers),https://github.com/KhronosGroup/SPIRV-Headers.git, \
$(if $(filter $(1),./external/SPIRV-Tools),https://github.com/KhronosGroup/SPIRV-Tools.git, \
$(if $(filter $(1),./external/glslang),https://github.com/KhronosGroup/glslang.git, \
https://github.com/lxfontes/ezxml.git)))))
endef

# Function to check if a directory exists, and if not, clone it
define check_and_clone
	@echo "Resolving directory $(1)..."; \
	INDEX=$(call index_of,$(1)); \
	REPO=$(call get_repo_url,$(1)); \
	echo "INDEX calculated: $$INDEX"; \
	echo "REPO resolved: $$REPO"; \
	if [ ! -d $(1) ]; then \
		echo "Cloning from $$REPO into $(1)..."; \
		git clone $$REPO $(1) --depth 1; \
	else \
		echo "$(1) already exists, skipping."; \
	fi
endef

# Use the `check_and_clone` function for each directory
$(EXT_DIRS):
	$(call check_and_clone,$@)


deps += $(mgl_core_objs:.o=.d)
deps += $(mgl_es_objs:.o=.d)
deps += $(mgl_core_obj:.o=.d)
deps += $(mgl_es_obj:.o=.d)
deps += $(mgl_core_arc_objs:.o=.d)
deps += $(mgl_es_arc_objs:.o=.d)
deps += $(glfw_objs:.o=.d)


mgl_lib := $(build_dir)/libmgl.dylib
mgl_es_lib := $(build_dir)/libmgl_es.dylib

mgl_toolchain_obj := $(build_core_dir)/MGL/src/mgl_toolchain.o
mgl_toolchain_optimizer_obj := $(build_core_dir)/MGL/src/mgl_spirv_optimize.o
mgl_toolchain_lib := $(build_dir)/libmgl_toolchain.a

$(mgl_lib): $(mgl_core_objs) $(mgl_core_arc_objs) $(mgl_core_obj)
	@mkdir -p $(dir $@)
	$(CC) -D$(CFLAGS_GL_CORE) -dynamiclib -install_name @rpath/libmgl.dylib -o $@ $^ $(LIBS)
	# loading dynamic library requires this
	ln -fs $(mgl_lib) .

$(mgl_es_lib): $(mgl_es_objs) $(mgl_es_arc_objs) $(mgl_es_obj)
	@mkdir -p $(dir $@)
	$(CC) -D$(CFLAGS_GL_ES) -dynamiclib -o $@ $^ $(LIBS)
	# loading dynamic library requires this
	ln -fs $(mgl_es_lib) .


$(mgl_toolchain_lib): $(mgl_toolchain_obj) $(mgl_toolchain_optimizer_obj)
	@mkdir -p $(dir $@)
	ar rcs $@ $^

# Build GLFW from this checkout; cached archives can point at a different worktree.
glfw_build_dir := $(build_dir)/glfw
glfw_static_lib := $(glfw_build_dir)/src/libglfw3.a
$(glfw_static_lib): $(wildcard external/glfw/src/*.[chm]) external/glfw/CMakeLists.txt external/glfw/src/CMakeLists.txt $(wildcard MGL/include/*.h)
	cmake -S external/glfw -B $(glfw_build_dir) -DGLFW_BUILD_EXAMPLES=OFF -DGLFW_BUILD_TESTS=OFF -DGLFW_BUILD_DOCS=OFF -DBUILD_SHARED_LIBS=OFF -DCMAKE_OSX_ARCHITECTURES=$(shell uname -m)
	cmake --build $(glfw_build_dir) --parallel 8

# Build GLFW shared library from this checkout's static archive
$(build_dir)/libglfw.dylib: $(glfw_static_lib) $(mgl_lib)
	@echo "Creating GLFW shared library from static library..."
	@mkdir -p $(dir $@)
	$(CC) -shared -fPIC -dynamiclib \
		-Wl,-force_load,$(word 1,$^) \
		-L$(build_dir) -lmgl \
		-o $@ \
		$(GLFW_FRAMEWORKS) \
		-install_name @rpath/libglfw.dylib
	@install_name_tool -change $(mgl_lib) @loader_path/libmgl.dylib $@ 2>/dev/null || true
	@install_name_tool -change @rpath/libmgl.dylib @loader_path/libmgl.dylib $@ 2>/dev/null || true
	@echo "✅ GLFW shared library built: $@"
	@echo "This enables compatibility with Minecraft mods and Prism Launcher"


# specific rules

lib: $(mgl_lib) $(mgl_es_lib) $(build_dir)/libglfw.dylib

toolchain: $(mgl_toolchain_lib)

test: $(test_exe)
	$(test_exe)

dbg: $(test_exe)
	lldb -o run $(test_exe)


# generic rules

#
# core build
#
$(build_core_dir)/%.o: %.c
	@mkdir -p $(dir $@)
	$(CC) -MMD $(CFLAGS_GL_CORE) -c $< -o $@

#-std=gnu17 
$(build_core_dir)/%.o: %.cpp
	@mkdir -p $(dir $@)
	$(APPLE_CLANGXX) -MMD $(CXXFLAGS_GL_CORE) -isysroot $(SDK_ROOT) -c $< -o $@

#-std=c++14
$(build_core_dir)/arc/%.o: %.m
	@mkdir -p $(dir $@)
	$(APPLE_CLANG) -fobjc-arc -fobjc-arc-exceptions -fmodules -MMD $(CFLAGS_GL_CORE) \
		-framework Cocoa -framework CoreFoundation -framework CoreGraphics \
		-framework IOKit -framework Foundation -framework QuartzCore \
		-framework Metal -framework OpenGL \
		-c $< -o $@

$(build_core_dir)/%.o: %.m
	@mkdir -p $(dir $@)
	$(APPLE_CLANG) -fmodules -MMD $(CFLAGS_GL_CORE) -c $< -o $@


#
# es build
#
$(build_es_dir)/%.o: %.c
	@mkdir -p $(dir $@)
	$(CC) -MMD $(CFLAGS_GL_ES) -c $< -o $@

#-std=gnu17
$(build_es_dir)/%.o: %.cpp
	@mkdir -p $(dir $@)
	$(APPLE_CLANGXX) -MMD $(CXXFLAGS_GL_ES) -isysroot $(SDK_ROOT) -c $< -o $@

#-std=c++14
$(build_es_dir)/arc/%.o: %.m
	@mkdir -p $(dir $@)
	$(APPLE_CLANG) -fobjc-arc -fobjc-arc-exceptions -fmodules -MMD $(CFLAGS_GL_ES) \
		-framework Cocoa -framework CoreFoundation -framework CoreGraphics \
		-framework IOKit -framework Foundation -framework QuartzCore \
		-framework Metal -framework OpenGL \
		-c $< -o $@

$(build_dir)/%.o: %.m
	@mkdir -p $(dir $@)
	$(APPLE_CLANG) -fmodules -MMD $(CXXFLAGS_GL_ES) -c $< -o $@




# GLFW-specific build rules with simplified flat directory structure
$(GLFW_BUILD_DIR)/%.o: $(GLFW_SRC_DIR)/%.c
	@mkdir -p $(dir $@)
	$(CC) -MMD $(CFLAGS) -c $< -o $@

$(GLFW_BUILD_DIR)/%.o: $(GLFW_SRC_DIR)/%.m
	@mkdir -p $(dir $@)
	clang -fno-objc-arc -fmodules -MMD $(CFLAGS) $(GLFW_FRAMEWORKS) -c $< -o $@

clean:
	rm -rf $(build_dir)
	rm -f libmgl.dylib
	rm -f libmgl_es.dylib
	rm -f libglfw.dylib

install-pkgdeps: download-pkgdeps compile-pkgdeps

download-pkgdeps:

	brew install glm glslang spirv-tools glfw

compile-pkgdeps:

	@echo "use /external/.sh"

# Benchmark target: generic GL workloads with checked output and completion timing.
# Depends on libmgl.dylib and libglfw.dylib being built first (run `make lib`).
bench: benchmark/mgl_benchmark.c $(build_dir)/libmgl.dylib $(build_dir)/libglfw.dylib
	$(APPLE_CLANG) -Wall -gfull -O2 -arch $(shell uname -m) \
		-I./external/glfw/include \
		-IMGL/include -IMGL/include/GL \
		-DMGL_GL_CORE \
		-isysroot $(SDK_ROOT) \
		benchmark/mgl_benchmark.c \
		-L$(build_dir) -lmgl -lglfw \
		-framework Cocoa -framework CoreFoundation -framework CoreGraphics \
		-framework IOKit -framework Foundation -framework QuartzCore \
		-framework Metal -framework OpenGL \
		-Wl,-rpath,@executable_path \
		-o $(build_dir)/mgl_benchmark
	@echo "✅ Benchmark built: $(build_dir)/mgl_benchmark"

# System Apple OpenGL benchmark target — compiles the same benchmark source
# with -D__MGL_BENCHMARK_SYSTEM_GL__ and links against the system OpenGL
# framework via native GLFW (no MGL dependency). Override system_glfw_prefix
# for an installation outside Homebrew. Do not use MGL's GLFW for this target.
system_glfw_prefix ?= $(shell brew --prefix glfw 2>/dev/null)
bench-system: benchmark/mgl_benchmark.c
	@test -f "$(system_glfw_prefix)/include/GLFW/glfw3.h" -a -f "$(system_glfw_prefix)/lib/libglfw.dylib" || { echo "Set system_glfw_prefix to a native GLFW installation (not MGL GLFW)."; exit 1; }
	@mkdir -p $(build_dir)
	$(APPLE_CLANG) -Wall -gfull -O2 -arch $(shell uname -m) \
		-I"$(system_glfw_prefix)/include" \
		-IMGL/include -IMGL/include/GL \
		-D__MGL_BENCHMARK_SYSTEM_GL__ \
		-isysroot $(SDK_ROOT) \
		benchmark/mgl_benchmark.c \
		-L"$(system_glfw_prefix)/lib" -lglfw \
		-framework Cocoa -framework CoreFoundation -framework CoreGraphics \
		-framework IOKit -framework Foundation -framework QuartzCore \
		-framework OpenGL \
		-Wl,-rpath,"$(system_glfw_prefix)/lib" \
		-o $(build_dir)/mgl_benchmark_system
	@echo "✅ System OpenGL benchmark built: $(build_dir)/mgl_benchmark_system"

# Draw-pipeline regression suite (Stage 0.1 of RENDERER_EVOLUTION_TODO.md).
# Non-interactive, headless, FBO-offscreen. Covers array/element/instanced/
# multidraw/indirect + FBO switch + XFB + conditional render. Produces TGA
# snapshots compared against MGL_Golden_Images/Reg_*.tga.
test-regression: $(build_dir)/libmgl.dylib $(build_dir)/libglfw.dylib
	$(APPLE_CLANG) -Wall -gfull -O2 -arch $(shell uname -m) \
		$(CFLAGS) \
		-I./external/glfw/include \
		-I./external/glslang/glslang/Include \
		-I./external/SPIRV-Cross \
		-I./external/SPIRV-Tools/include \
		-IMGL/include -IMGL/include/GL -IMGL/SPIRV/SPIRV-Cross \
		-DMGL_GL_CORE -DENABLE_OPT=0 \
		-DSPIRV_CROSS_C_API_MSL=1 -DSPIRV_CROSS_C_API_GLSL=1 \
		-DSPIRV_CROSS_C_API_CPP=1 -DSPIRV_CROSS_C_API_REFLECT=1 \
		-isysroot $(SDK_ROOT) \
		test_regression/main.c \
		-L$(build_dir) -lmgl -lglfw -lc++ \
		$(LIBS) \
		-framework Cocoa -framework CoreFoundation -framework CoreGraphics \
		-framework IOKit -framework Foundation -framework QuartzCore \
		-framework Metal -framework OpenGL \
		-o $(build_dir)/test_regression
	@echo "✅ Regression suite built: $(build_dir)/test_regression"

test-mapped-vertex: $(build_dir)/libmgl.dylib $(build_dir)/libglfw.dylib
	$(APPLE_CLANG) -O2 -arch $(shell uname -m) -DMGL_GL_CORE \
		-isysroot $(SDK_ROOT) \
		-IMGL/include -IMGL/include/GL \
		-Iexternal/glfw/include -Iexternal/glfw/src \
		test_regression/mapped_vertex_test.c \
		-L$(build_dir) -lmgl -lglfw \
		-framework Foundation -framework Metal -framework Cocoa \
		-o $(build_dir)/test_mapped_vertex

.PHONY: default help test dbg lib clean insall-pkgdeps test-make bench bench-system test-regression

-include $(deps)

# Focused headless regressions for reviewed upstream API fixes.
upstream_api_tests := upstream_query_api_test upstream_state_api_test upstream_texture_api_test upstream_misc_api_test
upstream_api_exes := $(addprefix $(build_dir)/,$(upstream_api_tests))

test-upstream-api: $(upstream_api_exes)
	@set -e; for test in $(upstream_api_exes); do DYLD_LIBRARY_PATH=$(build_dir) $$test; done

$(upstream_api_exes) $(build_dir)/packed_uniform_test $(build_dir)/point_size_saturation_test $(build_dir)/draw_variants_test: $(build_dir)/%: test_regression/%.c $(mgl_lib)
	$(APPLE_CLANG) -Wall -O2 -arch $(shell uname -m) -DMGL_GL_CORE \
		-isysroot $(SDK_ROOT) -IMGL/include -IMGL/include/GL \
		$< -L$(build_dir) -lmgl -framework Foundation -framework Metal -framework Cocoa -o $@

.PHONY: test-upstream-api

test-renderer-invariants: $(build_dir)/renderer_invariants_test
	DYLD_LIBRARY_PATH=$(build_dir) $<

$(build_dir)/renderer_invariants_test: test_regression/renderer_invariants_test.m $(mgl_lib)
	$(APPLE_CLANG) -fobjc-arc -fmodules $(CFLAGS_GL_CORE) -UNDEBUG $< -L$(build_dir) -lmgl -framework Foundation -framework Metal -framework Cocoa -o $@

.PHONY: test-renderer-invariants

test-packed-uniforms: $(build_dir)/packed_uniform_test
	DYLD_LIBRARY_PATH=$(build_dir) $<

.PHONY: test-packed-uniforms

test-point-size: $(build_dir)/point_size_saturation_test
	MGL_ARGUMENT_BUFFERS=0 DYLD_LIBRARY_PATH=$(build_dir) $<

.PHONY: test-point-size

test-draw-variants: $(build_dir)/draw_variants_test
	env -u MGL_DISABLE_DRAW_DEFER DYLD_LIBRARY_PATH=$(build_dir) $<
	env -u MGL_DISABLE_DRAW_DEFER MGL_DISABLE_MDI=1 MGL_DISABLE_ICB_BATCH=1 DYLD_LIBRARY_PATH=$(build_dir) $<
	env -u MGL_DISABLE_DRAW_DEFER -u MGL_DISABLE_ICB_BATCH MGL_ENABLE_ICB_PIPELINES=1 MGL_ENABLE_ICB_BATCH=1 DYLD_LIBRARY_PATH=$(build_dir) $<
	MGL_DISABLE_DRAW_DEFER=1 DYLD_LIBRARY_PATH=$(build_dir) $<

.PHONY: test-draw-variants

# Headless pixel and ordering checks for the optional MetalFX bridge.
$(build_dir)/metalfx_spatial_test: test_regression/metalfx_spatial_test.c MGL/include/mgl_fx.h $(mgl_lib)
	$(APPLE_CLANG) -Wall -O2 -arch $(shell uname -m) -DMGL_GL_CORE \
		-isysroot $(SDK_ROOT) -IMGL/include -IMGL/include/GL \
		$< -L$(build_dir) -lmgl -Wl,-rpath,$(abspath $(build_dir)) -o $@

test-metalfx: $(build_dir)/metalfx_spatial_test
	@$< || test $$? -eq 77

.PHONY: test-metalfx

# Link the fault-injected bridge only into this executable.
$(build_dir)/metalfx_fault.o: MGL/src/MGLRenderer+FX.m $(wildcard MGL/include/*.h)
	@mkdir -p $(dir $@)
	$(APPLE_CLANG) -fobjc-arc -fobjc-arc-exceptions -fmodules $(CFLAGS_GL_CORE) -DMGL_TEST_FX_ENCODER_FAILURE -c $< -o $@

$(build_dir)/metalfx_fault_test: test_regression/metalfx_spatial_test.c $(build_dir)/metalfx_fault.o $(mgl_core_objs) $(filter-out %/MGLRenderer+FX.o,$(mgl_core_arc_objs)) $(mgl_core_obj)
	$(APPLE_CLANG) $(CFLAGS_GL_CORE) -DMGL_TEST_FX_ENCODER_FAILURE $^ $(LIBS) -o $@

test-metalfx-fault: $(build_dir)/metalfx_fault_test
	@$< || test $$? -eq 77

.PHONY: test-metalfx-fault
