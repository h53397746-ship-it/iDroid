// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>

extern UIViewController *createInstallerSheetForURL(NSURL *localFileURL);

@interface IDroidLSProxy : NSObject
- (NSString *)applicationIdentifier;
- (NSString *)applicationType;
- (NSString *)localizedName;
- (NSString *)shortVersionString;
@end

@interface IDroidLSWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (NSArray *)allInstalledApplications;
- (BOOL)openApplicationWithBundleID:(NSString *)identifier;
- (BOOL)uninstallApplication:(NSString *)identifier withOptions:(NSDictionary *)options;
@end

static NSString *const kReposKey = @"idroid.sideloader.repos";

static NSString *slText(NSString *zh, NSString *en) {
  return [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"] ? zh : en;
}

@interface SideloadDownloadDelegate : NSObject <NSURLSessionDownloadDelegate>
@property(nonatomic,copy) void (^onProgress)(double fraction);
@property(nonatomic,copy) void (^onComplete)(NSURL *location, NSError *error);
@end

@implementation SideloadDownloadDelegate
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
      didWriteData:(int64_t)bytesWritten totalBytesWritten:(int64_t)totalWritten
totalBytesExpectedToWrite:(int64_t)totalExpected {
  if (totalExpected > 0 && self.onProgress) {
    double f = (double)totalWritten / (double)totalExpected;
    dispatch_async(dispatch_get_main_queue(), ^{ self.onProgress(f); });
  }
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
didFinishDownloadingToURL:(NSURL *)location {
  NSString *name = task.response.suggestedFilename ?: task.originalRequest.URL.lastPathComponent ?: @"app.ipa";
  NSString *ext = name.pathExtension.lowercaseString;
  if (!([ext isEqual:@"ipa"] || [ext isEqual:@"tipa"])) name = [name stringByAppendingString:@".ipa"];
  NSURL *dest = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
      [NSString stringWithFormat:@"%@-%@", NSUUID.UUID.UUIDString.lowercaseString, name]]];
  NSError *err = nil;
  [NSFileManager.defaultManager removeItemAtURL:dest error:nil];
  if (![NSFileManager.defaultManager copyItemAtURL:location toURL:dest error:&err]) dest = nil;
  if (self.onComplete) {
    dispatch_async(dispatch_get_main_queue(), ^{ self.onComplete(dest, err); });
  }
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
  if (error && self.onComplete) {
    dispatch_async(dispatch_get_main_queue(), ^{ self.onComplete(nil, error); });
  }
}
@end

static void downloadAndInstallIPA(UIViewController *host, NSURL *url, NSString *displayName) {
  if (!url || !([url.scheme.lowercaseString isEqual:@"https"] || [url.scheme.lowercaseString isEqual:@"http"])) {
    UIAlertController *err = [UIAlertController alertControllerWithTitle:slText(@"无效链接", @"Invalid URL")
        message:slText(@"请输入 http 或 https 的 IPA/TIPA 链接。", @"Enter an http or https IPA/TIPA URL.")
        preferredStyle:UIAlertControllerStyleAlert];
    [err addAction:[UIAlertAction actionWithTitle:slText(@"好", @"OK") style:UIAlertActionStyleDefault handler:nil]];
    [host presentViewController:err animated:YES completion:nil];
    return;
  }
  UIAlertController *sheet = [UIAlertController alertControllerWithTitle:slText(@"正在下载", @"Downloading")
      message:[NSString stringWithFormat:@"%@\n0%%", displayName ?: url.lastPathComponent]
      preferredStyle:UIAlertControllerStyleAlert];
  SideloadDownloadDelegate *delegate = [SideloadDownloadDelegate new];
  NSURLSession *session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration
                                                        delegate:delegate delegateQueue:nil];
  NSURLSessionDownloadTask *task = [session downloadTaskWithURL:url];
  [sheet addAction:[UIAlertAction actionWithTitle:slText(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
    [task cancel];
    [session invalidateAndCancel];
  }]];
  delegate.onProgress = ^(double f) {
    sheet.message = [NSString stringWithFormat:@"%@\n%.0f%%", displayName ?: url.lastPathComponent, f * 100.0];
  };
  delegate.onComplete = ^(NSURL *localFile, NSError *error) {
    [session finishTasksAndInvalidate];
    [sheet dismissViewControllerAnimated:YES completion:^{
      if (error || !localFile) {
        if (error.code == NSURLErrorCancelled) return;
        UIAlertController *fail = [UIAlertController alertControllerWithTitle:slText(@"下载失败", @"Download failed")
            message:error.localizedDescription ?: slText(@"无法保存文件", @"Unable to save file.")
            preferredStyle:UIAlertControllerStyleAlert];
        [fail addAction:[UIAlertAction actionWithTitle:slText(@"好", @"OK") style:UIAlertActionStyleDefault handler:nil]];
        [host presentViewController:fail animated:YES completion:nil];
        return;
      }
      UIViewController *installer = createInstallerSheetForURL(localFile);
      [host presentViewController:installer animated:YES completion:nil];
    }];
  };
  [host presentViewController:sheet animated:YES completion:^{ [task resume]; }];
}

@interface RepoAppsController : UITableViewController
@property(nonatomic,copy) NSString *repoTitle;
@property(nonatomic,copy) NSArray<NSDictionary *> *apps;
@end

@implementation RepoAppsController
- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = self.repoTitle ?: slText(@"软件源", @"Repository");
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
  return (NSInteger)self.apps.count;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
  UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app"];
  if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"app"];
  NSDictionary *app = self.apps[indexPath.row];
  NSString *name = [app[@"name"] isKindOfClass:NSString.class] ? app[@"name"] : @"App";
  NSString *ver = [app[@"version"] isKindOfClass:NSString.class] ? app[@"version"] : nil;
  NSArray *versions = [app[@"versions"] isKindOfClass:NSArray.class] ? app[@"versions"] : nil;
  if (!ver && versions.count && [versions.firstObject isKindOfClass:NSDictionary.class]) {
    ver = versions.firstObject[@"version"];
  }
  NSString *sub = [app[@"subtitle"] isKindOfClass:NSString.class] ? app[@"subtitle"] :
                  [app[@"localizedDescription"] isKindOfClass:NSString.class] ? app[@"localizedDescription"] :
                  [app[@"bundleIdentifier"] isKindOfClass:NSString.class] ? app[@"bundleIdentifier"] : @"";
  cell.textLabel.text = ver.length ? [NSString stringWithFormat:@"%@ (%@)", name, ver] : name;
  cell.detailTextLabel.text = sub;
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
  return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  NSDictionary *app = self.apps[indexPath.row];
  NSString *dl = [app[@"downloadURL"] isKindOfClass:NSString.class] ? app[@"downloadURL"] : nil;
  NSArray *versions = [app[@"versions"] isKindOfClass:NSArray.class] ? app[@"versions"] : nil;
  if (!dl && versions.count && [versions.firstObject isKindOfClass:NSDictionary.class]) {
    dl = versions.firstObject[@"downloadURL"];
  }
  NSURL *url = dl.length ? [NSURL URLWithString:dl] : nil;
  downloadAndInstallIPA(self, url, [app[@"name"] isKindOfClass:NSString.class] ? app[@"name"] : nil);
}
@end

@interface SideloadReposController : UITableViewController
@end

@implementation SideloadReposController {
  NSMutableArray<NSString *> *repos;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = slText(@"侧载与软件源", @"Sideload & Repos");
  NSArray *saved = [NSUserDefaults.standardUserDefaults stringArrayForKey:kReposKey];
  repos = saved ? [saved mutableCopy] : [NSMutableArray new];
  UIBarButtonItem *addRepo = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                                           target:self action:@selector(promptAddRepo)];
  UIBarButtonItem *urlBtn = [[UIBarButtonItem alloc] initWithTitle:slText(@"链接安装", @"From URL")
                                                             style:UIBarButtonItemStylePlain
                                                            target:self action:@selector(promptInstallURL)];
  self.navigationItem.rightBarButtonItems = @[addRepo, urlBtn];
}

- (void)saveRepos {
  [NSUserDefaults.standardUserDefaults setObject:repos forKey:kReposKey];
}

- (void)promptInstallURL {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:slText(@"从链接安装 IPA", @"Install IPA from URL")
      message:slText(@"输入未加密的 .ipa 或 .tipa 直链", @"Enter a direct link to an unencrypted .ipa or .tipa")
      preferredStyle:UIAlertControllerStyleAlert];
  [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
    tf.placeholder = @"https://example.com/app.ipa";
    tf.keyboardType = UIKeyboardTypeURL;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
  }];
  [alert addAction:[UIAlertAction actionWithTitle:slText(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
  [alert addAction:[UIAlertAction actionWithTitle:slText(@"下载", @"Download") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    NSString *raw = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    downloadAndInstallIPA(self, raw.length ? [NSURL URLWithString:raw] : nil, nil);
  }]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptAddRepo {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:slText(@"添加 AltStore 软件源", @"Add AltStore Repo")
      message:slText(@"输入 AltStore JSON 源地址", @"Enter an AltStore-format JSON source URL")
      preferredStyle:UIAlertControllerStyleAlert];
  [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
    tf.placeholder = @"https://example.com/apps.json";
    tf.keyboardType = UIKeyboardTypeURL;
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
  }];
  [alert addAction:[UIAlertAction actionWithTitle:slText(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
  [alert addAction:[UIAlertAction actionWithTitle:slText(@"添加", @"Add") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    NSString *raw = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSURL *u = raw.length ? [NSURL URLWithString:raw] : nil;
    if (!u || !([u.scheme.lowercaseString isEqual:@"https"] || [u.scheme.lowercaseString isEqual:@"http"])) return;
    if (![self->repos containsObject:raw]) {
      [self->repos addObject:raw];
      [self saveRepos];
      [self.tableView reloadData];
    }
  }]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
  return repos.count ? (NSInteger)repos.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
  UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"repo"];
  if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"repo"];
  if (!repos.count) {
    cell.textLabel.text = slText(@"暂无软件源", @"No repositories added");
    cell.detailTextLabel.text = slText(@"点击右上角 + 添加 AltStore JSON 源，或点击“链接安装”",
                                       @"Tap + to add an AltStore JSON repo, or tap From URL.");
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.accessoryType = UITableViewCellAccessoryNone;
    return cell;
  }
  cell.textLabel.text = [NSURL URLWithString:repos[indexPath.row]].host ?: repos[indexPath.row];
  cell.detailTextLabel.text = repos[indexPath.row];
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
  return cell;
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
  return repos.count > 0;
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)indexPath {
  if (style == UITableViewCellEditingStyleDelete && indexPath.row < (NSInteger)repos.count) {
    [repos removeObjectAtIndex:indexPath.row];
    [self saveRepos];
    [tableView reloadData];
  }
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  if (!repos.count) { [self promptAddRepo]; return; }
  NSURL *url = [NSURL URLWithString:repos[indexPath.row]];
  if (!url) return;
  UIAlertController *loading = [UIAlertController alertControllerWithTitle:slText(@"正在加载软件源…", @"Loading repository…")
      message:url.host preferredStyle:UIAlertControllerStyleAlert];
  [self presentViewController:loading animated:YES completion:nil];
  NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
  cfg.HTTPCookieStorage = nil;
  cfg.HTTPShouldSetCookies = NO;
  cfg.URLCredentialStorage = nil;
  cfg.URLCache = nil;
  NSURLSession *repoSession = [NSURLSession sessionWithConfiguration:cfg];
  [[repoSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
    [repoSession finishTasksAndInvalidate];
    id json = (!err && data) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&err] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
      [loading dismissViewControllerAnimated:YES completion:^{
        NSDictionary *dict = [json isKindOfClass:NSDictionary.class] ? json : nil;
        NSArray *apps = [dict[@"apps"] isKindOfClass:NSArray.class] ? dict[@"apps"] : nil;
        if (!apps) {
          UIAlertController *fail = [UIAlertController alertControllerWithTitle:slText(@"加载失败", @"Failed to load repo")
              message:err.localizedDescription ?: slText(@"无效的 AltStore JSON 格式", @"Invalid AltStore JSON format.")
              preferredStyle:UIAlertControllerStyleAlert];
          [fail addAction:[UIAlertAction actionWithTitle:slText(@"好", @"OK") style:UIAlertActionStyleDefault handler:nil]];
          [self presentViewController:fail animated:YES completion:nil];
          return;
        }
        RepoAppsController *vc = [RepoAppsController new];
        vc.repoTitle = [dict[@"name"] isKindOfClass:NSString.class] ? dict[@"name"] : url.host;
        vc.apps = apps;
        [self.navigationController pushViewController:vc animated:YES];
      }];
    });
  }] resume];
}
@end

@interface InstalledAppsController : UITableViewController
@end

@implementation InstalledAppsController {
  NSArray<NSDictionary *> *apps;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = slText(@"已安装应用", @"Installed Apps");
  self.refreshControl = [UIRefreshControl new];
  [self.refreshControl addTarget:self action:@selector(reloadApps) forControlEvents:UIControlEventValueChanged];
  [self reloadApps];
}

- (void)viewWillAppear:(BOOL)animated {
  [super viewWillAppear:animated];
  [self reloadApps];
}

- (void)reloadApps {
  IDroidLSWorkspace *ws = [NSClassFromString(@"LSApplicationWorkspace") defaultWorkspace];
  NSMutableArray *list = [NSMutableArray new];
  if ([ws respondsToSelector:@selector(allInstalledApplications)]) {
    for (IDroidLSProxy *proxy in [ws allInstalledApplications]) {
      if (![proxy respondsToSelector:@selector(applicationType)] ||
          ![[proxy applicationType] isEqualToString:@"User"]) continue;
      NSString *bid = [proxy respondsToSelector:@selector(applicationIdentifier)] ? [proxy applicationIdentifier] : nil;
      if (!bid.length) continue;
      NSString *name = [proxy respondsToSelector:@selector(localizedName)] ? ([proxy localizedName] ?: bid) : bid;
      NSString *ver = [proxy respondsToSelector:@selector(shortVersionString)] ? ([proxy shortVersionString] ?: @"") : @"";
      [list addObject:@{@"id": bid, @"name": name, @"version": ver}];
    }
  }
  [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
    return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
  }];
  apps = list;
  [self.refreshControl endRefreshing];
  [self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
  return apps.count ? (NSInteger)apps.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
  UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"installed"];
  if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"installed"];
  if (!apps.count) {
    cell.textLabel.text = slText(@"暂无侧载应用", @"No sideloaded apps");
    cell.detailTextLabel.text = slText(@"在“安装”或“软件源”标签页中安装 IPA", @"Install an IPA from the Install or Repos tab.");
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    return cell;
  }
  NSDictionary *app = apps[indexPath.row];
  NSString *ver = app[@"version"];
  cell.textLabel.text = ver.length ? [NSString stringWithFormat:@"%@ (%@)", app[@"name"], ver] : app[@"name"];
  cell.detailTextLabel.text = app[@"id"];
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  if (!apps.count) return;
  NSDictionary *app = apps[indexPath.row];
  NSString *bid = app[@"id"];
  UIAlertController *sheet = [UIAlertController alertControllerWithTitle:app[@"name"] message:bid
      preferredStyle:UIAlertControllerStyleActionSheet];
  [sheet addAction:[UIAlertAction actionWithTitle:slText(@"打开", @"Open") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    IDroidLSWorkspace *ws = [NSClassFromString(@"LSApplicationWorkspace") defaultWorkspace];
    [ws openApplicationWithBundleID:bid];
  }]];
  if (![bid isEqualToString:NSBundle.mainBundle.bundleIdentifier]) {
    [sheet addAction:[UIAlertAction actionWithTitle:slText(@"卸载", @"Uninstall") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
      IDroidLSWorkspace *ws = [NSClassFromString(@"LSApplicationWorkspace") defaultWorkspace];
      if ([ws respondsToSelector:@selector(uninstallApplication:withOptions:)]) {
        [ws uninstallApplication:bid withOptions:nil];
        [self reloadApps];
      }
    }]];
  }
  [sheet addAction:[UIAlertAction actionWithTitle:slText(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = tableView;
  sheet.popoverPresentationController.sourceRect = [tableView rectForRowAtIndexPath:indexPath];
  [self presentViewController:sheet animated:YES completion:nil];
}
@end

@interface SideloadHubController : UIViewController
@end

@implementation SideloadHubController {
  UISegmentedControl *seg;
  SideloadReposController *reposVC;
  InstalledAppsController *appsVC;
  UIViewController *activeVC;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.systemBackgroundColor;
  reposVC = [SideloadReposController new];
  appsVC = [InstalledAppsController new];
  seg = [[UISegmentedControl alloc] initWithItems:@[slText(@"软件源", @"Repos"), slText(@"已安装", @"Installed")]];
  seg.selectedSegmentIndex = 0;
  [seg addTarget:self action:@selector(segmentChanged) forControlEvents:UIControlEventValueChanged];
  self.navigationItem.titleView = seg;
  self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
      initWithImage:[UIImage systemImageNamed:@"info.circle"] style:UIBarButtonItemStylePlain
             target:self action:@selector(showDeviceInfo)];
  [self showChild:reposVC];
}

- (void)showDeviceInfo {
  const char *envSerial = getenv("IDROID_SERIAL");
  const char *envCap = getenv("IDROID_CAPACITY");
  NSString *serial = envSerial && *envSerial ? @(envSerial) : @"N/A";
  NSString *cap = envCap && *envCap ? @(envCap) : @"256 GB";
  NSString *msg = [NSString stringWithFormat:
      slText(@"型号名称：iPhone 18 Pro\n型号号码：MYW13LL/A (A3520)\n容量：%@\n序列号：%@\n\n隐私检查：所有桥接仅通过本地 UID 验证套接字传输，已禁用系统遥测进程。",
             @"Model Name: iPhone 18 Pro\nModel Number: MYW13LL/A (A3520)\nCapacity: %@\nSerial Number: %@\n\nPrivacy: All bridges run over local UID-verified Unix sockets; Apple telemetry daemons are disabled."),
      cap, serial];
  UIAlertController *a = [UIAlertController alertControllerWithTitle:slText(@"设备与隐私", @"Device & Privacy")
      message:msg preferredStyle:UIAlertControllerStyleAlert];
  [a addAction:[UIAlertAction actionWithTitle:slText(@"好", @"OK") style:UIAlertActionStyleDefault handler:nil]];
  [self presentViewController:a animated:YES completion:nil];
}

- (void)showChild:(UIViewController *)child {
  if (activeVC) {
    [activeVC willMoveToParentViewController:nil];
    [activeVC.view removeFromSuperview];
    [activeVC removeFromParentViewController];
  }
  activeVC = child;
  [self addChildViewController:child];
  child.view.frame = self.view.bounds;
  child.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  [self.view addSubview:child.view];
  [child didMoveToParentViewController:self];
  if (child == reposVC) {
    UIBarButtonItem *addRepo = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                                             target:reposVC action:@selector(promptAddRepo)];
    UIBarButtonItem *urlBtn = [[UIBarButtonItem alloc] initWithTitle:slText(@"链接", @"URL")
                                                               style:UIBarButtonItemStylePlain
                                                              target:reposVC action:@selector(promptInstallURL)];
    self.navigationItem.rightBarButtonItems = @[addRepo, urlBtn];
  } else {
    self.navigationItem.rightBarButtonItems = @[];
    [appsVC reloadApps];
  }
}

- (void)segmentChanged {
  [self showChild:seg.selectedSegmentIndex == 0 ? reposVC : appsVC];
}
@end

UIViewController *createSideloadHubController(void) { return [SideloadHubController new]; }
UIViewController *createSideloadReposController(void) { return [SideloadReposController new]; }
UIViewController *createInstalledAppsController(void) { return [InstalledAppsController new]; }
