// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
//
// This program is free software; you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation; either version 2 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License along
// with this program; if not, write to the Free Software Foundation, Inc.,
// 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.

#pragma once

// Which moment of a game to show at each refresh of the display.
//
// A game that draws 24, 37 or 50 pictures a second never lines up with a display that shows 60 or 120.
// Made pictures at fixed places between two of the game's ("one in the middle") only look right at half
// the display's rate. Here the display asks at every refresh, and the answer is the exact moment between
// two pictures of the game. The game's own times are smoothed first: motion is as even as the game's
// speed, not as uneven as its load. The price is a delay of about one picture of the game.
//
// Plain C++, tested on its own (.ci/tests/picture_clock.cpp). Times in seconds.

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

namespace renderer::metal {

class PictureClock {
public:
    static constexpr int KEEP = 3; // pictures of the game to choose from

    struct Choice {
        uint64_t older = 0, newer = 0; // the same: show this one as it is. 0: nothing to show
        double phase = 1.0; // 0: older, 1: newer
    };

    void reset() {
        *this = {};
    }

    // A picture of the game: when the game finished it, when it could be shown. True when pictures should
    // be made for the display's rate, false when the game is as fast as the display by itself.
    bool add(uint64_t id, double made_at, double ready_at, double refresh) {
        const double dt = made_at - last_made;
        const bool first = last_made <= 0.0 || dt <= 0.0 || dt > 0.35;
        last_made = made_at;
        if (first) {
            // a loading screen, a pause: start over, but remember the game's usual speed
            count = 0;
            push(id, made_at);
            return making;
        }
        steps[step_index++ % steps.size()] = dt;
        // the median: one slow picture is not a new speed
        std::array<double, 9> sorted{};
        const size_t used = std::min<size_t>(step_index, steps.size());
        std::copy_n(steps.begin(), used, sorted.begin());
        std::sort(sorted.begin(), sorted.begin() + used);
        const double median = sorted[used / 2];
        double mean = 0.0;
        for (size_t i = 0; i < used; i++)
            mean += std::clamp(sorted[i], median * 0.5, median * 1.6);
        mean /= static_cast<double>(used);
        interval = interval <= 0.0 || std::abs(mean - interval) > interval * 0.4 ? mean : interval + (mean - interval) * 0.15;

        const double expected = kept[count - 1].time + interval;
        const double error = made_at - expected;
        double time = std::abs(error) > interval * 1.2 ? made_at : expected + error * 0.18;
        time = std::max(time, kept[count - 1].time + interval * 0.25);
        push(id, time);
        const double late = std::clamp(ready_at - time, 0.0, interval);
        lateness = late > lateness ? lateness + (late - lateness) * 0.5 : lateness + (late - lateness) * 0.02;

        const double ratio = interval / refresh;
        if (making ? ratio < 1.03 : ratio > 1.07) {
            if (++turn >= (making ? 30 : 6)) {
                making = !making;
                turn = 0;
                delay = 0.0;
                // the newest picture is on screen: it stays until the delay is there
                last_moment = std::max(last_moment, kept[count - 1].time);
            }
        } else
            turn = 0;
        return making;
    }

    // What the display should show at `now` (always the time of the refresh, not of the call)
    Choice choose(double now, double refresh) {
        Choice choice;
        if (!count)
            return choice;
        const double wanted = interval + lateness + 0.001;
        if (delay <= 0.0 || std::abs(wanted - delay) > interval * 1.5)
            delay = wanted;
        else // unseen: at most 3 % faster or slower
            delay += std::clamp(wanted - delay, -0.03 * refresh, 0.03 * refresh);
        double moment = now - delay;
        // never back in time (unless the clock started over)
        if (moment < last_moment && last_moment - moment < wanted * 2.0)
            moment = last_moment;
        last_moment = moment;

        const Kept &newest = kept[count - 1];
        choice.older = choice.newer = newest.id;
        if (moment >= newest.time)
            return choice;
        for (int i = count - 1; i > 0; i--) {
            const Kept &a = kept[i - 1], &b = kept[i];
            if (moment < a.time && i > 1)
                continue;
            const double phase = std::clamp((moment - a.time) / (b.time - a.time), 0.0, 1.0);
            if (phase < 0.04)
                choice.older = choice.newer = a.id;
            else if (phase > 0.96)
                choice.older = choice.newer = b.id;
            else {
                choice.older = a.id;
                choice.newer = b.id;
                choice.phase = phase;
            }
            return choice;
        }
        choice.older = choice.newer = kept[0].id;
        return choice;
    }

    bool is_making() const {
        return making;
    }
    double seconds_between() const {
        return interval;
    }

private:
    struct Kept {
        uint64_t id;
        double time;
    };
    void push(uint64_t id, double time) {
        if (count == KEEP) {
            std::copy(kept.begin() + 1, kept.end(), kept.begin());
            count--;
        }
        kept[count++] = { id, time };
    }

    std::array<Kept, KEEP> kept{};
    int count = 0;
    std::array<double, 9> steps{};
    size_t step_index = 0;
    double last_made = 0.0, interval = 0.0, lateness = 0.0, delay = 0.0, last_moment = 0.0;
    bool making = false;
    int turn = 0;
};

} // namespace renderer::metal
