#include <stdio.h>
#include <TargetConditionals.h>
#include "LC32DebugLog.h"
#include <unistd.h>
#include <stdlib.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <time.h>
#include <assert.h>
#include <signal.h>
#include <libgen.h>

#include <copyfile.h>
#include <dlfcn.h>
#include <dirent.h>
#include <libkern/OSByteOrder.h>
#include <sys/mman.h>
#include <sys/clonefile.h>
#include <mach/arm/thread_status.h>
#include <mach-o/fat.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach-o/reloc.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <sys/syscall.h>

#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <string.h>
#include <strings.h>
#include <ctype.h>
#include <string>
#include <utility>
#include <vector>
#include "LiveExec32Shared.h"
#include "aot_loader.h"
#include "dynarmic.h"
#include "arm_dynarmic_cp15.h"
#include "debugger_server.h"
#include "guest_bootstrap.h"
#include "jit_launch.h"
#include "jit_translations.h"
#include "../../include/LC32JBRoot.h"
#include "../../include/LC32BuiltinGameSettings.h"

extern "C" void LC32ConfigureLegacyAppTransportSecurity(
    uint32_t guestSDKVersion);
extern "C" void LC32MountFoundationTemporaryDirectory();
extern "C" void LC32StartHangWatchdogIfConfigured(void);

static uint32_t guestExecutableSDKVersion;

extern "C" uint32_t LC32GetGuestExecutableSDKVersion(void) {
    return guestExecutableSDKVersion;
}

static void InstallGuestTracepointsFromEnvironment() {
    const char *value = getenv("LC32_GUEST_TRACEPOINTS");
    if (value == nullptr || value[0] == '\0') {
        return;
    }

    char *list = strdup(value);
    if (list == nullptr) {
        fprintf(stderr,
            "LC32: could not allocate guest tracepoint list\n");
        return;
    }
    char *state = nullptr;
    for (char *token = strtok_r(list, ", \t\r\n", &state);
         token != nullptr;
         token = strtok_r(nullptr, ", \t\r\n", &state)) {
        errno = 0;
        char *end = nullptr;
        const unsigned long long parsed =
            strtoull(token, &end, 0);
        if (errno != 0 || end == token || *end != '\0' ||
                parsed > UINT32_MAX ||
                !Dynarmic_guest_tracepoint_set(parsed)) {
            fprintf(stderr,
                "LC32: failed to install guest tracepoint '%s'\n",
                token);
            continue;
        }
        fprintf(stderr,
            "LC32: installed one-shot guest tracepoint at 0x%08x\n",
            static_cast<uint32_t>(parsed) & ~1u);
    }
    free(list);
}

namespace {

constexpr uint32_t LC32MaximumFatSlices = 32;
constexpr uint32_t LC32MaximumLoadCommands = 65536;
constexpr uint32_t LC32EmbeddedSignatureMagic = 0xfade0cc0;

struct LC32MappedMachO {
    uintptr_t address = 0;
    size_t size = 0;
};

uint32_t LC32ConvertUInt32(uint32_t value, bool swap) {
    return swap ? OSSwapInt32(value) : value;
}

uint64_t LC32ConvertUInt64(uint64_t value, bool swap) {
    return swap ? OSSwapInt64(value) : value;
}

uint32_t LC32BaseCPUSubtype(cpu_subtype_t subtype) {
    return static_cast<uint32_t>(subtype) &
        ~static_cast<uint32_t>(CPU_SUBTYPE_MASK);
}

bool LC32RangeFits(uint64_t offset, uint64_t size, uint64_t containerSize) {
    return offset <= containerSize && size <= containerSize - offset;
}

bool LC32ReadEmbeddedSignatureLength(
        const uint8_t *imageBytes, size_t imageSize,
        const linkedit_data_command &command,
        uint32_t *signatureLength) {
    if(imageBytes == nullptr || signatureLength == nullptr ||
            command.datasize < sizeof(uint32_t) * 3 ||
            !LC32RangeFits(command.dataoff,
                command.datasize, imageSize)) {
        return false;
    }

    const uint8_t *signature = imageBytes + command.dataoff;
    uint32_t magic = 0;
    uint32_t length = 0;
    uint32_t count = 0;
    memcpy(&magic, signature, sizeof(magic));
    memcpy(&length, signature + sizeof(uint32_t), sizeof(length));
    memcpy(&count, signature + sizeof(uint32_t) * 2, sizeof(count));
    magic = OSSwapBigToHostInt32(magic);
    length = OSSwapBigToHostInt32(length);
    count = OSSwapBigToHostInt32(count);

    const uint64_t indexBytes =
        sizeof(uint32_t) * 3 + static_cast<uint64_t>(count) * 8;
    if(magic != LC32EmbeddedSignatureMagic ||
            length < indexBytes || length > command.datasize) {
        return false;
    }
    *signatureLength = length;
    return true;
}

bool LC32RoundUpGuestPage(uint32_t size, uint32_t *roundedSize) {
    if(roundedSize == nullptr) return false;
    const uint64_t rounded =
        (static_cast<uint64_t>(size) + DYN_PAGE_MASK) &
        ~static_cast<uint64_t>(DYN_PAGE_MASK);
    if(rounded > UINT32_MAX) return false;
    *roundedSize = static_cast<uint32_t>(rounded);
    return true;
}

bool LC32ReadSegmentCommand(
        const uint8_t *commandBytes, uint32_t commandSize,
        size_t imageSize, segment_command *result,
        uint32_t *roundedFileSize) {
    if(commandBytes == nullptr ||
            commandSize < sizeof(segment_command)) {
        return false;
    }

    segment_command segment = {};
    memcpy(&segment, commandBytes, sizeof(segment));
    const uint64_t sectionBytes =
        static_cast<uint64_t>(segment.nsects) *
        sizeof(struct section);
    if(!LC32RangeFits(sizeof(segment_command),
            sectionBytes, commandSize) ||
            !LC32RangeFits(segment.fileoff,
                segment.filesize, imageSize) ||
            (segment.vmaddr & DYN_PAGE_MASK) != 0) {
        return false;
    }
    // Round unaligned LC_SEGMENT.vmsize up to DYN_PAGE_SIZE so Xcode 4.x
    // binaries (e.g. Dungeon Defenders) load cleanly.
    if((segment.vmsize & DYN_PAGE_MASK) != 0) {
        uint32_t roundedVmSize = 0;
        if(!LC32RoundUpGuestPage(segment.vmsize, &roundedVmSize)) {
            return false;
        }
        segment.vmsize = roundedVmSize;
    }
    if(!LC32RangeFits(segment.vmaddr, segment.vmsize,
                UINT64_C(1) << 32)) {
        return false;
    }

    uint32_t rounded = 0;
    if(segment.filesize > segment.vmsize ||
            !LC32RoundUpGuestPage(segment.filesize, &rounded) ||
            rounded > segment.vmsize) {
        return false;
    }
    if(result != nullptr) *result = segment;
    if(roundedFileSize != nullptr) *roundedFileSize = rounded;
    return true;
}

bool LC32ReadARMThreadState(
        const uint8_t *commandBytes, uint32_t commandSize,
        arm_thread_state_t *result) {
    if(commandBytes == nullptr ||
            commandSize < sizeof(thread_command)) {
        return false;
    }

    uint64_t payloadOffset = sizeof(thread_command);
    bool foundState = false;
    arm_thread_state_t state = {};
    while(payloadOffset < commandSize) {
        if(!LC32RangeFits(payloadOffset,
                sizeof(uint32_t) * 2, commandSize)) {
            return false;
        }

        uint32_t flavor = 0;
        uint32_t count = 0;
        memcpy(&flavor, commandBytes + payloadOffset,
            sizeof(flavor));
        memcpy(&count,
            commandBytes + payloadOffset + sizeof(flavor),
            sizeof(count));
        payloadOffset += sizeof(uint32_t) * 2;

        const uint64_t stateSize =
            static_cast<uint64_t>(count) * sizeof(uint32_t);
        if(!LC32RangeFits(payloadOffset,
                stateSize, commandSize)) {
            return false;
        }

        if(flavor == ARM_THREAD_STATE ||
                flavor == ARM_THREAD_STATE32) {
            if(foundState ||
                    count != ARM_THREAD_STATE_COUNT ||
                    stateSize != sizeof(state)) {
                return false;
            }
            memcpy(&state, commandBytes + payloadOffset,
                sizeof(state));
            foundState = true;
        }
        payloadOffset += stateSize;
    }

    if(!foundState || payloadOffset != commandSize) return false;
    if(result != nullptr) *result = state;
    return true;
}

bool LC32ValidateARMImage(
        const uint8_t *fileBytes, size_t fileSize,
        uint64_t offset, uint64_t size,
        cpu_subtype_t descriptorSubtype) {
    if(!LC32RangeFits(offset, size, fileSize) ||
            size < sizeof(mach_header)) {
        return false;
    }

    mach_header header = {};
    memcpy(&header, fileBytes + offset, sizeof(header));
    if(header.magic != MH_MAGIC || header.cputype != CPU_TYPE_ARM ||
            LC32BaseCPUSubtype(header.cpusubtype) !=
                LC32BaseCPUSubtype(descriptorSubtype) ||
            header.ncmds > LC32MaximumLoadCommands ||
            header.ncmds > header.sizeofcmds / sizeof(load_command) ||
            header.sizeofcmds > size - sizeof(header)) {
        return false;
    }

    uint64_t commandOffset = sizeof(header);
    const uint64_t commandsEnd = commandOffset + header.sizeofcmds;
    for(uint32_t index = 0; index < header.ncmds; index++) {
        if(!LC32RangeFits(
                commandOffset, sizeof(load_command), commandsEnd)) {
            return false;
        }
        load_command command = {};
        memcpy(&command, fileBytes + offset + commandOffset,
            sizeof(command));
        if(command.cmdsize < sizeof(command) ||
                (command.cmdsize % sizeof(uint32_t)) != 0 ||
                !LC32RangeFits(
                    commandOffset, command.cmdsize, commandsEnd)) {
            return false;
        }
        const uint8_t *commandBytes =
            fileBytes + offset + commandOffset;
        if(command.cmd == LC_SEGMENT) {
            if(!LC32ReadSegmentCommand(commandBytes,
                    command.cmdsize, size, nullptr, nullptr)) {
                return false;
            }
        } else if(command.cmd == LC_UNIXTHREAD) {
            if(!LC32ReadARMThreadState(commandBytes,
                    command.cmdsize, nullptr)) {
                return false;
            }
        } else if(command.cmd == LC_ENCRYPTION_INFO ||
                command.cmd == LC_ENCRYPTION_INFO_64) {
            const size_t encryptionCommandSize =
                command.cmd == LC_ENCRYPTION_INFO_64 ?
                    sizeof(encryption_info_command_64) :
                    sizeof(encryption_info_command);
            if(command.cmdsize < encryptionCommandSize) return false;
        } else if(command.cmd == LC_CODE_SIGNATURE) {
            if(command.cmdsize < sizeof(linkedit_data_command)) {
                return false;
            }
            linkedit_data_command signature = {};
            memcpy(&signature, commandBytes, sizeof(signature));
            if(!LC32RangeFits(signature.dataoff,
                    signature.datasize, size)) {
                return false;
            }
        }
        commandOffset += command.cmdsize;
    }
    return commandOffset == commandsEnd;
}

int LC32ARMSubtypePriority(cpu_subtype_t subtype) {
    switch(LC32BaseCPUSubtype(subtype)) {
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

bool LC32SelectARMImage(
        const uint8_t *fileBytes, size_t fileSize,
        LC32MappedMachO *selection) {
    if(fileSize < sizeof(uint32_t) || selection == nullptr) return false;

    uint32_t magic = 0;
    memcpy(&magic, fileBytes, sizeof(magic));
    if(magic == MH_MAGIC) {
        mach_header header = {};
        if(fileSize < sizeof(header)) return false;
        memcpy(&header, fileBytes, sizeof(header));
        if(!LC32ValidateARMImage(
                fileBytes, fileSize, 0, fileSize, header.cpusubtype)) {
            return false;
        }
        selection->address = reinterpret_cast<uintptr_t>(fileBytes);
        selection->size = fileSize;
        return true;
    }

    const bool fat64 = magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64;
    const bool fat32 = magic == FAT_MAGIC || magic == FAT_CIGAM;
    if(!fat32 && !fat64) return false;
    const bool swap = magic == FAT_CIGAM || magic == FAT_CIGAM_64;
    if(fileSize < sizeof(fat_header)) return false;

    fat_header header = {};
    memcpy(&header, fileBytes, sizeof(header));
    const uint32_t count = LC32ConvertUInt32(header.nfat_arch, swap);
    const size_t entrySize = fat64 ?
        sizeof(fat_arch_64) : sizeof(fat_arch);
    const uint64_t tableSize = sizeof(header) +
        static_cast<uint64_t>(count) * entrySize;
    if(count == 0 || count > LC32MaximumFatSlices ||
            tableSize > fileSize) {
        return false;
    }

    int selectedPriority = 0;
    for(uint32_t index = 0; index < count; index++) {
        const uint64_t entryOffset = sizeof(header) +
            static_cast<uint64_t>(index) * entrySize;
        cpu_type_t cpuType = 0;
        cpu_subtype_t cpuSubtype = 0;
        uint64_t sliceOffset = 0;
        uint64_t sliceSize = 0;
        if(fat64) {
            fat_arch_64 architecture = {};
            memcpy(&architecture, fileBytes + entryOffset,
                sizeof(architecture));
            cpuType = static_cast<cpu_type_t>(LC32ConvertUInt32(
                static_cast<uint32_t>(architecture.cputype), swap));
            cpuSubtype = static_cast<cpu_subtype_t>(LC32ConvertUInt32(
                static_cast<uint32_t>(architecture.cpusubtype), swap));
            sliceOffset = LC32ConvertUInt64(architecture.offset, swap);
            sliceSize = LC32ConvertUInt64(architecture.size, swap);
        } else {
            fat_arch architecture = {};
            memcpy(&architecture, fileBytes + entryOffset,
                sizeof(architecture));
            cpuType = static_cast<cpu_type_t>(LC32ConvertUInt32(
                static_cast<uint32_t>(architecture.cputype), swap));
            cpuSubtype = static_cast<cpu_subtype_t>(LC32ConvertUInt32(
                static_cast<uint32_t>(architecture.cpusubtype), swap));
            sliceOffset = LC32ConvertUInt32(architecture.offset, swap);
            sliceSize = LC32ConvertUInt32(architecture.size, swap);
        }

        if(!LC32RangeFits(sliceOffset, sliceSize, fileSize)) return false;
        if(cpuType != CPU_TYPE_ARM) continue;
        if(!LC32ValidateARMImage(fileBytes, fileSize,
                sliceOffset, sliceSize, cpuSubtype)) {
            return false;
        }

        const int priority = LC32ARMSubtypePriority(cpuSubtype);
        if(priority > selectedPriority) {
            selection->address = reinterpret_cast<uintptr_t>(
                fileBytes + sliceOffset);
            selection->size = static_cast<size_t>(sliceSize);
            selectedPriority = priority;
        }
    }
    return selection->address != 0;
}

[[noreturn]] void LC32MapFileFailure(
        const char *path, const char *message) {
    fprintf(stderr, "LC32: could not map %s: %s\n",
        path ? path : "(null)", message);
    exit(1);
}

} // anonymous namespace

u32 Dynarmic_map_file(bool isDyld, u32 target, const char *path) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        LC32MapFileFailure(path, strerror(errno));
    }

    struct stat fileInfo = {};
    if(fstat(fd, &fileInfo) != 0) {
        const int savedError = errno;
        close(fd);
        LC32MapFileFailure(path, strerror(savedError));
    }
    if(!S_ISREG(fileInfo.st_mode) || fileInfo.st_size <= 0 ||
            static_cast<uint64_t>(fileInfo.st_size) >
                SIZE_MAX - PAGE_SIZE) {
        close(fd);
        LC32MapFileFailure(path, "invalid file size");
    }
    const size_t fileSize = static_cast<size_t>(fileInfo.st_size);
    const size_t mappingSize = ALIGN_SIZE(fileSize);
    void *fileMapping = mmap(NULL, mappingSize,
        PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
    const int mappingError = errno;
    if(fileMapping == MAP_FAILED) {
        close(fd);
        LC32MapFileFailure(path, strerror(mappingError));
    }

    LC32MappedMachO selectedImage;
    if(!LC32SelectARMImage(
            static_cast<const uint8_t *>(fileMapping),
            fileSize, &selectedImage)) {
        // Pre-launch validator: distinguish 64-bit-only binaries clearly.
        bool onlyArm64 = false;
        if(fileSize >= sizeof(uint32_t)) {
            uint32_t magic = 0;
            memcpy(&magic, fileMapping, sizeof(magic));
            if(magic == MH_MAGIC_64) {
                onlyArm64 = true;
            } else if(magic == FAT_MAGIC || magic == FAT_CIGAM) {
                const bool swap = (magic == FAT_CIGAM);
                if(fileSize >= sizeof(fat_header)) {
                    fat_header fh = {};
                    memcpy(&fh, fileMapping, sizeof(fh));
                    const uint32_t nfat = LC32ConvertUInt32(fh.nfat_arch, swap);
                    if(nfat > 0 && nfat <= LC32MaximumFatSlices &&
                            fileSize >= sizeof(fat_header) + nfat * sizeof(fat_arch)) {
                        for(uint32_t si = 0; si < nfat; ++si) {
                            fat_arch fa = {};
                            memcpy(&fa, static_cast<const uint8_t *>(fileMapping) +
                                sizeof(fat_header) + si * sizeof(fat_arch), sizeof(fa));
                            const cpu_type_t ct = static_cast<cpu_type_t>(
                                LC32ConvertUInt32(static_cast<uint32_t>(fa.cputype), swap));
                            if(ct == CPU_TYPE_ARM64) onlyArm64 = true;
                        }
                    }
                }
            }
        }
        close(fd);
        munmap(fileMapping, mappingSize);
        LC32MapFileFailure(path, onlyArm64
            ? "FATAL: binary contains only 64-bit arm64 slices and no 32-bit ARM slice"
            : "no valid ARM32 Mach-O slice");
    }
    uintptr_t map = selectedImage.address;
    
    // Map mach_header first
    //u32 addr = Dynarmic_direct_mmap(target, 0x1000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, map, 0);
    
    // qXfer:libraries:read needs the complete host path so LLDB can load the
    // matching Mach-O and apply its symbols at the reported guest base.
    constexpr int kGuestMappingCap = static_cast<int>(
        sizeof(guestMappings) / sizeof(guestMappings[0]));
    if(guestMappingLen >= kGuestMappingCap) {
        close(fd);
        munmap(fileMapping, mappingSize);
        LC32MapFileFailure(path, "guest image table is full");
    }
    guestMappings[guestMappingLen].name = strdup(path);
    if(guestMappings[guestMappingLen].name == nullptr) {
        close(fd);
        munmap(fileMapping, mappingSize);
        LC32MapFileFailure(path, "could not allocate the image path");
    }
    guestMappings[guestMappingLen].debuggerPathResolved = true;
    guestMappings[guestMappingLen].hostAddr = map;
    struct mach_header *header = (struct mach_header *)map;
    assert(header->magic == MH_MAGIC && header->cputype == CPU_TYPE_ARM);

    /*
     * A non-PIE executable is linked for its preferred VM addresses and may
     * contain absolute pointers with no rebase records.  Sliding such an
     * image leaves (among other things) Objective-C class-list entries
     * pointing at the unmapped original addresses.  Let dyld load fixed
     * executables where they were linked; PIE executables still use the
     * caller-provided ASLR base.
     */
    if(header->filetype == MH_EXECUTE && !(header->flags & MH_PIE)) {
        target = 0;
        LC32_DEBUG_PRINTF("LC32: mapping non-PIE executable at preferred addresses\n");
    }
    if(!isDyld && header->filetype == MH_DYLIB) {
        header->filetype = MH_EXECUTE;
        fprintf(stderr,
            "LC32: patched main executable Mach-O filetype MH_DYLIB -> MH_EXECUTE in memory\n");
    }
    
    uintptr_t cur = (uintptr_t)header + sizeof(mach_header);
    load_command *lc;
    bool recordedFirstSegment = false;
    u32 firstSegmentVMAddr = 0;
    bool foundHeaderSegment = false;
    u32 headerSegmentGuestAddress = 0;
    u32 headerSegmentFileSize = 0;
    bool foundEncryptionCommand = false;
    encryption_info_command encryption = {};
    bool foundCodeSignature = false;
    linkedit_data_command codeSignature = {};
    for (uint i = 0; i < header->ncmds; i++, cur += lc->cmdsize) {
        lc = (load_command *)cur;
        if(!isDyld && lc->cmd == LC_VERSION_MIN_IPHONEOS &&
                lc->cmdsize >= sizeof(version_min_command)) {
            guestExecutableSDKVersion =
                ((version_min_command *)lc)->sdk;
        } else if(!isDyld && lc->cmd == LC_BUILD_VERSION &&
                  lc->cmdsize >= sizeof(build_version_command)) {
            build_version_command *build =
                (build_version_command *)lc;
            if(build->platform == PLATFORM_IOS) {
                guestExecutableSDKVersion = build->sdk;
            }
        }
        if (lc->cmd == LC_SEGMENT) {
            segment_command segment = {};
            u32 fileMappingSize = 0;
            if(!LC32ReadSegmentCommand(
                    reinterpret_cast<const uint8_t *>(lc),
                    lc->cmdsize, selectedImage.size,
                    &segment, &fileMappingSize)) {
                LC32MapFileFailure(path,
                    "invalid LC_SEGMENT command");
            }
            if(!strncmp(segment.segname, "__PAGEZERO", 10)) {
                continue;
            }
            if(segment.vmsize > segment.filesize) {
                // round up the page
                LC32_DEBUG_PRINTF("vmsize 0x%x != filesize 0x%x\n",
                    segment.vmsize, fileMappingSize);
                //abort();
            }
            if (!recordedFirstSegment && segment.vmaddr >= 0x10000000) {
                target = 0;
            }
            const uint64_t guestSegmentAddress64 =
                static_cast<uint64_t>(target) + segment.vmaddr;
            const uint64_t guestSegmentEnd =
                guestSegmentAddress64 + segment.vmsize;
            if(guestSegmentAddress64 > UINT32_MAX ||
                    guestSegmentEnd > UINT32_MAX ||
                    (guestSegmentAddress64 & DYN_PAGE_MASK) != 0) {
                LC32MapFileFailure(path,
                    "LC_SEGMENT guest address is out of range");
            }
            const u32 guestSegmentAddress =
                static_cast<u32>(guestSegmentAddress64);
            if(segment.fileoff == 0 && segment.filesize != 0) {
                if(foundHeaderSegment) {
                    LC32MapFileFailure(path,
                        "multiple file-backed header segments");
                }
                foundHeaderSegment = true;
                headerSegmentGuestAddress = guestSegmentAddress;
                headerSegmentFileSize = segment.filesize;
            }
            LC32_DEBUG_PRINTF("Mapping 0x%lx-0x%lx to 0x%x\n",
                map + segment.fileoff,
                map + segment.fileoff + segment.filesize,
                guestSegmentAddress);
            /*
             * dyld rebases and patches these direct file mappings in place,
             * and the debugger also needs to plant software breakpoints.
             * Preserve the loader's historically writable view while adding
             * execute permission only to Mach-O segments that requested it;
             * data-only segments must remain non-executable now that
             * instruction fetches enforce guest execute permission.
             */
            const int segmentProtection =
                PROT_READ | PROT_WRITE |
                (segment.initprot & PROT_EXEC);
            u32 mappedAddr = 0;
            if(fileMappingSize > 0) {
                mappedAddr = Dynarmic_direct_mmap(
                    guestSegmentAddress, fileMappingSize,
                    segmentProtection,
                    MAP_FIXED | MAP_PRIVATE | MAP_ANONYMOUS,
                    reinterpret_cast<void *>(
                        map + segment.fileoff), 0);
                if(mappedAddr == UINT32_MAX) {
                    LC32MapFileFailure(path,
                        "could not map LC_SEGMENT file data");
                }
                if(fileMappingSize > segment.filesize) {
                    // Zero the partial tail page so trailing file / next FAT
                    // slice bytes are never leaked into guest memory.
                    const u32 tailOffset = segment.filesize;
                    const u32 tailLen = fileMappingSize - segment.filesize;
                    std::vector<char> zeros(tailLen, 0);
                    (void)Dynarmic_mem_1write(
                        mappedAddr + tailOffset, tailLen, zeros.data());
                }
            }

            const u32 zeroFillSize =
                segment.vmsize - fileMappingSize;
            if(zeroFillSize > 0) {
                const u32 vmMappedAddr = Dynarmic_mmap(
                    guestSegmentAddress + fileMappingSize,
                    zeroFillSize, segmentProtection,
                    MAP_FIXED | MAP_PRIVATE | MAP_ANONYMOUS,
                    -1, 0);
                if(vmMappedAddr == UINT32_MAX) {
                    LC32MapFileFailure(path,
                        "could not map LC_SEGMENT zero-fill data");
                }
                if(fileMappingSize == 0) {
                    mappedAddr = vmMappedAddr;
                }
            }

            if (!recordedFirstSegment) {
                recordedFirstSegment = true;
                guestMappings[guestMappingLen].start = mappedAddr;
                guestMappings[guestMappingLen].end =
                    static_cast<u32>(guestSegmentEnd);
                firstSegmentVMAddr = segment.vmaddr;
            } else if (guestSegmentEnd > guestMappings[guestMappingLen].end) {
                guestMappings[guestMappingLen].end =
                    static_cast<u32>(guestSegmentEnd);
            }
        } else if (lc->cmd == LC_UNIXTHREAD) {
            arm_thread_state_t state = {};
            if(!LC32ReadARMThreadState(
                    reinterpret_cast<const uint8_t *>(lc),
                    lc->cmdsize, &state)) {
                LC32MapFileFailure(path,
                    "invalid LC_UNIXTHREAD command");
            }
            for (int i = 0; i < 13; i++) {
                threadHandle.jit->Regs()[i] = state.__r[i];
            }
            threadHandle.jit->Regs()[Reg::SP] = state.__sp;
            threadHandle.jit->Regs()[Reg::LR] = state.__lr;
            /*
             * The mapped header is also the header dyld consumes.  Sliding
             * the LC_UNIXTHREAD command in place makes dyld apply the slide a
             * second time and reject legacy executables as having no valid
             * entry point.  Only slide the emulator's initial register.
             */
            const uint64_t guestProgramCounter =
                static_cast<uint64_t>(state.__pc) + target;
            if(guestProgramCounter > UINT32_MAX) {
                LC32MapFileFailure(path,
                    "LC_UNIXTHREAD program counter is out of range");
            }
            threadHandle.jit->Regs()[Reg::PC] =
                static_cast<u32>(guestProgramCounter);
            threadHandle.jit->SetCpsr(state.__cpsr);
        } else if(!isDyld &&
                (lc->cmd == LC_ENCRYPTION_INFO ||
                 lc->cmd == LC_ENCRYPTION_INFO_64)) {
            if(foundEncryptionCommand) {
                LC32MapFileFailure(path,
                    "multiple encryption load commands");
            }
            memcpy(&encryption, lc, sizeof(encryption));
            foundEncryptionCommand = true;
        } else if(!isDyld && lc->cmd == LC_CODE_SIGNATURE) {
            if(foundCodeSignature ||
                    lc->cmdsize < sizeof(codeSignature)) {
                LC32MapFileFailure(path,
                    "invalid or duplicate code-signature command");
            }
            memcpy(&codeSignature, lc, sizeof(codeSignature));
            if(!LC32RangeFits(codeSignature.dataoff,
                    codeSignature.datasize, selectedImage.size)) {
                LC32MapFileFailure(path,
                    "code signature is outside the ARM32 slice");
            }
            foundCodeSignature = true;
        }
    }

    /*
     * dyld assumes that the kernel's exec path has already installed the
     * protected pager for the main executable. LiveExec32 maps that image
     * itself, so perform the equivalent remap after every file-backed guest
     * segment is present and before transferring control to guest dyld.
     * Images loaded later still use dyld's normal SYS_mremap_encrypted call.
     */
    if(!isDyld && foundEncryptionCommand &&
            encryption.cryptid != 0 && encryption.cryptsize != 0) {
        if(!foundHeaderSegment ||
                !LC32RangeFits(encryption.cryptoff,
                    encryption.cryptsize, headerSegmentFileSize)) {
            LC32MapFileFailure(path,
                "encrypted range is outside the header segment");
        }
        const uint64_t guestEncryptedAddress64 =
            static_cast<uint64_t>(headerSegmentGuestAddress) +
            encryption.cryptoff;
        if(guestEncryptedAddress64 > UINT32_MAX) {
            LC32MapFileFailure(path,
                "encrypted guest address is out of range");
        }
        const u32 guestEncryptedAddress =
            static_cast<u32>(guestEncryptedAddress64);

        /*
         * The kernel exec path registers the selected slice's embedded
         * signature before it installs the FairPlay pager. Only the injected
         * arm64 shim was registered when the host process was exec'd, so add
         * the preserved ARM32 signature explicitly. The signature offset is
         * relative to the Mach-O slice, while fs_file_start identifies that
         * slice in the universal file.
         */
        if(!foundCodeSignature || codeSignature.datasize == 0) {
            LC32MapFileFailure(path,
                "encrypted ARM32 slice has no code signature");
        }
        uint32_t embeddedSignatureLength = 0;
        if(!LC32ReadEmbeddedSignatureLength(
                reinterpret_cast<const uint8_t *>(map),
                selectedImage.size, codeSignature,
                &embeddedSignatureLength)) {
            LC32MapFileFailure(path,
                "encrypted ARM32 slice has a malformed code signature");
        }
        const uintptr_t selectedImageFileOffset =
            selectedImage.address -
            reinterpret_cast<uintptr_t>(fileMapping);
        fsignatures_t signatureRegistration = {};
        signatureRegistration.fs_file_start =
            static_cast<off_t>(selectedImageFileOffset);
        signatureRegistration.fs_blob_start =
            reinterpret_cast<void *>(
                static_cast<uintptr_t>(codeSignature.dataoff));
        signatureRegistration.fs_blob_size = embeddedSignatureLength;

        if(fcntl(fd, F_ADDFILESIGS_RETURN,
                &signatureRegistration) == -1) {
            const int savedErrno = errno;
            char message[320];
            snprintf(message, sizeof(message),
                "FATAL: FairPlay-encrypted binary (cryptid=%u); decrypt the IPA before running in LiveExec32 (F_ADDFILESIGS_RETURN failed: %s)",
                static_cast<unsigned>(encryption.cryptid),
                strerror(savedErrno));
            LC32MapFileFailure(path, message);
        }
        const uint64_t encryptedRangeEnd =
            static_cast<uint64_t>(encryption.cryptoff) +
            encryption.cryptsize;
        if(signatureRegistration.fs_file_start < 0 ||
                static_cast<uint64_t>(
                    signatureRegistration.fs_file_start) <
                        encryptedRangeEnd) {
            LC32MapFileFailure(path,
                "ARM32 code signature does not cover the encrypted range");
        }

        /*
         * Guest segments normally point into the writable whole-file mapping
         * above so dyld and the debugger can patch them. XNU only accepts an
         * app-encryption remap from an executable vnode mapping, so create a
         * short-lived RX view beginning at the host-page-aligned slice base.
         * When a 4 KiB-aligned ARM32 image or FAT slice is not 16 KiB-aligned,
         * slice the inner page delta cleanly and log instead of hard-failing
         * if XNU rejects the shifted mremap_encrypted request.
         */
        const uint64_t selectedImageFileOffset64 =
            static_cast<uint64_t>(selectedImageFileOffset);
        if(selectedImageFileOffset64 > INT64_MAX ||
                encryptedRangeEnd > SIZE_MAX ||
                encryptedRangeEnd >
                    static_cast<uint64_t>(INT64_MAX) -
                        selectedImageFileOffset64) {
            LC32MapFileFailure(path,
                "encrypted ARM32 file offset is out of range");
        }
        if(vm_page_size == 0 ||
                (vm_page_size & (vm_page_size - 1)) != 0 ||
                (encryption.cryptoff & DYN_PAGE_MASK) != 0) {
            LC32MapFileFailure(path,
                "encrypted ARM32 file offset is not guest-page aligned");
        }
        const uint64_t hostPageMask =
            static_cast<uint64_t>(vm_page_size) - 1;
        const uint64_t alignedSliceOffset =
            selectedImageFileOffset64 & ~hostPageMask;
        const size_t sliceOffsetDelta = static_cast<size_t>(
            selectedImageFileOffset64 - alignedSliceOffset);
        const size_t cryptOffDelta = static_cast<size_t>(
            static_cast<uint64_t>(encryption.cryptoff) & hostPageMask);
        const bool hostPageAligned =
            sliceOffsetDelta == 0 && cryptOffDelta == 0;
        if(encryptedRangeEnd > SIZE_MAX - sliceOffsetDelta ||
                static_cast<size_t>(encryptedRangeEnd) + sliceOffsetDelta >
                    SIZE_MAX - static_cast<size_t>(hostPageMask)) {
            LC32MapFileFailure(path,
                "encrypted ARM32 mapping size overflow");
        }
        const size_t decryptionMappingSize =
            (static_cast<size_t>(encryptedRangeEnd) + sliceOffsetDelta +
             static_cast<size_t>(hostPageMask)) &
            ~static_cast<size_t>(hostPageMask);
        void *executableMapping = mmap(nullptr, decryptionMappingSize,
            PROT_READ | PROT_EXEC, MAP_PRIVATE, fd,
            static_cast<off_t>(alignedSliceOffset));
        if(executableMapping == MAP_FAILED) {
            const int savedErrno = errno;
            char message[256];
            snprintf(message, sizeof(message),
                "could not create executable decryption mapping: %s",
                strerror(savedErrno));
            LC32MapFileFailure(path, message);
        }

        /*
         * The injected FAT wrapper moves a formerly thin ARM32 image away
         * from file offset zero, but FairPlay's page-key table remains
         * indexed by offsets in that original thin image. A direct mapping
         * would therefore decrypt with an extra selectedImageFileOffset and
         * eventually retry forever at the old encryption boundary.
         *
         * Instantiate a private shadow object for the complete slice prefix
         * before protecting the encrypted subrange. The shadow's offset zero
         * is the ARM32 Mach-O header, while its backing faults still fetch the
         * relocated ciphertext from the FAT file. XNU then supplies
         * slice-relative offsets to the decrypter, matching normal execution
         * of the original thin binary. The same-byte write leaves the mapped
         * contents unchanged; its only purpose is to force the MAP_PRIVATE
         * shadow into existence.
         */
        if(selectedImageFileOffset != 0) {
            if(mprotect(executableMapping, decryptionMappingSize,
                    PROT_READ | PROT_WRITE) != 0) {
                const int savedErrno = errno;
                (void)munmap(executableMapping,
                    decryptionMappingSize);
                char message[256];
                snprintf(message, sizeof(message),
                    "could not create ARM32 decryption shadow: %s",
                    strerror(savedErrno));
                LC32MapFileFailure(path, message);
            }
            auto *shadowTrigger =
                static_cast<volatile uint8_t *>(executableMapping) +
                sliceOffsetDelta;
            const uint8_t headerByte = shadowTrigger[0];
            shadowTrigger[0] = headerByte;
            if(mprotect(executableMapping, decryptionMappingSize,
                    PROT_READ | PROT_EXEC) != 0) {
                const int savedErrno = errno;
                (void)munmap(executableMapping,
                    decryptionMappingSize);
                char message[256];
                snprintf(message, sizeof(message),
                    "could not protect ARM32 decryption shadow: %s",
                    strerror(savedErrno));
                LC32MapFileFailure(path, message);
            }
        }
        const void *encryptedMapping =
            static_cast<const uint8_t *>(executableMapping) +
            sliceOffsetDelta + encryption.cryptoff;
        const int decryptionError = Dynarmic_mremap_encrypted(
            guestEncryptedAddress, encryption.cryptsize,
            encryption.cryptid,
            static_cast<u32>(header->cputype),
            static_cast<u32>(header->cpusubtype),
            encryptedMapping);
        (void)munmap(executableMapping, decryptionMappingSize);
        if(decryptionError != 0) {
            if(!hostPageAligned) {
                fprintf(stderr,
                    "LC32: warning: could not decrypt unaligned ARM32 image "
                    "%s (cryptid %u, cryptoff 0x%x, sliceDelta 0x%zx, "
                    "cryptDelta 0x%zx, hostPage %zu): %s\n",
                    path ? path : "(null)", encryption.cryptid,
                    encryption.cryptoff, sliceOffsetDelta, cryptOffDelta,
                    static_cast<size_t>(vm_page_size),
                    strerror(decryptionError));
            } else {
                char message[256];
                snprintf(message, sizeof(message),
                    "could not decrypt main ARM32 image (cryptid %u): %s",
                    encryption.cryptid, strerror(decryptionError));
                LC32MapFileFailure(path, message);
            }
        } else {
            LC32_DEBUG_PRINTF("LC32: decrypted main executable range "
                "0x%08x-0x%08llx (cryptid %u)\n",
                guestEncryptedAddress,
                static_cast<unsigned long long>(
                    guestEncryptedAddress64 + encryption.cryptsize),
                encryption.cryptid);
        }
    }

    close(fd);
    
    if(isDyld) {
        const struct section *dyldInfoSection =
            getsectbynamefromheader(header, SEG_DATA, "__all_image_info");
        assert(dyldInfoSection != NULL);
        sharedHandle.dyld_info_section =
            (dyld_all_image_infos_32 *)(map + dyldInfoSection->offset);
        const u32 imageSlide =
            guestMappings[guestMappingLen].start - firstSegmentVMAddr;
        sharedHandle.dyld_info_guest_address =
            imageSlide + dyldInfoSection->addr;
        sharedHandle.dyld_load_address =
            guestMappings[guestMappingLen].start;
        // register a fake Mach port which is used to notify us about loading/unloading Mach-O libraries
        sharedHandle.dyld_info_section->notifyMachPorts[0] = -1;
    }
    
    u32 addr = guestMappings[guestMappingLen].start;
    guestMappingLen++;
    ++guestMappingGeneration;
    return addr;
}

static std::string DefaultGuestRootPath(const char *argv0) {
    char resolvedExecutablePath[PATH_MAX];
    const char *executable = argv0 ? argv0 : "";
    if(argv0 != nullptr &&
            realpath(argv0, resolvedExecutablePath) != nullptr) {
        executable = resolvedExecutablePath;
    }

    std::string executablePath = executable;
    const size_t lastSlash = executablePath.rfind('/');
    if(lastSlash == std::string::npos) return "RootFS";
    return executablePath.substr(0, lastSlash + 1) + "RootFS";
}

static const char *ConfigureGuestThreadMode(const char *argv0) {
    const char *rootPath = getenv("ROOT_PATH");
    static std::string defaultRootPath;
    if(!rootPath || !rootPath[0]) {
        defaultRootPath = DefaultGuestRootPath(argv0);
        rootPath = defaultRootPath.c_str();
    }

    /*
     * The generated Objective-C frameworks use native NSThread objects for
     * cross-thread selector delivery.  That is only valid when each guest
     * pthread owns a host pthread/JIT.  Detect this bridge configuration by
     * its private LC32 framework, before Dynarmic caches the thread mode.
     * Full-system roots do not contain that framework, so their cooperative
     * scheduler remains the default.  An explicit environment setting always
     * wins, including NATIVE_GUEST_THREADS=0 for debugging either mode.
     */
    if(getenv("NATIVE_GUEST_THREADS") == NULL) {
        const std::string marker = std::string(rootPath) +
            "/System/Library/Frameworks/LC32.framework/LC32";
        if(access(marker.c_str(), F_OK) == 0) {
            setenv("NATIVE_GUEST_THREADS", "1", 0);
            fprintf(stderr,
                "LC32: enabling native guest threads for shim frameworks\n");
        }
    }
    return rootPath;
}

void setupPathEnvs(char* argv0) {
    char path[PATH_MAX];
    
    // resolve default rootfs path to /path/to/LiveExec32.app/RootFS
    const std::string defaultRootPath = DefaultGuestRootPath(argv0);
    snprintf(path, sizeof(path), "%s", defaultRootPath.c_str());
    setenv("ROOT_PATH", path, 0);
    const char *rootPath = getenv("ROOT_PATH");

    DebuggerConfigureForGuestRoot(rootPath);

    if (getuid() == 0) {
        chroot(rootPath);
        chdir("/");
    } else {
        chdir(rootPath);
        //sharedHandle.fs->addMountpoint("/rootfs", "/");
        sharedHandle.fs->addMountpoint("/", rootPath);
        sharedHandle.fs->addMountpoint("/dev", "/dev");
        // redirecting symlink doesn't work currently, so we add both
        sharedHandle.fs->addMountpoint("/private/var", "/private/var");
        sharedHandle.fs->addMountpoint("/var", "/var");
        LC32MountFoundationTemporaryDirectory();
    }
    
    // resolve default dyld path to ${ROOT_PATH}/usr/lib/dyld
    const char *guestDyldPath = "/usr/lib/dyld";
    sharedHandle.fs->pathGuestToHost(guestDyldPath, path);
    setenv("DYLD_PATH", path, 0);
}

static std::string LC32ReadBundleInfoStringFromExecPath(
        const char *execPath, CFStringRef key) {
    if (execPath == nullptr || execPath[0] == '\0' || key == nullptr) {
        return {};
    }
    const char *lastSlash = strrchr(execPath, '/');
    if (lastSlash == nullptr || lastSlash == execPath) {
        return {};
    }
    const std::string bundleDir(
        execPath, static_cast<size_t>(lastSlash - execPath));
    if (bundleDir.size() <= 4 ||
            bundleDir.compare(bundleDir.size() - 4, 4, ".app") != 0) {
        return {};
    }

    const std::string infoPlistPath = bundleDir + "/Info.plist";
    const int fd = open(infoPlistPath.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        return {};
    }
    struct stat st = {};
    constexpr uint64_t kMaxInfoPlistBytes = 4ULL * 1024ULL * 1024ULL;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) ||
            st.st_size <= 0 ||
            static_cast<uint64_t>(st.st_size) > kMaxInfoPlistBytes) {
        close(fd);
        return {};
    }

    const size_t expectedSize = static_cast<size_t>(st.st_size);
    std::vector<uint8_t> bytes(expectedSize);
    size_t totalRead = 0;
    while (totalRead < expectedSize) {
        const ssize_t n = read(
            fd, bytes.data() + totalRead, expectedSize - totalRead);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            return {};
        }
        if (n == 0) {
            break;
        }
        totalRead += static_cast<size_t>(n);
    }
    close(fd);
    if (totalRead == 0) {
        return {};
    }

    CFDataRef data = CFDataCreate(
        kCFAllocatorDefault, bytes.data(), static_cast<CFIndex>(totalRead));
    if (data == nullptr) {
        return {};
    }
    CFPropertyListRef plist = CFPropertyListCreateWithData(
        kCFAllocatorDefault, data, kCFPropertyListImmutable, nullptr, nullptr);
    CFRelease(data);
    if (plist == nullptr) {
        return {};
    }

    std::string resultValue;
    if (CFGetTypeID(plist) == CFDictionaryGetTypeID()) {
        const void *value = CFDictionaryGetValue(
            static_cast<CFDictionaryRef>(plist), key);
        if (value != nullptr &&
                CFGetTypeID(value) == CFStringGetTypeID()) {
            CFStringRef stringRef = static_cast<CFStringRef>(value);
            const CFIndex length = CFStringGetLength(stringRef);
            const CFIndex maxSize = CFStringGetMaximumSizeForEncoding(
                length, kCFStringEncodingUTF8) + 1;
            if (length > 0 && maxSize > 1 && maxSize <= 1024) {
                std::string buffer(static_cast<size_t>(maxSize), '\0');
                if (CFStringGetCString(
                        stringRef, buffer.data(), maxSize,
                        kCFStringEncodingUTF8)) {
                    buffer.resize(strlen(buffer.c_str()));
                    resultValue = std::move(buffer);
                }
            }
        }
    }
    CFRelease(plist);
    return resultValue;
}

static std::string LC32ReadBundleIdentifierFromExecPath(const char *execPath) {
    return LC32ReadBundleInfoStringFromExecPath(
        execPath, CFSTR("CFBundleIdentifier"));
}

static std::string LC32ReadBundleNameFromExecPath(const char *execPath) {
    return LC32ReadBundleInfoStringFromExecPath(
        execPath, CFSTR("CFBundleName"));
}

static void LC32RegisterMemoryPressureListener() {
    static dispatch_source_t memoryPressureSource = nullptr;
    if (memoryPressureSource != nullptr) {
        return;
    }
    dispatch_queue_t queue = dispatch_get_global_queue(
        QOS_CLASS_USER_INITIATED, 0);
    memoryPressureSource = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
        DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
        queue);
    if (memoryPressureSource == nullptr) {
        return;
    }
    dispatch_source_set_event_handler(memoryPressureSource, ^{
        const unsigned long pressure =
            dispatch_source_get_data(memoryPressureSource);
        if ((pressure & (DISPATCH_MEMORYPRESSURE_WARN |
                         DISPATCH_MEMORYPRESSURE_CRITICAL)) == 0) {
            return;
        }
        fprintf(stderr,
            "LC32: host memory pressure event (0x%lx); notifying guest\n",
            pressure);
        using NotifyFn = void (*)(void);
        if (auto notifyHook = reinterpret_cast<NotifyFn>(
                dlsym(RTLD_DEFAULT, "LC32NotifyGuestMemoryWarning"))) {
            notifyHook();
        } else {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetLocalCenter(),
                CFSTR("UIApplicationDidReceiveMemoryWarningNotification"),
                nullptr, nullptr, true);
        }
    });
    dispatch_resume(memoryPressureSource);
}

static bool LC32IsSafeBundleIdentifier(const std::string &bundleID) {
    if (bundleID.empty() || bundleID.size() > 255) {
        return false;
    }
    if (bundleID.find("..") != std::string::npos) {
        return false;
    }
    for (char c : bundleID) {
        const unsigned char ch = static_cast<unsigned char>(c);
        const bool allowed =
            (ch >= 'A' && ch <= 'Z') ||
            (ch >= 'a' && ch <= 'z') ||
            (ch >= '0' && ch <= '9') ||
            ch == '.' || ch == '_' || ch == '-';
        if (!allowed) {
            return false;
        }
    }
    return true;
}

static bool LC32IsAllowedEnvFileKey(const std::string &key) {
    if (key.empty()) {
        return false;
    }
    for (char c : key) {
        const unsigned char ch = static_cast<unsigned char>(c);
        const bool allowed =
            (ch >= 'A' && ch <= 'Z') ||
            (ch >= 'a' && ch <= 'z') ||
            (ch >= '0' && ch <= '9') ||
            ch == '_';
        if (!allowed) {
            return false;
        }
    }
    return key.compare(0, 5, "LC32_") == 0 ||
        key.compare(0, 16, "CLASSIC_OVERRIDE") == 0 ||
        key.compare(0, 9, "DYNARMIC_") == 0 ||
        key == "NATIVE_GUEST_THREADS";
}

static void LC32ApplyEnvFileIfPresent(
        const std::string &path,
        std::vector<std::string> *appliedKeys = nullptr) {
    const int fd = open(path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (errno != ENOENT) {
            LC32_DEBUG_PRINTF("LC32: open(%s) failed: %s\n",
                path.c_str(), strerror(errno));
        }
        return;
    }

    struct stat st = {};
    constexpr size_t kMaxEnvFileBytes = 16 * 1024;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        return;
    }
    if (st.st_size < 0 || static_cast<uint64_t>(st.st_size) > kMaxEnvFileBytes) {
        fprintf(stderr,
            "LC32: ignoring env file %s exceeding 16 KiB limit\n",
            path.c_str());
        close(fd);
        return;
    }

    std::string content(kMaxEnvFileBytes + 1, '\0');
    size_t totalRead = 0;
    while (totalRead <= kMaxEnvFileBytes) {
        const ssize_t n = read(
            fd, content.data() + totalRead, (kMaxEnvFileBytes + 1) - totalRead);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            return;
        }
        if (n == 0) {
            break;
        }
        totalRead += static_cast<size_t>(n);
    }
    close(fd);
    if (totalRead > kMaxEnvFileBytes) {
        fprintf(stderr,
            "LC32: ignoring env file %s exceeding 16 KiB limit\n",
            path.c_str());
        return;
    }
    content.resize(totalRead);
    if (content.find('\0') != std::string::npos) {
        fprintf(stderr,
            "LC32: ignoring env file %s containing NUL bytes\n",
            path.c_str());
        return;
    }

    auto trim = [](const std::string &input) -> std::string {
        size_t start = 0;
        while (start < input.size() &&
                (input[start] == ' ' || input[start] == '\t' ||
                 input[start] == '\r')) {
            start++;
        }
        size_t end = input.size();
        while (end > start &&
                (input[end - 1] == ' ' || input[end - 1] == '\t' ||
                 input[end - 1] == '\r')) {
            end--;
        }
        return input.substr(start, end - start);
    };

    size_t lineStart = 0;
    while (lineStart < content.size()) {
        const size_t lineEnd = content.find('\n', lineStart);
        const std::string rawLine = (lineEnd == std::string::npos)
            ? content.substr(lineStart)
            : content.substr(lineStart, lineEnd - lineStart);
        lineStart = (lineEnd == std::string::npos)
            ? content.size()
            : lineEnd + 1;

        const std::string line = trim(rawLine);
        if (line.empty() || line[0] == '#') {
            continue;
        }
        const size_t eq = line.find('=');
        if (eq == std::string::npos) {
            continue;
        }
        const std::string key = trim(line.substr(0, eq));
        const std::string value = trim(line.substr(eq + 1));
        if (!LC32IsAllowedEnvFileKey(key)) {
            fprintf(stderr,
                "LC32: ignoring disallowed env key '%s' in %s\n",
                key.c_str(), path.c_str());
            continue;
        }
        if (appliedKeys != nullptr) {
            appliedKeys->push_back(key);
        }
        if (getenv(key.c_str()) == nullptr) {
            if (setenv(key.c_str(), value.c_str(), 0) == 0) {
                fprintf(stderr,
                    "LC32: env[%s]: set %s=%s\n",
                    path.c_str(), key.c_str(), value.c_str());
            }
        }
    }
}

static void LC32ApplyBuiltInBundleQuirks(const std::string &bundleID) {
    if (bundleID.empty()) {
        return;
    }

    auto applyQuirk = [&](const char *key, const char *value) {
        if (getenv(key) != nullptr) {
            return;
        }
        if (setenv(key, value, 0) == 0) {
            fprintf(stderr, "LC32: quirk[%s]: set %s=%s\n",
                bundleID.c_str(), key, value);
        }
    };

    auto equalsIgnoreCase = [&](const char *expected) {
        return strcasecmp(bundleID.c_str(), expected) == 0;
    };

    auto hasPrefixIgnoreCase = [&](const char *prefix) {
        const size_t prefixLen = strlen(prefix);
        return bundleID.size() >= prefixLen &&
            strncasecmp(bundleID.c_str(), prefix, prefixLen) == 0;
    };

    struct BundleQuirkKV {
        const char *key;
        const char *value;
    };
    struct BundleQuirkRule {
        const char *pattern;
        bool isPrefix;
        BundleQuirkKV quirks[4];
    };

    // Specific game entries must precede generic publisher prefixes so more
    // targeted defaults win; setenv(..., 0) always preserves user overrides.
    static constexpr BundleQuirkRule kQuirkRules[] = {
        // --- Existing exact/specific quirks ---
        {"com.foursakenmedia.civilwar", false,
            {{"LC32_REVERSE_ATTRIB_LOCATIONS", "1"}, {nullptr, nullptr}}},
        {"com.ea.realracing3.bv", false,
            {{"LC32_FIX_TEXTURE_MIN_FILTER", "0"}, {nullptr, nullptr}}},
        {"com.disney.SwampyGame", false,
            {{"LC32_HW_MACHINE", "iPhone2,1"}, {nullptr, nullptr}}},
        {"com.anarchyent.mcwikipaid", false,
            {{"LC32_SCREEN_SCALE", "2"}, {nullptr, nullptr}}},
        {"com.gameloft.BIA", false,
            {{"LC32_ZERO_STACK_AFTER_HOST_CALL", "52"}, {nullptr, nullptr}}},
        {"com.activision.kiwipad", false,
            {{"LC32_FOV_SCALE", "2"}, {nullptr, nullptr}}},
        {"com.indiagames.brucelee", false,
            {{"LC32_IGNORE_GL_ERRORS", "1"}, {nullptr, nullptr}}},
        {"com.2k.bioshock", false,
            {{"LC32_IGNORE_GL_ERRORS", "1"},
             {"LC32_HW_MACHINE", "iPhone5,3"},
             {nullptr, nullptr}}},
        {"com.2kgames.bioshock", false,
            {{"LC32_IGNORE_GL_ERRORS", "1"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_HW_MACHINE", "iPhone5,3"}}},
        {"com.lego.NinjagoSpinjitzuScavengerHunt", false,
            {{"LC32_FIX_TEXTURE_MIN_FILTER", "1"}, {nullptr, nullptr}}},
        {"com.lego.riseofthesnakes", false,
            {{"LC32_FIX_TEXTURE_MIN_FILTER", "1"}, {nullptr, nullptr}}},
        {"com.lego.ninjago.thefinalbattle", false,
            {{"LC32_FIX_TEXTURE_MIN_FILTER", "1"}, {nullptr, nullptr}}},
        {"fi.twomenandadog.zombiecatchers", false,
            {{"LC32_IGNORE_MAIN_RUNLOOP_STOP", "1"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {nullptr, nullptr}}},
        {"com.squareenix.dxm", false,
            {{"LC32_MACH_SEMAPHORE_WAKE_MS", "100"}, {nullptr, nullptr}}},
        {"com.nexonmobile.dnfswordman", false,
            {{"LC32_LIMIT_FPS", "30"}, {nullptr, nullptr}}},
        {"com.dodreams.crashonwheels", false,
            {{"LC32_PREFER_GLES2_CONTEXT", "1"}, {nullptr, nullptr}}},
        {"com.wb.GreenLantern", false,
            {{"LC32_PREFER_GLES2_CONTEXT", "1"}, {nullptr, nullptr}}},
        {"com.telltalegames.MC100", false,
            {{"LC32_PREFER_GLES2_CONTEXT", "1"}, {nullptr, nullptr}}},
        {"com.ea.simcitybv", false,
            {{"LC32_PREFERRED_LANGUAGES", "en"}, {nullptr, nullptr}}},
        {"com.ea.simcityinc", false,
            {{"LC32_PREFERRED_LANGUAGES", "en"}, {nullptr, nullptr}}},
        {"com.glu.ewarriors2", false,
            {{"LC32_DISABLE_METAL", "1"},
             {"LC32_MEMORY_LIMIT_MB", "512"},
             {nullptr, nullptr}}},
        {"com.turner.timetangle", false,
            {{"LC32_DISABLE_METAL", "1"},
             {"LC32_MEMORY_LIMIT_MB", "512"},
             {nullptr, nullptr}}},
        {"com.turner.mixels", false,
            {{"LC32_DISABLE_METAL", "1"},
             {"LC32_MEMORY_LIMIT_MB", "512"},
             {nullptr, nullptr}}},
        {"com.yuguosoft.robo5", false,
            {{"LC32_DISABLE_METAL", "1"},
             {"LC32_MEMORY_LIMIT_MB", "512"},
             {nullptr, nullptr}}},
        {"com.miHoYo.HSoDUS", false,
            {{"LC32_DISABLE_METAL", "1"},
             {"LC32_MEMORY_LIMIT_MB", "512"},
             {nullptr, nullptr}}},

        // --- Targeted scale / accelerometer quirks ---
        {"com.zynga.zombiesmash", true,
            {{"LC32_SCREEN_SCALE", "2"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {nullptr, nullptr}}},
        {"com.gamedoctors.zombiesmash", true,
            {{"LC32_SCREEN_SCALE", "2"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {nullptr, nullptr}}},
        {"com.trinitigame.doodletruck", true,
            {{"LC32_SCREEN_SCALE", "2"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {nullptr, nullptr}}},
        {"com.alawar.farmfrenzy", true,
            {{"LC32_SCREEN_SCALE", "2"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {nullptr, nullptr}}},
        {"com.alawar.ifarmfrenzy", true,
            {{"LC32_SCREEN_SCALE", "2"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {nullptr, nullptr}}},
        {"com.g5e.farmfrenzy", true,
            {{"LC32_SCREEN_SCALE", "2"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {nullptr, nullptr}}},
        {"com.demansol.collapsethemall", true,
            {{"LC32_SYNTHETIC_ACCELEROMETER", "1"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {nullptr, nullptr}}},

        // --- Gameloft flagship titles (before com.gameloft. prefix) ---
        {"com.gameloft.nova3", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.moderncombat3", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.moderncombat4", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.asphalt7", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.asphalt8", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.gangstarrio", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.gangstar3", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.gangstarvegas", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.gangstar4", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.dungeonhunter2", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.dungeonhunter3", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.dungeonhunter4", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.tintin", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.sixguns", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.axewar", true, // Wild Blood
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.wildblood", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.gameloft.backstab", true,
            {{"LC32_DEFER_FREE", "1"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"}}},

        // --- EA flagship titles (before com.ea. prefix) ---
        {"com.ea.deadspace.bv", false,
            {{"LC32_HW_MACHINE", "iPhone5,1"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"}}},
        {"com.ea.deadspace.inc", false,
            {{"LC32_HW_MACHINE", "iPhone5,1"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"}}},
        {"com.ea.deadspace", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.ea.masseffectinfiltrator", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.ea.mirrorsedge", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.ea.nfs", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.ea.needforspeed", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.ea.realracing", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.ea.games.r3", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.firemint.realracing2", true,
            {{"LC32_HW_MACHINE", "iPhone5,1"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"}}},
        {"com.firemint.realracing", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.ea.redalert", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.ea.battlefield", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.ea.bfbc2", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.ea.fifa", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},

        // --- Capcom flagship titles (before jp.co.capcom. prefix) ---
        {"jp.co.capcom.deadrisingus", false,
            {{"LC32_HW_MACHINE", "iPhone3,1"},
             {"LC32_SUBPIXEL_OFFSET", "0.01"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"}}},
        {"jp.co.capcom.mhp2gjp", false,
            {{"LC32_IOS_VERSION", "7.0"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"}}},
        {"jp.co.capcom.mhp2gwd", false,
            {{"LC32_IOS_VERSION", "7.0"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"}}},
        {"jp.co.capcom.biohazard4", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"jp.co.capcom.re4", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"jp.co.capcom.residentevil4", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"jp.co.capcom.sf4", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"jp.co.capcom.streetfighter4", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"jp.co.capcom.dmc4", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"jp.co.capcom.devilmaycry4", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"jp.co.capcom.monsterhunter", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},

        // --- Rockstar flagship titles (before com.rockstargames. prefix) ---
        {"com.rockstargames.gta3vc", false,
            {{"LC32_IOS_VERSION", "7.0"},
             {"LC32_HW_MACHINE", "iPhone4,1"},
             {"LC32_IGNORE_GL_ERRORS", "1"}}},
        {"com.rockstargames.gta3", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.rockstargames.gtavc", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.rockstargames.gtactw", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.rockstargames.chinatownwars", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.rockstargames.maxpayne", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},

        // --- Gamevil specific (Inotia) ---
        {"com.gamevil.inotia", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},

        // --- Generic publisher prefixes ---
        {"com.pangea.", true,
            {{"LC32_IGNORE_GL_ERRORS", "1"}, {nullptr, nullptr}}},
        {"com.pangeasoft.", true,
            {{"LC32_IGNORE_GL_ERRORS", "1"}, {nullptr, nullptr}}},
        {"com.gameloft.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.ea.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"jp.co.capcom.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.rockstargames.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.epicgames.", true,
            {{"LC32_IGNORE_GL_ERRORS", "1"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {nullptr, nullptr}}},
        {"com.chairentertainment.", true,
            {{"LC32_IGNORE_GL_ERRORS", "1"},
             {"LC32_DISABLE_LEGACY_ADS", "1"},
             {nullptr, nullptr}}},
        {"com.topgear.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.popcap.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.chillingo.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.halfbrick.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.rovio.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.disney.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.sega.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.konami.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"jp.konami.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.namco.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.namcobandai.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.namcobandaigames.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.glu.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.zynga.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.gamevil.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.kairosoft.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"net.kairosoft.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.squareenix.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.square-enix.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.firemint.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.bulkypix.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.backflipstudios.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.outfit7.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.imangi.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.kiloo.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"}, {nullptr, nullptr}}},
        {"com.midasplayer.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.supercell.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.fingersoft.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.zeptolab.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
        {"com.playgendary.", true,
            {{"LC32_DISABLE_LEGACY_ADS", "1"},
             {"LC32_IGNORE_GL_ERRORS", "1"},
             {nullptr, nullptr}}},
    };

    for (const BundleQuirkRule &rule : kQuirkRules) {
        const bool matched = rule.isPrefix
            ? hasPrefixIgnoreCase(rule.pattern)
            : equalsIgnoreCase(rule.pattern);
        if (!matched) {
            continue;
        }
        for (const BundleQuirkKV &kv : rule.quirks) {
            if (kv.key == nullptr) {
                break;
            }
            applyQuirk(kv.key, kv.value);
        }
    }
    for (unsigned i = 0;
            i < sizeof(LC32BuiltinGameSettings) /
                sizeof(LC32BuiltinGameSettings[0]);
            ++i) {
        if (equalsIgnoreCase(LC32BuiltinGameSettings[i].bundleIdentifier)) {
            applyQuirk(LC32BuiltinGameSettings[i].key,
                       LC32BuiltinGameSettings[i].value);
        }
    }
}

int LC32RunGuest(int argc, char* argv[], char* envp[]) {
    if(argc < 2 || argv == nullptr || argv[0] == nullptr ||
            argv[1] == nullptr) {
        printf("Usage: %s <path> argv...\n",
            argv != nullptr && argv[0] != nullptr ?
                argv[0] : "LiveExec32");
        return 1;
    }

    signal(SIGPIPE, SIG_IGN);

    const std::string configuredGuestHome =
        LC32GuestBootstrap::SelectConfiguredHomeDirectory(
            getenv("LC32_GUEST_HOME"), getenv("LC_HOME_PATH"),
            getenv("HOME"), TARGET_OS_SIMULATOR);

    /*
     * Snapshot explicit guest variables before any setenv call can replace
     * the process environment array.  The extra ENV component keeps this
     * operator-facing namespace separate from LC32_GUEST_HOME,
     * LC32_GUEST_EXECUTABLE, and other launcher/build controls.
     */
    auto guestEnvironmentSelection =
        LC32GuestBootstrap::CollectEnvironment(envp);
    for(const std::string &name :
            guestEnvironmentSelection.rejectedSourceNames) {
        fprintf(stderr,
            "LC32: ignoring malformed guest environment variable %s\n",
            name.c_str());
    }

#if TARGET_OS_SIMULATOR
    // Simulator data containers may be symlinked to a shorter /var path.
    // Keep native Foundation search URLs consistent with the resolved home
    // already used by guest Foundation and POSIX, without changing device
    // path spellings. Snapshot envp above before either setenv can replace it.
    if(!configuredGuestHome.empty() &&
            (setenv("HOME", configuredGuestHome.c_str(), 1) != 0 ||
             setenv("CFFIXED_USER_HOME", configuredGuestHome.c_str(), 1) != 0)) {
        fprintf(stderr, "LC32: could not configure simulator home: %s\n",
            strerror(errno));
        return 1;
    }
#endif
    
    // NativeGuestThreadsRequested() caches this setting during initialization.
    ConfigureGuestThreadMode(argv[0]);

    const auto launchStart = LC32Launch::Clock::now();
    char resolvedPreExecPath[PATH_MAX];
    const char *preExecPath = argv[1];
    std::string preGuestHome = configuredGuestHome.empty() ?
        "/var/mobile" : configuredGuestHome;
    if (realpath(preExecPath, resolvedPreExecPath) != NULL) {
        preExecPath = resolvedPreExecPath;
        const std::string preExecStr(preExecPath);
        const std::string docsApps = "/Documents/Applications/";
        const size_t appsPos = preExecStr.find(docsApps);
        if (configuredGuestHome.empty() &&
                appsPos != std::string::npos && appsPos != 0) {
            preGuestHome = preExecStr.substr(0, appsPos);
        }
    }
    const std::string preBundleID =
        LC32ReadBundleIdentifierFromExecPath(preExecPath);
    LC32Launch::Begin(launchStart, preGuestHome, preBundleID, preExecPath);
    LC32Translations::Configure(preGuestHome, preBundleID, preExecPath);
    (void)LC32AotTryLoadFromExecutablePath(preExecPath);

    // initialize page table, callback, Jit objects, paths
    if (!Dynarmic_nativeInitialize()) {
        fprintf(stderr, "Failed to initialize Dynarmic.\n");
        return 1;
    }
    struct DynarmicRuntimeCleanup {
        ~DynarmicRuntimeCleanup() {
            Dynarmic_nativeDestroy();
        }
    } dynarmicRuntimeCleanup;
    setupPathEnvs(argv[0]);
    
    // Make the executable and its adjacent bundle resources visible at the
    // path dyld publishes through _NSGetExecutablePath.  Without this mount,
    // guest file syscalls prepend ROOT_PATH to an absolute host-side argv[1],
    // causing CFBundleGetMainBundle() to return NULL.
    char resolvedExecPath[PATH_MAX];
    const char *execPath = argv[1];
    std::string guestHome = configuredGuestHome.empty() ?
        "/var/mobile" : configuredGuestHome;
    if (realpath(execPath, resolvedExecPath) != NULL) {
        execPath = resolvedExecPath;
        const char *lastSlash = strrchr(execPath, '/');
        if (lastSlash != NULL && lastSlash != execPath) {
            const std::string execDirectory(
                execPath, static_cast<size_t>(lastSlash - execPath));
            sharedHandle.fs->addMountpoint(execDirectory, execDirectory);
        }

        const std::string executablePath(execPath);
        const std::string documentsApplications = "/Documents/Applications/";
        const size_t applicationsOffset =
            executablePath.find(documentsApplications);
        if (configuredGuestHome.empty() &&
                applicationsOffset != std::string::npos &&
                applicationsOffset != 0) {
            guestHome = executablePath.substr(0, applicationsOffset);
            if (getuid() != 0) {
                sharedHandle.fs->addMountpoint(guestHome, guestHome);
            }
        }
    }
    if(!configuredGuestHome.empty() && getuid() != 0) {
        sharedHandle.fs->addMountpoint(guestHome, guestHome);
    }
    setenv("LC32_GUEST_HOME", guestHome.c_str(), 1);
    if(!guestHome.empty() && guestHome != "/" &&
            (!configuredGuestHome.empty() || guestHome != "/var/mobile" ||
             getuid() == 0)) {
        auto ensureDirectory = [](const std::string &dirPath) {
            if(mkdir(dirPath.c_str(), 0755) != 0 && errno != EEXIST) {
                LC32_DEBUG_PRINTF("LC32: mkdir(%s) failed: %s\n",
                    dirPath.c_str(), strerror(errno));
            }
        };
        ensureDirectory(guestHome + "/Documents");
        ensureDirectory(guestHome + "/Library");
        ensureDirectory(guestHome + "/Library/Preferences");
        ensureDirectory(guestHome + "/Library/Caches");
        ensureDirectory(guestHome + "/tmp");
    }

    // Apply per-container/per-bundle env files and built-in compatibility quirks
    // before mapping the executable or reading LC32_MEMORY_LIMIT_MB.
    std::vector<std::string> envFileKeys;
    const std::string bundleID = LC32ReadBundleIdentifierFromExecPath(execPath);
    if (!bundleID.empty()) {
        setenv("LC32_BUNDLE_ID", bundleID.c_str(), 1);
    }
    LC32ApplyEnvFileIfPresent(
        guestHome + "/Library/Preferences/lc32-env.txt", &envFileKeys);
    if (const char *lcHomeEnv = getenv("LC_HOME_PATH")) {
        if (lcHomeEnv[0] != '\0') {
            const std::string lcHome(lcHomeEnv);
            if (LC32IsSafeBundleIdentifier(bundleID)) {
                LC32ApplyEnvFileIfPresent(
                    lcHome + "/LiveExec32-Games/" + bundleID + ".env", &envFileKeys);
            }
            LC32ApplyEnvFileIfPresent(
                lcHome + "/LiveExec32.env", &envFileKeys);
        }
    }
    if (LC32IsSafeBundleIdentifier(bundleID)) {
        char jbGameEnvPath[PATH_MAX];
        const std::string relGameEnv =
            "/var/mobile/Library/Preferences/LiveExec32-Games/" + bundleID + ".env";
        if (LC32ResolveJBRootPath(
                relGameEnv.c_str(), jbGameEnvPath, sizeof(jbGameEnvPath)) != nullptr) {
            LC32ApplyEnvFileIfPresent(jbGameEnvPath, &envFileKeys);
        }
        LC32ApplyEnvFileIfPresent(
            "/private/var/idroid/lc32-env/" + bundleID + ".env", &envFileKeys);
    }
    {
        char jbGlobalEnvPath[PATH_MAX];
        if (LC32ResolveJBRootPath(
                "/var/mobile/Library/Preferences/LiveExec32.env",
                jbGlobalEnvPath, sizeof(jbGlobalEnvPath)) != nullptr) {
            LC32ApplyEnvFileIfPresent(jbGlobalEnvPath, &envFileKeys);
        }
    }
    LC32ApplyEnvFileIfPresent(
        "/private/var/idroid/lc32-env/global.env", &envFileKeys);
    LC32ApplyBuiltInBundleQuirks(bundleID);
    if (const char *aotEnv = getenv("LC32_AOT")) {
        if (strcmp(aotEnv, "0") == 0 ||
                strcasecmp(aotEnv, "false") == 0 ||
                strcasecmp(aotEnv, "no") == 0) {
            LC32AotReset();
        }
    }

    extern std::string LC32MaybeCreateShortHomeAlias(
        const std::string &configuredHome);
    const std::string effectiveGuestHome =
        LC32MaybeCreateShortHomeAlias(guestHome);
    if (effectiveGuestHome != guestHome) {
        fprintf(stderr, "LC32: LC32_SHORT_HOME alias %s -> %s\n",
            effectiveGuestHome.c_str(), guestHome.c_str());
        if (getuid() != 0) {
            sharedHandle.fs->addMountpoint(effectiveGuestHome, guestHome);
        }
        guestHome = effectiveGuestHome;
        setenv("LC32_GUEST_HOME", guestHome.c_str(), 1);
    }

    /* Publish the executable only after its load commands have populated the
     * SDK version. UIKit uses presence of this environment value as the
     * readiness guard for caching legacy canvas policy, where SDK zero is a
     * meaningful value for early binaries rather than "not initialized". */
    guestExecutableSDKVersion = 0;
    u32 execAddr = Dynarmic_map_file(false, 0x11000000, execPath);
    (void)LC32AotVerifyMappedBase(execAddr);
    // Bundle discovery also needs the legacy HOME alias in LiveContainer,
    // independently of the host SDK or UIKit's native compatibility mode.
    int legacyLayoutError = LC32GuestBootstrap::EnsureLegacyBundleLayout(
        configuredGuestHome, execPath, guestExecutableSDKVersion);
    if(legacyLayoutError == EEXIST && !configuredGuestHome.empty()) {
        const std::string executablePath(execPath);
        const std::size_t slash = executablePath.find_last_of('/');
        if(slash != std::string::npos && slash != 0) {
            const std::string bundlePath = executablePath.substr(0, slash);
            const std::string executableName = executablePath.substr(slash + 1);
            struct stat bundleStat = {};
            if(bundlePath.size() > 4 &&
                    bundlePath.compare(bundlePath.size() - 4, 4, ".app") == 0 &&
                    !executableName.empty() &&
                    stat(bundlePath.c_str(), &bundleStat) == 0) {
                auto unlinkIfStaleSymlink = [&](const std::string &aliasPath,
                        bool skipManagedTarget) {
                    struct stat linkStat = {};
                    if(lstat(aliasPath.c_str(), &linkStat) != 0 ||
                            !S_ISLNK(linkStat.st_mode)) {
                        return false;
                    }
                    if(skipManagedTarget) {
                        char target[sizeof(
                            LC32GuestBootstrap::LegacyBundleManagedTarget)];
                        const ssize_t len = readlink(
                            aliasPath.c_str(), target, sizeof(target));
                        if(len == sizeof(
                                LC32GuestBootstrap::LegacyBundleManagedTarget) - 1 &&
                                memcmp(target,
                                    LC32GuestBootstrap::LegacyBundleManagedTarget,
                                    static_cast<size_t>(len)) == 0) {
                            return false;
                        }
                    }
                    struct stat targetStat = {};
                    if(stat(aliasPath.c_str(), &targetStat) == 0 &&
                            targetStat.st_dev == bundleStat.st_dev &&
                            targetStat.st_ino == bundleStat.st_ino) {
                        return false;
                    }
                    return unlink(aliasPath.c_str()) == 0;
                };
                const bool removedOuter = unlinkIfStaleSymlink(
                    configuredGuestHome + "/" +
                        LC32GuestBootstrap::LegacyBundleAliasName,
                    true);
                const std::string namedAlias =
                    configuredGuestHome + "/" + executableName + ".app";
                const bool removedNamed = unlinkIfStaleSymlink(
                    namedAlias, false);
                if(removedOuter || removedNamed) {
                    legacyLayoutError =
                        LC32GuestBootstrap::EnsureLegacyBundleLayout(
                            configuredGuestHome, execPath,
                            guestExecutableSDKVersion);
                    if(legacyLayoutError == EEXIST && removedNamed) {
                        if(symlink(bundlePath.c_str(),
                                namedAlias.c_str()) == 0) {
                            legacyLayoutError = 0;
                        } else {
                            legacyLayoutError = errno;
                        }
                    }
                }
            }
        }
    }
    if(legacyLayoutError != 0) {
        fprintf(stderr, "LC32: could not expose the legacy app bundle in HOME: %s\n",
            strerror(legacyLayoutError));
    }
    if (!configuredGuestHome.empty()) {
        const std::string cfBundleName = LC32ReadBundleNameFromExecPath(execPath);
        if (!cfBundleName.empty() && cfBundleName.size() <= 200 &&
                cfBundleName != "." && cfBundleName != ".." &&
                cfBundleName.find('/') == std::string::npos) {
            const std::string execStr(execPath);
            const size_t slash = execStr.find_last_of('/');
            if (slash != std::string::npos && slash != 0) {
                const std::string bundleDir = execStr.substr(0, slash);
                const std::string cfAlias =
                    configuredGuestHome + "/" + cfBundleName + ".app";
                struct stat existing = {};
                if (lstat(cfAlias.c_str(), &existing) != 0 && errno == ENOENT) {
                    (void)symlink(bundleDir.c_str(), cfAlias.c_str());
                }
            }
        }
    }
    LC32RegisterMemoryPressureListener();
    setenv("LC32_GUEST_EXECUTABLE", execPath, 1);
    LC32ConfigureLegacyAppTransportSecurity(
        guestExecutableSDKVersion);
    
    // map dyld
    const char *dyldPath = getenv("DYLD_PATH");
    LC32_DEBUG_PRINTF("Loading dyld at DYLD_PATH %s\n", dyldPath);
    Dynarmic_map_file(true, 0x10000000, dyldPath);
    InstallGuestTracepointsFromEnvironment();
    LC32_DEBUG_PRINTF("entry point: 0x%x\n", threadHandle.jit->Regs()[15]);
    
    // commpage 0xffff4000+0x1000
    u32 commpage = Dynarmic_mmap(0xffff4000, 0x1000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
    sharedHandle.ucb->MemoryWrite16(commpage + 0x1E, 3); // version
    sharedHandle.ucb->MemoryWrite32(commpage + 0x20, 0x9000);
    sharedHandle.ucb->MemoryWrite8(commpage + 0x22, 2); // number of CPUs
    sharedHandle.ucb->MemoryWrite8(commpage + 0x24, DYN_PAGE_BITS); // 32-bit page shift
    sharedHandle.ucb->MemoryWrite16(commpage + 0x26, 64); // cache line size
    //sharedHandle.ucb->MemoryWrite32(commpage + 0x28, 128); // sched count
    sharedHandle.ucb->MemoryWrite8(commpage + 0x34, 2); // active CPUs
    sharedHandle.ucb->MemoryWrite8(commpage + 0x35, 2); // physical CPUs
    sharedHandle.ucb->MemoryWrite8(commpage + 0x36, 2); // logical CPUs
    sharedHandle.ucb->MemoryWrite8(commpage + 0x37, DYN_PAGE_BITS); // kernel page shift
    uint32_t memoryLimitBytes = 0x40000000u; // default 1 GiB
    if(const char *memLimitEnv = getenv("LC32_MEMORY_LIMIT_MB")) {
        if(memLimitEnv[0] != '\0') {
            char *end = nullptr;
            unsigned long long limitMB = strtoull(memLimitEnv, &end, 10);
            if(end != memLimitEnv && *end == '\0') {
                if(limitMB < 256ULL) {
                    limitMB = 256ULL;
                } else if(limitMB > 2048ULL) {
                    limitMB = 2048ULL;
                }
                memoryLimitBytes =
                    static_cast<uint32_t>(limitMB * 1024ULL * 1024ULL);
            }
        }
    }
    sharedHandle.ucb->MemoryWrite32(commpage + 0x38, memoryLimitBytes); // max memory size
    // _COMM_PAGE_TIME_DATA_START (+0x40) stays zeroed from MAP_ANONYMOUS
    // (nt_generation=0, gtod_generation=0) so libc falls back safely.
    const int64_t approxEpoch =
        static_cast<int64_t>(time(nullptr)) + LC32FakeDateOffsetSeconds();
    const uint32_t approxTime = static_cast<uint32_t>(
        approxEpoch > 0 ? approxEpoch : 0);
    sharedHandle.ucb->MemoryWrite32(commpage + 0x80, approxTime); // _COMM_PAGE_APPROX_TIME
    sharedHandle.ucb->MemoryWrite32(commpage + 0x84, 0);          // zero upper word (no overlap with +0x88)
    sharedHandle.ucb->MemoryWrite8(commpage + 0x88, 0);           // _COMM_PAGE_APPROX_TIME_SUPPORTED = 0

    using AvailMemFn = size_t (*)(void);
    if (auto availMem = reinterpret_cast<AvailMemFn>(
            dlsym(RTLD_DEFAULT, "os_proc_available_memory"))) {
        const size_t availBytes = availMem();
        constexpr size_t kWarnBytes = 1536ULL * 1024ULL * 1024ULL;
        if (availBytes > 0 && availBytes < kWarnBytes) {
            fprintf(stderr,
                "LC32: low available memory (%.0f MiB); consider LC32_MEMORY_LIMIT_MB=512 if heavy apps Jetsam-crash\n",
                static_cast<double>(availBytes) / (1024.0 * 1024.0));
        }
    }
    
    // allocate stack guards and stack buffer for dyld
    constexpr u32 InvalidGuestMapping = static_cast<u32>(-1);
    constexpr u32 DyldStackSize = 0xff000;
    constexpr u32 DyldStackGuardSize = 0x1000;
    constexpr u32 DyldStackMappingSize =
        DyldStackGuardSize + DyldStackSize + DyldStackGuardSize;
    const u32 dyldStackGuardStart = Dynarmic_mmap(
        0x80000000, DyldStackMappingSize, PROT_NONE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if(dyldStackGuardStart == InvalidGuestMapping) {
        fprintf(stderr, "LC32: could not allocate the guest initial stack\n");
        return 1;
    }
    const u32 dyldStack = dyldStackGuardStart + DyldStackGuardSize;
    if(Dynarmic_mprotect(
            dyldStack, DyldStackSize, PROT_READ | PROT_WRITE) != 0) {
        fprintf(stderr, "LC32: could not protect the guest initial stack\n");
        return 1;
    }

    std::vector<std::string> guestArguments;
    guestArguments.reserve(static_cast<size_t>(argc - 1));
    for(int index = 1; index < argc; index++) {
        guestArguments.emplace_back(argv[index] ? argv[index] : "");
    }

    // Forward host-configured compatibility flags (from envp, env files, or
    // built-in bundle quirks) into the guest environment without overriding
    // explicit LC32_GUEST_ENV_* entries.
    auto forwardHostVarToGuest = [&](const char *name) {
        if (name == nullptr || name[0] == '\0' ||
                strcmp(name, "HOME") == 0 ||
                strcmp(name, "NATIVE_GUEST_THREADS") == 0 ||
                strcmp(name, "DYLD_SHARED_REGION") == 0) {
            return;
        }
        if (const char *hostValue = getenv(name)) {
            guestEnvironmentSelection.values.emplace(name, hostValue);
        }
    };
    for (const std::string &key : envFileKeys) {
        forwardHostVarToGuest(key.c_str());
    }
    for (const char *name : {
            "LC32_DISABLE_LEGACY_ADS",
            "LC32_DISABLE_METAL",
            "LC32_IGNORE_GL_ERRORS",
            "LC32_IGNORE_MAIN_RUNLOOP_STOP",
            "LC32_MEMORY_LIMIT_MB",
            "LC32_OFFLINE_MODE",
            "LC32_IOS_VERSION",
            "LC32_PREFER_GLES2_CONTEXT",
            "LC32_PREFERRED_LANGUAGES",
            "LC32_HW_MACHINE",
            "LC32_FIX_TEXTURE_MIN_FILTER",
            "LC32_LIMIT_FPS",
            "LC32_REVERSE_ATTRIB_LOCATIONS",
            "LC32_SCREEN_SCALE",
            "LC32_CANVAS_SCALE",
            "LC32_ASPECT",
            "LC32_MAX_FPS",
            "LC32_IPAD_CLASSIC_SCREEN",
            "LC32_REMOTEIO_LATENCY_MS",
            "LC32_LEGACY_FONT_FOLDER",
            "LC32_LANGUAGE",
            "LC32_SYNTHETIC_ACCELEROMETER",
            "LC32_DEFER_FREE",
            "LC32_NO_GLES3",
            "LC32_FORCE_GLES1_CONTEXT",
            "LC32_GL_RENDERER",
            "LC32_FORCE_WKWEBVIEW",
            "LC32_TRUST_EXPIRED_CERTS",
            "LC32_BYPASS_ASSERT_QUEUE",
            "LC32_FOV_SCALE",
            "LC32_SUBPIXEL_OFFSET",
            "LC32_ZERO_STACK_AFTER_HOST_CALL",
            "LC32_GAMECENTER_LOCAL_AUTH",
            "LC32_STOREKIT_OFFLINE",
            "LC32_STOREKIT_UNLOCK_ALL",
            "LC32_ACCEL_ROTATION",
            "LC32_ACCEL_CMMOTION",
            "LC32_TILT_FROM_GAMEPAD",
            "LC32_GKSESSION_LAN",
            "LC32_GKSESSION_PORT",
            "LC32_GKSESSION_LOOPBACK",
            "LC32_FORCE_POSIX_LOCALE",
            "LC32_FAKE_DATE",
            "LC32_REBASE_MONOTONIC_TIME",
            "LC32_TIME_SCALE",
            "LC32_CODE_FIXES",
            "LC32_GL_ZERO_COPY",
            "LC32_MAX_GL_TEXTURE_SIZE",
            "LC32_LEGACY_GL_EXTENSIONS",
            "LC32_DEFER_SYSTEM_GESTURES",
            "LC32_FILTER_STATIONARY_TOUCHES",
            "LC32_DISK_FREE_MB",
            "LC32_LOCAL_PASTEBOARD",
            "LC32_METAL",
            "LC32_JIT_TRANSLATIONS",
            "LC32_EXECUTION_MODE",
            "LC32_NO_JIT",
            "LC32_AOT" }) {
        forwardHostVarToGuest(name);
    }
    if (const char *posixLocale = getenv("LC32_FORCE_POSIX_LOCALE")) {
        if (posixLocale[0] != '\0' && strcmp(posixLocale, "0") != 0 &&
                strcasecmp(posixLocale, "false") != 0 &&
                strcasecmp(posixLocale, "no") != 0) {
            guestEnvironmentSelection.values.emplace("LC_NUMERIC", "C");
        }
    }

    std::vector<std::string> overriddenGuestEnvironmentNames;
    std::vector<std::string> guestEnvironment =
        LC32GuestBootstrap::FinalizeEnvironment(
            std::move(guestEnvironmentSelection), guestHome,
            getenv("NATIVE_GUEST_THREADS") ?: "0",
            &overriddenGuestEnvironmentNames);
    for(const std::string &name : overriddenGuestEnvironmentNames) {
        fprintf(stderr,
            "LC32: launcher value overrides forwarded guest variable %s\n",
            name.c_str());
    }

    char mainStackApple[128];
    const int mainStackLength = snprintf(
        mainStackApple, sizeof(mainStackApple),
        "main_stack=0x%x,0xff000,0x%x,0x100000",
        dyldStackGuardStart + 0x100000, dyldStackGuardStart);
    if(mainStackLength < 0 ||
            static_cast<size_t>(mainStackLength) >=
                sizeof(mainStackApple)) {
        fprintf(stderr, "LC32: could not format the guest stack metadata\n");
        return 1;
    }
    const std::vector<std::string> guestApple = {
        execPath,
        mainStackApple,
        "pfz=0xffffffff",
        "stack_guard=0xff39f7772c708a80",
        // Comment out the entropy entries to let dyld choose ASLR values.
        "malloc_entropy=0xf0ef08e3de46c995,0xd5adb183cbc1fed0",
    };

    LC32GuestBootstrap::InitialStackImage initialStack;
    std::string initialStackError;
    if(!LC32GuestBootstrap::BuildInitialStackImage(
            dyldStack, DyldStackSize, execAddr,
            guestArguments, guestEnvironment, guestApple,
            &initialStack, &initialStackError)) {
        fprintf(stderr, "LC32: could not build the guest initial stack: %s\n",
            initialStackError.c_str());
        return 1;
    }
    for(LC32GuestBootstrap::InitialStackString &string :
            initialStack.strings) {
        if(Dynarmic_mem_1write(
                string.address, string.value.size() + 1,
                string.value.data()) != 0) {
            fprintf(stderr,
                "LC32: could not write a guest launch string at 0x%x\n",
                string.address);
            return 1;
        }
    }
    if(Dynarmic_mem_1write(
            initialStack.stackPointer,
            initialStack.words.size() * sizeof(u32),
            reinterpret_cast<char *>(initialStack.words.data())) != 0) {
        fprintf(stderr, "LC32: could not write the guest initial stack table\n");
        return 1;
    }
    const u32 dyldStackPtr = initialStack.stackPointer;
    
    LC32_DEBUG_PRINTF("LC32: stack ptr now 0x%x\n", dyldStackPtr);
    
    LC32StartHangWatchdogIfConfigured();
    Dynarmic_finishStartup();

    // Go!
    Dynarmic_reg_1write(13, dyldStackPtr);

    const char *gdbListenAddress = getenv("GDB_LISTEN_ADDRESS");
    if (gdbListenAddress != NULL && gdbListenAddress[0] != '\0') {
        if (setupGDBStub(gdbListenAddress) != 0) {
            return -1;
        }

        Dynarmic_emu_1set_1debugger_1enabled(true);
        const bool gdbstubRan =
            gdbstub_run(&sharedHandle.gdbstub, (void *)&sharedHandle);
        const gdbstub_run_reason_t gdbstubReason =
            gdbstub_get_run_reason(&sharedHandle.gdbstub);

        /*
         * D and transport loss leave the inferior stopped but alive.  Remove
         * physical BKPT patches before releasing debugger all-stop; if even
         * one mapped site cannot be restored, do not risk executing it as an
         * application breakpoint.  A target which already exited needs no
         * resume and keeps the existing clean-exit path.
         */
        const bool targetExited =
            gdbstubReason == GDBSTUB_RUN_REASON_TARGET_EXITED;
        const bool breakpointsRestored = targetExited ||
            Dynarmic_debugger_remove_all_breakpoints();
        if (!breakpointsRestored) {
            /* Keep debugger all-stop asserted through target teardown. */
            gdbstub_close(&sharedHandle.gdbstub);
            fprintf(stderr,
                "LC32: refusing to resume after debugger shutdown: "
                "one or more guest breakpoints could not be restored\n");
            return -1;
        }
        gdbstub_close(&sharedHandle.gdbstub);
        Dynarmic_emu_1set_1debugger_1enabled(false);

        if (targetExited) {
            return gdbstubRan ? 0 : -1;
        }
        if (!gdbstubRan) {
            fprintf(stderr,
                "LC32: debugger stopped with error; resuming guest "
                "without the debugger\n");
        } else {
            fprintf(stderr,
                "LC32: debugger detached (reason=%d); resuming guest\n",
                (int)gdbstubReason);
        }
        const Dynarmic::HaltReason reason =
            Dynarmic_emu_1resume();
        fprintf(stderr,
            "LC32: top-level guest execution stopped: reason=0x%08x "
            "pc=0x%08x lr=0x%08x sp=0x%08x cpsr=0x%08x\n",
            static_cast<unsigned>(reason),
            threadHandle.jit->Regs()[Reg::PC],
            threadHandle.jit->Regs()[Reg::LR],
            threadHandle.jit->Regs()[Reg::SP],
            threadHandle.jit->Cpsr());
        fflush(stderr);
    } else {
        const Dynarmic::HaltReason reason =
            Dynarmic_emu_1start(threadHandle.jit->Regs()[15]);
        fprintf(stderr,
            "LC32: top-level guest execution stopped: reason=0x%08x "
            "pc=0x%08x lr=0x%08x sp=0x%08x cpsr=0x%08x\n",
            static_cast<unsigned>(reason),
            threadHandle.jit->Regs()[Reg::PC],
            threadHandle.jit->Regs()[Reg::LR],
            threadHandle.jit->Regs()[Reg::SP],
            threadHandle.jit->Cpsr());
        fflush(stderr);
    }
    return 0;
}
