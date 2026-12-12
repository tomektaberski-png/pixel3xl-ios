/*
 * bluetar: unpack a plain (uncompressed) tar on the phone, which has no tar.
 * For the Procursus bootstrap (tools/jailbreak.sh decompresses the .zst on the
 * computer first) and other root-made archives.
 *
 *   bluetar ARCHIVE.tar [DESTDIR]     (DESTDIR default "/")
 *
 * ustar, GNU long names/links ('L', 'K') and pax 'path' / 'linkpath'. Types:
 * file, directory, symlink, hard link. Modes (setuid included), owner and
 * group (numeric, when run as root) and mtimes are kept. Names with ".." are
 * refused; the last component is never followed if it is a symlink (an
 * existing one is replaced). Directory modes are set at the end, so a
 * read-only directory still gets its contents.
 *
 * Also builds on Linux for tests: cc -o bluetar bluetar.c
 */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#define BLK 512

struct dirfix {
	char *path;
	mode_t mode;
	uid_t uid;
	gid_t gid;
	time_t mtime;
};

static struct dirfix *dirs;
static size_t ndirs, capdirs;
static int am_root;

static uint64_t
octal(const char *p, size_t n)
{
	/* GNU base-256 for big values */
	if ((unsigned char)p[0] & 0x80) {
		uint64_t v = (unsigned char)p[0] & 0x7f;
		for (size_t i = 1; i < n; i++) {
			v = v << 8 | (unsigned char)p[i];
		}
		return v;
	}
	uint64_t v = 0;
	size_t i = 0;
	while (i < n && (p[i] == ' ' || p[i] == 0)) {
		i++;
	}
	for (; i < n && p[i] >= '0' && p[i] <= '7'; i++) {
		v = v * 8 + (uint64_t)(p[i] - '0');
	}
	return v;
}

static int
readall(int fd, void *buf, size_t n)
{
	uint8_t *b = buf;
	while (n > 0) {
		ssize_t r = read(fd, b, n);
		if (r <= 0) {
			return -1;
		}
		b += r;
		n -= (size_t)r;
	}
	return 0;
}

/* read SIZE bytes (padded to 512) into a new string */
static char *
readstr(int fd, uint64_t size)
{
	if (size > (1u << 20)) {
		return NULL;
	}
	uint64_t padded = (size + BLK - 1) / BLK * BLK;
	char *s = malloc(padded + 1);
	if (s == NULL || readall(fd, s, padded) != 0) {
		free(s);
		return NULL;
	}
	s[size] = 0;
	return s;
}

static int
skip(int fd, uint64_t size)
{
	uint64_t padded = (size + BLK - 1) / BLK * BLK;
	if (lseek(fd, (off_t)padded, SEEK_CUR) >= 0) {
		return 0;
	}
	char b[BLK];
	for (uint64_t i = 0; i < padded; i += BLK) {
		if (readall(fd, b, BLK) != 0) {
			return -1;
		}
	}
	return 0;
}

static int
bad_name(const char *n)
{
	for (const char *p = n; *p; p++) {
		if (p[0] == '.' && p[1] == '.' && (p == n || p[-1] == '/') && (p[2] == 0 || p[2] == '/')) {
			return 1;
		}
	}
	return 0;
}

static void
mkparents(char *path)
{
	for (char *s = path + 1; *s; s++) {
		if (*s == '/') {
			*s = 0;
			(void)mkdir(path, 0755);
			*s = '/';
		}
	}
}

/* pax extended header: keep path and linkpath */
static void
pax(char *rec, char **path, char **link)
{
	char *p = rec;
	while (*p) {
		char *sp = strchr(p, ' ');
		long len = strtol(p, NULL, 10);
		if (sp == NULL || len <= 0) {
			return;
		}
		char *kv = sp + 1, *end = p + len;
		char *eq = strchr(kv, '=');
		if (eq != NULL && eq < end) {
			size_t vl = (size_t)(end - eq - 2);
			if (strncmp(kv, "path=", 5) == 0) {
				free(*path);
				*path = strndup(eq + 1, vl);
			} else if (strncmp(kv, "linkpath=", 9) == 0) {
				free(*link);
				*link = strndup(eq + 1, vl);
			}
		}
		p = end;
	}
}

int
main(int argc, char **argv)
{
	if (argc < 2 || argc > 3) {
		fprintf(stderr, "usage: bluetar ARCHIVE.tar [DESTDIR]\n");
		return 2;
	}
	const char *dest = argc == 3 ? argv[2] : "/";
	int fd = open(argv[1], O_RDONLY);
	if (fd < 0) {
		fprintf(stderr, "bluetar: %s: %s\n", argv[1], strerror(errno));
		return 1;
	}
	am_root = geteuid() == 0;
	umask(0);
	char *longname = NULL, *longlink = NULL;
	unsigned files = 0, ndir = 0, links = 0, errs = 0;
	uint8_t h[BLK];
	int zeros = 0;
	for (;;) {
		if (readall(fd, h, BLK) != 0) {
			break;
		}
		int allzero = 1;
		for (int i = 0; i < BLK; i++) {
			if (h[i]) {
				allzero = 0;
				break;
			}
		}
		if (allzero) {
			if (++zeros == 2) {
				break;
			}
			continue;
		}
		zeros = 0;
		unsigned sum = 0;
		for (int i = 0; i < BLK; i++) {
			sum += (i >= 148 && i < 156) ? ' ' : h[i];
		}
		if (sum != (unsigned)octal((char *)h + 148, 8)) {
			fprintf(stderr, "bluetar: bad header checksum\n");
			errs++;
			break;
		}
		char type = (char)h[156];
		uint64_t size = octal((char *)h + 124, 12);
		if (type == 'L' || type == 'K') {
			char *s = readstr(fd, size);
			if (s == NULL) {
				errs++;
				break;
			}
			if (type == 'L') {
				free(longname);
				longname = s;
			} else {
				free(longlink);
				longlink = s;
			}
			continue;
		}
		if (type == 'x') {
			char *s = readstr(fd, size);
			if (s == NULL) {
				errs++;
				break;
			}
			pax(s, &longname, &longlink);
			free(s);
			continue;
		}
		if (type == 'g') {
			(void)skip(fd, size);
			continue;
		}
		char name[512], lname[101];
		if (longname != NULL) {
			snprintf(name, sizeof(name), "%s", longname);
		} else if (memcmp(h + 257, "ustar", 5) == 0 && h[345]) {
			snprintf(name, sizeof(name), "%.155s/%.100s", (char *)h + 345, (char *)h);
		} else {
			snprintf(name, sizeof(name), "%.100s", (char *)h);
		}
		snprintf(lname, sizeof(lname), "%.100s", (char *)h + 157);
		const char *ltarget = longlink != NULL ? longlink : lname;
		mode_t mode = (mode_t)octal((char *)h + 100, 8) & 07777;
		uid_t uid = (uid_t)octal((char *)h + 108, 8);
		gid_t gid = (gid_t)octal((char *)h + 116, 8);
		time_t mtime = (time_t)octal((char *)h + 136, 12);

		const char *rel = name;
		while (rel[0] == '.' && rel[1] == '/') {
			rel += 2;
		}
		while (rel[0] == '/') {
			rel++;
		}
		char path[1200];
		snprintf(path, sizeof(path), "%s/%s", strcmp(dest, "/") == 0 ? "" : dest, rel);
		size_t pl = strlen(path);
		while (pl > 1 && path[pl - 1] == '/') {
			path[--pl] = 0;
		}
		int ok = 1;
		if (bad_name(rel)) {
			fprintf(stderr, "bluetar: %s: name with .. refused\n", name);
			ok = 0;
			if (type == '0' || type == 0) {
				(void)skip(fd, size);
			}
		} else if (*rel == 0 || pl == 0) {
			/* "./": the destination itself */
		} else {
			mkparents(path);
			if (type == '5') {
				struct stat st, target;
				if (lstat(path, &st) == 0 && S_ISLNK(st.st_mode) && stat(path, &target) == 0 &&
				    S_ISDIR(target.st_mode)) {
					/* a symlink to a directory (iOS: /var -> private/var) stays: unpack through it */
					goto next;
				}
				if (lstat(path, &st) == 0 && !S_ISDIR(st.st_mode)) {
					(void)unlink(path);
				}
				if (mkdir(path, 0700) != 0 && errno != EEXIST) {
					fprintf(stderr, "bluetar: mkdir %s: %s\n", path, strerror(errno));
					ok = 0;
				} else {
					if (ndirs == capdirs) {
						capdirs = capdirs ? capdirs * 2 : 256;
						dirs = realloc(dirs, capdirs * sizeof(*dirs));
					}
					dirs[ndirs++] = (struct dirfix){ strdup(path), mode, uid, gid, mtime };
					ndir++;
				}
			} else if (type == '2') {
				(void)unlink(path);
				if (symlink(ltarget, path) != 0) {
					fprintf(stderr, "bluetar: symlink %s: %s\n", path, strerror(errno));
					ok = 0;
				} else {
					if (am_root) {
						(void)lchown(path, uid, gid);
					}
					links++;
				}
			} else if (type == '1') {
				char target[1200];
				const char *lrel = ltarget;
				while (lrel[0] == '.' && lrel[1] == '/') {
					lrel += 2;
				}
				snprintf(target, sizeof(target), "%s/%s", strcmp(dest, "/") == 0 ? "" : dest, lrel);
				(void)unlink(path);
				if (bad_name(lrel) || link(target, path) != 0) {
					fprintf(stderr, "bluetar: hard link %s -> %s: %s\n", path, target, strerror(errno));
					ok = 0;
				} else {
					links++;
				}
			} else if (type == '0' || type == 0 || type == '7') {
				(void)unlink(path);
				int o = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
				if (o < 0) {
					fprintf(stderr, "bluetar: %s: %s\n", path, strerror(errno));
					(void)skip(fd, size);
					ok = 0;
				} else {
					char buf[65536];
					uint64_t left = size;
					while (left > 0 && ok) {
						size_t n = left < sizeof(buf) ? (size_t)left : sizeof(buf);
						if (readall(fd, buf, n) != 0 || write(o, buf, n) != (ssize_t)n) {
							fprintf(stderr, "bluetar: %s: short read or write\n", path);
							ok = 0;
							errs++;
						}
						left -= n;
					}
					if (size % BLK) {
						char pad[BLK];
						(void)readall(fd, pad, BLK - size % BLK);
					}
					if (am_root) {
						(void)fchown(o, uid, gid);
					}
					(void)fchmod(o, mode);  /* after chown: chown clears setuid */
					struct timeval tv[2] = { { mtime, 0 }, { mtime, 0 } };
					(void)futimes(o, tv);
					close(o);
					if (!ok) {
						break;
					}
					files++;
				}
			} else {
				fprintf(stderr, "bluetar: %s: type '%c' skipped\n", name, type ? type : '0');
				(void)skip(fd, size);
			}
		}
		if (!ok) {
			errs++;
		}
next:
		free(longname);
		free(longlink);
		longname = longlink = NULL;
	}
	for (size_t i = ndirs; i-- > 0;) {
		if (am_root) {
			(void)chown(dirs[i].path, dirs[i].uid, dirs[i].gid);
		}
		(void)chmod(dirs[i].path, dirs[i].mode);
		struct timeval tv[2] = { { dirs[i].mtime, 0 }, { dirs[i].mtime, 0 } };
		(void)utimes(dirs[i].path, tv);
	}
	printf("bluetar: %u files, %u directories, %u links, %u errors\n", files, ndir, links, errs);
	return errs ? 1 : 0;
}
