// SPDX-License-Identifier: GPL-3.0-or-later
#include "../eden/Pacing.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
static double noise(double a) { return a * (2.0 * rand() / RAND_MAX - 1); }
// A game at `fps` whose frames arrive up to `jitter` seconds off, on a 60 Hz display for 20 s
static void run(double fps, double jitter, bool mix, double wantShown, double maxStep) {
    HKHistory h;
    HKHistoryReset(&h);
    double content[8] = {0}, next = 0.01, moment = 0, worst = 0, before = -1;
    int slot = 0, shown = 0, n = 0;
    for (int tick = 0; tick < 1200; ++tick) {
        const double now = tick / 60.0;
        while (next <= now) {
            content[slot] = n / fps;
            HKHistoryAdd(&h, next, slot);
            slot = (slot + 1) % 8;
            ++n;
            const double at = 0.01 + n / fps + noise(jitter);
            next = at > next + 0.003 ? at : next + 0.003;
        }
        const HKChoice c = HKChoose(&h, now, 1 / 60.0, mix);
        if (c.kind == HKNothing) continue;
        assert(c.a >= 0 && c.a < 8 && c.b >= 0 && c.phase >= 0 && c.phase < 1);
        moment = content[c.a] + c.phase * (content[c.b] - content[c.a]);
        if (tick > 120) {
            ++shown;
            assert(moment >= before - 1e-9); // never back in time
            if (moment - before > worst) worst = moment - before;
        }
        before = moment;
    }
    printf("%5.1f fps, jitter %4.1f ms, %s: %5.1f shown, longest step %4.1f ms\n", fps, jitter * 1e3,
           mix ? "made" : "real", shown / 18.0, worst * 1e3);
    assert(shown / 18.0 >= wantShown && worst <= maxStep);
}
int main(void) {
    run(30, 0, true, 58, 0.021);
    run(30, 0.004, true, 57, 0.030);
    run(37, 0.004, true, 57, 0.030);
    run(44, 0.004, true, 57, 0.030);
    run(24, 0.004, true, 57, 0.030);
    run(60, 0.001, true, 52, 0.060);
    run(40, 0.002, false, 38, 0.060);
    HKHistory h; // a pause, then on
    HKHistoryReset(&h);
    for (int i = 0; i < 10; ++i) HKHistoryAdd(&h, i / 30.0, i % 8);
    HKHistoryAdd(&h, 5, 3);
    assert(h.count == 1 && HKChoose(&h, 5.01, 1 / 60.0, true).kind == HKReal);
}
