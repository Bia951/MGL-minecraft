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

/* Process-wide settings shared by command recording, replay and pipeline creation.
 * Set these before creating the first context. */
typedef struct {
    uint32_t maxDrawsPerBatch;
    uint32_t maxBatchCount;
    uint32_t indexRangeScanLimit;
    BOOL plainUniformArena;
    BOOL uniformVersions;
    BOOL bindNoFlush;
    BOOL hazardMapFastPath;
    BOOL streamMerge;
    BOOL parallelEncode;
    BOOL mdi;
    BOOL icbPipelines;
    BOOL icbBatch;
    BOOL reusePipelineDescriptors;
    BOOL sparseVertexSignature;
} MGLDrawOptions;

const MGLDrawOptions *mglDrawOptions(void);

/* Legacy presence switches stay enabled even when set to 0. */
typedef struct {
    BOOL captureFrames;
    uint64_t captureFrame;
    const char *swapCaptureDirectory;
    const char *attachmentDirectory;
    BOOL traceEncoderFailure;
    BOOL debugStructPack;
    BOOL verifyBufferContents;
    BOOL traceTextureHazards;
    BOOL perfSummary;
    BOOL perfLockTiming;
    BOOL bufferSyncAudit;
    BOOL signpost;
    BOOL traceArena;
    uint64_t perfSummaryInterval;
    const char *timelineTrigger;
    /* Value-based switches use mglEnvFlagEnabled. */
    BOOL presentTimeline;
    BOOL traceTextureNames;
    BOOL textureBufferDiagnostics;
} MGLDiagnostics;

const MGLDiagnostics *mglDiagnostics(void);

#ifdef __cplusplus
}
#endif
#endif
