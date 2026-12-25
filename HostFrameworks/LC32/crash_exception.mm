#import <Foundation/Foundation.h>

#include "crash_exception.h"
#include "dynarmic_internal.h"
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

extern "C" __attribute__((cold, noreturn))
void abort_with_reason(
    uint32_t reasonNamespace, uint64_t reasonCode,
    const char *reasonString, uint64_t reasonFlags);

static constexpr size_t LC32GuestCrashExceptionReportPrefixMax = 64 * 1024;
static NSString *const LC32GuestCrashExceptionName =
    @"LC32GuestCrashException";
static NSString *const LC32GuestCrashExceptionTruncatedMarker =
    @"\n[remaining guest crash report omitted]";

namespace {

std::atomic<bool> gHangWatchdogStarted{false};
std::atomic<uint64_t> gHangHeartbeat{0};

void DumpGuestHangStackTrace(unsigned long thresholdSeconds) {
    Dynarmic::A32::Jit *jit = nullptr;
    {
        std::lock_guard<std::mutex> lock(nativeLifecycleMutex);
        if (nativeLifecycleState != NativeLifecycleState::Running ||
                sharedHandle.cb == nullptr) {
            std::fprintf(stderr,
                "[LC32] Hang watchdog: main thread unresponsive for >=%lus "
                "(guest JIT not active)\n",
                thresholdSeconds);
            std::fflush(stderr);
            return;
        }
        jit = DynarmicCallbacks32Jit(sharedHandle.cb);
    }
    if (jit == nullptr) {
        std::fprintf(stderr,
            "[LC32] Hang watchdog: main thread unresponsive for >=%lus "
            "(guest JIT not active)\n",
            thresholdSeconds);
        std::fflush(stderr);
        return;
    }
    const auto regs = jit->Regs();
    const u32 cpsr = static_cast<u32>(jit->Cpsr());
    const u32 pc = regs[Reg::PC];
    const u32 lr = regs[Reg::LR];
    const u32 sp = regs[Reg::SP];
    const u32 fp = regs[7];

    symbolicated_call frames[18];
    int frameCount = 0;
    frames[frameCount++].address = pc;
    if (lr != 0) {
        frames[frameCount++].address = lr;
    }
    u32 curFp = fp;
    for (int i = 0; i < 16 && curFp != 0; ++i) {
        if ((curFp & 3u) != 0 || curFp > UINT32_MAX - 8u) {
            break;
        }
        u32 nextFp = 0;
        u32 retAddr = 0;
        if (!read_guest_memory_with_permissions(
                curFp, &nextFp, sizeof(nextFp), PROT_READ) ||
            !read_guest_memory_with_permissions(
                curFp + 4u, &retAddr, sizeof(retAddr), PROT_READ)) {
            break;
        }
        if (retAddr == 0) {
            break;
        }
        frames[frameCount++].address = retAddr;
        if (nextFp <= curFp) {
            break;
        }
        curFp = nextFp;
    }

    const std::vector<GuestImageSnapshot> images = SnapshotGuestImages();
    symbolicate_call_stack(frames, frameCount, images);

    std::fprintf(stderr,
        "[LC32] Hang watchdog: main thread unresponsive for >=%lus\n"
        "  r0=%08x r1=%08x r2=%08x r3=%08x sp=%08x lr=%08x pc=%08x cpsr=%08x\n",
        thresholdSeconds,
        regs[0], regs[1], regs[2], regs[3], sp, lr, pc, cpsr);
    for (int i = 0; i < frameCount; ++i) {
        const symbolicated_call &f = frames[i];
        std::fprintf(stderr,
            "  #%02d 0x%08x %s + 0x%x (%s)\n",
            i, f.address,
            f.symbolName.empty() ? "<unknown>" : f.symbolName.c_str(),
            f.symbolOffset,
            f.imageName.empty() ? "?" : f.imageName.c_str());
    }
    std::fflush(stderr);
}

} // namespace

extern "C" __attribute__((visibility("hidden")))
void LC32StartHangWatchdogIfConfigured(void) {
    const char *env = std::getenv("LC32_HANG_WATCHDOG_SEC");
    if (env == nullptr || env[0] == '\0') {
        return;
    }
    char *end = nullptr;
    const unsigned long parsed = std::strtoul(env, &end, 10);
    if (end == env || *end != '\0' || parsed == 0) {
        return;
    }
    const unsigned long thresholdSec =
        parsed < 2 ? 2 : (parsed > 600 ? 600 : parsed);

    bool expected = false;
    if (!gHangWatchdogStarted.compare_exchange_strong(expected, true)) {
        return;
    }

    gHangHeartbeat.store(1, std::memory_order_release);
    std::thread([thresholdSec]() {
        uint64_t lastSeen = 0;
        bool reportedCurrentHang = false;
        const auto sleepInterval = std::chrono::seconds(thresholdSec);
        for (;;) {
            dispatch_async(dispatch_get_main_queue(), ^{
                gHangHeartbeat.fetch_add(1, std::memory_order_release);
            });
            std::this_thread::sleep_for(sleepInterval);
            if (nativeShutdownRequested.load(std::memory_order_acquire) ||
                    guestProcessExitRequested.load(std::memory_order_acquire)) {
                return;
            }
            const uint64_t now =
                gHangHeartbeat.load(std::memory_order_acquire);
            if (now == lastSeen) {
                if (!reportedCurrentHang) {
                    reportedCurrentHang = true;
                    DumpGuestHangStackTrace(thresholdSec);
                }
            } else {
                lastSeen = now;
                reportedCurrentHang = false;
            }
        }
    }).detach();
}

extern "C" __attribute__((visibility("hidden")))
int LC32IsGuestCrashException(NSException *exception) {
    return [exception.name isEqualToString:LC32GuestCrashExceptionName];
}

namespace {

thread_local char gLastHostCallBuffer[192] = {0};

} // namespace

extern "C" __attribute__((visibility("hidden")))
void LC32RecordLastHostCall(const char *kind, const char *name) {
    snprintf(gLastHostCallBuffer, sizeof(gLastHostCallBuffer),
        "%s:%s", kind ? kind : "?", name ? name : "?");
}

extern "C" __attribute__((visibility("hidden")))
const char *LC32GetLastHostCall(void) {
    return gLastHostCallBuffer[0] ? gLastHostCallBuffer : nullptr;
}

extern "C" __attribute__((cold, noreturn, visibility("hidden")))
void LC32ThrowGuestCrashException(
        const char *report, size_t reportLength,
        uint32_t fallbackNamespace, uint64_t fallbackCode,
        const char *fallbackReason) {
    NSException *exception = nil;
    @autoreleasepool {
        @try {
            NSString *reason = nil;
            const size_t reasonLength =
                reportLength < LC32GuestCrashExceptionReportPrefixMax
                    ? reportLength
                    : LC32GuestCrashExceptionReportPrefixMax;
            if (report != nullptr && reasonLength != 0) {
                reason = [[NSString alloc]
                    initWithBytes:report
                           length:reasonLength
                         encoding:NSUTF8StringEncoding];
                if (reason == nil) {
                    /* Guest paths and assertion text are byte strings and
                     * need not be valid UTF-8. Preserve every byte in the
                     * fatal diagnostic instead of losing the exception. */
                    reason = [[NSString alloc]
                        initWithBytes:report
                               length:reasonLength
                             encoding:NSISOLatin1StringEncoding];
                }
            }
            if (reason == nil) {
                reason = @"LiveExec32 guest process crashed";
            }
            if (reportLength > reasonLength) {
                reason = [reason stringByAppendingString:
                    LC32GuestCrashExceptionTruncatedMarker];
            }

            exception = [NSException
                exceptionWithName:LC32GuestCrashExceptionName
                             reason:reason
                           userInfo:nil];
        } @catch (__unused NSException *constructionException) {
            exception = nil;
        }

        /* Keep the fatal throw outside the construction @try so its own
         * NSException is not mistaken for an allocation/conversion error. */
        if (exception != nil) {
            @throw exception;
        }
    }

    /* Allocation failure should not turn a fatal guest crash into a return
     * through the JIT. Preserve the previous kernel termination fallback. */
    abort_with_reason(
        fallbackNamespace, fallbackCode,
        fallbackReason != nullptr ? fallbackReason :
            "LiveExec32 guest process crashed",
        0);
}
