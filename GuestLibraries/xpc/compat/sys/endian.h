#ifndef _LC32_COMPAT_SYS_ENDIAN_H
#define _LC32_COMPAT_SYS_ENDIAN_H

#include <libkern/OSByteOrder.h>
#include <machine/endian.h>
#include <stdint.h>
#include <string.h>

#ifndef htobe16
#define htobe16(x)	OSSwapHostToBigInt16(x)
#endif
#ifndef htobe32
#define htobe32(x)	OSSwapHostToBigInt32(x)
#endif
#ifndef htobe64
#define htobe64(x)	OSSwapHostToBigInt64(x)
#endif
#ifndef htole16
#define htole16(x)	OSSwapHostToLittleInt16(x)
#endif
#ifndef htole32
#define htole32(x)	OSSwapHostToLittleInt32(x)
#endif
#ifndef htole64
#define htole64(x)	OSSwapHostToLittleInt64(x)
#endif

#ifndef be16toh
#define be16toh(x)	OSSwapBigToHostInt16(x)
#endif
#ifndef be32toh
#define be32toh(x)	OSSwapBigToHostInt32(x)
#endif
#ifndef be64toh
#define be64toh(x)	OSSwapBigToHostInt64(x)
#endif
#ifndef le16toh
#define le16toh(x)	OSSwapLittleToHostInt16(x)
#endif
#ifndef le32toh
#define le32toh(x)	OSSwapLittleToHostInt32(x)
#endif
#ifndef le64toh
#define le64toh(x)	OSSwapLittleToHostInt64(x)
#endif

static inline uint16_t
be16dec(const void *pp)
{
	uint16_t v;
	memcpy(&v, pp, sizeof(v));
	return (OSSwapBigToHostInt16(v));
}

static inline uint32_t
be32dec(const void *pp)
{
	uint32_t v;
	memcpy(&v, pp, sizeof(v));
	return (OSSwapBigToHostInt32(v));
}

static inline uint64_t
be64dec(const void *pp)
{
	uint64_t v;
	memcpy(&v, pp, sizeof(v));
	return (OSSwapBigToHostInt64(v));
}

static inline uint16_t
le16dec(const void *pp)
{
	uint16_t v;
	memcpy(&v, pp, sizeof(v));
	return (OSSwapLittleToHostInt16(v));
}

static inline uint32_t
le32dec(const void *pp)
{
	uint32_t v;
	memcpy(&v, pp, sizeof(v));
	return (OSSwapLittleToHostInt32(v));
}

static inline uint64_t
le64dec(const void *pp)
{
	uint64_t v;
	memcpy(&v, pp, sizeof(v));
	return (OSSwapLittleToHostInt64(v));
}

static inline void
be16enc(void *pp, uint16_t u)
{
	uint16_t v = OSSwapHostToBigInt16(u);
	memcpy(pp, &v, sizeof(v));
}

static inline void
be32enc(void *pp, uint32_t u)
{
	uint32_t v = OSSwapHostToBigInt32(u);
	memcpy(pp, &v, sizeof(v));
}

static inline void
be64enc(void *pp, uint64_t u)
{
	uint64_t v = OSSwapHostToBigInt64(u);
	memcpy(pp, &v, sizeof(v));
}

static inline void
le16enc(void *pp, uint16_t u)
{
	uint16_t v = OSSwapHostToLittleInt16(u);
	memcpy(pp, &v, sizeof(v));
}

static inline void
le32enc(void *pp, uint32_t u)
{
	uint32_t v = OSSwapHostToLittleInt32(u);
	memcpy(pp, &v, sizeof(v));
}

static inline void
le64enc(void *pp, uint64_t u)
{
	uint64_t v = OSSwapHostToLittleInt64(u);
	memcpy(pp, &v, sizeof(v));
}

#endif /* _LC32_COMPAT_SYS_ENDIAN_H */
