#ifndef _LC32_COMPAT_KENV_H
#define _LC32_COMPAT_KENV_H

#include <stdlib.h>
#include <string.h>

#define KENV_GET 0
#define KENV_SET 1
#define KENV_UNSET 2
#define KENV_DUMP 3

static inline int
kenv(int action, const char *name, char *value, int len)
{
	const char *env;
	size_t n;

	(void)name;
	if (action != KENV_GET || value == NULL || len <= 0)
		return (-1);
	env = getenv("LC32_XPC_TRACE");
	if (env == NULL || env[0] == '\0')
		return (-1);
	n = strlen(env);
	if (n >= (size_t)len)
		n = (size_t)len - 1;
	memcpy(value, env, n);
	value[n] = '\0';
	return ((int)n + 1);
}

#endif /* _LC32_COMPAT_KENV_H */
