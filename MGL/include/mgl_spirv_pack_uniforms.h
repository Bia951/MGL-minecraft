#ifndef MGL_SPIRV_PACK_UNIFORMS_H
#define MGL_SPIRV_PACK_UNIFORMS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Replaces an owned SPIR-V module on success and returns the generated
 * UniformConstant variable ID. Zero leaves the input module intact. */
uint32_t mglPackDefaultUniformsSPIRV(uint32_t **words, size_t *word_count,
                                    bool (*keep_separate)(const char *, void *),
                                    void *userdata);

#ifdef __cplusplus
}
#endif

#endif
