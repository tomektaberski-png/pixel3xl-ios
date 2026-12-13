/*
 * metal-register - the first step of CoreAnimation on Metal: is our device the system's?
 *
 *   metal-register [LIBRARY.metallib ...]      (default QuartzCore's own default.metallib)
 *
 * 1. opens the bridge's device (as metal-triangle) and registers it with Metal's own
 *    MTLAddDevice, the call Metal's plug-in discovery makes;
 * 2. checks that MTLCreateSystemDefaultDevice() and MTLCopyAllDevices() -- what
 *    CoreAnimation asks -- now return it;
 * 3. loads each library (newLibraryWithURL) and makes a pipeline state of every
 *    function it can (compute: newComputePipelineStateWithFunction; vertex/fragment
 *    pairs are left to backboardd: their pairing is CoreAnimation's), counting what
 *    compiles, what is refused and why.
 *
 * Copyright (c) 2026 pixel3-ios. MIT licence.
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dlfcn.h>
#include <stdio.h>
#include <sys/stat.h>

extern "C" id native_bridge_metal_open(const char *loader, const char *cache, uint64_t registryID,
                                       void (*missing)(const char *, const char *));
extern "C" uint64_t native_bridge_metal_first_problem(char *out, size_t size);

static unsigned missing_count;

static void
missing(const char *cls, const char *sel)
{
	if (missing_count++ < 40)
		printf("metal-register: not implemented: [%s %s]\n", cls, sel);
}

int
main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IONBF, 0);       /* (a crash loses nothing said) */
	@autoreleasepool {
		const char *cache = "/var/mobile/Library/Caches/bluemetal";
		mkdir("/var/mobile/Library/Caches", 0755);
		mkdir(cache, 0755);

		id<MTLDevice> dev = native_bridge_metal_open("/usr/lib/bluevk.dylib", cache, 1, missing);
		if (!dev) {
			char t[512] = "";
			native_bridge_metal_first_problem(t, sizeof t);
			printf("metal-register: FAIL no device: %s\n", t);
			return 1;
		}
		printf("metal-register: device \"%s\"\n", dev.name.UTF8String);

		void (*add)(id) = (void (*)(id))dlsym(RTLD_DEFAULT, "MTLAddDevice");
		if (!add)
			add = (void (*)(id))dlsym(dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_NOW), "MTLAddDevice");
		if (!add) {
			printf("metal-register: FAIL Metal has no MTLAddDevice\n");
			return 1;
		}
		/*
		 * Metal makes its device array on the first look at the devices (with none found here); MTLAddDevice
		 * before that asserts _deviceArray != NULL (20H392, line 833). On iOS 16 the look is
		 * MTLCreateSystemDefaultDevice: MTLCopyAllDevices is macOS's, weakly bound to nothing here.
		 */
		NSArray *(*copy_all)(void) = (NSArray * (*)(void)) dlsym(RTLD_DEFAULT, "MTLCopyAllDevices");
		id<MTLDevice> before = MTLCreateSystemDefaultDevice();
		printf("metal-register: before: default %s; MTLCopyAllDevices %s\n", before ? before.name.UTF8String : "nil",
		    copy_all ? "present" : "absent");
		add(dev);
		id<MTLDevice> sys = MTLCreateSystemDefaultDevice();
		NSArray *all = copy_all ? copy_all() : nil;
		printf("metal-register: MTLAddDevice done; system default %s (%s); %s\n", sys ? sys.name.UTF8String : "nil",
		    sys == dev ? "ours" : "NOT ours",
		    !all ? "no device list to read" : [all containsObject:dev] ? "ours in the device list" : "ours NOT in the device list");

		NSMutableArray *paths = [NSMutableArray array];
		for (int i = 1; i < argc; i++)
			[paths addObject:@(argv[i])];
		if (paths.count == 0)
			[paths addObject:@"/System/Library/Frameworks/QuartzCore.framework/default.metallib"];
		int bad = 0;
		for (NSString *p in paths) {
			NSError *err = nil;
			id<MTLLibrary> lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:p] error:&err];
			if (!lib) {
				printf("metal-register: %s: FAIL library: %s\n", p.UTF8String,
				    err.localizedDescription.UTF8String ?: "?");
				bad++;
				continue;
			}
			unsigned fns = 0, made = 0, kernels = 0, refused = 0, graphics = 0;
			for (NSString *name in lib.functionNames) {
				fns++;
				id<MTLFunction> f = [lib newFunctionWithName:name];
				if (!f) {
					printf("metal-register:   %s: no function\n", name.UTF8String);
					refused++;
					continue;
				}
				if (f.functionType != MTLFunctionTypeKernel) {
					graphics++;
					continue;
				}
				kernels++;
				err = nil;
				id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:f error:&err];
				if (ps) {
					made++;
				} else {
					refused++;
					printf("metal-register:   %s: refused: %s\n", name.UTF8String,
					    err.localizedDescription.UTF8String ?: "?");
				}
			}
			printf("metal-register: %s: %u functions (%u vertex/fragment, %u kernels: %u made, %u refused)\n",
			    p.lastPathComponent.UTF8String, fns, graphics, kernels, made, refused);
		}
		printf("metal-register: %s, %u unimplemented selector(s) met\n", sys == dev && !bad ? "PASS" : "FAIL",
		    missing_count);
		return sys == dev && !bad ? 0 : 1;
	}
}
