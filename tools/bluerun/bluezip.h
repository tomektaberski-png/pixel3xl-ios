#ifndef BLUEZIP_H
#define BLUEZIP_H
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Unpack ZIP into DIR (which exists). Returns the number of files, or -1 with err filled in. */
int bluezip_extract(const char *zip, const char *dir, char *err, size_t errlen);
#ifdef __cplusplus
}
#endif
#endif
