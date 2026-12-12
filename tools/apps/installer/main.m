/*
 * BlueInstaller.app: sideloading on the phone itself.
 *
 * "Install IPA..." picks an .ipa in Files; an .ipa opened from Safari's
 * downloads or Files ("Open in BlueInstaller") is installed the same way. The
 * install itself is tools/bluerun/blueinstall_core.m, as in the blueinstall
 * tool: installd takes it as a user app thanks to bluemis (blueapps=1).
 * Installed user apps are listed below; swipe one to delete it.
 *
 * MIT licence.
 */
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "blueinstall_core.h"

@interface InstallerVC : UITableViewController <UIDocumentPickerDelegate>
@property (strong) NSMutableString *log;
@property (strong) NSArray<NSDictionary *> *apps;
@property BOOL busy;
- (void)installFile:(NSURL *)url;
@end

enum { SecAction, SecLog, SecApps, SecCount };

@implementation InstallerVC

- (instancetype)init
{
	self = [super initWithStyle:UITableViewStyleInsetGrouped];
	self.title = @"BlueInstaller";
	self.log = [NSMutableString string];
	self.apps = @[];
	return self;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	[self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"c"];
	[self reloadApps];
}

- (void)reloadApps
{
	self.apps = bii_user_apps();
	[self.tableView reloadData];
}

- (void)append:(NSString *)line
{
	dispatch_async(dispatch_get_main_queue(), ^{
		[self.log appendFormat:@"%@%@", self.log.length ? @"\n" : @"", line];
		[self.tableView reloadSections:[NSIndexSet indexSetWithIndex:SecLog] withRowAnimation:UITableViewRowAnimationNone];
	});
}

- (void)installFile:(NSURL *)url
{
	if (self.busy) {
		[self append:@"busy: one install at a time"];
		return;
	}
	self.busy = YES;
	[self.log setString:@""];
	[self append:[NSString stringWithFormat:@"installing %@", url.lastPathComponent]];
	[self.tableView reloadData];
	/* a private copy: the picked or opened file may go away under us */
	NSString *copy = [NSTemporaryDirectory() stringByAppendingPathComponent:url.lastPathComponent];
	NSFileManager *fm = NSFileManager.defaultManager;
	[fm removeItemAtPath:copy error:nil];
	BOOL scoped = [url startAccessingSecurityScopedResource];
	NSError *err = nil;
	BOOL ok = [fm copyItemAtURL:url toURL:[NSURL fileURLWithPath:copy] error:&err];
	if (scoped) {
		[url stopAccessingSecurityScopedResource];
	}
	if (!ok) {
		[self append:[NSString stringWithFormat:@"can't read it: %@", err.localizedDescription]];
		self.busy = NO;
		return;
	}
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		BIILog log = ^(NSString *line) { [self append:line]; };
		int ret = bii_load(log) ? bii_install(copy, NSTemporaryDirectory(), log) : 1;
		[fm removeItemAtPath:copy error:nil];
		/* files handed over with "Open in" land in Documents/Inbox */
		NSString *inbox = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
		    stringByAppendingPathComponent:@"Inbox"];
		[fm removeItemAtPath:inbox error:nil];
		dispatch_async(dispatch_get_main_queue(), ^{
			self.busy = NO;
			[self append:ret == 0 ? @"done: the app is on the home screen" : @"not installed"];
			[self reloadApps];
		});
	});
}

- (void)pickIPA
{
	UTType *ipa = [UTType typeWithFilenameExtension:@"ipa"] ?: UTTypeData;
	UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc]
	    initForOpeningContentTypes:@[ ipa, UTTypeZIP ] asCopy:YES];
	p.delegate = self;
	[self presentViewController:p animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
	if (urls.firstObject) {
		[self installFile:urls.firstObject];
	}
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)t
{
	return SecCount;
}

- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s
{
	return s == SecAction ? 1 : s == SecLog ? (self.log.length ? 1 : 0) : MAX((NSInteger)self.apps.count, 1);
}

- (NSString *)tableView:(UITableView *)t titleForHeaderInSection:(NSInteger)s
{
	return s == SecLog ? (self.log.length ? @"Log" : nil) : s == SecApps ? @"Installed apps (swipe to delete)" : nil;
}

- (NSString *)tableView:(UITableView *)t titleForFooterInSection:(NSInteger)s
{
	return s == SecAction ? @"Or open an .ipa from Safari or Files with \"Open in BlueInstaller\". "
	    "App Store copies are encrypted and can't run here." : nil;
}

- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip
{
	UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
	c.textLabel.numberOfLines = 0;
	if (ip.section == SecAction) {
		c.textLabel.text = self.busy ? @"Installing..." : @"Install IPA...";
		c.textLabel.textColor = self.busy ? UIColor.secondaryLabelColor : UIColor.systemBlueColor;
	} else if (ip.section == SecLog) {
		c.textLabel.text = self.log;
		c.textLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
		c.selectionStyle = UITableViewCellSelectionStyleNone;
	} else if (self.apps.count == 0) {
		c.textLabel.text = @"none yet";
		c.textLabel.textColor = UIColor.secondaryLabelColor;
		c.selectionStyle = UITableViewCellSelectionStyleNone;
	} else {
		NSDictionary *a = self.apps[ip.row];
		c.textLabel.text = a[@"name"];
		c.detailTextLabel.text = [NSString stringWithFormat:@"%@  %@", a[@"id"], a[@"version"]];
		c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
		c.selectionStyle = UITableViewCellSelectionStyleNone;
	}
	return c;
}

- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)ip
{
	[t deselectRowAtIndexPath:ip animated:YES];
	if (ip.section == SecAction && !self.busy) {
		[self pickIPA];
	}
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)t
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip
{
	if (ip.section != SecApps || self.apps.count == 0) {
		return nil;
	}
	NSDictionary *a = self.apps[ip.row];
	if ([a[@"id"] isEqualToString:NSBundle.mainBundle.bundleIdentifier]) {
		return nil;
	}
	UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
	    title:@"Delete" handler:^(UIContextualAction *action, UIView *v, void (^done)(BOOL)) {
		UIAlertController *ask = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Delete %@?", a[@"name"]]
		    message:@"The app and its data are removed." preferredStyle:UIAlertControllerStyleAlert];
		[ask addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel
		    handler:^(UIAlertAction *x) { done(NO); }]];
		[ask addAction:[UIAlertAction actionWithTitle:@"Delete" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
			[self.log setString:@""];
			BOOL ok = bii_uninstall(a[@"id"], ^(NSString *line) { [self append:line]; });
			done(ok);
			[self reloadApps];
		}]];
		[self presentViewController:ask animated:YES completion:nil];
	}];
	return [UISwipeActionsConfiguration configurationWithActions:@[ del ]];
}

@end

@interface InstallerDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@property (strong) InstallerVC *vc;
@end

@implementation InstallerDelegate

- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options
{
	self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
	self.vc = [InstallerVC new];
	UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:self.vc];
	nav.navigationBar.prefersLargeTitles = YES;
	self.window.rootViewController = nav;
	[self.window makeKeyAndVisible];
	return YES;
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary *)options
{
	if (url.isFileURL) {
		[self.vc installFile:url];
		return YES;
	}
	return NO;
}

@end

int
main(int argc, char *argv[])
{
	@autoreleasepool {
		return UIApplicationMain(argc, argv, nil, NSStringFromClass([InstallerDelegate class]));
	}
}
