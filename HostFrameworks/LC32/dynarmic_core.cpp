#include "dynarmic_internal.h"
#include "aot_loader.h"
#include "darwin_file_syscalls.h"
#include "guest_dispatch.h"
#include "guest_timers.h"
#include "jit_launch.h"
#include "jit_translations.h"
#include "lc32_profile.h"

#include <new>
#include <setjmp.h>
#include <strings.h>

extern bool LC32CurrentThreadInGuestVmEpoch();

namespace {

std::atomic<uint64_t> guestVmMappingSeq{0};
std::atomic<uint64_t> guestVmInstanceId{0};
std::atomic<u32> guestDirectMappingEpochAddr{0};
uint64_t nextGuestDirectMappingGeneration = 1;

constexpr uint64_t kDirectMappingGenerationBits = 48;
constexpr uint64_t kDirectMappingGenerationMask =
    (uint64_t{1} << kDirectMappingGenerationBits) - 1;

uint64_t EncodeDirectMappingToken(uint64_t vmId, uint64_t generation) {
    return (vmId << kDirectMappingGenerationBits) |
        (generation & kDirectMappingGenerationMask);
}

void DecodeDirectMappingToken(
        uint64_t token, uint64_t *outVmId, uint64_t *outGeneration) {
    if (outVmId != nullptr) {
        *outVmId = token >> kDirectMappingGenerationBits;
    }
    if (outGeneration != nullptr) {
        *outGeneration = token & kDirectMappingGenerationMask;
    }
}

class GuestVmMappingSeqWriter {
public:
    GuestVmMappingSeqWriter() {
        const uint64_t seq = guestVmMappingSeq.load(std::memory_order_relaxed);
        assert((seq & 1u) == 0);
        guestVmMappingSeq.store(seq + 1, std::memory_order_relaxed);
        std::atomic_thread_fence(std::memory_order_release);
    }

    ~GuestVmMappingSeqWriter() {
        const uint64_t seq = guestVmMappingSeq.load(std::memory_order_relaxed);
        assert((seq & 1u) == 1);
        guestVmMappingSeq.store(seq + 1, std::memory_order_release);
    }

    GuestVmMappingSeqWriter(const GuestVmMappingSeqWriter &) = delete;
    GuestVmMappingSeqWriter &operator=(const GuestVmMappingSeqWriter &) = delete;
};

/*
 * Advance the guest-visible monotonic direct-mapping epoch while guestVmMutex
 * is held. Serializing under guestVmMutex ensures concurrent MAP_FIXED /
 * munmap / direct-unmap callers cannot lose an invalidation and every guest
 * reader observing a subsequent page-table mutation sees the new epoch.
 */
void BumpGuestDirectMappingEpochLocked() {
    const u32 epochAddr =
        guestDirectMappingEpochAddr.load(std::memory_order_acquire);
    if (epochAddr == 0) {
        return;
    }
    khash_t(memory) *memory = sharedHandle.memory;
    if (memory == nullptr) {
        return;
    }
    const khiter_t k = kh_get(memory, memory, epochAddr & ~u64(DYN_PAGE_MASK));
    if (k == kh_end(memory)) {
        return;
    }
    const t_memory_page page = kh_value(memory, k);
    if (page == nullptr || page->addr == nullptr ||
            (page->perms & PROT_WRITE) == 0 ||
            (page->backing != nullptr &&
             (page->backing->hostProtection & PROT_WRITE) == 0)) {
        return;
    }
    auto *slot = reinterpret_cast<uint32_t *>(
        static_cast<uint8_t *>(page->addr) + (epochAddr & DYN_PAGE_MASK));
    uint32_t next = __atomic_load_n(slot, __ATOMIC_RELAXED) + 1u;
    if (next == 0) {
        next = 1u;
    }
    __atomic_store_n(slot, next, __ATOMIC_RELEASE);
}

thread_local sigjmp_buf gJitCtorTrapBuf;
thread_local volatile sig_atomic_t gJitCtorTrapActive = 0;
struct sigaction gPrevSigtrapAction = {};

void JitCtorSigtrapHandler(int sig, siginfo_t *info, void *ucontext) {
    if (gJitCtorTrapActive) {
        gJitCtorTrapActive = 0;
        siglongjmp(gJitCtorTrapBuf, 1);
    }
    if ((gPrevSigtrapAction.sa_flags & SA_SIGINFO) != 0 &&
            gPrevSigtrapAction.sa_sigaction != nullptr) {
        gPrevSigtrapAction.sa_sigaction(sig, info, ucontext);
        return;
    }
    if (gPrevSigtrapAction.sa_handler != SIG_DFL &&
            gPrevSigtrapAction.sa_handler != SIG_IGN &&
            gPrevSigtrapAction.sa_handler != nullptr) {
        gPrevSigtrapAction.sa_handler(sig);
        return;
    }
    struct sigaction dfl = {};
    dfl.sa_handler = SIG_DFL;
    sigemptyset(&dfl.sa_mask);
    sigaction(SIGTRAP, &dfl, nullptr);
    raise(SIGTRAP);
}

Dynarmic::A32::Jit *ConstructJitWithSigtrapGuard(
        const Dynarmic::A32::UserConfig &config, bool *outTrapped) {
    if (outTrapped != nullptr) {
        *outTrapped = false;
    }
    struct sigaction act = {};
    act.sa_sigaction = JitCtorSigtrapHandler;
    act.sa_flags = SA_SIGINFO | SA_NODEFER;
    sigemptyset(&act.sa_mask);

    struct sigaction prev = {};
    const bool installed = sigaction(SIGTRAP, &act, &prev) == 0;
    if (installed) {
        gPrevSigtrapAction = prev;
    }

    Dynarmic::A32::Jit *jit = nullptr;
    if (installed && sigsetjmp(gJitCtorTrapBuf, 1) != 0) {
        gJitCtorTrapActive = 0;
        sigaction(SIGTRAP, &prev, nullptr);
        if (outTrapped != nullptr) {
            *outTrapped = true;
        }
        return nullptr;
    }

    if (installed) {
        gJitCtorTrapActive = 1;
    }
    try {
        jit = new Dynarmic::A32::Jit(config);
    } catch (...) {
        if (installed) {
            gJitCtorTrapActive = 0;
            sigaction(SIGTRAP, &prev, nullptr);
        }
        throw;
    }
    if (installed) {
        gJitCtorTrapActive = 0;
        sigaction(SIGTRAP, &prev, nullptr);
    }
    return jit;
}

std::atomic<bool> gInterpreterModeActive{false};

enum class ExecutionMode {
    Auto,
    Jit,
    Interpreter,
};

bool IsTruthyEnvFlag(const char *value) {
    if (value == nullptr || value[0] == '\0') {
        return false;
    }
    return strcmp(value, "0") != 0 &&
        strcasecmp(value, "false") != 0 &&
        strcasecmp(value, "no") != 0 &&
        strcasecmp(value, "off") != 0;
}

ExecutionMode ResolveExecutionMode() {
    if (IsTruthyEnvFlag(getenv("LC32_NO_JIT"))) {
        return ExecutionMode::Interpreter;
    }
    const char *mode = getenv("LC32_EXECUTION_MODE");
    if (mode == nullptr || mode[0] == '\0' ||
            strcasecmp(mode, "auto") == 0) {
        return ExecutionMode::Auto;
    }
    if (strcasecmp(mode, "jit") == 0) {
        return ExecutionMode::Jit;
    }
    if (strcasecmp(mode, "interpreter") == 0) {
        return ExecutionMode::Interpreter;
    }
    fprintf(stderr,
        "LC32: WARNING: unrecognized LC32_EXECUTION_MODE='%s', defaulting to 'auto'\n",
        mode);
    return ExecutionMode::Auto;
}

} // namespace

#ifdef __cplusplus
extern "C" {
#endif

bool LC32IsInterpreterModeActive(void) {
    return gInterpreterModeActive.load(std::memory_order_acquire);
}

void Dynarmic_register_direct_mapping_epoch_addr(u32 guestAddr) {
    if (guestAddr == 0 || (guestAddr & 3u) != 0) {
        return;
    }
    if (guestDirectMappingEpochAddr.load(std::memory_order_relaxed) != guestAddr) {
        guestDirectMappingEpochAddr.store(guestAddr, std::memory_order_release);
    }
}

static GuestVmEpochParticipant *
CurrentGuestVmEpochParticipant() {
    return nativeGuestRuntime != nullptr
        ? &nativeGuestRuntime->vmEpochParticipant
        : &mainGuestVmParticipant;
}

static Dynarmic::HaltReason RunGuestJit(
        Dynarmic::A32::Jit *jit) {
    for (;;) {
        (void)GuestDeliverPendingSignalsForCurrentThread();
        Dynarmic::HaltReason reason;
        try {
            GuestVmEpochGuard guard(
                CurrentGuestVmEpochParticipant());
            const uint64_t profileStart = LC32ProfileNow();
            {
                LC32Launch::Sample launchSample(
                    nativeGuestRuntime ? LC32Launch::Work::WorkerRun
                                       : LC32Launch::Work::MainRun);
                reason = jit->Run();
            }
            if (LC32ProfileActive) {
                LC32ProfileAddRun(mach_absolute_time() - profileStart);
            }
        } catch (const std::exception &e) {
            const u32 pc = jit ? jit->Regs()[Reg::PC] : 0;
            fprintf(stderr,
                "LC32: Dynarmic JIT exception at pc=0x%08x: %s\n",
                pc, e.what());
            SetPendingGuestCrashMessage(
                "Dynarmic JIT exception at 0x%08x: %s", pc, e.what());
            RecordGuestStopSignal(SIGILL, true);
            return LC32HaltReasonTrap;
        } catch (...) {
            const u32 pc = jit ? jit->Regs()[Reg::PC] : 0;
            fprintf(stderr,
                "LC32: unknown Dynarmic JIT exception at pc=0x%08x\n",
                pc);
            SetPendingGuestCrashMessage(
                "Unknown Dynarmic JIT exception at 0x%08x", pc);
            RecordGuestStopSignal(SIGILL, true);
            return LC32HaltReasonTrap;
        }
        if (guestFaultRedirectPending) {
            guestFaultRedirectPending = false;
            jit->ClearHalt(LC32HaltReasonSVC);
            reason = reason & ~LC32HaltReasonSVC;
            if (!reason) {
                continue;
            }
            return reason;
        }
        if (!!reason ||
                NativeThreadStatePauseRequestedForCurrent()) {
            return reason;
        }
        /* Cycle-budget expiration is an internal scheduling boundary. */
    }
}

static Dynarmic::HaltReason StepGuestJit(
        Dynarmic::A32::Jit *jit) {
    try {
        GuestVmEpochGuard guard(
            CurrentGuestVmEpochParticipant());
        const uint64_t profileStart = LC32ProfileNow();
        Dynarmic::HaltReason reason = jit->Step();
        if (LC32ProfileActive) {
            LC32ProfileAddRun(mach_absolute_time() - profileStart);
        }
        if (guestFaultRedirectPending) {
            guestFaultRedirectPending = false;
            jit->ClearHalt(LC32HaltReasonSVC);
            reason = reason & ~LC32HaltReasonSVC;
            if (!reason) {
                reason = Dynarmic::HaltReason::Step;
            }
        }
        return reason;
    } catch (const std::exception &e) {
        const u32 pc = jit ? jit->Regs()[Reg::PC] : 0;
        fprintf(stderr,
            "LC32: Dynarmic JIT step exception at pc=0x%08x: %s\n",
            pc, e.what());
        SetPendingGuestCrashMessage(
            "Dynarmic JIT step exception at 0x%08x: %s", pc, e.what());
        RecordGuestStopSignal(SIGILL, true);
        return LC32HaltReasonTrap;
    } catch (...) {
        const u32 pc = jit ? jit->Regs()[Reg::PC] : 0;
        fprintf(stderr,
            "LC32: unknown Dynarmic JIT step exception at pc=0x%08x\n",
            pc);
        SetPendingGuestCrashMessage(
            "Unknown Dynarmic JIT step exception at 0x%08x", pc);
        RecordGuestStopSignal(SIGILL, true);
        return LC32HaltReasonTrap;
    }
}

static void ServiceGuestSVC() {
    GuestVmEpochGuard guard(
        CurrentGuestVmEpochParticipant());
    DynarmicCallbacks32UserCallbacks(
        threadHandle.cb)->CallSVC(0x80);
    HandleGuestContextTransition();
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    nativeInitialize
 * Signature: (Z)J
 */
bool Dynarmic_nativeInitialize() {
    std::unique_lock<std::mutex> lifecycleLock(
        nativeLifecycleMutex);
    if (nativeLifecycleState ==
            NativeLifecycleState::Running) {
        return true;
    }
    if (nativeLifecycleState ==
            NativeLifecycleState::ShuttingDown) {
        nativeLifecycleCondition.wait(
            lifecycleLock, [] {
                return nativeLifecycleState !=
                    NativeLifecycleState::ShuttingDown;
            });
    }
    if (nativeLifecycleState ==
            NativeLifecycleState::Destroyed) {
        return false;
    }
    nativeShutdownRequested.store(
        false, std::memory_order_release);
    guestProcessExitRequested.store(
        false, std::memory_order_release);
    guestProcessExitCode.store(
        0, std::memory_order_release);
    gInterpreterModeActive.store(
        false, std::memory_order_release);
#ifdef LC32_GUEST_MEMORY_WATCH_ADDRESS
    ConfigureGuestMemoryWatch();
#endif
    const ExecutionMode execMode = ResolveExecutionMode();
    if (!LC32IsJitAvailable() && execMode == ExecutionMode::Jit) {
        fprintf(stderr,
            "LC32: WARNING: JIT entitlement/debug state unavailable "
            "(CS_DEBUGGED / P_TRACED not set). On iOS 26+ TXM devices, "
            "enable JIT via StikDebug before launching.\n");
    }
    {
        uint64_t nextInstance =
            guestVmInstanceId.load(std::memory_order_relaxed) + 1u;
        if (nextInstance == 0) {
            nextInstance = 1u;
        }
        guestVmInstanceId.store(nextInstance, std::memory_order_release);
        nextGuestDirectMappingGeneration = 1u;
    }
    ResetGuestCallbackExecutor();
    ResetNativeThreadStateSlot(mainNativeThreadState);

    sharedHandle.memory = kh_init(memory);
    if(sharedHandle.memory == NULL) {
        fprintf(stderr, "kh_init memory failed\n");
        abort();
        return 0;
    }
    InvalidateGuestMemoryLookupCaches();
    int ret = kh_resize(memory, sharedHandle.memory, 0x1000);
    if(ret == -1) {
        fprintf(stderr, "kh_resize memory failed\n");
        abort();
        return 0;
    }
    struct StartupAbortGuard {
        bool armed = true;
        ~StartupAbortGuard() {
            if (armed) {
                LC32Translations::FinishStartup();
            }
        }
    } startupAbortGuard;
    sharedHandle.monitor =
        new Dynarmic::ExclusiveMonitor(
            MaxNativeGuestProcessors);
    {
        DynarmicCallbacks32 *callbacks =
            CreateDynarmicCallbacks32(sharedHandle.memory);

        Dynarmic::A32::UserConfig config;
        config.callbacks =
            DynarmicCallbacks32UserCallbacks(callbacks);
        const auto &ignoredCoprocessor =
            ArmDynarmicSharedIgnoredCoprocessor();
        for (size_t cp = 0; cp < 15; ++cp) {
            config.coprocessors[cp] = ignoredCoprocessor;
        }
        auto mainCp15 = DynarmicCallbacks32CP15(callbacks);
        config.coprocessors[15] = mainCp15;
        config.cp15_uro_ptr = &mainCp15->uro;
        config.cp15_uprw_ptr = &mainCp15->uprw;
        config.processor_id = 0;
        config.global_monitor = sharedHandle.monitor;
        config.always_little_endian = true;
        config.wall_clock_cntpct = true;
        config.check_halt_on_memory_access = true;
        //    config.page_table_pointer_mask_bits = DYN_PAGE_BITS;

        //    config.unsafe_optimizations = true;
        //    config.optimizations |= Dynarmic::OptimizationFlag::Unsafe_UnfuseFMA;
        //    config.optimizations |= Dynarmic::OptimizationFlag::Unsafe_ReducedErrorFP;

        sharedHandle.num_page_table_entries = Dynarmic::A32::UserConfig::NUM_PAGE_TABLE_ENTRIES;
        size_t size = sharedHandle.num_page_table_entries * sizeof(void*);
        sharedHandle.page_table = (void **)mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
        if(sharedHandle.page_table == MAP_FAILED) {
            fprintf(stderr, "nativeInitialize mmap failed[%s->%s:%d] size=0x%zx, errno=%d, msg=%s\n", __FILE__, __func__, __LINE__, size, errno, strerror(errno));
            sharedHandle.page_table = NULL;
        } else {
            DynarmicCallbacks32SetPageTable(
                callbacks,
                sharedHandle.num_page_table_entries,
                sharedHandle.page_table);

            // Unpredictable instructions
            config.define_unpredictable_behaviour = true;

            // Memory
            config.page_table = reinterpret_cast<std::array<std::uint8_t*, Dynarmic::A32::UserConfig::NUM_PAGE_TABLE_ENTRIES>*>(sharedHandle.page_table);
            config.absolute_offset_page_table = false;
            config.detect_misaligned_access_via_page_table = 16 | 32 | 64 | 128;
            config.only_detect_misalignment_via_page_table_on_page_boundary = true;
        }

        sharedHandle.cb = callbacks;
        const bool wantInterpreter =
            (execMode == ExecutionMode::Interpreter) ||
            (execMode == ExecutionMode::Auto && !LC32IsJitAvailable());

        auto configureInterpreterFallback = [&]() {
            config.use_interpreter = true;
            config.aot_module = LC32AotGetActiveModule();
            config.aot_image_base = LC32AotGetActiveImageBase();
            config.code_slab.reset();
            config.code_slab_max_bytes = 0;
            config.translation_cache = nullptr;
            config.compact_code_cache = false;
            config.code_cache_max_size = 0;
            config.prepare_code_cache_growth = nullptr;
            config.report_code_cache_usage = nullptr;
            config.skip_constant_memory_reads = false;
        };

        bool startedTranslations = false;
        bool appliedMainJitCache = false;
        if (wantInterpreter) {
            gInterpreterModeActive.store(true, std::memory_order_release);
            configureInterpreterFallback();
            fprintf(stderr,
                "LC32: starting clean-room A32 IR Interpreter (No-JIT mode)\n");
            LC32Launch::Mark("main-interpreter-start");
            try {
                threadHandle.jit = new Dynarmic::A32::Jit(config);
            } catch (const std::exception &e) {
                fprintf(stderr,
                    "LC32: FATAL: A32 IR Interpreter initialization failed: %s\n",
                    e.what());
                SetPendingGuestCrashMessage(
                    "A32 IR Interpreter initialization failed: %s", e.what());
                threadHandle.jit = nullptr;
            }
        } else {
            gInterpreterModeActive.store(false, std::memory_order_release);
            config.aot_module = nullptr;
            config.aot_image_base = 0;
            LC32Translations::StartStartup(config, NativeGuestThreadsEnabled());
            startedTranslations = true;
            config.skip_constant_memory_reads = (config.translation_cache != nullptr);
            LC32Launch::Mark("main-jit-start");
            ApplyMainGuestJitCacheSize(config);
            appliedMainJitCache = true;
            bool jitTrapped = false;
            bool jitException = false;
            try {
                threadHandle.jit = ConstructJitWithSigtrapGuard(config, &jitTrapped);
            } catch (const std::bad_alloc &e) {
                fprintf(stderr,
                    "LC32: Dynarmic JIT initialization threw std::bad_alloc: %s\n",
                    e.what());
                jitException = true;
                threadHandle.jit = nullptr;
            } catch (const std::exception &e) {
                fprintf(stderr,
                    "LC32: Dynarmic JIT initialization threw exception: %s\n",
                    e.what());
                jitException = true;
                threadHandle.jit = nullptr;
            }
            if ((jitTrapped || jitException || threadHandle.jit == nullptr) &&
                    execMode == ExecutionMode::Auto) {
                fprintf(stderr,
                    "LC32: JIT unavailable; automatically falling back to clean-room A32 IR Interpreter (No-JIT mode)\n");
                gInterpreterModeActive.store(true, std::memory_order_release);
                if (startedTranslations) {
                    LC32Translations::FinishStartup();
                }
                if (appliedMainJitCache) {
                    ResetSharedNativeGuestJitSlabs();
                }
                configureInterpreterFallback();
                LC32Launch::Mark("main-interpreter-start");
                try {
                    threadHandle.jit = new Dynarmic::A32::Jit(config);
                } catch (const std::exception &e) {
                    fprintf(stderr,
                        "LC32: FATAL: A32 IR Interpreter fallback initialization failed: %s\n",
                        e.what());
                    SetPendingGuestCrashMessage(
                        "A32 IR Interpreter fallback initialization failed: %s",
                        e.what());
                    threadHandle.jit = nullptr;
                }
            } else if (jitTrapped || jitException || threadHandle.jit == nullptr) {
                fprintf(stderr,
                    "LC32: FATAL: Dynarmic JIT initialization trapped on SIGTRAP "
                    "(likely brk #0xf00d on iOS 26+ TXM without StikDebug JIT enabled).\n"
                    "LC32: Please attach StikDebug or enable JIT and relaunch.\n");
                SetPendingGuestCrashMessage(
                    jitException
                        ? "JIT unavailable: exception during Dynarmic initialization (enable JIT via StikDebug)"
                        : "JIT unavailable: SIGTRAP during Dynarmic initialization (enable JIT via StikDebug)");
            }
        }
        if (threadHandle.jit == nullptr) {
            if (startedTranslations) {
                LC32Translations::FinishStartup();
            }
            if (appliedMainJitCache) {
                ResetSharedNativeGuestJitSlabs();
            }
            gInterpreterModeActive.store(false, std::memory_order_release);
            if (sharedHandle.page_table != nullptr) {
                (void)munmap(
                    sharedHandle.page_table,
                    sharedHandle.num_page_table_entries * sizeof(void *));
                sharedHandle.page_table = nullptr;
                sharedHandle.num_page_table_entries = 0;
            }
            sharedHandle.cb = nullptr;
            DestroyDynarmicCallbacks32(callbacks);
            delete sharedHandle.monitor;
            sharedHandle.monitor = nullptr;
            kh_destroy(memory, sharedHandle.memory);
            sharedHandle.memory = nullptr;
            nativeLifecycleState = NativeLifecycleState::Uninitialized;
            return false;
        }
        LC32Launch::Mark("main-jit-ready");
        threadHandle.cpsr = new DynarmicCpsr(threadHandle.jit);
        threadHandle.cb = callbacks;
        sharedHandle.fs = new LC32Filesystem();
        DynarmicCallbacks32BindJit(
            callbacks, threadHandle.jit,
            threadHandle.cpsr);
        RegisterGuestVmEpochParticipant(
            &mainGuestVmParticipant);
    }
    InitializeNativeGuestJitPools();
    LC32Launch::Mark("pools-ready");
    LC32Launch::Mark("runtime-ready");
    nativeLifecycleState =
        NativeLifecycleState::Running;
    startupAbortGuard.armed = false;
    lifecycleLock.unlock();
    nativeLifecycleCondition.notify_all();
    return true;
}

void Dynarmic_finishStartup() {
    LC32Translations::FinishStartup();
    if (!LC32IsInterpreterModeActive()) {
        StartJit26TracedMonitorIfNeeded();
    }
}

static void ReleaseMemoryBackingReference(
        t_memory_backing backing) {
    if (backing == nullptr) {
        return;
    }
    assert(backing->references != 0);
    if (--backing->references != 0) {
        return;
    }
    RetireMemoryBacking(backing);
}

static void ReleaseMemoryPageBacking(
        t_memory_page page) {
    if (page == nullptr) {
        return;
    }
    t_memory_backing backing = page->backing;
    page->backing = nullptr;
    ReleaseMemoryBackingReference(backing);
}

void Dynarmic_nativeDestroy() {
    if (nativeGuestRuntime != nullptr &&
            nativeGuestThreadId > 1) {
        /*
         * A worker cannot join itself. Ask the main host thread to perform the
         * serialized teardown when control returns from guest execution.
         */
        nativeShutdownRequested.store(
            true, std::memory_order_release);
        LC32RemoveGuestMainQueueSource();
        RequestGuestWorkqueueTimersStop();
        StopGuestCallbackExecutor();
        HaltAllGuestJits(LC32HaltReasonExit);
        InterruptDebuggerMachCalls();
        NotifyNativeDebuggerWaiters();
        NotifyNativeDebuggerCoordinator();
        return;
    }

    {
        std::unique_lock<std::mutex> lock(
            nativeLifecycleMutex);
        if (nativeLifecycleState ==
                NativeLifecycleState::Uninitialized ||
                nativeLifecycleState ==
                    NativeLifecycleState::Destroyed) {
            return;
        }
        if (nativeLifecycleState ==
                NativeLifecycleState::ShuttingDown) {
            nativeLifecycleCondition.wait(lock, [] {
                return nativeLifecycleState ==
                    NativeLifecycleState::Destroyed;
            });
            return;
        }
        nativeLifecycleState =
            NativeLifecycleState::ShuttingDown;
        nativeShutdownRequested.store(
            true, std::memory_order_release);
        nativeLifecycleCondition.notify_all();
    }
    LC32Translations::FinishStartup();
    StopJit26TracedMonitor();
    // Disable native run-loop delivery after publishing shutdown, before
    // destroying the guest JIT and its callback address space.
    LC32RemoveGuestMainQueueSource();
    StopGuestWorkqueueTimers();
    StopGuestCallbackExecutor();

    {
        std::lock_guard<std::mutex> lock(
            nativeDebugger.mutex);
        nativeDebugger.state =
            NativeDebuggerRunState::ShuttingDown;
        debuggerAllStopRequested.store(
            true, std::memory_order_release);
    }
    HaltAllGuestJits(LC32HaltReasonExit);
    DrainDebuggerMachCalls();
    NotifyNativeDebuggerWaiters();
    NotifyNativeDebuggerCoordinator();

    std::vector<NativeGuestJit *> runtimes;
    {
        std::lock_guard<std::mutex> lock(
            nativeGuestJitMutex);
        runtimes = nativeGuestJits;
    }
    for (NativeGuestJit *runtime : runtimes) {
        JoinNativeGuestJit(runtime);
    }
    for (NativeGuestJit *runtime : runtimes) {
        DestroyNativeGuestJit(runtime);
    }
    CloseAllGuestAesFileDescriptors();
    ClearGuestAioOperations();

    Dynarmic::A32::Jit *jit = threadHandle.jit;
    DynarmicCallbacks32 *cb = sharedHandle.cb;
    DynarmicCpsr *cpsr = threadHandle.cpsr;
    threadHandle = {};
    sharedHandle.cb = nullptr;
    UnregisterGuestVmEpochParticipant(
        &mainGuestVmParticipant);
    if (jit != nullptr) {
        jit->ClearCache();
        jit->Reset();
    }
    delete cpsr;
    delete jit;
    DestroyDynarmicCallbacks32(cb);
    ResetSharedNativeGuestJitSlabs();
    delete sharedHandle.fs;
    sharedHandle.fs = nullptr;

    {
        std::lock_guard<std::recursive_mutex> lock(
            guestVmMutex);
        khash_t(memory) *memory = sharedHandle.memory;
        if (memory != nullptr) {
            InvalidateGuestMemoryLookupCaches();
            for (khiter_t k = kh_begin(memory);
                    k < kh_end(memory); ++k) {
                if (kh_exist(memory, k)) {
                    t_memory_page page =
                        kh_value(memory, k);
                    ReleaseMemoryPageBacking(page);
                    free(page);
                }
            }
            kh_destroy(memory, memory);
            sharedHandle.memory = nullptr;
        }
    }
    if (sharedHandle.page_table != nullptr) {
        const size_t tableSize =
            sharedHandle.num_page_table_entries *
            sizeof(void *);
        const int result = munmap(
            sharedHandle.page_table, tableSize);
        if (result != 0) {
            fprintf(stderr,
                "munmap failed[%s->%s:%d]: "
                "page_table=%p, ret=%d\n",
                __FILE__, __func__, __LINE__,
                sharedHandle.page_table, result);
        }
        sharedHandle.page_table = nullptr;
        sharedHandle.num_page_table_entries = 0;
    }
    delete sharedHandle.monitor;
    sharedHandle.monitor = nullptr;

    std::vector<mach_port_t> threadPorts;
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        for (const GuestThreadContext &thread :
                guestThreads) {
            /*
             * The main-thread entry names the borrowed port returned by
             * pthread_mach_thread_np().  All other registry ports are
             * synthetic receive rights allocated by AllocateGuestThreadPort.
             * Destroying the borrowed pthread port violates its Mach-port
             * guard on iOS (EXC_GUARD/GUARD_EXC_MOD_REFS).
             */
            if (thread.debuggerId != 1 &&
                    MACH_PORT_VALID(thread.threadPort)) {
                threadPorts.push_back(
                    thread.threadPort);
            }
        }
        guestThreads.clear();
        guestThreadRegistryInitialized = false;
        guestCurrentThreadId = 1;
        guestNextDebuggerThreadId = 3;
        guestProcessorIdsInUse = 1;
    }
    if (MACH_PORT_VALID(guestWorkqueueThreadPort)) {
        threadPorts.push_back(
            guestWorkqueueThreadPort);
        guestWorkqueueThreadPort =
            MACH_PORT_NULL;
    }
    std::sort(threadPorts.begin(), threadPorts.end());
    threadPorts.erase(std::unique(
        threadPorts.begin(), threadPorts.end()),
        threadPorts.end());
    for (mach_port_t port : threadPorts) {
        (void)mach_port_destroy(
            mach_task_self(), port);
    }
    {
        std::lock_guard<std::mutex> lock(
            nativeGuestWaitMutex);
        nativeGuestWaiters.clear();
        nativeGuestRwlockUnlocks.clear();
        nativeGuestRwlockOverlaps.clear();
    }
    {
        std::lock_guard<std::mutex> lock(
            guestPsynchPrepostMutex);
        guestMutexPreposts.clear();
        guestConditionPreposts.clear();
    }
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestWorkqueueMutex);
        guestNativeWorkqueuePendingJobs.clear();
    }

    {
        std::lock_guard<std::mutex> lock(
            nativeDebugger.mutex);
        nativeDebugger.state =
            NativeDebuggerRunState::Disabled;
        nativeDebugger.executingWorkers = 0;
        nativeDebugger.mainExecuting = false;
    }
    nativeGuestThreadId = 0;
    nativeGuestWorkqueueHostBlockDepth = 0;
    nativeShutdownRequested.store(
        false, std::memory_order_release);
    guestProcessExitRequested.store(
        false, std::memory_order_release);
    guestProcessExitCode.store(
        0, std::memory_order_release);
    gInterpreterModeActive.store(
        false, std::memory_order_release);

    {
        std::lock_guard<std::mutex> lock(
            nativeLifecycleMutex);
        nativeLifecycleState =
            NativeLifecycleState::Destroyed;
    }
    nativeLifecycleCondition.notify_all();
}

static int ValidateGuestMunmapRangeLocked(
        u64 address, u64 size) {
    if(address & DYN_PAGE_MASK) {
        errno = EINVAL;
        return -1;
    }
    if(size == 0 || (size & DYN_PAGE_MASK)) {
        errno = EINVAL;
        return -1;
    }
    if (!GuestAddressRangeIsValid32(
            address, size)) {
        errno = EINVAL;
        return -1;
    }
    khash_t(memory) *memory = sharedHandle.memory;
    const u64 end = address + size;

    /*
     * Validate the complete range first. munmap has no fallible operation
     * after this point, so a hole must not leave the preceding pages already
     * removed.
     */
    for (u64 vaddr = address; vaddr < end;
            vaddr += DYN_PAGE_SIZE) {
        if (kh_get(memory, memory, vaddr) ==
                kh_end(memory)) {
            fprintf(stderr,
                "mem_unmap failed[%s->%s:%d]: vaddr=%p\n",
                __FILE__, __func__, __LINE__,
                reinterpret_cast<void *>(vaddr));
            errno = ENOMEM;
            return -1;
        }
    }
    return 0;
}

int ValidateGuestMunmapRange(
        u64 address, u64 size) {
    std::lock_guard<std::recursive_mutex> lock(
        guestVmMutex);
    return ValidateGuestMunmapRangeLocked(address, size);
}

int Dynarmic_munmap(u64 address, u64 size) {
    std::unique_lock<std::recursive_mutex> lock(
        guestVmMutex);
    if (ValidateGuestMunmapRangeLocked(address, size) != 0) {
        return -1;
    }
    khash_t(memory) *memory = sharedHandle.memory;
    const u64 end = address + size;

#ifdef LC32_GUEST_MEMORY_WATCH_ADDRESS
    if (GuestMemoryWatchOverlaps(
            address, static_cast<size_t>(size))) {
        const u32 pc = threadHandle.jit != nullptr
            ? threadHandle.jit->Regs()[Reg::PC] : 0;
        const u32 lr = threadHandle.jit != nullptr
            ? threadHandle.jit->Regs()[Reg::LR] : 0;
        fprintf(stderr,
            "LC32 guest memory watch mapping: op=munmap "
            "range=0x%08llx+0x%llx pc=%08x lr=%08x "
            "host_thread=%u\n",
            address, size, pc, lr,
            pthread_mach_thread_np(pthread_self()));
        if (threadHandle.jit != nullptr) {
            u32 framePointer = threadHandle.jit->Regs()[7];
            fprintf(stderr,
                "LC32 guest memory watch munmap frames:");
            for (unsigned frame = 0;
                    frame < 16 && framePointer != 0;
                    ++frame) {
                if ((framePointer & 3) != 0 ||
                        framePointer > UINT32_MAX - 8) {
                    fprintf(stderr, " invalid-fp=%08x", framePointer);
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
                    fprintf(stderr, " unreadable-fp=%08x", framePointer);
                    break;
                }
                fprintf(stderr, " %08x", returnAddress);
                if (nextFramePointer == framePointer) {
                    fprintf(stderr, " cyclic");
                    break;
                }
                framePointer = nextFramePointer;
            }
            fprintf(stderr, "\n");
        }
        LogGuestMemoryWatchConsistencyLocked("before munmap");
    }
#endif

    bool touchedDirectPage = false;
    {
        GuestVmMappingSeqWriter mappingSeq;
        InvalidateGuestMemoryLookupCaches();
        for(u64 vaddr = address; vaddr < end;
                vaddr += DYN_PAGE_SIZE) {
            u64 idx = vaddr >> DYN_PAGE_BITS;
            khiter_t k = kh_get(memory, memory, vaddr);
            if(sharedHandle.page_table && idx < sharedHandle.num_page_table_entries) {
                __atomic_store_n(
                    &sharedHandle.page_table[idx], nullptr,
                    __ATOMIC_RELEASE);
            }
            t_memory_page page = kh_value(memory, k);
            if (page != nullptr && page->generation != 0) {
                touchedDirectPage = true;
            }
            /*
             * Guest pages are 4 KiB while Apple Silicon host VM pages are
             * 16 KiB. Anonymous guest mappings therefore share one host mmap
             * backing object and release it only after every guest slice has
             * gone away. Per-slice munmap would also remove adjacent live guest
             * pages (notably the pthread structure beside a retired stack).
             */
            ClearGuestPageMaxProtLocked(vaddr);
            SetGuestPageImmutableTextLocked(vaddr, false);
            ReleaseMemoryPageBacking(page);
            free(page);
            kh_del(memory, memory, k);
        }
        if (touchedDirectPage) {
            BumpGuestDirectMappingEpochLocked();
        }
    }
    const bool anyEverExecutable =
        TakeGuestPageRangeEverExecutableLocked(address, end);
    lock.unlock();
    if (anyEverExecutable) {
        InvalidateAllGuestJits(
            static_cast<u32>(address),
            static_cast<size_t>(size));
    }
    return 0;
}

struct GuestPageReservation {
    u64 address;
    t_memory_page page;
};

static void RollbackGuestPageReservations(
        khash_t(memory) *memory,
        std::vector<GuestPageReservation>
            *reservations) {
    if (reservations == nullptr) {
        return;
    }
    for (auto iterator = reservations->rbegin();
            iterator != reservations->rend();
            ++iterator) {
        const khiter_t entry = kh_get(
            memory, memory, iterator->address);
        if (entry != kh_end(memory) &&
                kh_value(memory, entry) ==
                    iterator->page) {
            kh_del(memory, memory, entry);
        }
        free(iterator->page);
    }
    reservations->clear();
}

static bool AlignGuestAddress(
        u64 address, u64 mask, u64 *alignedAddress) {
    constexpr u64 addressSpaceSize =
        UINT64_C(1) << 32;
    const u64 adjustment =
        (mask + 1 - (address & mask)) & mask;
    if (address >= addressSpaceSize ||
            adjustment >
                addressSpaceSize - address) {
        return false;
    }
    *alignedAddress = address + adjustment;
    return *alignedAddress < addressSpaceSize;
}

static u64 Dynarmic_mem_reserve(
        u64 address, u64 size, bool fixed, u64 mask,
        std::vector<GuestPageReservation>
            *reservations) {
    std::lock_guard<std::recursive_mutex> lock(
        guestVmMutex);

    if (reservations == nullptr ||
            size == 0 ||
            (size & DYN_PAGE_MASK) != 0 ||
            mask < DYN_PAGE_MASK ||
            mask > UINT32_MAX ||
            (mask & (mask + 1)) != 0) {
        errno = EINVAL;
        return UINT64_MAX;
    }
    reservations->clear();

    /*
     * Keep anonymous allocations away from low addresses so stray pointers
     * are still easy to diagnose.  Fixed mappings are different: legacy
     * non-PIE ARM executables are linked as low as 0x1000 and must retain
     * those addresses because they have no rebase records.  Preserve only
     * the actual null-page guard for MAP_FIXED mappings.
     */
    const bool hintless = !fixed && address == 0;
    if (fixed) {
        if (address < DYN_PAGE_SIZE) {
            printf("Dynarmic_mem_reserve: refusing to reserve the null page\n");
            errno = ENOMEM;
            return UINT64_MAX;
        }
    } else if (address < 0x10000000) {
        address += 0x10000000;
    }

    if (!AlignGuestAddress(
            address, mask, &address) ||
            !GuestAddressRangeIsValid32(
                address, size)) {
        errno = fixed ? EINVAL : ENOMEM;
        return UINT64_MAX;
    }

    khash_t(memory) *memory = sharedHandle.memory;
    const u64 end = address + size;
    if (fixed) {
        for(u64 vaddr = address; vaddr < end;
                vaddr += DYN_PAGE_SIZE) {
            khiter_t k;
            if((k = kh_get(memory, memory, vaddr)) != kh_end(memory)) {
#if 0
                pthread_mutex_unlock(&mutex);
                printf("Dynarmic_mem_reserve: cannot reserve fixed address 0x%llx. It is bound to 0x%llx\n", address, kh_value(memory, k)->addr);
                return -1;
#else
                //printf("Dynarmic_mem_reserve: force-remapping at address 0x%llx\n", address);
                // FIXME: what should I really do here? Unmap will cause subsequent 3 pages (remember we're running 4k binaries on 16k) to be unmapped aswell
                //Dynarmic_munmap(vaddr, DYN_PAGE_SIZE);
#endif
            }
        }
    } else {
        /*
         * A Mach VM alignment mask constrains every candidate, not just the
         * initial hint. Restart the complete range scan after a collision:
         * advancing from a 4K page by mask + 1 alone can produce a result
         * that is not aligned to mask + 1 (for example ...9000 for a 16K
         * request), which breaks clients such as libobjc autorelease pages.
         *
         * Bias hintless allocations below 0x7F000000 so engines that assume
         * 31-bit/low-2 GiB user pointers (Corona LuaJIT, UE3, Marmalade)
         * succeed before falling back above the initial dyld stack at
         * 0x80100000.
         */
        auto scanRange = [&](u64 start, u64 limit, u64 *out) -> bool {
            u64 candidate = 0;
            if (!AlignGuestAddress(start, mask, &candidate) ||
                    candidate >= limit || size > limit - candidate) {
                return false;
            }
            for (;;) {
                bool collision = false;
                const u64 candidateEnd = candidate + size;
                for (u64 vaddr = candidate; vaddr < candidateEnd;
                        vaddr += DYN_PAGE_SIZE) {
                    if (kh_get(memory, memory, vaddr) == kh_end(memory)) {
                        continue;
                    }
                    const u64 next = vaddr + DYN_PAGE_SIZE;
                    if (!AlignGuestAddress(next, mask, &candidate) ||
                            candidate >= limit || size > limit - candidate) {
                        return false;
                    }
                    collision = true;
                    break;
                }
                if (!collision) {
                    *out = candidate;
                    return true;
                }
            }
        };
        constexpr u64 kLow2GiBLimit = UINT64_C(0x7F000000);
        constexpr u64 kHighFallbackStart = UINT64_C(0x80100000);
        constexpr u64 kAddressSpaceLimit = UINT64_C(1) << 32;
        bool found = false;
        if (hintless) {
            found = scanRange(address, kLow2GiBLimit, &address) ||
                scanRange(kHighFallbackStart, kAddressSpaceLimit, &address);
        } else {
            found = scanRange(address, kAddressSpaceLimit, &address);
        }
        if (!found) {
            errno = ENOMEM;
            return UINT64_MAX;
        }
    }

    try {
        reservations->reserve(
            static_cast<size_t>(
                size / DYN_PAGE_SIZE));
    } catch (const std::exception &) {
        errno = ENOMEM;
        return UINT64_MAX;
    }

    const u64 reservationEnd = address + size;
    for(u64 vaddr = address; vaddr < reservationEnd;
            vaddr += DYN_PAGE_SIZE) {
        khiter_t k = kh_get(
            memory, memory, vaddr);
        if (k != kh_end(memory)) {
            assert(fixed);
            continue;
        }
        t_memory_page page = static_cast<t_memory_page>(
            calloc(1, sizeof(struct memory_page)));
        if (page == nullptr) {
            RollbackGuestPageReservations(
                memory, reservations);
            errno = ENOMEM;
            return UINT64_MAX;
        }
        try {
            reservations->push_back({
                vaddr, page,
            });
        } catch (const std::exception &) {
            free(page);
            RollbackGuestPageReservations(
                memory, reservations);
            errno = ENOMEM;
            return UINT64_MAX;
        }
        int ret = 0;
        k = kh_put(memory, memory, vaddr, &ret);
        if (ret < 0 || k == kh_end(memory)) {
            RollbackGuestPageReservations(
                memory, reservations);
            errno = ENOMEM;
            return UINT64_MAX;
        }
        if (ret == 0) {
            RollbackGuestPageReservations(
                memory, reservations);
            errno = EEXIST;
            return UINT64_MAX;
        }
        kh_value(memory, k) = page;
    }

    LC32_DEBUG_PRINTF("Dynarmic_mem_reserve: 0x%llx-0x%llx\n", address, address + size);
    return address;
}

bool Dynarmic_validate_direct_mmap(
        u32 guestAddr, size_t size, void *hostAddr, uint64_t token) {
    if (hostAddr == nullptr || size == 0 || (guestAddr & DYN_PAGE_MASK) != 0 ||
            (size & DYN_PAGE_MASK) != 0 ||
            !GuestAddressRangeIsValid32(guestAddr, size)) {
        return false;
    }
    uint64_t expectedVmId = 0;
    uint64_t expectedGeneration = 0;
    DecodeDirectMappingToken(token, &expectedVmId, &expectedGeneration);
    std::lock_guard<std::recursive_mutex> lock(guestVmMutex);
    khash_t(memory) *memory = sharedHandle.memory;
    if (memory == nullptr) {
        return false;
    }
    if (expectedVmId != 0 &&
            guestVmInstanceId.load(std::memory_order_acquire) != expectedVmId) {
        return false;
    }
    const auto *hostBytes = static_cast<const uint8_t *>(hostAddr);
    const u64 end = static_cast<u64>(guestAddr) + size;
    for (u64 vaddr = guestAddr; vaddr < end; vaddr += DYN_PAGE_SIZE) {
        const khiter_t k = kh_get(memory, memory, vaddr);
        if (k == kh_end(memory)) {
            return false;
        }
        const t_memory_page page = kh_value(memory, k);
        if (page == nullptr ||
                page->backing != nullptr ||
                page->addr != hostBytes + (vaddr - guestAddr) ||
                (expectedGeneration != 0 &&
                 page->generation != expectedGeneration)) {
            return false;
        }
    }
    return true;
}

int Dynarmic_munmap_direct_tracked(
        u32 address, size_t size, void *hostAddr, uint64_t token) {
    if (hostAddr == nullptr || size == 0 || (address & DYN_PAGE_MASK) != 0 ||
            (size & DYN_PAGE_MASK) != 0 ||
            !GuestAddressRangeIsValid32(address, size)) {
        return -1;
    }
    uint64_t expectedVmId = 0;
    uint64_t expectedGeneration = 0;
    DecodeDirectMappingToken(token, &expectedVmId, &expectedGeneration);

    u32 minUnmapped = 0;
    u64 maxUnmappedEnd = 0;
    size_t unmappedBytes = 0;
    bool anyEverExecutable = false;
    {
        std::lock_guard<std::recursive_mutex> lock(guestVmMutex);
        khash_t(memory) *memory = sharedHandle.memory;
        if (memory == nullptr ||
                (expectedVmId != 0 &&
                 guestVmInstanceId.load(std::memory_order_acquire) !=
                     expectedVmId)) {
            return -1;
        }
        const auto *hostBytes = static_cast<const uint8_t *>(hostAddr);
        const u64 end = static_cast<u64>(address) + size;
        std::vector<u64> matchingPages;
        for (u64 vaddr = address; vaddr < end; vaddr += DYN_PAGE_SIZE) {
            const khiter_t k = kh_get(memory, memory, vaddr);
            if (k == kh_end(memory)) {
                continue;
            }
            const t_memory_page page = kh_value(memory, k);
            if (page != nullptr &&
                    page->backing == nullptr &&
                    page->addr == hostBytes + (vaddr - address) &&
                    (expectedGeneration == 0 ||
                     page->generation == expectedGeneration)) {
                matchingPages.push_back(vaddr);
            }
        }
        if (!matchingPages.empty()) {
            GuestVmMappingSeqWriter mappingSeq;
            InvalidateGuestMemoryLookupCaches();
            for (u64 vaddr : matchingPages) {
                const khiter_t k = kh_get(memory, memory, vaddr);
                if (k == kh_end(memory)) {
                    continue;
                }
                const u64 idx = vaddr >> DYN_PAGE_BITS;
                if (sharedHandle.page_table != nullptr &&
                        idx < sharedHandle.num_page_table_entries) {
                    __atomic_store_n(
                        &sharedHandle.page_table[idx], nullptr,
                        __ATOMIC_RELEASE);
                }
                ClearGuestPageMaxProtLocked(vaddr);
                SetGuestPageImmutableTextLocked(vaddr, false);
                if (TakeGuestPageRangeEverExecutableLocked(
                        vaddr, vaddr + DYN_PAGE_SIZE)) {
                    anyEverExecutable = true;
                }
                t_memory_page page = kh_value(memory, k);
                free(page);
                kh_del(memory, memory, k);
                if (unmappedBytes == 0) {
                    minUnmapped = static_cast<u32>(vaddr);
                }
                maxUnmappedEnd = vaddr + DYN_PAGE_SIZE;
                unmappedBytes += DYN_PAGE_SIZE;
            }
            BumpGuestDirectMappingEpochLocked();
        }
    }
    if (unmappedBytes != 0 && anyEverExecutable) {
        InvalidateAllGuestJits(
            minUnmapped, static_cast<size_t>(maxUnmappedEnd - minUnmapped));
    }
    return unmappedBytes != 0 ? 0 : -1;
}

u32 Dynarmic_direct_mmap_tracked(
        u32 address, size_t size, int prot, int flags,
        void *hostAddr, off_t offset, uint64_t *outToken) {
    if (outToken != nullptr) {
        *outToken = 0;
    }
    std::unique_lock<std::recursive_mutex> lock(
        guestVmMutex);
    if(address & DYN_PAGE_MASK) {
        errno = EINVAL;
        return -1;
    }
    if(size == 0 || (size & DYN_PAGE_MASK)) {
        errno = EINVAL;
        return -1;
    }
    if (!GuestProtectionIsValid(prot) ||
            !GuestAddressRangeIsValid32(
                address, size)) {
        errno = EINVAL;
        return UINT32_MAX;
    }

    khash_t(memory) *memory = sharedHandle.memory;
    std::vector<GuestPageReservation>
        reservations;
    const u64 reservedAddress =
        Dynarmic_mem_reserve(
            address, size, flags & MAP_FIXED,
            DYN_PAGE_MASK, &reservations);
    if(reservedAddress == UINT64_MAX) {
        fprintf(stderr, "reserve failed[%s->%s:%d]: addr=0x%x\n", __FILE__, __func__, __LINE__, address);
        return UINT32_MAX;
    }
    address = static_cast<u32>(reservedAddress);
    {
        GuestVmMappingSeqWriter mappingSeq;
        InvalidateGuestMemoryLookupCaches();
        bool touchedDirectPage = false;

        const uint64_t vmId = guestVmInstanceId.load(std::memory_order_acquire);
        const uint64_t generation =
            nextGuestDirectMappingGeneration++ & kDirectMappingGenerationMask;
        const uint64_t effectiveGeneration = generation != 0 ? generation : 1u;

        const u64 end = reservedAddress + size;
        for(u64 vaddr = reservedAddress; vaddr < end;
                vaddr += DYN_PAGE_SIZE) {
            u64 idx = vaddr >> DYN_PAGE_BITS;

            void *addr = reinterpret_cast<void *>(
                reinterpret_cast<u64>(hostAddr) + static_cast<u64>(offset) +
                    vaddr - reservedAddress);
            t_memory_page page = kh_value(memory, kh_get(memory, memory, vaddr));
            t_memory_backing oldBacking =
                page->backing;
            if (page->generation != 0) {
                touchedDirectPage = true;
            }
            page->addr = addr;
            page->perms = prot;
            page->enforceDataPermissions =
                (prot & PROT_READ) == 0;
            page->backing = nullptr;
            page->generation = effectiveGeneration;
            SetGuestPageMaxProtLocked(vaddr, VM_PROT_ALL);
            if ((prot & PROT_EXEC) != 0) {
                MarkGuestPageEverExecutableLocked(vaddr);
            }
            SetGuestPageImmutableTextLocked(
                vaddr,
                (prot & (PROT_READ | PROT_WRITE | PROT_EXEC)) ==
                    (PROT_READ | PROT_EXEC));
            if(sharedHandle.page_table && idx < sharedHandle.num_page_table_entries) {
                __atomic_store_n(
                    &sharedHandle.page_table[idx],
                    GuestPageTablePointer(vaddr, page),
                    __ATOMIC_RELEASE);
            }
            ReleaseMemoryBackingReference(
                oldBacking);
        }
        if (touchedDirectPage) {
            BumpGuestDirectMappingEpochLocked();
        }
        if (outToken != nullptr) {
            *outToken = EncodeDirectMappingToken(vmId, effectiveGeneration);
        }
    }
    reservations.clear();
    lock.unlock();
    InvalidateAllGuestJits(
        address, static_cast<size_t>(size));
    return address;
}

u32 Dynarmic_direct_mmap(
        u32 address, u64 size, int protection,
        int flags, void *src, u64 off) {
    return Dynarmic_direct_mmap_tracked(
        address, static_cast<size_t>(size), protection, flags,
        src, static_cast<off_t>(off), nullptr);
}

u32 Dynarmic_mmap(
        u32 address, u64 size, int protection,
        int flags, int fildes, u64 off, u64 mask,
        bool purgable) {
    std::unique_lock<std::recursive_mutex> lock(
        guestVmMutex);
    if(address & DYN_PAGE_MASK) {
        errno = EINVAL;
        return -1;
    }
    if(size == 0 || (size & DYN_PAGE_MASK)) {
        errno = EINVAL;
        return -1;
    }
    if (!GuestProtectionIsValid(protection) ||
            !GuestAddressRangeIsValid32(
                address, size)) {
        errno = EINVAL;
        return UINT32_MAX;
    }
    khash_t(memory) *memory = sharedHandle.memory;
    std::vector<GuestPageReservation>
        reservations;
    const u64 reservedAddress =
        Dynarmic_mem_reserve(
            address, size, flags & MAP_FIXED,
            mask, &reservations);
    if(reservedAddress == UINT64_MAX) {
        fprintf(stderr, "reserve failed[%s->%s:%d]: addr=0x%x\n", __FILE__, __func__, __LINE__, address);
        return UINT32_MAX;
    }
    address = static_cast<u32>(reservedAddress);

    const int guestProtection = protection;
    const bool debuggerWritableExecutableFile =
        (guestProtection & PROT_EXEC) != 0 &&
        fildes != -1 && size > 0x1000 && off == 0;
    if (debuggerWritableExecutableFile) {
        flags |= MAP_PRIVATE;
        flags &= ~MAP_SHARED;
    }

    off_t aligned_off = off & ~(PAGE_SIZE-1);
    const size_t mappingSize = size + (off - aligned_off);
    int hostProtection =
        HostProtectionForGuestPermissions(
            guestProtection);
    /*
     * Keep owned anonymous storage readable/writable so debugger and syscall
     * copyin/copyout helpers never take a host protection fault. Initial
     * read-bearing mappings intentionally retain the historical page-table
     * fast path for dyld/shared-cache performance, so their data permissions
     * are compatibility-mode rather than strict. PROT_NONE/write-only
     * mappings and every explicit mprotect transition use callbacks for
     * strict guest data permissions. Executable file mappings are made
     * private and writable solely so software breakpoints can patch them.
     */
    if ((flags & MAP_ANONYMOUS) != 0) {
        hostProtection |= PROT_READ | PROT_WRITE;
    }
    if (debuggerWritableExecutableFile) {
        hostProtection |= PROT_READ | PROT_WRITE;
    }
    void *mappingAddress = MAP_FAILED;
    if (purgable) {
        /*
         * mmap() creates a non-purgeable VM object. Guest mach_vm_allocate
         * requests carrying VM_FLAGS_PURGABLE therefore need a real Mach VM
         * allocation, otherwise their subsequent vm_purgable_control trap
         * would always fail with KERN_INVALID_ARGUMENT.
         */
        if ((flags & MAP_ANONYMOUS) == 0 || fildes != -1 ||
                aligned_off != 0) {
            errno = EINVAL;
        } else {
            vm_address_t purgableAddress = 0;
            const kern_return_t result = vm_allocate(
                mach_task_self(), &purgableAddress, mappingSize,
                VM_FLAGS_ANYWHERE | VM_FLAGS_PURGABLE);
            if (result == KERN_SUCCESS) {
                mappingAddress = reinterpret_cast<void *>(
                    purgableAddress);
            } else {
                errno = result == KERN_NO_SPACE ||
                        result == KERN_RESOURCE_SHORTAGE
                    ? ENOMEM : EINVAL;
            }
        }
    } else {
        mappingAddress = mmap(
            NULL, mappingSize, hostProtection,
            flags & ~MAP_FIXED, fildes, aligned_off);
    }
    if(mappingAddress == MAP_FAILED) {
        fprintf(stderr, "mmap failed[%s->%s:%d]: addr=%p\n", __FILE__, __func__, __LINE__, mappingAddress);
        RollbackGuestPageReservations(
            memory, &reservations);
        return UINT32_MAX;
    }
    t_memory_backing backing =
        static_cast<t_memory_backing>(
            calloc(1, sizeof(struct memory_backing)));
    if (backing == nullptr) {
        (void)munmap(mappingAddress, mappingSize);
        RollbackGuestPageReservations(
            memory, &reservations);
        errno = ENOMEM;
        return UINT32_MAX;
    }
    backing->addr = mappingAddress;
    backing->size = mappingSize;
    backing->references = size / DYN_PAGE_SIZE;
    backing->hostProtection = hostProtection;
    u64 addr = reinterpret_cast<u64>(mappingAddress) +
        (off - aligned_off);

    LC32_DEBUG_PRINTF("DBG: mmaping host 0x%llx to 0x%x\n", addr, address);

#ifdef LC32_GUEST_MEMORY_WATCH_ADDRESS
    if (GuestMemoryWatchOverlaps(
            reservedAddress, static_cast<size_t>(size))) {
        const u32 pc = threadHandle.jit != nullptr
            ? threadHandle.jit->Regs()[Reg::PC] : 0;
        const u32 lr = threadHandle.jit != nullptr
            ? threadHandle.jit->Regs()[Reg::LR] : 0;
        fprintf(stderr,
            "LC32 guest memory watch mapping: op=mmap "
            "range=0x%08llx+0x%llx prot=0x%x flags=0x%x "
            "pc=%08x lr=%08x host_thread=%u\n",
            reservedAddress, size, guestProtection, flags,
            pc, lr, pthread_mach_thread_np(pthread_self()));
    }
#endif

    const u64 end = reservedAddress + size;
    {
        GuestVmMappingSeqWriter mappingSeq;
        bool touchedDirectPage = false;
        InvalidateGuestMemoryLookupCaches();
        for(u64 vaddr = reservedAddress; vaddr < end;
                vaddr += DYN_PAGE_SIZE) {
            u64 idx = vaddr >> DYN_PAGE_BITS;

            t_memory_page page = kh_value(memory, kh_get(memory, memory, vaddr));
            t_memory_backing oldBacking =
                page->backing;
            if (page->generation != 0) {
                touchedDirectPage = true;
            }
            page->addr = (void *)addr;
            page->perms = guestProtection;
            /*
             * Read-only shared-cache ranges are performance-critical and were
             * historically direct-mapped. Keep that initial compatibility path;
             * PROT_NONE/write-only pages and every explicit mprotect transition
             * use callbacks for strict per-4K data permissions.
             */
            page->enforceDataPermissions =
                (guestProtection & PROT_READ) == 0;
            page->backing = backing;
            page->generation = 0;
            SetGuestPageMaxProtLocked(vaddr, VM_PROT_ALL);
            if ((guestProtection & PROT_EXEC) != 0) {
                MarkGuestPageEverExecutableLocked(vaddr);
            }
            SetGuestPageImmutableTextLocked(
                vaddr,
                (guestProtection & (PROT_READ | PROT_WRITE | PROT_EXEC)) ==
                    (PROT_READ | PROT_EXEC));
            if(sharedHandle.page_table && idx < sharedHandle.num_page_table_entries) {
                __atomic_store_n(
                    &sharedHandle.page_table[idx],
                    GuestPageTablePointer(vaddr, page),
                    __ATOMIC_RELEASE);
            } else {
                // 0xffffff80001f0000ULL: 0x10000
            }
            ReleaseMemoryBackingReference(
                oldBacking);

            addr += DYN_PAGE_SIZE;
        }
        if (touchedDirectPage) {
            BumpGuestDirectMappingEpochLocked();
        }
    }
    reservations.clear();
#ifdef LC32_GUEST_MEMORY_WATCH_ADDRESS
    if (GuestMemoryWatchOverlaps(
            reservedAddress, static_cast<size_t>(size))) {
        LogGuestMemoryWatchConsistencyLocked("after mmap");
    }
#endif
    lock.unlock();
    InvalidateAllGuestJits(
        address, static_cast<size_t>(size));
    return address;
}

kern_return_t Dynarmic_vm_remap(u32 *address, u32 size, u32 mask,
        int flags, u32 source, boolean_t copy, vm_prot_t *protection) {
    // A memcpy cannot implement shared aliases (notably mirrored ring buffers).
    // Truncate Thumb-tagged/unaligned source addresses to their page base
    // without inflating the page count, and permit PROT_EXEC aliases (with
    // guest JIT invalidation below) so libobjc imp_implementationWithBlock works.
    if(copy) return KERN_NOT_SUPPORTED;
    const u64 sourcePageBase = static_cast<u64>(source) & ~u64(DYN_PAGE_MASK);
    const u64 alignment = u64(mask) | DYN_PAGE_MASK;
    const bool anywhere = (flags & VM_FLAGS_ANYWHERE) != 0;
    const bool overwrite = (flags & VM_FLAGS_OVERWRITE) != 0;
    if((flags & ~(VM_FLAGS_ANYWHERE | VM_FLAGS_OVERWRITE)) ||
            (anywhere && overwrite) || (alignment & (alignment + 1)))
        return KERN_INVALID_ARGUMENT;
    const u64 length = (u64(size) + DYN_PAGE_MASK) & ~u64(DYN_PAGE_MASK);
    const u64 destination = anywhere ? 0 : (*address & ~u64(DYN_PAGE_MASK));
    if(!length) return KERN_INVALID_ARGUMENT;
    if(!GuestAddressRangeIsValid32(sourcePageBase, length)) return KERN_INVALID_ADDRESS;
    if(!GuestAddressRangeIsValid32(destination, length) ||
            (!anywhere && (destination < DYN_PAGE_SIZE || (destination & alignment))))
        return KERN_NO_SPACE;

    std::unique_lock<std::recursive_mutex> lock(guestVmMutex);
    khash_t(memory) *memory = sharedHandle.memory;
    if(!memory) return KERN_INVALID_ADDRESS;
    std::vector<struct memory_page> pages;
    try { pages.resize(length / DYN_PAGE_SIZE); }
    catch(const std::exception &) { return KERN_RESOURCE_SHORTAGE; }
    vm_prot_t commonProtection = VM_PROT_ALL;
    for(size_t index = 0; index < pages.size(); ++index) {
        const khiter_t key = kh_get(memory, memory, sourcePageBase + index * DYN_PAGE_SIZE);
        if(key == kh_end(memory) || !kh_value(memory, key) ||
                !kh_value(memory, key)->addr) return KERN_INVALID_ADDRESS;
        pages[index] = *kh_value(memory, key);
        if(!pages[index].backing)
            return KERN_NOT_SUPPORTED;
        commonProtection &= pages[index].perms;
    }
    if(!anywhere && !overwrite) {
        for(u64 page = destination; page < destination + length; page += DYN_PAGE_SIZE)
            if(kh_get(memory, memory, page) != kh_end(memory)) return KERN_NO_SPACE;
    }

    std::vector<GuestPageReservation> reservations;
    const u64 mapped = Dynarmic_mem_reserve(destination, length, !anywhere,
        alignment, &reservations);
    if(mapped == UINT64_MAX) return KERN_NO_SPACE;
    // Retain every source first: an overlapping overwrite may release the
    // original mappings while later pages still refer to those same backings.
    for(const auto &page : pages) ++page.backing->references;
    {
        GuestVmMappingSeqWriter mappingSeq;
        bool touchedDirectPage = false;
        InvalidateGuestMemoryLookupCaches();
        for(size_t index = 0; index < pages.size(); ++index) {
            const u64 guestAddress = mapped + index * DYN_PAGE_SIZE;
            const u64 sourceAddress = sourcePageBase + index * DYN_PAGE_SIZE;
            t_memory_page page = kh_value(memory, kh_get(memory, memory, guestAddress));
            if (page->generation != 0) {
                touchedDirectPage = true;
            }
            t_memory_backing previous = page->backing;
            *page = pages[index];
            page->enforceDataPermissions = true;
            page->generation = 0;
            SetGuestPageMaxProtLocked(
                guestAddress, GetGuestPageMaxProtLocked(sourceAddress));
            if ((page->perms & PROT_EXEC) != 0) {
                MarkGuestPageEverExecutableLocked(guestAddress);
            }
            SetGuestPageImmutableTextLocked(guestAddress, false);
            const u64 tableIndex = guestAddress >> DYN_PAGE_BITS;
            if(sharedHandle.page_table && tableIndex < sharedHandle.num_page_table_entries)
                __atomic_store_n(&sharedHandle.page_table[tableIndex],
                    GuestPageTablePointer(guestAddress, page), __ATOMIC_RELEASE);
            ReleaseMemoryBackingReference(previous);
        }
        if (touchedDirectPage) {
            BumpGuestDirectMappingEpochLocked();
        }
    }
    reservations.clear();
    *address = static_cast<u32>(mapped);
    *protection = commonProtection;
    lock.unlock();
    InvalidateAllGuestJits(*address, static_cast<size_t>(length));
    return KERN_SUCCESS;
}

int Dynarmic_mprotect(u64 address, u64 size, int perms) {
    std::unique_lock<std::recursive_mutex> lock(
        guestVmMutex);
    if(address & DYN_PAGE_MASK) {
        errno = EINVAL;
        return -1;
    }
    if(size == 0 || (size & DYN_PAGE_MASK)) {
        errno = EINVAL;
        return -1;
    }
    if (!GuestProtectionIsValid(perms)) {
        errno = EINVAL;
        return -1;
    }
    if (size > UINT64_MAX - address) {
        errno = EINVAL;
        return -1;
    }
    if (!GuestAddressRangeIsValid32(
            address, size)) {
        errno = EINVAL;
        return -1;
    }

    struct ProtectedPage {
        u64 address;
        t_memory_page page;
    };
    struct BackingProtectionUpdate {
        t_memory_backing backing;
        int requiredHostProtection;
    };

    khash_t(memory) *memory = sharedHandle.memory;
    std::vector<ProtectedPage> pages;
    std::vector<BackingProtectionUpdate>
        backingUpdates;
    std::unordered_map<t_memory_backing, size_t>
        backingUpdateIndices;

    try {
        pages.reserve(
            static_cast<size_t>(
                size / DYN_PAGE_SIZE));
        for(u64 vaddr = address;
                vaddr < address + size;
                vaddr += DYN_PAGE_SIZE) {
            khiter_t k = kh_get(
                memory, memory, vaddr);
            if(k == kh_end(memory)) {
                fprintf(stderr,
                    "mem_protect failed[%s->%s:%d]: "
                    "vaddr=%p\n",
                    __FILE__, __func__, __LINE__,
                    reinterpret_cast<void *>(vaddr));
                errno = ENOMEM;
                return -1;
            }
            t_memory_page page =
                kh_value(memory, k);
            if ((perms & ~GetGuestPageMaxProtLocked(vaddr)) != 0) {
                errno = EACCES;
                return -1;
            }
            pages.push_back({vaddr, page});
            if (page->backing == nullptr) {
                continue;
            }
            const auto insertion =
                backingUpdateIndices.emplace(
                    page->backing,
                    backingUpdates.size());
            if (insertion.second) {
                backingUpdates.push_back({
                    page->backing,
                    page->backing->hostProtection |
                        HostProtectionForGuestPermissions(
                            perms),
                });
            }
        }
    } catch (const std::exception &) {
        errno = ENOMEM;
        return -1;
    }

    /*
     * Remove fast-path pointers before changing permissions. Any new access
     * then enters a callback and waits on guestVmMutex until the operation is
     * committed or rolled back.
     */
    GuestVmMappingSeqWriter mappingSeq;
    InvalidateGuestMemoryLookupCaches();
    for (const ProtectedPage &protectedPage :
            pages) {
        const u64 index =
            protectedPage.address >> DYN_PAGE_BITS;
        if (sharedHandle.page_table != nullptr &&
                index <
                    sharedHandle.num_page_table_entries) {
            __atomic_store_n(
                &sharedHandle.page_table[index],
                nullptr, __ATOMIC_RELEASE);
        }
    }

    /*
     * Host protections are widened when a guest page gains permissions, but
     * are never narrowed. Per-page guest permissions are enforced by the
     * page table/callback layer. This is intentional: one 16 KiB host page
     * can contain four independently protected 4 KiB guest pages, and
     * revoking the host page could crash another guest thread that already
     * loaded its fast-path pointer.
     */
    for (const BackingProtectionUpdate &update :
            backingUpdates) {
        if (update.requiredHostProtection ==
                update.backing->hostProtection) {
            continue;
        }
        if (mprotect(
                update.backing->addr,
                update.backing->size,
                update.requiredHostProtection) != 0) {
            const int savedErrno = errno;
            for (const ProtectedPage &protectedPage :
                    pages) {
                const u64 index =
                    protectedPage.address >>
                        DYN_PAGE_BITS;
                if (sharedHandle.page_table != nullptr &&
                        index <
                            sharedHandle
                                .num_page_table_entries) {
                    __atomic_store_n(
                        &sharedHandle
                            .page_table[index],
                        GuestPageTablePointer(
                            protectedPage.address,
                            protectedPage.page),
                        __ATOMIC_RELEASE);
                }
            }
            errno = savedErrno;
            return -1;
        }
        update.backing->hostProtection =
            update.requiredHostProtection;
    }

    for (const ProtectedPage &protectedPage :
            pages) {
        protectedPage.page->perms = perms;
        protectedPage.page->enforceDataPermissions =
            true;
        if ((perms & PROT_EXEC) != 0) {
            MarkGuestPageEverExecutableLocked(protectedPage.address);
        }
        SetGuestPageImmutableTextLocked(
            protectedPage.address,
            (perms & (PROT_READ | PROT_WRITE | PROT_EXEC)) ==
                (PROT_READ | PROT_EXEC));
        const u64 index =
            protectedPage.address >> DYN_PAGE_BITS;
        if (sharedHandle.page_table != nullptr &&
                index <
                    sharedHandle.num_page_table_entries) {
            __atomic_store_n(
                &sharedHandle.page_table[index],
                GuestPageTablePointer(
                    protectedPage.address,
                    protectedPage.page),
                __ATOMIC_RELEASE);
        }
    }
    lock.unlock();
    InvalidateAllGuestJits(
        static_cast<u32>(address),
        static_cast<size_t>(size));
    return 0;
}

#ifdef __cplusplus
} // extern "C"
#endif

namespace {

struct GuestMemoryEntry {
    struct PageRef {
        void *addr = nullptr;
        t_memory_backing backing = nullptr;
        int perms = VM_PROT_READ | VM_PROT_WRITE;
        int maxProt = VM_PROT_ALL;
    };
    std::vector<PageRef> pages;
    u64 size = 0;
    vm_prot_t maxProt = VM_PROT_ALL;
    mach_port_name_t port = MACH_PORT_NULL;
};

std::mutex guestMemoryEntriesMutex;
std::unordered_map<mach_port_name_t, GuestMemoryEntry> guestMemoryEntries;

void ReleaseGuestMemoryEntryResources(GuestMemoryEntry &entry) {
    if (!entry.pages.empty()) {
        std::lock_guard<std::recursive_mutex> vmLock(guestVmMutex);
        for (GuestMemoryEntry::PageRef &ref : entry.pages) {
            ReleaseMemoryBackingReference(ref.backing);
            ref.backing = nullptr;
        }
        entry.pages.clear();
    }
}

} // namespace

void OnGuestMachPortDestroyed(mach_port_name_t port) {
    if (!MACH_PORT_VALID(port)) {
        return;
    }
    GuestMemoryEntry removed;
    bool found = false;
    {
        std::lock_guard<std::mutex> lock(guestMemoryEntriesMutex);
        const auto it = guestMemoryEntries.find(port);
        if (it != guestMemoryEntries.end()) {
            removed = std::move(it->second);
            guestMemoryEntries.erase(it);
            found = true;
        }
    }
    if (found) {
        ReleaseGuestMemoryEntryResources(removed);
    }
}

void OnGuestMachPortDeallocated(mach_port_name_t port) {
    if (!MACH_PORT_VALID(port)) {
        return;
    }
    mach_port_urefs_t sendRefs = 0;
    bool shouldDestroy = false;
    GuestMemoryEntry removed;
    {
        std::lock_guard<std::mutex> lock(guestMemoryEntriesMutex);
        const auto it = guestMemoryEntries.find(port);
        if (it == guestMemoryEntries.end()) {
            return;
        }
        if (mach_port_get_refs(
                mach_task_self(), port,
                MACH_PORT_RIGHT_SEND, &sendRefs) != KERN_SUCCESS ||
                sendRefs == 0) {
            removed = std::move(it->second);
            guestMemoryEntries.erase(it);
            shouldDestroy = true;
        }
    }
    if (shouldDestroy) {
        ReleaseGuestMemoryEntryResources(removed);
        (void)mach_port_destroy(mach_task_self(), port);
    }
}

kern_return_t GuestMakeMemoryEntry64(
        mach_port_t targetTask, u64 *inOutSize, u64 offset,
        vm_prot_t permission, mach_port_name_t parentEntry,
        mach_port_name_t *outPort) {
    if (!inOutSize || !outPort) {
        return KERN_INVALID_ARGUMENT;
    }
    if (targetTask != mach_task_self()) {
        return KERN_INVALID_ARGUMENT;
    }
    constexpr vm_prot_t kNamedCreate = 0x020000;
    constexpr vm_prot_t kVmCopy = 0x200000;
    const vm_prot_t requestedProt = permission & VM_PROT_ALL;
    const bool namedCreate = (permission & kNamedCreate) != 0;
    const bool makeCopy = (permission & kVmCopy) != 0;

    if (*inOutSize == 0 || *inOutSize > UINT32_MAX) {
        return KERN_INVALID_ARGUMENT;
    }
    const u64 roundedSize =
        (*inOutSize + DYN_PAGE_MASK) & ~u64(DYN_PAGE_MASK);
    const size_t pageCount = static_cast<size_t>(roundedSize / DYN_PAGE_SIZE);
    if (pageCount == 0) {
        return KERN_INVALID_ARGUMENT;
    }

    GuestMemoryEntry entry;
    entry.size = roundedSize;
    entry.maxProt = requestedProt != 0 ? requestedProt : VM_PROT_ALL;
    entry.pages.reserve(pageCount);

    if (MACH_PORT_VALID(parentEntry)) {
        std::lock_guard<std::mutex> lock(guestMemoryEntriesMutex);
        const auto it = guestMemoryEntries.find(parentEntry);
        if (it == guestMemoryEntries.end()) {
            return KERN_INVALID_ARGUMENT;
        }
        const GuestMemoryEntry &parent = it->second;
        if ((offset & DYN_PAGE_MASK) != 0 ||
                offset >= parent.size ||
                roundedSize > parent.size - offset) {
            return KERN_INVALID_ARGUMENT;
        }
        const size_t startIndex = static_cast<size_t>(offset / DYN_PAGE_SIZE);
        std::lock_guard<std::recursive_mutex> vmLock(guestVmMutex);
        for (size_t i = 0; i < pageCount; ++i) {
            const auto &src = parent.pages[startIndex + i];
            if (!src.backing) {
                ReleaseGuestMemoryEntryResources(entry);
                return KERN_FAILURE;
            }
            ++src.backing->references;
            entry.pages.push_back(src);
        }
        entry.maxProt = parent.maxProt &
            (requestedProt != 0 ? requestedProt : VM_PROT_ALL);
    } else if (namedCreate) {
        const size_t hostSize =
            (roundedSize + PAGE_SIZE - 1) & ~static_cast<size_t>(PAGE_SIZE - 1);
        void *mapping = mmap(
            nullptr, hostSize, PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (mapping == MAP_FAILED) {
            return KERN_RESOURCE_SHORTAGE;
        }
        t_memory_backing backing = static_cast<t_memory_backing>(
            calloc(1, sizeof(struct memory_backing)));
        if (!backing) {
            (void)munmap(mapping, hostSize);
            return KERN_RESOURCE_SHORTAGE;
        }
        backing->addr = mapping;
        backing->size = hostSize;
        backing->references = pageCount;
        backing->hostProtection = PROT_READ | PROT_WRITE;
        auto *cursor = static_cast<uint8_t *>(mapping);
        for (size_t i = 0; i < pageCount; ++i) {
            entry.pages.push_back({
                cursor + i * DYN_PAGE_SIZE,
                backing,
                entry.maxProt,
                entry.maxProt,
            });
        }
    } else {
        if ((offset & DYN_PAGE_MASK) != 0 ||
                !GuestAddressRangeIsValid32(offset, roundedSize)) {
            return KERN_INVALID_ADDRESS;
        }
        std::lock_guard<std::recursive_mutex> vmLock(guestVmMutex);
        khash_t(memory) *memory = sharedHandle.memory;
        if (!memory) {
            return KERN_INVALID_ADDRESS;
        }
        if (makeCopy) {
            const size_t hostSize =
                (roundedSize + PAGE_SIZE - 1) & ~static_cast<size_t>(PAGE_SIZE - 1);
            void *mapping = mmap(
                nullptr, hostSize, PROT_READ | PROT_WRITE,
                MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
            if (mapping == MAP_FAILED) {
                return KERN_RESOURCE_SHORTAGE;
            }
            t_memory_backing backing = static_cast<t_memory_backing>(
                calloc(1, sizeof(struct memory_backing)));
            if (!backing) {
                (void)munmap(mapping, hostSize);
                return KERN_RESOURCE_SHORTAGE;
            }
            backing->addr = mapping;
            backing->size = hostSize;
            backing->references = pageCount;
            backing->hostProtection = PROT_READ | PROT_WRITE;
            auto *cursor = static_cast<uint8_t *>(mapping);
            for (size_t i = 0; i < pageCount; ++i) {
                const u64 vaddr = offset + i * DYN_PAGE_SIZE;
                const khiter_t k = kh_get(memory, memory, vaddr);
                if (k == kh_end(memory) || !kh_value(memory, k) ||
                        !kh_value(memory, k)->addr) {
                    ReleaseMemoryBackingReference(backing);
                    return KERN_INVALID_ADDRESS;
                }
                const t_memory_page src = kh_value(memory, k);
                memcpy(cursor + i * DYN_PAGE_SIZE, src->addr, DYN_PAGE_SIZE);
                entry.pages.push_back({
                    cursor + i * DYN_PAGE_SIZE,
                    backing,
                    src->perms,
                    GetGuestPageMaxProtLocked(vaddr),
                });
            }
        } else {
            for (size_t i = 0; i < pageCount; ++i) {
                const u64 vaddr = offset + i * DYN_PAGE_SIZE;
                const khiter_t k = kh_get(memory, memory, vaddr);
                if (k == kh_end(memory) || !kh_value(memory, k) ||
                        !kh_value(memory, k)->addr) {
                    ReleaseGuestMemoryEntryResources(entry);
                    return KERN_INVALID_ADDRESS;
                }
                const t_memory_page src = kh_value(memory, k);
                if (!src->backing) {
                    ReleaseGuestMemoryEntryResources(entry);
                    return KERN_NOT_SUPPORTED;
                }
                ++src->backing->references;
                entry.pages.push_back({
                    src->addr,
                    src->backing,
                    src->perms,
                    GetGuestPageMaxProtLocked(vaddr),
                });
            }
        }
    }

    mach_port_name_t port = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(
        mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
    if (kr != KERN_SUCCESS) {
        ReleaseGuestMemoryEntryResources(entry);
        return kr;
    }
    kr = mach_port_insert_right(
        mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
    if (kr != KERN_SUCCESS) {
        (void)mach_port_destroy(mach_task_self(), port);
        ReleaseGuestMemoryEntryResources(entry);
        return kr;
    }
    entry.port = port;
    {
        std::lock_guard<std::mutex> lock(guestMemoryEntriesMutex);
        guestMemoryEntries.emplace(port, std::move(entry));
    }
    *inOutSize = roundedSize;
    *outPort = port;
    return KERN_SUCCESS;
}

kern_return_t GuestVmMapEntry(
        mach_port_t targetTask, u64 *inOutAddress, u64 size,
        u64 mask, int flags, mach_port_name_t entryPort,
        u64 offset, boolean_t copy, vm_prot_t curProt,
        vm_prot_t maxProt, vm_inherit_t inheritance) {
    if (!inOutAddress || targetTask != mach_task_self()) {
        return KERN_INVALID_ARGUMENT;
    }
    if (inheritance < VM_INHERIT_SHARE || inheritance > VM_INHERIT_NONE) {
        return KERN_INVALID_ARGUMENT;
    }
    if (!GuestProtectionIsValid(curProt) || !GuestProtectionIsValid(maxProt)) {
        return KERN_INVALID_ARGUMENT;
    }
    if ((curProt & ~maxProt) != 0) {
        return KERN_INVALID_ARGUMENT;
    }
    if (size == 0) {
        return KERN_INVALID_ARGUMENT;
    }
    if (size > UINT64_MAX - DYN_PAGE_MASK) {
        return KERN_NO_SPACE;
    }
    const u64 length = (size + DYN_PAGE_MASK) & ~u64(DYN_PAGE_MASK);
    const bool anywhere = (flags & VM_FLAGS_ANYWHERE) != 0;
    const bool overwrite = (flags & VM_FLAGS_OVERWRITE) != 0;
    const u64 alignment = mask ? (mask | DYN_PAGE_MASK) : DYN_PAGE_MASK;
    if (alignment & (alignment + 1)) {
        return KERN_INVALID_ARGUMENT;
    }
    const u64 requestedAddr = anywhere ? 0 : (*inOutAddress & ~u64(DYN_PAGE_MASK));
    if (!GuestAddressRangeIsValid32(requestedAddr, length)) {
        return KERN_NO_SPACE;
    }

    if (!MACH_PORT_VALID(entryPort)) {
        // Anonymous vm_map / mach_vm_map.
        u32 result = UINT32_MAX;
        if (!anywhere && !overwrite) {
            std::lock_guard<std::recursive_mutex> vmLock(guestVmMutex);
            khash_t(memory) *memory = sharedHandle.memory;
            if (!memory) {
                return KERN_INVALID_ADDRESS;
            }
            for (u64 p = requestedAddr; p < requestedAddr + length;
                    p += DYN_PAGE_SIZE) {
                if (kh_get(memory, memory, p) != kh_end(memory)) {
                    return KERN_NO_SPACE;
                }
            }
            result = Dynarmic_mmap(
                static_cast<u32>(requestedAddr), length, curProt,
                MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0,
                alignment, (flags & VM_FLAGS_PURGABLE) != 0);
            if (result != UINT32_MAX) {
                for (u64 p = result; p < result + length; p += DYN_PAGE_SIZE) {
                    SetGuestPageMaxProtLocked(p, maxProt);
                }
            }
        } else {
            std::lock_guard<std::recursive_mutex> vmLock(guestVmMutex);
            result = Dynarmic_mmap(
                static_cast<u32>(requestedAddr), length, curProt,
                MAP_PRIVATE | MAP_ANONYMOUS | (anywhere ? 0 : MAP_FIXED),
                -1, 0, alignment, (flags & VM_FLAGS_PURGABLE) != 0);
            if (result != UINT32_MAX) {
                for (u64 p = result; p < result + length; p += DYN_PAGE_SIZE) {
                    SetGuestPageMaxProtLocked(p, maxProt);
                }
            }
        }
        if (result == UINT32_MAX) {
            return KERN_NO_SPACE;
        }
        *inOutAddress = result;
        return KERN_SUCCESS;
    }

    // Named memory entry mapping.
    if ((offset & DYN_PAGE_MASK) != 0) {
        return KERN_INVALID_ARGUMENT;
    }
    const size_t pageCount = static_cast<size_t>(length / DYN_PAGE_SIZE);
    std::vector<GuestMemoryEntry::PageRef> entryPages;
    vm_prot_t entryMaxProt = VM_PROT_ALL;
    {
        std::lock_guard<std::mutex> lock(guestMemoryEntriesMutex);
        const auto it = guestMemoryEntries.find(entryPort);
        if (it == guestMemoryEntries.end()) {
            return KERN_INVALID_ARGUMENT;
        }
        const GuestMemoryEntry &entry = it->second;
        if (offset >= entry.size || length > entry.size - offset) {
            return KERN_INVALID_ARGUMENT;
        }
        entryMaxProt = entry.maxProt;
        const size_t startIndex = static_cast<size_t>(offset / DYN_PAGE_SIZE);
        entryPages.assign(
            entry.pages.begin() + static_cast<ptrdiff_t>(startIndex),
            entry.pages.begin() + static_cast<ptrdiff_t>(startIndex + pageCount));
    }
    const vm_prot_t effMax = maxProt & entryMaxProt;
    const vm_prot_t effCur = curProt & effMax;

    if (copy) {
        std::unique_lock<std::recursive_mutex> vmLock(guestVmMutex);
        if (!anywhere && !overwrite) {
            khash_t(memory) *memory = sharedHandle.memory;
            if (!memory) return KERN_INVALID_ADDRESS;
            for (u64 p = requestedAddr; p < requestedAddr + length;
                    p += DYN_PAGE_SIZE) {
                if (kh_get(memory, memory, p) != kh_end(memory)) {
                    return KERN_NO_SPACE;
                }
            }
        }
        const u32 result = Dynarmic_mmap(
            static_cast<u32>(requestedAddr), length,
            PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS | (anywhere ? 0 : MAP_FIXED),
            -1, 0, alignment, false);
        if (result == UINT32_MAX) {
            return KERN_NO_SPACE;
        }
        khash_t(memory) *memory = sharedHandle.memory;
        for (size_t i = 0; i < pageCount; ++i) {
            const u64 vaddr = u64(result) + i * DYN_PAGE_SIZE;
            const khiter_t k = kh_get(memory, memory, vaddr);
            if (k != kh_end(memory) && kh_value(memory, k) &&
                    kh_value(memory, k)->addr && entryPages[i].addr) {
                memcpy(kh_value(memory, k)->addr,
                       entryPages[i].addr, DYN_PAGE_SIZE);
            }
        }
        if (Dynarmic_mprotect(result, length, effCur) != 0) {
            (void)Dynarmic_munmap(result, length);
            return KERN_PROTECTION_FAILURE;
        }
        for (u64 p = result; p < result + length; p += DYN_PAGE_SIZE) {
            SetGuestPageMaxProtLocked(p, effMax);
        }
        *inOutAddress = result;
        return KERN_SUCCESS;
    }

    // Shared alias mapping.
    std::unique_lock<std::recursive_mutex> vmLock(guestVmMutex);
    khash_t(memory) *memory = sharedHandle.memory;
    if (!memory) {
        return KERN_INVALID_ADDRESS;
    }
    if (!anywhere && !overwrite) {
        for (u64 p = requestedAddr; p < requestedAddr + length;
                p += DYN_PAGE_SIZE) {
            if (kh_get(memory, memory, p) != kh_end(memory)) {
                return KERN_NO_SPACE;
            }
        }
    }
    std::vector<GuestPageReservation> reservations;
    const u64 mapped = Dynarmic_mem_reserve(
        requestedAddr, length, !anywhere, alignment, &reservations);
    if (mapped == UINT64_MAX) {
        return KERN_NO_SPACE;
    }
    for (const auto &ref : entryPages) {
        if (ref.backing) {
            ++ref.backing->references;
        }
    }
    InvalidateGuestMemoryLookupCaches();
    for (size_t i = 0; i < pageCount; ++i) {
        const u64 guestAddress = mapped + i * DYN_PAGE_SIZE;
        const khiter_t k = kh_get(memory, memory, guestAddress);
        t_memory_page page = kh_value(memory, k);
        t_memory_backing previous = page->backing;
        page->addr = entryPages[i].addr;
        page->perms = effCur;
        page->backing = entryPages[i].backing;
        page->enforceDataPermissions = true;
        SetGuestPageMaxProtLocked(guestAddress, effMax);
        if ((effCur & PROT_EXEC) != 0) {
            MarkGuestPageEverExecutableLocked(guestAddress);
        }
        SetGuestPageImmutableTextLocked(
            guestAddress,
            (effCur & (PROT_READ | PROT_WRITE | PROT_EXEC)) ==
                (PROT_READ | PROT_EXEC));
        const u64 idx = guestAddress >> DYN_PAGE_BITS;
        if (sharedHandle.page_table && idx < sharedHandle.num_page_table_entries) {
            __atomic_store_n(
                &sharedHandle.page_table[idx],
                GuestPageTablePointer(guestAddress, page),
                __ATOMIC_RELEASE);
        }
        ReleaseMemoryBackingReference(previous);
    }
    reservations.clear();
    *inOutAddress = mapped;
    vmLock.unlock();
    if ((effCur & PROT_EXEC) != 0) {
        InvalidateAllGuestJits(
            static_cast<u32>(mapped), static_cast<size_t>(length));
    }
    return KERN_SUCCESS;
}

kern_return_t GuestVmSetMaxProtection(
        u64 start, u64 end, vm_prot_t newMaxProt) {
    if (!GuestProtectionIsValid(newMaxProt)) {
        return KERN_INVALID_ARGUMENT;
    }
    if (start >= end) {
        return KERN_SUCCESS;
    }
    std::unique_lock<std::recursive_mutex> vmLock(guestVmMutex);
    khash_t(memory) *memory = sharedHandle.memory;
    if (!memory) {
        return KERN_INVALID_ADDRESS;
    }
    // Preflight all pages first.
    for (u64 vaddr = start; vaddr < end; vaddr += DYN_PAGE_SIZE) {
        const khiter_t k = kh_get(memory, memory, vaddr);
        if (k == kh_end(memory) || !kh_value(memory, k)) {
            return KERN_INVALID_ADDRESS;
        }
        if ((newMaxProt & ~GetGuestPageMaxProtLocked(vaddr)) != 0) {
            return KERN_PROTECTION_FAILURE;
        }
    }
    bool needInvalidate = false;
    InvalidateGuestMemoryLookupCaches();
    for (u64 vaddr = start; vaddr < end; vaddr += DYN_PAGE_SIZE) {
        const khiter_t k = kh_get(memory, memory, vaddr);
        t_memory_page page = kh_value(memory, k);
        SetGuestPageMaxProtLocked(vaddr, newMaxProt);
        const int clamped = page->perms & newMaxProt;
        if (clamped != page->perms) {
            if ((page->perms & PROT_EXEC) != 0 &&
                    (clamped & PROT_EXEC) == 0) {
                needInvalidate = true;
            }
            page->perms = clamped;
            page->enforceDataPermissions = true;
            SetGuestPageImmutableTextLocked(
                vaddr,
                (clamped & (PROT_READ | PROT_WRITE | PROT_EXEC)) ==
                    (PROT_READ | PROT_EXEC));
            const u64 idx = vaddr >> DYN_PAGE_BITS;
            if (sharedHandle.page_table &&
                    idx < sharedHandle.num_page_table_entries) {
                __atomic_store_n(
                    &sharedHandle.page_table[idx],
                    GuestPageTablePointer(vaddr, page),
                    __ATOMIC_RELEASE);
            }
        }
    }
    vmLock.unlock();
    if (needInvalidate) {
        InvalidateAllGuestJits(
            static_cast<u32>(start), static_cast<size_t>(end - start));
    }
    return KERN_SUCCESS;
}

#ifdef __cplusplus
extern "C" {
#endif

int Dynarmic_mem_1write(u64 address, u64 size, char* src) {
    if (size == 0) {
        return 0;
    }
    if (src == nullptr ||
            !GuestAddressRangeIsValid32(
                address, size)) {
        return 1;
    }
    std::lock_guard<std::recursive_mutex> lock(guestVmMutex);
#ifdef LC32_GUEST_MEMORY_WATCH_ADDRESS
    const u64 originalAddress = address;
    const size_t originalSize = static_cast<size_t>(size);
    u32 oldWatchedValue = 0;
    const bool hadOldWatchedValue =
        GuestMemoryWatchOverlaps(address, originalSize) &&
        SnapshotGuestMemoryWatchLocked(&oldWatchedValue);
#endif
    u64 vaddr_end = address + size;
    for(u64 vaddr = address & ~DYN_PAGE_MASK; vaddr < vaddr_end; vaddr += DYN_PAGE_SIZE) {
        u64 start = vaddr < address ? address - vaddr : 0;
        u64 end = vaddr + DYN_PAGE_SIZE <= vaddr_end ? DYN_PAGE_SIZE : (vaddr_end - vaddr);
        u64 len = end - start;
        char *addr = get_memory_page(vaddr);
        if(addr == NULL) {
            fprintf(stderr, "mem_write failed[%s->%s:%d]: vaddr=%p\n", __FILE__, __func__, __LINE__, (void*)vaddr);
            return 1;
        }
        char *dest = &addr[start];
        //    printf("mem_write address=%p, vaddr=%p, start=%ld, len=%ld, addr=%p, dest=%p\n", (void*)address, (void*)vaddr, start, len, addr, dest);
        memcpy(dest, src, len);
        src += len;
    }
#ifdef LC32_GUEST_MEMORY_WATCH_ADDRESS
    LogGuestMemoryWatchWriteLocked(
        "raw", originalAddress, originalSize,
        hadOldWatchedValue, oldWatchedValue);
#endif
    return 0;
}

int ReplaceGuestMemoryRangeWithPrivateCopy(
        u32 address, size_t size, const void *source) {
    if(size == 0) return 0;
    if(source == nullptr || (address & DYN_PAGE_MASK) != 0 ||
            !GuestAddressRangeIsValid32(address, size) ||
            size > SIZE_MAX - DYN_PAGE_MASK) {
        errno = EINVAL;
        return -1;
    }

    const size_t mappedSize =
        (size + DYN_PAGE_MASK) & ~size_t(DYN_PAGE_MASK);
    struct ReplacedPage {
        u32 address;
        t_memory_page page;
    };
    std::vector<ReplacedPage> pages;
    try {
        pages.reserve(mappedSize / DYN_PAGE_SIZE);
    } catch(const std::exception &) {
        errno = ENOMEM;
        return -1;
    }

    std::unique_lock<std::recursive_mutex> lock(guestVmMutex);
    khash_t(memory) *memory = sharedHandle.memory;
    if(memory == nullptr) {
        errno = EFAULT;
        return -1;
    }
    for(size_t offset = 0; offset < mappedSize;
            offset += DYN_PAGE_SIZE) {
        const u64 pageAddress =
            static_cast<u64>(address) + offset;
        const khiter_t iterator = kh_get(
            memory, memory, pageAddress);
        if(iterator == kh_end(memory)) {
            errno = EFAULT;
            return -1;
        }
        t_memory_page page = kh_value(memory, iterator);
        if(page == nullptr || page->addr == nullptr) {
            errno = EFAULT;
            return -1;
        }
        const size_t pageOffset = offset;
        const size_t replacementBytes =
            size - pageOffset < DYN_PAGE_SIZE ?
                size - pageOffset : DYN_PAGE_SIZE;
        if(replacementBytes < DYN_PAGE_SIZE &&
                page->backing != nullptr &&
                (page->backing->hostProtection & PROT_READ) == 0) {
            errno = EACCES;
            return -1;
        }
        try {
            pages.push_back({
                static_cast<u32>(pageAddress), page,
            });
        } catch(const std::exception &) {
            errno = ENOMEM;
            return -1;
        }
    }

    void *privateMapping = mmap(
        nullptr, mappedSize,
        PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if(privateMapping == MAP_FAILED) return -1;

    t_memory_backing privateBacking =
        static_cast<t_memory_backing>(
            calloc(1, sizeof(struct memory_backing)));
    if(privateBacking == nullptr) {
        const int savedErrno = errno;
        (void)munmap(privateMapping, mappedSize);
        errno = savedErrno == 0 ? ENOMEM : savedErrno;
        return -1;
    }

    auto *privateBytes = static_cast<uint8_t *>(privateMapping);
    for(size_t index = 0; index < pages.size(); ++index) {
        const size_t pageOffset = index * DYN_PAGE_SIZE;
        const size_t replacementBytes =
            size - pageOffset < DYN_PAGE_SIZE ?
                size - pageOffset : DYN_PAGE_SIZE;
        const size_t preservedBytes =
            DYN_PAGE_SIZE - replacementBytes;
        if(preservedBytes != 0) {
            memcpy(privateBytes + pageOffset + replacementBytes,
                static_cast<const uint8_t *>(
                    pages[index].page->addr) + replacementBytes,
                preservedBytes);
        }
    }
    memcpy(privateBytes, source, size);

    privateBacking->addr = privateMapping;
    privateBacking->size = mappedSize;
    privateBacking->references = pages.size();
    privateBacking->hostProtection = PROT_READ | PROT_WRITE;

    /* Every replacement page is complete before it becomes visible. Old
     * owned backings use the guest-VM epoch retirement path, so a JIT that
     * already loaded an old direct pointer cannot observe freed memory. */
    {
        GuestVmMappingSeqWriter mappingSeq;
        bool touchedDirectPage = false;
        InvalidateGuestMemoryLookupCaches();
        for(const ReplacedPage &entry : pages) {
            const u64 pageTableIndex =
                entry.address >> DYN_PAGE_BITS;
            if(sharedHandle.page_table != nullptr &&
                    pageTableIndex <
                        sharedHandle.num_page_table_entries) {
                __atomic_store_n(
                    &sharedHandle.page_table[pageTableIndex],
                    nullptr, __ATOMIC_RELEASE);
            }
        }
        for(size_t index = 0; index < pages.size(); ++index) {
            const ReplacedPage &entry = pages[index];
            t_memory_backing oldBacking = entry.page->backing;
            if (entry.page->generation != 0) {
                touchedDirectPage = true;
            }
            entry.page->addr = privateBytes + index * DYN_PAGE_SIZE;
            entry.page->backing = privateBacking;
            entry.page->generation = 0;
            ReleaseMemoryBackingReference(oldBacking);
        }
        for(const ReplacedPage &entry : pages) {
            const u64 pageTableIndex =
                entry.address >> DYN_PAGE_BITS;
            if(sharedHandle.page_table != nullptr &&
                    pageTableIndex <
                        sharedHandle.num_page_table_entries) {
                __atomic_store_n(
                    &sharedHandle.page_table[pageTableIndex],
                    GuestPageTablePointer(entry.address, entry.page),
                    __ATOMIC_RELEASE);
            }
        }
        if (touchedDirectPage) {
            BumpGuestDirectMappingEpochLocked();
        }
    }
    return 0;
}

bool Dynarmic_direct_read_page_span(
        u32 guestAddr, size_t size, const uint8_t **outHostPtr) {
    if (outHostPtr != nullptr) {
        *outHostPtr = nullptr;
    }
    if (guestAddr == 0 || size == 0 || outHostPtr == nullptr ||
            !GuestAddressRangeIsValid32(guestAddr, size) ||
            !LC32CurrentThreadInGuestVmEpoch() ||
            sharedHandle.page_table == nullptr) {
        return false;
    }
    const u64 firstIdx = static_cast<u64>(guestAddr) >> DYN_PAGE_BITS;
    const u64 lastIdx =
        (static_cast<u64>(guestAddr) + size - 1) >> DYN_PAGE_BITS;
    if (lastIdx >= sharedHandle.num_page_table_entries) {
        return false;
    }
    const size_t pageOffset = guestAddr & DYN_PAGE_MASK;
    if (firstIdx == lastIdx) {
        const uintptr_t entry = reinterpret_cast<uintptr_t>(
            __atomic_load_n(
                &sharedHandle.page_table[firstIdx],
                __ATOMIC_ACQUIRE));
        if (entry == 0) {
            return false;
        }
        *outHostPtr = reinterpret_cast<const uint8_t *>(entry + pageOffset);
        return true;
    }
    const uint64_t seq0 = guestVmMappingSeq.load(std::memory_order_acquire);
    if ((seq0 & 1u) != 0) {
        return false;
    }
    const uintptr_t baseEntry = reinterpret_cast<uintptr_t>(
        __atomic_load_n(
            &sharedHandle.page_table[firstIdx],
            __ATOMIC_RELAXED));
    if (baseEntry == 0) {
        return false;
    }
    for (u64 idx = firstIdx + 1; idx <= lastIdx; ++idx) {
        const uintptr_t expectedEntry =
            baseEntry + static_cast<uintptr_t>((idx - firstIdx) * DYN_PAGE_SIZE);
        const uintptr_t entry = reinterpret_cast<uintptr_t>(
            __atomic_load_n(
                &sharedHandle.page_table[idx],
                __ATOMIC_RELAXED));
        if (entry != expectedEntry) {
            return false;
        }
    }
    std::atomic_thread_fence(std::memory_order_acquire);
    if (guestVmMappingSeq.load(std::memory_order_relaxed) != seq0) {
        return false;
    }
    *outHostPtr = reinterpret_cast<const uint8_t *>(baseEntry + pageOffset);
    return true;
}

bool Dynarmic_read_guest_memory_checked(
        u32 guestAddr, size_t size, void *dst) {
    if (!GuestAddressRangeIsValid32(guestAddr, size)) {
        return false;
    }
    if (size == 0) {
        return true;
    }
    if (dst == nullptr) {
        return false;
    }
    const uint8_t *hostPtr = nullptr;
    if (Dynarmic_direct_read_page_span(guestAddr, size, &hostPtr) &&
            hostPtr != nullptr) {
        memcpy(dst, hostPtr, size);
        return true;
    }
    return read_guest_memory_with_permissions(
        guestAddr, dst, size, PROT_READ);
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    mem_read
 * Signature: (JJI)[B
 */
int Dynarmic_mem_1read(u64 address, u64 size, char* dest) {
    if (size == 0) {
        return 0;
    }
    if (dest == nullptr ||
            !GuestAddressRangeIsValid32(
                address, size)) {
        return 1;
    }
    std::lock_guard<std::recursive_mutex> lock(guestVmMutex);
    u64 vaddr_end = address + size;
    for(u64 vaddr = address & ~DYN_PAGE_MASK; vaddr < vaddr_end; vaddr += DYN_PAGE_SIZE) {
        u64 start = vaddr < address ? address - vaddr : 0;
        u64 end = vaddr + DYN_PAGE_SIZE <= vaddr_end ? DYN_PAGE_SIZE : (vaddr_end - vaddr);
        u64 len = end - start;
        char *addr = get_memory_page(vaddr);
        if(addr == NULL) {
            fprintf(stderr, "mem_read failed[%s->%s:%d]: vaddr=%p\n", __FILE__, __func__, __LINE__, (void*)vaddr);
            return 1;
        }
        char *src = (char *)&addr[start];
        memcpy(dest, src, len);
        dest += len;
    }
    return 0;
}

static bool DebuggerMemoryRangeIsValid(u64 address, u64 size) {
    constexpr u64 addressSpaceSize = UINT64_C(1) << 32;
    return address < addressSpaceSize &&
           size <= addressSpaceSize - address;
}

static bool DebuggerRangesOverlap(u64 firstAddress,
                                  u64 firstSize,
                                  u64 secondAddress,
                                  u64 secondSize) {
    return firstSize != 0 && secondSize != 0 &&
           firstAddress < secondAddress + secondSize &&
           secondAddress < firstAddress + firstSize;
}

static bool DebuggerMemoryRangeIsMapped(u64 address, u64 size) {
    const u64 end = address + size;
    for (u64 page = address & ~DYN_PAGE_MASK; page < end;
         page += DYN_PAGE_SIZE) {
        if (get_memory_page(page) == nullptr) {
            return false;
        }
    }
    return true;
}

/*
 * LLDB's expression evaluator writes a small JIT image into inferior memory.
 * Some guest pages are backed by read-only host mappings, so a plain memcpy
 * would crash LiveExec32 itself. Temporarily add write permission to the
 * actual host VM pages, then restore their original protection.
 */
static int DebuggerWriteHostMemory(void *destination,
                                   const void *source,
                                   size_t size) {
    auto *dest = static_cast<uint8_t *>(destination);
    auto *src = static_cast<const uint8_t *>(source);

    while (size != 0) {
        vm_address_t regionAddress =
            reinterpret_cast<vm_address_t>(dest);
        vm_size_t regionSize = 0;
        vm_region_basic_info_data_64_t regionInfo = {};
        mach_msg_type_number_t regionInfoCount =
            VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t objectName = MACH_PORT_NULL;
        const kern_return_t regionResult = vm_region_64(
            mach_task_self(), &regionAddress, &regionSize,
            VM_REGION_BASIC_INFO_64,
            reinterpret_cast<vm_region_info_t>(&regionInfo),
            &regionInfoCount, &objectName);
        if (objectName != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), objectName);
        }

        const vm_address_t destinationAddress =
            reinterpret_cast<vm_address_t>(dest);
        if (regionResult != KERN_SUCCESS ||
            destinationAddress < regionAddress ||
            destinationAddress - regionAddress >= regionSize) {
            return 1;
        }
        const vm_size_t available =
            regionSize - (destinationAddress - regionAddress);
        const size_t chunk =
            size < available ? size : static_cast<size_t>(available);

        bool protectionChanged = false;
        vm_address_t protectStart = 0;
        vm_size_t protectSize = 0;
        if ((regionInfo.protection & VM_PROT_WRITE) == 0) {
            if ((regionInfo.max_protection & VM_PROT_WRITE) == 0 ||
                vm_page_size == 0 ||
                destinationAddress >
                    UINTPTR_MAX - chunk - (vm_page_size - 1)) {
                return 1;
            }
            protectStart =
                destinationAddress -
                destinationAddress % vm_page_size;
            const vm_address_t protectEnd =
                (destinationAddress + chunk + vm_page_size - 1) /
                vm_page_size * vm_page_size;
            protectSize = protectEnd - protectStart;
            if (vm_protect(mach_task_self(), protectStart, protectSize,
                           FALSE,
                           regionInfo.protection | VM_PROT_WRITE) !=
                KERN_SUCCESS) {
                return 1;
            }
            protectionChanged = true;
        }

        memcpy(dest, src, chunk);

        if (protectionChanged &&
            vm_protect(mach_task_self(), protectStart, protectSize,
                       FALSE, regionInfo.protection) != KERN_SUCCESS) {
            return 1;
        }
        dest += chunk;
        src += chunk;
        size -= chunk;
    }
    return 0;
}

static int DebuggerWritePhysicalMemory(u64 address,
                                       u64 size,
                                       const char *source) {
    const u64 end = address + size;
    for (u64 page = address & ~DYN_PAGE_MASK; page < end;
         page += DYN_PAGE_SIZE) {
        const u64 start = page < address ? address - page : 0;
        const u64 pageEnd =
            page + DYN_PAGE_SIZE < end ? page + DYN_PAGE_SIZE : end;
        const size_t length =
            static_cast<size_t>(pageEnd - page - start);
        char *hostPage = get_memory_page(page);
        if (hostPage == nullptr ||
            DebuggerWriteHostMemory(hostPage + start, source,
                                    length) != 0) {
            return 1;
        }
        source += length;
    }
    return 0;
}

bool Dynarmic_guest_tracepoint_set(u64 address) {
    if (address > UINT32_MAX) {
        return false;
    }
    const bool thumb = (address & 1u) != 0;
    const u32 guestAddress = static_cast<u32>(address) & ~1u;
    const size_t kind = thumb
        ? sizeof(uint16_t) : sizeof(uint32_t);

    std::lock_guard<std::mutex> lock(
        guestSoftwareTracepointsMutex);
    for (const GuestSoftwareTracepoint &tracepoint :
         guestSoftwareTracepoints) {
        if (tracepoint.address == guestAddress) {
            return tracepoint.kind == kind;
        }
    }
    for (const DebuggerSoftwareBreakpoint &breakpoint :
         debuggerSoftwareBreakpoints) {
        if (DebuggerRangesOverlap(
                guestAddress, kind,
                breakpoint.address, breakpoint.kind)) {
            return false;
        }
    }

    GuestSoftwareTracepoint tracepoint = {
        .address = guestAddress,
        .kind = kind,
        .original = {},
        .fired = false,
    };
    if (Dynarmic_mem_1read(
            guestAddress, kind,
            reinterpret_cast<char *>(
                tracepoint.original.data())) != 0) {
        return false;
    }

    const uint32_t trap = thumb ? 0xBE00u : 0xE1200070u;
    guestSoftwareTracepoints.push_back(tracepoint);
    if (DebuggerWritePhysicalMemory(
            guestAddress, kind,
            reinterpret_cast<const char *>(&trap)) != 0) {
        guestSoftwareTracepoints.pop_back();
        return false;
    }
    InvalidateAllGuestJits(guestAddress, kind);
    return true;
}

bool ConsumeGuestSoftwareTracepoint(
        u32 pc, Dynarmic::A32::Jit *cpu) {
    const u32 guestAddress = pc & ~1u;
    GuestSoftwareTracepoint tracepoint = {};
    {
        std::lock_guard<std::mutex> lock(
            guestSoftwareTracepointsMutex);
        auto it = std::find_if(
            guestSoftwareTracepoints.begin(),
            guestSoftwareTracepoints.end(),
            [guestAddress](const GuestSoftwareTracepoint &candidate) {
                return candidate.address == guestAddress;
            });
        if (it == guestSoftwareTracepoints.end()) {
            return false;
        }
        if (!it->fired) {
            if (DebuggerWritePhysicalMemory(
                    guestAddress, it->kind,
                    reinterpret_cast<const char *>(
                        it->original.data())) != 0) {
                fprintf(stderr,
                    "LC32 guest tracepoint 0x%08x: failed to restore "
                    "the original instruction\n",
                    guestAddress);
                return false;
            }
            it->fired = true;
        }
        tracepoint = *it;
    }

    // Only the first JIT to arrive owns the trace event.  Keep the fired
    // record as a tombstone: another native guest JIT may already have
    // translated the old BKPT and arrive after the physical bytes were
    // restored but before it processes its queued invalidation.
    static std::mutex loggedTracepointsMutex;
    static std::unordered_set<u32> loggedTracepoints;
    bool shouldLog = false;
    {
        std::lock_guard<std::mutex> lock(loggedTracepointsMutex);
        shouldLog = loggedTracepoints.insert(guestAddress).second;
    }
    if (shouldLog) {
        const auto &registers = cpu->Regs();
        fprintf(stderr,
            "LC32 guest tracepoint 0x%08x "
            "r0=%08x r1=%08x r2=%08x r3=%08x "
            "sp=%08x lr=%08x cpsr=%08x host_thread=%u\n",
            guestAddress,
            registers[Reg::R0], registers[Reg::R1],
            registers[Reg::R2], registers[Reg::R3],
            registers[Reg::SP], registers[Reg::LR], cpu->Cpsr(),
            pthread_mach_thread_np(pthread_self()));
        std::array<u32, 10> r0Words = {};
        if (registers[Reg::R0] != 0 &&
                Dynarmic_mem_1read(
                    registers[Reg::R0], sizeof(r0Words),
                    reinterpret_cast<char *>(r0Words.data())) == 0) {
            fprintf(stderr,
                "LC32 guest tracepoint 0x%08x r0_words="
                "%08x,%08x,%08x,%08x,%08x,%08x,%08x,%08x,%08x,%08x\n",
                guestAddress,
                r0Words[0], r0Words[1], r0Words[2], r0Words[3],
                r0Words[4], r0Words[5], r0Words[6], r0Words[7],
                r0Words[8], r0Words[9]);

#ifdef LC32_TRACE_GUEST_TRACEPOINT_ISA
            std::array<u32, 8> r0IsaWords = {};
            if (r0Words[0] != 0 &&
                    Dynarmic_mem_1read(
                        r0Words[0], sizeof(r0IsaWords),
                        reinterpret_cast<char *>(
                            r0IsaWords.data())) == 0) {
                fprintf(stderr,
                    "LC32 guest tracepoint 0x%08x r0_isa=%08x "
                    "isa_words=%08x,%08x,%08x,%08x,%08x,%08x,%08x,%08x\n",
                    guestAddress, r0Words[0],
                    r0IsaWords[0], r0IsaWords[1],
                    r0IsaWords[2], r0IsaWords[3],
                    r0IsaWords[4], r0IsaWords[5],
                    r0IsaWords[6], r0IsaWords[7]);
            }
#endif
        }
        std::array<u32, 10> r2Words = {};
        if (registers[Reg::R2] != 0 &&
                Dynarmic_mem_1read(
                    registers[Reg::R2], sizeof(r2Words),
                    reinterpret_cast<char *>(r2Words.data())) == 0) {
            fprintf(stderr,
                "LC32 guest tracepoint 0x%08x r2_words="
                "%08x,%08x,%08x,%08x,%08x,%08x,%08x,%08x,%08x,%08x\n",
                guestAddress,
                r2Words[0], r2Words[1], r2Words[2], r2Words[3],
                r2Words[4], r2Words[5], r2Words[6], r2Words[7],
                r2Words[8], r2Words[9]);
        }
        std::array<u32, 6> r3Words = {};
        if (registers[Reg::R3] != 0 &&
                Dynarmic_mem_1read(
                    registers[Reg::R3], sizeof(r3Words),
                    reinterpret_cast<char *>(r3Words.data())) == 0) {
            fprintf(stderr,
                "LC32 guest tracepoint 0x%08x r3_words="
                "%08x,%08x,%08x,%08x,%08x,%08x\n",
                guestAddress,
                r3Words[0], r3Words[1], r3Words[2],
                r3Words[3], r3Words[4], r3Words[5]);
        }
        std::array<u32, 12> stackWords = {};
        if (registers[Reg::SP] != 0 &&
                Dynarmic_mem_1read(
                    registers[Reg::SP], sizeof(stackWords),
                    reinterpret_cast<char *>(stackWords.data())) == 0) {
            fprintf(stderr,
                "LC32 guest tracepoint 0x%08x stack_words="
                "%08x,%08x,%08x,%08x,%08x,%08x,%08x,%08x,"
                "%08x,%08x,%08x,%08x\n",
                guestAddress,
                stackWords[0], stackWords[1], stackWords[2],
                stackWords[3], stackWords[4], stackWords[5],
                stackWords[6], stackWords[7], stackWords[8],
                stackWords[9], stackWords[10], stackWords[11]);
        }
    }

    // Dynarmic reports the PC after executing BKPT.  Replay the instruction
    // that the tracepoint temporarily replaced, and force every guest JIT to
    // discard translations that contain the trap.
    cpu->Regs()[Reg::PC] = guestAddress;
    InvalidateAllGuestJits(
        guestAddress, tracepoint.kind);
    return true;
}

/*
 * RSP memory reads describe the logical inferior memory.  Software
 * breakpoints are a debugger implementation detail, so overlay the saved
 * instruction bytes over the physically planted trap before replying.
 */
int Dynarmic_debugger_mem_read(u64 address, u64 size, char* dest) {
    if (!DebuggerMemoryRangeIsValid(address, size) ||
        (size != 0 && dest == nullptr) ||
        Dynarmic_mem_1read(address, size, dest) != 0) {
        return 1;
    }

    for (const DebuggerSoftwareBreakpoint &breakpoint :
         debuggerSoftwareBreakpoints) {
        if (!DebuggerRangesOverlap(address, size, breakpoint.address,
                                   breakpoint.kind)) {
            continue;
        }

        const u64 overlapStart =
            address > breakpoint.address ? address : breakpoint.address;
        const u64 requestEnd = address + size;
        const u64 breakpointEnd = breakpoint.address + breakpoint.kind;
        const u64 overlapEnd =
            requestEnd < breakpointEnd ? requestEnd : breakpointEnd;
        memcpy(dest + overlapStart - address,
               breakpoint.original.data() +
                   (overlapStart - breakpoint.address),
               overlapEnd - overlapStart);
    }
    return 0;
}

/*
 * A debugger memory write changes the logical instruction beneath any
 * active software breakpoint.  Keep the physical trap planted, update the
 * bytes that will be restored by z0, and invalidate translated code for the
 * whole modified range.
 */
int Dynarmic_debugger_mem_write(u64 address, u64 size, char* src) {
    if (!DebuggerMemoryRangeIsValid(address, size) ||
        (size != 0 && src == nullptr) ||
        !DebuggerMemoryRangeIsMapped(address, size)) {
        return 1;
    }
    if (size == 0) {
        return 0;
    }

    std::vector<uint8_t> physical(
        reinterpret_cast<uint8_t *>(src),
        reinterpret_cast<uint8_t *>(src) + size);
    for (const DebuggerSoftwareBreakpoint &breakpoint :
         debuggerSoftwareBreakpoints) {
        if (!DebuggerRangesOverlap(address, size, breakpoint.address,
                                   breakpoint.kind)) {
            continue;
        }

        const u64 overlapStart =
            address > breakpoint.address ? address : breakpoint.address;
        const u64 requestEnd = address + size;
        const u64 breakpointEnd = breakpoint.address + breakpoint.kind;
        const u64 overlapEnd =
            requestEnd < breakpointEnd ? requestEnd : breakpointEnd;
        memcpy(physical.data() + overlapStart - address,
               breakpoint.trap.data() +
                   (overlapStart - breakpoint.address),
               overlapEnd - overlapStart);
    }

    if (DebuggerWritePhysicalMemory(
            address, size,
            reinterpret_cast<const char *>(physical.data())) != 0) {
        return 1;
    }

    for (DebuggerSoftwareBreakpoint &breakpoint :
         debuggerSoftwareBreakpoints) {
        if (!DebuggerRangesOverlap(address, size, breakpoint.address,
                                   breakpoint.kind)) {
            continue;
        }

        const u64 overlapStart =
            address > breakpoint.address ? address : breakpoint.address;
        const u64 requestEnd = address + size;
        const u64 breakpointEnd = breakpoint.address + breakpoint.kind;
        const u64 overlapEnd =
            requestEnd < breakpointEnd ? requestEnd : breakpointEnd;
        memcpy(breakpoint.original.data() +
                   (overlapStart - breakpoint.address),
               reinterpret_cast<uint8_t *>(src) +
                   (overlapStart - address),
               overlapEnd - overlapStart);
    }

    InvalidateAllGuestJits(
        static_cast<u32>(address),
        static_cast<size_t>(size));
    return 0;
}

static u32 NormalizeDebuggerBreakpointAddress(u64 address, size_t kind) {
    if (address > UINT32_MAX) {
        return UINT32_MAX;
    }
    const u32 guestAddress = static_cast<u32>(address);
    return kind == sizeof(uint16_t) ? guestAddress & ~1u : guestAddress;
}

bool Dynarmic_debugger_has_breakpoint(u32 address) {
    address &= ~1u;
    for (const DebuggerSoftwareBreakpoint &breakpoint :
         debuggerSoftwareBreakpoints) {
        if (breakpoint.address == address) {
            return true;
        }
    }
    return false;
}

bool Dynarmic_debugger_set_breakpoint(u64 address, size_t kind) {
    if (kind != sizeof(uint16_t) && kind != sizeof(uint32_t)) {
        return false;
    }

    const u32 guestAddress =
        NormalizeDebuggerBreakpointAddress(address, kind);
    if (guestAddress == UINT32_MAX ||
        (kind == sizeof(uint32_t) &&
         (guestAddress & (sizeof(uint32_t) - 1)) != 0)) {
        return false;
    }

    {
        std::lock_guard<std::mutex> lock(
            guestSoftwareTracepointsMutex);
        for (const GuestSoftwareTracepoint &tracepoint :
             guestSoftwareTracepoints) {
            if (DebuggerRangesOverlap(
                    guestAddress, kind,
                    tracepoint.address,
                    tracepoint.kind)) {
                return false;
            }
        }
    }

    for (const DebuggerSoftwareBreakpoint &breakpoint :
         debuggerSoftwareBreakpoints) {
        if (breakpoint.address == guestAddress &&
            breakpoint.kind == kind) {
            return true;
        }
        if (DebuggerRangesOverlap(guestAddress, kind, breakpoint.address,
                                  breakpoint.kind)) {
            return false;
        }
    }

    DebuggerSoftwareBreakpoint breakpoint = {
        .address = guestAddress,
        .kind = kind,
        .original = {},
        .trap = {},
    };
    if (Dynarmic_mem_1read(guestAddress, kind,
                           reinterpret_cast<char *>(
                               breakpoint.original.data())) != 0) {
        return false;
    }

    const uint32_t instruction =
        kind == sizeof(uint16_t) ? 0x0000BE00u : 0xE1200070u;
    memcpy(breakpoint.trap.data(), &instruction, kind);
    // Allocate registry storage before modifying guest code so the running
    // process can never contain an untracked trap instruction.
    debuggerSoftwareBreakpoints.push_back(breakpoint);
    if (DebuggerWritePhysicalMemory(
            guestAddress, kind,
            reinterpret_cast<const char *>(
                debuggerSoftwareBreakpoints.back().trap.data())) != 0) {
        debuggerSoftwareBreakpoints.pop_back();
        return false;
    }
    InvalidateAllGuestJits(guestAddress, kind);
    return true;
}

bool Dynarmic_debugger_delete_breakpoint(u64 address, size_t kind) {
    (void)kind;
    if (address > UINT32_MAX) {
        return false;
    }

    /*
     * LLDB derives ARM breakpoint kind again when disabling a site.  Its
     * answer can differ from the kind used by the earlier Z0 packet (for
     * example, Z0(...,2) followed by z0(...,4) for Thumb code).  The active
     * record is authoritative: locate it by canonical address and restore
     * the exact byte count saved when it was installed.
     */
    const u32 guestAddress = static_cast<u32>(address) & ~1u;
    for (auto it = debuggerSoftwareBreakpoints.begin();
         it != debuggerSoftwareBreakpoints.end(); ++it) {
        if (it->address != guestAddress) {
            continue;
        }
        if (DebuggerWritePhysicalMemory(
                guestAddress, it->kind,
                reinterpret_cast<const char *>(
                    it->original.data())) != 0) {
            return false;
        }
        InvalidateAllGuestJits(
            guestAddress, it->kind);
        debuggerSoftwareBreakpoints.erase(it);
        return true;
    }

    // GDB remote breakpoint removal is idempotent.
    return true;
}

/*
 * A software breakpoint is physical guest code patched with BKPT.  Leaving
 * the debugger must therefore be transactional with respect to execution:
 * restore every reachable site while the target is still all-stop, retain
 * failed records so the caller can refuse to run with a planted trap, and
 * invalidate every JIT which may have translated either byte sequence.
 */
bool Dynarmic_debugger_remove_all_breakpoints() {
    bool restoredAll = true;
    for (auto it = debuggerSoftwareBreakpoints.begin();
         it != debuggerSoftwareBreakpoints.end();) {
        if (DebuggerWritePhysicalMemory(
                it->address, it->kind,
                reinterpret_cast<const char *>(
                    it->original.data())) != 0) {
            restoredAll = false;
            ++it;
            continue;
        }
        InvalidateAllGuestJits(it->address, it->kind);
        it = debuggerSoftwareBreakpoints.erase(it);
    }
    return restoredAll && debuggerSoftwareBreakpoints.empty();
}

size_t Dynarmic_debugger_thread_ids(
        gdb_thread_id_t *ids, size_t capacity) {
    if (threadHandle.jit == nullptr) {
        return 0;
    }
    EnsureGuestThreadRegistry();

    size_t count = 0;
    const auto append = [&](gdb_thread_id_t id) {
        if (ids != nullptr && count < capacity) {
            ids[count] = id;
        }
        ++count;
    };
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestThreadMutex);
        for (const GuestThreadContext &thread : guestThreads) {
            if (!thread.alive) {
                continue;
            }
            if (thread.debuggerId == 1 ||
                    thread.debuggerId >= 3) {
                append(thread.debuggerId);
            }
        }
    }
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestWorkqueueMutex);
        if (guestWorkqueueUpcallActive &&
                guestWorkqueueWaitingContextValid) {
            append(2);
        }
    }
    return count;
}

gdb_thread_id_t Dynarmic_debugger_current_thread() {
    EnsureGuestThreadRegistry();
    if (NativeDebuggerActive()) {
        std::lock_guard<std::mutex> lock(
            nativeDebugger.mutex);
        return nativeDebugger.stopOwner;
    }
    return guestWorkqueueUpcallActive
        ? 2
        : guestCurrentThreadId;
}

bool Dynarmic_debugger_thread_alive(gdb_thread_id_t thread_id) {
    if (sharedHandle.cb == nullptr ||
            DynarmicCallbacks32Jit(sharedHandle.cb) == nullptr) {
        return false;
    }
    EnsureGuestThreadRegistry();
    if (thread_id == 2) {
        std::lock_guard<std::recursive_mutex> lock(
            guestWorkqueueMutex);
        return guestWorkqueueUpcallActive &&
            guestWorkqueueWaitingContextValid;
    }
    std::lock_guard<std::recursive_mutex> lock(
        guestThreadMutex);
    for (const GuestThreadContext &thread : guestThreads) {
        if (thread.debuggerId == thread_id) {
            return thread.alive;
        }
    }
    return false;
}

bool Dynarmic_debugger_thread_resumable(
        gdb_thread_id_t thread_id) {
    if (!Dynarmic_debugger_thread_alive(thread_id)) {
        return false;
    }
    bool overlayAllowsThread;
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestWorkqueueMutex);
        /*
         * The workqueue pseudo-thread overlays the main JIT. Its interrupted
         * context remains readable as thread 1, but cannot execute
         * independently until thread 2 returns and restores it.
         */
        overlayAllowsThread =
            !guestWorkqueueUpcallActive ||
            !guestWorkqueueWaitingContextValid ||
            thread_id != guestWorkqueueWaitingThreadId;
    }
    if (!overlayAllowsThread ||
            NativeGuestThreadsEnabled() ||
            thread_id == 2) {
        return overlayAllowsThread;
    }

    /*
     * A cooperative thread can be selected by LLDB only when its saved
     * context is runnable. The target thread loads that context immediately
     * before executing the resume request.
     */
    std::lock_guard<std::recursive_mutex> threadLock(
        guestThreadMutex);
    for (const GuestThreadContext &thread : guestThreads) {
        if (thread.debuggerId == thread_id) {
            return thread.alive && thread.runnable &&
                (thread_id == guestCurrentThreadId ||
                 thread.savedValid);
        }
    }
    return false;
}

static bool SelectCooperativeDebuggerThread(
        gdb_thread_id_t thread_id) {
    if (NativeGuestThreadsEnabled()) {
        return true;
    }
    EnsureGuestThreadRegistry();
    {
        std::lock_guard<std::recursive_mutex> workqueueLock(
            guestWorkqueueMutex);
        if (guestWorkqueueUpcallActive &&
                guestWorkqueueWaitingContextValid) {
            return thread_id == 2;
        }
        if (thread_id == 2) {
            return false;
        }
    }

    std::lock_guard<std::recursive_mutex> threadLock(
        guestThreadMutex);
    if (thread_id == guestCurrentThreadId) {
        return true;
    }
    GuestThreadContext *current =
        FindGuestThread(guestCurrentThreadId, true);
    GuestThreadContext *selected =
        FindGuestThread(thread_id, true);
    if (current == nullptr || selected == nullptr ||
            !selected->runnable ||
            !selected->savedValid ||
            threadHandle.jit == nullptr ||
            threadHandle.cb == nullptr) {
        return false;
    }

    SaveGuestContext(current->saved);
    current->savedValid = true;
    LoadGuestContext(selected->saved);
    guestCurrentThreadId = thread_id;
    guestThreadRotationRequested = false;
    guestThreadCurrentRetiring = false;
    return true;
}

bool Dynarmic_debugger_thread_read_reg(
        gdb_thread_id_t thread_id, int regno, u32 *value) {
    if (value == nullptr || regno < 0 || regno > 16) {
        return false;
    }

    std::unique_lock<std::mutex> debuggerLock;
    if (NativeDebuggerActive()) {
        debuggerLock = std::unique_lock<std::mutex>(
            nativeDebugger.mutex);
        if (nativeDebugger.state !=
                NativeDebuggerRunState::Stopped ||
                nativeDebugger.mainExecuting ||
                nativeDebugger.executingWorkers != 0) {
            return false;
        }
    }

    {
        std::lock_guard<std::recursive_mutex> lock(
            guestWorkqueueMutex);
        if (guestWorkqueueUpcallActive &&
                guestWorkqueueWaitingContextValid &&
                thread_id == 2) {
            Dynarmic::A32::Jit *jit =
                sharedHandle.cb != nullptr
                ? DynarmicCallbacks32Jit(sharedHandle.cb)
                : nullptr;
            if (jit == nullptr) {
                return false;
            }
            *value = regno == 16
                ? static_cast<u32>(jit->Cpsr())
                : jit->Regs()[regno];
            return true;
        }
        if (guestWorkqueueUpcallActive &&
                guestWorkqueueWaitingContextValid &&
                thread_id ==
                    guestWorkqueueWaitingThreadId) {
            *value = regno == 16
                ? guestWorkqueueWaitingContext.cpsr
                : guestWorkqueueWaitingContext.regs[regno];
            return true;
        }
        if (thread_id == 2) {
            return false;
        }
    }

    std::lock_guard<std::recursive_mutex> lock(
        guestThreadMutex);
    for (GuestThreadContext &thread : guestThreads) {
        if (thread.debuggerId != thread_id ||
                !thread.alive) {
            continue;
        }
        Dynarmic::A32::Jit *jit = nullptr;
        if (NativeDebuggerActive()) {
            jit = thread_id == 1
                ? (sharedHandle.cb != nullptr
                    ? DynarmicCallbacks32Jit(sharedHandle.cb)
                    : nullptr)
                : (thread.nativeJit != nullptr
                    ? thread.nativeJit->jit
                    : nullptr);
        } else if (thread_id ==
                Dynarmic_debugger_current_thread()) {
            jit = threadHandle.jit;
        }
        if (jit != nullptr) {
            *value = regno == 16
                ? static_cast<u32>(jit->Cpsr())
                : jit->Regs()[regno];
            return true;
        }
        if (thread.savedValid) {
            *value = regno == 16
                ? thread.saved.cpsr
                : thread.saved.regs[regno];
            return true;
        }
        return false;
    }
    return false;
}

bool Dynarmic_debugger_thread_write_reg(
        gdb_thread_id_t thread_id, int regno, u32 value) {
    if (regno < 0 || regno > 16) {
        return false;
    }

    std::unique_lock<std::mutex> debuggerLock;
    if (NativeDebuggerActive()) {
        debuggerLock = std::unique_lock<std::mutex>(
            nativeDebugger.mutex);
        if (nativeDebugger.state !=
                NativeDebuggerRunState::Stopped ||
                nativeDebugger.mainExecuting ||
                nativeDebugger.executingWorkers != 0) {
            return false;
        }
    }

    {
        std::lock_guard<std::recursive_mutex> lock(
            guestWorkqueueMutex);
        if (guestWorkqueueUpcallActive &&
                guestWorkqueueWaitingContextValid &&
                thread_id == 2) {
            Dynarmic::A32::Jit *jit =
                sharedHandle.cb != nullptr
                ? DynarmicCallbacks32Jit(sharedHandle.cb)
                : nullptr;
            if (jit == nullptr) {
                return false;
            }
            if (regno == 16) {
                jit->SetCpsr(value);
            } else {
                jit->Regs()[regno] = value;
            }
            return true;
        }
        if (guestWorkqueueUpcallActive &&
                guestWorkqueueWaitingContextValid &&
                thread_id ==
                    guestWorkqueueWaitingThreadId) {
            if (regno == 16) {
                guestWorkqueueWaitingContext.cpsr = value;
            } else {
                guestWorkqueueWaitingContext.regs[regno] =
                    value;
            }
            return true;
        }
        if (thread_id == 2) {
            return false;
        }
    }

    std::lock_guard<std::recursive_mutex> lock(
        guestThreadMutex);
    for (GuestThreadContext &thread : guestThreads) {
        if (thread.debuggerId != thread_id ||
                !thread.alive) {
            continue;
        }
        Dynarmic::A32::Jit *jit = nullptr;
        if (NativeDebuggerActive()) {
            if (thread.nativeJit != nullptr &&
                    (thread.nativeJit->debuggerHostWaitPaused ||
                     thread.nativeJit->debuggerHostCallQuiescent)) {
                /*
                 * The stopped host callback has not copied its syscall or
                 * selector result back to the JIT register file yet. Reject
                 * writes instead of reporting success and silently
                 * overwriting them on resume.
                 */
                return false;
            }
            jit = thread_id == 1
                ? (sharedHandle.cb != nullptr
                    ? DynarmicCallbacks32Jit(sharedHandle.cb)
                    : nullptr)
                : (thread.nativeJit != nullptr
                    ? thread.nativeJit->jit
                    : nullptr);
        } else if (thread_id ==
                Dynarmic_debugger_current_thread()) {
            jit = threadHandle.jit;
        }
        if (jit != nullptr) {
            if (regno == 16) {
                jit->SetCpsr(value);
            } else {
                jit->Regs()[regno] = value;
            }
            return true;
        }
        if (thread.savedValid) {
            if (regno == 16) {
                thread.saved.cpsr = value;
            } else {
                thread.saved.regs[regno] = value;
            }
            return true;
        }
        return false;
    }
    return false;
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    reg_write
 * Signature: (JIJ)I
 */
int Dynarmic_reg_1write(int index, u32 value) {
    Dynarmic::A32::Jit *jit = threadHandle.jit;
    if(jit) {
        jit->Regs()[index] = value;
    } else {
        return 1;
    }
    return 0;
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    reg_read
 * Signature: (JI)J
 */
u32 Dynarmic_reg_1read(int index) {
    Dynarmic::A32::Jit *jit = threadHandle.jit;
    if(jit) {
      return jit->Regs()[index];
    } else {
      abort();
      return -1;
    }
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    reg_read_cpsr
 * Signature: (J)I
 */
int Dynarmic_reg_1read_1cpsr() {
    Dynarmic::A32::Jit *jit = threadHandle.jit;
    if(jit) {
      return jit->Cpsr();
    } else {
      abort();
      return -1;
    }
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    reg_write_cpsr
 * Signature: (JI)I
 */
int Dynarmic_reg_1write_1cpsr(int value) {
    Dynarmic::A32::Jit *jit = threadHandle.jit;
    if(jit) {
      jit->SetCpsr(value);
      return 0;
    } else {
      abort();
      return -1;
    }
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    reg_write_c13_c0_3
 * Signature: (JI)I
 */
int Dynarmic_reg_1write_1c13_1c0_13(int value) {
    DynarmicCallbacks32 *cb = threadHandle.cb;
    if(cb) {
      DynarmicCallbacks32CP15(cb).get()->uro = value;
      return 0;
    } else {
      abort();
      return -1;
    }
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    emu_start
 * Signature: (JJ)I
 */
Dynarmic::HaltReason Dynarmic_emu_1start(u32 pc) {
    Dynarmic::HaltReason reason;
    Dynarmic::A32::Jit *jit = threadHandle.jit;
    if(jit) {
      if (ConsumePendingGuestStop()) {
        return LC32HaltReasonTrap;
      }
      Dynarmic::A32::Jit *cpu = jit;
      if(pc & 1) {
        cpu->SetCpsr(0x00000030); // Thumb user mode
      } else {
        cpu->SetCpsr(0x000001d0); // Arm user mode
      }
      cpu->Regs()[15] = (u32) (pc & ~1);
      for (;;) {
        reason = RunGuestJit(cpu);
        if (ConsumeNativeThreadStateHalt(reason) && !reason) {
          continue;
        }
        if (Dynarmic::Has(
                reason, Dynarmic::HaltReason::CacheInvalidation)) {
          reason = reason &
              ~Dynarmic::HaltReason::CacheInvalidation;
          if (!reason) {
            continue;
          }
        }
        if (Dynarmic::Has(reason, LC32HaltReasonWorkqueue)) {
          const bool transitionPending =
              GuestContextTransitionPending();
          if (transitionPending &&
                  !HandleGuestContextTransition()) {
            reason = LC32HaltReasonTrap;
            break;
          }
          /*
           * HaltExecution is level-triggered. A native guest worker can
           * prepare a workqueue upcall and halt the main JIT while the main
           * thread is inside an SVC callback. ServiceGuestSVC installs that
           * upcall before Run() observes the halt, leaving a stale
           * Workqueue bit behind. It is only an error when a transition is
           * still pending but cannot be applied.
           */
          const Dynarmic::HaltReason remaining =
              reason & ~LC32HaltReasonWorkqueue;
          if (!!remaining) {
            reason = remaining;
            break;
          }
          continue;
        }
        if (!Dynarmic::Has(reason, LC32HaltReasonSVC)) {
          break;
        }
        ServiceGuestSVC();
        if (nativeGuestThreadRetiring) {
          reason = LC32HaltReasonExit;
          break;
        }
      }
    } else {
      return LC32HaltReasonTrap;
    }
  if (!nativeGuestThreadRetiring) {
    UpdateGuestStopSignalForHalt(reason);
  }
  return reason;
}

static void ServiceDeferredGuestSVC() {
    guestDeferredSVC = false;
    ServiceGuestSVC();
}

Dynarmic::HaltReason Dynarmic_emu_1resume() {
    Dynarmic::A32::Jit *jit = threadHandle.jit;
    if (!jit) {
        return LC32HaltReasonTrap;
    }
    if (ConsumePendingGuestStop()) {
        return LC32HaltReasonTrap;
    }

    Dynarmic::HaltReason reason;
    if (guestDeferredSVC) {
        ServiceDeferredGuestSVC();
        if (nativeGuestThreadRetiring) {
            return LC32HaltReasonExit;
        }
        if (!NativeDebuggerMainContextMayRun()) {
            reason = Dynarmic::HaltReason::Step;
            UpdateGuestStopSignalForHalt(reason);
            return reason;
        }
    }
    for (;;) {
        reason = RunGuestJit(jit);
        if (ConsumeNativeThreadStateHalt(reason) && !reason) {
            continue;
        }
        if (Dynarmic::Has(
                reason, Dynarmic::HaltReason::CacheInvalidation)) {
            reason = reason &
                ~Dynarmic::HaltReason::CacheInvalidation;
            if (!reason) {
                continue;
            }
        }
        if (Dynarmic::Has(reason, LC32HaltReasonWorkqueue)) {
            const bool transitionPending =
                GuestContextTransitionPending();
            if (transitionPending &&
                    !HandleGuestContextTransition()) {
                reason = LC32HaltReasonTrap;
                break;
            }
            const Dynarmic::HaltReason remaining =
                reason & ~LC32HaltReasonWorkqueue;
            if (!!remaining) {
                reason = remaining;
                break;
            }
            if (!NativeDebuggerMainContextMayRun()) {
                reason = Dynarmic::HaltReason::Step;
                break;
            }
            continue;
        }
        if (!Dynarmic::Has(reason, LC32HaltReasonSVC)) {
            break;
        }
        const Dynarmic::HaltReason remaining =
            reason & ~LC32HaltReasonSVC;
        if (!!remaining) {
            guestDeferredSVC = true;
            reason = remaining;
            break;
        }
        ServiceDeferredGuestSVC();
        if (nativeGuestThreadRetiring) {
            reason = LC32HaltReasonExit;
            break;
        }
        if (!NativeDebuggerMainContextMayRun()) {
            reason = Dynarmic::HaltReason::Step;
            break;
        }
    }
    if (!nativeGuestThreadRetiring) {
        UpdateGuestStopSignalForHalt(reason);
    }
    return reason;
}

Dynarmic::HaltReason Dynarmic_emu_1step() {
    Dynarmic::A32::Jit *jit = threadHandle.jit;
    if (!jit) {
        return LC32HaltReasonTrap;
    }
    if (ConsumePendingGuestStop()) {
        return LC32HaltReasonTrap;
    }

    Dynarmic::HaltReason reason;
    bool drainInternalWorker = false;
    guestSingleStepping = true;
    if (guestDeferredSVC) {
        ServiceDeferredGuestSVC();
        reason = nativeGuestThreadRetiring
            ? LC32HaltReasonExit
            : Dynarmic::HaltReason::Step;
        guestSingleStepping = false;
        if (!nativeGuestThreadRetiring) {
            UpdateGuestStopSignalForHalt(reason);
        }
        return reason;
    }
    for (;;) {
        reason = drainInternalWorker
            ? RunGuestJit(jit)
            : StepGuestJit(jit);
        if (ConsumeNativeThreadStateHalt(reason) && !reason) {
            continue;
        }
        if (Dynarmic::Has(
                reason, Dynarmic::HaltReason::CacheInvalidation)) {
            reason = reason &
                ~Dynarmic::HaltReason::CacheInvalidation;
            if (!reason) {
                continue;
            }
        }
        if (Dynarmic::Has(reason, LC32HaltReasonWorkqueue)) {
            const bool wasWorkerActive = guestWorkqueueUpcallActive;
            const bool hadGuestThreadTransition =
                GuestThreadTransitionPending();
            const bool transitionPending =
                GuestContextTransitionPending();
            if (transitionPending &&
                    !HandleGuestContextTransition()) {
                reason = LC32HaltReasonTrap;
                break;
            }
            const Dynarmic::HaltReason remaining =
                reason & ~(LC32HaltReasonWorkqueue |
                           Dynarmic::HaltReason::Step);
            if (!!remaining) {
                reason = remaining;
                break;
            }
            if (!transitionPending) {
                continue;
            }
            if (hadGuestThreadTransition &&
                    !wasWorkerActive &&
                    !guestWorkqueueUpcallActive) {
                reason = Dynarmic::HaltReason::Step;
                break;
            }
            if (!wasWorkerActive && guestWorkqueueUpcallActive) {
                /*
                 * Finish an internal worker spawned by the instruction being
                 * stepped. If the debugger was already stopped in a worker,
                 * drainInternalWorker remains false and Step() retains normal
                 * single-instruction semantics for that worker.
                 */
                drainInternalWorker = true;
                continue;
            }
            if (wasWorkerActive && !guestWorkqueueUpcallActive) {
                reason = Dynarmic::HaltReason::Step;
                break;
            }
            continue;
        }
        if (!Dynarmic::Has(reason, LC32HaltReasonSVC)) {
            break;
        }
        const Dynarmic::HaltReason remaining =
            reason & ~LC32HaltReasonSVC;
        if (!!remaining) {
            guestDeferredSVC = true;
            reason = remaining;
            break;
        }
        ServiceDeferredGuestSVC();
        if (nativeGuestThreadRetiring) {
            reason = LC32HaltReasonExit;
            break;
        }
        if (!NativeDebuggerMainContextMayRun()) {
            reason = Dynarmic::HaltReason::Step;
            break;
        }
    }
    guestSingleStepping = false;
    if (!nativeGuestThreadRetiring) {
        UpdateGuestStopSignalForHalt(reason);
    }
    return reason;
}

static bool NativeDebuggerBeginExecution(
        NativeDebuggerResumeMode mode,
        gdb_thread_id_t stepThread,
        bool mainExecuting) {
    const auto requestedStopOwnerLocked =
        [mode, stepThread] {
            const gdb_thread_id_t candidate =
                mode ==
                    NativeDebuggerResumeMode::ContinueAll
                ? 1
                : stepThread;
            return NativeDebuggerNormalizeStopOwnerLocked(
                candidate != 0 ? candidate : 1);
        };
    {
        std::lock_guard<std::mutex> lock(
            nativeDebugger.mutex);
        assert(nativeDebugger.executingWorkers == 0);
        assert(nativeDebugger.state ==
            NativeDebuggerRunState::Stopped);
        /*
         * Publish the incoming selection before clearing old JIT halts. The
         * socket reader can queue ^C during this handoff and must attribute
         * the resulting stop to this request, not the previous vCont mode.
         */
        nativeDebugger.resumeMode = mode;
        nativeDebugger.stepThread = stepThread;
        if (nativeDebugger.pendingInterrupt) {
            nativeDebugger.stopOwner =
                requestedStopOwnerLocked();
            nativeDebugger.stopReason =
                LC32HaltReasonInterrupt;
            nativeDebugger.stopSignal = SIGINT;
            nativeDebugger.pendingInterrupt = false;
            nativeDebugger.resumeStarting = false;
            nativeDebugger.mainExecuting = false;
            CommitGuestStopSignal(SIGINT, false);
            return false;
        }
        nativeDebugger.resumeStarting = true;
    }

    /*
     * HaltExecution is level-triggered. A JIT which was already parked when a
     * peer published the previous stop never entered Run() to consume the
     * debugger-pause bit. Keep the coordinator in Stopped/resumeStarting while
     * clearing every acknowledged JIT. A concurrent ^C is queued under the
     * same mutex and cannot be erased by the Stopped-to-Running handoff.
     */
    ClearAllGuestJitHalts(
        LC32HaltReasonDebuggerPause);
    {
        std::lock_guard<std::mutex> lock(nativeDebugger.mutex);
        if (nativeDebugger.pendingInterrupt) {
            nativeDebugger.stopOwner =
                requestedStopOwnerLocked();
            nativeDebugger.stopReason =
                LC32HaltReasonInterrupt;
            nativeDebugger.stopSignal = SIGINT;
            nativeDebugger.pendingInterrupt = false;
            nativeDebugger.resumeStarting = false;
            nativeDebugger.mainExecuting = false;
            CommitGuestStopSignal(SIGINT, false);
            return false;
        }
        nativeDebugger.state =
            NativeDebuggerRunState::Running;
        nativeDebugger.mainExecuting = mainExecuting;
        nativeDebugger.resumeStarting = false;
        ++nativeDebugger.generation;
        debuggerInterruptRequested.store(
            false, std::memory_order_release);
        debuggerAllStopRequested.store(
            false, std::memory_order_release);
    }
    nativeDebugger.condition.notify_all();
    return true;
}

static Dynarmic::HaltReason NativeDebuggerCompleteStop() {
    std::unique_lock<std::mutex> lock(nativeDebugger.mutex);
    nativeDebugger.mainExecuting = false;
    const auto allThreadsStopped = [] {
        return !NativeDebuggerActive() ||
            (nativeDebugger.state !=
                 NativeDebuggerRunState::Running &&
             nativeDebugger.executingWorkers == 0);
    };
    auto nextHostInterrupt =
        std::chrono::steady_clock::now() +
        std::chrono::milliseconds(20);
    while (!allThreadsStopped()) {
        if (nativeDebugger.condition.wait_until(
                lock, nextHostInterrupt) !=
                std::cv_status::timeout) {
            continue;
        }
        /*
         * A waiter can be descheduled between publishing InCall and entering
         * the kernel, longer than the bounded first interrupt burst. Keep
         * retrying until every executing worker acknowledges this all-stop.
         */
        const bool retryHostInterrupt =
            (nativeDebugger.state ==
                 NativeDebuggerRunState::Stopping ||
             nativeDebugger.state ==
                 NativeDebuggerRunState::ShuttingDown) &&
            nativeDebugger.executingWorkers != 0;
        lock.unlock();
        if (retryHostInterrupt) {
            InterruptDebuggerMachCalls();
        }
        lock.lock();
        nextHostInterrupt =
            std::chrono::steady_clock::now() +
            std::chrono::milliseconds(20);
    }
    if (!NativeDebuggerActive()) {
        return LC32HaltReasonTrap;
    }
    if (nativeDebugger.state ==
            NativeDebuggerRunState::Stopping) {
        nativeDebugger.state =
            NativeDebuggerRunState::Stopped;
    }
    guestStopSignal.store(
        nativeDebugger.stopSignal,
        std::memory_order_relaxed);
    const Dynarmic::HaltReason reason =
        nativeDebugger.stopReason;
    lock.unlock();
    nativeDebugger.condition.notify_all();
    return reason;
}

bool Dynarmic_debugger_begin_main_callback_stop(
        Dynarmic::HaltReason reason) {
    /*
     * The normal protocol owner is synchronously below Dynarmic_emu_resume()
     * on this same host thread.  Completing the stop here is safe only for
     * the shared main JIT.  A native worker doing this would wait for its own
     * executingWorkers acknowledgement and deadlock, as well as compete for
     * the single RSP packet queue.
     */
    if (!NativeDebuggerActive() ||
            threadHandle.jit == nullptr ||
            sharedHandle.cb == nullptr ||
            threadHandle.jit != DynarmicCallbacks32Jit(sharedHandle.cb)) {
        return false;
    }

    NativeDebuggerRunState state;
    {
        std::lock_guard<std::mutex> lock(
            nativeDebugger.mutex);
        state = nativeDebugger.state;
    }
    if (state != NativeDebuggerRunState::Running &&
            state != NativeDebuggerRunState::Stopping) {
        return false;
    }
    if (state == NativeDebuggerRunState::Running) {
        (void)NativeDebuggerRequestStop(
            ActiveMainDebuggerThread(), reason);
    }
    (void)NativeDebuggerCompleteStop();

    {
        std::lock_guard<std::mutex> lock(
            nativeDebugger.mutex);
        if (!NativeDebuggerActive() ||
                nativeDebugger.state !=
                    NativeDebuggerRunState::Stopped) {
            return false;
        }
    }
    ++nativeDebuggerMainCallbackStopDepth;
    return true;
}

void Dynarmic_debugger_end_main_callback_stop() {
    if (nativeDebuggerMainCallbackStopDepth != 0) {
        --nativeDebuggerMainCallbackStopDepth;
    }
}

void Dynarmic_debugger_request_main_callback_step_out() {
    if (!NativeDebuggerActive() ||
            threadHandle.jit == nullptr ||
            sharedHandle.cb == nullptr ||
            threadHandle.jit != DynarmicCallbacks32Jit(sharedHandle.cb)) {
        return;
    }
    (void)NativeDebuggerRequestStop(
        ActiveMainDebuggerThread(),
        Dynarmic::HaltReason::Step,
        SIGTRAP, false);
}

void Dynarmic_debugger_request_main_session_unwind() {
    if (threadHandle.jit == nullptr ||
            sharedHandle.cb == nullptr ||
            threadHandle.jit != DynarmicCallbacks32Jit(sharedHandle.cb)) {
        return;
    }
    debuggerSessionUnwindRequested.store(
        true, std::memory_order_release);
    /* Planted only after the stopped reverse callback has run through its
     * normal return and the outer register context has been restored. */
    threadHandle.jit->HaltExecution(
        LC32HaltReasonDebuggerPause);
    if (void (*notifier)(void) =
            debuggerStopRunLoopNotifier.load(
                std::memory_order_acquire)) {
        notifier();
    }
}

static Dynarmic::HaltReason NativeDebuggerReemitPendingStop() {
    std::lock_guard<std::mutex> lock(nativeDebugger.mutex);
    nativeDebugger.state =
        NativeDebuggerRunState::Stopped;
    nativeDebugger.stopSignal =
        guestStopSignal.load(std::memory_order_relaxed);
    return nativeDebugger.stopReason;
}

Dynarmic::HaltReason Dynarmic_debugger_continue(
        gdb_thread_id_t thread_id) {
    if (!NativeDebuggerActive()) {
        if (ConsumePendingGuestStop()) {
            return LC32HaltReasonTrap;
        }
        if (thread_id == GDB_THREAD_ID_ANY) {
            thread_id =
                Dynarmic_debugger_current_thread();
        }
        if (thread_id != GDB_THREAD_ID_ALL &&
                !Dynarmic_debugger_thread_resumable(
                    thread_id)) {
            CommitGuestStopSignal(SIGTRAP, false);
            return LC32HaltReasonTrap;
        }
        if (thread_id != GDB_THREAD_ID_ALL &&
                !SelectCooperativeDebuggerThread(
                    thread_id)) {
            CommitGuestStopSignal(SIGTRAP, false);
            return LC32HaltReasonTrap;
        }
        const gdb_thread_id_t previousThread =
            cooperativeDebuggerResumeThread;
        cooperativeDebuggerResumeThread = thread_id;
        const Dynarmic::HaltReason reason =
            Dynarmic_emu_1resume();
        cooperativeDebuggerResumeThread =
            previousThread;
        return reason;
    }
    if (ConsumePendingGuestStop()) {
        return NativeDebuggerReemitPendingStop();
    }

    if (thread_id == GDB_THREAD_ID_ANY) {
        thread_id =
            Dynarmic_debugger_current_thread();
    }
    const bool continueAll =
        thread_id == GDB_THREAD_ID_ALL;
    if (!continueAll &&
            !Dynarmic_debugger_thread_resumable(
                thread_id)) {
        CommitGuestStopSignal(SIGTRAP, false);
        return LC32HaltReasonTrap;
    }
    const bool runMain = continueAll ||
        thread_id == 1 || thread_id == 2;
    if (!NativeDebuggerBeginExecution(
        continueAll
            ? NativeDebuggerResumeMode::ContinueAll
            : NativeDebuggerResumeMode::ContinueOne,
        continueAll ? 0 : thread_id,
        runMain)) {
        return NativeDebuggerCompleteStop();
    }
    if (runMain) {
        const gdb_thread_id_t mainOwner =
            ActiveMainDebuggerThread();
        if (NativeDebuggerRepublishPendingStop(
                mainOwner)) {
            return NativeDebuggerCompleteStop();
        }
        const Dynarmic::HaltReason reason =
            Dynarmic_emu_1resume();
        if (nativeDebuggerMainCallbackStopDepth != 0 &&
                Dynarmic::Has(
                    reason,
                    LC32HaltReasonRetFromGuest)) {
            /* The preserved host caller, not the all-stop coordinator, owns
             * this private callback boundary.  Keep the coordinator Running
             * and let the nested protocol frame return without a fake stop. */
            return reason;
        }
        const Dynarmic::HaltReason visibleReason =
            NativeDebuggerVisibleReason(reason);
        if (!!visibleReason) {
            const gdb_thread_id_t owner =
                ActiveMainDebuggerThread();
            (void)NativeDebuggerRequestStop(
                owner, visibleReason);
        } else {
            bool stillRunning;
            {
                std::lock_guard<std::mutex> lock(
                    nativeDebugger.mutex);
                stillRunning =
                    nativeDebugger.state ==
                        NativeDebuggerRunState::Running;
            }
            if (stillRunning) {
                (void)NativeDebuggerRequestStop(
                    ActiveMainDebuggerThread(),
                    LC32HaltReasonTrap,
                    SIGTRAP, false);
            }
        }
    }
    return NativeDebuggerCompleteStop();
}

Dynarmic::HaltReason Dynarmic_debugger_step(
        gdb_thread_id_t thread_id,
        bool continue_other_threads) {
    if (!NativeDebuggerActive()) {
        if (ConsumePendingGuestStop()) {
            return LC32HaltReasonTrap;
        }
        if (thread_id == GDB_THREAD_ID_ANY ||
                thread_id == GDB_THREAD_ID_ALL) {
            thread_id =
                Dynarmic_debugger_current_thread();
        }
        if (!Dynarmic_debugger_thread_resumable(
                thread_id)) {
            CommitGuestStopSignal(SIGTRAP, false);
            return LC32HaltReasonTrap;
        }
        if (!SelectCooperativeDebuggerThread(
                thread_id)) {
            CommitGuestStopSignal(SIGTRAP, false);
            return LC32HaltReasonTrap;
        }
        const gdb_thread_id_t previousThread =
            cooperativeDebuggerResumeThread;
        cooperativeDebuggerResumeThread = thread_id;
        const Dynarmic::HaltReason reason =
            Dynarmic_emu_1step();
        cooperativeDebuggerResumeThread =
            previousThread;
        return reason;
    }
    if (ConsumePendingGuestStop()) {
        return NativeDebuggerReemitPendingStop();
    }
    if (thread_id == GDB_THREAD_ID_ANY ||
            thread_id == GDB_THREAD_ID_ALL) {
        thread_id =
            Dynarmic_debugger_current_thread();
    }
    if (!Dynarmic_debugger_thread_resumable(
            thread_id)) {
        CommitGuestStopSignal(SIGTRAP, false);
        return LC32HaltReasonTrap;
    }

    const bool stepMain =
        thread_id == 1 || thread_id == 2;
    const bool runMain =
        stepMain || continue_other_threads;
    if (!NativeDebuggerBeginExecution(
        continue_other_threads
            ? NativeDebuggerResumeMode::
                StepOneContinueOthers
            : NativeDebuggerResumeMode::StepOne,
        thread_id, runMain)) {
        return NativeDebuggerCompleteStop();
    }
    uint64_t commandGeneration;
    {
        std::lock_guard<std::mutex> lock(
            nativeDebugger.mutex);
        commandGeneration = nativeDebugger.generation;
    }
    if (runMain) {
        const gdb_thread_id_t mainOwner =
            ActiveMainDebuggerThread();
        if (NativeDebuggerRepublishPendingStop(
                mainOwner)) {
            return NativeDebuggerCompleteStop();
        }
        Dynarmic::HaltReason reason =
            stepMain
            ? Dynarmic_emu_1step()
            : Dynarmic_emu_1resume();
        if (nativeDebuggerMainCallbackStopDepth != 0 &&
                Dynarmic::Has(
                    reason,
                    LC32HaltReasonRetFromGuest)) {
            return reason;
        }

        bool enforceOriginalStep = stepMain;
        if (stepMain) {
            const gdb_thread_id_t mainOwner =
                ActiveMainDebuggerThread();
            bool commandSuperseded;
            bool latestCommandRunsMain;
            {
                std::lock_guard<std::mutex> lock(
                    nativeDebugger.mutex);
                commandSuperseded =
                    nativeDebugger.generation !=
                        commandGeneration;
                latestCommandRunsMain =
                    nativeDebugger.state ==
                        NativeDebuggerRunState::Running &&
                    NativeDebuggerRunsThreadLocked(
                        mainOwner);
            }
            if (commandSuperseded) {
                /* A nested callback stop serviced a newer c/s command while
                 * this old step frame was inside its host call.  Never
                 * publish the old step's fallback stop after a nested c. */
                enforceOriginalStep = false;
                const Dynarmic::HaltReason visible =
                    NativeDebuggerVisibleReason(reason);
                if (latestCommandRunsMain &&
                        (!visible || visible ==
                            Dynarmic::HaltReason::Step)) {
                    reason = Dynarmic_emu_1resume();
                    if (nativeDebuggerMainCallbackStopDepth != 0 &&
                            Dynarmic::Has(
                                reason,
                                LC32HaltReasonRetFromGuest)) {
                        return reason;
                    }
                }
            }
        }
        const Dynarmic::HaltReason visibleReason =
            NativeDebuggerVisibleReason(reason);
        if (!!visibleReason || enforceOriginalStep) {
            const gdb_thread_id_t owner =
                ActiveMainDebuggerThread();
            (void)NativeDebuggerRequestStop(
                owner,
                !!visibleReason
                    ? visibleReason
                    : Dynarmic::HaltReason::Step);
        } else {
            bool stillRunning;
            {
                std::lock_guard<std::mutex> lock(
                    nativeDebugger.mutex);
                stillRunning =
                    nativeDebugger.state ==
                        NativeDebuggerRunState::Running;
            }
            if (stillRunning) {
                (void)NativeDebuggerRequestStop(
                    ActiveMainDebuggerThread(),
                    LC32HaltReasonTrap,
                    SIGTRAP, false);
            }
        }
    }
    return NativeDebuggerCompleteStop();
}

void Dynarmic_emu_1set_1debugger_1enabled(bool enabled) {
    /* A fresh enable or the outer owner's final disable consumes any
     * callback-terminal request left for the UIKit run-loop shim. */
    debuggerSessionUnwindRequested.store(
        false, std::memory_order_release);
    if (enabled && NativeGuestThreadsEnabled()) {
        {
            std::lock_guard<std::mutex> lock(
                nativeDebugger.mutex);
            nativeDebugger.state =
                NativeDebuggerRunState::Stopped;
            nativeDebugger.resumeMode =
                NativeDebuggerResumeMode::ContinueAll;
            nativeDebugger.stopOwner = 1;
            nativeDebugger.stepThread = 1;
            nativeDebugger.stopReason =
                LC32HaltReasonTrap;
            nativeDebugger.stopSignal =
                guestStopSignal.load(std::memory_order_relaxed);
            nativeDebugger.executingWorkers = 0;
            nativeDebugger.mainExecuting = false;
            nativeDebugger.resumeStarting = false;
            nativeDebugger.pendingInterrupt = false;
            debuggerAllStopRequested.store(
                true, std::memory_order_release);
        }
        guestDebuggerEnabled.store(
            true, std::memory_order_release);
        nativeDebugger.condition.notify_all();
        NotifyGuestCallbackExecutorWaiter();
        return;
    }
    if (enabled) {
        guestDebuggerEnabled.store(
            true, std::memory_order_release);
        return;
    }

    if (NativeGuestThreadsEnabled()) {
        /*
         * Debugger all-stop is level-triggered on every JIT.  A worker which
         * parked without re-entering Run() still owns the pause bit, so clear
         * it while guestDebuggerEnabled keeps all workers behind the stopped
         * coordinator.  Only then publish Disabled and release them; raw
         * post-detach resume must not immediately rediscover the old stop.
         */
        ClearAllGuestJitHalts(
            LC32HaltReasonDebuggerPause);
    }
    {
        std::lock_guard<std::mutex> lock(
            nativeDebugger.mutex);
        if (nativeDebugger.state !=
                NativeDebuggerRunState::ShuttingDown) {
            nativeDebugger.state =
                NativeDebuggerRunState::Disabled;
        }
        nativeDebugger.mainExecuting = false;
        debuggerInterruptRequested.store(
            false, std::memory_order_release);
        debuggerAllStopRequested.store(
            false, std::memory_order_release);
        /* Final release: worker predicates may run after this store. */
        guestDebuggerEnabled.store(
            false, std::memory_order_release);
    }
    nativeDebugger.condition.notify_all();
    NotifyNativeDebuggerWaiters();
}

int Dynarmic_emu_1get_1stop_1signal() {
    if (NativeDebuggerActive()) {
        std::lock_guard<std::mutex> lock(
            nativeDebugger.mutex);
        return nativeDebugger.stopSignal;
    }
    return guestStopSignal.load(std::memory_order_relaxed);
}

int Dynarmic_emu_1get_1exit_1code() {
    return guestProcessExitCode.load(
        std::memory_order_acquire);
}

void Dynarmic_emu_1set_1resume_1signal(int signal) {
    const int pending =
        pendingGuestFatalSignal.load(std::memory_order_relaxed);
    if (pending > 0 &&
            (signal == 0 || signal == pending)) {
        /*
         * A synchronous guest fault cannot be suppressed by lowercase c/s:
         * Dynarmic memory callbacks do not carry an exact instruction PC, so
         * executing here could step from a stale linked-block boundary. Keep
         * reporting the unresolved fault until the debugger changes register
         * or memory state.
         */
        reemitPendingGuestStop.store(true, std::memory_order_relaxed);
        return;
    }

    // A different signal cannot be faithfully delivered by this userland JIT.
    pendingGuestFatalSignal.store(0, std::memory_order_relaxed);
    reemitPendingGuestStop.store(false, std::memory_order_relaxed);
}

void Dynarmic_debugger_resolve_pending_stop() {
    pendingGuestFatalSignal.store(
        0, std::memory_order_relaxed);
    reemitPendingGuestStop.store(
        false, std::memory_order_relaxed);
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    emu_stop
 * Signature: (J)I
 */
int Dynarmic_emu_1stop() {
    if (NativeDebuggerActive()) {
        gdb_thread_id_t owner =
            ActiveMainDebuggerThread();
        {
            std::lock_guard<std::mutex> lock(
                nativeDebugger.mutex);
            if (nativeDebugger.resumeMode !=
                    NativeDebuggerResumeMode::ContinueAll &&
                    nativeDebugger.stepThread != 0) {
                owner = nativeDebugger.stepThread;
            }
        }
        /*
         * The selected worker can retire inside bsdthread_terminate before
         * its host loop publishes the replacement stop. Never expose a stop
         * owner that qfThreadInfo has already dropped.
         */
        if (!Dynarmic_debugger_thread_alive(owner) ||
                !Dynarmic_debugger_thread_resumable(
                    owner)) {
            owner = ActiveMainDebuggerThread();
        }
        if (!Dynarmic_debugger_thread_alive(owner)) {
            owner = 1;
        }
        debuggerInterruptRequested.store(
            true, std::memory_order_release);
        (void)NativeDebuggerRequestStop(
            owner, LC32HaltReasonInterrupt,
            SIGINT, false, true);
        return 0;
    }

    // on_interrupt is invoked by mini-gdbstub's socket-reader thread. That
    // thread has no thread-local dynarmic_thread, so use the JIT published by
    // the shared callbacks instead of threadHandle.jit.
    DynarmicCallbacks32 *callbacks = sharedHandle.cb;
    Dynarmic::A32::Jit *jit =
        DynarmicCallbacks32Jit(callbacks);
    if(jit) {
      debuggerInterruptRequested.store(true, std::memory_order_release);
      jit->HaltExecution(LC32HaltReasonInterrupt);
      InterruptDebuggerMachCalls();
    } else {
      return 1;
    }
  return 0;
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    context_alloc
 * Signature: (J)J
 */
void* Dynarmic_context_1alloc() {
    void *ctx = malloc(sizeof(struct context32));
    return ctx;
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    context_restore
 * Signature: (JJ)V
 */
void Dynarmic_context_1restore(t_context32 ctx) {
    Dynarmic::A32::Jit *jit = threadHandle.jit;
    jit->Regs() = ctx->regs;
    jit->ExtRegs() = ctx->extRegs;
    jit->SetCpsr(ctx->cpsr);
    jit->SetFpscr(ctx->fpscr);

    DynarmicCallbacks32 *cb = threadHandle.cb;
    DynarmicCallbacks32CP15(cb).get()->uro = ctx->uro;
    NativeGuestCallbackRegisterAccessEnd();
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    context_save
 * Signature: (JJ)V
 */
void Dynarmic_context_1save(t_context32 ctx) {
    NativeGuestCallbackRegisterAccessBegin();
    Dynarmic::A32::Jit *jit = threadHandle.jit;
    ctx->regs = jit->Regs();
    ctx->extRegs = jit->ExtRegs();
    ctx->cpsr = jit->Cpsr();
    ctx->fpscr = jit->Fpscr();

    DynarmicCallbacks32 *cb = threadHandle.cb;
    ctx->uro = DynarmicCallbacks32CP15(cb).get()->uro;
}

/*
 * Class:     com_github_unidbg_arm_backend_dynarmic_Dynarmic
 * Method:    free
 * Signature: (J)V
 */
void Dynarmic_free(void *ctx) {
  free(ctx);
}

#ifdef __cplusplus
}
#endif
