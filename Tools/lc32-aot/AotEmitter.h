// SPDX-License-Identifier: Apache-2.0
#pragma once

#include "MachOLoader.h"

#include <cstdint>
#include <string>

namespace lc32::aot {

struct EmitOptions {
    uint32_t max_blocks = 65536;
    uint32_t shards = 8;
    uint32_t fpscr_mode = 0;
    bool scan_prologues = false;
    bool scan_prologues_set = false;
    bool exact_fp = false;
    bool verbose = false;
};

struct EmitStats {
    uint32_t blocks_emitted = 0;
    uint32_t shards_written = 0;
    uint32_t prologue_seeds_found = 0;
    uint64_t ir_insts_emitted = 0;
    uint64_t eval_fallback_insts = 0;
};

bool EmitAotModule(const MachOImage& image,
                   const std::string& out_dir,
                   const EmitOptions& options,
                   EmitStats& stats,
                   std::string& error);

}  // namespace lc32::aot
