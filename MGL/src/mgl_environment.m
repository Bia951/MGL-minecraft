#import "mgl_environment.h"
#import "glcorearb.h"
#import "draw_command.h"
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <libgen.h>
#include <limits.h>
#include <strings.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>

/* Load optional MGL settings beside the runtime library. Read them lazily
 * before any caller caches an environment-based setting. */
void mglLoadEnvFileNextToDylibOnce(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Dl_info info;
        if (dladdr((const void *)&mglLoadEnvFileNextToDylibOnce, &info) == 0 ||
            !info.dli_fname ||
            info.dli_fname[0] == '\0') {
            return;
        }

        char dirPath[PATH_MAX] = {0};
        snprintf(dirPath, sizeof(dirPath), "%s", info.dli_fname);
        char *dirName = dirname(dirPath);
        if (!dirName || dirName[0] == '\0') {
            return;
        }

        char envPath[PATH_MAX] = {0};
        int pathLength = snprintf(envPath, sizeof(envPath), "%s/mgl.env", dirName);
        if (pathLength < 0 || (size_t)pathLength >= sizeof(envPath)) {
            return;
        }

        FILE *f = fopen(envPath, "r");
        if (!f) {
            return;
        }

        char *line = NULL;
        size_t capacity = 0;
        ssize_t length;
        while ((length = getline(&line, &capacity, f)) >= 0) {
            if (memchr(line, '\0', (size_t)length)) {
                continue;
            }
            line[strcspn(line, "\r\n")] = '\0';
            char *eq = strchr(line, '=');
            if (!eq || eq - line <= 4 || strncmp(line, "MGL_", 4) != 0) {
                continue;
            }
            *eq = '\0';
            if (strspn(line + 4, "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_") ==
                (size_t)(eq - (line + 4))) {
                setenv(line, eq + 1, 0);
            }
        }
        free(line);
        fclose(f);
    });
}

static BOOL mglReadFlag(const char *name, BOOL fallback)
{
    mglLoadEnvFileNextToDylibOnce();
    const char *value = name ? getenv(name) : NULL;
    if (!value || !*value) return fallback;
    return strcmp(value, "0") && strcasecmp(value, "false") &&
           strcasecmp(value, "no") && strcasecmp(value, "off");
}

BOOL mglEnvFlagEnabled(const char *name)
{
    return mglReadFlag(name, NO);
}

BOOL mglEnvFlagEnabledDefaultOn(const char *name)
{
    return mglReadFlag(name, YES);
}

static uint32_t drawLimit(const char *name, uint32_t fallback, uint32_t maximum)
{
    const char *value = getenv(name);
    if (!value || *value < '0' || *value > '9') return fallback;
    char *end;
    errno = 0;
    unsigned long n = strtoul(value, &end, 10);
    if (errno || *end || !n) return fallback;
    return n > maximum ? maximum : (uint32_t)n;
}

// The arena switches historically accept any nonempty value except "0".
static BOOL arenaFlag(const char *name)
{
    const char *value = getenv(name);
    return value && *value && strcmp(value, "0") != 0;
}

const MGLDrawOptions *mglDrawOptions(void)
{
    static MGLDrawOptions options;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mglLoadEnvFileNextToDylibOnce();
        options.maxDrawsPerBatch = drawLimit("MGL_BATCH_MAX_DRAWS", MGL_MAX_DRAWS_PER_BATCH, MGL_MAX_DRAWS_PER_BATCH);
        options.maxBatchCount = drawLimit("MGL_BATCH_MAX_COUNT", MGL_MAX_BATCHES, MGL_MAX_BATCHES);
        options.indexRangeScanLimit = drawLimit("MGL_INDEX_RANGE_SCAN_LIMIT", 512, 1024 * 1024);
        options.plainUniformArena = arenaFlag("MGL_PLAIN_UNIFORM_ARENA");
        options.uniformVersions = mglEnvFlagEnabled("MGL_UNIFORM_VERSIONS");
        options.bindNoFlush = mglEnvFlagEnabledDefaultOn("MGL_BIND_NO_FLUSH");
        options.hazardMapFastPath = mglEnvFlagEnabledDefaultOn("MGL_HAZARD_MAP_FASTPATH");
        // Keep the legacy nonempty override, including DISABLE_STREAM_MERGE=0.
        const char *disableMerge = getenv("MGL_DISABLE_STREAM_MERGE");
        options.streamMerge = mglEnvFlagEnabled("MGL_ENABLE_STREAM_MERGE") && !(disableMerge && *disableMerge);

        // The parallel encoder remains explicitly opt-in. All dependent caches
        // must agree with the encoder about whether it can run.
        const char *parallel = getenv("MGL_PARALLEL_ENCODE");
        options.parallelEncode = parallel && (!strcmp(parallel, "1") ||
            !strcasecmp(parallel, "true") || !strcasecmp(parallel, "yes") || !strcasecmp(parallel, "on"));
        options.mdi = !mglEnvFlagEnabled("MGL_DISABLE_MDI");
        options.icbPipelines = mglEnvFlagEnabled("MGL_ENABLE_ICB_PIPELINES");
        options.icbBatch = options.icbPipelines && mglEnvFlagEnabled("MGL_ENABLE_ICB_BATCH") &&
                           !mglEnvFlagEnabled("MGL_DISABLE_ICB_BATCH");
        options.reusePipelineDescriptors = mglEnvFlagEnabled("MGL_REUSE_PIPELINE_DESCRIPTORS");
        options.sparseVertexSignature = mglEnvFlagEnabledDefaultOn("MGL_SPARSE_VERTEX_SIGNATURE");
    });
    return &options;
}

static int numericOption(const char *name)
{
    const char *value = getenv(name);
    return value ? atoi(value) : 0;
}

const MGLDiagnostics *mglDiagnostics(void)
{
    static MGLDiagnostics options;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mglLoadEnvFileNextToDylibOnce();
        options.perfSummary = numericOption("MGL_PERF_SUMMARY") > 0;
        options.perfLockTiming = numericOption("MGL_PERF_LOCK_TIMING") > 0;
        options.bufferSyncAudit = numericOption("MGL_BUFFER_SYNC_AUDIT") == 1;
        options.signpost = numericOption("MGL_SIGNPOST") == 1;
        options.traceArena = arenaFlag("MGL_PACKED_ARENA_TRACE");
        const char *every = getenv("MGL_PERF_SUMMARY_EVERY");
        long interval = every ? strtol(every, NULL, 10) : 0;
        if (interval <= 0) interval = 60;
        if (interval < 30 && numericOption("MGL_PERF_SUMMARY_UNSAFE_EVERY_FRAME") <= 0)
            interval = 30;
        options.perfSummaryInterval = (uint64_t)interval;
        options.presentTimeline = mglEnvFlagEnabled("MGL_PRESENT_TIMELINE");
        const char *trigger = getenv("MGL_PRESENT_TIMELINE_START_FILE");
        if (options.presentTimeline && trigger && *trigger) options.timelineTrigger = strdup(trigger);
        options.captureFrames = getenv("MGL_CAPTURE_SWAP_FRAMES") != NULL;
        options.traceEncoderFailure = getenv("MGL_TRACE_ENCODER_FAILURE") != NULL;
        options.debugStructPack = getenv("MGL_DEBUG_STRUCT_PACK") != NULL;
        options.traceTextureHazards = getenv("MGL_TRACE_TEXTURE_HAZARDS") != NULL;
        options.verifyBufferContents = getenv("MGL_VERIFY_VBO_STALE") != NULL;
        options.traceTextureNames = mglEnvFlagEnabled("MGL_TRACE_TEXTURE_NAMES");
        options.textureBufferDiagnostics = mglEnvFlagEnabled("MGL_TEXBUFFER_DIAGNOSTICS");
        const char *swapDir = getenv("MGL_CAPTURE_SWAP_DIR");
        if (swapDir && *swapDir) options.swapCaptureDirectory = strdup(swapDir);
        const char *path = getenv("MGL_CAPTURE_ATTACHMENTS_DIR");
        if (path && *path) options.attachmentDirectory = strdup(path);
        const char *frame = getenv("MGL_CAPTURE_SWAP_FRAME");
        if (frame && *frame >= '0' && *frame <= '9') {
            char *end;
            errno = 0;
            unsigned long long n = strtoull(frame, &end, 10);
            if (!errno && !*end) options.captureFrame = n;
        }
    });
    return &options;
}
