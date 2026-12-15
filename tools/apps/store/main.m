/*
 * BlueStore.app: an app store for the phone.
 *
 * The catalog (catalog.json, bundled, refreshed from the repository) lists apps whose authors publish
 * iOS builds themselves: each names a GitHub repository and a regular expression for the release file,
 * and the newest matching release is asked of GitHub's API. Catalogs in the AltStore source format
 * can be added under Updates > Sources. Installing downloads the .ipa and hands it to
 * blueinstall_core.m, as BlueInstaller does (installd takes it as a user app thanks to bluemis).
 *
 * Tabs: Discover (featured cards), Apps, Games, Search, Updates (updates, installed, sources).
 *
 * MIT licence.
 */
#import <UIKit/UIKit.h>
#import "blueinstall_core.h"

static NSString *const BSCatalogURL =
	@"https://raw.githubusercontent.com/tomektaberski-png/pixel3xl-ios/master/tools/apps/store/catalog.json";
static NSString *const BSChanged = @"BSChanged";

static UIColor *
hexColor(NSString *hex, UIColor *fallback)
{
	if (![hex isKindOfClass:NSString.class])
		return fallback;
	NSString *h = [hex stringByReplacingOccurrencesOfString:@"#" withString:@""];
	if (h.length != 6)
		return fallback;
	unsigned v = 0;
	[[NSScanner scannerWithString:h] scanHexInt:&v];
	return [UIColor colorWithRed:((v >> 16) & 255) / 255.0 green:((v >> 8) & 255) / 255.0 blue:(v & 255) / 255.0 alpha:1];
}

static NSString *
str(id v)
{
	return [v isKindOfClass:NSString.class] ? v : nil;
}

static NSString *
normVersion(NSString *v)
{
	v = v.lowercaseString ?: @"";
	if ([v hasPrefix:@"builds/"])
		v = [v substringFromIndex:7];
	if ([v hasPrefix:@"v"])
		v = [v substringFromIndex:1];
	return v;
}

typedef NS_ENUM(NSInteger, BSState) { BSIdle, BSDownloading, BSInstalling };

@interface BSApp : NSObject
@property (copy) NSString *key, *name, *subtitle, *developer, *category, *about, *repo, *asset, *bundleHint, *iconURL, *source;
@property (strong) UIColor *accent;
@property BOOL prerelease;
@property (copy) NSString *version, *downloadURL, *notes, *date;
@property long long size;
@property BOOL resolving, failed;
@property BSState state;
@property float progress;
@property (copy) NSString *lastError;
@end
@implementation BSApp
@end

@interface BSStore : NSObject <NSURLSessionDownloadDelegate>
@property (strong) NSArray<BSApp *> *apps;
@property (strong) NSArray<NSDictionary *> *installed;     /* bii_user_apps() */
@property (strong) NSURLSession *session;
@property (strong) NSMutableDictionary<NSNumber *, BSApp *> *tasks;
@property (strong) NSCache<NSString *, UIImage *> *icons;
@property (strong) dispatch_queue_t installQueue;
@property (strong) NSDate *lastPost;
+ (instancetype)shared;
- (void)reload;
- (NSArray<NSString *> *)sources;
- (void)setSources:(NSArray<NSString *> *)s;
- (NSDictionary *)installedEntry:(BSApp *)a;
- (BOOL)hasUpdate:(BSApp *)a;
- (void)get:(BSApp *)a;
- (void)open:(BSApp *)a;
- (void)icon:(BSApp *)a done:(void (^)(UIImage *))done;
@end

@implementation BSStore

+ (instancetype)shared
{
	static BSStore *s;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ s = [BSStore new]; });
	return s;
}

- (instancetype)init
{
	self = [super init];
	NSURLSessionConfiguration *c = NSURLSessionConfiguration.defaultSessionConfiguration;
	c.HTTPAdditionalHeaders = @{ @"User-Agent": @"BlueStore/1.0" };
	self.session = [NSURLSession sessionWithConfiguration:c delegate:self delegateQueue:NSOperationQueue.mainQueue];
	self.tasks = [NSMutableDictionary dictionary];
	self.icons = [NSCache new];
	self.installQueue = dispatch_queue_create("bluestore.install", DISPATCH_QUEUE_SERIAL);
	self.apps = @[];
	self.installed = @[];
	return self;
}

- (void)post
{
	[NSNotificationCenter.defaultCenter postNotificationName:BSChanged object:nil];
}

- (NSArray<NSString *> *)sources
{
	return [NSUserDefaults.standardUserDefaults stringArrayForKey:@"sources"] ?: @[];
}

- (void)setSources:(NSArray<NSString *> *)s
{
	[NSUserDefaults.standardUserDefaults setObject:s forKey:@"sources"];
	[self reload];
}

- (void)refreshInstalled
{
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		NSArray *list = bii_user_apps() ?: @[];
		dispatch_async(dispatch_get_main_queue(), ^{
			self.installed = list;
			[self post];
		});
	});
}

/* The catalog's own entries (repo + asset). */
- (NSArray<BSApp *> *)appsFromCatalog:(NSDictionary *)d
{
	NSMutableArray *out = [NSMutableArray array];
	for (NSDictionary *e in [d[@"apps"] isKindOfClass:NSArray.class] ? d[@"apps"] : @[]) {
		if (![e isKindOfClass:NSDictionary.class] || !str(e[@"name"]))
			continue;
		BSApp *a = [BSApp new];
		a.key = str(e[@"key"]) ?: str(e[@"name"]);
		a.name = str(e[@"name"]);
		a.subtitle = str(e[@"subtitle"]) ?: @"";
		a.developer = str(e[@"developer"]) ?: @"";
		a.category = [str(e[@"category"]) isEqual:@"game"] ? @"game" : @"app";
		a.about = str(e[@"about"]) ?: @"";
		a.repo = str(e[@"repo"]);
		a.asset = str(e[@"asset"]) ?: @"\\.ipa$";
		a.prerelease = [e[@"prerelease"] boolValue];
		a.bundleHint = str(e[@"bundle"]);
		a.iconURL = str(e[@"icon"]);
		if (!a.iconURL && a.repo)
			a.iconURL = [NSString stringWithFormat:@"https://github.com/%@.png?size=240",
			    [a.repo componentsSeparatedByString:@"/"].firstObject];
		a.accent = hexColor(e[@"accent"], UIColor.systemBlueColor);
		a.source = @"BlueStore";
		[out addObject:a];
	}
	return out;
}

/* An AltStore-format source: apps carry their own versions. */
- (NSArray<BSApp *> *)appsFromSource:(NSDictionary *)d url:(NSString *)url
{
	NSMutableArray *out = [NSMutableArray array];
	NSString *sname = str(d[@"name"]) ?: url;
	for (NSDictionary *e in [d[@"apps"] isKindOfClass:NSArray.class] ? d[@"apps"] : @[]) {
		if (![e isKindOfClass:NSDictionary.class] || !str(e[@"name"]))
			continue;
		BSApp *a = [BSApp new];
		a.name = str(e[@"name"]);
		a.bundleHint = str(e[@"bundleIdentifier"]);
		a.key = [NSString stringWithFormat:@"%@|%@", url, a.bundleHint ?: a.name];
		a.subtitle = str(e[@"subtitle"]) ?: @"";
		a.developer = str(e[@"developerName"]) ?: @"";
		a.category = [str(e[@"category"]) isEqual:@"games"] ? @"game" : @"app";
		a.about = str(e[@"localizedDescription"]) ?: @"";
		a.iconURL = str(e[@"iconURL"]);
		a.accent = hexColor(e[@"tintColor"], UIColor.systemIndigoColor);
		a.source = sname;
		NSDictionary *v = [e[@"versions"] isKindOfClass:NSArray.class] && [e[@"versions"] count] ? e[@"versions"][0] : e;
		if ([v isKindOfClass:NSDictionary.class]) {
			a.version = str(v[@"version"]);
			a.downloadURL = str(v[@"downloadURL"]);
			a.size = [v[@"size"] longLongValue];
			a.notes = str(v[@"localizedDescription"]) ?: str(e[@"versionDescription"]);
			NSString *d = str(v[@"date"]) ?: str(e[@"versionDate"]);
			a.date = d.length >= 10 ? [d substringToIndex:10] : d;
		}
		a.failed = a.downloadURL == nil;
		if (a.name)
			[out addObject:a];
	}
	return out;
}

- (void)fetchJSON:(NSString *)url done:(void (^)(id))done
{
	NSURL *u = [NSURL URLWithString:url];
	if (!u) {
		done(nil);
		return;
	}
	NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:u cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
	[r setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
	[[NSURLSession.sharedSession dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
		id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
		dispatch_async(dispatch_get_main_queue(), ^{ done(obj); });
	}] resume];
}

/* The newest release of a.repo with a file matching a.asset. */
- (void)resolve:(BSApp *)a
{
	if (!a.repo)
		return;
	a.resolving = YES;
	NSString *url = [NSString stringWithFormat:@"https://api.github.com/repos/%@/releases?per_page=15", a.repo];
	[self fetchJSON:url done:^(id list) {
		a.resolving = NO;
		NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:a.asset options:0 error:nil];
		for (NSDictionary *rel in [list isKindOfClass:NSArray.class] ? list : @[]) {
			if (![rel isKindOfClass:NSDictionary.class] || ([rel[@"prerelease"] boolValue] && !a.prerelease) || [rel[@"draft"] boolValue])
				continue;
			for (NSDictionary *as in [rel[@"assets"] isKindOfClass:NSArray.class] ? rel[@"assets"] : @[]) {
				NSString *n = str(as[@"name"]);
				if (!n || !re || ![re firstMatchInString:n options:0 range:NSMakeRange(0, n.length)])
					continue;
				a.version = normVersion(str(rel[@"tag_name"]));
				a.downloadURL = str(as[@"browser_download_url"]);
				a.size = [as[@"size"] longLongValue];
				a.notes = str(rel[@"body"]);
				NSString *d = str(rel[@"published_at"]);
				a.date = d.length >= 10 ? [d substringToIndex:10] : d;
				a.failed = NO;
				[self post];
				return;
			}
		}
		a.failed = YES;
		[self post];
	}];
}

- (void)setCatalog:(NSDictionary *)catalog extra:(NSArray<BSApp *> *)extra
{
	NSMutableArray *all = [[self appsFromCatalog:catalog] mutableCopy];
	[all addObjectsFromArray:extra];
	self.apps = all;
	for (BSApp *a in all)
		[self resolve:a];
	[self post];
}

- (void)reload
{
	NSString *path = [NSBundle.mainBundle pathForResource:@"catalog" ofType:@"json"];
	NSDictionary *bundled = path ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] options:0 error:nil] : nil;
	[self setCatalog:bundled extra:@[]];
	[self refreshInstalled];
	[self fetchJSON:BSCatalogURL done:^(id remote) {
		NSDictionary *catalog = [remote isKindOfClass:NSDictionary.class] && [remote[@"apps"] isKindOfClass:NSArray.class] ? remote : bundled;
		NSMutableArray *extra = [NSMutableArray array];
		NSArray *srcs = self.sources;
		__block NSUInteger left = srcs.count;
		if (left == 0) {
			[self setCatalog:catalog extra:extra];
			return;
		}
		for (NSString *s in srcs) {
			[self fetchJSON:s done:^(id d) {
				if ([d isKindOfClass:NSDictionary.class])
					[extra addObjectsFromArray:[self appsFromSource:d url:s]];
				if (--left == 0)
					[self setCatalog:catalog extra:extra];
			}];
		}
	}];
}

- (NSDictionary *)installedEntry:(BSApp *)a
{
	NSString *learned = [NSUserDefaults.standardUserDefaults stringForKey:[@"bundle." stringByAppendingString:a.key ?: @""]];
	for (NSDictionary *e in self.installed)
		if ((learned && [e[@"id"] isEqual:learned]) || (a.bundleHint && [e[@"id"] isEqual:a.bundleHint]))
			return e;
	for (NSDictionary *e in self.installed)
		if ([e[@"name"] isKindOfClass:NSString.class] && [e[@"name"] caseInsensitiveCompare:a.name] == NSOrderedSame)
			return e;
	return nil;
}

- (BOOL)hasUpdate:(BSApp *)a
{
	NSDictionary *e = [self installedEntry:a];
	if (!e || !a.version || !a.downloadURL)
		return NO;
	NSString *have = normVersion(str(e[@"version"])), *want = normVersion(a.version);
	return have.length && ![want hasPrefix:have] && ![have hasPrefix:want];
}

- (void)get:(BSApp *)a
{
	if (a.state != BSIdle || !a.downloadURL)
		return;
	NSURL *u = [NSURL URLWithString:a.downloadURL];
	if (!u)
		return;
	a.state = BSDownloading;
	a.progress = 0;
	a.lastError = nil;
	NSURLSessionDownloadTask *t = [self.session downloadTaskWithURL:u];
	self.tasks[@(t.taskIdentifier)] = a;
	[t resume];
	[self post];
}

- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didWriteData:(int64_t)n
    totalBytesWritten:(int64_t)written totalBytesExpectedToWrite:(int64_t)total
{
	BSApp *a = self.tasks[@(t.taskIdentifier)];
	long long expect = total > 0 ? total : a.size;
	a.progress = expect > 0 ? (float)written / expect : 0;
	if (!self.lastPost || -self.lastPost.timeIntervalSinceNow > 0.2) {
		self.lastPost = [NSDate date];
		[self post];
	}
}

- (void)URLSession:(NSURLSession *)s downloadTask:(NSURLSessionDownloadTask *)t didFinishDownloadingToURL:(NSURL *)loc
{
	BSApp *a = self.tasks[@(t.taskIdentifier)];
	NSInteger code = [t.response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)t.response).statusCode : 200;
	if (!a || code >= 400)
		return;     /* didCompleteWithError reports it */
	NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
	[NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
	NSString *ipa = [dir stringByAppendingPathComponent:@"app.ipa"];
	NSError *err = nil;
	if (![NSFileManager.defaultManager moveItemAtURL:loc toURL:[NSURL fileURLWithPath:ipa] error:&err]) {
		a.state = BSIdle;
		a.lastError = err.localizedDescription;
		[self post];
		return;
	}
	a.state = BSInstalling;
	[self post];
	NSSet *before = [NSSet setWithArray:[self.installed valueForKey:@"id"]];
	NSMutableString *log = [NSMutableString string];
	dispatch_async(self.installQueue, ^{
		int ret = bii_load(^(NSString *l) { [log appendFormat:@"%@\n", l]; }) ?
		    bii_install(ipa, dir, ^(NSString *l) { [log appendFormat:@"%@\n", l]; }) : 1;
		NSArray *after = bii_user_apps() ?: @[];
		[NSFileManager.defaultManager removeItemAtPath:dir error:nil];
		dispatch_async(dispatch_get_main_queue(), ^{
			for (NSDictionary *e in after)
				if (![before containsObject:e[@"id"]] && e[@"id"])
					[NSUserDefaults.standardUserDefaults setObject:e[@"id"] forKey:[@"bundle." stringByAppendingString:a.key]];
			self.installed = after;
			a.state = BSIdle;
			if (ret != 0) {
				NSArray *lines = [log componentsSeparatedByString:@"\n"];
				a.lastError = lines.count > 1 ? lines[lines.count - 2] : @"install failed";
			}
			[self post];
		});
	});
}

- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)err
{
	BSApp *a = self.tasks[@(t.taskIdentifier)];
	[self.tasks removeObjectForKey:@(t.taskIdentifier)];
	NSInteger code = [t.response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)t.response).statusCode : 200;
	if (a && (err || code >= 400) && a.state == BSDownloading) {
		a.state = BSIdle;
		a.lastError = err ? err.localizedDescription : [NSString stringWithFormat:@"download failed (HTTP %ld)", (long)code];
		[self post];
	}
}

- (void)open:(BSApp *)a
{
	NSString *bid = [self installedEntry:a][@"id"];
	Class ws = NSClassFromString(@"LSApplicationWorkspace");
	if (!bid || !ws)
		return;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
	id w = [ws performSelector:NSSelectorFromString(@"defaultWorkspace")];
	[w performSelector:NSSelectorFromString(@"openApplicationWithBundleID:") withObject:bid];
#pragma clang diagnostic pop
}

- (void)icon:(BSApp *)a done:(void (^)(UIImage *))done
{
	UIImage *have = a.iconURL ? [self.icons objectForKey:a.iconURL] : nil;
	if (have || !a.iconURL) {
		done(have);
		return;
	}
	NSURL *u = [NSURL URLWithString:a.iconURL];
	if (!u) {
		done(nil);
		return;
	}
	NSString *key = a.iconURL;
	[[NSURLSession.sharedSession dataTaskWithURL:u completionHandler:^(NSData *data, NSURLResponse *r, NSError *e) {
		UIImage *img = data ? [UIImage imageWithData:data] : nil;
		dispatch_async(dispatch_get_main_queue(), ^{
			if (img)
				[self.icons setObject:img forKey:key];
			done(img);
		});
	}] resume];
}

@end

/* ---- views ---- */

/* The capsule button: GET / OPEN / UPDATE / 37% / ... */
@interface BSButton : UIButton
@property (weak) BSApp *app;
- (void)refresh;
@end
@implementation BSButton
+ (instancetype)forApp:(BSApp *)a
{
	BSButton *b = [BSButton buttonWithType:UIButtonTypeSystem];
	b.app = a;
	b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
	b.backgroundColor = UIColor.tertiarySystemFillColor;
	b.layer.cornerRadius = 15;
	b.frame = CGRectMake(0, 0, 78, 30);
	[b addTarget:b action:@selector(tap) forControlEvents:UIControlEventTouchUpInside];
	[b refresh];
	return b;
}
- (void)refresh
{
	BSApp *a = self.app;
	BSStore *s = BSStore.shared;
	NSString *t;
	if (!a)
		t = @"";
	else if (a.state == BSDownloading)
		t = [NSString stringWithFormat:@"%d%%", (int)(a.progress * 100)];
	else if (a.state == BSInstalling)
		t = @"…";
	else if ([s hasUpdate:a])
		t = @"UPDATE";
	else if ([s installedEntry:a])
		t = @"OPEN";
	else if (a.downloadURL)
		t = @"GET";
	else
		t = a.resolving ? @"…" : @"N/A";
	[self setTitle:t forState:UIControlStateNormal];
	self.enabled = a && a.state == BSIdle && (a.downloadURL || [s installedEntry:a]);
}
- (void)tap
{
	BSApp *a = self.app;
	BSStore *s = BSStore.shared;
	if ([s installedEntry:a] && ![s hasUpdate:a])
		[s open:a];
	else
		[s get:a];
}
@end

static UIImageView *
iconView(CGFloat side)
{
	UIImageView *v = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, side, side)];
	v.layer.cornerRadius = side * 0.225;
	v.layer.cornerCurve = kCACornerCurveContinuous;
	v.clipsToBounds = YES;
	v.contentMode = UIViewContentModeScaleAspectFill;
	v.backgroundColor = UIColor.secondarySystemFillColor;
	v.layer.borderWidth = 0.5;
	v.layer.borderColor = [UIColor.separatorColor CGColor];
	return v;
}

static NSString *
sizeText(long long n)
{
	return n > 0 ? [NSByteCountFormatter stringFromByteCount:n countStyle:NSByteCountFormatterCountStyleFile] : @"—";
}

@interface BSDetailVC : UIViewController
- (instancetype)initWithApp:(BSApp *)a;
@end

/* One app per row: icon, name, subtitle, button. */
@interface BSAppCell : UITableViewCell
@property (strong) UIImageView *icon;
@property (strong) UILabel *name, *sub;
@property (strong) BSButton *button;
@property (weak) BSApp *app;
- (void)show:(BSApp *)a rank:(NSInteger)rank;
@end
@implementation BSAppCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid
{
	self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:rid];
	self.icon = iconView(62);
	self.name = [UILabel new];
	self.name.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
	self.sub = [UILabel new];
	self.sub.font = [UIFont systemFontOfSize:13];
	self.sub.textColor = UIColor.secondaryLabelColor;
	self.sub.numberOfLines = 2;
	for (UIView *v in @[ self.icon, self.name, self.sub ])
		[self.contentView addSubview:v];
	return self;
}
- (void)show:(BSApp *)a rank:(NSInteger)rank
{
	self.app = a;
	self.name.text = rank > 0 ? [NSString stringWithFormat:@"%ld  %@", (long)rank, a.name] : a.name;
	NSString *extra = a.lastError ? [@"⚠︎ " stringByAppendingString:a.lastError] :
	    (a.prerelease ? [a.subtitle stringByAppendingString:@" · Beta"] : a.subtitle);
	self.sub.text = extra;
	self.button = [BSButton forApp:a];
	self.accessoryView = self.button;
	self.icon.image = nil;
	__weak BSAppCell *w = self;
	[BSStore.shared icon:a done:^(UIImage *img) {
		if (w.app == a)
			w.icon.image = img;
	}];
}
- (void)layoutSubviews
{
	[super layoutSubviews];
	CGFloat h = self.contentView.bounds.size.height, wdt = self.contentView.bounds.size.width;
	self.icon.frame = CGRectMake(16, (h - 62) / 2, 62, 62);
	self.name.frame = CGRectMake(92, h / 2 - 26, wdt - 100, 22);
	self.sub.frame = CGRectMake(92, h / 2 - 3, wdt - 100, 34);
}
@end

/* A list of apps: filter decides which. */
@interface BSListVC : UITableViewController <UISearchResultsUpdating>
@property (copy) BOOL (^filter)(BSApp *);
@property (strong) NSArray<BSApp *> *rows;
@property (strong) UISearchController *search;
@property BOOL ranked;
@end
@implementation BSListVC
- (void)viewDidLoad
{
	[super viewDidLoad];
	self.tableView.rowHeight = 88;
	[self.tableView registerClass:BSAppCell.class forCellReuseIdentifier:@"app"];
	self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
	self.refreshControl = [UIRefreshControl new];
	[self.refreshControl addTarget:self action:@selector(pull) forControlEvents:UIControlEventValueChanged];
	[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(changed) name:BSChanged object:nil];
	[self changed];
}
- (void)pull
{
	[BSStore.shared reload];
	[self.refreshControl endRefreshing];
}
- (void)changed
{
	NSString *q = self.search.searchBar.text.lowercaseString;
	NSMutableArray *rows = [NSMutableArray array];
	for (BSApp *a in BSStore.shared.apps) {
		if (self.filter && !self.filter(a))
			continue;
		if (q.length && ![[NSString stringWithFormat:@"%@ %@ %@ %@", a.name, a.subtitle, a.developer, a.about].lowercaseString containsString:q])
			continue;
		[rows addObject:a];
	}
	self.rows = rows;
	[self.tableView reloadData];
}
- (void)updateSearchResultsForSearchController:(UISearchController *)sc
{
	[self changed];
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s
{
	return self.rows.count;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip
{
	BSAppCell *c = [tv dequeueReusableCellWithIdentifier:@"app" forIndexPath:ip];
	[c show:self.rows[ip.row] rank:self.ranked ? ip.row + 1 : 0];
	return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip
{
	[tv deselectRowAtIndexPath:ip animated:YES];
	[self.navigationController pushViewController:[[BSDetailVC alloc] initWithApp:self.rows[ip.row]] animated:YES];
}
@end

/* Discover: a big card per app, in its accent colour. */
@interface BSCardCell : UITableViewCell
@property (strong) UIView *card;
@property (strong) CAGradientLayer *grad;
@property (strong) UILabel *kicker, *title, *sub;
@property (strong) UIImageView *icon;
@property (weak) BSApp *app;
@end
@implementation BSCardCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid
{
	self = [super initWithStyle:style reuseIdentifier:rid];
	self.selectionStyle = UITableViewCellSelectionStyleNone;
	self.backgroundColor = UIColor.clearColor;
	self.card = [UIView new];
	self.card.layer.cornerRadius = 20;
	self.card.layer.cornerCurve = kCACornerCurveContinuous;
	self.card.clipsToBounds = YES;
	self.grad = [CAGradientLayer layer];
	[self.card.layer addSublayer:self.grad];
	self.kicker = [UILabel new];
	self.kicker.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
	self.kicker.textColor = [UIColor colorWithWhite:1 alpha:0.75];
	self.title = [UILabel new];
	self.title.font = [UIFont systemFontOfSize:30 weight:UIFontWeightHeavy];
	self.title.textColor = UIColor.whiteColor;
	self.title.numberOfLines = 2;
	self.sub = [UILabel new];
	self.sub.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
	self.sub.textColor = [UIColor colorWithWhite:1 alpha:0.9];
	self.sub.numberOfLines = 3;
	self.icon = iconView(64);
	self.icon.layer.borderWidth = 0;
	for (UIView *v in @[ self.kicker, self.title, self.sub, self.icon ])
		[self.card addSubview:v];
	[self.contentView addSubview:self.card];
	return self;
}
- (void)show:(BSApp *)a kicker:(NSString *)k
{
	self.app = a;
	UIColor *c = a.accent ?: UIColor.systemBlueColor;
	CGFloat h = 0.6, s = 0.7, b = 0.9, al = 1;
	if (![c getHue:&h saturation:&s brightness:&b alpha:&al]) {
		h = 0.6;
		s = 0.7;
		b = 0.9;
	}
	self.grad.colors = @[ (id)[UIColor colorWithHue:h saturation:s brightness:MIN(1, b * 1.05) alpha:1].CGColor,
		(id)[UIColor colorWithHue:fmod(h + 0.06, 1) saturation:MIN(1, s * 1.1) brightness:b * 0.55 alpha:1].CGColor ];
	self.grad.startPoint = CGPointMake(0, 0);
	self.grad.endPoint = CGPointMake(1, 1);
	self.kicker.text = k.uppercaseString;
	self.title.text = a.name;
	self.sub.text = a.about;
	self.icon.image = nil;
	__weak BSCardCell *w = self;
	[BSStore.shared icon:a done:^(UIImage *img) {
		if (w.app == a)
			w.icon.image = img;
	}];
}
- (void)layoutSubviews
{
	[super layoutSubviews];
	CGRect r = CGRectInset(self.contentView.bounds, 20, 10);
	self.card.frame = r;
	self.grad.frame = self.card.bounds;
	CGFloat w = r.size.width;
	self.kicker.frame = CGRectMake(20, 20, w - 40, 18);
	self.title.frame = CGRectMake(20, 40, w - 40, 76);
	self.icon.frame = CGRectMake(20, r.size.height - 84, 64, 64);
	self.sub.frame = CGRectMake(100, r.size.height - 90, w - 120, 76);
}
@end

@interface BSDiscoverVC : UITableViewController
@end
@implementation BSDiscoverVC
- (void)viewDidLoad
{
	[super viewDidLoad];
	self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
	self.tableView.rowHeight = 380;
	[self.tableView registerClass:BSCardCell.class forCellReuseIdentifier:@"card"];
	self.refreshControl = [UIRefreshControl new];
	[self.refreshControl addTarget:self action:@selector(pull) forControlEvents:UIControlEventValueChanged];
	[NSNotificationCenter.defaultCenter addObserver:self.tableView selector:@selector(reloadData) name:BSChanged object:nil];
	NSDateFormatter *f = [NSDateFormatter new];
	f.dateFormat = @"EEEE d MMMM";
	UILabel *date = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 300, 30)];
	date.text = [f stringFromDate:NSDate.date].uppercaseString;
	date.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
	date.textColor = UIColor.secondaryLabelColor;
	UIView *head = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 300, 34)];
	date.frame = CGRectMake(24, 4, 300, 26);
	[head addSubview:date];
	self.tableView.tableHeaderView = head;
}
- (void)pull
{
	[BSStore.shared reload];
	[self.refreshControl endRefreshing];
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s
{
	return BSStore.shared.apps.count;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip
{
	static NSArray *kickers;
	if (!kickers)
		kickers = @[ @"Featured", @"Pick of the day", @"Worth a try", @"Hidden gem", @"New here" ];
	BSCardCell *c = [tv dequeueReusableCellWithIdentifier:@"card" forIndexPath:ip];
	[c show:BSStore.shared.apps[ip.row] kicker:kickers[ip.row % kickers.count]];
	return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip
{
	[self.navigationController pushViewController:[[BSDetailVC alloc] initWithApp:BSStore.shared.apps[ip.row]] animated:YES];
}
@end

@implementation BSDetailVC {
	BSApp *_app;
	UIScrollView *_scroll;
	UIImageView *_icon;
	UILabel *_name, *_dev, *_info, *_about, *_notesTitle, *_notes, *_err;
	BSButton *_button;
}
- (instancetype)initWithApp:(BSApp *)a
{
	self = [super init];
	_app = a;
	self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
	return self;
}
- (UILabel *)label:(CGFloat)size weight:(UIFontWeight)w color:(UIColor *)c
{
	UILabel *l = [UILabel new];
	l.font = [UIFont systemFontOfSize:size weight:w];
	l.textColor = c;
	l.numberOfLines = 0;
	[_scroll addSubview:l];
	return l;
}
- (void)viewDidLoad
{
	[super viewDidLoad];
	self.view.backgroundColor = UIColor.systemBackgroundColor;
	_scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
	_scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
	_scroll.alwaysBounceVertical = YES;
	[self.view addSubview:_scroll];
	_icon = iconView(118);
	[_scroll addSubview:_icon];
	_name = [self label:24 weight:UIFontWeightBold color:UIColor.labelColor];
	_dev = [self label:15 weight:UIFontWeightRegular color:UIColor.secondaryLabelColor];
	_err = [self label:13 weight:UIFontWeightRegular color:UIColor.systemRedColor];
	_info = [self label:13 weight:UIFontWeightMedium color:UIColor.secondaryLabelColor];
	_about = [self label:16 weight:UIFontWeightRegular color:UIColor.labelColor];
	_notesTitle = [self label:20 weight:UIFontWeightBold color:UIColor.labelColor];
	_notes = [self label:14 weight:UIFontWeightRegular color:UIColor.secondaryLabelColor];
	_button = [BSButton forApp:_app];
	_button.backgroundColor = _app.accent ?: UIColor.systemBlueColor;
	[_button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
	[_scroll addSubview:_button];
	BSApp *a = _app;
	__weak UIImageView *wi = _icon;
	[BSStore.shared icon:a done:^(UIImage *img) { wi.image = img; }];
	[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refresh) name:BSChanged object:nil];
	[self refresh];
}
- (void)refresh
{
	BSApp *a = _app;
	_name.text = a.name;
	_dev.text = [NSString stringWithFormat:@"%@\n%@", a.developer, a.subtitle];
	_err.text = a.lastError ? [@"Last attempt: " stringByAppendingString:a.lastError] : @"";
	NSDictionary *inst = [BSStore.shared installedEntry:a];
	NSMutableArray *bits = [NSMutableArray array];
	[bits addObject:[NSString stringWithFormat:@"VERSION  %@%@", a.version ?: (a.resolving ? @"…" : @"—"), a.prerelease ? @" (beta)" : @""]];
	[bits addObject:[NSString stringWithFormat:@"SIZE  %@", sizeText(a.size)]];
	[bits addObject:[NSString stringWithFormat:@"CATEGORY  %@", [a.category isEqual:@"game"] ? @"Games" : @"Apps"]];
	if (a.date)
		[bits addObject:[NSString stringWithFormat:@"RELEASED  %@", a.date]];
	if (inst)
		[bits addObject:[NSString stringWithFormat:@"INSTALLED  %@", inst[@"version"] ?: @"yes"]];
	[bits addObject:[NSString stringWithFormat:@"FROM  %@%@", a.source ?: @"", a.repo ? [@" · github.com/" stringByAppendingString:a.repo] : @""]];
	_info.text = [bits componentsJoinedByString:@"\n"];
	_about.text = a.about;
	_notesTitle.text = a.notes.length ? @"What's new" : @"";
	NSString *n = a.notes ?: @"";
	_notes.text = n.length > 1200 ? [[n substringToIndex:1200] stringByAppendingString:@"…"] : n;
	[_button refresh];
	[self.view setNeedsLayout];
}
- (void)viewDidLayoutSubviews
{
	[super viewDidLayoutSubviews];
	CGFloat w = self.view.bounds.size.width, x = 20, y = 16, cw = w - 40;
	_icon.frame = CGRectMake(x, y, 118, 118);
	CGFloat tx = x + 134, tw = w - tx - 20;
	_name.frame = CGRectMake(tx, y, tw, [_name sizeThatFits:CGSizeMake(tw, 999)].height);
	_dev.frame = CGRectMake(tx, CGRectGetMaxY(_name.frame) + 2, tw, [_dev sizeThatFits:CGSizeMake(tw, 999)].height);
	_button.frame = CGRectMake(tx, y + 118 - 30, 96, 30);
	y += 118 + 16;
	for (UILabel *l in @[ _err, _info, _about, _notesTitle, _notes ]) {
		CGFloat h = l.text.length ? [l sizeThatFits:CGSizeMake(cw, 99999)].height : 0;
		l.frame = CGRectMake(x, y, cw, h);
		y += h ? h + 18 : 0;
	}
	_scroll.contentSize = CGSizeMake(w, y + 40);
}
@end

/* Updates: apps with a newer version, installed ones, and the catalogs. */
@interface BSUpdatesVC : UITableViewController
@property (strong) NSArray<BSApp *> *updates, *mine;
@end
enum { USecUpdates, USecInstalled, USecSources, USecCount };
@implementation BSUpdatesVC
- (instancetype)init
{
	return [super initWithStyle:UITableViewStyleInsetGrouped];
}
- (void)viewDidLoad
{
	[super viewDidLoad];
	[self.tableView registerClass:BSAppCell.class forCellReuseIdentifier:@"app"];
	[self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"c"];
	self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Update All" style:UIBarButtonItemStylePlain
										 target:self action:@selector(updateAll)];
	self.refreshControl = [UIRefreshControl new];
	[self.refreshControl addTarget:self action:@selector(pull) forControlEvents:UIControlEventValueChanged];
	[NSNotificationCenter.defaultCenter addObserver:self selector:@selector(changed) name:BSChanged object:nil];
	[self changed];
}
- (void)pull
{
	[BSStore.shared reload];
	[self.refreshControl endRefreshing];
}
- (void)updateAll
{
	for (BSApp *a in self.updates)
		[BSStore.shared get:a];
}
- (void)changed
{
	NSMutableArray *u = [NSMutableArray array], *m = [NSMutableArray array];
	for (BSApp *a in BSStore.shared.apps) {
		if ([BSStore.shared hasUpdate:a])
			[u addObject:a];
		else if ([BSStore.shared installedEntry:a])
			[m addObject:a];
	}
	self.updates = u;
	self.mine = m;
	self.navigationItem.rightBarButtonItem.enabled = u.count > 0;
	[self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv
{
	return USecCount;
}
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)s
{
	return s == USecUpdates ? (self.updates.count ? @"Updates available" : @"All up to date") :
	       s == USecInstalled ? @"Installed from BlueStore" : @"Sources";
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)s
{
	return s == USecSources ? @"BlueStore's own catalog is always on. Add a catalog in the AltStore source format (a JSON URL) "
				  @"from a developer you trust; swipe to remove one." : nil;
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s
{
	return s == USecUpdates ? self.updates.count : s == USecInstalled ? self.mine.count : BSStore.shared.sources.count + 1;
}
- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip
{
	return ip.section == USecSources ? 48 : 88;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip
{
	if (ip.section != USecSources) {
		BSAppCell *c = [tv dequeueReusableCellWithIdentifier:@"app" forIndexPath:ip];
		[c show:(ip.section == USecUpdates ? self.updates : self.mine)[ip.row] rank:0];
		return c;
	}
	UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"c" forIndexPath:ip];
	NSArray *srcs = BSStore.shared.sources;
	c.textLabel.font = [UIFont systemFontOfSize:14];
	c.textLabel.numberOfLines = 1;
	if (ip.row < (NSInteger)srcs.count) {
		c.textLabel.text = srcs[ip.row];
		c.textLabel.textColor = UIColor.labelColor;
	} else {
		c.textLabel.text = @"Add Source…";
		c.textLabel.textColor = UIColor.systemBlueColor;
	}
	return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip
{
	[tv deselectRowAtIndexPath:ip animated:YES];
	if (ip.section != USecSources) {
		BSApp *a = (ip.section == USecUpdates ? self.updates : self.mine)[ip.row];
		[self.navigationController pushViewController:[[BSDetailVC alloc] initWithApp:a] animated:YES];
		return;
	}
	if (ip.row < (NSInteger)BSStore.shared.sources.count)
		return;
	UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Add Source"
								    message:@"The URL of a catalog in the AltStore source format."
							     preferredStyle:UIAlertControllerStyleAlert];
	[ac addTextFieldWithConfigurationHandler:^(UITextField *f) {
		f.placeholder = @"https://example.com/apps.json";
		f.keyboardType = UIKeyboardTypeURL;
		f.autocapitalizationType = UITextAutocapitalizationTypeNone;
		f.autocorrectionType = UITextAutocorrectionTypeNo;
	}];
	[ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
	[ac addAction:[UIAlertAction actionWithTitle:@"Add" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
		NSString *u = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
		if ([u hasPrefix:@"https://"] || [u hasPrefix:@"http://"])
			BSStore.shared.sources = [BSStore.shared.sources arrayByAddingObject:u];
	}]];
	[self presentViewController:ac animated:YES completion:nil];
}
- (BOOL)tableView:(UITableView *)tv canEditRowAtIndexPath:(NSIndexPath *)ip
{
	return ip.section == USecSources && ip.row < (NSInteger)BSStore.shared.sources.count;
}
- (void)tableView:(UITableView *)tv commitEditingStyle:(UITableViewCellEditingStyle)st forRowAtIndexPath:(NSIndexPath *)ip
{
	NSMutableArray *s = [BSStore.shared.sources mutableCopy];
	if (ip.row < (NSInteger)s.count) {
		[s removeObjectAtIndex:ip.row];
		BSStore.shared.sources = s;
	}
}
@end

/* ---- app ---- */

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong) UIWindow *window;
@end
@implementation AppDelegate
static UINavigationController *
tab(UIViewController *vc, NSString *title, NSString *symbol)
{
	vc.title = title;
	UINavigationController *n = [[UINavigationController alloc] initWithRootViewController:vc];
	n.navigationBar.prefersLargeTitles = YES;
	n.tabBarItem = [[UITabBarItem alloc] initWithTitle:title image:[UIImage systemImageNamed:symbol] tag:0];
	return n;
}
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options
{
	self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
	BSListVC *apps = [[BSListVC alloc] initWithStyle:UITableViewStylePlain];
	apps.filter = ^BOOL(BSApp *a) { return ![a.category isEqual:@"game"]; };
	apps.ranked = YES;
	BSListVC *games = [[BSListVC alloc] initWithStyle:UITableViewStylePlain];
	games.filter = ^BOOL(BSApp *a) { return [a.category isEqual:@"game"]; };
	games.ranked = YES;
	BSListVC *search = [[BSListVC alloc] initWithStyle:UITableViewStylePlain];
	search.search = [[UISearchController alloc] initWithSearchResultsController:nil];
	search.search.searchResultsUpdater = search;
	search.search.obscuresBackgroundDuringPresentation = NO;
	search.search.searchBar.placeholder = @"Apps, games and developers";
	search.navigationItem.searchController = search.search;
	search.navigationItem.hidesSearchBarWhenScrolling = NO;
	UITabBarController *tabs = [UITabBarController new];
	tabs.viewControllers = @[
		tab([BSDiscoverVC new], @"Discover", @"sparkles"),
		tab(apps, @"Apps", @"square.stack.3d.up.fill"),
		tab(games, @"Games", @"gamecontroller.fill"),
		tab(search, @"Search", @"magnifyingglass"),
		tab([BSUpdatesVC new], @"Updates", @"arrow.down.circle.fill"),
	];
	tabs.view.tintColor = [UIColor colorWithRed:0.16 green:0.42 blue:0.98 alpha:1];
	self.window.rootViewController = tabs;
	[self.window makeKeyAndVisible];
	[BSStore.shared reload];
	return YES;
}
- (void)applicationWillEnterForeground:(UIApplication *)app
{
	[BSStore.shared reload];
}
@end

int
main(int argc, char *argv[])
{
	@autoreleasepool {
		return UIApplicationMain(argc, argv, nil, NSStringFromClass(AppDelegate.class));
	}
}
