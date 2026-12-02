// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// Unpacking .7z archives (mods are often shipped that way), with the 7-Zip project's C decoder
// (LZMA, LZMA2, PPMd, BCJ/ARM filters). Encrypted archives aren't supported.

#pragma once

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// Unpacks archive into the folder destination (created if needed). Returns true when everything
// was written; otherwise false and *message (when message isn't NULL) says what went wrong, to free
// with free(). Slow for big archives: run it off the main thread.
bool v3k_un7z(const char *archive, const char *destination, char **message);

// The file starts like a 7z archive (whatever its name)
bool v3k_is_7z(const char *path);

#ifdef __cplusplus
}
#endif
