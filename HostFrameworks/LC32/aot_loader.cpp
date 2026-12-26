// SPDX-License-Identifier: Apache-2.0
#include "aot_loader.h"
#include "../../include/LC32AotABI.h"

#include <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <mutex>
#include <strings.h>

namespace {

constexpr uint32_t kLC32AotDefaultPieBase = 0x11000000u;
constexpr uint32_t kLC32AotMaxFatSlices = 32u;
constexpr uint32_t kLC32AotMaxLoadCommands = 65536u;
constexpr const char *kLC32AotFrameworkPath =
    "@rpath/LC32AotCode.framework/LC32AotCode";
constexpr const char *kLC32AotHeaderSymbol = "LC32AotGetModuleHeader";

std::mutex gAotLoaderMutex;
void *gAotDylibHandle = nullptr;
std::atomic<const LC32AotModuleHeader *> gActiveModule{nullptr};
std::atomic<uint32_t> gActiveImageBase{0};

bool IsAotDisabledByEnv() {
    const char *env = getenv("LC32_AOT");
    if (env == nullptr || env[0] == '\0') {
        return false;
    }
    return strcasecmp(env, "0") == 0 ||
        strcasecmp(env, "false") == 0 ||
        strcasecmp(env, "no") == 0;
}

uint32_t ConvertUInt32(uint32_t value, bool swap) {
    return swap ? OSSwapInt32(value) : value;
}

uint64_t ConvertUInt64(uint64_t value, bool swap) {
    return swap ? OSSwapInt64(value) : value;
}

uint32_t BaseCPUSubtype(cpu_subtype_t subtype) {
    return static_cast<uint32_t>(subtype) &
        ~static_cast<uint32_t>(CPU_SUBTYPE_MASK);
}

bool RangeFits(uint64_t offset, uint64_t size, uint64_t containerSize) {
    return offset <= containerSize && size <= containerSize - offset;
}

int ARMSubtypePriority(cpu_subtype_t subtype) {
    switch (BaseCPUSubtype(subtype)) {
        case CPU_SUBTYPE_ARM_V7S:
            return 5;
        case CPU_SUBTYPE_ARM_V7:
            return 4;
        case CPU_SUBTYPE_ARM_V6:
            return 3;
        case CPU_SUBTYPE_ARM_ALL:
            return 2;
        default:
            return 1;
    }
}

struct SelectedArmSlice {
    const uint8_t *bytes = nullptr;
    size_t size = 0;
    uint32_t expectedBase = 0;
    bool isPie = false;
};

bool InspectArmSlice(const uint8_t *sliceBytes,
                     size_t sliceSize,
                     cpu_subtype_t expectedSubtype,
                     SelectedArmSlice *outSlice) {
    if (sliceBytes == nullptr || sliceSize < sizeof(mach_header)) {
        return false;
    }

    mach_header header = {};
    memcpy(&header, sliceBytes, sizeof(header));
    if (header.magic != MH_MAGIC || header.cputype != CPU_TYPE_ARM ||
            BaseCPUSubtype(header.cpusubtype) != BaseCPUSubtype(expectedSubtype) ||
            header.ncmds > kLC32AotMaxLoadCommands ||
            header.ncmds > header.sizeofcmds / sizeof(load_command) ||
            header.sizeofcmds > sliceSize - sizeof(header)) {
        return false;
    }

    const bool isPie = (header.flags & MH_PIE) != 0;
    bool foundFirstSegment = false;
    uint32_t firstSegmentVmAddr = 0;

    uint64_t commandOffset = sizeof(header);
    const uint64_t commandsEnd = commandOffset + header.sizeofcmds;
    for (uint32_t index = 0; index < header.ncmds; ++index) {
        if (!RangeFits(commandOffset, sizeof(load_command), commandsEnd)) {
            return false;
        }
        load_command command = {};
        memcpy(&command, sliceBytes + commandOffset, sizeof(command));
        if (command.cmdsize < sizeof(command) ||
                (command.cmdsize % sizeof(uint32_t)) != 0 ||
                !RangeFits(commandOffset, command.cmdsize, commandsEnd)) {
            return false;
        }
        if (command.cmd == LC_SEGMENT) {
            if (command.cmdsize < sizeof(segment_command)) {
                return false;
            }
            segment_command segment = {};
            memcpy(&segment, sliceBytes + commandOffset, sizeof(segment));
            if (strncmp(segment.segname, "__PAGEZERO", 10) != 0 &&
                    !foundFirstSegment) {
                foundFirstSegment = true;
                firstSegmentVmAddr = segment.vmaddr;
            }
        }
        commandOffset += command.cmdsize;
    }

    if (commandOffset != commandsEnd) {
        return false;
    }
    if (!isPie && !foundFirstSegment) {
        return false;
    }

    if (outSlice != nullptr) {
        outSlice->bytes = sliceBytes;
        outSlice->size = sliceSize;
        outSlice->isPie = isPie;
        outSlice->expectedBase = isPie ? kLC32AotDefaultPieBase : firstSegmentVmAddr;
    }
    return true;
}

bool SelectArmSliceFromFile(const uint8_t *fileBytes,
                            size_t fileSize,
                            SelectedArmSlice *outSlice) {
    if (fileBytes == nullptr || outSlice == nullptr || fileSize < sizeof(uint32_t)) {
        return false;
    }

    uint32_t magic = 0;
    memcpy(&magic, fileBytes, sizeof(magic));
    if (magic == MH_MAGIC) {
        if (fileSize < sizeof(mach_header)) {
            return false;
        }
        mach_header header = {};
        memcpy(&header, fileBytes, sizeof(header));
        return InspectArmSlice(fileBytes, fileSize, header.cpusubtype, outSlice);
    }

    const bool fat64 = (magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64);
    const bool fat32 = (magic == FAT_MAGIC || magic == FAT_CIGAM);
    if (!fat32 && !fat64) {
        return false;
    }
    if (fileSize < sizeof(fat_header)) {
        return false;
    }

    const bool swap = (magic == FAT_CIGAM || magic == FAT_CIGAM_64);
    fat_header header = {};
    memcpy(&header, fileBytes, sizeof(header));
    const uint32_t count = ConvertUInt32(header.nfat_arch, swap);
    const size_t entrySize = fat64 ? sizeof(fat_arch_64) : sizeof(fat_arch);
    const uint64_t tableSize =
        sizeof(header) + static_cast<uint64_t>(count) * entrySize;
    if (count == 0 || count > kLC32AotMaxFatSlices || tableSize > fileSize) {
        return false;
    }

    int selectedPriority = 0;
    SelectedArmSlice best = {};
    for (uint32_t index = 0; index < count; ++index) {
        const uint64_t entryOffset =
            sizeof(header) + static_cast<uint64_t>(index) * entrySize;
        cpu_type_t cpuType = 0;
        cpu_subtype_t cpuSubtype = 0;
        uint64_t sliceOffset = 0;
        uint64_t sliceSize = 0;
        if (fat64) {
            fat_arch_64 arch = {};
            memcpy(&arch, fileBytes + entryOffset, sizeof(arch));
            cpuType = static_cast<cpu_type_t>(
                ConvertUInt32(static_cast<uint32_t>(arch.cputype), swap));
            cpuSubtype = static_cast<cpu_subtype_t>(
                ConvertUInt32(static_cast<uint32_t>(arch.cpusubtype), swap));
            sliceOffset = ConvertUInt64(arch.offset, swap);
            sliceSize = ConvertUInt64(arch.size, swap);
        } else {
            fat_arch arch = {};
            memcpy(&arch, fileBytes + entryOffset, sizeof(arch));
            cpuType = static_cast<cpu_type_t>(
                ConvertUInt32(static_cast<uint32_t>(arch.cputype), swap));
            cpuSubtype = static_cast<cpu_subtype_t>(
                ConvertUInt32(static_cast<uint32_t>(arch.cpusubtype), swap));
            sliceOffset = ConvertUInt32(arch.offset, swap);
            sliceSize = ConvertUInt32(arch.size, swap);
        }

        if (!RangeFits(sliceOffset, sliceSize, fileSize)) {
            return false;
        }
        if (cpuType != CPU_TYPE_ARM) {
            continue;
        }

        SelectedArmSlice candidate = {};
        if (!InspectArmSlice(fileBytes + sliceOffset,
                             static_cast<size_t>(sliceSize),
                             cpuSubtype,
                             &candidate)) {
            return false;
        }

        const int priority = ARMSubtypePriority(cpuSubtype);
        if (priority > selectedPriority) {
            best = candidate;
            selectedPriority = priority;
        }
    }

    if (selectedPriority == 0 || best.bytes == nullptr) {
        return false;
    }
    *outSlice = best;
    return true;
}

bool ComputeSHA256(const uint8_t *bytes, size_t size, uint8_t outDigest[CC_SHA256_DIGEST_LENGTH]) {
    if (bytes == nullptr || outDigest == nullptr) {
        return false;
    }
    if (size <= static_cast<size_t>(std::numeric_limits<CC_LONG>::max())) {
        CC_SHA256(bytes, static_cast<CC_LONG>(size), outDigest);
        return true;
    }
    CC_SHA256_CTX ctx;
    if (CC_SHA256_Init(&ctx) != 1) {
        return false;
    }
    size_t offset = 0;
    const size_t maxChunk = static_cast<size_t>(std::numeric_limits<CC_LONG>::max());
    while (offset < size) {
        const size_t remaining = size - offset;
        const size_t chunk = remaining < maxChunk ? remaining : maxChunk;
        if (CC_SHA256_Update(&ctx, bytes + offset, static_cast<CC_LONG>(chunk)) != 1) {
            return false;
        }
        offset += chunk;
    }
    return CC_SHA256_Final(outDigest, &ctx) == 1;
}

bool ConstantTimeEqual(const uint8_t *a, const uint8_t *b, size_t length) {
    uint8_t diff = 0;
    for (size_t i = 0; i < length; ++i) {
        diff |= static_cast<uint8_t>(a[i] ^ b[i]);
    }
    return diff == 0;
}

} // namespace

extern "C" {

bool LC32AotTryLoadFromExecutablePath(const char *execPath) {
    std::lock_guard<std::mutex> lock(gAotLoaderMutex);
    gActiveModule.store(nullptr, std::memory_order_release);
    gActiveImageBase.store(0, std::memory_order_release);

    if (IsAotDisabledByEnv()) {
        return false;
    }
    if (execPath == nullptr || execPath[0] == '\0') {
        return false;
    }

    if (gAotDylibHandle == nullptr) {
        gAotDylibHandle = dlopen(kLC32AotFrameworkPath, RTLD_NOW | RTLD_LOCAL);
        if (gAotDylibHandle == nullptr) {
            // Most IPAs do not bundle a signed AOT framework; fail silently.
            return false;
        }
    }

    void *symbol = dlsym(gAotDylibHandle, kLC32AotHeaderSymbol);
    if (symbol == nullptr) {
        fprintf(stderr, "LC32: AOT framework missing %s symbol\n", kLC32AotHeaderSymbol);
        return false;
    }

    const auto getHeader = reinterpret_cast<LC32AotGetModuleHeaderFn>(symbol);
    const LC32AotModuleHeader *header = getHeader();
    if (header == nullptr) {
        fprintf(stderr, "LC32: AOT module header is null\n");
        return false;
    }
    if (header->magic != LC32_AOT_MAGIC) {
        fprintf(stderr,
                "LC32: AOT module magic mismatch (got=0x%08x, expected=0x%08x)\n",
                header->magic,
                LC32_AOT_MAGIC);
        return false;
    }
    if (header->abi_version != LC32_AOT_ABI_VERSION) {
        fprintf(stderr,
                "LC32: AOT module ABI version mismatch (got=%u, expected=%u)\n",
                header->abi_version,
                LC32_AOT_ABI_VERSION);
        return false;
    }
    if (header->block_count == 0 || header->blocks == nullptr) {
        fprintf(stderr, "LC32: AOT module contains no compiled blocks\n");
        return false;
    }

    const int fd = open(execPath, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        fprintf(stderr, "LC32: AOT failed to open executable '%s'\n", execPath);
        return false;
    }

    struct stat fileInfo = {};
    if (fstat(fd, &fileInfo) != 0 || !S_ISREG(fileInfo.st_mode) ||
            fileInfo.st_size <= 0 ||
            static_cast<uint64_t>(fileInfo.st_size) > std::numeric_limits<size_t>::max()) {
        close(fd);
        fprintf(stderr, "LC32: AOT invalid executable file '%s'\n", execPath);
        return false;
    }

    const size_t fileSize = static_cast<size_t>(fileInfo.st_size);
    void *fileMapping = mmap(nullptr, fileSize, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (fileMapping == MAP_FAILED) {
        fprintf(stderr, "LC32: AOT failed to map executable '%s'\n", execPath);
        return false;
    }

    SelectedArmSlice slice = {};
    const bool sliceOk = SelectArmSliceFromFile(
        static_cast<const uint8_t *>(fileMapping), fileSize, &slice);
    uint8_t digest[CC_SHA256_DIGEST_LENGTH] = {};
    const bool hashOk = sliceOk && ComputeSHA256(slice.bytes, slice.size, digest);
    (void)munmap(fileMapping, fileSize);

    if (!sliceOk) {
        fprintf(stderr, "LC32: AOT could not locate valid ARM32 slice in '%s'\n", execPath);
        return false;
    }
    if (!hashOk) {
        fprintf(stderr, "LC32: AOT failed to compute SHA-256 for '%s'\n", execPath);
        return false;
    }
    if (!ConstantTimeEqual(digest, header->binary_sha256, CC_SHA256_DIGEST_LENGTH)) {
        fprintf(stderr, "LC32: AOT SHA-256 mismatch for '%s'; ignoring AOT module\n", execPath);
        return false;
    }
    const uint32_t expectedIsPie = slice.isPie ? 1u : 0u;
    if (header->is_pie != expectedIsPie) {
        fprintf(stderr,
                "LC32: AOT PIE flag mismatch (module=%u, binary=%u); ignoring AOT module\n",
                header->is_pie,
                expectedIsPie);
        return false;
    }
    if (header->expected_base != slice.expectedBase) {
        fprintf(stderr,
                "LC32: AOT expected_base mismatch (module=0x%08x, binary=0x%08x); ignoring AOT module\n",
                header->expected_base,
                slice.expectedBase);
        return false;
    }

    // Publish base before module pointer with release ordering so lock-free
    // readers observing a non-null module always observe the matching base.
    // Never dlclose an active module while guest threads may execute it.
    gActiveImageBase.store(header->expected_base, std::memory_order_release);
    gActiveModule.store(header, std::memory_order_release);
    fprintf(stderr,
            "LC32: loaded signed AOT module (%u blocks, base=0x%08x)\n",
            header->block_count,
            header->expected_base);
    return true;
}

bool LC32AotVerifyMappedBase(uint32_t mappedBase) {
    const LC32AotModuleHeader *header = gActiveModule.load(std::memory_order_acquire);
    if (header == nullptr) {
        return true;
    }
    if (mappedBase != header->expected_base) {
        fprintf(stderr,
                "LC32: AOT mapped base mismatch (mapped=0x%08x, expected=0x%08x); disabling AOT module\n",
                mappedBase,
                header->expected_base);
        LC32AotReset();
        return false;
    }
    return true;
}

const struct LC32AotModuleHeader *LC32AotGetActiveModule(void) {
    return gActiveModule.load(std::memory_order_acquire);
}

uint32_t LC32AotGetActiveImageBase(void) {
    return gActiveImageBase.load(std::memory_order_acquire);
}

bool LC32AotIsActive(void) {
    return gActiveModule.load(std::memory_order_acquire) != nullptr;
}

void LC32AotReset(void) {
    // Clear active pointers without calling dlclose so in-flight guest threads
    // remain safe; no new dispatch will enter the module.
    gActiveModule.store(nullptr, std::memory_order_release);
    gActiveImageBase.store(0, std::memory_order_release);
}

} // extern "C"
