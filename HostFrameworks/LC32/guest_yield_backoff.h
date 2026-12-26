#pragma once

#include <cstdint>

namespace LC32 {

// Adaptive backoff for tight guest spin loops calling sched_yield / swtch_pri.
// Tracks per-thread consecutive yield calls within a short window and sleeps
// briefly after sustained spinning so emulator threads do not burn 100% CPU
// waiting on another guest thread or host event.
void GuestYieldBackoff();

// Resets the calling thread's consecutive spin streak (e.g., after completing
// meaningful blocking I/O or leaving a spin loop).
void GuestYieldBackoffReset();

} // namespace LC32
