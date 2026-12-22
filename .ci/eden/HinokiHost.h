#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
// The Switch display with MetalFX and frame generation lives in the app (renderer/metal/switch_display.h)
typedef struct {
    bool generate, upscale;
    unsigned targetHz, outputHeight; // 0: the display's own
    bool (*canPresent)(void);
} HinokiDisplayOptions;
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
    bool (*displayOpen)(void *layer, const HinokiDisplayOptions *options);
    void (*displayLayout)(void *layer);
    void (*displayClose)(void);
    bool (*displayActive)(void);
    void (*displayGiveUp)(void);
    void (*displaySize)(unsigned sourceWidth, unsigned sourceHeight, unsigned *width, unsigned *height);
    int (*displayTake)(void);
    void (*displayReturn)(int slot);
    void (*displayShow)(int slot, void *texture, int64_t time);
    double (*displayRate)(void);
    void (*displayReport)(char *text, size_t size);
    // For crash reports: which game runs in the Switch core (NULL: none)
    void (*playing)(const char *title);
} HinokiEdenHost;
