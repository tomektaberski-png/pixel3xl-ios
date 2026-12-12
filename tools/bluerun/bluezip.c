/*
 * bluezip: unpack a .zip (an .ipa) into a directory, for blueinstall.m.
 * Stored and deflated entries, Unix modes and symlinks from the central
 * directory; no ZIP64 (an .ipa over 4 GiB is refused). Paths with ".." or a
 * leading "/" are refused. Plain C + zlib, so it also builds on Linux for tests:
 *
 *   cc -DBLUEZIP_MAIN -o bluezip bluezip.c -lz && ./bluezip app.ipa outdir
 */
#include "bluezip.h"

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t le32(const uint8_t *p) { return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24; }

/* mkdir -p for every parent of path (path itself excluded) */
static int
mkparents(char *path)
{
	for (char *s = path + 1; *s; s++) {
		if (*s == '/') {
			*s = 0;
			int r = mkdir(path, 0755);
			*s = '/';
			if (r != 0 && errno != EEXIST) {
				return -1;
			}
		}
	}
	return 0;
}

static int
safe_name(const char *n, size_t len)
{
	if (len == 0 || n[0] == '/') {
		return 0;
	}
	for (size_t i = 0; i < len; i++) {
		if (n[i] == 0 || n[i] == '\\') {
			return 0;
		}
		if (n[i] == '.' && i + 1 < len && n[i + 1] == '.' && (i == 0 || n[i - 1] == '/') &&
		    (i + 2 == len || n[i + 2] == '/')) {
			return 0;
		}
	}
	return 1;
}

int
bluezip_extract(const char *zip, const char *dir, char *err, size_t errlen)
{
	int fd = open(zip, O_RDONLY);
	struct stat st;
	if (fd < 0 || fstat(fd, &st) != 0) {
		snprintf(err, errlen, "%s: %s", zip, strerror(errno));
		if (fd >= 0) close(fd);
		return -1;
	}
	size_t size = (size_t)st.st_size;
	if (size < 22) {
		snprintf(err, errlen, "%s: too small for a zip", zip);
		close(fd);
		return -1;
	}
	const uint8_t *z = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
	close(fd);
	if (z == MAP_FAILED) {
		snprintf(err, errlen, "%s: mmap: %s", zip, strerror(errno));
		return -1;
	}
	int ret = -1, files = 0;
	/* End of central directory: the last 22..65557 bytes */
	const uint8_t *eocd = NULL;
	for (size_t i = size - 22;; i--) {
		if (le32(z + i) == 0x06054b50) {
			eocd = z + i;
			break;
		}
		if (i == 0 || size - i > 22 + 65535) {
			break;
		}
	}
	if (eocd == NULL) {
		snprintf(err, errlen, "not a zip (no end record)");
		goto out;
	}
	uint32_t n = le16(eocd + 10), cdsize = le32(eocd + 12), cdoff = le32(eocd + 16);
	if (n == 0xffff || cdoff == 0xffffffffu || (uint64_t)cdoff + cdsize > size) {
		snprintf(err, errlen, "ZIP64 or broken central directory: not supported");
		goto out;
	}
	const uint8_t *c = z + cdoff, *cend = z + cdoff + cdsize;
	char path[4096];
	for (uint32_t k = 0; k < n; k++) {
		if (c + 46 > cend || le32(c) != 0x02014b50) {
			snprintf(err, errlen, "entry %u: bad central header", k);
			goto out;
		}
		uint16_t made = le16(c + 4), flags = le16(c + 8), method = le16(c + 10);
		uint32_t csize = le32(c + 20), usize = le32(c + 24);
		uint16_t nlen = le16(c + 28), xlen = le16(c + 30), clen = le16(c + 32);
		uint32_t attr = le32(c + 38), loff = le32(c + 42);
		const char *name = (const char *)c + 46;
		c += 46 + nlen + xlen + clen;
		if (c > cend) {
			snprintf(err, errlen, "entry %u: header runs past the directory", k);
			goto out;
		}
		if (!safe_name(name, nlen) || strlen(dir) + 1 + nlen + 1 > sizeof(path)) {
			snprintf(err, errlen, "entry %u: unsafe or too long name %.*s", k, (int)nlen, name);
			goto out;
		}
		if (flags & 1) {
			snprintf(err, errlen, "%.*s: encrypted zip entry", (int)nlen, name);
			goto out;
		}
		snprintf(path, sizeof(path), "%s/%.*s", dir, (int)nlen, name);
		if (mkparents(path) != 0) {
			snprintf(err, errlen, "%s: mkdir: %s", path, strerror(errno));
			goto out;
		}
		if (name[nlen - 1] == '/') {
			if (mkdir(path, 0755) != 0 && errno != EEXIST) {
				snprintf(err, errlen, "%s: %s", path, strerror(errno));
				goto out;
			}
			continue;
		}
		if ((uint64_t)loff + 30 > size || le32(z + loff) != 0x04034b50) {
			snprintf(err, errlen, "%s: bad local header", path);
			goto out;
		}
		uint64_t doff = (uint64_t)loff + 30 + le16(z + loff + 26) + le16(z + loff + 28);
		if (doff + csize > size) {
			snprintf(err, errlen, "%s: data runs past the file", path);
			goto out;
		}
		const uint8_t *data = z + doff;
		uint8_t *buf = malloc(usize ? usize : 1);
		if (buf == NULL) {
			snprintf(err, errlen, "%s: out of memory (%u bytes)", path, usize);
			goto out;
		}
		if (method == 0) {
			if (csize != usize) {
				free(buf);
				snprintf(err, errlen, "%s: stored sizes differ", path);
				goto out;
			}
			memcpy(buf, data, usize);
		} else if (method == 8) {
			z_stream s;
			memset(&s, 0, sizeof(s));
			if (inflateInit2(&s, -15) != Z_OK) {
				free(buf);
				snprintf(err, errlen, "%s: inflateInit failed", path);
				goto out;
			}
			s.next_in = (Bytef *)data;
			s.avail_in = csize;
			s.next_out = buf;
			s.avail_out = usize;
			int r = inflate(&s, Z_FINISH);
			inflateEnd(&s);
			if (r != Z_STREAM_END || s.total_out != usize) {
				free(buf);
				snprintf(err, errlen, "%s: inflate failed (%d)", path, r);
				goto out;
			}
		} else {
			free(buf);
			snprintf(err, errlen, "%s: compression method %u not supported", path, method);
			goto out;
		}
		if (crc32(0, buf, usize) != le32(c - nlen - xlen - clen - 46 + 16)) {
			free(buf);
			snprintf(err, errlen, "%s: CRC mismatch", path);
			goto out;
		}
		mode_t mode = (made >> 8) == 3 ? (mode_t)(attr >> 16) : 0;
		if (S_ISLNK(mode)) {
			char target[1024];
			if (usize >= sizeof(target)) {
				free(buf);
				snprintf(err, errlen, "%s: symlink target too long", path);
				goto out;
			}
			memcpy(target, buf, usize);
			target[usize] = 0;
			if (strlen(target) != usize || !safe_name(target, usize)) {
				free(buf);
				snprintf(err, errlen, "%s: symlink to %s (absolute or with ..) refused", path, target);
				goto out;
			}
			(void)unlink(path);
			if (symlink(target, path) != 0) {
				free(buf);
				snprintf(err, errlen, "%s: symlink: %s", path, strerror(errno));
				goto out;
			}
		} else {
			mode_t perm = (mode & 0777) ? (mode & 0777) : 0644;
			perm |= 0600;
			(void)unlink(path);
			int o = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, perm);
			if (o < 0 || write(o, buf, usize) != (ssize_t)usize) {
				free(buf);
				snprintf(err, errlen, "%s: write: %s", path, strerror(errno));
				if (o >= 0) close(o);
				goto out;
			}
			(void)fchmod(o, perm);
			close(o);
		}
		free(buf);
		files++;
	}
	ret = files;
out:
	munmap((void *)z, size);
	return ret;
}

#ifdef BLUEZIP_MAIN
int
main(int argc, char **argv)
{
	char err[512];
	if (argc != 3) {
		fprintf(stderr, "usage: bluezip ZIP DIR\n");
		return 2;
	}
	(void)mkdir(argv[2], 0755);
	int n = bluezip_extract(argv[1], argv[2], err, sizeof(err));
	if (n < 0) {
		fprintf(stderr, "bluezip: %s\n", err);
		return 1;
	}
	printf("%d files\n", n);
	return 0;
}
#endif
