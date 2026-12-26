#include "dynarmic_internal.h"
#include "dynarmic_syscalls.h"
#include "darwin_file_syscalls.h"
#include "crash_exception.h"
#include "guest_mach_messages.h"
#include "guest_yield_backoff.h"
#include "LC32GameProfile.h"
#include <mach/exception_types.h>
#include <cmath>
#include <sys/resource.h>

extern "C" uint32_t LC32_Metal_DispatchInline(uint32_t opcode, uint32_t guestCall, uint32_t stack);

#ifndef SYS_sigreturn
#define SYS_sigreturn 184
#endif
#ifndef SYS___sigsuspend
#define SYS___sigsuspend 111
#endif
#ifndef SYS___sigwait
#define SYS___sigwait 330
#endif
#ifndef SYS___sigsuspend_nocancel
#define SYS___sigsuspend_nocancel 410
#endif
#ifndef SYS___sigwait_nocancel
#define SYS___sigwait_nocancel 411
#endif

#ifndef SYS_recvmsg_nocancel
#define SYS_recvmsg_nocancel 401
#endif
#ifndef SYS_msync_nocancel
#define SYS_msync_nocancel 405
#endif
#ifndef SYS_statfs
#define SYS_statfs 157
#endif
#ifndef SYS_fstatfs
#define SYS_fstatfs 158
#endif
#ifndef SYS_stat
#define SYS_stat 188
#endif
#ifndef SYS_fstat
#define SYS_fstat 189
#endif
#ifndef SYS_lstat
#define SYS_lstat 190
#endif
#ifndef SYS_getdirentries
#define SYS_getdirentries 196
#endif
#ifndef SYS_mincore
#define SYS_mincore 78
#endif
#ifndef SYS_setitimer
#define SYS_setitimer 83
#endif
#ifndef SYS_getitimer
#define SYS_getitimer 86
#endif
#ifndef SYS_kdebug_trace64
#define SYS_kdebug_trace64 178
#endif
#ifndef SYS_kdebug_trace
#define SYS_kdebug_trace 180
#endif
#ifndef SYS_mlock
#define SYS_mlock 203
#endif
#ifndef SYS_munlock
#define SYS_munlock 204
#endif
#ifndef SYS_open_dprotected_np
#define SYS_open_dprotected_np 216
#endif
#ifndef SYS_setattrlist
#define SYS_setattrlist 221
#endif
#ifndef SYS_exchangedata
#define SYS_exchangedata 223
#endif
#ifndef SYS_fgetattrlist
#define SYS_fgetattrlist 228
#endif
#ifndef SYS_fsetattrlist
#define SYS_fsetattrlist 229
#endif
#ifndef SYS_sem_open
#define SYS_sem_open 268
#endif
#ifndef SYS_sem_close
#define SYS_sem_close 269
#endif
#ifndef SYS_sem_unlink
#define SYS_sem_unlink 270
#endif
#ifndef SYS_sem_wait
#define SYS_sem_wait 271
#endif
#ifndef SYS_sem_trywait
#define SYS_sem_trywait 272
#endif
#ifndef SYS_sem_post
#define SYS_sem_post 273
#endif
#ifndef SYS_sem_wait_nocancel
#define SYS_sem_wait_nocancel 420
#endif
#ifndef SYS_fsgetpath
#define SYS_fsgetpath 427
#endif
#ifndef SYS_guarded_close_np
#define SYS_guarded_close_np 441
#endif
#ifndef SYS_guarded_open_np
#define SYS_guarded_open_np 442
#endif
#ifndef SYS_guarded_kqueue_np
#define SYS_guarded_kqueue_np 443
#endif
#ifndef SYS_openat
#define SYS_openat 463
#endif
#ifndef SYS_openat_nocancel
#define SYS_openat_nocancel 464
#endif
#ifndef SYS_renameat
#define SYS_renameat 465
#endif
#ifndef SYS_faccessat
#define SYS_faccessat 466
#endif
#ifndef SYS_fchmodat
#define SYS_fchmodat 467
#endif
#ifndef SYS_fchownat
#define SYS_fchownat 468
#endif
#ifndef SYS_fstatat
#define SYS_fstatat 469
#endif
#ifndef SYS_fstatat64
#define SYS_fstatat64 470
#endif
#ifndef SYS_linkat
#define SYS_linkat 471
#endif
#ifndef SYS_unlinkat
#define SYS_unlinkat 472
#endif
#ifndef SYS_readlinkat
#define SYS_readlinkat 473
#endif
#ifndef SYS_symlinkat
#define SYS_symlinkat 474
#endif
#ifndef SYS_mkdirat
#define SYS_mkdirat 475
#endif
#ifndef SYS_guarded_open_dprotected_np
#define SYS_guarded_open_dprotected_np 484
#endif

namespace {
static kern_return_t WaitForGuestSemaphore(
        semaphore_t semaphore, const mach_timespec_t *timeout = nullptr) {
    // Do not normalize an invalid timeout into a valid deadline.
    if (timeout != nullptr &&
            (timeout->tv_nsec < 0 || timeout->tv_nsec >= 1000000000)) {
        return semaphore_timedwait_trap(
            semaphore, timeout->tv_sec, timeout->tv_nsec);
    }
    using Clock = std::chrono::steady_clock;
    const auto deadline = timeout != nullptr
        ? Clock::now() + std::chrono::seconds(timeout->tv_sec) +
            std::chrono::nanoseconds(timeout->tv_nsec)
        : Clock::time_point{};
    static const uint32_t mainThreadWakeMs = [] {
        const char *env = getenv("LC32_MACH_SEMAPHORE_WAKE_MS");
        if (env == nullptr || env[0] == '\0') {
            return 0u;
        }
        char *end = nullptr;
        unsigned long parsed = strtoul(env, &end, 10);
        if (end == env || *end != '\0' || parsed == 0) {
            return 0u;
        }
        return static_cast<uint32_t>(std::min<unsigned long>(parsed, 60000UL));
    }();
    for (;;) {
        bool threadStateInterrupted = false;
        kern_return_t result = KERN_SUCCESS;
        {
            GuestVmEpochParkGuard parkGuard;
            result = debugger_aware_host_wait([&] {
                if (timeout == nullptr) {
                    if (mainThreadWakeMs > 0 && pthread_main_np() != 0) {
                        return semaphore_timedwait_trap(
                            semaphore, mainThreadWakeMs / 1000u,
                            (mainThreadWakeMs % 1000u) * 1000000u);
                    }
                    return semaphore_wait_trap(semaphore);
                }
                const auto remaining = std::max(
                    std::chrono::duration_cast<std::chrono::nanoseconds>(
                        deadline - Clock::now()).count(), int64_t{0});
                return semaphore_timedwait_trap(
                    semaphore, static_cast<unsigned>(remaining / 1000000000),
                    static_cast<unsigned>(remaining % 1000000000));
            }, static_cast<kern_return_t>(KERN_ABORTED), &threadStateInterrupted);
        }
        // Register inspection/suspension is invisible to the guest wait.
        // Never consume a successful signal twice or swallow unrelated errors,
        // guest interruptions, shutdown, scheduler transitions, or a debugger
        // step's return boundary.
        if (result != KERN_ABORTED || !threadStateInterrupted ||
                nativeShutdownRequested.load(std::memory_order_acquire) ||
                guestProcessExitRequested.load(std::memory_order_acquire) ||
                debuggerAllStopRequested.load(std::memory_order_acquire) ||
                GuestContextTransitionPending() ||
                GuestCallbackExecutorDebuggerStepPending()) {
            return result;
        }
    }
}

struct GuestCrashExceptionPayload {
    std::string report;
    std::string fallbackReason;
    uint32_t fallbackNamespace;
    uint64_t fallbackCode;
};
}

static void AppendCrashReportText(
        std::string &report, const std::string &text) {
    constexpr char truncatedMarker[] = "\n[report truncated]\n";
    constexpr size_t markerLength = sizeof(truncatedMarker) - 1;
    constexpr size_t payloadLimit =
        LC32_FULL_CRASH_REPORT_MAX - markerLength;
    if (text.empty()) {
        return;
    }
    if (report.size() >= payloadLimit) {
        if (report.size() == payloadLimit) {
            report.append(truncatedMarker, markerLength);
        }
        return;
    }
    const size_t available = payloadLimit - report.size();
    if (text.size() <= available) {
        report.append(text);
        return;
    }
    report.append(text.data(), available);
    report.append(truncatedMarker, markerLength);
}

static void AppendCrashReportFormat(
        std::string &report, const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    const std::string formatted = FormatString(format, arguments);
    va_end(arguments);
    AppendCrashReportText(report, formatted);
}

static const char *GuestSignalName(int signal) {
    switch (signal) {
        case SIGABRT: return "SIGABRT";
        case SIGBUS: return "SIGBUS";
        case SIGILL: return "SIGILL";
        case SIGINT: return "SIGINT";
        case SIGSEGV: return "SIGSEGV";
        case SIGSYS: return "SIGSYS";
        case SIGTRAP: return "SIGTRAP";
        default: return "unknown";
    }
}

static std::string GuestImageBasename(const std::string &path) {
    const size_t separator = path.find_last_of('/');
    return separator == std::string::npos
        ? path
        : path.substr(separator + 1);
}

static std::string SanitizeCompactCrashText(
        const std::string &text, size_t maximumLength) {
    std::string result;
    result.reserve(std::min(text.size(), maximumLength));
    bool previousWasSpace = false;
    bool truncated = false;
    for (const unsigned char character : text) {
        const bool whitespace = character == '\n' || character == '\r' ||
            character == '\t';
        const unsigned char output = whitespace ? ' ' : character;
        if (output == ' ' && previousWasSpace) {
            continue;
        }
        if (output < 0x20 || output == 0x7f) {
            continue;
        }
        if (result.size() == maximumLength) {
            truncated = true;
            break;
        }
        result.push_back(static_cast<char>(output));
        previousWasSpace = output == ' ';
    }
    if (truncated && result.size() >= 3) {
        result.replace(result.size() - 3, 3, "...");
    }
    return result;
}

static bool GuestAbortReasonIsUsable(
        const GuestAbortMetadata &metadata) {
    return metadata.valid && metadata.reasonNamespace > 0 &&
        metadata.reasonNamespace <=
            LC32_OS_REASON_MAX_VALID_NAMESPACE;
}

static uint32_t GuestAbortReasonNamespace(
        const GuestAbortMetadata &metadata) {
    return GuestAbortReasonIsUsable(metadata)
        ? metadata.reasonNamespace
        : LC32_OS_REASON_LIBSYSTEM;
}

static uint64_t GuestAbortReasonCode(
        const GuestAbortMetadata &metadata) {
    return GuestAbortReasonIsUsable(metadata)
        ? metadata.reasonCode
        : LC32_GUEST_CRASH_REASON_CODE;
}

[[noreturn]] static void ThrowGuestCrashExceptionPayload(
        const GuestAbortMetadata &metadata,
        std::string fullReport,
        std::string compactReason) {
    if (compactReason.empty()) {
        compactReason = "LiveExec32 guest process crashed";
    }
    if (compactReason.size() > LC32_OS_REASON_STRING_MAX) {
        compactReason.resize(LC32_OS_REASON_STRING_MAX);
    }

    const uint32_t reasonNamespace =
        GuestAbortReasonNamespace(metadata);
    const uint64_t reasonCode =
        GuestAbortReasonCode(metadata);

    /* DumpCrashReport catches this private transport value before its broad
     * failure handlers, then raises the Objective-C exception from that
     * handler. An NSException raised here would otherwise be swallowed by
     * the catch (...) which protects report construction. */
    throw GuestCrashExceptionPayload{
        std::move(fullReport), std::move(compactReason),
        reasonNamespace, reasonCode};
}

static bool IsBenignGuestThreadSignal(u32 sig) {
    switch (sig) {
        case SIGUSR1:
        case SIGUSR2:
        case SIGPIPE:
        case SIGCONT:
        case SIGWINCH:
            return true;
        default:
            return false;
    }
}

static void LogBenignGuestSignalOnce(const char *syscallName, u32 sig) {
    if (sig >= 64) {
        return;
    }
    static std::atomic<uint64_t> loggedMask{0};
    const uint64_t bit = uint64_t{1} << sig;
    if ((loggedMask.fetch_or(bit, std::memory_order_relaxed) & bit) == 0) {
        fprintf(stderr,
            "[LC32] Ignoring benign guest %s signal %u (non-fatal)\n",
            syscallName, sig);
        fflush(stderr);
    }
}

class DynarmicCallbacks32 final : public Dynarmic::A32::UserCallbacks {
private:
    bool dumpingBacktrace = false;
    ~DynarmicCallbacks32() = default;

public:
    void destroy() {
        this->cp15 = nullptr;
        delete this;
    }

    DynarmicCallbacks32(khash_t(memory) *memory)
        : memory{memory}, cp15(std::make_shared<DynarmicCP15>()) {}

    bool IsReadOnlyMemory(u32 vaddr) override {
        if (guestDebuggerEnabled.load(std::memory_order_relaxed)) {
            return false;
        }
        return IsGuestImmutableTextPage(vaddr);
    }

    /*
     * Instruction fixes for races that real 2012 hardware happened to win.
     * The JIT sees the replacement word; guest memory keeps the original, so
     * the game's own reads of its code are unchanged. Each fix applies only
     * when the word and its neighbours match the shipped binary exactly.
     * Ported from kingfisher5656/liveexec32 (Apache-2.0).
     */
    struct GuestCodeFix {
        u32 address;
        u32 before, original, after;
        u32 replacement;
        const char *description;
        bool (*enabled)() = nullptr; // optional extra condition
    };
    /* 9mm on the 16:9 fixed canvas rendering above 2x (LC32GameProfile.h). */
    static bool NineMMWidescreenCanvasAboveRetina() {
        using Fn = double (*)();
        static const Fn phoneLongEdge =
            reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "LC32UIKitPhoneCanvasLongEdge"));
        return phoneLongEdge != nullptr &&
            phoneLongEdge() == 568.0 &&
            LC32GameProfileCanvasScale() > 2.0;
    }
    /* Zen Garden on a 1024-point-tall iPad, on the iPad's own screen. */
    static bool ZenGardenNativeIPadSplash() {
        using Fn = bool (*)();
        static const Fn ipadClassicHeight =
            reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "LC32UIKitIPadScreenIsClassicHeight"));
        static const Fn guestGetsClassicIPad =
            reinterpret_cast<Fn>(dlsym(RTLD_DEFAULT, "LC32UIKitGuestGetsClassicIPadScreen"));
        return ipadClassicHeight != nullptr &&
            guestGetsClassicIPad != nullptr &&
            ipadClassicHeight() &&
            !guestGetsClassicIPad();
    }
    static bool GuestCodeSpanMatches(u32 address, const u32 *words,
                                     size_t count) {
        for (size_t index = 0; index < count; ++index) {
            u32 word = 0;
            if (!read_guest_memory_with_permissions(
                    address + 4 * static_cast<u32>(index), &word,
                    sizeof(word), PROT_EXEC) || word != words[index])
                return false;
        }
        return true;
    }
    /* Prince of Persia Classic fullPathFromRelativePath, shipped (iPhone). */
    static bool PrinceOfPersiaClassicPathCodeIntact() {
        static const u32 shipped[] = {
            0x466fb580, 0x9002b083, 0xf72f9802, 0xf7fffff5,
            0x9000fe73, 0x90019800, 0xb0039801};
        return GuestCodeSpanMatches(0x110d3498, shipped,
            sizeof(shipped) / sizeof(shipped[0]));
    }
    /* The same function in Prince of Persia Classic HD (iPad). */
    static bool PrinceOfPersiaClassicHDPathCodeIntact() {
        static const u32 shipped[] = {
            0x466fb580, 0x9002b083, 0xf7299802, 0xf7fff969,
            0x9000fe73, 0x90019800, 0xb0039801};
        return GuestCodeSpanMatches(0x110dab7c, shipped,
            sizeof(shipped) / sizeof(shipped[0]));
    }
    /* PvZ2 (Chinese 1.0.3) Wwise CAkSrcAAC async task base ctor + both callers. */
    static bool PvZ2AsyncAACTaskCodeIntact() {
        static const u32 baseCtor[] = {
            0x91033008, 0xe8842102, 0x46280003, 0xece8f291};
        static const u32 baseExCaller[] = {
            0x25024606, 0x4630b1ce, 0xfc1ef7ff, 0x5090f64c, 0x002ef2c0,
            0x68004478, 0x60303008, 0x676663f4, 0x7c2168e0};
        static const u32 hwDecCaller[] = {
            0x25024606, 0x4630b1d6, 0xff94f7fd, 0x40a4f24b, 0x002ef2c0,
            0x68004478, 0x60303008, 0xf8c463f4, 0x68e06094};
        return GuestCodeSpanMatches(0x112d77d8, baseCtor,
                sizeof(baseCtor) / sizeof(baseCtor[0])) &&
            GuestCodeSpanMatches(0x112d7f68, baseExCaller,
                sizeof(baseExCaller) / sizeof(baseExCaller[0])) &&
            GuestCodeSpanMatches(0x112d987c, hwDecCaller,
                sizeof(hwDecCaller) / sizeof(hwDecCaller[0]));
    }
    /* PvZ2 (International 3.0.1) Wwise CAkSrcAAC async task base ctor + both callers. */
    static bool PvZ2_301AsyncAACTaskCodeIntact() {
        static const u32 baseCtor[] = {
            0x91033008, 0xe8842102, 0x46280003, 0xee9ef362};
        static const u32 baseExCaller[] = {
            0x25024606, 0x4630b1ce, 0xfc1ef7ff, 0x2034f246, 0x0043f2c0,
            0x68004478, 0x60303008, 0x676663f4, 0x7c2168e0};
        static const u32 hwDecCaller[] = {
            0x25024606, 0x4630b1d6, 0xff94f7fd, 0x104cf644, 0x0043f2c0,
            0x68004478, 0x60303008, 0xf8c463f4, 0x68e06094};
        return GuestCodeSpanMatches(0x1146e228, baseCtor,
                sizeof(baseCtor) / sizeof(baseCtor[0])) &&
            GuestCodeSpanMatches(0x1146e9b8, baseExCaller,
                sizeof(baseExCaller) / sizeof(baseExCaller[0])) &&
            GuestCodeSpanMatches(0x114702cc, hwDecCaller,
                sizeof(hwDecCaller) / sizeof(hwDecCaller[0]));
    }
    /* Monster Hunter Freedom Unite's wait for its display list, shipped. */
    static bool MonsterHunterDrawSyncCodeIntact() {
        static const u32 shipped[] = {
            0xb1507960, 0x0534f104, 0xf1194628, 0x4628ed5a, 0xed5ef119,
            0x28007960, 0x6fe0d1f6, 0x67e03801};
        return GuestCodeSpanMatches(0x112a5d88, shipped,
            sizeof(shipped) / sizeof(shipped[0]));
    }
    /* Snoopy's Street Fair 1.28.2 BeelineAnalyticsString UTF-8 conversion, shipped. */
    static bool SnoopysFairBeelineToCStringCodeIntact() {
        static const u32 shipped[] = {
            0xf646ee98, 0xf2c071f2, 0xe9d40115, 0x44792300, 0x1400f240,
            0x4400f6c9, 0x68096812, 0x0283eb02, 0x940000b3, 0xee84f01c};
        return GuestCodeSpanMatches(0x116edbd0, shipped,
            sizeof(shipped) / sizeof(shipped[0]));
    }
    u32 SubstituteGuestCode(u32 vaddr, u32 word) {
        static const GuestCodeFix fixes[] = {
            /* Modern Combat 4 1.2.1 */
            {0x1158eb24, 0x68810f1c, 0xdd242900, 0x21dcf641, 0xe0242900,
             "Modern Combat 4 resource attach always takes its lock"},
            {0x110bab2c, 0xfedef79c, 0x68a84605, 0x0001f020, 0xd00d0005,
             "Modern Combat 4 mission entity check skips missing entities"},
            {0x110bab30, 0x68a84605, 0x0001f020, 0xd1092808, 0x084068a8,
             "Modern Combat 4 mission entity check skips missing entities"},
            {0x110bab34, 0x0001f020, 0xd1092808, 0xf79c4628, 0xd1092804,
             "Modern Combat 4 mission entity check skips missing entities"},
            {0x110113f0, 0xbf004770, 0xaf01b590, 0xf646b086, 0xaf014770,
             "Modern Combat 4 trophy unlocks skip the banner that crashes"},
            {0x1145c21c, 0xf4608a4d, 0xf2c7aa1f, 0xf460b74d, 0xf3c0aa30,
             "Modern Combat 4 3D binaural resampler uses 0x7fff phase mask"},
            /* Gangstar Rio 1.4.11 (#102) */
            {0x110ee214, 0x02c4f896, 0xd0222800, 0x781cf506, 0xe0222800,
             "Gangstar Rio world streaming skips its stale mapped pointer"},
            {0x110ee334, 0xf896d021, 0xb19002c4, 0x9c069d05, 0xe01202c4,
             "Gangstar Rio world streaming skips its stale mapped pointer"},
            /* 9mm 1.0.3 */
            {0x11105094, 0xbf00bdb0, 0xaf01b590, 0x8b02ed2d, 0x47702001,
             "9mm uses its 16:9 layouts on the 3x widescreen canvas",
             NineMMWidescreenCanvasAboveRetina},
            /* Ace Combat Xi 1.1.3 */
            {0x0005d464, 0xe1a03723, 0xe785300c, 0xe59f30c0, 0xe785b00c,
             "Ace Combat Xi skips its startup memory purge"},
            /* Epic Zen Garden 1.1.0 */
            {0x0058e6d0, 0xc800f07c, 0xf9e6f000, 0xd116280c, 0xbf002000,
             "Zen Garden takes its iPad launch image on this iPad",
             ZenGardenNativeIPadSplash},
            {0x0058ea4c, 0xf07b4621, 0x2003ce42, 0xed9fe6cc, 0x2000ce42,
             "Zen Garden shows its iPad launch image upright",
             ZenGardenNativeIPadSplash},
            /* Prince of Persia Classic 2.0.1 (iPhone & iPad HD) */
            {0x110d349c, 0x466fb580, 0x9002b083, 0xf72f9802, 0xb120b083,
             "Prince of Persia Classic keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicPathCodeIntact},
            {0x110d34a0, 0x9002b083, 0xf72f9802, 0xf7fffff5, 0x292f7801,
             "Prince of Persia Classic keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicPathCodeIntact},
            {0x110d34a4, 0xf72f9802, 0xf7fffff5, 0x9000fe73, 0xf72fbf18,
             "Prince of Persia Classic keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicPathCodeIntact},
            {0x110d34a8, 0xf7fffff5, 0x9000fe73, 0x90019800, 0xf7fffff3,
             "Prince of Persia Classic keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicPathCodeIntact},
            {0x110d34ac, 0x9000fe73, 0x90019800, 0xb0039801, 0x9001fe71,
             "Prince of Persia Classic keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicPathCodeIntact},
            {0x110dab80, 0x466fb580, 0x9002b083, 0xf7299802, 0xb120b083,
             "Prince of Persia Classic HD keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicHDPathCodeIntact},
            {0x110dab84, 0x9002b083, 0xf7299802, 0xf7fff969, 0x292f7801,
             "Prince of Persia Classic HD keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicHDPathCodeIntact},
            {0x110dab88, 0xf7299802, 0xf7fff969, 0x9000fe73, 0xf729bf18,
             "Prince of Persia Classic HD keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicHDPathCodeIntact},
            {0x110dab8c, 0xf7fff969, 0x9000fe73, 0x90019800, 0xf7fff967,
             "Prince of Persia Classic HD keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicHDPathCodeIntact},
            {0x110dab90, 0x9000fe73, 0x90019800, 0xb0039801, 0x9001fe71,
             "Prince of Persia Classic HD keeps absolute paths out of Data/ rewriting",
             PrinceOfPersiaClassicHDPathCodeIntact},
            /* Plants vs. Zombies 2 Chinese 1.0.3 (Wwise CAkSrcAAC race) */
            {0x112d77dc, 0x91033008, 0xe8842102, 0x46280003, 0xf8c42102,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d77e0, 0xe8842102, 0x46280003, 0xece8f291, 0x46281004,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d7f6c, 0x25024606, 0x4630b1ce, 0xfc1ef7ff, 0xf64cb1ce,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d7f70, 0x4630b1ce, 0xfc1ef7ff, 0x5090f64c, 0xf2c05096,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d7f74, 0xfc1ef7ff, 0x5090f64c, 0x002ef2c0, 0x4478002e,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d7f78, 0x5090f64c, 0x002ef2c0, 0x68004478, 0x30086800,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d7f7c, 0x002ef2c0, 0x68004478, 0x60303008, 0x63f46030,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d7f80, 0x68004478, 0x60303008, 0x676663f4, 0xf7ff4630,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d7f84, 0x60303008, 0x676663f4, 0x7c2168e0, 0x6766fc15,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d9880, 0x25024606, 0x4630b1d6, 0xff94f7fd, 0xf24bb1d6,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d9884, 0x4630b1d6, 0xff94f7fd, 0x40a4f24b, 0xf2c040aa,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d9888, 0xff94f7fd, 0x40a4f24b, 0x002ef2c0, 0x4478002e,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d988c, 0x40a4f24b, 0x002ef2c0, 0x68004478, 0x30086800,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d9890, 0x002ef2c0, 0x68004478, 0x60303008, 0x63f46030,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d9894, 0x68004478, 0x60303008, 0xf8c463f4, 0xf7fd4630,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            {0x112d9898, 0x60303008, 0xf8c463f4, 0x68e06094, 0xf8c4ff8b,
             "PvZ2 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2AsyncAACTaskCodeIntact},
            /* Plants vs. Zombies 2 International 3.0.1 (Wwise CAkSrcAAC race) */
            {0x1146e22c, 0x91033008, 0xe8842102, 0x46280003, 0xf8c42102,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x1146e230, 0xe8842102, 0x46280003, 0xee9ef362, 0x46281004,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x1146e9bc, 0x25024606, 0x4630b1ce, 0xfc1ef7ff, 0xf246b1ce,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x1146e9c0, 0x4630b1ce, 0xfc1ef7ff, 0x2034f246, 0xf2c0203a,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x1146e9c4, 0xfc1ef7ff, 0x2034f246, 0x0043f2c0, 0x44780043,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x1146e9c8, 0x2034f246, 0x0043f2c0, 0x68004478, 0x30086800,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x1146e9cc, 0x0043f2c0, 0x68004478, 0x60303008, 0x63f46030,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x1146e9d0, 0x68004478, 0x60303008, 0x676663f4, 0xf7ff4630,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x1146e9d4, 0x60303008, 0x676663f4, 0x7c2168e0, 0x6766fc15,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x114702d0, 0x25024606, 0x4630b1d6, 0xff94f7fd, 0xf644b1d6,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x114702d4, 0x4630b1d6, 0xff94f7fd, 0x104cf644, 0xf2c01052,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x114702d8, 0xff94f7fd, 0x104cf644, 0x0043f2c0, 0x44780043,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x114702dc, 0x104cf644, 0x0043f2c0, 0x68004478, 0x30086800,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x114702e0, 0x0043f2c0, 0x68004478, 0x60303008, 0x63f46030,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x114702e4, 0x68004478, 0x60303008, 0xf8c463f4, 0xf7fd4630,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            {0x114702e8, 0x60303008, 0xf8c463f4, 0x68e06094, 0xf8c4ff8b,
             "PvZ2 3.0.1 Wwise AAC task keeps derived vtable before enqueuing",
             PvZ2_301AsyncAACTaskCodeIntact},
            /* PvZ2 (Chinese 1.0.3) system version buffer NUL room */
            {0x1151baf4, 0x0c0cf850, 0xf0203003, 0xebad0003, 0xf0203004,
             "PvZ2 system version buffer has room for its terminating zero"},
            /* Time Tangle 1.0.1 */
            {0x116a4f68, 0xe3500000, 0x0a000003, 0xe28d0088, 0xea000003,
             "Time Tangle turns its view by the iOS 7 rules it was built for"},
            /* LEGO Ninjago: Skybound 12.6.38 */
            {0x1112ec58, 0x458268e8, 0xf0e2d303, 0xf0e2d52b, 0xe095d303,
             "LEGO Skybound Cache-Control parser stops after max-age"},
            /* Monster Hunter Freedom Unite 1.00.11 */
            {0x112a5d8c, 0xb1507960, 0x0534f104, 0xf1194628, 0xedacf119,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            {0x112a5d90, 0x0534f104, 0xf1194628, 0x4628ed5a, 0x0034f104,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            {0x112a5d94, 0xf1194628, 0x4628ed5a, 0xed5ef119, 0xed58f119,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            {0x112a5d98, 0x4628ed5a, 0xed5ef119, 0x28007960, 0x0034f104,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            {0x112a5d9c, 0xed5ef119, 0x28007960, 0x6fe0d1f6, 0xed5cf119,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            {0x112a5da0, 0x28007960, 0x6fe0d1f6, 0x67e03801, 0x6fe0e7f2,
             "Monster Hunter Freedom Unite yields while it waits for drawing",
             MonsterHunterDrawSyncCodeIntact},
            /* Snoopy's Street Fair 1.28.2 */
            {0x116edbd4, 0xf646ee98, 0xf2c071f2, 0xe9d40115, 0xf2c071f4,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            {0x116edbd8, 0xf2c071f2, 0xe9d40115, 0x44792300, 0xcc0c0115,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            {0x116edbdc, 0xe9d40115, 0x44792300, 0x1400f240, 0x68094479,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            {0x116edbe8, 0x4400f6c9, 0x68096812, 0x0283eb02, 0xb1129400,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            {0x116edbec, 0x68096812, 0x0283eb02, 0x940000b3, 0xeb026812,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            {0x116edbf0, 0x0283eb02, 0x940000b3, 0xee84f01c, 0x00b30283,
             "Snoopy's Street Fair guards NULL buffer in BeelineAnalyticsString UTF-8 conversion",
             SnoopysFairBeelineToCStringCodeIntact},
            /* N.O.V.A. 2 HD 1.4.9 */
            {0x000bb734, 0xe30412f0, 0xe3a03001, 0xe3401047, 0xe3a03000,
             "N.O.V.A. 2 HD queues first-movie handleDisplayConnect: asynchronously"},
            {0x000ba868, 0xe30413dc, 0xe3a03001, 0xe3401047, 0xe3a03000,
             "N.O.V.A. 2 HD queues orientationFix asynchronously"},
            /* Mirror's Edge 1.5.7 (iPhone) & 1.1.52 (iPad) */
            {0x110d7204, 0xed6af178, 0xf6424602, 0xf2c050b2, 0xf6422204,
             "Mirror's Edge uses UTF-8 in Mayhem::Request::HandleError"},
            {0x110d72f0, 0xf1786810, 0x4602ecf4, 0x40c4f642, 0x2204ecf4,
             "Mirror's Edge uses UTF-8 in Mayhem::Request::HandleError"},
            {0x110d7330, 0xecd4f178, 0xf6424602, 0xf2c04086, 0xf6422204,
             "Mirror's Edge uses UTF-8 in Mayhem::Request::HandleError"},
            {0x000be828, 0xe1a0100a, 0xe1a02000, 0xe1a00008, 0xe3a02004,
             "Mirror's Edge for iPad uses UTF-8 in Mayhem::Request::HandleError"},
            {0x000be978, 0xe1a0100a, 0xe1a02000, 0xe1a00008, 0xe3a02004,
             "Mirror's Edge for iPad uses UTF-8 in Mayhem::Request::HandleError"},
            {0x000be9c8, 0xe1a01006, 0xe1a02000, 0xe1a00004, 0xe3a02004,
             "Mirror's Edge for iPad uses UTF-8 in Mayhem::Request::HandleError"},
            /* Spore Origins 1.0.78 */
            {0x00089388, 0x2e00e1b5, 0xe1afd100, 0x465948e3, 0xe1af46c0,
             "Spore Origins skips dead-server EAMTX getMessage popups"},
            {0x0008bdac, 0x0001a066, 0xaf02b5b0, 0x49114c10, 0xaf024770,
             "Spore Origins skips dead-server EAMTX showMessages alerts"},
            /* ZombieSmash 2.2 (#109) */
            {0x110bcc10, 0xf010e924, 0xd00d0fff, 0x20b6f242, 0xbf000fff,
             "ZombieSmash flushQueue:nil stops spinning at delay 0.0"},
        };
        constexpr size_t fixCount = sizeof(fixes) / sizeof(fixes[0]);
        static std::atomic<bool> logged[fixCount];
        static const bool fixesEnabled = [] {
            const char *value = getenv("LC32_CODE_FIXES");
            const bool enabled = !value || strcmp(value, "0") != 0;
            if (!enabled)
                fprintf(stderr, "LC32: code fixes disabled (LC32_CODE_FIXES=0)\n");
            return enabled;
        }();
        if (!fixesEnabled) return word;
        struct FixBloomFilter {
            uint64_t mask1 = 0;
            uint64_t mask2 = 0;
            static constexpr uint64_t Bit1(u32 addr) {
                return UINT64_C(1) << (((addr >> 2) ^ (addr >> 10)) & 63u);
            }
            static constexpr uint64_t Bit2(u32 addr) {
                return UINT64_C(1) << (((addr >> 6) ^ (addr >> 16)) & 63u);
            }
        };
        static const FixBloomFilter fixFilter = [] {
            FixBloomFilter filter;
            for (const GuestCodeFix &fix : fixes) {
                filter.mask1 |= FixBloomFilter::Bit1(fix.address);
                filter.mask2 |= FixBloomFilter::Bit2(fix.address);
            }
            return filter;
        }();
        if ((fixFilter.mask1 & FixBloomFilter::Bit1(vaddr)) == 0 ||
                (fixFilter.mask2 & FixBloomFilter::Bit2(vaddr)) == 0) {
            return word;
        }
        for (size_t index = 0; index < fixCount; ++index) {
            const GuestCodeFix &fix = fixes[index];
            if (vaddr != fix.address || word != fix.original) continue;
            u32 before = 0, after = 0;
            if (!read_guest_memory_with_permissions(vaddr - 4, &before,
                    sizeof(before), PROT_EXEC) ||
                !read_guest_memory_with_permissions(vaddr + 4, &after,
                    sizeof(after), PROT_EXEC) ||
                before != fix.before || after != fix.after) continue;
            if (fix.enabled && !fix.enabled()) continue;
            if (!logged[index].exchange(true))
                fprintf(stderr, "LC32: code fix at 0x%08x: %s\n", vaddr,
                    fix.description);
            return fix.replacement;
        }
        return word;
    }

    std::optional<uint32_t> MemoryReadCode(u32 vaddr) override {
#if TRACE_BRANCH
        static u32 lastRead;
        if (vaddr - lastRead != 4 && vaddr == cpu->Regs()[15]) {
            lastRead = vaddr;
            DumpBacktrace(false);
        }
#endif
        uint32_t result = 0;
        if (!read_guest_memory_with_permissions(
                vaddr, &result, sizeof(result),
                PROT_EXEC)) {
            return std::nullopt;
        }
        return SubstituteGuestCode(vaddr, result);
    }
    u16 MemoryReadThumbCode(u32 vaddr) {
        u16 code = 0;
        if (!read_guest_memory_with_permissions(
                vaddr, &code, sizeof(code),
                PROT_EXEC)) {
            return 0;
        }
//        printf("MemoryReadThumbCode[%s->%s:%d]: vaddr=0x%x, code=0x%04x\n", __FILE__, __func__, __LINE__, vaddr, code);
        return code;
    }

    /*
     * Yield to the remote debugger without running the built-in backtrace.
     * The latter reads more guest memory and can recursively fault before
     * gdbstub gets a chance to report the original stop.
     */
    void StopForDebugger(int signal, bool pendingSignal) {
        RecordGuestStopSignal(signal, pendingSignal);
        cpu->HaltExecution(LC32HaltReasonTrap);
    }

// FIXME: sometimes it will try to access 0x4, 0x8 and 0xc, I disassembled and found nothing, is there something to do with cpsr? For now let it do stuff in an empty page...
    struct GuestSiginfo32 {
        int32_t si_signo;
        int32_t si_errno;
        int32_t si_code;
        int32_t si_pid;
        uint32_t si_uid;
        int32_t si_status;
        uint32_t si_addr;
        uint32_t si_value;
        int32_t si_band;
        uint32_t __pad[7];
    };
    static_assert(sizeof(GuestSiginfo32) == 64, "unexpected ARM32 siginfo_t size");

    struct GuestSigaltstack32 {
        uint32_t ss_sp;
        uint32_t ss_size;
        int32_t ss_flags;
    };
    static_assert(sizeof(GuestSigaltstack32) == 12, "unexpected stack_t size");

    struct GuestMcontext32 {
        struct {
            uint32_t __exception;
            uint32_t __fsr;
            uint32_t __far;
        } es;
        struct {
            uint32_t __r[13];
            uint32_t __sp;
            uint32_t __lr;
            uint32_t __pc;
            uint32_t __cpsr;
        } ss;
        struct {
            uint32_t __r[64];
            uint32_t __fpscr;
            uint32_t __pad;
        } fs;
    };
    static_assert(sizeof(GuestMcontext32) == 344, "unexpected mcontext32 size");

    struct GuestUcontext32 {
        int32_t uc_onstack;
        uint32_t uc_sigmask;
        GuestSigaltstack32 uc_stack;
        uint32_t uc_link;
        uint32_t uc_mcsize;
        uint32_t uc_mcontext;
    };
    static_assert(sizeof(GuestUcontext32) == 32, "unexpected ucontext32 size");

    void RedirectGuestFaultControlFlow() {
        if (cpu != nullptr && cpu->IsExecuting()) {
            guestFaultRedirectPending = true;
            cpu->HaltExecution(LC32HaltReasonSVC);
        }
    }

    bool TryDeliverGuestSignal(int sig, u32 faultAddress, int siCode = 0,
                               uint32_t fsr = 0, uint32_t exception = 0) {
        if (cpu == nullptr || sig <= 0 || sig >= NSIG) {
            return false;
        }
        struct __sigaction_32 act = {};
        if (!GuestGetSigaction(sig, &act) || act._sa_handler <= 1u) {
            return false;
        }
        const u32 oldMask = GuestGetSignalMask();
        if (sig < 32 && (oldMask & (u32{1} << (sig - 1))) != 0) {
            return false;
        }
        static thread_local int guestFaultDeliveryDepth = 0;
        if (guestFaultDeliveryDepth >= 4) {
            return false;
        }

        u32 altSp = 0;
        u32 altSize = 0;
        int32_t altFlags = SS_DISABLE;
        (void)GuestGetAltstack(&altSp, &altSize, &altFlags);
        const bool useAltStack =
            (act.sa_flags & SA_ONSTACK) != 0 &&
            (altFlags & SS_DISABLE) == 0 &&
            (altFlags & SS_ONSTACK) == 0 &&
            altSp != 0 && altSize >= 1024u;

        u32 spTop = useAltStack ? (altSp + altSize) : cpu->Regs()[Reg::SP];
        constexpr u32 kFrameBytes =
            static_cast<u32>((sizeof(GuestSiginfo32) +
                              sizeof(GuestMcontext32) +
                              sizeof(GuestUcontext32) + 31u) & ~15u);
        if (spTop < kFrameBytes) {
            return false;
        }
        const u32 frameBase = (spTop - kFrameBytes) & ~15u;
        const u32 siginfoAddr = frameBase;
        const u32 mcontextAddr = siginfoAddr + static_cast<u32>(sizeof(GuestSiginfo32));
        const u32 ucontextAddr = mcontextAddr + static_cast<u32>(sizeof(GuestMcontext32));

        GuestSiginfo32 sinfo = {};
        sinfo.si_signo = sig;
        sinfo.si_code = siCode;
        sinfo.si_pid = getpid();
        sinfo.si_uid = getuid();
        sinfo.si_addr = faultAddress;

        GuestMcontext32 mc = {};
        mc.es.__exception = exception;
        mc.es.__fsr = fsr;
        mc.es.__far = faultAddress;
        if (exception != 0 || fsr != 0 || faultAddress != 0) {
            GuestThreadSetExceptionState(
                GuestCurrentSyntheticThreadPort(), exception, fsr, faultAddress);
        }
        for (int i = 0; i < 13; ++i) {
            mc.ss.__r[i] = cpu->Regs()[i];
        }
        mc.ss.__sp = cpu->Regs()[Reg::SP];
        mc.ss.__lr = cpu->Regs()[Reg::LR];
        mc.ss.__pc = cpu->Regs()[Reg::PC];
        mc.ss.__cpsr = static_cast<uint32_t>(cpu->Cpsr());
        const auto &ext = cpu->ExtRegs();
        for (int i = 0; i < 64; ++i) {
            mc.fs.__r[i] = ext[i];
        }
        mc.fs.__fpscr = static_cast<uint32_t>(cpu->Fpscr());

        GuestUcontext32 uc = {};
        uc.uc_onstack = useAltStack ? 1 : 0;
        uc.uc_sigmask = oldMask;
        uc.uc_stack = {altSp, altSize, altFlags};
        uc.uc_link = 0;
        uc.uc_mcsize = static_cast<uint32_t>(sizeof(GuestMcontext32));
        uc.uc_mcontext = mcontextAddr;

        ++guestFaultDeliveryDepth;
        const bool written =
            write_guest_memory_with_permissions(
                siginfoAddr, &sinfo, sizeof(sinfo), PROT_WRITE) &&
            write_guest_memory_with_permissions(
                mcontextAddr, &mc, sizeof(mc), PROT_WRITE) &&
            write_guest_memory_with_permissions(
                ucontextAddr, &uc, sizeof(uc), PROT_WRITE);
        --guestFaultDeliveryDepth;
        if (!written) {
            return false;
        }

        u32 newMask = oldMask | static_cast<u32>(act.sa_mask);
        if ((act.sa_flags & SA_NODEFER) == 0 && sig < 32) {
            newMask |= (u32{1} << (sig - 1));
        }
        GuestSetSignalMask(newMask);
        if (useAltStack) {
            GuestSetAltstack(altSp, altSize, altFlags | SS_ONSTACK);
        }

        cpu->Regs()[0] = static_cast<u32>(sig);
        cpu->Regs()[1] = siginfoAddr;
        cpu->Regs()[2] = ucontextAddr;
        cpu->Regs()[Reg::SP] = frameBase;
        cpu->Regs()[Reg::LR] = act.sa_tramp;
        cpu->Regs()[Reg::PC] = act._sa_handler & ~1u;
        const u32 targetThumb = (act._sa_handler & 1u) ? 0x20u : 0u;
        const u32 newCpsr =
            (static_cast<u32>(cpu->Cpsr()) & ~0x0600FC20u) | targetThumb;
        cpu->SetCpsr(newCpsr);
        return true;
    }

    void HandleBadMemoryAccess(
            const char *operation, u32 address,
            size_t size = 1, bool isWrite = false) {
#if !IGNORE_BAD_MEM_ACCESS
        SetPendingGuestCrashMessage(
            "%s at guest address 0x%08x", operation, address);
        // Diagnostic frame walking is not guest execution.  A failed unwind
        // read must not replace the original debugger stop with SIGSEGV.
        if (!dumpingBacktrace) {
            if (guestDebuggerEnabled.load(std::memory_order_relaxed)) {
                StopForDebugger(SIGSEGV, true);
            } else {
                const int requiredPerms = isWrite ? PROT_WRITE : PROT_READ;
                const LC32GuestMemoryAccessResult accessResult =
                    classify_guest_memory_access(address, size, requiredPerms);
                const bool permDenied =
                    accessResult == LC32GuestMemoryAccessResult::PermDenied;
                const int64_t kernCode = permDenied
                    ? KERN_PROTECTION_FAILURE
                    : KERN_INVALID_ADDRESS;
                const int siCode = permDenied ? SEGV_ACCERR : SEGV_MAPERR;
                // ARM32 DFSR: 0x0F (page permission fault) | WnR bit 11.
                const uint32_t fsr =
                    (permDenied ? 0x0Fu : 0x07u) | (isWrite ? (1u << 11) : 0u);
                GuestThreadSetExceptionState(
                    GuestCurrentSyntheticThreadPort(), EXC_BAD_ACCESS, fsr, address);
                if (DeliverGuestMachException(
                        EXC_BAD_ACCESS, kernCode, address, cpu)) {
                    RedirectGuestFaultControlFlow();
                    return;
                } else if (TryDeliverGuestSignal(
                        SIGSEGV, address, siCode, fsr, EXC_BAD_ACCESS)) {
                    RedirectGuestFaultControlFlow();
                    return;
                } else {
                    DumpCrashReport(SIGSEGV);
                }
            }
        }
#endif
    }

    u8 MemoryRead8(u32 vaddr) override {
        u8 value = 0;
        if (read_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_READ)) {
#if TRACE_RW
            printf("Trace: read08(0x%04x) = 0x%01x\n", vaddr, value);
#endif
            return value;
        } else {
            fprintf(stderr, "MemoryRead8[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryRead8", vaddr, sizeof(value), false);
            return 0;
        }
    }
    u16 MemoryRead16(u32 vaddr, bool trace) {
        u16 value = 0;
        if (read_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_READ)) {
#if TRACE_RW
            if (trace)
            printf("Trace: read16(0x%04x) = 0x%02x\n", vaddr, value);
#endif
            return value;
        } else {
            fprintf(stderr, "MemoryRead16[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            // trace = tolerance bad mem access, else crash
            if(trace) {
                HandleBadMemoryAccess("MemoryRead16", vaddr, sizeof(value), false);
            } else {
                const bool permDenied =
                    classify_guest_memory_access(vaddr, sizeof(value), PROT_READ) ==
                    LC32GuestMemoryAccessResult::PermDenied;
                const int siCode = permDenied ? SEGV_ACCERR : SEGV_MAPERR;
                const uint32_t fsr = permDenied ? 0x0Fu : 0x07u;
                GuestThreadSetExceptionState(
                    GuestCurrentSyntheticThreadPort(), EXC_BAD_ACCESS, fsr, vaddr);
                if (TryDeliverGuestSignal(
                        SIGSEGV, vaddr, siCode, fsr, EXC_BAD_ACCESS)) {
                    RedirectGuestFaultControlFlow();
                } else {
                    SetPendingGuestCrashMessage(
                        "MemoryRead16 at guest address 0x%08x", vaddr);
                    DumpCrashReport(SIGSEGV);
                }
            }
            return 0;
        }
    }
    u16 MemoryRead16(u32 vaddr) override {
        return MemoryRead16(vaddr, true);
    }
    u32 MemoryRead32(u32 vaddr, bool trace) {
        u32 value = 0;
        if (read_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_READ)) {
            //printf("MemoryRead32[%s->%s:%d]: vaddr=0x%x, value=0x%x\n", __FILE__, __func__, __LINE__, vaddr, dest[0]);
#if TRACE_RW
            if (trace)
            printf("Trace: read32(0x%04x) = 0x%04x\n", vaddr, value);
#endif
            return value;
        } else {
            fprintf(stderr, "MemoryRead32[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            // trace = tolerance bad mem access, else crash
            if(trace) {
                HandleBadMemoryAccess("MemoryRead32", vaddr, sizeof(value), false);
            } else {
                const bool permDenied =
                    classify_guest_memory_access(vaddr, sizeof(value), PROT_READ) ==
                    LC32GuestMemoryAccessResult::PermDenied;
                const int siCode = permDenied ? SEGV_ACCERR : SEGV_MAPERR;
                const uint32_t fsr = permDenied ? 0x0Fu : 0x07u;
                GuestThreadSetExceptionState(
                    GuestCurrentSyntheticThreadPort(), EXC_BAD_ACCESS, fsr, vaddr);
                if (TryDeliverGuestSignal(
                        SIGSEGV, vaddr, siCode, fsr, EXC_BAD_ACCESS)) {
                    RedirectGuestFaultControlFlow();
                } else {
                    SetPendingGuestCrashMessage(
                        "MemoryRead32 at guest address 0x%08x", vaddr);
                    DumpCrashReport(SIGSEGV);
                }
            }
            return 0;
        }
    }
    u32 MemoryRead32(u32 vaddr) override {
        return MemoryRead32(vaddr, true);
    }
    u64 MemoryRead64(u32 vaddr) override {
        u64 value = 0;
        if (read_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_READ)) {
#if TRACE_RW
            printf("Trace: read64(0x%04x) = 0x%08llx\n", vaddr, value);
#endif
            return value;
        } else {
            fprintf(stderr, "MemoryRead64[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryRead64", vaddr, sizeof(value), false);
            return 0;
        }
    }

    void MemoryWrite8(u32 vaddr, u8 value) override {
        if (write_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_WRITE)) {
#if TRACE_RW
            printf("Trace: write08(0x%04x) = 0x%01x\n", vaddr, value);
#endif
        } else {
            fprintf(stderr, "MemoryWrite8[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWrite8", vaddr, sizeof(value), true);
        }
    }
    void MemoryWrite16(u32 vaddr, u16 value) override {
        if (write_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_WRITE)) {
#if TRACE_RW
            printf("Trace: write16(0x%04x) = 0x%02x\n", vaddr, value);
#endif
        } else {
            fprintf(stderr, "MemoryWrite16[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWrite16", vaddr, sizeof(value), true);
        }
    }
    void MemoryWrite32(u32 vaddr, u32 value) override {
        if (write_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_WRITE)) {
#if TRACE_RW
            printf("Trace: write32(0x%04x) = 0x%04x\n", vaddr, value);
#endif
        } else {
            fprintf(stderr, "MemoryWrite32[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWrite32", vaddr, sizeof(value), true);
        }
    }
    void MemoryWrite64(u32 vaddr, u64 value) override {
        if (write_guest_memory_with_permissions(
                vaddr, &value, sizeof(value),
                PROT_WRITE)) {
#if TRACE_RW
            printf("Trace: write64(0x%04x) = 0x%08llx\n", vaddr, value);
#endif
        } else {
            fprintf(stderr, "MemoryWrite64[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWrite64", vaddr, sizeof(value), true);
        }
    }

    bool MemoryWriteExclusive8(u32 vaddr, u8 value, u8 expected) override {
        const ExclusiveGuestWriteResult result =
            compare_exchange_guest_memory_with_permissions(
                vaddr, value, expected);
        if (result == ExclusiveGuestWriteResult::Fault) {
            fprintf(stderr, "MemoryWriteExclusive8[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWriteExclusive8", vaddr, sizeof(value), true);
        }
        return result ==
            ExclusiveGuestWriteResult::Committed;
    }
    bool MemoryWriteExclusive16(u32 vaddr, u16 value, u16 expected) override {
        const ExclusiveGuestWriteResult result =
            compare_exchange_guest_memory_with_permissions(
                vaddr, value, expected);
        if (result == ExclusiveGuestWriteResult::Fault) {
            fprintf(stderr, "MemoryWriteExclusive16[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWriteExclusive16", vaddr, sizeof(value), true);
        }
        return result ==
            ExclusiveGuestWriteResult::Committed;
    }
    bool MemoryWriteExclusive32(u32 vaddr, u32 value, u32 expected) override {
        const ExclusiveGuestWriteResult result =
            compare_exchange_guest_memory_with_permissions(
                vaddr, value, expected);
        if (result == ExclusiveGuestWriteResult::Fault) {
            fprintf(stderr, "MemoryWriteExclusive32[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWriteExclusive32", vaddr, sizeof(value), true);
        }
        return result ==
            ExclusiveGuestWriteResult::Committed;
    }
    bool MemoryWriteExclusive64(u32 vaddr, u64 value, u64 expected) override {
        const ExclusiveGuestWriteResult result =
            compare_exchange_guest_memory_with_permissions(
                vaddr, value, expected);
        if (result == ExclusiveGuestWriteResult::Fault) {
            fprintf(stderr, "MemoryWriteExclusive64[%s->%s:%d]: vaddr=0x%x\n", __FILE__, __func__, __LINE__, vaddr);
            HandleBadMemoryAccess("MemoryWriteExclusive64", vaddr, sizeof(value), true);
        }
        return result ==
            ExclusiveGuestWriteResult::Committed;
    }

    static bool ArmCondPassed(u32 cond, u32 cpsrVal) {
        const bool n = (cpsrVal & (1u << 31)) != 0;
        const bool z = (cpsrVal & (1u << 30)) != 0;
        const bool c = (cpsrVal & (1u << 29)) != 0;
        const bool v = (cpsrVal & (1u << 28)) != 0;
        bool pass = false;
        switch (cond >> 1) {
        case 0: pass = z; break;
        case 1: pass = c; break;
        case 2: pass = n; break;
        case 3: pass = v; break;
        case 4: pass = c && !z; break;
        case 5: pass = (n == v); break;
        case 6: pass = !z && (n == v); break;
        case 7: pass = true; break;
        }
        return ((cond & 1u) != 0 && cond != 0xFu) ? !pass : pass;
    }

    bool TryEmulatePrivilegedOrLegacy(u32 pc, bool isThumb,
                                      Dynarmic::A32::Jit *targetCpu) {
        if (targetCpu == nullptr) {
            return false;
        }
        if (isThumb) {
            u16 hw1 = 0;
            if (!read_guest_memory_with_permissions(
                    pc, &hw1, sizeof(hw1), PROT_EXEC)) {
                return false;
            }
            // Thumb-16 CPS (A8.8.39): 1011 0110 011 im 0 A I F
            if ((hw1 & 0xFFE8u) == 0xB660u) {
                targetCpu->Regs()[Reg::PC] = pc + 2u;
                return true;
            }
            // Thumb-32 CPS (A8.8.39): 1111 0011 1010 1111 1000 0 imod M A I F mode
            if (hw1 == 0xF3AFu) {
                u16 hw2 = 0;
                if (read_guest_memory_with_permissions(
                        pc + 2u, &hw2, sizeof(hw2), PROT_EXEC) &&
                        (hw2 & 0xF800u) == 0x8000u &&
                        (hw2 & 0x0700u) != 0) {
                    targetCpu->Regs()[Reg::PC] = pc + 4u;
                    return true;
                }
            }
            return false;
        }

        const std::optional<u32> word = MemoryReadCode(pc);
        if (!word.has_value()) {
            return false;
        }
        const u32 insn = *word;
        // ARM32 CPS (A8.8.39): 1111 0001 0000 imod M 0 0000000 A I F mode
        if ((insn & 0xFFF1FE20u) == 0xF1000000u) {
            targetCpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }
        const u32 cond = insn >> 28;
        const u32 curCpsr = static_cast<u32>(targetCpu->Cpsr());
        // Conditional ARM32 LDM^ / STM^: cond!=F, 100 P U 1 W L Rn reglist
        if (cond != 0xFu && (insn & 0x0E400000u) == 0x08400000u) {
            if (!ArmCondPassed(cond, curCpsr)) {
                targetCpu->Regs()[Reg::PC] = pc + 4u;
                return true;
            }
            const u32 regList = insn & 0xFFFFu;
            const u32 regCount = static_cast<u32>(__builtin_popcount(regList));
            if (regCount == 0) {
                return false;
            }
            const bool pre = (insn & (1u << 24)) != 0;
            const bool up = (insn & (1u << 23)) != 0;
            const bool wb = (insn & (1u << 21)) != 0;
            const bool load = (insn & (1u << 20)) != 0;
            const u32 rn = (insn >> 16) & 0xFu;
            const u32 base = (rn == 15u) ? (pc + 8u) : targetCpu->Regs()[rn];
            u32 addr = up
                ? (pre ? base + 4u : base)
                : (pre ? base - 4u * regCount : base - 4u * regCount + 4u);
            u32 newPc = pc + 4u;
            bool loadedPc = false;
            for (u32 i = 0; i < 16u; ++i) {
                if ((regList & (1u << i)) == 0) {
                    continue;
                }
                if (load) {
                    u32 val = 0;
                    if (!read_guest_memory_with_permissions(
                            addr, &val, sizeof(val), PROT_READ)) {
                        HandleBadMemoryAccess("LDM^", addr);
                        return true;
                    }
                    if (i == 15u) {
                        newPc = val & ~1u;
                        loadedPc = true;
                        // Preserve user-mode CPSR privilege bits (USR mode 0x10).
                        const u32 updatedCpsr = (curCpsr & ~0x1Fu) | 0x10u;
                        targetCpu->SetCpsr(updatedCpsr);
                    } else {
                        targetCpu->Regs()[i] = val;
                    }
                } else {
                    const u32 val = (i == 15u) ? (pc + 8u) : targetCpu->Regs()[i];
                    if (!write_guest_memory_with_permissions(
                            addr, &val, sizeof(val), PROT_WRITE)) {
                        HandleBadMemoryAccess("STM^", addr);
                        return true;
                    }
                }
                addr += 4u;
            }
            if (wb && !(load && ((regList & (1u << rn)) != 0))) {
                targetCpu->Regs()[rn] = up
                    ? (base + 4u * regCount)
                    : (base - 4u * regCount);
            }
            targetCpu->Regs()[Reg::PC] = loadedPc ? newPc : (pc + 4u);
            return true;
        }
        // Legacy ARMv6 SWP / SWPB: cond!=F, 0001 0 B 00 Rn Rt 0000 1001 Rt2
        if (cond != 0xFu && (insn & 0x0FB00FF0u) == 0x01000090u) {
            if (!ArmCondPassed(cond, curCpsr)) {
                targetCpu->Regs()[Reg::PC] = pc + 4u;
                return true;
            }
            const bool isByte = (insn & (1u << 22)) != 0;
            const u32 rn = (insn >> 16) & 0xFu;
            const u32 rt = (insn >> 12) & 0xFu;
            const u32 rt2 = insn & 0xFu;
            const u32 addr = targetCpu->Regs()[rn];
            if (rt == 15u || rt2 == 15u || rn == 15u) {
                return false;
            }
            std::lock_guard<std::recursive_mutex> vmLock(guestVmMutex);
            if (isByte) {
                u8 oldVal = 0;
                const u8 newVal = static_cast<u8>(targetCpu->Regs()[rt2]);
                if (!read_guest_memory_with_permissions(
                        addr, &oldVal, sizeof(oldVal), PROT_READ) ||
                    !write_guest_memory_with_permissions(
                        addr, &newVal, sizeof(newVal), PROT_WRITE)) {
                    HandleBadMemoryAccess("SWPB", addr);
                    return true;
                }
                targetCpu->Regs()[rt] = oldVal;
            } else {
                u32 oldVal = 0;
                const u32 newVal = targetCpu->Regs()[rt2];
                if (!read_guest_memory_with_permissions(
                        addr, &oldVal, sizeof(oldVal), PROT_READ) ||
                    !write_guest_memory_with_permissions(
                        addr, &newVal, sizeof(newVal), PROT_WRITE)) {
                    HandleBadMemoryAccess("SWP", addr);
                    return true;
                }
                targetCpu->Regs()[rt] = oldVal;
            }
            targetCpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }
        return false;
    }

    void InterpreterFallback(u32 pc, std::size_t num_instructions) override {
        if (TryEmulatePrivilegedOrLegacy(pc, cpsr->isThumb(), cpu) ||
                TryEmulateUnimplementedNeon(pc, cpsr->isThumb(), cpu)) {
            return;
        }
        cpu->Regs()[Reg::PC] = pc;
        if (!guestDebuggerEnabled.load(std::memory_order_relaxed) &&
                TryDeliverGuestSignal(SIGILL, pc, ILL_ILLOPC)) {
            return;
        }
        cpu->HaltExecution();
        std::optional<std::uint32_t> code = MemoryReadCode(pc);
        SetPendingGuestCrashMessage(
            "Interpreter fallback at 0x%08x for %zu instruction(s)%s0x%08x",
            pc, num_instructions, code ? ", instruction=" : ", unreadable instruction ",
            code.value_or(0));
        if(code) {
            fprintf(stderr, "Unicorn fallback @ 0x%x for %lu instructions (instr = 0x%08X)", pc, num_instructions, *(cpsr->isThumb() ? MemoryReadThumbCode(pc) : MemoryReadCode(pc)));
        }
        DumpCrashReport(SIGILL);
    }

    bool TryEmulateUnimplementedNeon(u32 pc, bool isThumb,
                                     Dynarmic::A32::Jit *cpu) {
        if (cpu == nullptr) {
            return false;
        }
        // Advanced SIMD instructions are undefined inside a Thumb IT block.
        if (isThumb && (cpu->Cpsr() & 0x0600FC00u) != 0) {
            return false;
        }

        u32 insn = 0;
        if (isThumb) {
            u16 hw1 = 0;
            u16 hw2 = 0;
            if (!read_guest_memory_with_permissions(
                    pc, &hw1, sizeof(hw1), PROT_EXEC) ||
                (hw1 & 0xEF00u) != 0xEF00u ||
                !read_guest_memory_with_permissions(
                    pc + 2u, &hw2, sizeof(hw2), PROT_EXEC)) {
                return false;
            }
            insn = 0xF2000000u |
                   (((static_cast<u32>(hw1) >> 12) & 1u) << 24) |
                   ((static_cast<u32>(hw1) & 0x00FFu) << 16) |
                   static_cast<u32>(hw2);
        } else {
            const std::optional<u32> word = MemoryReadCode(pc);
            if (!word.has_value() || (*word & 0xFE000000u) != 0xF2000000u) {
                return false;
            }
            insn = *word;
        }

        enum NeonEmulGroup : uint32_t {
            kNeonVqdmlal  = 1u << 0,
            kNeonVqdmlsl  = 1u << 1,
            kNeonVqdmull  = 1u << 2,
            kNeonVaddhn   = 1u << 3,
            kNeonVraddhn  = 1u << 4,
            kNeonVsubhn   = 1u << 5,
            kNeonVrsubhn  = 1u << 6,
            kNeonVqrshl   = 1u << 7,
            kNeonVshrn    = 1u << 8,
            kNeonVrshrn   = 1u << 9,
            kNeonVqshrn   = 1u << 10,
            kNeonVqshrun  = 1u << 11,
            kNeonVqrshrn  = 1u << 12,
            kNeonVqrshrun = 1u << 13,
            kNeonVqdmulh  = 1u << 14,
            kNeonVqrdmulh = 1u << 15,
            kNeonVtbl     = 1u << 16,
            kNeonVtbx     = 1u << 17,
            kNeonVqmovn   = 1u << 18,
            kNeonVqmovun  = 1u << 19,
            kNeonVrecpe   = 1u << 20,
            kNeonVrsqrte  = 1u << 21,
            kNeonVrecps   = 1u << 22,
            kNeonVrsqrts  = 1u << 23,
            kNeonVsli     = 1u << 24,
            kNeonVsri     = 1u << 25,
            kNeonVpadal   = 1u << 26,
        };
        auto logOnce = [&](uint32_t bit, const char *name) {
            static std::atomic<uint32_t> loggedMask{0};
            if ((loggedMask.fetch_or(bit, std::memory_order_relaxed) & bit) == 0) {
                fprintf(stderr,
                    "[LC32] Emulating unimplemented NEON %s at pc=0x%08x "
                    "(%s, insn=0x%08x)\n",
                    name, pc, isThumb ? "Thumb-2" : "ARM32", insn);
                fflush(stderr);
            }
        };

        auto &ext = cpu->ExtRegs();
        auto readD = [&](u32 reg) -> u64 {
            return static_cast<u64>(ext[2u * reg]) |
                   (static_cast<u64>(ext[2u * reg + 1u]) << 32);
        };
        auto writeD = [&](u32 reg, u64 value) {
            ext[2u * reg] = static_cast<u32>(value);
            ext[2u * reg + 1u] = static_cast<u32>(value >> 32);
        };
        auto setQCIfNeeded = [&](bool qc) {
            if (qc) {
                cpu->SetFpscr(cpu->Fpscr() | (1u << 27));
            }
        };
        auto signedSat32 = [](int64_t val, bool &qc) -> int32_t {
            if (val > INT32_MAX) {
                qc = true;
                return INT32_MAX;
            }
            if (val < INT32_MIN) {
                qc = true;
                return INT32_MIN;
            }
            return static_cast<int32_t>(val);
        };
        auto signedSat64 = [](__int128 val, bool &qc) -> int64_t {
            constexpr __int128 kMax = static_cast<__int128>(INT64_MAX);
            constexpr __int128 kMin = static_cast<__int128>(INT64_MIN);
            if (val > kMax) {
                qc = true;
                return INT64_MAX;
            }
            if (val < kMin) {
                qc = true;
                return INT64_MIN;
            }
            return static_cast<int64_t>(val);
        };

        const u32 D = (insn >> 22) & 1u;
        const u32 size = (insn >> 20) & 3u;
        const u32 Vn = (insn >> 16) & 0xFu;
        const u32 Vd = (insn >> 12) & 0xFu;
        const u32 N = (insn >> 7) & 1u;
        const u32 Q = (insn >> 6) & 1u;
        const u32 M = (insn >> 5) & 1u;
        const u32 Vm = insn & 0xFu;
        const u32 d = (D << 4) | Vd;
        const u32 n = (N << 4) | Vn;

        // Group 1: VADDHN, VRADDHN, VSUBHN, VRSUBHN (3-reg different lengths)
        // ARMv7-A/R: 1111 001 U 1 D size Vn | Vd 01x0 N 0 M 0 Vm
        const u32 hnKey = insn & 0xFF800F50u;
        if (hnKey == 0xF2800400u || hnKey == 0xF3800400u ||
            hnKey == 0xF2800600u || hnKey == 0xF3800600u) {
            const u32 m = (M << 4) | Vm;
            if (size >= 3u || (n & 1u) != 0 || (m & 1u) != 0) {
                return false;
            }
            const bool isSub = (hnKey & 0x00000200u) != 0;
            const bool isRound = (hnKey & 0x01000000u) != 0;
            const u32 outBits = 8u << size;
            const u32 lanes = 64u / outBits;
            const u32 inBits = outBits * 2u;
            const u64 inMask = (inBits == 64u)
                ? ~u64{0}
                : ((u64{1} << inBits) - 1u);
            const u64 outMask = (u64{1} << outBits) - 1u;
            const unsigned __int128 roundConst =
                isRound ? (static_cast<unsigned __int128>(1) << (outBits - 1u))
                        : 0u;
            const u64 vnPair[2] = { readD(n), readD(n + 1u) };
            const u64 vmPair[2] = { readD(m), readD(m + 1u) };
            u64 outVal = 0;
            for (u32 i = 0; i < lanes; ++i) {
                const u32 half = (i * inBits) / 64u;
                const u32 shift = (i * inBits) % 64u;
                const unsigned __int128 a = (vnPair[half] >> shift) & inMask;
                const unsigned __int128 b = (vmPair[half] >> shift) & inMask;
                const unsigned __int128 tmp = isSub
                    ? (a - b + roundConst)
                    : (a + b + roundConst);
                const u64 lane = static_cast<u64>(tmp >> outBits) & outMask;
                outVal |= lane << (i * outBits);
            }
            writeD(d, outVal);
            if (!isSub && !isRound) logOnce(kNeonVaddhn, "VADDHN");
            else if (!isSub && isRound) logOnce(kNeonVraddhn, "VRADDHN");
            else if (isSub && !isRound) logOnce(kNeonVsubhn, "VSUBHN");
            else logOnce(kNeonVrsubhn, "VRSUBHN");
            cpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }

        // Group 2: VQDMLAL, VQDMLSL, VQDMULL (3-reg different lengths & scalar)
        // 3-reg:  1111 001 0 1 D size Vn | Vd {1001,1011,1101} N 0 M 0 Vm
        // Scalar: 1111 001 0 1 D size Vn | Vd {0011,0111,1011} N 1 M 0 Vm
        enum QdOp { kQdNone, kQdMlal, kQdMlsl, kQdMull };
        QdOp qdOp = kQdNone;
        bool isScalar = false;
        if (hnKey == 0xF2800900u) { qdOp = kQdMlal; }
        else if (hnKey == 0xF2800B00u) { qdOp = kQdMlsl; }
        else if (hnKey == 0xF2800D00u) { qdOp = kQdMull; }
        else if (hnKey == 0xF2800340u) { qdOp = kQdMlal; isScalar = true; }
        else if (hnKey == 0xF2800740u) { qdOp = kQdMlsl; isScalar = true; }
        else if (hnKey == 0xF2800B40u) { qdOp = kQdMull; isScalar = true; }

        if (qdOp != kQdNone) {
            if ((size != 1u && size != 2u) || (d & 1u) != 0) {
                return false;
            }
            u32 m = 0;
            u32 scalarIndex = 0;
            if (isScalar) {
                if (size == 1u) {
                    m = Vm & 0x7u;
                    scalarIndex = (M << 1) | ((Vm >> 3) & 1u);
                } else {
                    m = Vm;
                    scalarIndex = M;
                }
            } else {
                m = (M << 4) | Vm;
            }

            const u64 accPair[2] = { readD(d), readD(d + 1u) };
            const u64 vnVal = readD(n);
            const u64 vmVal = readD(m);
            u64 outPair[2] = { 0, 0 };
            bool qc = false;

            if (size == 1u) {
                for (u32 i = 0; i < 4u; ++i) {
                    const int16_t a = static_cast<int16_t>(
                        (vnVal >> (i * 16u)) & 0xFFFFu);
                    const u32 bi = isScalar ? scalarIndex : i;
                    const int16_t b = static_cast<int16_t>(
                        (vmVal >> (bi * 16u)) & 0xFFFFu);
                    const int64_t prod =
                        static_cast<int64_t>(2) *
                        static_cast<int64_t>(a) *
                        static_cast<int64_t>(b);
                    const int32_t satProd = signedSat32(prod, qc);
                    int32_t lane = satProd;
                    if (qdOp != kQdMull) {
                        const u32 half = i / 2u;
                        const u32 shift = (i % 2u) * 32u;
                        const int32_t acc = static_cast<int32_t>(
                            (accPair[half] >> shift) & 0xFFFFFFFFu);
                        const int64_t combined = (qdOp == kQdMlal)
                            ? (static_cast<int64_t>(acc) +
                               static_cast<int64_t>(satProd))
                            : (static_cast<int64_t>(acc) -
                               static_cast<int64_t>(satProd));
                        lane = signedSat32(combined, qc);
                    }
                    outPair[i / 2u] |=
                        static_cast<u64>(static_cast<u32>(lane)) <<
                        ((i % 2u) * 32u);
                }
            } else {
                for (u32 i = 0; i < 2u; ++i) {
                    const int32_t a = static_cast<int32_t>(
                        (vnVal >> (i * 32u)) & 0xFFFFFFFFu);
                    const u32 bi = isScalar ? scalarIndex : i;
                    const int32_t b = static_cast<int32_t>(
                        (vmVal >> (bi * 32u)) & 0xFFFFFFFFu);
                    const __int128 prod =
                        static_cast<__int128>(2) *
                        static_cast<__int128>(a) *
                        static_cast<__int128>(b);
                    const int64_t satProd = signedSat64(prod, qc);
                    int64_t lane = satProd;
                    if (qdOp != kQdMull) {
                        const int64_t acc = static_cast<int64_t>(accPair[i]);
                        const __int128 combined = (qdOp == kQdMlal)
                            ? (static_cast<__int128>(acc) +
                               static_cast<__int128>(satProd))
                            : (static_cast<__int128>(acc) -
                               static_cast<__int128>(satProd));
                        lane = signedSat64(combined, qc);
                    }
                    outPair[i] = static_cast<u64>(lane);
                }
            }

            writeD(d, outPair[0]);
            writeD(d + 1u, outPair[1]);
            setQCIfNeeded(qc);
            if (qdOp == kQdMlal) logOnce(kNeonVqdmlal, "VQDMLAL");
            else if (qdOp == kQdMlsl) logOnce(kNeonVqdmlsl, "VQDMLSL");
            else logOnce(kNeonVqdmull, "VQDMULL");
            cpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }

        // Group 3: VQRSHL (3-reg same length, signed & unsigned, Q=0/1)
        // ARMv7-A/R: 1111 001 U 0 D size Vn | Vd 0101 N Q M 1 Vm
        if ((insn & 0xFE800F10u) == 0xF2000510u) {
            const u32 m = (M << 4) | Vm;
            if (Q != 0 && ((d & 1u) != 0 || (n & 1u) != 0 || (m & 1u) != 0)) {
                return false;
            }
            const bool isUnsigned = ((insn >> 24) & 1u) != 0;
            const u32 esize = 8u << size;
            const u32 lanesPerD = 64u / esize;
            const u32 regCount = Q ? 2u : 1u;
            const u64 umask = (esize == 64u)
                ? ~u64{0}
                : ((u64{1} << esize) - 1u);
            const unsigned __int128 umax = static_cast<unsigned __int128>(umask);
            const __int128 smax =
                static_cast<__int128>((u64{1} << (esize - 1u)) - 1u);
            const __int128 smin = -smax - 1;

            u64 vnRegs[2] = { readD(n), Q ? readD(n + 1u) : 0 };
            u64 vmRegs[2] = { readD(m), Q ? readD(m + 1u) : 0 };
            u64 outRegs[2] = { 0, 0 };
            bool qc = false;

            for (u32 r = 0; r < regCount; ++r) {
                for (u32 i = 0; i < lanesPerD; ++i) {
                    const u32 bitOff = i * esize;
                    const u64 rawVal = (vmRegs[r] >> bitOff) & umask;
                    const int shift = static_cast<int8_t>(
                        (vnRegs[r] >> bitOff) & 0xFFu);
                    u64 outLane = 0;
                    if (isUnsigned) {
                        if (shift == 0) {
                            outLane = rawVal;
                        } else if (shift > 0) {
                            if (rawVal == 0) {
                                outLane = 0;
                            } else if (static_cast<u32>(shift) >= esize) {
                                qc = true;
                                outLane = umask;
                            } else {
                                const unsigned __int128 shifted =
                                    static_cast<unsigned __int128>(rawVal) <<
                                    static_cast<u32>(shift);
                                if (shifted > umax) {
                                    qc = true;
                                    outLane = umask;
                                } else {
                                    outLane = static_cast<u64>(shifted);
                                }
                            }
                        } else {
                            const u32 rshift = static_cast<u32>(-shift);
                            if (rshift > esize) {
                                outLane = 0;
                            } else if (rshift == esize) {
                                outLane = (rawVal >> (esize - 1u)) & 1u;
                            } else {
                                const unsigned __int128 round =
                                    static_cast<unsigned __int128>(1) <<
                                    (rshift - 1u);
                                outLane = static_cast<u64>(
                                    (static_cast<unsigned __int128>(rawVal) +
                                     round) >> rshift);
                            }
                        }
                    } else {
                        int64_t sVal = 0;
                        if (esize == 8u) sVal = static_cast<int8_t>(rawVal);
                        else if (esize == 16u) sVal = static_cast<int16_t>(rawVal);
                        else if (esize == 32u) sVal = static_cast<int32_t>(rawVal);
                        else sVal = static_cast<int64_t>(rawVal);

                        if (shift == 0) {
                            outLane = static_cast<u64>(sVal) & umask;
                        } else if (shift > 0) {
                            if (sVal == 0) {
                                outLane = 0;
                            } else if (static_cast<u32>(shift) >= esize) {
                                qc = true;
                                outLane = static_cast<u64>(sVal > 0 ? smax : smin) &
                                          umask;
                            } else {
                                const __int128 scale =
                                    static_cast<__int128>(
                                        static_cast<unsigned __int128>(1) <<
                                        static_cast<u32>(shift));
                                __int128 scaled =
                                    static_cast<__int128>(sVal) * scale;
                                if (scaled > smax) {
                                    qc = true;
                                    scaled = smax;
                                } else if (scaled < smin) {
                                    qc = true;
                                    scaled = smin;
                                }
                                outLane = static_cast<u64>(scaled) & umask;
                            }
                        } else {
                            const u32 rshift = static_cast<u32>(-shift);
                            if (rshift >= esize) {
                                outLane = 0;
                            } else {
                                const __int128 round =
                                    static_cast<__int128>(
                                        static_cast<unsigned __int128>(1) <<
                                        (rshift - 1u));
                                const __int128 biased =
                                    static_cast<__int128>(sVal) + round;
                                __int128 rounded = 0;
                                if (biased >= 0) {
                                    rounded = static_cast<__int128>(
                                        static_cast<unsigned __int128>(biased) >>
                                        rshift);
                                } else {
                                    const unsigned __int128 mag =
                                        static_cast<unsigned __int128>(-biased);
                                    const unsigned __int128 add =
                                        (static_cast<unsigned __int128>(1) <<
                                         rshift) - 1u;
                                    rounded = -static_cast<__int128>(
                                        (mag + add) >> rshift);
                                }
                                outLane = static_cast<u64>(rounded) & umask;
                            }
                        }
                    }
                    outRegs[r] |= outLane << bitOff;
                }
            }

            for (u32 r = 0; r < regCount; ++r) {
                writeD(d + r, outRegs[r]);
            }
            setQCIfNeeded(qc);
            logOnce(kNeonVqrshl, "VQRSHL");
            cpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }

        // Group 4: Narrowing shifts (VSHRN, VRSHRN, VQSHRN, VQSHRUN, VQRSHRN, VQRSHRUN)
        // ARMv7-A/R: 1111 001 U 1 D imm6 Vd | {1000,1001} 0 R M 1 Vm (imm6 >= 8)
        const u32 nshKey = insn & 0xFE800FD0u;
        if (nshKey == 0xF2800810u || nshKey == 0xF2800850u ||
            nshKey == 0xF2800910u || nshKey == 0xF2800950u) {
            const u32 imm6 = (insn >> 16) & 0x3Fu;
            const u32 m = (M << 4) | Vm;
            if ((imm6 >> 3) == 0 || (m & 1u) != 0) {
                return false;
            }
            const bool uBit = ((insn >> 24) & 1u) != 0;
            const bool isSat = (nshKey & 0x00000100u) != 0;
            const bool isRound = (nshKey & 0x00000040u) != 0;
            const bool isUn = !isSat && uBit;
            u32 outBits = 0;
            u32 shift = 0;
            if ((imm6 & 0x20u) != 0) {
                outBits = 32u;
                shift = 64u - imm6;
            } else if ((imm6 & 0x10u) != 0) {
                outBits = 16u;
                shift = 32u - imm6;
            } else {
                outBits = 8u;
                shift = 16u - imm6;
            }
            const u32 inBits = outBits * 2u;
            const u32 lanes = 64u / outBits;
            const u64 inMask = (inBits == 64u)
                ? ~u64{0}
                : ((u64{1} << inBits) - 1u);
            const u64 outMask = (u64{1} << outBits) - 1u;
            const __int128 sMax =
                static_cast<__int128>((u64{1} << (outBits - 1u)) - 1u);
            const __int128 sMin = -sMax - 1;
            const unsigned __int128 uMax =
                static_cast<unsigned __int128>(outMask);
            const unsigned __int128 roundConst =
                isRound ? (static_cast<unsigned __int128>(1) << (shift - 1u))
                        : 0u;

            const u64 vmPair[2] = { readD(m), readD(m + 1u) };
            u64 outVal = 0;
            bool qc = false;

            auto arithRightShift128 = [](__int128 v, u32 sh) -> __int128 {
                if (v >= 0) {
                    return static_cast<__int128>(
                        static_cast<unsigned __int128>(v) >> sh);
                }
                const unsigned __int128 mag =
                    static_cast<unsigned __int128>(-v);
                const unsigned __int128 add =
                    (static_cast<unsigned __int128>(1) << sh) - 1u;
                return -static_cast<__int128>((mag + add) >> sh);
            };

            for (u32 i = 0; i < lanes; ++i) {
                const u32 half = (i * inBits) / 64u;
                const u32 bitOff = (i * inBits) % 64u;
                const u64 rawIn = (vmPair[half] >> bitOff) & inMask;
                u64 outLane = 0;
                if (!isSat && !isUn) {
                    const unsigned __int128 tmp =
                        static_cast<unsigned __int128>(rawIn) + roundConst;
                    outLane = static_cast<u64>(tmp >> shift) & outMask;
                } else if (isSat && uBit) {
                    const unsigned __int128 tmp =
                        static_cast<unsigned __int128>(rawIn) + roundConst;
                    unsigned __int128 shifted = tmp >> shift;
                    if (shifted > uMax) {
                        qc = true;
                        shifted = uMax;
                    }
                    outLane = static_cast<u64>(shifted) & outMask;
                } else {
                    int64_t sIn = 0;
                    if (inBits == 16u) sIn = static_cast<int16_t>(rawIn);
                    else if (inBits == 32u) sIn = static_cast<int32_t>(rawIn);
                    else sIn = static_cast<int64_t>(rawIn);
                    const __int128 biased =
                        static_cast<__int128>(sIn) +
                        static_cast<__int128>(roundConst);
                    __int128 shifted = arithRightShift128(biased, shift);
                    if (isUn) {
                        if (shifted < 0) {
                            qc = true;
                            shifted = 0;
                        } else if (shifted > static_cast<__int128>(uMax)) {
                            qc = true;
                            shifted = static_cast<__int128>(uMax);
                        }
                    } else {
                        if (shifted > sMax) {
                            qc = true;
                            shifted = sMax;
                        } else if (shifted < sMin) {
                            qc = true;
                            shifted = sMin;
                        }
                    }
                    outLane = static_cast<u64>(shifted) & outMask;
                }
                outVal |= outLane << (i * outBits);
            }

            writeD(d, outVal);
            setQCIfNeeded(qc);
            if (!isSat && !isUn) {
                logOnce(isRound ? kNeonVrshrn : kNeonVshrn,
                        isRound ? "VRSHRN" : "VSHRN");
            } else if (isUn) {
                logOnce(isRound ? kNeonVqrshrun : kNeonVqshrun,
                        isRound ? "VQRSHRUN" : "VQSHRUN");
            } else {
                logOnce(isRound ? kNeonVqrshrn : kNeonVqshrn,
                        isRound ? "VQRSHRN" : "VQSHRN");
            }
            cpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }

        // Group 5: VQDMULH, VQRDMULH (3-reg same length & by-scalar)
        // 3-reg:  1111 001 U 0 D size Vn | Vd 1011 N Q M 0 Vm
        // Scalar: 1111 001 Q 1 D size Vn | Vd 110 R N 1 M 0 Vm
        const bool isQdmulh3Reg = (insn & 0xFE800F10u) == 0xF2000B00u;
        const bool isQdmulhScalar = (insn & 0xFE800E50u) == 0xF2800C40u;
        if (isQdmulh3Reg || isQdmulhScalar) {
            if (size != 1u && size != 2u) {
                return false;
            }
            const bool isQ = isQdmulhScalar
                ? (((insn >> 24) & 1u) != 0)
                : (Q != 0);
            const bool isRound = isQdmulhScalar
                ? (((insn >> 8) & 1u) != 0)
                : (((insn >> 24) & 1u) != 0);
            u32 m = 0;
            u32 scalarIndex = 0;
            if (isQdmulhScalar) {
                if (isQ && ((d & 1u) != 0 || (n & 1u) != 0)) {
                    return false;
                }
                if (size == 1u) {
                    m = Vm & 0x7u;
                    scalarIndex = (M << 1) | ((Vm >> 3) & 1u);
                } else {
                    m = Vm;
                    scalarIndex = M;
                }
            } else {
                m = (M << 4) | Vm;
                if (isQ && ((d & 1u) != 0 || (n & 1u) != 0 || (m & 1u) != 0)) {
                    return false;
                }
            }

            const u32 regCount = isQ ? 2u : 1u;
            const u64 vnRegs[2] = { readD(n), isQ ? readD(n + 1u) : 0 };
            const u64 vmRegs[2] = {
                readD(m),
                (!isQdmulhScalar && isQ) ? readD(m + 1u) : 0
            };
            u64 outRegs[2] = { 0, 0 };
            bool qc = false;

            for (u32 r = 0; r < regCount; ++r) {
                if (size == 1u) {
                    for (u32 i = 0; i < 4u; ++i) {
                        const int16_t a = static_cast<int16_t>(
                            (vnRegs[r] >> (i * 16u)) & 0xFFFFu);
                        const u64 bSrc = isQdmulhScalar ? vmRegs[0] : vmRegs[r];
                        const u32 bIdx = isQdmulhScalar ? scalarIndex : i;
                        const int16_t b = static_cast<int16_t>(
                            (bSrc >> (bIdx * 16u)) & 0xFFFFu);
                        int64_t val =
                            static_cast<int64_t>(2) *
                            static_cast<int64_t>(a) *
                            static_cast<int64_t>(b);
                        if (isRound) {
                            val += (1LL << 15);
                        }
                        int64_t hi = (val >= 0)
                            ? (val >> 16)
                            : -((-val + ((1LL << 16) - 1)) >> 16);
                        if (hi > INT16_MAX) {
                            qc = true;
                            hi = INT16_MAX;
                        } else if (hi < INT16_MIN) {
                            qc = true;
                            hi = INT16_MIN;
                        }
                        outRegs[r] |=
                            static_cast<u64>(static_cast<uint16_t>(
                                static_cast<int16_t>(hi))) << (i * 16u);
                    }
                } else {
                    for (u32 i = 0; i < 2u; ++i) {
                        const int32_t a = static_cast<int32_t>(
                            (vnRegs[r] >> (i * 32u)) & 0xFFFFFFFFu);
                        const u64 bSrc = isQdmulhScalar ? vmRegs[0] : vmRegs[r];
                        const u32 bIdx = isQdmulhScalar ? scalarIndex : i;
                        const int32_t b = static_cast<int32_t>(
                            (bSrc >> (bIdx * 32u)) & 0xFFFFFFFFu);
                        __int128 val =
                            static_cast<__int128>(2) *
                            static_cast<__int128>(a) *
                            static_cast<__int128>(b);
                        if (isRound) {
                            val += (static_cast<__int128>(1) << 31);
                        }
                        __int128 hi = (val >= 0)
                            ? (val >> 32)
                            : -((-val + ((static_cast<__int128>(1) << 32) - 1)) >> 32);
                        const int32_t sat = signedSat32(
                            hi > INT32_MAX ? static_cast<int64_t>(INT32_MAX) + 1
                                           : (hi < INT32_MIN
                                                  ? static_cast<int64_t>(INT32_MIN) - 1
                                                  : static_cast<int64_t>(hi)),
                            qc);
                        outRegs[r] |=
                            static_cast<u64>(static_cast<u32>(sat)) << (i * 32u);
                    }
                }
            }

            for (u32 r = 0; r < regCount; ++r) {
                writeD(d + r, outRegs[r]);
            }
            setQCIfNeeded(qc);
            logOnce(isRound ? kNeonVqrdmulh : kNeonVqdmulh,
                    isRound ? "VQRDMULH" : "VQDMULH");
            cpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }

        // Group: VTBL / VTBX (A8.8.407)
        // 1111 0011 1 D 11 Vn Vd 10 len(2) N op(1) M 0 Vm
        if ((insn & 0xFFB00C10u) == 0xF3B00800u) {
            const u32 len = (insn >> 8) & 3u;
            const bool isVtbx = (insn & (1u << 6)) != 0;
            const u32 m = (M << 4) | Vm;
            if (n + len >= 32u) {
                return false;
            }
            u8 table[32] = {};
            for (u32 r = 0; r <= len; ++r) {
                const u64 regVal = readD(n + r);
                for (u32 b = 0; b < 8u; ++b) {
                    table[r * 8u + b] = static_cast<u8>((regVal >> (b * 8u)) & 0xFFu);
                }
            }
            const u32 tableLen = (len + 1u) * 8u;
            const u64 idxReg = readD(m);
            const u64 destOld = isVtbx ? readD(d) : 0u;
            u64 outVal = 0;
            for (u32 i = 0; i < 8u; ++i) {
                const u8 idx = static_cast<u8>((idxReg >> (i * 8u)) & 0xFFu);
                const u8 byteVal = (idx < tableLen)
                    ? table[idx]
                    : (isVtbx ? static_cast<u8>((destOld >> (i * 8u)) & 0xFFu) : 0u);
                outVal |= static_cast<u64>(byteVal) << (i * 8u);
            }
            writeD(d, outVal);
            logOnce(isVtbx ? kNeonVtbx : kNeonVtbl, isVtbx ? "VTBX" : "VTBL");
            cpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }

        // Group: VQMOVN / VQMOVUN (A8.8.366)
        // 1111 0011 1 D 11 size(2) 10 Vd 0010 op(2) M 0 Vm
        if ((insn & 0xFFB30F10u) == 0xF3B20200u) {
            const u32 esz = (insn >> 18) & 3u;
            const u32 op = (insn >> 6) & 3u;
            const u32 m = (M << 4) | Vm;
            if (esz >= 3u || op == 0u || (m & 1u) != 0) {
                return false;
            }
            const u32 outBits = 8u << esz;
            const u32 inBits = outBits * 2u;
            const u32 lanes = 64u / outBits;
            const u64 vmPair[2] = { readD(m), readD(m + 1u) };
            u64 outVal = 0;
            bool qc = false;
            for (u32 i = 0; i < lanes; ++i) {
                const u32 half = (i * inBits) / 64u;
                const u32 shift = (i * inBits) % 64u;
                u64 res = 0;
                if (op == 1u) { // VQMOVUN (signed -> unsigned)
                    int64_t val = 0;
                    if (inBits == 16u) val = static_cast<int16_t>((vmPair[half] >> shift) & 0xFFFFu);
                    else if (inBits == 32u) val = static_cast<int32_t>((vmPair[half] >> shift) & 0xFFFFFFFFu);
                    else val = static_cast<int64_t>(vmPair[half]);
                    const uint64_t maxU = (uint64_t{1} << outBits) - 1u;
                    if (val < 0) { res = 0; qc = true; }
                    else if (static_cast<uint64_t>(val) > maxU) { res = maxU; qc = true; }
                    else { res = static_cast<uint64_t>(val); }
                } else if (op == 2u) { // VQMOVN.S (signed -> signed)
                    int64_t val = 0;
                    if (inBits == 16u) val = static_cast<int16_t>((vmPair[half] >> shift) & 0xFFFFu);
                    else if (inBits == 32u) val = static_cast<int32_t>((vmPair[half] >> shift) & 0xFFFFFFFFu);
                    else val = static_cast<int64_t>(vmPair[half]);
                    const int64_t maxS = (int64_t{1} << (outBits - 1u)) - 1;
                    const int64_t minS = -(int64_t{1} << (outBits - 1u));
                    if (val > maxS) { res = static_cast<u64>(maxS); qc = true; }
                    else if (val < minS) { res = static_cast<u64>(minS); qc = true; }
                    else { res = static_cast<u64>(val); }
                } else { // VQMOVN.U (unsigned -> unsigned)
                    const uint64_t inMask = (inBits == 64u) ? ~uint64_t{0} : ((uint64_t{1} << inBits) - 1u);
                    const uint64_t val = (vmPair[half] >> shift) & inMask;
                    const uint64_t maxU = (uint64_t{1} << outBits) - 1u;
                    if (val > maxU) { res = maxU; qc = true; }
                    else { res = val; }
                }
                const u64 outMask = (u64{1} << outBits) - 1u;
                outVal |= (res & outMask) << (i * outBits);
            }
            writeD(d, outVal);
            setQCIfNeeded(qc);
            logOnce(op == 1u ? kNeonVqmovun : kNeonVqmovn,
                    op == 1u ? "VQMOVUN" : "VQMOVN");
            cpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }

        // Group: VRECPE / VRSQRTE (.U32 / .F32) (A8.8.374 / A8.8.382)
        // 1111 0011 1 D 11 10 11 Vd 010 op(1) F(1) Q M 0 Vm
        if ((insn & 0xFFBF0E10u) == 0xF3BB0400u) {
            const bool isRsqrte = (insn & (1u << 8)) != 0;
            const bool isFloat = (insn & (1u << 7)) != 0;
            const u32 m = (M << 4) | Vm;
            if (Q && ((d & 1u) != 0 || (m & 1u) != 0)) {
                return false;
            }
            const u32 regCount = Q ? 2u : 1u;
            for (u32 r = 0; r < regCount; ++r) {
                const u64 src = readD(m + r);
                u64 out = 0;
                for (u32 i = 0; i < 2u; ++i) {
                    const u32 bits = static_cast<u32>((src >> (i * 32u)) & 0xFFFFFFFFu);
                    u32 resBits = 0;
                    if (isFloat) {
                        float x = 0.0f;
                        memcpy(&x, &bits, sizeof(x));
                        float y = 0.0f;
                        if (isRsqrte) {
                            if (x == 0.0f) y = INFINITY;
                            else if (x < 0.0f) y = NAN;
                            else if (std::isinf(x)) y = 0.0f;
                            else y = 1.0f / std::sqrt(x);
                        } else {
                            y = 1.0f / x;
                        }
                        memcpy(&resBits, &y, sizeof(resBits));
                    } else {
                        if (isRsqrte) {
                            if ((bits & 0xC0000000u) == 0) {
                                resBits = 0xFFFFFFFFu;
                            } else {
                                const double fx = static_cast<double>(bits) / 4294967296.0;
                                const double est = (1.0 / std::sqrt(fx)) * 2147483648.0;
                                resBits = est >= 4294967295.0
                                    ? 0xFFFFFFFFu
                                    : static_cast<u32>(est);
                            }
                        } else {
                            if ((bits & 0x80000000u) == 0) {
                                resBits = 0xFFFFFFFFu;
                            } else {
                                const double fx = static_cast<double>(bits) / 4294967296.0;
                                const double est = (1.0 / fx) * 2147483648.0;
                                resBits = est >= 4294967295.0
                                    ? 0xFFFFFFFFu
                                    : static_cast<u32>(est);
                            }
                        }
                    }
                    out |= static_cast<u64>(resBits) << (i * 32u);
                }
                writeD(d + r, out);
            }
            logOnce(isRsqrte ? kNeonVrsqrte : kNeonVrecpe,
                    isRsqrte ? "VRSQRTE" : "VRECPE");
            cpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }

        // Group: VRECPS / VRSQRTS (.F32) (A8.8.375 / A8.8.383)
        // 1111 0010 0 D 0 op(1) Vn Vd 1111 N Q M 1 Vm
        if ((insn & 0xFF900F10u) == 0xF2000F10u) {
            const bool isRsqrts = (insn & (1u << 21)) != 0;
            const u32 m = (M << 4) | Vm;
            if (Q && ((d & 1u) != 0 || (n & 1u) != 0 || (m & 1u) != 0)) {
                return false;
            }
            const u32 regCount = Q ? 2u : 1u;
            for (u32 r = 0; r < regCount; ++r) {
                const u64 vnVal = readD(n + r);
                const u64 vmVal = readD(m + r);
                u64 out = 0;
                for (u32 i = 0; i < 2u; ++i) {
                    const u32 aBits = static_cast<u32>((vnVal >> (i * 32u)) & 0xFFFFFFFFu);
                    const u32 bBits = static_cast<u32>((vmVal >> (i * 32u)) & 0xFFFFFFFFu);
                    float a = 0.0f, b = 0.0f;
                    memcpy(&a, &aBits, sizeof(a));
                    memcpy(&b, &bBits, sizeof(b));
                    const float y = isRsqrts
                        ? (std::fma(-a, b, 3.0f) * 0.5f)
                        : std::fma(-a, b, 2.0f);
                    u32 resBits = 0;
                    memcpy(&resBits, &y, sizeof(resBits));
                    out |= static_cast<u64>(resBits) << (i * 32u);
                }
                writeD(d + r, out);
            }
            logOnce(isRsqrts ? kNeonVrsqrts : kNeonVrecps,
                    isRsqrts ? "VRSQRTS" : "VRECPS");
            cpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }

        // Group: VSRI / VSLI (A8.8.393 / A8.8.391)
        // 1111 0011 1 D imm6(6) Vd 010 op(1) L Q M 1 Vm
        if ((insn & 0xFF800E10u) == 0xF3800410u) {
            const u32 imm6 = (insn >> 16) & 0x3Fu;
            const bool isLeft = (insn & (1u << 8)) != 0;
            const u32 L = (insn >> 7) & 1u;
            const u32 m = (M << 4) | Vm;
            if (L == 0u && (imm6 & 0x38u) == 0u) {
                return false;
            }
            if (Q && ((d & 1u) != 0 || (m & 1u) != 0)) {
                return false;
            }
            u32 esize = 0;
            u32 shift = 0;
            if (L == 1u) {
                esize = 64u;
                shift = isLeft ? imm6 : (64u - imm6);
            } else if ((imm6 & 0x20u) != 0u) {
                esize = 32u;
                shift = isLeft ? (imm6 - 32u) : (64u - imm6);
            } else if ((imm6 & 0x10u) != 0u) {
                esize = 16u;
                shift = isLeft ? (imm6 - 16u) : (32u - imm6);
            } else {
                esize = 8u;
                shift = isLeft ? (imm6 - 8u) : (16u - imm6);
            }
            const u64 elemMask = (esize == 64u) ? ~u64{0} : ((u64{1} << esize) - 1u);
            const u32 lanes = 64u / esize;
            const u32 regCount = Q ? 2u : 1u;
            for (u32 r = 0; r < regCount; ++r) {
                const u64 dVal = readD(d + r);
                const u64 mVal = readD(m + r);
                u64 out = 0;
                for (u32 i = 0; i < lanes; ++i) {
                    const u64 dLane = (dVal >> (i * esize)) & elemMask;
                    const u64 mLane = (mVal >> (i * esize)) & elemMask;
                    u64 res = 0;
                    if (isLeft) {
                        const u64 keptMask = (shift == 0u)
                            ? u64{0}
                            : ((shift >= esize) ? elemMask : (((u64{1} << shift) - 1u) & elemMask));
                        const u64 shifted = (shift >= esize) ? u64{0} : ((mLane << shift) & elemMask);
                        res = (dLane & keptMask) | (shifted & ~keptMask & elemMask);
                    } else {
                        const u64 shiftedMask = (shift >= esize) ? u64{0} : (elemMask >> shift);
                        const u64 shifted = (shift >= esize) ? u64{0} : ((mLane >> shift) & shiftedMask);
                        res = (dLane & ~shiftedMask & elemMask) | shifted;
                    }
                    out |= (res & elemMask) << (i * esize);
                }
                writeD(d + r, out);
            }
            logOnce(isLeft ? kNeonVsli : kNeonVsri, isLeft ? "VSLI" : "VSRI");
            cpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }

        // Group: VPADAL (A8.8.352)
        // 1111 0011 1 D 11 size(2) 00 Vd 0110 op(1) Q M 0 Vm
        if ((insn & 0xFFB30F10u) == 0xF3B00600u) {
            const u32 esz = (insn >> 18) & 3u;
            const bool isUnsigned = (insn & (1u << 7)) != 0;
            const u32 m = (M << 4) | Vm;
            if (esz >= 3u) {
                return false;
            }
            if (Q && ((d & 1u) != 0 || (m & 1u) != 0)) {
                return false;
            }
            const u32 inBits = 8u << esz;
            const u32 outBits = inBits * 2u;
            const u32 outLanes = 64u / outBits;
            const u64 inMask = (u64{1} << inBits) - 1u;
            const u64 outMask = (outBits == 64u) ? ~u64{0} : ((u64{1} << outBits) - 1u);
            const u32 regCount = Q ? 2u : 1u;
            for (u32 r = 0; r < regCount; ++r) {
                const u64 dVal = readD(d + r);
                const u64 mVal = readD(m + r);
                u64 out = 0;
                for (u32 i = 0; i < outLanes; ++i) {
                    const u64 rawA = (mVal >> (2u * i * inBits)) & inMask;
                    const u64 rawB = (mVal >> ((2u * i + 1u) * inBits)) & inMask;
                    u64 a = rawA, b = rawB;
                    if (!isUnsigned) {
                        if (inBits == 8u) {
                            a = static_cast<u64>(static_cast<int64_t>(static_cast<int8_t>(rawA)));
                            b = static_cast<u64>(static_cast<int64_t>(static_cast<int8_t>(rawB)));
                        } else if (inBits == 16u) {
                            a = static_cast<u64>(static_cast<int64_t>(static_cast<int16_t>(rawA)));
                            b = static_cast<u64>(static_cast<int64_t>(static_cast<int16_t>(rawB)));
                        } else {
                            a = static_cast<u64>(static_cast<int64_t>(static_cast<int32_t>(rawA)));
                            b = static_cast<u64>(static_cast<int64_t>(static_cast<int32_t>(rawB)));
                        }
                    }
                    const u64 acc = (dVal >> (i * outBits)) & outMask;
                    const u64 sum = (acc + a + b) & outMask;
                    out |= sum << (i * outBits);
                }
                writeD(d + r, out);
            }
            logOnce(kNeonVpadal, "VPADAL");
            cpu->Regs()[Reg::PC] = pc + 4u;
            return true;
        }

        return false;
    }

    void ExceptionRaised(u32 pc, Dynarmic::A32::Exception exception) override {
        switch (exception) {
        case Dynarmic::A32::Exception::Yield:
        case Dynarmic::A32::Exception::WaitForEvent:
        case Dynarmic::A32::Exception::WaitForInterrupt:
        case Dynarmic::A32::Exception::SendEvent:
        case Dynarmic::A32::Exception::SendEventLocal:
            if (pc != 0xDEADDEADu) {
                return;
            }
            break;
        default:
            break;
        }
        const bool isBkpt =
            exception == Dynarmic::A32::Exception::Breakpoint;
        if (isBkpt && ConsumeGuestSoftwareTracepoint(pc, cpu)) {
            return;
        }
        if ((exception == Dynarmic::A32::Exception::UndefinedInstruction ||
             exception == Dynarmic::A32::Exception::UnpredictableInstruction ||
             exception == Dynarmic::A32::Exception::DecodeError) &&
            (TryEmulatePrivilegedOrLegacy(pc, cpsr->isThumb(), cpu) ||
             TryEmulateUnimplementedNeon(pc, cpsr->isThumb(), cpu))) {
            return;
        }
        const bool isDebuggerBreakpoint =
            isBkpt && Dynarmic_debugger_has_breakpoint(pc);
        const bool inspectInstruction =
            isBkpt ||
            exception == Dynarmic::A32::Exception::UndefinedInstruction ||
            exception == Dynarmic::A32::Exception::UnpredictableInstruction ||
            exception == Dynarmic::A32::Exception::DecodeError;
        u32 code = 0;
        if (inspectInstruction) {
            code = cpsr->isThumb() ? MemoryReadThumbCode(pc)
                                   : MemoryReadCode(pc).value_or(0);
        }
        int signal = SIGABRT;
        bool replayInstruction = false;

        switch (exception) {
        case Dynarmic::A32::Exception::Breakpoint:
            signal = SIGTRAP;
            break;
        case Dynarmic::A32::Exception::UndefinedInstruction:
        case Dynarmic::A32::Exception::UnpredictableInstruction:
        case Dynarmic::A32::Exception::DecodeError:
            signal = SIGILL;
            replayInstruction = true;
            break;
        case Dynarmic::A32::Exception::NoExecuteFault:
            signal = SIGSEGV;
            replayInstruction = true;
            break;
        default:
            break;
        }

        // LLVM uses UDF #0xDEFE for an explicit trap. It is a bad-instruction
        // fault, not a debugger breakpoint.
        if ((code & 0xFFFF) == 0xDEFE) {
            signal = SIGILL;
            replayInstruction = true;
        }

        /*
         * Dynarmic has already advanced r15 when it invokes ExceptionRaised.
         * Synchronous faults must replay the faulting instruction.  A
         * debugger-planted BKPT must also report the breakpoint's address so
         * LLDB can match it and temporarily restore/step the original
         * instruction.  A BKPT that belongs to the guest itself keeps the
         * architectural post-instruction PC.
         */
        if (replayInstruction || isDebuggerBreakpoint) {
            cpu->Regs()[Reg::PC] = pc;
        }

        if (isBkpt) {
            if (guestDebuggerEnabled.load(std::memory_order_relaxed)) {
                fprintf(stderr, "%s breakpoint at 0x%08x\n",
                        isDebuggerBreakpoint ? "Debugger-managed" : "Guest",
                        pc);
                StopForDebugger(SIGTRAP, false);
            } else {
                printf("Breakpoint!\n");
                SetPendingGuestCrashMessage(
                    "Guest breakpoint at 0x%08x", pc);
                DumpCrashReport(SIGTRAP, false);
            }
            return;
        }

        if (!guestDebuggerEnabled.load(std::memory_order_relaxed) &&
                (signal == SIGSEGV || signal == SIGBUS || signal == SIGILL)) {
            const int machExc = (signal == SIGILL) ? EXC_BAD_INSTRUCTION : EXC_BAD_ACCESS;
            const bool isNxFault =
                exception == Dynarmic::A32::Exception::NoExecuteFault;
            const bool permDenied = isNxFault &&
                classify_guest_memory_access(pc, 2, PROT_EXEC) ==
                    LC32GuestMemoryAccessResult::PermDenied;
            const int64_t code0 = (machExc == EXC_BAD_ACCESS)
                ? (permDenied ? KERN_PROTECTION_FAILURE : KERN_INVALID_ADDRESS)
                : static_cast<int64_t>(exception);
            const uint32_t fsr = (machExc == EXC_BAD_ACCESS)
                ? (permDenied ? 0x0Fu : 0x07u)
                : 0u;
            GuestThreadSetExceptionState(
                GuestCurrentSyntheticThreadPort(),
                static_cast<uint32_t>(machExc), fsr, pc);
            if (DeliverGuestMachException(machExc, code0, pc, cpu)) {
                RedirectGuestFaultControlFlow();
                return;
            }
            const int siCode = (signal == SIGILL) ? ILL_ILLOPC
                : (signal == SIGSEGV
                    ? (permDenied || !isNxFault ? SEGV_ACCERR : SEGV_MAPERR)
                    : 0);
            if (TryDeliverGuestSignal(
                    signal, pc, siCode, fsr,
                    static_cast<uint32_t>(machExc))) {
                RedirectGuestFaultControlFlow();
                return;
            }
        }

        if ((code & 0xFFFF) == 0xDEFE) {
            SetPendingGuestCrashMessageIfEmpty(
                "Guest trap at pc=0x%08x, exception=%d, instruction=0x%08x",
                pc, static_cast<int>(exception), code);
            printf("ExceptionRaised[%s->%s:%d]: pc=0x%x, exception=%d, code=TRAP\n", __FILE__, __func__, __LINE__, pc, exception);
            DumpCrashReport(signal);
        } else {
            SetPendingGuestCrashMessageIfEmpty(
                "Guest exception at pc=0x%08x, exception=%d, instruction=0x%08x",
                pc, static_cast<int>(exception), code);
            printf("ExceptionRaised[%s->%s:%d]: pc=0x%x, exception=%d, code=0x%08X\n", __FILE__, __func__, __LINE__, pc, exception, code);
            DumpCrashReport(signal);
        }
    }

    void DumpCrashReport(int signal = SIGABRT, bool pendingSignal = true) {
#ifdef LC32_GUEST_MEMORY_WATCH_ADDRESS
        LogGuestMemoryWatchConsistency("crash");
#endif
        if (guestDebuggerEnabled.load(std::memory_order_acquire)) {
            pendingGuestAbortMetadata = {};
            pendingGuestCrashMessage.clear();
            StopForDebugger(signal, pendingSignal);
            return;
        }

        const GuestAbortMetadata &metadata =
            pendingGuestAbortMetadata;
        const char *fallbackError = !metadata.reason.empty()
            ? metadata.reason.c_str()
            : (!pendingGuestCrashMessage.empty()
                ? pendingGuestCrashMessage.c_str()
                : "(no guest error text)");
        const auto registers = cpu->Regs();
        char fallbackReason[LC32_OS_REASON_STRING_MAX + 1];
        snprintf(fallbackReason, sizeof(fallbackReason),
            "LiveExec32 guest %s (%d); crash report construction failed\n"
            "Error: %.*s\n"
            "Registers: r0=%08x r1=%08x r2=%08x r3=%08x "
            "r4=%08x r5=%08x r6=%08x r7=%08x "
            "r8=%08x r9=%08x r10=%08x r11=%08x r12=%08x "
            "sp=%08x lr=%08x pc=%08x cpsr=%08x",
            GuestSignalName(signal), signal,
            static_cast<int>(LC32_GUEST_ERROR_IN_COMPACT_REASON_MAX),
            fallbackError,
            registers[0], registers[1], registers[2], registers[3],
            registers[4], registers[5], registers[6], registers[7],
            registers[8], registers[9], registers[10], registers[11],
            registers[12], registers[13], registers[14], registers[15],
            cpu->Cpsr());
        const uint32_t fallbackNamespace =
            GuestAbortReasonNamespace(metadata);
        const uint64_t fallbackCode =
            GuestAbortReasonCode(metadata);

        try {
            DumpBacktrace(true, signal, pendingSignal);
        } catch (const GuestCrashExceptionPayload &crash) {
            dumpingBacktrace = false;
            LC32ThrowGuestCrashException(
                crash.report.data(), crash.report.size(),
                crash.fallbackNamespace, crash.fallbackCode,
                crash.fallbackReason.c_str());
        } catch (const std::exception &exception) {
            dumpingBacktrace = false;
            HaltAllGuestJits(LC32HaltReasonTrap);
            fprintf(stderr,
                "LiveExec32 failed to construct guest crash report: %s\n%s\n",
                exception.what(), fallbackReason);
            fflush(stderr);
            abort_with_reason(fallbackNamespace, fallbackCode,
                fallbackReason, 0);
        } catch (...) {
            dumpingBacktrace = false;
            HaltAllGuestJits(LC32HaltReasonTrap);
            fprintf(stderr,
                "LiveExec32 failed to construct guest crash report\n%s\n",
                fallbackReason);
            fflush(stderr);
            abort_with_reason(fallbackNamespace, fallbackCode,
                fallbackReason, 0);
        }
    }

    void DumpBacktrace(bool crash,
                       int signal = SIGABRT,
                       bool pendingSignal = true) {
        if (dumpingBacktrace) {
            fprintf(stderr, "Caught error while dumping call stack\n");
            if (crash) {
                HaltAllGuestJits(LC32HaltReasonTrap);
            }
            return;
        }
        if (crash) {
            CommitGuestStopSignal(signal, pendingSignal);
            HaltAllGuestJits(LC32HaltReasonTrap);
            if (guestCrashTerminationStarted.exchange(
                    true, std::memory_order_acq_rel)) {
                return;
            }
        }
        dumpingBacktrace = true;

        GuestAbortMetadata abortMetadata;
        std::string crashMessage;
        if (crash) {
            abortMetadata = std::move(pendingGuestAbortMetadata);
            pendingGuestAbortMetadata = {};
            crashMessage = std::move(pendingGuestCrashMessage);
            pendingGuestCrashMessage.clear();
        }

        const auto registers = cpu->Regs();
        const u32 cpsrValue = cpu->Cpsr();
        const std::vector<GuestImageSnapshot> images =
            SnapshotGuestImages();
        const std::vector<GuestCrashAnnotation> annotations =
            CollectGuestCrashAnnotations(images);

        std::array<symbolicated_call, 0x100> callStack{};
        int callStackLength = 0;
        const auto appendAddress = [&](u32 address) {
            if (address == 0 || callStackLength >=
                    static_cast<int>(callStack.size())) {
                return;
            }
            callStack[callStackLength++].address = address & ~1u;
        };
        const auto appendReturnAddress = [&](u32 returnAddress) {
            if (returnAddress == 0) {
                return;
            }
            const u32 instructionSize =
                (returnAddress & 1u) != 0 ? 2u : 4u;
            const u32 normalizedAddress = returnAddress & ~1u;
            appendAddress(normalizedAddress >= instructionSize
                ? normalizedAddress - instructionSize
                : normalizedAddress);
        };
        // The register dump should agree with frame zero: PC is the current
        // architectural location, while LR and frame-chain entries are
        // return addresses and need to be moved back to their ARM/Thumb call.
        appendAddress(registers[Reg::PC]);
        appendReturnAddress(registers[Reg::LR]);

        u32 framePointer = registers[7];
        std::unordered_set<u32> visitedFramePointers;
        std::string unwindMessage;
        while (framePointer != 0 &&
                callStackLength < static_cast<int>(callStack.size())) {
            if ((framePointer & 3) != 0 ||
                    framePointer > UINT32_MAX - 8) {
                AppendCrashReportFormat(unwindMessage,
                    "unwind stopped at invalid frame pointer 0x%08x",
                    framePointer);
                break;
            }
            if (!visitedFramePointers.insert(framePointer).second) {
                AppendCrashReportFormat(unwindMessage,
                    "unwind stopped at cyclic frame pointer 0x%08x",
                    framePointer);
                break;
            }
            u32 nextFramePointer = 0;
            u32 returnAddress = 0;
            if (!read_guest_memory_with_permissions(
                    framePointer, &nextFramePointer,
                    sizeof(nextFramePointer), PROT_READ) ||
                    !read_guest_memory_with_permissions(
                    framePointer + 4, &returnAddress,
                    sizeof(returnAddress), PROT_READ)) {
                AppendCrashReportFormat(unwindMessage,
                    "unwind stopped at unreadable frame pointer 0x%08x",
                    framePointer);
                break;
            }
            appendReturnAddress(returnAddress);
            framePointer = nextFramePointer;
        }
        if (framePointer != 0 &&
                callStackLength == static_cast<int>(callStack.size()) &&
                unwindMessage.empty()) {
            unwindMessage = "unwind stopped at the 256-frame limit";
        }
        symbolicate_call_stack(
            callStack.data(), callStackLength, images);

        std::string report;
        AppendCrashReportFormat(report,
            "LiveExec32 guest %s report\n"
            "Signal: %s (%d)\n",
            crash ? "crash" : "branch",
            GuestSignalName(signal), signal);
        if (abortMetadata.valid) {
            AppendCrashReportFormat(report,
                "Guest abort: namespace=%u, code=0x%llx, "
                "payload_size=0x%x, flags=0x%llx\n",
                abortMetadata.reasonNamespace,
                static_cast<unsigned long long>(
                    abortMetadata.reasonCode),
                abortMetadata.payloadSize,
                static_cast<unsigned long long>(
                    abortMetadata.reasonFlags));
            if (!abortMetadata.reason.empty()) {
                AppendCrashReportFormat(report,
                    "Guest error: %s\n",
                    abortMetadata.reason.c_str());
            }
        }
        if (!crashMessage.empty()) {
            AppendCrashReportFormat(report,
                "Emulator error: %s\n", crashMessage.c_str());
        }
        if (const char *lastHostCall = LC32GetLastHostCall()) {
            AppendCrashReportFormat(report,
                "Last host call: %s\n", lastHostCall);
        }
        AppendCrashReportFormat(report,
            "Registers:\n"
            " r0 0x%08x  r1 0x%08x  r2 0x%08x  r3 0x%08x\n"
            " r4 0x%08x  r5 0x%08x  r6 0x%08x  r7 0x%08x\n"
            " r8 0x%08x  r9 0x%08x r10 0x%08x r11 0x%08x\n"
            "r12 0x%08x  sp 0x%08x  lr 0x%08x  pc 0x%08x\n"
            "CPSR: 0x%08x thumb(%d) N(%d) Z(%d) C(%d) V(%d)\n",
            registers[0], registers[1], registers[2], registers[3],
            registers[4], registers[5], registers[6], registers[7],
            registers[8], registers[9], registers[10], registers[11],
            registers[12], registers[13], registers[14], registers[15],
            cpsrValue, threadHandle.cpsr->isThumb(),
            threadHandle.cpsr->isNegative(), threadHandle.cpsr->isZero(),
            threadHandle.cpsr->hasCarry(), threadHandle.cpsr->isOverflow());

        AppendCrashReportText(report, "Call stack:\n");
        for (int index = 0; index < callStackLength; ++index) {
            const symbolicated_call &call = callStack[index];
            AppendCrashReportFormat(report,
                "%3d: 0x%08x", index, call.address);
            if (!call.imageName.empty()) {
                const char *symbolName = call.symbolName.c_str();
                if (symbolName[0] == '_') {
                    ++symbolName;
                }
                AppendCrashReportFormat(report,
                    " %s`%s + 0x%x",
                    call.imageName.c_str(),
                    call.symbolName.empty()
                        ? "(unknown symbol)"
                        : symbolName,
                    call.symbolOffset);
            }
            AppendCrashReportText(report, "\n");
        }
        if (!unwindMessage.empty()) {
            AppendCrashReportFormat(report,
                "  [%s]\n", unwindMessage.c_str());
        }

        AppendCrashReportText(report, "Binary images:\n");
        for (size_t index = 0; index < images.size(); ++index) {
            AppendCrashReportFormat(report,
                "%3zu: 0x%08x-0x%08x %s\n",
                index, images[index].start, images[index].end,
                images[index].name.c_str());
        }
        for (const GuestCrashAnnotation &annotation : annotations) {
            if (annotation.message == abortMetadata.reason) {
                continue;
            }
            AppendCrashReportFormat(report,
                "Crash message from %s: %s (cause: 0x%llx)\n",
                annotation.imageName.c_str(),
                annotation.message.c_str(),
                static_cast<unsigned long long>(annotation.abortCause));
        }

        if (!crash) {
            fwrite(report.data(), 1, report.size(), stderr);
            fflush(stderr);
            dumpingBacktrace = false;
            return;
        }

        std::string compactError;
        if (!abortMetadata.reason.empty()) {
            compactError = abortMetadata.reason;
        } else if (!annotations.empty()) {
            compactError = annotations.front().message;
            if (!crashMessage.empty() &&
                    crashMessage != compactError) {
                compactError += " | Emulator: ";
                compactError += crashMessage;
            }
        } else if (!crashMessage.empty()) {
            compactError = crashMessage;
        }

        std::string compactReason;
        AppendCrashReportFormat(compactReason,
            "LiveExec32 guest %s (%d)",
            GuestSignalName(signal), signal);
        if (abortMetadata.valid) {
            AppendCrashReportFormat(compactReason,
                "; abort ns=%u code=0x%llx",
                abortMetadata.reasonNamespace,
                static_cast<unsigned long long>(
                    abortMetadata.reasonCode));
        }
        compactReason += '\n';
        if (!compactError.empty()) {
            compactReason += "Error: ";
            compactReason += SanitizeCompactCrashText(
                compactError,
                LC32_GUEST_ERROR_IN_COMPACT_REASON_MAX);
            compactReason += '\n';
        }
        AppendCrashReportFormat(compactReason,
            "Registers: r0=%08x r1=%08x r2=%08x r3=%08x "
            "r4=%08x r5=%08x r6=%08x r7=%08x\n"
            "r8=%08x r9=%08x r10=%08x r11=%08x r12=%08x "
            "sp=%08x lr=%08x pc=%08x cpsr=%08x\n",
            registers[0], registers[1], registers[2], registers[3],
            registers[4], registers[5], registers[6], registers[7],
            registers[8], registers[9], registers[10], registers[11],
            registers[12], registers[13], registers[14], registers[15],
            cpsrValue);

        std::string compactFrames = "Call stack:";
        for (int index = 0; index < callStackLength; ++index) {
            std::string entry;
            AppendCrashReportFormat(entry, " %d=%08x", index,
                callStack[index].address);
            if (!callStack[index].imageName.empty()) {
                entry += '@';
                entry += SanitizeCompactCrashText(
                    GuestImageBasename(callStack[index].imageName), 40);
            }
            if (compactFrames.size() + entry.size() > 180) {
                compactFrames += " ...";
                break;
            }
            compactFrames += entry;
        }
        compactReason += compactFrames;
        compactReason += '\n';

        std::string compactImages = "Binary images:";
        std::unordered_set<std::string> emittedImageNames;
        const auto appendCompactImage = [&](
                const GuestImageSnapshot &image) {
            if (emittedImageNames.count(image.name) != 0) {
                return true;
            }
            std::string entry;
            const std::string imageName = SanitizeCompactCrashText(
                GuestImageBasename(image.name), 48);
            AppendCrashReportFormat(entry,
                " %08x-%08x=%s", image.start, image.end,
                imageName.c_str());
            if (compactImages.size() + entry.size() > 130) {
                return false;
            }
            emittedImageNames.insert(image.name);
            compactImages += entry;
            return true;
        };
        bool imageSpaceAvailable = true;
        if (!images.empty()) {
            imageSpaceAvailable = appendCompactImage(images.front());
        }
        for (int frameIndex = 0;
                frameIndex < callStackLength && imageSpaceAvailable;
                ++frameIndex) {
            const u32 address = callStack[frameIndex].address;
            for (const GuestImageSnapshot &image : images) {
                if (address >= image.start && address < image.end) {
                    imageSpaceAvailable = appendCompactImage(image);
                    break;
                }
            }
        }
        if (!imageSpaceAvailable) {
            compactImages += " ...";
        }
        compactReason += compactImages;

        dumpingBacktrace = false;
        ThrowGuestCrashExceptionPayload(
            abortMetadata, std::move(report), std::move(compactReason));
    }

    void CallSVC(u32 swi) override {
        int NR = cpu->Regs()[12];
        if (swi == 0 && cpu->Regs()[5] == POST_CALLBACK_SYSCALL_NUMBER && cpu->Regs()[7] == 0) { // postCallback
            int number = cpu->Regs()[4];
/*
            Svc svc = svcMemory.getSvc(number);
            if (svc != null) {
                svc.handlePostCallback(emulator);
                    return;
            }
            backend.emu_stop();
*/
            printf("svc number: %d\n", number);
            SetPendingGuestCrashMessage(
                "Unhandled post-callback SVC number %d", number);
            DumpCrashReport();
            return;
        }
        if (swi == 0 && cpu->Regs()[5] == PRE_CALLBACK_SYSCALL_NUMBER && cpu->Regs()[7] == 0) { // preCallback
            int number = cpu->Regs()[4];
/*
            Svc svc = svcMemory.getSvc(number);
            if (svc != null) {
                svc.handlePreCallback(emulator);
                return;
             }
            backend.emu_stop();
*/
            printf("Unhandled svc number: %d\n", number);
            SetPendingGuestCrashMessage(
                "Unhandled pre-callback SVC number %d", number);
            DumpCrashReport();
            return;
        }
        if (swi != DARWIN_SWI_SYSCALL) {
            if (swi == (cpsr->isThumb() ? 0xff : 0xffffff)) {
                printf("LC32: throw: PopContextException\n");
                SetPendingGuestCrashMessage(
                    "Unhandled PopContextException SVC 0x%x", swi);
                DumpCrashReport();
                return;
            }
            if (swi == (cpsr->isThumb() ? 0xff : 0xffffff) - 1) {
                printf("LC32: throw: ThreadContextSwitchException\n");
                SetPendingGuestCrashMessage(
                    "Unhandled ThreadContextSwitchException SVC 0x%x", swi);
                DumpCrashReport();
                return;
            }
            printf("Unhandled svc number: %d\n", swi);
            SetPendingGuestCrashMessage(
                "Unhandled non-Darwin SVC number %u (syscall r12=%d)",
                swi, NR);
            DumpCrashReport();
            return;
/*
            Svc svc = svcMemory.getSvc(swi);
            if (svc != null) {
                backend.reg_write(ArmConst.UC_ARM_REG_R0, (int) svc.handle(emulator));
                return;
            }
            backend.emu_stop();
            throw new IllegalStateException("svc number: " + swi + ", NR=" + NR);
*/
        }

#if TRACE_SVC
        printf("CallSVC(NR=%d)\n", NR);
#endif

        cpsr->setCarry(false);
/*
BE CAREFUL WHEN MOVING SYSCALL. Checklist:
- Declared max args of the category
- Arg contains 64bit value? (must not)
- Exclude pointer-involved (guest_*)
*/
        switch (NR) {
            // direct calls with 0-4 arguments, returns 32bit value
            case -91: // mk_timer_create
            case -29: // host_self_trap
            case -28: // task_self_trap
            case -26: // mach_reply_port
            case -21: // _kernelrpc_mach_port_insert_right_trap
            case -19: { // _kernelrpc_mach_port_mod_refs_trap
                const u32 result = syscallRetCarry(
                    NR, cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3]);
                cpu->Regs()[0] = result;
                cpsr->setCarry(false);
                if (result == KERN_SUCCESS &&
                        static_cast<int32_t>(cpu->Regs()[3]) < 0) {
                    OnGuestMachPortDeallocated(cpu->Regs()[1]);
                }
                break;
            }
            case SYS_getpid: // 20
            case SYS_getuid: // 24
            case SYS_geteuid: // 25
            case SYS_getppid: // 39
            case SYS_getegid: // 43
            case SYS_getgid: // 47
            case SYS_issetugid: // 327
                cpu->Regs()[0] = syscallRetCarry(NR, cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3]);
                cpsr->setCarry(false); // FIXME: mach_reply_port sets carry to true, idk why
                break;
            case -18: { // _kernelrpc_mach_port_deallocate_trap
                const mach_port_name_t targetPort = cpu->Regs()[1];
                const u64 result = syscallRetCarry(
                    (long)NR, cpu->Regs()[0], targetPort);
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                if (static_cast<u32>(result) == KERN_SUCCESS) {
                    OnGuestMachPortDeallocated(targetPort);
                }
            } break;
            // direct call returning a 64-bit value
            case -3: { // mach_absolute_time
                const u64 result = mach_absolute_time();
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                cpsr->setCarry(false);
            } break;
            // direct call with custom args
            case SYS___pthread_canceled:
                /*
                 * Guest pthread cancellation requests are not modeled yet.
                 * XNU accepts actions 1 and 2 (enable/disable) unconditionally;
                 * action 0 reports EINVAL when there is no pending enabled
                 * cancellation. Handle this at the guest ABI instead of
                 * mutating cancellation state on the emulator's host thread.
                 */
                if (cpu->Regs()[0] == 1 || cpu->Regs()[0] == 2) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(0, false);
                } else {
                    cpu->Regs()[0] =
                        return_with_carry_direct(EINVAL, true);
                }
                break;
            case SYS___semwait_signal:
            case SYS___semwait_signal_nocancel:
                if (cpu->Regs()[1] == 0 && cpu->Regs()[2] == 0 &&
                        GuestThreadYieldBeforeBlocking()) {
                    /*
                     * pthread_join uses an untimed wait without a paired
                     * signal semaphore. Do not block the sole cooperative
                     * JIT; libpthread retries after EINTR, by which time the
                     * terminating guest thread can signal the host semaphore.
                     */
                    cpu->Regs()[0] =
                        return_with_carry_direct(EINTR, true);
                } else {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = debugger_aware_host_wait(
                        [&] {
                            return syscallRetCarry(
                                NR, cpu->Regs()[0], cpu->Regs()[1],
                                cpu->Regs()[2], cpu->Regs()[3],
                                cpu->Regs()[4] |
                                    (static_cast<u64>(
                                        cpu->Regs()[5]) << 32),
                                cpu->Regs()[6]);
                        },
                        return_with_carry_direct(EINTR, true));
                }
                break;
            case SYS_fsync:
            case SYS_fsync_nocancel:
            case SYS_fdatasync:
                cpu->Regs()[0] = debugger_aware_host_wait(
                    [&] {
                        const int hostSyscall = NR == SYS_fdatasync
                            ? SYS_fdatasync
                            : (NativeGuestThreadsEnabled()
                                ? SYS_fsync : NR);
                        return syscallRetCarry(
                            hostSyscall,
                            cpu->Regs()[0],
                            0, 0, 0, 0, 0, 0);
                    },
                    return_with_carry_direct(EINTR, true));
                break;
            /* These BSD calls contain only scalar or native descriptor
             * arguments. Keep the carry produced by the host syscall so
             * fallible operations report errno through the guest ABI. */
            case SYS_umask:
            case SYS_getdtablesize:
            case SYS_getpgrp:
            case SYS_getpgid:
            case SYS_getsid:
            case SYS_getpriority:
            case SYS_fchown:
            case SYS_fchmod:
            case SYS_fchflags:
            case SYS_socket:
            case SYS_listen:
            case SYS_shutdown:
            case SYS_fpathconf:
                cpu->Regs()[0] = syscallRetCarry(
                    NR, cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], 0, 0, 0, 0);
                break;
            case SYS_flock: {
                const int operation = static_cast<int>(cpu->Regs()[1]);
                const bool mayBlock =
                    (operation & (LOCK_SH | LOCK_EX)) != 0 &&
                    (operation & LOCK_NB) == 0;
                if (mayBlock &&
                        GuestThreadYieldBeforeBlocking()) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(EINTR, true);
                    break;
                }
                const bool workqueueMayBlock =
                    mayBlock &&
                    NativeGuestWorkqueueIsCurrent();
                if (workqueueMayBlock) {
                    NativeGuestWorkqueueHostBlockEnter();
                }
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = debugger_aware_host_wait(
                        [&] {
                            return syscallRetCarry(
                                SYS_flock, cpu->Regs()[0], operation,
                                0, 0, 0, 0, 0);
                        },
                        return_with_carry_direct(EINTR, true));
                }
                if (workqueueMayBlock) {
                    NativeGuestWorkqueueHostBlockExit();
                }
                break;
            }
            case SYS_pipe: {
                /* Darwin returns the two descriptors in r0/r1; libsystem's
                 * ARM veneer copies them to the caller-provided int[2]. */
                int descriptors[2] = {-1, -1};
                if (::pipe(descriptors) == -1) {
                    const int error = errno;
                    for (int descriptor : descriptors) {
                        if (descriptor >= 0) {
                            (void)::close(descriptor);
                        }
                    }
                    cpu->Regs()[0] =
                        return_with_carry_direct(error, true);
                    cpu->Regs()[1] = 0;
                } else {
                    cpu->Regs()[0] =
                        static_cast<u32>(descriptors[0]);
                    cpu->Regs()[1] =
                        static_cast<u32>(descriptors[1]);
                    cpsr->setCarry(false);
                }
                break;
            }
            // the rest are indirect calls
            case -17: {
                const mach_port_name_t targetPort = cpu->Regs()[1];
                const kern_return_t kr = mach_port_destroy(
                    cpu->Regs()[0], targetPort);
                cpu->Regs()[0] = kr;
                if (kr == KERN_SUCCESS) {
                    OnGuestMachPortDestroyed(targetPort);
                }
                break;
            }
            case -20:
                cpu->Regs()[0] =
                    _kernelrpc_mach_port_move_member_trap(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case -27: { // thread_self_trap
                const mach_port_t syntheticPort =
                    GuestCurrentSyntheticThreadPort();
                if (MACH_PORT_VALID(syntheticPort)) {
                    const kern_return_t result = mach_port_mod_refs(
                        mach_task_self(), syntheticPort,
                        MACH_PORT_RIGHT_SEND, 1);
                    cpu->Regs()[0] = result == KERN_SUCCESS
                        ? syntheticPort
                        : MACH_PORT_NULL;
                } else {
                    cpu->Regs()[0] = syscallRetCarry(
                        NR, cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2], cpu->Regs()[3]);
                    cpsr->setCarry(false);
                }
                break;
            }
            case -22:
                cpu->Regs()[0] =
                    _kernelrpc_mach_port_insert_member_trap(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case -23:
                cpu->Regs()[0] =
                    _kernelrpc_mach_port_extract_member_trap(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case -25:
                cpu->Regs()[0] = _kernelrpc_mach_port_destruct_trap(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3] | (static_cast<uint64_t>(
                        cpu->Regs()[4]) << 32));
                break;
            case -33:
                cpu->Regs()[0] =
                    semaphore_signal_trap(cpu->Regs()[0]);
                break;
            case -36:
                if (GuestThreadCanYieldBeforeBlocking()) {
                    const kern_return_t probe =
                        semaphore_timedwait_trap(
                            cpu->Regs()[0], 0, 0);
                    if (probe == KERN_OPERATION_TIMED_OUT &&
                            GuestThreadYieldBeforeBlocking()) {
                        cpu->Regs()[0] = KERN_ABORTED;
                    } else {
                        cpu->Regs()[0] = probe;
                    }
                } else {
                    cpu->Regs()[0] = WaitForGuestSemaphore(cpu->Regs()[0]);
                }
                break;
            case -38:
                if (GuestThreadCanYieldBeforeBlocking()) {
                    const kern_return_t probe =
                        semaphore_timedwait_trap(
                            cpu->Regs()[0], 0, 0);
                    if (probe == KERN_OPERATION_TIMED_OUT &&
                            (cpu->Regs()[1] != 0 || cpu->Regs()[2] != 0) &&
                            GuestThreadYieldBeforeBlocking()) {
                        cpu->Regs()[0] = KERN_ABORTED;
                    } else {
                        cpu->Regs()[0] = probe;
                    }
                } else {
                    const mach_timespec_t timeout = {
                        cpu->Regs()[1],
                        static_cast<clock_res_t>(cpu->Regs()[2])};
                    cpu->Regs()[0] = WaitForGuestSemaphore(
                        cpu->Regs()[0], &timeout);
                }
                break;
            case -41:
                cpu->Regs()[0] = _kernelrpc_mach_port_guard_trap(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2] | (static_cast<uint64_t>(
                        cpu->Regs()[3]) << 32),
                    cpu->Regs()[4]);
                break;
            case -43:
                cpu->Regs()[0] = guest_mach_generate_activity_id(
                    cpu->Regs()[0], static_cast<int>(cpu->Regs()[1]),
                    cpu->Regs()[2]);
                break;
            case -59: // swtch_pri
            case -60: // swtch
                /*
                 * These are scheduler hints used by libpthread's spin paths.
                 * Apply adaptive backoff to avoid 100% CPU busy loops while
                 * still providing a cooperative rotation point.
                 */
                LC32::GuestYieldBackoff();
                cpu->Regs()[0] = 0;
                GuestThreadRequestRotation();
                break;
            case -61:
                /*
                 * The host emulator thread is not the logical guest thread.
                 * Treat thread_switch as a cooperative scheduling point.
                 */
                cpu->Regs()[0] = KERN_SUCCESS;
                GuestThreadRequestRotation();
                break;
            case -89:
                cpu->Regs()[0] = guest_mach_timebase_info(cpu->Regs()[0]);
                break;
            case -92:
                cpu->Regs()[0] = mk_timer_destroy(cpu->Regs()[0]);
                break;
            case -93:
                cpu->Regs()[0] = mk_timer_arm(
                    cpu->Regs()[0],
                    cpu->Regs()[1] | (static_cast<uint64_t>(
                        cpu->Regs()[2]) << 32));
                break;
            case -94:
                cpu->Regs()[0] = guest_mk_timer_cancel(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case -70:
                cpu->Regs()[0] = guest_host_create_mach_voucher_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3]);
                break;
            case -72:
                cpu->Regs()[0] =
                    guest_mach_voucher_extract_attr_recipe_trap(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                        cpu->Regs()[3]);
                break;
            case -31:
                cpu->Regs()[0] = guest_mach_msg_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5], cpu->Regs()[6]);
                break;
            case -24:
                cpu->Regs()[0] = guest__kernelrpc_mach_port_construct_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2] | ((u64)cpu->Regs()[3] << 32), cpu->Regs()[4]);
                break;
            case -16: // _kernelrpc_mach_port_allocate_trap
                cpu->Regs()[0] = guest__kernelrpc_mach_port_allocate_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case -15:
                // NOTE: skip r7 since it's frame pointer
                cpu->Regs()[0] = guest__kernelrpc_mach_vm_map_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2] | ((u64)cpu->Regs()[3] << 32), cpu->Regs()[4] | ((u64)cpu->Regs()[5] << 32), cpu->Regs()[6], cpu->Regs()[8]);
                break;
            case -14: // _kernelrpc_mach_vm_protect_trap (ARM32: wllww)
                cpu->Regs()[0] = guest__kernelrpc_mach_vm_protect_trap(
                    cpu->Regs()[0], cpu->Regs()[1] | ((u64)cpu->Regs()[2] << 32),
                    cpu->Regs()[3] | ((u64)cpu->Regs()[4] << 32),
                    cpu->Regs()[5], cpu->Regs()[6]);
                break;
            case -12:
                cpu->Regs()[0] = guest__kernelrpc_mach_vm_deallocate_trap(cpu->Regs()[0], cpu->Regs()[1] | ((u64)cpu->Regs()[2] << 32), cpu->Regs()[3] | ((u64)cpu->Regs()[4] << 32));
                break;
            case -11: // _kernelrpc_mach_vm_purgable_control_trap
                cpu->Regs()[0] =
                    guest__kernelrpc_mach_vm_purgable_control_trap(
                        cpu->Regs()[0],
                        cpu->Regs()[1] |
                            (static_cast<u64>(cpu->Regs()[2]) << 32),
                        static_cast<vm_purgable_t>(cpu->Regs()[3]),
                        cpu->Regs()[4]);
                break;
            case -10:
                cpu->Regs()[0] = guest__kernelrpc_mach_vm_allocate_trap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2] | ((u64)cpu->Regs()[3] << 32), cpu->Regs()[4]);
                break;
            case SYS_syscall: {
                /* The ARMv7 indirect-syscall veneer leaves the requested
                 * number in r0 and its first six argument words in r1-r6.
                 * XNU treats the saved r12 == 0 as a one-register argument
                 * offset; a seventh word comes from the veneer stack at
                 * sp+28.  Repack that state to the direct layout consumed by
                 * the handlers below. */
                const u32 target = static_cast<uint16_t>(cpu->Regs()[0]);
                if (target == SYS_syscall ||
                        target > SYS_abort_with_payload) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(ENOSYS, true);
                    break;
                }

                size_t spilledWords = 0;
                switch (target) {
                    case SYS___semwait_signal:
                    case SYS___semwait_signal_nocancel:
                    case SYS_mmap:
                    case SYS_proc_info:
                    case SYS_bsdthread_register:
                    case SYS_guarded_open_dprotected_np:
                    case SYS_kevent64:
                        spilledWords = 1;
                        break;
                    case SYS_kevent_qos:
                    case SYS_abort_with_payload:
                        spilledWords = 2;
                        break;
                    default:
                        break;
                }

                const u32 originalStack = cpu->Regs()[Reg::SP];
                std::array<u32, 2> spilled{};
                if (spilledWords != 0 &&
                        !read_guest_memory_with_permissions(
                            static_cast<u64>(originalStack) + 28,
                            spilled.data(),
                            spilledWords * sizeof(spilled[0]),
                            PROT_READ)) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(EFAULT, true);
                    break;
                }

                for (size_t index = 0; index < 6; ++index) {
                    cpu->Regs()[index] = cpu->Regs()[index + 1];
                }
                if (spilledWords != 0) {
                    cpu->Regs()[6] = spilled[0];
                }
                cpu->Regs()[12] = target;
                const u32 directStack = originalStack + sizeof(u32);
                cpu->Regs()[Reg::SP] = directStack;
                CallSVC(DARWIN_SWI_SYSCALL);
                if (cpu->Regs()[Reg::SP] == directStack) {
                    cpu->Regs()[Reg::SP] = originalStack;
                }
                /* The nested dispatch already performed syscall-boundary
                 * scheduling and any pending context-transition halt. */
                return;
            }
            case SYS_exit: // 1
                printf("Guest exited with code %d\n", cpu->Regs()[0]);
                guestProcessExitCode.store(
                    static_cast<int>(
                        cpu->Regs()[0] & 0xff),
                    std::memory_order_release);
                guestProcessExitRequested.store(
                    true, std::memory_order_release);
                StopGuestCallbackExecutor();
                HaltAllGuestJits(LC32HaltReasonExit);
                InterruptDebuggerMachCalls();
                NotifyNativeDebuggerWaiters();
                NotifyNativeDebuggerCoordinator();
                break;
            case SYS_read: // 3
            case SYS_read_nocancel: // 396
                /*
                 * Native guest pthreads need an interruptible host call so
                 * debugger all-stop and process teardown can abort a blocked
                 * read. Cooperative mode retains the historical nocancel
                 * behavior.
                 */
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = guest_read(
                        NativeGuestThreadsEnabled()
                            ? SYS_read
                            : SYS_read_nocancel,
                        cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2]);
                }
                break;
            case SYS_write: // 4
            case SYS_write_nocancel:
                cpu->Regs()[0] = guest_write(
                    NativeGuestThreadsEnabled()
                        ? SYS_write
                        : NR,
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2]);
                break;
            case SYS_open: // 5
            case SYS_open_nocancel:
                cpu->Regs()[0] = guest_open(
                    NativeGuestThreadsEnabled()
                        ? SYS_open
                        : SYS_open_nocancel,
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2]);
                break;
            case SYS_open_dprotected_np: // 216
                cpu->Regs()[0] = guest_open_dprotected_np(
                    cpu->Regs()[0],
                    static_cast<int>(cpu->Regs()[1]),
                    static_cast<int>(cpu->Regs()[2]),
                    static_cast<int>(cpu->Regs()[3]),
                    static_cast<int>(cpu->Regs()[4]));
                break;
            case SYS_guarded_open_np: // 442
                cpu->Regs()[0] = guest_guarded_open_np(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    static_cast<int>(cpu->Regs()[3]),
                    static_cast<int>(cpu->Regs()[4]));
                break;
            case SYS_guarded_open_dprotected_np: // 484
                cpu->Regs()[0] = guest_guarded_open_dprotected_np(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    static_cast<int>(cpu->Regs()[3]),
                    static_cast<int>(cpu->Regs()[4]),
                    static_cast<int>(cpu->Regs()[5]),
                    static_cast<int>(cpu->Regs()[6]));
                break;
            case SYS_guarded_close_np: // 441
                cpu->Regs()[0] = guest_guarded_close_np(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1]);
                break;
            case SYS_guarded_kqueue_np: // 443
                cpu->Regs()[0] = guest_guarded_kqueue_np(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_openat: // 463
            case SYS_openat_nocancel: // 464
                cpu->Regs()[0] = guest_openat(
                    NativeGuestThreadsEnabled()
                        ? SYS_open : SYS_open_nocancel,
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1],
                    static_cast<int>(cpu->Regs()[2]),
                    static_cast<int>(cpu->Regs()[3]));
                break;
            case SYS_renameat: // 465
                cpu->Regs()[0] = guest_renameat(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    static_cast<int>(cpu->Regs()[2]), cpu->Regs()[3]);
                break;
            case SYS_faccessat: // 466
                cpu->Regs()[0] = guest_faccessat(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    static_cast<int>(cpu->Regs()[2]),
                    static_cast<int>(cpu->Regs()[3]));
                break;
            case SYS_fchmodat: // 467
                cpu->Regs()[0] = guest_fchmodat(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    static_cast<mode_t>(cpu->Regs()[2]),
                    static_cast<int>(cpu->Regs()[3]));
                break;
            case SYS_fchownat: // 468
                cpu->Regs()[0] = guest_fchownat(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    static_cast<uid_t>(cpu->Regs()[2]),
                    static_cast<gid_t>(cpu->Regs()[3]),
                    static_cast<int>(cpu->Regs()[4]));
                break;
            case SYS_fstatat: // 469
                cpu->Regs()[0] = guest_fstatat(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], static_cast<int>(cpu->Regs()[3]));
                break;
            case SYS_fstatat64: // 470
                cpu->Regs()[0] = guest_fstatat64(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], static_cast<int>(cpu->Regs()[3]));
                break;
            case SYS_linkat: // 471
                cpu->Regs()[0] = guest_linkat(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    static_cast<int>(cpu->Regs()[2]), cpu->Regs()[3],
                    static_cast<int>(cpu->Regs()[4]));
                break;
            case SYS_unlinkat: // 472
                cpu->Regs()[0] = guest_unlinkat(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    static_cast<int>(cpu->Regs()[2]));
                break;
            case SYS_readlinkat: // 473
                cpu->Regs()[0] = static_cast<u32>(guest_readlinkat(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3]));
                break;
            case SYS_symlinkat: // 474
                cpu->Regs()[0] = guest_symlinkat(
                    cpu->Regs()[0], static_cast<int>(cpu->Regs()[1]),
                    cpu->Regs()[2]);
                break;
            case SYS_mkdirat: // 475
                cpu->Regs()[0] = guest_mkdirat(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    static_cast<mode_t>(cpu->Regs()[2]));
                break;
            case SYS_close: // 6
            case SYS_close_nocancel: // 399
                cpu->Regs()[0] = guest_close(
                    NR, static_cast<int>(cpu->Regs()[0]));
                break;
            case SYS_link:
                cpu->Regs()[0] = guest_link(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_chdir:
                cpu->Regs()[0] = guest_chdir(cpu->Regs()[0]);
                break;
            case SYS_fchdir:
                cpu->Regs()[0] = guest_fchdir(
                    static_cast<int>(cpu->Regs()[0]));
                break;
            case SYS_dup: // 41
                cpu->Regs()[0] = guest_dup(
                    static_cast<int>(cpu->Regs()[0]));
                break;
            case SYS_dup2: // 90
                cpu->Regs()[0] = guest_dup2(
                    static_cast<int>(cpu->Regs()[0]),
                    static_cast<int>(cpu->Regs()[1]));
                break;
            case SYS_unlink: // 10
                cpu->Regs()[0] = guest_unlink(cpu->Regs()[0]);
                break;
            case SYS_chmod: // 15
                cpu->Regs()[0] = guest_chmod(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_chown: // 16
                cpu->Regs()[0] = guest_chown(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_recvfrom: // 29
            case SYS_recvfrom_nocancel: // 403
                /*
                 * Match guest_read: native pthreads use the cancellable
                 * syscall so debugger all-stop can abort a blocked receive;
                 * cooperative mode retains the nocancel entry point.
                 */
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = static_cast<u32>(guest_recvfrom(
                        NativeGuestThreadsEnabled()
                            ? SYS_recvfrom
                            : SYS_recvfrom_nocancel,
                        static_cast<int>(cpu->Regs()[0]),
                        cpu->Regs()[1], cpu->Regs()[2],
                        static_cast<int>(cpu->Regs()[3]),
                        cpu->Regs()[4], cpu->Regs()[5]));
                }
                break;
            case SYS_getsockname: // 32
                cpu->Regs()[0] = guest_getsockname(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_getpeername:
                cpu->Regs()[0] = guest_getpeername(
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_accept:
            case SYS_accept_nocancel:
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = guest_accept(
                        NR, static_cast<int>(cpu->Regs()[0]),
                        cpu->Regs()[1], cpu->Regs()[2]);
                }
                break;
            case SYS_access:
                cpu->Regs()[0] = guest_access(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_chflags:
                cpu->Regs()[0] = guest_chflags(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_sigaction:
                cpu->Regs()[0] = guest_sigaction(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_sigreturn: {
                const u32 ucontextAddr = cpu->Regs()[0];
                GuestUcontext32 uc = {};
                if (ucontextAddr == 0 || !read_guest_memory_with_permissions(
                        ucontextAddr, &uc, sizeof(uc), PROT_READ) ||
                        uc.uc_mcontext == 0 ||
                        uc.uc_mcsize < offsetof(GuestMcontext32, fs)) {
                    cpu->Regs()[0] = return_with_carry_direct(EINVAL, true);
                    break;
                }
                GuestMcontext32 mc = {};
                const size_t readSize = std::min<size_t>(
                    uc.uc_mcsize, sizeof(GuestMcontext32));
                if (!read_guest_memory_with_permissions(
                        uc.uc_mcontext, &mc, readSize, PROT_READ)) {
                    cpu->Regs()[0] = return_with_carry_direct(EFAULT, true);
                    break;
                }
                for (int i = 0; i < 13; ++i) {
                    cpu->Regs()[i] = mc.ss.__r[i];
                }
                cpu->Regs()[Reg::SP] = mc.ss.__sp;
                cpu->Regs()[Reg::LR] = mc.ss.__lr;
                cpu->Regs()[Reg::PC] = mc.ss.__pc;
                // Keep user-mode privilege bits (USR mode 0x10).
                cpu->SetCpsr((mc.ss.__cpsr & ~0x1Fu) | 0x10u);
                if (readSize >= sizeof(GuestMcontext32)) {
                    auto &ext = cpu->ExtRegs();
                    for (int i = 0; i < 64; ++i) {
                        ext[i] = mc.fs.__r[i];
                    }
                    cpu->SetFpscr(mc.fs.__fpscr);
                }
                GuestSetSignalMask(uc.uc_sigmask);
                if (uc.uc_onstack != 0) {
                    GuestSetAltstack(
                        uc.uc_stack.ss_sp,
                        uc.uc_stack.ss_size,
                        uc.uc_stack.ss_flags & ~SS_ONSTACK);
                }
                return;
            }
            case SYS_sigprocmask:
                cpu->Regs()[0] = guest_sigprocmask(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_sigaltstack: // 53
                cpu->Regs()[0] = GuestSigaltstack(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_ioctl:
                cpu->Regs()[0] = guest_ioctl(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_readlink:
                cpu->Regs()[0] = static_cast<u32>(guest_readlink(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]));
                break;
            case SYS_symlink:
                cpu->Regs()[0] = guest_symlink(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_munmap:
                cpu->Regs()[0] = guest_munmap(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_mprotect:
                cpu->Regs()[0] = guest_mprotect(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_madvise:
                cpu->Regs()[0] = 0;
                break;
            case SYS_msync: // 65
            case SYS_msync_nocancel: // 405
                cpu->Regs()[0] = guest_msync(
                    cpu->Regs()[0], cpu->Regs()[1],
                    static_cast<int>(cpu->Regs()[2]));
                break;
            case SYS_getrusage: // 117
                cpu->Regs()[0] = guest_getrusage(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1]);
                break;
            case SYS_fcntl:
            case SYS_fcntl_nocancel:
                cpu->Regs()[0] = guest_fcntl(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_aio_return:
                cpu->Regs()[0] = guest_aio_return(cpu->Regs()[0]);
                break;
            case SYS_aio_error:
                cpu->Regs()[0] = guest_aio_error(cpu->Regs()[0]);
                break;
            case SYS_aio_read:
                cpu->Regs()[0] = guest_aio_read(cpu->Regs()[0]);
                break;
            case SYS_aio_write: // 319
                cpu->Regs()[0] = guest_aio_write(cpu->Regs()[0]);
                break;
            case SYS_aio_suspend: // 315
                cpu->Regs()[0] = guest_aio_suspend(
                    cpu->Regs()[0], static_cast<int>(cpu->Regs()[1]),
                    cpu->Regs()[2]);
                break;
            case SYS_aio_cancel: // 316
                cpu->Regs()[0] = guest_aio_cancel(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1]);
                break;
            case SYS_connect: // 98
            case SYS_connect_nocancel: // 409
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = guest_connect(
                        NR, static_cast<int>(cpu->Regs()[0]),
                        cpu->Regs()[1], cpu->Regs()[2]);
                }
                break;
            case SYS_select: // 93
            case SYS_select_nocancel: // 407
                /* The armv7 wrapper places timeval * in r4. */
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = guest_select(
                        NR, static_cast<int>(cpu->Regs()[0]),
                        cpu->Regs()[1], cpu->Regs()[2],
                        cpu->Regs()[3], cpu->Regs()[4]);
                }
                break;
            case SYS_bind: // 104
                cpu->Regs()[0] = guest_bind(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_setsockopt: // 105
                /*
                 * The armv7 libsystem_kernel wrapper moves the fifth
                 * stack argument (optlen) into r4 before entering XNU.
                 */
                cpu->Regs()[0] = guest_setsockopt(
                    static_cast<int>(cpu->Regs()[0]),
                    static_cast<int>(cpu->Regs()[1]),
                    static_cast<int>(cpu->Regs()[2]),
                    cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_getsockopt: // 118
                /*
                 * The fifth argument is a guest socklen_t pointer which the
                 * armv7 wrapper has moved from its caller's stack into r4.
                 */
                cpu->Regs()[0] = guest_getsockopt(
                    static_cast<int>(cpu->Regs()[0]),
                    static_cast<int>(cpu->Regs()[1]),
                    static_cast<int>(cpu->Regs()[2]),
                    cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_gettimeofday:
                cpu->Regs()[0] = guest_gettimeofday(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_getgroups:
                cpu->Regs()[0] = guest_getgroups(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1]);
                break;
            case SYS_getlogin:
                cpu->Regs()[0] = guest_getlogin(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_readv:
            case SYS_readv_nocancel:
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = static_cast<u32>(guest_readv(
                        NativeGuestThreadsEnabled()
                            ? SYS_readv : NR,
                        static_cast<int>(cpu->Regs()[0]),
                        cpu->Regs()[1], static_cast<int>(cpu->Regs()[2])));
                }
                break;
            case SYS_writev:
            case SYS_writev_nocancel:
                cpu->Regs()[0] = guest_writev(
                    NativeGuestThreadsEnabled()
                        ? SYS_writev
                        : NR,
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2]);
                break;
            case SYS_rename:
                cpu->Regs()[0] = guest_rename(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_mkfifo:
                cpu->Regs()[0] = guest_mkfifo(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_sendto: // 133
            case SYS_sendto_nocancel: // 413
                /* The armv7 wrapper places destination/length in r4/r5. */
                cpu->Regs()[0] = static_cast<u32>(guest_sendto(
                    NR, static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2],
                    static_cast<int>(cpu->Regs()[3]),
                    cpu->Regs()[4], cpu->Regs()[5]));
                break;
            case SYS_socketpair: // 135
                cpu->Regs()[0] = guest_socketpair(
                    static_cast<int>(cpu->Regs()[0]),
                    static_cast<int>(cpu->Regs()[1]),
                    static_cast<int>(cpu->Regs()[2]),
                    cpu->Regs()[3]);
                break;
            case SYS_sendmsg: // 28
            case SYS_sendmsg_nocancel: // 402
                cpu->Regs()[0] = static_cast<u32>(guest_sendmsg(
                    NR, static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1],
                    static_cast<int>(cpu->Regs()[2])));
                break;
            case SYS_recvmsg: // 27
            case SYS_recvmsg_nocancel: // 401
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = static_cast<u32>(guest_recvmsg(
                        NativeGuestThreadsEnabled()
                            ? SYS_recvmsg : SYS_recvmsg_nocancel,
                        static_cast<int>(cpu->Regs()[0]),
                        cpu->Regs()[1],
                        static_cast<int>(cpu->Regs()[2])));
                }
                break;
            case SYS_mkdir: // 136
                cpu->Regs()[0] = guest_mkdir(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_rmdir:
                cpu->Regs()[0] = guest_rmdir(cpu->Regs()[0]);
                break;
            case SYS_utimes:
                cpu->Regs()[0] = guest_utimes(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_futimes:
                cpu->Regs()[0] = guest_futimes(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1]);
                break;
            case SYS_setxattr: // 236
                /* libsystem_kernel's ARM wrapper moves arguments five and
                 * six (position and options) from the caller stack into
                 * r4/r5 before issuing the SVC. */
                cpu->Regs()[0] = guest_setxattr(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    cpu->Regs()[4], cpu->Regs()[5]);
                break;
            case SYS_getxattr:
                cpu->Regs()[0] = static_cast<u32>(guest_getxattr(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    cpu->Regs()[4], cpu->Regs()[5]));
                break;
            case SYS_fgetxattr:
                cpu->Regs()[0] = static_cast<u32>(guest_fgetxattr(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    cpu->Regs()[4], cpu->Regs()[5]));
                break;
            case SYS_fsetxattr:
                cpu->Regs()[0] = guest_fsetxattr(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    cpu->Regs()[4], cpu->Regs()[5]);
                break;
            case SYS_removexattr:
                cpu->Regs()[0] = guest_removexattr(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_fremovexattr:
                cpu->Regs()[0] = guest_fremovexattr(
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_listxattr:
                cpu->Regs()[0] = static_cast<u32>(guest_listxattr(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3]));
                break;
            case SYS_flistxattr:
                cpu->Regs()[0] = static_cast<u32>(guest_flistxattr(
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3]));
                break;
            case SYS_pread:
            case SYS_pread_nocancel:
                cpu->Regs()[0] = guest_pread(
                    NativeGuestThreadsEnabled()
                        ? SYS_pread
                        : NR,
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2],
                    cpu->Regs()[3] |
                        (static_cast<u64>(
                            cpu->Regs()[4]) << 32));
                break;
            case SYS_pwrite:
            case SYS_pwrite_nocancel:
                cpu->Regs()[0] = static_cast<u32>(guest_pwrite(
                    NativeGuestThreadsEnabled()
                        ? SYS_pwrite : NR,
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2],
                    static_cast<off_t>(
                        static_cast<u64>(cpu->Regs()[3]) |
                        (static_cast<u64>(cpu->Regs()[4]) << 32))));
                break;
            case SYS_csops:
                cpu->Regs()[0] = guest_csops(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3]);
                break;
            case SYS_csops_audittoken:
                cpu->Regs()[0] = guest_csops_audittoken(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_getrlimit:
                cpu->Regs()[0] = guest_getrlimit(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_mmap:
                cpu->Regs()[0] = guest_mmap(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5] | ((u64)cpu->Regs()[6] << 32));
                break;
            case SYS_lseek: { // 199
                /*
                 * Darwin's armv7 syscall ABI packs off_t into r1:r2 without
                 * an AAPCS alignment hole.  Use the typed host API so the
                 * combined value is passed as one arm64 off_t argument.
                 */
                const u64 offsetBits =
                    static_cast<u64>(cpu->Regs()[1]) |
                    (static_cast<u64>(cpu->Regs()[2]) << 32);
                const off_t result = ::lseek(
                    static_cast<int>(cpu->Regs()[0]),
                    static_cast<off_t>(offsetBits),
                    static_cast<int>(cpu->Regs()[3]));
                if (result == static_cast<off_t>(-1)) {
                    const int error = errno;
                    cpu->Regs()[0] =
                        return_with_carry_direct(error, true);
                    cpu->Regs()[1] = 0;
                } else {
                    const u64 resultBits = static_cast<u64>(result);
                    cpu->Regs()[0] = static_cast<u32>(resultBits);
                    cpu->Regs()[1] = static_cast<u32>(resultBits >> 32);
                    cpsr->setCarry(false);
                }
                break;
            }
            case SYS_pathconf:
                cpu->Regs()[0] = guest_pathconf(
                    cpu->Regs()[0], static_cast<int>(cpu->Regs()[1]));
                break;
            case SYS_truncate:
                cpu->Regs()[0] = guest_truncate(
                    cpu->Regs()[0], static_cast<off_t>(
                        static_cast<u64>(cpu->Regs()[1]) |
                        (static_cast<u64>(cpu->Regs()[2]) << 32)));
                break;
            case SYS_ftruncate:
                cpu->Regs()[0] = syscallRetCarry(
                    SYS_ftruncate, cpu->Regs()[0],
                    static_cast<off_t>(
                        static_cast<u64>(cpu->Regs()[1]) |
                        (static_cast<u64>(cpu->Regs()[2]) << 32)),
                    0, 0, 0, 0, 0);
                break;
            case SYS_sysctl:
                cpu->Regs()[0] = guest___sysctl(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5]);
                break;
            case SYS_getattrlist:
                cpu->Regs()[0] = guest_getattrlist(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_fgetattrlist: // 228
                cpu->Regs()[0] = guest_fgetattrlist(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_setattrlist: // 221
                cpu->Regs()[0] = guest_setattrlist(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_fsetattrlist: // 229
                cpu->Regs()[0] = guest_fsetattrlist(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_exchangedata: // 223
                cpu->Regs()[0] = guest_exchangedata(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_sem_open: // 268
                cpu->Regs()[0] = guest_sem_open(
                    cpu->Regs()[0], static_cast<int>(cpu->Regs()[1]),
                    static_cast<int>(cpu->Regs()[2]), cpu->Regs()[3]);
                break;
            case SYS_sem_close: // 269
                cpu->Regs()[0] = guest_sem_close(cpu->Regs()[0]);
                break;
            case SYS_sem_unlink: // 270
                cpu->Regs()[0] = guest_sem_unlink(cpu->Regs()[0]);
                break;
            case SYS_sem_wait: // 271
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = guest_sem_wait(cpu->Regs()[0], false);
                }
                break;
            case SYS_sem_wait_nocancel: // 420
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = guest_sem_wait(cpu->Regs()[0], true);
                }
                break;
            case SYS_sem_trywait: // 272
                cpu->Regs()[0] = guest_sem_trywait(cpu->Regs()[0]);
                break;
            case SYS_sem_post: // 273
                cpu->Regs()[0] = guest_sem_post(cpu->Regs()[0]);
                break;
            case SYS_mlock: // 203
                cpu->Regs()[0] = guest_mlock(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_munlock: // 204
                cpu->Regs()[0] = guest_munlock(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_mincore: // 78
                cpu->Regs()[0] = guest_mincore(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_setitimer: // 83
                cpu->Regs()[0] = guest_setitimer(
                    static_cast<int>(cpu->Regs()[0]),
                    cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_getitimer: // 86
                cpu->Regs()[0] = guest_getitimer(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1]);
                break;
            case SYS_kdebug_trace64: // 178
            case SYS_kdebug_trace: // 180
                cpu->Regs()[0] = return_with_carry_direct(0, false);
                break;
            case SYS_shm_open:
                cpu->Regs()[0] = guest_shm_open(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_shm_unlink:
                cpu->Regs()[0] = guest_shm_unlink(cpu->Regs()[0]);
                break;
            case SYS_poll:
            case SYS_poll_nocancel:
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = guest_poll(
                        NR, cpu->Regs()[0], cpu->Regs()[1],
                        static_cast<int>(cpu->Regs()[2]));
                }
                break;
            case SYS_sysctlbyname:
                cpu->Regs()[0] = guest___sysctlbyname(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5]);
                break;
            case SYS_gettid:
                cpu->Regs()[0] = guest_pthread_getugid_np(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_shared_region_check_np:
                cpu->Regs()[0] = return_with_carry_direct(EINVAL, true);
                break;
            case SYS_psynch_rw_upgrade:
            case SYS_psynch_rw_rdlock:
            case SYS_psynch_rw_wrlock: {
                const bool tracePsynchRw =
                    getenv("LC32_TRACE_PSYNCH_RW") != nullptr;
                if(tracePsynchRw) {
                    fprintf(stderr,
                        "LC32: psynch_rw enter tid=%llu nr=%d "
                        "r0=%08x r1=%08x r2=%08x r3=%08x "
                        "r4=%08x r5=%08x r6=%08x\n",
                        CurrentGuestThreadId(), NR,
                        cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2], cpu->Regs()[3],
                        cpu->Regs()[4], cpu->Regs()[5],
                        cpu->Regs()[6]);
                    fflush(stderr);
                }
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] =
                        GuestPsynchRwWait(
                            cpu->Regs()[0], cpu->Regs()[1],
                            cpu->Regs()[3], NR != SYS_psynch_rw_rdlock);
                }
                if(tracePsynchRw) {
                    fprintf(stderr,
                        "LC32: psynch_rw return tid=%llu nr=%d "
                        "result=%08x carry=%u\n",
                        CurrentGuestThreadId(), NR,
                        cpu->Regs()[0], cpsr->hasCarry());
                    fflush(stderr);
                }
                break;
            }
            case SYS_psynch_mutexwait:
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = GuestPsynchMutexWait(
                        cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2], cpu->Regs()[5]);
                }
                break;
            case SYS_psynch_mutexdrop:
                cpu->Regs()[0] = GuestPsynchMutexDrop(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[5]);
                break;
            case SYS_psynch_cvbroad:
                cpu->Regs()[0] = GuestPsynchConditionSignal(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    MACH_PORT_NULL, true);
                break;
            case SYS_psynch_cvsignal:
                cpu->Regs()[0] = GuestPsynchConditionSignal(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3],
                    static_cast<mach_port_t>(cpu->Regs()[4]),
                    false);
                break;
            case SYS_psynch_cvwait: {
                /* The ARMv7 veneer saves r4-r6/r8, then loads the mutex and
                 * both mugen words into r4-r6. Flags stay at sp+28, followed
                 * by relative timeout seconds at sp+32 and nsec at sp+40. */
                const u32 stack = cpu->Regs()[Reg::SP];
                const u64 timeoutSecondsBits =
                    static_cast<u64>(MemoryRead32(
                        stack + 32, false)) |
                    (static_cast<u64>(MemoryRead32(
                        stack + 36, false)) << 32);
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = GuestPsynchConditionWait(
                        cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2], cpu->Regs()[4],
                        cpu->Regs()[5], cpu->Regs()[6],
                        MemoryRead32(stack + 28, false),
                        static_cast<int64_t>(timeoutSecondsBits),
                        MemoryRead32(stack + 40, false));
                }
                break;
            }
            case SYS_psynch_rw_unlock:
            case SYS_psynch_rw_unlock2: {
                const bool tracePsynchRw =
                    getenv("LC32_TRACE_PSYNCH_RW") != nullptr;
                if(tracePsynchRw) {
                    fprintf(stderr,
                        "LC32: psynch_rw enter tid=%llu nr=%d "
                        "r0=%08x r1=%08x r2=%08x r3=%08x "
                        "r4=%08x r5=%08x r6=%08x\n",
                        CurrentGuestThreadId(), NR,
                        cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2], cpu->Regs()[3],
                        cpu->Regs()[4], cpu->Regs()[5],
                        cpu->Regs()[6]);
                    fflush(stderr);
                }
                cpu->Regs()[0] =
                    GuestPsynchRwUnlock(
                        cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2], cpu->Regs()[3]);
                if(tracePsynchRw) {
                    fprintf(stderr,
                        "LC32: psynch_rw return tid=%llu nr=%d "
                        "result=%08x carry=%u\n",
                        CurrentGuestThreadId(), NR,
                        cpu->Regs()[0], cpsr->hasCarry());
                    fflush(stderr);
                }
                break;
            }
            case SYS_psynch_cvclrprepost:
                cpu->Regs()[0] =
                    return_with_carry_direct(0, false);
                break;
            case SYS___pthread_kill: {
                const mach_port_t targetPort = cpu->Regs()[0];
                const u32 sig = cpu->Regs()[1];
                if (!IsGuestThreadPortAlive(targetPort)) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(ESRCH, true);
                } else if (sig == 0) {
                    // Signal zero only probes whether the target thread exists.
                    cpu->Regs()[0] = 0;
                } else if (sig >= NSIG) {
                    printf("pthread_kill called with signal %u\n", sig);
                    cpu->Regs()[0] =
                        return_with_carry_direct(EINVAL, true);
                } else {
                    struct __sigaction_32 act = {};
                    const bool hasAct =
                        GuestGetSigaction(static_cast<int>(sig), &act);
                    const bool isIgnored = hasAct && act._sa_handler == 1u;
                    const bool hasHandler = hasAct && act._sa_handler > 1u;
                    const bool isDefaultIgnore =
                        sig == SIGCHLD || sig == SIGURG || sig == SIGCONT ||
                        sig == SIGWINCH || sig == SIGINFO || sig == SIGIO;
                    if (isIgnored || (!hasHandler &&
                            (isDefaultIgnore || IsBenignGuestThreadSignal(sig)))) {
                        LogBenignGuestSignalOnce("pthread_kill", sig);
                        cpu->Regs()[0] =
                            return_with_carry_direct(0, false);
                    } else if (hasHandler && IsCurrentGuestThreadPort(targetPort)) {
                        cpu->Regs()[0] =
                            return_with_carry_direct(0, false);
                        if (TryDeliverGuestSignal(static_cast<int>(sig), 0, 0)) {
                            RedirectGuestFaultControlFlow();
                            return;
                        }
                        if (!IsBenignGuestThreadSignal(sig)) {
                            DumpCrashReport(static_cast<int>(sig));
                            return;
                        }
                    } else if (hasHandler && sig != SIGKILL && sig != SIGSTOP &&
                            sig != SIGSEGV && sig != SIGBUS && sig != SIGILL &&
                            sig != SIGABRT && sig != SIGFPE && sig != SIGTRAP) {
                        // Record pending signal bit, wake blocked host waits,
                        // and halt the target JIT so delivery runs at its loop
                        // boundary (e.g., Mono Thread.Abort / Boehm GC suspend).
                        const gdb_thread_id_t targetTid =
                            FindGuestThreadIdByPort(targetPort);
                        if (targetTid != 0) {
                            GuestThreadQueuePendingSignal(
                                targetTid, static_cast<int>(sig));
                            InterruptNativeThreadStateHostCalls(
                                targetTid, /*threadStatePause=*/false);
                            HaltGuestThreadJit(
                                targetTid, LC32HaltReasonWorkqueue);
                        } else {
                            InterruptDebuggerMachCalls();
                        }
                        cpu->Regs()[0] =
                            return_with_carry_direct(0, false);
                    } else if (IsBenignGuestThreadSignal(sig)) {
                        LogBenignGuestSignalOnce("pthread_kill", sig);
                        cpu->Regs()[0] =
                            return_with_carry_direct(0, false);
                    } else {
                        printf("pthread_kill called with signal %u\n", sig);
                        cpu->Regs()[0] = 0;
                        SetPendingGuestCrashMessage(
                            "Guest pthread_kill requested signal %u",
                            sig);
                        DumpCrashReport(static_cast<int>(sig));
                        return;
                    }
                }
                break;
            }
            case SYS___pthread_sigmask:
                cpu->Regs()[0] = guest_pthread_sigmask(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS___disable_threadsignal:
                /*
                 * XNU marks the terminating uthread as unable to receive
                 * signals or cancellation. Guest signal delivery is already
                 * virtualized here, and bsdthread_terminate immediately
                 * retires the guest execution context, so no additional host
                 * state is needed.
                 */
                cpu->Regs()[0] =
                    return_with_carry_direct(0, false);
                break;
            case SYS___sigwait:
            case SYS___sigwait_nocancel: {
                const u32 guestSetPtr = cpu->Regs()[0];
                const u32 guestSigPtr = cpu->Regs()[1];
                u32 waitMask = 0;
                if (guestSetPtr == 0 || !read_guest_memory_with_permissions(
                        guestSetPtr, &waitMask, sizeof(waitMask), PROT_READ)) {
                    cpu->Regs()[0] = return_with_carry_direct(EFAULT, true);
                    break;
                }
                if (waitMask == 0) {
                    cpu->Regs()[0] = return_with_carry_direct(EINVAL, true);
                    break;
                }
                const int waitedSig = GuestThreadWaitForPendingSignal(
                    CurrentGuestThreadId(), waitMask, nullptr);
                if (waitedSig < 0) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(-waitedSig, true);
                    break;
                }
                if (guestSigPtr != 0) {
                    const int32_t outSig = waitedSig;
                    if (!write_guest_memory_with_permissions(
                            guestSigPtr, &outSig, sizeof(outSig), PROT_WRITE)) {
                        cpu->Regs()[0] =
                            return_with_carry_direct(EFAULT, true);
                        break;
                    }
                }
                cpu->Regs()[0] = return_with_carry_direct(0, false);
                break;
            }
            case SYS___sigsuspend:
            case SYS___sigsuspend_nocancel: {
                const u32 tempMask = cpu->Regs()[0];
                const u32 oldMask = GuestGetSignalMask();
                GuestSetSignalMask(tempMask);
                const int waitedSig = GuestThreadWaitForPendingSignal(
                    CurrentGuestThreadId(), ~tempMask, nullptr);
                GuestSetSignalMask(oldMask);
                cpu->Regs()[0] = return_with_carry_direct(EINTR, true);
                if (waitedSig > 0 &&
                        TryDeliverGuestSignal(waitedSig, 0, 0)) {
                    RedirectGuestFaultControlFlow();
                    return;
                }
                break;
            }
            case SYS_proc_info:
                cpu->Regs()[0] = guest_proc_info(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3] | ((u64)cpu->Regs()[4] << 32), cpu->Regs()[5], cpu->Regs()[6]);
                break;
            case SYS_stat64:
                cpu->Regs()[0] = guest_stat64(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_fstat64:
                cpu->Regs()[0] = guest_fstat(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_lstat64:
                cpu->Regs()[0] = guest_lstat(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_stat: // 188
                cpu->Regs()[0] = guest_stat(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_fstat: // 189
                cpu->Regs()[0] = guest_fstat_legacy(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1]);
                break;
            case SYS_lstat: // 190
                cpu->Regs()[0] = guest_lstat_legacy(
                    cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_getdirentries64:
                cpu->Regs()[0] = guest_getdirentries64(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3]);
                break;
            case SYS_getdirentries: // 196
                cpu->Regs()[0] = guest_getdirentries(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1],
                    cpu->Regs()[2], cpu->Regs()[3]);
                break;
            case SYS_statfs64:
                cpu->Regs()[0] = guest_statfs64(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_fstatfs64:
                cpu->Regs()[0] = guest_fstatfs64(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_statfs: // 157
                cpu->Regs()[0] = guest_statfs(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_fstatfs: // 158
                cpu->Regs()[0] = guest_fstatfs(
                    static_cast<int>(cpu->Regs()[0]), cpu->Regs()[1]);
                break;
            case SYS_getfsstat: // 18
                cpu->Regs()[0] = guest_getfsstat(
                    cpu->Regs()[0], static_cast<int>(cpu->Regs()[1]),
                    static_cast<int>(cpu->Regs()[2]));
                break;
            case SYS_getfsstat64: // 347
                cpu->Regs()[0] = guest_getfsstat64(
                    cpu->Regs()[0], static_cast<int>(cpu->Regs()[1]),
                    static_cast<int>(cpu->Regs()[2]));
                break;
            case SYS_getattrlistbulk: // 461
                cpu->Regs()[0] =
                    return_with_carry_direct(ENOTSUP, true);
                break;
            case SYS_fsgetpath: // 427
                cpu->Regs()[0] =
                    return_with_carry_direct(ENOTSUP, true);
                break;
            case SYS___pthread_chdir:
                cpu->Regs()[0] = guest_pthread_chdir(cpu->Regs()[0]);
                break;
            case SYS___pthread_fchdir:
                cpu->Regs()[0] = guest_pthread_fchdir(
                    static_cast<int>(cpu->Regs()[0]));
                break;
            case SYS_lchown:
                cpu->Regs()[0] = guest_lchown(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_bsdthread_create:
                cpu->Regs()[0] = GuestBsdthreadCreate(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_bsdthread_terminate:
                if(NativeGuestThreadIsCurrent() && cpu->IsExecuting()) {
                    // The final native transaction flush may draw into guest code.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                cpu->Regs()[0] = GuestBsdthreadTerminate(
                    cpu->Regs()[0], cpu->Regs()[1],
                    static_cast<mach_port_t>(cpu->Regs()[2]),
                    static_cast<mach_port_t>(cpu->Regs()[3]));
                break;
            case SYS_kqueue: // 362
                /*
                 * Guest file descriptors are native descriptors throughout
                 * the syscall bridge. kqueue has no arguments, so unlike
                 * kevent there are no pointer-width-dependent structures to
                 * translate here.
                 */
                cpu->Regs()[0] = syscallRetCarry(
                    SYS_kqueue, 0, 0, 0, 0, 0, 0, 0);
                break;
            case SYS_kevent: // 363
                /* r4/r5 hold arguments five and six in the armv7 SVC ABI. */
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = guest_kevent(
                        static_cast<int>(cpu->Regs()[0]),
                        cpu->Regs()[1], static_cast<int>(cpu->Regs()[2]),
                        cpu->Regs()[3], static_cast<int>(cpu->Regs()[4]),
                        cpu->Regs()[5]);
                }
                break;
            case SYS_kevent64: // 369
                /* r4/r5/r6 hold nevents, flags, and timeout in armv7 SVC ABI. */
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = guest_kevent64(
                        static_cast<int>(cpu->Regs()[0]),
                        cpu->Regs()[1], static_cast<int>(cpu->Regs()[2]),
                        cpu->Regs()[3], static_cast<int>(cpu->Regs()[4]),
                        cpu->Regs()[5], cpu->Regs()[6]);
                }
                break;
            case SYS_bsdthread_register:
                cpu->Regs()[0] = guest_bsdthread_register(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2], cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5] | ((u64)cpu->Regs()[6] << 32));
                break;
            case SYS_workq_open:
                cpu->Regs()[0] = guest_workq_open();
                break;
            case SYS_workq_kernreturn: {
                const int operation = static_cast<int>(cpu->Regs()[0]);
                cpu->Regs()[0] = guest_workq_kernreturn(
                    operation, cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3]);
                if (GuestWorkqueueActiveForCurrentThread() &&
                        !NativeGuestWorkqueueIsCurrent() &&
                        cpu->Regs()[0] == 0 &&
                        (operation == WQOPS_THREAD_RETURN ||
                         operation == WQOPS_THREAD_KEVENT_RETURN)) {
                    /*
                     * A cooperative worker overlays the main JIT, so restore
                     * its saved context instead of returning on the worker
                     * stack. A one-shot native worker intentionally receives
                     * a zero return: iOS 10 libpthread then follows its
                     * thexit path and performs normal pthread cleanup before
                     * bsdthread_terminate retires the host-backed JIT.
                     */
                    std::lock_guard<std::recursive_mutex> lock(
                        guestWorkqueueMutex);
                    guestWorkqueueRestoreRequested = true;
                }
            }
                break;
            case SYS_thread_selfid: {
                const u64 result = GuestCurrentThreadSelfId();
                cpu->Regs()[0] = static_cast<u32>(result);
                cpu->Regs()[1] = static_cast<u32>(result >> 32);
                cpsr->setCarry(false);
                break;
            }
            case SYS_kevent_qos: {
                /*
                 * libsystem_kernel's ARM wrapper loads arguments 5-7 into
                 * r4-r6 and leaves argument 8 in its caller's stack. It has
                 * pushed r4-r6/r8 by the time SVC executes, hence sp + 28.
                 */
                u32 flags = 0;
                if (!read_guest_memory_with_permissions(
                        static_cast<u64>(cpu->Regs()[Reg::SP]) + 28,
                        &flags, sizeof(flags), PROT_READ)) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(EFAULT, true);
                    break;
                }
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = guest_kevent_qos(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                        cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5],
                        cpu->Regs()[6], flags);
                }
                break;
            }
            case SYS_bsdthread_ctl:
                cpu->Regs()[0] = guest_bsdthread_ctl(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3]);
                break;
            case SYS___mac_syscall:
                cpu->Regs()[0] = guest_sandbox_ms(cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                break;
            case SYS_mremap_encrypted:
                cpu->Regs()[0] = guest_mremap_encrypted(
                    cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2],
                    cpu->Regs()[3], cpu->Regs()[4]);
                break;
            case SYS_getentropy:
                cpu->Regs()[0] = guest_getentropy(cpu->Regs()[0], cpu->Regs()[1]);
                break;
            case SYS_ulock_wait:
                {
                    GuestVmEpochParkGuard parkGuard;
                    cpu->Regs()[0] = GuestUlockWait(
                        cpu->Regs()[0], cpu->Regs()[1],
                        cpu->Regs()[2] |
                            (static_cast<u64>(cpu->Regs()[3]) << 32),
                        cpu->Regs()[4]);
                }
                break;
            case SYS_ulock_wake:
                cpu->Regs()[0] = GuestUlockWake(
                    cpu->Regs()[0], cpu->Regs()[1],
                    cpu->Regs()[2] |
                        (static_cast<u64>(cpu->Regs()[3]) << 32));
                break;
            case SYS_kill: {
                const int32_t pid = static_cast<int32_t>(cpu->Regs()[0]);
                const u32 sig = cpu->Regs()[1];
                if ((pid == 0 || pid == getpid()) &&
                        IsBenignGuestThreadSignal(sig)) {
                    LogBenignGuestSignalOnce("kill", sig);
                    cpu->Regs()[0] =
                        return_with_carry_direct(0, false);
                    break;
                }
                cpu->Regs()[0] =
                    return_with_carry_direct(EPERM, true);
                break;
            }
            /* These operations cannot be honored by an iOS app sandbox and
             * must never be forwarded into the process hosting LiveExec32.
             * Return the kernel-visible sandbox failure instead of turning a
             * guest feature probe into an emulator crash. */
            case SYS_fork:
            case SYS_vfork:
            case SYS_execve:
            case SYS_posix_spawn:
            case SYS_ptrace:
            case SYS_setlogin:
            case SYS_setuid:
            case SYS_revoke:
            case SYS_setgroups:
            case SYS_setpgid:
            case SYS_setpriority:
            case SYS_setreuid:
            case SYS_setregid:
            case SYS_setsid:
            case SYS_setprivexec:
            case SYS_setgid:
            case SYS_setegid:
            case SYS_seteuid:
            case SYS_mknod:
            case SYS_reboot:
            case SYS_chroot:
            case SYS_swapon:
            case SYS_acct:
            case SYS_settimeofday:
            case SYS_adjtime:
            case SYS_nfssvc:
            case SYS_unmount:
            case SYS_quotactl:
            case SYS_mount:
            case SYS_initgroups:
            case SYS_audit:
            case SYS_auditon:
            case SYS_getauid:
            case SYS_setauid:
            case SYS_getaudit_addr:
            case SYS_setaudit_addr:
            case SYS_auditctl:
            case SYS___mac_execve:
            case SYS___mac_mount:
            case SYS___mac_set_file:
            case SYS___mac_set_link:
            case SYS___mac_set_proc:
            case SYS___mac_set_fd:
                cpu->Regs()[0] =
                    return_with_carry_direct(EPERM, true);
                break;
            case SYS_setrlimit: {
                static_assert(sizeof(struct rlimit) == 16,
                    "unexpected Darwin rlimit layout");
                const int resource = static_cast<int>(cpu->Regs()[0]);
                const u32 guestRlp = cpu->Regs()[1];
                if (guestRlp == 0) {
                    cpu->Regs()[0] = return_with_carry_direct(EFAULT, true);
                    break;
                }
                struct rlimit guestLimit = {};
                if (!read_guest_memory_with_permissions(
                        guestRlp, &guestLimit, sizeof(guestLimit),
                        PROT_READ)) {
                    cpu->Regs()[0] = return_with_carry_direct(EFAULT, true);
                    break;
                }
                if (resource == RLIMIT_CORE) {
                    cpu->Regs()[0] = return_with_carry_direct(0, false);
                    break;
                }
                if (resource == RLIMIT_NOFILE) {
                    struct rlimit hostLimit = {};
                    if (getrlimit(RLIMIT_NOFILE, &hostLimit) == 0) {
                        struct rlimit target = hostLimit;
                        target.rlim_cur = std::min(
                            guestLimit.rlim_cur, hostLimit.rlim_max);
                        (void)setrlimit(RLIMIT_NOFILE, &target);
                    }
                    cpu->Regs()[0] = return_with_carry_direct(0, false);
                    break;
                }
                cpu->Regs()[0] = return_with_carry_direct(0, false);
                break;
            }
            case SYS_abort_with_payload: {
                u32 reasonFlagsHigh = 0;
                if (!read_guest_memory_with_permissions(
                        static_cast<u64>(cpu->Regs()[Reg::SP]) + 28,
                        &reasonFlagsHigh, sizeof(reasonFlagsHigh),
                        PROT_READ)) {
                    cpu->Regs()[0] =
                        return_with_carry_direct(EFAULT, true);
                    break;
                }
                cpu->Regs()[0] = guest_abort_with_payload(
                    cpu->Regs()[0],
                    cpu->Regs()[1] |
                        (static_cast<u64>(cpu->Regs()[2]) << 32),
                    cpu->Regs()[3], cpu->Regs()[4], cpu->Regs()[5],
                    cpu->Regs()[6] |
                        (static_cast<u64>(reasonFlagsHigh) << 32));
                DumpCrashReport(SIGABRT);
                return;
            }
            case (int)0x80000000:
                NR = cpu->Regs()[3];
                if(handleMachineDependentSyscall(NR)) {
                    break;
                }
            case 1001: { // LC32Dlsym
                u64 result = LC32Dlsym(cpu->Regs()[0], cpu->Regs()[1]);
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1002: { // LC32InvokeHostCRet32
                if(cpu->IsExecuting()) {
                    const u64 target = (u64)cpu->Regs()[0] |
                        ((u64)cpu->Regs()[1] << 32);
                    /* Metal state/draw calls never run guest code (the guest
                     * picks this entry only for inline opcodes). */
                    if (target == (u64)&LC32_Metal_DispatchInline) {
                        cpu->Regs()[0] = LC32_Metal_DispatchInline(
                            cpu->Regs()[2], cpu->Regs()[3],
                            cpu->Regs()[Reg::SP]);
                        break;
                    }
                    // Get out of the callback first, since host may call other guest functions
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                typedef u32(*HostCall)(u32, u32, u32);
                HostCall hostCall = (HostCall)((u64)cpu->Regs()[0] | ((u64)cpu->Regs()[1] << 32));
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return hostCall(cpu->Regs()[2], cpu->Regs()[3],
                        cpu->Regs()[Reg::SP]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1003: { // LC32GuestToHostCString
                DynarmicHostString host_pointer(cpu->Regs()[0], cpu->Regs()[1]);
                u64 result = (u64)host_pointer.hostPtrForGuest();
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1004: { // LC32GuestToHostCStringFree
                u64 pointer = cpu->Regs()[0] | ((u64)cpu->Regs()[1] << 32);
                // TODO: maybe move the check to guest
                if(pointer & DynarmicHostString_NEED_FREE) {
                    free((void *)((u64)pointer & ~DynarmicHostString_NEED_FREE));
                }
                break;
            }
            case 1005: { // LC32GetHostSelector
                u64 result = LC32GetHostSelector(cpu->Regs()[0]);
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1006: { // LC32InvokeHostSelector
                if(cpu->IsExecuting()) {
                    // Get out of the callback first, since host may call other guest functions
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                u64 host_self = (u64)cpu->Regs()[0] | ((u64)cpu->Regs()[1] << 32);
                u64 host_cmd = (u64)cpu->Regs()[2] | ((u64)cpu->Regs()[3] << 32);
                u64 result = InvokeNativeGuestHostCall([&] {
                    return LC32InvokeHostSelector(
                        host_self, host_cmd, cpu->Regs()[Reg::SP]);
                });
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1007: { // LC32GetHostObject
                if(cpu->IsExecuting()) {
                    // Get out of the callback first, since host may call other guest functions
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                u64 result = InvokeNativeGuestHostCall([&] {
                    return LC32GetHostObject(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                });
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1008: { // LC32HostToGuestCopyString
                u64 host_object = (u64)cpu->Regs()[2] | ((u64)cpu->Regs()[3] << 32);
                cpu->Regs()[0] = LC32HostToGuestCopyClassName(cpu->Regs()[0], cpu->Regs()[1], host_object);
                break;
            }
            case 1009:
                assert(cpu->IsExecuting());
                // We're returning from guest call
                cpu->HaltExecution(LC32HaltReasonRetFromGuest);
                break;
            case 1010: { // LC32InvokeHostNSStringFormat
                if(cpu->IsExecuting()) {
                    // Formatting %@ may call a guest object's description, so
                    // leave the callback before entering the host runtime.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                u64 host_self = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                u64 host_selector = (u64)cpu->Regs()[2] |
                    ((u64)cpu->Regs()[3] << 32);
                u32 stack = cpu->Regs()[Reg::SP];
                u64 host_format =
                    Dynarmic_current_user_callbacks()->MemoryRead64(stack);
                u64 host_locale =
                    Dynarmic_current_user_callbacks()->MemoryRead64(stack + 8);
                u32 guest_arguments =
                    Dynarmic_current_user_callbacks()->MemoryRead32(stack + 16);
                u32 options =
                    Dynarmic_current_user_callbacks()->MemoryRead32(stack + 20);
                u64 result = InvokeNativeGuestHostCall([&] {
                    return LC32InvokeHostNSStringFormat(
                        host_self, host_selector, host_format, host_locale,
                        guest_arguments, options);
                });
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1011: { // LC32CopyHostStringUTF8
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 host_object = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32CopyHostStringUTF8(
                        host_object, cpu->Regs()[2], cpu->Regs()[3]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1012: { // LC32CopyHostDataBytes
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 host_object = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                const u32 offset =
                    Dynarmic_current_user_callbacks()->MemoryRead32(
                        cpu->Regs()[Reg::SP]);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32CopyHostDataBytes(
                        host_object, cpu->Regs()[2], cpu->Regs()[3],
                        offset);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1013: { // LC32CopyHostStringBytes
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 host_object = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                const u32 guest_output = cpu->Regs()[3];
                const u32 capacity =
                    Dynarmic_current_user_callbacks()->MemoryRead32(
                        cpu->Regs()[Reg::SP]);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32CopyHostStringBytes(
                        host_object, cpu->Regs()[2], guest_output,
                        capacity);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1014: { // LC32HostStringRangeOfString
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                LC32FoundationStringRangeRequest request = {};
                const u32 guestRequest = cpu->Regs()[0];
                u64 result = (u64)INT32_MAX;
                if(guestRequest && Dynarmic_mem_1read(
                        guestRequest, sizeof(request),
                        reinterpret_cast<char *>(&request)) == 0 &&
                        request.version ==
                            LC32FoundationStringRangeABIVersion &&
                        request.byteSize == sizeof(request) &&
                        request.variant <=
                            LC32FoundationStringRangeWithLocale) {
                    result = InvokeNativeGuestHostCall([&] {
                        return LC32HostStringRangeOfString(&request);
                    });
                } else {
                    fprintf(stderr,
                            "LC32: invalid NSString range bridge request\n");
                }
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1020: { // LC32CopyHostCString
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 host_cstring = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32CopyHostCString(
                        host_cstring, cpu->Regs()[2], cpu->Regs()[3]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1015: { // LC32CreateHostBlock
                if(cpu->IsExecuting()) {
                    // Copying a stack block and creating a native block both
                    // call back into guest/host runtimes. Leave the SVC before
                    // performing that nested work.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 result = InvokeNativeGuestHostCall([&] {
                    return LC32CreateHostBlock(cpu->Regs()[0]);
                });
                cpu->Regs()[0] = (u32)result;
                cpu->Regs()[1] = (u32)(result >> 32);
                break;
            }
            case 1016: { // LC32GuestObjectForOwnedHostObjectAddress
                if(cpu->IsExecuting()) {
                    // Proxy conversion invokes guest Objective-C helpers.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u64 hostObject = (u64)cpu->Regs()[0] |
                    ((u64)cpu->Regs()[1] << 32);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32GuestObjectForOwnedHostObjectAddress(
                        hostObject);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1017: { // LC32GuestCallbackExecutorWait
                if(cpu->IsExecuting()) {
                    // The host wait and the later callback must happen only
                    // after this JIT callback has unwound.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return ServiceGuestCallbackExecutorWait(
                        cpu->Regs()[0]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1018: { // LC32GuestCallbackExecutorComplete
                cpu->Regs()[0] = ServiceGuestCallbackExecutorComplete(
                    cpu->Regs()[0]);
                break;
            }
            case 1019: { // LC32TryRetainHostWeakReference
                if(cpu->IsExecuting()) {
                    // Native objc_loadWeakRetained may initialize/custom-dispatch.
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32TryRetainHostWeakReference(
                        cpu->Regs()[0]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1021: { // LC32FinishHostWeakRetain
                if(cpu->IsExecuting()) {
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32FinishHostWeakRetain(
                        cpu->Regs()[0], cpu->Regs()[1], cpu->Regs()[2]);
                });
                cpu->Regs()[0] = result;
                break;
            }
            case 1022: { // LC32LookupHostMapping
                const u64 result = LC32LookupHostMapping(cpu->Regs()[0]);
                cpu->Regs()[0] = static_cast<u32>(result);
                cpu->Regs()[1] = static_cast<u32>(result >> 32);
                break;
            }
            case 1023: { // LC32UpdateHostMapping
                if(cpu->IsExecuting()) {
                    /* Publishing may initialize native Objective-C weak
                     * storage, so unwind the JIT before entering libobjc. */
                    cpu->HaltExecution(LC32HaltReasonSVC);
                    return;
                }
                const u32 guestObject = cpu->Regs()[0];
                const auto operation =
                    static_cast<LC32HostMappingOperation>(cpu->Regs()[1]);
                const u64 hostObject = static_cast<u64>(cpu->Regs()[2]) |
                    (static_cast<u64>(cpu->Regs()[3]) << 32);
                const u32 result = InvokeNativeGuestHostCall([&] {
                    return LC32UpdateHostMapping(
                        guestObject, operation, hostObject);
                });
                cpu->Regs()[0] = result;
                break;
            }
            default:
                if (NR > 0 && NR < 1000) {
                    /* Keep ordinary guest feature probes recoverable. The
                     * explicit list above uses EPERM for operations that an
                     * app process must not apply to its native host; other
                     * known-but-unimplemented BSD calls report ENOSYS. */
                    static std::array<std::atomic_bool, 1000> warned{};
                    if (!warned[static_cast<size_t>(NR)].exchange(
                            true, std::memory_order_relaxed)) {
                        fprintf(stderr,
                            "LC32: unimplemented Darwin syscall %d; "
                            "returning ENOSYS\n", NR);
                    }
                    cpu->Regs()[0] =
                        return_with_carry_direct(ENOSYS, true);
                    break;
                }
                printf("Unhandled svc number: %d\n", NR);
                SetPendingGuestCrashMessage(
                    "Unhandled Darwin syscall number %d", NR);
                DumpCrashReport(SIGSYS);
                return;
        }
#if TRACE_SVC
        printf("CallSVC returned 0x%08x, carry %d\n", cpu->Regs()[0], cpsr->hasCarry());
#endif
        /*
         * There is no host timer preempting the one shared JIT.  Rotate
         * explicit guest pthreads at completed Darwin syscall boundaries.
         * Fatal stops and LC32's private callback syscalls must retain their
         * current context.
         */
        if (NR < 1000 && NR != SYS_exit &&
                pendingGuestFatalSignal.load(
                    std::memory_order_relaxed) == 0) {
            GuestThreadRequestRotation();
        }
        /*
         * Ordinary SVC callbacks execute inline inside Dynarmic::Run().
         * Context replacement is only legal after Run() has unwound, so use
         * a private halt reason to transfer control to the outer loop without
         * replaying this already-completed syscall.
         */
        if (cpu->IsExecuting() &&
                GuestContextTransitionPending()) {
            cpu->HaltExecution(LC32HaltReasonWorkqueue);
        }
    }

    bool handleMachineDependentSyscall(int NR) {
        LC32_DEBUG_PRINTF("handleMachineDependentSyscall(%d)\n", NR);
        switch (NR) {
            case 0:
                InvalidateAllGuestJits(
                    cpu->Regs()[0], cpu->Regs()[1]);
                cpu->Regs()[0] = 0;
                return true;
            case 1:
                //backend.reg_write(ArmConst.UC_ARM_REG_R0, sys_dcache_flush(emulator));
                cpu->Regs()[0] = 0;
                return true;
            case 2:
                LC32_DEBUG_PRINTF("TSB set to 0x%08x\n", cpu->Regs()[0]);
                cp15.get()->uro = cpu->Regs()[0];
                cpu->Regs()[0] = 0;
                return true;
            case 3:
                cpu->Regs()[0] = cp15.get()->uro;
                return true;
        }
        return false;
    }

    void AddTicks(u64 ticks) override {
    }

    u64 GetTicksRemaining() override {
        return NativeGuestThreadsEnabled()
            ? LC32NativeGuestRunSliceTicks
            : 0x10000000000ULL;
    }

    khash_t(memory) *memory = NULL;
    size_t num_page_table_entries;
    void **page_table = NULL;
    Dynarmic::A32::Jit *cpu;
    DynarmicCpsr *cpsr;
    std::shared_ptr<DynarmicCP15> cp15;
};

DynarmicCallbacks32 *CreateDynarmicCallbacks32(
        khash_t(memory) *memory) {
    return new DynarmicCallbacks32(memory);
}

void DestroyDynarmicCallbacks32(
        DynarmicCallbacks32 *callbacks) {
    if (callbacks != nullptr) {
        callbacks->destroy();
    }
}

Dynarmic::A32::UserCallbacks *DynarmicCallbacks32UserCallbacks(
        DynarmicCallbacks32 *callbacks) {
    return callbacks;
}

const std::shared_ptr<DynarmicCP15> &DynarmicCallbacks32CP15(
        DynarmicCallbacks32 *callbacks) {
    static const std::shared_ptr<DynarmicCP15> empty;
    return callbacks != nullptr ? callbacks->cp15 : empty;
}

void DynarmicCallbacks32SetPageTable(
        DynarmicCallbacks32 *callbacks, size_t entryCount,
        void **pageTable) {
    if (callbacks == nullptr) {
        return;
    }
    callbacks->num_page_table_entries = entryCount;
    callbacks->page_table = pageTable;
}

void DynarmicCallbacks32BindJit(
        DynarmicCallbacks32 *callbacks,
        Dynarmic::A32::Jit *jit, DynarmicCpsr *cpsr) {
    if (callbacks == nullptr) {
        return;
    }
    callbacks->cpu = jit;
    callbacks->cpsr = cpsr;
}

bool DynarmicCallbacks32DeliverSignal(
        DynarmicCallbacks32 *callbacks, int sig,
        u32 faultAddress, int siCode) {
    if (callbacks == nullptr) {
        return false;
    }
    return callbacks->TryDeliverGuestSignal(sig, faultAddress, siCode);
}

Dynarmic::A32::Jit *DynarmicCallbacks32Jit(
        DynarmicCallbacks32 *callbacks) {
    return callbacks != nullptr ? callbacks->cpu : nullptr;
}

static Dynarmic::A32::UserCallbacks *CurrentUserCallbacks() {
    return threadHandle.cb != nullptr
        ? static_cast<Dynarmic::A32::UserCallbacks *>(
            threadHandle.cb)
        : sharedHandle.ucb;
}

Dynarmic::A32::UserCallbacks *Dynarmic_current_user_callbacks() {
    return CurrentUserCallbacks();
}
