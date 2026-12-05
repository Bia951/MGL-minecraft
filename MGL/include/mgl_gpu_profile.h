#ifndef MGL_GPU_PROFILE_H
#define MGL_GPU_PROFILE_H
#import <Metal/Metal.h>
#include <stdbool.h>
bool mglGPUProfileEnabled(void);
/* Conservative command-stream change tracking for the opt-in fence experiment.
 * All encoder requests count, including failed requests and independent CBs. */
bool mglEmptyFenceReuseEnabled(void);
uint64_t mglFenceWorkSerial(void);
void mglFenceRecordWork(void);
id<MTLRenderCommandEncoder> mglProfileRender(id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *pass, const char *site, unsigned line, unsigned program, unsigned fbo);
id<MTLParallelRenderCommandEncoder> mglProfileParallelRender(id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *pass, const char *site, unsigned line, unsigned program, unsigned fbo);
id<MTLComputeCommandEncoder> mglProfileCompute(id<MTLCommandBuffer> cb, const char *site, unsigned line);
id<MTLBlitCommandEncoder> mglProfileBlit(id<MTLCommandBuffer> cb, const char *site, unsigned line);
#endif
