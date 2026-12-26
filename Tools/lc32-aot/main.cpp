// SPDX-License-Identifier: Apache-2.0
#include "AotEmitter.h"
#include "MachOLoader.h"

#include <cstdint>
#include <cstdlib>
#include <iomanip>
#include <iostream>
#include <string>

namespace {

void PrintUsage(const char* argv0) {
    std::cout << "Usage: " << argv0 << " --input <macho> --out-dir <dir> [options]\n"
              << "Options:\n"
              << "  --input <macho>       Input decrypted ARM32 or universal Mach-O binary\n"
              << "  --out-dir <dir>       Output directory for generated C++ shards and table\n"
              << "  --max-blocks <N>      Maximum number of basic blocks to lift (default: 65536)\n"
              << "  --shards <N>          Number of aot_shard_NNN.cpp files (default: 8)\n"
              << "  --fpscr-mode <hex>    Expected FPSCR mode masked by 0x07F70000 (default: 0x0)\n"
              << "  --scan-prologues      Enable second-pass ARM/Thumb prologue scanner\n"
              << "  --no-scan-prologues   Disable prologue scanner even when LC_FUNCTION_STARTS is absent\n"
              << "  --exact-fp            Route FP arithmetic through soft-FP runtime helper\n"
              << "  --verbose             Print detailed progress information\n"
              << "  --help, -h            Show this help message\n";
}

bool ParseUInt32(const char* text, int base, uint32_t& out) {
    if (!text || *text == '\0') {
        return false;
    }
    char* end = nullptr;
    const unsigned long val = std::strtoul(text, &end, base);
    if (!end || *end != '\0' || val > 0xFFFFFFFFul) {
        return false;
    }
    out = static_cast<uint32_t>(val);
    return true;
}

}  // namespace

int main(int argc, char** argv) {
    std::string input_path;
    std::string out_dir;
    lc32::aot::EmitOptions options;

    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        if (arg == "--help" || arg == "-h") {
            PrintUsage(argv[0]);
            return 0;
        } else if (arg == "--input" && i + 1 < argc) {
            input_path = argv[++i];
        } else if (arg == "--out-dir" && i + 1 < argc) {
            out_dir = argv[++i];
        } else if (arg == "--max-blocks" && i + 1 < argc) {
            if (!ParseUInt32(argv[++i], 10, options.max_blocks) || options.max_blocks == 0) {
                std::cerr << "lc32-aot: invalid --max-blocks value\n";
                return 2;
            }
        } else if (arg == "--shards" && i + 1 < argc) {
            if (!ParseUInt32(argv[++i], 10, options.shards) || options.shards == 0 || options.shards > 256) {
                std::cerr << "lc32-aot: invalid --shards value (must be 1..256)\n";
                return 2;
            }
        } else if (arg == "--fpscr-mode" && i + 1 < argc) {
            uint32_t raw_mode = 0;
            if (!ParseUInt32(argv[++i], 0, raw_mode)) {
                std::cerr << "lc32-aot: invalid --fpscr-mode value\n";
                return 2;
            }
            options.fpscr_mode = raw_mode & 0x07F70000u;
        } else if (arg == "--scan-prologues") {
            options.scan_prologues = true;
            options.scan_prologues_set = true;
        } else if (arg == "--no-scan-prologues") {
            options.scan_prologues = false;
            options.scan_prologues_set = true;
        } else if (arg == "--exact-fp") {
            options.exact_fp = true;
        } else if (arg == "--verbose") {
            options.verbose = true;
        } else {
            std::cerr << "lc32-aot: unknown or incomplete option: " << arg << "\n";
            PrintUsage(argv[0]);
            return 2;
        }
    }

    if (input_path.empty() || out_dir.empty()) {
        std::cerr << "lc32-aot: --input and --out-dir are required\n";
        PrintUsage(argv[0]);
        return 2;
    }

    lc32::aot::MachOImage image;
    std::string error;
    if (!lc32::aot::LoadMachOImage(input_path, image, error)) {
        std::cerr << "lc32-aot: failed to load '" << input_path << "': " << error << "\n";
        return 1;
    }

    if (options.verbose) {
        std::cout << "lc32-aot: loaded slice cpusubtype=" << image.cpu_subtype
                  << " size=" << image.slice_bytes.size()
                  << " pie=" << (image.is_pie ? 1 : 0)
                  << " base=0x" << std::hex << image.expected_base << std::dec
                  << " segments=" << image.segments.size()
                  << " func_starts=" << (image.has_function_starts ? 1 : 0)
                  << " seeds=" << image.seed_targets.size() << "\n";
        std::cout << "lc32-aot: sha256=";
        for (uint8_t b : image.sha256) {
            std::cout << std::hex << std::setw(2) << std::setfill('0') << static_cast<unsigned>(b);
        }
        std::cout << std::dec << "\n";
    }

    lc32::aot::EmitStats stats;
    if (!lc32::aot::EmitAotModule(image, out_dir, options, stats, error)) {
        std::cerr << "lc32-aot: failed to emit AOT module: " << error << "\n";
        return 1;
    }

    std::cout << "lc32-aot: lifted " << stats.blocks_emitted << " blocks ("
              << stats.ir_insts_emitted << " IR insts, "
              << stats.eval_fallback_insts << " helper-dispatched) into "
              << stats.shards_written << " shards at '" << out_dir << "'\n";
    return 0;
}
