/*
 * blueinstall_core: sideloading shared by the blueinstall tool and the
 * BlueInstaller app (tools/apps/installer): an .ipa or .app goes to installd
 * as a user app (MIInstallerClient, domain 3, PackageType Developer).
 *
 * Needs bluemis in installd (boot with blueapps=1), which accepts self-signed and
 * foreign-signed apps. An .ipa is unpacked under the given directory (bluezip.c)
 * and removed afterwards. Apps from the App Store are FairPlay-encrypted
 * (cryptid 1): they are refused with a message, as they can't run without
 * Apple's keys. Reinstalling over an installed copy failed in installd here
 * (README "Apps"), so a reinstall is an uninstall and a fresh install: the
 * app's data is lost.
 */
#import "blueinstall_core.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "bluezip.h"

@interface MIInstallerClient : NSObject
+ (instancetype)installerWithProgressBlock:(void (^)(id))block;
- (void)installURL:(NSURL *)url identity:(id)identity targetingDomain:(unsigned long)domain
    withOptions:(id)options returningResultInfo:(BOOL)info
    completion:(void (^)(BOOL, id, id, NSError *))completion;
@end
@interface MIAppIdentity : NSObject
- (instancetype)initWithBundleID:(NSString *)bundleID;
@end
@interface MIInstallOptions : NSObject
- (instancetype)initWithLegacyOptionsDictionary:(NSDictionary *)d;
- (void)setBundleIdentifier:(NSString *)v;
@end
@interface LSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (BOOL)applicationIsInstalled:(NSString *)bid;
- (BOOL)uninstallApplication:(NSString *)bid withOptions:(NSDictionary *)options;
- (NSArray *)allInstalledApplications;
@end
@interface LSApplicationProxy : NSObject
@property (readonly) NSString *applicationType;
@property (readonly) NSString *bundleIdentifier;
@property (readonly) NSString *localizedName;
@property (readonly) NSString *shortVersionString;
@end

static LSApplicationWorkspace *
workspace(void)
{
	Class c = NSClassFromString(@"LSApplicationWorkspace");
	return c ? [c defaultWorkspace] : nil;
}

/* 1: some arm64 slice has LC_ENCRYPTION_INFO(_64) with cryptid != 0; 0: not; -1: unreadable */
static int
encrypted(const char *path)
{
	NSData *d = [NSData dataWithContentsOfFile:@(path) options:NSDataReadingMappedIfSafe error:nil];
	if (d == nil || d.length < sizeof(struct mach_header_64)) {
		return -1;
	}
	const uint8_t *p = d.bytes;
	size_t len = d.length;
	uint32_t offs[8], n = 0;
	if (OSSwapBigToHostInt32(*(const uint32_t *)p) == FAT_MAGIC) {
		uint32_t na = OSSwapBigToHostInt32(((const struct fat_header *)p)->nfat_arch);
		const struct fat_arch *fa = (const struct fat_arch *)(p + sizeof(struct fat_header));
		for (uint32_t i = 0; i < na && n < 8 && (const uint8_t *)(fa + i + 1) <= p + len; i++) {
			offs[n++] = OSSwapBigToHostInt32(fa[i].offset);
		}
	} else {
		offs[n++] = 0;
	}
	for (uint32_t i = 0; i < n; i++) {
		if (offs[i] + sizeof(struct mach_header_64) > len) {
			continue;
		}
		const struct mach_header_64 *mh = (const void *)(p + offs[i]);
		if (mh->magic != MH_MAGIC_64) {
			continue;
		}
		const uint8_t *lc = (const uint8_t *)(mh + 1), *end = lc + mh->sizeofcmds;
		if (end > p + len) {
			continue;
		}
		for (uint32_t k = 0; k < mh->ncmds && lc + sizeof(struct load_command) <= end; k++) {
			const struct load_command *l = (const void *)lc;
			if ((l->cmd == LC_ENCRYPTION_INFO_64 || l->cmd == LC_ENCRYPTION_INFO) &&
			    lc + sizeof(struct encryption_info_command) <= end &&
			    ((const struct encryption_info_command *)lc)->cryptid != 0) {
				return 1;
			}
			if (l->cmdsize == 0) {
				break;
			}
			lc += l->cmdsize;
		}
	}
	return 0;
}

BOOL
bii_load(BIILog log)
{
	if (!dlopen("/System/Library/PrivateFrameworks/MobileInstallation.framework/MobileInstallation", RTLD_NOW)) {
		log([NSString stringWithFormat:@"can't load MobileInstallation: %s", dlerror()]);
		return NO;
	}
	return YES;
}

BOOL
bii_uninstall(NSString *bid, BIILog log)
{
	LSApplicationWorkspace *ws = workspace();
	if (ws == nil || ![ws respondsToSelector:@selector(uninstallApplication:withOptions:)]) {
		log(@"no LSApplicationWorkspace uninstall here");
		return NO;
	}
	BOOL ok = [ws uninstallApplication:bid withOptions:nil];
	log([NSString stringWithFormat:@"uninstall %@: %@", bid, ok ? @"done" : @"FAILED"]);
	return ok;
}

NSArray<NSDictionary *> *
bii_user_apps(void)
{
	NSMutableArray *out = [NSMutableArray array];
	for (LSApplicationProxy *p in [workspace() allInstalledApplications]) {
		if ([p.applicationType isEqualToString:@"User"] && p.bundleIdentifier != nil) {
			[out addObject:@{ @"id" : p.bundleIdentifier, @"name" : p.localizedName ?: p.bundleIdentifier,
			                  @"version" : p.shortVersionString ?: @"" }];
		}
	}
	[out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
		return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
	}];
	return out;
}

static int
install_app(NSString *app, BIILog log)
{
	NSURL *url = [NSURL fileURLWithPath:app];
	NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[url URLByAppendingPathComponent:@"Info.plist"]];
	NSString *bid = info[@"CFBundleIdentifier"], *exe = info[@"CFBundleExecutable"];
	if (bid == nil || exe == nil) {
		log([NSString stringWithFormat:@"%@: no CFBundleIdentifier / CFBundleExecutable in Info.plist", app]);
		return 1;
	}
	NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: exe;
	log([NSString stringWithFormat:@"%@ (%@, version %@)", name, bid, info[@"CFBundleShortVersionString"] ?: @"?"]);
	int enc = encrypted([app stringByAppendingPathComponent:exe].fileSystemRepresentation);
	if (enc == 1) {
		log([NSString stringWithFormat:@"%@ is encrypted (an App Store copy, FairPlay): it can't run on this phone. "
		    "Use a decrypted IPA, or build the app from source.", exe]);
		return 1;
	}
	if (enc < 0) {
		log([NSString stringWithFormat:@"can't read the executable %@", exe]);
		return 1;
	}
	LSApplicationWorkspace *ws = workspace();
	if (ws != nil && [ws applicationIsInstalled:bid]) {
		log(@"already installed: removing the old copy first (its data goes with it)");
		if (!bii_uninstall(bid, log)) {
			return 1;
		}
	}
	id identity = [[NSClassFromString(@"MIAppIdentity") alloc] initWithBundleID:bid];
	MIInstallOptions *o = [[NSClassFromString(@"MIInstallOptions") alloc]
	    initWithLegacyOptionsDictionary:@{ @"PackageType" : @"Developer", @"CFBundleIdentifier" : bid }];
	[o setBundleIdentifier:bid];
	__block int failed = 0;
	NSDate *t0 = [NSDate date];
	dispatch_semaphore_t done = dispatch_semaphore_create(0);
	MIInstallerClient *c = [NSClassFromString(@"MIInstallerClient") installerWithProgressBlock:^(id p) {}];
	[c installURL:url identity:identity targetingDomain:3 withOptions:o returningResultInfo:YES
	    completion:^(BOOL ok, id a, id b, NSError *e) {
		log([NSString stringWithFormat:@"%@ after %.1f s", ok && e == nil ? @"installed" : @"FAILED", -t0.timeIntervalSinceNow]);
		if (e != nil) {
			log(e.localizedDescription ?: e.description);
			failed = 1;
		}
		dispatch_semaphore_signal(done);
	}];
	dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
	return failed;
}

int
bii_install(NSString *path, NSString *workdir, BIILog log)
{
	if (![path.pathExtension.lowercaseString isEqualToString:@"ipa"]) {
		return install_app(path.stringByStandardizingPath, log);
	}
	NSString *dir = [workdir stringByAppendingPathComponent:[NSString stringWithFormat:@"blueinstall.%d", getpid()]];
	NSFileManager *fm = NSFileManager.defaultManager;
	[fm removeItemAtPath:dir error:nil];
	if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]) {
		log([NSString stringWithFormat:@"can't make %@", dir]);
		return 1;
	}
	char err[512];
	int n = bluezip_extract(path.fileSystemRepresentation, dir.fileSystemRepresentation, err, sizeof(err));
	int ret = 1;
	if (n < 0) {
		log([NSString stringWithFormat:@"unpacking %@: %s", path.lastPathComponent, err]);
	} else {
		NSString *payload = [dir stringByAppendingPathComponent:@"Payload"];
		NSString *app = nil;
		for (NSString *f in [fm contentsOfDirectoryAtPath:payload error:nil]) {
			if ([f.pathExtension isEqualToString:@"app"]) {
				app = [payload stringByAppendingPathComponent:f];
				break;
			}
		}
		if (app == nil) {
			log([NSString stringWithFormat:@"no Payload/*.app in %@", path.lastPathComponent]);
		} else {
			log([NSString stringWithFormat:@"unpacked %d files", n]);
			ret = install_app(app, log);
		}
	}
	[fm removeItemAtPath:dir error:nil];
	return ret;
}
