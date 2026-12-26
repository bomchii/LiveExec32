// SPDX-License-Identifier: Apache-2.0
#include "MachOLoader.h"

#include <algorithm>
#include <cstring>
#include <fstream>
#include <unordered_set>

#if defined(__APPLE__)
#include <CommonCrypto/CommonDigest.h>
#endif

namespace lc32::aot {

namespace {

constexpr uint32_t kFatMagic = 0xCAFEBABEu;
constexpr uint32_t kFatCigam = 0xBEBAFECAu;
constexpr uint32_t kMhMagic = 0xFEEDFACEu;
constexpr uint32_t kMhCigam = 0xCEFAEDFEu;
constexpr uint32_t kMhMagic64 = 0xFEEDFACFu;

constexpr uint32_t kCpuTypeArm = 12u;
constexpr uint32_t kCpuSubtypeMask = 0x00FFFFFFu;
constexpr uint32_t kCpuSubtypeArmAll = 0u;
constexpr uint32_t kCpuSubtypeArmV6 = 6u;
constexpr uint32_t kCpuSubtypeArmV7 = 9u;
constexpr uint32_t kCpuSubtypeArmV7s = 11u;

constexpr uint32_t kMhPie = 0x00200000u;
constexpr uint32_t kVmProtExecute = 0x04u;

constexpr uint32_t kLcSegment = 0x01u;
constexpr uint32_t kLcSymtab = 0x02u;
constexpr uint32_t kLcUnixThread = 0x05u;
constexpr uint32_t kLcEncryptionInfo = 0x21u;
constexpr uint32_t kLcFunctionStarts = 0x26u;
constexpr uint32_t kLcMain = 0x80000028u;
constexpr uint32_t kLcEncryptionInfo64 = 0x2Cu;

constexpr uint32_t kArmThreadState = 1u;
constexpr uint32_t kPsrT = 0x20u;

constexpr uint32_t kSAttrPureInstructions = 0x80000000u;
constexpr uint32_t kSAttrSomeInstructions = 0x00000400u;

constexpr uint8_t kNStabMask = 0xE0u;
constexpr uint8_t kNTypeMask = 0x0Eu;
constexpr uint8_t kNSect = 0x0Eu;
constexpr uint16_t kNArmThumbDef = 0x0008u;

constexpr uint32_t kDefaultPieBase = 0x11000000u;

struct MachHeader32 {
    uint32_t magic;
    uint32_t cputype;
    uint32_t cpusubtype;
    uint32_t filetype;
    uint32_t ncmds;
    uint32_t sizeofcmds;
    uint32_t flags;
};
static_assert(sizeof(MachHeader32) == 28);

struct LoadCommand {
    uint32_t cmd;
    uint32_t cmdsize;
};
static_assert(sizeof(LoadCommand) == 8);

struct SegmentCommand32 {
    uint32_t cmd;
    uint32_t cmdsize;
    char segname[16];
    uint32_t vmaddr;
    uint32_t vmsize;
    uint32_t fileoff;
    uint32_t filesize;
    uint32_t maxprot;
    uint32_t initprot;
    uint32_t nsects;
    uint32_t flags;
};
static_assert(sizeof(SegmentCommand32) == 56);

struct Section32 {
    char sectname[16];
    char segname[16];
    uint32_t addr;
    uint32_t size;
    uint32_t offset;
    uint32_t align;
    uint32_t reloff;
    uint32_t nreloc;
    uint32_t flags;
    uint32_t reserved1;
    uint32_t reserved2;
};
static_assert(sizeof(Section32) == 68);

struct SymtabCommand {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t symoff;
    uint32_t nsyms;
    uint32_t stroff;
    uint32_t strsize;
};
static_assert(sizeof(SymtabCommand) == 24);

struct NList32 {
    uint32_t n_strx;
    uint8_t n_type;
    uint8_t n_sect;
    uint16_t n_desc;
    uint32_t n_value;
};
static_assert(sizeof(NList32) == 12);

struct LinkeditDataCommand {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t dataoff;
    uint32_t datasize;
};
static_assert(sizeof(LinkeditDataCommand) == 16);

struct EncryptionInfoCommand {
    uint32_t cmd;
    uint32_t cmdsize;
    uint32_t cryptoff;
    uint32_t cryptsize;
    uint32_t cryptid;
};
static_assert(sizeof(EncryptionInfoCommand) == 20);

struct EntryPointCommand {
    uint32_t cmd;
    uint32_t cmdsize;
    uint64_t entryoff;
    uint64_t stacksize;
};
static_assert(sizeof(EntryPointCommand) == 24);

uint32_t ReadBE32(const uint8_t* p) {
    return (static_cast<uint32_t>(p[0]) << 24)
         | (static_cast<uint32_t>(p[1]) << 16)
         | (static_cast<uint32_t>(p[2]) << 8)
         | static_cast<uint32_t>(p[3]);
}

uint32_t ReadLE32(const uint8_t* p) {
    uint32_t v = 0;
    std::memcpy(&v, p, sizeof(v));
    return v;
}

std::string FixedCString(const char* buf, size_t max_len) {
    size_t len = 0;
    while (len < max_len && buf[len] != '\0') {
        ++len;
    }
    return std::string(buf, len);
}

int ArmSubtypePriority(uint32_t subtype) {
    switch (subtype & kCpuSubtypeMask) {
    case kCpuSubtypeArmV7s: return 4;
    case kCpuSubtypeArmV7:  return 3;
    case kCpuSubtypeArmV6:  return 2;
    case kCpuSubtypeArmAll: return 1;
    default:                return 0;
    }
}

bool RangeValid(size_t offset, size_t size, size_t total) {
    return offset <= total && size <= total - offset;
}

bool ComputeSha256(const std::vector<uint8_t>& data, std::array<uint8_t, 32>& out, std::string& error) {
#if defined(__APPLE__)
    CC_SHA256_CTX ctx{};
    if (CC_SHA256_Init(&ctx) != 1) {
        error = "CC_SHA256_Init failed";
        return false;
    }
    size_t offset = 0;
    constexpr size_t kChunk = 1u << 24;
    while (offset < data.size()) {
        const size_t n = std::min(kChunk, data.size() - offset);
        if (CC_SHA256_Update(&ctx, data.data() + offset, static_cast<CC_LONG>(n)) != 1) {
            error = "CC_SHA256_Update failed";
            return false;
        }
        offset += n;
    }
    if (CC_SHA256_Final(out.data(), &ctx) != 1) {
        error = "CC_SHA256_Final failed";
        return false;
    }
    return true;
#else
    (void)data;
    (void)out;
    error = "CommonCrypto SHA-256 requires macOS";
    return false;
#endif
}

bool IsSectionCode(const std::string& segname, const std::string& sectname, uint32_t flags) {
    if ((flags & (kSAttrPureInstructions | kSAttrSomeInstructions)) != 0u) {
        return true;
    }
    if (segname == "__TEXT" && (sectname == "__text" || sectname == "__stubs" || sectname == "__stub_helper")) {
        return true;
    }
    return false;
}

bool ReadUleb128(const uint8_t* data, size_t size, size_t& pos, uint64_t& out) {
    uint64_t result = 0;
    unsigned shift = 0;
    while (pos < size) {
        const uint8_t byte = data[pos++];
        if (shift >= 64u) {
            return false;
        }
        const uint64_t low = static_cast<uint64_t>(byte & 0x7Fu);
        if (shift == 63u && low > 1u) {
            return false;
        }
        result |= low << shift;
        if ((byte & 0x80u) == 0u) {
            out = result;
            return true;
        }
        shift += 7u;
    }
    return false;
}

}  // namespace

bool MachOImage::IsExecutable(uint32_t vaddr) const {
    for (const auto& seg : segments) {
        if (!seg.exec || seg.vmsize == 0) {
            continue;
        }
        if (vaddr >= seg.vmaddr && (vaddr - seg.vmaddr) < seg.vmsize) {
            return true;
        }
    }
    return false;
}

bool MachOImage::IsExecutableCode(uint32_t vaddr, bool thumb) const {
    const uint32_t min_align = thumb ? 2u : 4u;
    if ((vaddr & (min_align - 1u)) != 0u) {
        return false;
    }
    if (!IsExecutable(vaddr)) {
        return false;
    }
    bool covered_by_section = false;
    for (const auto& sect : sections) {
        if (sect.size == 0) {
            continue;
        }
        if (vaddr >= sect.addr && (vaddr - sect.addr) < sect.size) {
            covered_by_section = true;
            if (sect.is_code) {
                return true;
            }
        }
    }
    return !covered_by_section;
}

bool MachOImage::IsInTextSection(uint32_t vaddr) const {
    for (const auto& sect : sections) {
        if (sect.size == 0) {
            continue;
        }
        if (sect.segname == "__TEXT" && sect.sectname == "__text" &&
            vaddr >= sect.addr && (vaddr - sect.addr) < sect.size) {
            return true;
        }
    }
    return false;
}

bool MachOImage::ReadBytes(uint32_t vaddr, void* dst, size_t len) const {
    if (len == 0) {
        return true;
    }
    auto* out = static_cast<uint8_t*>(dst);
    for (const auto& seg : segments) {
        if (seg.vmsize == 0) {
            continue;
        }
        if (vaddr < seg.vmaddr) {
            continue;
        }
        const uint32_t seg_off = vaddr - seg.vmaddr;
        if (seg_off >= seg.vmsize) {
            continue;
        }
        const size_t avail = static_cast<size_t>(seg.vmsize - seg_off);
        if (len > avail) {
            return false;
        }
        for (size_t i = 0; i < len; ++i) {
            const uint32_t cur = seg_off + static_cast<uint32_t>(i);
            if (cur < seg.filesize) {
                const size_t fpos = static_cast<size_t>(seg.fileoff) + cur;
                if (fpos >= slice_bytes.size()) {
                    return false;
                }
                out[i] = slice_bytes[fpos];
            } else {
                out[i] = 0;
            }
        }
        return true;
    }
    return false;
}

std::optional<uint8_t> MachOImage::ReadU8(uint32_t vaddr) const {
    uint8_t v = 0;
    if (!ReadBytes(vaddr, &v, sizeof(v))) return std::nullopt;
    return v;
}

std::optional<uint16_t> MachOImage::ReadU16(uint32_t vaddr) const {
    uint16_t v = 0;
    if (!ReadBytes(vaddr, &v, sizeof(v))) return std::nullopt;
    return v;
}

std::optional<uint32_t> MachOImage::ReadU32(uint32_t vaddr) const {
    uint32_t v = 0;
    if (!ReadBytes(vaddr, &v, sizeof(v))) return std::nullopt;
    return v;
}

std::optional<uint64_t> MachOImage::ReadU64(uint32_t vaddr) const {
    uint64_t v = 0;
    if (!ReadBytes(vaddr, &v, sizeof(v))) return std::nullopt;
    return v;
}

bool LoadMachOImage(const std::string& path, MachOImage& out, std::string& error) {
    out = MachOImage{};

    std::ifstream file(path, std::ios::binary | std::ios::ate);
    if (!file) {
        error = "unable to open file";
        return false;
    }
    const std::streamsize file_size = file.tellg();
    if (file_size < static_cast<std::streamsize>(sizeof(MachHeader32))) {
        error = "file is too small to be a Mach-O binary";
        return false;
    }
    file.seekg(0, std::ios::beg);
    std::vector<uint8_t> file_bytes(static_cast<size_t>(file_size));
    if (!file.read(reinterpret_cast<char*>(file_bytes.data()), file_size)) {
        error = "failed to read file contents";
        return false;
    }

    const uint32_t le_magic = ReadLE32(file_bytes.data());
    const uint32_t be_magic = ReadBE32(file_bytes.data());

    if (be_magic == kFatMagic || le_magic == kFatCigam) {
        if (file_bytes.size() < 8) {
            error = "truncated universal Mach-O header";
            return false;
        }
        const uint32_t nfat_arch = ReadBE32(file_bytes.data() + 4);
        if (nfat_arch == 0 || !RangeValid(8, static_cast<size_t>(nfat_arch) * 20u, file_bytes.size())) {
            error = "invalid universal Mach-O slice table";
            return false;
        }
        bool found = false;
        int best_prio = -1;
        uint32_t best_off = 0;
        uint32_t best_size = 0;
        uint32_t best_sub = 0;
        for (uint32_t i = 0; i < nfat_arch; ++i) {
            const uint8_t* ent = file_bytes.data() + 8 + static_cast<size_t>(i) * 20u;
            const uint32_t cputype = ReadBE32(ent + 0);
            const uint32_t cpusubtype = ReadBE32(ent + 4);
            const uint32_t offset = ReadBE32(ent + 8);
            const uint32_t size = ReadBE32(ent + 12);
            if (cputype != kCpuTypeArm) {
                continue;
            }
            const int prio = ArmSubtypePriority(cpusubtype);
            if (prio <= 0) {
                continue;
            }
            if (!RangeValid(offset, size, file_bytes.size())) {
                error = "universal ARM32 slice extends past EOF";
                return false;
            }
            if (prio > best_prio) {
                found = true;
                best_prio = prio;
                best_off = offset;
                best_size = size;
                best_sub = cpusubtype;
            }
        }
        if (!found) {
            error = "no supported ARM32 slice (armv7s/armv7/armv6) found in universal binary";
            return false;
        }
        out.slice_bytes.assign(file_bytes.begin() + best_off,
                               file_bytes.begin() + best_off + best_size);
        out.cpu_subtype = best_sub & kCpuSubtypeMask;
    } else if (le_magic == kMhMagic) {
        out.slice_bytes = std::move(file_bytes);
    } else if (le_magic == kMhMagic64) {
        error = "input is ARM64/64-bit Mach-O; expected ARM32 Mach-O";
        return false;
    } else if (le_magic == kMhCigam) {
        error = "big-endian Mach-O is not supported";
        return false;
    } else {
        error = "unrecognized Mach-O magic";
        return false;
    }

    if (out.slice_bytes.size() < sizeof(MachHeader32)) {
        error = "selected ARM32 slice is truncated";
        return false;
    }

    MachHeader32 mh{};
    std::memcpy(&mh, out.slice_bytes.data(), sizeof(mh));
    if (mh.magic != kMhMagic) {
        error = "selected slice is not a little-endian 32-bit Mach-O";
        return false;
    }
    if (mh.cputype != kCpuTypeArm) {
        error = "selected slice is not CPU_TYPE_ARM";
        return false;
    }
    if (out.cpu_subtype == 0) {
        out.cpu_subtype = mh.cpusubtype & kCpuSubtypeMask;
    }
    if (!RangeValid(sizeof(MachHeader32), mh.sizeofcmds, out.slice_bytes.size())) {
        error = "Mach-O load commands extend past EOF";
        return false;
    }

    if (!ComputeSha256(out.slice_bytes, out.sha256, error)) {
        return false;
    }

    out.is_pie = (mh.flags & kMhPie) != 0u;

    bool have_first_vmaddr = false;
    uint32_t first_vmaddr = 0;
    bool have_lc_main = false;
    uint64_t lc_main_entryoff = 0;
    bool have_unixthread = false;
    uint32_t unixthread_pc = 0;
    bool unixthread_thumb = false;
    bool have_func_starts = false;
    uint32_t func_starts_off = 0;
    uint32_t func_starts_size = 0;
    bool have_symtab = false;
    SymtabCommand symtab{};

    struct RawSection {
        Section32 sec;
    };
    std::vector<RawSection> raw_sections;

    size_t pos = sizeof(MachHeader32);
    const size_t cmds_end = sizeof(MachHeader32) + mh.sizeofcmds;
    for (uint32_t i = 0; i < mh.ncmds; ++i) {
        if (!RangeValid(pos, sizeof(LoadCommand), cmds_end)) {
            error = "truncated Mach-O load command";
            return false;
        }
        LoadCommand lc{};
        std::memcpy(&lc, out.slice_bytes.data() + pos, sizeof(lc));
        if (lc.cmdsize < sizeof(LoadCommand) || !RangeValid(pos, lc.cmdsize, cmds_end)) {
            error = "invalid Mach-O load command size";
            return false;
        }

        if (lc.cmd == kLcEncryptionInfo || lc.cmd == kLcEncryptionInfo64) {
            if (lc.cmdsize >= sizeof(EncryptionInfoCommand)) {
                EncryptionInfoCommand enc{};
                std::memcpy(&enc, out.slice_bytes.data() + pos, sizeof(enc));
                if (enc.cryptid != 0u) {
                    error = "ARM32 Mach-O slice is encrypted (LC_ENCRYPTION_INFO cryptid != 0); decrypt it first";
                    return false;
                }
            }
        } else if (lc.cmd == kLcSegment) {
            if (lc.cmdsize < sizeof(SegmentCommand32)) {
                error = "truncated LC_SEGMENT command";
                return false;
            }
            SegmentCommand32 seg{};
            std::memcpy(&seg, out.slice_bytes.data() + pos, sizeof(seg));
            if (seg.filesize > 0 && !RangeValid(seg.fileoff, seg.filesize, out.slice_bytes.size())) {
                error = "LC_SEGMENT file range extends past EOF";
                return false;
            }
            const std::string segname = FixedCString(seg.segname, sizeof(seg.segname));
            const bool is_pagezero = (segname == "__PAGEZERO") ||
                                     (seg.vmaddr == 0 && seg.fileoff == 0 && seg.filesize == 0 &&
                                      seg.initprot == 0 && seg.maxprot == 0);
            if (!is_pagezero && seg.vmsize > 0) {
                MachOSegment ms{};
                ms.name = segname;
                ms.vmaddr_raw = seg.vmaddr;
                ms.vmsize = seg.vmsize;
                ms.fileoff = seg.fileoff;
                ms.filesize = seg.filesize;
                ms.initprot = seg.initprot;
                ms.maxprot = seg.maxprot;
                ms.exec = (seg.initprot & kVmProtExecute) != 0u;
                out.segments.push_back(std::move(ms));
                if (!have_first_vmaddr || seg.vmaddr < first_vmaddr) {
                    have_first_vmaddr = true;
                    first_vmaddr = seg.vmaddr;
                }
            }
            const size_t sects_off = pos + sizeof(SegmentCommand32);
            if (!RangeValid(sects_off, static_cast<size_t>(seg.nsects) * sizeof(Section32), pos + lc.cmdsize)) {
                error = "LC_SEGMENT section headers exceed command size";
                return false;
            }
            for (uint32_t s = 0; s < seg.nsects; ++s) {
                Section32 sec{};
                std::memcpy(&sec, out.slice_bytes.data() + sects_off + s * sizeof(Section32), sizeof(sec));
                raw_sections.push_back({sec});
            }
        } else if (lc.cmd == kLcMain) {
            if (lc.cmdsize >= sizeof(EntryPointCommand)) {
                EntryPointCommand ep{};
                std::memcpy(&ep, out.slice_bytes.data() + pos, sizeof(ep));
                have_lc_main = true;
                lc_main_entryoff = ep.entryoff;
            }
        } else if (lc.cmd == kLcUnixThread) {
            if (lc.cmdsize >= 8 + 8 + 17 * 4) {
                const uint32_t flavor = ReadLE32(out.slice_bytes.data() + pos + 8);
                const uint32_t count = ReadLE32(out.slice_bytes.data() + pos + 12);
                if (flavor == kArmThreadState && count >= 17) {
                    const uint32_t pc = ReadLE32(out.slice_bytes.data() + pos + 16 + 15 * 4);
                    const uint32_t cpsr = ReadLE32(out.slice_bytes.data() + pos + 16 + 16 * 4);
                    have_unixthread = true;
                    unixthread_pc = pc;
                    unixthread_thumb = (cpsr & kPsrT) != 0u || (pc & 1u) != 0u;
                }
            }
        } else if (lc.cmd == kLcFunctionStarts) {
            if (lc.cmdsize >= sizeof(LinkeditDataCommand)) {
                LinkeditDataCommand ld{};
                std::memcpy(&ld, out.slice_bytes.data() + pos, sizeof(ld));
                have_func_starts = true;
                func_starts_off = ld.dataoff;
                func_starts_size = ld.datasize;
            }
        } else if (lc.cmd == kLcSymtab) {
            if (lc.cmdsize >= sizeof(SymtabCommand)) {
                std::memcpy(&symtab, out.slice_bytes.data() + pos, sizeof(symtab));
                have_symtab = true;
            }
        }

        pos += lc.cmdsize;
    }

    if (!have_first_vmaddr || out.segments.empty()) {
        error = "no mappable LC_SEGMENT found in ARM32 Mach-O";
        return false;
    }

    out.first_mapped_vmaddr = first_vmaddr;
    out.expected_base = out.is_pie ? kDefaultPieBase : first_vmaddr;
    out.slide = out.expected_base - first_vmaddr;

    for (auto& seg : out.segments) {
        seg.vmaddr = seg.vmaddr_raw + out.slide;
    }

    out.sections.reserve(raw_sections.size());
    for (const auto& rs : raw_sections) {
        MachOSection ms{};
        ms.segname = FixedCString(rs.sec.segname, sizeof(rs.sec.segname));
        ms.sectname = FixedCString(rs.sec.sectname, sizeof(rs.sec.sectname));
        ms.addr = rs.sec.addr + out.slide;
        ms.size = rs.sec.size;
        ms.flags = rs.sec.flags;
        ms.is_code = IsSectionCode(ms.segname, ms.sectname, ms.flags);
        out.sections.push_back(std::move(ms));
    }

    std::unordered_set<uint32_t> seen_seeds;
    auto add_seed = [&](uint32_t abs_pc, bool thumb) {
        const uint32_t aligned_pc = abs_pc & (thumb ? ~1u : ~3u);
        if (!out.IsExecutableCode(aligned_pc, thumb)) {
            return;
        }
        const uint32_t key = aligned_pc | (thumb ? 1u : 0u);
        if (seen_seeds.insert(key).second) {
            out.seed_targets.push_back(key);
        }
    };

    if (have_lc_main) {
        for (const auto& seg : out.segments) {
            if (lc_main_entryoff >= seg.fileoff &&
                lc_main_entryoff < static_cast<uint64_t>(seg.fileoff) + seg.filesize) {
                const uint32_t vaddr = seg.vmaddr + static_cast<uint32_t>(lc_main_entryoff - seg.fileoff);
                const bool thumb = (vaddr & 1u) != 0u;
                const uint32_t aligned_pc = vaddr & (thumb ? ~1u : ~3u);
                if (out.IsExecutableCode(aligned_pc, thumb)) {
                    out.has_entry = true;
                    out.entry_pc_and_thumb = aligned_pc | (thumb ? 1u : 0u);
                    add_seed(aligned_pc, thumb);
                }
                break;
            }
        }
    } else if (have_unixthread) {
        const uint32_t abs_pc = (unixthread_pc & ~1u) + out.slide;
        const uint32_t aligned_pc = abs_pc & (unixthread_thumb ? ~1u : ~3u);
        if (out.IsExecutableCode(aligned_pc, unixthread_thumb)) {
            out.has_entry = true;
            out.entry_pc_and_thumb = aligned_pc | (unixthread_thumb ? 1u : 0u);
            add_seed(aligned_pc, unixthread_thumb);
        }
    }

    out.has_function_starts = have_func_starts && func_starts_size > 0;

    if (have_func_starts && func_starts_size > 0 &&
        RangeValid(func_starts_off, func_starts_size, out.slice_bytes.size())) {
        uint32_t text_base = out.expected_base;
        for (const auto& seg : out.segments) {
            if (seg.name == "__TEXT") {
                text_base = seg.vmaddr;
                break;
            }
        }
        const uint8_t* fs_data = out.slice_bytes.data() + func_starts_off;
        size_t fs_pos = 0;
        uint64_t cur_addr = text_base;
        while (fs_pos < func_starts_size) {
            uint64_t delta = 0;
            if (!ReadUleb128(fs_data, func_starts_size, fs_pos, delta) || delta == 0) {
                break;
            }
            cur_addr += delta;
            if (cur_addr > 0xFFFFFFFFull) {
                break;
            }
            const uint32_t raw_pc = static_cast<uint32_t>(cur_addr);
            const bool thumb = (raw_pc & 1u) != 0u;
            add_seed(raw_pc & ~1u, thumb);
        }
    }

    if (have_symtab && symtab.nsyms > 0 &&
        RangeValid(symtab.symoff, static_cast<size_t>(symtab.nsyms) * sizeof(NList32), out.slice_bytes.size())) {
        for (uint32_t i = 0; i < symtab.nsyms; ++i) {
            NList32 nl{};
            std::memcpy(&nl, out.slice_bytes.data() + symtab.symoff + static_cast<size_t>(i) * sizeof(NList32),
                        sizeof(nl));
            if ((nl.n_type & kNStabMask) != 0u) {
                continue;
            }
            if ((nl.n_type & kNTypeMask) != kNSect) {
                continue;
            }
            if (nl.n_sect == 0 || nl.n_sect > out.sections.size()) {
                continue;
            }
            if (!out.sections[nl.n_sect - 1].is_code) {
                continue;
            }
            const bool thumb = (nl.n_desc & kNArmThumbDef) != 0u || (nl.n_value & 1u) != 0u;
            const uint32_t abs_pc = (nl.n_value & ~1u) + out.slide;
            add_seed(abs_pc, thumb);
        }
    }

    // Extract ObjC2 IMPs from class/category lists (covers stripped App Store binaries).
    std::unordered_set<uint32_t> visited_classes;
    std::unordered_set<uint32_t> visited_method_lists;
    auto walk_method_list = [&](uint32_t raw_ml) {
        if (raw_ml == 0u) {
            return;
        }
        const uint32_t ml_addr = raw_ml + out.slide;
        if (!visited_method_lists.insert(ml_addr).second) {
            return;
        }
        const auto entsize_and_flags = out.ReadU32(ml_addr);
        const auto count = out.ReadU32(ml_addr + 4u);
        if (!entsize_and_flags || !count) {
            return;
        }
        const uint32_t entsize = (*entsize_and_flags) & ~3u;
        if (entsize < 12u || entsize > 64u || *count > 65536u) {
            return;
        }
        for (uint32_t i = 0; i < *count; ++i) {
            const uint64_t entry_addr = static_cast<uint64_t>(ml_addr) + 8u + static_cast<uint64_t>(i) * entsize;
            if (entry_addr + 12u > 0xFFFFFFFFull) {
                break;
            }
            const auto raw_imp = out.ReadU32(static_cast<uint32_t>(entry_addr) + 8u);
            if (!raw_imp || *raw_imp == 0u) {
                continue;
            }
            const bool thumb = (*raw_imp & 1u) != 0u;
            const uint32_t abs_pc = (*raw_imp & ~1u) + out.slide;
            add_seed(abs_pc, thumb);
        }
    };
    auto walk_objc_class = [&](uint32_t raw_cls) {
        uint32_t cur_raw = raw_cls;
        for (int depth = 0; depth < 2 && cur_raw != 0u; ++depth) {
            const uint32_t cls_addr = cur_raw + out.slide;
            if (!visited_classes.insert(cls_addr).second) {
                break;
            }
            const auto raw_isa = out.ReadU32(cls_addr);
            const auto raw_data = out.ReadU32(cls_addr + 16u);
            if (raw_data && (*raw_data & ~3u) != 0u) {
                const uint32_t ro_addr = (*raw_data & ~3u) + out.slide;
                if (const auto raw_methods = out.ReadU32(ro_addr + 20u)) {
                    walk_method_list(*raw_methods);
                }
            }
            if (!raw_isa) {
                break;
            }
            cur_raw = *raw_isa;
        }
    };

    for (const auto& sect : out.sections) {
        if (sect.size < 4u) {
            continue;
        }
        const bool is_data_seg = (sect.segname == "__DATA" || sect.segname == "__DATA_CONST");
        if (!is_data_seg) {
            continue;
        }
        if (sect.sectname == "__objc_classlist" || sect.sectname == "__objc_nlclslist") {
            for (uint32_t off = 0; off + 4u <= sect.size; off += 4u) {
                if (const auto raw_cls = out.ReadU32(sect.addr + off)) {
                    walk_objc_class(*raw_cls);
                }
            }
        } else if (sect.sectname == "__objc_catlist" || sect.sectname == "__objc_nlcatlist") {
            for (uint32_t off = 0; off + 4u <= sect.size; off += 4u) {
                const auto raw_cat = out.ReadU32(sect.addr + off);
                if (!raw_cat || *raw_cat == 0u) {
                    continue;
                }
                const uint32_t cat_addr = *raw_cat + out.slide;
                if (const auto inst_ml = out.ReadU32(cat_addr + 8u)) {
                    walk_method_list(*inst_ml);
                }
                if (const auto cls_ml = out.ReadU32(cat_addr + 12u)) {
                    walk_method_list(*cls_ml);
                }
            }
        } else if (sect.sectname == "__mod_init_func") {
            for (uint32_t off = 0; off + 4u <= sect.size; off += 4u) {
                const auto raw_fn = out.ReadU32(sect.addr + off);
                if (!raw_fn || *raw_fn == 0u) {
                    continue;
                }
                const bool thumb = (*raw_fn & 1u) != 0u;
                add_seed((*raw_fn & ~1u) + out.slide, thumb);
            }
        }
    }

    // Sweep __DATA,__const / __DATA,__data / __TEXT,__const for vtables/dispatch tables:
    // runs of >= 2 consecutive 32-bit pointers into __TEXT,__text.
    auto is_text_func_ptr = [&](uint32_t raw_val) -> bool {
        if (raw_val == 0u) {
            return false;
        }
        const bool thumb = (raw_val & 1u) != 0u;
        const uint32_t abs_pc = (raw_val & ~1u) + out.slide;
        if ((abs_pc & (thumb ? 1u : 3u)) != 0u) {
            return false;
        }
        return out.IsInTextSection(abs_pc);
    };
    for (const auto& sect : out.sections) {
        if (sect.size < 8u) {
            continue;
        }
        const bool sweep =
            ((sect.segname == "__DATA" || sect.segname == "__DATA_CONST") &&
             (sect.sectname == "__const" || sect.sectname == "__data")) ||
            (sect.segname == "__TEXT" && sect.sectname == "__const");
        if (!sweep) {
            continue;
        }
        std::vector<uint32_t> run;
        auto flush_run = [&]() {
            if (run.size() >= 2u) {
                for (uint32_t raw_fn : run) {
                    const bool thumb = (raw_fn & 1u) != 0u;
                    add_seed((raw_fn & ~1u) + out.slide, thumb);
                }
            }
            run.clear();
        };
        for (uint32_t off = 0; off + 4u <= sect.size; off += 4u) {
            const auto val = out.ReadU32(sect.addr + off);
            if (val && is_text_func_ptr(*val)) {
                run.push_back(*val);
            } else {
                flush_run();
            }
        }
        flush_run();
    }

    return true;
}

}  // namespace lc32::aot
