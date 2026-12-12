/*
 * blueinstall: install an .ipa or an .app bundle as a user app (sideloading).
 *
 *   blueinstall APP.ipa | APP.app     install; an installed copy with the same bundle id is removed first
 *   blueinstall -u BUNDLE.ID          uninstall
 *   blueinstall -r APP.ipa            install, then delete the .ipa (tools/sideload.sh)
 *   blueinstall -l                    list installed user apps
 *
 * The work is in blueinstall_core.m (shared with tools/apps/installer).
 * Built by tools/bluerun/build-blueinstall.sh (ad-hoc, entitlements blueinstall.ent).
 */
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#import "blueinstall_core.h"

int
main(int argc, char **argv)
{
	@autoreleasepool {
		BIILog log = ^(NSString *line) {
			printf("blueinstall: %s\n", line.UTF8String);
			fflush(stdout);
		};
		if (argc == 2 && strcmp(argv[1], "-l") == 0) {
			for (NSDictionary *a in bii_user_apps()) {
				printf("%s\t%s\t%s\n", [a[@"id"] UTF8String], [a[@"name"] UTF8String], [a[@"version"] UTF8String]);
			}
			return 0;
		}
		if (argc == 3 && strcmp(argv[1], "-u") == 0) {
			return bii_uninstall(@(argv[2]), log) ? 0 : 1;
		}
		int remove_ipa = 0;
		if (argc == 3 && strcmp(argv[1], "-r") == 0) {
			remove_ipa = 1;
			argv++;
			argc--;
		}
		if (argc != 2) {
			fprintf(stderr, "usage: blueinstall [-r] APP.ipa | APP.app\n       blueinstall -u BUNDLE.ID\n       blueinstall -l\n");
			return 2;
		}
		if (!bii_load(log)) {
			return 1;
		}
		int ret = bii_install(@(argv[1]), @"/private/var/tmp", log);
		if (remove_ipa) {
			(void)unlink(argv[1]);
		}
		return ret;
	}
}
