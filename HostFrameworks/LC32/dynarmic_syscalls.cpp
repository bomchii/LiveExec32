#include "dynarmic_internal.h"
#include "guest_timers.h"
#include "dynarmic_syscalls.h"
#include "darwin_file_syscalls.h"
#include "guest_mach_messages.h"

#include <mach/mach_host.h>
#include <mach/processor_info.h>
#include <mach/vm_purgable.h>
#include <mach/vm_statistics.h>
#include <poll.h>
#include <net/if.h>
#include <netinet/in.h>
#include <sys/resource.h>
#include <sys/sockio.h>
#include <sys/time.h>
#include <termios.h>

#ifndef PROC_PIDPATHINFO
#define PROC_PIDPATHINFO 11
#endif
#ifndef PSEMNAMLEN
#define PSEMNAMLEN 31
#endif
#ifndef SEM_VALUE_MAX
#define SEM_VALUE_MAX 32767
#endif
#ifndef MINCORE_INCORE
#define MINCORE_INCORE 0x1
#endif
#ifndef LC32_IOS_VERSION
#define LC32_IOS_VERSION "10.3.3"
#endif

#ifndef NET_RT_IFLIST
#define NET_RT_IFLIST 3
#endif
#ifndef NET_RT_IFLIST2
#define NET_RT_IFLIST2 6
#endif
#ifndef AF_LINK
#define AF_LINK 18
#endif
#ifndef RTM_VERSION
#define RTM_VERSION 5
#endif
#ifndef RTM_IFINFO
#define RTM_IFINFO 0xe
#endif
#ifndef RTA_IFP
#define RTA_IFP 0x10
#endif
#ifndef IFT_ETHER
#define IFT_ETHER 0x6
#endif
#ifndef IFF_UP
#define IFF_UP 0x1
#endif
#ifndef IFF_BROADCAST
#define IFF_BROADCAST 0x2
#endif
#ifndef IFF_RUNNING
#define IFF_RUNNING 0x40
#endif
#ifndef IFF_MULTICAST
#define IFF_MULTICAST 0x8000
#endif

extern "C" int64_t LC32FakeDateOffsetSeconds(void) {
    static const int64_t offsetSeconds = []() -> int64_t {
        const char *env = getenv("LC32_FAKE_DATE");
        if (env == nullptr || env[0] == '\0') {
            return 0;
        }
        int year = 0, month = 0, day = 0;
        if (sscanf(env, "%d-%d-%d", &year, &month, &day) != 3 ||
                year < 1970 || year > 2100 ||
                month < 1 || month > 12 ||
                day < 1 || day > 31) {
            fprintf(stderr,
                "LC32: ignoring invalid LC32_FAKE_DATE=%s (expected YYYY-MM-DD)\n",
                env);
            return 0;
        }
        struct tm targetTm = {};
        targetTm.tm_year = year - 1900;
        targetTm.tm_mon = month - 1;
        targetTm.tm_mday = day;
        targetTm.tm_hour = 12; // midday UTC avoids DST/timezone day-boundary drift
        const time_t targetEpoch = timegm(&targetTm);
        if (targetEpoch == static_cast<time_t>(-1)) {
            return 0;
        }
        const time_t launchEpoch = time(nullptr);
        const int64_t delta =
            static_cast<int64_t>(targetEpoch) - static_cast<int64_t>(launchEpoch);
        fprintf(stderr,
            "LC32: LC32_FAKE_DATE=%04d-%02d-%02d (offset=%lld s)\n",
            year, month, day, static_cast<long long>(delta));
        return delta;
    }();
    return offsetSeconds;
}

namespace {

bool IsGuestCalendarClockPort(mach_port_t port) {
    if (!MACH_PORT_VALID(port)) {
        return false;
    }
    static mach_port_t calendarClockPort = MACH_PORT_NULL;
    static std::once_flag calendarClockOnce;
    std::call_once(calendarClockOnce, [] {
        mach_port_t host = mach_host_self();
        if (host_get_clock_service(host, CALENDAR_CLOCK, &calendarClockPort) !=
                KERN_SUCCESS) {
            calendarClockPort = MACH_PORT_NULL;
        }
        mach_port_deallocate(mach_task_self(), host);
    });
    return calendarClockPort != MACH_PORT_NULL && port == calendarClockPort;
}

void SynthesizeGuestMacAddress(uint8_t mac[6]) {
    const char *bundleId = getenv("LC32_BUNDLE_ID");
    if (bundleId == nullptr || bundleId[0] == '\0') {
        mac[0] = 0x02;
        mac[1] = 0x00;
        mac[2] = 0x00;
        mac[3] = 0x00;
        mac[4] = 0x00;
        mac[5] = 0x00;
        return;
    }
    uint64_t hash = UINT64_C(14695981039346656037);
    for (const unsigned char *p =
            reinterpret_cast<const unsigned char *>(bundleId); *p != '\0'; ++p) {
        hash ^= static_cast<uint64_t>(*p);
        hash *= UINT64_C(1099511628211);
    }
    mac[0] = 0x02; // locally administered, unicast
    mac[1] = static_cast<uint8_t>((hash >> 0) & 0xFFu);
    mac[2] = static_cast<uint8_t>((hash >> 8) & 0xFFu);
    mac[3] = static_cast<uint8_t>((hash >> 16) & 0xFFu);
    mac[4] = static_cast<uint8_t>((hash >> 24) & 0xFFu);
    mac[5] = static_cast<uint8_t>((hash >> 32) & 0xFFu);
}

} // namespace
#ifndef ARM_VFP_STATE
#define ARM_VFP_STATE 2
#endif
#ifndef ARM_EXCEPTION_STATE
#define ARM_EXCEPTION_STATE 3
#endif
#ifndef PROTECTION_CLASS_A
#define PROTECTION_CLASS_A 1
#endif
#ifndef PROTECTION_CLASS_B
#define PROTECTION_CLASS_B 2
#endif
#ifndef PROTECTION_CLASS_C
#define PROTECTION_CLASS_C 3
#endif
#ifndef SM_PRIVATE
#define SM_PRIVATE 3
#endif

/* Darwin keeps some record-lock fcntl commands as SPI, so public SDKs may
 * omit their names even though the syscall ABI remains available. */
#ifndef F_SETLKWTIMEOUT
#define F_SETLKWTIMEOUT 10
#endif
#ifndef F_GETPROTECTIONCLASS
#define F_GETPROTECTIONCLASS 63
#endif
#ifndef F_SETPROTECTIONCLASS
#define F_SETPROTECTIONCLASS 64
#endif
#ifndef F_GETLKPID
#define F_GETLKPID 66
#endif
#ifndef F_SETNOSIGPIPE
#define F_SETNOSIGPIPE 73
#endif
#ifndef F_GETNOSIGPIPE
#define F_GETNOSIGPIPE 74
#endif
#ifndef F_SINGLE_WRITER
#define F_SINGLE_WRITER 76
#endif
#ifndef F_BARRIERFSYNC
#define F_BARRIERFSYNC 85
#endif
#ifndef F_OFD_SETLK
#define F_OFD_SETLK 90
#endif
#ifndef F_OFD_SETLKW
#define F_OFD_SETLKW 91
#endif
#ifndef F_OFD_GETLK
#define F_OFD_GETLK 92
#endif
#ifndef F_OFD_SETLKWTIMEOUT
#define F_OFD_SETLKWTIMEOUT 93
#endif
#ifndef F_OFD_GETLKPID
#define F_OFD_GETLKPID 94
#endif
#ifndef F_SETCONFINED
#define F_SETCONFINED 95
#endif
#ifndef F_GETCONFINED
#define F_GETCONFINED 96
#endif
#ifndef F_GETPATH_NOFIRMLINK
#define F_GETPATH_NOFIRMLINK 102
#endif

extern "C" kern_return_t host_get_io_main(
    host_t host, io_main_t *io_main) __attribute__((weak_import));
extern "C" kern_return_t host_get_io_master(
    host_t host, io_main_t *io_main) __attribute__((weak_import));

// guest syscalls
int guest_csops(pid_t pid, unsigned int ops, u32 guest_useraddr, size_t usersize) {
    char *host_useraddr = (char *)malloc(usersize);
    int result = syscallRetCarry(SYS_csops, pid, ops, host_useraddr, usersize, 0,0,0);
    if(ops == CS_OPS_STATUS) {
        // remove code signature enforcement
        *(uint32_t *)host_useraddr &= ~CS_ENFORCEMENT;
    }
    Dynarmic_mem_1write(guest_useraddr, usersize, host_useraddr);
    free(host_useraddr);
    return result;
}

int guest_csops_audittoken(pid_t pid, unsigned int ops,
        u32 guest_useraddr, size_t usersize, u32 guest_audit_token) {
    audit_token_t audit_token = {};
    if (Dynarmic_mem_1read(
            guest_audit_token, sizeof(audit_token),
            reinterpret_cast<char *>(&audit_token)) != 0) {
        return return_with_carry_direct(EFAULT, true);
    }

    std::vector<char> host_useraddr(usersize);
    int result = syscallRetCarry(
        SYS_csops_audittoken, pid, ops, host_useraddr.data(), usersize,
        &audit_token, 0, 0);
    if (usersize != 0 &&
            Dynarmic_mem_1write(
                guest_useraddr, usersize, host_useraddr.data()) != 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    return result;
}

int guest_getrlimit(int resource, u32 guest_rlp) {
    struct rlimit host_rlp;
    int result = syscallRetCarry(SYS_getrlimit, resource, &host_rlp, 0,0,0,0,0);
    Dynarmic_mem_1write(guest_rlp, sizeof(host_rlp), (char *)&host_rlp);
    return result;
}


u32 guest_mmap(u32 guest_addr, size_t len, int prot, int flags, int fildes, off_t offset) {
    len = ALIGN_DYN_SIZE(len);
    u32 result = Dynarmic_mmap(guest_addr, len, prot, flags, fildes, offset);
    if(result == -1) {
        threadHandle.cpsr->setCarry(true);
        return errno;
    }
    return result;
}

/*
 * A guest size_t is 32 bits while the native sysctl ABI uses a 64-bit
 * size_t.  In particular, the standard two-call query pattern first passes
 * oldp == NULL and expects *oldlenp to be updated.  Keep the two sizes in
 * separate storage and copy the result back even when no output buffer was
 * supplied.
 */
static constexpr size_t LC32MaximumSysctlStagingBytes = 16 * 1024 * 1024;

struct GuestSysctlStorage {
    u32 guestOldCapacity = 0;
    size_t hostOldCapacity = 0;
    size_t hostOldLength = 0;
    std::vector<char> hostOldBytes;
    std::vector<char> hostNewBytes;
};

static int PrepareGuestSysctlStorage(
        u32 guest_oldp, u32 guest_oldlenp,
        u32 guest_newp, size_t newlen,
        GuestSysctlStorage &storage) {
    if(guest_oldp) {
        if(!guest_oldlenp || Dynarmic_mem_1read(
                guest_oldlenp, sizeof(storage.guestOldCapacity),
                reinterpret_cast<char *>(&storage.guestOldCapacity)) != 0) {
            return EFAULT;
        }

        /*
         * Do not let a corrupt 32-bit capacity force a multi-gigabyte native
         * allocation.  Passing the bounded capacity to the kernel preserves
         * the normal ENOMEM/required-length result for genuinely larger
         * values while allowing ordinary sysctls to succeed.
         */
        storage.hostOldCapacity = std::min<size_t>(
            storage.guestOldCapacity, LC32MaximumSysctlStagingBytes);
        try {
            storage.hostOldBytes.resize(
                std::max<size_t>(storage.hostOldCapacity, 1));
        } catch(const std::exception &) {
            return ENOMEM;
        }
        storage.hostOldLength = storage.hostOldCapacity;
    }

    if(guest_newp) {
        if(newlen > LC32MaximumSysctlStagingBytes) return ENOMEM;
        try {
            storage.hostNewBytes.resize(std::max<size_t>(newlen, 1));
        } catch(const std::exception &) {
            return ENOMEM;
        }
        if(newlen && Dynarmic_mem_1read(
                guest_newp, newlen, storage.hostNewBytes.data()) != 0) {
            return EFAULT;
        }
    }
    return 0;
}

static int CompleteGuestSysctlStorage(
        int syscallResult, u32 guest_oldp, u32 guest_oldlenp,
        GuestSysctlStorage &storage) {
    if(syscallResult == 0 && guest_oldp) {
        const size_t copyLength = std::min({
            storage.hostOldLength,
            storage.hostOldCapacity,
            static_cast<size_t>(storage.guestOldCapacity),
        });
        if(copyLength && Dynarmic_mem_1write(
                guest_oldp, copyLength,
                storage.hostOldBytes.data()) != 0) {
            return EFAULT;
        }
    }

    if(guest_oldlenp) {
        const bool lengthOverflow = storage.hostOldLength > UINT32_MAX;
        u32 guestOldLength = lengthOverflow
            ? UINT32_MAX : static_cast<u32>(storage.hostOldLength);
        if(Dynarmic_mem_1write(
                guest_oldlenp, sizeof(guestOldLength),
                reinterpret_cast<char *>(&guestOldLength)) != 0) {
            return EFAULT;
        }
        if(lengthOverflow && syscallResult == 0) return EOVERFLOW;
    }
    return 0;
}

static bool LC32SysctlSpoofEnabled() {
    const char *disable = getenv("LC32_DISABLE_SYSCTL_SPOOF");
    return !(disable != nullptr && disable[0] != '\0' &&
             strcmp(disable, "0") != 0);
}

static uint64_t LC32ConfiguredMemoryLimitBytes() {
    const char *env = getenv("LC32_MEMORY_LIMIT_MB");
    uint64_t limitMB = 1024;
    if (env != nullptr && env[0] != '\0') {
        char *end = nullptr;
        unsigned long long parsed = strtoull(env, &end, 10);
        if (end != env && *end == '\0') {
            limitMB = std::min<uint64_t>(
                std::max<uint64_t>(parsed, 256), 2048);
        }
    }
    return limitMB * 1024ULL * 1024ULL;
}

static bool LC32IsHostIPad() {
    static const bool isIPad = [] {
        char machine[64] = {};
        size_t size = sizeof(machine);
        if (sysctlbyname("hw.machine", machine, &size, nullptr, 0) == 0) {
            return strstr(machine, "iPad") != nullptr;
        }
        return false;
    }();
    return isIPad;
}

static int WriteGuestSysctlValue(
        const void *data, size_t dataSize,
        u32 guest_oldp, u32 guest_oldlenp) {
    if (guest_oldp && !guest_oldlenp) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (dataSize > UINT32_MAX) {
        return return_with_carry_direct(EOVERFLOW, true);
    }

    u32 guestCapacity = 0;
    if (guest_oldp && Dynarmic_mem_1read(
            guest_oldlenp, sizeof(guestCapacity),
            reinterpret_cast<char *>(&guestCapacity)) != 0) {
        return return_with_carry_direct(EFAULT, true);
    }

    u32 requiredLength = static_cast<u32>(dataSize);
    if (guest_oldlenp && Dynarmic_mem_1write(
            guest_oldlenp, sizeof(requiredLength),
            reinterpret_cast<char *>(&requiredLength)) != 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (!guest_oldp) {
        return return_with_carry_direct(0, false);
    }
    if (guestCapacity < requiredLength) {
        return return_with_carry_direct(ENOMEM, true);
    }
    if (dataSize != 0 && !write_guest_memory_with_permissions(
            guest_oldp, data, dataSize, PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return return_with_carry_direct(0, false);
}

static bool HandleGuestSysctlByName(
        const char *name, u32 guest_oldp, u32 guest_oldlenp,
        u32 guest_newp, size_t newlen, int *outResult) {
    if (name == nullptr || guest_newp != 0 || newlen != 0) {
        return false;
    }

    if (strcmp(name, "kern.boottime") == 0) {
        struct timeval hostBoottime = {};
        size_t hostLength = sizeof(hostBoottime);
        if (sysctlbyname("kern.boottime", &hostBoottime, &hostLength,
                nullptr, 0) != 0) {
            const int savedErrno = errno;
            *outResult = return_with_carry_direct(
                savedErrno != 0 ? savedErrno : EIO, true);
            return true;
        }
        static_assert(sizeof(timeval_32) == 8,
            "unexpected ARM32 timeval layout");
        timeval_32 guestBoottime = {
            static_cast<int32_t>(hostBoottime.tv_sec),
            static_cast<int32_t>(hostBoottime.tv_usec),
        };
        *outResult = WriteGuestSysctlValue(
            &guestBoottime, sizeof(guestBoottime), guest_oldp, guest_oldlenp);
        return true;
    }

    if (!LC32SysctlSpoofEnabled()) {
        return false;
    }

    if (strcmp(name, "hw.machine") == 0) {
        const char *overrideMachine = getenv("LC32_HW_MACHINE");
        const char *value = nullptr;
        if (overrideMachine != nullptr && overrideMachine[0] != '\0') {
            value = overrideMachine;
        } else {
            const char *bundleId = getenv("LC32_BUNDLE_ID");
            if (bundleId != nullptr && (
                    strcasecmp(bundleId, "com.ea.deadspace.bv") == 0 ||
                    strcasecmp(bundleId, "com.ea.deadspace.inc") == 0 ||
                    strncasecmp(bundleId, "com.firemint.realracing2", 24) == 0)) {
                value = "iPhone5,1";
            } else {
                value = LC32IsHostIPad() ? "iPad3,4" : "iPhone5,2";
            }
        }
        *outResult = WriteGuestSysctlValue(
            value, strlen(value) + 1, guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "sysctl.proc_native") == 0) {
        const int32_t value = 1;
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.activecpu") == 0 ||
            strcmp(name, "hw.ncpu") == 0 ||
            strcmp(name, "hw.physicalcpu") == 0 ||
            strcmp(name, "hw.physicalcpu_max") == 0 ||
            strcmp(name, "hw.logicalcpu") == 0 ||
            strcmp(name, "hw.logicalcpu_max") == 0) {
        const int32_t value = 2;
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.cachelinesize") == 0) {
        const int32_t value = 64;
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.l1icachesize") == 0 ||
            strcmp(name, "hw.l1dcachesize") == 0) {
        const int32_t value = 32768;
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.l2cachesize") == 0) {
        const int32_t value = 1048576;
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.cpufrequency") == 0 ||
            strcmp(name, "hw.cpufrequency_max") == 0) {
        const int32_t value = 1300000000;
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.cpufrequency_min") == 0) {
        const int32_t value = 600000000;
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.busfrequency") == 0 ||
            strcmp(name, "hw.busfrequency_min") == 0 ||
            strcmp(name, "hw.busfrequency_max") == 0) {
        const int32_t value = 100000000;
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.tbfrequency") == 0) {
        const int32_t value = 24000000;
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.pagesize") == 0 ||
            strcmp(name, "vm.pagesize") == 0) {
        const int32_t value = static_cast<int32_t>(DYN_PAGE_SIZE);
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strncmp(name, "hw.optional.", 12) == 0) {
        const char *feature = name + 12;
        if (strcmp(feature, "floatingpoint") == 0 ||
                strcmp(feature, "vfp") == 0 ||
                strcmp(feature, "vfpv3") == 0 ||
                strcmp(feature, "neon") == 0 ||
                strcmp(feature, "neon_fp16") == 0 ||
                strcmp(feature, "neon_hpfp") == 0 ||
                strcmp(feature, "armv7") == 0 ||
                strcmp(feature, "thumb2") == 0) {
            const int32_t value = 1;
            *outResult = WriteGuestSysctlValue(
                &value, sizeof(value), guest_oldp, guest_oldlenp);
            return true;
        }
        if (strcmp(feature, "arm64") == 0 ||
                strcmp(feature, "neon_aes") == 0 ||
                strcmp(feature, "neon_pmull") == 0 ||
                strcmp(feature, "neon_sha1") == 0 ||
                strcmp(feature, "neon_sha2") == 0) {
            const int32_t value = 0;
            *outResult = WriteGuestSysctlValue(
                &value, sizeof(value), guest_oldp, guest_oldlenp);
            return true;
        }
        *outResult = return_with_carry_direct(ENOENT, true);
        return true;
    }
    if (strcmp(name, "kern.hostname") == 0) {
        const char *value = LC32IsHostIPad() ? "iPad" : "iPhone";
        *outResult = WriteGuestSysctlValue(
            value, strlen(value) + 1, guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.model") == 0) {
        const char *value = LC32IsHostIPad() ? "P101AP" : "N42AP";
        *outResult = WriteGuestSysctlValue(
            value, strlen(value) + 1, guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.cputype") == 0) {
        const int32_t value = 12; // CPU_TYPE_ARM
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.cpusubtype") == 0) {
        const int32_t value = 11; // CPU_SUBTYPE_ARM_V7S
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.cpu64bit_capable") == 0) {
        const int32_t value = 0;
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.memsize") == 0) {
        const uint64_t value = LC32ConfiguredMemoryLimitBytes();
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "hw.physmem") == 0 || strcmp(name, "hw.usermem") == 0) {
        const uint32_t value = static_cast<uint32_t>(
            std::min<uint64_t>(LC32ConfiguredMemoryLimitBytes(),
                512ULL * 1024ULL * 1024ULL));
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "kern.osversion") == 0) {
        const char value[] = "14G60";
        *outResult = WriteGuestSysctlValue(
            value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "kern.osrelease") == 0) {
        const char value[] = "16.7.0";
        *outResult = WriteGuestSysctlValue(
            value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "kern.osproductversion") == 0) {
        const char *overrideVer = getenv("LC32_IOS_VERSION");
        const char *value = (overrideVer && overrideVer[0] != '\0')
            ? overrideVer : LC32_IOS_VERSION;
        *outResult = WriteGuestSysctlValue(
            value, strlen(value) + 1, guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "kern.usrstack") == 0 ||
            strcmp(name, "kern.usrstack32") == 0) {
        const uint32_t value = 0x80100000u;
        *outResult = WriteGuestSysctlValue(
            &value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    if (strcmp(name, "kern.version") == 0) {
        const char value[] =
            "Darwin Kernel Version 16.7.0: Mon Jun 19 20:09:20 PDT 2017; "
            "root:xnu-3789.70.16~4/RELEASE_ARM_S5L8960X";
        *outResult = WriteGuestSysctlValue(
            value, sizeof(value), guest_oldp, guest_oldlenp);
        return true;
    }
    return false;
}

int guest___sysctl(u32 guest_name, u_int namelen, u32 guest_oldp,
        u32 guest_oldlenp, u32 guest_newp, size_t newlen) {
    // TODO: fake stuff like CPU architecture and KERN_USRSTACK32
    int host_name[0x10];
    if(namelen > sizeof(host_name) / sizeof(host_name[0])) {
        return return_with_carry_direct(EINVAL, true);
    }
    if(namelen && Dynarmic_mem_1read(
            guest_name, sizeof(int) * namelen,
            reinterpret_cast<char *>(host_name)) != 0) {
        return return_with_carry_direct(EFAULT, true);
    }

    if(namelen == 2 && !guest_newp && newlen == 0) {
        const char *mappedName = nullptr;
        if(host_name[0] == CTL_KERN) {
            if(host_name[1] == KERN_BOOTTIME) mappedName = "kern.boottime";
            else if(host_name[1] == KERN_OSRELEASE) mappedName = "kern.osrelease";
            else if(host_name[1] == KERN_OSVERSION) mappedName = "kern.osversion";
            else if(host_name[1] == KERN_HOSTNAME) mappedName = "kern.hostname";
#ifdef KERN_USRSTACK32
            else if(host_name[1] == KERN_USRSTACK32) mappedName = "kern.usrstack";
#else
            else if(host_name[1] == 35) mappedName = "kern.usrstack";
#endif
        } else if(host_name[0] == CTL_HW) {
            if(host_name[1] == HW_MACHINE) mappedName = "hw.machine";
            else if(host_name[1] == HW_MODEL) mappedName = "hw.model";
            else if(host_name[1] == HW_NCPU) mappedName = "hw.ncpu";
            else if(host_name[1] == HW_PAGESIZE) mappedName = "hw.pagesize";
#ifdef HW_AVAILCPU
            else if(host_name[1] == HW_AVAILCPU) mappedName = "hw.activecpu";
#endif
#ifdef HW_CACHELINE
            else if(host_name[1] == HW_CACHELINE) mappedName = "hw.cachelinesize";
#endif
#ifdef HW_L1ICACHESIZE
            else if(host_name[1] == HW_L1ICACHESIZE) mappedName = "hw.l1icachesize";
#endif
#ifdef HW_L1DCACHESIZE
            else if(host_name[1] == HW_L1DCACHESIZE) mappedName = "hw.l1dcachesize";
#endif
#ifdef HW_L2CACHESIZE
            else if(host_name[1] == HW_L2CACHESIZE) mappedName = "hw.l2cachesize";
#endif
#ifdef HW_CPU_FREQ
            else if(host_name[1] == HW_CPU_FREQ) mappedName = "hw.cpufrequency";
#endif
#ifdef HW_BUS_FREQ
            else if(host_name[1] == HW_BUS_FREQ) mappedName = "hw.busfrequency";
#endif
#ifdef HW_TB_FREQ
            else if(host_name[1] == HW_TB_FREQ) mappedName = "hw.tbfrequency";
#endif
            else if(host_name[1] == HW_PHYSMEM) mappedName = "hw.physmem";
            else if(host_name[1] == HW_USERMEM) mappedName = "hw.usermem";
            else if(host_name[1] == HW_MEMSIZE) mappedName = "hw.memsize";
        }
        if(mappedName != nullptr) {
            int spoofResult = 0;
            if(HandleGuestSysctlByName(
                    mappedName, guest_oldp, guest_oldlenp,
                    guest_newp, newlen, &spoofResult)) {
                return spoofResult;
            }
        }
    }

    // Never leak 64-bit host if_msghdr structs from PF_ROUTE into ARM32 buffers.
    // Match both AF_UNSPEC (0) and AF_LINK (18) for NET_RT_IFLIST and synthesize
    // an exact ARM32 if_msghdr + sockaddr_dl for en0 with a stable local MAC.
    if(namelen >= 5 && host_name[0] == CTL_NET &&
            host_name[1] == PF_ROUTE &&
            host_name[2] == 0 &&
            (host_name[3] == 0 || host_name[3] == AF_LINK) &&
            (host_name[4] == NET_RT_IFLIST ||
             host_name[4] == NET_RT_IFLIST2) &&
            !guest_newp && newlen == 0) {
        if(host_name[4] == NET_RT_IFLIST2) {
            if(guest_oldlenp) {
                u32 zeroLength = 0;
                if(Dynarmic_mem_1write(
                        guest_oldlenp, sizeof(zeroLength),
                        reinterpret_cast<char *>(&zeroLength)) != 0) {
                    return return_with_carry_direct(EFAULT, true);
                }
            }
            return return_with_carry_direct(0, false);
        }

        struct __attribute__((packed, aligned(4))) GuestIfData32 {
            uint8_t ifi_type;
            uint8_t ifi_typelen;
            uint8_t ifi_physical;
            uint8_t ifi_addrlen;
            uint8_t ifi_hdrlen;
            uint8_t ifi_recvquota;
            uint8_t ifi_xmitquota;
            uint8_t ifi_unused1;
            uint32_t ifi_mtu;
            uint32_t ifi_metric;
            uint32_t ifi_baudrate;
            uint32_t ifi_ipackets;
            uint32_t ifi_ierrors;
            uint32_t ifi_opackets;
            uint32_t ifi_oerrors;
            uint32_t ifi_collisions;
            uint32_t ifi_ibytes;
            uint32_t ifi_obytes;
            uint32_t ifi_imcasts;
            uint32_t ifi_omcasts;
            uint32_t ifi_iqdrops;
            uint32_t ifi_noproto;
            uint32_t ifi_recvtiming;
            uint32_t ifi_xmittiming;
            int32_t ifi_lastchange_sec;
            int32_t ifi_lastchange_usec;
            uint32_t ifi_unused2;
            uint32_t ifi_hwassist;
            uint32_t ifi_reserved1;
            uint32_t ifi_reserved2;
        };
        struct __attribute__((packed, aligned(4))) GuestIfMsghdr32 {
            uint16_t ifm_msglen;
            uint8_t ifm_version;
            uint8_t ifm_type;
            int32_t ifm_addrs;
            int32_t ifm_flags;
            uint16_t ifm_index;
            uint16_t _ifm_pad;
            GuestIfData32 ifm_data;
        };
        struct __attribute__((packed, aligned(4))) GuestSockaddrDl32 {
            uint8_t sdl_len;
            uint8_t sdl_family;
            uint16_t sdl_index;
            uint8_t sdl_type;
            uint8_t sdl_nlen;
            uint8_t sdl_alen;
            uint8_t sdl_slen;
            char sdl_data[12];
        };
        struct __attribute__((packed, aligned(4))) GuestIfListMsg32 {
            GuestIfMsghdr32 hdr;
            GuestSockaddrDl32 dl;
        };
        static_assert(sizeof(GuestIfData32) == 96,
            "unexpected ARM32 if_data layout");
        static_assert(sizeof(GuestIfMsghdr32) == 112,
            "unexpected ARM32 if_msghdr layout");
        static_assert(sizeof(GuestSockaddrDl32) == 20,
            "unexpected ARM32 sockaddr_dl layout");
        static_assert(sizeof(GuestIfListMsg32) == 132,
            "unexpected ARM32 NET_RT_IFLIST message layout");

        const u32 msgLength = sizeof(GuestIfListMsg32);
        if(guest_oldp && !guest_oldlenp) {
            return return_with_carry_direct(EFAULT, true);
        }
        u32 guestCapacity = 0;
        if(guest_oldp && Dynarmic_mem_1read(
                guest_oldlenp, sizeof(guestCapacity),
                reinterpret_cast<char *>(&guestCapacity)) != 0) {
            return return_with_carry_direct(EFAULT, true);
        }
        if(guest_oldlenp && Dynarmic_mem_1write(
                guest_oldlenp, sizeof(msgLength),
                const_cast<char *>(reinterpret_cast<const char *>(&msgLength))) != 0) {
            return return_with_carry_direct(EFAULT, true);
        }
        if(!guest_oldp) {
            return return_with_carry_direct(0, false);
        }
        if(guestCapacity < msgLength) {
            return return_with_carry_direct(ENOMEM, true);
        }

        GuestIfListMsg32 msg = {};
        const uint16_t ifIndex =
            namelen >= 6 && host_name[5] > 0
                ? static_cast<uint16_t>(host_name[5]) : uint16_t{1};
        msg.hdr.ifm_msglen = static_cast<uint16_t>(msgLength);
        msg.hdr.ifm_version = RTM_VERSION;
        msg.hdr.ifm_type = RTM_IFINFO;
        msg.hdr.ifm_addrs = RTA_IFP;
        msg.hdr.ifm_flags =
            IFF_UP | IFF_BROADCAST | IFF_RUNNING | IFF_MULTICAST;
        msg.hdr.ifm_index = ifIndex;
        msg.hdr.ifm_data.ifi_type = IFT_ETHER;
        msg.hdr.ifm_data.ifi_typelen = 6;
        msg.hdr.ifm_data.ifi_addrlen = 6;
        msg.hdr.ifm_data.ifi_hdrlen = 14;
        msg.hdr.ifm_data.ifi_mtu = 1500;

        msg.dl.sdl_len = sizeof(GuestSockaddrDl32);
        msg.dl.sdl_family = AF_LINK;
        msg.dl.sdl_index = ifIndex;
        msg.dl.sdl_type = IFT_ETHER;
        msg.dl.sdl_nlen = 3;
        msg.dl.sdl_alen = 6;
        msg.dl.sdl_slen = 0;
        memcpy(msg.dl.sdl_data, "en0", 3);
        uint8_t mac[6] = {};
        SynthesizeGuestMacAddress(mac);
        memcpy(msg.dl.sdl_data + 3, mac, sizeof(mac));

        if(Dynarmic_mem_1write(
                guest_oldp, msgLength,
                reinterpret_cast<char *>(&msg)) != 0) {
            return return_with_carry_direct(EFAULT, true);
        }
        return return_with_carry_direct(0, false);
    }

    /*
     * KERN_PROC returns a kinfo_proc whose layout contains pointers, longs,
     * timevals, and other ABI-sized fields.  Forwarding an armv7 caller's
     * 492-byte buffer to the arm64 kernel returns ENOMEM (and copying a
     * native result verbatim would be corrupt even if it fit).  Old crash
     * reporters commonly use KERN_PROC_PID only to inspect p_flag, so stage
     * a native query and publish the stable leading armv7 scalar fields.
     * Keep the rest zero until a consumer needs a complete field-by-field
     * kinfo_proc translation.
     */
    constexpr int GuestCtlKern = 1;
    constexpr int GuestKernProc = 14;
    constexpr int GuestKernProcAll = 0;
    constexpr int GuestKernProcPid = 1;
    constexpr int GuestKernProcUid = 3;
    constexpr u32 GuestKinfoProc32Size = 492;
    constexpr size_t GuestExternProcFlagOffset = 16;
    constexpr size_t GuestExternProcStatusOffset = 20;
    constexpr size_t GuestExternProcPidOffset = 24;
    constexpr size_t GuestExternProcOriginalParentPidOffset = 28;
    constexpr int GuestProcessFlagLp64 = 0x00000004;
    constexpr int GuestProcessFlagTraced = 0x00000800;

    auto writeTranslatedKinfoProc32 = [&](const int *queryName,
            u_int queryNamelen, bool emptyResult) -> int {
        if(guest_oldp && !guest_oldlenp) {
            return return_with_carry_direct(EFAULT, true);
        }

        u32 guestCapacity = 0;
        if(guest_oldp && Dynarmic_mem_1read(
                guest_oldlenp, sizeof(guestCapacity),
                reinterpret_cast<char *>(&guestCapacity)) != 0) {
            return return_with_carry_direct(EFAULT, true);
        }

        if(emptyResult) {
            u32 zeroLength = 0;
            if(guest_oldlenp && Dynarmic_mem_1write(
                    guest_oldlenp, sizeof(zeroLength),
                    reinterpret_cast<char *>(&zeroLength)) != 0) {
                return return_with_carry_direct(EFAULT, true);
            }
            return return_with_carry_direct(0, false);
        }

        struct kinfo_proc hostProcess = {};
        size_t hostLength = sizeof(hostProcess);
        const int hostResult = syscallRetCarry(
            SYS_sysctl, queryName, queryNamelen,
            &hostProcess, &hostLength, nullptr, 0, 0);
        if(threadHandle.cpsr->hasCarry()) return hostResult;

        u32 guestLength = hostLength == 0
            ? 0 : GuestKinfoProc32Size;
        if(guest_oldlenp && Dynarmic_mem_1write(
                guest_oldlenp, sizeof(guestLength),
                reinterpret_cast<char *>(&guestLength)) != 0) {
            return return_with_carry_direct(EFAULT, true);
        }
        if(!guest_oldp || guestLength == 0) {
            return return_with_carry_direct(0, false);
        }
        if(guestCapacity < guestLength) {
            return return_with_carry_direct(ENOMEM, true);
        }

        std::array<uint8_t, GuestKinfoProc32Size> guestProcess = {};
        int32_t guestFlags = hostProcess.kp_proc.p_flag &
            ~(GuestProcessFlagLp64 | GuestProcessFlagTraced);
        if(guestDebuggerEnabled.load(std::memory_order_acquire)) {
            guestFlags |= GuestProcessFlagTraced;
        }
        const int32_t guestStatus = hostProcess.kp_proc.p_stat;
        const int32_t guestPid = hostProcess.kp_proc.p_pid;
        const int32_t guestOriginalParentPid = hostProcess.kp_proc.p_oppid;
        memcpy(guestProcess.data() + GuestExternProcFlagOffset,
            &guestFlags, sizeof(guestFlags));
        memcpy(guestProcess.data() + GuestExternProcStatusOffset,
            &guestStatus, sizeof(guestStatus));
        memcpy(guestProcess.data() + GuestExternProcPidOffset,
            &guestPid, sizeof(guestPid));
        memcpy(guestProcess.data() +
            GuestExternProcOriginalParentPidOffset,
            &guestOriginalParentPid, sizeof(guestOriginalParentPid));
        if(Dynarmic_mem_1write(
                guest_oldp, guestProcess.size(),
                reinterpret_cast<char *>(guestProcess.data())) != 0) {
            return return_with_carry_direct(EFAULT, true);
        }
        return return_with_carry_direct(0, false);
    };

    if(namelen == 4 && host_name[0] == GuestCtlKern &&
            host_name[1] == GuestKernProc &&
            host_name[2] == GuestKernProcPid && !guest_newp && newlen == 0) {
        return writeTranslatedKinfoProc32(host_name, namelen, false);
    }
    if(namelen >= 3 && namelen <= 4 && host_name[0] == GuestCtlKern &&
            host_name[1] == GuestKernProc &&
            (host_name[2] == GuestKernProcAll ||
             (host_name[2] == GuestKernProcUid && namelen == 4)) &&
            !guest_newp && newlen == 0) {
        const bool emptyResult = host_name[2] == GuestKernProcUid &&
            static_cast<uid_t>(host_name[3]) != getuid() &&
            static_cast<uid_t>(host_name[3]) != geteuid();
        int selfName[4] = {
            GuestCtlKern, GuestKernProc, GuestKernProcPid,
            static_cast<int>(getpid())
        };
        return writeTranslatedKinfoProc32(selfName, 4, emptyResult);
    }

    GuestSysctlStorage storage;
    const int prepareError = PrepareGuestSysctlStorage(
        guest_oldp, guest_oldlenp, guest_newp, newlen, storage);
    if(prepareError) return return_with_carry_direct(prepareError, true);

    const int result = syscallRetCarry(SYS_sysctl,
        host_name, namelen,
        guest_oldp ? storage.hostOldBytes.data() : nullptr,
        guest_oldlenp ? &storage.hostOldLength : nullptr,
        guest_newp ? storage.hostNewBytes.data() : nullptr, newlen,
        0);

    const int completionError = CompleteGuestSysctlStorage(
        result, guest_oldp, guest_oldlenp, storage);
    if(completionError)
        return return_with_carry_direct(completionError, true);
    return result;
}

int guest___sysctlbyname(u32 guest_name, u_int namelen, u32 guest_oldp,
        u32 guest_oldlenp, u32 guest_newp, size_t newlen) {
    // TODO: fake stuff like CPU architecture and KERN_USRSTACK32
    std::array<char, PATH_MAX> host_name = {};
    if(namelen >= host_name.size()) {
        return return_with_carry_direct(ENAMETOOLONG, true);
    }
    if(namelen != 0 && !read_guest_memory_with_permissions(
            guest_name, host_name.data(), namelen, PROT_READ)) {
        return return_with_carry_direct(EFAULT, true);
    }

    int spoofResult = 0;
    if(HandleGuestSysctlByName(
            host_name.data(), guest_oldp, guest_oldlenp,
            guest_newp, newlen, &spoofResult)) {
        return spoofResult;
    }

    GuestSysctlStorage storage;
    const int prepareError = PrepareGuestSysctlStorage(
        guest_oldp, guest_oldlenp, guest_newp, newlen, storage);
    if(prepareError) return return_with_carry_direct(prepareError, true);

    const int result = syscallRetCarry(SYS_sysctlbyname,
        host_name.data(), namelen,
        guest_oldp ? storage.hostOldBytes.data() : nullptr,
        guest_oldlenp ? &storage.hostOldLength : nullptr,
        guest_newp ? storage.hostNewBytes.data() : nullptr, newlen,
        0);

    const int completionError = CompleteGuestSysctlStorage(
        result, guest_oldp, guest_oldlenp, storage);
    if(completionError)
        return return_with_carry_direct(completionError, true);
    return result;
}

namespace {

struct AttrCmnFieldInfo {
    uint32_t bit;
    size_t hostSize;
    bool isTimespec;
    bool isAttrRef;
};

constexpr uint32_t kAttrCmnReturnedAttrsBit = 0x80000000u;
constexpr uint32_t kAttrCmnTimespecMask =
    ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME |
    ATTR_CMN_ACCTIME | ATTR_CMN_BKUPTIME |
    0x10000000u; // ATTR_CMN_ADDEDTIME

constexpr AttrCmnFieldInfo kAttrCmnFields[] = {
    {0x00000001u, 8,  false, true},  // ATTR_CMN_NAME
    {0x00000002u, 4,  false, false}, // ATTR_CMN_DEVID
    {0x00000004u, 8,  false, false}, // ATTR_CMN_FSID
    {0x00000008u, 4,  false, false}, // ATTR_CMN_OBJTYPE
    {0x00000010u, 4,  false, false}, // ATTR_CMN_OBJTAG
    {0x00000020u, 8,  false, false}, // ATTR_CMN_OBJID
    {0x00000040u, 8,  false, false}, // ATTR_CMN_OBJPERMANENTID
    {0x00000080u, 8,  false, false}, // ATTR_CMN_PAROBJID
    {0x00000100u, 4,  false, false}, // ATTR_CMN_SCRIPT
    {0x00000200u, 16, true,  false}, // ATTR_CMN_CRTIME
    {0x00000400u, 16, true,  false}, // ATTR_CMN_MODTIME
    {0x00000800u, 16, true,  false}, // ATTR_CMN_CHGTIME
    {0x00001000u, 16, true,  false}, // ATTR_CMN_ACCTIME
    {0x00002000u, 16, true,  false}, // ATTR_CMN_BKUPTIME
    {0x00004000u, 32, false, false}, // ATTR_CMN_FNDRINFO
    {0x00008000u, 4,  false, false}, // ATTR_CMN_OWNERID
    {0x00010000u, 4,  false, false}, // ATTR_CMN_GRPID
    {0x00020000u, 4,  false, false}, // ATTR_CMN_ACCESSMASK
    {0x00040000u, 4,  false, false}, // ATTR_CMN_FLAGS
    {0x00080000u, 4,  false, false}, // ATTR_CMN_GEN_COUNT
    {0x00100000u, 4,  false, false}, // ATTR_CMN_DOCUMENT_ID
    {0x00200000u, 4,  false, false}, // ATTR_CMN_USERACCESS
    {0x00400000u, 8,  false, true},  // ATTR_CMN_EXTENDED_SECURITY
    {0x00800000u, 16, false, false}, // ATTR_CMN_UUID
    {0x01000000u, 16, false, false}, // ATTR_CMN_GRPUUID
    {0x02000000u, 8,  false, false}, // ATTR_CMN_FILEID
    {0x04000000u, 8,  false, false}, // ATTR_CMN_PARENTID
    {0x08000000u, 8,  false, true},  // ATTR_CMN_FULLPATH
    {0x10000000u, 16, true,  false}, // ATTR_CMN_ADDEDTIME
    {0x40000000u, 4,  false, false}, // ATTR_CMN_DATA_PROTECT_FLAGS
};

size_t CountCommonTimespecs(uint32_t commonattr) {
    uint32_t mask = commonattr & kAttrCmnTimespecMask;
    size_t count = 0;
    while (mask != 0) {
        mask &= mask - 1u;
        ++count;
    }
    return count;
}

} // namespace

static int GuestGetattrlistImpl(bool byFd, u32 guest_path, int fd,
                                u32 guest_attrList, u32 guest_attrBuf,
                                size_t attrBufSize, unsigned long options) {
    char host_path[PATH_MAX];
    if (!byFd) {
        const int path_error = LC32GuestPathToHost(guest_path, host_path);
        if (path_error != 0) {
            return return_with_carry_direct(path_error, true);
        }
    }
    if (guest_attrList == 0 || (attrBufSize != 0 && guest_attrBuf == 0)) {
        return return_with_carry_direct(EFAULT, true);
    }
    struct attrlist host_attrList = {};
    if (!read_guest_memory_with_permissions(
            guest_attrList, &host_attrList, sizeof(host_attrList), PROT_READ)) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (attrBufSize > LC32MaximumSysctlStagingBytes) {
        return return_with_carry_direct(ENOMEM, true);
    }

    const size_t maxExtraBytes =
        CountCommonTimespecs(host_attrList.commonattr) *
        (sizeof(struct timespec) - sizeof(timespec_32));
    const size_t hostAllocSize = std::min<size_t>(
        attrBufSize + maxExtraBytes, LC32MaximumSysctlStagingBytes);
    std::vector<char> host_attrBuf;
    try {
        host_attrBuf.assign(std::max<size_t>(hostAllocSize, 1), 0);
    } catch (const std::bad_alloc &) {
        return return_with_carry_direct(ENOMEM, true);
    }

    const int result = byFd
        ? syscallRetCarry(
            SYS_fgetattrlist, fd, &host_attrList,
            host_attrBuf.data(), hostAllocSize, options, 0, 0)
        : syscallRetCarry(
            SYS_getattrlist, host_path, &host_attrList,
            host_attrBuf.data(), hostAllocSize, options, 0, 0);
    if (threadHandle.cpsr->hasCarry() || result != 0) {
        return result;
    }
    if (attrBufSize == 0) {
        return result;
    }

    uint32_t hostReturnedLen = 0;
    if (hostAllocSize >= sizeof(hostReturnedLen)) {
        memcpy(&hostReturnedLen, host_attrBuf.data(), sizeof(hostReturnedLen));
    }
    const size_t hostValidBytes = std::min<size_t>(
        hostReturnedLen > 0 ? hostReturnedLen : hostAllocSize, hostAllocSize);

    if (maxExtraBytes == 0 || hostValidBytes < sizeof(uint32_t)) {
        const size_t copyLen = std::min(hostValidBytes, attrBufSize);
        if (copyLen != 0 && !write_guest_memory_with_permissions(
                guest_attrBuf, host_attrBuf.data(), copyLen, PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
        return result;
    }

    uint32_t activeCommon = host_attrList.commonattr;
    size_t hostCursor = sizeof(uint32_t);
    size_t guestCursor = sizeof(uint32_t);
    std::vector<char> guestAttrBuf(attrBufSize, 0);

    const bool hasReturnedAttrs =
        (host_attrList.commonattr & kAttrCmnReturnedAttrsBit) != 0;
    if (hasReturnedAttrs) {
        if (hostValidBytes < hostCursor + sizeof(attribute_set_t)) {
            return return_with_carry_direct(EIO, true);
        }
        attribute_set_t returned = {};
        memcpy(&returned, host_attrBuf.data() + hostCursor, sizeof(returned));
        activeCommon = returned.commonattr;
        if (guestCursor + sizeof(returned) <= guestAttrBuf.size()) {
            memcpy(guestAttrBuf.data() + guestCursor, &returned,
                   sizeof(returned));
        }
        hostCursor += sizeof(returned);
        guestCursor += sizeof(returned);
    }

    const size_t actualTimespecCount = CountCommonTimespecs(activeCommon);
    const size_t delta = actualTimespecCount *
        (sizeof(struct timespec) - sizeof(timespec_32));
    if (delta == 0) {
        const size_t copyLen = std::min(hostValidBytes, attrBufSize);
        if (copyLen != 0 && !write_guest_memory_with_permissions(
                guest_attrBuf, host_attrBuf.data(), copyLen, PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
        return result;
    }

    for (const AttrCmnFieldInfo &field : kAttrCmnFields) {
        if ((activeCommon & field.bit) == 0) {
            continue;
        }
        if (hostCursor + field.hostSize > hostValidBytes) {
            break;
        }
        if (field.isTimespec) {
            struct timespec ts = {};
            memcpy(&ts, host_attrBuf.data() + hostCursor, sizeof(ts));
            timespec_32 ts32 = {
                static_cast<int>(ts.tv_sec),
                static_cast<int>(ts.tv_nsec),
            };
            if (guestCursor + sizeof(ts32) <= guestAttrBuf.size()) {
                memcpy(guestAttrBuf.data() + guestCursor, &ts32, sizeof(ts32));
            }
            hostCursor += sizeof(ts);
            guestCursor += sizeof(ts32);
        } else if (field.isAttrRef) {
            struct attrreference ref = {};
            memcpy(&ref, host_attrBuf.data() + hostCursor, sizeof(ref));
            if (ref.attr_length != 0) {
                const int64_t adjusted =
                    static_cast<int64_t>(ref.attr_dataoffset) +
                    static_cast<int64_t>(hostCursor - guestCursor) -
                    static_cast<int64_t>(delta);
                ref.attr_dataoffset = static_cast<int32_t>(adjusted);
            }
            if (guestCursor + sizeof(ref) <= guestAttrBuf.size()) {
                memcpy(guestAttrBuf.data() + guestCursor, &ref, sizeof(ref));
            }
            hostCursor += sizeof(ref);
            guestCursor += sizeof(ref);
        } else {
            if (guestCursor + field.hostSize <= guestAttrBuf.size()) {
                memcpy(guestAttrBuf.data() + guestCursor,
                       host_attrBuf.data() + hostCursor, field.hostSize);
            }
            hostCursor += field.hostSize;
            guestCursor += field.hostSize;
        }
    }

    // Copy any trailing non-common fixed attributes and variable-length data.
    if (hostCursor < hostValidBytes && guestCursor < guestAttrBuf.size()) {
        const size_t remainingHost = hostValidBytes - hostCursor;
        const size_t remainingGuest = guestAttrBuf.size() - guestCursor;
        const size_t copyRemaining = std::min(remainingHost, remainingGuest);
        memcpy(guestAttrBuf.data() + guestCursor,
               host_attrBuf.data() + hostCursor, copyRemaining);
        guestCursor += copyRemaining;
    }

    const uint32_t guestTotalLen = static_cast<uint32_t>(
        hostValidBytes >= delta ? (hostValidBytes - delta) : guestCursor);
    if (guestAttrBuf.size() >= sizeof(guestTotalLen)) {
        memcpy(guestAttrBuf.data(), &guestTotalLen, sizeof(guestTotalLen));
    }

    const size_t writeLen = std::min<size_t>(guestTotalLen, attrBufSize);
    if (writeLen != 0 && !write_guest_memory_with_permissions(
            guest_attrBuf, guestAttrBuf.data(), writeLen, PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return result;
}

static int GuestSetattrlistImpl(bool byFd, u32 guest_path, int fd,
                                u32 guest_attrList, u32 guest_attrBuf,
                                size_t attrBufSize, unsigned long options) {
    char host_path[PATH_MAX];
    if (!byFd) {
        const int path_error = LC32GuestPathToHost(guest_path, host_path);
        if (path_error != 0) {
            return return_with_carry_direct(path_error, true);
        }
    }
    if (guest_attrList == 0 || (attrBufSize != 0 && guest_attrBuf == 0)) {
        return return_with_carry_direct(EFAULT, true);
    }
    struct attrlist host_attrList = {};
    if (!read_guest_memory_with_permissions(
            guest_attrList, &host_attrList, sizeof(host_attrList), PROT_READ)) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (attrBufSize > LC32MaximumSysctlStagingBytes) {
        return return_with_carry_direct(ENOMEM, true);
    }

    std::vector<char> guestBuf;
    try {
        guestBuf.assign(std::max<size_t>(attrBufSize, 1), 0);
    } catch (const std::bad_alloc &) {
        return return_with_carry_direct(ENOMEM, true);
    }
    if (attrBufSize != 0 && !read_guest_memory_with_permissions(
            guest_attrBuf, guestBuf.data(), attrBufSize, PROT_READ)) {
        return return_with_carry_direct(EFAULT, true);
    }

    const size_t tsCount = CountCommonTimespecs(host_attrList.commonattr);
    const size_t extraBytes =
        tsCount * (sizeof(struct timespec) - sizeof(timespec_32));
    if (extraBytes == 0) {
        return byFd
            ? syscallRetCarry(
                SYS_fsetattrlist, fd, &host_attrList,
                guestBuf.data(), attrBufSize, options, 0, 0)
            : syscallRetCarry(
                SYS_setattrlist, host_path, &host_attrList,
                guestBuf.data(), attrBufSize, options, 0, 0);
    }

    std::vector<char> hostBuf;
    try {
        hostBuf.reserve(attrBufSize + extraBytes);
    } catch (const std::bad_alloc &) {
        return return_with_carry_direct(ENOMEM, true);
    }
    size_t guestCursor = 0;
    for (const AttrCmnFieldInfo &field : kAttrCmnFields) {
        if ((host_attrList.commonattr & field.bit) == 0) {
            continue;
        }
        const size_t guestSize =
            field.isTimespec ? sizeof(timespec_32) : field.hostSize;
        if (guestCursor + guestSize > attrBufSize) {
            break;
        }
        if (field.isTimespec) {
            timespec_32 ts32 = {};
            memcpy(&ts32, guestBuf.data() + guestCursor, sizeof(ts32));
            struct timespec ts = {
                static_cast<time_t>(ts32.tv_sec),
                static_cast<long>(ts32.tv_nsec),
            };
            const char *bytes = reinterpret_cast<const char *>(&ts);
            hostBuf.insert(hostBuf.end(), bytes, bytes + sizeof(ts));
        } else {
            hostBuf.insert(hostBuf.end(),
                           guestBuf.data() + guestCursor,
                           guestBuf.data() + guestCursor + guestSize);
        }
        guestCursor += guestSize;
    }
    if (guestCursor < attrBufSize) {
        hostBuf.insert(hostBuf.end(),
                       guestBuf.data() + guestCursor,
                       guestBuf.data() + attrBufSize);
    }

    return byFd
        ? syscallRetCarry(
            SYS_fsetattrlist, fd, &host_attrList,
            hostBuf.data(), hostBuf.size(), options, 0, 0)
        : syscallRetCarry(
            SYS_setattrlist, host_path, &host_attrList,
            hostBuf.data(), hostBuf.size(), options, 0, 0);
}

int guest_getattrlist(u32 guest_path, u32 guest_attrList, u32 guest_attrBuf,
                      size_t attrBufSize, unsigned long options) {
    return GuestGetattrlistImpl(false, guest_path, -1, guest_attrList,
                                guest_attrBuf, attrBufSize, options);
}

int guest_fgetattrlist(int fd, u32 guest_attrList, u32 guest_attrBuf,
                       size_t attrBufSize, unsigned long options) {
    return GuestGetattrlistImpl(true, 0, fd, guest_attrList,
                                guest_attrBuf, attrBufSize, options);
}

int guest_setattrlist(u32 guest_path, u32 guest_attrList, u32 guest_attrBuf,
                      size_t attrBufSize, unsigned long options) {
    return GuestSetattrlistImpl(false, guest_path, -1, guest_attrList,
                                guest_attrBuf, attrBufSize, options);
}

int guest_fsetattrlist(int fd, u32 guest_attrList, u32 guest_attrBuf,
                       size_t attrBufSize, unsigned long options) {
    return GuestSetattrlistImpl(true, 0, fd, guest_attrList,
                                guest_attrBuf, attrBufSize, options);
}

int guest_shm_open(u32 guest_name, int oflag, int mode) {
    char host_name[PATH_MAX];
    const int copy_error = LC32CopyGuestCString(
        guest_name, host_name);
    if(copy_error != 0) {
        return return_with_carry_direct(copy_error, true);
    }
    LC32_DEBUG_PRINTF("LC32: shm_open %s\n", host_name);
    return syscallRetCarry(SYS_shm_open, host_name, oflag, mode);
}

namespace {

struct GuestNamedSemaphore {
    std::string name;
    std::mutex mutex;
    std::condition_variable cv;
    unsigned int value = 0;
    size_t openCount = 0;
    bool unlinked = false;
};

struct GuestPosixSemTable {
    std::mutex mutex;
    u32 nextHandle = 0x7F5E0001u;
    std::unordered_map<std::string, std::shared_ptr<GuestNamedSemaphore>> byName;
    std::unordered_map<u32, std::shared_ptr<GuestNamedSemaphore>> byHandle;
};

GuestPosixSemTable &GetGuestPosixSemTable() {
    static GuestPosixSemTable table;
    return table;
}

struct GuestNotifyStateTable {
    std::mutex mutex;
    int nextToken = 1;
    std::unordered_map<int, uint64_t> states;
};

GuestNotifyStateTable &GetGuestNotifyStateTable() {
    static GuestNotifyStateTable table;
    return table;
}

struct __attribute__((packed, aligned(4))) MachMsgOolDescriptor32 {
    u32 address;
    u32 size;
    uint8_t deallocate;
    uint8_t copy;
    uint8_t pad1;
    uint8_t type;
};
static_assert(sizeof(MachMsgOolDescriptor32) == 12,
    "unexpected ARM32 mach_msg_ool_descriptor_t layout");

} // namespace

int guest_sem_open(u32 guest_name, int oflag, int mode, unsigned int value) {
    (void)mode;
    char nameBuf[PATH_MAX];
    const int copyError = LC32CopyGuestCString(guest_name, nameBuf);
    if (copyError != 0) {
        return return_with_carry_direct(copyError, true);
    }
    const size_t nameLen = strlen(nameBuf);
    if (nameLen == 0) {
        return return_with_carry_direct(EINVAL, true);
    }
    if (nameLen >= PSEMNAMLEN) {
        return return_with_carry_direct(ENAMETOOLONG, true);
    }

    auto &table = GetGuestPosixSemTable();
    std::lock_guard<std::mutex> lock(table.mutex);
    const std::string key(nameBuf, nameLen);
    auto it = table.byName.find(key);
    std::shared_ptr<GuestNamedSemaphore> sem;

    if (it != table.byName.end()) {
        if ((oflag & (O_CREAT | O_EXCL)) == (O_CREAT | O_EXCL)) {
            return return_with_carry_direct(EEXIST, true);
        }
        sem = it->second;
    } else {
        if ((oflag & O_CREAT) == 0) {
            return return_with_carry_direct(ENOENT, true);
        }
        if (value > static_cast<unsigned int>(SEM_VALUE_MAX)) {
            return return_with_carry_direct(EINVAL, true);
        }
        sem = std::make_shared<GuestNamedSemaphore>();
        sem->name = key;
        sem->value = value;
        table.byName.emplace(key, sem);
    }

    u32 handle = table.nextHandle++;
    if (handle == 0 || handle == UINT32_MAX) {
        table.nextHandle = 0x7F5E0002u;
        handle = 0x7F5E0001u;
    }
    while (table.byHandle.find(handle) != table.byHandle.end()) {
        handle = table.nextHandle++;
        if (handle == 0 || handle == UINT32_MAX) {
            table.nextHandle = 0x7F5E0002u;
            handle = 0x7F5E0001u;
        }
    }
    ++sem->openCount;
    table.byHandle.emplace(handle, std::move(sem));
    return return_with_carry_direct(static_cast<int>(handle), false);
}

int guest_sem_close(u32 guest_sem) {
    auto &table = GetGuestPosixSemTable();
    std::lock_guard<std::mutex> lock(table.mutex);
    auto it = table.byHandle.find(guest_sem);
    if (it == table.byHandle.end()) {
        return return_with_carry_direct(EINVAL, true);
    }
    std::shared_ptr<GuestNamedSemaphore> sem = std::move(it->second);
    table.byHandle.erase(it);
    if (sem && sem->openCount > 0) {
        --sem->openCount;
    }
    return return_with_carry_direct(0, false);
}

int guest_sem_unlink(u32 guest_name) {
    char nameBuf[PATH_MAX];
    const int copyError = LC32CopyGuestCString(guest_name, nameBuf);
    if (copyError != 0) {
        return return_with_carry_direct(copyError, true);
    }
    const size_t nameLen = strlen(nameBuf);
    if (nameLen == 0) {
        return return_with_carry_direct(EINVAL, true);
    }
    if (nameLen >= PSEMNAMLEN) {
        return return_with_carry_direct(ENAMETOOLONG, true);
    }

    auto &table = GetGuestPosixSemTable();
    std::lock_guard<std::mutex> lock(table.mutex);
    auto it = table.byName.find(std::string(nameBuf, nameLen));
    if (it == table.byName.end()) {
        return return_with_carry_direct(ENOENT, true);
    }
    it->second->unlinked = true;
    table.byName.erase(it);
    return return_with_carry_direct(0, false);
}

int guest_sem_wait(u32 guest_sem, bool nocancel) {
    (void)nocancel;
    std::shared_ptr<GuestNamedSemaphore> sem;
    {
        auto &table = GetGuestPosixSemTable();
        std::lock_guard<std::mutex> lock(table.mutex);
        auto it = table.byHandle.find(guest_sem);
        if (it == table.byHandle.end()) {
            return return_with_carry_direct(EINVAL, true);
        }
        sem = it->second;
    }

    {
        std::unique_lock<std::mutex> lock(sem->mutex);
        if (sem->value > 0) {
            --sem->value;
            return return_with_carry_direct(0, false);
        }
    }

    if (GuestThreadYieldBeforeBlocking()) {
        return return_with_carry_direct(EINTR, true);
    }

    const bool quiesced = Dynarmic_guest_host_call_quiescence_begin();
    int waitErr = 0;
    {
        std::unique_lock<std::mutex> lock(sem->mutex);
        while (sem->value == 0) {
            if (guestProcessExitRequested.load(std::memory_order_acquire)) {
                waitErr = EINTR;
                break;
            }
            sem->cv.wait_for(lock, std::chrono::milliseconds(20));
        }
        if (waitErr == 0) {
            --sem->value;
        }
    }
    if (quiesced) {
        Dynarmic_guest_host_call_quiescence_end();
    }
    if (waitErr != 0) {
        return return_with_carry_direct(waitErr, true);
    }
    return return_with_carry_direct(0, false);
}

int guest_sem_trywait(u32 guest_sem) {
    std::shared_ptr<GuestNamedSemaphore> sem;
    {
        auto &table = GetGuestPosixSemTable();
        std::lock_guard<std::mutex> lock(table.mutex);
        auto it = table.byHandle.find(guest_sem);
        if (it == table.byHandle.end()) {
            return return_with_carry_direct(EINVAL, true);
        }
        sem = it->second;
    }
    std::lock_guard<std::mutex> lock(sem->mutex);
    if (sem->value == 0) {
        return return_with_carry_direct(EAGAIN, true);
    }
    --sem->value;
    return return_with_carry_direct(0, false);
}

int guest_sem_post(u32 guest_sem) {
    std::shared_ptr<GuestNamedSemaphore> sem;
    {
        auto &table = GetGuestPosixSemTable();
        std::lock_guard<std::mutex> lock(table.mutex);
        auto it = table.byHandle.find(guest_sem);
        if (it == table.byHandle.end()) {
            return return_with_carry_direct(EINVAL, true);
        }
        sem = it->second;
    }
    {
        std::lock_guard<std::mutex> lock(sem->mutex);
        if (sem->value >= static_cast<unsigned int>(SEM_VALUE_MAX)) {
            return return_with_carry_direct(EOVERFLOW, true);
        }
        ++sem->value;
    }
    sem->cv.notify_one();
    return return_with_carry_direct(0, false);
}

int guest_mlock(u32 guest_addr, size_t len) {
    if (!GuestAddressRangeIsValid32(guest_addr, len)) {
        return return_with_carry_direct(ENOMEM, true);
    }
    return return_with_carry_direct(0, false);
}

int guest_munlock(u32 guest_addr, size_t len) {
    if (!GuestAddressRangeIsValid32(guest_addr, len)) {
        return return_with_carry_direct(ENOMEM, true);
    }
    return return_with_carry_direct(0, false);
}

int guest_mincore(u32 guest_addr, size_t len, u32 guest_vec) {
    if (len == 0) {
        return return_with_carry_direct(0, false);
    }
    if (!GuestAddressRangeIsValid32(guest_addr, len)) {
        return return_with_carry_direct(ENOMEM, true);
    }
    if (guest_vec == 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    const u64 startPage = static_cast<u64>(guest_addr) & ~u64(DYN_PAGE_MASK);
    const u64 endAddr = static_cast<u64>(guest_addr) + static_cast<u64>(len);
    const u64 endPage = (endAddr + DYN_PAGE_MASK) & ~u64(DYN_PAGE_MASK);
    const size_t pageCount = static_cast<size_t>((endPage - startPage) / DYN_PAGE_SIZE);
    std::vector<uint8_t> vec(pageCount, 0);
    {
        std::lock_guard<std::recursive_mutex> lock(guestVmMutex);
        khash_t(memory) *memory = sharedHandle.memory;
        if (memory != nullptr) {
            for (size_t i = 0; i < pageCount; ++i) {
                const u64 page = startPage + static_cast<u64>(i) * DYN_PAGE_SIZE;
                if (kh_get(memory, memory, page) != kh_end(memory)) {
                    vec[i] = MINCORE_INCORE;
                }
            }
        }
    }
    if (!write_guest_memory_with_permissions(
            guest_vec, vec.data(), vec.size(), PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return return_with_carry_direct(0, false);
}

namespace {
struct __attribute__((packed, aligned(4))) Itimerval32 {
    timeval_32 it_interval;
    timeval_32 it_value;
};
static_assert(sizeof(Itimerval32) == 16,
    "unexpected ARM32 struct itimerval layout");
} // namespace

int guest_setitimer(int which, u32 guest_value, u32 guest_ovalue) {
    if (guest_value == 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    Itimerval32 value32 = {};
    if (!read_guest_memory_with_permissions(
            guest_value, &value32, sizeof(value32), PROT_READ)) {
        return return_with_carry_direct(EFAULT, true);
    }
    struct itimerval hostValue = {};
    hostValue.it_interval.tv_sec = value32.it_interval.tv_sec;
    hostValue.it_interval.tv_usec = value32.it_interval.tv_usec;
    hostValue.it_value.tv_sec = value32.it_value.tv_sec;
    hostValue.it_value.tv_usec = value32.it_value.tv_usec;
    struct itimerval hostOld = {};
    const int result = ::setitimer(
        which, &hostValue, guest_ovalue != 0 ? &hostOld : nullptr);
    if (result == 0 && guest_ovalue != 0) {
        Itimerval32 old32 = {
            {static_cast<int32_t>(hostOld.it_interval.tv_sec),
             static_cast<int32_t>(hostOld.it_interval.tv_usec)},
            {static_cast<int32_t>(hostOld.it_value.tv_sec),
             static_cast<int32_t>(hostOld.it_value.tv_usec)},
        };
        if (!write_guest_memory_with_permissions(
                guest_ovalue, &old32, sizeof(old32), PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return return_with_carry(result, result != 0);
}

int guest_getitimer(int which, u32 guest_value) {
    if (guest_value == 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    struct itimerval hostValue = {};
    const int result = ::getitimer(which, &hostValue);
    if (result == 0) {
        Itimerval32 value32 = {
            {static_cast<int32_t>(hostValue.it_interval.tv_sec),
             static_cast<int32_t>(hostValue.it_interval.tv_usec)},
            {static_cast<int32_t>(hostValue.it_value.tv_sec),
             static_cast<int32_t>(hostValue.it_value.tv_usec)},
        };
        if (!write_guest_memory_with_permissions(
                guest_value, &value32, sizeof(value32), PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return return_with_carry(result, result != 0);
}

int guest_guarded_kqueue_np(u32 guest_guard, u32 guardflags) {
    (void)guardflags;
    if (guest_guard == 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    uint64_t guardValue = 0;
    if (!read_guest_memory_with_permissions(
            guest_guard, &guardValue, sizeof(guardValue), PROT_READ)) {
        return return_with_carry_direct(EFAULT, true);
    }
    const int fd = ::kqueue();
    return return_with_carry(fd, fd < 0);
}

int     guest_pthread_getugid_np(u32 uid, u32 gid) {
    uid_t host_uid, host_gid;
    int result = pthread_getugid_np(&host_uid, &host_gid);
    Dynarmic_current_user_callbacks()->MemoryWrite32(uid, host_uid);
    Dynarmic_current_user_callbacks()->MemoryWrite32(gid, host_gid);
    return result;
}

#define MACH_MSG_UNION(function, name) \
union MachMessage_##function { \
    __Request__##function##_t In; \
    __Reply__##function##_t Out; \
} *name = (MachMessage_##function *)host_header

static void *ResolveHostIOKitSymbol(const char *name) {
    void *symbol = dlsym(RTLD_DEFAULT, name);
    if (symbol != nullptr) {
        return symbol;
    }
    static void *const handle = dlopen(
        "/System/Library/Frameworks/IOKit.framework/IOKit",
        RTLD_LAZY | RTLD_LOCAL);
    return handle != nullptr ? dlsym(handle, name) : nullptr;
}

static mach_msg_return_t debugger_aware_mach_msg(
        mach_msg_header_t *msg,
        mach_msg_option_t option,
        mach_msg_size_t send_size,
        mach_msg_size_t rcv_size,
        mach_port_t rcv_name,
        mach_msg_timeout_t timeout,
        mach_port_t notify) {
    if ((option & (MACH_SEND_MSG | MACH_RCV_MSG)) == 0 ||
            (!guestDebuggerEnabled.load(std::memory_order_relaxed) &&
             !NativeGuestThreadsEnabled())) {
        if ((option & MACH_RCV_MSG) != 0 &&
                ((option & MACH_RCV_TIMEOUT) == 0 || timeout != 0)) {
            GuestVmEpochParkGuard parkGuard;
            return mach_msg(msg, option, send_size, rcv_size, rcv_name,
                timeout, notify);
        }
        return mach_msg(msg, option, send_size, rcv_size, rcv_name,
            timeout, notify);
    }

    /*
     * Every native guest pthread may block in Mach independently. Publish a
     * stack record for this call so an all-stop request can interrupt every
     * host thread, rather than whichever thread most recently overwrote a
     * process-global slot.
     */
    DebuggerMachCall call;
    call.thread = pthread_mach_thread_np(pthread_self());
    call.guestThreadId = NativeGuestThreadsEnabled()
        ? CurrentGuestThreadId()
        : 0;
    call.phase.store(
        DebuggerMachCallPhase::Arming, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(debuggerMachCallsMutex);
        debuggerMachCalls.push_back(&call);
    }

    const auto finishCall = [&call] {
        call.phase.store(
            DebuggerMachCallPhase::Completing, std::memory_order_release);
        {
            std::lock_guard<std::mutex> lock(debuggerMachCallsMutex);
            debuggerMachCalls.erase(std::remove(
                debuggerMachCalls.begin(), debuggerMachCalls.end(),
                &call), debuggerMachCalls.end());
        }
        call.phase.store(
            DebuggerMachCallPhase::Idle, std::memory_order_release);
    };
    const auto interruptedBeforeCall = [option] {
        return (option & MACH_SEND_MSG) != 0
            ? MACH_SEND_INTERRUPTED
            : MACH_RCV_INTERRUPTED;
    };
    const auto stopRequested = [&call] {
        return call.interruptRequested.load(
                   std::memory_order_acquire) ||
            NativeThreadStatePauseRequestedForCurrent() ||
            debuggerInterruptRequested.load(std::memory_order_acquire) ||
            debuggerAllStopRequested.load(std::memory_order_acquire) ||
            nativeShutdownRequested.load(std::memory_order_acquire) ||
            guestProcessExitRequested.load(std::memory_order_acquire);
    };

    if (stopRequested()) {
        finishCall();
        (void)NativeThreadStatePauseHostWaitIfNeeded();
        (void)NativeDebuggerPauseHostWaitIfNeeded();
        return interruptedBeforeCall();
    }

    call.phase.store(
        DebuggerMachCallPhase::InCall, std::memory_order_release);
    if (stopRequested()) {
        finishCall();
        (void)NativeThreadStatePauseHostWaitIfNeeded();
        (void)NativeDebuggerPauseHostWaitIfNeeded();
        return interruptedBeforeCall();
    }

    mach_msg_option_t hostOption = option;
    if ((hostOption & MACH_SEND_MSG) != 0) {
        hostOption |= MACH_SEND_INTERRUPT;
    }
    if ((hostOption & MACH_RCV_MSG) != 0) {
        hostOption |= MACH_RCV_INTERRUPT;
    }

    mach_msg_return_t result = MACH_MSG_SUCCESS;
    if ((hostOption & MACH_RCV_MSG) != 0 &&
            ((hostOption & MACH_RCV_TIMEOUT) == 0 || timeout != 0)) {
        GuestVmEpochParkGuard parkGuard;
        result = mach_msg(msg, hostOption, send_size, rcv_size, rcv_name,
            timeout, notify);
    } else {
        result = mach_msg(msg, hostOption, send_size, rcv_size, rcv_name,
            timeout, notify);
    }
    finishCall();
    if (stopRequested()) {
        (void)NativeThreadStatePauseHostWaitIfNeeded();
        (void)NativeDebuggerPauseHostWaitIfNeeded();
    }
    return result;
}

void InterruptDebuggerMachCalls() {
    constexpr unsigned retryCount = 100;
    constexpr useconds_t retryDelayMicroseconds = 1000;

    const auto interruptionStillRequested = [] {
        return debuggerInterruptRequested.load(
                   std::memory_order_acquire) ||
            debuggerAllStopRequested.load(
                   std::memory_order_acquire) ||
            nativeShutdownRequested.load(
                   std::memory_order_acquire) ||
            guestProcessExitRequested.load(
                   std::memory_order_acquire);
    };

    /*
     * Publishing InCall necessarily precedes the actual user-to-kernel
     * transition. A one-shot thread_abort can therefore arrive in that tiny
     * window and be lost before mach_msg/read enters the kernel. Persist the
     * request in each stack record and retry for a bounded interval.
     */
    for (unsigned attempt = 0;
            attempt < retryCount &&
            interruptionStillRequested();
            ++attempt) {
        std::vector<std::pair<mach_port_t, bool>> threads;
        size_t activeCalls = 0;
        {
            std::lock_guard<std::mutex> lock(
                debuggerMachCallsMutex);
            for (DebuggerMachCall *call :
                    debuggerMachCalls) {
                if (call == nullptr ||
                        !MACH_PORT_VALID(call->thread)) {
                    continue;
                }
                const DebuggerMachCallPhase phase =
                    call->phase.load(
                        std::memory_order_acquire);
                if (phase ==
                        DebuggerMachCallPhase::Arming ||
                        phase ==
                        DebuggerMachCallPhase::InCall) {
                    ++activeCalls;
                    call->interruptRequested.store(
                        true, std::memory_order_release);
                }
                /*
                 * Arming records have not committed to the host call and will
                 * observe interruptRequested themselves. Only abort a thread
                 * after it has published InCall.
                 */
                if (phase ==
                        DebuggerMachCallPhase::InCall) {
                    threads.push_back({
                        call->thread, call->forceAbort});
                }
            }

            std::sort(threads.begin(), threads.end());
            size_t output = 0;
            for (size_t index = 0;
                    index < threads.size();) {
                const mach_port_t thread =
                    threads[index].first;
                bool forceAbort = false;
                size_t next = index;
                while (next < threads.size() &&
                        threads[next].first ==
                            thread) {
                    forceAbort |= threads[next].second;
                    ++next;
                }
                /*
                 * The stack record may disappear once this mutex is released.
                 * Retain the send right so a terminating pthread cannot make
                 * this copied port name stale or reusable during the abort.
                 */
                if (mach_port_mod_refs(
                        mach_task_self(), thread,
                        MACH_PORT_RIGHT_SEND, 1) ==
                        KERN_SUCCESS) {
                    threads[output++] = {
                        thread, forceAbort};
                }
                index = next;
            }
            threads.resize(output);
        }

        for (const auto &entry : threads) {
            if (entry.second) {
                (void)thread_abort(entry.first);
            } else {
                (void)thread_abort_safely(entry.first);
            }
            (void)mach_port_deallocate(
                mach_task_self(), entry.first);
        }

        if (activeCalls == 0 ||
                attempt + 1 == retryCount) {
            break;
        }
        usleep(retryDelayMicroseconds);
    }
}

/*
 * Wake only the host call which belongs to the guest JIT being sampled.
 * This mirrors the debugger interruption protocol without setting any
 * process-wide debugger flags or disturbing unrelated guest pthreads.
 * Scheduler wake-ups also use this path, but must not be classified as
 * transparent thread-state inspection.
 */
void InterruptNativeThreadStateHostCalls(
        gdb_thread_id_t threadId, bool threadStatePause) {
    constexpr unsigned retryCount = 100;
    constexpr useconds_t retryDelayMicroseconds = 1000;

    for (unsigned attempt = 0; attempt < retryCount; ++attempt) {
        std::vector<std::pair<mach_port_t, bool>> threads;
        size_t activeCalls = 0;
        {
            std::lock_guard<std::mutex> lock(
                debuggerMachCallsMutex);
            for (DebuggerMachCall *call : debuggerMachCalls) {
                if (call == nullptr ||
                        call->guestThreadId != threadId ||
                        !MACH_PORT_VALID(call->thread)) {
                    continue;
                }
                const DebuggerMachCallPhase phase =
                    call->phase.load(std::memory_order_acquire);
                if (phase == DebuggerMachCallPhase::Arming ||
                        phase == DebuggerMachCallPhase::InCall) {
                    ++activeCalls;
                    if (threadStatePause) {
                        call->threadStateInterruptRequested.store(
                            true, std::memory_order_release);
                    }
                    call->interruptRequested.store(
                        true, std::memory_order_release);
                }
                if (phase == DebuggerMachCallPhase::InCall) {
                    auto existing = std::find_if(
                        threads.begin(), threads.end(),
                        [call](const auto &entry) {
                            return entry.first == call->thread;
                        });
                    if (existing != threads.end()) {
                        existing->second |= call->forceAbort;
                    } else if (mach_port_mod_refs(
                            mach_task_self(), call->thread,
                            MACH_PORT_RIGHT_SEND, 1) == KERN_SUCCESS) {
                        threads.push_back({
                            call->thread, call->forceAbort});
                    }
                }
            }
        }

        for (const auto &entry : threads) {
            if (entry.second) {
                (void)thread_abort(entry.first);
            } else {
                (void)thread_abort_safely(entry.first);
            }
            (void)mach_port_deallocate(
                mach_task_self(), entry.first);
        }
        if (activeCalls == 0 || attempt + 1 == retryCount) {
            return;
        }
        usleep(retryDelayMicroseconds);
    }
}

void DrainDebuggerMachCalls() {
    for (;;) {
        InterruptDebuggerMachCalls();
        bool active = false;
        {
            std::lock_guard<std::mutex> lock(
                debuggerMachCallsMutex);
            for (const DebuggerMachCall *call :
                    debuggerMachCalls) {
                if (call == nullptr) {
                    continue;
                }
                const DebuggerMachCallPhase phase =
                    call->phase.load(
                        std::memory_order_acquire);
                if (phase ==
                        DebuggerMachCallPhase::Arming ||
                        phase ==
                        DebuggerMachCallPhase::InCall) {
                    active = true;
                    break;
                }
            }
        }
        if (!active) {
            return;
        }
    }
}


// FIXME: cannot call mach_msg(2)_trap directly
mach_msg_return_t
guest_mach_msg_trap(u32 guest_msg,
         mach_msg_option_t option,
         mach_msg_size_t send_size,
         mach_msg_size_t rcv_size,
         mach_port_t rcv_name,
         mach_msg_timeout_t timeout,
         mach_port_t notify) {
    mach_msg_return_t result = MACH_MSG_SUCCESS;

    const mach_msg_size_t buffer_size = MAX(send_size, rcv_size);
    char *host_msg = (char *)calloc(1, MAX(buffer_size,
        (mach_msg_size_t)sizeof(mach_msg_header_t)));
    if (send_size != 0) {
        Dynarmic_mem_1read(guest_msg, send_size, host_msg);
    }

    mach_msg_header_t *host_header = (mach_msg_header_t *)host_msg;

    /*
     * A receive-only trap has no request header or message ID to dispatch.
     * Give the cooperative guest workqueue a chance to drain any libdispatch
     * sends and in-process Mach listeners first. A real kernel would run
     * those workers concurrently while this thread waits for its reply.
     */
    if (send_size == 0 && (option & MACH_RCV_MSG) != 0) {
        if (PumpGuestWorkqueue() ==
                GuestWorkqueuePumpResult::CooperativeTransition) {
            free(host_msg);
            return MACH_RCV_INTERRUPTED;
        }
        /*
         * Probe the receive right before yielding.  Otherwise two guest
         * pthreads blocked in mach_msg can keep returning MACH_RCV_INTERRUPTED
         * to one another without either one ever consuming a queued message.
         * A zero-timeout probe preserves cooperative scheduling while still
         * allowing an asynchronously delivered reply to make progress.
         */
        if (GuestThreadCanYieldBeforeBlocking()) {
            const mach_msg_return_t probeResult = debugger_aware_mach_msg(
                host_header, option | MACH_RCV_TIMEOUT, 0, rcv_size,
                rcv_name, 0, notify);
            if (probeResult != MACH_RCV_TIMED_OUT) {
                if (rcv_size != 0 &&
                        probeResult != MACH_RCV_INTERRUPTED &&
                        probeResult != MACH_SEND_INTERRUPTED) {
                    Dynarmic_mem_1write(
                        guest_msg, rcv_size, host_msg);
                }
                free(host_msg);
                return probeResult;
            }
            if ((option & MACH_RCV_TIMEOUT) != 0 && timeout == 0) {
                free(host_msg);
                return MACH_RCV_TIMED_OUT;
            }
        }
        /*
         * A kernel pthread could run while this thread sleeps. LC32's
         * explicit guest pthreads share one JIT, so make an empty receive
         * interruptible at the guest ABI and let libsystem retry it after a
         * cooperative context switch.
         */
        if (GuestThreadYieldBeforeBlocking()) {
            free(host_msg);
            return MACH_RCV_INTERRUPTED;
        }
        const bool nativeWorkqueueMayBlock =
            NativeGuestWorkqueueIsCurrent() &&
            ((option & MACH_RCV_TIMEOUT) == 0 || timeout != 0);
        if (nativeWorkqueueMayBlock) {
            NativeGuestWorkqueueHostBlockEnter();
        }
        result = debugger_aware_mach_msg(host_header, option, 0, rcv_size,
            rcv_name, timeout, notify);
        if (nativeWorkqueueMayBlock) {
            NativeGuestWorkqueueHostBlockExit();
        }
        if (rcv_size != 0 && result != MACH_RCV_INTERRUPTED &&
                result != MACH_SEND_INTERRUPTED) {
            Dynarmic_mem_1write(guest_msg, rcv_size, host_msg);
        }
        free(host_msg);
        return result;
    }

    /*
     * A failed service lookup leaves a null destination. The kernel rejects
     * that send before MIG examines the request ID; doing the same here lets
     * callers take their ordinary unavailable-service path. For a combined
     * send/receive operation, a send failure also suppresses the receive.
     */
    if ((option & MACH_SEND_MSG) != 0 &&
            send_size >= sizeof(mach_msg_header_t) &&
            !MACH_PORT_VALID(host_header->msgh_remote_port)) {
        free(host_msg);
        return MACH_SEND_INVALID_DEST;
    }

    LC32_DEBUG_PRINTF("LC32: mach_msg_trap id %d\n", host_header->msgh_id);

    /* ipc_kmsg copy-in supplies the size from the trap argument, not from
     * the user header. Generated MIG clients may leave msgh_size unset. */
    host_header->msgh_size = send_size;

    // pre-process reply header
    const mach_msg_bits_t request_bits = host_header->msgh_bits;
    host_header->msgh_bits &= 0xff;
    switch(host_header->msgh_id) {
        case 3403: { // mach_ports_register (libxpc's pre-fork hook)
            // The guest cannot replace the host task's registered ports, and
            // fork itself is rejected by the syscall bridge. Return a MIG
            // error so feature probes can unwind normally.
            const mach_port_t target = host_header->msgh_request_port;
            if(rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
            reply->Head.msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            reply->Head.msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            reply->RetCode = send_size != 52 ? MIG_BAD_ARGUMENTS :
                target != mach_task_self() ? KERN_INVALID_ARGUMENT : KERN_NOT_SUPPORTED;
            break;
        }
        case 0: {
            result = MACH_SEND_INVALID_HEADER; // TODO
            break;
        }
        case 200: {
            /*
             * host_info returns a variable-length array of 32-bit integers.
             * Marshal the iOS 10 request and reply explicitly so the guest's
             * CountInOut value is not confused with the zeroed reply storage
             * and so future host SDK wire-layout changes cannot leak into the
             * ARM32 ABI.
             */
            struct __attribute__((packed, aligned(4))) HostInfoRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                host_flavor_t flavor;
                mach_msg_type_number_t host_info_outCnt;
            };
            struct __attribute__((packed, aligned(4))) HostInfoReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                mach_msg_type_number_t host_info_outCnt;
                integer_t host_info_out[68];
            };
            static_assert(sizeof(HostInfoRequest32) == 40,
                "unexpected ARM32 host_info request layout");
            static_assert(offsetof(HostInfoReply32, host_info_out) == 40,
                "unexpected ARM32 host_info reply payload offset");
            static_assert(sizeof(HostInfoReply32) == 312,
                "unexpected ARM32 host_info reply layout");

            const auto writeError = [&](kern_return_t errorCode) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                    return;
                }
                auto *error = reinterpret_cast<mig_reply_error_t *>(
                    host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = errorCode;
            };

            if (send_size != sizeof(HostInfoRequest32)) {
                writeError(MIG_BAD_ARGUMENTS);
                break;
            }

            const auto request =
                *reinterpret_cast<const HostInfoRequest32 *>(host_header);
            constexpr mach_msg_type_number_t MaxHostInfoCount = 68;
            constexpr mach_msg_type_number_t GuestHostBasicInfoOldCount = 5;
            constexpr mach_msg_type_number_t GuestHostBasicInfoCount = 12;
            static_assert(sizeof(host_basic_info_data_t) /
                    sizeof(integer_t) == GuestHostBasicInfoCount,
                "host HOST_BASIC_INFO layout no longer matches iOS 10");
            if (request.host_info_outCnt > MaxHostInfoCount) {
                writeError(MIG_ARRAY_TOO_LARGE);
                break;
            }
            if (request.flavor == HOST_BASIC_INFO &&
                    request.host_info_outCnt <
                        GuestHostBasicInfoOldCount) {
                /*
                 * XNU accepts the original five-word structure, but leaves
                 * CountInOut and the caller's buffer untouched below that
                 * size.
                 */
                writeError(KERN_FAILURE);
                break;
            }

            std::array<integer_t, MaxHostInfoCount> info = {};
            mach_msg_type_number_t count = request.host_info_outCnt;
            const kern_return_t kr = host_info(
                request.Head.msgh_request_port, request.flavor,
                info.data(), &count);
            if (kr != KERN_SUCCESS) {
                writeError(kr);
                break;
            }
            if (count > MaxHostInfoCount ||
                    count > request.host_info_outCnt) {
                writeError(MIG_ARRAY_TOO_LARGE);
                break;
            }
            if (request.flavor == HOST_BASIC_INFO) {
                const mach_msg_type_number_t expectedCount =
                    request.host_info_outCnt >= GuestHostBasicInfoCount
                    ? GuestHostBasicInfoCount
                    : GuestHostBasicInfoOldCount;
                if (count != expectedCount) {
                    writeError(KERN_FAILURE);
                    break;
                }

                auto *basic = reinterpret_cast<host_basic_info_t>(
                    info.data());
                basic->cpu_type = CPU_TYPE_ARM;
                basic->cpu_subtype = CPU_SUBTYPE_ARM_V7S;
                if (count == GuestHostBasicInfoCount) {
                    basic->cpu_threadtype = CPU_THREADTYPE_NONE;
                }
            }

            const mach_msg_size_t replySize =
                offsetof(HostInfoReply32, host_info_out) +
                sizeof(info[0]) * count;
            if (rcv_size < replySize) {
                host_header->msgh_size = replySize;
                result = MACH_RCV_TOO_LARGE;
                break;
            }

            auto *reply = reinterpret_cast<HostInfoReply32 *>(host_header);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->host_info_outCnt = count;
            if (count != 0) {
                memcpy(reply->host_info_out, info.data(),
                    sizeof(info[0]) * count);
            }
            host_header->msgh_size = replySize;
            break;
        }
        case 204: { // host_processor_info
            struct __attribute__((packed, aligned(4)))
                    HostProcessorInfoRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                processor_flavor_t flavor;
            };
            struct __attribute__((packed, aligned(4)))
                    HostProcessorInfoReply32 {
                mach_msg_header_t Head;
                mach_msg_body_t msgh_body;
                MachMsgOolDescriptor32 out_processor_info;
                NDR_record_t NDR;
                kern_return_t RetCode;
                natural_t out_processor_count;
                mach_msg_type_number_t out_processor_infoCnt;
            };
            static_assert(sizeof(HostProcessorInfoRequest32) == 36,
                "unexpected ARM32 host_processor_info request layout");
            static_assert(sizeof(HostProcessorInfoReply32) == 60,
                "unexpected ARM32 host_processor_info reply layout");

            const auto writeError = [&](kern_return_t errorCode) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                    return;
                }
                auto *error = reinterpret_cast<mig_reply_error_t *>(host_header);
                host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = errorCode;
            };

            if (send_size != sizeof(HostProcessorInfoRequest32) ||
                    (request_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
                writeError(MIG_BAD_ARGUMENTS);
                break;
            }
            const auto req = *reinterpret_cast<
                const HostProcessorInfoRequest32 *>(host_header);
            if (req.flavor != PROCESSOR_CPU_LOAD_INFO) {
                writeError(KERN_INVALID_ARGUMENT);
                break;
            }
            if (rcv_size < sizeof(HostProcessorInfoReply32)) {
                host_header->msgh_size = sizeof(HostProcessorInfoReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }

            constexpr natural_t kSpoofCpuCount = 2;
            constexpr mach_msg_type_number_t kInfoWords =
                kSpoofCpuCount * CPU_STATE_MAX;
            std::array<uint32_t, kInfoWords> cpuTicks = {};
            natural_t hostCpuCount = 0;
            processor_info_array_t hostInfo = nullptr;
            mach_msg_type_number_t hostInfoCnt = 0;
            if (host_processor_info(
                    req.Head.msgh_request_port, PROCESSOR_CPU_LOAD_INFO,
                    &hostCpuCount, &hostInfo, &hostInfoCnt) == KERN_SUCCESS &&
                    hostInfo != nullptr) {
                const mach_msg_type_number_t copyWords =
                    std::min(hostInfoCnt, kInfoWords);
                for (mach_msg_type_number_t i = 0; i < copyWords; ++i) {
                    cpuTicks[i] = static_cast<uint32_t>(hostInfo[i]);
                }
                (void)vm_deallocate(
                    mach_task_self(),
                    reinterpret_cast<vm_address_t>(hostInfo),
                    static_cast<vm_size_t>(hostInfoCnt) * sizeof(integer_t));
            }

            const u32 guestPage = Dynarmic_mmap(
                0, DYN_PAGE_SIZE, PROT_READ | PROT_WRITE,
                MAP_PRIVATE | MAP_ANON, -1, 0);
            if (guestPage == UINT32_MAX) {
                writeError(KERN_RESOURCE_SHORTAGE);
                break;
            }
            if (Dynarmic_mem_1write(
                    guestPage, sizeof(cpuTicks),
                    reinterpret_cast<char *>(cpuTicks.data())) != 0) {
                (void)Dynarmic_munmap(guestPage, DYN_PAGE_SIZE);
                writeError(KERN_FAILURE);
                break;
            }

            auto *reply = reinterpret_cast<HostProcessorInfoReply32 *>(
                host_header);
            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->msgh_body.msgh_descriptor_count = 1;
            reply->out_processor_info.address = guestPage;
            reply->out_processor_info.size =
                static_cast<u32>(sizeof(cpuTicks));
            reply->out_processor_info.deallocate = 0;
            reply->out_processor_info.copy = MACH_MSG_VIRTUAL_COPY;
            reply->out_processor_info.pad1 = 0;
            reply->out_processor_info.type = MACH_MSG_OOL_DESCRIPTOR;
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->out_processor_count = kSpoofCpuCount;
            reply->out_processor_infoCnt = kInfoWords;
            break;
        }
        case 205: {
            /*
             * iOS 10 calls this host_get_io_master; the current SDK renamed
             * the same MIG slot and returned right to host_get_io_main.
             */
            MACH_MSG_UNION(host_get_io_main, Mess);
            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(Mess->Out);
            if(host_get_io_main != nullptr) {
                result = host_get_io_main(
                    Mess->In.Head.msgh_request_port,
                    &Mess->Out.io_main.name);
            } else if(host_get_io_master != nullptr) {
                result = host_get_io_master(
                    Mess->In.Head.msgh_request_port,
                    &Mess->Out.io_main.name);
            } else {
                result = KERN_NOT_SUPPORTED;
            }
            Mess->Out.io_main.type = MACH_MSG_PORT_DESCRIPTOR;
            Mess->Out.io_main.disposition = MACH_MSG_TYPE_MOVE_SEND;
            Mess->Out.msgh_body.msgh_descriptor_count = 1;
            break;
        }
        case 206: {
            MACH_MSG_UNION(host_get_clock_service, Mess);
            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(Mess->Out);
            result = host_get_clock_service(Mess->In.Head.msgh_request_port, Mess->In.clock_id, &Mess->Out.clock_serv.name);
            Mess->Out.clock_serv.type = MACH_MSG_PORT_DESCRIPTOR;
            Mess->Out.clock_serv.disposition = 17;
            Mess->Out.msgh_body.msgh_descriptor_count = 1;
            break;
        }
        case 216: {
            /*
             * host_statistics uses the same variable-length CountInOut wire
             * convention as host_info, but it occupies a separate MIG slot.
             * Keep the iOS 10 ARM32 layout explicit instead of overlaying the
             * current host SDK's generated request/reply union.
             */
            struct __attribute__((packed, aligned(4)))
                    HostStatisticsRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                host_flavor_t flavor;
                mach_msg_type_number_t host_info_outCnt;
            };
            struct __attribute__((packed, aligned(4)))
                    HostStatisticsReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                mach_msg_type_number_t host_info_outCnt;
                integer_t host_info_out[68];
            };
            static_assert(sizeof(HostStatisticsRequest32) == 40,
                "unexpected ARM32 host_statistics request layout");
            static_assert(offsetof(HostStatisticsReply32, host_info_out) ==
                    40,
                "unexpected ARM32 host_statistics reply payload offset");
            static_assert(sizeof(HostStatisticsReply32) == 312,
                "unexpected ARM32 host_statistics reply layout");

            const auto writeError = [&](kern_return_t errorCode) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                    return;
                }
                auto *error = reinterpret_cast<mig_reply_error_t *>(
                    host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = errorCode;
            };

            if (send_size != sizeof(HostStatisticsRequest32)) {
                writeError(MIG_BAD_ARGUMENTS);
                break;
            }

            const auto request =
                *reinterpret_cast<const HostStatisticsRequest32 *>(
                    host_header);
            constexpr mach_msg_type_number_t MaxHostStatisticsCount = 68;
            if (request.host_info_outCnt > MaxHostStatisticsCount) {
                writeError(MIG_ARRAY_TOO_LARGE);
                break;
            }

            std::array<integer_t, MaxHostStatisticsCount> statistics = {};
            mach_msg_type_number_t count = request.host_info_outCnt;
            const kern_return_t kr = host_statistics(
                request.Head.msgh_request_port, request.flavor,
                statistics.data(), &count);
            if (kr != KERN_SUCCESS) {
                writeError(kr);
                break;
            }
            if (count > MaxHostStatisticsCount ||
                    count > request.host_info_outCnt) {
                writeError(MIG_ARRAY_TOO_LARGE);
                break;
            }

            if (request.flavor == HOST_VM_INFO && count > 0) {
                vm_statistics_data_t vmStat = {};
                const size_t copyBytes = std::min<size_t>(
                    static_cast<size_t>(count) * sizeof(integer_t),
                    sizeof(vmStat));
                memcpy(&vmStat, statistics.data(), copyBytes);
                const uint64_t hostPageSize = vm_page_size;
                const auto scaleCount32 = [hostPageSize](natural_t &field) {
                    const uint64_t scaled =
                        (static_cast<uint64_t>(field) * hostPageSize) /
                        DYN_PAGE_SIZE;
                    field = static_cast<natural_t>(
                        std::min<uint64_t>(scaled, UINT32_MAX));
                };
                scaleCount32(vmStat.free_count);
                scaleCount32(vmStat.active_count);
                scaleCount32(vmStat.inactive_count);
                scaleCount32(vmStat.wire_count);
                scaleCount32(vmStat.zero_fill_count);
                scaleCount32(vmStat.reactivations);
                scaleCount32(vmStat.pageins);
                scaleCount32(vmStat.pageouts);
                scaleCount32(vmStat.faults);
                scaleCount32(vmStat.cow_faults);
                scaleCount32(vmStat.lookups);
                scaleCount32(vmStat.hits);
                scaleCount32(vmStat.purgeable_count);
                scaleCount32(vmStat.purges);
                scaleCount32(vmStat.speculative_count);
                memcpy(statistics.data(), &vmStat, copyBytes);
            }

            const mach_msg_size_t replySize =
                offsetof(HostStatisticsReply32, host_info_out) +
                sizeof(statistics[0]) * count;
            if (rcv_size < replySize) {
                host_header->msgh_size = replySize;
                result = MACH_RCV_TOO_LARGE;
                break;
            }

            auto *reply = reinterpret_cast<HostStatisticsReply32 *>(
                host_header);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->host_info_outCnt = count;
            if (count != 0) {
                memcpy(reply->host_info_out, statistics.data(),
                    sizeof(statistics[0]) * count);
            }
            host_header->msgh_size = replySize;
            break;
        }
        case 219: { // host_statistics64
            struct __attribute__((packed, aligned(4)))
                    HostStatistics64Request32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                host_flavor_t flavor;
                mach_msg_type_number_t host_info64_outCnt;
            };
            struct __attribute__((packed, aligned(4)))
                    VmStatistics64Wire32 {
                natural_t free_count;
                natural_t active_count;
                natural_t inactive_count;
                natural_t wire_count;
                uint64_t zero_fill_count;
                uint64_t reactivations;
                uint64_t pageins;
                uint64_t pageouts;
                uint64_t faults;
                uint64_t cow_faults;
                uint64_t lookups;
                uint64_t hits;
                uint64_t purges;
                natural_t purgeable_count;
                natural_t speculative_count;
                uint64_t decompressions;
                uint64_t compressions;
                uint64_t swapins;
                uint64_t swapouts;
                natural_t compressor_page_count;
                natural_t throttled_count;
                natural_t external_page_count;
                natural_t internal_page_count;
                uint64_t total_uncompressed_pages_in_compressor;
            };
            struct __attribute__((packed, aligned(4)))
                    HostStatistics64Reply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                mach_msg_type_number_t host_info64_outCnt;
                integer_t host_info64_out[68];
            };
            static_assert(sizeof(HostStatistics64Request32) == 40,
                "unexpected ARM32 host_statistics64 request layout");
            static_assert(sizeof(VmStatistics64Wire32) == 152,
                "unexpected ARM32 vm_statistics64 layout");
            static_assert(offsetof(HostStatistics64Reply32, host_info64_out) == 40,
                "unexpected ARM32 host_statistics64 reply payload offset");

            const auto writeError = [&](kern_return_t errorCode) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                    return;
                }
                auto *error = reinterpret_cast<mig_reply_error_t *>(
                    host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = errorCode;
            };

            if (send_size != sizeof(HostStatistics64Request32)) {
                writeError(MIG_BAD_ARGUMENTS);
                break;
            }
            const auto request = *reinterpret_cast<
                const HostStatistics64Request32 *>(host_header);
            constexpr mach_msg_type_number_t MaxHostStatistics64Count = 68;
            if (request.host_info64_outCnt > MaxHostStatistics64Count) {
                writeError(MIG_ARRAY_TOO_LARGE);
                break;
            }

            alignas(8) std::array<integer_t, MaxHostStatistics64Count> stats = {};
            mach_msg_type_number_t count = request.host_info64_outCnt;
            const kern_return_t kr = host_statistics64(
                request.Head.msgh_request_port, request.flavor,
                reinterpret_cast<host_info64_t>(stats.data()), &count);
            if (kr != KERN_SUCCESS) {
                writeError(kr);
                break;
            }
            if (count > MaxHostStatistics64Count ||
                    count > request.host_info64_outCnt) {
                writeError(MIG_ARRAY_TOO_LARGE);
                break;
            }

            if (request.flavor == HOST_VM_INFO64 && count > 0) {
                VmStatistics64Wire32 wire = {};
                const size_t copyBytes = std::min<size_t>(
                    static_cast<size_t>(count) * sizeof(integer_t),
                    sizeof(wire));
                memcpy(&wire, stats.data(), copyBytes);
                const uint64_t hostPageSize = vm_page_size;
                const auto scale32 = [hostPageSize](natural_t &field) {
                    const uint64_t scaled =
                        (static_cast<uint64_t>(field) * hostPageSize) /
                        DYN_PAGE_SIZE;
                    field = static_cast<natural_t>(
                        std::min<uint64_t>(scaled, UINT32_MAX));
                };
                const auto scale64 = [hostPageSize](uint64_t &field) {
                    const unsigned __int128 scaled =
                        (static_cast<unsigned __int128>(field) * hostPageSize) /
                        DYN_PAGE_SIZE;
                    field = scaled > UINT64_MAX
                        ? UINT64_MAX
                        : static_cast<uint64_t>(scaled);
                };
                scale32(wire.free_count);
                scale32(wire.active_count);
                scale32(wire.inactive_count);
                scale32(wire.wire_count);
                scale64(wire.zero_fill_count);
                scale64(wire.reactivations);
                scale64(wire.pageins);
                scale64(wire.pageouts);
                scale64(wire.faults);
                scale64(wire.cow_faults);
                scale64(wire.lookups);
                scale64(wire.hits);
                scale64(wire.purges);
                scale32(wire.purgeable_count);
                scale32(wire.speculative_count);
                scale64(wire.decompressions);
                scale64(wire.compressions);
                scale64(wire.swapins);
                scale64(wire.swapouts);
                scale32(wire.compressor_page_count);
                scale32(wire.throttled_count);
                scale32(wire.external_page_count);
                scale32(wire.internal_page_count);
                scale64(wire.total_uncompressed_pages_in_compressor);
                memcpy(stats.data(), &wire, copyBytes);
            }

            const mach_msg_size_t replySize =
                offsetof(HostStatistics64Reply32, host_info64_out) +
                sizeof(stats[0]) * count;
            if (rcv_size < replySize) {
                host_header->msgh_size = replySize;
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<HostStatistics64Reply32 *>(
                host_header);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->host_info64_outCnt = count;
            if (count != 0) {
                memcpy(reply->host_info64_out, stats.data(),
                    sizeof(stats[0]) * count);
            }
            host_header->msgh_size = replySize;
            break;
        }
        case 217: {
            MACH_MSG_UNION(host_request_notification, Mess);
            host_header->msgh_size = sizeof(Mess->Out);
            Mess->Out.NDR = NDR_record;
            Mess->Out.RetCode = host_request_notification(
                Mess->In.Head.msgh_request_port,
                Mess->In.notify_type,
                Mess->In.notify_port.name);
            break;
        }
        case 412: {
            MACH_MSG_UNION(host_get_special_port, Mess);
            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(Mess->Out);
            result = host_get_special_port(Mess->In.Head.msgh_request_port, Mess->In.node, Mess->In.which, &Mess->Out.port.name);
            Mess->Out.port.type = MACH_MSG_PORT_DESCRIPTOR;
            Mess->Out.port.disposition = 17;
            Mess->Out.msgh_body.msgh_descriptor_count = 1;
            break;
        }
        case 1000: { // clock_get_time
            /*
             * The clock service port returned by host_get_clock_service is a
             * real host port, but forwarding an iOS 10 MIG request would tie
             * the guest to the host SDK's generated wire declarations.  The
             * clock_get_time request is header-only and its ARM32 reply has a
             * fixed 44-byte layout, so invoke the host API and marshal that
             * stable payload explicitly.
             */
            struct __attribute__((packed, aligned(4))) ClockGetTimeReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                mach_timespec_t cur_time;
            };
            static_assert(sizeof(mach_msg_header_t) == 24,
                "unexpected Mach message header layout");
            static_assert(sizeof(ClockGetTimeReply32) == 44,
                "unexpected 32-bit clock_get_time reply layout");

            if (send_size != sizeof(mach_msg_header_t)) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                } else {
                    auto *error = reinterpret_cast<mig_reply_error_t *>(
                        host_header);
                    host_header->msgh_size = sizeof(*error);
                    error->NDR = NDR_record;
                    error->RetCode = MIG_BAD_ARGUMENTS;
                }
                break;
            }
            if (rcv_size < sizeof(ClockGetTimeReply32)) {
                host_header->msgh_size = sizeof(ClockGetTimeReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }

            auto *reply = reinterpret_cast<ClockGetTimeReply32 *>(
                host_header);
            mach_timespec_t currentTime = {};
            const kern_return_t kr = clock_get_time(
                host_header->msgh_request_port, &currentTime);
            reply->NDR = NDR_record;
            reply->RetCode = kr;
            if (kr == KERN_SUCCESS) {
                if (IsGuestCalendarClockPort(host_header->msgh_request_port)) {
                    const int64_t dateOffset = LC32FakeDateOffsetSeconds();
                    if (dateOffset != 0) {
                        const int64_t adjusted =
                            static_cast<int64_t>(currentTime.tv_sec) + dateOffset;
                        currentTime.tv_sec = static_cast<unsigned int>(
                            adjusted >= 0 ? adjusted : 0);
                    }
                }
                reply->cur_time = currentTime;
                host_header->msgh_size = sizeof(*reply);
            } else {
                host_header->msgh_size = sizeof(mig_reply_error_t);
            }
            break;
        }
        case DYLD_PROCESS_INFO_NOTIFY_LOAD_ID: {
            if (send_size < sizeof(dyld_process_info_notify_header)) {
                break;
            }
            const auto *msgBytes =
                reinterpret_cast<const uint8_t *>(host_header);
            const auto *Mess =
                reinterpret_cast<const dyld_process_info_notify_header *>(
                    host_header);
            const uint64_t imagesEnd =
                static_cast<uint64_t>(Mess->imagesOffset) +
                static_cast<uint64_t>(Mess->imageCount) *
                    sizeof(dyld_process_info_image_entry);
            if (Mess->imageCount != 0 &&
                    (Mess->imagesOffset <
                        sizeof(dyld_process_info_notify_header) ||
                     Mess->stringsOffset > send_size ||
                     imagesEnd > send_size)) {
                fprintf(stderr,
                    "LC32: ignoring malformed dyld load notification "
                    "(count=%u imagesOffset=%u stringsOffset=%u size=%u)\n",
                    Mess->imageCount, Mess->imagesOffset,
                    Mess->stringsOffset, send_size);
                break;
            }
            const auto *entries =
                reinterpret_cast<const dyld_process_info_image_entry *>(
                    msgBytes + Mess->imagesOffset);
            constexpr int kGuestMappingCap = static_cast<int>(
                sizeof(guestMappings) / sizeof(guestMappings[0]));
            std::lock_guard<std::mutex> mappingLock(
                guestMappingMutex);
            for (unsigned i = 0; i < Mess->imageCount; ++i) {
                if (entries[i].loadAddress == 0 ||
                        entries[i].loadAddress > UINT32_MAX) {
                    continue;
                }
                const u32 imageAddress =
                    static_cast<u32>(entries[i].loadAddress);
                if (entries[i].pathStringOffset >= send_size) {
                    continue;
                }
                const size_t pathMaxLen =
                    send_size - entries[i].pathStringOffset;
                const char *imagePath =
                    reinterpret_cast<const char *>(
                        msgBytes + entries[i].pathStringOffset);
                if (strnlen(imagePath, pathMaxLen) == pathMaxLen) {
                    continue;
                }

                // Safely read Mach-O header and load commands via guest memory
                // helpers rather than dereferencing raw get_memory() pointers.
                struct mach_header header = {};
                if (Dynarmic_mem_1read(
                        imageAddress, sizeof(header),
                        reinterpret_cast<char *>(&header)) != 0 ||
                        header.magic != MH_MAGIC ||
                        header.ncmds > 4096 ||
                        header.sizeofcmds > 1024u * 1024u ||
                        static_cast<uint64_t>(imageAddress) +
                            sizeof(header) + header.sizeofcmds >
                            (UINT64_C(1) << 32)) {
                    continue;
                }
                std::vector<uint8_t> loadCommands(header.sizeofcmds);
                if (!loadCommands.empty() &&
                        Dynarmic_mem_1read(
                            static_cast<u64>(imageAddress) + sizeof(header),
                            loadCommands.size(),
                            reinterpret_cast<char *>(
                                loadCommands.data())) != 0) {
                    continue;
                }
                u32 textSize = 0;
                bool foundText = false;
                size_t cmdOffset = 0;
                for (uint32_t cmdIndex = 0;
                        cmdIndex < header.ncmds; ++cmdIndex) {
                    if (sizeof(struct load_command) >
                            loadCommands.size() - cmdOffset) {
                        break;
                    }
                    struct load_command lc = {};
                    memcpy(&lc, loadCommands.data() + cmdOffset, sizeof(lc));
                    if (lc.cmdsize < sizeof(struct load_command) ||
                            (lc.cmdsize % sizeof(uint32_t)) != 0 ||
                            lc.cmdsize > loadCommands.size() - cmdOffset) {
                        break;
                    }
                    if (lc.cmd == LC_SEGMENT &&
                            lc.cmdsize >= sizeof(struct segment_command)) {
                        struct segment_command seg = {};
                        memcpy(&seg, loadCommands.data() + cmdOffset,
                            sizeof(seg));
                        if (strncmp(seg.segname, SEG_TEXT,
                                sizeof(seg.segname)) == 0) {
                            textSize = seg.vmsize;
                            foundText = true;
                            break;
                        }
                    }
                    cmdOffset += lc.cmdsize;
                }
                if (!foundText || textSize == 0 ||
                        imageAddress > UINT32_MAX - textSize) {
                    continue;
                }

                char hostImagePath[PATH_MAX];
                const bool debuggerPathResolved =
                    ResolveDebuggerImagePath(imagePath, hostImagePath);
                const char *mappingName =
                    debuggerPathResolved ? hostImagePath : imagePath;

                int mappingIndex = FindGuestMapping(imageAddress);
                if (mappingIndex >= 0) {
                    // Preserve a known-good standalone path when dyld repeats
                    // the executable or dyld with only a guest-path fallback.
                    if (guestMappings[mappingIndex].debuggerPathResolved ||
                        !debuggerPathResolved) {
                        continue;
                    }
                    free(const_cast<char *>(guestMappings[mappingIndex].name));
                } else {
                    if (guestMappingLen >= kGuestMappingCap) {
                        fprintf(stderr,
                                "LC32: too many mapped images for debugger\n");
                        break;
                    }
                    mappingIndex = guestMappingLen++;
                }

                guestMappings[mappingIndex].name = strdup(mappingName);
                guestMappings[mappingIndex].debuggerPathResolved =
                    debuggerPathResolved;
                guestMappings[mappingIndex].start = imageAddress;
                guestMappings[mappingIndex].end =
                    imageAddress + textSize;
                void *imageHostMemory = get_memory(imageAddress);
                guestMappings[mappingIndex].hostAddr =
                    imageHostMemory != nullptr
                        ? reinterpret_cast<uintptr_t>(imageHostMemory)
                        : 0;
                // Even when ROOT_PATH only contains a dyld shared cache, LLDB
                // can resolve this original guest path through its matching
                // DeviceSupport Symbols tree.
                ++guestMappingGeneration;
                LC32_DEBUG_PRINTF("LC32: added image %s (0x%08x-0x%08x)\n",
                       guestMappings[mappingIndex].name,
                       guestMappings[mappingIndex].start,
                       guestMappings[mappingIndex].end);
            }
            __attribute__((fallthrough));
        }
        case DYLD_PROCESS_INFO_NOTIFY_UNLOAD_ID: {
            if (host_header->msgh_id == DYLD_PROCESS_INFO_NOTIFY_UNLOAD_ID) {
                const dyld_process_info_notify_header *Mess =
                    (dyld_process_info_notify_header *)host_header;
                const dyld_process_info_image_entry *entries =
                    (dyld_process_info_image_entry *)((uintptr_t)Mess +
                                                      Mess->imagesOffset);
                for (unsigned i = 0; i < Mess->imageCount; ++i) {
                    RemoveGuestMapping((u32)entries[i].loadAddress);
                }
            }
            __attribute__((fallthrough));
        }
        case DYLD_PROCESS_INFO_NOTIFY_MAIN_ID: {
            host_header->msgh_bits        = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, MACH_MSG_TYPE_MAKE_SEND);
            host_header->msgh_id          = 0;
            host_header->msgh_local_port  = MACH_PORT_NULL;
            host_header->msgh_reserved    = 0;
            host_header->msgh_size        = sizeof(*host_header);
            break;
        }
        case 3201: {
            MACH_MSG_UNION(mach_port_type, Mess);
            Mess->Out.NDR = NDR_record;
            Mess->Out.RetCode = mach_port_type(
                Mess->In.Head.msgh_request_port,
                Mess->In.name,
                &Mess->Out.ptype);
            host_header->msgh_size =
                Mess->Out.RetCode == KERN_SUCCESS
                    ? sizeof(Mess->Out)
                    : sizeof(mig_reply_error_t);
            break;
        }
        case 3209: { // mach_port_request_notification
            struct __attribute__((packed, aligned(4)))
                    MachPortRequestNotificationReply32 {
                mach_msg_header_t Head;
                mach_msg_body_t msgh_body;
                mach_msg_port_descriptor_t previous;
            };
            static_assert(sizeof(MachPortRequestNotificationReply32) == 40,
                "unexpected mach_port_request_notification reply layout");
            if (rcv_size < sizeof(MachPortRequestNotificationReply32)) {
                host_header->msgh_size =
                    sizeof(MachPortRequestNotificationReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<
                MachPortRequestNotificationReply32 *>(host_header);
            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->msgh_body.msgh_descriptor_count = 1;
            reply->previous = {};
            reply->previous.name = MACH_PORT_NULL;
            reply->previous.disposition = MACH_MSG_TYPE_MOVE_SEND_ONCE;
            reply->previous.type = MACH_MSG_PORT_DESCRIPTOR;
            break;
        }
        case 3211: { // mach_port_insert_right
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
            host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            break;
        }
        case 3801: { // vm_allocate
            struct __attribute__((packed, aligned(4))) VmAllocateRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                u32 address;
                u32 size;
                int flags;
            };
            struct __attribute__((packed, aligned(4))) VmAllocateReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                u32 address;
            };
            static_assert(sizeof(VmAllocateRequest32) == 44,
                "unexpected ARM32 vm_allocate request layout");
            static_assert(sizeof(VmAllocateReply32) == 40,
                "unexpected ARM32 vm_allocate reply layout");
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            if (send_size != sizeof(VmAllocateRequest32) ||
                    (request_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
                auto *error = reinterpret_cast<mig_reply_error_t *>(host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = MIG_BAD_ARGUMENTS;
                break;
            }
            if (rcv_size < sizeof(VmAllocateReply32)) {
                host_header->msgh_size = sizeof(VmAllocateReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            const auto req = *reinterpret_cast<const VmAllocateRequest32 *>(
                host_header);
            auto *reply = reinterpret_cast<VmAllocateReply32 *>(host_header);
            reply->NDR = NDR_record;
            if (req.Head.msgh_request_port != mach_task_self()) {
                reply->RetCode = KERN_INVALID_ARGUMENT;
                host_header->msgh_size = sizeof(mig_reply_error_t);
                break;
            }
            if (req.size == 0) {
                reply->RetCode = KERN_SUCCESS;
                reply->address = req.address & ~static_cast<u32>(DYN_PAGE_MASK);
                host_header->msgh_size = sizeof(*reply);
                break;
            }
            const bool anywhere = (req.flags & VM_FLAGS_ANYWHERE) != 0;
            const u64 alignedSize = ALIGN_DYN_SIZE(static_cast<u64>(req.size));
            const u32 reqAddr = anywhere
                ? 0u
                : (req.address & ~static_cast<u32>(DYN_PAGE_MASK));
            const int mmapFlags = MAP_PRIVATE | MAP_ANON |
                (anywhere ? 0 : MAP_FIXED);
            const u32 mapped = Dynarmic_mmap(
                reqAddr, alignedSize, PROT_READ | PROT_WRITE, mmapFlags, -1, 0);
            if (mapped == UINT32_MAX) {
                reply->RetCode = anywhere
                    ? KERN_NO_SPACE
                    : KERN_INVALID_ADDRESS;
                host_header->msgh_size = sizeof(mig_reply_error_t);
            } else {
                reply->RetCode = KERN_SUCCESS;
                reply->address = mapped;
                host_header->msgh_size = sizeof(*reply);
            }
            break;
        }
        case 3802: { // vm_deallocate
            struct __attribute__((packed, aligned(4))) VmDeallocateRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                u32 address;
                u32 size;
            };
            static_assert(sizeof(VmDeallocateRequest32) == 40,
                "unexpected ARM32 vm_deallocate request layout");
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            if (send_size != sizeof(VmDeallocateRequest32) ||
                    (request_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
                reply->RetCode = MIG_BAD_ARGUMENTS;
                break;
            }
            const auto req = *reinterpret_cast<const VmDeallocateRequest32 *>(
                host_header);
            if (req.Head.msgh_request_port != mach_task_self()) {
                reply->RetCode = KERN_INVALID_ARGUMENT;
            } else if (req.size == 0) {
                reply->RetCode = KERN_SUCCESS;
            } else if (!GuestAddressRangeIsValid32(req.address, req.size)) {
                reply->RetCode = KERN_INVALID_ADDRESS;
            } else {
                const u64 start = req.address & ~u64(DYN_PAGE_MASK);
                const u64 end = (static_cast<u64>(req.address) + req.size +
                    DYN_PAGE_MASK) & ~u64(DYN_PAGE_MASK);
                reply->RetCode = Dynarmic_munmap(start, end - start) == 0
                    ? KERN_SUCCESS
                    : KERN_INVALID_ADDRESS;
            }
            break;
        }
        case 3803: { // vm_protect
            struct __attribute__((packed, aligned(4))) VmProtectRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                u32 address;
                u32 size;
                boolean_t set_maximum;
                vm_prot_t new_protection;
            };
            static_assert(sizeof(VmProtectRequest32) == 48,
                "unexpected ARM32 vm_protect request layout");
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            if (send_size != sizeof(VmProtectRequest32) ||
                    (request_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
                reply->RetCode = MIG_BAD_ARGUMENTS;
                break;
            }
            const auto req = *reinterpret_cast<const VmProtectRequest32 *>(
                host_header);
            reply->RetCode = guest__kernelrpc_mach_vm_protect_trap(
                req.Head.msgh_request_port, req.address, req.size,
                req.set_maximum, req.new_protection);
            break;
        }
        case 3804: // vm_inherit
        case 3812: // vm_msync
        case 3817: { // vm_behavior_set
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
            host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            break;
        }
        case 3806: { // vm_read
            struct __attribute__((packed, aligned(4))) VmReadRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                u32 address;
                u32 size;
            };
            struct __attribute__((packed, aligned(4))) VmReadReply32 {
                mach_msg_header_t Head;
                mach_msg_body_t msgh_body;
                MachMsgOolDescriptor32 data;
                NDR_record_t NDR;
                kern_return_t RetCode;
                mach_msg_type_number_t dataCnt;
            };
            static_assert(sizeof(VmReadRequest32) == 40,
                "unexpected ARM32 vm_read request layout");
            static_assert(sizeof(VmReadReply32) == 56,
                "unexpected ARM32 vm_read reply layout");
            const auto writeErr = [&](kern_return_t kr) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                    return;
                }
                auto *error = reinterpret_cast<mig_reply_error_t *>(host_header);
                host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = kr;
            };
            if (send_size != sizeof(VmReadRequest32) ||
                    (request_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
                writeErr(MIG_BAD_ARGUMENTS);
                break;
            }
            if (rcv_size < sizeof(VmReadReply32)) {
                host_header->msgh_size = sizeof(VmReadReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            const auto req = *reinterpret_cast<const VmReadRequest32 *>(
                host_header);
            if (req.Head.msgh_request_port != mach_task_self()) {
                writeErr(KERN_INVALID_ARGUMENT);
                break;
            }
            u32 copyAddr = 0;
            if (req.size != 0) {
                if (!GuestAddressRangeIsValid32(req.address, req.size)) {
                    writeErr(KERN_INVALID_ADDRESS);
                    break;
                }
                const u64 alignedSize = ALIGN_DYN_SIZE(static_cast<u64>(req.size));
                copyAddr = Dynarmic_mmap(
                    0, alignedSize, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANON, -1, 0);
                if (copyAddr == UINT32_MAX) {
                    writeErr(KERN_RESOURCE_SHORTAGE);
                    break;
                }
                const kern_return_t copyKr = CopyGuestVmMemory(
                    req.address, copyAddr, req.size);
                if (copyKr != KERN_SUCCESS) {
                    (void)Dynarmic_munmap(copyAddr, alignedSize);
                    writeErr(copyKr);
                    break;
                }
            }
            auto *reply = reinterpret_cast<VmReadReply32 *>(host_header);
            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->msgh_body.msgh_descriptor_count = 1;
            reply->data.address = copyAddr;
            reply->data.size = req.size;
            reply->data.deallocate = 0;
            reply->data.copy = MACH_MSG_VIRTUAL_COPY;
            reply->data.pad1 = 0;
            reply->data.type = MACH_MSG_OOL_DESCRIPTOR;
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->dataCnt = req.size;
            break;
        }
        case 3807: { // vm_write
            struct __attribute__((packed, aligned(4))) VmWriteRequest32 {
                mach_msg_header_t Head;
                mach_msg_body_t msgh_body;
                MachMsgOolDescriptor32 data;
                NDR_record_t NDR;
                u32 address;
                mach_msg_type_number_t dataCnt;
            };
            static_assert(sizeof(VmWriteRequest32) == 56,
                "unexpected ARM32 vm_write request layout");
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
            host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            if (send_size != sizeof(VmWriteRequest32) ||
                    (request_bits & MACH_MSGH_BITS_COMPLEX) == 0) {
                reply->RetCode = MIG_BAD_ARGUMENTS;
                break;
            }
            const auto req = *reinterpret_cast<const VmWriteRequest32 *>(
                host_header);
            if (req.Head.msgh_request_port != mach_task_self() ||
                    req.msgh_body.msgh_descriptor_count != 1 ||
                    req.data.type != MACH_MSG_OOL_DESCRIPTOR) {
                reply->RetCode = KERN_INVALID_ARGUMENT;
            } else {
                const u32 copyLen = std::min(req.data.size, req.dataCnt);
                reply->RetCode = CopyGuestVmMemory(
                    req.data.address, req.address, copyLen);
            }
            break;
        }
        case 3824: { // vm_purgable_control
            struct __attribute__((packed, aligned(4)))
                    VmPurgableControlRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                u32 address;
                vm_purgable_t control;
                int state;
            };
            struct __attribute__((packed, aligned(4)))
                    VmPurgableControlReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                int state;
            };
            static_assert(sizeof(VmPurgableControlRequest32) == 44,
                "unexpected ARM32 vm_purgable_control request layout");
            static_assert(sizeof(VmPurgableControlReply32) == 40,
                "unexpected ARM32 vm_purgable_control reply layout");
            if (rcv_size < sizeof(VmPurgableControlReply32)) {
                host_header->msgh_size = sizeof(VmPurgableControlReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<VmPurgableControlReply32 *>(
                host_header);
            host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->state = VM_PURGABLE_NONVOLATILE;
            break;
        }
        case 3808: { // vm_copy
            /*
             * vm_map.defs uses vm_address_t/vm_size_t, so the iOS 10
             * armv7 request is narrower than the host SDK's LP64 MIG
             * declaration. The addresses name logical guest memory and
             * therefore cannot be forwarded to the host task's vm_copy.
             */
            struct __attribute__((packed, aligned(4))) VmCopyRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                u32 source_address;
                u32 size;
                u32 dest_address;
            };
            static_assert(sizeof(VmCopyRequest32) == 44,
                "unexpected ARM32 vm_copy request layout");
            static_assert(sizeof(mig_reply_error_t) == 36,
                "unexpected vm_copy reply layout");

            if (send_size != sizeof(VmCopyRequest32)) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                } else {
                    auto *error = reinterpret_cast<mig_reply_error_t *>(
                        host_header);
                    host_header->msgh_size = sizeof(*error);
                    error->NDR = NDR_record;
                    error->RetCode = MIG_BAD_ARGUMENTS;
                }
                break;
            }
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }

            const auto request =
                *reinterpret_cast<const VmCopyRequest32 *>(host_header);
            auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            reply->RetCode =
                request.Head.msgh_request_port == mach_task_self()
                    ? CopyGuestVmMemory(
                        request.source_address,
                        request.dest_address,
                        request.size)
                    : KERN_INVALID_ARGUMENT;
            break;
        }
        case 3809: { // vm_read_overwrite
            /*
             * Like vm_copy, this request contains ARM32 virtual addresses,
             * not host pointers. Keep both the request and the returned size
             * at the guest's 32-bit width, and copy within the guest map.
             */
            struct __attribute__((packed, aligned(4))) VmReadOverwriteRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                u32 address;
                u32 size;
                u32 data;
            };
            struct __attribute__((packed, aligned(4))) VmReadOverwriteReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                u32 outsize;
            };
            static_assert(sizeof(VmReadOverwriteRequest32) == 44,
                "unexpected ARM32 vm_read_overwrite request layout");
            static_assert(sizeof(VmReadOverwriteReply32) == 40,
                "unexpected ARM32 vm_read_overwrite reply layout");

            /* MIG leaves msgh_size unset on send; the trap's send_size is
             * authoritative, and the kernel normally fills the header. */
            if (send_size != sizeof(VmReadOverwriteRequest32) ||
                    (request_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                } else {
                    auto *error = reinterpret_cast<mig_reply_error_t *>(
                        host_header);
                    host_header->msgh_size = sizeof(*error);
                    error->NDR = NDR_record;
                    error->RetCode = MIG_BAD_ARGUMENTS;
                }
                break;
            }
            if (rcv_size < sizeof(VmReadOverwriteReply32)) {
                host_header->msgh_size = sizeof(VmReadOverwriteReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }

            const auto request = *reinterpret_cast<
                const VmReadOverwriteRequest32 *>(host_header);
            auto *reply = reinterpret_cast<VmReadOverwriteReply32 *>(
                host_header);
            reply->NDR = NDR_record;
            reply->RetCode =
                request.Head.msgh_request_port == mach_task_self()
                    ? CopyGuestVmMemory(request.address,
                        request.data, request.size)
                    : KERN_INVALID_ARGUMENT;
            if (reply->RetCode == KERN_SUCCESS) {
                reply->outsize = request.size;
                host_header->msgh_size = sizeof(*reply);
            } else {
                host_header->msgh_size = sizeof(mig_reply_error_t);
            }
            break;
        }
        case 3814: { // vm_remap (ARM32 vm_map.defs)
            struct __attribute__((packed, aligned(4))) Request {
                mach_msg_header_t Head;
                mach_msg_body_t Body;
                mach_msg_port_descriptor_t sourceTask;
                NDR_record_t NDR;
                u32 address, size, mask;
                int flags;
                u32 source;
                boolean_t copy;
                vm_inherit_t inheritance;
            };
            struct __attribute__((packed, aligned(4))) Reply {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                u32 address;
                vm_prot_t current, maximum;
            };
            static_assert(sizeof(Request) == 76);
            static_assert(sizeof(Reply) == 48);
            if(rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            kern_return_t code = MIG_BAD_ARGUMENTS;
            u32 address = 0;
            vm_prot_t protection = VM_PROT_NONE;
            if(send_size == sizeof(Request) && (request_bits & MACH_MSGH_BITS_COMPLEX)) {
                const Request request = *reinterpret_cast<const Request *>(host_msg);
                if(request.Body.msgh_descriptor_count == 1 &&
                        request.sourceTask.type == MACH_MSG_PORT_DESCRIPTOR &&
                        request.sourceTask.disposition == MACH_MSG_TYPE_COPY_SEND &&
                        !memcmp(&request.NDR, &NDR_record, sizeof(NDR_record))) {
                    code = KERN_INVALID_ARGUMENT;
                    if(request.Head.msgh_request_port == mach_task_self() &&
                            request.sourceTask.name == mach_task_self() &&
                            request.inheritance >= VM_INHERIT_SHARE &&
                            request.inheritance <= VM_INHERIT_NONE) {
                        // Preflight before installing an alias that the caller
                        // could not receive (and therefore could not release).
                        if(rcv_size < sizeof(Reply)) {
                            host_header->msgh_size = sizeof(Reply);
                            result = MACH_RCV_TOO_LARGE;
                            break;
                        }
                        address = request.address;
                        code = Dynarmic_vm_remap(&address, request.size,
                            request.mask, request.flags, request.source,
                            request.copy, &protection);
                    }
                }
            }
            auto *reply = reinterpret_cast<Reply *>(host_msg);
            reply->NDR = NDR_record;
            reply->RetCode = code;
            host_header->msgh_size = sizeof(mig_reply_error_t);
            if(code == KERN_SUCCESS) {
                reply->address = address;
                reply->current = protection;
                // Maximum permissions are not separately tracked in the
                // guest map. Report the conservative source permissions.
                reply->maximum = protection;
                host_header->msgh_size = sizeof(Reply);
            }
            break;
        }
        case 3811: { // vm_map (ARM32 vm_map.defs)
            struct __attribute__((packed, aligned(4))) VmMapRequest32 {
                mach_msg_header_t Head;
                mach_msg_body_t Body;
                mach_msg_port_descriptor_t object;
                NDR_record_t NDR;
                u32 address;
                u32 size;
                u32 mask;
                int flags;
                u64 offset;
                boolean_t copy;
                vm_prot_t cur_protection;
                vm_prot_t max_protection;
                vm_inherit_t inheritance;
            };
            struct __attribute__((packed, aligned(4))) VmMapReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                u32 address;
            };
            static_assert(sizeof(VmMapRequest32) == 88,
                "unexpected ARM32 vm_map request layout");
            static_assert(sizeof(VmMapReply32) == 40,
                "unexpected ARM32 vm_map reply layout");
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            kern_return_t kr = MIG_BAD_ARGUMENTS;
            u64 mappedAddress = 0;
            if (send_size == sizeof(VmMapRequest32) &&
                    (request_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
                const auto request = *reinterpret_cast<
                    const VmMapRequest32 *>(host_header);
                if (request.Body.msgh_descriptor_count == 1 &&
                        request.object.type == MACH_MSG_PORT_DESCRIPTOR &&
                        request.object.disposition == MACH_MSG_TYPE_COPY_SEND) {
                    if (rcv_size < sizeof(VmMapReply32)) {
                        host_header->msgh_size = sizeof(VmMapReply32);
                        result = MACH_RCV_TOO_LARGE;
                        break;
                    }
                    mappedAddress = request.address;
                    kr = GuestVmMapEntry(
                        request.Head.msgh_request_port,
                        &mappedAddress,
                        request.size,
                        request.mask,
                        request.flags,
                        request.object.name,
                        request.offset,
                        request.copy,
                        request.cur_protection,
                        request.max_protection,
                        request.inheritance);
                }
            }
            host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            if (kr == KERN_SUCCESS) {
                auto *reply = reinterpret_cast<VmMapReply32 *>(host_header);
                host_header->msgh_size = sizeof(*reply);
                reply->NDR = NDR_record;
                reply->RetCode = KERN_SUCCESS;
                reply->address = static_cast<u32>(mappedAddress);
            } else {
                auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
                host_header->msgh_size = sizeof(*reply);
                reply->NDR = NDR_record;
                reply->RetCode = kr;
            }
            break;
        }
        case 4811: { // mach_vm_map (ARM32 mach_vm.defs)
            struct __attribute__((packed, aligned(4))) MachVmMapRequest32 {
                mach_msg_header_t Head;
                mach_msg_body_t Body;
                mach_msg_port_descriptor_t object;
                NDR_record_t NDR;
                u64 address;
                u64 size;
                u64 mask;
                int flags;
                u64 offset;
                boolean_t copy;
                vm_prot_t cur_protection;
                vm_prot_t max_protection;
                vm_inherit_t inheritance;
            };
            struct __attribute__((packed, aligned(4))) MachVmMapReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                u64 address;
            };
            static_assert(sizeof(MachVmMapRequest32) == 100,
                "unexpected ARM32 mach_vm_map request layout");
            static_assert(sizeof(MachVmMapReply32) == 44,
                "unexpected ARM32 mach_vm_map reply layout");
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            kern_return_t kr = MIG_BAD_ARGUMENTS;
            u64 mappedAddress = 0;
            if (send_size == sizeof(MachVmMapRequest32) &&
                    (request_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
                const auto request = *reinterpret_cast<
                    const MachVmMapRequest32 *>(host_header);
                if (request.Body.msgh_descriptor_count == 1 &&
                        request.object.type == MACH_MSG_PORT_DESCRIPTOR &&
                        request.object.disposition == MACH_MSG_TYPE_COPY_SEND) {
                    if (rcv_size < sizeof(MachVmMapReply32)) {
                        host_header->msgh_size = sizeof(MachVmMapReply32);
                        result = MACH_RCV_TOO_LARGE;
                        break;
                    }
                    mappedAddress = request.address;
                    kr = GuestVmMapEntry(
                        request.Head.msgh_request_port,
                        &mappedAddress,
                        request.size,
                        request.mask,
                        request.flags,
                        request.object.name,
                        request.offset,
                        request.copy,
                        request.cur_protection,
                        request.max_protection,
                        request.inheritance);
                }
            }
            host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            if (kr == KERN_SUCCESS) {
                auto *reply = reinterpret_cast<MachVmMapReply32 *>(host_header);
                host_header->msgh_size = sizeof(*reply);
                reply->NDR = NDR_record;
                reply->RetCode = KERN_SUCCESS;
                reply->address = mappedAddress;
            } else {
                auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
                host_header->msgh_size = sizeof(*reply);
                reply->NDR = NDR_record;
                reply->RetCode = kr;
            }
            break;
        }
        case 3825: { // mach_make_memory_entry_64
            struct __attribute__((packed, aligned(4)))
                    MakeMemoryEntryRequest32 {
                mach_msg_header_t Head;
                mach_msg_body_t Body;
                mach_msg_port_descriptor_t parent_entry;
                NDR_record_t NDR;
                u64 size;
                u64 offset;
                vm_prot_t permission;
            };
            struct __attribute__((packed, aligned(4)))
                    MakeMemoryEntryReply32 {
                mach_msg_header_t Head;
                mach_msg_body_t Body;
                mach_msg_port_descriptor_t object_handle;
                NDR_record_t NDR;
                u64 size;
            };
            static_assert(sizeof(MakeMemoryEntryRequest32) == 68,
                "unexpected ARM32 mach_make_memory_entry_64 request layout");
            static_assert(sizeof(MakeMemoryEntryReply32) == 56,
                "unexpected ARM32 mach_make_memory_entry_64 reply layout");

            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            kern_return_t kr = MIG_BAD_ARGUMENTS;
            u64 entrySize = 0;
            mach_port_name_t entryPort = MACH_PORT_NULL;
            if (send_size == sizeof(MakeMemoryEntryRequest32) &&
                    (request_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
                const auto request = *reinterpret_cast<
                    const MakeMemoryEntryRequest32 *>(host_header);
                if (request.Body.msgh_descriptor_count == 1 &&
                        request.parent_entry.type ==
                            MACH_MSG_PORT_DESCRIPTOR &&
                        request.parent_entry.disposition ==
                            MACH_MSG_TYPE_COPY_SEND) {
                    if (rcv_size < sizeof(MakeMemoryEntryReply32)) {
                        host_header->msgh_size = sizeof(MakeMemoryEntryReply32);
                        result = MACH_RCV_TOO_LARGE;
                        break;
                    }
                    entrySize = request.size;
                    kr = GuestMakeMemoryEntry64(
                        request.Head.msgh_request_port,
                        &entrySize,
                        request.offset,
                        request.permission,
                        request.parent_entry.name,
                        &entryPort);
                }
            }
            if (kr == KERN_SUCCESS) {
                auto *reply = reinterpret_cast<MakeMemoryEntryReply32 *>(
                    host_header);
                host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
                host_header->msgh_size = sizeof(*reply);
                reply->Body.msgh_descriptor_count = 1;
                reply->object_handle = {};
                reply->object_handle.name = entryPort;
                reply->object_handle.disposition = MACH_MSG_TYPE_MOVE_SEND;
                reply->object_handle.type = MACH_MSG_PORT_DESCRIPTOR;
                reply->NDR = NDR_record;
                reply->size = entrySize;
            } else {
                auto *reply = reinterpret_cast<mig_reply_error_t *>(
                    host_header);
                host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
                host_header->msgh_size = sizeof(*reply);
                reply->NDR = NDR_record;
                reply->RetCode = kr;
            }
            break;
        }
        case 3213: {
            MACH_MSG_UNION(mach_port_request_notification, Mess);
            /*
             * Translate through the host API rather than forwarding the old
             * kernel MIG request verbatim. This lets the host stub use its
             * current wire ABI while preserving the port-right disposition.
             */
            mach_port_t previous = MACH_PORT_NULL;
            const kern_return_t kr = mach_port_request_notification(
                Mess->In.Head.msgh_request_port,
                Mess->In.name,
                Mess->In.msgid,
                Mess->In.sync,
                Mess->In.notify.name,
                Mess->In.notify.disposition,
                &previous);
            if (kr != KERN_SUCCESS) {
                auto *error = reinterpret_cast<mig_reply_error_t *>(
                    host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = kr;
                break;
            }

            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(Mess->Out);
            Mess->Out.msgh_body.msgh_descriptor_count = 1;
            Mess->Out.previous = {};
            Mess->Out.previous.name = previous;
            Mess->Out.previous.disposition = MACH_MSG_TYPE_MOVE_SEND_ONCE;
            Mess->Out.previous.type = MACH_MSG_PORT_DESCRIPTOR;
            break;
        }
        case 3217: {
            MACH_MSG_UNION(mach_port_get_attributes, Mess);
            /*
             * The iOS 10 and host MIG routines share message ID 3217, but
             * forwarding the guest request would couple us to the host wire
             * layout.  Invoke the host API and construct the variable-sized
             * reply expected by the 32-bit client instead.
             */
            Mess->Out.NDR = NDR_record;
            mach_msg_type_number_t count = Mess->In.port_info_outCnt;
            constexpr mach_msg_type_number_t MaxPortInfoCount =
                sizeof(Mess->Out.port_info_out) /
                sizeof(Mess->Out.port_info_out[0]);
            if (count > MaxPortInfoCount) {
                Mess->Out.RetCode = MIG_ARRAY_TOO_LARGE;
                host_header->msgh_size = sizeof(mig_reply_error_t);
            } else {
                Mess->Out.RetCode = mach_port_get_attributes(
                    Mess->In.Head.msgh_request_port,
                    Mess->In.name,
                    Mess->In.flavor,
                    Mess->Out.port_info_out,
                    &count);
                if (Mess->Out.RetCode == KERN_SUCCESS) {
                    Mess->Out.port_info_outCnt = count;
                    host_header->msgh_size =
                        sizeof(Mess->Out) -
                        sizeof(Mess->Out.port_info_out) +
                        sizeof(Mess->Out.port_info_out[0]) * count;
                } else {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                }
            }
            break;
        }
        case 3218: {
            MACH_MSG_UNION(mach_port_set_attributes, Mess);
            host_header->msgh_size = sizeof(Mess->Out);
            Mess->Out.NDR = NDR_record;
            if (Mess->In.port_infoCnt >
                    sizeof(Mess->In.port_info) /
                        sizeof(Mess->In.port_info[0])) {
                Mess->Out.RetCode = MIG_ARRAY_TOO_LARGE;
            } else {
                Mess->Out.RetCode = mach_port_set_attributes(
                    Mess->In.Head.msgh_request_port,
                    Mess->In.name,
                    Mess->In.flavor,
                    Mess->In.port_info,
                    Mess->In.port_infoCnt);
            }
            break;
        }
        case 3402: { // task_threads
            /*
             * Do not forward this request to the host task. LiveExec32 can
             * multiplex several logical guest pthreads onto one host thread,
             * and native-thread mode still needs to hide emulator-only host
             * threads. Return the ports from the guest thread registry in a
             * 32-bit OOL descriptor instead.
             */
            struct __attribute__((packed, aligned(4))) TaskThreadsReply32 {
                mach_msg_header_t Head;
                mach_msg_body_t Body;
                mach_msg_ool_ports_descriptor32_t act_list;
                NDR_record_t NDR;
                mach_msg_type_number_t act_listCnt;
            };
            static_assert(sizeof(TaskThreadsReply32) == 52,
                "unexpected 32-bit task_threads reply layout");

            if (send_size != sizeof(mach_msg_header_t) &&
                    rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            if (send_size != sizeof(mach_msg_header_t)) {
                auto *error = reinterpret_cast<mig_reply_error_t *>(
                    host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = MIG_BAD_ARGUMENTS;
                break;
            }
            if (rcv_size < sizeof(TaskThreadsReply32)) {
                host_header->msgh_size = sizeof(TaskThreadsReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }

            u32 guestThreadPorts = 0;
            mach_msg_type_number_t threadCount = 0;
            const kern_return_t kr =
                host_header->msgh_request_port == mach_task_self()
                    ? CopyGuestTaskThreadPorts(
                        &guestThreadPorts, &threadCount)
                    : KERN_INVALID_ARGUMENT;
            if (kr != KERN_SUCCESS) {
                auto *error = reinterpret_cast<mig_reply_error_t *>(
                    host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = kr;
                break;
            }

            auto *reply = reinterpret_cast<TaskThreadsReply32 *>(
                host_header);
            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->Body.msgh_descriptor_count = 1;
            reply->act_list = {};
            reply->act_list.address = guestThreadPorts;
            reply->act_list.count = threadCount;
            reply->act_list.deallocate = false;
            reply->act_list.copy = MACH_MSG_PHYSICAL_COPY;
            reply->act_list.disposition = MACH_MSG_TYPE_MOVE_SEND;
            reply->act_list.type = MACH_MSG_OOL_PORTS_DESCRIPTOR;
            reply->NDR = NDR_record;
            reply->act_listCnt = threadCount;
            break;
        }
        case 3405: { // task_info
            /*
             * The task_info payload is an array of natural_t, but forwarding
             * the old request to a current kernel would also forward the
             * current SDK's maximum-sized reply union.  Marshal only the
             * TASK_BASIC_INFO_32 flavor used by 32-bit applications so the
             * guest receives the eight-word layout its MIG stub expects.
             */
            struct __attribute__((packed, aligned(4))) TaskInfoRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                task_flavor_t flavor;
                mach_msg_type_number_t task_info_outCnt;
            };
            struct __attribute__((packed, aligned(4))) TaskInfoReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                mach_msg_type_number_t task_info_outCnt;
                integer_t task_info_out[TASK_BASIC_INFO_32_COUNT];
            };
            static_assert(sizeof(TaskInfoRequest32) == 40,
                "unexpected 32-bit task_info request layout");
            static_assert(sizeof(TaskInfoReply32) == 72,
                "unexpected 32-bit TASK_BASIC_INFO_32 reply layout");

            struct __attribute__((packed, aligned(4))) TaskInfoReplyHeader32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                mach_msg_type_number_t task_info_outCnt;
            };
            static_assert(sizeof(TaskInfoReplyHeader32) == 40,
                "unexpected 32-bit task_info reply header layout");

            if (send_size != sizeof(TaskInfoRequest32)) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                } else {
                    auto *error = reinterpret_cast<mig_reply_error_t *>(
                        host_header);
                    host_header->msgh_size = sizeof(*error);
                    error->NDR = NDR_record;
                    error->RetCode = MIG_BAD_ARGUMENTS;
                }
                break;
            }

            auto *request = reinterpret_cast<TaskInfoRequest32 *>(
                host_header);
            if (request->flavor == TASK_BASIC_INFO_32 &&
                    request->task_info_outCnt >= TASK_BASIC_INFO_32_COUNT) {
                if (rcv_size < sizeof(TaskInfoReply32)) {
                    host_header->msgh_size = sizeof(TaskInfoReply32);
                    result = MACH_RCV_TOO_LARGE;
                    break;
                }

                task_basic_info_32_data_t basicInfo = {};
                mach_msg_type_number_t basicInfoCount =
                    TASK_BASIC_INFO_32_COUNT;
                kern_return_t kr = task_info(
                    request->Head.msgh_request_port,
                    TASK_BASIC_INFO_32,
                    reinterpret_cast<task_info_t>(&basicInfo),
                    &basicInfoCount);
                if (kr == KERN_SUCCESS &&
                        basicInfoCount != TASK_BASIC_INFO_32_COUNT) {
                    kr = KERN_FAILURE;
                }
                if (kr != KERN_SUCCESS) {
                    auto *error = reinterpret_cast<mig_reply_error_t *>(
                        host_header);
                    host_header->msgh_size = sizeof(*error);
                    error->NDR = NDR_record;
                    error->RetCode = kr;
                    break;
                }

                const uint64_t memLimit = LC32ConfiguredMemoryLimitBytes();
                basicInfo.virtual_size = static_cast<uint32_t>(
                    std::min<uint64_t>(basicInfo.virtual_size, memLimit));
                basicInfo.resident_size = static_cast<uint32_t>(
                    std::min<uint64_t>(basicInfo.resident_size, memLimit));

                auto *reply = reinterpret_cast<TaskInfoReply32 *>(host_header);
                reply->NDR = NDR_record;
                reply->RetCode = KERN_SUCCESS;
                reply->task_info_outCnt = TASK_BASIC_INFO_32_COUNT;
                memcpy(reply->task_info_out, &basicInfo, sizeof(basicInfo));
                host_header->msgh_size = sizeof(*reply);
                break;
            }
            if (request->flavor == TASK_THREAD_TIMES_INFO &&
                    request->task_info_outCnt >= TASK_THREAD_TIMES_INFO_COUNT) {
                static_assert(sizeof(task_thread_times_info_data_t) == 16,
                    "unexpected TASK_THREAD_TIMES_INFO layout");
                static_assert(TASK_THREAD_TIMES_INFO_COUNT == 4,
                    "unexpected TASK_THREAD_TIMES_INFO_COUNT");
                constexpr mach_msg_size_t replySize =
                    sizeof(TaskInfoReplyHeader32) +
                    TASK_THREAD_TIMES_INFO_COUNT * sizeof(integer_t);
                if (rcv_size < replySize) {
                    host_header->msgh_size = replySize;
                    result = MACH_RCV_TOO_LARGE;
                    break;
                }
                struct rusage usage = {};
                if (::getrusage(RUSAGE_SELF, &usage) != 0) {
                    auto *error = reinterpret_cast<mig_reply_error_t *>(
                        host_header);
                    host_header->msgh_size = sizeof(*error);
                    error->NDR = NDR_record;
                    error->RetCode = KERN_FAILURE;
                    break;
                }
                task_thread_times_info_data_t times = {};
                times.user_time.seconds =
                    static_cast<integer_t>(usage.ru_utime.tv_sec);
                times.user_time.microseconds =
                    static_cast<integer_t>(usage.ru_utime.tv_usec);
                times.system_time.seconds =
                    static_cast<integer_t>(usage.ru_stime.tv_sec);
                times.system_time.microseconds =
                    static_cast<integer_t>(usage.ru_stime.tv_usec);
                auto *reply = reinterpret_cast<TaskInfoReplyHeader32 *>(
                    host_header);
                reply->NDR = NDR_record;
                reply->RetCode = KERN_SUCCESS;
                reply->task_info_outCnt = TASK_THREAD_TIMES_INFO_COUNT;
                memcpy(reply + 1, &times, sizeof(times));
                host_header->msgh_size = replySize;
                break;
            }
            if (request->flavor == MACH_TASK_BASIC_INFO &&
                    request->task_info_outCnt >= MACH_TASK_BASIC_INFO_COUNT) {
                static_assert(sizeof(mach_task_basic_info_data_t) == 48,
                    "unexpected MACH_TASK_BASIC_INFO layout");
                static_assert(MACH_TASK_BASIC_INFO_COUNT == 12,
                    "unexpected MACH_TASK_BASIC_INFO_COUNT");
                constexpr mach_msg_size_t replySize =
                    sizeof(TaskInfoReplyHeader32) +
                    MACH_TASK_BASIC_INFO_COUNT * sizeof(integer_t);
                if (rcv_size < replySize) {
                    host_header->msgh_size = replySize;
                    result = MACH_RCV_TOO_LARGE;
                    break;
                }

                mach_task_basic_info_data_t basicInfo = {};
                mach_msg_type_number_t basicInfoCount =
                    MACH_TASK_BASIC_INFO_COUNT;
                kern_return_t kr = task_info(
                    request->Head.msgh_request_port,
                    MACH_TASK_BASIC_INFO,
                    reinterpret_cast<task_info_t>(&basicInfo),
                    &basicInfoCount);
                if (kr == KERN_SUCCESS &&
                        basicInfoCount != MACH_TASK_BASIC_INFO_COUNT) {
                    kr = KERN_FAILURE;
                }
                if (kr != KERN_SUCCESS) {
                    auto *error = reinterpret_cast<mig_reply_error_t *>(
                        host_header);
                    host_header->msgh_size = sizeof(*error);
                    error->NDR = NDR_record;
                    error->RetCode = kr;
                    break;
                }

                const uint64_t memLimit = LC32ConfiguredMemoryLimitBytes();
                basicInfo.virtual_size = std::min<mach_vm_size_t>(
                    basicInfo.virtual_size, memLimit);
                basicInfo.resident_size = std::min<mach_vm_size_t>(
                    basicInfo.resident_size, memLimit);
                basicInfo.resident_size_max = std::min<mach_vm_size_t>(
                    basicInfo.resident_size_max, memLimit);

                auto *reply = reinterpret_cast<TaskInfoReplyHeader32 *>(
                    host_header);
                reply->NDR = NDR_record;
                reply->RetCode = KERN_SUCCESS;
                reply->task_info_outCnt = MACH_TASK_BASIC_INFO_COUNT;
                memcpy(reply + 1, &basicInfo, sizeof(basicInfo));
                host_header->msgh_size = replySize;
                break;
            }
            if (request->flavor == TASK_VM_INFO &&
                    request->task_info_outCnt > 0) {
                task_vm_info_data_t vmInfo = {};
                mach_msg_type_number_t vmInfoCount = TASK_VM_INFO_COUNT;
                kern_return_t kr = task_info(
                    request->Head.msgh_request_port,
                    TASK_VM_INFO,
                    reinterpret_cast<task_info_t>(&vmInfo),
                    &vmInfoCount);
                if (kr != KERN_SUCCESS) {
                    auto *error = reinterpret_cast<mig_reply_error_t *>(
                        host_header);
                    host_header->msgh_size = sizeof(*error);
                    error->NDR = NDR_record;
                    error->RetCode = kr;
                    break;
                }
                const mach_msg_type_number_t boundedHostCount =
                    std::min<mach_msg_type_number_t>(
                        vmInfoCount, TASK_VM_INFO_COUNT);
                const mach_msg_type_number_t copyWords =
                    std::min<mach_msg_type_number_t>(
                        boundedHostCount, request->task_info_outCnt);
                const mach_msg_size_t replySize =
                    static_cast<mach_msg_size_t>(
                        sizeof(TaskInfoReplyHeader32) +
                        copyWords * sizeof(integer_t));
                if (rcv_size < replySize) {
                    host_header->msgh_size = replySize;
                    result = MACH_RCV_TOO_LARGE;
                    break;
                }

                const uint64_t memLimit = LC32ConfiguredMemoryLimitBytes();
                vmInfo.virtual_size = std::min<mach_vm_size_t>(
                    vmInfo.virtual_size, memLimit);
                vmInfo.resident_size = std::min<mach_vm_size_t>(
                    vmInfo.resident_size, memLimit);
                vmInfo.resident_size_peak = std::min<mach_vm_size_t>(
                    vmInfo.resident_size_peak, memLimit);
                vmInfo.phys_footprint = std::min<mach_vm_size_t>(
                    vmInfo.phys_footprint, memLimit);
                vmInfo.page_size = static_cast<integer_t>(DYN_PAGE_SIZE);

                auto *reply = reinterpret_cast<TaskInfoReplyHeader32 *>(
                    host_header);
                reply->NDR = NDR_record;
                reply->RetCode = KERN_SUCCESS;
                reply->task_info_outCnt = copyWords;
                memcpy(reply + 1, &vmInfo, copyWords * sizeof(integer_t));
                host_header->msgh_size = replySize;
                break;
            }
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
            } else {
                auto *error = reinterpret_cast<mig_reply_error_t *>(
                    host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = KERN_INVALID_ARGUMENT;
            }
            break;
        }
        case 3600: // thread_terminate
        case 3607: // thread_abort
        case 3608: { // thread_abort_safely
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
            host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            break;
        }
        case 3605: // thread_suspend
        case 3606: { // thread_resume
            /* Both ARM32 requests contain only the Mach header. These are
             * logical guest-thread operations, never host thread_suspend on
             * the synthetic port or the emulator's native pthread. */
            const bool validRequest = send_size == sizeof(mach_msg_header_t) &&
                (request_bits & MACH_MSGH_BITS_COMPLEX) == 0;
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            const kern_return_t kr = validRequest
                ? ChangeGuestThreadSuspendCount(
                    host_header->msgh_request_port, host_header->msgh_id == 3605)
                : MIG_BAD_ARGUMENTS;
            auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
            reply->NDR = NDR_record;
            reply->RetCode = kr;
            host_header->msgh_size = sizeof(*reply);
            break;
        }
        case 3603: { // thread_get_state
            /*
             * thread_act.defs uses natural_t arrays, so this wire layout is
             * identical for an ARM32 client even though LiveExec32 itself is
             * built for arm64. Never forward the synthetic guest thread port
             * to the host API: that would expose the emulator pthread's ARM64
             * register file instead of the logical ARM32 context.
             */
            struct __attribute__((packed, aligned(4)))
                ThreadGetStateRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                thread_state_flavor_t flavor;
                mach_msg_type_number_t old_stateCnt;
            };
            struct __attribute__((packed, aligned(4)))
                ThreadGetStateReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                mach_msg_type_number_t old_stateCnt;
                u32 old_state[144];
            };
            static_assert(sizeof(ThreadGetStateRequest32) == 40,
                "unexpected 32-bit thread_get_state request layout");
            static_assert(offsetof(
                ThreadGetStateReply32, old_state) == 40,
                "unexpected 32-bit thread_get_state reply layout");

            auto *request = reinterpret_cast<
                ThreadGetStateRequest32 *>(host_header);
            kern_return_t kr = MIG_BAD_ARGUMENTS;
            mach_msg_type_number_t stateCount = 0;
            auto *reply = reinterpret_cast<
                ThreadGetStateReply32 *>(host_header);
            constexpr mach_msg_size_t MinimumSuccessReplySize =
                offsetof(ThreadGetStateReply32, old_state) +
                17 * sizeof(reply->old_state[0]);
            if (send_size != sizeof(*request)) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                } else {
                    auto *error = reinterpret_cast<mig_reply_error_t *>(
                        host_header);
                    host_header->msgh_size = sizeof(*error);
                    error->NDR = NDR_record;
                    error->RetCode = MIG_BAD_ARGUMENTS;
                }
                break;
            }

            THREAD_TRACE(
                "LC32: thread_get_state target=0x%x flavor=%d "
                "capacity=%u\n",
                host_header->msgh_request_port, request->flavor,
                request->old_stateCnt);
            const bool validStateRequest =
                ((request->flavor == ARM_THREAD_STATE ||
                  request->flavor == ARM_THREAD_STATE32) &&
                 request->old_stateCnt >= 17) ||
                (request->flavor == ARM_VFP_STATE &&
                 request->old_stateCnt >= 65) ||
                (request->flavor == ARM_EXCEPTION_STATE &&
                 request->old_stateCnt >= 3);
            const bool validStateCount =
                validStateRequest &&
                request->old_stateCnt <=
                    sizeof(reply->old_state) /
                        sizeof(reply->old_state[0]);
            const mach_msg_size_t minReplySize =
                request->flavor == ARM_VFP_STATE
                    ? static_cast<mach_msg_size_t>(
                        offsetof(ThreadGetStateReply32, old_state) +
                        65 * sizeof(reply->old_state[0]))
                    : (request->flavor == ARM_EXCEPTION_STATE
                        ? static_cast<mach_msg_size_t>(
                            offsetof(ThreadGetStateReply32, old_state) +
                            3 * sizeof(reply->old_state[0]))
                        : MinimumSuccessReplySize);
            if (validStateCount && rcv_size < minReplySize) {
                host_header->msgh_size = minReplySize;
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            if (!validStateCount &&
                    rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            if (validStateCount) {
                stateCount = request->old_stateCnt;
                if (request->flavor == ARM_EXCEPTION_STATE) {
                    if (!IsGuestThreadPortAlive(
                            host_header->msgh_request_port)) {
                        kr = KERN_INVALID_ARGUMENT;
                    } else {
                        GuestThreadExceptionState excState = {};
                        (void)GuestThreadGetExceptionState(
                            host_header->msgh_request_port, &excState);
                        reply->old_state[0] = excState.exception;
                        reply->old_state[1] = excState.fsr;
                        reply->old_state[2] = excState.far;
                        stateCount = 3;
                        kr = KERN_SUCCESS;
                    }
                } else {
                    kr = CopyGuestThreadState(
                        host_header->msgh_request_port,
                        request->flavor, request->old_stateCnt,
                        reply->old_state, &stateCount);
                }
            }
            if (kr != KERN_SUCCESS) {
                auto *error = reinterpret_cast<mig_reply_error_t *>(
                    host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = kr;
                break;
            }

            const mach_msg_size_t replySize = static_cast<
                mach_msg_size_t>(offsetof(
                    ThreadGetStateReply32, old_state) +
                    sizeof(reply->old_state[0]) * stateCount);
            if (replySize > rcv_size) {
                auto *error = reinterpret_cast<mig_reply_error_t *>(
                    host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = MIG_ARRAY_TOO_LARGE;
                break;
            }
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->old_stateCnt = stateCount;
            host_header->msgh_size = replySize;
            break;
        }
        case 3604: { // thread_set_state
            struct __attribute__((packed, aligned(4)))
                ThreadSetStateHeader32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                thread_state_flavor_t flavor;
                mach_msg_type_number_t new_stateCnt;
            };
            static_assert(sizeof(ThreadSetStateHeader32) == 40,
                "unexpected 32-bit thread_set_state header layout");
            if (rcv_size < sizeof(mig_reply_error_t)) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            kern_return_t kr = MIG_BAD_ARGUMENTS;
            if (send_size >= sizeof(ThreadSetStateHeader32) &&
                    (request_bits & MACH_MSGH_BITS_COMPLEX) == 0) {
                ThreadSetStateHeader32 req = {};
                memcpy(&req, host_msg, sizeof(req));
                if (req.new_stateCnt <= 144 &&
                        send_size == sizeof(ThreadSetStateHeader32) +
                            req.new_stateCnt * sizeof(u32) &&
                        memcmp(&req.NDR, &NDR_record, sizeof(NDR_record)) == 0) {
                    const u32 *stateWords = reinterpret_cast<const u32 *>(
                        host_msg + sizeof(ThreadSetStateHeader32));
                    kr = SetGuestThreadState(
                        req.Head.msgh_request_port, req.flavor,
                        stateWords, req.new_stateCnt);
                }
            }
            auto *reply = reinterpret_cast<mig_reply_error_t *>(host_header);
            reply->NDR = NDR_record;
            reply->RetCode = kr;
            host_header->msgh_size = sizeof(*reply);
            break;
        }
        case 3805: // vm_region
        case 3821: { // vm_region_64
            const bool is64 = host_header->msgh_id == 3821;
            struct __attribute__((packed, aligned(4))) VmRegionReq32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                u32 address;
                vm_region_flavor_t flavor;
                mach_msg_type_number_t infoCnt;
            };
            struct __attribute__((packed, aligned(4))) VmRegionBasicInfo32 {
                vm_prot_t protection;
                vm_prot_t max_protection;
                vm_inherit_t inheritance;
                boolean_t shared;
                boolean_t reserved;
                u32 offset;
                vm_behavior_t behavior;
                uint16_t user_wired_count;
                uint16_t pad;
            };
            struct __attribute__((packed, aligned(4))) VmRegionBasicInfo64 {
                vm_prot_t protection;
                vm_prot_t max_protection;
                vm_inherit_t inheritance;
                boolean_t shared;
                boolean_t reserved;
                uint64_t offset;
                vm_behavior_t behavior;
                uint16_t user_wired_count;
                uint16_t pad;
            };
            struct __attribute__((packed, aligned(4))) VmRegionReplyHeader32 {
                mach_msg_header_t Head;
                mach_msg_body_t Body;
                mach_msg_port_descriptor_t object_name;
                NDR_record_t NDR;
                kern_return_t RetCode;
                u32 address;
                u32 size;
                mach_msg_type_number_t infoCnt;
            };
            static_assert(sizeof(VmRegionReq32) == 44);
            static_assert(sizeof(VmRegionBasicInfo32) == 32);
            static_assert(sizeof(VmRegionBasicInfo64) == 36);
            static_assert(sizeof(VmRegionReplyHeader32) == 64);

            const auto writeErr = [&](kern_return_t err) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                    return;
                }
                auto *error = reinterpret_cast<mig_reply_error_t *>(host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = err;
            };

            if (send_size != sizeof(VmRegionReq32) ||
                    (request_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
                writeErr(MIG_BAD_ARGUMENTS);
                break;
            }
            VmRegionReq32 req = {};
            memcpy(&req, host_msg, sizeof(req));
            if (req.Head.msgh_request_port != mach_task_self()) {
                writeErr(KERN_INVALID_ARGUMENT);
                break;
            }

            const u32 infoWords = is64 ? 9u : 8u;
            const u32 outWords = std::min<u32>(req.infoCnt, infoWords);
            const mach_msg_size_t replySize =
                static_cast<mach_msg_size_t>(
                    sizeof(VmRegionReplyHeader32) + outWords * sizeof(u32));
            if (rcv_size < replySize) {
                host_header->msgh_size = replySize;
                result = MACH_RCV_TOO_LARGE;
                break;
            }

            u32 regionStart = 0;
            u32 regionSize = 0;
            vm_prot_t regionProt = VM_PROT_NONE;
            {
                std::lock_guard<std::recursive_mutex> lock(guestVmMutex);
                khash_t(memory) *memory = sharedHandle.memory;
                if (memory == nullptr) {
                    writeErr(KERN_INVALID_ADDRESS);
                    break;
                }
                const u64 alignedQuery = req.address & ~u64(DYN_PAGE_MASK);
                bool found = false;
                u64 bestPage = UINT64_MAX;
                int bestPerms = 0;
                for (khiter_t it = kh_begin(memory); it != kh_end(memory); ++it) {
                    if (!kh_exist(memory, it)) continue;
                    const t_memory_page page = kh_value(memory, it);
                    if (page == nullptr || page->addr == nullptr) continue;
                    const u64 addr = kh_key(memory, it);
                    if (addr >= alignedQuery && addr < bestPage) {
                        bestPage = addr;
                        bestPerms = page->perms;
                        found = true;
                        if (addr == alignedQuery) break;
                    }
                }
                if (!found || bestPage > UINT32_MAX) {
                    writeErr(KERN_INVALID_ADDRESS);
                    break;
                }
                u64 start = bestPage;
                if (start == alignedQuery) {
                    while (start >= DYN_PAGE_SIZE) {
                        const u64 prev = start - DYN_PAGE_SIZE;
                        const khiter_t it = kh_get(memory, memory, prev);
                        if (it == kh_end(memory)) break;
                        const t_memory_page page = kh_value(memory, it);
                        if (page == nullptr || page->addr == nullptr ||
                                page->perms != bestPerms) {
                            break;
                        }
                        start = prev;
                    }
                }
                u64 end = bestPage + DYN_PAGE_SIZE;
                while (end < (UINT64_C(1) << 32)) {
                    const khiter_t it = kh_get(memory, memory, end);
                    if (it == kh_end(memory)) break;
                    const t_memory_page page = kh_value(memory, it);
                    if (page == nullptr || page->addr == nullptr ||
                            page->perms != bestPerms) {
                        break;
                    }
                    end += DYN_PAGE_SIZE;
                }
                regionStart = static_cast<u32>(start);
                regionSize = static_cast<u32>(end - start);
                regionProt = bestPerms & (VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE);
            }

            auto *reply = reinterpret_cast<VmRegionReplyHeader32 *>(host_msg);
            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = replySize;
            reply->Body.msgh_descriptor_count = 1;
            reply->object_name = {};
            reply->object_name.name = MACH_PORT_NULL;
            reply->object_name.disposition = MACH_MSG_TYPE_MOVE_SEND;
            reply->object_name.type = MACH_MSG_PORT_DESCRIPTOR;
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->address = regionStart;
            reply->size = regionSize;
            reply->infoCnt = outWords;
            if (is64) {
                VmRegionBasicInfo64 info = {};
                info.protection = regionProt;
                info.max_protection = VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE;
                info.inheritance = VM_INHERIT_DEFAULT;
                info.behavior = VM_BEHAVIOR_DEFAULT;
                memcpy(reply + 1, &info, outWords * sizeof(u32));
            } else {
                VmRegionBasicInfo32 info = {};
                info.protection = regionProt;
                info.max_protection = VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE;
                info.inheritance = VM_INHERIT_DEFAULT;
                info.behavior = VM_BEHAVIOR_DEFAULT;
                memcpy(reply + 1, &info, outWords * sizeof(u32));
            }
            break;
        }
        case 3816: // vm_region_recurse
        case 3822: { // vm_region_recurse_64
            const bool is64 = host_header->msgh_id == 3822;
            struct __attribute__((packed, aligned(4))) VmRegionRecurseReq32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                u32 address;
                natural_t nesting_depth;
                mach_msg_type_number_t infoCnt;
            };
            struct __attribute__((packed, aligned(4))) VmRegionRecurseReplyHeader32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                u32 address;
                u32 size;
                natural_t nesting_depth;
                mach_msg_type_number_t infoCnt;
            };
            struct __attribute__((packed, aligned(4))) VmRegionSubmapInfo32 {
                vm_prot_t protection;
                vm_prot_t max_protection;
                vm_inherit_t inheritance;
                u32 offset;
                uint32_t user_tag;
                uint32_t pages_resident;
                uint32_t pages_shared_now_private;
                uint32_t pages_swapped_out;
                uint32_t pages_dirtied;
                uint32_t ref_count;
                uint16_t shadow_depth;
                uint8_t external_pager;
                uint8_t share_mode;
                boolean_t is_submap;
                vm_behavior_t behavior;
                uint32_t object_id;
                uint16_t user_wired_count;
                uint16_t pad;
                uint32_t pages_reusable;
            };
            struct __attribute__((packed, aligned(4))) VmRegionSubmapInfo64 {
                vm_prot_t protection;
                vm_prot_t max_protection;
                vm_inherit_t inheritance;
                uint64_t offset;
                uint32_t user_tag;
                uint32_t pages_resident;
                uint32_t pages_shared_now_private;
                uint32_t pages_swapped_out;
                uint32_t pages_dirtied;
                uint32_t ref_count;
                uint16_t shadow_depth;
                uint8_t external_pager;
                uint8_t share_mode;
                boolean_t is_submap;
                vm_behavior_t behavior;
                uint32_t object_id;
                uint16_t user_wired_count;
                uint16_t pad;
                uint32_t pages_reusable;
                uint64_t object_id_full;
            };
            struct __attribute__((packed, aligned(4))) VmRegionSubmapShortInfo32 {
                vm_prot_t protection;
                vm_prot_t max_protection;
                vm_inherit_t inheritance;
                u32 offset;
                uint32_t user_tag;
                uint32_t ref_count;
                uint16_t shadow_depth;
                uint8_t external_pager;
                uint8_t share_mode;
                boolean_t is_submap;
                vm_behavior_t behavior;
                uint32_t object_id;
                uint16_t user_wired_count;
                uint16_t pad;
            };
            struct __attribute__((packed, aligned(4))) VmRegionSubmapShortInfo64 {
                vm_prot_t protection;
                vm_prot_t max_protection;
                vm_inherit_t inheritance;
                uint64_t offset;
                uint32_t user_tag;
                uint32_t ref_count;
                uint16_t shadow_depth;
                uint8_t external_pager;
                uint8_t share_mode;
                boolean_t is_submap;
                vm_behavior_t behavior;
                uint32_t object_id;
                uint16_t user_wired_count;
                uint16_t pad;
            };
            static_assert(sizeof(VmRegionRecurseReq32) == 44);
            static_assert(sizeof(VmRegionRecurseReplyHeader32) == 52);
            static_assert(sizeof(VmRegionSubmapInfo32) == 64);
            static_assert(sizeof(VmRegionSubmapInfo64) == 76);
            static_assert(sizeof(VmRegionSubmapShortInfo32) == 44);
            static_assert(sizeof(VmRegionSubmapShortInfo64) == 48);

            const auto writeErr = [&](kern_return_t err) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                    return;
                }
                auto *error = reinterpret_cast<mig_reply_error_t *>(host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = err;
            };

            if (send_size != sizeof(VmRegionRecurseReq32) ||
                    (request_bits & MACH_MSGH_BITS_COMPLEX) != 0) {
                writeErr(MIG_BAD_ARGUMENTS);
                break;
            }
            VmRegionRecurseReq32 req = {};
            memcpy(&req, host_msg, sizeof(req));
            if (req.Head.msgh_request_port != mach_task_self()) {
                writeErr(KERN_INVALID_ARGUMENT);
                break;
            }

            const u32 shortWords = is64 ? 12u : 11u;
            const u32 fullWords = is64 ? 19u : 16u;
            const bool useShort = req.infoCnt <= shortWords;
            const u32 outWords = std::min<u32>(req.infoCnt, useShort ? shortWords : fullWords);
            const mach_msg_size_t replySize =
                static_cast<mach_msg_size_t>(
                    sizeof(VmRegionRecurseReplyHeader32) + outWords * sizeof(u32));
            if (rcv_size < replySize) {
                host_header->msgh_size = replySize;
                result = MACH_RCV_TOO_LARGE;
                break;
            }

            u32 regionStart = 0;
            u32 regionSize = 0;
            vm_prot_t regionProt = VM_PROT_NONE;
            {
                std::lock_guard<std::recursive_mutex> lock(guestVmMutex);
                khash_t(memory) *memory = sharedHandle.memory;
                if (memory == nullptr) {
                    writeErr(KERN_INVALID_ADDRESS);
                    break;
                }
                const u64 alignedQuery = req.address & ~u64(DYN_PAGE_MASK);
                bool found = false;
                u64 bestPage = UINT64_MAX;
                int bestPerms = 0;
                for (khiter_t it = kh_begin(memory); it != kh_end(memory); ++it) {
                    if (!kh_exist(memory, it)) continue;
                    const t_memory_page page = kh_value(memory, it);
                    if (page == nullptr || page->addr == nullptr) continue;
                    const u64 addr = kh_key(memory, it);
                    if (addr >= alignedQuery && addr < bestPage) {
                        bestPage = addr;
                        bestPerms = page->perms;
                        found = true;
                        if (addr == alignedQuery) break;
                    }
                }
                if (!found || bestPage > UINT32_MAX) {
                    writeErr(KERN_INVALID_ADDRESS);
                    break;
                }
                u64 start = bestPage;
                if (start == alignedQuery) {
                    while (start >= DYN_PAGE_SIZE) {
                        const u64 prev = start - DYN_PAGE_SIZE;
                        const khiter_t it = kh_get(memory, memory, prev);
                        if (it == kh_end(memory)) break;
                        const t_memory_page page = kh_value(memory, it);
                        if (page == nullptr || page->addr == nullptr ||
                                page->perms != bestPerms) {
                            break;
                        }
                        start = prev;
                    }
                }
                u64 end = bestPage + DYN_PAGE_SIZE;
                while (end < (UINT64_C(1) << 32)) {
                    const khiter_t it = kh_get(memory, memory, end);
                    if (it == kh_end(memory)) break;
                    const t_memory_page page = kh_value(memory, it);
                    if (page == nullptr || page->addr == nullptr ||
                            page->perms != bestPerms) {
                        break;
                    }
                    end += DYN_PAGE_SIZE;
                }
                regionStart = static_cast<u32>(start);
                regionSize = static_cast<u32>(end - start);
                regionProt = bestPerms & (VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE);
            }

            const uint32_t pageCount = regionSize / static_cast<uint32_t>(DYN_PAGE_SIZE);
            auto *reply = reinterpret_cast<VmRegionRecurseReplyHeader32 *>(host_msg);
            host_header->msgh_size = replySize;
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->address = regionStart;
            reply->size = regionSize;
            reply->nesting_depth = req.nesting_depth;
            reply->infoCnt = outWords;
            if (is64) {
                if (useShort) {
                    VmRegionSubmapShortInfo64 info = {};
                    info.protection = regionProt;
                    info.max_protection = VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE;
                    info.inheritance = VM_INHERIT_DEFAULT;
                    info.ref_count = 1;
                    info.share_mode = SM_PRIVATE;
                    info.is_submap = FALSE;
                    info.behavior = VM_BEHAVIOR_DEFAULT;
                    memcpy(reply + 1, &info, outWords * sizeof(u32));
                } else {
                    VmRegionSubmapInfo64 info = {};
                    info.protection = regionProt;
                    info.max_protection = VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE;
                    info.inheritance = VM_INHERIT_DEFAULT;
                    info.pages_resident = pageCount;
                    info.ref_count = 1;
                    info.share_mode = SM_PRIVATE;
                    info.is_submap = FALSE;
                    info.behavior = VM_BEHAVIOR_DEFAULT;
                    memcpy(reply + 1, &info, outWords * sizeof(u32));
                }
            } else {
                if (useShort) {
                    VmRegionSubmapShortInfo32 info = {};
                    info.protection = regionProt;
                    info.max_protection = VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE;
                    info.inheritance = VM_INHERIT_DEFAULT;
                    info.ref_count = 1;
                    info.share_mode = SM_PRIVATE;
                    info.is_submap = FALSE;
                    info.behavior = VM_BEHAVIOR_DEFAULT;
                    memcpy(reply + 1, &info, outWords * sizeof(u32));
                } else {
                    VmRegionSubmapInfo32 info = {};
                    info.protection = regionProt;
                    info.max_protection = VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE;
                    info.inheritance = VM_INHERIT_DEFAULT;
                    info.pages_resident = pageCount;
                    info.ref_count = 1;
                    info.share_mode = SM_PRIVATE;
                    info.is_submap = FALSE;
                    info.behavior = VM_BEHAVIOR_DEFAULT;
                    memcpy(reply + 1, &info, outWords * sizeof(u32));
                }
            }
            break;
        }
        case 3612: { // thread_info
            /*
             * iOS 10 thread_info has a 40-byte simple request and a
             * variable CountInOut reply. Keep that ARM32 MIG layout
             * explicit: the current SDK's generated structures are a host
             * implementation detail and synthetic ports must first be
             * resolved to registered guest-thread metadata.
             */
            struct __attribute__((packed, aligned(4)))
                    ThreadInfoRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                thread_flavor_t flavor;
                mach_msg_type_number_t thread_info_outCnt;
            };
            struct __attribute__((packed, aligned(4)))
                    ThreadInfoReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                mach_msg_type_number_t thread_info_outCnt;
                integer_t thread_info_out[THREAD_INFO_MAX];
            };
            static_assert(sizeof(ThreadInfoRequest32) == 40,
                "unexpected ARM32 thread_info request layout");
            static_assert(offsetof(
                    ThreadInfoReply32, thread_info_out) == 40,
                "unexpected ARM32 thread_info reply payload offset");
            static_assert(sizeof(ThreadInfoReply32) == 168,
                "unexpected ARM32 thread_info reply layout");

            const auto writeError = [&](kern_return_t errorCode) {
                if (rcv_size < sizeof(mig_reply_error_t)) {
                    host_header->msgh_size = sizeof(mig_reply_error_t);
                    result = MACH_RCV_TOO_LARGE;
                    return;
                }
                auto *error = reinterpret_cast<mig_reply_error_t *>(
                    host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = errorCode;
            };

            if (send_size != sizeof(ThreadInfoRequest32)) {
                writeError(MIG_BAD_ARGUMENTS);
                break;
            }

            const auto request =
                *reinterpret_cast<const ThreadInfoRequest32 *>(
                    host_header);
            if (request.thread_info_outCnt > THREAD_INFO_MAX) {
                writeError(MIG_ARRAY_TOO_LARGE);
                break;
            }

            std::array<integer_t, THREAD_INFO_MAX> info = {};
            mach_msg_type_number_t count =
                request.thread_info_outCnt;
            const kern_return_t kr = CopyGuestThreadInfo(
                request.Head.msgh_request_port, request.flavor,
                request.thread_info_outCnt, info.data(), &count);
            if (kr != KERN_SUCCESS) {
                writeError(kr);
                break;
            }
            if (count > THREAD_INFO_MAX ||
                    count > request.thread_info_outCnt) {
                writeError(MIG_ARRAY_TOO_LARGE);
                break;
            }

            const mach_msg_size_t replySize =
                offsetof(ThreadInfoReply32, thread_info_out) +
                sizeof(info[0]) * count;
            if (rcv_size < replySize) {
                host_header->msgh_size = replySize;
                result = MACH_RCV_TOO_LARGE;
                break;
            }

            auto *reply = reinterpret_cast<ThreadInfoReply32 *>(
                host_header);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->thread_info_outCnt = count;
            if (count != 0) {
                memcpy(reply->thread_info_out, info.data(),
                    sizeof(info[0]) * count);
            }
            host_header->msgh_size = replySize;
            break;
        }
        case 3409: {
            MACH_MSG_UNION(task_get_special_port, Mess);
            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(Mess->Out);
            result = task_get_special_port(Mess->In.Head.msgh_request_port, Mess->In.which_port, &Mess->Out.special_port.name);
            Mess->Out.special_port.type = MACH_MSG_PORT_DESCRIPTOR;
            Mess->Out.special_port.disposition = 17;
            Mess->Out.msgh_body.msgh_descriptor_count = 1;
            break;
        }
        case 3410: {
            MACH_MSG_UNION(task_set_special_port, Mess);
            Mess->Out.RetCode = task_set_special_port(Mess->In.Head.msgh_request_port, Mess->In.which_port, Mess->In.special_port.name);
            break;
        }
        case 3418: {
            MACH_MSG_UNION(semaphore_create, Mess);
            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(Mess->Out);
            result = semaphore_create(Mess->In.Head.msgh_request_port, &Mess->Out.semaphore.name, Mess->In.policy, Mess->In.value);
            Mess->Out.semaphore.type = MACH_MSG_PORT_DESCRIPTOR;
            Mess->Out.semaphore.disposition = 17;
            Mess->Out.msgh_body.msgh_descriptor_count = 1;
            break;
        }
        case 3419: {
            MACH_MSG_UNION(semaphore_destroy, Mess);
            const task_t task =
                Mess->In.Head.msgh_request_port;
            const semaphore_t semaphore =
                Mess->In.semaphore.name;
            host_header->msgh_size = sizeof(Mess->Out);
            Mess->Out.NDR = NDR_record;
            const kern_return_t destroyResult =
                semaphore_destroy(task, semaphore);
            Mess->Out.RetCode = destroyResult;
            if (destroyResult != KERN_SUCCESS) {
                fprintf(stderr,
                    "LC32: semaphore_destroy task=0x%x "
                    "semaphore=0x%x failed: 0x%x\n",
                    task, semaphore, destroyResult);
            }
            break;
        }
        case 3444: {
            MACH_MSG_UNION(task_register_dyld_image_infos, Mess);
            host_header->msgh_size = sizeof(Mess->Out);
            Mess->Out.RetCode = KERN_SUCCESS;
            break;
        }
        case 3447: {
            MACH_MSG_UNION(task_register_dyld_shared_cache_image_info, Mess);
            host_header->msgh_size = sizeof(Mess->Out);
            Mess->Out.RetCode = KERN_SUCCESS;
            break;
        }
        case 3617: // thread_policy_set
        case 3618: { // thread_policy_get
            /* iOS 10 uses an inline array of 32-bit integers. In a get
             * reply the trailing get_default follows the actual array, not
             * the maximum array in the generated MIG structure. */
            struct __attribute__((packed, aligned(4))) ThreadPolicyPrefix32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                thread_policy_flavor_t flavor;
                mach_msg_type_number_t count;
            };
            static_assert(sizeof(ThreadPolicyPrefix32) == 40,
                "unexpected ARM32 thread policy request layout");
            constexpr mach_msg_type_number_t MaximumPolicyCount = 16;
            const bool setting = host_header->msgh_id == 3617;
            const auto writeError = [&](kern_return_t errorCode) {
                host_header->msgh_size = sizeof(mig_reply_error_t);
                if(rcv_size < sizeof(mig_reply_error_t)) {
                    result = MACH_RCV_TOO_LARGE;
                    return;
                }
                auto *reply = reinterpret_cast<mig_reply_error_t *>(host_msg);
                reply->NDR = NDR_record;
                reply->RetCode = errorCode;
            };
            if(send_size < sizeof(ThreadPolicyPrefix32) ||
                    (request_bits & MACH_MSGH_BITS_COMPLEX)) {
                writeError(MIG_BAD_ARGUMENTS);
                break;
            }
            ThreadPolicyPrefix32 request;
            memcpy(&request, host_msg, sizeof(request));
            if(request.Head.msgh_size != send_size ||
                    memcmp(&request.NDR, &NDR_record, sizeof(NDR_record)) != 0) {
                writeError(MIG_BAD_ARGUMENTS);
                break;
            }
            if(request.count > MaximumPolicyCount) {
                writeError(MIG_ARRAY_TOO_LARGE);
                break;
            }
            const mach_msg_size_t requestSize = sizeof(request) +
                (setting ? request.count * sizeof(integer_t)
                         : sizeof(boolean_t));
            if(send_size != requestSize) {
                writeError(MIG_BAD_ARGUMENTS);
                break;
            }
            if(rcv_size < sizeof(mig_reply_error_t)) {
                writeError(KERN_SUCCESS);
                break;
            }

            std::array<integer_t, MaximumPolicyCount> policy = {};
            if(setting) {
                if(request.count) memcpy(policy.data(), host_msg + sizeof(request),
                    request.count * sizeof(integer_t));
                /* A synthetic guest port is not a kernel thread port.
                 * Retain the guest's hints without promoting the shared
                 * emulator/UI pthread to a real-time scheduling policy.
                 * On dedicated non-main native guest pthreads, forward raised
                 * THREAD_PRECEDENCE_POLICY priority hints cleanly. */
                const kern_return_t policyResult = SetGuestThreadPolicy(
                    request.Head.msgh_request_port,
                    request.flavor, policy.data(), request.count);
                if (policyResult == KERN_SUCCESS &&
                        NativeGuestThreadsEnabled() &&
                        pthread_main_np() == 0 &&
                        request.flavor == THREAD_PRECEDENCE_POLICY &&
                        request.count >= 1 &&
                        policy[0] > 0 &&
                        IsCurrentGuestThreadPort(
                            request.Head.msgh_request_port)) {
                    int currentPolicy = SCHED_OTHER;
                    struct sched_param param = {};
                    if (pthread_getschedparam(
                            pthread_self(), &currentPolicy, &param) == 0) {
                        const int minPrio = sched_get_priority_min(currentPolicy);
                        const int maxPrio = sched_get_priority_max(currentPolicy);
                        const int requested = std::max(
                            minPrio, std::min(maxPrio,
                                param.sched_priority + static_cast<int>(policy[0])));
                        if (requested > param.sched_priority) {
                            param.sched_priority = requested;
                            (void)pthread_setschedparam(
                                pthread_self(), currentPolicy, &param);
                        }
                    }
                }
                writeError(policyResult);
                break;
            }

            boolean_t getDefault;
            memcpy(&getDefault, host_msg + sizeof(request), sizeof(getDefault));
            mach_msg_type_number_t count = request.count;
            const kern_return_t kr = CopyGuestThreadPolicy(
                request.Head.msgh_request_port, request.flavor, request.count,
                policy.data(), &count, &getDefault);
            if(kr != KERN_SUCCESS || count > request.count ||
                    count > MaximumPolicyCount) {
                writeError(kr != KERN_SUCCESS ? kr : MIG_ARRAY_TOO_LARGE);
                break;
            }
            const mach_msg_size_t replySize = sizeof(mig_reply_error_t) +
                sizeof(count) + count * sizeof(integer_t) + sizeof(getDefault);
            host_header->msgh_size = replySize;
            if(rcv_size < replySize) {
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<mig_reply_error_t *>(host_msg);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            char *payload = host_msg + sizeof(*reply);
            memcpy(payload, &count, sizeof(count));
            payload += sizeof(count);
            if(count) memcpy(payload, policy.data(), count * sizeof(integer_t));
            payload += count * sizeof(integer_t);
            memcpy(payload, &getDefault, sizeof(getDefault));
            break;
        }
        case 3616: { // thread_policy
            MACH_MSG_UNION(thread_policy, Mess);
            /*
             * Explicit guest pthreads have synthetic Mach ports and are
             * cooperatively scheduled on one host thread. Applying their
             * policy to the emulator thread would incorrectly affect every
             * guest context, so acknowledge the per-thread policy locally.
             */
            host_header->msgh_size = sizeof(Mess->Out);
            Mess->Out.NDR = NDR_record;
            Mess->Out.RetCode = KERN_SUCCESS;
            break;
        }
        case 78945670: {
            MACH_MSG_UNION(_notify_server_register_check, Mess);
            /*
             * The guest cannot use the host's notify shared-memory table.
             * The -1 values make libnotify fall back to plain registration.
             */
            host_header->msgh_size = sizeof(Mess->Out);
            Mess->Out.size = -1;
            Mess->Out.slot = -1;
            Mess->Out.token = 0;
            Mess->Out.status = 0;
            Mess->Out.RetCode = 0;
            break;
        }
        case 78945671: // _notify_server_register_plain
        case 78945674: { // _notify_server_register_mach_port
            struct __attribute__((packed, aligned(4)))
                    NotifyRegisterReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                int token;
                int status;
            };
            static_assert(sizeof(NotifyRegisterReply32) == 44,
                "unexpected _notify_server_register_* reply layout");
            if (rcv_size < sizeof(NotifyRegisterReply32)) {
                host_header->msgh_size = sizeof(NotifyRegisterReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            int token = 0;
            {
                auto &notifyState = GetGuestNotifyStateTable();
                std::lock_guard<std::mutex> lock(notifyState.mutex);
                token = notifyState.nextToken++;
                if (token <= 0) {
                    notifyState.nextToken = 2;
                    token = 1;
                }
                notifyState.states[token] = 0;
            }
            auto *reply = reinterpret_cast<NotifyRegisterReply32 *>(
                host_header);
            host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->token = token;
            reply->status = 0;
            break;
        }
        case 78945677: { // _notify_server_get_state
            struct __attribute__((packed, aligned(4)))
                    NotifyGetStateRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                int token;
            };
            struct __attribute__((packed, aligned(4)))
                    NotifyGetStateReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                uint64_t state;
                int status;
            };
            static_assert(sizeof(NotifyGetStateRequest32) == 36,
                "unexpected _notify_server_get_state request layout");
            static_assert(sizeof(NotifyGetStateReply32) == 48,
                "unexpected _notify_server_get_state reply layout");
            if (rcv_size < sizeof(NotifyGetStateReply32)) {
                host_header->msgh_size = sizeof(NotifyGetStateReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            uint64_t value = 0;
            if (send_size >= sizeof(NotifyGetStateRequest32)) {
                const auto req = *reinterpret_cast<
                    const NotifyGetStateRequest32 *>(host_header);
                auto &notifyState = GetGuestNotifyStateTable();
                std::lock_guard<std::mutex> lock(notifyState.mutex);
                auto it = notifyState.states.find(req.token);
                if (it != notifyState.states.end()) {
                    value = it->second;
                }
            }
            auto *reply = reinterpret_cast<NotifyGetStateReply32 *>(
                host_header);
            host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->state = value;
            reply->status = 0;
            break;
        }
        case 78945678: { // _notify_server_set_state
            struct __attribute__((packed, aligned(4)))
                    NotifySetStateRequest32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                int token;
                uint64_t state;
            };
            struct __attribute__((packed, aligned(4)))
                    NotifyStatusReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                int status;
            };
            static_assert(sizeof(NotifySetStateRequest32) == 44,
                "unexpected _notify_server_set_state request layout");
            static_assert(sizeof(NotifyStatusReply32) == 40,
                "unexpected _notify_server_set_state reply layout");
            if (rcv_size < sizeof(NotifyStatusReply32)) {
                host_header->msgh_size = sizeof(NotifyStatusReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            if (send_size >= sizeof(NotifySetStateRequest32)) {
                const auto req = *reinterpret_cast<
                    const NotifySetStateRequest32 *>(host_header);
                auto &notifyState = GetGuestNotifyStateTable();
                std::lock_guard<std::mutex> lock(notifyState.mutex);
                notifyState.states[req.token] = req.state;
            }
            auto *reply = reinterpret_cast<NotifyStatusReply32 *>(host_header);
            host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->status = 0;
            break;
        }
        case 78945679: {
            MACH_MSG_UNION(_notify_server_cancel, Mess);
            if (send_size >= sizeof(Mess->In)) {
                auto &notifyState = GetGuestNotifyStateTable();
                std::lock_guard<std::mutex> lock(notifyState.mutex);
                notifyState.states.erase(Mess->In.token);
            }
            /*
             * Guest libnotify removes its client-side registration before
             * sending this request. register_check is synthesized above, so
             * its token has no corresponding host notifyd registration.
             * Acknowledge the cancellation locally rather than forwarding a
             * guest token into the host namespace.
             */
            host_header->msgh_size = sizeof(Mess->Out);
            Mess->Out.RetCode = KERN_SUCCESS;
            Mess->Out.status = 0;
            break;
        }
        case 78945681: { // _notify_server_post
            struct __attribute__((packed, aligned(4)))
                    NotifyPostReply32 {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                int status;
            };
            static_assert(sizeof(NotifyPostReply32) == 40,
                "unexpected _notify_server_post reply layout");
            if (rcv_size < sizeof(NotifyPostReply32)) {
                host_header->msgh_size = sizeof(NotifyPostReply32);
                result = MACH_RCV_TOO_LARGE;
                break;
            }
            auto *reply = reinterpret_cast<NotifyPostReply32 *>(host_header);
            host_header->msgh_bits &= ~MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->NDR = NDR_record;
            reply->RetCode = KERN_SUCCESS;
            reply->status = 0;
            break;
        }
        case 78945680: {
            MACH_MSG_UNION(_notify_server_check, Mess);
            host_header->msgh_size = sizeof(Mess->Out);
            Mess->Out.RetCode = KERN_SUCCESS;
            Mess->Out.check = 0;
            Mess->Out.status = 0;
            break;
        }
        case 78945698: {
            /*
             * _notify_server_register_mach_port_2 is a MIG simpleroutine:
             * the client only sends a registration and expects no reply.
             * The guest's notify dispatch port is not currently driven by a
             * workqueue event manager, so accept the registration locally.
             */
            free(host_msg);
            return MACH_MSG_SUCCESS;
        }
        case 2877: { // iOS 10 io_server_version
            struct __attribute__((packed, aligned(4))) IoServerVersionReply {
                mach_msg_header_t Head;
                NDR_record_t NDR;
                kern_return_t RetCode;
                uint64_t version;
            };
            using IoServerVersion = kern_return_t (*)(
                mach_port_t, uint64_t *);
            static const IoServerVersion ioServerVersion =
                reinterpret_cast<IoServerVersion>(
                    ResolveHostIOKitSymbol("io_server_version"));

            auto *reply =
                reinterpret_cast<IoServerVersionReply *>(host_header);
            uint64_t version = 0;
            const kern_return_t kr = ioServerVersion != nullptr
                ? ioServerVersion(
                    host_header->msgh_request_port, &version)
                : KERN_NOT_SUPPORTED;
            reply->NDR = NDR_record;
            reply->RetCode = kr;
            reply->version = version;
            host_header->msgh_size = kr == KERN_SUCCESS
                ? sizeof(*reply)
                : sizeof(mig_reply_error_t);
            break;
        }
        case 2804: { // io_service_get_matching_services
            struct __attribute__((packed, aligned(4)))
                    IoMatchingServicesReply {
                mach_msg_header_t Head;
                mach_msg_body_t Body;
                mach_msg_port_descriptor_t existing;
            };
            using IoServiceGetMatchingServices = kern_return_t (*)(
                mach_port_t, const char *, mach_port_t *);
            static const IoServiceGetMatchingServices getMatchingServices =
                reinterpret_cast<IoServiceGetMatchingServices>(
                    ResolveHostIOKitSymbol(
                        "io_service_get_matching_services"));

            constexpr size_t MatchingOffset = 40;
            const char *matching = host_msg + MatchingOffset;
            const bool validRequest =
                send_size > MatchingOffset &&
                memchr(matching, '\0', send_size - MatchingOffset) != nullptr;
            mach_port_t existing = MACH_PORT_NULL;
            const kern_return_t kr =
                validRequest && getMatchingServices != nullptr
                ? getMatchingServices(
                    host_header->msgh_request_port,
                    matching, &existing)
                : MIG_BAD_ARGUMENTS;
            if (kr != KERN_SUCCESS) {
                auto *error =
                    reinterpret_cast<mig_reply_error_t *>(host_header);
                host_header->msgh_size = sizeof(*error);
                error->NDR = NDR_record;
                error->RetCode = kr;
                break;
            }

            auto *reply =
                reinterpret_cast<IoMatchingServicesReply *>(host_header);
            host_header->msgh_bits |= MACH_MSGH_BITS_COMPLEX;
            host_header->msgh_size = sizeof(*reply);
            reply->Body.msgh_descriptor_count = 1;
            reply->existing = {};
            reply->existing.name = existing;
            reply->existing.disposition = MACH_MSG_TYPE_MOVE_SEND;
            reply->existing.type = MACH_MSG_PORT_DESCRIPTOR;
            break;
        }
        case 78: // libdispatch_internal_protocol.wakeup_runloop_thread
        case 79: // libdispatch_internal_protocol.consume_send_once_right
        case 0x77303074:
        case 0x10000000:
        case 0x20000000: {
            /*
             * These are libdispatch control messages, libxpc's 'w00t'
             * connection check-in, and XPC request/reply serializers.
             * Preserve their request dispositions and forward the complete
             * operation because they may transfer port rights and use both
             * send-only and combined send/receive calls.
            */
            host_header->msgh_bits = request_bits;
            const bool nativeWorkqueueMayBlock =
                NativeGuestWorkqueueIsCurrent() &&
                (option & MACH_RCV_MSG) != 0 &&
                ((option & MACH_RCV_TIMEOUT) == 0 || timeout != 0);
            if (nativeWorkqueueMayBlock) {
                NativeGuestWorkqueueHostBlockEnter();
            }
            result = debugger_aware_mach_msg(host_header, option, send_size,
                rcv_size, rcv_name, timeout, notify);
            if (nativeWorkqueueMayBlock) {
                NativeGuestWorkqueueHostBlockExit();
            }
            if ((option & MACH_RCV_MSG) != 0 && rcv_size != 0 &&
                    result != MACH_RCV_INTERRUPTED &&
                    result != MACH_SEND_INTERRUPTED) {
                Dynarmic_mem_1write(guest_msg, rcv_size, host_msg);
            }
            free(host_msg);
            return result;
        }
        default:
            if(HandleGuestBootstrapMachMessage(host_header, send_size, rcv_size,
                    request_bits, &result)) break;
            if(HandleGuestExceptionPortMessage(host_header, send_size, rcv_size,
                    request_bits, &result)) break;
            const mach_msg_id_t preMsgId = host_header->msgh_id;
            mach_port_name_t prePortArg = MACH_PORT_NULL;
            int32_t preDeltaArg = 0;
            if ((preMsgId == 3205 || preMsgId == 3206 || preMsgId == 3208) &&
                    send_size >= sizeof(mach_msg_header_t) +
                        sizeof(NDR_record_t) + sizeof(u32)) {
                memcpy(&prePortArg,
                    reinterpret_cast<const char *>(host_header) +
                        sizeof(mach_msg_header_t) + sizeof(NDR_record_t),
                    sizeof(prePortArg));
                if (preMsgId == 3208 &&
                        send_size >= sizeof(mach_msg_header_t) +
                            sizeof(NDR_record_t) + 3 * sizeof(u32)) {
                    memcpy(&preDeltaArg,
                        reinterpret_cast<const char *>(host_header) +
                            sizeof(mach_msg_header_t) + sizeof(NDR_record_t) +
                            2 * sizeof(u32),
                        sizeof(preDeltaArg));
                }
            }
            if(HandleGuestSimpleMachMessage(host_header, send_size, rcv_size,
                    request_bits, &result)) {
                if (result == MACH_MSG_SUCCESS && MACH_PORT_VALID(prePortArg)) {
                    if (preMsgId == 3205) {
                        OnGuestMachPortDestroyed(prePortArg);
                    } else if (preMsgId == 3206 ||
                            (preMsgId == 3208 && preDeltaArg < 0)) {
                        OnGuestMachPortDeallocated(prePortArg);
                    }
                }
                break;
            }
            printf("LC32: Unhandled msgh_id %d\n",
                host_header->msgh_id);
            SetPendingGuestCrashMessage(
                "Unhandled Mach message id %d",
                host_header->msgh_id);
            Dynarmic_current_user_callbacks()->ExceptionRaised(
                0xDEADDEAD, Dynarmic::A32::Exception::Yield);
            break;
    }

    host_header->msgh_reply_port = rcv_name;
    host_header->msgh_request_port = 0;
    host_header->msgh_id += 100; // reply Id always equals reqId+100

    Dynarmic_mem_1write(guest_msg, rcv_size, host_msg);
    free(host_msg);
    return result;
}

static bool LC32IsAppBundleDirectoryFd(int fd) {
    char path[PATH_MAX];
    if (fcntl(fd, F_GETPATH, path) != 0) {
        return false;
    }
    const size_t len = strlen(path);
    if (len >= 4 && strcasecmp(path + len - 4, ".app") == 0) {
        return true;
    }
    return strcasestr(path, ".app/") != nullptr;
}

static size_t LC32FilterAppleDoubleDirents64(char *buffer, size_t totalBytes) {
    size_t inOff = 0;
    size_t outOff = 0;
    while (inOff + offsetof(struct dirent, d_name) <= totalBytes) {
        struct dirent entryHeader = {};
        memcpy(&entryHeader, buffer + inOff, offsetof(struct dirent, d_name));
        if (entryHeader.d_reclen == 0 || inOff + entryHeader.d_reclen > totalBytes) {
            break;
        }
        const size_t nameStart = inOff + offsetof(struct dirent, d_name);
        const bool isAppleDouble =
            entryHeader.d_namlen >= 2 &&
            nameStart + 2 <= totalBytes &&
            buffer[nameStart] == '.' &&
            buffer[nameStart + 1] == '_';
        if (!isAppleDouble) {
            if (outOff != inOff) {
                memmove(buffer + outOff, buffer + inOff, entryHeader.d_reclen);
            }
            outOff += entryHeader.d_reclen;
        }
        inOff += entryHeader.d_reclen;
    }
    return outOff;
}

int guest_getdirentries64(int fd, u32 guest_buf, u32 nbytes,
        u32 guest_basep) {
    /* XNU caps one getdirentries64 transfer at 128 MiB. */
    constexpr size_t maximumBufferSize = 128U * 1024U * 1024U;
    const size_t bufferSize = std::min(
        static_cast<size_t>(nbytes), maximumBufferSize);
    std::vector<char> hostBuffer;
    try {
        hostBuffer.resize(bufferSize);
    } catch(const std::bad_alloc &) {
        return return_with_carry_direct(ENOMEM, true);
    }

    const bool filterAppleDouble = LC32IsAppBundleDirectoryFd(fd);
    /* basep is output-only and is a 64-bit off_t in the armv7 ABI. */
    off_t hostPosition = 0;
    int result = 0;
    for (;;) {
        result = syscallRetCarry(
            SYS_getdirentries64, fd,
            hostBuffer.empty() ? nullptr : hostBuffer.data(),
            bufferSize, &hostPosition, 0, 0, 0);
        if(threadHandle.cpsr->hasCarry()) {
            return result;
        }
        if(result < 0 || static_cast<size_t>(result) > bufferSize) {
            return return_with_carry_direct(EIO, true);
        }
        if (!filterAppleDouble || result == 0) {
            break;
        }
        const size_t filtered = LC32FilterAppleDoubleDirents64(
            hostBuffer.data(), static_cast<size_t>(result));
        if (filtered != 0) {
            result = static_cast<int>(filtered);
            break;
        }
        // Entire chunk contained AppleDouble entries; fetch the next chunk.
    }
    if((result != 0 && !write_guest_memory_with_permissions(
            guest_buf, hostBuffer.data(), static_cast<size_t>(result),
            PROT_WRITE)) ||
            !write_guest_memory_with_permissions(
                guest_basep, &hostPosition, sizeof(hostPosition),
                PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return return_with_carry_direct(result, false);
}

void guest_stat_copy(struct stat *host_buf, struct stat_32 *host_buf_32) {
    host_buf_32->st_dev = host_buf->st_dev;
    host_buf_32->st_mode = host_buf->st_mode;
    host_buf_32->st_nlink = host_buf->st_nlink;
    host_buf_32->st_ino = host_buf->st_ino;
    host_buf_32->st_uid = host_buf->st_uid;
    host_buf_32->st_gid = host_buf->st_gid;
    host_buf_32->st_rdev = host_buf->st_rdev;

    // Y2038???
    host_buf_32->st_atimespec.tv_sec = host_buf->st_atimespec.tv_sec;
    host_buf_32->st_atimespec.tv_nsec = host_buf->st_atimespec.tv_nsec;
    host_buf_32->st_mtimespec.tv_sec = host_buf->st_mtimespec.tv_sec;
    host_buf_32->st_mtimespec.tv_nsec = host_buf->st_mtimespec.tv_nsec;
    host_buf_32->st_ctimespec.tv_sec = host_buf->st_ctimespec.tv_sec;
    host_buf_32->st_ctimespec.tv_nsec = host_buf->st_ctimespec.tv_nsec;
    host_buf_32->st_birthtimespec.tv_sec = host_buf->st_birthtimespec.tv_sec;
    host_buf_32->st_birthtimespec.tv_nsec = host_buf->st_birthtimespec.tv_nsec;

    host_buf_32->st_size = host_buf->st_size;
    host_buf_32->st_blocks = host_buf->st_blocks;
    host_buf_32->st_blksize = host_buf->st_blksize;
    host_buf_32->st_flags = host_buf->st_flags;
    host_buf_32->st_gen = host_buf->st_gen;
    host_buf_32->st_lspare = host_buf->st_lspare;
    host_buf_32->st_qspare[0] = host_buf->st_qspare[0];
    host_buf_32->st_qspare[1] = host_buf->st_qspare[1];
}

int guest_stat64(u32 guest_path, u32 guest_buf) {
    char host_path[PATH_MAX];
    const int path_error = LC32GuestPathToHost(guest_path, host_path);
    if(path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    struct stat host_buf;
    struct stat_32 host_buf_32;
    int result = stat(host_path, &host_buf);
    if(result == 0) {
        guest_stat_copy(&host_buf, &host_buf_32);
        Dynarmic_mem_1write(guest_buf, sizeof(struct stat_32), (char *)&host_buf_32);
    }
    return return_with_carry(result, result != 0);
}

int guest_fstat(int fildes, u32 guest_buf) {
    struct stat host_buf;
    struct stat_32 host_buf_32;
    int result = fstat(fildes, &host_buf);
    if(result == 0) {
        guest_stat_copy(&host_buf, &host_buf_32);
        Dynarmic_mem_1write(guest_buf, sizeof(struct stat_32), (char *)&host_buf_32);
    }
    return return_with_carry(result, result != 0);
}

int guest_lstat(u32 guest_path, u32 guest_buf) {
    struct stat host_buf;
    struct stat_32 host_buf_32;
    char host_path[PATH_MAX];
    const int path_error = LC32GuestPathToHost(guest_path, host_path);
    if(path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    int result = lstat(host_path, &host_buf);
    if(result == 0) {
        guest_stat_copy(&host_buf, &host_buf_32);
        Dynarmic_mem_1write(guest_buf, sizeof(struct stat_32), (char *)&host_buf_32);
    }
    return return_with_carry(result, result != 0);
}

static void SanitizeGuestStatfs64(struct statfs &buf) {
    // Sanitize host container/sandbox paths in mount strings.
    char guestMountPath[PATH_MAX] = {};
    if (strcmp(buf.f_mntonname, "/") != 0) {
        if (sharedHandle.fs != nullptr &&
                sharedHandle.fs->pathHostToGuest(buf.f_mntonname, guestMountPath) &&
                guestMountPath[0] != '\0') {
            strlcpy(buf.f_mntonname, guestMountPath, sizeof(buf.f_mntonname));
        } else {
            strlcpy(buf.f_mntonname, "/private/var/mobile", sizeof(buf.f_mntonname));
        }
    }
    if (strstr(buf.f_mntfromname, "Container") != nullptr ||
            strstr(buf.f_mntfromname, "container") != nullptr ||
            buf.f_mntfromname[0] == '\0') {
        strlcpy(buf.f_mntfromname, "/dev/disk0s1s2", sizeof(buf.f_mntfromname));
    }

    // Clamp block counts so 32-bit byte calculations never overflow.
    const uint64_t bsize = buf.f_bsize > 0 ? buf.f_bsize : 4096ULL;
    const uint64_t maxBlocks = std::max<uint64_t>(1ULL, 0x7fffffffULL / bsize);
    if (buf.f_blocks > maxBlocks) buf.f_blocks = maxBlocks;
    if (buf.f_bfree > buf.f_blocks) buf.f_bfree = buf.f_blocks;
    if (buf.f_bavail > buf.f_bfree) buf.f_bavail = buf.f_bfree;
}

struct __attribute__((aligned(4))) User32Stat {
    dev_t st_dev;
    uint32_t st_ino;
    mode_t st_mode;
    nlink_t st_nlink;
    uid_t st_uid;
    gid_t st_gid;
    dev_t st_rdev;
    timespec_32 st_atimespec;
    timespec_32 st_mtimespec;
    timespec_32 st_ctimespec;
    int64_t st_size;
    int64_t st_blocks;
    blksize_t st_blksize;
    uint32_t st_flags;
    uint32_t st_gen;
    int32_t st_lspare;
    int64_t st_qspare[2];
};
static_assert(offsetof(User32Stat, st_ino) == 4);
static_assert(offsetof(User32Stat, st_size) == 48);
static_assert(sizeof(User32Stat) == 96);

static void CopyHostStatToLegacy32(const struct stat &src, User32Stat &dst) {
    dst = {};
    dst.st_dev = src.st_dev;
    dst.st_ino = static_cast<uint32_t>(src.st_ino);
    dst.st_mode = src.st_mode;
    dst.st_nlink = src.st_nlink;
    dst.st_uid = src.st_uid;
    dst.st_gid = src.st_gid;
    dst.st_rdev = src.st_rdev;
    dst.st_atimespec = {static_cast<int>(src.st_atimespec.tv_sec),
                        static_cast<int>(src.st_atimespec.tv_nsec)};
    dst.st_mtimespec = {static_cast<int>(src.st_mtimespec.tv_sec),
                        static_cast<int>(src.st_mtimespec.tv_nsec)};
    dst.st_ctimespec = {static_cast<int>(src.st_ctimespec.tv_sec),
                        static_cast<int>(src.st_ctimespec.tv_nsec)};
    dst.st_size = src.st_size;
    dst.st_blocks = src.st_blocks;
    dst.st_blksize = src.st_blksize;
    dst.st_flags = src.st_flags;
    dst.st_gen = src.st_gen;
}

int guest_stat(u32 guest_path, u32 guest_buf) {
    char host_path[PATH_MAX];
    const int path_error = LC32GuestPathToHost(guest_path, host_path);
    if (path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    struct stat host_buf = {};
    const int result = stat(host_path, &host_buf);
    if (result == 0) {
        User32Stat guest_stat_buf = {};
        CopyHostStatToLegacy32(host_buf, guest_stat_buf);
        if (!write_guest_memory_with_permissions(
                guest_buf, &guest_stat_buf, sizeof(guest_stat_buf), PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return return_with_carry(result, result != 0);
}

int guest_fstat_legacy(int fildes, u32 guest_buf) {
    struct stat host_buf = {};
    const int result = fstat(fildes, &host_buf);
    if (result == 0) {
        User32Stat guest_stat_buf = {};
        CopyHostStatToLegacy32(host_buf, guest_stat_buf);
        if (!write_guest_memory_with_permissions(
                guest_buf, &guest_stat_buf, sizeof(guest_stat_buf), PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return return_with_carry(result, result != 0);
}

int guest_lstat_legacy(u32 guest_path, u32 guest_buf) {
    char host_path[PATH_MAX];
    const int path_error = LC32GuestPathToHost(guest_path, host_path);
    if (path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    struct stat host_buf = {};
    const int result = lstat(host_path, &host_buf);
    if (result == 0) {
        User32Stat guest_stat_buf = {};
        CopyHostStatToLegacy32(host_buf, guest_stat_buf);
        if (!write_guest_memory_with_permissions(
                guest_buf, &guest_stat_buf, sizeof(guest_stat_buf), PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return return_with_carry(result, result != 0);
}

int guest_fstatat(int dirfd, u32 guest_path, u32 guest_buf, int flag) {
    char host_path[PATH_MAX];
    const int error = LC32ResolveGuestDirFdPath(dirfd, guest_path, host_path);
    if (error != 0) {
        return return_with_carry_direct(error, true);
    }
    struct stat host_buf = {};
    const int result = ::fstatat(AT_FDCWD, host_path, &host_buf, flag);
    if (result == 0) {
        User32Stat guest_stat_buf = {};
        CopyHostStatToLegacy32(host_buf, guest_stat_buf);
        if (!write_guest_memory_with_permissions(
                guest_buf, &guest_stat_buf, sizeof(guest_stat_buf),
                PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return return_with_carry(result, result != 0);
}

struct Statfs32 {
    int16_t f_otype;
    int16_t f_oflags;
    int32_t f_bsize;
    int32_t f_iosize;
    int32_t f_blocks;
    int32_t f_bfree;
    int32_t f_bavail;
    int32_t f_files;
    int32_t f_ffree;
    fsid_t f_fsid;
    uid_t f_owner;
    int16_t f_reserved1;
    int16_t f_type;
    int32_t f_flags;
    int32_t f_reserved2[2];
    char f_fstypename[16];
    char f_mntonname[90];
    char f_mntfromname[90];
    char f_reserved3;
    int32_t f_reserved4[4];
};
static_assert(offsetof(Statfs32, f_reserved4) == 260);
static_assert(sizeof(Statfs32) == 276);

static void CopyStatfs64ToLegacy32(const struct statfs &src, Statfs32 &dst) {
    dst = {};
    dst.f_otype = static_cast<int16_t>(src.f_type);
    dst.f_oflags = static_cast<int16_t>(src.f_flags);
    dst.f_bsize = static_cast<int32_t>(src.f_bsize);
    dst.f_iosize = src.f_iosize;
    dst.f_blocks = static_cast<int32_t>(std::min<uint64_t>(src.f_blocks, INT32_MAX));
    dst.f_bfree = static_cast<int32_t>(std::min<uint64_t>(src.f_bfree, INT32_MAX));
    dst.f_bavail = static_cast<int32_t>(std::min<uint64_t>(src.f_bavail, INT32_MAX));
    dst.f_files = static_cast<int32_t>(std::min<uint64_t>(src.f_files, INT32_MAX));
    dst.f_ffree = static_cast<int32_t>(std::min<uint64_t>(src.f_ffree, INT32_MAX));
    dst.f_fsid = src.f_fsid;
    dst.f_owner = src.f_owner;
    dst.f_type = static_cast<int16_t>(src.f_type);
    dst.f_flags = static_cast<int32_t>(src.f_flags);
    strlcpy(dst.f_fstypename, src.f_fstypename, sizeof(dst.f_fstypename));
    strlcpy(dst.f_mntonname, src.f_mntonname, sizeof(dst.f_mntonname));
    strlcpy(dst.f_mntfromname, src.f_mntfromname, sizeof(dst.f_mntfromname));
}

int guest_getdirentries(int fd, u32 guest_buf, u32 nbytes, u32 guest_basep) {
    constexpr size_t maximumBufferSize = 128U * 1024U * 1024U;
    const size_t bufferSize = std::min(static_cast<size_t>(nbytes), maximumBufferSize);
    if (bufferSize != 0 && guest_buf == 0) {
        return return_with_carry_direct(EFAULT, true);
    }

    std::vector<char> hostBuffer;
    std::vector<char> guestBuffer;
    try {
        hostBuffer.resize(bufferSize);
        guestBuffer.resize(bufferSize);
    } catch (const std::bad_alloc &) {
        return return_with_carry_direct(ENOMEM, true);
    }

    const bool filterAppleDouble = LC32IsAppBundleDirectoryFd(fd);
    off_t hostPosition = 0;
    int result = 0;
    for (;;) {
        result = syscallRetCarry(
            SYS_getdirentries64, fd,
            hostBuffer.empty() ? nullptr : hostBuffer.data(),
            bufferSize, &hostPosition, 0, 0, 0);
        if (threadHandle.cpsr->hasCarry()) {
            return result;
        }
        if (result < 0 || static_cast<size_t>(result) > bufferSize) {
            return return_with_carry_direct(EIO, true);
        }
        if (!filterAppleDouble || result == 0) {
            break;
        }
        const size_t filtered = LC32FilterAppleDoubleDirents64(
            hostBuffer.data(), static_cast<size_t>(result));
        if (filtered != 0) {
            result = static_cast<int>(filtered);
            break;
        }
    }

    struct __attribute__((packed, aligned(4))) LegacyDirentHeader32 {
        uint32_t d_ino;
        uint16_t d_reclen;
        uint8_t d_type;
        uint8_t d_namlen;
    };
    static_assert(sizeof(LegacyDirentHeader32) == 8);

    size_t inOff = 0;
    size_t outOff = 0;
    const size_t totalIn = static_cast<size_t>(result);
    while (inOff + offsetof(struct dirent, d_name) <= totalIn) {
        struct dirent entryHeader = {};
        memcpy(&entryHeader, hostBuffer.data() + inOff,
               offsetof(struct dirent, d_name));
        if (entryHeader.d_reclen == 0 || inOff + entryHeader.d_reclen > totalIn) {
            break;
        }
        const uint8_t namlen = static_cast<uint8_t>(
            std::min<uint16_t>(entryHeader.d_namlen, 255));
        const size_t recLen32 = (sizeof(LegacyDirentHeader32) + namlen + 1 + 3) & ~size_t(3);
        if (outOff + recLen32 > bufferSize) {
            break;
        }
        LegacyDirentHeader32 outHeader = {
            static_cast<uint32_t>(entryHeader.d_ino),
            static_cast<uint16_t>(recLen32),
            entryHeader.d_type,
            namlen,
        };
        memset(guestBuffer.data() + outOff, 0, recLen32);
        memcpy(guestBuffer.data() + outOff, &outHeader, sizeof(outHeader));
        const size_t nameStart = inOff + offsetof(struct dirent, d_name);
        if (nameStart + namlen <= totalIn) {
            memcpy(guestBuffer.data() + outOff + sizeof(outHeader),
                   hostBuffer.data() + nameStart, namlen);
        }
        outOff += recLen32;
        inOff += entryHeader.d_reclen;
    }

    if (outOff != 0 && !write_guest_memory_with_permissions(
            guest_buf, guestBuffer.data(), outOff, PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (guest_basep != 0) {
        const int32_t basep32 = static_cast<int32_t>(hostPosition);
        if (!write_guest_memory_with_permissions(
                guest_basep, &basep32, sizeof(basep32), PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return return_with_carry_direct(static_cast<int>(outOff), false);
}

int guest_statfs64(u32 guest_path, u32 guest_buf) {
    char host_path[PATH_MAX];
    const int path_error = LC32GuestPathToHost(guest_path, host_path);
    if(path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    struct statfs host_buf = {};
    int result = syscallRetCarry(
        SYS_statfs64, host_path, &host_buf, 0,0,0,0,0);
    if(!threadHandle.cpsr->hasCarry() && result == 0) {
        SanitizeGuestStatfs64(host_buf);
        Dynarmic_mem_1write(guest_buf, sizeof(struct statfs), (char *)&host_buf);
    }
    return result;
}

int guest_fstatfs64(int fildes, u32 guest_buf) {
    struct statfs host_buf = {};
    int result = syscallRetCarry(
        SYS_fstatfs64, fildes, &host_buf, 0,0,0,0,0);
    if(!threadHandle.cpsr->hasCarry() && result == 0) {
        SanitizeGuestStatfs64(host_buf);
        Dynarmic_mem_1write(guest_buf, sizeof(struct statfs), (char *)&host_buf);
    }
    return result;
}

int guest_statfs(u32 guest_path, u32 guest_buf) {
    char host_path[PATH_MAX];
    const int path_error = LC32GuestPathToHost(guest_path, host_path);
    if (path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    struct statfs host_buf = {};
    int result = syscallRetCarry(SYS_statfs64, host_path, &host_buf, 0, 0, 0, 0, 0);
    if (!threadHandle.cpsr->hasCarry() && result == 0) {
        SanitizeGuestStatfs64(host_buf);
        Statfs32 guest_statfs_buf = {};
        CopyStatfs64ToLegacy32(host_buf, guest_statfs_buf);
        if (!write_guest_memory_with_permissions(
                guest_buf, &guest_statfs_buf, sizeof(guest_statfs_buf), PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return result;
}

int guest_fstatfs(int fildes, u32 guest_buf) {
    struct statfs host_buf = {};
    int result = syscallRetCarry(SYS_fstatfs64, fildes, &host_buf, 0, 0, 0, 0, 0);
    if (!threadHandle.cpsr->hasCarry() && result == 0) {
        SanitizeGuestStatfs64(host_buf);
        Statfs32 guest_statfs_buf = {};
        CopyStatfs64ToLegacy32(host_buf, guest_statfs_buf);
        if (!write_guest_memory_with_permissions(
                guest_buf, &guest_statfs_buf, sizeof(guest_statfs_buf), PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return result;
}

static int QuerySanitizedRootStatfs64(struct statfs &hostBuf) {
    hostBuf = {};
    char hostRoot[PATH_MAX] = {};
    if (sharedHandle.fs != nullptr &&
            sharedHandle.fs->pathGuestToHost("/", hostRoot) &&
            hostRoot[0] != '\0') {
        if (statfs(hostRoot, &hostBuf) == 0) {
            strlcpy(hostBuf.f_mntonname, "/", sizeof(hostBuf.f_mntonname));
            SanitizeGuestStatfs64(hostBuf);
            return 0;
        }
    }
    if (statfs("/", &hostBuf) != 0) {
        return errno != 0 ? errno : EIO;
    }
    strlcpy(hostBuf.f_mntonname, "/", sizeof(hostBuf.f_mntonname));
    SanitizeGuestStatfs64(hostBuf);
    return 0;
}

int guest_getfsstat64(u32 guest_buf, int bufsize, int flags) {
    (void)flags;
    if (guest_buf == 0) {
        return return_with_carry_direct(1, false);
    }
    if (bufsize < 0) {
        return return_with_carry_direct(EINVAL, true);
    }
    if (static_cast<size_t>(bufsize) < sizeof(struct statfs)) {
        return return_with_carry_direct(0, false);
    }
    struct statfs host_buf = {};
    const int err = QuerySanitizedRootStatfs64(host_buf);
    if (err != 0) {
        return return_with_carry_direct(err, true);
    }
    if (!write_guest_memory_with_permissions(
            guest_buf, &host_buf, sizeof(host_buf), PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return return_with_carry_direct(1, false);
}

int guest_getfsstat(u32 guest_buf, int bufsize, int flags) {
    (void)flags;
    if (guest_buf == 0) {
        return return_with_carry_direct(1, false);
    }
    if (bufsize < 0) {
        return return_with_carry_direct(EINVAL, true);
    }
    if (static_cast<size_t>(bufsize) < sizeof(Statfs32)) {
        return return_with_carry_direct(0, false);
    }
    struct statfs host_buf = {};
    const int err = QuerySanitizedRootStatfs64(host_buf);
    if (err != 0) {
        return return_with_carry_direct(err, true);
    }
    Statfs32 guest_statfs_buf = {};
    CopyStatfs64ToLegacy32(host_buf, guest_statfs_buf);
    if (!write_guest_memory_with_permissions(
            guest_buf, &guest_statfs_buf, sizeof(guest_statfs_buf), PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return return_with_carry_direct(1, false);
}

int guest_msync(u32 guest_addr, size_t len, int flags) {
    (void)flags;
    if (!GuestAddressRangeIsValid32(guest_addr, len)) {
        return return_with_carry_direct(ENOMEM, true);
    }
    if (len == 0) {
        return return_with_carry_direct(0, false);
    }
    if ((guest_addr & DYN_PAGE_MASK) != 0) {
        return return_with_carry_direct(EINVAL, true);
    }
    return return_with_carry_direct(0, false);
}

int guest_getrusage(int who, u32 guest_rusage) {
    if (guest_rusage == 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    struct rusage host_usage = {};
    if (::getrusage(who, &host_usage) == -1) {
        return return_with_carry_direct(errno != 0 ? errno : EINVAL, true);
    }
    struct Rusage32 {
        timeval_32 ru_utime;
        timeval_32 ru_stime;
        int32_t ru_maxrss;
        int32_t ru_ixrss;
        int32_t ru_idrss;
        int32_t ru_isrss;
        int32_t ru_minflt;
        int32_t ru_majflt;
        int32_t ru_nswap;
        int32_t ru_inblock;
        int32_t ru_oublock;
        int32_t ru_msgsnd;
        int32_t ru_msgrcv;
        int32_t ru_nsignals;
        int32_t ru_nvcsw;
        int32_t ru_nivcsw;
    };
    static_assert(sizeof(Rusage32) == 72, "ARM32 struct rusage must be 72 bytes");
    Rusage32 out = {
        {static_cast<int32_t>(host_usage.ru_utime.tv_sec),
         static_cast<int32_t>(host_usage.ru_utime.tv_usec)},
        {static_cast<int32_t>(host_usage.ru_stime.tv_sec),
         static_cast<int32_t>(host_usage.ru_stime.tv_usec)},
        static_cast<int32_t>(host_usage.ru_maxrss),
        static_cast<int32_t>(host_usage.ru_ixrss),
        static_cast<int32_t>(host_usage.ru_idrss),
        static_cast<int32_t>(host_usage.ru_isrss),
        static_cast<int32_t>(host_usage.ru_minflt),
        static_cast<int32_t>(host_usage.ru_majflt),
        static_cast<int32_t>(host_usage.ru_nswap),
        static_cast<int32_t>(host_usage.ru_inblock),
        static_cast<int32_t>(host_usage.ru_oublock),
        static_cast<int32_t>(host_usage.ru_msgsnd),
        static_cast<int32_t>(host_usage.ru_msgrcv),
        static_cast<int32_t>(host_usage.ru_nsignals),
        static_cast<int32_t>(host_usage.ru_nvcsw),
        static_cast<int32_t>(host_usage.ru_nivcsw),
    };
    if (!write_guest_memory_with_permissions(
            guest_rusage, &out, sizeof(out), PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return return_with_carry_direct(0, false);
}

u32 guest_bsdthread_thread_start;
u32 guest_bsdthread_wqthread_start;
int guest_bsdthread_pthread_size;
int guest_workqueue_dispatch_offset;
bool guest_workqueue_kevent_enabled;
bool guest_workqueue_opened;
u32 guest_bsdthread_tsd_offset;

std::vector<GuestWorkqueueKevent> guestWorkqueueKevents;
std::deque<GuestWorkqueueRequest> guestWorkqueueRequests;
std::recursive_mutex guestWorkqueueMutex;
u32 guestWorkqueueEventManagerPriority;
bool guestWorkqueueUpcallActive;
bool guestWorkqueueRestoreRequested;
thread_local bool guestWorkqueueOverlayCurrent;

static_assert(sizeof(guest_kevent_qos_s) == 72,
    "iOS 10 kevent_qos_s ABI changed");

u32 GuestWorkqueueQosClass(u32 priority) {
    switch ((priority & PTHREAD_PRIORITY_QOS_CLASS_MASK) >>
            PTHREAD_PRIORITY_QOS_CLASS_SHIFT) {
        case PTHREAD_PRIORITY_CBIT_USER_INTERACTIVE:
            return GUEST_QOS_CLASS_USER_INTERACTIVE;
        case PTHREAD_PRIORITY_CBIT_USER_INITIATED:
            return GUEST_QOS_CLASS_USER_INITIATED;
        case PTHREAD_PRIORITY_CBIT_UTILITY:
            return GUEST_QOS_CLASS_UTILITY;
        case PTHREAD_PRIORITY_CBIT_BACKGROUND:
            return GUEST_QOS_CLASS_BACKGROUND;
        case PTHREAD_PRIORITY_CBIT_MAINTENANCE:
            return GUEST_QOS_CLASS_MAINTENANCE;
        case PTHREAD_PRIORITY_CBIT_DEFAULT:
        default:
            return GUEST_QOS_CLASS_DEFAULT;
    }
}

static bool GuestKeventMatches(const GuestWorkqueueKevent &registered,
                               const guest_kevent_qos_s &change) {
    if (registered.event.ident != change.ident ||
            registered.event.filter != change.filter) {
        return false;
    }
    if (((registered.event.flags | change.flags) &
            EV_UDATA_SPECIFIC) != 0) {
        return registered.event.udata == change.udata;
    }
    return true;
}

static int ApplyGuestKeventChanges(u32 changelist, int nchanges) {
    if (nchanges < 0 || nchanges > 4096 ||
            (nchanges != 0 && changelist == 0)) {
        return EINVAL;
    }
    if (nchanges == 0) {
        return 0;
    }

    std::vector<guest_kevent_qos_s> changes(
        static_cast<size_t>(nchanges));
    if (Dynarmic_mem_1read(changelist,
            changes.size() * sizeof(changes[0]),
            reinterpret_cast<char *>(changes.data())) != 0) {
        return EFAULT;
    }

    std::lock_guard<std::recursive_mutex> lock(
        guestWorkqueueMutex);
    for (const guest_kevent_qos_s &change : changes) {
        if(change.filter == EVFILT_TIMER) {
            const int error = ApplyGuestWorkqueueTimerChange(change);
            if(error) return error;
            continue;
        }
        WORKQUEUE_TRACE(
            "LC32: workqueue change ident=0x%llx filter=%d "
            "flags=0x%x qos=0x%x fflags=0x%x udata=0x%llx\n",
            change.ident, change.filter, change.flags, change.qos,
            change.fflags, change.udata);
        auto registered = std::find_if(
            guestWorkqueueKevents.begin(), guestWorkqueueKevents.end(),
            [&change](const GuestWorkqueueKevent &candidate) {
                return GuestKeventMatches(candidate, change);
            });

        if (change.filter == EVFILT_USER &&
                (change.fflags & NOTE_TRIGGER) != 0 &&
                (change.flags & EV_ADD) == 0) {
            if (registered != guestWorkqueueKevents.end()) {
                registered->triggered = true;
            }
            continue;
        }

        if ((change.flags & EV_DELETE) != 0) {
            if (registered != guestWorkqueueKevents.end()) {
                guestWorkqueueKevents.erase(registered);
            }
            continue;
        }

        if ((change.flags & EV_ADD) != 0) {
            const bool enabled = (change.flags & EV_DISABLE) == 0;
            const bool triggered = change.filter == EVFILT_USER &&
                (change.fflags & NOTE_TRIGGER) != 0;
            if (registered == guestWorkqueueKevents.end()) {
                guestWorkqueueKevents.push_back(
                    {.event = change,
                     .enabled = enabled,
                     .triggered = triggered});
            } else {
                registered->event = change;
                registered->enabled = enabled;
                registered->triggered |= triggered;
            }
            continue;
        }

        if (registered == guestWorkqueueKevents.end()) {
            continue;
        }
        registered->event = change;
        if ((change.flags & EV_DISABLE) != 0) {
            registered->enabled = false;
        } else if ((change.flags & EV_ENABLE) != 0) {
            registered->enabled = true;
        }
    }
    return 0;
}

static void PumpGuestWorkqueueAfterKeventChanges() {
    // XNU wakes an event-manager worker when a registration becomes ready,
    // without requiring a separate WQOPS_QUEUE_REQTHREADS call. In particular
    // dispatch's first timer configuration is queued behind an EVFILT_USER
    // NOTE_TRIGGER. The pump must run after all registration locks are gone.
    const GuestWorkqueuePumpResult result = PumpGuestWorkqueue();
    if(result == GuestWorkqueuePumpResult::CooperativeTransition &&
       NativeGuestThreadIsCurrent() && CurrentGuestThreadId() != 1) {
        ScheduleMainGuestWorkqueueTransition();
    }
}

int guest_bsdthread_register(u32 guest_func_thread_start, u32 guest_func_start_wqthread, int pthread_size, u32 data, int32_t datasize, off_t offset) {
    guest_bsdthread_thread_start = guest_func_thread_start;
    guest_bsdthread_wqthread_start = guest_func_start_wqthread;
    guest_bsdthread_pthread_size = pthread_size;
    guest_bsdthread_tsd_offset = 0;
    WORKQUEUE_TRACE(
        "LC32: bsdthread_register thread=0x%x workq=0x%x "
        "pthread_size=0x%x data_size=0x%x\n",
        guest_func_thread_start, guest_func_start_wqthread,
        pthread_size, datasize);
    if (data != 0 && datasize > 0) {
        guest_pthread_registration_data registration = {};
        const size_t copySize = MIN(
            static_cast<size_t>(datasize), sizeof(registration));
        if (Dynarmic_mem_1read(data, copySize,
                reinterpret_cast<char *>(&registration)) != 0) {
            return return_with_carry_direct(EINVAL, true);
        }
        if (registration.version >
                offsetof(guest_pthread_registration_data, tsd_offset) &&
                registration.tsd_offset <
                static_cast<u32>(pthread_size)) {
            guest_bsdthread_tsd_offset = registration.tsd_offset;
        }
        WORKQUEUE_TRACE(
            "LC32: bsdthread registration version=%llu "
            "dispatch_offset=0x%llx tsd_offset=0x%x\n",
            registration.version, registration.dispatch_queue_offset,
            registration.tsd_offset);
        registration.version = sizeof(registration);
        registration.main_qos = 0;
        if (Dynarmic_mem_1write(data, copySize,
                reinterpret_cast<char *>(&registration)) != 0) {
            return return_with_carry_direct(EINVAL, true);
        }
    }
    return return_with_carry(PTHREAD_FEATURE_DISPATCHFUNC |
        PTHREAD_FEATURE_FINEPRIO |
        PTHREAD_FEATURE_BSDTHREADCTL |
        PTHREAD_FEATURE_SETSELF |
        PTHREAD_FEATURE_QOS_MAINTENANCE |
        PTHREAD_FEATURE_KEVENT |
        PTHREAD_FEATURE_QOS_DEFAULT, false);
}

int guest_workq_open() {
    std::lock_guard<std::recursive_mutex> lock(
        guestWorkqueueMutex);
    if (guest_bsdthread_wqthread_start == 0) {
        return return_with_carry_direct(EINVAL, true);
    }
    guest_workqueue_opened = true;
    return return_with_carry_direct(0, false);
}

int guest_bsdthread_ctl(u32 command, u32 arg1, u32 arg2, u32 arg3) {
    switch (command) {
        case BSDTHREAD_CTL_QOS_OVERRIDE_START:
        case BSDTHREAD_CTL_QOS_OVERRIDE_END:
        case BSDTHREAD_CTL_QOS_OVERRIDE_DISPATCH:
        case BSDTHREAD_CTL_QOS_DISPATCH_ASYNC_ADD:
        case BSDTHREAD_CTL_QOS_DISPATCH_ASYNC_RESET:
            /*
             * QoS overrides affect scheduler state for another guest
             * pthread. All explicit and workqueue guest contexts share one
             * emulator host thread, so applying an override to the host
             * would leak it across every guest. Guest libpthread keeps the
             * bookkeeping needed to balance these calls; acknowledge the
             * kernel half without changing host scheduling policy.
             */
            return return_with_carry_direct(0, false);
        case BSDTHREAD_CTL_SET_SELF:
            WORKQUEUE_TRACE(
                "LC32: bsdthread_ctl SET_SELF priority=0x%x "
                "voucher=0x%x flags=0x%x\n",
                arg1, arg2, arg3);
            /*
             * QoS, current voucher, and kevent binding are kernel properties
             * of a thread. LC32's guest contexts cooperatively share one host
             * emulator thread, so forwarding SET_SELF would leak a worker's
             * state into the saved main context and into emulator-internal
             * Mach calls. Guest libpthread maintains its QoS and voucher state
             * in guest TSD, while direct-kevent delivery is already disabled
             * when an EV_DISPATCH event is selected. There is therefore no
             * host-side state to change here.
             */
            return return_with_carry_direct(0, false);
        case BSDTHREAD_CTL_QOS_OVERRIDE_RESET:
            /*
             * Dispatch uses this to clear scheduler overrides from the
             * current workqueue thread. LC32 does not model host scheduling
             * overrides, so its empty guest-side override set is already in
             * the requested state.
             */
            if (arg1 != 0 || arg2 != 0 || arg3 != 0) {
                return return_with_carry_direct(EINVAL, true);
            }
            return return_with_carry_direct(0, false);
        default:
            fprintf(stderr,
                "LC32: Unhandled bsdthread_ctl command 0x%x\n",
                command);
            return return_with_carry_direct(EINVAL, true);
    }
}

int guest_workq_kernreturn(int options, u32 item, int arg2, int arg3) {
    {
        std::lock_guard<std::recursive_mutex> lock(
            guestWorkqueueMutex);
        WORKQUEUE_TRACE(
            "LC32: workq_kernreturn op=0x%x item=0x%x arg2=%d "
            "arg3=0x%x active=%d\n",
            options, item, arg2, arg3,
            guestWorkqueueUpcallActive);
    }
    switch (options) {
        case WQOPS_QUEUE_NEWSPISUPP:
            /*
             * libpthread uses this as the dispatch/kevent capability
             * handshake. arg2 is the dispatch queue serial-number offset and
             * bit zero of arg3 requests direct kevent delivery.
             */
            {
                std::lock_guard<std::recursive_mutex> lock(
                    guestWorkqueueMutex);
                guest_workqueue_dispatch_offset = arg2;
                guest_workqueue_kevent_enabled = (arg3 & 1) != 0;
            }
            return return_with_carry_direct(0, false);
        case WQOPS_SET_EVENT_MANAGER_PRIORITY:
            {
                std::lock_guard<std::recursive_mutex> lock(
                    guestWorkqueueMutex);
                guestWorkqueueEventManagerPriority =
                    static_cast<u32>(arg2);
            }
            return return_with_carry_direct(0, false);
        case WQOPS_QUEUE_REQTHREADS: {
            {
                std::lock_guard<std::recursive_mutex> lock(
                    guestWorkqueueMutex);
                if (!guest_workqueue_opened ||
                        arg2 <= 0 || arg2 > 4096) {
                    return return_with_carry_direct(EINVAL, true);
                }
                guestWorkqueueRequests.push_back(
                    {.remaining = arg2,
                     .priority = static_cast<u32>(arg3)});
            }
            /*
             * XNU may start the requested worker before this syscall returns.
             * Start native workers or prepare the cooperative overlay now so
             * dispatch_async does not depend on a later mach_msg receive.
             */
            const GuestWorkqueuePumpResult pumpResult =
                PumpGuestWorkqueue();
            if (pumpResult ==
                    GuestWorkqueuePumpResult::CooperativeTransition &&
                    NativeGuestThreadIsCurrent() &&
                    CurrentGuestThreadId() != 1) {
                /*
                 * Workqueue overlays run on the main JIT. A request can be
                 * made by any native guest pthread, so wake the main runner
                 * and let it install the prepared upcall at a safe boundary.
                 */
                ScheduleMainGuestWorkqueueTransition();
            }
            return return_with_carry_direct(0, false);
        }
        case WQOPS_QUEUE_REQTHREADS2:
            /*
             * The iOS 10 userspace library does not issue this operation, and
             * its request-array ABI is distinct from QUEUE_REQTHREADS.
             */
            return return_with_carry_direct(ENOTSUP, true);
        case WQOPS_THREAD_KEVENT_RETURN: {
            const int error =
                ApplyGuestKeventChanges(item, arg2);
            if(!error) PumpGuestWorkqueueAfterKeventChanges();
            return return_with_carry_direct(error, error != 0);
        }
        case WQOPS_THREAD_RETURN:
            return return_with_carry_direct(0, false);
        default:
            return return_with_carry_direct(EINVAL, true);
    }
}

int guest_kevent64(int kqueueDescriptor, u32 guestChanges,
        int changeCount, u32 guestEvents, int eventCount,
        unsigned int flags, u32 guestTimeout) {
    static_assert(sizeof(struct kevent64_s) == 48,
        "unexpected Darwin kevent64_s layout");

    changeCount = std::max(changeCount, 0);
    eventCount = std::max(eventCount, 0);
    constexpr int MaximumStagedKevents = 4096;
    if (changeCount > MaximumStagedKevents ||
            eventCount > MaximumStagedKevents) {
        return return_with_carry_direct(EINVAL, true);
    }

    std::vector<struct kevent64_s> changeStorage;
    std::vector<struct kevent64_s> eventStorage;
    try {
        changeStorage.resize(static_cast<size_t>(changeCount));
        eventStorage.resize(static_cast<size_t>(eventCount));
    } catch (const std::exception &) {
        return return_with_carry_direct(ENOMEM, true);
    }

    if (changeCount != 0 && (guestChanges == 0 ||
            !read_guest_memory_with_permissions(
                guestChanges, changeStorage.data(),
                changeStorage.size() * sizeof(struct kevent64_s),
                PROT_READ))) {
        return return_with_carry_direct(EFAULT, true);
    }

    struct timespec hostTimeout = {};
    const struct timespec *hostTimeoutPointer = nullptr;
    if (guestTimeout != 0) {
        timespec_32 guestTimespec = {};
        if (!read_guest_memory_with_permissions(
                guestTimeout, &guestTimespec,
                sizeof(guestTimespec), PROT_READ)) {
            return return_with_carry_direct(EFAULT, true);
        }
        if (guestTimespec.tv_sec < 0 || guestTimespec.tv_nsec < 0 ||
                guestTimespec.tv_nsec >= 1000000000) {
            return return_with_carry_direct(EINVAL, true);
        }
        hostTimeout.tv_sec = guestTimespec.tv_sec;
        hostTimeout.tv_nsec = guestTimespec.tv_nsec;
        hostTimeoutPointer = &hostTimeout;
    }

    const bool potentiallyBlocking =
        eventCount > 0 &&
        (flags & KEVENT_FLAG_IMMEDIATE) == 0 &&
        (hostTimeoutPointer == nullptr || hostTimeout.tv_sec != 0 ||
         hostTimeout.tv_nsec != 0);

    const auto invokeHost = [&](const struct timespec *timeout,
                                unsigned int callFlags,
                                bool includeChanges = true) -> int {
        errno = 0;
        const int rv = ::kevent64(
            kqueueDescriptor,
            includeChanges && changeCount != 0 ? changeStorage.data() : nullptr,
            includeChanges ? changeCount : 0,
            eventCount != 0 ? eventStorage.data() : nullptr,
            eventCount,
            callFlags,
            timeout);
        if (rv < 0) {
            return return_with_carry_direct(errno != 0 ? errno : EIO, true);
        }
        return return_with_carry_direct(rv, false);
    };

    const auto invokeBlockingHost = [&](bool includeChanges = true) -> int {
        const bool workqueueMayBlock = NativeGuestWorkqueueIsCurrent();
        if (workqueueMayBlock) {
            NativeGuestWorkqueueHostBlockEnter();
        }
        const int hostResult = debugger_aware_host_wait(
            [&] {
                return invokeHost(hostTimeoutPointer, flags, includeChanges);
            },
            return_with_carry_direct(EINTR, true));
        if (workqueueMayBlock) {
            NativeGuestWorkqueueHostBlockExit();
        }
        return hostResult;
    };

    int result = 0;
    if (potentiallyBlocking && GuestThreadCanYieldBeforeBlocking()) {
        const struct timespec immediate = {};
        result = invokeHost(&immediate, flags | KEVENT_FLAG_IMMEDIATE, true);
        if (!threadHandle.cpsr->hasCarry() && result == 0) {
            if (GuestThreadYieldBeforeBlocking()) {
                return return_with_carry_direct(EINTR, true);
            }
            result = invokeBlockingHost(false);
        }
    } else if (potentiallyBlocking) {
        result = invokeBlockingHost(true);
    } else {
        result = invokeHost(hostTimeoutPointer, flags, true);
    }

    if (threadHandle.cpsr->hasCarry() || result <= 0) {
        return result;
    }
    if (result > eventCount || guestEvents == 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (!write_guest_memory_with_permissions(
            guestEvents, eventStorage.data(),
            static_cast<size_t>(result) * sizeof(struct kevent64_s),
            PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return result;
}

int guest_kevent_qos(int kq, u32 changelist, int nchanges,
        u32 eventlist, int nevents, u32 data_out, u32 data_available,
        unsigned int flags) {
    WORKQUEUE_TRACE(
        "LC32: kevent_qos kq=%d changes=%d events=%d flags=0x%x\n",
        kq, nchanges, nevents, flags);
    /*
     * This is the registration half of direct-kevent workqueue support.
     * libdispatch asks the default workqueue kqueue (-1) to install changes
     * and optionally return change errors. Ready registrations themselves
     * schedule an event-manager worker after the changes have been applied.
     */
    {
        std::lock_guard<std::recursive_mutex> lock(guestWorkqueueMutex);
        if (kq != -1 || !guest_workqueue_opened ||
            !guest_workqueue_kevent_enabled ||
            (flags & KEVENT_FLAG_WORKQ) == 0) {
            return return_with_carry_direct(ENOTSUP, true);
        }
    }
    if (eventlist != 0 && nevents > 0 &&
            (flags & KEVENT_FLAG_ERROR_EVENTS) == 0) {
        return return_with_carry_direct(ENOTSUP, true);
    }
    const int error = ApplyGuestKeventChanges(changelist, nchanges);
    if(!error) PumpGuestWorkqueueAfterKeventChanges();
    return return_with_carry_direct(error, error != 0);
}

int guest_sandbox_ms(u32 guest_policyname, int call, u32 guest_arg) {
    char host_policyname[PATH_MAX];
    const int policyError =
        LC32CopyGuestCString(guest_policyname, host_policyname);
    if(policyError) return return_with_carry_direct(policyError, true);
    LC32_DEBUG_PRINTF("sandbox(%s, %d)\n", host_policyname, call);
    if(strcmp(host_policyname, "Sandbox") == 0 && call == 4) {
        /*
         * iOS 10 sandbox_container_path_for_pid uses three 64-bit argument
         * slots even on ARM32. libsystem_containermanager immediately uses
         * this output to replace HOME/CFFIXED_USER_HOME and derive TMPDIR.
         * Reporting success without filling it copied uninitialized guest
         * stack bytes into those environment variables.
         */
        struct GuestSandboxContainerPathArguments {
            u64 pid;
            u64 buffer;
            u64 capacity;
        } arguments = {};
        static_assert(sizeof(arguments) == 24);
        if(!read_guest_memory_with_permissions(
                guest_arg, &arguments, sizeof(arguments), PROT_READ)) {
            return return_with_carry_direct(EFAULT, true);
        }
        if(arguments.pid != 0 &&
                arguments.pid != static_cast<u64>(getpid())) {
            return return_with_carry_direct(ENOTSUP, true);
        }
        if(arguments.buffer == 0 || arguments.buffer > UINT32_MAX) {
            return return_with_carry_direct(EFAULT, true);
        }
        const char *home = getenv("LC32_GUEST_HOME");
        const std::string guestHome = home ? home : "";
        if(guestHome.empty() || guestHome[0] != '/') {
            return return_with_carry_direct(ENOTSUP, true);
        }
        const size_t required = guestHome.size() + 1;
        if(arguments.capacity < required) {
            return return_with_carry_direct(ENAMETOOLONG, true);
        }
        if(!write_guest_memory_with_permissions(
                arguments.buffer, guestHome.c_str(), required,
                PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
        return return_with_carry_direct(0, false);
    }
    // TODO: translate the remaining sandbox operations and their outputs.
    return return_with_carry_direct(0, false);
}

int guest_getentropy(u32 guest_buffer, u32 length) {
    char *host_buffer = (char *)malloc(length);
    int result = syscallRetCarry(SYS_getentropy, (void *)host_buffer, length, 0,0,0,0,0);
    Dynarmic_mem_1write(guest_buffer, length, host_buffer);
    free(host_buffer);
    return result;
}

int guest_bind(int socket, u32 guest_address, socklen_t address_len) {
    if (guest_address == 0) {
        return return_with_carry_direct(EDESTADDRREQ, true);
    }
    if (address_len > SOCK_MAXADDRLEN) {
        return return_with_carry_direct(ENAMETOOLONG, true);
    }
    if (address_len < sizeof(__sockaddr_header)) {
        return return_with_carry_direct(EINVAL, true);
    }

    std::array<char, SOCK_MAXADDRLEN> host_address = {};
    if (Dynarmic_mem_1read(
            guest_address, address_len, host_address.data()) != 0) {
        return return_with_carry_direct(EFAULT, true);
    }

    constexpr size_t pathOffset = offsetof(sockaddr_un, sun_path);
    if (reinterpret_cast<const sockaddr *>(
                host_address.data())->sa_family == AF_UNIX &&
            address_len > pathOffset &&
            host_address[pathOffset] != '\0') {
        /*
         * Unix-domain socket names participate in the same guest mount
         * namespace as open/unlink.  SOCK_MAXADDRLEN is deliberately used
         * instead of sizeof(sockaddr_un): Darwin accepts paths longer than
         * the public 104-byte sun_path member when the supplied buffer and
         * length contain them.
         */
        std::array<char, SOCK_MAXADDRLEN - pathOffset + 1> guest_path = {};
        memcpy(
            guest_path.data(), host_address.data() + pathOffset,
            address_len - pathOffset);

        char host_path[PATH_MAX];
        errno = 0;
        if(!sharedHandle.fs->pathGuestToHost(
                guest_path.data(), host_path)) {
            return return_with_carry_direct(
                errno != 0 ? errno : EINVAL, true);
        }
        const size_t host_path_len = strlen(host_path);
        if (host_path_len > SOCK_MAXADDRLEN - pathOffset) {
            return return_with_carry_direct(ENAMETOOLONG, true);
        }

        memcpy(
            host_address.data() + pathOffset,
            host_path, host_path_len);
        address_len = static_cast<socklen_t>(
            pathOffset + host_path_len);
        host_address[0] = static_cast<char>(address_len);
    }

    return syscallRetCarry(
        SYS_bind, socket,
        reinterpret_cast<const sockaddr *>(host_address.data()),
        address_len, 0, 0, 0, 0);
}

int guest_setsockopt(int socket, int level, int option,
        u32 guest_value, socklen_t value_len) {
    if (guest_value == 0 && value_len != 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    /*
     * XNU's mbuf-backed socket-option path is limited to one cluster. Keep
     * the guest from making the bridge allocate an arbitrary 32-bit length
     * before the host kernel gets a chance to reject it.
     */
    if (value_len > MCLBYTES) {
        return return_with_carry_direct(EINVAL, true);
    }

    char *value_storage = nullptr;
    const void *host_value = nullptr;
    socklen_t host_value_len = value_len;

    if (value_len != 0) {
        value_storage = static_cast<char *>(malloc(value_len));
        if (value_storage == nullptr) {
            return return_with_carry_direct(ENOMEM, true);
        }
        if (Dynarmic_mem_1read(
                guest_value, value_len, value_storage) != 0) {
            free(value_storage);
            return return_with_carry_direct(EFAULT, true);
        }
        host_value = value_storage;
    }

    struct guest_timeval32 {
        int32_t tv_sec;
        int32_t tv_usec;
    };
    struct timeval host_timeval = {};
    if (level == SOL_SOCKET &&
            (option == SO_SNDTIMEO || option == SO_RCVTIMEO) &&
            value_len >= sizeof(guest_timeval32)) {
        /* XNU accepts a larger buffer but consumes one user32_timeval. */
        const auto *guest_timeval =
            reinterpret_cast<const guest_timeval32 *>(
                value_storage);
        host_timeval.tv_sec = guest_timeval->tv_sec;
        host_timeval.tv_usec = guest_timeval->tv_usec;
        host_value = &host_timeval;
        host_value_len = sizeof(host_timeval);
    }

    const int result = syscallRetCarry(
        SYS_setsockopt, socket, level, option,
        host_value, host_value_len, 0, 0);
    free(value_storage);
    return result;
}

int guest_getsockopt(int socket, int level, int option,
        u32 guest_value, u32 guest_value_len) {
    u32 requested_len = 0;
    if (guest_value != 0) {
        /* XNU skips this copyin entirely when val is NULL. */
        if (guest_value_len == 0 || Dynarmic_mem_1read(
                guest_value_len, sizeof(requested_len),
                reinterpret_cast<char *>(&requested_len)) != 0) {
            return return_with_carry_direct(EFAULT, true);
        }
    }

    const bool is_timeval = level == SOL_SOCKET &&
        (option == SO_SNDTIMEO || option == SO_RCVTIMEO);
    struct timeval host_timeval = {};
    std::vector<char> host_storage;
    void *host_value = nullptr;
    socklen_t host_value_len = 0;

    if (guest_value != 0) {
        if (is_timeval) {
            /*
             * The host kernel sees this process as 64-bit and therefore
             * returns two 64-bit timeval fields. Ask it for the complete
             * host value, then apply the guest's 8-byte truncation below.
             */
            host_value = &host_timeval;
            host_value_len = sizeof(host_timeval);
        } else {
            /*
             * Socket-option results are mbuf-backed. Cap the intermediate
             * host buffer while retaining getsockopt's normal behavior for
             * callers that advertise an unnecessarily large capacity.
             */
            const size_t host_capacity = std::min(
                static_cast<size_t>(requested_len),
                static_cast<size_t>(MCLBYTES));
            host_storage.resize(std::max<size_t>(host_capacity, 1));
            host_value = host_storage.data();
            host_value_len = static_cast<socklen_t>(host_capacity);
        }
    }

    const int result = syscallRetCarry(
        SYS_getsockopt, socket, level, option,
        host_value, &host_value_len, 0, 0);
    if (threadHandle.cpsr->hasCarry()) {
        return result;
    }

    u32 returned_len = 0;
    if (guest_value != 0 && is_timeval) {
        timeval_32 guest_timeval = {
            .tv_sec = static_cast<int32_t>(host_timeval.tv_sec),
            .tv_usec = static_cast<int32_t>(host_timeval.tv_usec),
        };
        returned_len = static_cast<u32>(std::min(
            static_cast<size_t>(requested_len),
            sizeof(guest_timeval)));
        if (returned_len != 0 && Dynarmic_mem_1write(
                guest_value, returned_len,
                reinterpret_cast<char *>(&guest_timeval)) != 0) {
            return return_with_carry_direct(EFAULT, true);
        }
    } else if (guest_value != 0) {
        returned_len = static_cast<u32>(std::min({
            static_cast<size_t>(requested_len),
            static_cast<size_t>(host_value_len),
            host_storage.size()}));
        if (returned_len != 0 && Dynarmic_mem_1write(
                guest_value, returned_len,
                host_storage.data()) != 0) {
            return return_with_carry_direct(EFAULT, true);
        }
    }

    if (Dynarmic_mem_1write(
            guest_value_len, sizeof(returned_len),
            reinterpret_cast<char *>(&returned_len)) != 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    return return_with_carry_direct(0, false);
}

static int ReadGuestSocketAddressLength(
        u32 guest_address_len, u32 *requested_len) {
    if (guest_address_len == 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (!read_guest_memory_with_permissions(
            guest_address_len, requested_len,
            sizeof(*requested_len), PROT_READ)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return 0;
}

static int CopyOutGuestSocketAddress(
        u32 guest_address, u32 guest_address_len,
        u32 requested_len,
        const std::array<char, SOCK_MAXADDRLEN> &host_address,
        socklen_t host_address_len) {
    std::array<char, SOCK_MAXADDRLEN> guest_address_storage =
        host_address;
    u32 returned_len = host_address_len;
    size_t stored_len = std::min(
        static_cast<size_t>(host_address_len),
        host_address.size());

    constexpr size_t path_offset =
        offsetof(sockaddr_un, sun_path);
    if (host_address_len <= host_address.size() &&
            stored_len >= sizeof(__sockaddr_header) &&
            reinterpret_cast<const sockaddr *>(
                host_address.data())->sa_family == AF_UNIX &&
            stored_len > path_offset &&
            host_address[path_offset] == '/') {
        std::array<char,
            SOCK_MAXADDRLEN - path_offset + 1> host_path = {};
        memcpy(host_path.data(),
            host_address.data() + path_offset,
            stored_len - path_offset);

        char guest_path[PATH_MAX] = {};
        errno = 0;
        if (!sharedHandle.fs->pathHostToGuest(
                host_path.data(), guest_path)) {
            return return_with_carry_direct(
                errno != 0 ? errno : EINVAL, true);
        }
        const size_t guest_path_len = strlen(guest_path);
        if (guest_path_len >
                SOCK_MAXADDRLEN - path_offset) {
            return return_with_carry_direct(
                ENAMETOOLONG, true);
        }

        guest_address_storage.fill(0);
        memcpy(guest_address_storage.data(),
            host_address.data(), path_offset);
        memcpy(guest_address_storage.data() + path_offset,
            guest_path, guest_path_len);
        returned_len = static_cast<u32>(
            path_offset + guest_path_len);
        stored_len = returned_len;
        guest_address_storage[0] =
            static_cast<char>(returned_len);
    }

    const size_t copy_len = std::min(
        static_cast<size_t>(requested_len), stored_len);
    if (copy_len != 0 &&
            (guest_address == 0 ||
             !write_guest_memory_with_permissions(
                 guest_address, guest_address_storage.data(),
                 copy_len, PROT_WRITE))) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (!write_guest_memory_with_permissions(
            guest_address_len, &returned_len,
            sizeof(returned_len), PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return return_with_carry_direct(0, false);
}

static int GuestSocketName(int syscall_number, int socket,
        u32 guest_address, u32 guest_address_len) {
    u32 requested_len = 0;
    const int preparation_error = ReadGuestSocketAddressLength(
        guest_address_len, &requested_len);
    if (preparation_error != 0) {
        return preparation_error;
    }

    std::array<char, SOCK_MAXADDRLEN> host_address = {};
    socklen_t host_address_len = host_address.size();
    const int result = syscallRetCarry(
        syscall_number, socket,
        reinterpret_cast<sockaddr *>(host_address.data()),
        &host_address_len, 0, 0, 0, 0);
    if (threadHandle.cpsr->hasCarry()) {
        return result;
    }
    return CopyOutGuestSocketAddress(
        guest_address, guest_address_len, requested_len,
        host_address, host_address_len);
}

int guest_getsockname(int socket, u32 guest_address,
        u32 guest_address_len) {
    return GuestSocketName(
        SYS_getsockname, socket,
        guest_address, guest_address_len);
}

int guest_getpeername(int socket, u32 guest_address,
        u32 guest_address_len) {
    return GuestSocketName(
        SYS_getpeername, socket,
        guest_address, guest_address_len);
}

int guest_accept(int syscall_number, int socket,
        u32 guest_address, u32 guest_address_len) {
    const bool wants_address = guest_address != 0;
    u32 requested_len = 0;
    if (wants_address) {
        const int preparation_error = ReadGuestSocketAddressLength(
            guest_address_len, &requested_len);
        if (preparation_error != 0) {
            return preparation_error;
        }
    }

    std::array<char, SOCK_MAXADDRLEN> host_address = {};
    socklen_t host_address_len = host_address.size();
    if (GuestThreadCanYieldBeforeBlocking()) {
        const int socket_flags = ::fcntl(socket, F_GETFL);
        if (socket_flags >= 0 && (socket_flags & O_NONBLOCK) == 0) {
            pollfd readiness = {
                .fd = socket,
                .events = POLLIN,
                .revents = 0,
            };
            if (::poll(&readiness, 1, 0) == 0 &&
                    GuestThreadYieldBeforeBlocking()) {
                return return_with_carry_direct(EINTR, true);
            }
        }
    }
    const bool workqueue_may_block =
        NativeGuestWorkqueueIsCurrent();
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockEnter();
    }
    int accepted;
    {
        GuestVmEpochParkGuard parkGuard;
        accepted = debugger_aware_host_wait(
            [&] {
                return syscallRetCarry(
                    NativeGuestThreadsEnabled()
                        ? SYS_accept : syscall_number,
                    socket,
                    wants_address
                        ? reinterpret_cast<sockaddr *>(
                            host_address.data())
                        : nullptr,
                    wants_address ? &host_address_len : nullptr,
                    0, 0, 0, 0);
            },
            return_with_carry_direct(EINTR, true));
    }
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockExit();
    }
    if (threadHandle.cpsr->hasCarry()) {
        return accepted;
    }

    if (wants_address) {
        const int copyout_result = CopyOutGuestSocketAddress(
            guest_address, guest_address_len, requested_len,
            host_address, host_address_len);
        if (copyout_result != 0) {
            (void)::close(accepted);
            return copyout_result;
        }
    }
    return return_with_carry_direct(accepted, false);
}

ssize_t guest_recvfrom(int syscall_number, int socket,
        u32 guest_buffer, size_t length, int flags,
        u32 guest_from, u32 guest_from_len) {
    u32 requested_from_len = 0;
    if (guest_from_len != 0 &&
            Dynarmic_mem_1read(
                guest_from_len, sizeof(requested_from_len),
                reinterpret_cast<char *>(
                    &requested_from_len)) != 0) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EFAULT, true));
    }
    if (length > static_cast<size_t>(INT32_MAX)) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EINVAL, true));
    }

    char *host_buffer = nullptr;
    if (length != 0) {
        host_buffer = static_cast<char *>(malloc(length));
        if (host_buffer == nullptr) {
            return static_cast<ssize_t>(
                return_with_carry_direct(ENOMEM, true));
        }
    }

    std::array<char, SOCK_MAXADDRLEN> host_from = {};
    const size_t host_from_capacity = host_from.size();
    socklen_t host_from_len = host_from.size();

    const auto receive = [&](int receive_flags) -> ssize_t {
        const auto wait_call = [&] {
            return debugger_aware_host_wait(
                [&] {
                    return static_cast<ssize_t>(
                        syscallRetCarry(
                            syscall_number, socket, host_buffer,
                            length, receive_flags,
                            reinterpret_cast<sockaddr *>(
                                host_from.data()),
                            &host_from_len,
                            0));
                },
                static_cast<ssize_t>(
                    return_with_carry_direct(EINTR, true)));
        };
        if ((receive_flags & MSG_DONTWAIT) == 0) {
            GuestVmEpochParkGuard parkGuard;
            return wait_call();
        }
        return wait_call();
    };

    bool can_probe_without_blocking =
        (flags & MSG_DONTWAIT) == 0 &&
        GuestThreadCanYieldBeforeBlocking();
    if (can_probe_without_blocking) {
        const int socket_flags = ::fcntl(
            socket, F_GETFL);
        if (socket_flags >= 0 &&
                (socket_flags & O_NONBLOCK) != 0) {
            can_probe_without_blocking = false;
        }
    }
    if (can_probe_without_blocking) {
        int socket_type = 0;
        socklen_t socket_type_len = sizeof(socket_type);
        can_probe_without_blocking =
            ::getsockopt(socket, SOL_SOCKET, SO_TYPE,
                &socket_type, &socket_type_len) == 0 &&
            socket_type == SOCK_DGRAM;
    }

    ssize_t result;
    if (can_probe_without_blocking) {
        result = receive(flags | MSG_DONTWAIT);
        if (threadHandle.cpsr->hasCarry() &&
                (result == EAGAIN || result == EWOULDBLOCK)) {
            if (GuestThreadYieldBeforeBlocking()) {
                free(host_buffer);
                return static_cast<ssize_t>(
                    return_with_carry_direct(EINTR, true));
            }
            host_from_len = static_cast<socklen_t>(
                host_from_capacity);
            result = receive(flags);
        }
    } else {
        result = receive(flags);
    }
    if (threadHandle.cpsr->hasCarry()) {
        free(host_buffer);
        return result;
    }

    if (result > 0 &&
            (guest_buffer == 0 ||
             Dynarmic_mem_1write(
                guest_buffer,
                std::min(
                    static_cast<size_t>(result), length),
                host_buffer) != 0)) {
        free(host_buffer);
        return static_cast<ssize_t>(
            return_with_carry_direct(EFAULT, true));
    }
    free(host_buffer);

    /*
     * XNU only copies out the source address and its actual, untruncated
     * length when both the source buffer and length pointer are present.
     */
    if (guest_from == 0 || guest_from_len == 0) {
        return return_with_carry_direct(
            static_cast<int>(result), false);
    }

    std::array<char, SOCK_MAXADDRLEN> guest_from_storage =
        host_from;
    u32 returned_from_len = requested_from_len != 0
        ? host_from_len
        : 0;
    size_t stored_from_len = std::min(
        static_cast<size_t>(host_from_len),
        host_from_capacity);

    constexpr size_t path_offset =
        offsetof(sockaddr_un, sun_path);
    if (requested_from_len != 0 &&
            host_from_len <= host_from_capacity &&
            stored_from_len >= sizeof(__sockaddr_header) &&
            reinterpret_cast<const sockaddr *>(
                host_from.data())->sa_family == AF_UNIX &&
            stored_from_len > path_offset &&
            host_from[path_offset] == '/') {
        std::array<char,
            SOCK_MAXADDRLEN - path_offset + 1> host_path = {};
        memcpy(host_path.data(),
            host_from.data() + path_offset,
            stored_from_len - path_offset);

        char guest_path[PATH_MAX] = {};
        sharedHandle.fs->pathHostToGuest(
            host_path.data(), guest_path);
        const size_t guest_path_len = strlen(guest_path);
        if (guest_path_len >
                SOCK_MAXADDRLEN - path_offset) {
            return static_cast<ssize_t>(
                return_with_carry_direct(
                    ENAMETOOLONG, true));
        }

        guest_from_storage.fill(0);
        memcpy(guest_from_storage.data(),
            host_from.data(), path_offset);
        memcpy(guest_from_storage.data() + path_offset,
            guest_path, guest_path_len);
        returned_from_len = static_cast<u32>(
            path_offset + guest_path_len);
        stored_from_len = returned_from_len;
        guest_from_storage[0] =
            static_cast<char>(returned_from_len);
    }

    const size_t copy_from_len = std::min(
        static_cast<size_t>(requested_from_len),
        stored_from_len);
    if (copy_from_len != 0 &&
            Dynarmic_mem_1write(
                guest_from, copy_from_len,
                guest_from_storage.data()) != 0) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EFAULT, true));
    }
    if (Dynarmic_mem_1write(
            guest_from_len, sizeof(returned_from_len),
            reinterpret_cast<char *>(
                &returned_from_len)) != 0) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EFAULT, true));
    }
    return return_with_carry_direct(
        static_cast<int>(result), false);
}

static bool LC32OfflineModeEnabled() {
    static const bool enabled = []() {
        const char *value = getenv("LC32_OFFLINE_MODE");
        return value != nullptr && value[0] != '\0' &&
            strcmp(value, "0") != 0;
    }();
    return enabled;
}

static int CheckOfflineDestination(
        const void *addrBytes, socklen_t addrLen) {
    if (!LC32OfflineModeEnabled() || addrBytes == nullptr ||
            addrLen < sizeof(__sockaddr_header)) {
        return 0;
    }
    const sa_family_t family =
        reinterpret_cast<const sockaddr *>(addrBytes)->sa_family;
    if (family == AF_INET) {
        if (addrLen < sizeof(sockaddr_in)) {
            return EINVAL;
        }
        sockaddr_in sin = {};
        memcpy(&sin, addrBytes, sizeof(sin));
        const auto *octets =
            reinterpret_cast<const uint8_t *>(&sin.sin_addr.s_addr);
        if (octets[0] != 127) {
            return ENETUNREACH;
        }
    } else if (family == AF_INET6) {
        if (addrLen < sizeof(sockaddr_in6)) {
            return EINVAL;
        }
        sockaddr_in6 sin6 = {};
        memcpy(&sin6, addrBytes, sizeof(sin6));
        if (!IN6_IS_ADDR_LOOPBACK(&sin6.sin6_addr)) {
            return ENETUNREACH;
        }
    }
    return 0;
}

int guest_connect(int NR, int socket, u32 guest_address,
        socklen_t address_len) {
    // See https://developer.apple.com/forums/thread/756756?answerId=790507022#790507022
    // sockaddr_un.sun_path has an artificial limit is 104 bytes, however it allows up to 253 bytes
    if (address_len > SOCK_MAXADDRLEN) {
        return return_with_carry_direct(ENAMETOOLONG, true);
    }
    if (address_len < sizeof(__sockaddr_header)) {
        return return_with_carry_direct(EINVAL, true);
    }
    std::array<char, SOCK_MAXADDRLEN> host_address = {};
    if (guest_address == 0 ||
            Dynarmic_mem_1read(
                guest_address, address_len,
                host_address.data()) != 0) {
        return return_with_carry_direct(EFAULT, true);
    }

    const sa_family_t family =
        reinterpret_cast<const sockaddr *>(
            host_address.data())->sa_family;
    if (const int offlineError = CheckOfflineDestination(
            host_address.data(), address_len)) {
        return return_with_carry_direct(offlineError, true);
    }

    constexpr size_t path_offset =
        offsetof(sockaddr_un, sun_path);
    if (address_len > path_offset &&
            family == AF_UNIX &&
            host_address[path_offset] != '\0') {
        std::array<char,
            SOCK_MAXADDRLEN - path_offset + 1> guest_path = {};
        memcpy(guest_path.data(),
            host_address.data() + path_offset,
            address_len - path_offset);

        char host_path[PATH_MAX] = {};
        errno = 0;
        if(!sharedHandle.fs->pathGuestToHost(
                guest_path.data(), host_path)) {
            return return_with_carry_direct(
                errno != 0 ? errno : EINVAL, true);
        }
        const size_t host_path_len = strlen(host_path);
        if (host_path_len > SOCK_MAXADDRLEN - path_offset) {
            return return_with_carry_direct(ENAMETOOLONG, true);
        }
        memset(host_address.data() + path_offset, 0,
            host_address.size() - path_offset);
        memcpy(host_address.data() + path_offset,
            host_path, host_path_len);
        address_len = static_cast<socklen_t>(
            path_offset + host_path_len);
        host_address[0] = static_cast<char>(address_len);
    }

    const bool workqueue_may_block =
        NativeGuestWorkqueueIsCurrent();
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockEnter();
    }
    int result;
    {
        GuestVmEpochParkGuard parkGuard;
        result = debugger_aware_host_wait(
            [&] {
                return syscallRetCarry(
                    NativeGuestThreadsEnabled()
                        ? SYS_connect : NR,
                    socket,
                    reinterpret_cast<const sockaddr *>(
                        host_address.data()),
                    address_len, 0, 0, 0, 0);
            },
            return_with_carry_direct(EINTR, true));
    }
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockExit();
    }
    return result;
}

int guest_socketpair(int domain, int type, int protocol,
        u32 guest_sockets) {
    int host_sockets[2] = {-1, -1};
    const int result = syscallRetCarry(
        SYS_socketpair, domain, type, protocol,
        host_sockets, 0, 0, 0);
    if (threadHandle.cpsr->hasCarry()) {
        return result;
    }

    if (guest_sockets == 0 ||
            !write_guest_memory_with_permissions(
                guest_sockets, host_sockets,
                sizeof(host_sockets), PROT_WRITE)) {
        (void)close(host_sockets[0]);
        (void)close(host_sockets[1]);
        return return_with_carry_direct(EFAULT, true);
    }
    return result;
}

int guest_gettimeofday(u32 guest_tp, u32 guest_tzp) {
    // tzp is always null since it's no longer used
    //assert(!guest_tzp);
    struct timeval host_tp;
    int result = syscallRetCarry(SYS_gettimeofday, &host_tp, NULL, 0,0,0,0,0);
    if (result == 0 && guest_tp != 0) {
        const int64_t dateOffset = LC32FakeDateOffsetSeconds();
        const int64_t adjustedSec =
            static_cast<int64_t>(host_tp.tv_sec) + dateOffset;
        // time_t/suseconds_t are 64-bit in the arm64 host ABI but 32-bit in
        // this armv7 guest ABI.  Copying sizeof(host_tp) would overwrite the
        // eight bytes following the guest timeval.
        timeval_32 guest_tp_value = {
            .tv_sec = static_cast<int32_t>(adjustedSec),
            .tv_usec = static_cast<int32_t>(host_tp.tv_usec),
        };
        Dynarmic_mem_1write(
            guest_tp, sizeof(guest_tp_value),
            reinterpret_cast<char *>(&guest_tp_value));
    }
    return result;
}

int guest_rename(u32 guest_old, u32 guest_new) {
    char host_old[PATH_MAX], host_new[PATH_MAX];
    int path_error = LC32GuestPathToHost(guest_old, host_old);
    if(path_error == 0) {
        path_error = LC32GuestPathToHost(guest_new, host_new);
    }
    if(path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    return syscallRetCarry(SYS_rename, host_old, host_new, 0,0,0,0,0);
}

ssize_t guest_sendto(int NR, int socket, u32 guest_buffer,
        size_t length, int flags, u32 guest_dest_addr,
        socklen_t dest_len) {
    if (length > static_cast<size_t>(INT32_MAX)) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EINVAL, true));
    }
    std::vector<char> host_buffer;
    try {
        host_buffer.resize(length);
    } catch (const std::exception &) {
        return static_cast<ssize_t>(
            return_with_carry_direct(ENOMEM, true));
    }
    if (length != 0 &&
            (guest_buffer == 0 ||
             Dynarmic_mem_1read(
                 guest_buffer, length,
                 host_buffer.data()) != 0)) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EFAULT, true));
    }

    std::array<char, SOCK_MAXADDRLEN> host_dest = {};
    const sockaddr *host_dest_pointer = nullptr;
    if (guest_dest_addr != 0) {
        if (dest_len > SOCK_MAXADDRLEN) {
            return static_cast<ssize_t>(
                return_with_carry_direct(
                    ENAMETOOLONG, true));
        }
        if (dest_len < sizeof(__sockaddr_header)) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EINVAL, true));
        }
        if (Dynarmic_mem_1read(
                guest_dest_addr, dest_len,
                host_dest.data()) != 0) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EFAULT, true));
        }
        if (const int offlineError = CheckOfflineDestination(
                host_dest.data(), dest_len)) {
            return static_cast<ssize_t>(
                return_with_carry_direct(offlineError, true));
        }
        host_dest_pointer = reinterpret_cast<const sockaddr *>(
            host_dest.data());

        constexpr size_t path_offset =
            offsetof(sockaddr_un, sun_path);
        if (dest_len > path_offset &&
                host_dest_pointer->sa_family == AF_UNIX &&
                host_dest[path_offset] != '\0') {
            std::array<char,
                SOCK_MAXADDRLEN - path_offset + 1> guest_path = {};
            memcpy(guest_path.data(),
                host_dest.data() + path_offset,
                dest_len - path_offset);

            char host_path[PATH_MAX] = {};
            errno = 0;
            if(!sharedHandle.fs->pathGuestToHost(
                    guest_path.data(), host_path)) {
                return static_cast<ssize_t>(
                    return_with_carry_direct(
                        errno != 0 ? errno : EINVAL, true));
            }
            const size_t host_path_len = strlen(host_path);
            if (host_path_len > SOCK_MAXADDRLEN - path_offset) {
                return static_cast<ssize_t>(
                    return_with_carry_direct(
                        ENAMETOOLONG, true));
            }
            memset(host_dest.data() + path_offset, 0,
                host_dest.size() - path_offset);
            memcpy(host_dest.data() + path_offset,
                host_path, host_path_len);
            dest_len = static_cast<socklen_t>(
                path_offset + host_path_len);
            host_dest[0] = static_cast<char>(dest_len);
        }
    }

    const bool workqueue_may_block =
        NativeGuestWorkqueueIsCurrent();
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockEnter();
    }
    const ssize_t result = debugger_aware_host_wait(
        [&] {
            return static_cast<ssize_t>(syscallRetCarry(
                NativeGuestThreadsEnabled()
                    ? SYS_sendto : NR,
                socket,
                length != 0 ? host_buffer.data() : nullptr,
                length,
                flags,
                host_dest_pointer,
                dest_len, 0));
        },
        static_cast<ssize_t>(
            return_with_carry_direct(EINTR, true)));
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockExit();
    }
    return result;
}

struct __attribute__((packed, aligned(4))) GuestIovec32 {
    u32 base;
    u32 length;
};

struct __attribute__((packed, aligned(4))) GuestMsghdr32 {
    u32 name;
    u32 nameLength;
    u32 iov;
    int32_t iovCount;
    u32 control;
    u32 controlLength;
    int32_t flags;
};

static_assert(sizeof(GuestIovec32) == 8,
    "armv7 iovec must be 8 bytes");
static_assert(sizeof(GuestMsghdr32) == 28,
    "armv7 msghdr must be 28 bytes");

ssize_t guest_sendmsg(int NR, int socket,
        u32 guest_message_address, int flags) {
    GuestMsghdr32 guest_message = {};
    if (guest_message_address == 0 ||
            !read_guest_memory_with_permissions(
                guest_message_address, &guest_message,
                sizeof(guest_message), PROT_READ)) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EFAULT, true));
    }

    constexpr int32_t maximum_iov_count = 1024;
    if (guest_message.iovCount <= 0 ||
            guest_message.iovCount > maximum_iov_count) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EMSGSIZE, true));
    }

    std::vector<GuestIovec32> guest_iov;
    std::vector<iovec> host_iov;
    std::vector<std::vector<char>> host_payloads;
    try {
        guest_iov.resize(
            static_cast<size_t>(guest_message.iovCount));
        host_iov.resize(
            static_cast<size_t>(guest_message.iovCount));
        host_payloads.resize(
            static_cast<size_t>(guest_message.iovCount));
    } catch (const std::exception &) {
        return static_cast<ssize_t>(
            return_with_carry_direct(ENOMEM, true));
    }
    if (!guest_iov.empty() &&
            (guest_message.iov == 0 ||
             !read_guest_memory_with_permissions(
                 guest_message.iov, guest_iov.data(),
                 guest_iov.size() * sizeof(GuestIovec32),
                 PROT_READ))) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EFAULT, true));
    }

    u64 total_payload_length = 0;
    for (size_t index = 0; index < guest_iov.size(); ++index) {
        const GuestIovec32 &guest = guest_iov[index];
        total_payload_length += guest.length;
        if (total_payload_length >
                static_cast<u64>(INT32_MAX)) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EINVAL, true));
        }
        try {
            host_payloads[index].resize(guest.length);
        } catch (const std::exception &) {
            return static_cast<ssize_t>(
                return_with_carry_direct(ENOMEM, true));
        }
        if (guest.length != 0 &&
                (guest.base == 0 ||
                 !read_guest_memory_with_permissions(
                     guest.base, host_payloads[index].data(),
                     guest.length, PROT_READ))) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EFAULT, true));
        }
        host_iov[index].iov_base = guest.length != 0
            ? host_payloads[index].data() : nullptr;
        host_iov[index].iov_len = guest.length;
    }

    std::array<char, SOCK_MAXADDRLEN> host_name = {};
    sockaddr *host_name_pointer = nullptr;
    socklen_t host_name_length = guest_message.nameLength;
    if (guest_message.name != 0) {
        if (host_name_length > SOCK_MAXADDRLEN) {
            return static_cast<ssize_t>(
                return_with_carry_direct(
                    ENAMETOOLONG, true));
        }
        if (host_name_length < sizeof(__sockaddr_header)) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EINVAL, true));
        }
        if (!read_guest_memory_with_permissions(
                guest_message.name, host_name.data(),
                host_name_length, PROT_READ)) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EFAULT, true));
        }
        if (const int offlineError = CheckOfflineDestination(
                host_name.data(), host_name_length)) {
            return static_cast<ssize_t>(
                return_with_carry_direct(offlineError, true));
        }
        host_name_pointer = reinterpret_cast<sockaddr *>(
            host_name.data());

        constexpr size_t path_offset =
            offsetof(sockaddr_un, sun_path);
        if (host_name_length > path_offset &&
                host_name_pointer->sa_family == AF_UNIX &&
                host_name[path_offset] != '\0') {
            std::array<char,
                SOCK_MAXADDRLEN - path_offset + 1> guest_path = {};
            memcpy(guest_path.data(),
                host_name.data() + path_offset,
                host_name_length - path_offset);

            char host_path[PATH_MAX] = {};
            errno = 0;
            if(!sharedHandle.fs->pathGuestToHost(
                    guest_path.data(), host_path)) {
                return static_cast<ssize_t>(
                    return_with_carry_direct(
                        errno != 0 ? errno : EINVAL, true));
            }
            const size_t host_path_length = strlen(host_path);
            if (host_path_length >
                    SOCK_MAXADDRLEN - path_offset) {
                return static_cast<ssize_t>(
                    return_with_carry_direct(
                        ENAMETOOLONG, true));
            }
            memset(host_name.data() + path_offset, 0,
                host_name.size() - path_offset);
            memcpy(host_name.data() + path_offset,
                host_path, host_path_length);
            host_name_length = static_cast<socklen_t>(
                path_offset + host_path_length);
            host_name[0] = static_cast<char>(host_name_length);
        }
    }

    constexpr u32 maximum_control_length = 1U << 20;
    u32 staged_control_length = 0;
    if (guest_message.control != 0) {
        if (guest_message.controlLength < sizeof(cmsghdr)) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EINVAL, true));
        }
        if (guest_message.controlLength > maximum_control_length) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EMSGSIZE, true));
        }
        staged_control_length = guest_message.controlLength;
    }
    std::vector<char> host_control;
    try {
        host_control.resize(staged_control_length);
    } catch (const std::exception &) {
        return static_cast<ssize_t>(
            return_with_carry_direct(ENOMEM, true));
    }
    if (!host_control.empty() &&
            (guest_message.control == 0 ||
             !read_guest_memory_with_permissions(
                 guest_message.control, host_control.data(),
                 host_control.size(), PROT_READ))) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EFAULT, true));
    }

    msghdr host_message = {};
    host_message.msg_name = host_name_pointer;
    host_message.msg_namelen = host_name_pointer != nullptr
        ? host_name_length : 0;
    host_message.msg_iov = !host_iov.empty()
        ? host_iov.data() : nullptr;
    host_message.msg_iovlen = guest_message.iovCount;
    host_message.msg_control = !host_control.empty()
        ? host_control.data() : nullptr;
    host_message.msg_controllen =
        static_cast<socklen_t>(host_control.size());
    host_message.msg_flags = guest_message.flags;

    const bool workqueue_may_block =
        NativeGuestWorkqueueIsCurrent();
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockEnter();
    }
    const ssize_t result = debugger_aware_host_wait(
        [&] {
            return static_cast<ssize_t>(syscallRetCarry(
                NativeGuestThreadsEnabled()
                    ? SYS_sendmsg : NR,
                socket, &host_message, flags,
                0, 0, 0, 0));
        },
        static_cast<ssize_t>(
            return_with_carry_direct(EINTR, true)));
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockExit();
    }
    return result;
}

ssize_t guest_recvmsg(int NR, int socket,
        u32 guest_message_address, int flags) {
    GuestMsghdr32 guest_message = {};
    if (guest_message_address == 0 ||
            !read_guest_memory_with_permissions(
                guest_message_address, &guest_message,
                sizeof(guest_message), PROT_READ)) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EFAULT, true));
    }

    constexpr int32_t maximum_iov_count = 1024;
    if (guest_message.iovCount < 0 ||
            guest_message.iovCount > maximum_iov_count) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EMSGSIZE, true));
    }

    std::vector<GuestIovec32> guest_iov;
    std::vector<iovec> host_iov;
    std::vector<std::vector<char>> host_payloads;
    try {
        guest_iov.resize(static_cast<size_t>(guest_message.iovCount));
        host_iov.resize(static_cast<size_t>(guest_message.iovCount));
        host_payloads.resize(static_cast<size_t>(guest_message.iovCount));
    } catch (const std::exception &) {
        return static_cast<ssize_t>(
            return_with_carry_direct(ENOMEM, true));
    }
    if (!guest_iov.empty() &&
            (guest_message.iov == 0 ||
             !read_guest_memory_with_permissions(
                 guest_message.iov, guest_iov.data(),
                 guest_iov.size() * sizeof(GuestIovec32), PROT_READ))) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EFAULT, true));
    }

    u64 total_payload_length = 0;
    for (size_t index = 0; index < guest_iov.size(); ++index) {
        const GuestIovec32 &guest = guest_iov[index];
        total_payload_length += guest.length;
        if (total_payload_length > static_cast<u64>(INT32_MAX)) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EINVAL, true));
        }
        if (guest.length != 0 &&
                (guest.base == 0 ||
                 !guest_memory_range_has_permissions(
                     guest.base, guest.length, PROT_WRITE))) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EFAULT, true));
        }
        try {
            host_payloads[index].resize(guest.length);
        } catch (const std::exception &) {
            return static_cast<ssize_t>(
                return_with_carry_direct(ENOMEM, true));
        }
        host_iov[index].iov_base = guest.length != 0
            ? host_payloads[index].data() : nullptr;
        host_iov[index].iov_len = guest.length;
    }

    std::array<char, SOCK_MAXADDRLEN> host_name = {};
    const bool wants_name = guest_message.name != 0;
    const u32 guest_name_capacity = guest_message.nameLength;

    constexpr u32 maximum_control_length = 1U << 20;
    const bool wants_control =
        guest_message.control != 0 && guest_message.controlLength != 0;
    if (wants_control && guest_message.controlLength > maximum_control_length) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EMSGSIZE, true));
    }
    std::vector<char> host_control;
    if (wants_control) {
        try {
            host_control.resize(guest_message.controlLength);
        } catch (const std::exception &) {
            return static_cast<ssize_t>(
                return_with_carry_direct(ENOMEM, true));
        }
    }

    msghdr host_message = {};
    host_message.msg_name = wants_name ? host_name.data() : nullptr;
    host_message.msg_namelen = wants_name ? SOCK_MAXADDRLEN : 0;
    host_message.msg_iov = !host_iov.empty() ? host_iov.data() : nullptr;
    host_message.msg_iovlen = guest_message.iovCount;
    host_message.msg_control = wants_control ? host_control.data() : nullptr;
    host_message.msg_controllen =
        static_cast<socklen_t>(host_control.size());
    host_message.msg_flags = 0;

    const bool workqueue_may_block = NativeGuestWorkqueueIsCurrent();
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockEnter();
    }
    const ssize_t result = debugger_aware_host_wait(
        [&] {
            return static_cast<ssize_t>(syscallRetCarry(
                NativeGuestThreadsEnabled() ? SYS_recvmsg : NR,
                socket, &host_message, flags, 0, 0, 0, 0));
        },
        static_cast<ssize_t>(return_with_carry_direct(EINTR, true)));
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockExit();
    }
    if (threadHandle.cpsr->hasCarry() || result < 0) {
        return result;
    }

    size_t remaining = static_cast<size_t>(result);
    for (size_t index = 0;
            index < guest_iov.size() && remaining != 0; ++index) {
        const size_t copy_len = std::min(remaining, host_payloads[index].size());
        if (copy_len != 0 && !write_guest_memory_with_permissions(
                guest_iov[index].base, host_payloads[index].data(),
                copy_len, PROT_WRITE)) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EFAULT, true));
        }
        remaining -= copy_len;
    }

    if (wants_name) {
        const socklen_t actual_name_len = host_message.msg_namelen;
        size_t stored_len = std::min<size_t>(actual_name_len, host_name.size());
        std::array<char, SOCK_MAXADDRLEN> guest_name_storage = host_name;
        u32 returned_name_len = actual_name_len;

        constexpr size_t path_offset = offsetof(sockaddr_un, sun_path);
        if (actual_name_len <= host_name.size() &&
                stored_len >= sizeof(__sockaddr_header) &&
                reinterpret_cast<const sockaddr *>(
                    host_name.data())->sa_family == AF_UNIX &&
                stored_len > path_offset &&
                host_name[path_offset] == '/') {
            std::array<char, SOCK_MAXADDRLEN - path_offset + 1> host_path = {};
            memcpy(host_path.data(), host_name.data() + path_offset,
                   stored_len - path_offset);
            char guest_path[PATH_MAX] = {};
            if (sharedHandle.fs->pathHostToGuest(host_path.data(), guest_path)) {
                const size_t guest_path_len = strlen(guest_path);
                if (guest_path_len <= SOCK_MAXADDRLEN - path_offset) {
                    guest_name_storage.fill(0);
                    memcpy(guest_name_storage.data(), host_name.data(),
                           path_offset);
                    memcpy(guest_name_storage.data() + path_offset,
                           guest_path, guest_path_len);
                    returned_name_len = static_cast<u32>(
                        path_offset + guest_path_len);
                    stored_len = returned_name_len;
                    guest_name_storage[0] = static_cast<char>(returned_name_len);
                }
            }
        }
        const size_t copy_name_len = std::min<size_t>(
            guest_name_capacity, stored_len);
        if (copy_name_len != 0 && !write_guest_memory_with_permissions(
                guest_message.name, guest_name_storage.data(),
                copy_name_len, PROT_WRITE)) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EFAULT, true));
        }
        guest_message.nameLength = returned_name_len;
    }

    if (wants_control) {
        const size_t copy_ctrl_len = std::min<size_t>(
            host_message.msg_controllen, host_control.size());
        if (copy_ctrl_len != 0 && !write_guest_memory_with_permissions(
                guest_message.control, host_control.data(),
                copy_ctrl_len, PROT_WRITE)) {
            return static_cast<ssize_t>(
                return_with_carry_direct(EFAULT, true));
        }
        guest_message.controlLength = static_cast<u32>(copy_ctrl_len);
    }

    guest_message.flags = host_message.msg_flags;
    if (!write_guest_memory_with_permissions(
            guest_message_address, &guest_message,
            sizeof(guest_message), PROT_WRITE)) {
        return static_cast<ssize_t>(
            return_with_carry_direct(EFAULT, true));
    }
    return return_with_carry_direct(static_cast<int>(result), false);
}

int guest_select(int NR, int descriptor_count,
        u32 guest_read_set, u32 guest_write_set,
        u32 guest_except_set, u32 guest_timeout) {
    if (descriptor_count < 0 || descriptor_count > FD_SETSIZE) {
        return return_with_carry_direct(EINVAL, true);
    }

    timeval_32 original_guest_timeout = {};
    struct timeval original_host_timeout = {};
    const bool has_timeout = guest_timeout != 0;
    if (has_timeout) {
        if (Dynarmic_mem_1read(
                guest_timeout, sizeof(original_guest_timeout),
                reinterpret_cast<char *>(
                    &original_guest_timeout)) != 0) {
            return return_with_carry_direct(EFAULT, true);
        }
        if (original_guest_timeout.tv_sec < 0 ||
                original_guest_timeout.tv_usec < 0 ||
                original_guest_timeout.tv_usec >= 1000000) {
            return return_with_carry_direct(EINVAL, true);
        }
        original_host_timeout.tv_sec =
            original_guest_timeout.tv_sec;
        original_host_timeout.tv_usec =
            original_guest_timeout.tv_usec;
    }

    const size_t fd_bytes = static_cast<size_t>(
        (descriptor_count + __DARWIN_NFDBITS - 1) /
        __DARWIN_NFDBITS) * sizeof(int32_t);
    fd_set original_read = {};
    fd_set original_write = {};
    fd_set original_except = {};
    const auto copy_in_set = [&](u32 guest, fd_set &host) {
        return guest == 0 || fd_bytes == 0 ||
            Dynarmic_mem_1read(
                guest, fd_bytes,
                reinterpret_cast<char *>(&host)) == 0;
    };
    if (!copy_in_set(guest_read_set, original_read) ||
            !copy_in_set(guest_write_set, original_write) ||
            !copy_in_set(guest_except_set, original_except)) {
        return return_with_carry_direct(EFAULT, true);
    }

    fd_set host_read = {};
    fd_set host_write = {};
    fd_set host_except = {};
    struct timeval host_timeout = {};
    const auto invoke_host = [&](const struct timeval *timeout_override) {
        host_read = original_read;
        host_write = original_write;
        host_except = original_except;
        host_timeout = original_host_timeout;
        return syscallRetCarry(
            NativeGuestThreadsEnabled()
                ? SYS_select : NR,
            descriptor_count,
            guest_read_set != 0 ? &host_read : nullptr,
            guest_write_set != 0 ? &host_write : nullptr,
            guest_except_set != 0 ? &host_except : nullptr,
            timeout_override != nullptr
                ? timeout_override
                : (has_timeout ? &host_timeout : nullptr),
            0, 0);
    };

    const bool potentially_blocking = !has_timeout ||
        original_guest_timeout.tv_sec != 0 ||
        original_guest_timeout.tv_usec != 0;
    const bool workqueue_may_block = potentially_blocking &&
        NativeGuestWorkqueueIsCurrent();
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockEnter();
    }
    int result;
    if (potentially_blocking) {
        GuestVmEpochParkGuard parkGuard;
        result = debugger_aware_host_wait(
            [&] { return invoke_host(nullptr); },
            return_with_carry_direct(EINTR, true));
    } else {
        result = debugger_aware_host_wait(
            [&] { return invoke_host(nullptr); },
            return_with_carry_direct(EINTR, true));
    }
    if (workqueue_may_block) {
        NativeGuestWorkqueueHostBlockExit();
    }
    if (threadHandle.cpsr->hasCarry()) {
        return result;
    }

    const auto copy_out_set = [&](u32 guest, const fd_set &host) {
        return guest == 0 || fd_bytes == 0 ||
            Dynarmic_mem_1write(
                guest, fd_bytes,
                reinterpret_cast<char *>(
                    const_cast<fd_set *>(&host))) == 0;
    };
    if (!copy_out_set(guest_read_set, host_read) ||
            !copy_out_set(guest_write_set, host_write) ||
            !copy_out_set(guest_except_set, host_except)) {
        return return_with_carry_direct(EFAULT, true);
    }
    /* XNU consumes but does not copy its timeval back to user space. */
    return result;
}

ssize_t guest_pread(int NR, int fildes, u32 guest_buf, size_t nbyte, off_t offset) {
    char *host_buf = (char *)malloc(nbyte);
    ssize_t result = debugger_aware_host_wait(
        [&] {
            return static_cast<ssize_t>(
                syscallRetCarry(
                    NR, fildes, host_buf, nbyte,
                    offset, 0, 0, 0));
        },
        static_cast<ssize_t>(
            return_with_carry_direct(EINTR, true)));
    if (!threadHandle.cpsr->hasCarry() && result > 0) {
        Dynarmic_mem_1write(
            guest_buf,
            std::min(static_cast<size_t>(result), nbyte),
            host_buf);
    }
    free(host_buf);
    return result;
}

ssize_t guest_read(int NR, int fildes, u32 guest_buf, size_t nbyte) {
    char *host_buf = (char *)malloc(nbyte);
    ssize_t result = debugger_aware_host_wait(
        [&] {
            return static_cast<ssize_t>(
                syscallRetCarry(
                    NR, fildes, host_buf, nbyte,
                    0, 0, 0, 0));
        },
        static_cast<ssize_t>(
            return_with_carry_direct(EINTR, true)));
    if (!threadHandle.cpsr->hasCarry() && result > 0) {
        Dynarmic_mem_1write(
            guest_buf,
            std::min(static_cast<size_t>(result), nbyte),
            host_buf);
    }
    free(host_buf);
    return result;
}

ssize_t guest_write(int NR, int fildes, u32 guest_buf, size_t nbyte) {
    char *host_buf = (char *)malloc(nbyte);
    Dynarmic_mem_1read(guest_buf, nbyte, host_buf);
    ssize_t result = debugger_aware_host_wait(
        [&] {
            return static_cast<ssize_t>(
                syscallRetCarry(
                    NR, fildes, host_buf, nbyte,
                    0, 0, 0, 0));
        },
        static_cast<ssize_t>(
            return_with_carry_direct(EINTR, true)));
    free(host_buf);
    return result;
}

ssize_t guest_writev(int NR, int fildes, u32 guest_iov, int iovcnt) {
    size_t iovsize = sizeof(iovec_32) * iovcnt;
    iovec_32 *host_iov = (iovec_32 *)malloc(iovsize);
    Dynarmic_mem_1read(guest_iov, iovsize, (char *)host_iov);
    ssize_t result = 0;
    for (int i = 0; i < iovcnt; i++) {
        result += guest_write(NR == SYS_writev ? SYS_write : SYS_write_nocancel, fildes, host_iov[i].guest_iov_base, host_iov[i].iov_len);
    }
    free(host_iov);
    return result;
}

/*
 * Keep the legacy AES character device entirely inside the emulator.  A real
 * host descriptor backed by /dev/null gives the guest an ordinary descriptor
 * lifetime (close, dup and fcntl still work) without depending on the host
 * kernel exposing an AES device with the 32-bit iOS ABI.
 */
static std::mutex guestAesFileDescriptorsMutex;
static std::unordered_set<int> guestAesFileDescriptors;

static bool IsGuestAesFileDescriptor(int fildes) {
    std::lock_guard<std::mutex> lock(
        guestAesFileDescriptorsMutex);
    return guestAesFileDescriptors.count(fildes) != 0;
}

static void RegisterGuestAesFileDescriptor(int fildes) {
    std::lock_guard<std::mutex> lock(
        guestAesFileDescriptorsMutex);
    guestAesFileDescriptors.insert(fildes);
}

int guest_close(int NR, int fildes) {
    std::lock_guard<std::mutex> lock(
        guestAesFileDescriptorsMutex);
    const int result = syscallRetCarry(
        NR, fildes, 0, 0, 0, 0, 0, 0);
    if (!threadHandle.cpsr->hasCarry() && result == 0) {
        guestAesFileDescriptors.erase(fildes);
    }
    return result;
}

int guest_dup(int fildes) {
    std::lock_guard<std::mutex> lock(
        guestAesFileDescriptorsMutex);
    const bool duplicateIsAes =
        guestAesFileDescriptors.count(fildes) != 0;
    const int result = syscallRetCarry(
        SYS_dup, fildes, 0, 0, 0, 0, 0, 0);
    if (!threadHandle.cpsr->hasCarry() &&
            result >= 0 && duplicateIsAes) {
        guestAesFileDescriptors.insert(result);
    }
    return result;
}

int guest_dup2(int source, int destination) {
    std::lock_guard<std::mutex> lock(
        guestAesFileDescriptorsMutex);
    const bool duplicateIsAes =
        guestAesFileDescriptors.count(source) != 0;
    const int result = syscallRetCarry(
        SYS_dup2, source, destination, 0, 0, 0, 0, 0);
    if (!threadHandle.cpsr->hasCarry() && result >= 0) {
        guestAesFileDescriptors.erase(result);
        if (duplicateIsAes) {
            guestAesFileDescriptors.insert(result);
        }
    }
    return result;
}

void CloseAllGuestAesFileDescriptors() {
    std::lock_guard<std::mutex> lock(
        guestAesFileDescriptorsMutex);
    for (int fildes : guestAesFileDescriptors) {
        (void)close(fildes);
    }
    guestAesFileDescriptors.clear();
}

int guest_open(int NR, u32 guest_path, int oflag, int mode) {
    char copied_path[PATH_MAX];
    char host_path[PATH_MAX];
    int path_error = LC32CopyGuestCString(guest_path, copied_path);
    if(path_error == 0 && copied_path[0] == '\0') {
        path_error = ENOENT;
    }
    errno = 0;
    if(path_error == 0 && !sharedHandle.fs->pathGuestToHost(
            copied_path, host_path)) {
        path_error = errno != 0 ? errno : EINVAL;
    }
    if(path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    const bool openGuestAesDevice =
        strcmp(copied_path, "/dev/aes_0") == 0;
    if (!openGuestAesDevice) {
        (void)LC32ApplyBundleCoWAndCaseMatch(oflag, host_path);
    }
    const char *openedHostPath = openGuestAesDevice
        ? "/dev/null" : host_path;
    int result = debugger_aware_host_wait(
        [&] {
            return syscallRetCarry(
                NR, openedHostPath, oflag, mode,
                0, 0, 0, 0);
        },
        return_with_carry_direct(EINTR, true));
    if (openGuestAesDevice && result >= 0 &&
            !threadHandle.cpsr->hasCarry()) {
        RegisterGuestAesFileDescriptor(result);
    }
    return result;
}

int guest_open_dprotected_np(u32 guest_path, int oflag, int dpclass,
                             int dpflags, int mode) {
    // Clamp strict foreground/first-unlock classes A/B -> C so files remain
    // accessible across backgrounding and modern iOS sandboxes.
    if (dpclass == PROTECTION_CLASS_A || dpclass == PROTECTION_CLASS_B) {
        dpclass = PROTECTION_CLASS_C;
    }
    (void)dpclass;
    (void)dpflags;
    return guest_open(
        NativeGuestThreadsEnabled() ? SYS_open : SYS_open_nocancel,
        guest_path, oflag, (oflag & O_CREAT) != 0 ? mode : 0);
}

int guest_guarded_open_np(u32 guest_path, u32 guest_guard, u32 guardflags,
                          int oflag, int mode) {
    (void)guardflags;
    if (guest_guard != 0) {
        uint64_t guardValue = 0;
        if (!read_guest_memory_with_permissions(
                guest_guard, &guardValue, sizeof(guardValue), PROT_READ)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return guest_open(
        NativeGuestThreadsEnabled() ? SYS_open : SYS_open_nocancel,
        guest_path, oflag, (oflag & O_CREAT) != 0 ? mode : 0);
}

int guest_guarded_open_dprotected_np(u32 guest_path, u32 guest_guard,
                                     u32 guardflags, int oflag, int dpclass,
                                     int dpflags, int mode) {
    (void)guardflags;
    if (dpclass == PROTECTION_CLASS_A || dpclass == PROTECTION_CLASS_B) {
        dpclass = PROTECTION_CLASS_C;
    }
    (void)dpclass;
    (void)dpflags;
    if (guest_guard != 0) {
        uint64_t guardValue = 0;
        if (!read_guest_memory_with_permissions(
                guest_guard, &guardValue, sizeof(guardValue), PROT_READ)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return guest_open(
        NativeGuestThreadsEnabled() ? SYS_open : SYS_open_nocancel,
        guest_path, oflag, (oflag & O_CREAT) != 0 ? mode : 0);
}

int guest_guarded_close_np(int fildes, u32 guest_guard) {
    if (guest_guard != 0) {
        uint64_t guardValue = 0;
        if (!read_guest_memory_with_permissions(
                guest_guard, &guardValue, sizeof(guardValue), PROT_READ)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return guest_close(
        NativeGuestThreadsEnabled() ? SYS_close : SYS_close_nocancel,
        fildes);
}

static int guest_chdir_with_syscall(int syscall_number, u32 guest_path) {
    char copied_path[PATH_MAX];
    char host_path[PATH_MAX];
    const int copy_error = LC32CopyGuestCString(
        guest_path, copied_path);
    if(copy_error != 0) {
        return return_with_carry_direct(copy_error, true);
    }
    if(copied_path[0] == '\0') {
        return return_with_carry_direct(ENOENT, true);
    }
    if(!sharedHandle.fs->pathGuestToHost(copied_path, host_path)) {
        const int error = errno != 0 ? errno : EINVAL;
        return return_with_carry_direct(error, true);
    }
    return syscallRetCarry(
        syscall_number, host_path, 0, 0, 0, 0, 0, 0);
}

int guest_chdir(u32 guest_path) {
    return guest_chdir_with_syscall(SYS_chdir, guest_path);
}

int guest_fchdir(int fildes) {
    return syscallRetCarry(
        SYS_fchdir, fildes, 0, 0, 0, 0, 0, 0);
}

int guest_pthread_chdir(u32 guest_path) {
    /*
     * XNU's private pthread cwd is the closest match for an ARM guest backed
     * by a native host pthread. Cooperative guest pthreads share one host
     * thread, so they necessarily share this override until their scheduler
     * grows per-logical-thread cwd state.
     */
    return guest_chdir_with_syscall(
        SYS___pthread_chdir, guest_path);
}

int guest_pthread_fchdir(int fildes) {
    /* Passing -1 is meaningful: XNU clears the current thread's cwd override
     * and makes subsequent relative lookups use the process cwd again. */
    return syscallRetCarry(
        SYS___pthread_fchdir, fildes, 0, 0, 0, 0, 0, 0);
}

int guest_unlink(u32 guest_path) {
    char host_path[PATH_MAX];
    const int path_error = LC32GuestPathToHost(guest_path, host_path);
    if(path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    return syscallRetCarry(SYS_unlink, host_path, 0,0,0,0,0,0);
}

int guest_chmod(u32 guest_path, mode_t mode) {
    char host_path[PATH_MAX];
    const int path_error = LC32GuestPathToHost(guest_path, host_path);
    if(path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    return syscallRetCarry(SYS_chmod, host_path, mode, 0,0,0,0,0);
}

int guest_chown(u32 guest_path, uid_t owner, gid_t group) {
    char host_path[PATH_MAX];
    const int path_error = LC32GuestPathToHost(guest_path, host_path);
    if(path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    return syscallRetCarry(SYS_chown, host_path, owner, group, 0,0,0,0);
}

int guest_access(u32 guest_path, int mode) {
    char host_path[PATH_MAX];
    const int path_error = LC32GuestPathToHost(guest_path, host_path);
    if(path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    return syscallRetCarry(SYS_access, host_path, mode, 0,0,0,0,0);
}

int guest_mkdir(u32 guest_path, mode_t mode) {
    char host_path[PATH_MAX];
    const int path_error = LC32GuestPathToHost(guest_path, host_path);
    if(path_error != 0) {
        return return_with_carry_direct(path_error, true);
    }
    return syscallRetCarry(SYS_mkdir, host_path, mode, 0,0,0,0,0);
}

int guest_setxattr(u32 guest_path, u32 guest_name, u32 guest_value,
        size_t size, u_int32_t position, int options) {
    constexpr size_t maximum_staged_xattr_size = 64 * 1024 * 1024;
    char copied_path[PATH_MAX];
    char host_path[PATH_MAX];
    char name[PATH_MAX];
    int error = LC32CopyGuestCString(guest_path, copied_path);
    if(error == 0 && copied_path[0] == '\0') {
        error = ENOENT;
    }
    if(error == 0 && !sharedHandle.fs->pathGuestToHost(
            copied_path, host_path)) {
        error = errno != 0 ? errno : EINVAL;
    }
    if(error == 0) {
        error = LC32CopyGuestCString(guest_name, name);
    }
    if(error != 0) {
        return return_with_carry_direct(error, true);
    }
    if(!guest_value && size != 0) {
        return return_with_carry_direct(EINVAL, true);
    }
    if(size > maximum_staged_xattr_size) {
        return return_with_carry_direct(ENOMEM, true);
    }
    std::vector<uint8_t> value;
    if(size != 0) {
        if(!guest_memory_range_has_permissions(
                guest_value, size, PROT_READ)) {
            return return_with_carry_direct(EFAULT, true);
        }
        try {
            value.resize(size);
        } catch(const std::bad_alloc &) {
            return return_with_carry_direct(ENOMEM, true);
        }
        if(!read_guest_memory_with_permissions(
                guest_value, value.data(), size, PROT_READ)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }

    return syscallRetCarry(
        SYS_setxattr, host_path, name,
        value.empty() ? nullptr : value.data(), size,
        position, options, 0);
}

static std::mutex guestSigactionMutex;
static struct __sigaction_32 guestSigactions[NSIG];

bool GuestGetSigaction(int sig, struct __sigaction_32 *outAction) {
    if (sig <= 0 || sig >= NSIG) {
        return false;
    }
    std::lock_guard<std::mutex> lock(guestSigactionMutex);
    if (outAction != nullptr) {
        *outAction = guestSigactions[sig];
    }
    return true;
}

int guest_sigaction(int sig, u32 guest_act, u32 guest_oact) {
    if (sig <= 0 || sig >= NSIG) {
        return return_with_carry_direct(EINVAL, true);
    }
    if (guest_act != 0 && (sig == SIGKILL || sig == SIGSTOP)) {
        return return_with_carry_direct(EINVAL, true);
    }

    struct __sigaction_32 newAction = {};
    if (guest_act != 0) {
        if (!read_guest_memory_with_permissions(
                guest_act, &newAction, sizeof(newAction), PROT_READ)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }

    struct sigaction_32 oldAction = {};
    {
        std::lock_guard<std::mutex> lock(guestSigactionMutex);
        const struct __sigaction_32 &existing = guestSigactions[sig];
        oldAction._sa_handler = existing._sa_handler;
        oldAction.sa_mask = existing.sa_mask;
        oldAction.sa_flags = existing.sa_flags;
        if (guest_act != 0) {
            LC32_DEBUG_PRINTF("LC32: sigaction(%d): 0x%08x -> 0x%08x (tramp=0x%08x flags=0x%x)\n",
                sig, existing._sa_handler, newAction._sa_handler,
                newAction.sa_tramp, newAction.sa_flags);
            guestSigactions[sig] = newAction;
        }
    }

    if (guest_oact != 0 &&
            !write_guest_memory_with_permissions(
                guest_oact, &oldAction, sizeof(oldAction), PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (guest_act != 0 && sig == SIGPIPE && newAction._sa_handler == 1u) {
        signal(SIGPIPE, SIG_IGN);
    }
    return return_with_carry_direct(0, false);
}

int guest_sigprocmask(int how, u32 guest_set, u32 guest_oldset) {
    sigset_t host_set = guest_set
        ? Dynarmic_current_user_callbacks()->MemoryRead32(guest_set)
        : 0;
    sigset_t host_oldset = 0;
    int result = syscallRetCarry(SYS_sigprocmask, how, guest_set ? &host_set : NULL, &host_oldset, 0,0,0,0);
    if (guest_oldset) {
        Dynarmic_current_user_callbacks()->MemoryWrite32(
            guest_oldset, host_oldset);
    }
    return result;
}

/*
 * Classic iOS corecrypto offloaded sufficiently large AES-CBC operations to
 * /dev/aes_0.  The command numbers contain the exact 32-bit payload sizes:
 *
 *   _IOR ('T', 0x65, 40) = 0x40285465  capability query
 *   _IOWR('T', 0x66, 76) = 0xc04c5466  AES-CBC operation
 *
 * The layouts below were recovered from the armv7 corecrypto shipped in the
 * guest root.  Keep every unknown word so host compiler layout changes cannot
 * silently alter the guest ABI.
 */
static constexpr u32 LC32_AES_GET_INFO = 0x40285465u;
static constexpr u32 LC32_AES_CRYPT = 0xc04c5466u;
static constexpr size_t LC32_AES_BLOCK_SIZE = 16;
static constexpr size_t LC32_AES_MAXIMUM_BYTES_PER_CALL = 64 * 1024;
static constexpr size_t LC32_AES_WORKING_BUFFER_SIZE = 16 * 1024;

struct LC32AESInfo {
    uint8_t reserved0[28];
    uint32_t maximumBytesPerCall;
    uint8_t reserved1[8];
};

struct LC32AESCrypt {
    /* libcorecrypto puts input first for encryption, output first for
     * decryption.  Name these by position so that asymmetry stays explicit. */
    uint32_t firstBuffer;
    uint32_t secondBuffer;
    uint32_t dataLength;
    uint8_t iv[LC32_AES_BLOCK_SIZE];
    uint32_t decrypt;
    uint32_t keyBits;
    uint8_t key[32];
    uint32_t reserved68;
    uint32_t reserved72;
};

static_assert(sizeof(LC32AESInfo) == 40,
    "legacy AES info ioctl ABI must remain 40 bytes");
static_assert(offsetof(LC32AESInfo, maximumBytesPerCall) == 28,
    "legacy AES info quantum must remain at offset 28");
static_assert(sizeof(LC32AESCrypt) == 76,
    "legacy AES crypt ioctl ABI must remain 76 bytes");
static_assert(offsetof(LC32AESCrypt, firstBuffer) == 0 &&
        offsetof(LC32AESCrypt, secondBuffer) == 4 &&
        offsetof(LC32AESCrypt, dataLength) == 8,
    "legacy AES buffer fields must remain at offsets 0, 4, and 8");
static_assert(offsetof(LC32AESCrypt, iv) == 12,
    "legacy AES IV must remain at offset 12");
static_assert(offsetof(LC32AESCrypt, decrypt) == 28,
    "legacy AES direction must remain at offset 28");
static_assert(offsetof(LC32AESCrypt, keyBits) == 32,
    "legacy AES key length must remain at offset 32");
static_assert(offsetof(LC32AESCrypt, key) == 36,
    "legacy AES key must remain at offset 36");
static_assert(offsetof(LC32AESCrypt, reserved68) == 68,
    "legacy AES trailing fields must remain at offset 68");
static_assert(offsetof(LC32AESCrypt, reserved72) == 72,
    "legacy AES final field must remain at offset 72");
static_assert(LC32_AES_MAXIMUM_BYTES_PER_CALL %
        LC32_AES_BLOCK_SIZE == 0,
    "legacy AES quantum must contain complete blocks");
static_assert(LC32_AES_WORKING_BUFFER_SIZE %
        LC32_AES_BLOCK_SIZE == 0,
    "legacy AES working buffer must contain complete blocks");

class LC32ScopedSensitiveWipe {
public:
    LC32ScopedSensitiveWipe(void *bytes, size_t size)
        : bytes(bytes), size(size) {}

    ~LC32ScopedSensitiveWipe() {
        if (bytes != nullptr && size != 0) {
            volatile uint8_t *output =
                static_cast<volatile uint8_t *>(bytes);
            for (size_t index = 0; index < size; ++index) {
                output[index] = 0;
            }
        }
    }

    LC32ScopedSensitiveWipe(
        const LC32ScopedSensitiveWipe &) = delete;
    LC32ScopedSensitiveWipe &operator=(
        const LC32ScopedSensitiveWipe &) = delete;

private:
    void *bytes;
    size_t size;
};

static int GuestAesIoctlError(int error) {
    return return_with_carry_direct(error, true);
}

static bool GuestAesRangesOverlap(
        u32 first, u32 second, size_t size) {
    const u64 firstEnd = static_cast<u64>(first) + size;
    const u64 secondEnd = static_cast<u64>(second) + size;
    return static_cast<u64>(first) < secondEnd &&
        static_cast<u64>(second) < firstEnd;
}

static int guest_aes_ioctl(u32 request, u32 guest_arg) {
    if (request == LC32_AES_GET_INFO) {
        LC32AESInfo info{};
        info.maximumBytesPerCall =
            LC32_AES_MAXIMUM_BYTES_PER_CALL;
        if (guest_arg == 0 ||
                !write_guest_memory_with_permissions(
                    guest_arg, &info, sizeof(info), PROT_WRITE)) {
            return GuestAesIoctlError(EFAULT);
        }
        return return_with_carry_direct(0, false);
    }

    if (request != LC32_AES_CRYPT) {
        return GuestAesIoctlError(ENOTTY);
    }

    LC32AESCrypt crypt{};
    if (guest_arg == 0 ||
            !read_guest_memory_with_permissions(
                guest_arg, &crypt, sizeof(crypt), PROT_READ) ||
            !guest_memory_range_has_permissions(
                guest_arg, sizeof(crypt), PROT_WRITE)) {
        return GuestAesIoctlError(EFAULT);
    }
    LC32ScopedSensitiveWipe cryptWipe(&crypt, sizeof(crypt));

    if (crypt.decrypt > 1 ||
            (crypt.keyBits != 128 && crypt.keyBits != 192 &&
                crypt.keyBits != 256) ||
            crypt.dataLength == 0 ||
            crypt.dataLength % LC32_AES_BLOCK_SIZE != 0 ||
            crypt.dataLength > LC32_AES_MAXIMUM_BYTES_PER_CALL) {
        return GuestAesIoctlError(EINVAL);
    }

    const size_t dataLength = crypt.dataLength;
    const u32 source = crypt.decrypt
        ? crypt.secondBuffer : crypt.firstBuffer;
    const u32 destination = crypt.decrypt
        ? crypt.firstBuffer : crypt.secondBuffer;
    if (!GuestAddressRangeIsValid32(source, dataLength) ||
            !GuestAddressRangeIsValid32(
                destination, dataLength) ||
            !guest_memory_range_has_permissions(
                source, dataLength, PROT_READ) ||
            !guest_memory_range_has_permissions(
                destination, dataLength, PROT_WRITE)) {
        return GuestAesIoctlError(EFAULT);
    }

    /* Exact in-place operation is supported.  Reject shifted overlap because
     * chunked copyout could otherwise overwrite ciphertext that a later chunk
     * has not copied in yet. */
    if (source != destination &&
            GuestAesRangesOverlap(
                source, destination, dataLength)) {
        return GuestAesIoctlError(EINVAL);
    }

    const size_t bufferSize = std::min(
        dataLength, LC32_AES_WORKING_BUFFER_SIZE);
    std::vector<uint8_t> input;
    std::vector<uint8_t> output;
    try {
        input.resize(bufferSize);
        output.resize(bufferSize);
    } catch (const std::bad_alloc &) {
        return GuestAesIoctlError(ENOMEM);
    }
    LC32ScopedSensitiveWipe inputWipe(
        input.data(), input.size());
    LC32ScopedSensitiveWipe outputWipe(
        output.data(), output.size());
    std::array<uint8_t, LC32_AES_BLOCK_SIZE> chainingValue;
    memcpy(chainingValue.data(), crypt.iv, chainingValue.size());
    LC32ScopedSensitiveWipe ivWipe(
        chainingValue.data(), chainingValue.size());

    const CCOperation operation = crypt.decrypt
        ? kCCDecrypt : kCCEncrypt;
    const size_t keySize = crypt.keyBits / 8;
    size_t offset = 0;
    while (offset < dataLength) {
        const size_t chunkLength = std::min(
            dataLength - offset, input.size());
        if (!read_guest_memory_with_permissions(
                static_cast<u64>(source) + offset,
                input.data(), chunkLength, PROT_READ)) {
            return GuestAesIoctlError(EFAULT);
        }

        size_t moved = 0;
        const CCCryptorStatus status = CCCrypt(
            operation, kCCAlgorithmAES, 0,
            crypt.key, keySize, chainingValue.data(),
            input.data(), chunkLength,
            output.data(), output.size(), &moved);
        if (status != kCCSuccess || moved != chunkLength) {
            return GuestAesIoctlError(EIO);
        }

        const uint8_t *nextChainingValue = crypt.decrypt
            ? input.data() + chunkLength - LC32_AES_BLOCK_SIZE
            : output.data() + chunkLength - LC32_AES_BLOCK_SIZE;
        memcpy(chainingValue.data(), nextChainingValue,
            chainingValue.size());

        if (!write_guest_memory_with_permissions(
                static_cast<u64>(destination) + offset,
                output.data(), moved, PROT_WRITE)) {
            return GuestAesIoctlError(EFAULT);
        }
        offset += chunkLength;
    }

    memcpy(crypt.iv, chainingValue.data(), sizeof(crypt.iv));
    if (!write_guest_memory_with_permissions(
            guest_arg, &crypt, sizeof(crypt), PROT_WRITE)) {
        return GuestAesIoctlError(EFAULT);
    }
    return return_with_carry_direct(0, false);
}

/*
 * The armv7 SIOCGIFCONF request embeds an 8-byte struct ifconf whose pointer
 * is 32 bits wide (0xc0086924). The native process is arm64, so forwarding
 * that request or guest pointer directly would expose the wrong ABI to XNU.
 * Stage the payload in host memory, issue the native SIOCGIFCONF, and copy the
 * returned interface records back into the guest buffer.
 */
static constexpr u32 LC32_SIOCGIFCONF32 = 0xc0086924u;
static constexpr size_t LC32_MAXIMUM_IFCONF_BYTES = 1024 * 1024;

struct LC32Ifconf32 {
    int32_t ifc_len;
    u32 guest_buf;
};

static_assert(sizeof(LC32Ifconf32) == 8,
    "armv7 ifconf ABI must remain 8 bytes");

static int guest_siocgifconf32(int fildes, u32 guest_arg) {
    if (guest_arg == 0) {
        return return_with_carry_direct(EFAULT, true);
    }

    LC32Ifconf32 guestIfconf{};
    if (!read_guest_memory_with_permissions(
            guest_arg, &guestIfconf, sizeof(guestIfconf), PROT_READ) ||
            !guest_memory_range_has_permissions(
                guest_arg, sizeof(guestIfconf), PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (guestIfconf.ifc_len < 0) {
        return return_with_carry_direct(EINVAL, true);
    }

    const size_t guestCapacity =
        static_cast<size_t>(guestIfconf.ifc_len);
    if (guestCapacity > LC32_MAXIMUM_IFCONF_BYTES) {
        return return_with_carry_direct(ENOMEM, true);
    }
    if (guestCapacity != 0) {
        if (guestIfconf.guest_buf == 0 ||
                !guest_memory_range_has_permissions(
                    guestIfconf.guest_buf, guestCapacity, PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }

    std::vector<char> hostBuffer;
    try {
        hostBuffer.resize(std::max<size_t>(guestCapacity, 1));
    } catch (const std::bad_alloc &) {
        return return_with_carry_direct(ENOMEM, true);
    }

    struct ifconf hostIfconf{};
    hostIfconf.ifc_len = static_cast<int>(guestCapacity);
    hostIfconf.ifc_buf = guestCapacity != 0 ? hostBuffer.data() : nullptr;

    const int result = syscallRetCarry(
        SYS_ioctl, fildes, SIOCGIFCONF, &hostIfconf, 0, 0, 0, 0);
    if (threadHandle.cpsr->hasCarry()) {
        return result;
    }
    if (hostIfconf.ifc_len < 0) {
        return return_with_carry_direct(EIO, true);
    }

    const size_t returnedLength =
        static_cast<size_t>(hostIfconf.ifc_len);
    const size_t copyLength =
        std::min(returnedLength, guestCapacity);
    if (copyLength != 0 &&
            !write_guest_memory_with_permissions(
                guestIfconf.guest_buf, hostBuffer.data(),
                copyLength, PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (returnedLength > static_cast<size_t>(INT32_MAX)) {
        return return_with_carry_direct(EOVERFLOW, true);
    }

    guestIfconf.ifc_len = static_cast<int32_t>(returnedLength);
    if (!write_guest_memory_with_permissions(
            guest_arg, &guestIfconf, sizeof(guestIfconf), PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }

    LC32_DEBUG_PRINTF(
        "LC32: SIOCGIFCONF32 fd=%d capacity=%zu returned=%zu\n",
        fildes, guestCapacity, returnedLength);
    return result;
}

/*
 * Only use this for pointer-free payloads with an identical guest/host ABI.
 * Stage them so the kernel never receives a guest virtual address.
 */
// sys/kern_control.h is omitted from the public iOS SDK. XNU's ctl_info is
// a uint32 ID followed by a 96-byte name, identical on ARM32 and ARM64.
struct LC32CtlInfo { uint32_t id; char name[96]; };
static constexpr u32 LC32_CTLIOCGINFO = 0xc0644e03u;
static_assert(sizeof(LC32CtlInfo) == 100, "Darwin ctl_info ABI");

template<typename Payload>
static int guest_inout_ioctl(int fildes, u32 request, u32 guest_arg) {
    if (guest_arg == 0) {
        return return_with_carry_direct(EFAULT, true);
    }

    Payload hostRequest{};
    if (!read_guest_memory_with_permissions(
            guest_arg, &hostRequest, sizeof(hostRequest), PROT_READ) ||
            !guest_memory_range_has_permissions(
                guest_arg, sizeof(hostRequest), PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }

    const int result = syscallRetCarry(
        SYS_ioctl, fildes, request, &hostRequest, 0, 0, 0, 0);
    if (threadHandle.cpsr->hasCarry()) {
        return result;
    }
    if (!write_guest_memory_with_permissions(
            guest_arg, &hostRequest, sizeof(hostRequest), PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return result;
}

int guest_ioctl(int fildes, u32 request, u32 guest_r2) {
    if (IsGuestAesFileDescriptor(fildes)) {
        return guest_aes_ioctl(request, guest_r2);
    }
    if (request == LC32_AES_GET_INFO ||
            request == LC32_AES_CRYPT) {
        /* Preserve EBADF for a closed descriptor and report ENOTTY for an
         * unrelated live descriptor without exposing a 32-bit pointer to the
         * host ioctl ABI. */
        const int descriptorStatus = syscallRetCarry(
            SYS_fcntl, fildes, F_GETFD, 0, 0, 0, 0, 0);
        if (threadHandle.cpsr->hasCarry()) {
            return descriptorStatus;
        }
        return GuestAesIoctlError(ENOTTY);
    }
    switch(request) {
        case TIOCSCTTY:
        case TIOCEXCL:
        case TIOCSBRK:
        case TIOCCBRK:
        case TIOCPTYGRANT:
        case TIOCPTYUNLK:
            //case DTRACEHIOC_REMOVE:
            //case BIOCFLUSH:
            //case BIOCPROMISC:
            return syscallRetCarry(SYS_ioctl, fildes, request, guest_r2, 0,0,0,0);
        case 0x20006601u: // FIOCLEX
        case 0x20006602u: // FIONCLEX
            return syscallRetCarry(SYS_ioctl, fildes, request, 0, 0, 0, 0, 0);
        case 0x8004667eu: { // FIONBIO
            static_assert(sizeof(int) == 4, "unexpected int size for FIONBIO");
            int val = 0;
            if (guest_r2 == 0 || !read_guest_memory_with_permissions(
                    guest_r2, &val, sizeof(val), PROT_READ)) {
                return return_with_carry_direct(EFAULT, true);
            }
            return syscallRetCarry(SYS_ioctl, fildes, FIONBIO, &val, 0, 0, 0, 0);
        }
        case 0x8004667du: { // FIOASYNC
            static_assert(sizeof(int) == 4, "unexpected int size for FIOASYNC");
            int val = 0;
            if (guest_r2 == 0 || !read_guest_memory_with_permissions(
                    guest_r2, &val, sizeof(val), PROT_READ)) {
                return return_with_carry_direct(EFAULT, true);
            }
#ifdef FIOASYNC
            return syscallRetCarry(SYS_ioctl, fildes, FIOASYNC, &val, 0, 0, 0, 0);
#else
            return syscallRetCarry(SYS_ioctl, fildes, 0x8004667du, &val, 0, 0, 0, 0);
#endif
        }
        case 0x40046677u: // FIONWRITE
        case 0x40046676u: { // FIONSPACE
            static_assert(sizeof(int) == 4, "unexpected int size for FIONWRITE/FIONSPACE");
            if (guest_r2 == 0) {
                return return_with_carry_direct(EFAULT, true);
            }
            int val = 0;
            const int result = syscallRetCarry(
                SYS_ioctl, fildes, request, &val, 0, 0, 0, 0);
            if (threadHandle.cpsr->hasCarry()) {
                return result;
            }
            if (!write_guest_memory_with_permissions(
                    guest_r2, &val, sizeof(val), PROT_WRITE)) {
                return return_with_carry_direct(EFAULT, true);
            }
            return result;
        }
        case 0x4004667fu: { // FIONREAD
            static_assert(sizeof(int) == 4, "unexpected int size for FIONREAD");
            if (guest_r2 == 0) {
                return return_with_carry_direct(EFAULT, true);
            }
            int val = 0;
            const int result = syscallRetCarry(
                SYS_ioctl, fildes, FIONREAD, &val, 0, 0, 0, 0);
            if (threadHandle.cpsr->hasCarry()) {
                return result;
            }
            if (!write_guest_memory_with_permissions(
                    guest_r2, &val, sizeof(val), PROT_WRITE)) {
                return return_with_carry_direct(EFAULT, true);
            }
            return result;
        }
        case 0x40087468u: { // TIOCGWINSZ
            static_assert(sizeof(struct winsize) == 8,
                "unexpected Darwin winsize layout");
            if (guest_r2 == 0) {
                return return_with_carry_direct(EFAULT, true);
            }
            struct winsize ws = {};
            const int result = syscallRetCarry(
                SYS_ioctl, fildes, TIOCGWINSZ, &ws, 0, 0, 0, 0);
            if (threadHandle.cpsr->hasCarry()) {
                if (result == ENOTTY && isatty(fildes) == 1) {
                    ws.ws_row = 24;
                    ws.ws_col = 80;
                    ws.ws_xpixel = 0;
                    ws.ws_ypixel = 0;
                    if (!write_guest_memory_with_permissions(
                            guest_r2, &ws, sizeof(ws), PROT_WRITE)) {
                        return return_with_carry_direct(EFAULT, true);
                    }
                    return return_with_carry_direct(0, false);
                }
                return result;
            }
            if (!write_guest_memory_with_permissions(
                    guest_r2, &ws, sizeof(ws), PROT_WRITE)) {
                return return_with_carry_direct(EFAULT, true);
            }
            return result;
        }
        case 0x402c7413u: { // TIOCGETA (ARM32 struct termios = 44 bytes)
            struct Termios32 {
                uint32_t c_iflag;
                uint32_t c_oflag;
                uint32_t c_cflag;
                uint32_t c_lflag;
                uint8_t c_cc[20];
                uint32_t c_ispeed;
                uint32_t c_ospeed;
            };
            static_assert(sizeof(Termios32) == 44,
                "unexpected ARM32 termios layout");
            if (guest_r2 == 0) {
                return return_with_carry_direct(EFAULT, true);
            }
            struct termios hostTermios = {};
            const int result = syscallRetCarry(
                SYS_ioctl, fildes, TIOCGETA, &hostTermios, 0, 0, 0, 0);
            if (threadHandle.cpsr->hasCarry()) {
                return result;
            }
            Termios32 guestTermios = {};
            guestTermios.c_iflag = static_cast<uint32_t>(hostTermios.c_iflag);
            guestTermios.c_oflag = static_cast<uint32_t>(hostTermios.c_oflag);
            guestTermios.c_cflag = static_cast<uint32_t>(hostTermios.c_cflag);
            guestTermios.c_lflag = static_cast<uint32_t>(hostTermios.c_lflag);
            const size_t ccCopy = std::min(
                sizeof(guestTermios.c_cc), sizeof(hostTermios.c_cc));
            memcpy(guestTermios.c_cc, hostTermios.c_cc, ccCopy);
            guestTermios.c_ispeed = static_cast<uint32_t>(hostTermios.c_ispeed);
            guestTermios.c_ospeed = static_cast<uint32_t>(hostTermios.c_ospeed);
            if (!write_guest_memory_with_permissions(
                    guest_r2, &guestTermios, sizeof(guestTermios),
                    PROT_WRITE)) {
                return return_with_carry_direct(EFAULT, true);
            }
            return result;
        }
        case LC32_SIOCGIFCONF32:
            return guest_siocgifconf32(fildes, guest_r2);
        case SIOCGIFFLAGS:
        case SIOCGIFADDR:
        case SIOCGIFDSTADDR:
        case SIOCGIFBRDADDR:
        case SIOCGIFNETMASK:
        case SIOCGIFMTU:
            static_assert(sizeof(struct ifreq) == 32,
                "native Darwin ifreq layout changed");
            return guest_inout_ioctl<struct ifreq>(fildes, request, guest_r2);
        case LC32_CTLIOCGINFO:
            return guest_inout_ioctl<LC32CtlInfo>(fildes, request, guest_r2);
        case FIODTYPE: {
            int host_r2;
            int result = syscallRetCarry(SYS_ioctl, fildes, request, &host_r2, 0,0,0,0);
            Dynarmic_current_user_callbacks()->MemoryWrite32(
                guest_r2, host_r2);
            return result;
        }
        case DTRACEHIOC_ADD:
        case DTRACEHIOC_ADDDOF:
        case DTRACEHIOC_REMOVE:
        case 0x80046804: // FIXME?
            return -1;
    }
    {
        static std::mutex warnMutex;
        static std::unordered_set<u32> loggedRequests;
        bool shouldLog = false;
        {
            std::lock_guard<std::mutex> lock(warnMutex);
            if (loggedRequests.size() < 128 &&
                    loggedRequests.insert(request).second) {
                shouldLog = true;
            }
        }
        if (shouldLog) {
            fprintf(stderr,
                "LC32: unhandled ioctl request 0x%x (fd=%d), returning ENOTTY\n",
                request, fildes);
        }
    }
    return return_with_carry_direct(ENOTTY, true);
}

int guest_pthread_sigmask(int how, u32 guest_set, u32 guest_oldset) {
    return GuestThreadSigmask(how, guest_set, guest_oldset);
}

ssize_t guest_readlink(u32 guest_pathname, u32 guest_buf, size_t bufsiz) {
    char copied_path[PATH_MAX];
    char host_pathname[PATH_MAX];
    int error = LC32CopyGuestCString(guest_pathname, copied_path);
    if(error == 0 && copied_path[0] == '\0') {
        error = ENOENT;
    }
    if(error == 0 && !sharedHandle.fs->pathGuestToHost(
            copied_path, host_pathname)) {
        error = errno != 0 ? errno : EINVAL;
    }
    if(error != 0) {
        return return_with_carry_direct(error, true);
    }

    /* readlink does not terminate its output. Stage a complete target so
     * reverse mount translation never examines uninitialized bytes. */
    std::array<char, PATH_MAX + 1> hostTarget = {};
    const int hostResult = syscallRetCarry(
        SYS_readlink, host_pathname, hostTarget.data(), PATH_MAX,
        0, 0, 0, 0);
    if(threadHandle.cpsr->hasCarry()) {
        return hostResult;
    }
    if(hostResult < 0 || hostResult > PATH_MAX) {
        return return_with_carry_direct(EIO, true);
    }
    hostTarget[static_cast<size_t>(hostResult)] = '\0';

    std::array<char, PATH_MAX> guestTarget = {};
    const char *visibleTarget = hostTarget.data();
    if(hostTarget[0] == '/') {
        errno = 0;
        if(!sharedHandle.fs->pathHostToGuest(
                hostTarget.data(), guestTarget.data())) {
            return return_with_carry_direct(
                errno != 0 ? errno : EINVAL, true);
        }
        visibleTarget = guestTarget.data();
    }

    const size_t copyLength = std::min(bufsiz, strlen(visibleTarget));
    if(copyLength != 0 && !write_guest_memory_with_permissions(
            guest_buf, visibleTarget, copyLength, PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return return_with_carry_direct(
        static_cast<int>(copyLength), false);
}

int guest_munmap(u32 guest_addr, size_t len) {
    int result = Dynarmic_munmap(guest_addr, len);
    if(result == -1) {
        threadHandle.cpsr->setCarry(true);
        return errno;
    }
    return result;
}

int guest_mprotect(u32 guest_addr, size_t len, int prot) {
    int result = Dynarmic_mprotect(guest_addr, len, prot);
    if(result == -1) {
        threadHandle.cpsr->setCarry(true);
        return errno;
    }
    return result;
}

/* The armv7 flock layout is 24 bytes.  Spell it out rather than passing the
 * guest object through as struct flock: that happens to have the same layout
 * today, while the adjacent timespec grows from 8 to 16 bytes on arm64. */
struct GuestFlock {
    int64_t start;
    int64_t length;
    int32_t pid;
    int16_t type;
    int16_t whence;
};

struct GuestFlockTimeout {
    GuestFlock lock;
    timespec_32 timeout;
};

struct HostFlockTimeout {
    struct flock lock;
    struct timespec timeout;
};

static_assert(sizeof(GuestFlock) == 24,
    "unexpected armv7 flock layout");
static_assert(sizeof(GuestFlockTimeout) == 32,
    "unexpected armv7 flocktimeout layout");
static_assert(offsetof(GuestFlockTimeout, timeout) == 24,
    "unexpected armv7 flocktimeout padding");

static struct flock HostFlockFromGuest(const GuestFlock &guest) {
    struct flock host = {};
    host.l_start = guest.start;
    host.l_len = guest.length;
    host.l_pid = guest.pid;
    host.l_type = guest.type;
    host.l_whence = guest.whence;
    return host;
}

static GuestFlock GuestFlockFromHost(const struct flock &host) {
    return {
        host.l_start,
        host.l_len,
        host.l_pid,
        host.l_type,
        host.l_whence,
    };
}

static int GuestFcntlSetLock(
        int fildes, int command, u32 guestArgument) {
    const bool hasTimeout = command == F_SETLKWTIMEOUT ||
        command == F_OFD_SETLKWTIMEOUT;
    GuestFlock guestLock = {};
    HostFlockTimeout hostTimeout = {};
    void *hostArgument = &hostTimeout.lock;

    if(hasTimeout) {
        GuestFlockTimeout guestTimeout = {};
        if(!read_guest_memory_with_permissions(
                guestArgument, &guestTimeout, sizeof(guestTimeout),
                PROT_READ)) {
            return return_with_carry_direct(EFAULT, true);
        }
        guestLock = guestTimeout.lock;
        hostTimeout.timeout.tv_sec = guestTimeout.timeout.tv_sec;
        hostTimeout.timeout.tv_nsec = guestTimeout.timeout.tv_nsec;
    } else if(!read_guest_memory_with_permissions(
            guestArgument, &guestLock, sizeof(guestLock), PROT_READ)) {
        return return_with_carry_direct(EFAULT, true);
    }
    hostTimeout.lock = HostFlockFromGuest(guestLock);

    const auto invoke = [&] {
        return syscallRetCarry(
            SYS_fcntl, fildes, command, hostArgument,
            0, 0, 0, 0);
    };
    if(command == F_SETLKW || command == F_SETLKWTIMEOUT ||
            command == F_OFD_SETLKW ||
            command == F_OFD_SETLKWTIMEOUT) {
        return debugger_aware_host_wait(
            invoke, return_with_carry_direct(EINTR, true));
    }
    return invoke();
}

static int GuestFcntlGetLock(
        int fildes, int command, u32 guestArgument) {
    GuestFlock guestLock = {};
    if(!read_guest_memory_with_permissions(
            guestArgument, &guestLock, sizeof(guestLock), PROT_READ)) {
        return return_with_carry_direct(EFAULT, true);
    }

    struct flock hostLock = HostFlockFromGuest(guestLock);
    const int result = syscallRetCarry(
        SYS_fcntl, fildes, command, &hostLock,
        0, 0, 0, 0);
    if(threadHandle.cpsr->hasCarry()) return result;

    guestLock = GuestFlockFromHost(hostLock);
    if(!write_guest_memory_with_permissions(
            guestArgument, &guestLock, sizeof(guestLock), PROT_WRITE)) {
        return return_with_carry_direct(EFAULT, true);
    }
    return result;
}

int guest_fcntl(int fildes, int cmd, u32 guest_r2) {
    switch (cmd) {
        // r2 is null or is a literal
        case F_DUPFD:
#ifdef F_DUPFD_CLOEXEC
        case F_DUPFD_CLOEXEC:
#endif
        {
            std::lock_guard<std::mutex> lock(
                guestAesFileDescriptorsMutex);
            const bool duplicateIsAes =
                guestAesFileDescriptors.count(fildes) != 0;
            const int result = syscallRetCarry(
                SYS_fcntl, fildes, cmd, guest_r2,
                0, 0, 0, 0);
            if (!threadHandle.cpsr->hasCarry() &&
                    result >= 0 && duplicateIsAes) {
                guestAesFileDescriptors.insert(result);
            }
            return result;
        }
        case F_GETFD:
        case F_SETFD:
        case F_GETFL:
        case F_SETFL:
        case F_GETOWN:
        case F_SETOWN:
        case F_RDAHEAD:
        case F_NOCACHE:
        case F_SETCONFINED:
        case F_GETCONFINED:
            return syscallRetCarry(SYS_fcntl, fildes, cmd, guest_r2, 0,0,0,0);
        case F_SETLK:
        case F_SETLKW:
        case F_SETLKWTIMEOUT:
        case F_OFD_SETLK:
        case F_OFD_SETLKW:
        case F_OFD_SETLKWTIMEOUT:
            return GuestFcntlSetLock(fildes, cmd, guest_r2);
        case F_GETLK:
        case F_GETLKPID:
        case F_OFD_GETLK:
        case F_OFD_GETLKPID:
            return GuestFcntlGetLock(fildes, cmd, guest_r2);
        case F_FULLFSYNC:
        case F_BARRIERFSYNC:
            return debugger_aware_host_wait(
                [&] {
                    return syscallRetCarry(
                        SYS_fcntl, fildes, cmd,
                        guest_r2, 0, 0, 0, 0);
                },
                return_with_carry_direct(EINTR, true));
        case F_SETNOSIGPIPE:
        case F_SINGLE_WRITER: {
            const int result = syscallRetCarry(
                SYS_fcntl, fildes, cmd, guest_r2, 0, 0, 0, 0);
            if (threadHandle.cpsr->hasCarry() &&
                    (result == EINVAL || result == ENOTSUP ||
                     result == EOPNOTSUPP || result == ENOSYS)) {
                return return_with_carry_direct(0, false);
            }
            return result;
        }
        case F_GETNOSIGPIPE: {
            const int result = syscallRetCarry(
                SYS_fcntl, fildes, cmd, 0, 0, 0, 0, 0);
            if (threadHandle.cpsr->hasCarry() &&
                    (result == EINVAL || result == ENOTSUP ||
                     result == EOPNOTSUPP || result == ENOSYS)) {
                return return_with_carry_direct(0, false);
            }
            return result;
        }
        case F_GETPROTECTIONCLASS:
            return return_with_carry_direct(0, false);
        case F_SETPROTECTIONCLASS: {
            int dpclass = static_cast<int>(guest_r2);
            if (dpclass == PROTECTION_CLASS_A ||
                    dpclass == PROTECTION_CLASS_B) {
                dpclass = PROTECTION_CLASS_C;
            }
            const int result = syscallRetCarry(
                SYS_fcntl, fildes, cmd, dpclass, 0, 0, 0, 0);
            if (threadHandle.cpsr->hasCarry() &&
                    (result == EINVAL || result == ENOTSUP ||
                     result == EOPNOTSUPP || result == ENOSYS)) {
                return return_with_carry_direct(0, false);
            }
            return result;
        }
        case F_ADDFILESIGS:
        case F_ADDFILESIGS_RETURN:
        {
            /* Decode dyld's 32-bit ABI so an incomplete guest structure is
             * rejected even though its signature inputs are not forwarded. */
            struct GuestFSignatures {
                int64_t fileStart;
                u32 blobStart;
                u32 blobSize;
            } guestSignatures = {};
            static_assert(sizeof(guestSignatures) == 16,
                "unexpected guest fsignatures layout");
            if(!read_guest_memory_with_permissions(
                    guest_r2, &guestSignatures,
                    sizeof(guestSignatures), PROT_READ)) {
                return return_with_carry_direct(EFAULT, true);
            }

            /* Guest images are translated by Dynarmic and are never mapped
             * executable by the host, so attaching their signatures to the
             * native process has no benefit. It can also associate another
             * platform-main-binary signature with the host pmap and panic the
             * kernel when its address-space layout differs. The one signature
             * registration needed by FairPlay is performed separately for the
             * main ARM32 image in LC32MapFile before mremap_encrypted.
             *
             * Validate the descriptor for both dyld registration commands.
             * Only F_ADDFILESIGS_RETURN writes coverage back; the older
             * F_ADDFILESIGS (used by legacy libraries) is input-only.
             * Leave the host kernel's signatures untouched. */
            struct stat fileStatus = {};
            if(fstat(fildes, &fileStatus) == -1) {
                const int savedErrno = errno;
                return return_with_carry_direct(
                    savedErrno == 0 ? EIO : savedErrno, true);
            }
            if(fileStatus.st_size < 0) {
                return return_with_carry_direct(EIO, true);
            }
            if(cmd == F_ADDFILESIGS) {
                return return_with_carry_direct(0, false);
            }

            /* The returned off_t is the first field in both ABI layouts. */
            guestSignatures.fileStart = fileStatus.st_size;
            if(!write_guest_memory_with_permissions(
                    guest_r2, &guestSignatures.fileStart,
                    sizeof(guestSignatures.fileStart), PROT_WRITE)) {
                return return_with_carry_direct(EFAULT, true);
            }
            return return_with_carry_direct(0, false);
        }
        case F_CHECK_LV:
            return 0;
        // r2 is a pointer
        case F_GETPATH:
        case F_GETPATH_NOFIRMLINK: {
            char host_r2[PATH_MAX] = {};
            int result = syscallRetCarry(SYS_fcntl, fildes, cmd, host_r2, 0,0,0,0);
            if(threadHandle.cpsr->hasCarry() && cmd == F_GETPATH_NOFIRMLINK &&
                    (result == EINVAL || result == ENOTSUP || result == ENOSYS)) {
                result = syscallRetCarry(SYS_fcntl, fildes, F_GETPATH, host_r2, 0,0,0,0);
            }
            if(threadHandle.cpsr->hasCarry()) {
                return result;
            }
            char translated_r2[PATH_MAX];
            if(!sharedHandle.fs->pathHostToGuest(host_r2, translated_r2)) {
                const int error = errno != 0 ? errno : EINVAL;
                return return_with_carry_direct(error, true);
            }
            const size_t translated_size = strlen(translated_r2) + 1;
            if(!write_guest_memory_with_permissions(
                    guest_r2, translated_r2, translated_size,
                    PROT_WRITE)) {
                return return_with_carry_direct(EFAULT, true);
            }
            return result;
        }
        case F_PREALLOCATE: {
            fstore_t host_r2 = {};
            if (!read_guest_memory_with_permissions(
                    guest_r2, &host_r2, sizeof(host_r2), PROT_READ)) {
                return return_with_carry_direct(EFAULT, true);
            }
            const int result = debugger_aware_host_wait(
                [&] {
                    return syscallRetCarry(
                        SYS_fcntl, fildes, cmd,
                        &host_r2, 0, 0, 0, 0);
                },
                return_with_carry_direct(EINTR, true));
            if (!threadHandle.cpsr->hasCarry() && result == 0) {
                if (!write_guest_memory_with_permissions(
                        guest_r2, &host_r2, sizeof(host_r2), PROT_WRITE)) {
                    return return_with_carry_direct(EFAULT, true);
                }
            }
            return result;
        }
        case F_SETSIZE: {
            off_t host_r2 =
                Dynarmic_current_user_callbacks()->MemoryRead64(guest_r2);
            return debugger_aware_host_wait(
                [&] {
                    return syscallRetCarry(
                        SYS_fcntl, fildes, cmd,
                        &host_r2, 0, 0, 0, 0);
                },
                return_with_carry_direct(EINTR, true));
        }
        case F_RDADVISE: {
            struct radvisory host_r2;
            Dynarmic_mem_1read(guest_r2, sizeof(struct radvisory), (char *)&host_r2);
            return syscallRetCarry(SYS_fcntl, fildes, cmd, &host_r2, 0,0,0,0);
        }
        //case F_READBOOTSTRAP:
        //case F_WRITEBOOTSTRAP:

        case F_LOG2PHYS: {
            struct log2phys host_r2;
            Dynarmic_mem_1read(guest_r2, sizeof(struct log2phys), (char *)&host_r2);
            int result = syscallRetCarry(SYS_fcntl, fildes, cmd, &host_r2, 0,0,0,0);
            Dynarmic_mem_1write(guest_r2, sizeof(struct log2phys), (char *)&host_r2);
            return result;
        }
        default: {
            static std::mutex warnMutex;
            static std::unordered_set<int> loggedCommands;
            bool shouldLog = false;
            {
                std::lock_guard<std::mutex> lock(warnMutex);
                if (loggedCommands.size() < 128 &&
                        loggedCommands.insert(cmd).second) {
                    shouldLog = true;
                }
            }
            if (shouldLog) {
                fprintf(stderr,
                    "LC32: unhandled fcntl command %d (fd=%d), returning EINVAL\n",
                    cmd, fildes);
            }
            return return_with_carry_direct(EINVAL, true);
        }
    }
}

int guest_proc_info(int callnum, int pid, int flavor, uint64_t arg, u32 guest_buffer, int buffersize) {
    if (buffersize < 0) {
        return return_with_carry_direct(EINVAL, true);
    }
    if (buffersize == 0) {
        return syscallRetCarry(SYS_proc_info, callnum, pid, flavor, arg, nullptr, 0, 0);
    }
    if (guest_buffer == 0) {
        return return_with_carry_direct(EFAULT, true);
    }
    if (static_cast<size_t>(buffersize) > LC32MaximumSysctlStagingBytes) {
        return return_with_carry_direct(ENOMEM, true);
    }
    std::vector<char> host_buffer(static_cast<size_t>(buffersize), 0);
    int result = syscallRetCarry(
        SYS_proc_info, callnum, pid, flavor, arg,
        host_buffer.data(), buffersize, 0);
    if (!threadHandle.cpsr->hasCarry() && result > 0) {
        if (callnum == 2 && flavor == PROC_PIDT_SHORTBSDINFO &&
                buffersize >= static_cast<int>(sizeof(proc_bsdshortinfo))) {
            auto *info = reinterpret_cast<proc_bsdshortinfo *>(
                host_buffer.data());
            info->pbsi_flags &= ~0x10u; // unset PROC_FLAG_LP64
        } else if (callnum == 2 && flavor == PROC_PIDPATHINFO) {
            host_buffer[static_cast<size_t>(buffersize - 1)] = '\0';
            char guest_path[PATH_MAX] = {};
            if (sharedHandle.fs != nullptr &&
                    sharedHandle.fs->pathHostToGuest(
                        host_buffer.data(), guest_path)) {
                const size_t guestLen = strnlen(guest_path, sizeof(guest_path) - 1);
                const size_t copyLen = std::min<size_t>(
                    guestLen + 1, static_cast<size_t>(buffersize));
                std::fill(host_buffer.begin(), host_buffer.end(), 0);
                memcpy(host_buffer.data(), guest_path, copyLen);
                host_buffer[static_cast<size_t>(buffersize - 1)] = '\0';
                result = return_with_carry_direct(
                    static_cast<int>(std::min<size_t>(
                        guestLen, static_cast<size_t>(buffersize - 1))),
                    false);
            }
        }
        const size_t writeLen = static_cast<size_t>(buffersize);
        if (!write_guest_memory_with_permissions(
                guest_buffer, host_buffer.data(), writeLen, PROT_WRITE)) {
            return return_with_carry_direct(EFAULT, true);
        }
    }
    return result;
}

int guest_mach_timebase_info(u32 guest_info) {
    struct mach_timebase_info host_info;
    int result = mach_timebase_info(&host_info);
    Dynarmic_mem_1write(guest_info, sizeof(host_info), (char *)&host_info);
    return result;
}

kern_return_t guest_host_create_mach_voucher_trap(mach_port_name_t host, u32 guest_recipes, int recipes_size, u32 guest_voucher) {
    // array of bytes
    mach_voucher_attr_raw_recipe_array_t host_recipes = (mach_voucher_attr_raw_recipe_array_t)malloc(recipes_size);
    Dynarmic_mem_1read(guest_recipes, recipes_size, (char *)host_recipes);
    mach_port_name_t host_voucher;
    kern_return_t result = host_create_mach_voucher_trap(host, host_recipes, recipes_size, &host_voucher);
    Dynarmic_current_user_callbacks()->MemoryWrite32(
        guest_voucher, host_voucher);
    return result;
}

kern_return_t guest_mach_voucher_extract_attr_recipe_trap(
        mach_port_name_t voucher,
        mach_voucher_attr_key_t key,
        u32 guest_recipe,
        u32 guest_recipe_size) {
    mach_msg_type_number_t recipe_capacity = 0;
    if (Dynarmic_mem_1read(
            guest_recipe_size, sizeof(recipe_capacity),
            reinterpret_cast<char *>(&recipe_capacity)) != 0) {
        return KERN_MEMORY_ERROR;
    }

    if (recipe_capacity >
            MACH_VOUCHER_ATTR_MAX_RAW_RECIPE_ARRAY_SIZE) {
        return MIG_ARRAY_TOO_LARGE;
    }

    std::vector<uint8_t> recipe(std::max<size_t>(recipe_capacity, 1));
    if (recipe_capacity != 0 &&
            Dynarmic_mem_1read(
                guest_recipe, recipe_capacity,
                reinterpret_cast<char *>(recipe.data())) != 0) {
        return KERN_MEMORY_ERROR;
    }

    mach_msg_type_number_t recipe_size = recipe_capacity;
    kern_return_t result = mach_voucher_extract_attr_recipe_trap(
        voucher, key, recipe.data(), &recipe_size);
    if (result != KERN_SUCCESS) {
        return result;
    }
    if (recipe_size > recipe_capacity) {
        return MIG_ARRAY_TOO_LARGE;
    }
    if (recipe_size != 0 &&
            Dynarmic_mem_1write(
                guest_recipe, recipe_size,
                reinterpret_cast<char *>(recipe.data())) != 0) {
        return KERN_MEMORY_ERROR;
    }
    if (Dynarmic_mem_1write(
            guest_recipe_size, sizeof(recipe_size),
            reinterpret_cast<char *>(&recipe_size)) != 0) {
        return KERN_MEMORY_ERROR;
    }
    return result;
}

kern_return_t guest_mach_generate_activity_id(
        mach_port_name_t target, int count, u32 guest_activity_ids) {
    if (count < 0 || count > MACH_ACTIVITY_ID_COUNT_MAX) {
        return KERN_INVALID_ARGUMENT;
    }

    std::array<uint64_t, MACH_ACTIVITY_ID_COUNT_MAX> activity_ids = {};
    kern_return_t result = mach_generate_activity_id(
        target, count, count == 0 ? nullptr : activity_ids.data());
    if (result == KERN_SUCCESS && count != 0 &&
            Dynarmic_mem_1write(
                guest_activity_ids,
                static_cast<size_t>(count) * sizeof(activity_ids[0]),
                reinterpret_cast<char *>(activity_ids.data())) != 0) {
        return KERN_MEMORY_ERROR;
    }
    return result;
}

kern_return_t guest_mk_timer_cancel(
        mach_port_name_t timer, u32 guest_result_time) {
    uint64_t result_time = 0;
    kern_return_t result = mk_timer_cancel(
        timer, guest_result_time == 0 ? nullptr : &result_time);
    if (result == KERN_SUCCESS && guest_result_time != 0 &&
            Dynarmic_mem_1write(
                guest_result_time, sizeof(result_time),
                reinterpret_cast<char *>(&result_time)) != 0) {
        return KERN_FAILURE;
    }
    return result;
}

static bool GuestVmRangeHasMappingLocked(
        u64 address, u64 size) {
    if (sharedHandle.memory == nullptr || size == 0 ||
            (address & DYN_PAGE_MASK) != 0 ||
            (size & DYN_PAGE_MASK) != 0 ||
            !GuestAddressRangeIsValid32(address, size)) {
        return false;
    }

    khash_t(memory) *memory = sharedHandle.memory;
    const u64 end = address + size;
    for (u64 page = address; page < end;
            page += DYN_PAGE_SIZE) {
        if (kh_get(memory, memory, page) != kh_end(memory)) {
            return true;
        }
    }
    return false;
}

kern_return_t guest__kernelrpc_mach_vm_protect_trap(
        mach_port_name_t target, mach_vm_address_t address, mach_vm_size_t size,
        boolean_t setMaximum, vm_prot_t protection) {
    if(target != mach_task_self()) return KERN_INVALID_ARGUMENT;
    if(!GuestProtectionIsValid(protection)) return KERN_INVALID_ARGUMENT;
    if(!GuestAddressRangeIsValid32(address, size)) return KERN_INVALID_ADDRESS;
    if(!size) return KERN_SUCCESS;
    const u64 start = address & ~u64(DYN_PAGE_MASK);
    const u64 end = (address + size + DYN_PAGE_MASK) & ~u64(DYN_PAGE_MASK);
    if(setMaximum) {
        return GuestVmSetMaxProtection(start, end, protection);
    }
    if(Dynarmic_mprotect(start, end - start, protection) == 0) return KERN_SUCCESS;
    if(errno == ENOMEM) return KERN_INVALID_ADDRESS;
    return KERN_PROTECTION_FAILURE;
}

kern_return_t guest__kernelrpc_mach_vm_allocate_trap(u32 target, u32 guest_address, mach_vm_size_t size, int flags) {
    if (target != mach_task_self()) {
        return KERN_FAILURE;
    }

    const bool anywhere = (flags & VM_FLAGS_ANYWHERE) != 0;
    const bool overwrite = (flags & VM_FLAGS_OVERWRITE) != 0;
    uint64_t suppliedAddress = 0;
    if (!read_guest_memory_with_permissions(
            guest_address, &suppliedAddress,
            sizeof(suppliedAddress), PROT_READ)) {
        return KERN_INVALID_ADDRESS;
    }

    if (size == 0) {
        suppliedAddress = 0;
        return write_guest_memory_with_permissions(
                guest_address, &suppliedAddress,
                sizeof(suppliedAddress), PROT_WRITE)
            ? KERN_SUCCESS : KERN_INVALID_ADDRESS;
    }
    if (size > UINT64_MAX - DYN_PAGE_MASK) {
        return KERN_NO_SPACE;
    }

    const u64 allocationSize =
        (size + DYN_PAGE_MASK) & ~u64(DYN_PAGE_MASK);
    const u64 requestedAddress64 = anywhere ? 0 :
        suppliedAddress & ~u64(DYN_PAGE_MASK);
    if (!GuestAddressRangeIsValid32(
            requestedAddress64, allocationSize)) {
        return KERN_NO_SPACE;
    }
    const u32 requestedAddress =
        static_cast<u32>(requestedAddress64);

    u32 result;
    if (!anywhere && !overwrite) {
        /*
         * Unlike mmap(MAP_FIXED), fixed-address vm_allocate does not replace
         * existing mappings unless VM_FLAGS_OVERWRITE was explicitly passed.
         * Keep the collision preflight and mapping atomic so another native
         * guest thread cannot claim a page between the two operations.
         */
        std::lock_guard<std::recursive_mutex> lock(guestVmMutex);
        if (GuestVmRangeHasMappingLocked(
                requestedAddress, allocationSize)) {
            return KERN_NO_SPACE;
        }
        result = Dynarmic_mmap(
            requestedAddress, allocationSize,
            PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED,
            -1, 0, DYN_PAGE_MASK,
            (flags & VM_FLAGS_PURGABLE) != 0);
    } else {
        result = Dynarmic_mmap(
            requestedAddress, allocationSize,
            PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS |
                (anywhere ? 0 : MAP_FIXED),
            -1, 0, DYN_PAGE_MASK,
            (flags & VM_FLAGS_PURGABLE) != 0);
    }
    if (result == -1) {
        return KERN_NO_SPACE;
    }
    const uint64_t resultAddress = result;
    return write_guest_memory_with_permissions(
            guest_address, &resultAddress,
            sizeof(resultAddress), PROT_WRITE)
        ? KERN_SUCCESS : KERN_INVALID_ADDRESS;
}

kern_return_t guest__kernelrpc_mach_vm_purgable_control_trap(
        mach_port_name_t target, mach_vm_offset_t guest_address,
        vm_purgable_t control, u32 guest_state) {
    if (target != mach_task_self()) {
        return MACH_SEND_INVALID_DEST;
    }

    int state = 0;
    if (!read_guest_memory_with_permissions(
            guest_state, &state, sizeof(state), PROT_READ)) {
        return KERN_INVALID_ADDRESS;
    }
    if (control != VM_PURGABLE_SET_STATE &&
            control != VM_PURGABLE_GET_STATE &&
            control != VM_PURGABLE_PURGE_ALL) {
        return KERN_INVALID_ARGUMENT;
    }

    kern_return_t result = KERN_FAILURE;
    if (control == VM_PURGABLE_PURGE_ALL) {
        /* XNU ignores the address for this process-wide operation.  In
         * particular, callers are permitted to pass zero or a value that is
         * not a mapped guest address. */
        result = _kernelrpc_mach_vm_purgable_control_trap(
            mach_task_self(), 0, control, &state);
    } else {
        if (guest_address > UINT32_MAX) {
            return KERN_INVALID_ADDRESS;
        }

        std::lock_guard<std::recursive_mutex> lock(guestVmMutex);
        const u64 guestPageAddress =
            guest_address & ~u64(DYN_PAGE_MASK);
        khash_t(memory) *memory = sharedHandle.memory;
        if (memory == nullptr) {
            return KERN_INVALID_ADDRESS;
        }
        const khiter_t iterator = kh_get(
            memory, memory, guestPageAddress);
        if (iterator == kh_end(memory)) {
            return KERN_INVALID_ADDRESS;
        }
        const t_memory_page page = kh_value(memory, iterator);
        if (page == nullptr || page->addr == nullptr) {
            return KERN_INVALID_ADDRESS;
        }

        const mach_vm_address_t hostAddress =
            reinterpret_cast<mach_vm_address_t>(page->addr) +
            (guest_address & DYN_PAGE_MASK);
        result = _kernelrpc_mach_vm_purgable_control_trap(
            mach_task_self(), hostAddress, control, &state);
    }
    if (result == KERN_SUCCESS &&
            !write_guest_memory_with_permissions(
                guest_state, &state, sizeof(state), PROT_WRITE)) {
        result = KERN_INVALID_ADDRESS;
    }
    return result;
}

kern_return_t guest__kernelrpc_mach_port_construct_trap(mach_port_name_t target, u32 guest_options, u64 context, u32 guest_name) {
    mach_port_options_t host_options;
    mach_port_name_t host_name;
    Dynarmic_mem_1read(guest_options, sizeof(host_options), (char *)&host_options);
    kern_return_t result = _kernelrpc_mach_port_construct_trap(target, &host_options, context, &host_name);
    Dynarmic_current_user_callbacks()->MemoryWrite32(
        guest_name, host_name);
    return result;
}

kern_return_t guest__kernelrpc_mach_port_allocate_trap(mach_port_name_t target, mach_port_right_t right, u32 guest_name) {
    mach_port_name_t host_name;
    kern_return_t result = _kernelrpc_mach_port_allocate_trap(target, right, &host_name);
    Dynarmic_current_user_callbacks()->MemoryWrite32(
        guest_name, host_name);
    return result;
}

kern_return_t guest__kernelrpc_mach_vm_map_trap(mach_port_name_t target, u32 guest_address, mach_vm_size_t size, mach_vm_offset_t mask, int flags, vm_prot_t cur_protection) {
    if (target != mach_task_self()) {
        return KERN_FAILURE;
    }
    if (!GuestProtectionIsValid(cur_protection)) {
        return KERN_INVALID_ARGUMENT;
    }
    uint64_t suppliedAddress = 0;
    if (!read_guest_memory_with_permissions(
            guest_address, &suppliedAddress,
            sizeof(suppliedAddress), PROT_READ)) {
        return KERN_INVALID_ADDRESS;
    }

    if (size == 0) {
        return KERN_SUCCESS;
    }
    if (size > UINT64_MAX - DYN_PAGE_MASK) {
        return KERN_NO_SPACE;
    }
    const u64 allocationSize =
        (size + DYN_PAGE_MASK) & ~u64(DYN_PAGE_MASK);
    const u64 alignment = mask ? (mask | DYN_PAGE_MASK) : DYN_PAGE_MASK;
    if (alignment & (alignment + 1)) {
        return KERN_INVALID_ARGUMENT;
    }

    const bool anywhere = (flags & VM_FLAGS_ANYWHERE) != 0;
    const bool overwrite = (flags & VM_FLAGS_OVERWRITE) != 0;
    const u64 requestedAddress64 = anywhere
        ? 0
        : (suppliedAddress & ~u64(DYN_PAGE_MASK));
    if (!GuestAddressRangeIsValid32(requestedAddress64, allocationSize)) {
        return KERN_NO_SPACE;
    }
    const u32 requestedAddress = static_cast<u32>(requestedAddress64);

    u32 result = UINT32_MAX;
    if (!anywhere && !overwrite) {
        std::lock_guard<std::recursive_mutex> lock(guestVmMutex);
        if (GuestVmRangeHasMappingLocked(requestedAddress, allocationSize)) {
            return KERN_NO_SPACE;
        }
        result = Dynarmic_mmap(
            requestedAddress, allocationSize, cur_protection,
            MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED,
            -1, 0, alignment,
            (flags & VM_FLAGS_PURGABLE) != 0);
    } else {
        result = Dynarmic_mmap(
            requestedAddress, allocationSize, cur_protection,
            MAP_PRIVATE | MAP_ANONYMOUS | (anywhere ? 0 : MAP_FIXED),
            -1, 0, alignment,
            (flags & VM_FLAGS_PURGABLE) != 0);
    }
    if (result == UINT32_MAX) {
        return KERN_NO_SPACE;
    }
    const uint64_t resultAddress = result;
    if (!write_guest_memory_with_permissions(
            guest_address, &resultAddress,
            sizeof(resultAddress), PROT_WRITE)) {
        (void)Dynarmic_munmap(result, allocationSize);
        return KERN_INVALID_ADDRESS;
    }
    return KERN_SUCCESS;
}

kern_return_t guest__kernelrpc_mach_vm_deallocate_trap(u32 target, vm_address_t address, mach_vm_size_t size) {
    if (target != mach_task_self()) {
        return KERN_FAILURE;
    }
    if (size == 0) {
        return KERN_SUCCESS;
    }
    if (size > UINT64_MAX - address) {
        return KERN_INVALID_ARGUMENT;
    }
    const u64 end = static_cast<u64>(address) + size;
    if (end > (UINT64_C(1) << 32) ||
            end > UINT64_MAX - DYN_PAGE_MASK) {
        return KERN_INVALID_ADDRESS;
    }
    /*
     * mach_vm_deallocate rounds an arbitrary byte range out to VM pages.
     * This matters for OOL MIG arrays such as task_threads: callers release
     * count * sizeof(mach_port_t), not the page-rounded backing allocation.
     */
    const u64 alignedAddress =
        static_cast<u64>(address) & ~u64(DYN_PAGE_MASK);
    const u64 alignedEnd =
        (end + DYN_PAGE_MASK) & ~u64(DYN_PAGE_MASK);
    return Dynarmic_munmap(
        alignedAddress, alignedEnd - alignedAddress) == 0
        ? KERN_SUCCESS
        : KERN_FAILURE;
}

int guest_abort_with_payload(u32 reason_namespace, u64 reason_code, u32 guest_payload, u32 payload_size, u32 guest_reason_string, u64 reason_flags) {
    GuestAbortMetadata metadata;
    metadata.valid = true;
    metadata.reasonNamespace = reason_namespace;
    metadata.reasonCode = reason_code;
    metadata.payloadSize = payload_size;
    metadata.reasonFlags = reason_flags;
    metadata.reason = CopyGuestCStringForCrash(
        guest_reason_string, 16 * 1024);
    pendingGuestAbortMetadata = std::move(metadata);

    fprintf(stderr,
        "abort_with_payload called with namespace=0x%x, "
        "code=0x%llx, payload=0x%08x/0x%x, flags=0x%llx, "
        "reason=%s\n",
        reason_namespace,
        static_cast<unsigned long long>(reason_code),
        guest_payload, payload_size,
        static_cast<unsigned long long>(reason_flags),
        pendingGuestAbortMetadata.reason.empty()
            ? "(none)"
            : pendingGuestAbortMetadata.reason.c_str());
    return 0;
}

namespace {

constexpr u32 LC32CryptIDNoEncryption = 0;
constexpr u32 LC32CryptIDAppEncryption = 1;
constexpr u32 LC32CryptIDModelEncryption = 2;
constexpr u32 LC32CryptIDNullEncryption = 0x10;

struct LC32HostVMRegion {
    vm_address_t address = 0;
    vm_size_t size = 0;
    vm_prot_t protection = VM_PROT_NONE;
    vm_prot_t maximumProtection = VM_PROT_NONE;
};

int LC32ErrnoForMachVMResult(kern_return_t result) {
    switch(result) {
        case KERN_INVALID_ADDRESS:
            return EFAULT;
        case KERN_PROTECTION_FAILURE:
            return EACCES;
        case KERN_MEMORY_ERROR:
        case KERN_MEMORY_FAILURE:
            return EIO;
        case KERN_NO_SPACE:
        case KERN_RESOURCE_SHORTAGE:
            return ENOMEM;
        case KERN_INVALID_ARGUMENT:
        default:
            return EINVAL;
    }
}

bool LC32QueryHostVMRegion(
        vm_address_t address, LC32HostVMRegion *result) {
    if(result == nullptr) return false;

    vm_address_t regionAddress = address;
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
    if(objectName != MACH_PORT_NULL) {
        (void)mach_port_deallocate(mach_task_self(), objectName);
    }
    if(regionResult != KERN_SUCCESS ||
            address < regionAddress ||
            address - regionAddress >= regionSize) {
        return false;
    }

    result->address = regionAddress;
    result->size = regionSize;
    result->protection = regionInfo.protection;
    result->maximumProtection = regionInfo.max_protection;
    return true;
}

} // anonymous namespace

int Dynarmic_mremap_encrypted(
        u32 start, u32 length, u32 cryptid,
        u32 cpuType, u32 cpuSubtype,
        const void *hostSource) {
    if((start & DYN_PAGE_MASK) != 0 ||
            !GuestAddressRangeIsValid32(start, length)) {
        return EINVAL;
    }

    switch(cryptid) {
        case LC32CryptIDNoEncryption:
            /* XNU treats an empty LC_ENCRYPTION_INFO as a no-op before
             * looking up the supplied address. */
            return 0;
        case LC32CryptIDAppEncryption:
        case LC32CryptIDModelEncryption:
        case LC32CryptIDNullEncryption:
            break;
        default:
            return EINVAL;
    }

    std::unique_lock<std::recursive_mutex> lock(guestVmMutex);
    khash_t(memory) *memory = sharedHandle.memory;
    if(memory == nullptr) {
        return EFAULT;
    }

    const u64 guestEnd = static_cast<u64>(start) + length;
    const u64 mappedEnd = length == 0
        ? static_cast<u64>(start) + DYN_PAGE_SIZE
        : (guestEnd + DYN_PAGE_MASK) & ~u64(DYN_PAGE_MASK);
    uintptr_t hostStart =
        reinterpret_cast<uintptr_t>(hostSource);
    bool firstPage = hostSource == nullptr;
    for(u64 guestPageAddress = start;
            guestPageAddress < mappedEnd;
            guestPageAddress += DYN_PAGE_SIZE) {
        const khiter_t iterator = kh_get(
            memory, memory, guestPageAddress);
        if(iterator == kh_end(memory)) {
            return EFAULT;
        }
        t_memory_page page = kh_value(memory, iterator);
        if(page == nullptr || page->addr == nullptr) {
            return EFAULT;
        }
        if(length != 0 &&
                cryptid != LC32CryptIDModelEncryption &&
                (page->perms & PROT_EXEC) == 0) {
            return EINVAL;
        }

        if(hostSource == nullptr) {
            const uintptr_t hostPage =
                reinterpret_cast<uintptr_t>(page->addr);
            if(firstPage) {
                hostStart = hostPage;
                firstPage = false;
            } else if(hostPage != hostStart +
                    static_cast<uintptr_t>(
                        guestPageAddress - start)) {
                /* A single native remap must never span unrelated guest
                 * backings merely because their guest addresses are
                 * adjacent. */
                return EINVAL;
            }
        }
    }

    /* A nonzero cryptid with zero length still has to name a mapped vnode in
     * XNU, but it does not install a pager or alter any bytes. The mapped-page
     * validation above preserves the useful part of that contract without
     * creating a zero-sized staging alias. */
    if(length == 0) {
        return 0;
    }

    const uintptr_t hostPageSize = vm_page_size;
    if(hostPageSize == 0 ||
            (hostPageSize & (hostPageSize - 1)) != 0) {
        return EINVAL;
    }
    /* On 16 KiB host pages, 4 KiB-aligned ARM32 ranges start mid-page.
     * Align the staging base down to vm_page_size and slice leadingBytes
     * out after the remap; if XNU rejects the shifted crypto_start, log
     * cleanly and return the kernel error. */
    const uintptr_t hostBase = hostStart & ~(hostPageSize - 1);
    const size_t leadingBytes = hostStart - hostBase;
    if(length > SIZE_MAX - leadingBytes) {
        return EINVAL;
    }
    const size_t protectedLength = leadingBytes + length;
    if(protectedLength > SIZE_MAX - (hostPageSize - 1)) {
        return EINVAL;
    }
    const size_t stagingSize =
        (protectedLength + hostPageSize - 1) & ~(hostPageSize - 1);
    if(hostBase > UINTPTR_MAX - stagingSize) {
        return EINVAL;
    }

    LC32HostVMRegion sourceRegion;
    if(!LC32QueryHostVMRegion(
            static_cast<vm_address_t>(hostBase), &sourceRegion) ||
            sourceRegion.address > hostBase ||
            sourceRegion.size < hostBase - sourceRegion.address ||
            sourceRegion.size - (hostBase - sourceRegion.address) <
                stagingSize) {
        return EFAULT;
    }
    const vm_prot_t stagingRequiredProtection =
        cryptid == LC32CryptIDModelEncryption
            ? VM_PROT_READ
            : VM_PROT_READ | VM_PROT_EXECUTE;
    if((sourceRegion.maximumProtection &
            stagingRequiredProtection) !=
            stagingRequiredProtection) {
        return EACCES;
    }

    std::vector<uint8_t> decryptedBytes;
    try {
        decryptedBytes.resize(length);
    } catch(const std::exception &) {
        return ENOMEM;
    }

    /*
     * Never replace the live guest backing with the protected pager. Besides
     * preserving dyld/debugger writes, the discardable alias retains the
     * original vnode and object offset, which select the license and position
     * the decryption key.
     */
    const bool callerOwnsStagingMapping = hostSource != nullptr;
    vm_address_t stagingAddress = callerOwnsStagingMapping
        ? static_cast<vm_address_t>(hostBase) : 0;
    vm_prot_t stagingProtection = VM_PROT_NONE;
    vm_prot_t stagingMaximumProtection = VM_PROT_NONE;
    kern_return_t vmResult = KERN_SUCCESS;
    if(callerOwnsStagingMapping) {
        stagingProtection = sourceRegion.protection;
        stagingMaximumProtection = sourceRegion.maximumProtection;
    } else {
        vmResult = vm_remap(
            mach_task_self(), &stagingAddress,
            static_cast<vm_size_t>(stagingSize), 0,
            VM_FLAGS_ANYWHERE, mach_task_self(),
            static_cast<vm_address_t>(hostBase), FALSE,
            &stagingProtection, &stagingMaximumProtection,
            VM_INHERIT_NONE);
        if(vmResult != KERN_SUCCESS) {
            return LC32ErrnoForMachVMResult(vmResult);
        }
    }
    const auto releaseStagingMapping = [&] {
        if(!callerOwnsStagingMapping && stagingAddress != 0 && vm_deallocate(
                mach_task_self(), stagingAddress,
                static_cast<vm_size_t>(stagingSize)) != KERN_SUCCESS) {
            fprintf(stderr,
                "LC32: could not release mremap_encrypted staging "
                "mapping at %p\n",
                reinterpret_cast<void *>(stagingAddress));
        }
        stagingAddress = 0;
    };

    if((stagingMaximumProtection &
            stagingRequiredProtection) !=
            stagingRequiredProtection) {
        releaseStagingMapping();
        return EACCES;
    }
    vmResult = vm_protect(
        mach_task_self(), stagingAddress,
        static_cast<vm_size_t>(stagingSize), FALSE,
        stagingRequiredProtection);
    if(vmResult != KERN_SUCCESS) {
        releaseStagingMapping();
        return LC32ErrnoForMachVMResult(vmResult);
    }

    const bool originalCarry = threadHandle.cpsr->hasCarry();
    const int remapResult = syscallRetCarry(
        SYS_mremap_encrypted,
        stagingAddress, protectedLength, cryptid,
        cpuType, cpuSubtype, 0, 0);
    const bool remapFailed = threadHandle.cpsr->hasCarry();
    threadHandle.cpsr->setCarry(originalCarry);
    if(remapFailed) {
        if(leadingBytes != 0) {
            fprintf(stderr,
                "LC32: mremap_encrypted rejected unaligned range "
                "(start=0x%x length=0x%x cryptid=%u leading=%zu): %s\n",
                start, length, cryptid, leadingBytes,
                strerror(remapResult));
        }
        releaseStagingMapping();
        return remapResult;
    }

    /* Fault the protected pager through this task's ordinary RX mapping.
     * A self vm_read_overwrite() takes the out-of-line Mach copy path and can
     * wait indefinitely while FairPlay services the protected object. */
    const auto *protectedBytes = reinterpret_cast<const uint8_t *>(
        stagingAddress + leadingBytes);
    memcpy(decryptedBytes.data(), protectedBytes, length);
    releaseStagingMapping();

    if(ReplaceGuestMemoryRangeWithPrivateCopy(
            start, length, decryptedBytes.data()) != 0) {
        const int savedErrno = errno;
        return savedErrno;
    }
    lock.unlock();
    InvalidateAllGuestJits(start, length);
    return 0;
}

int guest_mremap_encrypted(
        u32 start, u32 length, u32 cryptid,
        u32 cpuType, u32 cpuSubtype) {
    const int error = Dynarmic_mremap_encrypted(
        start, length, cryptid, cpuType, cpuSubtype);
    return return_with_carry_direct(error, error != 0);
}
