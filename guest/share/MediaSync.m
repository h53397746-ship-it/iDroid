// SPDX-License-Identifier: GPL-3.0-or-later
#import <Contacts/Contacts.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>

extern NSDictionary *telephonyRequest(NSDictionary *payload, NSError **error);

static NSString *const kImportedMediaKey = @"idroid.media.imported";

static NSString *msText(NSString *zh, NSString *en) {
  return [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"] ? zh : en;
}

static BOOL mediaTransfer(int fd, void *buf, size_t len, BOOL sending) {
  uint8_t *p = buf;
  while (len) {
    ssize_t n = sending ? write(fd, p, len) : read(fd, p, len);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) return NO;
    p += n;
    len -= n;
  }
  return YES;
}

static int openMediaSocket(NSError **error) {
  int fd = open("/dev/idroid-media", O_RDWR | O_CLOEXEC);
  if (fd < 0) {
    if (error) {
      *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{
        NSLocalizedDescriptionKey: msText(@"请在安卓端 iDroid 设置中启用“照片、媒体与文件同步”",
                                          @"Enable Photos, media & files sync in Android iDroid Settings.")
      }];
    }
    return -1;
  }
  int yes = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof yes);
  struct timeval tv = {30, 0};
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
  return fd;
}

static NSDictionary *mediaJsonRequest(NSDictionary *payload, NSURL *downloadTo, NSError **error) {
  NSError *__autoreleasing ignored = nil;
  if (!error) error = &ignored;
  int fd = openMediaSocket(error);
  if (fd < 0) return nil;
  int outFd = -1;
  NSDictionary *result = nil;
  @try {
    NSData *req = [NSJSONSerialization dataWithJSONObject:payload options:0 error:error];
    if (!req) return nil;
    uint32_t sz = htonl((uint32_t)req.length);
    if (!mediaTransfer(fd, &sz, 4, YES) ||
        !mediaTransfer(fd, (void *)req.bytes, req.length, YES) ||
        !mediaTransfer(fd, &sz, 4, NO)) return nil;
    uint32_t respLen = ntohl(sz);
    if (!respLen || respLen > (8 << 20)) return nil;
    NSMutableData *respData = [NSMutableData dataWithLength:respLen];
    if (!mediaTransfer(fd, respData.mutableBytes, respLen, NO)) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:respData options:0 error:error];
    if (![parsed isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *dict = parsed;
    if (dict[@"error"]) {
      *error = [NSError errorWithDomain:@"dev.idroid.media" code:1 userInfo:@{
        NSLocalizedDescriptionKey: [dict[@"error"] isEqual:@"permission"]
            ? msText(@"请在安卓端 iDroid 设置中启用“照片、媒体与文件同步”",
                     @"Enable Photos, media & files sync in Android iDroid Settings.")
            : [dict[@"error"] description]
      }];
      return nil;
    }
    if (downloadTo) {
      outFd = open(downloadTo.fileSystemRepresentation, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0600);
      if (outFd < 0) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
        return nil;
      }
      NSMutableData *chunk = [NSMutableData dataWithLength:65536];
      for (;;) {
        uint32_t csz = 0;
        if (!mediaTransfer(fd, &csz, 4, NO)) return nil;
        csz = ntohl(csz);
        if (!csz) break;
        if (csz > (4 << 20)) return nil;
        if (csz > chunk.length) chunk.length = csz;
        if (!mediaTransfer(fd, chunk.mutableBytes, csz, NO) ||
            !mediaTransfer(outFd, chunk.mutableBytes, csz, YES)) return nil;
      }
    }
    result = dict;
    return result;
  } @finally {
    close(fd);
    if (outFd >= 0) {
      close(outFd);
      if (!result) unlink(downloadTo.fileSystemRepresentation);
    }
  }
}

static NSDictionary *mediaUploadFile(NSURL *localURL, NSString *filename, NSString *mime,
                                     NSString *target, NSError **error) {
  NSError *__autoreleasing ignored = nil;
  if (!error) error = &ignored;
  int inFd = open(localURL.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
  if (inFd < 0) {
    *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
    return nil;
  }
  int fd = openMediaSocket(error);
  if (fd < 0) {
    close(inFd);
    return nil;
  }
  @try {
    NSDictionary *hdr = @{
      @"op": @"put_file",
      @"name": filename ?: localURL.lastPathComponent ?: @"export.bin",
      @"mime": mime ?: @"application/octet-stream",
      @"target": target ?: @"downloads",
    };
    NSData *req = [NSJSONSerialization dataWithJSONObject:hdr options:0 error:error];
    if (!req) return nil;
    uint32_t sz = htonl((uint32_t)req.length);
    if (!mediaTransfer(fd, &sz, 4, YES) || !mediaTransfer(fd, (void *)req.bytes, req.length, YES)) return nil;
    uint8_t buf[65536];
    for (;;) {
      ssize_t n = read(inFd, buf, sizeof buf);
      if (n < 0 && errno == EINTR) continue;
      if (n < 0) return nil;
      if (n == 0) break;
      uint32_t csz = htonl((uint32_t)n);
      if (!mediaTransfer(fd, &csz, 4, YES) || !mediaTransfer(fd, buf, (size_t)n, YES)) return nil;
    }
    uint32_t zero = 0;
    if (!mediaTransfer(fd, &zero, 4, YES) || !mediaTransfer(fd, &sz, 4, NO)) return nil;
    uint32_t respLen = ntohl(sz);
    if (!respLen || respLen > (1 << 20)) return nil;
    NSMutableData *resp = [NSMutableData dataWithLength:respLen];
    if (!mediaTransfer(fd, resp.mutableBytes, respLen, NO)) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:resp options:0 error:error];
    return [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
  } @finally {
    close(inFd);
    close(fd);
  }
}

@interface MediaSyncController : UITableViewController <UIDocumentPickerDelegate, PHPickerViewControllerDelegate>
@end

@implementation MediaSyncController {
  NSArray<NSDictionary *> *androidMedia;
  NSString *statusText;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = msText(@"照片与文件互联", @"Photos & Sync");
  self.refreshControl = [UIRefreshControl new];
  [self.refreshControl addTarget:self action:@selector(refreshMediaList) forControlEvents:UIControlEventValueChanged];
  [self refreshMediaList];
}

- (void)refreshMediaList {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    NSError *err = nil;
    NSDictionary *res = mediaJsonRequest(@{@"op": @"list_media", @"limit": @100}, nil, &err);
    dispatch_async(dispatch_get_main_queue(), ^{
      [self.refreshControl endRefreshing];
      if (!res) {
        self->androidMedia = @[];
        self->statusText = err.localizedDescription;
      } else {
        self->androidMedia = [res[@"items"] isKindOfClass:NSArray.class] ? res[@"items"] : @[];
        self->statusText = self->androidMedia.count
            ? [NSString stringWithFormat:msText(@"已连接安卓相册（最近 %lu 项）", @"Connected to Android Gallery (%lu recent items)"),
               (unsigned long)self->androidMedia.count]
            : msText(@"安卓相册暂无照片或视频", @"No photos or videos found on Android.");
      }
      [self.tableView reloadData];
    });
  });
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
  return 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
  if (section == 0) return msText(@"双向同步与导出", @"Sync & Export");
  return msText(@"安卓最近照片与视频（点击导入 iOS 相册）", @"Recent Android Photos & Videos (Tap to Import)");
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
  return section == 0 ? statusText : nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
  if (section == 0) return 4;
  return androidMedia.count ? (NSInteger)androidMedia.count : 1;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
  UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"ms"];
  if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"ms"];
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  if (indexPath.section == 0) {
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    switch (indexPath.row) {
      case 0:
        cell.textLabel.text = msText(@"同步安卓新照片到 iOS“照片”", @"Sync New Android Photos to iOS Photos");
        cell.detailTextLabel.text = msText(@"批量导入尚未同步的安卓照片与视频", @"Import unsynced Android gallery items into Camera Roll");
        break;
      case 1:
        cell.textLabel.text = msText(@"同步安卓通讯录到 iOS“通讯录”", @"Sync Android Contacts to iOS Contacts");
        cell.detailTextLabel.text = msText(@"供电话、短信、Safari 与 Siri 使用", @"Makes contacts available to Phone, SMS, Safari & Siri");
        break;
      case 2:
        cell.textLabel.text = msText(@"发送 iOS 照片/视频到安卓相册", @"Send iOS Photo/Video to Android Gallery");
        cell.detailTextLabel.text = @"Pictures/iDroid";
        break;
      case 3:
        cell.textLabel.text = msText(@"发送 iOS 文件到安卓下载目录", @"Send iOS File to Android Downloads");
        cell.detailTextLabel.text = @"Download/iDroid";
        break;
    }
    return cell;
  }

  if (!androidMedia.count) {
    cell.textLabel.text = statusText ?: msText(@"下拉刷新", @"Pull to refresh");
    cell.detailTextLabel.text = msText(@"启用后，安卓照片与音乐也会直接显示在 iOS“文件”应用中",
                                       @"When enabled, Android Photos & Music also appear directly in iOS Files.");
    cell.accessoryType = UITableViewCellAccessoryNone;
    return cell;
  }
  NSDictionary *item = androidMedia[indexPath.row];
  NSSet *imported = [NSSet setWithArray:[NSUserDefaults.standardUserDefaults stringArrayForKey:kImportedMediaKey] ?: @[]];
  BOOL done = [imported containsObject:item[@"id"] ?: @""];
  cell.textLabel.text = [NSString stringWithFormat:@"%@%@", done ? @"✓ " : @"", item[@"name"] ?: @"Media"];
  NSString *album = [item[@"album"] isKindOfClass:NSString.class] ? item[@"album"] : @"";
  long long kb = [item[@"size"] longLongValue] / 1024;
  cell.detailTextLabel.text = album.length
      ? [NSString stringWithFormat:@"%@ · %lld KB", album, kb]
      : [NSString stringWithFormat:@"%lld KB", kb];
  cell.accessoryType = UITableViewCellAccessoryNone;
  return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
  [tableView deselectRowAtIndexPath:indexPath animated:YES];
  if (indexPath.section == 0) {
    switch (indexPath.row) {
      case 0: [self syncBatchPhotos]; break;
      case 1: [self syncContacts]; break;
      case 2: [self pickPhotoForAndroid]; break;
      case 3: [self pickFileForAndroid]; break;
    }
    return;
  }
  if (!androidMedia.count) { [self refreshMediaList]; return; }
  [self importMediaItems:@[androidMedia[indexPath.row]]];
}

- (void)showAlert:(NSString *)title message:(NSString *)msg {
  UIAlertController *a = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
  [a addAction:[UIAlertAction actionWithTitle:msText(@"好", @"OK") style:UIAlertActionStyleDefault handler:nil]];
  [self presentViewController:a animated:YES completion:nil];
}

- (void)syncBatchPhotos {
  if (!androidMedia.count) {
    [self showAlert:msText(@"无可同步项", @"Nothing to sync")
            message:statusText ?: msText(@"请先在安卓端开启照片与媒体同步", @"Enable Photos, media & files sync in Android Settings first.")];
    return;
  }
  NSSet *imported = [NSSet setWithArray:[NSUserDefaults.standardUserDefaults stringArrayForKey:kImportedMediaKey] ?: @[]];
  NSMutableArray *todo = [NSMutableArray new];
  for (NSDictionary *item in androidMedia) {
    NSString *mid = item[@"id"];
    if (mid.length && ![imported containsObject:mid]) [todo addObject:item];
    if (todo.count >= 25) break; // Safe batch size per tap
  }
  if (!todo.count) {
    [self showAlert:msText(@"已是最新", @"Up to date")
            message:msText(@"最近的照片和视频均已导入 iOS“照片”应用。", @"Recent Android photos and videos are already in iOS Photos.")];
    return;
  }
  [self importMediaItems:todo];
}

- (void)importMediaItems:(NSArray<NSDictionary *> *)items {
  [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus status) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (status != PHAuthorizationStatusAuthorized && status != PHAuthorizationStatusLimited) {
        [self showAlert:msText(@"需要照片权限", @"Photos Permission Required")
                message:msText(@"请在 iOS 设置中允许 iDroid 添加照片。", @"Allow iDroid to add photos in iOS Settings.")];
        return;
      }
      UIAlertController *prog = [UIAlertController alertControllerWithTitle:msText(@"正在导入到 iOS“照片”…", @"Importing to iOS Photos…")
          message:[NSString stringWithFormat:@"0 / %lu", (unsigned long)items.count]
          preferredStyle:UIAlertControllerStyleAlert];
      [self presentViewController:prog animated:YES completion:nil];

      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray *doneIds = [[NSUserDefaults.standardUserDefaults stringArrayForKey:kImportedMediaKey] ?: @[] mutableCopy];
        NSUInteger importedCount = 0;
        NSString *lastErr = nil;
        for (NSUInteger idx = 0; idx < items.count; idx++) {
          NSDictionary *item = items[idx];
          NSString *token = item[@"id"];
          NSString *name = [item[@"name"] isKindOfClass:NSString.class] ? item[@"name"] : @"photo.jpg";
          BOOL isVideo = [item[@"kind"] isEqual:@"video"];
          NSURL *tmp = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
              [NSString stringWithFormat:@"import-%@-%@", NSUUID.UUID.UUIDString, name]]];
          NSError *err = nil;
          if (!mediaJsonRequest(@{@"op": @"get_media", @"id": token}, tmp, &err)) {
            lastErr = err.localizedDescription;
            continue;
          }
          BOOL saved = [[PHPhotoLibrary sharedPhotoLibrary] performChangesAndWait:^{
            PHAssetCreationRequest *req = [PHAssetCreationRequest creationRequestForAsset];
            PHAssetResourceType rtype = isVideo ? PHAssetResourceTypeVideo : PHAssetResourceTypePhoto;
            [req addResourceWithType:rtype fileURL:tmp options:nil];
          } error:&err];
          [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
          if (saved) {
            importedCount++;
            if (token.length && ![doneIds containsObject:token]) [doneIds addObject:token];
          } else {
            lastErr = err.localizedDescription;
          }
          dispatch_async(dispatch_get_main_queue(), ^{
            prog.message = [NSString stringWithFormat:@"%lu / %lu", (unsigned long)(idx + 1), (unsigned long)items.count];
          });
        }
        [NSUserDefaults.standardUserDefaults setObject:doneIds forKey:kImportedMediaKey];
        dispatch_async(dispatch_get_main_queue(), ^{
          [prog dismissViewControllerAnimated:YES completion:^{
            [self.tableView reloadData];
            [self showAlert:importedCount ? msText(@"导入完成", @"Import Complete") : msText(@"导入失败", @"Import Failed")
                    message:importedCount
                        ? [NSString stringWithFormat:msText(@"已导入 %lu 项到 iOS“照片”应用。", @"Imported %lu item(s) into iOS Photos."),
                           (unsigned long)importedCount]
                        : (lastErr ?: @"Unknown error")];
          }];
        });
      });
    });
  }];
}

- (void)syncContacts {
  CNContactStore *store = [CNContactStore new];
  [store requestAccessForEntityType:CNEntityTypeContacts completionHandler:^(BOOL granted, NSError *authErr) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!granted) {
        [self showAlert:msText(@"需要通讯录权限", @"Contacts Permission Required")
                message:authErr.localizedDescription ?: msText(@"请在 iOS 设置中允许访问通讯录。", @"Allow Contacts access in iOS Settings.")];
        return;
      }
      UIAlertController *prog = [UIAlertController alertControllerWithTitle:msText(@"正在同步通讯录…", @"Syncing Contacts…")
          message:nil preferredStyle:UIAlertControllerStyleAlert];
      [self presentViewController:prog animated:YES completion:nil];

      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        NSDictionary *res = telephonyRequest(@{@"op": @"contacts_list", @"limit": @400}, &err);
        NSArray *list = [res[@"contacts"] isKindOfClass:NSArray.class] ? res[@"contacts"] : nil;
        if (!list) {
          dispatch_async(dispatch_get_main_queue(), ^{
            [prog dismissViewControllerAnimated:YES completion:^{
              [self showAlert:msText(@"无法读取安卓通讯录", @"Cannot Read Android Contacts")
                      message:[res[@"error"] isEqual:@"permission"]
                          ? msText(@"请在安卓端 iDroid 设置中启用“电话、短信与 SIM 桥接”并允许通讯录权限。",
                                   @"Enable Phone, SMS & SIM bridge and grant Contacts permission in Android iDroid Settings.")
                          : (err.localizedDescription ?: @"Error")];
            }];
          });
          return;
        }

        NSMutableSet *existingPhones = [NSMutableSet new];
        CNContactFetchRequest *fetch = [[CNContactFetchRequest alloc] initWithKeysToFetch:@[CNContactPhoneNumbersKey]];
        [store enumerateContactsWithFetchRequest:fetch error:nil usingBlock:^(CNContact *c, BOOL *stop) {
          for (CNLabeledValue<CNPhoneNumber *> *lv in c.phoneNumbers) {
            NSString *digits = [[lv.value.stringValue componentsSeparatedByCharactersInSet:
                [NSCharacterSet.decimalDigitCharacterSet invertedSet]] componentsJoinedByString:@""];
            if (digits.length) [existingPhones addObject:digits];
          }
        }];

        CNSaveRequest *save = [CNSaveRequest new];
        NSUInteger added = 0;
        for (NSDictionary *row in list) {
          NSArray *phones = [row[@"phones"] isKindOfClass:NSArray.class] ? row[@"phones"] : @[];
          if (!phones.count) continue;
          BOOL dup = NO;
          NSMutableArray *labeledPhones = [NSMutableArray new];
          for (NSString *p in phones) {
            if (![p isKindOfClass:NSString.class] || !p.length) continue;
            NSString *digits = [[p componentsSeparatedByCharactersInSet:
                [NSCharacterSet.decimalDigitCharacterSet invertedSet]] componentsJoinedByString:@""];
            if (digits.length && [existingPhones containsObject:digits]) { dup = YES; break; }
            if (digits.length) [existingPhones addObject:digits];
            [labeledPhones addObject:[CNLabeledValue labeledValueWithLabel:CNLabelPhoneNumberMobile
                                                                     value:[CNPhoneNumber phoneNumberWithStringValue:p]]];
          }
          if (dup || !labeledPhones.count) continue;
          CNMutableContact *mc = [CNMutableContact new];
          NSString *full = [row[@"name"] isKindOfClass:NSString.class] ? row[@"name"] : @"";
          NSArray *parts = [full componentsSeparatedByString:@" "];
          mc.givenName = parts.firstObject ?: full;
          if (parts.count > 1) {
            mc.familyName = [[parts subarrayWithRange:NSMakeRange(1, parts.count - 1)] componentsJoinedByString:@" "];
          }
          mc.phoneNumbers = labeledPhones;
          NSArray *emails = [row[@"emails"] isKindOfClass:NSArray.class] ? row[@"emails"] : @[];
          NSMutableArray *labeledEmails = [NSMutableArray new];
          for (NSString *em in emails) {
            if ([em isKindOfClass:NSString.class] && em.length) {
              [labeledEmails addObject:[CNLabeledValue labeledValueWithLabel:CNLabelHome value:em]];
            }
          }
          if (labeledEmails.count) mc.emailAddresses = labeledEmails;
          [save addContact:mc toContainerWithIdentifier:nil];
          added++;
        }
        BOOL ok = added == 0 || [store executeSaveRequest:save error:&err];
        dispatch_async(dispatch_get_main_queue(), ^{
          [prog dismissViewControllerAnimated:YES completion:^{
            [self showAlert:ok ? msText(@"通讯录同步完成", @"Contacts Synced") : msText(@"同步失败", @"Sync Failed")
                    message:ok
                        ? [NSString stringWithFormat:msText(@"已新增 %lu 位联系人到 iOS 通讯录。", @"Added %lu new contact(s) to iOS Contacts."),
                           (unsigned long)added]
                        : err.localizedDescription];
          }];
        });
      });
    });
  }];
}

- (void)pickPhotoForAndroid {
  PHPickerConfiguration *cfg = [PHPickerConfiguration new];
  cfg.selectionLimit = 1;
  cfg.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[PHPickerFilter.imagesFilter, PHPickerFilter.videosFilter]];
  PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:cfg];
  picker.delegate = self;
  [self presentViewController:picker animated:YES completion:nil];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
  [picker dismissViewControllerAnimated:YES completion:nil];
  NSItemProvider *prov = results.firstObject.itemProvider;
  if (!prov) return;
  NSString *typeId = [prov hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]
      ? UTTypeMovie.identifier : UTTypeImage.identifier;
  [prov loadFileRepresentationForTypeIdentifier:typeId completionHandler:^(NSURL *url, NSError *error) {
    if (!url) return;
    NSString *name = url.lastPathComponent ?: @"photo.jpg";
    NSURL *tmp = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"exp-%@-%@", NSUUID.UUID.UUIDString, name]]];
    [NSFileManager.defaultManager copyItemAtURL:url toURL:tmp error:nil];
    UTType *ut = [UTType typeWithFilenameExtension:name.pathExtension];
    NSString *mime = ut.preferredMIMEType ?: ([typeId isEqual:UTTypeMovie.identifier] ? @"video/mp4" : @"image/jpeg");
    NSError *upErr = nil;
    NSDictionary *res = mediaUploadFile(tmp, name, mime, @"pictures", &upErr);
    [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
      BOOL ok = res && [res[@"ok"] boolValue];
      [self showAlert:ok ? msText(@"已发送到安卓相册", @"Saved to Android Gallery") : msText(@"发送失败", @"Export Failed")
              message:ok ? (res[@"location"] ?: @"Pictures/iDroid") : (upErr.localizedDescription ?: @"Error")];
    });
  }];
}

- (void)pickFileForAndroid {
  UIDocumentPickerViewController *doc = [[UIDocumentPickerViewController alloc]
      initForOpeningContentTypes:@[UTTypeItem] asCopy:YES];
  doc.delegate = self;
  [self presentViewController:doc animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
  NSURL *u = urls.firstObject;
  if (!u) return;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    BOOL scoped = [u startAccessingSecurityScopedResource];
    UTType *ut = [UTType typeWithFilenameExtension:u.pathExtension];
    NSString *mime = ut.preferredMIMEType ?: @"application/octet-stream";
    NSError *err = nil;
    NSDictionary *res = mediaUploadFile(u, u.lastPathComponent, mime, @"downloads", &err);
    if (scoped) [u stopAccessingSecurityScopedResource];
    dispatch_async(dispatch_get_main_queue(), ^{
      BOOL ok = res && [res[@"ok"] boolValue];
      [self showAlert:ok ? msText(@"已保存到安卓下载目录", @"Saved to Android Downloads") : msText(@"发送失败", @"Export Failed")
              message:ok ? (res[@"location"] ?: @"Download/iDroid") : (err.localizedDescription ?: @"Error")];
    });
  });
}
@end

UIViewController *createMediaSyncController(void) { return [MediaSyncController new]; }
