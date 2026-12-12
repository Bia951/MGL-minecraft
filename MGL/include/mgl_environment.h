#ifndef MGL_ENVIRONMENT_H
#define MGL_ENVIRONMENT_H

#include <objc/objc.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

void mglLoadEnvFileNextToDylibOnce(void);
/* Unset or empty selects the default. 0, false, no and off disable. */
BOOL mglEnvFlagEnabled(const char *name);
BOOL mglEnvFlagEnabledDefaultOn(const char *name);

/* Diagnostic switches traditionally use presence, including a value of 0. */
typedef struct {
    BOOL captureFrames;
    uint64_t captureFrame;
    const char *attachmentDirectory;
    BOOL traceEncoderFailure;
    BOOL debugStructPack;
    BOOL verifyBufferContents;
} MGLDiagnostics;

const MGLDiagnostics *mglDiagnostics(void);

#ifdef __cplusplus
}
#endif
#endif
