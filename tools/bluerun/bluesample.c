/*
 * bluesample - where a process spends its time: samples every thread's stack.
 *
 *   bluesample NAME|PID [SECONDS] [INTERVAL_MS]     (defaults 5 s, 2 ms)
 *
 * Every INTERVAL_MS it reads each thread's state (thread_get_state stops the thread
 * for the read) and walks its frame pointers. It prints raw lines; the Mac side
 * (tools/bluesample-report.py) names the addresses from the iOS 16.7 shared cache's
 * symbols and prints the hottest functions and stacks:
 *
 *   U <cache uuid> <cache slide> <cache start> <cache size>
 *   I <load address> <path>                    every image of the target
 *   T <thread id> <name>
 *   S <tick> <thread id> <R|W> <pc> <lr> <return addresses...>    R = was running
 *   Y <address> <symbol address> <symbol> <image>     the nearest exported symbol of
 *                                                     each shared-cache address seen
 * The whole shared cache is mapped at the same address in every process, so each
 * library's symbol table is read here, in this process's own mapping, without
 * loading it; the report adds the cache's local symbols (the .symbols file).
 *
 * Copyright (c) 2026 pixel3-ios. MIT licence.
 */
#include <dlfcn.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <uuid/uuid.h>

/* libproc is not in the iPhoneOS SDK */
int proc_listallpids(void *buffer, int buffersize);
int proc_name(int pid, void *buffer, uint32_t buffersize);
#define PROC_PIDTHREADID64INFO 15
struct proc_threadinfo {
	uint64_t pth_user_time, pth_system_time;
	int32_t pth_cpu_usage, pth_policy, pth_run_state, pth_flags, pth_sleep_time, pth_curpri, pth_priority,
	    pth_maxpriority;
	char pth_name[64];
};
int proc_pidinfo(int pid, int flavor, uint64_t arg, void *buffer, int buffersize);
const void *_dyld_get_shared_cache_range(size_t *length);
bool _dyld_get_shared_cache_uuid(uuid_t uuid);
kern_return_t mach_vm_read_overwrite(vm_map_t, mach_vm_address_t, mach_vm_size_t, mach_vm_address_t, mach_vm_size_t *);
kern_return_t task_read_for_pid(mach_port_t, int, mach_port_t *);
struct dyld_shared_cache_dylib_text_info {
	uint64_t version, loadAddressUnslid, textSegmentSize;
	uuid_t dylibUuid;
	const char *path;
	uint64_t textSegmentOffset;
};
int dyld_shared_cache_iterate_text(const uuid_t, void (^)(const struct dyld_shared_cache_dylib_text_info *));

#define DEPTH 64
#define MAXSEEN (1 << 18)

static uint64_t seen[MAXSEEN];
static unsigned nseen;
static uintptr_t cache_lo, cache_hi;

static void
note(uint64_t a)
{
	if (a < cache_lo || a >= cache_hi)
		return;
	/* open addressing, no deletes */
	unsigned h = (unsigned)((a * 0x9e3779b97f4a7c15ull) >> 46) & (MAXSEEN - 1);
	while (seen[h]) {
		if (seen[h] == a)
			return;
		h = (h + 1) & (MAXSEEN - 1);
	}
	if (nseen < MAXSEEN / 2) {
		seen[h] = a;
		nseen++;
	}
}

static int
readmem(task_t t, uint64_t addr, void *out, size_t n)
{
	mach_vm_size_t got = 0;
	return mach_vm_read_overwrite(t, addr, n, (mach_vm_address_t)out, &got) == KERN_SUCCESS && got == n;
}

static int
find_pid(const char *name)
{
	char *end;
	long v = strtol(name, &end, 10);
	if (*name && !*end)
		return (int)v;
	static int pids[4096];
	int n = proc_listallpids(pids, sizeof pids);
	for (int i = 0; i < n; i++) {
		char nm[256] = "";
		if (proc_name(pids[i], nm, sizeof nm) > 0 && !strcmp(nm, name))
			return pids[i];
	}
	return -1;
}

static void
images(task_t t)
{
	struct task_dyld_info di;
	mach_msg_type_number_t cnt = TASK_DYLD_INFO_COUNT;
	if (task_info(t, TASK_DYLD_INFO, (task_info_t)&di, &cnt) != KERN_SUCCESS)
		return;
	struct dyld_all_image_infos all;
	if (!readmem(t, di.all_image_info_addr, &all, sizeof all))
		return;
	for (uint32_t i = 0; i < all.infoArrayCount; i++) {
		struct dyld_image_info ii;
		char path[1024] = "";
		if (!readmem(t, (uint64_t)(uintptr_t)all.infoArray + i * sizeof ii, &ii, sizeof ii))
			continue;
		for (size_t k = 0; k < sizeof path - 1; k += 64) {
			if (!readmem(t, (uint64_t)(uintptr_t)ii.imageFilePath + k, path + k, 64))
				break;
			if (memchr(path + k, 0, 64))
				break;
		}
		path[sizeof path - 1] = 0;
		printf("I %#llx %s\n", (unsigned long long)(uintptr_t)ii.imageLoadAddress, path);
	}
}

static int
cmp64(const void *a, const void *b)
{
	uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
	return x < y ? -1 : x > y;
}

/* For each shared-cache address seen, the nearest symbol at or below it in its library's
 * own symbol table (exported names; the cache moved the local ones to .symbols). */
static void
symbols(const uuid_t cache, uint64_t slide)
{
	static uint64_t a[MAXSEEN / 2];
	unsigned n = 0;
	for (unsigned h = 0; h < MAXSEEN; h++)
		if (seen[h])
			a[n++] = seen[h];
	qsort(a, n, sizeof a[0], cmp64);
	uint64_t *pa = a;
	unsigned *pn = &n;
	dyld_shared_cache_iterate_text(cache, ^(const struct dyld_shared_cache_dylib_text_info *im) {
		uint64_t lo = im->loadAddressUnslid + slide, hi = lo + im->textSegmentSize;
		/* first address >= lo */
		unsigned l = 0, r = *pn;
		while (l < r) {
			unsigned m = (l + r) / 2;
			if (pa[m] < lo)
				l = m + 1;
			else
				r = m;
		}
		if (l == *pn || pa[l] >= hi)
			return;
		const struct mach_header_64 *mh = (const struct mach_header_64 *)(uintptr_t)lo;
		if (mh->magic != MH_MAGIC_64)
			return;
		const struct symtab_command *sy = NULL;
		const struct segment_command_64 *le = NULL;
		const struct load_command *lc = (const struct load_command *)(mh + 1);
		for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const struct load_command *)((const char *)lc + lc->cmdsize)) {
			if (lc->cmd == LC_SYMTAB)
				sy = (const struct symtab_command *)lc;
			else if (lc->cmd == LC_SEGMENT_64 && !strcmp(((const struct segment_command_64 *)lc)->segname, "__LINKEDIT"))
				le = (const struct segment_command_64 *)lc;
		}
		if (!sy || !le)
			return;
		const char *base = (const char *)(uintptr_t)(le->vmaddr + slide - le->fileoff);
		const struct nlist_64 *nl = (const struct nlist_64 *)(base + sy->symoff);
		const char *str = base + sy->stroff;
		for (unsigned k = l; k < *pn && pa[k] < hi; k++) {
			uint64_t want = pa[k] - slide, best = 0;
			const char *name = NULL;
			for (uint32_t j = 0; j < sy->nsyms; j++) {
				if ((nl[j].n_type & N_STAB) || (nl[j].n_type & N_TYPE) != N_SECT)
					continue;
				if (nl[j].n_value <= want && nl[j].n_value > best && nl[j].n_un.n_strx < sy->strsize) {
					best = nl[j].n_value;
					name = str + nl[j].n_un.n_strx;
				}
			}
			if (name)
				printf("Y %#llx %#llx %s %s\n", (unsigned long long)pa[k], (unsigned long long)(best + slide),
				    name, im->path);
			else
				printf("Y %#llx 0 ? %s\n", (unsigned long long)pa[k], im->path);
		}
	});
}

int
main(int argc, char **argv)
{
	if (argc < 2) {
		fprintf(stderr, "usage: bluesample NAME|PID [SECONDS] [INTERVAL_MS]\n");
		return 2;
	}
	double secs = argc > 2 ? atof(argv[2]) : 5, ms = argc > 3 ? atof(argv[3]) : 2;
	int pid = find_pid(argv[1]);
	if (pid <= 0) {
		fprintf(stderr, "bluesample: no process %s\n", argv[1]);
		return 1;
	}
	task_t t = MACH_PORT_NULL;
	kern_return_t kr = task_for_pid(mach_task_self(), pid, &t);
	if (kr != KERN_SUCCESS)
		kr = task_read_for_pid(mach_task_self(), pid, &t);
	if (kr != KERN_SUCCESS) {
		fprintf(stderr, "bluesample: no task port for %d: %s\n", pid, mach_error_string(kr));
		return 1;
	}
	size_t clen = 0;
	cache_lo = (uintptr_t)_dyld_get_shared_cache_range(&clen);
	cache_hi = cache_lo + clen;
	uuid_t u;
	char us[40] = "?";
	if (_dyld_get_shared_cache_uuid(u))
		uuid_unparse_upper(u, us);
	/* slide = actual start - the cache's unslid start (0x180000000 on arm64 iOS 16) */
	printf("U %s %#llx %#llx %#llx\n", us, (unsigned long long)(cache_lo - 0x180000000ull),
	    (unsigned long long)cache_lo, (unsigned long long)clen);
	images(t);

	mach_timebase_info_data_t tb;
	mach_timebase_info(&tb);
	uint64_t period = (uint64_t)(ms * 1e6 * tb.denom / tb.numer);
	uint64_t end = mach_absolute_time() + (uint64_t)(secs * 1e9 * tb.denom / tb.numer);
	uint64_t named[512];
	unsigned nnamed = 0, ticks = 0, stacks = 0;
	for (uint64_t next = mach_absolute_time(); mach_absolute_time() < end; next += period) {
		thread_act_array_t th;
		mach_msg_type_number_t nth = 0;
		if (task_threads(t, &th, &nth) != KERN_SUCCESS)
			break;
		for (mach_msg_type_number_t i = 0; i < nth; i++) {
			struct thread_identifier_info id;
			mach_msg_type_number_t c = THREAD_IDENTIFIER_INFO_COUNT;
			if (thread_info(th[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&id, &c) != KERN_SUCCESS)
				goto next;
			struct thread_basic_info bi;
			c = THREAD_BASIC_INFO_COUNT;
			if (thread_info(th[i], THREAD_BASIC_INFO, (thread_info_t)&bi, &c) != KERN_SUCCESS)
				goto next;
			unsigned k;
			for (k = 0; k < nnamed && named[k] != id.thread_id; k++)
				;
			if (k == nnamed && nnamed < 512) {
				struct proc_threadinfo pt = { 0 };
				named[nnamed++] = id.thread_id;
				proc_pidinfo(pid, PROC_PIDTHREADID64INFO, id.thread_handle, &pt, sizeof pt);
				printf("T %llu %s\n", (unsigned long long)id.thread_id, pt.pth_name[0] ? pt.pth_name : "-");
			}
			/* the main thread always (blocked or not); the others only while running */
			int running = bi.run_state == TH_STATE_RUNNING;
			if (!running && i != 0)
				goto next;
			arm_thread_state64_t st;
			c = ARM_THREAD_STATE64_COUNT;
			if (thread_get_state(th[i], ARM_THREAD_STATE64, (thread_state_t)&st, &c) != KERN_SUCCESS)
				goto next;
			uint64_t pc = arm_thread_state64_get_pc(st), lr = arm_thread_state64_get_lr(st);
			uint64_t fp = arm_thread_state64_get_fp(st);
			printf("S %u %llu %c %#llx %#llx", ticks, (unsigned long long)id.thread_id, running ? 'R' : 'W',
			    (unsigned long long)pc, (unsigned long long)lr);
			note(pc);
			note(lr);
			for (int d = 0; d < DEPTH && fp && !(fp & 7); d++) {
				uint64_t fr[2];
				if (!readmem(t, fp, fr, sizeof fr) || !fr[1])
					break;
				printf(" %#llx", (unsigned long long)fr[1]);
				note(fr[1]);
				if (fr[0] <= fp)
					break;
				fp = fr[0];
			}
			putchar('\n');
			stacks++;
		next:
			mach_port_deallocate(mach_task_self(), th[i]);
		}
		vm_deallocate(mach_task_self(), (vm_address_t)th, nth * sizeof(thread_act_t));
		ticks++;
		uint64_t now = mach_absolute_time();
		if (next + period > now)
			mach_wait_until(next + period);
		else
			next = now;
	}
	symbols(u, cache_lo - 0x180000000ull);
	fprintf(stderr, "bluesample: pid %d, %u ticks, %u stacks, %u cache addresses\n", pid, ticks, stacks, nseen);
	return 0;
}
