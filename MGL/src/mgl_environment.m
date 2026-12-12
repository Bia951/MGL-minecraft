#import "mgl_environment.h"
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

const MGLDiagnostics *mglDiagnostics(void)
{
    static MGLDiagnostics options;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mglLoadEnvFileNextToDylibOnce();
        options.captureFrames = getenv("MGL_CAPTURE_SWAP_FRAMES") != NULL;
        options.traceEncoderFailure = getenv("MGL_TRACE_ENCODER_FAILURE") != NULL;
        options.debugStructPack = getenv("MGL_DEBUG_STRUCT_PACK") != NULL;
        options.verifyBufferContents = getenv("MGL_VERIFY_VBO_STALE") != NULL;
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
