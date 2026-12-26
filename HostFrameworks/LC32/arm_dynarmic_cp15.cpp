// Copyright 2017 Citra Emulator Project
// Licensed under GPLv2 or any later version
// Refer to the license.txt file included.

#include "arm_dynarmic_cp15.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <unordered_set>

#include <mach/mach_time.h>

extern "C" uint64_t LC32TransformMonotonicTicks(uint64_t rawTicks) {
    struct TimeTransformConfig {
        bool enabled = false;
        bool rebase = false;
        double scale = 1.0;
    };
    static const TimeTransformConfig config = []() {
        TimeTransformConfig cfg;
        const char *rebaseEnv = getenv("LC32_REBASE_MONOTONIC_TIME");
        if (rebaseEnv != nullptr && strcmp(rebaseEnv, "1") == 0) {
            cfg.rebase = true;
        }
        const char *scaleEnv = getenv("LC32_TIME_SCALE");
        if (scaleEnv != nullptr && scaleEnv[0] != '\0') {
            char *end = nullptr;
            const double parsed = strtod(scaleEnv, &end);
            if (end != scaleEnv && std::isfinite(parsed) && parsed > 0.0) {
                cfg.scale = std::clamp(parsed, 0.1, 10.0);
            }
        }
        cfg.enabled = cfg.rebase || cfg.scale != 1.0;
        if (cfg.enabled) {
            fprintf(stderr,
                "LC32: monotonic time transform enabled (rebase=%d scale=%.3f)\n",
                cfg.rebase ? 1 : 0, cfg.scale);
        }
        return cfg;
    }();
    if (!config.enabled) {
        return rawTicks;
    }
    static std::atomic<uint64_t> baseTicks{0};
    uint64_t base = baseTicks.load(std::memory_order_acquire);
    if (base == 0) {
        uint64_t expected = 0;
        const uint64_t seed = rawTicks != 0 ? rawTicks : 1u;
        if (baseTicks.compare_exchange_strong(
                expected, seed, std::memory_order_acq_rel)) {
            base = seed;
        } else {
            base = expected;
        }
    }
    const uint64_t delta = rawTicks >= base ? (rawTicks - base) : 0u;
    const uint64_t scaled = config.scale == 1.0
        ? delta
        : static_cast<uint64_t>(static_cast<double>(delta) * config.scale);
    return config.rebase ? scaled : (base + scaled);
}

using Callback = Dynarmic::A32::Coprocessor::Callback;
using CallbackOrAccessOneWord = Dynarmic::A32::Coprocessor::CallbackOrAccessOneWord;
using CallbackOrAccessTwoWords = Dynarmic::A32::Coprocessor::CallbackOrAccessTwoWords;

namespace {

constexpr u32 kCntfrqHz = 24000000u;
constexpr u32 kMidrCortexA9R3P0 = 0x413FC090u;
constexpr u32 kCtrArmv7 = 0x83338003u;

Callback NoopCallback() {
    const auto callback =
        static_cast<u64 (*)(void *, u32, u32)>(
            [](void *, u32, u32) -> u64 {
                return 0;
            });
    return {callback, nullptr};
}

template <u32 Value>
Callback ConstantWordCallback() {
    const auto callback =
        static_cast<u64 (*)(void *, u32, u32)>(
            [](void *, u32, u32) -> u64 {
                return Value;
            });
    return {callback, nullptr};
}

Callback MemoryBarrierCallback() {
    const auto callback =
        static_cast<u64 (*)(void *, u32, u32)>(
            [](void *, u32, u32) -> u64 {
                std::atomic_thread_fence(
                    std::memory_order_seq_cst);
                return 0;
            });
    return {callback, nullptr};
}

u64 ReadCounter24MHz() {
    static mach_timebase_info_data_t timebase = {};
    static std::once_flag timebaseOnce;
    std::call_once(timebaseOnce, [] {
        (void)mach_timebase_info(&timebase);
        if (timebase.denom == 0) {
            timebase.numer = 125;
            timebase.denom = 3;
        }
    });

    const u64 ticks = LC32TransformMonotonicTicks(mach_absolute_time());
    if (timebase.numer == 125 && timebase.denom == 3) {
        return ticks;
    }
    const __uint128_t scaled =
        (static_cast<__uint128_t>(ticks) * timebase.numer * 24u) /
        (static_cast<__uint128_t>(timebase.denom) * 1000u);
    return static_cast<u64>(scaled);
}

Callback Counter24MHzCallback() {
    const auto callback =
        static_cast<u64 (*)(void *, u32, u32)>(
            [](void *, u32, u32) -> u64 {
                return ReadCounter24MHz();
            });
    return {callback, nullptr};
}

Callback CycleCounterLow32Callback() {
    const auto callback =
        static_cast<u64 (*)(void *, u32, u32)>(
            [](void *, u32, u32) -> u64 {
                return static_cast<u32>(
                    LC32TransformMonotonicTicks(mach_absolute_time()));
            });
    return {callback, nullptr};
}

void LogUnhandledCP15Once(u64 key, const char *format, ...) {
    static std::mutex seenMutex;
    static std::unordered_set<u64> seenOps;
    {
        std::lock_guard<std::mutex> lock(seenMutex);
        if (!seenOps.insert(key).second) {
            return;
        }
    }
    va_list args;
    va_start(args, format);
    vfprintf(stderr, format, args);
    va_end(args);
}

u64 PackCP15Key(u8 kind, bool flag1, bool flag2, unsigned opc1,
                unsigned reg1, unsigned reg2, unsigned reg3, unsigned opc2) {
    return (static_cast<u64>(kind) << 56) |
           (static_cast<u64>(flag1 ? 1u : 0u) << 55) |
           (static_cast<u64>(flag2 ? 1u : 0u) << 54) |
           (static_cast<u64>(opc1 & 0xFFu) << 40) |
           (static_cast<u64>(reg1 & 0xFFu) << 32) |
           (static_cast<u64>(reg2 & 0xFFu) << 24) |
           (static_cast<u64>(reg3 & 0xFFu) << 16) |
           static_cast<u64>(opc2 & 0xFFFFu);
}

} // namespace

std::optional<Callback> ArmDynarmicIgnoredCoprocessor::CompileInternalOperation(
        bool, unsigned, CoprocReg, CoprocReg, CoprocReg, unsigned) {
    return NoopCallback();
}

CallbackOrAccessOneWord ArmDynarmicIgnoredCoprocessor::CompileSendOneWord(
        bool, unsigned, CoprocReg, CoprocReg, unsigned) {
    return NoopCallback();
}

CallbackOrAccessTwoWords ArmDynarmicIgnoredCoprocessor::CompileSendTwoWords(
        bool, unsigned, CoprocReg) {
    return NoopCallback();
}

CallbackOrAccessOneWord ArmDynarmicIgnoredCoprocessor::CompileGetOneWord(
        bool, unsigned, CoprocReg, CoprocReg, unsigned) {
    return NoopCallback();
}

CallbackOrAccessTwoWords ArmDynarmicIgnoredCoprocessor::CompileGetTwoWords(
        bool, unsigned, CoprocReg) {
    return NoopCallback();
}

std::optional<Callback> ArmDynarmicIgnoredCoprocessor::CompileLoadWords(
        bool, bool, CoprocReg, std::optional<u8>) {
    return NoopCallback();
}

std::optional<Callback> ArmDynarmicIgnoredCoprocessor::CompileStoreWords(
        bool, bool, CoprocReg, std::optional<u8>) {
    return NoopCallback();
}

const std::shared_ptr<Dynarmic::A32::Coprocessor> &ArmDynarmicSharedIgnoredCoprocessor() {
    static const std::shared_ptr<Dynarmic::A32::Coprocessor> instance =
        std::make_shared<ArmDynarmicIgnoredCoprocessor>();
    return instance;
}

std::optional<Callback> DynarmicCP15::CompileInternalOperation(bool two, unsigned opc1,
                                                               CoprocReg CRd, CoprocReg CRn,
                                                               CoprocReg CRm, unsigned opc2) {
    LogUnhandledCP15Once(
        PackCP15Key(1, two, false, opc1, static_cast<unsigned>(CRd),
                    static_cast<unsigned>(CRn), static_cast<unsigned>(CRm), opc2),
        "LC32: unhandled CP15 CDP two=%d opc1=%u CRd=%d CRn=%d CRm=%d opc2=%u (no-op)\n",
        two, opc1, static_cast<int>(CRd), static_cast<int>(CRn),
        static_cast<int>(CRm), opc2);
    return NoopCallback();
}

CallbackOrAccessOneWord DynarmicCP15::CompileSendOneWord(bool two, unsigned opc1, CoprocReg CRn,
                                                         CoprocReg CRm, unsigned opc2) {
    if (!two && opc1 == 0 && CRn == CoprocReg::C7) {
        if (CRm == CoprocReg::C5 && opc2 == 4) {
            // CP15_FLUSH_PREFETCH_BUFFER (ISB)
            return MemoryBarrierCallback();
        }
        if (CRm == CoprocReg::C10 && (opc2 == 4 || opc2 == 5)) {
            // CP15_DATA_SYNC_BARRIER / CP15_DATA_MEMORY_BARRIER (DSB / DMB)
            return MemoryBarrierCallback();
        }
        // ARMv6/v7 cache maintenance and branch-predictor invalidation MCRs.
        return NoopCallback();
    }

    if (!two && CRn == CoprocReg::C13 && opc1 == 0 && CRm == CoprocReg::C0 && opc2 == 2) {
        // CP15_THREAD_UPRW
        return &uprw;
    }

    LogUnhandledCP15Once(
        PackCP15Key(2, two, false, opc1, static_cast<unsigned>(CRn),
                    static_cast<unsigned>(CRm), 0, opc2),
        "LC32: unhandled CP15 MCR two=%d opc1=%u CRn=%d CRm=%d opc2=%u (no-op)\n",
        two, opc1, static_cast<int>(CRn), static_cast<int>(CRm), opc2);
    return NoopCallback();
}

CallbackOrAccessTwoWords DynarmicCP15::CompileSendTwoWords(bool two, unsigned opc, CoprocReg CRm) {
    LogUnhandledCP15Once(
        PackCP15Key(3, two, false, opc, static_cast<unsigned>(CRm), 0, 0, 0),
        "LC32: unhandled CP15 MCRR two=%d opc=%u CRm=%d (no-op)\n",
        two, opc, static_cast<int>(CRm));
    return NoopCallback();
}

CallbackOrAccessOneWord DynarmicCP15::CompileGetOneWord(bool two, unsigned opc1, CoprocReg CRn,
                                                        CoprocReg CRm, unsigned opc2) {
    if (!two && opc1 == 0) {
        if (CRn == CoprocReg::C0 && CRm == CoprocReg::C0) {
            switch (opc2) {
            case 0:
                // MIDR (Cortex-A9 r3p0)
                return ConstantWordCallback<kMidrCortexA9R3P0>();
            case 1:
                // CTR (Cache Type Register)
                return ConstantWordCallback<kCtrArmv7>();
            default:
                break;
            }
        }
        if (CRn == CoprocReg::C9 && CRm == CoprocReg::C13 && opc2 == 0) {
            // PMCCNTR (low 32 bits of mach_absolute_time)
            return CycleCounterLow32Callback();
        }
        if (CRn == CoprocReg::C13 && CRm == CoprocReg::C0) {
            switch (opc2) {
            case 2:
                // CP15_THREAD_UPRW
                return &uprw;
            case 3:
                // CP15_THREAD_URO
                return &uro;
            default:
                break;
            }
        }
        if (CRn == CoprocReg::C14 && CRm == CoprocReg::C0 && opc2 == 0) {
            // CNTFRQ (24 MHz)
            return ConstantWordCallback<kCntfrqHz>();
        }
    }

    LogUnhandledCP15Once(
        PackCP15Key(4, two, false, opc1, static_cast<unsigned>(CRn),
                    static_cast<unsigned>(CRm), 0, opc2),
        "LC32: unhandled CP15 MRC two=%d opc1=%u CRn=%d CRm=%d opc2=%u (returning 0)\n",
        two, opc1, static_cast<int>(CRn), static_cast<int>(CRm), opc2);
    return NoopCallback();
}

CallbackOrAccessTwoWords DynarmicCP15::CompileGetTwoWords(bool two, unsigned opc, CoprocReg CRm) {
    if (!two && CRm == CoprocReg::C14 && (opc == 0 || opc == 1)) {
        // CNTPCT (opc == 0) / CNTVCT (opc == 1)
        return Counter24MHzCallback();
    }

    LogUnhandledCP15Once(
        PackCP15Key(5, two, false, opc, static_cast<unsigned>(CRm), 0, 0, 0),
        "LC32: unhandled CP15 MRRC two=%d opc=%u CRm=%d (returning 0)\n",
        two, opc, static_cast<int>(CRm));
    return NoopCallback();
}

std::optional<Callback> DynarmicCP15::CompileLoadWords(bool two, bool long_transfer, CoprocReg CRd,
                                                       std::optional<u8> option) {
    LogUnhandledCP15Once(
        PackCP15Key(6, two, long_transfer, option.value_or(0),
                    static_cast<unsigned>(CRd), 0, 0, option.has_value() ? 1u : 0u),
        "LC32: unhandled CP15 LDC two=%d long=%d CRd=%d (no-op)\n",
        two, long_transfer, static_cast<int>(CRd));
    return NoopCallback();
}

std::optional<Callback> DynarmicCP15::CompileStoreWords(bool two, bool long_transfer, CoprocReg CRd,
                                                        std::optional<u8> option) {
    LogUnhandledCP15Once(
        PackCP15Key(7, two, long_transfer, option.value_or(0),
                    static_cast<unsigned>(CRd), 0, 0, option.has_value() ? 1u : 0u),
        "LC32: unhandled CP15 STC two=%d long=%d CRd=%d (no-op)\n",
        two, long_transfer, static_cast<int>(CRd));
    return NoopCallback();
}
