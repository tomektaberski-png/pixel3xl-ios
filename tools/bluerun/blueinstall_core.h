/* blueinstall_core.m: sideloading shared by blueinstall and BlueInstaller.app. */
#import <Foundation/Foundation.h>

typedef void (^BIILog)(NSString *line);

/* Load MobileInstallation once before the others; NO (and a log line) if it can't. */
BOOL bii_load(BIILog log);
/* Install an .ipa (unpacked under workdir) or an .app; 0 when installed. Blocks until installd answers. */
int bii_install(NSString *path, NSString *workdir, BIILog log);
BOOL bii_uninstall(NSString *bundleID, BIILog log);
/* Installed user apps: { id, name, version }, sorted by name. */
NSArray<NSDictionary *> *bii_user_apps(void);
