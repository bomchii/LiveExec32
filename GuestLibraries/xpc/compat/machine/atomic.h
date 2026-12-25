#ifndef _LC32_COMPAT_MACHINE_ATOMIC_H
#define _LC32_COMPAT_MACHINE_ATOMIC_H

#include <stdint.h>

/*
 * 64-bit safe wrappers for FreeBSD's <machine/atomic.h> using Clang's
 * __atomic_* builtins. xpc_connection.c passes volatile uint64_t * to
 * atomic_fetchadd_int(&conn->xc_last_id, 1), while xpc_misc.c passes
 * volatile uint32_t * to atomic_add_int / atomic_fetchadd_int.
 */
static inline uint32_t
_lc32_atomic_fetchadd_32(volatile uint32_t *p, int32_t v)
{
	return (__atomic_fetch_add(p, (uint32_t)v, __ATOMIC_SEQ_CST));
}

static inline uint64_t
_lc32_atomic_fetchadd_64(volatile uint64_t *p, int64_t v)
{
	return (__atomic_fetch_add(p, (uint64_t)v, __ATOMIC_SEQ_CST));
}

#define atomic_fetchadd_int(p, v) \
	__builtin_choose_expr(sizeof(*(p)) == 8, \
		_lc32_atomic_fetchadd_64((volatile uint64_t *)(p), (int64_t)(v)), \
		_lc32_atomic_fetchadd_32((volatile uint32_t *)(p), (int32_t)(v)))

#define atomic_add_int(p, v)		((void)atomic_fetchadd_int((p), (v)))
#define atomic_subtract_int(p, v)	((void)atomic_fetchadd_int((p), -(int64_t)(v)))
#define atomic_add_32(p, v)		((void)_lc32_atomic_fetchadd_32((volatile uint32_t *)(p), (int32_t)(v)))
#define atomic_add_64(p, v)		((void)_lc32_atomic_fetchadd_64((volatile uint64_t *)(p), (int64_t)(v)))
#define atomic_fetchadd_32(p, v)	_lc32_atomic_fetchadd_32((volatile uint32_t *)(p), (int32_t)(v))
#define atomic_fetchadd_64(p, v)	_lc32_atomic_fetchadd_64((volatile uint64_t *)(p), (int64_t)(v))

#define atomic_load_acq_int(p)		__atomic_load_n((p), __ATOMIC_ACQUIRE)
#define atomic_load_acq_32(p)		__atomic_load_n((volatile uint32_t *)(p), __ATOMIC_ACQUIRE)
#define atomic_load_acq_64(p)		__atomic_load_n((volatile uint64_t *)(p), __ATOMIC_ACQUIRE)
#define atomic_store_rel_int(p, v)	__atomic_store_n((p), (v), __ATOMIC_RELEASE)
#define atomic_store_rel_32(p, v)	__atomic_store_n((volatile uint32_t *)(p), (uint32_t)(v), __ATOMIC_RELEASE)
#define atomic_store_rel_64(p, v)	__atomic_store_n((volatile uint64_t *)(p), (uint64_t)(v), __ATOMIC_RELEASE)

#endif /* _LC32_COMPAT_MACHINE_ATOMIC_H */
