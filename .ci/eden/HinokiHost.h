#pragma once
#include <stdbool.h>
#include <stddef.h>
typedef struct {
    bool (*ready)(void);
    bool (*usesPool)(void);
    size_t (*size)(void);
    bool (*take)(size_t, void **, void **);
    void (*giveBack)(void *, void *, size_t);
    int (*unpack)(const char *, const char *);
} HinokiEdenHost;
