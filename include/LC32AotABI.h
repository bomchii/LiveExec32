/* SPDX-License-Identifier: 0BSD */
#ifndef LC32_AOT_ABI_H
#define LC32_AOT_ABI_H

#include <math.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define LC32_AOT_MAGIC 0x5441434Cu /* 'LCAT' */
#define LC32_AOT_ABI_VERSION 2u
#define LC32_AOT_RSB_SIZE 16u
#define LC32_AOT_RSB_MASK (LC32_AOT_RSB_SIZE - 1u)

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
    uint64_t rsb_key[LC32_AOT_RSB_SIZE];       /* inline RSB descriptor keys */
    LC32AotBlockFn rsb_fn[LC32_AOT_RSB_SIZE];  /* inline RSB target functions */
    uint32_t rsb_ptr;                          /* inline RSB stack pointer (masked) */
    uint32_t _rsb_pad;                         /* alignment padding */
} LC32AotContext;

typedef const LC32AotModuleHeader* (*LC32AotGetModuleHeaderFn)(void);

#if defined(__SIZEOF_POINTER__) && __SIZEOF_POINTER__ == 8
#ifdef __cplusplus
static_assert(sizeof(LC32AotExitReason) == 4, "LC32AotExitReason size mismatch");
static_assert(sizeof(LC32AotBlockEntry) == 16, "LC32AotBlockEntry size mismatch");
static_assert(sizeof(LC32AotModuleHeader) == 64, "LC32AotModuleHeader size mismatch");
static_assert(sizeof(LC32AotRuntimeOps) == 216, "LC32AotRuntimeOps size mismatch");
static_assert(sizeof(LC32AotContext) == 424, "LC32AotContext size mismatch");
#else
_Static_assert(sizeof(LC32AotExitReason) == 4, "LC32AotExitReason size mismatch");
_Static_assert(sizeof(LC32AotBlockEntry) == 16, "LC32AotBlockEntry size mismatch");
_Static_assert(sizeof(LC32AotModuleHeader) == 64, "LC32AotModuleHeader size mismatch");
_Static_assert(sizeof(LC32AotRuntimeOps) == 216, "LC32AotRuntimeOps size mismatch");
_Static_assert(sizeof(LC32AotContext) == 424, "LC32AotContext size mismatch");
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

static inline uint32_t LC32AotCheckMemoryAbort(const LC32AotContext* ctx) {
    if (!ctx->halt_reason) {
        return 0u;
    }
#if defined(__clang__) || defined(__GNUC__)
    return (__atomic_load_n(ctx->halt_reason, __ATOMIC_RELAXED) & 4u) != 0u ? 1u : 0u;
#else
    return ((*ctx->halt_reason) & 4u) != 0u ? 1u : 0u;
#endif
}

static inline void LC32AotPushRSB(LC32AotContext* ctx, uint64_t key, LC32AotBlockFn fn) {
    const uint32_t p = (ctx->rsb_ptr + 1u) & LC32_AOT_RSB_MASK;
    ctx->rsb_ptr = p;
    ctx->rsb_key[p] = key;
    ctx->rsb_fn[p] = fn;
}

static inline LC32AotBlockFn LC32AotPopRSB(LC32AotContext* ctx, uint64_t key) {
    const uint32_t p = ctx->rsb_ptr;
    ctx->rsb_ptr = (p - 1u) & LC32_AOT_RSB_MASK;
    if (ctx->rsb_key[p] == key) {
        return ctx->rsb_fn[p];
    }
    return NULL;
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

/* --- Bitcast and native scalar FP helpers --- */

static inline float LC32AotU32ToF32(uint32_t u) {
    float f;
    memcpy(&f, &u, sizeof(f));
    return f;
}

static inline uint32_t LC32AotF32ToU32(float f) {
    uint32_t u;
    memcpy(&u, &f, sizeof(u));
    return u;
}

static inline double LC32AotU64ToF64(uint64_t u) {
    double d;
    memcpy(&d, &u, sizeof(d));
    return d;
}

static inline uint64_t LC32AotF64ToU64(double d) {
    uint64_t u;
    memcpy(&u, &d, sizeof(u));
    return u;
}

static inline uint16_t LC32AotFPAbs16(uint16_t x) { return (uint16_t)(x & 0x7FFFu); }
static inline uint32_t LC32AotFPAbs32(uint32_t x) { return x & 0x7FFFFFFFu; }
static inline uint64_t LC32AotFPAbs64(uint64_t x) { return x & 0x7FFFFFFFFFFFFFFFULL; }

static inline uint16_t LC32AotFPNeg16(uint16_t x) { return (uint16_t)(x ^ 0x8000u); }
static inline uint32_t LC32AotFPNeg32(uint32_t x) { return x ^ 0x80000000u; }
static inline uint64_t LC32AotFPNeg64(uint64_t x) { return x ^ 0x8000000000000000ULL; }

static inline uint32_t LC32AotFPAdd32(uint32_t a, uint32_t b) {
    return LC32AotF32ToU32(LC32AotU32ToF32(a) + LC32AotU32ToF32(b));
}
static inline uint64_t LC32AotFPAdd64(uint64_t a, uint64_t b) {
    return LC32AotF64ToU64(LC32AotU64ToF64(a) + LC32AotU64ToF64(b));
}
static inline uint32_t LC32AotFPSub32(uint32_t a, uint32_t b) {
    return LC32AotF32ToU32(LC32AotU32ToF32(a) - LC32AotU32ToF32(b));
}
static inline uint64_t LC32AotFPSub64(uint64_t a, uint64_t b) {
    return LC32AotF64ToU64(LC32AotU64ToF64(a) - LC32AotU64ToF64(b));
}
static inline uint32_t LC32AotFPMul32(uint32_t a, uint32_t b) {
    return LC32AotF32ToU32(LC32AotU32ToF32(a) * LC32AotU32ToF32(b));
}
static inline uint64_t LC32AotFPMul64(uint64_t a, uint64_t b) {
    return LC32AotF64ToU64(LC32AotU64ToF64(a) * LC32AotU64ToF64(b));
}
static inline uint32_t LC32AotFPDiv32(uint32_t a, uint32_t b) {
    return LC32AotF32ToU32(LC32AotU32ToF32(a) / LC32AotU32ToF32(b));
}
static inline uint64_t LC32AotFPDiv64(uint64_t a, uint64_t b) {
    return LC32AotF64ToU64(LC32AotU64ToF64(a) / LC32AotU64ToF64(b));
}
static inline uint32_t LC32AotFPSqrt32(uint32_t a) {
    return LC32AotF32ToU32(sqrtf(LC32AotU32ToF32(a)));
}
static inline uint64_t LC32AotFPSqrt64(uint64_t a) {
    return LC32AotF64ToU64(sqrt(LC32AotU64ToF64(a)));
}
static inline uint32_t LC32AotFPMulAdd32(uint32_t addend, uint32_t a, uint32_t b) {
    return LC32AotF32ToU32(fmaf(LC32AotU32ToF32(a), LC32AotU32ToF32(b), LC32AotU32ToF32(addend)));
}
static inline uint64_t LC32AotFPMulAdd64(uint64_t addend, uint64_t a, uint64_t b) {
    return LC32AotF64ToU64(fma(LC32AotU64ToF64(a), LC32AotU64ToF64(b), LC32AotU64ToF64(addend)));
}
static inline uint32_t LC32AotFPMulSub32(uint32_t addend, uint32_t a, uint32_t b) {
    return LC32AotF32ToU32(fmaf(-LC32AotU32ToF32(a), LC32AotU32ToF32(b), LC32AotU32ToF32(addend)));
}
static inline uint64_t LC32AotFPMulSub64(uint64_t addend, uint64_t a, uint64_t b) {
    return LC32AotF64ToU64(fma(-LC32AotU64ToF64(a), LC32AotU64ToF64(b), LC32AotU64ToF64(addend)));
}
static inline uint32_t LC32AotFPMinNumeric32(uint32_t a, uint32_t b) {
    return LC32AotF32ToU32(fminf(LC32AotU32ToF32(a), LC32AotU32ToF32(b)));
}
static inline uint64_t LC32AotFPMinNumeric64(uint64_t a, uint64_t b) {
    return LC32AotF64ToU64(fmin(LC32AotU64ToF64(a), LC32AotU64ToF64(b)));
}
static inline uint32_t LC32AotFPMaxNumeric32(uint32_t a, uint32_t b) {
    return LC32AotF32ToU32(fmaxf(LC32AotU32ToF32(a), LC32AotU32ToF32(b)));
}
static inline uint64_t LC32AotFPMaxNumeric64(uint64_t a, uint64_t b) {
    return LC32AotF64ToU64(fmax(LC32AotU64ToF64(a), LC32AotU64ToF64(b)));
}
static inline uint32_t LC32AotFPCompare32(uint32_t a, uint32_t b) {
    const float fa = LC32AotU32ToF32(a);
    const float fb = LC32AotU32ToF32(b);
    if (fa == fb) return 0x60000000u;
    if (fa < fb)  return 0x80000000u;
    if (fa > fb)  return 0x20000000u;
    return 0x30000000u;
}
static inline uint32_t LC32AotFPCompare64(uint64_t a, uint64_t b) {
    const double da = LC32AotU64ToF64(a);
    const double db = LC32AotU64ToF64(b);
    if (da == db) return 0x60000000u;
    if (da < db)  return 0x80000000u;
    if (da > db)  return 0x20000000u;
    return 0x30000000u;
}
static inline uint64_t LC32AotFPSingleToDouble(uint32_t a) {
    return LC32AotF64ToU64((double)LC32AotU32ToF32(a));
}
static inline uint32_t LC32AotFPDoubleToSingle(uint64_t a) {
    return LC32AotF32ToU32((float)LC32AotU64ToF64(a));
}
static inline uint32_t LC32AotFPFixedS32ToSingle(uint32_t a) {
    return LC32AotF32ToU32((float)(int32_t)a);
}
static inline uint32_t LC32AotFPFixedU32ToSingle(uint32_t a) {
    return LC32AotF32ToU32((float)a);
}
static inline uint64_t LC32AotFPFixedS32ToDouble(uint32_t a) {
    return LC32AotF64ToU64((double)(int32_t)a);
}
static inline uint64_t LC32AotFPFixedU32ToDouble(uint32_t a) {
    return LC32AotF64ToU64((double)a);
}
static inline uint32_t LC32AotFPSingleToFixedS32(uint32_t a) {
    const float f = LC32AotU32ToF32(a);
    if (isnan(f)) return 0u;
    if (f >= 2147483648.0f) return 0x7FFFFFFFu;
    if (f <= -2147483648.0f) return 0x80000000u;
    return (uint32_t)(int32_t)f;
}
static inline uint32_t LC32AotFPSingleToFixedU32(uint32_t a) {
    const float f = LC32AotU32ToF32(a);
    if (isnan(f) || f <= 0.0f) return 0u;
    if (f >= 4294967296.0f) return 0xFFFFFFFFu;
    return (uint32_t)f;
}
static inline uint32_t LC32AotFPDoubleToFixedS32(uint64_t a) {
    const double d = LC32AotU64ToF64(a);
    if (isnan(d)) return 0u;
    if (d >= 2147483647.0) return 0x7FFFFFFFu;
    if (d <= -2147483648.0) return 0x80000000u;
    return (uint32_t)(int32_t)d;
}
static inline uint32_t LC32AotFPDoubleToFixedU32(uint64_t a) {
    const double d = LC32AotU64ToF64(a);
    if (isnan(d) || d <= 0.0) return 0u;
    if (d >= 4294967295.0) return 0xFFFFFFFFu;
    return (uint32_t)d;
}

/* --- Inline NEON vector helpers (AArch64 intrinsics + portable C11 fallback) --- */

static inline void LC32AotVecLoadBytes(uint8_t out[16], uint64_t lo, uint64_t hi) {
    memcpy(out, &lo, 8);
    memcpy(out + 8, &hi, 8);
}

static inline void LC32AotVecStoreBytes(const uint8_t in[16], uint64_t* out_lo, uint64_t* out_hi) {
    memcpy(out_lo, in, 8);
    memcpy(out_hi, in + 8, 8);
}

#if defined(__aarch64__)
static inline uint64x2_t LC32AotVecPackU64(uint64_t lo, uint64_t hi) {
    const uint64_t pair[2] = {lo, hi};
    return vld1q_u64(pair);
}
static inline void LC32AotVecUnpackU64(uint64x2_t v, uint64_t* out_lo, uint64_t* out_hi) {
    uint64_t pair[2];
    vst1q_u64(pair, v);
    *out_lo = pair[0];
    *out_hi = pair[1];
}
#endif

/* Exact bitwise vector ops */
static inline void LC32AotVecAnd(uint64_t a_lo, uint64_t a_hi, uint64_t b_lo, uint64_t b_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo & b_lo; *o_hi = a_hi & b_hi;
}
static inline void LC32AotVecAndNot(uint64_t a_lo, uint64_t a_hi, uint64_t b_lo, uint64_t b_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo & ~b_lo; *o_hi = a_hi & ~b_hi;
}
static inline void LC32AotVecOr(uint64_t a_lo, uint64_t a_hi, uint64_t b_lo, uint64_t b_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo | b_lo; *o_hi = a_hi | b_hi;
}
static inline void LC32AotVecEor(uint64_t a_lo, uint64_t a_hi, uint64_t b_lo, uint64_t b_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo ^ b_lo; *o_hi = a_hi ^ b_hi;
}
static inline void LC32AotVecNot(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = ~a_lo; *o_hi = ~a_hi;
}

/* Exact bitwise FP abs/neg vector ops */
static inline void LC32AotVecFPAbs16(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo & 0x7FFF7FFF7FFF7FFFULL; *o_hi = a_hi & 0x7FFF7FFF7FFF7FFFULL;
}
static inline void LC32AotVecFPAbs32(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo & 0x7FFFFFFF7FFFFFFFULL; *o_hi = a_hi & 0x7FFFFFFF7FFFFFFFULL;
}
static inline void LC32AotVecFPAbs64(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo & 0x7FFFFFFFFFFFFFFFULL; *o_hi = a_hi & 0x7FFFFFFFFFFFFFFFULL;
}
static inline void LC32AotVecFPNeg16(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo ^ 0x8000800080008000ULL; *o_hi = a_hi ^ 0x8000800080008000ULL;
}
static inline void LC32AotVecFPNeg32(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo ^ 0x8000000080000000ULL; *o_hi = a_hi ^ 0x8000000080000000ULL;
}
static inline void LC32AotVecFPNeg64(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo ^ 0x8000000000000000ULL; *o_hi = a_hi ^ 0x8000000000000000ULL;
}

/* Vector element get/set */
static inline uint8_t LC32AotVecGetElem8(uint64_t lo, uint64_t hi, uint8_t idx) {
    uint8_t b[16]; LC32AotVecLoadBytes(b, lo, hi); return b[idx & 15u];
}
static inline uint16_t LC32AotVecGetElem16(uint64_t lo, uint64_t hi, uint8_t idx) {
    uint8_t b[16]; uint16_t v; LC32AotVecLoadBytes(b, lo, hi); memcpy(&v, b + (idx & 7u) * 2u, 2); return v;
}
static inline uint32_t LC32AotVecGetElem32(uint64_t lo, uint64_t hi, uint8_t idx) {
    uint8_t b[16]; uint32_t v; LC32AotVecLoadBytes(b, lo, hi); memcpy(&v, b + (idx & 3u) * 4u, 4); return v;
}
static inline uint64_t LC32AotVecGetElem64(uint64_t lo, uint64_t hi, uint8_t idx) {
    return (idx & 1u) ? hi : lo;
}
static inline void LC32AotVecSetElem8(uint64_t lo, uint64_t hi, uint8_t idx, uint8_t val, uint64_t* o_lo, uint64_t* o_hi) {
    uint8_t b[16]; LC32AotVecLoadBytes(b, lo, hi); b[idx & 15u] = val; LC32AotVecStoreBytes(b, o_lo, o_hi);
}
static inline void LC32AotVecSetElem16(uint64_t lo, uint64_t hi, uint8_t idx, uint16_t val, uint64_t* o_lo, uint64_t* o_hi) {
    uint8_t b[16]; LC32AotVecLoadBytes(b, lo, hi); memcpy(b + (idx & 7u) * 2u, &val, 2); LC32AotVecStoreBytes(b, o_lo, o_hi);
}
static inline void LC32AotVecSetElem32(uint64_t lo, uint64_t hi, uint8_t idx, uint32_t val, uint64_t* o_lo, uint64_t* o_hi) {
    uint8_t b[16]; LC32AotVecLoadBytes(b, lo, hi); memcpy(b + (idx & 3u) * 4u, &val, 4); LC32AotVecStoreBytes(b, o_lo, o_hi);
}
static inline void LC32AotVecSetElem64(uint64_t lo, uint64_t hi, uint8_t idx, uint64_t val, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = (idx & 1u) ? lo : val; *o_hi = (idx & 1u) ? val : hi;
}

/* Vector broadcast */
static inline void LC32AotVecBroadcast8(uint8_t v, uint64_t* o_lo, uint64_t* o_hi) {
    const uint64_t rep = (uint64_t)v * 0x0101010101010101ULL; *o_lo = rep; *o_hi = rep;
}
static inline void LC32AotVecBroadcastLower8(uint8_t v, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = (uint64_t)v * 0x0101010101010101ULL; *o_hi = 0ULL;
}
static inline void LC32AotVecBroadcast16(uint16_t v, uint64_t* o_lo, uint64_t* o_hi) {
    const uint64_t rep = (uint64_t)v * 0x0001000100010001ULL; *o_lo = rep; *o_hi = rep;
}
static inline void LC32AotVecBroadcastLower16(uint16_t v, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = (uint64_t)v * 0x0001000100010001ULL; *o_hi = 0ULL;
}
static inline void LC32AotVecBroadcast32(uint32_t v, uint64_t* o_lo, uint64_t* o_hi) {
    const uint64_t rep = (uint64_t)v | ((uint64_t)v << 32); *o_lo = rep; *o_hi = rep;
}
static inline void LC32AotVecBroadcastLower32(uint32_t v, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = (uint64_t)v | ((uint64_t)v << 32); *o_hi = 0ULL;
}
static inline void LC32AotVecBroadcast64(uint64_t v, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = v; *o_hi = v;
}

/* Vector extract */
static inline void LC32AotVecExtract(uint64_t a_lo, uint64_t a_hi, uint64_t b_lo, uint64_t b_hi,
                                     uint8_t bit_pos, uint64_t* o_lo, uint64_t* o_hi) {
    uint8_t buf[32], out[16];
    const size_t off = (size_t)((bit_pos / 8u) & 15u);
    LC32AotVecLoadBytes(buf, a_lo, a_hi);
    LC32AotVecLoadBytes(buf + 16, b_lo, b_hi);
    memcpy(out, buf + off, 16);
    LC32AotVecStoreBytes(out, o_lo, o_hi);
}
static inline void LC32AotVecExtractLower(uint64_t a_lo, uint64_t b_lo, uint8_t bit_pos,
                                          uint64_t* o_lo, uint64_t* o_hi) {
    uint8_t buf[16];
    const size_t off = (size_t)((bit_pos / 8u) & 7u);
    memcpy(buf, &a_lo, 8);
    memcpy(buf + 8, &b_lo, 8);
    memcpy(o_lo, buf + off, 8);
    *o_hi = 0ULL;
}

/* Vector integer add/sub/mul/eq/min/max/shifts */
#if defined(__aarch64__)
#define LC32_AOT_DEF_VEC_BIN_INT(name, UT, N, NEON_REINT, NEON_OP, C_EXPR)                     \
    static inline void LC32AotVec##name(uint64_t a_lo, uint64_t a_hi,                          \
                                        uint64_t b_lo, uint64_t b_hi,                          \
                                        uint64_t* o_lo, uint64_t* o_hi) {                      \
        const uint64x2_t _va = LC32AotVecPackU64(a_lo, a_hi);                                  \
        const uint64x2_t _vb = LC32AotVecPackU64(b_lo, b_hi);                                  \
        LC32AotVecUnpackU64(vreinterpretq_u64_##NEON_REINT(                                    \
            NEON_OP(vreinterpretq_##NEON_REINT##_u64(_va),                                     \
                    vreinterpretq_##NEON_REINT##_u64(_vb))), o_lo, o_hi);                      \
    }
#define LC32_AOT_DEF_VEC_BIN_INT64(name, NEON_OP, C_EXPR)                                      \
    static inline void LC32AotVec##name(uint64_t a_lo, uint64_t a_hi,                          \
                                        uint64_t b_lo, uint64_t b_hi,                          \
                                        uint64_t* o_lo, uint64_t* o_hi) {                      \
        const uint64x2_t _va = LC32AotVecPackU64(a_lo, a_hi);                                  \
        const uint64x2_t _vb = LC32AotVecPackU64(b_lo, b_hi);                                  \
        LC32AotVecUnpackU64(NEON_OP(_va, _vb), o_lo, o_hi);                                    \
    }
#else
#define LC32_AOT_DEF_VEC_BIN_INT(name, UT, N, NEON_REINT, NEON_OP, C_EXPR)                     \
    static inline void LC32AotVec##name(uint64_t a_lo, uint64_t a_hi,                          \
                                        uint64_t b_lo, uint64_t b_hi,                          \
                                        uint64_t* o_lo, uint64_t* o_hi) {                      \
        uint8_t _ab[16], _bb[16], _ob[16];                                                     \
        unsigned _i;                                                                           \
        LC32AotVecLoadBytes(_ab, a_lo, a_hi);                                                  \
        LC32AotVecLoadBytes(_bb, b_lo, b_hi);                                                  \
        for (_i = 0u; _i < (N); ++_i) {                                                        \
            UT _x, _y, _r;                                                                     \
            memcpy(&_x, _ab + _i * sizeof(UT), sizeof(UT));                                    \
            memcpy(&_y, _bb + _i * sizeof(UT), sizeof(UT));                                    \
            _r = (UT)(C_EXPR);                                                                 \
            memcpy(_ob + _i * sizeof(UT), &_r, sizeof(UT));                                    \
        }                                                                                      \
        LC32AotVecStoreBytes(_ob, o_lo, o_hi);                                                 \
    }
#define LC32_AOT_DEF_VEC_BIN_INT64(name, NEON_OP, C_EXPR) \
    LC32_AOT_DEF_VEC_BIN_INT(name, uint64_t, 2u, u64, NEON_OP, C_EXPR)
#endif

LC32_AOT_DEF_VEC_BIN_INT(Add8,  uint8_t,  16u, u8,  vaddq_u8,  _x + _y)
LC32_AOT_DEF_VEC_BIN_INT(Add16, uint16_t,  8u, u16, vaddq_u16, _x + _y)
LC32_AOT_DEF_VEC_BIN_INT(Add32, uint32_t,  4u, u32, vaddq_u32, _x + _y)
LC32_AOT_DEF_VEC_BIN_INT64(Add64, vaddq_u64, _x + _y)
LC32_AOT_DEF_VEC_BIN_INT(Sub8,  uint8_t,  16u, u8,  vsubq_u8,  _x - _y)
LC32_AOT_DEF_VEC_BIN_INT(Sub16, uint16_t,  8u, u16, vsubq_u16, _x - _y)
LC32_AOT_DEF_VEC_BIN_INT(Sub32, uint32_t,  4u, u32, vsubq_u32, _x - _y)
LC32_AOT_DEF_VEC_BIN_INT64(Sub64, vsubq_u64, _x - _y)
LC32_AOT_DEF_VEC_BIN_INT(Mul8,  uint8_t,  16u, u8,  vmulq_u8,  _x * _y)
LC32_AOT_DEF_VEC_BIN_INT(Mul16, uint16_t,  8u, u16, vmulq_u16, _x * _y)
LC32_AOT_DEF_VEC_BIN_INT(Mul32, uint32_t,  4u, u32, vmulq_u32, _x * _y)
LC32_AOT_DEF_VEC_BIN_INT(Eq8,   uint8_t,  16u, u8,  vceqq_u8,  _x == _y ? 0xFFu : 0u)
LC32_AOT_DEF_VEC_BIN_INT(Eq16,  uint16_t,  8u, u16, vceqq_u16, _x == _y ? 0xFFFFu : 0u)
LC32_AOT_DEF_VEC_BIN_INT(Eq32,  uint32_t,  4u, u32, vceqq_u32, _x == _y ? 0xFFFFFFFFu : 0u)
LC32_AOT_DEF_VEC_BIN_INT64(Eq64,  vceqq_u64, _x == _y ? ~0ULL : 0ULL)
LC32_AOT_DEF_VEC_BIN_INT(MinS8,  int8_t,  16u, s8,  vminq_s8,  _x < _y ? _x : _y)
LC32_AOT_DEF_VEC_BIN_INT(MinS16, int16_t,  8u, s16, vminq_s16, _x < _y ? _x : _y)
LC32_AOT_DEF_VEC_BIN_INT(MinS32, int32_t,  4u, s32, vminq_s32, _x < _y ? _x : _y)
LC32_AOT_DEF_VEC_BIN_INT(MinU8,  uint8_t, 16u, u8,  vminq_u8,  _x < _y ? _x : _y)
LC32_AOT_DEF_VEC_BIN_INT(MinU16, uint16_t, 8u, u16, vminq_u16, _x < _y ? _x : _y)
LC32_AOT_DEF_VEC_BIN_INT(MinU32, uint32_t, 4u, u32, vminq_u32, _x < _y ? _x : _y)
LC32_AOT_DEF_VEC_BIN_INT(MaxS8,  int8_t,  16u, s8,  vmaxq_s8,  _x > _y ? _x : _y)
LC32_AOT_DEF_VEC_BIN_INT(MaxS16, int16_t,  8u, s16, vmaxq_s16, _x > _y ? _x : _y)
LC32_AOT_DEF_VEC_BIN_INT(MaxS32, int32_t,  4u, s32, vmaxq_s32, _x > _y ? _x : _y)
LC32_AOT_DEF_VEC_BIN_INT(MaxU8,  uint8_t, 16u, u8,  vmaxq_u8,  _x > _y ? _x : _y)
LC32_AOT_DEF_VEC_BIN_INT(MaxU16, uint16_t, 8u, u16, vmaxq_u16, _x > _y ? _x : _y)
LC32_AOT_DEF_VEC_BIN_INT(MaxU32, uint32_t, 4u, u32, vmaxq_u32, _x > _y ? _x : _y)

#undef LC32_AOT_DEF_VEC_BIN_INT
#undef LC32_AOT_DEF_VEC_BIN_INT64

static inline void LC32AotVecMul64(uint64_t a_lo, uint64_t a_hi, uint64_t b_lo, uint64_t b_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo * b_lo; *o_hi = a_hi * b_hi;
}
static inline void LC32AotVecMinS64(uint64_t a_lo, uint64_t a_hi, uint64_t b_lo, uint64_t b_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = (uint64_t)((int64_t)a_lo < (int64_t)b_lo ? a_lo : b_lo);
    *o_hi = (uint64_t)((int64_t)a_hi < (int64_t)b_hi ? a_hi : b_hi);
}
static inline void LC32AotVecMaxS64(uint64_t a_lo, uint64_t a_hi, uint64_t b_lo, uint64_t b_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = (uint64_t)((int64_t)a_lo > (int64_t)b_lo ? a_lo : b_lo);
    *o_hi = (uint64_t)((int64_t)a_hi > (int64_t)b_hi ? a_hi : b_hi);
}
static inline void LC32AotVecMinU64(uint64_t a_lo, uint64_t a_hi, uint64_t b_lo, uint64_t b_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo < b_lo ? a_lo : b_lo;
    *o_hi = a_hi < b_hi ? a_hi : b_hi;
}
static inline void LC32AotVecMaxU64(uint64_t a_lo, uint64_t a_hi, uint64_t b_lo, uint64_t b_hi, uint64_t* o_lo, uint64_t* o_hi) {
    *o_lo = a_lo > b_lo ? a_lo : b_lo;
    *o_hi = a_hi > b_hi ? a_hi : b_hi;
}

/* Vector immediate shifts */
#define LC32_AOT_DEF_VEC_SHIFT_IMM(suffix, UT, ST, BITS, N)                                    \
    static inline void LC32AotVecShl##suffix(uint64_t a_lo, uint64_t a_hi, uint8_t s,          \
                                             uint64_t* o_lo, uint64_t* o_hi) {                 \
        uint8_t _ab[16], _ob[16]; unsigned _i;                                                 \
        LC32AotVecLoadBytes(_ab, a_lo, a_hi);                                                  \
        for (_i = 0u; _i < (N); ++_i) {                                                        \
            UT _x, _r; memcpy(&_x, _ab + _i * sizeof(UT), sizeof(UT));                         \
            _r = s >= (BITS) ? (UT)0u : (UT)(_x << s);                                         \
            memcpy(_ob + _i * sizeof(UT), &_r, sizeof(UT));                                    \
        }                                                                                      \
        LC32AotVecStoreBytes(_ob, o_lo, o_hi);                                                 \
    }                                                                                          \
    static inline void LC32AotVecLshr##suffix(uint64_t a_lo, uint64_t a_hi, uint8_t s,         \
                                              uint64_t* o_lo, uint64_t* o_hi) {                \
        uint8_t _ab[16], _ob[16]; unsigned _i;                                                 \
        LC32AotVecLoadBytes(_ab, a_lo, a_hi);                                                  \
        for (_i = 0u; _i < (N); ++_i) {                                                        \
            UT _x, _r; memcpy(&_x, _ab + _i * sizeof(UT), sizeof(UT));                         \
            _r = s >= (BITS) ? (UT)0u : (UT)(_x >> s);                                         \
            memcpy(_ob + _i * sizeof(UT), &_r, sizeof(UT));                                    \
        }                                                                                      \
        LC32AotVecStoreBytes(_ob, o_lo, o_hi);                                                 \
    }                                                                                          \
    static inline void LC32AotVecAshr##suffix(uint64_t a_lo, uint64_t a_hi, uint8_t s,         \
                                              uint64_t* o_lo, uint64_t* o_hi) {                \
        uint8_t _ab[16], _ob[16]; unsigned _i;                                                 \
        LC32AotVecLoadBytes(_ab, a_lo, a_hi);                                                  \
        for (_i = 0u; _i < (N); ++_i) {                                                        \
            ST _x; UT _r; memcpy(&_x, _ab + _i * sizeof(UT), sizeof(UT));                      \
            if (s >= (BITS)) { _r = _x < 0 ? (UT)~(UT)0u : (UT)0u; }                           \
            else { _r = (UT)(_x >> s); }                                                       \
            memcpy(_ob + _i * sizeof(UT), &_r, sizeof(UT));                                    \
        }                                                                                      \
        LC32AotVecStoreBytes(_ob, o_lo, o_hi);                                                 \
    }

LC32_AOT_DEF_VEC_SHIFT_IMM(8,  uint8_t,  int8_t,   8u, 16u)
LC32_AOT_DEF_VEC_SHIFT_IMM(16, uint16_t, int16_t, 16u,  8u)
LC32_AOT_DEF_VEC_SHIFT_IMM(32, uint32_t, int32_t, 32u,  4u)
LC32_AOT_DEF_VEC_SHIFT_IMM(64, uint64_t, int64_t, 64u,  2u)
#undef LC32_AOT_DEF_VEC_SHIFT_IMM

/* Vector interleave / deinterleave */
#define LC32_AOT_DEF_VEC_PERM(suffix, SZ, N)                                                   \
    static inline void LC32AotVecInterleaveLower##suffix(uint64_t a_lo, uint64_t a_hi,         \
                                                         uint64_t b_lo, uint64_t b_hi,         \
                                                         uint64_t* o_lo, uint64_t* o_hi) {     \
        uint8_t _ab[16], _bb[16], _ob[16]; unsigned _i;                                        \
        LC32AotVecLoadBytes(_ab, a_lo, a_hi); LC32AotVecLoadBytes(_bb, b_lo, b_hi);            \
        for (_i = 0u; _i < (N) / 2u; ++_i) {                                                   \
            memcpy(_ob + (2u * _i) * (SZ),      _ab + _i * (SZ), (SZ));                        \
            memcpy(_ob + (2u * _i + 1u) * (SZ), _bb + _i * (SZ), (SZ));                        \
        }                                                                                      \
        LC32AotVecStoreBytes(_ob, o_lo, o_hi);                                                 \
    }                                                                                          \
    static inline void LC32AotVecInterleaveUpper##suffix(uint64_t a_lo, uint64_t a_hi,         \
                                                         uint64_t b_lo, uint64_t b_hi,         \
                                                         uint64_t* o_lo, uint64_t* o_hi) {     \
        uint8_t _ab[16], _bb[16], _ob[16]; unsigned _i;                                        \
        const unsigned _base = (N) / 2u;                                                       \
        LC32AotVecLoadBytes(_ab, a_lo, a_hi); LC32AotVecLoadBytes(_bb, b_lo, b_hi);            \
        for (_i = 0u; _i < _base; ++_i) {                                                      \
            memcpy(_ob + (2u * _i) * (SZ),      _ab + (_base + _i) * (SZ), (SZ));              \
            memcpy(_ob + (2u * _i + 1u) * (SZ), _bb + (_base + _i) * (SZ), (SZ));              \
        }                                                                                      \
        LC32AotVecStoreBytes(_ob, o_lo, o_hi);                                                 \
    }                                                                                          \
    static inline void LC32AotVecDeinterleaveEven##suffix(uint64_t a_lo, uint64_t a_hi,        \
                                                          uint64_t b_lo, uint64_t b_hi,        \
                                                          uint64_t* o_lo, uint64_t* o_hi) {    \
        uint8_t _ab[16], _bb[16], _ob[16]; unsigned _i;                                        \
        LC32AotVecLoadBytes(_ab, a_lo, a_hi); LC32AotVecLoadBytes(_bb, b_lo, b_hi);            \
        for (_i = 0u; _i < (N); ++_i) {                                                        \
            const unsigned _idx = 2u * _i;                                                     \
            memcpy(_ob + _i * (SZ), (_idx < (N)) ? (_ab + _idx * (SZ))                         \
                                                 : (_bb + (_idx - (N)) * (SZ)), (SZ));         \
        }                                                                                      \
        LC32AotVecStoreBytes(_ob, o_lo, o_hi);                                                 \
    }                                                                                          \
    static inline void LC32AotVecDeinterleaveOdd##suffix(uint64_t a_lo, uint64_t a_hi,         \
                                                         uint64_t b_lo, uint64_t b_hi,         \
                                                         uint64_t* o_lo, uint64_t* o_hi) {     \
        uint8_t _ab[16], _bb[16], _ob[16]; unsigned _i;                                        \
        LC32AotVecLoadBytes(_ab, a_lo, a_hi); LC32AotVecLoadBytes(_bb, b_lo, b_hi);            \
        for (_i = 0u; _i < (N); ++_i) {                                                        \
            const unsigned _idx = 2u * _i + 1u;                                                \
            memcpy(_ob + _i * (SZ), (_idx < (N)) ? (_ab + _idx * (SZ))                         \
                                                 : (_bb + (_idx - (N)) * (SZ)), (SZ));         \
        }                                                                                      \
        LC32AotVecStoreBytes(_ob, o_lo, o_hi);                                                 \
    }

LC32_AOT_DEF_VEC_PERM(8,  1u, 16u)
LC32_AOT_DEF_VEC_PERM(16, 2u,  8u)
LC32_AOT_DEF_VEC_PERM(32, 4u,  4u)
LC32_AOT_DEF_VEC_PERM(64, 8u,  2u)
#undef LC32_AOT_DEF_VEC_PERM

#define LC32_AOT_DEF_VEC_DEINT_LOW(suffix, SZ, N)                                              \
    static inline void LC32AotVecDeinterleaveEvenLower##suffix(uint64_t a_lo, uint64_t b_lo,   \
                                                               uint64_t* o_lo, uint64_t* o_hi){\
        uint8_t _ab[8], _bb[8], _ob[8]; unsigned _i;                                           \
        memcpy(_ab, &a_lo, 8); memcpy(_bb, &b_lo, 8);                                          \
        for (_i = 0u; _i < (N); ++_i) {                                                        \
            const unsigned _idx = 2u * _i;                                                     \
            memcpy(_ob + _i * (SZ), (_idx < (N)) ? (_ab + _idx * (SZ))                         \
                                                 : (_bb + (_idx - (N)) * (SZ)), (SZ));         \
        }                                                                                      \
        memcpy(o_lo, _ob, 8); *o_hi = 0ULL;                                                    \
    }                                                                                          \
    static inline void LC32AotVecDeinterleaveOddLower##suffix(uint64_t a_lo, uint64_t b_lo,    \
                                                              uint64_t* o_lo, uint64_t* o_hi){ \
        uint8_t _ab[8], _bb[8], _ob[8]; unsigned _i;                                           \
        memcpy(_ab, &a_lo, 8); memcpy(_bb, &b_lo, 8);                                          \
        for (_i = 0u; _i < (N); ++_i) {                                                        \
            const unsigned _idx = 2u * _i + 1u;                                                \
            memcpy(_ob + _i * (SZ), (_idx < (N)) ? (_ab + _idx * (SZ))                         \
                                                 : (_bb + (_idx - (N)) * (SZ)), (SZ));         \
        }                                                                                      \
        memcpy(o_lo, _ob, 8); *o_hi = 0ULL;                                                    \
    }

LC32_AOT_DEF_VEC_DEINT_LOW(8,  1u, 8u)
LC32_AOT_DEF_VEC_DEINT_LOW(16, 2u, 4u)
LC32_AOT_DEF_VEC_DEINT_LOW(32, 4u, 2u)
#undef LC32_AOT_DEF_VEC_DEINT_LOW

/* Native ARM64 FP32 NEON vector ops (with portable C11 fallback) */
#if defined(__aarch64__)
#define LC32_AOT_DEF_VEC_FP32_BIN(name, neon_op, c_expr)                                       \
    static inline void LC32AotVecFP##name(uint64_t a_lo, uint64_t a_hi,                        \
                                          uint64_t b_lo, uint64_t b_hi,                        \
                                          uint64_t* o_lo, uint64_t* o_hi) {                    \
        const float32x4_t _va = vreinterpretq_f32_u64(LC32AotVecPackU64(a_lo, a_hi));          \
        const float32x4_t _vb = vreinterpretq_f32_u64(LC32AotVecPackU64(b_lo, b_hi));          \
        LC32AotVecUnpackU64(vreinterpretq_u64_f32(neon_op(_va, _vb)), o_lo, o_hi);             \
    }
#define LC32_AOT_DEF_VEC_FP32_CMP(name, neon_op, c_expr)                                       \
    static inline void LC32AotVecFP##name(uint64_t a_lo, uint64_t a_hi,                        \
                                          uint64_t b_lo, uint64_t b_hi,                        \
                                          uint64_t* o_lo, uint64_t* o_hi) {                    \
        const float32x4_t _va = vreinterpretq_f32_u64(LC32AotVecPackU64(a_lo, a_hi));          \
        const float32x4_t _vb = vreinterpretq_f32_u64(LC32AotVecPackU64(b_lo, b_hi));          \
        LC32AotVecUnpackU64(vreinterpretq_u64_u32(neon_op(_va, _vb)), o_lo, o_hi);             \
    }
#else
#define LC32_AOT_DEF_VEC_FP32_BIN(name, neon_op, c_expr)                                       \
    static inline void LC32AotVecFP##name(uint64_t a_lo, uint64_t a_hi,                        \
                                          uint64_t b_lo, uint64_t b_hi,                        \
                                          uint64_t* o_lo, uint64_t* o_hi) {                    \
        uint8_t _ab[16], _bb[16], _ob[16]; unsigned _i;                                        \
        LC32AotVecLoadBytes(_ab, a_lo, a_hi); LC32AotVecLoadBytes(_bb, b_lo, b_hi);            \
        for (_i = 0u; _i < 4u; ++_i) {                                                         \
            uint32_t _au, _bu, _ru; float _x, _y, _r;                                          \
            memcpy(&_au, _ab + _i * 4u, 4); memcpy(&_bu, _bb + _i * 4u, 4);                    \
            _x = LC32AotU32ToF32(_au); _y = LC32AotU32ToF32(_bu);                              \
            _r = (c_expr); _ru = LC32AotF32ToU32(_r);                                          \
            memcpy(_ob + _i * 4u, &_ru, 4);                                                    \
        }                                                                                      \
        LC32AotVecStoreBytes(_ob, o_lo, o_hi);                                                 \
    }
#define LC32_AOT_DEF_VEC_FP32_CMP(name, neon_op, c_expr)                                       \
    static inline void LC32AotVecFP##name(uint64_t a_lo, uint64_t a_hi,                        \
                                          uint64_t b_lo, uint64_t b_hi,                        \
                                          uint64_t* o_lo, uint64_t* o_hi) {                    \
        uint8_t _ab[16], _bb[16], _ob[16]; unsigned _i;                                        \
        LC32AotVecLoadBytes(_ab, a_lo, a_hi); LC32AotVecLoadBytes(_bb, b_lo, b_hi);            \
        for (_i = 0u; _i < 4u; ++_i) {                                                         \
            uint32_t _au, _bu, _ru; float _x, _y;                                              \
            memcpy(&_au, _ab + _i * 4u, 4); memcpy(&_bu, _bb + _i * 4u, 4);                    \
            _x = LC32AotU32ToF32(_au); _y = LC32AotU32ToF32(_bu);                              \
            _ru = (c_expr) ? 0xFFFFFFFFu : 0u;                                                 \
            memcpy(_ob + _i * 4u, &_ru, 4);                                                    \
        }                                                                                      \
        LC32AotVecStoreBytes(_ob, o_lo, o_hi);                                                 \
    }
#endif

LC32_AOT_DEF_VEC_FP32_BIN(Add32,    vaddq_f32,   _x + _y)
LC32_AOT_DEF_VEC_FP32_BIN(Sub32,    vsubq_f32,   _x - _y)
LC32_AOT_DEF_VEC_FP32_BIN(Mul32,    vmulq_f32,   _x * _y)
LC32_AOT_DEF_VEC_FP32_BIN(Div32,    vdivq_f32,   _x / _y)
LC32_AOT_DEF_VEC_FP32_BIN(Min32,    vminq_f32,   (isnan(_x) || isnan(_y)) ? NAN : (_x < _y ? _x : _y))
LC32_AOT_DEF_VEC_FP32_BIN(Max32,    vmaxq_f32,   (isnan(_x) || isnan(_y)) ? NAN : (_x > _y ? _x : _y))
LC32_AOT_DEF_VEC_FP32_BIN(MinNum32, vminnmq_f32, fminf(_x, _y))
LC32_AOT_DEF_VEC_FP32_BIN(MaxNum32, vmaxnmq_f32, fmaxf(_x, _y))
LC32_AOT_DEF_VEC_FP32_CMP(Eq32,     vceqq_f32,   _x == _y)
LC32_AOT_DEF_VEC_FP32_CMP(Gt32,     vcgtq_f32,   _x > _y)
LC32_AOT_DEF_VEC_FP32_CMP(Ge32,     vcgeq_f32,   _x >= _y)

#undef LC32_AOT_DEF_VEC_FP32_BIN
#undef LC32_AOT_DEF_VEC_FP32_CMP

static inline void LC32AotVecFPSqrt32(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
#if defined(__aarch64__)
    const float32x4_t _va = vreinterpretq_f32_u64(LC32AotVecPackU64(a_lo, a_hi));
    LC32AotVecUnpackU64(vreinterpretq_u64_f32(vsqrtq_f32(_va)), o_lo, o_hi);
#else
    uint8_t _ab[16], _ob[16]; unsigned _i;
    LC32AotVecLoadBytes(_ab, a_lo, a_hi);
    for (_i = 0u; _i < 4u; ++_i) {
        uint32_t _au, _ru;
        memcpy(&_au, _ab + _i * 4u, 4);
        _ru = LC32AotF32ToU32(sqrtf(LC32AotU32ToF32(_au)));
        memcpy(_ob + _i * 4u, &_ru, 4);
    }
    LC32AotVecStoreBytes(_ob, o_lo, o_hi);
#endif
}

static inline void LC32AotVecFPMulAdd32(uint64_t add_lo, uint64_t add_hi,
                                        uint64_t a_lo, uint64_t a_hi,
                                        uint64_t b_lo, uint64_t b_hi,
                                        uint64_t* o_lo, uint64_t* o_hi) {
#if defined(__aarch64__)
    const float32x4_t _vadd = vreinterpretq_f32_u64(LC32AotVecPackU64(add_lo, add_hi));
    const float32x4_t _va = vreinterpretq_f32_u64(LC32AotVecPackU64(a_lo, a_hi));
    const float32x4_t _vb = vreinterpretq_f32_u64(LC32AotVecPackU64(b_lo, b_hi));
    LC32AotVecUnpackU64(vreinterpretq_u64_f32(vfmaq_f32(_vadd, _va, _vb)), o_lo, o_hi);
#else
    uint8_t _db[16], _ab[16], _bb[16], _ob[16]; unsigned _i;
    LC32AotVecLoadBytes(_db, add_lo, add_hi);
    LC32AotVecLoadBytes(_ab, a_lo, a_hi);
    LC32AotVecLoadBytes(_bb, b_lo, b_hi);
    for (_i = 0u; _i < 4u; ++_i) {
        uint32_t _du, _au, _bu, _ru;
        memcpy(&_du, _db + _i * 4u, 4);
        memcpy(&_au, _ab + _i * 4u, 4);
        memcpy(&_bu, _bb + _i * 4u, 4);
        _ru = LC32AotF32ToU32(fmaf(LC32AotU32ToF32(_au), LC32AotU32ToF32(_bu), LC32AotU32ToF32(_du)));
        memcpy(_ob + _i * 4u, &_ru, 4);
    }
    LC32AotVecStoreBytes(_ob, o_lo, o_hi);
#endif
}

static inline void LC32AotVecFPFromS32(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
#if defined(__aarch64__)
    const int32x4_t _va = vreinterpretq_s32_u64(LC32AotVecPackU64(a_lo, a_hi));
    LC32AotVecUnpackU64(vreinterpretq_u64_f32(vcvtq_f32_s32(_va)), o_lo, o_hi);
#else
    uint8_t _ab[16], _ob[16]; unsigned _i;
    LC32AotVecLoadBytes(_ab, a_lo, a_hi);
    for (_i = 0u; _i < 4u; ++_i) {
        uint32_t _au, _ru; memcpy(&_au, _ab + _i * 4u, 4);
        _ru = LC32AotFPFixedS32ToSingle(_au);
        memcpy(_ob + _i * 4u, &_ru, 4);
    }
    LC32AotVecStoreBytes(_ob, o_lo, o_hi);
#endif
}

static inline void LC32AotVecFPFromU32(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
#if defined(__aarch64__)
    const uint32x4_t _va = vreinterpretq_u32_u64(LC32AotVecPackU64(a_lo, a_hi));
    LC32AotVecUnpackU64(vreinterpretq_u64_f32(vcvtq_f32_u32(_va)), o_lo, o_hi);
#else
    uint8_t _ab[16], _ob[16]; unsigned _i;
    LC32AotVecLoadBytes(_ab, a_lo, a_hi);
    for (_i = 0u; _i < 4u; ++_i) {
        uint32_t _au, _ru; memcpy(&_au, _ab + _i * 4u, 4);
        _ru = LC32AotFPFixedU32ToSingle(_au);
        memcpy(_ob + _i * 4u, &_ru, 4);
    }
    LC32AotVecStoreBytes(_ob, o_lo, o_hi);
#endif
}

static inline void LC32AotVecFPToS32(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
#if defined(__aarch64__)
    const float32x4_t _va = vreinterpretq_f32_u64(LC32AotVecPackU64(a_lo, a_hi));
    LC32AotVecUnpackU64(vreinterpretq_u64_s32(vcvtq_s32_f32(_va)), o_lo, o_hi);
#else
    uint8_t _ab[16], _ob[16]; unsigned _i;
    LC32AotVecLoadBytes(_ab, a_lo, a_hi);
    for (_i = 0u; _i < 4u; ++_i) {
        uint32_t _au, _ru; memcpy(&_au, _ab + _i * 4u, 4);
        _ru = LC32AotFPSingleToFixedS32(_au);
        memcpy(_ob + _i * 4u, &_ru, 4);
    }
    LC32AotVecStoreBytes(_ob, o_lo, o_hi);
#endif
}

static inline void LC32AotVecFPToU32(uint64_t a_lo, uint64_t a_hi, uint64_t* o_lo, uint64_t* o_hi) {
#if defined(__aarch64__)
    const float32x4_t _va = vreinterpretq_f32_u64(LC32AotVecPackU64(a_lo, a_hi));
    LC32AotVecUnpackU64(vreinterpretq_u64_u32(vcvtq_u32_f32(_va)), o_lo, o_hi);
#else
    uint8_t _ab[16], _ob[16]; unsigned _i;
    LC32AotVecLoadBytes(_ab, a_lo, a_hi);
    for (_i = 0u; _i < 4u; ++_i) {
        uint32_t _au, _ru; memcpy(&_au, _ab + _i * 4u, 4);
        _ru = LC32AotFPSingleToFixedU32(_au);
        memcpy(_ob + _i * 4u, &_ru, 4);
    }
    LC32AotVecStoreBytes(_ob, o_lo, o_hi);
#endif
}

#ifdef __cplusplus
}
#endif

#endif /* LC32_AOT_ABI_H */
