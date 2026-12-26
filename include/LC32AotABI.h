/* SPDX-License-Identifier: 0BSD */
#ifndef LC32_AOT_ABI_H
#define LC32_AOT_ABI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#define LC32_AOT_MAGIC 0x5441434Cu /* 'LCAT' */
#define LC32_AOT_ABI_VERSION 1u

#define LC32_AOT_PAGE_BITS 12u
#define LC32_AOT_PAGE_SIZE (1u << LC32_AOT_PAGE_BITS)
#define LC32_AOT_PAGE_MASK (LC32_AOT_PAGE_SIZE - 1u)

#define LC32_AOT_FLAG_N (1u << 31)
#define LC32_AOT_FLAG_Z (1u << 30)
#define LC32_AOT_FLAG_C (1u << 29)
#define LC32_AOT_FLAG_V (1u << 28)
#define LC32_AOT_FLAG_Q (1u << 27)
#define LC32_AOT_FPSCR_MODE_MASK 0x07F70000u
#define LC32_AOT_DEFAULT_PIE_BASE 0x11000000u

#define LC32_AOT_COPROC_SEND_ONE_WORD   0u
#define LC32_AOT_COPROC_SEND_TWO_WORDS  1u
#define LC32_AOT_COPROC_GET_ONE_WORD    2u
#define LC32_AOT_COPROC_GET_TWO_WORDS   3u
#define LC32_AOT_COPROC_INTERNAL_OP     4u
#define LC32_AOT_COPROC_LOAD_WORDS      5u
#define LC32_AOT_COPROC_STORE_WORDS     6u

struct LC32AotContext;
typedef void* (*LC32AotBlockFn)(struct LC32AotContext* ctx);

#ifdef __cplusplus
typedef enum LC32AotExitReason : uint32_t {
#else
typedef enum LC32AotExitReason {
#endif
    LC32AotExitFallbackToInterpreter = 0,
    LC32AotExitHaltRequested = 1,
    LC32AotExitTicksExhausted = 2,
    LC32AotExitStepComplete = 3,
} LC32AotExitReason;

typedef struct LC32AotBlockEntry {
    uint32_t pc_and_thumb; /* absolute expected PC | (thumb ? 1u : 0u) */
    uint32_t flags;        /* reserved (0) */
    LC32AotBlockFn fn;
} LC32AotBlockEntry;

typedef struct LC32AotModuleHeader {
    uint32_t magic;                /* LC32_AOT_MAGIC */
    uint32_t abi_version;          /* LC32_AOT_ABI_VERSION */
    uint8_t binary_sha256[32];     /* SHA-256 of the selected ARM32 Mach-O slice */
    uint32_t expected_base;        /* 0x11000000 for MH_PIE, first mapped vmaddr for non-PIE */
    uint32_t expected_fpscr_mode;  /* upper_location_descriptor & 0x07F70000u */
    uint32_t is_pie;               /* 1 if MH_PIE, 0 otherwise */
    uint32_t block_count;          /* number of entries in blocks[] (sorted ascending by pc_and_thumb) */
    const LC32AotBlockEntry* blocks;
} LC32AotModuleHeader;

typedef struct LC32AotRuntimeOps {
    uint8_t  (*read8)(void* host, uint32_t addr);
    uint16_t (*read16)(void* host, uint32_t addr);
    uint32_t (*read32)(void* host, uint32_t addr);
    uint64_t (*read64)(void* host, uint32_t addr);
    void     (*write8)(void* host, uint32_t addr, uint8_t val);
    void     (*write16)(void* host, uint32_t addr, uint16_t val);
    void     (*write32)(void* host, uint32_t addr, uint32_t val);
    void     (*write64)(void* host, uint32_t addr, uint64_t val);
    uint8_t  (*excl_read8)(void* host, uint32_t addr);
    uint16_t (*excl_read16)(void* host, uint32_t addr);
    uint32_t (*excl_read32)(void* host, uint32_t addr);
    uint64_t (*excl_read64)(void* host, uint32_t addr);
    uint32_t (*excl_write8)(void* host, uint32_t addr, uint8_t val);
    uint32_t (*excl_write16)(void* host, uint32_t addr, uint16_t val);
    uint32_t (*excl_write32)(void* host, uint32_t addr, uint32_t val);
    uint32_t (*excl_write64)(void* host, uint32_t addr, uint64_t val);
    void     (*clear_exclusive)(void* host);
    void     (*call_svc)(void* host, uint32_t swi);
    void     (*exception_raised)(void* host, uint32_t pc, uint64_t exc);
    void     (*isb)(void* host);
    uint32_t (*cpsr_get)(void* host);
    void     (*cpsr_set)(void* host, uint32_t cpsr);
    uint32_t (*fpscr_get)(void* host);
    void     (*fpscr_set)(void* host, uint32_t fpscr);
    void     (*eval_ir_op)(void* host, uint16_t opcode, const uint64_t* args_lo, const uint64_t* args_hi,
                           uint64_t* out_lo, uint64_t* out_hi, uint32_t* out_nzcv);
    uint64_t (*coproc_op)(void* host, uint32_t kind, uint64_t coproc_info, uint32_t arg0, uint32_t arg1);
    LC32AotBlockFn (*lookup_block)(void* host, uint32_t pc_and_thumb);
} LC32AotRuntimeOps;

typedef struct LC32AotContext {
    uint32_t* regs;                   /* points to A32JitState::regs[0] (16 u32s) */
    uint32_t* ext_regs;               /* points to A32JitState::ext_regs[0] (64 u32s) */
    uint32_t* cpsr_nzcv;              /* points to A32JitState::cpsr_nzcv */
    uint32_t* cpsr_q;                 /* points to A32JitState::cpsr_q */
    uint32_t* cpsr_ge;                /* points to A32JitState::cpsr_ge */
    uint32_t* upper_loc;              /* points to A32JitState::upper_location_descriptor */
    uint32_t* fpsr;                   /* points to A32JitState::fpsr */
    uint32_t* fpsr_nzcv;              /* points to A32JitState::fpsr_nzcv */
    uint32_t* cp15_uro_ptr;           /* A32JitState::cp15_uro_ptr (may be NULL) */
    uint32_t* cp15_uprw_ptr;          /* A32JitState::cp15_uprw_ptr (may be NULL) */
    uint8_t* const* page_table;       /* UserConfig::page_table->data() (may be NULL) */
    uint8_t* const* write_page_table; /* UserConfig::write_page_table->data() (may be NULL) */
    uintptr_t page_table_ptr_mask;    /* ~((1 << page_table_pointer_mask_bits) - 1) */
    uint32_t absolute_offset_pt;      /* 1 if absolute_offset_page_table */
    uint32_t check_halt_on_mem;       /* 1 if check_halt_on_memory_access */
    volatile uint32_t* halt_reason;   /* points to Jit::Impl::halt_reason */
    int64_t ticks_remaining;          /* decremented per AOT block */
    uint64_t ticks_executed;          /* accumulated ticks for AddTicks() */
    uint32_t exit_reason;             /* LC32AotExitReason */
    uint32_t check_bit;               /* IR CheckBit scratch */
    void* host;                       /* opaque A32IRInterpreter* */
    const LC32AotRuntimeOps* ops;     /* runtime helper table */
} LC32AotContext;

typedef const LC32AotModuleHeader* (*LC32AotGetModuleHeaderFn)(void);

#if defined(__SIZEOF_POINTER__) && __SIZEOF_POINTER__ == 8
#ifdef __cplusplus
static_assert(sizeof(LC32AotExitReason) == 4, "LC32AotExitReason size mismatch");
static_assert(sizeof(LC32AotBlockEntry) == 16, "LC32AotBlockEntry size mismatch");
static_assert(sizeof(LC32AotModuleHeader) == 64, "LC32AotModuleHeader size mismatch");
static_assert(sizeof(LC32AotRuntimeOps) == 216, "LC32AotRuntimeOps size mismatch");
static_assert(sizeof(LC32AotContext) == 160, "LC32AotContext size mismatch");
#else
_Static_assert(sizeof(LC32AotExitReason) == 4, "LC32AotExitReason size mismatch");
_Static_assert(sizeof(LC32AotBlockEntry) == 16, "LC32AotBlockEntry size mismatch");
_Static_assert(sizeof(LC32AotModuleHeader) == 64, "LC32AotModuleHeader size mismatch");
_Static_assert(sizeof(LC32AotRuntimeOps) == 216, "LC32AotRuntimeOps size mismatch");
_Static_assert(sizeof(LC32AotContext) == 160, "LC32AotContext size mismatch");
#endif
#endif

/* --- Inline runtime helpers used by emitted AOT C++ shards --- */

static inline uint32_t LC32AotCheckHalt(const LC32AotContext* ctx) {
    if (!ctx->halt_reason) {
        return 0u;
    }
#if defined(__clang__) || defined(__GNUC__)
    return __atomic_load_n(ctx->halt_reason, __ATOMIC_RELAXED) != 0u ? 1u : 0u;
#else
    return (*ctx->halt_reason) != 0u ? 1u : 0u;
#endif
}

static inline uint8_t* LC32AotLookupPage(const LC32AotContext* ctx,
                                         uint8_t* const* table,
                                         uint32_t addr,
                                         uint32_t access_size) {
    uintptr_t entry;
    if (!table) {
        return NULL;
    }
    if (access_size > 1u && (addr & LC32_AOT_PAGE_MASK) > (LC32_AOT_PAGE_SIZE - access_size)) {
        return NULL;
    }
    entry = ((uintptr_t)table[addr >> LC32_AOT_PAGE_BITS]) & ctx->page_table_ptr_mask;
    if (entry == 0u) {
        return NULL;
    }
    if (ctx->absolute_offset_pt) {
        return (uint8_t*)(entry + (uintptr_t)addr);
    }
    return (uint8_t*)(entry + (uintptr_t)(addr & LC32_AOT_PAGE_MASK));
}

static inline uint8_t LC32AotRead8(LC32AotContext* ctx, uint32_t addr) {
    uint8_t* p = LC32AotLookupPage(ctx, ctx->page_table, addr, 1u);
    if (p) {
        return *p;
    }
    return ctx->ops->read8(ctx->host, addr);
}

static inline uint16_t LC32AotRead16(LC32AotContext* ctx, uint32_t addr) {
    uint8_t* p = LC32AotLookupPage(ctx, ctx->page_table, addr, 2u);
    if (p) {
        uint16_t v;
        memcpy(&v, p, sizeof(v));
        return v;
    }
    return ctx->ops->read16(ctx->host, addr);
}

static inline uint32_t LC32AotRead32(LC32AotContext* ctx, uint32_t addr) {
    uint8_t* p = LC32AotLookupPage(ctx, ctx->page_table, addr, 4u);
    if (p) {
        uint32_t v;
        memcpy(&v, p, sizeof(v));
        return v;
    }
    return ctx->ops->read32(ctx->host, addr);
}

static inline uint64_t LC32AotRead64(LC32AotContext* ctx, uint32_t addr) {
    uint8_t* p = LC32AotLookupPage(ctx, ctx->page_table, addr, 8u);
    if (p) {
        uint64_t v;
        memcpy(&v, p, sizeof(v));
        return v;
    }
    return ctx->ops->read64(ctx->host, addr);
}

static inline void LC32AotWrite8(LC32AotContext* ctx, uint32_t addr, uint8_t val) {
    uint8_t* const* table = ctx->write_page_table ? ctx->write_page_table : ctx->page_table;
    uint8_t* p = LC32AotLookupPage(ctx, table, addr, 1u);
    if (p) {
        *p = val;
        return;
    }
    ctx->ops->write8(ctx->host, addr, val);
}

static inline void LC32AotWrite16(LC32AotContext* ctx, uint32_t addr, uint16_t val) {
    uint8_t* const* table = ctx->write_page_table ? ctx->write_page_table : ctx->page_table;
    uint8_t* p = LC32AotLookupPage(ctx, table, addr, 2u);
    if (p) {
        memcpy(p, &val, sizeof(val));
        return;
    }
    ctx->ops->write16(ctx->host, addr, val);
}

static inline void LC32AotWrite32(LC32AotContext* ctx, uint32_t addr, uint32_t val) {
    uint8_t* const* table = ctx->write_page_table ? ctx->write_page_table : ctx->page_table;
    uint8_t* p = LC32AotLookupPage(ctx, table, addr, 4u);
    if (p) {
        memcpy(p, &val, sizeof(val));
        return;
    }
    ctx->ops->write32(ctx->host, addr, val);
}

static inline void LC32AotWrite64(LC32AotContext* ctx, uint32_t addr, uint64_t val) {
    uint8_t* const* table = ctx->write_page_table ? ctx->write_page_table : ctx->page_table;
    uint8_t* p = LC32AotLookupPage(ctx, table, addr, 8u);
    if (p) {
        memcpy(p, &val, sizeof(val));
        return;
    }
    ctx->ops->write64(ctx->host, addr, val);
}

/* --- Condition codes and CPSR/GE flag helpers --- */

static inline bool LC32AotEvalCond(uint32_t nzcv, uint32_t cond) {
    const bool n = (nzcv & LC32_AOT_FLAG_N) != 0u;
    const bool z = (nzcv & LC32_AOT_FLAG_Z) != 0u;
    const bool c = (nzcv & LC32_AOT_FLAG_C) != 0u;
    const bool v = (nzcv & LC32_AOT_FLAG_V) != 0u;
    switch (cond & 0xFu) {
    case 0:  return z;               /* EQ */
    case 1:  return !z;              /* NE */
    case 2:  return c;               /* CS / HS */
    case 3:  return !c;              /* CC / LO */
    case 4:  return n;               /* MI */
    case 5:  return !n;              /* PL */
    case 6:  return v;               /* VS */
    case 7:  return !v;              /* VC */
    case 8:  return c && !z;         /* HI */
    case 9:  return !c || z;         /* LS */
    case 10: return n == v;          /* GE */
    case 11: return n != v;          /* LT */
    case 12: return !z && (n == v);  /* GT */
    case 13: return z || (n != v);   /* LE */
    case 14:                         /* AL */
    case 15:                         /* NV */
    default: return true;
    }
}

static inline uint32_t LC32AotComputeNZ32(uint32_t v) {
    return (v & LC32_AOT_FLAG_N) | (v == 0u ? LC32_AOT_FLAG_Z : 0u);
}

static inline uint32_t LC32AotComputeNZ64(uint64_t v) {
    return ((uint32_t)(v >> 32) & LC32_AOT_FLAG_N) | (v == 0u ? LC32_AOT_FLAG_Z : 0u);
}

static inline uint32_t LC32AotPackNZCV(bool n, bool z, bool c, bool v) {
    return (n ? LC32_AOT_FLAG_N : 0u)
         | (z ? LC32_AOT_FLAG_Z : 0u)
         | (c ? LC32_AOT_FLAG_C : 0u)
         | (v ? LC32_AOT_FLAG_V : 0u);
}

static inline void LC32AotSetCpsrNZCV(LC32AotContext* ctx, uint32_t nzcv) {
    *ctx->cpsr_nzcv = nzcv & 0xF0000000u;
}

static inline void LC32AotSetCpsrNZCVQ(LC32AotContext* ctx, uint32_t nzcvq) {
    *ctx->cpsr_nzcv = nzcvq & 0xF0000000u;
    *ctx->cpsr_q = nzcvq & LC32_AOT_FLAG_Q;
}

static inline void LC32AotSetCpsrNZ(LC32AotContext* ctx, uint32_t nz) {
    *ctx->cpsr_nzcv = (*ctx->cpsr_nzcv & 0x30000000u) | (nz & 0xC0000000u);
}

static inline void LC32AotSetCpsrNZC(LC32AotContext* ctx, uint32_t nz, uint32_t c) {
    *ctx->cpsr_nzcv = (*ctx->cpsr_nzcv & 0x10000000u)
                    | (nz & 0xC0000000u)
                    | ((c & 1u) ? LC32_AOT_FLAG_C : 0u);
}

static inline uint32_t LC32AotExpandGE(uint32_t compressed) {
    uint32_t ge = 0u;
    ge |= (compressed & (1u << 19)) ? 0xFF000000u : 0u;
    ge |= (compressed & (1u << 18)) ? 0x00FF0000u : 0u;
    ge |= (compressed & (1u << 17)) ? 0x0000FF00u : 0u;
    ge |= (compressed & (1u << 16)) ? 0x000000FFu : 0u;
    return ge;
}

static inline void LC32AotSetGECompressed(LC32AotContext* ctx, uint32_t compressed) {
    *ctx->cpsr_ge = LC32AotExpandGE(compressed);
}

/* --- Bit manipulation and shift helpers --- */

static inline uint32_t LC32AotCountLeadingZeros32(uint32_t v) {
    if (v == 0u) {
        return 32u;
    }
#if defined(__clang__) || defined(__GNUC__)
    return (uint32_t)__builtin_clz(v);
#else
    uint32_t n = 0u;
    if ((v & 0xFFFF0000u) == 0u) { n += 16u; v <<= 16; }
    if ((v & 0xFF000000u) == 0u) { n += 8u;  v <<= 8;  }
    if ((v & 0xF0000000u) == 0u) { n += 4u;  v <<= 4;  }
    if ((v & 0xC0000000u) == 0u) { n += 2u;  v <<= 2;  }
    if ((v & 0x80000000u) == 0u) { n += 1u; }
    return n;
#endif
}

static inline uint64_t LC32AotCountLeadingZeros64(uint64_t v) {
    if (v == 0u) {
        return 64u;
    }
#if defined(__clang__) || defined(__GNUC__)
    return (uint64_t)__builtin_clzll(v);
#else
    uint32_t hi = (uint32_t)(v >> 32);
    return hi != 0u ? (uint64_t)LC32AotCountLeadingZeros32(hi)
                    : (uint64_t)(32u + LC32AotCountLeadingZeros32((uint32_t)v));
#endif
}

static inline uint16_t LC32AotByteReverse16(uint16_t v) {
#if defined(__clang__) || defined(__GNUC__)
    return __builtin_bswap16(v);
#else
    return (uint16_t)((v >> 8) | (v << 8));
#endif
}

static inline uint32_t LC32AotByteReverse32(uint32_t v) {
#if defined(__clang__) || defined(__GNUC__)
    return __builtin_bswap32(v);
#else
    return ((v & 0x000000FFu) << 24)
         | ((v & 0x0000FF00u) << 8)
         | ((v & 0x00FF0000u) >> 8)
         | ((v & 0xFF000000u) >> 24);
#endif
}

static inline uint64_t LC32AotByteReverse64(uint64_t v) {
#if defined(__clang__) || defined(__GNUC__)
    return __builtin_bswap64(v);
#else
    return ((uint64_t)LC32AotByteReverse32((uint32_t)v) << 32)
         | (uint64_t)LC32AotByteReverse32((uint32_t)(v >> 32));
#endif
}

static inline uint32_t LC32AotBitReverse32(uint32_t v) {
    v = ((v >> 1) & 0x55555555u) | ((v & 0x55555555u) << 1);
    v = ((v >> 2) & 0x33333333u) | ((v & 0x33333333u) << 2);
    v = ((v >> 4) & 0x0F0F0F0Fu) | ((v & 0x0F0F0F0Fu) << 4);
    v = ((v >> 8) & 0x00FF00FFu) | ((v & 0x00FF00FFu) << 8);
    return (v >> 16) | (v << 16);
}

static inline uint32_t LC32AotRor32(uint32_t v, uint32_t r) {
    r &= 31u;
    return r == 0u ? v : ((v >> r) | (v << (32u - r)));
}

static inline uint64_t LC32AotRor64(uint64_t v, uint32_t r) {
    r &= 63u;
    return r == 0u ? v : ((v >> r) | (v << (64u - r)));
}

static inline uint32_t LC32AotEvalLSL32(uint32_t v, uint8_t sh, uint32_t cin, uint32_t* cout) {
    if (sh == 0u) {
        *cout = cin & 1u;
        return v;
    }
    if (sh < 32u) {
        *cout = (v >> (32u - sh)) & 1u;
        return v << sh;
    }
    if (sh == 32u) {
        *cout = v & 1u;
        return 0u;
    }
    *cout = 0u;
    return 0u;
}

static inline uint32_t LC32AotEvalLSR32(uint32_t v, uint8_t sh, uint32_t cin, uint32_t* cout) {
    if (sh == 0u) {
        *cout = cin & 1u;
        return v;
    }
    if (sh < 32u) {
        *cout = (v >> (sh - 1u)) & 1u;
        return v >> sh;
    }
    if (sh == 32u) {
        *cout = v >> 31;
        return 0u;
    }
    *cout = 0u;
    return 0u;
}

static inline uint32_t LC32AotEvalASR32(uint32_t v, uint8_t sh, uint32_t cin, uint32_t* cout) {
    if (sh == 0u) {
        *cout = cin & 1u;
        return v;
    }
    if (sh < 32u) {
        *cout = (v >> (sh - 1u)) & 1u;
        return (uint32_t)(((int32_t)v) >> sh);
    }
    *cout = v >> 31;
    return (v & 0x80000000u) ? 0xFFFFFFFFu : 0u;
}

static inline uint32_t LC32AotEvalROR32(uint32_t v, uint8_t sh, uint32_t cin, uint32_t* cout) {
    if (sh == 0u) {
        *cout = cin & 1u;
        return v;
    }
    uint32_t res = LC32AotRor32(v, sh);
    *cout = res >> 31;
    return res;
}

static inline uint32_t LC32AotEvalRRX32(uint32_t v, uint32_t cin, uint32_t* cout) {
    *cout = v & 1u;
    return (v >> 1) | ((cin & 1u) << 31);
}

/* --- Arithmetic with flags --- */

static inline uint32_t LC32AotAdd32(uint32_t x, uint32_t y, uint32_t cin,
                                    uint32_t* cout, uint32_t* vout, uint32_t* nzcv) {
    const uint64_t sum = (uint64_t)x + (uint64_t)y + (uint64_t)(cin & 1u);
    const uint32_t res = (uint32_t)sum;
    const bool c = (sum >> 32) != 0u;
    const bool v = (((~(x ^ y)) & (x ^ res)) >> 31) != 0u;
    if (cout) *cout = c ? 1u : 0u;
    if (vout) *vout = v ? 1u : 0u;
    if (nzcv) *nzcv = LC32AotPackNZCV((res & LC32_AOT_FLAG_N) != 0u, res == 0u, c, v);
    return res;
}

static inline uint32_t LC32AotSub32(uint32_t x, uint32_t y, uint32_t cin,
                                    uint32_t* cout, uint32_t* vout, uint32_t* nzcv) {
    return LC32AotAdd32(x, ~y, cin, cout, vout, nzcv);
}

static inline uint64_t LC32AotAdd64(uint64_t x, uint64_t y, uint32_t cin,
                                    uint32_t* cout, uint32_t* vout, uint32_t* nzcv) {
    const uint64_t sum1 = x + y;
    const bool c1 = sum1 < x;
    const uint64_t res = sum1 + (uint64_t)(cin & 1u);
    const bool c2 = res < sum1;
    const bool c = c1 || c2;
    const bool v = (((~(x ^ y)) & (x ^ res)) >> 63) != 0u;
    if (cout) *cout = c ? 1u : 0u;
    if (vout) *vout = v ? 1u : 0u;
    if (nzcv) *nzcv = LC32AotPackNZCV((res >> 63) != 0u, res == 0u, c, v);
    return res;
}

static inline uint64_t LC32AotSub64(uint64_t x, uint64_t y, uint32_t cin,
                                    uint32_t* cout, uint32_t* vout, uint32_t* nzcv) {
    return LC32AotAdd64(x, ~y, cin, cout, vout, nzcv);
}

static inline uint64_t LC32AotMulHighU64(uint64_t a, uint64_t b) {
#if defined(__SIZEOF_INT128__)
    return (uint64_t)((((unsigned __int128)a) * ((unsigned __int128)b)) >> 64);
#else
    const uint64_t a_lo = (uint32_t)a, a_hi = a >> 32;
    const uint64_t b_lo = (uint32_t)b, b_hi = b >> 32;
    const uint64_t p0 = a_lo * b_lo;
    const uint64_t p1 = a_lo * b_hi;
    const uint64_t p2 = a_hi * b_lo;
    const uint64_t p3 = a_hi * b_hi;
    const uint64_t mid = (p0 >> 32) + (uint32_t)p1 + (uint32_t)p2;
    return p3 + (p1 >> 32) + (p2 >> 32) + (mid >> 32);
#endif
}

static inline uint64_t LC32AotMulHighS64(int64_t a, int64_t b) {
#if defined(__SIZEOF_INT128__)
    return (uint64_t)((((__int128)a) * ((__int128)b)) >> 64);
#else
    uint64_t hi = LC32AotMulHighU64((uint64_t)a, (uint64_t)b);
    if (a < 0) hi -= (uint64_t)b;
    if (b < 0) hi -= (uint64_t)a;
    return hi;
#endif
}

/* --- Saturating arithmetic helpers --- */

static inline void LC32AotSetFpsrQC(LC32AotContext* ctx) {
    if (ctx->fpsr) {
        *ctx->fpsr |= LC32_AOT_FLAG_Q;
    }
}

static inline uint32_t LC32AotSatAddS32Flag(uint32_t x, uint32_t y, uint32_t* vout) {
    const uint32_t sum = x + y;
    const bool ovf = (((~(x ^ y)) & (x ^ sum)) >> 31) != 0u;
    if (vout) *vout = ovf ? 1u : 0u;
    return ovf ? ((x & 0x80000000u) ? 0x80000000u : 0x7FFFFFFFu) : sum;
}

static inline uint32_t LC32AotSatSubS32Flag(uint32_t x, uint32_t y, uint32_t* vout) {
    const uint32_t diff = x - y;
    const bool ovf = (((x ^ y) & (x ^ diff)) >> 31) != 0u;
    if (vout) *vout = ovf ? 1u : 0u;
    return ovf ? ((x & 0x80000000u) ? 0x80000000u : 0x7FFFFFFFu) : diff;
}

static inline uint32_t LC32AotSignedSat(int32_t x, uint8_t n, uint32_t* vout) {
    if (n >= 32u) {
        if (vout) *vout = 0u;
        return (uint32_t)x;
    }
    const int32_t hi = (int32_t)((1u << (n - 1u)) - 1u);
    const int32_t lo = (int32_t)(~0u << (n - 1u));
    if (x > hi) {
        if (vout) *vout = 1u;
        return (uint32_t)hi;
    }
    if (x < lo) {
        if (vout) *vout = 1u;
        return (uint32_t)lo;
    }
    if (vout) *vout = 0u;
    return (uint32_t)x;
}

static inline uint32_t LC32AotUnsignedSat(int32_t x, uint8_t n, uint32_t* vout) {
    const uint32_t hi = n >= 32u ? 0xFFFFFFFFu : ((1u << n) - 1u);
    if (x < 0) {
        if (vout) *vout = 1u;
        return 0u;
    }
    if ((uint32_t)x > hi) {
        if (vout) *vout = 1u;
        return hi;
    }
    if (vout) *vout = 0u;
    return (uint32_t)x;
}

#define LC32_AOT_DEF_SAT_OPS(suffix, UT, ST, SIGN_MASK, SMIN, SMAX, UMAX)                \
    static inline UT LC32AotSatAddS##suffix(LC32AotContext* ctx, UT a, UT b) {           \
        const UT sum = (UT)(a + b);                                                      \
        if (((~(a ^ b)) & (a ^ sum) & (SIGN_MASK)) != 0u) {                              \
            LC32AotSetFpsrQC(ctx);                                                       \
            return (a & (SIGN_MASK)) ? (UT)(SMIN) : (UT)(SMAX);                          \
        }                                                                                \
        return sum;                                                                      \
    }                                                                                    \
    static inline UT LC32AotSatSubS##suffix(LC32AotContext* ctx, UT a, UT b) {           \
        const UT diff = (UT)(a - b);                                                     \
        if (((a ^ b) & (a ^ diff) & (SIGN_MASK)) != 0u) {                                \
            LC32AotSetFpsrQC(ctx);                                                       \
            return (a & (SIGN_MASK)) ? (UT)(SMIN) : (UT)(SMAX);                          \
        }                                                                                \
        return diff;                                                                     \
    }                                                                                    \
    static inline UT LC32AotSatAddU##suffix(LC32AotContext* ctx, UT a, UT b) {           \
        const UT sum = (UT)(a + b);                                                      \
        if (sum < a) {                                                                   \
            LC32AotSetFpsrQC(ctx);                                                       \
            return (UMAX);                                                               \
        }                                                                                \
        return sum;                                                                      \
    }                                                                                    \
    static inline UT LC32AotSatSubU##suffix(LC32AotContext* ctx, UT a, UT b) {           \
        if (a < b) {                                                                     \
            LC32AotSetFpsrQC(ctx);                                                       \
            return 0u;                                                                   \
        }                                                                                \
        return (UT)(a - b);                                                              \
    }

LC32_AOT_DEF_SAT_OPS(8,  uint8_t,  int8_t,  0x80u,                 INT8_MIN,  INT8_MAX,  UINT8_MAX)
LC32_AOT_DEF_SAT_OPS(16, uint16_t, int16_t, 0x8000u,               INT16_MIN, INT16_MAX, UINT16_MAX)
LC32_AOT_DEF_SAT_OPS(32, uint32_t, int32_t, 0x80000000u,           INT32_MIN, INT32_MAX, UINT32_MAX)
LC32_AOT_DEF_SAT_OPS(64, uint64_t, int64_t, 0x8000000000000000ULL, INT64_MIN, INT64_MAX, UINT64_MAX)
#undef LC32_AOT_DEF_SAT_OPS

static inline uint32_t LC32AotSignedSatDoublingMulHigh16(LC32AotContext* ctx, uint16_t a, uint16_t b) {
    const int32_t x = (int16_t)a;
    const int32_t y = (int16_t)b;
    if (x == -32768 && y == -32768) {
        LC32AotSetFpsrQC(ctx);
        return 0x7FFFu;
    }
    return (uint16_t)((x * y * 2) >> 16);
}

static inline uint32_t LC32AotSignedSatDoublingMulHigh32(LC32AotContext* ctx, uint32_t a, uint32_t b) {
    const int64_t x = (int32_t)a;
    const int64_t y = (int32_t)b;
    if (x == INT32_MIN && y == INT32_MIN) {
        LC32AotSetFpsrQC(ctx);
        return 0x7FFFFFFFu;
    }
    return (uint32_t)((x * y * 2) >> 32);
}

/* --- Packed SIMD-in-GPR helpers --- */

static inline uint32_t LC32AotPackedAddU8(uint32_t x, uint32_t y, uint32_t* ge_out) {
    uint32_t res = 0u, ge = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        const uint32_t sum = ((x >> (i * 8u)) & 0xFFu) + ((y >> (i * 8u)) & 0xFFu);
        res |= (sum & 0xFFu) << (i * 8u);
        if (sum >= 0x100u) ge |= 0xFFu << (i * 8u);
    }
    if (ge_out) *ge_out = ge;
    return res;
}

static inline uint32_t LC32AotPackedAddS8(uint32_t x, uint32_t y, uint32_t* ge_out) {
    uint32_t res = 0u, ge = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        const int32_t sum = (int8_t)(x >> (i * 8u)) + (int8_t)(y >> (i * 8u));
        res |= ((uint32_t)sum & 0xFFu) << (i * 8u);
        if (sum >= 0) ge |= 0xFFu << (i * 8u);
    }
    if (ge_out) *ge_out = ge;
    return res;
}

static inline uint32_t LC32AotPackedSubU8(uint32_t x, uint32_t y, uint32_t* ge_out) {
    uint32_t res = 0u, ge = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        const int32_t diff = (int32_t)((x >> (i * 8u)) & 0xFFu) - (int32_t)((y >> (i * 8u)) & 0xFFu);
        res |= ((uint32_t)diff & 0xFFu) << (i * 8u);
        if (diff >= 0) ge |= 0xFFu << (i * 8u);
    }
    if (ge_out) *ge_out = ge;
    return res;
}

static inline uint32_t LC32AotPackedSubS8(uint32_t x, uint32_t y, uint32_t* ge_out) {
    uint32_t res = 0u, ge = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        const int32_t diff = (int8_t)(x >> (i * 8u)) - (int8_t)(y >> (i * 8u));
        res |= ((uint32_t)diff & 0xFFu) << (i * 8u);
        if (diff >= 0) ge |= 0xFFu << (i * 8u);
    }
    if (ge_out) *ge_out = ge;
    return res;
}

static inline uint32_t LC32AotPackedAddU16(uint32_t x, uint32_t y, uint32_t* ge_out) {
    const uint32_t s0 = (x & 0xFFFFu) + (y & 0xFFFFu);
    const uint32_t s1 = (x >> 16) + (y >> 16);
    if (ge_out) *ge_out = (s0 >= 0x10000u ? 0x0000FFFFu : 0u) | (s1 >= 0x10000u ? 0xFFFF0000u : 0u);
    return (s0 & 0xFFFFu) | ((s1 & 0xFFFFu) << 16);
}

static inline uint32_t LC32AotPackedAddS16(uint32_t x, uint32_t y, uint32_t* ge_out) {
    const int32_t s0 = (int16_t)x + (int16_t)y;
    const int32_t s1 = (int16_t)(x >> 16) + (int16_t)(y >> 16);
    if (ge_out) *ge_out = (s0 >= 0 ? 0x0000FFFFu : 0u) | (s1 >= 0 ? 0xFFFF0000u : 0u);
    return ((uint32_t)s0 & 0xFFFFu) | ((uint32_t)s1 << 16);
}

static inline uint32_t LC32AotPackedSubU16(uint32_t x, uint32_t y, uint32_t* ge_out) {
    const int32_t d0 = (int32_t)(x & 0xFFFFu) - (int32_t)(y & 0xFFFFu);
    const int32_t d1 = (int32_t)(x >> 16) - (int32_t)(y >> 16);
    if (ge_out) *ge_out = (d0 >= 0 ? 0x0000FFFFu : 0u) | (d1 >= 0 ? 0xFFFF0000u : 0u);
    return ((uint32_t)d0 & 0xFFFFu) | ((uint32_t)d1 << 16);
}

static inline uint32_t LC32AotPackedSubS16(uint32_t x, uint32_t y, uint32_t* ge_out) {
    const int32_t d0 = (int16_t)x - (int16_t)y;
    const int32_t d1 = (int16_t)(x >> 16) - (int16_t)(y >> 16);
    if (ge_out) *ge_out = (d0 >= 0 ? 0x0000FFFFu : 0u) | (d1 >= 0 ? 0xFFFF0000u : 0u);
    return ((uint32_t)d0 & 0xFFFFu) | ((uint32_t)d1 << 16);
}

static inline uint32_t LC32AotPackedAddSubU16(uint32_t x, uint32_t y, uint32_t* ge_out) {
    const int32_t lo = (int32_t)(x & 0xFFFFu) - (int32_t)(y >> 16);
    const uint32_t hi = (x >> 16) + (y & 0xFFFFu);
    if (ge_out) *ge_out = (lo >= 0 ? 0x0000FFFFu : 0u) | (hi >= 0x10000u ? 0xFFFF0000u : 0u);
    return ((uint32_t)lo & 0xFFFFu) | ((hi & 0xFFFFu) << 16);
}

static inline uint32_t LC32AotPackedAddSubS16(uint32_t x, uint32_t y, uint32_t* ge_out) {
    const int32_t lo = (int16_t)x - (int16_t)(y >> 16);
    const int32_t hi = (int16_t)(x >> 16) + (int16_t)y;
    if (ge_out) *ge_out = (lo >= 0 ? 0x0000FFFFu : 0u) | (hi >= 0 ? 0xFFFF0000u : 0u);
    return ((uint32_t)lo & 0xFFFFu) | ((uint32_t)hi << 16);
}

static inline uint32_t LC32AotPackedSubAddU16(uint32_t x, uint32_t y, uint32_t* ge_out) {
    const uint32_t lo = (x & 0xFFFFu) + (y >> 16);
    const int32_t hi = (int32_t)(x >> 16) - (int32_t)(y & 0xFFFFu);
    if (ge_out) *ge_out = (lo >= 0x10000u ? 0x0000FFFFu : 0u) | (hi >= 0 ? 0xFFFF0000u : 0u);
    return (lo & 0xFFFFu) | (((uint32_t)hi & 0xFFFFu) << 16);
}

static inline uint32_t LC32AotPackedSubAddS16(uint32_t x, uint32_t y, uint32_t* ge_out) {
    const int32_t lo = (int16_t)x + (int16_t)(y >> 16);
    const int32_t hi = (int16_t)(x >> 16) - (int16_t)y;
    if (ge_out) *ge_out = (lo >= 0 ? 0x0000FFFFu : 0u) | (hi >= 0 ? 0xFFFF0000u : 0u);
    return ((uint32_t)lo & 0xFFFFu) | ((uint32_t)hi << 16);
}

static inline uint32_t LC32AotPackedHalvingAddU8(uint32_t x, uint32_t y) {
    uint32_t res = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        res |= ((((x >> (i * 8u)) & 0xFFu) + ((y >> (i * 8u)) & 0xFFu)) >> 1) << (i * 8u);
    }
    return res;
}

static inline uint32_t LC32AotPackedHalvingAddS8(uint32_t x, uint32_t y) {
    uint32_t res = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        const int32_t sum = (int8_t)(x >> (i * 8u)) + (int8_t)(y >> (i * 8u));
        res |= ((uint32_t)(sum >> 1) & 0xFFu) << (i * 8u);
    }
    return res;
}

static inline uint32_t LC32AotPackedHalvingSubU8(uint32_t x, uint32_t y) {
    uint32_t res = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        const int32_t diff = (int32_t)((x >> (i * 8u)) & 0xFFu) - (int32_t)((y >> (i * 8u)) & 0xFFu);
        res |= ((uint32_t)(diff >> 1) & 0xFFu) << (i * 8u);
    }
    return res;
}

static inline uint32_t LC32AotPackedHalvingSubS8(uint32_t x, uint32_t y) {
    uint32_t res = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        const int32_t diff = (int8_t)(x >> (i * 8u)) - (int8_t)(y >> (i * 8u));
        res |= ((uint32_t)(diff >> 1) & 0xFFu) << (i * 8u);
    }
    return res;
}

static inline uint32_t LC32AotPackedHalvingAddU16(uint32_t x, uint32_t y) {
    return (((x & 0xFFFFu) + (y & 0xFFFFu)) >> 1) | ((((x >> 16) + (y >> 16)) >> 1) << 16);
}

static inline uint32_t LC32AotPackedHalvingAddS16(uint32_t x, uint32_t y) {
    const int32_t lo = ((int16_t)x + (int16_t)y) >> 1;
    const int32_t hi = ((int16_t)(x >> 16) + (int16_t)(y >> 16)) >> 1;
    return ((uint32_t)lo & 0xFFFFu) | ((uint32_t)hi << 16);
}

static inline uint32_t LC32AotPackedHalvingSubU16(uint32_t x, uint32_t y) {
    const int32_t lo = ((int32_t)(x & 0xFFFFu) - (int32_t)(y & 0xFFFFu)) >> 1;
    const int32_t hi = ((int32_t)(x >> 16) - (int32_t)(y >> 16)) >> 1;
    return ((uint32_t)lo & 0xFFFFu) | ((uint32_t)hi << 16);
}

static inline uint32_t LC32AotPackedHalvingSubS16(uint32_t x, uint32_t y) {
    const int32_t lo = ((int16_t)x - (int16_t)y) >> 1;
    const int32_t hi = ((int16_t)(x >> 16) - (int16_t)(y >> 16)) >> 1;
    return ((uint32_t)lo & 0xFFFFu) | ((uint32_t)hi << 16);
}

static inline uint32_t LC32AotPackedHalvingAddSubU16(uint32_t x, uint32_t y) {
    const int32_t lo = ((int32_t)(x & 0xFFFFu) - (int32_t)(y >> 16)) >> 1;
    const uint32_t hi = ((x >> 16) + (y & 0xFFFFu)) >> 1;
    return ((uint32_t)lo & 0xFFFFu) | ((hi & 0xFFFFu) << 16);
}

static inline uint32_t LC32AotPackedHalvingAddSubS16(uint32_t x, uint32_t y) {
    const int32_t lo = ((int16_t)x - (int16_t)(y >> 16)) >> 1;
    const int32_t hi = ((int16_t)(x >> 16) + (int16_t)y) >> 1;
    return ((uint32_t)lo & 0xFFFFu) | ((uint32_t)hi << 16);
}

static inline uint32_t LC32AotPackedHalvingSubAddU16(uint32_t x, uint32_t y) {
    const uint32_t lo = ((x & 0xFFFFu) + (y >> 16)) >> 1;
    const int32_t hi = ((int32_t)(x >> 16) - (int32_t)(y & 0xFFFFu)) >> 1;
    return (lo & 0xFFFFu) | (((uint32_t)hi & 0xFFFFu) << 16);
}

static inline uint32_t LC32AotPackedHalvingSubAddS16(uint32_t x, uint32_t y) {
    const int32_t lo = ((int16_t)x + (int16_t)(y >> 16)) >> 1;
    const int32_t hi = ((int16_t)(x >> 16) - (int16_t)y) >> 1;
    return ((uint32_t)lo & 0xFFFFu) | ((uint32_t)hi << 16);
}

static inline uint32_t LC32AotPackedSatAddU8(LC32AotContext* ctx, uint32_t x, uint32_t y) {
    uint32_t res = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        res |= (uint32_t)LC32AotSatAddU8(ctx, (uint8_t)(x >> (i * 8u)), (uint8_t)(y >> (i * 8u))) << (i * 8u);
    }
    return res;
}

static inline uint32_t LC32AotPackedSatAddS8(LC32AotContext* ctx, uint32_t x, uint32_t y) {
    uint32_t res = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        res |= (uint32_t)LC32AotSatAddS8(ctx, (uint8_t)(x >> (i * 8u)), (uint8_t)(y >> (i * 8u))) << (i * 8u);
    }
    return res;
}

static inline uint32_t LC32AotPackedSatSubU8(LC32AotContext* ctx, uint32_t x, uint32_t y) {
    uint32_t res = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        res |= (uint32_t)LC32AotSatSubU8(ctx, (uint8_t)(x >> (i * 8u)), (uint8_t)(y >> (i * 8u))) << (i * 8u);
    }
    return res;
}

static inline uint32_t LC32AotPackedSatSubS8(LC32AotContext* ctx, uint32_t x, uint32_t y) {
    uint32_t res = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        res |= (uint32_t)LC32AotSatSubS8(ctx, (uint8_t)(x >> (i * 8u)), (uint8_t)(y >> (i * 8u))) << (i * 8u);
    }
    return res;
}

static inline uint32_t LC32AotPackedSatAddU16(LC32AotContext* ctx, uint32_t x, uint32_t y) {
    return (uint32_t)LC32AotSatAddU16(ctx, (uint16_t)x, (uint16_t)y)
         | ((uint32_t)LC32AotSatAddU16(ctx, (uint16_t)(x >> 16), (uint16_t)(y >> 16)) << 16);
}

static inline uint32_t LC32AotPackedSatAddS16(LC32AotContext* ctx, uint32_t x, uint32_t y) {
    return (uint32_t)LC32AotSatAddS16(ctx, (uint16_t)x, (uint16_t)y)
         | ((uint32_t)LC32AotSatAddS16(ctx, (uint16_t)(x >> 16), (uint16_t)(y >> 16)) << 16);
}

static inline uint32_t LC32AotPackedSatSubU16(LC32AotContext* ctx, uint32_t x, uint32_t y) {
    return (uint32_t)LC32AotSatSubU16(ctx, (uint16_t)x, (uint16_t)y)
         | ((uint32_t)LC32AotSatSubU16(ctx, (uint16_t)(x >> 16), (uint16_t)(y >> 16)) << 16);
}

static inline uint32_t LC32AotPackedSatSubS16(LC32AotContext* ctx, uint32_t x, uint32_t y) {
    return (uint32_t)LC32AotSatSubS16(ctx, (uint16_t)x, (uint16_t)y)
         | ((uint32_t)LC32AotSatSubS16(ctx, (uint16_t)(x >> 16), (uint16_t)(y >> 16)) << 16);
}

static inline uint32_t LC32AotPackedAbsDiffSumU8(uint32_t x, uint32_t y) {
    uint32_t sum = 0u;
    unsigned i;
    for (i = 0u; i < 4u; ++i) {
        const int32_t d = (int32_t)((x >> (i * 8u)) & 0xFFu) - (int32_t)((y >> (i * 8u)) & 0xFFu);
        sum += (uint32_t)(d < 0 ? -d : d);
    }
    return sum;
}

static inline uint32_t LC32AotPackedSelect(uint32_t ge, uint32_t x, uint32_t y) {
    return (ge & y) | (~ge & x);
}

#ifdef __cplusplus
}
#endif

#endif /* LC32_AOT_ABI_H */
