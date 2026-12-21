#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
typedef struct {
    bool (*ready)(void);
    bool (*usesPool)(void);
    size_t (*size)(void);
    bool (*take)(size_t, void **, void **);
    void (*giveBack)(void *, void *, size_t);
    int (*unpack)(const char *, const char *);
    bool (*helpers)(void);
    uint64_t (*back)(void *, uint64_t, bool);
    void (*endLoan)(void);
} HinokiEdenHost;
