#include "guest_yield_backoff.h"

#include <chrono>
#include <sched.h>
#include <unistd.h>

namespace LC32 {
namespace {

using SteadyClock = std::chrono::steady_clock;

constexpr auto kSpinWindow = std::chrono::microseconds(500);
constexpr auto kResetGap = std::chrono::milliseconds(2);
constexpr uint32_t kYieldOnlyLimit = 8;
constexpr uint32_t kShortSleepLimit = 32;
constexpr uint32_t kMediumSleepLimit = 128;

struct ThreadYieldState {
    SteadyClock::time_point lastCall{};
    uint32_t streak = 0;
    bool initialized = false;
};

thread_local ThreadYieldState gThreadYieldState;

} // namespace

void GuestYieldBackoff() {
    ThreadYieldState &state = gThreadYieldState;
    const SteadyClock::time_point now = SteadyClock::now();

    if (!state.initialized) {
        state.initialized = true;
        state.lastCall = now;
        state.streak = 0;
        (void)sched_yield();
        return;
    }

    const auto elapsed = now - state.lastCall;
    state.lastCall = now;

    if (elapsed > kResetGap) {
        state.streak = 0;
        (void)sched_yield();
        return;
    }

    if (elapsed <= kSpinWindow) {
        if (state.streak < UINT32_MAX) {
            ++state.streak;
        }
    } else if (state.streak > 0) {
        --state.streak;
    }

    if (state.streak < kYieldOnlyLimit) {
        (void)sched_yield();
    } else if (state.streak < kShortSleepLimit) {
        usleep(50);
    } else if (state.streak < kMediumSleepLimit) {
        usleep(200);
    } else {
        usleep(1000);
    }
}

void GuestYieldBackoffReset() {
    gThreadYieldState.streak = 0;
    gThreadYieldState.initialized = false;
}

} // namespace LC32
