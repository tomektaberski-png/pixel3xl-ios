/*
 * bluetweaktest: the smallest ElleKit tweak, to check tweak injection end to end
 * (kernel 0998 bluetweaks -> ElleKit's libinjector -> this tweak -> a hook).
 *
 * Loaded into SpringBoard (bluetweaktest.plist). Hooks getloadavg() in libsystem
 * with ElleKit's MSHookFunction (dlopen of libsubstrate, so nothing links against
 * ElleKit); the hook changes only the call with nelem == 12345, every other
 * call goes to the original. Then calls it that way and appends one line to
 * /var/mobile/bluetweaktest.log:
 *   "<time> SpringBoard[pid] loaded; MSHookFunction found; hook works"
 * or says which part failed.
 */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#define MAGIC 12345
#define ANSWER 4242

static int (*orig_getloadavg)(double *, int);

static int
hooked_getloadavg(double *avg, int nelem)
{
	if (nelem == MAGIC) {
		return ANSWER;
	}
	return orig_getloadavg(avg, nelem);
}

__attribute__((constructor)) static void
bluetweaktest_init(void)
{
	const char *name = getprogname();

	/* real tweaks link CydiaSubstrate; this one opens it, so it builds without ElleKit's headers */
	void *substrate = dlopen("/var/jb/usr/lib/libsubstrate.dylib", RTLD_NOW);
	void (*hook)(void *, void *, void **) = (void (*)(void *, void *, void **))dlsym(
	    substrate != NULL ? substrate : RTLD_DEFAULT, "MSHookFunction");
	void *target = dlsym(RTLD_DEFAULT, "getloadavg");
	const char *result;
	if (hook == NULL) {
		result = "MSHookFunction NOT found";
	} else if (target == NULL) {
		result = "MSHookFunction found; getloadavg NOT found";
	} else {
		hook(target, (void *)hooked_getloadavg, (void **)&orig_getloadavg);
		int (*call)(double *, int) = (int (*)(double *, int))target;
		double avg[3];
		int got = call(avg, MAGIC);
		int normal = orig_getloadavg ? orig_getloadavg(avg, 3) : -2;
		result = got == ANSWER && normal == 3 ? "MSHookFunction found; hook works" :
		    got == ANSWER ? "MSHookFunction found; hook works but the original fails" :
		    "MSHookFunction found; hook did NOT take";
	}

	FILE *f = fopen("/var/mobile/bluetweaktest.log", "a");
	if (f != NULL) {
		fprintf(f, "%ld %s[%d] loaded; %s\n", (long)time(NULL), name, getpid(), result);
		fclose(f);
	}
}
