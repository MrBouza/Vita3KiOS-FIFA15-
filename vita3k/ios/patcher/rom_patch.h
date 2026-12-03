// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// Applying a patch of any common kind to a file, on the phone. The format is read from the patch
// itself, not its name: xdelta / VCDIFF (through xdelta3), IPS, IPS32, UPS and BPS. UPS and BPS
// carry checksums of the file they were made for and of the result, and both are checked.

#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// The patch's format, from its first bytes: "xdelta", "IPS", "IPS32", "UPS", "BPS", or NULL when it
// isn't one of them. The string is static.
const char *v3k_patch_format(const char *patch);

// Same contract as v3k_xdelta_apply (xdelta_patch.h): writes `output` from `source` and `patch`,
// leaves no output when it fails, *message says why in plain words (free() it), progress and cancel
// may be NULL. Returns 0 when it worked.
int v3k_patch_apply(const char *source, const char *patch, const char *output,
    void (*progress)(void *context, uint64_t done, uint64_t total), void *context,
    const volatile int *cancel, char **message);

#ifdef __cplusplus
}
#endif
