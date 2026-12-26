// SPDX-License-Identifier: Apache-2.0
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <vector>

namespace lc32::aot {

struct MachOSegment {
    std::string name;
    uint32_t vmaddr_raw = 0;
    uint32_t vmaddr = 0;     // Slid virtual address (at expected_base layout)
    uint32_t vmsize = 0;
    uint32_t fileoff = 0;
    uint32_t filesize = 0;
    uint32_t initprot = 0;
    uint32_t maxprot = 0;
    bool exec = false;
};

struct MachOSection {
    std::string segname;
    std::string sectname;
    uint32_t addr = 0;       // Slid virtual address
    uint32_t size = 0;
    uint32_t flags = 0;
    bool is_code = false;
};

struct MachOImage {
    std::vector<uint8_t> slice_bytes;
    std::array<uint8_t, 32> sha256{};
    uint32_t cpu_subtype = 0;
    uint32_t first_mapped_vmaddr = 0;
    uint32_t expected_base = 0;
    uint32_t slide = 0;
    bool is_pie = false;
    bool has_entry = false;
    bool has_function_starts = false;
    uint32_t entry_pc_and_thumb = 0;

    std::vector<MachOSegment> segments;
    std::vector<MachOSection> sections;
    std::vector<uint32_t> seed_targets;  // Absolute pc_and_thumb values, entry point first

    bool IsExecutable(uint32_t vaddr) const;
    bool IsExecutableCode(uint32_t vaddr, bool thumb) const;
    bool IsInTextSection(uint32_t vaddr) const;
    bool ReadBytes(uint32_t vaddr, void* dst, size_t len) const;
    std::optional<uint8_t> ReadU8(uint32_t vaddr) const;
    std::optional<uint16_t> ReadU16(uint32_t vaddr) const;
    std::optional<uint32_t> ReadU32(uint32_t vaddr) const;
    std::optional<uint64_t> ReadU64(uint32_t vaddr) const;
};

bool LoadMachOImage(const std::string& path, MachOImage& out, std::string& error);

}  // namespace lc32::aot
