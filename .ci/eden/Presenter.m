// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import "HinokiHost.h"

// The Switch display with MetalFX and frame generation is the app's (renderer/metal/switch_display.h):
// the core only draws its pictures into Metal textures and hands them over. Without either option,
// for the system applets, or if anything refuses, the core presents by itself as it does upstream.
extern const HinokiEdenHost *HKHost(void);
extern id HKOption(NSString *);
extern bool HKCanPresent(void);

void HKLayout(CALayer *base) {
    if (HKHost()) HKHost()->displayLayout((__bridge void *)base);
}

void HKClear(void) {
    if (HKHost()) HKHost()->displayClose();
}

static bool upscales;
void HKPrepare(void *layer) {
    HKClear();
    upscales = false;
    if (!HKHost()) return;
    HinokiDisplayOptions options = {0};
    options.generate = [HKOption(@"eden_fg") boolValue];
    options.upscale = [HKOption(@"eden_fx") boolValue];
    const NSInteger target = [HKOption(@"eden_target") integerValue];
    options.targetHz = target == 60 || target == 90 || target == 120 ? (unsigned)target : 0;
    // Automatic: iPhones stay at 60 (heat), 90 and 120 only when they are chosen
    if (options.targetHz == 0 && UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad) options.targetHz = 60;
    id height = HKOption(@"eden_output");
    const NSInteger limit = height ? [height integerValue] : 900;
    options.outputHeight = limit == 720 || limit == 900 || limit == 1080 ? (unsigned)limit : 0;
    options.canPresent = HKCanPresent;
    upscales = options.upscale;
    if (options.generate || options.upscale) HKHost()->displayOpen(layer, &options);
}

// MetalFX takes the picture as the game drew it: no scaling filter of the core before it
bool HKUpscales(void) { return upscales && HKHost()->displayActive(); }
bool HKEnabled(void) { return HKHost() && HKHost()->displayActive(); }
void HKGiveUp(void) { if (HKHost()) HKHost()->displayGiveUp(); }
void HKPictureSize(unsigned sw, unsigned sh, unsigned *w, unsigned *h) { HKHost()->displaySize(sw, sh, w, h); }
int HKTakeSlot(void) { return HKHost()->displayTake(); }
void HKReturnSlot(int slot) { HKHost()->displayReturn(slot); }
void HKShow(int slot, void *texture, long long time) { HKHost()->displayShow(slot, texture, time); }
double HKDisplayRate(void) { return HKHost() ? HKHost()->displayRate() : 0; }
