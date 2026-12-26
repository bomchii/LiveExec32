// SPDX-License-Identifier: Apache-2.0
#include "AotEmitter.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstring>
#include <deque>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <sstream>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include <boost/variant/apply_visitor.hpp>

#include "dynarmic/frontend/A32/a32_location_descriptor.h"
#include "dynarmic/frontend/A32/a32_types.h"
#include "dynarmic/frontend/A32/translate/a32_translate.h"
#include "dynarmic/interface/A32/config.h"
#include "dynarmic/ir/basic_block.h"
#include "dynarmic/ir/microinstruction.h"
#include "dynarmic/ir/opt/passes.h"
#include "dynarmic/ir/opcodes.h"
#include "dynarmic/ir/terminal.h"
#include "dynarmic/ir/type.h"
#include "dynarmic/ir/value.h"

namespace lc32::aot {

namespace {

using namespace Dynarmic;

constexpr uint32_t kFpscrModeMask = 0x07F70000u;
constexpr uint32_t kNonDefaultModeMask = 0x0000FF02u;  // IT bits (8..15) | E bit (1)

class AotCallbacks final : public A32::UserCallbacks {
public:
    explicit AotCallbacks(const MachOImage& image) : image_(image) {}

    std::optional<uint32_t> MemoryReadCode(uint32_t vaddr) override {
        if (!image_.IsExecutable(vaddr)) {
            return std::nullopt;
        }
        if (auto word = image_.ReadU32(vaddr)) {
            return word;
        }
        if (auto half = image_.ReadU16(vaddr)) {
            return static_cast<uint32_t>(*half);
        }
        return std::nullopt;
    }

    uint8_t MemoryRead8(uint32_t vaddr) override {
        return image_.ReadU8(vaddr).value_or(0);
    }
    uint16_t MemoryRead16(uint32_t vaddr) override {
        return image_.ReadU16(vaddr).value_or(0);
    }
    uint32_t MemoryRead32(uint32_t vaddr) override {
        return image_.ReadU32(vaddr).value_or(0);
    }
    uint64_t MemoryRead64(uint32_t vaddr) override {
        return image_.ReadU64(vaddr).value_or(0);
    }

    void MemoryWrite8(uint32_t, uint8_t) override {}
    void MemoryWrite16(uint32_t, uint16_t) override {}
    void MemoryWrite32(uint32_t, uint32_t) override {}
    void MemoryWrite64(uint32_t, uint64_t) override {}

    bool MemoryWriteExclusive8(uint32_t, uint8_t, uint8_t) override { return false; }
    bool MemoryWriteExclusive16(uint32_t, uint16_t, uint16_t) override { return false; }
    bool MemoryWriteExclusive32(uint32_t, uint32_t, uint32_t) override { return false; }
    bool MemoryWriteExclusive64(uint32_t, uint64_t, uint64_t) override { return false; }

    void InterpreterFallback(uint32_t, size_t) override {}
    void CallSVC(uint32_t) override {}
    void ExceptionRaised(uint32_t, A32::Exception) override {}
    void AddTicks(uint64_t) override {}
    uint64_t GetTicksRemaining() override { return 0; }

    bool IsReadOnlyMemory(uint32_t) override { return false; }

private:
    const MachOImage& image_;
};

std::string Hex8(uint32_t v) {
    std::ostringstream oss;
    oss << std::hex << std::setw(8) << std::setfill('0') << v;
    return oss.str();
}

std::string Hex16(uint64_t v) {
    std::ostringstream oss;
    oss << std::hex << std::setw(16) << std::setfill('0') << v;
    return oss.str();
}

std::string BlockFnName(uint32_t pc_and_thumb) {
    return "lc32_aot_blk_" + Hex8(pc_and_thumb);
}

uint32_t UpperFromDesc(IR::LocationDescriptor desc) {
    return static_cast<uint32_t>(
        A32::LocationDescriptor{desc}.SetSingleStepping(false).UniqueHash() >> 32);
}

uint32_t PcAndThumbFromDesc(IR::LocationDescriptor desc) {
    const A32::LocationDescriptor a32{desc};
    return a32.PC() | (a32.TFlag() ? 1u : 0u);
}

bool IsCompatibleTarget(IR::LocationDescriptor desc,
                        uint32_t expected_fpscr_mode,
                        const MachOImage& image) {
    const A32::LocationDescriptor a32{desc};
    const uint32_t upper = UpperFromDesc(desc);
    if ((upper & kNonDefaultModeMask) != 0u) {
        return false;
    }
    if ((upper & kFpscrModeMask) != expected_fpscr_mode) {
        return false;
    }
    return image.IsExecutableCode(a32.PC(), a32.TFlag());
}

uint64_t PackValueImmediate(const IR::Value& val) {
    switch (val.GetType()) {
    case IR::Type::A32Reg:
        return static_cast<uint64_t>(val.GetA32RegRef());
    case IR::Type::A32ExtReg:
        return static_cast<uint64_t>(val.GetA32ExtRegRef());
    case IR::Type::A64Reg:
        return static_cast<uint64_t>(val.GetA64RegRef());
    case IR::Type::A64Vec:
        return static_cast<uint64_t>(val.GetA64VecRef());
    case IR::Type::U1:
        return val.GetU1() ? 1u : 0u;
    case IR::Type::U8:
        return val.GetU8();
    case IR::Type::U16:
        return val.GetU16();
    case IR::Type::U32:
        return val.GetU32();
    case IR::Type::U64:
        return val.GetU64();
    case IR::Type::Cond:
        return static_cast<uint64_t>(val.GetCond());
    case IR::Type::AccType:
        return static_cast<uint64_t>(val.GetAccType());
    case IR::Type::CoprocInfo: {
        uint64_t raw = 0;
        const auto info = val.GetCoprocInfo();
        std::memcpy(&raw, info.data(), sizeof(raw));
        return raw;
    }
    case IR::Type::NZCVFlags:
        return val.GetU32();
    default:
        return 0;
    }
}

enum class SlotKind : uint8_t {
    U32,
    U64,
    U128,
};

struct SlotInfo {
    uint32_t id = 0;
    SlotKind kind = SlotKind::U32;
    bool need_hi = false;
    bool need_c = false;
    bool need_v = false;
    bool need_ge = false;
    bool need_nzcv = false;
    bool is_eval_fallback = false;
    bool may_get_nzcv = false;
    bool is_u64_result = false;
};

struct LoweredBlock {
    uint32_t pc_and_thumb = 0;
    uint32_t start_pc = 0;
    uint32_t end_pc = 0;
    std::string code;
    uint32_t ir_insts = 0;
    uint32_t eval_fallback_insts = 0;
};

std::string MakeChainToken(uint32_t pc_and_thumb, uint32_t pc, uint32_t upper) {
    return "/*@C:" + Hex8(pc_and_thumb) + ":" + Hex8(pc) + ":" + Hex8(upper) + "@*/";
}

std::string MakeRsbToken(uint64_t rsb_key, uint32_t pc_and_thumb, uint32_t upper) {
    return "/*@R:" + Hex16(rsb_key) + ":" + Hex8(pc_and_thumb) + ":" + Hex8(upper) + "@*/";
}

bool ParseHex8(const char* s, uint32_t& out) {
    uint32_t v = 0;
    for (int i = 0; i < 8; ++i) {
        const char c = s[i];
        uint32_t d = 0;
        if (c >= '0' && c <= '9') d = static_cast<uint32_t>(c - '0');
        else if (c >= 'a' && c <= 'f') d = static_cast<uint32_t>(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') d = static_cast<uint32_t>(c - 'A' + 10);
        else return false;
        v = (v << 4) | d;
    }
    out = v;
    return true;
}

bool ParseHex16(const char* s, uint64_t& out) {
    uint32_t hi = 0, lo = 0;
    if (!ParseHex8(s, hi) || !ParseHex8(s + 8, lo)) {
        return false;
    }
    out = (static_cast<uint64_t>(hi) << 32) | static_cast<uint64_t>(lo);
    return true;
}

std::string PatchChainTokens(const std::string& input,
                             const std::unordered_set<uint32_t>& lifted,
                             uint32_t expected_fpscr_mode) {
    std::string out;
    out.reserve(input.size() + 256);
    constexpr size_t kChainTokenLen = 5 + 8 + 1 + 8 + 1 + 8 + 3;   // /*@C:XXXXXXXX:YYYYYYYY:ZZZZZZZZ@*/
    constexpr size_t kRsbTokenLen   = 5 + 16 + 1 + 8 + 1 + 8 + 3;  // /*@R:XXXXXXXXXXXXXXXX:YYYYYYYY:ZZZZZZZZ@*/
    size_t pos = 0;
    while (pos < input.size()) {
        const size_t found = input.find("/*@", pos);
        if (found == std::string::npos) {
            out.append(input, pos, std::string::npos);
            break;
        }
        out.append(input, pos, found - pos);
        const char* tok = input.data() + found;
        if (found + kChainTokenLen <= input.size() && std::memcmp(tok, "/*@C:", 5) == 0) {
            uint32_t key = 0, pc = 0, upper = 0;
            if (tok[13] == ':' && tok[22] == ':' && std::memcmp(tok + 31, "@*/", 3) == 0 &&
                ParseHex8(tok + 5, key) && ParseHex8(tok + 14, pc) && ParseHex8(tok + 23, upper)) {
                std::ostringstream rep;
                rep << "if (LC32AotCheckHalt(ctx)) { *ctx->upper_loc = 0x" << Hex8(upper)
                    << "u; ctx->regs[15] = 0x" << Hex8(pc)
                    << "u; ctx->exit_reason = LC32AotExitHaltRequested; return nullptr; }\n";
                rep << "if (ctx->ticks_remaining <= 0) { *ctx->upper_loc = 0x" << Hex8(upper)
                    << "u; ctx->regs[15] = 0x" << Hex8(pc)
                    << "u; ctx->exit_reason = LC32AotExitTicksExhausted; return nullptr; }\n";
                if ((upper & kNonDefaultModeMask) == 0u &&
                    (upper & kFpscrModeMask) == expected_fpscr_mode &&
                    lifted.count(key) != 0) {
                    rep << "return (void*)" << BlockFnName(key) << ";";
                } else {
                    rep << "*ctx->upper_loc = 0x" << Hex8(upper) << "u; ctx->regs[15] = 0x" << Hex8(pc) << "u; ";
                    if ((upper & kNonDefaultModeMask) == 0u &&
                        (upper & kFpscrModeMask) == expected_fpscr_mode) {
                        rep << "{ LC32AotBlockFn _next = ctx->ops->lookup_block(ctx->host, 0x" << Hex8(key)
                            << "u); if (_next) return (void*)_next; } ";
                    }
                    rep << "ctx->exit_reason = LC32AotExitFallbackToInterpreter; return nullptr;";
                }
                out.append(rep.str());
                pos = found + kChainTokenLen;
                continue;
            }
        } else if (found + kRsbTokenLen <= input.size() && std::memcmp(tok, "/*@R:", 5) == 0) {
            uint64_t rsb_key = 0;
            uint32_t target_key = 0, upper = 0;
            if (tok[21] == ':' && tok[30] == ':' && std::memcmp(tok + 39, "@*/", 3) == 0 &&
                ParseHex16(tok + 5, rsb_key) && ParseHex8(tok + 22, target_key) && ParseHex8(tok + 31, upper)) {
                std::ostringstream rep;
                if ((upper & kNonDefaultModeMask) == 0u &&
                    (upper & kFpscrModeMask) == expected_fpscr_mode &&
                    lifted.count(target_key) != 0) {
                    rep << "LC32AotPushRSB(ctx, 0x" << Hex16(rsb_key) << "ULL, &" << BlockFnName(target_key) << ");";
                } else {
                    rep << "LC32AotPushRSB(ctx, 0x" << Hex16(rsb_key) << "ULL, nullptr);";
                }
                out.append(rep.str());
                pos = found + kRsbTokenLen;
                continue;
            }
        }
        out.append(input, found, 3);
        pos = found + 3;
    }
    return out;
}

bool IsUnsupportedAotOpcode(IR::Opcode op) {
    switch (op) {
    case IR::Opcode::VectorTable:
    case IR::Opcode::VectorTableLookup64:
    case IR::Opcode::VectorTableLookup128:
        return true;
    default:
        return false;
    }
}

bool IsCoprocOpcode(IR::Opcode op) {
    switch (op) {
    case IR::Opcode::A32CoprocInternalOperation:
    case IR::Opcode::A32CoprocSendOneWord:
    case IR::Opcode::A32CoprocSendTwoWords:
    case IR::Opcode::A32CoprocGetOneWord:
    case IR::Opcode::A32CoprocGetTwoWords:
    case IR::Opcode::A32CoprocLoadWords:
    case IR::Opcode::A32CoprocStoreWords:
        return true;
    default:
        return false;
    }
}

uint32_t CoprocKindForOpcode(IR::Opcode op) {
    switch (op) {
    case IR::Opcode::A32CoprocSendOneWord:       return 0u;
    case IR::Opcode::A32CoprocSendTwoWords:      return 1u;
    case IR::Opcode::A32CoprocGetOneWord:        return 2u;
    case IR::Opcode::A32CoprocGetTwoWords:       return 3u;
    case IR::Opcode::A32CoprocInternalOperation: return 4u;
    case IR::Opcode::A32CoprocLoadWords:         return 5u;
    case IR::Opcode::A32CoprocStoreWords:        return 6u;
    default:                                      return 4u;
    }
}

void CollectTerminalTargets(const IR::Terminal& term,
                            uint32_t expected_fpscr_mode,
                            const MachOImage& image,
                            std::vector<uint32_t>& out_targets) {
    struct Visitor {
        uint32_t fpscr_mode;
        const MachOImage& image;
        std::vector<uint32_t>& targets;

        void operator()(const IR::Term::Invalid&) const {}
        void operator()(const IR::Term::Interpret&) const {}
        void operator()(const IR::Term::ReturnToDispatch&) const {}
        void operator()(const IR::Term::PopRSBHint&) const {}
        void operator()(const IR::Term::FastDispatchHint&) const {}
        void operator()(const IR::Term::LinkBlock& t) const {
            if (IsCompatibleTarget(t.next, fpscr_mode, image)) {
                targets.push_back(PcAndThumbFromDesc(t.next));
            }
        }
        void operator()(const IR::Term::LinkBlockFast& t) const {
            if (IsCompatibleTarget(t.next, fpscr_mode, image)) {
                targets.push_back(PcAndThumbFromDesc(t.next));
            }
        }
        void operator()(const IR::Term::If& t) const {
            boost::apply_visitor(*this, t.then_);
            boost::apply_visitor(*this, t.else_);
        }
        void operator()(const IR::Term::CheckBit& t) const {
            boost::apply_visitor(*this, t.then_);
            boost::apply_visitor(*this, t.else_);
        }
        void operator()(const IR::Term::CheckHalt& t) const {
            boost::apply_visitor(*this, t.else_);
        }
    };
    boost::apply_visitor(Visitor{expected_fpscr_mode, image, out_targets}, term);
}

std::string EmitTerminal(const IR::Terminal& term,
                         uint32_t expected_fpscr_mode,
                         int indent) {
    auto pad = [](int n) { return std::string(static_cast<size_t>(n) * 4u, ' '); };

    struct Visitor {
        uint32_t fpscr_mode;
        int indent;
        std::string (*pad_fn)(int);

        std::string operator()(const IR::Term::Invalid&) const {
            return pad_fn(indent) + "ctx->exit_reason = LC32AotExitFallbackToInterpreter; return nullptr;\n";
        }
        std::string operator()(const IR::Term::Interpret& t) const {
            const A32::LocationDescriptor next{t.next};
            const uint32_t upper = UpperFromDesc(t.next);
            std::ostringstream os;
            os << pad_fn(indent) << "*ctx->upper_loc = 0x" << Hex8(upper) << "u;\n"
               << pad_fn(indent) << "ctx->regs[15] = 0x" << Hex8(next.PC()) << "u;\n"
               << pad_fn(indent) << "ctx->exit_reason = LC32AotExitFallbackToInterpreter;\n"
               << pad_fn(indent) << "return nullptr;\n";
            return os.str();
        }
        std::string operator()(const IR::Term::LinkBlock& t) const {
            const A32::LocationDescriptor next{t.next};
            return pad_fn(indent) + MakeChainToken(PcAndThumbFromDesc(t.next), next.PC(), UpperFromDesc(t.next)) + "\n";
        }
        std::string operator()(const IR::Term::LinkBlockFast& t) const {
            const A32::LocationDescriptor next{t.next};
            return pad_fn(indent) + MakeChainToken(PcAndThumbFromDesc(t.next), next.PC(), UpperFromDesc(t.next)) + "\n";
        }
        std::string operator()(const IR::Term::ReturnToDispatch&) const {
            return EmitDynamicDispatch();
        }
        std::string operator()(const IR::Term::PopRSBHint&) const {
            std::ostringstream os;
            os << pad_fn(indent) << "if (LC32AotCheckHalt(ctx)) { ctx->exit_reason = LC32AotExitHaltRequested; return nullptr; }\n"
               << pad_fn(indent) << "if (ctx->ticks_remaining <= 0) { ctx->exit_reason = LC32AotExitTicksExhausted; return nullptr; }\n"
               << pad_fn(indent) << "{\n"
               << pad_fn(indent + 1) << "const uint32_t _upper = *ctx->upper_loc;\n"
               << pad_fn(indent + 1) << "const uint32_t _pc = ctx->regs[15];\n"
               << pad_fn(indent + 1) << "const uint64_t _rsb_key = ((uint64_t)_upper << 32) | (uint64_t)_pc;\n"
               << pad_fn(indent + 1) << "LC32AotBlockFn _rsb = LC32AotPopRSB(ctx, _rsb_key);\n"
               << pad_fn(indent + 1) << "if (_rsb) return (void*)_rsb;\n"
               << pad_fn(indent + 1) << "if ((_upper & 0x0000FF02u) == 0u && (_upper & 0x07F70000u) == 0x" << Hex8(fpscr_mode) << "u) {\n"
               << pad_fn(indent + 2) << "const uint32_t _target = _pc | (_upper & 1u);\n"
               << pad_fn(indent + 2) << "LC32AotBlockFn _next = ctx->ops->lookup_block(ctx->host, _target);\n"
               << pad_fn(indent + 2) << "if (_next) return (void*)_next;\n"
               << pad_fn(indent + 1) << "}\n"
               << pad_fn(indent + 1) << "ctx->exit_reason = LC32AotExitFallbackToInterpreter;\n"
               << pad_fn(indent + 1) << "return nullptr;\n"
               << pad_fn(indent) << "}\n";
            return os.str();
        }
        std::string operator()(const IR::Term::FastDispatchHint&) const {
            return EmitDynamicDispatch();
        }
        std::string EmitDynamicDispatch() const {
            std::ostringstream os;
            os << pad_fn(indent) << "if (LC32AotCheckHalt(ctx)) { ctx->exit_reason = LC32AotExitHaltRequested; return nullptr; }\n"
               << pad_fn(indent) << "if (ctx->ticks_remaining <= 0) { ctx->exit_reason = LC32AotExitTicksExhausted; return nullptr; }\n"
               << pad_fn(indent) << "{\n"
               << pad_fn(indent + 1) << "const uint32_t _upper = *ctx->upper_loc;\n"
               << pad_fn(indent + 1) << "if ((_upper & 0x0000FF02u) == 0u && (_upper & 0x07F70000u) == 0x" << Hex8(fpscr_mode) << "u) {\n"
               << pad_fn(indent + 2) << "const uint32_t _target = ctx->regs[15] | (_upper & 1u);\n"
               << pad_fn(indent + 2) << "LC32AotBlockFn _next = ctx->ops->lookup_block(ctx->host, _target);\n"
               << pad_fn(indent + 2) << "if (_next) return (void*)_next;\n"
               << pad_fn(indent + 1) << "}\n"
               << pad_fn(indent + 1) << "ctx->exit_reason = LC32AotExitFallbackToInterpreter;\n"
               << pad_fn(indent + 1) << "return nullptr;\n"
               << pad_fn(indent) << "}\n";
            return os.str();
        }
        std::string operator()(const IR::Term::If& t) const {
            std::ostringstream os;
            os << pad_fn(indent) << "if (LC32AotEvalCond(*ctx->cpsr_nzcv, "
               << static_cast<unsigned>(t.if_) << "u)) {\n"
               << EmitTerminal(t.then_, fpscr_mode, indent + 1)
               << pad_fn(indent) << "} else {\n"
               << EmitTerminal(t.else_, fpscr_mode, indent + 1)
               << pad_fn(indent) << "}\n";
            return os.str();
        }
        std::string operator()(const IR::Term::CheckBit& t) const {
            std::ostringstream os;
            os << pad_fn(indent) << "if (ctx->check_bit != 0u) {\n"
               << EmitTerminal(t.then_, fpscr_mode, indent + 1)
               << pad_fn(indent) << "} else {\n"
               << EmitTerminal(t.else_, fpscr_mode, indent + 1)
               << pad_fn(indent) << "}\n";
            return os.str();
        }
        std::string operator()(const IR::Term::CheckHalt& t) const {
            std::ostringstream os;
            os << pad_fn(indent) << "if (LC32AotCheckHalt(ctx)) {\n"
               << pad_fn(indent + 1) << "ctx->exit_reason = LC32AotExitHaltRequested;\n"
               << pad_fn(indent + 1) << "return nullptr;\n"
               << pad_fn(indent) << "}\n"
               << EmitTerminal(t.else_, fpscr_mode, indent);
            return os.str();
        }
    };

    return boost::apply_visitor(Visitor{expected_fpscr_mode, indent, pad}, term);
}

LoweredBlock LowerIRBlock(uint32_t pc_and_thumb,
                          IR::Block& ir_block,
                          uint32_t expected_fpscr_mode,
                          bool exact_fp,
                          const MachOImage& image,
                          std::vector<uint32_t>& out_targets) {
    LoweredBlock result{};
    result.pc_and_thumb = pc_and_thumb;
    result.start_pc = A32::LocationDescriptor{ir_block.Location()}.PC();
    result.end_pc = A32::LocationDescriptor{ir_block.EndLocation()}.PC();
    const bool use_native_fp = (expected_fpscr_mode == 0u) && !exact_fp;

    if (ir_block.HasConditionFailedLocation()) {
        if (IsCompatibleTarget(ir_block.ConditionFailedLocation(), expected_fpscr_mode, image)) {
            out_targets.push_back(PcAndThumbFromDesc(ir_block.ConditionFailedLocation()));
        }
    }
    CollectTerminalTargets(ir_block.GetTerminal(), expected_fpscr_mode, image, out_targets);

    bool has_bx_write_pc = false;
    std::unordered_map<const IR::Inst*, SlotInfo> slots;
    slots.reserve(ir_block.size());
    uint32_t next_id = 1;

    for (const auto& inst : ir_block) {
        if (inst.GetOpcode() == IR::Opcode::A32BXWritePC) {
            has_bx_write_pc = true;
        }
        if (inst.GetType() != IR::Type::Void) {
            SlotInfo info{};
            info.id = next_id++;
            if (inst.GetType() == IR::Type::U128) {
                info.kind = SlotKind::U128;
                info.need_hi = true;
            } else if (inst.GetType() == IR::Type::U64) {
                info.kind = SlotKind::U64;
                info.is_u64_result = true;
            } else {
                info.kind = SlotKind::U32;
            }
            info.may_get_nzcv = inst.MayGetNZCVFromOp();
            slots[&inst] = info;
        }
    }

    auto mark_producer = [&](const IR::Value& arg, auto fn) {
        if (arg.IsEmpty() || arg.IsImmediate() || !arg.GetInst()) {
            return;
        }
        auto it = slots.find(arg.GetInstRecursive());
        if (it != slots.end()) {
            fn(it->second);
        }
    };

    for (const auto& inst : ir_block) {
        switch (inst.GetOpcode()) {
        case IR::Opcode::GetCarryFromOp:
            mark_producer(inst.GetArg(0), [](SlotInfo& s) { s.need_c = true; });
            break;
        case IR::Opcode::GetOverflowFromOp:
            mark_producer(inst.GetArg(0), [](SlotInfo& s) { s.need_v = true; });
            break;
        case IR::Opcode::GetGEFromOp:
            mark_producer(inst.GetArg(0), [](SlotInfo& s) { s.need_ge = true; });
            break;
        case IR::Opcode::GetNZCVFromOp:
        case IR::Opcode::GetNZFromOp:
            mark_producer(inst.GetArg(0), [](SlotInfo& s) {
                if (s.may_get_nzcv) {
                    s.need_nzcv = true;
                }
            });
            break;
        case IR::Opcode::GetUpperFromOp:
            mark_producer(inst.GetArg(0), [](SlotInfo& s) { s.need_hi = true; });
            break;
        default:
            break;
        }
    }

    auto arg_u64 = [&](const IR::Inst& inst, size_t idx) -> std::string {
        const IR::Value arg = inst.GetArg(idx);
        if (arg.IsEmpty()) {
            return "0ULL";
        }
        if (arg.IsImmediate()) {
            return "0x" + Hex16(PackValueImmediate(arg)) + "ULL";
        }
        auto it = slots.find(arg.GetInstRecursive());
        if (it == slots.end()) {
            return "0ULL";
        }
        return "((uint64_t)v" + std::to_string(it->second.id) + ")";
    };

    auto arg_hi_u64 = [&](const IR::Inst& inst, size_t idx) -> std::string {
        const IR::Value arg = inst.GetArg(idx);
        if (arg.IsEmpty() || arg.IsImmediate()) {
            return "0ULL";
        }
        auto it = slots.find(arg.GetInstRecursive());
        if (it == slots.end() || !it->second.need_hi) {
            return "0ULL";
        }
        return "v" + std::to_string(it->second.id) + "_hi";
    };

    auto arg_u32 = [&](const IR::Inst& inst, size_t idx) -> std::string {
        const IR::Value arg = inst.GetArg(idx);
        if (arg.IsEmpty()) {
            return "0u";
        }
        if (arg.IsImmediate()) {
            return "0x" + Hex8(static_cast<uint32_t>(PackValueImmediate(arg))) + "u";
        }
        auto it = slots.find(arg.GetInstRecursive());
        if (it == slots.end()) {
            return "0u";
        }
        return "((uint32_t)v" + std::to_string(it->second.id) + ")";
    };

    auto arg_u16 = [&](const IR::Inst& inst, size_t idx) -> std::string {
        return "((uint16_t)(" + arg_u32(inst, idx) + "))";
    };

    auto arg_u8 = [&](const IR::Inst& inst, size_t idx) -> std::string {
        return "((uint8_t)(" + arg_u32(inst, idx) + "))";
    };

    auto arg_u1 = [&](const IR::Inst& inst, size_t idx) -> std::string {
        return "((" + arg_u32(inst, idx) + ") & 1u)";
    };

    auto get_slot = [&](const IR::Inst& inst) -> const SlotInfo* {
        auto it = slots.find(&inst);
        return it == slots.end() ? nullptr : &it->second;
    };

    auto src_slot = [&](const IR::Inst& inst, size_t idx) -> const SlotInfo* {
        const IR::Value arg = inst.GetArg(idx);
        if (arg.IsEmpty() || arg.IsImmediate() || !arg.GetInst()) {
            return nullptr;
        }
        auto it = slots.find(arg.GetInstRecursive());
        return it == slots.end() ? nullptr : &it->second;
    };

    const uint32_t end_upper_full = UpperFromDesc(ir_block.EndLocation());
    const uint32_t end_upper_without_t = end_upper_full & 0xFFFFFFFEu;

    std::ostringstream os;
    os << "LC32_AOT_HIDDEN void* " << BlockFnName(pc_and_thumb) << "(LC32AotContext* ctx) {\n";

    if (ir_block.HasConditionFailedLocation()) {
        const A32::LocationDescriptor cf{ir_block.ConditionFailedLocation()};
        const uint32_t cf_upper = UpperFromDesc(ir_block.ConditionFailedLocation());
        const uint32_t cf_key = PcAndThumbFromDesc(ir_block.ConditionFailedLocation());
        os << "    if (!LC32AotEvalCond(*ctx->cpsr_nzcv, "
           << static_cast<unsigned>(ir_block.GetCondition()) << "u)) {\n"
           << "        ctx->ticks_remaining -= " << static_cast<int64_t>(ir_block.ConditionFailedCycleCount()) << ";\n"
           << "        ctx->ticks_executed += " << static_cast<uint64_t>(ir_block.ConditionFailedCycleCount()) << "ULL;\n"
           << "        " << MakeChainToken(cf_key, cf.PC(), cf_upper) << "\n"
           << "    }\n";
    }

    const uint64_t cycles = static_cast<uint64_t>(ir_block.CycleCount());
    os << "    ctx->ticks_remaining -= " << static_cast<int64_t>(cycles) << ";\n"
       << "    ctx->ticks_executed += " << cycles << "ULL;\n";

    auto emit_mem_halt_check = [&](const IR::Inst& inst) {
        const IR::Value loc_arg = inst.GetArg(0);
        const uint64_t loc_raw = loc_arg.IsImmediate() ? PackValueImmediate(loc_arg) : ir_block.Location().Value();
        const IR::LocationDescriptor loc_desc{loc_raw};
        const uint32_t loc_upper = UpperFromDesc(loc_desc);
        const uint32_t loc_pc = A32::LocationDescriptor{loc_desc}.PC();
        os << "    if (ctx->check_halt_on_mem && LC32AotCheckMemoryAbort(ctx)) {\n"
           << "        *ctx->upper_loc = 0x" << Hex8(loc_upper) << "u;\n"
           << "        ctx->regs[15] = 0x" << Hex8(loc_pc) << "u;\n"
           << "        ctx->exit_reason = LC32AotExitHaltRequested;\n"
           << "        return nullptr;\n"
           << "    }\n";
    };

    auto imm_u8_eq = [](const IR::Inst& inst, size_t idx, uint8_t expected) -> bool {
        const IR::Value arg = inst.GetArg(idx);
        return !arg.IsEmpty() && arg.IsImmediate() && static_cast<uint8_t>(PackValueImmediate(arg)) == expected;
    };

    for (const auto& inst : ir_block) {
        const SlotInfo* dst = get_slot(inst);
        const std::string vname = dst ? ("v" + std::to_string(dst->id)) : std::string{};
        const IR::Opcode op = inst.GetOpcode();

        if (dst) {
            if (dst->kind == SlotKind::U32) {
                os << "    uint32_t " << vname << " = 0u;";
            } else {
                os << "    uint64_t " << vname << " = 0ULL;";
            }
            if (dst->need_hi)   os << " uint64_t " << vname << "_hi = 0ULL;";
            if (dst->need_c)    os << " uint32_t " << vname << "_c = 0u;";
            if (dst->need_v)    os << " uint32_t " << vname << "_v = 0u;";
            if (dst->need_ge)   os << " uint32_t " << vname << "_ge = 0u;";
            if (dst->need_nzcv) os << " uint32_t " << vname << "_nzcv = 0u;";
            os << "\n";
        }

        ++result.ir_insts;

        auto c_ptr = [&]() { return (dst && dst->need_c) ? ("&" + vname + "_c") : "nullptr"; };
        auto v_ptr = [&]() { return (dst && dst->need_v) ? ("&" + vname + "_v") : "nullptr"; };
        auto ge_ptr = [&]() { return (dst && dst->need_ge) ? ("&" + vname + "_ge") : "nullptr"; };
        auto nzcv_ptr = [&]() { return (dst && dst->need_nzcv) ? ("&" + vname + "_nzcv") : "nullptr"; };

        auto emit_eval_fallback = [&]() {
            ++result.eval_fallback_insts;
            const size_t nargs = std::min<size_t>(inst.NumArgs(), 4u);
            os << "    { const uint64_t _a_lo[4] = {";
            for (size_t i = 0; i < 4; ++i) {
                if (i > 0) os << ", ";
                os << (i < nargs ? arg_u64(inst, i) : "0ULL");
            }
            os << "}; const uint64_t _a_hi[4] = {";
            for (size_t i = 0; i < 4; ++i) {
                if (i > 0) os << ", ";
                os << (i < nargs ? arg_hi_u64(inst, i) : "0ULL");
            }
            os << "}; uint64_t _o_lo = 0ULL, _o_hi = 0ULL; uint32_t _o_nzcv = 0u;"
               << " ctx->ops->eval_ir_op(ctx->host, " << static_cast<unsigned>(op)
               << "u, _a_lo, _a_hi, &_o_lo, &_o_hi, &_o_nzcv);";
            if (dst) {
                if (dst->kind == SlotKind::U32) {
                    os << " " << vname << " = (uint32_t)_o_lo;";
                } else {
                    os << " " << vname << " = _o_lo;";
                }
                if (dst->need_hi)   os << " " << vname << "_hi = _o_hi;";
                if (dst->need_nzcv) os << " " << vname << "_nzcv = _o_nzcv;";
            }
            os << " }\n";
        };

        if (IsCoprocOpcode(op)) {
            const uint64_t raw_info = PackValueImmediate(inst.GetArg(0));
            const uint32_t kind = CoprocKindForOpcode(op);
            std::string a0 = "0u";
            std::string a1 = "0u";
            if (op == IR::Opcode::A32CoprocSendOneWord ||
                op == IR::Opcode::A32CoprocLoadWords ||
                op == IR::Opcode::A32CoprocStoreWords) {
                a0 = arg_u32(inst, 1);
            } else if (op == IR::Opcode::A32CoprocSendTwoWords) {
                a0 = arg_u32(inst, 1);
                a1 = arg_u32(inst, 2);
            }
            if (op == IR::Opcode::A32CoprocGetOneWord && dst) {
                os << "    " << vname << " = (uint32_t)ctx->ops->coproc_op(ctx->host, "
                   << kind << "u, 0x" << Hex16(raw_info) << "ULL, " << a0 << ", " << a1 << ");\n";
            } else if (op == IR::Opcode::A32CoprocGetTwoWords && dst) {
                os << "    " << vname << " = ctx->ops->coproc_op(ctx->host, "
                   << kind << "u, 0x" << Hex16(raw_info) << "ULL, " << a0 << ", " << a1 << ");\n";
            } else {
                os << "    (void)ctx->ops->coproc_op(ctx->host, "
                   << kind << "u, 0x" << Hex16(raw_info) << "ULL, " << a0 << ", " << a1 << ");\n";
            }
            continue;
        }

        switch (op) {
        case IR::Opcode::Void:
            break;

        case IR::Opcode::PushRSB: {
            const IR::Value arg = inst.GetArg(0);
            if (!arg.IsEmpty() && arg.IsImmediate()) {
                const IR::LocationDescriptor rsb_loc{PackValueImmediate(arg)};
                const A32::LocationDescriptor a32_rsb{rsb_loc};
                const uint32_t rsb_upper = UpperFromDesc(rsb_loc);
                const uint32_t rsb_target = PcAndThumbFromDesc(rsb_loc);
                const uint64_t rsb_key = (static_cast<uint64_t>(rsb_upper) << 32) | static_cast<uint64_t>(a32_rsb.PC());
                if (IsCompatibleTarget(rsb_loc, expected_fpscr_mode, image)) {
                    out_targets.push_back(rsb_target);
                }
                os << "    " << MakeRsbToken(rsb_key, rsb_target, rsb_upper) << "\n";
            }
            break;
        }

        case IR::Opcode::Identity:
            if (dst) {
                if (dst->kind == SlotKind::U32) {
                    os << "    " << vname << " = " << arg_u32(inst, 0) << ";\n";
                } else {
                    os << "    " << vname << " = " << arg_u64(inst, 0) << ";\n";
                    if (dst->need_hi) {
                        os << "    " << vname << "_hi = " << arg_hi_u64(inst, 0) << ";\n";
                    }
                }
            }
            break;

        case IR::Opcode::Breakpoint:
            os << "    ctx->exit_reason = LC32AotExitHaltRequested; return nullptr;\n";
            break;

        case IR::Opcode::A32SetCheckBit:
        case IR::Opcode::A32TerminalCheckBit:
            os << "    ctx->check_bit = " << arg_u1(inst, 0) << ";\n";
            break;

        case IR::Opcode::A32GetCpsrNZCV:
            if (dst) os << "    " << vname << " = *ctx->cpsr_nzcv;\n";
            break;

        case IR::Opcode::A32TerminalNZCV:
        case IR::Opcode::A32SetCpsrNZCV:
        case IR::Opcode::A32SetCpsrNZCVRaw:
            os << "    LC32AotSetCpsrNZCV(ctx, " << arg_u32(inst, 0) << ");\n";
            break;

        case IR::Opcode::A32SetCpsrNZCVQ:
            os << "    LC32AotSetCpsrNZCVQ(ctx, " << arg_u32(inst, 0) << ");\n";
            break;

        case IR::Opcode::A32SetCpsrNZ:
            os << "    LC32AotSetCpsrNZ(ctx, " << arg_u32(inst, 0) << ");\n";
            break;

        case IR::Opcode::A32SetCpsrNZC:
            os << "    LC32AotSetCpsrNZC(ctx, " << arg_u32(inst, 0) << ", " << arg_u1(inst, 1) << ");\n";
            break;

        case IR::Opcode::A32GetCFlag:
            if (dst) os << "    " << vname << " = (*ctx->cpsr_nzcv & LC32_AOT_FLAG_C) ? 1u : 0u;\n";
            break;

        case IR::Opcode::A32OrQFlag:
            os << "    if (" << arg_u1(inst, 0) << ") { *ctx->cpsr_q |= LC32_AOT_FLAG_Q; }\n";
            break;

        case IR::Opcode::A32GetGEFlags:
            if (dst) os << "    " << vname << " = *ctx->cpsr_ge;\n";
            break;

        case IR::Opcode::A32SetGEFlags:
            os << "    *ctx->cpsr_ge = " << arg_u32(inst, 0) << ";\n";
            break;

        case IR::Opcode::A32SetGEFlagsCompressed:
            os << "    LC32AotSetGECompressed(ctx, " << arg_u32(inst, 0) << ");\n";
            break;

        case IR::Opcode::A32GetRegister:
            if (dst) {
                const size_t reg = static_cast<size_t>(inst.GetArg(0).GetA32RegRef());
                os << "    " << vname << " = ctx->regs[" << reg << "];\n";
            }
            break;

        case IR::Opcode::A32SetRegister: {
            const size_t reg = static_cast<size_t>(inst.GetArg(0).GetA32RegRef());
            os << "    ctx->regs[" << reg << "] = " << arg_u32(inst, 1) << ";\n";
            break;
        }

        case IR::Opcode::A32GetExtendedRegister32:
            if (dst) {
                const size_t idx = static_cast<size_t>(inst.GetArg(0).GetA32ExtRegRef()) -
                                   static_cast<size_t>(A32::ExtReg::S0);
                os << "    " << vname << " = ctx->ext_regs[" << idx << "];\n";
            }
            break;

        case IR::Opcode::A32SetExtendedRegister32: {
            const size_t idx = static_cast<size_t>(inst.GetArg(0).GetA32ExtRegRef()) -
                               static_cast<size_t>(A32::ExtReg::S0);
            os << "    ctx->ext_regs[" << idx << "] = " << arg_u32(inst, 1) << ";\n";
            break;
        }

        case IR::Opcode::A32GetExtendedRegister64:
            if (dst) {
                const size_t idx = static_cast<size_t>(inst.GetArg(0).GetA32ExtRegRef()) -
                                   static_cast<size_t>(A32::ExtReg::D0);
                os << "    memcpy(&" << vname << ", &ctx->ext_regs[" << (idx * 2) << "], 8);\n";
            }
            break;

        case IR::Opcode::A32SetExtendedRegister64: {
            const size_t idx = static_cast<size_t>(inst.GetArg(0).GetA32ExtRegRef()) -
                               static_cast<size_t>(A32::ExtReg::D0);
            os << "    { const uint64_t _v = " << arg_u64(inst, 1)
               << "; memcpy(&ctx->ext_regs[" << (idx * 2) << "], &_v, 8); }\n";
            break;
        }

        case IR::Opcode::A32GetVector:
            if (dst) {
                const A32::ExtReg reg = inst.GetArg(0).GetA32ExtRegRef();
                if (A32::IsDoubleExtReg(reg)) {
                    const size_t idx = static_cast<size_t>(reg) - static_cast<size_t>(A32::ExtReg::D0);
                    os << "    memcpy(&" << vname << ", &ctx->ext_regs[" << (idx * 2) << "], 8);\n";
                } else {
                    const size_t idx = static_cast<size_t>(reg) - static_cast<size_t>(A32::ExtReg::Q0);
                    os << "    memcpy(&" << vname << ", &ctx->ext_regs[" << (idx * 4) << "], 8);\n";
                    if (dst->need_hi) {
                        os << "    memcpy(&" << vname << "_hi, &ctx->ext_regs[" << (idx * 4 + 2) << "], 8);\n";
                    }
                }
            }
            break;

        case IR::Opcode::A32SetVector: {
            const A32::ExtReg reg = inst.GetArg(0).GetA32ExtRegRef();
            if (A32::IsDoubleExtReg(reg)) {
                const size_t idx = static_cast<size_t>(reg) - static_cast<size_t>(A32::ExtReg::D0);
                os << "    { const uint64_t _lo = " << arg_u64(inst, 1)
                   << "; memcpy(&ctx->ext_regs[" << (idx * 2) << "], &_lo, 8); }\n";
            } else {
                const size_t idx = static_cast<size_t>(reg) - static_cast<size_t>(A32::ExtReg::Q0);
                os << "    { const uint64_t _lo = " << arg_u64(inst, 1)
                   << "; const uint64_t _hi = " << arg_hi_u64(inst, 1)
                   << "; memcpy(&ctx->ext_regs[" << (idx * 4) << "], &_lo, 8);"
                   << " memcpy(&ctx->ext_regs[" << (idx * 4 + 2) << "], &_hi, 8); }\n";
            }
            break;
        }

        case IR::Opcode::A32GetCpsr:
            if (dst) os << "    " << vname << " = ctx->ops->cpsr_get(ctx->host);\n";
            break;

        case IR::Opcode::A32SetCpsr:
            os << "    ctx->ops->cpsr_set(ctx->host, " << arg_u32(inst, 0) << ");\n";
            break;

        case IR::Opcode::A32GetFpscr:
            if (dst) os << "    " << vname << " = ctx->ops->fpscr_get(ctx->host);\n";
            break;

        case IR::Opcode::A32SetFpscr:
            os << "    ctx->ops->fpscr_set(ctx->host, " << arg_u32(inst, 0) << ");\n";
            break;

        case IR::Opcode::A32GetFpscrNZCV:
            if (dst) os << "    " << vname << " = *ctx->fpsr_nzcv;\n";
            break;

        case IR::Opcode::A32SetFpscrNZCV:
            os << "    *ctx->fpsr_nzcv = (" << arg_u32(inst, 0) << ") & 0xF0000000u;\n";
            break;

        case IR::Opcode::A32BXWritePC:
            os << "    { const uint32_t _npc = " << arg_u32(inst, 0)
               << "; const bool _t = (_npc & 1u) != 0u;"
               << " ctx->regs[15] = _npc & (_t ? 0xFFFFFFFEu : 0xFFFFFFFCu);"
               << " *ctx->upper_loc = 0x" << Hex8(end_upper_without_t) << "u | (_t ? 1u : 0u); }\n";
            break;

        case IR::Opcode::A32UpdateUpperLocationDescriptor:
            if (!has_bx_write_pc) {
                os << "    *ctx->upper_loc = 0x" << Hex8(end_upper_full) << "u;\n";
            }
            break;

        case IR::Opcode::A32CallSupervisor:
            os << "    ctx->ops->call_svc(ctx->host, " << arg_u32(inst, 0) << ");\n";
            break;

        case IR::Opcode::A32ExceptionRaised:
            os << "    ctx->ops->exception_raised(ctx->host, " << arg_u32(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            break;

        case IR::Opcode::A32DataSynchronizationBarrier:
        case IR::Opcode::A32DataMemoryBarrier:
            os << "    __sync_synchronize();\n";
            break;

        case IR::Opcode::A32InstructionSynchronizationBarrier:
            os << "    ctx->ops->isb(ctx->host);\n";
            break;

        case IR::Opcode::A32ClearExclusive:
            os << "    ctx->ops->clear_exclusive(ctx->host);\n";
            break;

        case IR::Opcode::A32ReadMemory8:
            if (dst) os << "    " << vname << " = LC32AotRead8(ctx, " << arg_u32(inst, 1) << ");\n";
            else os << "    (void)LC32AotRead8(ctx, " << arg_u32(inst, 1) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32ReadMemory16:
            if (dst) os << "    " << vname << " = LC32AotRead16(ctx, " << arg_u32(inst, 1) << ");\n";
            else os << "    (void)LC32AotRead16(ctx, " << arg_u32(inst, 1) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32ReadMemory32:
            if (dst) os << "    " << vname << " = LC32AotRead32(ctx, " << arg_u32(inst, 1) << ");\n";
            else os << "    (void)LC32AotRead32(ctx, " << arg_u32(inst, 1) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32ReadMemory64:
            if (dst) os << "    " << vname << " = LC32AotRead64(ctx, " << arg_u32(inst, 1) << ");\n";
            else os << "    (void)LC32AotRead64(ctx, " << arg_u32(inst, 1) << ");\n";
            emit_mem_halt_check(inst);
            break;

        case IR::Opcode::A32WriteMemory8:
            os << "    LC32AotWrite8(ctx, " << arg_u32(inst, 1) << ", " << arg_u8(inst, 2) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32WriteMemory16:
            os << "    LC32AotWrite16(ctx, " << arg_u32(inst, 1) << ", " << arg_u16(inst, 2) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32WriteMemory32:
            os << "    LC32AotWrite32(ctx, " << arg_u32(inst, 1) << ", " << arg_u32(inst, 2) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32WriteMemory64:
            os << "    LC32AotWrite64(ctx, " << arg_u32(inst, 1) << ", " << arg_u64(inst, 2) << ");\n";
            emit_mem_halt_check(inst);
            break;

        case IR::Opcode::A32ExclusiveReadMemory8:
            if (dst) os << "    " << vname << " = ctx->ops->excl_read8(ctx->host, " << arg_u32(inst, 1) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32ExclusiveReadMemory16:
            if (dst) os << "    " << vname << " = ctx->ops->excl_read16(ctx->host, " << arg_u32(inst, 1) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32ExclusiveReadMemory32:
            if (dst) os << "    " << vname << " = ctx->ops->excl_read32(ctx->host, " << arg_u32(inst, 1) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32ExclusiveReadMemory64:
            if (dst) os << "    " << vname << " = ctx->ops->excl_read64(ctx->host, " << arg_u32(inst, 1) << ");\n";
            emit_mem_halt_check(inst);
            break;

        case IR::Opcode::A32ExclusiveWriteMemory8:
            if (dst) os << "    " << vname << " = ctx->ops->excl_write8(ctx->host, " << arg_u32(inst, 1) << ", " << arg_u8(inst, 2) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32ExclusiveWriteMemory16:
            if (dst) os << "    " << vname << " = ctx->ops->excl_write16(ctx->host, " << arg_u32(inst, 1) << ", " << arg_u16(inst, 2) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32ExclusiveWriteMemory32:
            if (dst) os << "    " << vname << " = ctx->ops->excl_write32(ctx->host, " << arg_u32(inst, 1) << ", " << arg_u32(inst, 2) << ");\n";
            emit_mem_halt_check(inst);
            break;
        case IR::Opcode::A32ExclusiveWriteMemory64:
            if (dst) os << "    " << vname << " = ctx->ops->excl_write64(ctx->host, " << arg_u32(inst, 1) << ", " << arg_u64(inst, 2) << ");\n";
            emit_mem_halt_check(inst);
            break;

        // --- Pseudo-operations ---
        case IR::Opcode::GetCarryFromOp:
            if (dst) {
                if (const SlotInfo* s = src_slot(inst, 0)) {
                    os << "    " << vname << " = v" << s->id << "_c & 1u;\n";
                }
            }
            break;
        case IR::Opcode::GetOverflowFromOp:
            if (dst) {
                if (const SlotInfo* s = src_slot(inst, 0)) {
                    os << "    " << vname << " = v" << s->id << "_v & 1u;\n";
                }
            }
            break;
        case IR::Opcode::GetGEFromOp:
            if (dst) {
                if (const SlotInfo* s = src_slot(inst, 0)) {
                    os << "    " << vname << " = v" << s->id << "_ge;\n";
                }
            }
            break;
        case IR::Opcode::GetNZCVFromOp:
            if (dst) {
                const SlotInfo* s = src_slot(inst, 0);
                if (s && s->may_get_nzcv) {
                    os << "    " << vname << " = v" << s->id << "_nzcv;\n";
                } else if (s && s->is_u64_result) {
                    os << "    " << vname << " = LC32AotComputeNZ64(" << arg_u64(inst, 0) << ");\n";
                } else {
                    os << "    " << vname << " = LC32AotComputeNZ32(" << arg_u32(inst, 0) << ");\n";
                }
            }
            break;
        case IR::Opcode::GetNZFromOp:
            if (dst) {
                const SlotInfo* s = src_slot(inst, 0);
                if (s && s->may_get_nzcv) {
                    os << "    " << vname << " = v" << s->id << "_nzcv & 0xC0000000u;\n";
                } else if (s && s->is_u64_result) {
                    os << "    " << vname << " = LC32AotComputeNZ64(" << arg_u64(inst, 0) << ");\n";
                } else {
                    os << "    " << vname << " = LC32AotComputeNZ32(" << arg_u32(inst, 0) << ");\n";
                }
            }
            break;
        case IR::Opcode::GetUpperFromOp:
            if (dst) os << "    " << vname << " = " << arg_hi_u64(inst, 0) << ";\n";
            break;
        case IR::Opcode::GetLowerFromOp:
            if (dst) os << "    " << vname << " = " << arg_u64(inst, 0) << ";\n";
            break;
        case IR::Opcode::GetCFlagFromNZCV:
            if (dst) os << "    " << vname << " = ((" << arg_u32(inst, 0) << ") & LC32_AOT_FLAG_C) ? 1u : 0u;\n";
            break;
        case IR::Opcode::NZCVFromPackedFlags:
            if (dst) os << "    " << vname << " = (" << arg_u32(inst, 0) << ") & 0xF0000000u;\n";
            break;

        // --- Packing / extraction / predicates ---
        case IR::Opcode::Pack2x32To1x64:
            if (dst) os << "    " << vname << " = ((uint64_t)" << arg_u32(inst, 0) << ") | (((uint64_t)" << arg_u32(inst, 1) << ") << 32);\n";
            break;
        case IR::Opcode::Pack2x64To1x128:
            if (dst) {
                os << "    " << vname << " = " << arg_u64(inst, 0) << ";\n";
                if (dst->need_hi) os << "    " << vname << "_hi = " << arg_u64(inst, 1) << ";\n";
            }
            break;
        case IR::Opcode::LeastSignificantWord:
            if (dst) os << "    " << vname << " = (uint32_t)(" << arg_u64(inst, 0) << ");\n";
            break;
        case IR::Opcode::LeastSignificantHalf:
            if (dst) os << "    " << vname << " = (" << arg_u32(inst, 0) << ") & 0xFFFFu;\n";
            break;
        case IR::Opcode::LeastSignificantByte:
            if (dst) os << "    " << vname << " = (" << arg_u32(inst, 0) << ") & 0xFFu;\n";
            break;
        case IR::Opcode::MostSignificantWord:
            if (dst) {
                os << "    { const uint64_t _v = " << arg_u64(inst, 0) << "; " << vname << " = (uint32_t)(_v >> 32);";
                if (dst->need_c) os << " " << vname << "_c = (uint32_t)((_v >> 31) & 1u);";
                os << " }\n";
            }
            break;
        case IR::Opcode::MostSignificantBit:
            if (dst) os << "    " << vname << " = (" << arg_u32(inst, 0) << ") >> 31;\n";
            break;
        case IR::Opcode::IsZero32:
            if (dst) os << "    " << vname << " = ((" << arg_u32(inst, 0) << ") == 0u) ? 1u : 0u;\n";
            break;
        case IR::Opcode::IsZero64:
            if (dst) os << "    " << vname << " = ((" << arg_u64(inst, 0) << ") == 0ULL) ? 1u : 0u;\n";
            break;
        case IR::Opcode::TestBit:
            if (dst) os << "    " << vname << " = (uint32_t)(((" << arg_u64(inst, 0) << ") >> ((" << arg_u8(inst, 1) << ") & 63u)) & 1ULL);\n";
            break;
        case IR::Opcode::ConditionalSelect32:
            if (dst) os << "    " << vname << " = LC32AotEvalCond(*ctx->cpsr_nzcv, " << arg_u32(inst, 0) << ") ? " << arg_u32(inst, 1) << " : " << arg_u32(inst, 2) << ";\n";
            break;
        case IR::Opcode::ConditionalSelect64:
            if (dst) os << "    " << vname << " = LC32AotEvalCond(*ctx->cpsr_nzcv, " << arg_u32(inst, 0) << ") ? " << arg_u64(inst, 1) << " : " << arg_u64(inst, 2) << ";\n";
            break;
        case IR::Opcode::ConditionalSelectNZCV:
            if (dst) os << "    " << vname << " = (LC32AotEvalCond(*ctx->cpsr_nzcv, " << arg_u32(inst, 0) << ") ? " << arg_u32(inst, 1) << " : " << arg_u32(inst, 2) << ") & 0xF0000000u;\n";
            break;

        // --- Shifts ---
        case IR::Opcode::LogicalShiftLeft32:
            if (dst) {
                os << "    " << vname << " = LC32AotEvalLSL32(" << arg_u32(inst, 0) << ", "
                   << arg_u8(inst, 1) << ", " << arg_u1(inst, 2) << ", "
                   << (dst->need_c ? ("&" + vname + "_c") : "&_lc32_dc") << ");\n";
            }
            break;
        case IR::Opcode::LogicalShiftRight32:
            if (dst) {
                os << "    " << vname << " = LC32AotEvalLSR32(" << arg_u32(inst, 0) << ", "
                   << arg_u8(inst, 1) << ", " << arg_u1(inst, 2) << ", "
                   << (dst->need_c ? ("&" + vname + "_c") : "&_lc32_dc") << ");\n";
            }
            break;
        case IR::Opcode::ArithmeticShiftRight32:
            if (dst) {
                os << "    " << vname << " = LC32AotEvalASR32(" << arg_u32(inst, 0) << ", "
                   << arg_u8(inst, 1) << ", " << arg_u1(inst, 2) << ", "
                   << (dst->need_c ? ("&" + vname + "_c") : "&_lc32_dc") << ");\n";
            }
            break;
        case IR::Opcode::RotateRight32:
            if (dst) {
                os << "    " << vname << " = LC32AotEvalROR32(" << arg_u32(inst, 0) << ", "
                   << arg_u8(inst, 1) << ", " << arg_u1(inst, 2) << ", "
                   << (dst->need_c ? ("&" + vname + "_c") : "&_lc32_dc") << ");\n";
            }
            break;
        case IR::Opcode::RotateRightExtended:
            if (dst) {
                os << "    " << vname << " = LC32AotEvalRRX32(" << arg_u32(inst, 0) << ", "
                   << arg_u1(inst, 1) << ", "
                   << (dst->need_c ? ("&" + vname + "_c") : "&_lc32_dc") << ");\n";
            }
            break;
        case IR::Opcode::LogicalShiftLeft64:
            if (dst) os << "    { const uint8_t _sh = " << arg_u8(inst, 1) << "; " << vname << " = _sh < 64u ? (" << arg_u64(inst, 0) << " << _sh) : 0ULL; }\n";
            break;
        case IR::Opcode::LogicalShiftRight64:
            if (dst) os << "    { const uint8_t _sh = " << arg_u8(inst, 1) << "; " << vname << " = _sh < 64u ? (" << arg_u64(inst, 0) << " >> _sh) : 0ULL; }\n";
            break;
        case IR::Opcode::ArithmeticShiftRight64:
            if (dst) os << "    { const uint64_t _v = " << arg_u64(inst, 0) << "; const uint8_t _sh = " << arg_u8(inst, 1)
                        << "; " << vname << " = _sh < 64u ? (uint64_t)(((int64_t)_v) >> _sh) : ((_v & (1ULL << 63)) ? ~0ULL : 0ULL); }\n";
            break;
        case IR::Opcode::RotateRight64:
            if (dst) os << "    " << vname << " = LC32AotRor64(" << arg_u64(inst, 0) << ", " << arg_u8(inst, 1) << ");\n";
            break;
        case IR::Opcode::LogicalShiftLeftMasked32:
            if (dst) os << "    " << vname << " = (" << arg_u32(inst, 0) << ") << ((" << arg_u32(inst, 1) << ") & 31u);\n";
            break;
        case IR::Opcode::LogicalShiftLeftMasked64:
            if (dst) os << "    " << vname << " = (" << arg_u64(inst, 0) << ") << ((" << arg_u64(inst, 1) << ") & 63u);\n";
            break;
        case IR::Opcode::LogicalShiftRightMasked32:
            if (dst) os << "    " << vname << " = (" << arg_u32(inst, 0) << ") >> ((" << arg_u32(inst, 1) << ") & 31u);\n";
            break;
        case IR::Opcode::LogicalShiftRightMasked64:
            if (dst) os << "    " << vname << " = (" << arg_u64(inst, 0) << ") >> ((" << arg_u64(inst, 1) << ") & 63u);\n";
            break;
        case IR::Opcode::ArithmeticShiftRightMasked32:
            if (dst) os << "    " << vname << " = (uint32_t)(((int32_t)" << arg_u32(inst, 0) << ") >> ((" << arg_u32(inst, 1) << ") & 31u));\n";
            break;
        case IR::Opcode::ArithmeticShiftRightMasked64:
            if (dst) os << "    " << vname << " = (uint64_t)(((int64_t)" << arg_u64(inst, 0) << ") >> ((" << arg_u64(inst, 1) << ") & 63u));\n";
            break;
        case IR::Opcode::RotateRightMasked32:
            if (dst) os << "    " << vname << " = LC32AotRor32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::RotateRightMasked64:
            if (dst) os << "    " << vname << " = LC32AotRor64(" << arg_u64(inst, 0) << ", (uint32_t)" << arg_u64(inst, 1) << ");\n";
            break;

        // --- Scalar arithmetic & logic ---
        case IR::Opcode::Add32:
            if (dst) os << "    " << vname << " = LC32AotAdd32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << arg_u1(inst, 2) << ", " << c_ptr() << ", " << v_ptr() << ", " << nzcv_ptr() << ");\n";
            break;
        case IR::Opcode::Sub32:
            if (dst) os << "    " << vname << " = LC32AotSub32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << arg_u1(inst, 2) << ", " << c_ptr() << ", " << v_ptr() << ", " << nzcv_ptr() << ");\n";
            break;
        case IR::Opcode::Add64:
            if (dst) os << "    " << vname << " = LC32AotAdd64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_u1(inst, 2) << ", " << c_ptr() << ", " << v_ptr() << ", " << nzcv_ptr() << ");\n";
            break;
        case IR::Opcode::Sub64:
            if (dst) os << "    " << vname << " = LC32AotSub64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_u1(inst, 2) << ", " << c_ptr() << ", " << v_ptr() << ", " << nzcv_ptr() << ");\n";
            break;
        case IR::Opcode::Mul32:
            if (dst) os << "    " << vname << " = (" << arg_u32(inst, 0) << ") * (" << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::Mul64:
            if (dst) os << "    " << vname << " = (" << arg_u64(inst, 0) << ") * (" << arg_u64(inst, 1) << ");\n";
            break;
        case IR::Opcode::SignedMultiplyHigh64:
            if (dst) os << "    " << vname << " = LC32AotMulHighS64((int64_t)" << arg_u64(inst, 0) << ", (int64_t)" << arg_u64(inst, 1) << ");\n";
            break;
        case IR::Opcode::UnsignedMultiplyHigh64:
            if (dst) os << "    " << vname << " = LC32AotMulHighU64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            break;
        case IR::Opcode::UnsignedDiv32:
            if (dst) os << "    { const uint32_t _x = " << arg_u32(inst, 0) << ", _y = " << arg_u32(inst, 1) << "; " << vname << " = _y == 0u ? 0u : (_x / _y); }\n";
            break;
        case IR::Opcode::UnsignedDiv64:
            if (dst) os << "    { const uint64_t _x = " << arg_u64(inst, 0) << ", _y = " << arg_u64(inst, 1) << "; " << vname << " = _y == 0ULL ? 0ULL : (_x / _y); }\n";
            break;
        case IR::Opcode::SignedDiv32:
            if (dst) os << "    { const int32_t _x = (int32_t)" << arg_u32(inst, 0) << ", _y = (int32_t)" << arg_u32(inst, 1)
                        << "; " << vname << " = (_y == 0) ? 0u : ((_x == INT32_MIN && _y == -1) ? (uint32_t)INT32_MIN : (uint32_t)(_x / _y)); }\n";
            break;
        case IR::Opcode::SignedDiv64:
            if (dst) os << "    { const int64_t _x = (int64_t)" << arg_u64(inst, 0) << ", _y = (int64_t)" << arg_u64(inst, 1)
                        << "; " << vname << " = (_y == 0) ? 0ULL : ((_x == INT64_MIN && _y == -1) ? (uint64_t)INT64_MIN : (uint64_t)(_x / _y)); }\n";
            break;

        case IR::Opcode::And32:
            if (dst) { os << "    " << vname << " = (" << arg_u32(inst, 0) << ") & (" << arg_u32(inst, 1) << ");\n"; if (dst->need_nzcv) os << "    " << vname << "_nzcv = LC32AotComputeNZ32(" << vname << ");\n"; }
            break;
        case IR::Opcode::And64:
            if (dst) { os << "    " << vname << " = (" << arg_u64(inst, 0) << ") & (" << arg_u64(inst, 1) << ");\n"; if (dst->need_nzcv) os << "    " << vname << "_nzcv = LC32AotComputeNZ64(" << vname << ");\n"; }
            break;
        case IR::Opcode::AndNot32:
            if (dst) { os << "    " << vname << " = (" << arg_u32(inst, 0) << ") & ~(" << arg_u32(inst, 1) << ");\n"; if (dst->need_nzcv) os << "    " << vname << "_nzcv = LC32AotComputeNZ32(" << vname << ");\n"; }
            break;
        case IR::Opcode::AndNot64:
            if (dst) { os << "    " << vname << " = (" << arg_u64(inst, 0) << ") & ~(" << arg_u64(inst, 1) << ");\n"; if (dst->need_nzcv) os << "    " << vname << "_nzcv = LC32AotComputeNZ64(" << vname << ");\n"; }
            break;
        case IR::Opcode::Eor32:
            if (dst) { os << "    " << vname << " = (" << arg_u32(inst, 0) << ") ^ (" << arg_u32(inst, 1) << ");\n"; if (dst->need_nzcv) os << "    " << vname << "_nzcv = LC32AotComputeNZ32(" << vname << ");\n"; }
            break;
        case IR::Opcode::Eor64:
            if (dst) { os << "    " << vname << " = (" << arg_u64(inst, 0) << ") ^ (" << arg_u64(inst, 1) << ");\n"; if (dst->need_nzcv) os << "    " << vname << "_nzcv = LC32AotComputeNZ64(" << vname << ");\n"; }
            break;
        case IR::Opcode::Or32:
            if (dst) { os << "    " << vname << " = (" << arg_u32(inst, 0) << ") | (" << arg_u32(inst, 1) << ");\n"; if (dst->need_nzcv) os << "    " << vname << "_nzcv = LC32AotComputeNZ32(" << vname << ");\n"; }
            break;
        case IR::Opcode::Or64:
            if (dst) { os << "    " << vname << " = (" << arg_u64(inst, 0) << ") | (" << arg_u64(inst, 1) << ");\n"; if (dst->need_nzcv) os << "    " << vname << "_nzcv = LC32AotComputeNZ64(" << vname << ");\n"; }
            break;
        case IR::Opcode::Not32:
            if (dst) { os << "    " << vname << " = ~(" << arg_u32(inst, 0) << ");\n"; if (dst->need_nzcv) os << "    " << vname << "_nzcv = LC32AotComputeNZ32(" << vname << ");\n"; }
            break;
        case IR::Opcode::Not64:
            if (dst) { os << "    " << vname << " = ~(" << arg_u64(inst, 0) << ");\n"; if (dst->need_nzcv) os << "    " << vname << "_nzcv = LC32AotComputeNZ64(" << vname << ");\n"; }
            break;

        // --- Extends / reverses / bit ops / min-max ---
        case IR::Opcode::SignExtendByteToWord:
            if (dst) os << "    " << vname << " = (uint32_t)(int32_t)(int8_t)(" << arg_u8(inst, 0) << ");\n";
            break;
        case IR::Opcode::SignExtendHalfToWord:
            if (dst) os << "    " << vname << " = (uint32_t)(int32_t)(int16_t)(" << arg_u16(inst, 0) << ");\n";
            break;
        case IR::Opcode::SignExtendByteToLong:
            if (dst) os << "    " << vname << " = (uint64_t)(int64_t)(int8_t)(" << arg_u8(inst, 0) << ");\n";
            break;
        case IR::Opcode::SignExtendHalfToLong:
            if (dst) os << "    " << vname << " = (uint64_t)(int64_t)(int16_t)(" << arg_u16(inst, 0) << ");\n";
            break;
        case IR::Opcode::SignExtendWordToLong:
            if (dst) os << "    " << vname << " = (uint64_t)(int64_t)(int32_t)(" << arg_u32(inst, 0) << ");\n";
            break;
        case IR::Opcode::ZeroExtendByteToWord:
            if (dst) os << "    " << vname << " = " << arg_u8(inst, 0) << ";\n";
            break;
        case IR::Opcode::ZeroExtendHalfToWord:
            if (dst) os << "    " << vname << " = " << arg_u16(inst, 0) << ";\n";
            break;
        case IR::Opcode::ZeroExtendByteToLong:
            if (dst) os << "    " << vname << " = " << arg_u8(inst, 0) << ";\n";
            break;
        case IR::Opcode::ZeroExtendHalfToLong:
            if (dst) os << "    " << vname << " = " << arg_u16(inst, 0) << ";\n";
            break;
        case IR::Opcode::ZeroExtendWordToLong:
            if (dst) os << "    " << vname << " = " << arg_u32(inst, 0) << ";\n";
            break;
        case IR::Opcode::ZeroExtendLongToQuad:
            if (dst) {
                os << "    " << vname << " = " << arg_u64(inst, 0) << ";\n";
                if (dst->need_hi) os << "    " << vname << "_hi = 0ULL;\n";
            }
            break;
        case IR::Opcode::ByteReverseWord:
            if (dst) os << "    " << vname << " = LC32AotByteReverse32(" << arg_u32(inst, 0) << ");\n";
            break;
        case IR::Opcode::ByteReverseHalf:
            if (dst) os << "    " << vname << " = LC32AotByteReverse16(" << arg_u16(inst, 0) << ");\n";
            break;
        case IR::Opcode::ByteReverseDual:
            if (dst) os << "    " << vname << " = LC32AotByteReverse64(" << arg_u64(inst, 0) << ");\n";
            break;
        case IR::Opcode::CountLeadingZeros32:
            if (dst) os << "    " << vname << " = LC32AotCountLeadingZeros32(" << arg_u32(inst, 0) << ");\n";
            break;
        case IR::Opcode::CountLeadingZeros64:
            if (dst) os << "    " << vname << " = LC32AotCountLeadingZeros64(" << arg_u64(inst, 0) << ");\n";
            break;
        case IR::Opcode::ExtractRegister32:
            if (dst) os << "    { const uint32_t _lo = " << arg_u32(inst, 0) << ", _hi = " << arg_u32(inst, 1)
                        << "; const uint8_t _lsb = " << arg_u8(inst, 2) << " & 31u; "
                        << vname << " = _lsb == 0u ? _lo : ((_lo >> _lsb) | (_hi << (32u - _lsb))); }\n";
            break;
        case IR::Opcode::ExtractRegister64:
            if (dst) os << "    { const uint64_t _lo = " << arg_u64(inst, 0) << ", _hi = " << arg_u64(inst, 1)
                        << "; const uint8_t _lsb = " << arg_u8(inst, 2) << " & 63u; "
                        << vname << " = _lsb == 0u ? _lo : ((_lo >> _lsb) | (_hi << (64u - _lsb))); }\n";
            break;
        case IR::Opcode::ReplicateBit32:
            if (dst) os << "    " << vname << " = (((" << arg_u32(inst, 0) << ") >> ((" << arg_u8(inst, 1) << ") & 31u)) & 1u) ? 0xFFFFFFFFu : 0u;\n";
            break;
        case IR::Opcode::ReplicateBit64:
            if (dst) os << "    " << vname << " = (((" << arg_u64(inst, 0) << ") >> ((" << arg_u8(inst, 1) << ") & 63u)) & 1ULL) ? ~0ULL : 0ULL;\n";
            break;
        case IR::Opcode::MaxSigned32:
            if (dst) os << "    { const int32_t _a = (int32_t)" << arg_u32(inst, 0) << ", _b = (int32_t)" << arg_u32(inst, 1) << "; " << vname << " = (uint32_t)(_a > _b ? _a : _b); }\n";
            break;
        case IR::Opcode::MaxSigned64:
            if (dst) os << "    { const int64_t _a = (int64_t)" << arg_u64(inst, 0) << ", _b = (int64_t)" << arg_u64(inst, 1) << "; " << vname << " = (uint64_t)(_a > _b ? _a : _b); }\n";
            break;
        case IR::Opcode::MaxUnsigned32:
            if (dst) os << "    { const uint32_t _a = " << arg_u32(inst, 0) << ", _b = " << arg_u32(inst, 1) << "; " << vname << " = _a > _b ? _a : _b; }\n";
            break;
        case IR::Opcode::MaxUnsigned64:
            if (dst) os << "    { const uint64_t _a = " << arg_u64(inst, 0) << ", _b = " << arg_u64(inst, 1) << "; " << vname << " = _a > _b ? _a : _b; }\n";
            break;
        case IR::Opcode::MinSigned32:
            if (dst) os << "    { const int32_t _a = (int32_t)" << arg_u32(inst, 0) << ", _b = (int32_t)" << arg_u32(inst, 1) << "; " << vname << " = (uint32_t)(_a < _b ? _a : _b); }\n";
            break;
        case IR::Opcode::MinSigned64:
            if (dst) os << "    { const int64_t _a = (int64_t)" << arg_u64(inst, 0) << ", _b = (int64_t)" << arg_u64(inst, 1) << "; " << vname << " = (uint64_t)(_a < _b ? _a : _b); }\n";
            break;
        case IR::Opcode::MinUnsigned32:
            if (dst) os << "    { const uint32_t _a = " << arg_u32(inst, 0) << ", _b = " << arg_u32(inst, 1) << "; " << vname << " = _a < _b ? _a : _b; }\n";
            break;
        case IR::Opcode::MinUnsigned64:
            if (dst) os << "    { const uint64_t _a = " << arg_u64(inst, 0) << ", _b = " << arg_u64(inst, 1) << "; " << vname << " = _a < _b ? _a : _b; }\n";
            break;

        // --- Saturating scalar ops ---
        case IR::Opcode::SignedSaturatedAddWithFlag32:
            if (dst) os << "    " << vname << " = LC32AotSatAddS32Flag(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << v_ptr() << ");\n";
            break;
        case IR::Opcode::SignedSaturatedSubWithFlag32:
            if (dst) os << "    " << vname << " = LC32AotSatSubS32Flag(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << v_ptr() << ");\n";
            break;
        case IR::Opcode::SignedSaturation:
            if (dst) os << "    " << vname << " = LC32AotSignedSat((int32_t)" << arg_u32(inst, 0) << ", " << arg_u8(inst, 1) << ", " << v_ptr() << ");\n";
            break;
        case IR::Opcode::UnsignedSaturation:
            if (dst) os << "    " << vname << " = LC32AotUnsignedSat((int32_t)" << arg_u32(inst, 0) << ", " << arg_u8(inst, 1) << ", " << v_ptr() << ");\n";
            break;
        case IR::Opcode::SignedSaturatedAdd8:
            if (dst) os << "    " << vname << " = LC32AotSatAddS8(ctx, " << arg_u8(inst, 0) << ", " << arg_u8(inst, 1) << ");\n";
            break;
        case IR::Opcode::SignedSaturatedAdd16:
            if (dst) os << "    " << vname << " = LC32AotSatAddS16(ctx, " << arg_u16(inst, 0) << ", " << arg_u16(inst, 1) << ");\n";
            break;
        case IR::Opcode::SignedSaturatedAdd32:
            if (dst) os << "    " << vname << " = LC32AotSatAddS32(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::SignedSaturatedAdd64:
            if (dst) os << "    " << vname << " = LC32AotSatAddS64(ctx, " << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            break;
        case IR::Opcode::SignedSaturatedSub8:
            if (dst) os << "    " << vname << " = LC32AotSatSubS8(ctx, " << arg_u8(inst, 0) << ", " << arg_u8(inst, 1) << ");\n";
            break;
        case IR::Opcode::SignedSaturatedSub16:
            if (dst) os << "    " << vname << " = LC32AotSatSubS16(ctx, " << arg_u16(inst, 0) << ", " << arg_u16(inst, 1) << ");\n";
            break;
        case IR::Opcode::SignedSaturatedSub32:
            if (dst) os << "    " << vname << " = LC32AotSatSubS32(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::SignedSaturatedSub64:
            if (dst) os << "    " << vname << " = LC32AotSatSubS64(ctx, " << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            break;
        case IR::Opcode::UnsignedSaturatedAdd8:
            if (dst) os << "    " << vname << " = LC32AotSatAddU8(ctx, " << arg_u8(inst, 0) << ", " << arg_u8(inst, 1) << ");\n";
            break;
        case IR::Opcode::UnsignedSaturatedAdd16:
            if (dst) os << "    " << vname << " = LC32AotSatAddU16(ctx, " << arg_u16(inst, 0) << ", " << arg_u16(inst, 1) << ");\n";
            break;
        case IR::Opcode::UnsignedSaturatedAdd32:
            if (dst) os << "    " << vname << " = LC32AotSatAddU32(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::UnsignedSaturatedAdd64:
            if (dst) os << "    " << vname << " = LC32AotSatAddU64(ctx, " << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            break;
        case IR::Opcode::UnsignedSaturatedSub8:
            if (dst) os << "    " << vname << " = LC32AotSatSubU8(ctx, " << arg_u8(inst, 0) << ", " << arg_u8(inst, 1) << ");\n";
            break;
        case IR::Opcode::UnsignedSaturatedSub16:
            if (dst) os << "    " << vname << " = LC32AotSatSubU16(ctx, " << arg_u16(inst, 0) << ", " << arg_u16(inst, 1) << ");\n";
            break;
        case IR::Opcode::UnsignedSaturatedSub32:
            if (dst) os << "    " << vname << " = LC32AotSatSubU32(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::UnsignedSaturatedSub64:
            if (dst) os << "    " << vname << " = LC32AotSatSubU64(ctx, " << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            break;
        case IR::Opcode::SignedSaturatedDoublingMultiplyReturnHigh16:
            if (dst) os << "    " << vname << " = LC32AotSignedSatDoublingMulHigh16(ctx, " << arg_u16(inst, 0) << ", " << arg_u16(inst, 1) << ");\n";
            break;
        case IR::Opcode::SignedSaturatedDoublingMultiplyReturnHigh32:
            if (dst) os << "    " << vname << " = LC32AotSignedSatDoublingMulHigh32(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;

        // --- Packed ops ---
        case IR::Opcode::PackedAddU8:
            if (dst) os << "    " << vname << " = LC32AotPackedAddU8(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedAddS8:
            if (dst) os << "    " << vname << " = LC32AotPackedAddS8(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedSubU8:
            if (dst) os << "    " << vname << " = LC32AotPackedSubU8(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedSubS8:
            if (dst) os << "    " << vname << " = LC32AotPackedSubS8(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedAddU16:
            if (dst) os << "    " << vname << " = LC32AotPackedAddU16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedAddS16:
            if (dst) os << "    " << vname << " = LC32AotPackedAddS16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedSubU16:
            if (dst) os << "    " << vname << " = LC32AotPackedSubU16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedSubS16:
            if (dst) os << "    " << vname << " = LC32AotPackedSubS16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedAddSubU16:
            if (dst) os << "    " << vname << " = LC32AotPackedAddSubU16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedAddSubS16:
            if (dst) os << "    " << vname << " = LC32AotPackedAddSubS16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedSubAddU16:
            if (dst) os << "    " << vname << " = LC32AotPackedSubAddU16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedSubAddS16:
            if (dst) os << "    " << vname << " = LC32AotPackedSubAddS16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << ge_ptr() << ");\n";
            break;
        case IR::Opcode::PackedHalvingAddU8:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingAddU8(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedHalvingAddS8:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingAddS8(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedHalvingSubU8:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingSubU8(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedHalvingSubS8:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingSubS8(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedHalvingAddU16:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingAddU16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedHalvingAddS16:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingAddS16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedHalvingSubU16:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingSubU16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedHalvingSubS16:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingSubS16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedHalvingAddSubU16:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingAddSubU16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedHalvingAddSubS16:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingAddSubS16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedHalvingSubAddU16:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingSubAddU16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedHalvingSubAddS16:
            if (dst) os << "    " << vname << " = LC32AotPackedHalvingSubAddS16(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedSaturatedAddU8:
            if (dst) os << "    " << vname << " = LC32AotPackedSatAddU8(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedSaturatedAddS8:
            if (dst) os << "    " << vname << " = LC32AotPackedSatAddS8(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedSaturatedSubU8:
            if (dst) os << "    " << vname << " = LC32AotPackedSatSubU8(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedSaturatedSubS8:
            if (dst) os << "    " << vname << " = LC32AotPackedSatSubS8(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedSaturatedAddU16:
            if (dst) os << "    " << vname << " = LC32AotPackedSatAddU16(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedSaturatedAddS16:
            if (dst) os << "    " << vname << " = LC32AotPackedSatAddS16(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedSaturatedSubU16:
            if (dst) os << "    " << vname << " = LC32AotPackedSatSubU16(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedSaturatedSubS16:
            if (dst) os << "    " << vname << " = LC32AotPackedSatSubS16(ctx, " << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedAbsDiffSumU8:
            if (dst) os << "    " << vname << " = LC32AotPackedAbsDiffSumU8(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            break;
        case IR::Opcode::PackedSelect:
            if (dst) os << "    " << vname << " = LC32AotPackedSelect(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << arg_u32(inst, 2) << ");\n";
            break;

        // --- Exact bitwise FP scalar & vector ops (always inlined) ---
        case IR::Opcode::FPAbs16:
            if (dst) os << "    " << vname << " = LC32AotFPAbs16(" << arg_u16(inst, 0) << ");\n";
            break;
        case IR::Opcode::FPAbs32:
            if (dst) os << "    " << vname << " = LC32AotFPAbs32(" << arg_u32(inst, 0) << ");\n";
            break;
        case IR::Opcode::FPAbs64:
            if (dst) os << "    " << vname << " = LC32AotFPAbs64(" << arg_u64(inst, 0) << ");\n";
            break;
        case IR::Opcode::FPNeg16:
            if (dst) os << "    " << vname << " = LC32AotFPNeg16(" << arg_u16(inst, 0) << ");\n";
            break;
        case IR::Opcode::FPNeg32:
            if (dst) os << "    " << vname << " = LC32AotFPNeg32(" << arg_u32(inst, 0) << ");\n";
            break;
        case IR::Opcode::FPNeg64:
            if (dst) os << "    " << vname << " = LC32AotFPNeg64(" << arg_u64(inst, 0) << ");\n";
            break;
        case IR::Opcode::FPVectorAbs16:
            if (dst) os << "    LC32AotVecFPAbs16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::FPVectorAbs32:
            if (dst) os << "    LC32AotVecFPAbs32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::FPVectorAbs64:
            if (dst) os << "    LC32AotVecFPAbs64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::FPVectorNeg16:
            if (dst) os << "    LC32AotVecFPNeg16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::FPVectorNeg32:
            if (dst) os << "    LC32AotVecFPNeg32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::FPVectorNeg64:
            if (dst) os << "    LC32AotVecFPNeg64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;

        // --- Exact integer & structural NEON ops (always inlined) ---
        case IR::Opcode::ZeroVector:
            if (dst) { os << "    " << vname << " = 0ULL;"; if (dst->need_hi) os << " " << vname << "_hi = 0ULL;"; os << "\n"; }
            break;
        case IR::Opcode::VectorZeroUpper:
            if (dst) { os << "    " << vname << " = " << arg_u64(inst, 0) << ";"; if (dst->need_hi) os << " " << vname << "_hi = 0ULL;"; os << "\n"; }
            break;
        case IR::Opcode::VectorAnd:
            if (dst) os << "    LC32AotVecAnd(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorAndNot:
            if (dst) os << "    LC32AotVecAndNot(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorOr:
            if (dst) os << "    LC32AotVecOr(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorEor:
            if (dst) os << "    LC32AotVecEor(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorNot:
            if (dst) os << "    LC32AotVecNot(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorGetElement8:
            if (dst) os << "    " << vname << " = LC32AotVecGetElem8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ");\n";
            break;
        case IR::Opcode::VectorGetElement16:
            if (dst) os << "    " << vname << " = LC32AotVecGetElem16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ");\n";
            break;
        case IR::Opcode::VectorGetElement32:
            if (dst) os << "    " << vname << " = LC32AotVecGetElem32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ");\n";
            break;
        case IR::Opcode::VectorGetElement64:
            if (dst) os << "    " << vname << " = LC32AotVecGetElem64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ");\n";
            break;
        case IR::Opcode::VectorSetElement8:
            if (dst) os << "    LC32AotVecSetElem8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", " << arg_u8(inst, 2) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorSetElement16:
            if (dst) os << "    LC32AotVecSetElem16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", " << arg_u16(inst, 2) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorSetElement32:
            if (dst) os << "    LC32AotVecSetElem32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", " << arg_u32(inst, 2) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorSetElement64:
            if (dst) os << "    LC32AotVecSetElem64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", " << arg_u64(inst, 2) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcastLower8:
            if (dst) os << "    LC32AotVecBroadcastLower8(" << arg_u8(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcastLower16:
            if (dst) os << "    LC32AotVecBroadcastLower16(" << arg_u16(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcastLower32:
            if (dst) os << "    LC32AotVecBroadcastLower32(" << arg_u32(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcast8:
            if (dst) os << "    LC32AotVecBroadcast8(" << arg_u8(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcast16:
            if (dst) os << "    LC32AotVecBroadcast16(" << arg_u16(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcast32:
            if (dst) os << "    LC32AotVecBroadcast32(" << arg_u32(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcast64:
            if (dst) os << "    LC32AotVecBroadcast64(" << arg_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcastElementLower8:
            if (dst) os << "    LC32AotVecBroadcastLower8(LC32AotVecGetElem8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << "), &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcastElementLower16:
            if (dst) os << "    LC32AotVecBroadcastLower16(LC32AotVecGetElem16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << "), &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcastElementLower32:
            if (dst) os << "    LC32AotVecBroadcastLower32(LC32AotVecGetElem32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << "), &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcastElement8:
            if (dst) os << "    LC32AotVecBroadcast8(LC32AotVecGetElem8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << "), &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcastElement16:
            if (dst) os << "    LC32AotVecBroadcast16(LC32AotVecGetElem16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << "), &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcastElement32:
            if (dst) os << "    LC32AotVecBroadcast32(LC32AotVecGetElem32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << "), &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorBroadcastElement64:
            if (dst) os << "    LC32AotVecBroadcast64(LC32AotVecGetElem64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << "), &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorExtract:
            if (dst) os << "    LC32AotVecExtract(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", " << arg_u8(inst, 2) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorExtractLower:
            if (dst) os << "    LC32AotVecExtractLower(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_u8(inst, 2) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorAdd8:
            if (dst) os << "    LC32AotVecAdd8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorAdd16:
            if (dst) os << "    LC32AotVecAdd16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorAdd32:
            if (dst) os << "    LC32AotVecAdd32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorAdd64:
            if (dst) os << "    LC32AotVecAdd64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorSub8:
            if (dst) os << "    LC32AotVecSub8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorSub16:
            if (dst) os << "    LC32AotVecSub16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorSub32:
            if (dst) os << "    LC32AotVecSub32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorSub64:
            if (dst) os << "    LC32AotVecSub64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMultiply8:
            if (dst) os << "    LC32AotVecMul8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMultiply16:
            if (dst) os << "    LC32AotVecMul16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMultiply32:
            if (dst) os << "    LC32AotVecMul32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMultiply64:
            if (dst) os << "    LC32AotVecMul64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorEqual8:
            if (dst) os << "    LC32AotVecEq8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorEqual16:
            if (dst) os << "    LC32AotVecEq16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorEqual32:
            if (dst) os << "    LC32AotVecEq32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorEqual64:
            if (dst) os << "    LC32AotVecEq64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMinS8:
            if (dst) os << "    LC32AotVecMinS8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMinS16:
            if (dst) os << "    LC32AotVecMinS16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMinS32:
            if (dst) os << "    LC32AotVecMinS32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMinS64:
            if (dst) os << "    LC32AotVecMinS64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMinU8:
            if (dst) os << "    LC32AotVecMinU8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMinU16:
            if (dst) os << "    LC32AotVecMinU16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMinU32:
            if (dst) os << "    LC32AotVecMinU32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMinU64:
            if (dst) os << "    LC32AotVecMinU64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMaxS8:
            if (dst) os << "    LC32AotVecMaxS8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMaxS16:
            if (dst) os << "    LC32AotVecMaxS16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMaxS32:
            if (dst) os << "    LC32AotVecMaxS32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMaxS64:
            if (dst) os << "    LC32AotVecMaxS64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMaxU8:
            if (dst) os << "    LC32AotVecMaxU8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMaxU16:
            if (dst) os << "    LC32AotVecMaxU16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMaxU32:
            if (dst) os << "    LC32AotVecMaxU32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorMaxU64:
            if (dst) os << "    LC32AotVecMaxU64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorLogicalShiftLeft8:
            if (dst) os << "    LC32AotVecShl8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorLogicalShiftLeft16:
            if (dst) os << "    LC32AotVecShl16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorLogicalShiftLeft32:
            if (dst) os << "    LC32AotVecShl32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorLogicalShiftLeft64:
            if (dst) os << "    LC32AotVecShl64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorLogicalShiftRight8:
            if (dst) os << "    LC32AotVecLshr8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorLogicalShiftRight16:
            if (dst) os << "    LC32AotVecLshr16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorLogicalShiftRight32:
            if (dst) os << "    LC32AotVecLshr32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorLogicalShiftRight64:
            if (dst) os << "    LC32AotVecLshr64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorArithmeticShiftRight8:
            if (dst) os << "    LC32AotVecAshr8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorArithmeticShiftRight16:
            if (dst) os << "    LC32AotVecAshr16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorArithmeticShiftRight32:
            if (dst) os << "    LC32AotVecAshr32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorArithmeticShiftRight64:
            if (dst) os << "    LC32AotVecAshr64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u8(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorInterleaveLower8:
            if (dst) os << "    LC32AotVecInterleaveLower8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorInterleaveLower16:
            if (dst) os << "    LC32AotVecInterleaveLower16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorInterleaveLower32:
            if (dst) os << "    LC32AotVecInterleaveLower32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorInterleaveLower64:
            if (dst) os << "    LC32AotVecInterleaveLower64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorInterleaveUpper8:
            if (dst) os << "    LC32AotVecInterleaveUpper8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorInterleaveUpper16:
            if (dst) os << "    LC32AotVecInterleaveUpper16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorInterleaveUpper32:
            if (dst) os << "    LC32AotVecInterleaveUpper32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorInterleaveUpper64:
            if (dst) os << "    LC32AotVecInterleaveUpper64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveEven8:
            if (dst) os << "    LC32AotVecDeinterleaveEven8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveEven16:
            if (dst) os << "    LC32AotVecDeinterleaveEven16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveEven32:
            if (dst) os << "    LC32AotVecDeinterleaveEven32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveEven64:
            if (dst) os << "    LC32AotVecDeinterleaveEven64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveOdd8:
            if (dst) os << "    LC32AotVecDeinterleaveOdd8(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveOdd16:
            if (dst) os << "    LC32AotVecDeinterleaveOdd16(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveOdd32:
            if (dst) os << "    LC32AotVecDeinterleaveOdd32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveOdd64:
            if (dst) os << "    LC32AotVecDeinterleaveOdd64(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveEvenLower8:
            if (dst) os << "    LC32AotVecDeinterleaveEvenLower8(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveEvenLower16:
            if (dst) os << "    LC32AotVecDeinterleaveEvenLower16(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveEvenLower32:
            if (dst) os << "    LC32AotVecDeinterleaveEvenLower32(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveOddLower8:
            if (dst) os << "    LC32AotVecDeinterleaveOddLower8(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveOddLower16:
            if (dst) os << "    LC32AotVecDeinterleaveOddLower16(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;
        case IR::Opcode::VectorDeinterleaveOddLower32:
            if (dst) os << "    LC32AotVecDeinterleaveOddLower32(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            break;

        // --- Native ARM64 VFP scalar & FP32 NEON ops (when expected_fpscr_mode == 0 && !exact_fp) ---
        case IR::Opcode::FPAdd32:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPAdd32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPAdd64:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPAdd64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPSub32:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPSub32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPSub64:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPSub64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPMul32:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPMul32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPMul64:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPMul64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPDiv32:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPDiv32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPDiv64:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPDiv64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPSqrt32:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPSqrt32(" << arg_u32(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPSqrt64:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPSqrt64(" << arg_u64(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPMulAdd32:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPMulAdd32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << arg_u32(inst, 2) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPMulAdd64:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPMulAdd64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_u64(inst, 2) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPMulSub32:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPMulSub32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ", " << arg_u32(inst, 2) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPMulSub64:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPMulSub64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_u64(inst, 2) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPMinNumeric32:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPMinNumeric32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPMinNumeric64:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPMinNumeric64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPMaxNumeric32:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPMaxNumeric32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPMaxNumeric64:
            if (use_native_fp && dst) os << "    " << vname << " = LC32AotFPMaxNumeric64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPCompare32:
            if (use_native_fp && dst) {
                os << "    " << vname << " = LC32AotFPCompare32(" << arg_u32(inst, 0) << ", " << arg_u32(inst, 1) << ");\n";
                if (dst->need_nzcv) os << "    " << vname << "_nzcv = " << vname << ";\n";
            } else emit_eval_fallback();
            break;
        case IR::Opcode::FPCompare64:
            if (use_native_fp && dst) {
                os << "    " << vname << " = LC32AotFPCompare64(" << arg_u64(inst, 0) << ", " << arg_u64(inst, 1) << ");\n";
                if (dst->need_nzcv) os << "    " << vname << "_nzcv = " << vname << ";\n";
            } else emit_eval_fallback();
            break;
        case IR::Opcode::FPSingleToDouble:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u)) os << "    " << vname << " = LC32AotFPSingleToDouble(" << arg_u32(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPDoubleToSingle:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u)) os << "    " << vname << " = LC32AotFPDoubleToSingle(" << arg_u64(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPFixedS32ToSingle:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 0u)) os << "    " << vname << " = LC32AotFPFixedS32ToSingle(" << arg_u32(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPFixedU32ToSingle:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 0u)) os << "    " << vname << " = LC32AotFPFixedU32ToSingle(" << arg_u32(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPFixedS32ToDouble:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 0u)) os << "    " << vname << " = LC32AotFPFixedS32ToDouble(" << arg_u32(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPFixedU32ToDouble:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 0u)) os << "    " << vname << " = LC32AotFPFixedU32ToDouble(" << arg_u32(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPSingleToFixedS32:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 3u)) os << "    " << vname << " = LC32AotFPSingleToFixedS32(" << arg_u32(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPSingleToFixedU32:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 3u)) os << "    " << vname << " = LC32AotFPSingleToFixedU32(" << arg_u32(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPDoubleToFixedS32:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 3u)) os << "    " << vname << " = LC32AotFPDoubleToFixedS32(" << arg_u64(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPDoubleToFixedU32:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 3u)) os << "    " << vname << " = LC32AotFPDoubleToFixedU32(" << arg_u64(inst, 0) << ");\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorAdd32:
            if (use_native_fp && dst) os << "    LC32AotVecFPAdd32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorSub32:
            if (use_native_fp && dst) os << "    LC32AotVecFPSub32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorMul32:
            if (use_native_fp && dst) os << "    LC32AotVecFPMul32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorDiv32:
            if (use_native_fp && dst) os << "    LC32AotVecFPDiv32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorSqrt32:
            if (use_native_fp && dst) os << "    LC32AotVecFPSqrt32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorMulAdd32:
            if (use_native_fp && dst) os << "    LC32AotVecFPMulAdd32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", " << arg_u64(inst, 2) << ", " << arg_hi_u64(inst, 2) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorMin32:
            if (use_native_fp && dst) os << "    LC32AotVecFPMin32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorMax32:
            if (use_native_fp && dst) os << "    LC32AotVecFPMax32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorMinNumeric32:
            if (use_native_fp && dst) os << "    LC32AotVecFPMinNum32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorMaxNumeric32:
            if (use_native_fp && dst) os << "    LC32AotVecFPMaxNum32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorEqual32:
            if (use_native_fp && dst) os << "    LC32AotVecFPEq32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorGreater32:
            if (use_native_fp && dst) os << "    LC32AotVecFPGt32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorGreaterEqual32:
            if (use_native_fp && dst) os << "    LC32AotVecFPGe32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", " << arg_u64(inst, 1) << ", " << arg_hi_u64(inst, 1) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorFromSignedFixed32:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 0u)) os << "    LC32AotVecFPFromS32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorFromUnsignedFixed32:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 0u)) os << "    LC32AotVecFPFromU32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorToSignedFixed32:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 3u)) os << "    LC32AotVecFPToS32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;
        case IR::Opcode::FPVectorToUnsignedFixed32:
            if (use_native_fp && dst && imm_u8_eq(inst, 1, 0u) && imm_u8_eq(inst, 2, 3u)) os << "    LC32AotVecFPToU32(" << arg_u64(inst, 0) << ", " << arg_hi_u64(inst, 0) << ", &" << vname << ", &" << vname << "_hi);\n";
            else emit_eval_fallback();
            break;

        // --- Remaining FP / Vector / Crypto ops delegated to runtime eval_ir_op ---
        default:
            emit_eval_fallback();
            break;
        }
    }

    os << EmitTerminal(ir_block.GetTerminal(), expected_fpscr_mode, 1);
    os << "}\n";

    std::string body = os.str();
    if (body.find("_lc32_dc") != std::string::npos) {
        const std::string marker = "(LC32AotContext* ctx) {\n";
        const size_t ins = body.find(marker);
        if (ins != std::string::npos) {
            body.insert(ins + marker.size(), "    uint32_t _lc32_dc = 0u;\n");
        }
    }

    result.code = std::move(body);
    return result;
}

bool WriteTextFile(const std::filesystem::path& path, const std::string& content, std::string& error) {
    std::ofstream out(path, std::ios::binary | std::ios::trunc);
    if (!out) {
        error = "failed to open output file: " + path.string();
        return false;
    }
    out.write(content.data(), static_cast<std::streamsize>(content.size()));
    if (!out) {
        error = "failed to write output file: " + path.string();
        return false;
    }
    return true;
}

}  // namespace

bool EmitAotModule(const MachOImage& image,
                   const std::string& out_dir,
                   const EmitOptions& options,
                   EmitStats& stats,
                   std::string& error) {
    stats = EmitStats{};

    std::error_code ec;
    std::filesystem::create_directories(out_dir, ec);
    if (ec) {
        error = "failed to create output directory '" + out_dir + "': " + ec.message();
        return false;
    }

    const uint32_t fpscr_mode = options.fpscr_mode & kFpscrModeMask;
    AotCallbacks callbacks(image);

    A32::TranslationOptions trans_opts{
        A32::ArchVersion::v7,
        true,   // define_unpredictable_behaviour
        false,  // hook_hint_instructions
    };
    trans_opts.wide_vector_memory = false;
    trans_opts.memory_range_fusion = false;

    std::deque<uint32_t> queue;
    std::unordered_set<uint32_t> queued;
    auto enqueue = [&](uint32_t pc_and_thumb) {
        const bool thumb = (pc_and_thumb & 1u) != 0u;
        const uint32_t pc = pc_and_thumb & ~1u;
        if (!image.IsExecutableCode(pc, thumb)) {
            return;
        }
        if (queued.insert(pc_and_thumb).second) {
            queue.push_back(pc_and_thumb);
        }
    };

    for (uint32_t seed : image.seed_targets) {
        enqueue(seed);
    }

    std::vector<LoweredBlock> blocks;
    std::unordered_set<uint32_t> lifted_keys;
    std::vector<uint32_t> discovered;

    auto drain_queue = [&]() {
        while (!queue.empty() && blocks.size() < options.max_blocks) {
            const uint32_t key = queue.front();
            queue.pop_front();
            if (lifted_keys.count(key) != 0) {
                continue;
            }

            const bool thumb = (key & 1u) != 0u;
            const uint32_t pc = key & ~1u;
            if (!image.IsExecutableCode(pc, thumb)) {
                continue;
            }

            A32::PSR psr{};
            psr.T(thumb);
            psr.E(false);
            A32::FPSCR fpscr{fpscr_mode};
            A32::LocationDescriptor loc{pc, psr, fpscr};

            IR::Block ir_block = A32::Translate(loc, &callbacks, trans_opts);

            Optimization::PolyfillOptions polyfill_opts{};
            polyfill_opts.sha256 = true;
            polyfill_opts.vector_multiply_widen = false;
            Optimization::PolyfillPass(ir_block, polyfill_opts);

            Optimization::A32GetSetElimination(ir_block, Optimization::A32GetSetEliminationOptions{true, false, false});
            Optimization::DeadCodeElimination(ir_block);
            Optimization::ConstantPropagation(ir_block);
            Optimization::DeadCodeElimination(ir_block);
            Optimization::IdentityRemovalPass(ir_block);

            bool skip_block = false;
            for (const auto& inst : ir_block) {
                if (IsUnsupportedAotOpcode(inst.GetOpcode())) {
                    skip_block = true;
                    break;
                }
            }
            if (skip_block) {
                if (options.verbose) {
                    std::cout << "lc32-aot: skipping block 0x" << Hex8(key)
                              << " (unsupported VectorTable opcode; interpreter fallback)\n";
                }
                continue;
            }

            discovered.clear();
            LoweredBlock lb = LowerIRBlock(key, ir_block, fpscr_mode, options.exact_fp, image, discovered);
            stats.ir_insts_emitted += lb.ir_insts;
            stats.eval_fallback_insts += lb.eval_fallback_insts;

            lifted_keys.insert(key);
            blocks.push_back(std::move(lb));

            for (uint32_t target : discovered) {
                enqueue(target);
            }

            if (options.verbose && (blocks.size() % 1024u) == 0u) {
                std::cout << "lc32-aot: lifted " << blocks.size()
                          << " blocks (queue=" << queue.size() << ")\n";
            }
        }
    };

    // Pass 1: BFS from known roots (entry, LC_FUNCTION_STARTS, symtab, ObjC IMPs, mod_init_func, vtables).
    drain_queue();

    // Pass 2: ARM/Thumb prologue scanner (auto-enabled when LC_FUNCTION_STARTS is absent).
    const bool do_scan_prologues = options.scan_prologues_set
        ? options.scan_prologues
        : !image.has_function_starts;
    if (do_scan_prologues && blocks.size() < options.max_blocks) {
        std::vector<std::pair<uint32_t, uint32_t>> spans;
        spans.reserve(blocks.size());
        for (const auto& blk : blocks) {
            if (blk.end_pc > blk.start_pc) {
                spans.emplace_back(blk.start_pc, blk.end_pc);
            }
        }
        std::sort(spans.begin(), spans.end());
        std::vector<std::pair<uint32_t, uint32_t>> merged;
        for (const auto& sp : spans) {
            if (!merged.empty() && sp.first <= merged.back().second) {
                if (sp.second > merged.back().second) {
                    merged.back().second = sp.second;
                }
            } else {
                merged.push_back(sp);
            }
        }
        auto is_covered = [&](uint32_t addr) -> bool {
            auto it = std::upper_bound(
                merged.begin(), merged.end(), addr,
                [](uint32_t a, const std::pair<uint32_t, uint32_t>& sp) { return a < sp.first; });
            if (it == merged.begin()) {
                return false;
            }
            --it;
            return addr >= it->first && addr < it->second;
        };
        auto is_arm_prev_boundary = [](uint32_t w) -> bool {
            return w == 0xE12FFF1Eu                     // BX LR
                || (w & 0xFFFF8000u) == 0xE8BD8000u     // LDMIA SP!, {..., PC}
                || (w & 0xFFFFF000u) == 0xE49DF000u     // LDR PC, [SP], #imm
                || (w & 0xFF000000u) == 0xEA000000u     // B <imm>
                || (w & 0xFFF000F0u) == 0xE12FFF10u     // BX Rn
                || w == 0xE1A0F00Eu                     // MOV PC, LR
                || w == 0xE1A00000u                     // MOV R0, R0 (NOP)
                || w == 0xE320F000u                     // NOP
                || w == 0x00000000u;                    // padding
        };
        auto is_thumb_prev_boundary = [](uint16_t h) -> bool {
            return h == 0x4770u                         // BX LR
                || (h & 0xFF00u) == 0xBD00u             // POP {..., PC}
                || h == 0xBF00u                         // NOP
                || h == 0x46C0u                         // MOV R8, R8 (NOP)
                || h == 0x0000u;                        // padding
        };

        std::vector<uint32_t> prologue_seeds;
        for (const auto& sect : image.sections) {
            if (sect.segname != "__TEXT" || sect.sectname != "__text" || sect.size < 4u) {
                continue;
            }
            const uint32_t end = sect.addr + sect.size;
            for (uint32_t pc = sect.addr; pc + 2u <= end; pc += 2u) {
                if (is_covered(pc)) {
                    continue;
                }
                if ((pc & 3u) == 0u && pc + 4u <= end) {
                    const auto w_opt = image.ReadU32(pc);
                    if (w_opt && (((*w_opt & 0xFFFFF000u) == 0xE92D4000u) || *w_opt == 0xE52DE004u)) {
                        bool ok = (pc == sect.addr);
                        if (!ok) {
                            const auto prev = image.ReadU32(pc - 4u);
                            ok = prev && is_arm_prev_boundary(*prev);
                        }
                        if (ok) {
                            prologue_seeds.push_back(pc);
                            continue;
                        }
                    }
                }
                const auto h0_opt = image.ReadU16(pc);
                if (!h0_opt) {
                    continue;
                }
                const uint16_t h0 = *h0_opt;
                if ((h0 & 0xFF00u) == 0xB500u) {
                    bool ok = (pc == sect.addr);
                    if (!ok) {
                        const auto prev = image.ReadU16(pc - 2u);
                        ok = prev && is_thumb_prev_boundary(*prev);
                    }
                    if (ok) {
                        prologue_seeds.push_back(pc | 1u);
                    }
                } else if (h0 == 0xE92Du && pc + 4u <= end) {
                    const auto h1_opt = image.ReadU16(pc + 2u);
                    if (h1_opt && (*h1_opt & 0x4000u) != 0u) {
                        prologue_seeds.push_back(pc | 1u);
                    }
                }
            }
        }
        stats.prologue_seeds_found = static_cast<uint32_t>(prologue_seeds.size());
        if (options.verbose) {
            std::cout << "lc32-aot: prologue scan found " << prologue_seeds.size()
                      << " candidate roots (lifted so far=" << blocks.size() << ")\n";
        }
        for (uint32_t key : prologue_seeds) {
            enqueue(key);
        }
        drain_queue();
    }

    std::sort(blocks.begin(), blocks.end(),
              [](const LoweredBlock& a, const LoweredBlock& b) {
                  return a.pc_and_thumb < b.pc_and_thumb;
              });

    const std::filesystem::path dir_path{out_dir};

    // Emit shared hidden-visibility declarations header
    {
        std::ostringstream decls;
        decls << "// Generated by lc32-aot. Do not edit.\n"
              << "#pragma once\n"
              << "#include \"LC32AotABI.h\"\n"
              << "#define LC32_AOT_HIDDEN __attribute__((visibility(\"hidden\")))\n\n"
              << "extern \"C\" {\n";
        for (const auto& blk : blocks) {
            decls << "LC32_AOT_HIDDEN void* " << BlockFnName(blk.pc_and_thumb)
                  << "(LC32AotContext* ctx);\n";
        }
        decls << "}\n";
        if (!WriteTextFile(dir_path / "aot_decls.h", decls.str(), error)) {
            return false;
        }
    }

    // Emit sharded block implementations
    const uint32_t shard_count = std::max<uint32_t>(1u, options.shards);
    std::vector<std::ostringstream> shard_streams(shard_count);
    for (uint32_t s = 0; s < shard_count; ++s) {
        shard_streams[s] << "// Generated by lc32-aot. Do not edit.\n"
                         << "#include \"aot_decls.h\"\n\n"
                         << "extern \"C\" {\n\n";
    }

    for (size_t i = 0; i < blocks.size(); ++i) {
        const size_t s = i % shard_count;
        shard_streams[s] << PatchChainTokens(blocks[i].code, lifted_keys, fpscr_mode) << "\n";
    }

    for (uint32_t s = 0; s < shard_count; ++s) {
        shard_streams[s] << "}  // extern \"C\"\n";
        std::ostringstream fname;
        fname << "aot_shard_" << std::setw(3) << std::setfill('0') << s << ".cpp";
        if (!WriteTextFile(dir_path / fname.str(), shard_streams[s].str(), error)) {
            return false;
        }
    }

    // Emit sorted dispatch table and exported header entry point
    {
        std::ostringstream tbl;
        tbl << "// Generated by lc32-aot. Do not edit.\n"
            << "#include \"aot_decls.h\"\n\n";
        if (!blocks.empty()) {
            tbl << "static const LC32AotBlockEntry kLC32AotBlocks[] = {\n";
            for (const auto& blk : blocks) {
                tbl << "    { 0x" << Hex8(blk.pc_and_thumb) << "u, 0u, &"
                    << BlockFnName(blk.pc_and_thumb) << " },\n";
            }
            tbl << "};\n\n";
        }
        tbl << "static const LC32AotModuleHeader kLC32AotHeader = {\n"
            << "    LC32_AOT_MAGIC,\n"
            << "    LC32_AOT_ABI_VERSION,\n"
            << "    { ";
        for (size_t i = 0; i < image.sha256.size(); ++i) {
            if (i > 0) tbl << ", ";
            tbl << "0x" << std::hex << std::setw(2) << std::setfill('0')
                << static_cast<unsigned>(image.sha256[i]) << "u" << std::dec;
        }
        tbl << " },\n"
            << "    0x" << Hex8(image.expected_base) << "u,\n"
            << "    0x" << Hex8(fpscr_mode) << "u,\n"
            << "    " << (image.is_pie ? "1u" : "0u") << ",\n"
            << "    " << blocks.size() << "u,\n"
            << "    " << (blocks.empty() ? "nullptr" : "kLC32AotBlocks") << ",\n"
            << "};\n\n"
            << "extern \"C\" __attribute__((visibility(\"default\")))\n"
            << "const LC32AotModuleHeader* LC32AotGetModuleHeader(void) {\n"
            << "    return &kLC32AotHeader;\n"
            << "}\n";
        if (!WriteTextFile(dir_path / "aot_table.cpp", tbl.str(), error)) {
            return false;
        }
    }

    stats.blocks_emitted = static_cast<uint32_t>(blocks.size());
    stats.shards_written = shard_count;
    return true;
}

}  // namespace lc32::aot
