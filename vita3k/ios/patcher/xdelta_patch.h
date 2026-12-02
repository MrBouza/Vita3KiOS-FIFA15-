// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// Applying an xdelta (VCDIFF) patch to a file, on the phone: the original file and the patch in, the
// patched file out. xdelta3 does the decoding (with its LZMA, DJW and FGK secondary compression, so
// patches made by the xdelta3 tool, xdelta UI or Delta Patcher all apply).

#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Writes `output` from `source` and `patch` (an existing output is replaced; a failed run leaves
// none). progress (may be NULL) gets how much of the patch was read and its size, now and then.
// Returns 0 when it worked; otherwise nonzero and *message (when message isn't NULL) says what went
// wrong in plain words, to free with free(). Slow for big files: run it off the main thread.
// cancel (may be NULL): set to nonzero to stop; the output is removed.
int v3k_xdelta_apply(const char *source, const char *patch, const char *output,
    void (*progress)(void *context, uint64_t done, uint64_t total), void *context,
    const volatile int *cancel, char **message);

#ifdef __cplusplus
}
#endif
