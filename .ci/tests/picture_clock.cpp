// g++ -std=c++20 -Ivita3k/renderer/include .ci/tests/picture_clock.cpp && ./a.out
// Plays games of many speeds against 60 and 120 Hz displays and measures how even the motion is.
#include <renderer/metal/picture_clock.h>

#include <cstdio>
#include <deque>
#include <map>
#include <random>
#include <vector>

using renderer::metal::PictureClock;

struct Result {
    double judder_ms, holds, delay_ms;
};

// judder: how far each step of the shown motion is from an even one (root mean square)
static Result play(double fps, double noise, double hitch_every, double hz, bool make) {
    std::mt19937 random(7);
    std::normal_distribution<double> normal(0.0, noise);
    PictureClock clock;
    const double refresh = 1.0 / hz;
    std::vector<std::pair<double, double>> made; // when, ready
    double t = 1.0, content = 0.0;
    std::vector<double> truth; // the game time in each picture
    int n = 0;
    while (t < 31.0) {
        double step = std::max(0.004, (1.0 / fps) * (1.0 + normal(random)));
        if (hitch_every > 0 && ++n % static_cast<int>(hitch_every * fps) == 0)
            step += 0.06;
        t += step;
        content += step;
        made.emplace_back(t, t + 0.004 + 0.002 * std::abs(normal(random)));
        truth.push_back(content);
    }
    size_t next = 0;
    std::map<uint64_t, double> time_of;
    uint64_t newest = 0;
    double last = -1, sum = 0, delay = 0;
    int steps = 0, holds = 0;
    bool making = false;
    for (double now = 1.0; now < 30.0; now += refresh) {
        while (next < made.size() && made[next].second <= now) {
            newest = next + 1;
            time_of[newest] = truth[next];
            making = clock.add(newest, made[next].first, made[next].second, refresh);
            next++;
        }
        if (!newest)
            continue;
        double shown = time_of[newest];
        if (make && making) {
            const auto c = clock.choose(now, refresh);
            shown = time_of[c.older] * (1 - c.phase) + time_of[c.newer] * c.phase;
        }
        if (now > 4.0) {
            const double step = shown - last;
            sum += (step - refresh) * (step - refresh);
            holds += step < refresh * 0.02;
            delay += (now - 1.0) - shown;
            steps++;
            if (step < -1e-9) {
                std::printf("FAILED: motion ran backwards\n");
                std::exit(1);
            }
        }
        last = shown;
    }
    return { std::sqrt(sum / steps) * 1000, 100.0 * holds / steps, delay / steps * 1000 };
}

int main() {
    bool ok = true;
    for (const double hz : { 60.0, 120.0 }) {
        for (const double fps : { 20.0, 27.0, 30.0, 38.0, 45.0, 52.0, 60.0 }) {
            for (const auto &[noise, hitch] : { std::pair{ 0.02, 0.0 }, std::pair{ 0.15, 0.0 }, std::pair{ 0.10, 2.0 } }) {
                const Result off = play(fps, noise, hitch, hz, false), on = play(fps, noise, hitch, hz, true);
                std::printf("%3.0f Hz, %2.0f FPS, noise %2.0f %%%s: unevenness %5.1f ms -> %4.1f ms, repeated %3.0f %% -> %2.0f %%, delay +%.0f ms\n", hz, fps,
                    noise * 100, hitch ? ", hitches" : "         ", off.judder_ms, on.judder_ms, off.holds, on.holds, on.delay_ms - off.delay_ms);
                if (fps < 55 && !hitch && on.judder_ms > off.judder_ms * 0.5)
                    ok = false;
            }
        }
    }
    std::printf(ok ? "ok\n" : "FAILED\n");
    return !ok;
}
