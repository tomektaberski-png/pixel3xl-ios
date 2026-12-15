/*
 * blueeagl.c - /usr/lib/blueeagl.dylib: what the kernel inserts into backboardd
 * (sweetenv=backboardd:DYLD_INSERT_LIBRARIES=/usr/lib/blueeagl.dylib) to put CoreAnimation's
 * OpenGL ES renderer on the Adreno 630.
 *
 * It is small on purpose and links nothing of Mesa. Its constructor decides, and only when every
 * gate passes does it dlopen blueeagl-gl.dylib (eagl.c + gl_blue.c, which links bluegl.dylib):
 *
 *   1. the program: backboardd, or eagl-test (the offline test), or anything with
 *      BLUEEAGL_FORCE=1 in its environment; otherwise it returns at once, silently;
 *   2. the kill switches, any one of which leaves CoreAnimation on its software renderer:
 *        environment BLUEEAGL_OFF=1           (bluerun_env=BLUEEAGL_OFF=1 for eagl-test)
 *        boot-arg   blueeagl=0
 *        file       /var/mobile/blueeagl.off  (push an empty file: tools/phonetest.sh --push
 *                                              EMPTY:/private/var/mobile/blueeagl.off; --rm it again)
 *        crash loop: backboardd started more than blueeagl_tries=N times (default 3) in this
 *                    boot (/var/mobile/blueeagl.starts holds the boot session UUID and the count)
 *   3. the kernel's GPU: an IOService named BlueGPU (stage 6d) must exist (BLUEEAGL_FORCE=1 skips
 *      this, for the Mac host test where the fake BlueGPU lives inside bluegl.dylib);
 *   4. dlopen of blueeagl-gl.dylib from the directory this library was loaded from (or
 *      $BLUEEAGL_GL), whose constructor replaces EAGLContext's methods (eagl.c install()).
 * Then, in backboardd only, the inject.c subset (HackiOS) against QuartzCore 16.7.16 (20H392):
 *   - EAGLServer::renderer() tried once (otherwise a failed GL context is retried every frame),
 *     and logged: "the server has an accelerated renderer" is the line that says CA took GL;
 *   - EAGLServer::render_update() logged for its first calls;
 *   - GLESContext::function_supported/function_uniform/compile_shader watched (what CA's GL
 *     renderer cannot draw; the numbers for eagl.c's own programs; that shaders compile);
 *   - the fatal signals logged with unslid addresses (ipsw dyld a2s names them).
 * Every virtual-table entry is checked against the expected original before it is written, so
 * a different QuartzCore build is logged and left alone rather than crashed.
 *
 * Boot-arg caenv=NAME=VALUE (repeatable, no spaces; a decimal point is written p: 0p25) puts
 * that into backboardd's environment before QuartzCore reads it (CA_DISABLED_EXTENSIONS,
 * CA_PRINT_SHADERS=1 ...): launchd passes no DYLD_ variables and sweetenv takes one.
 *
 * Origin: HackiOS userland/src/inject.c (backboardd part), commit
 * 63fc2b4633bac3af8e57dadab9f5a8d4cb940438; addresses re-derived for 20H392 in
 * stage6f-research.md section 2.4. The gates, kill switches and loader are new.
 *
 * Copyright (c) 2025-2026 the HakiOS authors. Changes Copyright (c) 2026 pixel3-ios.
 *
 * MIT License
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/ucontext.h>
#include <unistd.h>

#include "blueeagl_log.h"
#include "hakios.gl.h"

#define say blog

extern const void *_dyld_get_shared_cache_range(size_t *length);

#define BLUEGPU_SERVICE         "BlueGPU"                       /* mesa-ios blue_gpu_uapi.h BLUE_GPU_SERVICE */
#define GL_LIBRARY              "blueeagl-gl.dylib"
#define KILL_FILE               "/var/mobile/blueeagl.off"
/* present: the window server gets our Metal device (bluemetal.dylib) instead of EAGL (see metal_mode()) */
#define METAL_FILE              "/var/mobile/blueeagl.metal"
#define METAL_LIBRARY           "/usr/lib/bluemetal.dylib"
#define METAL_VULKAN            "/usr/lib/bluevk.dylib"
#define METAL_CACHE             "/private/var/mobile/Library/Caches/bluemetal"
#define STARTS_FILE             "/var/mobile/blueeagl.starts"

/* ---- QuartzCore 16.7.16 (20H392, iPhone X), unslid; stage6f-research.md 2.4 ------------------- */
#define CACHE_BASE              0x180000000UL
#define VT_EAGL_SERVER          0x1d5b39ed0UL   /* vtable for CA::WindowServer::EAGLServer */
#define EXPECT_RENDERER         0x1882eaf3cUL   /* ... +0x1a0 renderer() */
#define EXPECT_RENDER_UPDATE    0x1883601dcUL   /* ... +0x178 render_update() */
#define VT_GLES_CONTEXT         0x1d5b2f6e8UL   /* vtable for CA::OGL::GLESContext */
#define EXPECT_FUNCTION_SUPP    0x1884b2164UL   /* ... +0x378 GLContext::function_supported() */
#define EXPECT_FUNCTION_UNIF    0x1884b21acUL   /* ... +0x388 GLContext::function_uniform() */
#define EXPECT_COMPILE_SHADER   0x1884053fcUL   /* ... +0x060 Context::compile_shader() */
#define VSLOT(vtable, offset)   ((vtable) + 0x10 + (offset))

static uintptr_t slide;

/* Replace one entry of a virtual table (unslid address `slot`) that must now hold `expected`. */
static void *
replace_virtual(const char *what, uintptr_t slot, uintptr_t expected, void *replacement)
{
	uintptr_t *entry = (uintptr_t *)(slot + slide);
	vm_address_t page = (vm_address_t)entry & ~(vm_address_t)(vm_page_size - 1);
	kern_return_t kr;
	void *original;

	if (*entry != expected + slide) {
		say("hakios: %s: found %#lx, expected %#lx; left alone\n", what, *entry - slide, expected);
		return NULL;
	}
	/* the tables are in read-only memory shared by every process: get a private writable copy of the page */
	kr = vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
	if (kr != KERN_SUCCESS) {
		say("hakios: %s: cannot make the table writable (%d)\n", what, kr);
		return NULL;
	}
	original = (void *)*entry;
	*entry = (uintptr_t)replacement;
	vm_protect(mach_task_self(), page, vm_page_size, FALSE, VM_PROT_READ);
	say("hakios: replaced %s (%#lx ok)\n", what, expected);
	return original;
}

/* ---- CA::WindowServer::EAGLServer ------------------------------------------------------------- */

static void *(*orig_renderer)(void *server);
static uintptr_t (*orig_render_update)(void *server, void *update, unsigned *flags);
static unsigned calls_render;

/*
 * Every frame the server asks for its renderer, and while there is none it tries again to make a
 * Metal and then an OpenGL ES context, which costs a lot and cannot succeed here. One try is enough:
 * without a renderer the server draws with CA::WindowServer::Server::sw_renderer().
 */
static void *
my_renderer(void *server)
{
	static int failed, said;
	void *renderer;

	if (failed) {
		return NULL;
	}
	renderer = orig_renderer(server);
	if (renderer == NULL) {
		failed = 1;
		say("hakios: no accelerated renderer; the software one will draw\n");
	} else if (!said) {
		said = 1;
		say("hakios: the server has an accelerated renderer (%p)\n", renderer);
	}
	return renderer;
}

/*
 * Metal mode's frame timeline (touch_lat=1 in /var/mobile/blueeagl.args or the boot-args): when each render_update
 * began and how long it took, microseconds of mach_absolute_time, 32 frames a line so the log's rate limit keeps them
 * all: "tl: m FIRST began:us began:us ..." (tools/jank.py reads them as eagl's "tl: g" lines).
 */
static int metal_timeline;

/*
 * Metal mode's thread watch (thr=1 in /var/mobile/blueeagl.args): every 5 s, the process's busiest
 * threads with their priority (current/base) and CPU time. m2vpri=N: the metal2vulkan runtime's
 * threads (m2v-submit translates and submits every frame, m2v-complete retires) are raised to
 * priority N with a precedence policy: Rust starts them at the default 31, under the kernel's
 * "UI threads take an idle Gold core" line (patch 1001, kern.bluegold_pri 37).
 */
static int thread_watch, m2v_pri;

static void
threads_pass(uint64_t *last_ns, uint64_t *last_id, int slots)
{
	thread_act_array_t list;
	mach_msg_type_number_t n = 0;
	struct { uint64_t id, ns; int cur, base; char name[24]; } top[8];
	int tops = 0;

	if (task_threads(mach_task_self(), &list, &n) != KERN_SUCCESS)
		return;
	for (mach_msg_type_number_t i = 0; i < n; i++) {
		thread_extended_info_data_t x;
		thread_identifier_info_data_t idi;
		mach_msg_type_number_t c = THREAD_EXTENDED_INFO_COUNT, c2 = THREAD_IDENTIFIER_INFO_COUNT;

		if (thread_info(list[i], THREAD_EXTENDED_INFO, (thread_info_t)&x, &c) != KERN_SUCCESS ||
		    thread_info(list[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&idi, &c2) != KERN_SUCCESS) {
			mach_port_deallocate(mach_task_self(), list[i]);
			continue;
		}
		if (m2v_pri > 0 && strncmp(x.pth_name, "m2v-", 4) == 0 && x.pth_curpri < m2v_pri &&
		    (strcmp(x.pth_name, "m2v-submit") == 0 || strcmp(x.pth_name, "m2v-complete") == 0)) {
			thread_precedence_policy_data_t pr = { .importance = m2v_pri - x.pth_priority };
			thread_precedence_policy_data_t old;
			mach_msg_type_number_t pc = THREAD_PRECEDENCE_POLICY_COUNT;
			boolean_t def = FALSE;

			if (thread_policy_get(list[i], THREAD_PRECEDENCE_POLICY, (thread_policy_t)&old, &pc, &def) == KERN_SUCCESS)
				pr.importance += old.importance;
			kern_return_t kr = thread_policy_set(list[i], THREAD_PRECEDENCE_POLICY, (thread_policy_t)&pr,
			    THREAD_PRECEDENCE_POLICY_COUNT);
			say("metal: %s priority %d/%d -> importance %d: %s\n", x.pth_name, x.pth_curpri, x.pth_priority,
			    pr.importance, kr == KERN_SUCCESS ? "raised" : mach_error_string(kr));
		}
		uint64_t ns = x.pth_user_time + x.pth_system_time, before = 0;
		for (int k = 0; k < slots; k++)
			if (last_id[k] == idi.thread_id) {
				before = last_ns[k];
				last_ns[k] = ns;
				break;
			} else if (last_id[k] == 0) {
				last_id[k] = idi.thread_id;
				last_ns[k] = ns;
				break;
			}
		uint64_t d = ns >= before ? ns - before : 0;
		int at = tops < 8 ? tops++ : 7;
		if (at == 7 && tops == 8 && d <= top[7].ns) {
			mach_port_deallocate(mach_task_self(), list[i]);
			continue;
		}
		top[at].id = idi.thread_id;
		top[at].ns = d;
		top[at].cur = x.pth_curpri;
		top[at].base = x.pth_priority;
		strlcpy(top[at].name, x.pth_name[0] ? x.pth_name : "-", sizeof(top[at].name));
		for (int k = at; k > 0 && top[k].ns > top[k - 1].ns; k--) {
			__typeof__(top[0]) t = top[k];
			top[k] = top[k - 1];
			top[k - 1] = t;
		}
		mach_port_deallocate(mach_task_self(), list[i]);
	}
	vm_deallocate(mach_task_self(), (vm_address_t)list, n * sizeof(list[0]));
	if (thread_watch) {
		char line[512];
		int o = snprintf(line, sizeof(line), "thr 5s:");
		for (int k = 0; k < tops && o < (int)sizeof(line) - 64; k++)
			o += snprintf(line + o, sizeof(line) - o, " %s#%llu %d/%d %llums", top[k].name,
			    (unsigned long long)(top[k].id & 0xffff), top[k].cur, top[k].base,
			    (unsigned long long)(top[k].ns / 1000000));
		say("%s\n", line);
	}
}

static void *
threads_watch(void *arg)
{
	static uint64_t last_ns[256], last_id[256];

	(void)arg;
	pthread_setname_np("blueeagl-threads");
	for (;;) {
		sleep(5);
		threads_pass(last_ns, last_id, 256);
	}
	return NULL;
}
static unsigned timeline_frames, timeline_count;
static uint64_t timeline_began[32];
static uint32_t timeline_us[32];

static uint64_t
now_us(void)
{
	static mach_timebase_info_data_t base;

	if (base.denom == 0) {
		mach_timebase_info(&base);
	}
	return mach_absolute_time() * base.numer / base.denom / 1000;
}

static void
timeline_flush(void)
{
	char line[1024];
	int n = snprintf(line, sizeof(line), "tl: m %u", timeline_frames - timeline_count);

	for (unsigned i = 0; i < timeline_count && n < (int)sizeof(line) - 40; i++) {
		n += snprintf(line + n, sizeof(line) - (size_t)n, " %llu:%u", (unsigned long long)timeline_began[i],
		    timeline_us[i]);
	}
	say("%s\n", line);
	timeline_count = 0;
}

/*
 * Only updates that drew count in the timeline, as eagl.c's "tl: g" counts only frames that drew: Core
 * Animation calls render_update every vsync of an animation and many draw nothing. An update drew
 * when a command buffer is committed (-[NBCommandBuffer commit], the Metal frontend's) after it and
 * before the next update: Core Animation commits once render_update has returned.
 */
static void (*orig_commit)(id, SEL);
static pthread_mutex_t tl_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t tl_pending_began;
static uint32_t tl_pending_us;
static void timeline_record(uint64_t began, uint32_t us);

static void
my_commit(id self, SEL cmd)
{
	pthread_mutex_lock(&tl_lock);
	if (tl_pending_began != 0) {
		timeline_record(tl_pending_began, tl_pending_us);
		tl_pending_began = 0;
	}
	pthread_mutex_unlock(&tl_lock);
	orig_commit(self, cmd);
}

static void
timeline_watch_commits(void)
{
	Class c = objc_getClass("NBCommandBuffer");
	Method m = c != Nil ? class_getInstanceMethod(c, sel_registerName("commit")) : NULL;

	if (m == NULL) {
		say("metal: no -[NBCommandBuffer commit]: the timeline counts every render_update\n");
		return;
	}
	orig_commit = (void (*)(id, SEL))method_setImplementation(m, (IMP)my_commit);
}

static void
timeline_record(uint64_t began, uint32_t us)
{
	timeline_began[timeline_count] = began;
	timeline_us[timeline_count] = us;
	timeline_frames++;
	if (++timeline_count == 32) {
		timeline_flush();
	}
}

/*
 * Every render_update with what it answered (/var/mobile/blueeagl.ru present, GL and Metal modes): "ru: "
 * then began_us:us:flags-before>flags-after:answer, 24 to a line. For why Core Animation asks for frames.
 */
static int ru_log = -1;
static unsigned long (*gl_calls)(void);         /* eagl.c's hakios_gl_calls, GL mode */
static char ru_line[1024];
static int ru_len, ru_count;

#define SHAPE_AREA              0x1882e3edcUL   /* CA::Shape::area() const */
#define SHAPE_AREA_INSN         0xaa0003e8U     /* mov x8, x0 */

/* the area (pixels) of an update's shape, Update +0x10; ~0 when it cannot be read */
static unsigned long
update_area(void *update)
{
	uintptr_t shape;

	if (slide == 0 || *(const uint32_t *)(SHAPE_AREA + slide) != SHAPE_AREA_INSN)
		return ~0UL;
	shape = *(const uintptr_t *)((const char *)update + 0x10);
	if (shape == 0)
		return 0;
	return ((unsigned long (*)(uintptr_t))(SHAPE_AREA + slide))(shape);
}

static void
ru_record(uint64_t began, uint32_t us, unsigned before, unsigned after, uintptr_t r)
{
	if (ru_len == 0)
		ru_len = snprintf(ru_line, sizeof(ru_line), "ru:");
	ru_len += snprintf(ru_line + ru_len, sizeof(ru_line) - (size_t)ru_len, " %llu:%u:%x>%x:%lx",
	    (unsigned long long)began, us, before, after, (unsigned long)r);
	if (++ru_count == 24 || ru_len > (int)sizeof(ru_line) - 64) {
		say("%s\n", ru_line);
		ru_len = ru_count = 0;
	}
}

static uintptr_t
my_render_update(void *server, void *update, unsigned *flags)
{
	if (ru_log < 0)
		ru_log = access("/var/mobile/blueeagl.ru", F_OK) == 0;
	uint64_t began = metal_timeline || ru_log ? now_us() : 0;
	unsigned before = flags ? *flags : 0;
	unsigned long area_before = ru_log && update != NULL ? update_area(update) : 0;
	unsigned long calls_before = gl_calls != NULL ? gl_calls() : 0;

	uintptr_t r = orig_render_update(server, update, flags);

	if (ru_log) {
		/* the last field, in place of the answer: the update's shape in kilopixels << 16 | the GL calls it made */
		unsigned long calls = gl_calls != NULL ? gl_calls() - calls_before : 0;

		(void)r;
		ru_record(began, (uint32_t)(now_us() - began), before, flags ? *flags : 0,
		    (uintptr_t)((area_before / 1000) << 16 | (calls > 0xffff ? 0xffff : calls)));
	}

	if (metal_timeline) {
		uint32_t us = (uint32_t)(now_us() - began);

		pthread_mutex_lock(&tl_lock);
		if (orig_commit == NULL) {
			timeline_record(began, us);
		} else {
			tl_pending_began = began;       /* counts once a commit follows */
			tl_pending_us = us;
		}
		pthread_mutex_unlock(&tl_lock);
	}

	if (calls_render++ < 6) {
		say("hakios: render_update -> %#lx (flags %#x)\n", r, flags ? *flags : 0);
	}
	return r;
}

/* ---- CA::OGL::GLESContext ---------------------------------------------------------------------- */

static void (*gl_function_refused)(unsigned function);  /* eagl.c's census */
static void (*gl_function_values)(void *context, unsigned function, unsigned index, size_t components, size_t count,
    const float *values);
static int (*orig_function_supported)(void *context);
static void (*orig_function_uniform)(void *context, unsigned index, size_t components, size_t count, const float *values);
static uintptr_t (*orig_compile_shader)(void *context, const char *source);
static int compile_shaders_said;                /* boot-arg glcompile=1: write down every shader source */

/* (the function being drawn: [[context + 0x10] + 0x10], as GLContext::function_supported() reads it in 20H392) */
static uint8_t
function_of(void *context)
{
	return *(*(uint8_t **)((char *)context + 0x10) + 0x10);
}

static int
my_function_supported(void *context)
{
	static const char names[] = HAKIOS_CA_FUNCTIONS;
	static uint8_t said[256];
	int supported = orig_function_supported(context);
	uint8_t function = function_of(context);

	if (!supported && gl_function_refused != NULL) {
		gl_function_refused(function);
	}
	if (!supported && !said[function]) {
		said[function] = 1;
		say("hakios: CoreAnimation's OpenGL ES renderer has no function %u (\"%.3s\"): what needs it is not drawn\n",
		    function, function < 90 ? names + 4 * function : "?");
	}
	return supported;
}

static void
my_function_uniform(void *context, unsigned index, size_t components, size_t count, const float *values)
{
	if (gl_function_values != NULL) {
		gl_function_values(context, function_of(context), index, components, count, values);
	}
	orig_function_uniform(context, index, components, count, values);
}

static uintptr_t
my_compile_shader(void *context, const char *source)
{
	static unsigned told, seen;

	if (seen++ == 0) {
		say("hakios: CoreAnimation compiles its shaders through the table (the first of them, %zu characters)\n",
		    source != NULL ? strlen(source) : 0);
	}
	if (compile_shaders_said && told < 24) {
		told++;
		say("hakios: CoreAnimation compiles a shader, %zu characters:\n", source != NULL ? strlen(source) : 0);
		for (size_t at = 0, length = source != NULL ? strlen(source) : 0; at < length; at += 700) {
			say("hakios:  %.700s\n", source + at);
		}
	}
	return orig_compile_shader(context, source);
}

/* ---- where the window server died ------------------------------------------------------------- */

static int
where_is(uintptr_t a, char *out, size_t room)
{
	Dl_info d;
	if (a == 0 || !dladdr((const void *)a, &d) || d.dli_fbase == NULL) {
		return snprintf(out, room, " %#lx(?)", a);
	}
	const char *img = d.dli_fname ? strrchr(d.dli_fname, '/') : NULL;
	img = img ? img + 1 : (d.dli_fname ? d.dli_fname : "?");
	if (d.dli_sname != NULL && d.dli_saddr != NULL) {
		return snprintf(out, room, " %s+%#lx(%s+%#lx)", img, a - (uintptr_t)d.dli_fbase, d.dli_sname,
		    a - (uintptr_t)d.dli_saddr);
	}
	return snprintf(out, room, " %s+%#lx", img, a - (uintptr_t)d.dli_fbase);
}

static void
say_the_fault(int signal_number, siginfo_t *info, void *context_in)
{
	ucontext_t *context = context_in;
	uintptr_t pc = 0, lr = 0, fp = 0;
	char line[1800];
	int n = 0;

	if (context != NULL && context->uc_mcontext != NULL) {
		pc = (uintptr_t)context->uc_mcontext->__ss.__pc;
		lr = (uintptr_t)context->uc_mcontext->__ss.__lr;
		fp = (uintptr_t)context->uc_mcontext->__ss.__fp;
	}
	n += snprintf(line + n, sizeof(line) - n, BLUEEAGL_PREFIX "signal %d at %p, pc", signal_number,
	    info != NULL ? info->si_addr : NULL);
	n += where_is(pc, line + n, sizeof(line) - n);
	n += snprintf(line + n, sizeof(line) - n, ", lr");
	n += where_is(lr, line + n, sizeof(line) - n);
	n += snprintf(line + n, sizeof(line) - n, ", called from");
	/* the callers, by the frame pointers: [fp] the previous frame, [fp + 8] its return address */
	for (unsigned i = 0; i < 12 && fp != 0 && (fp & 7) == 0 && n < (int)sizeof(line) - 120; i++) {
		uintptr_t next = ((uintptr_t *)fp)[0], ret = ((uintptr_t *)fp)[1];
		if (ret == 0) {
			break;
		}
		n += where_is(ret, line + n, sizeof(line) - n);
		fp = next > fp ? next : 0;
	}
	if (n > (int)sizeof(line) - 2) {
		n = (int)sizeof(line) - 2;
	}
	line[n++] = '\n';
	(void)write(blog_fd >= 0 ? blog_fd : 2, line, (size_t)n);
	(void)slide;
	signal(signal_number, SIG_DFL);
	raise(signal_number);
}

static void
watch_for_faults(void)
{
	struct sigaction action;

	memset(&action, 0, sizeof(action));
	action.sa_sigaction = say_the_fault;
	action.sa_flags = SA_SIGINFO | SA_RESETHAND;
	sigaction(SIGSEGV, &action, NULL);
	sigaction(SIGBUS, &action, NULL);
	sigaction(SIGABRT, &action, NULL);
	sigaction(SIGILL, &action, NULL);
	sigaction(SIGTRAP, &action, NULL);
}

static void
window_server_hooks(void)
{
	orig_renderer = replace_virtual("renderer", VSLOT(VT_EAGL_SERVER, 0x1a0), EXPECT_RENDERER, my_renderer);
	orig_render_update = replace_virtual("render_update", VSLOT(VT_EAGL_SERVER, 0x178), EXPECT_RENDER_UPDATE,
	    my_render_update);
	orig_function_supported = replace_virtual("function_supported", VSLOT(VT_GLES_CONTEXT, 0x378),
	    EXPECT_FUNCTION_SUPP, my_function_supported);
	if (gl_function_values != NULL) {
		orig_function_uniform = replace_virtual("function_uniform", VSLOT(VT_GLES_CONTEXT, 0x388),
		    EXPECT_FUNCTION_UNIF, my_function_uniform);
	}
	orig_compile_shader = (uintptr_t (*)(void *, const char *))replace_virtual("compile_shader",
	    VSLOT(VT_GLES_CONTEXT, 0x060), EXPECT_COMPILE_SHADER, my_compile_shader);
	say("hakios: window server hooks %s\n", orig_renderer && orig_render_update && orig_function_supported &&
	    orig_compile_shader ? "installed" : "INCOMPLETE (see above; GL still loaded)");
}

/* ---- gates ------------------------------------------------------------------------------------- */

static int
env_on(const char *name)
{
	const char *value = getenv(name);

	return value != NULL && *value != 0 && strcmp(value, "0") != 0;
}

/*
 * backboardd started more than `tries` times in this boot: a crash loop (it is KeepAlive), and
 * the shim is the first suspect. The count is per boot session, so the next boot tries again.
 */
static int
crash_looping(void)
{
	char session[64] = "", line[128], previous[64] = "";
	size_t size = sizeof(session) - 1;
	const char *argument = blog_bootarg("blueeagl_tries");
	unsigned tries = argument != NULL ? (unsigned)strtoul(argument, NULL, 10) : 3, count = 0;
	int fd;
	ssize_t n;

	if (tries == 0) {
		return 0;                       /* blueeagl_tries=0: no limit */
	}
	if (sysctlbyname("kern.bootsessionuuid", session, &size, NULL, 0) != 0 || session[0] == 0) {
		struct timeval boot;

		size = sizeof(boot);
		if (sysctlbyname("kern.boottime", &boot, &size, NULL, 0) != 0) {
			return 0;
		}
		snprintf(session, sizeof(session), "boot-%ld", (long)boot.tv_sec);
	}
	if ((fd = open(STARTS_FILE, O_RDWR | O_CREAT | O_CLOEXEC, 0644)) < 0) {
		say("can't open %s (errno %d): no crash counter\n", STARTS_FILE, errno);
		return 0;
	}
	if ((n = read(fd, line, sizeof(line) - 1)) > 0) {
		line[n] = 0;
		if (sscanf(line, "%63s %u", previous, &count) != 2 || strcmp(previous, session) != 0) {
			count = 0;
		}
	}
	count++;
	n = snprintf(line, sizeof(line), "%s %u\n", session, count);
	if (pwrite(fd, line, (size_t)n, 0) != n || ftruncate(fd, n) != 0) {
		say("can't write %s (errno %d)\n", STARTS_FILE, errno);
	}
	close(fd);
	if (count > tries) {
		say("OFF: backboardd start %u in this boot, more than blueeagl_tries=%u (crash loop?); "
		    "rm %s or reboot to try again\n", count, tries, STARTS_FILE);
		return 1;
	}
	say("backboardd start %u of at most %u in this boot\n", count, tries);
	return 0;
}

static int
gpu_present(void)
{
	io_service_t gpu = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(BLUEGPU_SERVICE));

	if (gpu != 0) {
		IOObjectRelease(gpu);
	}
	return gpu != 0;
}

/* boot-arg caenv=NAME=VALUE (repeatable): into this process's environment */
static void
ca_environment(void)
{
	const char *arguments = blog_bootargs();

	for (const char *argument = arguments; (argument = strstr(argument, "caenv=")) != NULL; argument += 6) {
		char setting[128];
		size_t length = strcspn(argument + 6, " ");
		char *equals;

		if ((argument != arguments && argument[-1] != ' ') || length == 0 || length >= sizeof(setting)) {
			continue;
		}
		memcpy(setting, argument + 6, length);
		setting[length] = 0;
		if ((equals = strchr(setting, '=')) != NULL) {
			*equals = 0;
			/* a fraction is written 0p25: the boot-args lose what follows a "." of a number */
			for (char *point = equals + 1; *point != 0; point++) {
				if (*point == 'p' && point > equals + 1 && point[-1] >= '0' && point[-1] <= '9' &&
				    point[1] >= '0' && point[1] <= '9') {
					*point = '.';
					break;
				}
			}
			setenv(setting, equals + 1, 1);
			say("caenv: %s=%s\n", setting, equals + 1);
		}
	}
	/* and env:NAME=VALUE words of /var/mobile/blueeagl.args, in GL mode too */
	{
		char words[256] = "";
		FILE *f = fopen("/var/mobile/blueeagl.args", "r");

		if (f != NULL) {
			size_t got = fread(words, 1, sizeof(words) - 1, f);

			words[got] = 0;
			fclose(f);
		}
		for (char *w = strtok(words, " \t\n"); w != NULL; w = strtok(NULL, " \t\n")) {
			char *eq;

			if (strncmp(w, "env:", 4) == 0 && (eq = strchr(w + 4, '=')) != NULL && eq != w + 4) {
				*eq = 0;
				setenv(w + 4, eq + 1, 1);
				say("caenv: %s=%s from blueeagl.args\n", w + 4, eq + 1);
			}
		}
	}
}

/*
 * Metal mode (file /var/mobile/blueeagl.metal, or boot-arg blueeagl_metal=1): CoreAnimation's window server
 * makes a Metal context before an OpenGL ES one (CA::OGL::MetalContext, 20H392), and asks Metal for its device
 * with MTLCreateSystemDefaultDevice. Here our device -- UniXNU's AdrenoMetal frontend over metal2vulkan and Turnip,
 * gpu/metal/ -- is opened and given to Metal with its own MTLAddDevice before the server starts, after a first look
 * at the devices (MTLAddDevice asserts until Metal has made its device array; metal-register found that). No EAGL:
 * the GL library is not loaded. Any failure leaves CoreAnimation to make what it can (the software renderer).
 */
static unsigned metal_missing_said;

static void
metal_missing(const char *cls, const char *sel)
{
	if (metal_missing_said++ < 64) {
		say("metal: not implemented: [%s %s]\n", cls, sel);
	}
}

/* Every problem the frontend notes, whole (the kernel's log keeps 200-odd characters of a line): appended to METAL_LOG */
#define METAL_LOG               "/var/mobile/blueeagl.metal.log"

static void
metal_problem(const char *text)
{
	int fd = open(METAL_LOG, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);

	if (fd >= 0) {
		char head[64];
		int n = snprintf(head, sizeof(head), "[%d] ", getpid());

		write(fd, head, (size_t)n);
		write(fd, text, strlen(text));
		write(fd, "\n", 1);
		close(fd);
	}
}

/*
 * The deep framebuffer, off for Metal. QuartzCore (20H392) decides once whether the device uses CIF10, the
 * two-plane extended-range 'b3a8' framebuffer (Metal's RGB10A8_2P_XR10, 550): __CADeviceUseCIF10_block_invoke
 * stores the answer in a byte of its __bss (0x1e1df7318) under a dispatch_once token (0x1e1df7330), and
 * AppleDisplay's constructor sets the display's deep flag from it. The CAEnableDeepFramebuffer preference set above
 * did not reach it on the Metal path (the window server's pipelines were made for 550, whose blending metal2vulkan
 * does not do: "Metal failed to build render pipeline"). So the byte is written NO and the token marked done, before
 * CoreAnimation asks, where the code that reads and writes them is the code this was read from.
 */
#define CIF10_ANSWER            0x1e1df7318UL
#define CIF10_ONCE              0x1e1df7330UL
#define CIF10_STORE_AT          0x188381f68UL   /* strb w0, [x19, #0x318] in the block */
#define CIF10_STORE_INSN        0x390c6260U
#define CIF10_READ_AT           0x1883ad02cUL   /* ldrb w8, [x8, #0x318] in AppleDisplay::AppleDisplay */
#define CIF10_READ_INSN         0x394c6108U

static void
metal_no_cif10(void)
{
	volatile uint8_t *answer = (volatile uint8_t *)(CIF10_ANSWER + slide);
	volatile long *once = (volatile long *)(CIF10_ONCE + slide);

	if (slide == 0 || *(const uint32_t *)(CIF10_STORE_AT + slide) != CIF10_STORE_INSN ||
	    *(const uint32_t *)(CIF10_READ_AT + slide) != CIF10_READ_INSN) {
		say("metal: CIF10: not the QuartzCore this was read from; the deep framebuffer is left alone\n");
		return;
	}
	say("metal: CIF10 was %s (answer %u); now NO\n", *once == -1L ? "decided" : "not yet decided", *answer);
	*answer = 0;
	*once = -1L;
}

/*
 * No display overdrive. IOMFBDisplay::needs_overdrive() answers from a flag of the display (LCD panels
 * overdrive their pixels' response), and with it Core Animation keeps composing the same frame for about
 * a second after every change, with display_overdrive passes (the trace of 14 Dec: 3-8 passes repeated
 * unchanged for 1.2 s after each animation; GL mode has no overdrive and stops). The Pixel's panel is
 * OLED. Every display class's table that holds IOMFBDisplay's answer gets Display's, which is false.
 * overdrive=1 in blueeagl.args leaves it.
 */
#define VT_DISPLAYS             { 0x1d5b29df0UL, 0x1d5b2a5c0UL, 0x1d5b38788UL, 0x1d5b37f58UL }
#define IOMFB_NEEDS_OVERDRIVE   0x1882f9430UL   /* ldr of the flag at +0x9f2, ubfx #41 */
#define DISPLAY_NEEDS_OVERDRIVE 0x1883bd134UL   /* mov w0, #0; ret */
#define IOMFB_NEEDS_OD_INSN     0x9127c808U     /* add x8, x0, #0x9f2 */

static int words_overdrive;

static void
metal_no_overdrive(void)
{
	static const uintptr_t tables[] = VT_DISPLAYS;
	char what[48];
	unsigned replaced = 0;

	if (slide == 0 || *(const uint32_t *)(IOMFB_NEEDS_OVERDRIVE + slide) != IOMFB_NEEDS_OD_INSN) {
		say("metal: overdrive: not the QuartzCore this was read from; left alone\n");
		return;
	}
	for (unsigned t = 0; t < sizeof(tables) / sizeof(tables[0]); t++) {
		for (unsigned i = 0; i < 400; i++) {
			uintptr_t slot = tables[t] + 0x10 + 8 * i;

			if (*(const uintptr_t *)(slot + slide) == IOMFB_NEEDS_OVERDRIVE + slide) {
				snprintf(what, sizeof(what), "needs_overdrive (table %u +%#x)", t, 8 * i);
				if (replace_virtual(what, slot, IOMFB_NEEDS_OVERDRIVE, (void *)(DISPLAY_NEEDS_OVERDRIVE + slide)) != NULL)
					replaced++;
			}
		}
	}
	say("metal: overdrive off in %u display tables\n", replaced);
}

/*
 * Surface watch (/var/mobile/blueeagl.surf): Display::render_display gets the framebuffer surface from the
 * display's virtual at +0x1c8, and redraws the whole display when the surface's flag bit 33 (+0x38, 40
 * bits) is set, clearing it after. Every 5 s: "surf 5s: N gets, N with the whole-redraw flag, N new
 * surfaces, fourcc", GL and Metal mode alike: why Metal mode redraws everything.
 */
#define DISPLAY_SURFACE_SLOT    0x1c8
#define VT_SURF_DISPLAYS        { 0x1d5b29df0UL, 0x1d5b2a5c0UL, 0x1d5b38788UL, 0x1d5b37f58UL }
static uintptr_t surf_tables[4], surf_origs[4];
static unsigned surf_gets, surf_full, surf_new, surf_fourcc;
static uintptr_t surf_seen[8];
static uint64_t surf_said;

static uintptr_t
my_display_surface(uintptr_t display, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t a4)
{
	uintptr_t vt = *(uintptr_t *)display, orig = 0, surface;

	for (unsigned i = 0; i < 4; i++)
		if (surf_tables[i] != 0 && vt == surf_tables[i] + 0x10 + slide)
			orig = surf_origs[i];
	if (orig == 0) {
		say("surf: a display of an unknown table %#lx\n", (unsigned long)(vt - slide));
		return 0;
	}
	surface = ((uintptr_t (*)(uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t))orig)(display, a1, a2, a3, a4);
	if (surface != 0) {
		uint64_t flags = *(uint32_t *)(surface + 0x38) | (uint64_t)*(uint8_t *)(surface + 0x3c) << 32;
		unsigned i;

		surf_gets++;
		surf_full += (flags >> 33) & 1;
		surf_fourcc = *(uint32_t *)(surface + 0x20);
		for (i = 0; i < 8 && surf_seen[i] != surface; i++)
			;
		if (i == 8) {
			surf_new++;
			memmove(surf_seen + 1, surf_seen, sizeof(surf_seen) - sizeof(surf_seen[0]));
			surf_seen[0] = surface;
		}
	}
	if (now_us() - surf_said > 5000000) {
		say("surf 5s: %u gets, %u with the whole-redraw flag, %u new surfaces, fourcc %.4s, last %#lx\n", surf_gets,
		    surf_full, surf_new, (const char *)&surf_fourcc, (unsigned long)surface);
		surf_gets = surf_full = surf_new = 0;
		surf_said = now_us();
	}
	return surface;
}

static void
surface_watch(void)
{
	static const uintptr_t tables[] = VT_SURF_DISPLAYS;
	char what[48];

	if (access("/var/mobile/blueeagl.surf", F_OK) != 0)
		return;
	for (unsigned t = 0; t < 4; t++) {
		uintptr_t slot = VSLOT(tables[t], DISPLAY_SURFACE_SLOT), entry = *(const uintptr_t *)(slot + slide);

		if (entry - slide < 0x188285f84UL || entry - slide >= 0x188285f84UL + 0x2c9a08UL) {
			say("surf: table %u +0x1c8 holds %#lx, not QuartzCore's code; left alone\n", t, (unsigned long)(entry - slide));
			continue;
		}

		snprintf(what, sizeof(what), "display surface (table %u)", t);
		surf_tables[t] = tables[t];
		surf_origs[t] = entry;
		if (replace_virtual(what, slot, entry - slide, (void *)my_display_surface) == NULL)
			surf_origs[t] = 0;
		else
			say("surf: table %u +0x1c8 was %#lx\n", t, (unsigned long)(entry - slide));
	}
}

/*
 * The extended-range pipelines CoreAnimation warms up. MetalContext makes, at its start, pipelines for every format
 * it might draw into -- BGRA8, RGBA16F, 551 and the deep framebuffer's 'b3a8' (550, RGB10A8_2P_XR10) -- even where
 * the display's framebuffer is BGRA8 (the journal of the third run: CADeviceUseCIF10 was already NO), and aborts when
 * one is refused. metal2vulkan does not blend into the extended-range formats (550-555: Format, NotImplemented). So a
 * refused pipeline with such an attachment is made again with BGRA8Unorm there: it is not drawn with while the
 * framebuffer is BGRA8, and if it ever were, the frontend's encoder sees a format mismatch, not a dead window server.
 * The method wrapped is the frontend device's -newRenderPipelineStateWithDescriptor:options:reflection:error:, which
 * its -newRenderPipelineStateWithDescriptor:error: and completion-handler forms call.
 */
typedef id (*new_rps_t)(id, SEL, id, unsigned long, id *, id *);
static new_rps_t orig_new_rps;
static unsigned metal_pipelines_redone;

#define MSG(type, ...)          ((type)objc_msgSend)(__VA_ARGS__)

static id
my_new_rps(id self, SEL sel, id descriptor, unsigned long options, id *reflection, id *error)
{
	id state = orig_new_rps(self, sel, descriptor, options, reflection, error), copy, attachments;
	unsigned changed = 0;

	if (state != nil || descriptor == nil) {
		return state;
	}
	copy = MSG(id (*)(id, SEL), descriptor, sel_registerName("copy"));
	attachments = MSG(id (*)(id, SEL), copy, sel_registerName("colorAttachments"));
	for (unsigned long i = 0; i < 8; i++) {
		id attachment = MSG(id (*)(id, SEL, unsigned long), attachments, sel_registerName("objectAtIndexedSubscript:"), i);
		unsigned long format = MSG(unsigned long (*)(id, SEL), attachment, sel_registerName("pixelFormat"));

		if (format >= 550 && format <= 555) {
			MSG(void (*)(id, SEL, unsigned long), attachment, sel_registerName("setPixelFormat:"), 80UL);
			changed++;
		}
	}
	if (changed != 0) {
		if (error != NULL) {
			*error = nil;
		}
		state = orig_new_rps(self, sel, copy, options, reflection, error);
		if (metal_pipelines_redone++ < 16) {
			id label = MSG(id (*)(id, SEL), descriptor, sel_registerName("label"));
			const char *text = label != nil ? MSG(const char *(*)(id, SEL), label, sel_registerName("UTF8String")) : NULL;

			say("metal: pipeline %s refused for an extended-range attachment: made with BGRA8 there (%u) -> %s\n",
			    text != NULL ? text : "-", changed, state != nil ? "made" : "refused again");
		}
	}
	MSG(void (*)(id, SEL), copy, sel_registerName("release"));
	return state;
}

static void
metal_wrap_pipelines(id device)
{
	SEL selector = sel_registerName("newRenderPipelineStateWithDescriptor:options:reflection:error:");
	Method method = class_getInstanceMethod(object_getClass(device), selector);

	if (method == NULL) {
		say("metal: the device has no %s; pipelines not wrapped\n", sel_getName(selector));
		return;
	}
	orig_new_rps = (new_rps_t)method_setImplementation(method, (IMP)my_new_rps);
	say("metal: render pipelines wrapped (extended-range attachments made again as BGRA8)\n");
}

static int
metal_mode(void)
{
	const char *argument = blog_bootarg("blueeagl_metal");

	return (argument != NULL && argument[0] == '1') || access(METAL_FILE, F_OK) == 0;
}

static int
metal_device(void)
{
	void *metal = dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_NOW | RTLD_GLOBAL);
	void *bridge;
	void *(*create)(void);
	void (*add)(void *);
	void *(*open_device)(const char *, const char *, uint64_t, void (*)(const char *, const char *));
	uint64_t (*first_problem)(char *, size_t);
	void *device, *before, *after;

	create = metal != NULL ? (void *(*)(void))dlsym(metal, "MTLCreateSystemDefaultDevice") : NULL;
	add = metal != NULL ? (void (*)(void *))dlsym(metal, "MTLAddDevice") : NULL;
	if (create == NULL || add == NULL) {
		say("metal: OFF: Metal has no MTLCreateSystemDefaultDevice/MTLAddDevice\n");
		return 0;
	}
	if ((bridge = dlopen(METAL_LIBRARY, RTLD_NOW | RTLD_GLOBAL)) == NULL) {
		say("metal: OFF: %s\n", dlerror());
		return 0;
	}
	open_device = (void *(*)(const char *, const char *, uint64_t, void (*)(const char *, const char *)))dlsym(bridge,
	    "native_bridge_metal_open");
	first_problem = (uint64_t (*)(char *, size_t))dlsym(bridge, "native_bridge_metal_first_problem");
	if (open_device == NULL) {
		say("metal: OFF: no native_bridge_metal_open in " METAL_LIBRARY "\n");
		return 0;
	}
	{
		void (**problem_hook)(const char *) = (void (**)(const char *))dlsym(bridge, "native_bridge_metal_problem_hook");

		if (problem_hook != NULL) {
			*problem_hook = metal_problem;
		}
	}
	/* the frontend's journal of every pipeline made or refused, with its formats and functions:
	 * /private/var/tmp/NativeAdrenoMetal.trace/pipelines-PID.log (boot-arg blueeagl_metal_journal=0: none) */
	{
		const char *journal = blog_bootarg("blueeagl_metal_journal");

		if (journal == NULL || journal[0] != '0') {
			setenv("SHENG_LOG_GPU", "1", 0);
		}
	}
	mkdir("/private/var/mobile/Library/Caches", 0755);
	/*
	 * The pipeline and ir3 caches. A directory this process cannot write (made by root when backboardd
	 * once ran as root) kept nothing: every boot compiled each Core Animation pipeline again, 40-100 ms
	 * each on the render thread, which were most of the stutters left. Such a process uses a directory
	 * of its own user instead.
	 */
	char cache[96];

	/*
	 * Turnip draws every render pass straight to memory unless blueeagl.args says otherwise. Core
	 * Animation splits a frame into 5-25 passes, most over the whole 1125x2313 target with a load, a
	 * store and a few draws: in GMEM each one loads and stores the whole target through the tiles,
	 * 1.3 ms against 0.26 ms in system memory (MESA_GPU_TRACES=print). The same app-switch sequence
	 * took 5.7 ms of GPU per command buffer with TU_DEBUG=gmem, 5.3 ms with Turnip's own choice and
	 * 1.9 ms with sysmem.
	 */
	setenv("TU_DEBUG", "sysmem", 0);
	mkdir(METAL_CACHE, 0755);
	strlcpy(cache, METAL_CACHE, sizeof(cache));
	if (access(METAL_CACHE, W_OK) != 0 || (access(METAL_CACHE "/ir3", F_OK) == 0 && access(METAL_CACHE "/ir3", W_OK) != 0)) {
		snprintf(cache, sizeof(cache), METAL_CACHE "-%u", (unsigned)getuid());
		mkdir(cache, 0755);
		say("metal: %s is not writable: caches in %s\n", METAL_CACHE, cache);
	}
	if ((device = open_device(METAL_VULKAN, cache, 1, metal_missing)) == NULL) {
		char text[512] = "";

		if (first_problem != NULL) {
			first_problem(text, sizeof(text));
		}
		say("metal: OFF: no device: %s\n", text);
		return 0;
	}
	metal_wrap_pipelines(device);
	before = create();                      /* (Metal's device array made: none found) */
	add(device);
	after = create();
	say("metal: device %p registered (default before %p, now %p: %s)\n", device, before, after,
	    after == device ? "ours" : "NOT ours");
	return after == device;
}

/*
 * Metal client: CAMetalLayer refuses the extended-range formats (550-555, the *_XR ones) on our device
 * ("CAMetalLayerInvalid: unsupported extended range format"), which the Astronomy wallpaper (AegirPoster)
 * asks for at launch: it aborted at every launch. Its layer gets BGRA8 (sRGB where the XR format was sRGB)
 * instead, as backboardd's pipelines do (metal_wrap_pipelines).
 */
static void (*orig_set_pixel_format)(id, SEL, unsigned long);

static void
my_set_pixel_format(id layer, SEL selector, unsigned long format)
{
	if (format >= 550 && format <= 555) {
		unsigned long instead = (format == 553 || format == 555) ? 81 : 80;     /* BGRA8Unorm(_sRGB) */
		static int said;
		if (!said++)
			say("metal client: CAMetalLayer pixel format %lu -> %lu\n", format, instead);
		format = instead;
	}
	orig_set_pixel_format(layer, selector, format);
}

static void
metal_client_layer_formats(void)
{
	Class layer = objc_getClass("CAMetalLayer");
	Method method = layer != Nil ? class_getInstanceMethod(layer, sel_registerName("setPixelFormat:")) : NULL;

	if (method == NULL) {
		say("metal client: no -[CAMetalLayer setPixelFormat:]; extended-range formats left as they are\n");
		return;
	}
	orig_set_pixel_format = (void (*)(id, SEL, unsigned long))method_setImplementation(method, (IMP)my_set_pixel_format);
}

/* The GL library: beside this one (dladdr), or $BLUEEAGL_GL */
static void *
load_gl(void)
{
	char path[1024];
	const char *forced = getenv("BLUEEAGL_GL");
	Dl_info self;
	void *library;

	if (forced != NULL && *forced != 0) {
		snprintf(path, sizeof(path), "%s", forced);
	} else if (dladdr((const void *)load_gl, &self) != 0 && self.dli_fname != NULL && strrchr(self.dli_fname, '/') != NULL) {
		snprintf(path, sizeof(path), "%.*s/%s", (int)(strrchr(self.dli_fname, '/') - self.dli_fname), self.dli_fname,
		    GL_LIBRARY);
	} else {
		snprintf(path, sizeof(path), "/usr/lib/%s", GL_LIBRARY);
	}
	say("loading %s\n", path);
	if ((library = dlopen(path, RTLD_NOW | RTLD_LOCAL)) == NULL) {
		say("OFF: %s\n", dlerror());
	}
	return library;
}

__attribute__((constructor)) static void
blueeagl_init(void)
{
	const char *name = getprogname(), *off = NULL;
	int window_server = name != NULL && strcmp(name, "backboardd") == 0;
	int forced = env_on("BLUEEAGL_FORCE");
	size_t length = 0;
	const void *cache = _dyld_get_shared_cache_range(&length);
	const char *argument;
	void *library;

	/* A Metal client: a process other than the window server that draws with Metal itself,
	 * e.g. the Astronomy and Pride wallpaper extensions, which abort or draw nothing without a
	 * device. Only our device is registered: no CoreAnimation or EAGL hooks. Set in the
	 * extension's Info.plist (XPCService EnvironmentVariables) with DYLD_INSERT_LIBRARIES. */
	/* Apps: ElleKit loads this as a tweak (/var/jb/usr/lib/TweakInject/BlueMetal.dylib, filtered to
	 * UIKit programs), so every app gets the Metal device too. SpringBoard stays out (its drawing
	 * is the window server's). /var/mobile/blueeagl.apps.off turns it off. */
	Dl_info self;
	int as_tweak = !window_server && dladdr((const void *)blueeagl_init, &self) && self.dli_fname != NULL &&
	    strstr(self.dli_fname, "/TweakInject/") != NULL && name != NULL && strcmp(name, "SpringBoard") != 0 &&
	    access("/var/mobile/blueeagl.apps.off", F_OK) != 0;
	if (!window_server && (env_on("BLUEEAGL_METAL_CLIENT") || as_tweak)) {
		if (env_on("BLUEEAGL_OFF") || access(KILL_FILE, F_OK) == 0 ||
		    access("/var/mobile/blueeagl.client.off", F_OK) == 0 || !gpu_present()) {
			return;
		}
		setenv("FD_MESA_DEBUG", "noubwc,sysmem", 0);
		setenv("MESA_SHADER_CACHE_DIR", "/private/var/mobile/Library/Caches/bluegl", 0);
		say("metal client %s pid %d: %s\n", name, getpid(), metal_device() ? "device registered" : "no device");
		metal_client_layer_formats();
		return;
	}
	if (!window_server && !forced && (name == NULL || strcmp(name, "eagl-test") != 0)) {
		return;                         /* not ours to touch */
	}
	say("blueeagl in %s pid %d (%s)\n", name, getpid(), forced ? "BLUEEAGL_FORCE" : "by name");
	/* the kill switches, before anything else is done */
	if (env_on("BLUEEAGL_OFF")) {
		off = "environment BLUEEAGL_OFF";
	} else if ((argument = blog_bootarg("blueeagl")) != NULL && argument[0] == '0') {
		off = "boot-arg blueeagl=0";
	} else if (access(KILL_FILE, F_OK) == 0) {
		off = "file " KILL_FILE;
	} else if (window_server && crash_looping()) {
		off = "crash counter";
	} else if (!forced && !gpu_present()) {
		off = "no " BLUEGPU_SERVICE " service (kernel 6d not in this boot)";
	}
	if (off != NULL) {
		say("OFF (%s): CoreAnimation keeps its software renderer\n", off);
		return;
	}
	if (cache != NULL) {
		slide = (uintptr_t)cache - CACHE_BASE;
	}
	if (window_server) {
		/* As flame: without this the window server's framebuffer is 'b3a8' (BGRA10_XR, 2 planes), which
		 * attachImage can't render into; CA reads the key when it makes its display, after this. */
		CFPreferencesSetAppValue(CFSTR("CAEnableDeepFramebuffer"), kCFBooleanFalse, kCFPreferencesCurrentApplication);
		/* Mesa's needs on this kernel (no UBWC, sysmem rendering) unless glenv= says otherwise:
		 * saves 34 bytes of the 607-byte boot command line. */
		setenv("FD_MESA_DEBUG", "noubwc,sysmem", 0);
		/* Mesa's disk shader cache (built with -Dshader-cache=enabled): a shader is compiled
		 * once per phone instead of at its first use in every boot, which is what made the
		 * 100-150 ms frames when an app or effect appeared for the first time. */
		setenv("MESA_SHADER_CACHE_DIR", "/private/var/mobile/Library/Caches/bluegl", 0);
		say("CAEnableDeepFramebuffer = NO for %s\n", name);
		ca_environment();
		compile_shaders_said = strstr(blog_bootargs(), "glcompile=1") != NULL;
		watch_for_faults();
	}
	if (window_server && metal_mode()) {
		{
			char words[256] = "";
			FILE *f = fopen("/var/mobile/blueeagl.args", "r");

			if (f != NULL) {
				size_t got = fread(words, 1, sizeof(words) - 1, f);

				words[got] = 0;
				fclose(f);
			}
			metal_timeline = strstr(words, "touch_lat=1") != NULL || strstr(blog_bootargs(), "touch_lat=1") != NULL;
			thread_watch = strstr(words, "thr=1") != NULL;
			words_overdrive = strstr(words, "overdrive=1") != NULL;
			{
				const char *mp = strstr(words, "m2vpri=");
				m2v_pri = mp != NULL ? atoi(mp + 7) : 0;
			}
			/* env:NAME=VALUE words: environment for the Metal frontend and the runtime (e.g. env:SHENG_DIAG=1,
			 * the frontend's frame trace), set before they load */
			for (char *w = strtok(words, " \t\n"); w != NULL; w = strtok(NULL, " \t\n")) {
				char *eq;

				if (strncmp(w, "env:", 4) == 0 && (eq = strchr(w + 4, '=')) != NULL && eq != w + 4) {
					*eq = 0;
					setenv(w + 4, eq + 1, 1);
					say("metal: %s=%s from blueeagl.args\n", w + 4, eq + 1);
				}
				/* stderr:PATH: the render server's standard error (launchd gives it none) appended to PATH, for
				 * the frontend's own reports there (env:NATIVE_METAL_TIMING=1: its telemetry table every 20 s,
				 * texture formats and the last refused surface; env:NMB_LOG_STDERR=1: its problem lines) */
				else if (strncmp(w, "stderr:", 7) == 0 && w[7] == '/') {
					int fd = open(w + 7, O_WRONLY | O_CREAT | O_APPEND, 0644);

					if (fd >= 0) {
						dup2(fd, 2);
						close(fd);
						say("metal: standard error to %s\n", w + 7);
					} else
						say("metal: stderr:%s: cannot open\n", w + 7);
				}
			}
		}
		metal_no_cif10();
		if (words_overdrive == 0)
			metal_no_overdrive();
		surface_watch();
		metal_device();
		if (metal_timeline)
			timeline_watch_commits();
		if (thread_watch || m2v_pri > 0) {
			pthread_t t;
			pthread_create(&t, NULL, threads_watch, NULL);
			pthread_detach(t);
		}
		if (cache != NULL) {
			/* only the server's renderer hooks (they log whether it has an accelerated one); no GL */
			orig_renderer = replace_virtual("renderer", VSLOT(VT_EAGL_SERVER, 0x1a0), EXPECT_RENDERER, my_renderer);
			orig_render_update = replace_virtual("render_update", VSLOT(VT_EAGL_SERVER, 0x178), EXPECT_RENDER_UPDATE,
			    my_render_update);
		}
		say("ON in %s: Metal mode (" METAL_FILE "), no EAGL\n", name);
		return;
	}
	if ((library = load_gl()) == NULL) {
		return;
	}
	gl_function_values = (void (*)(void *, unsigned, unsigned, size_t, size_t, const float *))dlsym(library,
	    "hakios_gl_function_values");
	gl_function_refused = (void (*)(unsigned))dlsym(library, "hakios_gl_function_refused");
	gl_calls = (unsigned long (*)(void))dlsym(library, "hakios_gl_calls");
	if (window_server) {
		if (cache == NULL) {
			say("no shared cache range: window server hooks left out\n");
		} else {
			window_server_hooks();
			surface_watch();
		}
	}
	say("ON in %s: EAGLContext is ours (cache slide %#lx)\n", name, slide);
}
