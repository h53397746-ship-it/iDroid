// SPDX-License-Identifier: GPL-3.0-or-later
// Injected at exec into MobilePhone.app/MobilePhone and MobileSMS.app/MobileSMS
// (kernel/proc.cpp). Replaces their baseband/imagent-dependent app & scene
// delegates with iDroid's Android-bridged Phone (Recents, Contacts, Keypad,
// Active Call controls) and threaded SMS Messages UI, including tel:/sms: URLs.
#import <UIKit/UIKit.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdlib.h>
#include <string.h>

extern UIViewController *createStandalonePhoneRootController(void);
extern UIViewController *createStandaloneMessagesRootController(void);
extern BOOL handleIncomingTelephonyURL(UIViewController *root, NSURL *url);

static BOOL gIsMobilePhone = NO;
static UIWindow *gTelephonyWindow = nil;

static UIViewController *makeRootController(void) {
  return gIsMobilePhone ? createStandalonePhoneRootController()
                        : createStandaloneMessagesRootController();
}

static void attachWindowToScene(UIWindowScene *windowScene, NSSet<UIOpenURLContext *> *urlContexts) {
  if (![windowScene isKindOfClass:UIWindowScene.class]) return;
  if (!gTelephonyWindow || gTelephonyWindow.windowScene != windowScene) {
    for (UIWindow *existing in windowScene.windows) existing.hidden = YES;
    gTelephonyWindow = [[UIWindow alloc] initWithWindowScene:windowScene];
    gTelephonyWindow.windowLevel = UIWindowLevelNormal + 1;
    gTelephonyWindow.rootViewController = makeRootController();
  }
  [gTelephonyWindow makeKeyAndVisible];
  for (UIOpenURLContext *ctx in urlContexts) {
    if (ctx.URL) handleIncomingTelephonyURL(gTelephonyWindow.rootViewController, ctx.URL);
  }
}

@interface IDroidTelephonySceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic,strong) UIWindow *window;
@end

@implementation IDroidTelephonySceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)connectionOptions {
  if ([scene isKindOfClass:UIWindowScene.class]) {
    attachWindowToScene((UIWindowScene *)scene, connectionOptions.URLContexts);
    self.window = gTelephonyWindow;
  }
}
- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)URLContexts {
  if ([scene isKindOfClass:UIWindowScene.class]) {
    attachWindowToScene((UIWindowScene *)scene, URLContexts);
  }
}
@end

@interface IDroidTelephonyAppDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic,strong) UIWindow *window;
@end

@implementation IDroidTelephonyAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
  if (!UIApplication.sharedApplication.supportsMultipleScenes &&
      UIApplication.sharedApplication.connectedScenes.count == 0) {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = makeRootController();
    [self.window makeKeyAndVisible];
    gTelephonyWindow = self.window;
    NSURL *launchURL = launchOptions[UIApplicationLaunchOptionsURLKey];
    if ([launchURL isKindOfClass:NSURL.class]) {
      handleIncomingTelephonyURL(self.window.rootViewController, launchURL);
    }
  }
  return YES;
}

- (UISceneConfiguration *)application:(UIApplication *)application
configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession
                              options:(UISceneConnectionOptions *)options {
  UISceneConfiguration *cfg = [[UISceneConfiguration alloc] initWithName:@"Default"
                                                             sessionRole:connectingSceneSession.role];
  cfg.delegateClass = IDroidTelephonySceneDelegate.class;
  return cfg;
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url
            options:(NSDictionary<UIApplicationOpenURLOptionsKey,id> *)options {
  if (gTelephonyWindow.rootViewController) {
    return handleIncomingTelephonyURL(gTelephonyWindow.rootViewController, url);
  }
  return NO;
}
@end

static IDroidTelephonyAppDelegate *sharedShimDelegate(void) {
  static IDroidTelephonyAppDelegate *inst = nil;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ inst = [IDroidTelephonyAppDelegate new]; });
  return inst;
}

static void (*gOrigSetDelegate)(id, SEL, id) = NULL;
static void hooked_setDelegate(id self, SEL _cmd, id delegate) {
  (void)delegate;
  if (gOrigSetDelegate) gOrigSetDelegate(self, _cmd, sharedShimDelegate());
}

static void hooked_sceneWillConnect(id self, SEL _cmd, UIScene *scene,
                                    UISceneSession *session, UISceneConnectionOptions *opts) {
  (void)self; (void)_cmd; (void)session;
  if ([scene isKindOfClass:UIWindowScene.class]) {
    attachWindowToScene((UIWindowScene *)scene, opts.URLContexts);
  }
}

static void hooked_sceneOpenURLs(id self, SEL _cmd, UIScene *scene, NSSet<UIOpenURLContext *> *ctxs) {
  (void)self; (void)_cmd;
  if ([scene isKindOfClass:UIWindowScene.class]) {
    attachWindowToScene((UIWindowScene *)scene, ctxs);
  }
}

static void patchManifestSceneDelegates(void) {
  NSDictionary *manifest = NSBundle.mainBundle.infoDictionary[@"UIApplicationSceneManifest"];
  if (![manifest isKindOfClass:NSDictionary.class]) return;
  NSDictionary *configs = manifest[@"UISceneConfigurations"];
  if (![configs isKindOfClass:NSDictionary.class]) return;
  for (id role in configs) {
    NSArray *items = configs[role];
    if (![items isKindOfClass:NSArray.class]) continue;
    for (NSDictionary *entry in items) {
      if (![entry isKindOfClass:NSDictionary.class]) continue;
      NSString *clsName = entry[@"UISceneDelegateClassName"];
      if (![clsName isKindOfClass:NSString.class] || !clsName.length) continue;
      Class cls = objc_lookUpClass(clsName.UTF8String);
      if (!cls || cls == IDroidTelephonySceneDelegate.class) continue;
      SEL sConnect = @selector(scene:willConnectToSession:options:);
      Method mConnect = class_getInstanceMethod(cls, sConnect);
      if (mConnect) method_setImplementation(mConnect, (IMP)hooked_sceneWillConnect);
      else class_addMethod(cls, sConnect, (IMP)hooked_sceneWillConnect, "v@:@@@");

      SEL sOpen = @selector(scene:openURLContexts:);
      Method mOpen = class_getInstanceMethod(cls, sOpen);
      if (mOpen) method_setImplementation(mOpen, (IMP)hooked_sceneOpenURLs);
      else class_addMethod(cls, sOpen, (IMP)hooked_sceneOpenURLs, "v@:@@");
    }
  }
}

__attribute__((constructor)) static void installTelephonyShim(void) {
  const char *prog = getprogname();
  if (!prog) return;
  if (!strcmp(prog, "MobilePhone")) gIsMobilePhone = YES;
  else if (!strcmp(prog, "MobileSMS")) gIsMobilePhone = NO;
  else return;

  // Replace UIApplication's delegate assignment so PhoneApplication / SMSApplication
  // never block or crash waiting for CommCenter, callservicesd, or imagent.
  Method setDel = class_getInstanceMethod(UIApplication.class, @selector(setDelegate:));
  if (setDel) {
    gOrigSetDelegate = (void (*)(id, SEL, id))method_getImplementation(setDel);
    method_setImplementation(setDel, (IMP)hooked_setDelegate);
  }

  // If MobilePhone / MobileSMS defines a custom UIApplication principal class
  // (e.g. PhoneApplication / SMSApplication), replace its launch/openURL hooks too.
  NSString *principal = NSBundle.mainBundle.infoDictionary[@"NSPrincipalClass"];
  if ([principal isKindOfClass:NSString.class] && principal.length) {
    Class pCls = objc_lookUpClass(principal.UTF8String);
    if (pCls && pCls != UIApplication.class) {
      // Redirect UIApplicationMain's principal class lookup by overriding applicationOpenURL: if present.
      SEL legacyOpen = sel_registerName("applicationOpenURL:");
      Method mLegacy = class_getInstanceMethod(pCls, legacyOpen);
      if (mLegacy) {
        IMP imp = imp_implementationWithBlock(^(id _self, NSURL *url) {
          (void)_self;
          if ([url isKindOfClass:NSURL.class] && gTelephonyWindow.rootViewController) {
            handleIncomingTelephonyURL(gTelephonyWindow.rootViewController, url);
          }
        });
        method_setImplementation(mLegacy, imp);
      }
    }
  }

  patchManifestSceneDelegates();

  [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification
                                                  object:nil queue:NSOperationQueue.mainQueue
                                              usingBlock:^(NSNotification *note) {
    if ([note.object isKindOfClass:UIWindowScene.class]) {
      attachWindowToScene((UIWindowScene *)note.object, nil);
    }
  }];
}
