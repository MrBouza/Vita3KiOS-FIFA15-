// SPDX-License-Identifier: GPL-3.0-or-later
// Which picture belongs on the screen at a refresh of the display. Plain C, tested in
// .ci/tests/pacing.c. Frames of the game come in unevenly; each gets a smoothed time, and the display
// shows the game as it was a little over one frame ago, so there is a frame on both sides of that
// moment to make the one in between from. That works at any frame rate below the display's.
#pragma once
#include <math.h>
#include <stdbool.h>

enum { HKKept = 3 };
typedef struct {
    double stamp[HKKept]; // oldest first
    int slot[HKKept];
    int count;
    double interval;     // smoothed, 0 until known
    double arrival;      // of the newest, not smoothed
    double shownTime;    // the moment of the game last shown: never goes back
    int shownSlot;       // the real frame on the screen, -1 for a made one
    bool mixing;
} HKHistory;
typedef enum { HKNothing, HKReal, HKMade } HKKind;
typedef struct { HKKind kind; int a, b; float phase; } HKChoice;

static inline void HKHistoryReset(HKHistory *h) {
    h->count = 0;
    h->interval = h->arrival = h->shownTime = 0;
    h->shownSlot = -1;
    h->mixing = false;
}

// Takes the frame in `slot`, which arrived `now`
static inline void HKHistoryAdd(HKHistory *h, double now, int slot) {
    if (h->shownSlot == slot) h->shownSlot = -1; // the slot holds another picture now
    const double dt = now - h->arrival;
    double stamp = now;
    if (h->count && dt > 0.120) { // a pause, a loading screen: nothing to connect
        h->count = 0;
        h->interval = 0;
    } else if (h->count && dt > 0.002) {
        const double last = h->stamp[h->count - 1];
        h->interval = h->interval > 0 ? h->interval + 0.12 * (dt - h->interval) : dt;
        const double error = now - (last + h->interval);
        if (fabs(error) < 0.6 * h->interval) stamp = last + h->interval + 0.15 * error;
        if (stamp <= last) stamp = last + 0.001;
    } else if (h->count) {
        stamp = h->stamp[h->count - 1] + 0.001;
    }
    h->arrival = now;
    if (h->count == HKKept) {
        for (int i = 1; i < HKKept; ++i) {
            h->stamp[i - 1] = h->stamp[i];
            h->slot[i - 1] = h->slot[i];
        }
        --h->count;
    }
    h->stamp[h->count] = stamp;
    h->slot[h->count++] = slot;
}

// For the refresh that begins `now`, with `period` between two of them
static inline HKChoice HKChoose(HKHistory *h, double now, double period, bool canMix) {
    HKChoice none = {HKNothing, -1, -1, 0};
    if (!h->count) return none;
    // In between only when the display has refreshes to spare. Two limits, so that a game near the
    // display's own rate doesn't switch back and forth.
    if (!canMix || h->interval <= 0 || h->interval > 0.100) h->mixing = false;
    else if (h->interval > 1.30 * period) h->mixing = true;
    else if (h->interval < 1.15 * period) h->mixing = false;

    int real = h->count - 1;
    if (h->mixing && h->count > 1) {
        double t = now - 1.15 * h->interval;
        if (t < h->shownTime) t = h->shownTime;
        h->shownTime = t;
        if (t <= h->stamp[0]) {
            real = 0;
        } else {
            for (int i = 1; i < h->count; ++i) {
                if (t >= h->stamp[i]) continue;
                const double phase = (t - h->stamp[i - 1]) / (h->stamp[i] - h->stamp[i - 1]);
                if (phase < 0.10) { real = i - 1; break; }
                if (phase > 0.90) { real = i; break; }
                h->shownSlot = -1;
                HKChoice made = {HKMade, h->slot[i - 1], h->slot[i], (float)phase};
                return made;
            }
        }
    } else {
        h->shownTime = h->stamp[real];
    }
    if (h->shownSlot == h->slot[real]) return none; // already there
    h->shownSlot = h->slot[real];
    HKChoice shown = {HKReal, h->slot[real], h->slot[real], 0};
    return shown;
}
