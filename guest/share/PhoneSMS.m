// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>

extern NSDictionary *telephonyRequest(NSDictionary *payload, NSError **error);

static NSString *phText(NSString *zh, NSString *en) {
  return [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"] ? zh : en;
}

static void placeAndroidCall(UIViewController *presenter, NSString *rawNumber, void (^done)(BOOL ok, NSString *msg)) {
  NSString *num = [rawNumber stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (!num.length) {
    if (done) done(NO, phText(@"请输入号码", @"Enter a phone number."));
    return;
  }
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSError *err = nil;
    NSDictionary *res = telephonyRequest(@{@"op": @"call", @"number": num}, &err);
    dispatch_async(dispatch_get_main_queue(), ^{
      BOOL ok = res && [res[@"ok"] boolValue];
      NSString *msg = ok
          ? ([res[@"direct"] boolValue] ? phText(@"已通过安卓 SIM 卡发起通话", @"Call started via Android SIM.")
                                        : phText(@"已打开安卓拨号盘", @"Opened Android dialer."))
          : (err.localizedDescription ?: (res[@"error"] ?: phText(@"拨号失败", @"Call failed.")));
      if (done) done(ok, msg);
      else if (!ok && presenter) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:phText(@"拨号失败", @"Call Failed")
            message:msg preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:phText(@"好", @"OK") style:UIAlertActionStyleDefault handler:nil]];
        [presenter presentViewController:a animated:YES completion:nil];
      }
    });
  });
}

// ---- Chat Bubble Cell & Thread View (Messages) ----

@interface SMSBubbleCell : UITableViewCell
- (void)configureWithBody:(NSString *)body time:(NSString *)time outgoing:(BOOL)outgoing;
@end

@implementation SMSBubbleCell {
  UIView *bubble;
  UILabel *bodyLabel;
  UILabel *timeLabel;
  NSLayoutConstraint *leadConstraint;
  NSLayoutConstraint *trailConstraint;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
  if ((self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) {
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    self.backgroundColor = UIColor.clearColor;

    bubble = [UIView new];
    bubble.layer.cornerRadius = 18;
    bubble.layer.cornerCurve = kCACornerCurveContinuous;
    bubble.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:bubble];

    bodyLabel = [UILabel new];
    bodyLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    bodyLabel.numberOfLines = 0;
    bodyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [bubble addSubview:bodyLabel];

    timeLabel = [UILabel new];
    timeLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption2];
    timeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [bubble addSubview:timeLabel];

    leadConstraint = [bubble.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:14];
    trailConstraint = [bubble.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-14];
    NSLayoutConstraint *maxW = [bubble.widthAnchor constraintLessThanOrEqualToAnchor:self.contentView.widthAnchor multiplier:0.78];

    [NSLayoutConstraint activateConstraints:@[
      [bubble.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:4],
      [bubble.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-4],
      maxW,
      [bodyLabel.topAnchor constraintEqualToAnchor:bubble.topAnchor constant:9],
      [bodyLabel.leadingAnchor constraintEqualToAnchor:bubble.leadingAnchor constant:13],
      [bodyLabel.trailingAnchor constraintEqualToAnchor:bubble.trailingAnchor constant:-13],
      [timeLabel.topAnchor constraintEqualToAnchor:bodyLabel.bottomAnchor constant:3],
      [timeLabel.leadingAnchor constraintEqualToAnchor:bubble.leadingAnchor constant:13],
      [timeLabel.trailingAnchor constraintEqualToAnchor:bubble.trailingAnchor constant:-13],
      [timeLabel.bottomAnchor constraintEqualToAnchor:bubble.bottomAnchor constant:-7],
    ]];
  }
  return self;
}

- (void)configureWithBody:(NSString *)body time:(NSString *)time outgoing:(BOOL)outgoing {
  bodyLabel.text = body;
  timeLabel.text = time;
  leadConstraint.active = !outgoing;
  trailConstraint.active = outgoing;
  if (outgoing) {
    bubble.backgroundColor = UIColor.systemGreenColor;
    bodyLabel.textColor = UIColor.whiteColor;
    timeLabel.textColor = [UIColor.whiteColor colorWithAlphaComponent:0.82];
    timeLabel.textAlignment = NSTextAlignmentRight;
  } else {
    bubble.backgroundColor = UIColor.secondarySystemBackgroundColor;
    bodyLabel.textColor = UIColor.labelColor;
    timeLabel.textColor = UIColor.secondaryLabelColor;
    timeLabel.textAlignment = NSTextAlignmentLeft;
  }
}
@end

@interface SMSChatController : UIViewController <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>
@property(nonatomic,assign) long long threadId;
@property(nonatomic,copy) NSString *address;
@property(nonatomic,copy) NSString *contactName;
@property(nonatomic,copy) NSString *prefillBody;
@end

@implementation SMSChatController {
  UITableView *table;
  UITextField *inputField;
  UIButton *sendBtn;
  NSMutableArray<NSDictionary *> *messages;
  NSDateFormatter *timeFmt;
  NSTimer *pollTimer;
  BOOL sending;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.systemBackgroundColor;
  self.title = self.contactName.length ? self.contactName : (self.address ?: phText(@"新信息", @"Message"));
  messages = [NSMutableArray new];
  timeFmt = [NSDateFormatter new];
  timeFmt.dateStyle = NSDateFormatterShortStyle;
  timeFmt.timeStyle = NSDateFormatterShortStyle;

  if (self.address.length) {
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"phone.fill"] style:UIBarButtonItemStylePlain
               target:self action:@selector(callPeer)];
  }

  table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
  table.translatesAutoresizingMaskIntoConstraints = NO;
  table.separatorStyle = UITableViewCellSeparatorStyleNone;
  table.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
  table.dataSource = self;
  table.delegate = self;
  [table registerClass:SMSBubbleCell.class forCellReuseIdentifier:@"bubble"];
  [self.view addSubview:table];

  UIView *bar = [UIView new];
  bar.backgroundColor = UIColor.secondarySystemBackgroundColor;
  bar.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:bar];

  inputField = [UITextField new];
  inputField.translatesAutoresizingMaskIntoConstraints = NO;
  inputField.backgroundColor = UIColor.systemBackgroundColor;
  inputField.layer.cornerRadius = 18;
  inputField.layer.borderWidth = 0.5;
  inputField.layer.borderColor = UIColor.separatorColor.CGColor;
  inputField.placeholder = phText(@"短信 · 安卓 SIM", @"Text Message · SMS");
  inputField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 12, 1)];
  inputField.leftViewMode = UITextFieldViewModeAlways;
  inputField.returnKeyType = UIReturnKeySend;
  inputField.delegate = self;
  if (self.prefillBody.length) inputField.text = self.prefillBody;
  [bar addSubview:inputField];

  sendBtn = [UIButton buttonWithType:UIButtonTypeSystem];
  sendBtn.translatesAutoresizingMaskIntoConstraints = NO;
  [sendBtn setImage:[UIImage systemImageNamed:@"arrow.up.circle.fill"] forState:UIControlStateNormal];
  sendBtn.tintColor = UIColor.systemGreenColor;
  [sendBtn addTarget:self action:@selector(sendTapped) forControlEvents:UIControlEventTouchUpInside];
  [bar addSubview:sendBtn];

  UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
  NSLayoutYAxisAnchor *bottomAnchor = safe.bottomAnchor;
  if (@available(iOS 15.0, *)) {
    bottomAnchor = self.view.keyboardLayoutGuide.topAnchor;
  }
  [NSLayoutConstraint activateConstraints:@[
    [table.topAnchor constraintEqualToAnchor:safe.topAnchor],
    [table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
    [table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    [table.bottomAnchor constraintEqualToAnchor:bar.topAnchor],

    [bar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
    [bar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    [bar.bottomAnchor constraintEqualToAnchor:bottomAnchor],

    [inputField.topAnchor constraintEqualToAnchor:bar.topAnchor constant:8],
    [inputField.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor constant:-8],
    [inputField.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:12],
    [inputField.heightAnchor constraintEqualToConstant:36],

    [sendBtn.leadingAnchor constraintEqualToAnchor:inputField.trailingAnchor constant:8],
    [sendBtn.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-12],
    [sendBtn.centerYAnchor constraintEqualToAnchor:inputField.centerYAnchor],
    [sendBtn.widthAnchor constraintEqualToConstant:36],
    [sendBtn.heightAnchor constraintEqualToConstant:36],
  ]];

  [self loadMessages:YES];
}

- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  __weak SMSChatController *weakSelf = self;
  pollTimer = [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:YES block:^(NSTimer *t) {
    SMSChatController *strong = weakSelf;
    if (strong) [strong loadMessages:NO];
    else [t invalidate];
  }];
}

- (void)viewWillDisappear:(BOOL)animated {
  [super viewWillDisappear:animated];
  [pollTimer invalidate];
  pollTimer = nil;
}

- (void)callPeer {
  placeAndroidCall(self, self.address, nil);
}

- (void)loadMessages:(BOOL)scrollToBottom {
  long long tid = self.threadId;
  NSString *addr = self.address ?: @"";
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSError *err = nil;
    NSDictionary *res = telephonyRequest(@{
      @"op": @"sms_thread",
      @"threadId": @(tid),
      @"address": addr,
      @"limit": @120,
    }, &err);
    NSArray *fetched = [res[@"messages"] isKindOfClass:NSArray.class] ? res[@"messages"] : nil;
    NSString *resolvedName = [res[@"contact"] isKindOfClass:NSString.class] ? res[@"contact"] : nil;
    if (!fetched) return;
    dispatch_async(dispatch_get_main_queue(), ^{
      if (resolvedName.length && !self.contactName.length) {
        self.contactName = resolvedName;
        self.title = resolvedName;
      }
      if (!self.address.length && fetched.count) {
        NSString *a = fetched.lastObject[@"address"];
        if ([a isKindOfClass:NSString.class] && a.length) self.address = a;
      }
      BOOL grew = fetched.count != self->messages.count;
      [self->messages setArray:fetched];
      if (grew || scrollToBottom) {
        [self->table reloadData];
        if (self->messages.count) {
          NSIndexPath *last = [NSIndexPath indexPathForRow:(NSInteger)self->messages.count - 1 inSection:0];
          [self->table scrollToRowAtIndexPath:last atScrollPosition:UITableViewScrollPositionBottom animated:!scrollToBottom];
        }
      }
    });
  });
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
  [self sendTapped];
  return NO;
}

- (void)sendTapped {
  if (sending) return;
  NSString *body = [inputField.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (!body.length || !self.address.length) return;
  sending = YES;
  sendBtn.enabled = NO;
  NSString *to = self.address;
  inputField.text = @"";

  // Optimistic append so the user sees their sent bubble immediately.
  NSDictionary *optimistic = @{
    @"body": body,
    @"date": @((long long)([[NSDate date] timeIntervalSince1970] * 1000.0)),
    @"type": @2,
  };
  [messages addObject:optimistic];
  [table reloadData];
  [table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:(NSInteger)messages.count - 1 inSection:0]
               atScrollPosition:UITableViewScrollPositionBottom animated:YES];

  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSError *err = nil;
    NSDictionary *res = telephonyRequest(@{@"op": @"sms_send", @"to": to, @"body": body}, &err);
    dispatch_async(dispatch_get_main_queue(), ^{
      self->sending = NO;
      self->sendBtn.enabled = YES;
      if (!(res && [res[@"ok"] boolValue])) {
        [self->messages removeObjectIdenticalTo:optimistic];
        [self->table reloadData];
        self->inputField.text = body;
        UIAlertController *fail = [UIAlertController alertControllerWithTitle:phText(@"发送失败", @"Not Delivered")
            message:err.localizedDescription ?: ([res[@"error"] description] ?: @"Error")
            preferredStyle:UIAlertControllerStyleAlert];
        [fail addAction:[UIAlertAction actionWithTitle:phText(@"好", @"OK") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:fail animated:YES completion:nil];
      } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          [self loadMessages:YES];
        });
      }
    });
  });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
  return (NSInteger)messages.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
  SMSBubbleCell *cell = [tableView dequeueReusableCellWithIdentifier:@"bubble" forIndexPath:indexPath];
  NSDictionary *m = messages[indexPath.row];
  NSString *body = [m[@"body"] isKindOfClass:NSString.class] ? m[@"body"] : @"";
  NSDate *d = [NSDate dateWithTimeIntervalSince1970:[m[@"date"] doubleValue] / 1000.0];
  BOOL outgoing = [m[@"type"] intValue] == 2;
  [cell configureWithBody:body time:[timeFmt stringFromDate:d] outgoing:outgoing];
  return cell;
}
@end

// ---- Conversations List (Messages Root) ----

@interface SMSBridgeController : UITableViewController <UISearchResultsUpdating>
- (void)openConversationWithAddress:(NSString *)address body:(NSString *)body;
@end

@implementation SMSBridgeController {
  NSArray<NSDictionary *> *threads;
  NSArray<NSDictionary *> *filtered;
  NSString *statusMsg;
  NSDateFormatter *fmt;
  UISearchController *search;
  NSTimer *refreshTimer;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = phText(@"信息", @"Messages");
  self.navigationController.navigationBar.prefersLargeTitles = YES;
  fmt = [NSDateFormatter new];
  fmt.dateStyle = NSDateFormatterShortStyle;
  fmt.timeStyle = NSDateFormatterShortStyle;

  search = [[UISearchController alloc] initWithSearchResultsController:nil];
  search.obscuresBackgroundDuringPresentation = NO;
  search.searchResultsUpdater = self;
  search.searchBar.placeholder = phText(@"搜索联系人或短信", @"Search");
  self.navigationItem.searchController = search;

  self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
      initWithBarButtonSystemItem:UIBarButtonSystemItemCompose target:self action:@selector(promptNewThread)];
  self.refreshControl = [UIRefreshControl new];
  [self.refreshControl addTarget:self action:@selector(reloadThreads) forControlEvents:UIControlEventValueChanged];
  [self reloadThreads];
}

- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  [self reloadThreads];
  __weak SMSBridgeController *weakSelf = self;
  refreshTimer = [NSTimer scheduledTimerWithTimeInterval:5.0 repeats:YES block:^(NSTimer *t) {
    SMSBridgeController *strong = weakSelf;
    if (strong) [strong reloadThreads];
    else [t invalidate];
  }];
}

- (void)viewWillDisappear:(BOOL)animated {
  [super viewWillDisappear:animated];
  [refreshTimer invalidate];
  refreshTimer = nil;
}

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
  NSString *q = [sc.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (!q.length) {
    filtered = nil;
  } else {
    NSMutableArray *out = [NSMutableArray new];
    for (NSDictionary *t in threads) {
      NSString *c = [t[@"contact"] isKindOfClass:NSString.class] ? t[@"contact"] : @"";
      NSString *a = [t[@"address"] isKindOfClass:NSString.class] ? t[@"address"] : @"";
      NSString *s = [t[@"snippet"] isKindOfClass:NSString.class] ? t[@"snippet"] : @"";
      if ([c localizedCaseInsensitiveContainsString:q] ||
          [a localizedCaseInsensitiveContainsString:q] ||
          [s localizedCaseInsensitiveContainsString:q]) {
        [out addObject:t];
      }
    }
    filtered = out;
  }
  [self.tableView reloadData];
}

- (void)reloadThreads {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSError *err = nil;
    NSDictionary *res = telephonyRequest(@{@"op": @"sms_threads", @"limit": @75}, &err);
    dispatch_async(dispatch_get_main_queue(), ^{
      [self.refreshControl endRefreshing];
      if (!res || res[@"error"]) {
        self->threads = @[];
        self->statusMsg = [res[@"error"] isEqual:@"permission"]
            ? phText(@"请在安卓端 iDroid 设置中授予读取短信权限",
                     @"Grant Read SMS permission in Android iDroid Settings.")
            : (err.localizedDescription ?: phText(@"请在安卓端 iDroid 设置中启用“电话、短信与 SIM 桥接”",
                                                  @"Enable Phone, SMS & SIM bridge in Android iDroid Settings."));
      } else {
        self->threads = [res[@"threads"] isKindOfClass:NSArray.class] ? res[@"threads"] : @[];
        self->statusMsg = self->threads.count ? nil : phText(@"暂无短信对话", @"No SMS conversations");
      }
      if (self->search.active) [self updateSearchResultsForSearchController:self->search];
      else [self.tableView reloadData];
    });
  });
}

- (void)promptNewThread {
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:phText(@"新信息", @"New Message")
      message:phText(@"输入收件人电话号码", @"Enter recipient phone number")
      preferredStyle:UIAlertControllerStyleAlert];
  [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
    tf.placeholder = @"+1 555 0100";
    tf.keyboardType = UIKeyboardTypePhonePad;
  }];
  [alert addAction:[UIAlertAction actionWithTitle:phText(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
  [alert addAction:[UIAlertAction actionWithTitle:phText(@"开始对话", @"Chat") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    NSString *to = [alert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (to.length) [self openConversationWithAddress:to body:nil];
  }]];
  [self presentViewController:alert animated:YES completion:nil];
}

- (void)openConversationWithAddress:(NSString *)address body:(NSString *)body {
  if (!address.length) return;
  SMSChatController *chat = [SMSChatController new];
  chat.threadId = -1;
  chat.address = address;
  chat.prefillBody = body;
  [self.navigationController pushViewController:chat animated:YES];
}

- (NSArray<NSDictionary *> *)activeRows {
  return filtered ?: threads;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
  NSArray *rows = [self activeRows];
  return rows.count ? (NSInteger)rows.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
  UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"thread"];
  if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"thread"];
  NSArray *rows = [self activeRows];
  if (!rows.count) {
    cell.textLabel.text = statusMsg ?: phText(@"下拉刷新短信", @"Pull to refresh");
    cell.detailTextLabel.text = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    return cell;
  }
  NSDictionary *t = rows[indexPath.row];
  NSString *contact = [t[@"contact"] isKindOfClass:NSString.class] ? t[@"contact"] : @"";
  NSString *addr = [t[@"address"] isKindOfClass:NSString.class] ? t[@"address"] : @"";
  NSString *who = contact.length ? contact : addr;
  int unread = [t[@"unread"] intValue];
  NSDate *d = [NSDate dateWithTimeIntervalSince1970:[t[@"date"] doubleValue] / 1000.0];
  cell.textLabel.font = unread > 0
      ? [UIFont boldSystemFontOfSize:17]
      : [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
  cell.textLabel.text = [NSString stringWithFormat:@"%@%@ · %@", unread > 0 ? @"● " : @"", who, [fmt stringFromDate:d]];
  cell.detailTextLabel.text = [t[@"snippet"] isKindOfClass:NSString.class] ? t[@"snippet"] : @"";
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  cell.detailTextLabel.numberOfLines = 2;
  cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
  return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  NSArray *rows = [self activeRows];
  if (!rows.count) { [self reloadThreads]; return; }
  NSDictionary *t = rows[indexPath.row];
  SMSChatController *chat = [SMSChatController new];
  chat.threadId = [t[@"threadId"] longLongValue];
  chat.address = [t[@"address"] isKindOfClass:NSString.class] ? t[@"address"] : @"";
  chat.contactName = [t[@"contact"] isKindOfClass:NSString.class] ? t[@"contact"] : @"";
  [self.navigationController pushViewController:chat animated:YES];
}
@end

// ---- Recents (Call Log) & Contacts Controllers for Phone ----

@interface CallRecentsController : UITableViewController
@end

@implementation CallRecentsController {
  NSArray<NSDictionary *> *calls;
  NSString *statusMsg;
  NSDateFormatter *fmt;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = phText(@"最近通话", @"Recents");
  fmt = [NSDateFormatter new];
  fmt.dateStyle = NSDateFormatterShortStyle;
  fmt.timeStyle = NSDateFormatterShortStyle;
  self.refreshControl = [UIRefreshControl new];
  [self.refreshControl addTarget:self action:@selector(reloadCalls) forControlEvents:UIControlEventValueChanged];
  [self reloadCalls];
}

- (void)viewWillAppear:(BOOL)animated {
  [super viewWillAppear:animated];
  [self reloadCalls];
}

- (void)reloadCalls {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSError *err = nil;
    NSDictionary *res = telephonyRequest(@{@"op": @"call_log", @"limit": @60}, &err);
    dispatch_async(dispatch_get_main_queue(), ^{
      [self.refreshControl endRefreshing];
      if (!res || res[@"error"]) {
        self->calls = @[];
        self->statusMsg = [res[@"error"] isEqual:@"permission"]
            ? phText(@"请在安卓端授予通话记录权限（若受限设置阻拦，请先在应用信息中允许受限设置）",
                     @"Grant Call Log permission in Android iDroid Settings (enable Restricted Settings in App Info if prompted).")
            : (err.localizedDescription ?: phText(@"请在安卓端开启电话与短信桥接", @"Enable Phone, SMS & SIM bridge in Android Settings."));
      } else {
        self->calls = [res[@"calls"] isKindOfClass:NSArray.class] ? res[@"calls"] : @[];
        self->statusMsg = self->calls.count ? nil : phText(@"暂无最近通话", @"No recent calls");
      }
      [self.tableView reloadData];
    });
  });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
  return calls.count ? (NSInteger)calls.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
  UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"call"];
  if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"call"];
  if (!calls.count) {
    cell.textLabel.textColor = UIColor.labelColor;
    cell.textLabel.numberOfLines = 0;
    cell.textLabel.text = statusMsg ?: phText(@"下拉刷新通话记录", @"Pull to refresh");
    cell.detailTextLabel.text = nil;
    return cell;
  }
  NSDictionary *c = calls[indexPath.row];
  NSString *contact = [c[@"contact"] isKindOfClass:NSString.class] ? c[@"contact"] : @"";
  NSString *num = [c[@"number"] isKindOfClass:NSString.class] ? c[@"number"] : @"";
  int type = [c[@"type"] intValue]; // 1=in, 2=out, 3=missed
  BOOL missed = (type == 3 || type == 5);
  NSString *prefix = type == 2 ? @"↗ " : (missed ? @"↙ " : @"↙ ");
  cell.textLabel.textColor = missed ? UIColor.systemRedColor : UIColor.labelColor;
  cell.textLabel.text = [NSString stringWithFormat:@"%@%@", prefix, contact.length ? contact : (num.length ? num : phText(@"未知号码", @"Unknown"))];
  NSDate *d = [NSDate dateWithTimeIntervalSince1970:[c[@"date"] doubleValue] / 1000.0];
  long dur = [c[@"duration"] longValue];
  NSString *durStr = dur > 0 ? [NSString stringWithFormat:@" · %ldm %lds", dur / 60, dur % 60] : (missed ? phText(@" · 未接", @" · Missed") : @"");
  cell.detailTextLabel.text = [NSString stringWithFormat:@"%@%@%@",
      contact.length && num.length ? [num stringByAppendingString:@" · "] : @"",
      [fmt stringFromDate:d], durStr];
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  if (!calls.count) { [self reloadCalls]; return; }
  NSString *num = calls[indexPath.row][@"number"];
  if ([num isKindOfClass:NSString.class] && num.length) {
    placeAndroidCall(self, num, nil);
  }
}
@end

@interface PhoneContactsController : UITableViewController <UISearchResultsUpdating>
@end

@implementation PhoneContactsController {
  NSArray<NSDictionary *> *contacts;
  NSArray<NSDictionary *> *filtered;
  NSString *statusMsg;
  UISearchController *search;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = phText(@"通讯录", @"Contacts");
  search = [[UISearchController alloc] initWithSearchResultsController:nil];
  search.obscuresBackgroundDuringPresentation = NO;
  search.searchResultsUpdater = self;
  self.navigationItem.searchController = search;
  self.refreshControl = [UIRefreshControl new];
  [self.refreshControl addTarget:self action:@selector(reloadContacts) forControlEvents:UIControlEventValueChanged];
  [self reloadContacts];
}

- (void)reloadContacts {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSError *err = nil;
    NSDictionary *res = telephonyRequest(@{@"op": @"contacts_list", @"limit": @500}, &err);
    dispatch_async(dispatch_get_main_queue(), ^{
      [self.refreshControl endRefreshing];
      if (!res || res[@"error"]) {
        self->contacts = @[];
        self->statusMsg = [res[@"error"] isEqual:@"permission"]
            ? phText(@"请在安卓端授予通讯录权限", @"Grant Contacts permission in Android iDroid Settings.")
            : (err.localizedDescription ?: phText(@"请在安卓端开启电话与短信桥接", @"Enable Phone, SMS & SIM bridge in Android Settings."));
      } else {
        self->contacts = [res[@"contacts"] isKindOfClass:NSArray.class] ? res[@"contacts"] : @[];
        self->statusMsg = self->contacts.count ? nil : phText(@"暂无联系人", @"No contacts found");
      }
      [self.tableView reloadData];
    });
  });
}

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
  NSString *q = [sc.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (!q.length) {
    filtered = nil;
  } else {
    NSMutableArray *out = [NSMutableArray new];
    for (NSDictionary *c in contacts) {
      NSString *name = [c[@"name"] isKindOfClass:NSString.class] ? c[@"name"] : @"";
      NSArray *phones = [c[@"phones"] isKindOfClass:NSArray.class] ? c[@"phones"] : @[];
      NSString *joined = [phones componentsJoinedByString:@" "];
      if ([name localizedCaseInsensitiveContainsString:q] || [joined localizedCaseInsensitiveContainsString:q]) {
        [out addObject:c];
      }
    }
    filtered = out;
  }
  [self.tableView reloadData];
}

- (NSArray<NSDictionary *> *)activeRows { return filtered ?: contacts; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
  NSArray *rows = [self activeRows];
  return rows.count ? (NSInteger)rows.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
  UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cnt"];
  if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cnt"];
  NSArray *rows = [self activeRows];
  if (!rows.count) {
    cell.textLabel.text = statusMsg ?: phText(@"下拉刷新通讯录", @"Pull to refresh");
    cell.detailTextLabel.text = nil;
    return cell;
  }
  NSDictionary *c = rows[indexPath.row];
  NSArray *phones = [c[@"phones"] isKindOfClass:NSArray.class] ? c[@"phones"] : @[];
  cell.textLabel.text = [c[@"name"] isKindOfClass:NSString.class] && [c[@"name"] length] ? c[@"name"] : (phones.firstObject ?: @"Contact");
  cell.detailTextLabel.text = [phones componentsJoinedByString:@" · "];
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  NSArray *rows = [self activeRows];
  if (!rows.count) { [self reloadContacts]; return; }
  NSDictionary *c = rows[indexPath.row];
  NSArray *phones = [c[@"phones"] isKindOfClass:NSArray.class] ? c[@"phones"] : @[];
  NSString *num = phones.firstObject;
  if (![num isKindOfClass:NSString.class] || !num.length) return;
  UIAlertController *sheet = [UIAlertController alertControllerWithTitle:c[@"name"] message:num
      preferredStyle:UIAlertControllerStyleActionSheet];
  [sheet addAction:[UIAlertAction actionWithTitle:phText(@"拨打电话", @"Call") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    placeAndroidCall(self, num, nil);
  }]];
  [sheet addAction:[UIAlertAction actionWithTitle:phText(@"发送短信", @"Send Message") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
    SMSChatController *chat = [SMSChatController new];
    chat.threadId = -1;
    chat.address = num;
    chat.contactName = [c[@"name"] isKindOfClass:NSString.class] ? c[@"name"] : nil;
    if (self.navigationController) {
      [self.navigationController pushViewController:chat animated:YES];
    } else {
      UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:chat];
      [self presentViewController:nav animated:YES completion:nil];
    }
  }]];
  [sheet addAction:[UIAlertAction actionWithTitle:phText(@"取消", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
  sheet.popoverPresentationController.sourceView = tableView;
  sheet.popoverPresentationController.sourceRect = [tableView rectForRowAtIndexPath:indexPath];
  [self presentViewController:sheet animated:YES completion:nil];
}
@end

// ---- Keypad + Live Call Control Controller ----

@interface PhoneKeypadController : UIViewController
- (void)setDialedNumber:(NSString *)num autoCall:(BOOL)autoCall;
@end

@implementation PhoneKeypadController {
  UILabel *simLabel;
  UIView *activeCallBar;
  UILabel *callStateLabel;
  UIButton *answerBtn;
  UIButton *speakerBtn;
  UIButton *hangupBtn;
  UITextField *numberField;
  UILabel *feedbackLabel;
  NSTimer *statusTimer;
  BOOL speakerOn;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = phText(@"拨号键盘", @"Keypad");
  self.view.backgroundColor = UIColor.systemBackgroundColor;

  simLabel = [UILabel new];
  simLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  simLabel.textColor = UIColor.secondaryLabelColor;
  simLabel.textAlignment = NSTextAlignmentCenter;
  simLabel.numberOfLines = 0;

  // Live Incoming / Active Call control bar
  activeCallBar = [UIView new];
  activeCallBar.backgroundColor = [UIColor.systemGreenColor colorWithAlphaComponent:0.15];
  activeCallBar.layer.cornerRadius = 14;
  activeCallBar.hidden = YES;

  callStateLabel = [UILabel new];
  callStateLabel.font = [UIFont boldSystemFontOfSize:15];
  callStateLabel.textAlignment = NSTextAlignmentCenter;

  answerBtn = [UIButton buttonWithType:UIButtonTypeSystem];
  [answerBtn setTitle:phText(@"接听", @"Answer") forState:UIControlStateNormal];
  answerBtn.tintColor = UIColor.systemGreenColor;
  [answerBtn addTarget:self action:@selector(answerCall) forControlEvents:UIControlEventTouchUpInside];

  speakerBtn = [UIButton buttonWithType:UIButtonTypeSystem];
  [speakerBtn setTitle:phText(@"免提", @"Speaker") forState:UIControlStateNormal];
  [speakerBtn addTarget:self action:@selector(toggleSpeaker) forControlEvents:UIControlEventTouchUpInside];

  hangupBtn = [UIButton buttonWithType:UIButtonTypeSystem];
  [hangupBtn setTitle:phText(@"挂断", @"End") forState:UIControlStateNormal];
  hangupBtn.tintColor = UIColor.systemRedColor;
  [hangupBtn addTarget:self action:@selector(endCall) forControlEvents:UIControlEventTouchUpInside];

  UIStackView *callBtns = [[UIStackView alloc] initWithArrangedSubviews:@[answerBtn, speakerBtn, hangupBtn]];
  callBtns.axis = UILayoutConstraintAxisHorizontal;
  callBtns.distribution = UIStackViewDistributionFillEqually;
  callBtns.spacing = 8;

  UIStackView *callStack = [[UIStackView alloc] initWithArrangedSubviews:@[callStateLabel, callBtns]];
  callStack.axis = UILayoutConstraintAxisVertical;
  callStack.spacing = 6;
  callStack.translatesAutoresizingMaskIntoConstraints = NO;
  [activeCallBar addSubview:callStack];
  [NSLayoutConstraint activateConstraints:@[
    [callStack.topAnchor constraintEqualToAnchor:activeCallBar.topAnchor constant:10],
    [callStack.bottomAnchor constraintEqualToAnchor:activeCallBar.bottomAnchor constant:-10],
    [callStack.leadingAnchor constraintEqualToAnchor:activeCallBar.leadingAnchor constant:12],
    [callStack.trailingAnchor constraintEqualToAnchor:activeCallBar.trailingAnchor constant:-12],
  ]];

  numberField = [UITextField new];
  numberField.font = [UIFont monospacedDigitSystemFontOfSize:30 weight:UIFontWeightRegular];
  numberField.textAlignment = NSTextAlignmentCenter;
  numberField.placeholder = phText(@"输入号码", @"Enter number");
  numberField.keyboardType = UIKeyboardTypePhonePad;
  numberField.clearButtonMode = UITextFieldViewModeWhileEditing;

  feedbackLabel = [UILabel new];
  feedbackLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
  feedbackLabel.textColor = UIColor.secondaryLabelColor;
  feedbackLabel.textAlignment = NSTextAlignmentCenter;
  feedbackLabel.numberOfLines = 0;

  NSArray<NSArray<NSString *> *> *rows = @[
    @[@"1", @"2", @"3"],
    @[@"4", @"5", @"6"],
    @[@"7", @"8", @"9"],
    @[@"*", @"0", @"#"],
  ];
  UIStackView *pad = [UIStackView new];
  pad.axis = UILayoutConstraintAxisVertical;
  pad.spacing = 10;
  for (NSArray<NSString *> *row in rows) {
    UIStackView *h = [UIStackView new];
    h.axis = UILayoutConstraintAxisHorizontal;
    h.distribution = UIStackViewDistributionFillEqually;
    h.spacing = 12;
    for (NSString *digit in row) {
      UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
      b.backgroundColor = UIColor.secondarySystemBackgroundColor;
      b.layer.cornerRadius = 24;
      b.titleLabel.font = [UIFont systemFontOfSize:24 weight:UIFontWeightMedium];
      [b setTitle:digit forState:UIControlStateNormal];
      [b addTarget:self action:@selector(digitTapped:) forControlEvents:UIControlEventTouchUpInside];
      [b.heightAnchor constraintEqualToConstant:50].active = YES;
      [h addArrangedSubview:b];
    }
    [pad addArrangedSubview:h];
  }

  UIButton *plusBtn = [UIButton buttonWithType:UIButtonTypeSystem];
  plusBtn.titleLabel.font = [UIFont systemFontOfSize:22 weight:UIFontWeightMedium];
  [plusBtn setTitle:@"+" forState:UIControlStateNormal];
  [plusBtn addTarget:self action:@selector(digitTapped:) forControlEvents:UIControlEventTouchUpInside];

  UIButton *callBtn = [UIButton buttonWithConfiguration:UIButtonConfiguration.filledButtonConfiguration primaryAction:nil];
  callBtn.tintColor = UIColor.systemGreenColor;
  [callBtn setTitle:phText(@"拨打", @"Call") forState:UIControlStateNormal];
  [callBtn addTarget:self action:@selector(callTapped) forControlEvents:UIControlEventTouchUpInside];

  UIButton *delBtn = [UIButton buttonWithType:UIButtonTypeSystem];
  delBtn.titleLabel.font = [UIFont systemFontOfSize:20];
  [delBtn setTitle:@"⌫" forState:UIControlStateNormal];
  [delBtn addTarget:self action:@selector(deleteTapped) forControlEvents:UIControlEventTouchUpInside];

  UIStackView *actions = [[UIStackView alloc] initWithArrangedSubviews:@[plusBtn, callBtn, delBtn]];
  actions.axis = UILayoutConstraintAxisHorizontal;
  actions.distribution = UIStackViewDistributionFillEqually;
  actions.spacing = 12;
  [actions.heightAnchor constraintEqualToConstant:48].active = YES;

  UIStackView *root = [[UIStackView alloc] initWithArrangedSubviews:@[
    simLabel, activeCallBar, numberField, pad, actions, feedbackLabel
  ]];
  root.axis = UILayoutConstraintAxisVertical;
  root.spacing = 12;
  root.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:root];
  UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [root.topAnchor constraintGreaterThanOrEqualToAnchor:safe.topAnchor constant:8],
    [root.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
    [root.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
    [root.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
  ]];
  [self refreshStatus];
}

- (void)viewDidAppear:(BOOL)animated {
  [super viewDidAppear:animated];
  [self refreshStatus];
  __weak PhoneKeypadController *weakSelf = self;
  statusTimer = [NSTimer scheduledTimerWithTimeInterval:2.5 repeats:YES block:^(NSTimer *t) {
    PhoneKeypadController *strong = weakSelf;
    if (strong) [strong refreshStatus];
    else [t invalidate];
  }];
}

- (void)viewWillDisappear:(BOOL)animated {
  [super viewWillDisappear:animated];
  [statusTimer invalidate];
  statusTimer = nil;
}

- (void)setDialedNumber:(NSString *)num autoCall:(BOOL)autoCall {
  [self loadViewIfNeeded];
  numberField.text = num;
  if (autoCall && num.length) [self callTapped];
}

- (void)digitTapped:(UIButton *)sender {
  numberField.text = [numberField.text ?: @"" stringByAppendingString:sender.currentTitle ?: @""];
}

- (void)deleteTapped {
  NSString *cur = numberField.text;
  if (cur.length) numberField.text = [cur substringToIndex:cur.length - 1];
}

- (void)refreshStatus {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    NSError *err = nil;
    NSDictionary *res = telephonyRequest(@{@"op": @"status"}, &err);
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!res || res[@"error"]) {
        self->simLabel.text = err.localizedDescription ?: phText(@"请在安卓端 iDroid 设置中启用“电话、短信与 SIM 桥接”",
                                                                 @"Enable Phone, SMS & SIM bridge in Android iDroid Settings.");
        self->activeCallBar.hidden = YES;
        return;
      }
      BOOL ready = [res[@"simReady"] boolValue];
      NSString *carrier = [res[@"carrier"] isKindOfClass:NSString.class] ? res[@"carrier"] : @"";
      NSString *net = [res[@"networkType"] isKindOfClass:NSString.class] ? res[@"networkType"] : @"";
      NSString *state = [res[@"simState"] isKindOfClass:NSString.class] ? res[@"simState"] : @"";
      if (ready) {
        self->simLabel.text = [NSString stringWithFormat:@"SIM: %@%@",
            carrier.length ? carrier : phText(@"已就绪", @"Ready"),
            net.length ? [NSString stringWithFormat:@" (%@)", net] : @""];
      } else {
        self->simLabel.text = [NSString stringWithFormat:@"SIM: %@", state.length ? state : phText(@"未检测到", @"Unavailable")];
      }

      NSString *cs = [res[@"callState"] isKindOfClass:NSString.class] ? res[@"callState"] : @"idle";
      self->speakerOn = [res[@"speakerOn"] boolValue];
      [self->speakerBtn setTitle:self->speakerOn ? phText(@"免提: 开", @"Speaker: On") : phText(@"免提", @"Speaker")
                        forState:UIControlStateNormal];
      if ([cs isEqualToString:@"ringing"]) {
        self->activeCallBar.hidden = NO;
        self->answerBtn.hidden = NO;
        self->callStateLabel.text = phText(@"安卓来电响铃中…", @"Incoming Call on Android…");
      } else if ([cs isEqualToString:@"offhook"]) {
        self->activeCallBar.hidden = NO;
        self->answerBtn.hidden = YES;
        self->callStateLabel.text = phText(@"通话进行中", @"Call Active");
      } else {
        self->activeCallBar.hidden = YES;
      }
    });
  });
}

- (void)answerCall {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    telephonyRequest(@{@"op": @"call_control", @"action": @"answer"}, NULL);
    dispatch_async(dispatch_get_main_queue(), ^{ [self refreshStatus]; });
  });
}

- (void)endCall {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    telephonyRequest(@{@"op": @"call_control", @"action": @"end"}, NULL);
    dispatch_async(dispatch_get_main_queue(), ^{ [self refreshStatus]; });
  });
}

- (void)toggleSpeaker {
  BOOL next = !speakerOn;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    telephonyRequest(@{@"op": @"call_control", @"action": @"speaker", @"on": @(next)}, NULL);
    dispatch_async(dispatch_get_main_queue(), ^{ [self refreshStatus]; });
  });
}

- (void)callTapped {
  NSString *num = numberField.text;
  [self.view endEditing:YES];
  feedbackLabel.text = phText(@"正在拨号…", @"Calling…");
  placeAndroidCall(self, num, ^(BOOL ok, NSString *msg) {
    self->feedbackLabel.text = msg;
    [self refreshStatus];
  });
}
@end

// ---- Segmented Phone Hub (for Install.app's Phone tab) ----

@interface PhoneBridgeController : UIViewController
- (void)dialNumber:(NSString *)number autoCall:(BOOL)autoCall;
@end

@implementation PhoneBridgeController {
  UISegmentedControl *seg;
  PhoneKeypadController *keypadVC;
  CallRecentsController *recentsVC;
  PhoneContactsController *contactsVC;
  UIViewController *activeVC;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.systemBackgroundColor;
  keypadVC = [PhoneKeypadController new];
  recentsVC = [CallRecentsController new];
  contactsVC = [PhoneContactsController new];
  seg = [[UISegmentedControl alloc] initWithItems:@[
    phText(@"拨号键盘", @"Keypad"),
    phText(@"最近通话", @"Recents"),
    phText(@"通讯录", @"Contacts"),
  ]];
  seg.selectedSegmentIndex = 0;
  [seg addTarget:self action:@selector(segmentChanged) forControlEvents:UIControlEventValueChanged];
  self.navigationItem.titleView = seg;
  [self showChild:keypadVC];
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
}

- (void)segmentChanged {
  NSInteger idx = seg.selectedSegmentIndex;
  [self showChild:idx == 0 ? keypadVC : (idx == 1 ? recentsVC : contactsVC)];
}

- (void)dialNumber:(NSString *)number autoCall:(BOOL)autoCall {
  [self loadViewIfNeeded];
  seg.selectedSegmentIndex = 0;
  [self showChild:keypadVC];
  [keypadVC setDialedNumber:number autoCall:autoCall];
}
@end

// ---- Public Factories & URL Routing (for Install.app AND MobilePhone / MobileSMS shim) ----

UIViewController *createPhoneBridgeController(void) { return [PhoneBridgeController new]; }
UIViewController *createSMSBridgeController(void) { return [SMSBridgeController new]; }

UIViewController *createStandalonePhoneRootController(void) {
  UINavigationController *recents = [[UINavigationController alloc] initWithRootViewController:[CallRecentsController new]];
  recents.tabBarItem = [[UITabBarItem alloc] initWithTitle:phText(@"最近通话", @"Recents")
      image:[UIImage systemImageNamed:@"clock.fill"] tag:0];

  UINavigationController *contacts = [[UINavigationController alloc] initWithRootViewController:[PhoneContactsController new]];
  contacts.tabBarItem = [[UITabBarItem alloc] initWithTitle:phText(@"通讯录", @"Contacts")
      image:[UIImage systemImageNamed:@"person.crop.circle.fill"] tag:1];

  UINavigationController *keypad = [[UINavigationController alloc] initWithRootViewController:[PhoneKeypadController new]];
  keypad.tabBarItem = [[UITabBarItem alloc] initWithTitle:phText(@"拨号键盘", @"Keypad")
      image:[UIImage systemImageNamed:@"circle.grid.3x3.fill"] tag:2];

  UINavigationController *messages = [[UINavigationController alloc] initWithRootViewController:[SMSBridgeController new]];
  messages.tabBarItem = [[UITabBarItem alloc] initWithTitle:phText(@"短信", @"SMS")
      image:[UIImage systemImageNamed:@"message.fill"] tag:3];

  UITabBarController *tabs = [UITabBarController new];
  tabs.viewControllers = @[recents, contacts, keypad, messages];
  tabs.selectedIndex = 2; // Open to Keypad by default
  return tabs;
}

UIViewController *createStandaloneMessagesRootController(void) {
  return [[UINavigationController alloc] initWithRootViewController:[SMSBridgeController new]];
}

BOOL handleIncomingTelephonyURL(UIViewController *root, NSURL *url) {
  if (!url || !root) return NO;
  NSString *scheme = url.scheme.lowercaseString;
  NSURLComponents *comp = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
  NSString *rawTarget = comp.path.length ? comp.path : (comp.host ?: @"");
  if ([rawTarget hasPrefix:@"//"]) rawTarget = [rawTarget substringFromIndex:2];
  if ([rawTarget hasPrefix:@"/"]) rawTarget = [rawTarget substringFromIndex:1];
  NSString *body = nil;
  for (NSURLQueryItem *qi in comp.queryItems) {
    if ([qi.name.lowercaseString isEqualToString:@"body"]) body = qi.value;
  }

  if ([scheme isEqualToString:@"tel"] || [scheme isEqualToString:@"telprompt"] || [scheme isEqualToString:@"idroid-tel"]) {
    BOOL promptOnly = [scheme isEqualToString:@"telprompt"];
    if ([root isKindOfClass:UITabBarController.class]) {
      UITabBarController *tabs = (UITabBarController *)root;
      for (NSUInteger i = 0; i < tabs.viewControllers.count; i++) {
        UIViewController *vc = tabs.viewControllers[i];
        UIViewController *inner = [vc isKindOfClass:UINavigationController.class]
            ? ((UINavigationController *)vc).viewControllers.firstObject : vc;
        if ([inner isKindOfClass:PhoneKeypadController.class]) {
          tabs.selectedIndex = i;
          [(PhoneKeypadController *)inner setDialedNumber:rawTarget autoCall:!promptOnly];
          return YES;
        }
        if ([inner isKindOfClass:PhoneBridgeController.class]) {
          tabs.selectedIndex = i;
          [(PhoneBridgeController *)inner dialNumber:rawTarget autoCall:!promptOnly];
          return YES;
        }
      }
    }
    placeAndroidCall(root, rawTarget, nil);
    return YES;
  }

  if ([scheme isEqualToString:@"sms"] || [scheme isEqualToString:@"smsto"] || [scheme isEqualToString:@"idroid-sms"]) {
    if ([root isKindOfClass:UINavigationController.class]) {
      UINavigationController *nav = (UINavigationController *)root;
      if ([nav.viewControllers.firstObject isKindOfClass:SMSBridgeController.class]) {
        [nav popToRootViewControllerAnimated:NO];
        [(SMSBridgeController *)nav.viewControllers.firstObject openConversationWithAddress:rawTarget body:body];
        return YES;
      }
    }
    if ([root isKindOfClass:UITabBarController.class]) {
      UITabBarController *tabs = (UITabBarController *)root;
      for (NSUInteger i = 0; i < tabs.viewControllers.count; i++) {
        UIViewController *vc = tabs.viewControllers[i];
        if ([vc isKindOfClass:UINavigationController.class]) {
          UINavigationController *nav = (UINavigationController *)vc;
          if ([nav.viewControllers.firstObject isKindOfClass:SMSBridgeController.class]) {
            tabs.selectedIndex = i;
            [nav popToRootViewControllerAnimated:NO];
            [(SMSBridgeController *)nav.viewControllers.firstObject openConversationWithAddress:rawTarget body:body];
            return YES;
          }
        }
      }
    }
    return NO;
  }
  return NO;
}
