#ifndef _LC32_COMPAT_SYS_SBUF_H
#define _LC32_COMPAT_SYS_SBUF_H

#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct sbuf {
	char *s_buf;
	size_t s_size;
	size_t s_len;
	int s_error;
	int s_finished;
};

static inline struct sbuf *
sbuf_new_auto(void)
{
	struct sbuf *s;

	s = calloc(1, sizeof(*s));
	if (s == NULL)
		return (NULL);
	s->s_size = 128;
	s->s_buf = malloc(s->s_size);
	if (s->s_buf == NULL) {
		free(s);
		return (NULL);
	}
	s->s_buf[0] = '\0';
	return (s);
}

static inline int
sbuf_extend_(struct sbuf *s, size_t extra)
{
	size_t needed, newsize;
	char *nbuf;

	if (s == NULL || s->s_error != 0)
		return (-1);
	if (extra > SIZE_MAX - s->s_len - 1) {
		s->s_error = 1;
		return (-1);
	}
	needed = s->s_len + extra + 1;
	if (needed <= s->s_size)
		return (0);
	newsize = s->s_size ? s->s_size : 128;
	while (newsize < needed) {
		if (newsize > SIZE_MAX / 2) {
			newsize = needed;
			break;
		}
		newsize *= 2;
	}
	nbuf = realloc(s->s_buf, newsize);
	if (nbuf == NULL) {
		s->s_error = 1;
		return (-1);
	}
	s->s_buf = nbuf;
	s->s_size = newsize;
	return (0);
}

static inline int
sbuf_cat(struct sbuf *s, const char *str)
{
	size_t len;

	if (s == NULL || s->s_error != 0 || s->s_finished || str == NULL)
		return (-1);
	len = strlen(str);
	if (sbuf_extend_(s, len) != 0)
		return (-1);
	memcpy(s->s_buf + s->s_len, str, len);
	s->s_len += len;
	s->s_buf[s->s_len] = '\0';
	return (0);
}

static inline int
sbuf_printf(struct sbuf *s, const char *fmt, ...)
{
	va_list ap, ap_copy;
	int n;

	if (s == NULL || s->s_error != 0 || s->s_finished || fmt == NULL)
		return (-1);
	va_start(ap, fmt);
	va_copy(ap_copy, ap);
	n = vsnprintf(NULL, 0, fmt, ap_copy);
	va_end(ap_copy);
	if (n < 0 || sbuf_extend_(s, (size_t)n) != 0) {
		va_end(ap);
		s->s_error = 1;
		return (-1);
	}
	n = vsnprintf(s->s_buf + s->s_len, s->s_size - s->s_len, fmt, ap);
	va_end(ap);
	if (n < 0) {
		s->s_error = 1;
		return (-1);
	}
	s->s_len += (size_t)n;
	return (0);
}

static inline int
sbuf_finish(struct sbuf *s)
{
	if (s == NULL)
		return (-1);
	if (s->s_buf != NULL && s->s_size > 0)
		s->s_buf[s->s_len] = '\0';
	s->s_finished = 1;
	return (s->s_error ? -1 : 0);
}

static inline char *
sbuf_data(struct sbuf *s)
{
	if (s == NULL || s->s_buf == NULL)
		return ((char *)"");
	return (s->s_buf);
}

static inline ssize_t
sbuf_len(struct sbuf *s)
{
	if (s == NULL || s->s_error != 0)
		return (-1);
	return ((ssize_t)s->s_len);
}

static inline int
sbuf_error(struct sbuf *s)
{
	return (s == NULL ? -1 : s->s_error);
}

static inline void
sbuf_clear(struct sbuf *s)
{
	if (s == NULL)
		return;
	s->s_len = 0;
	s->s_error = 0;
	s->s_finished = 0;
	if (s->s_buf != NULL && s->s_size > 0)
		s->s_buf[0] = '\0';
}

static inline void
sbuf_delete(struct sbuf *s)
{
	if (s == NULL)
		return;
	free(s->s_buf);
	free(s);
}

#endif /* _LC32_COMPAT_SYS_SBUF_H */
