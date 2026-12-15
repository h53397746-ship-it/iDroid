// SPDX-License-Identifier: GPL-3.0-or-later
// Injected at exec into Preferences.app and Install.app (kernel/proc.cpp).
// Reports the configured device marketing name ("iPhone 18 Pro"), updated
// model numbers, active 256 GB capacity, and per-install random serial number
// from ikernel's IOKit/sysctl identity without altering low-level board IDs.
#import <UIKit/UIKit.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>

static NSString *readSerialNumberFromIOKit(void) {
  void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
  if (!iokit) return nil;
  typedef uint32_t (*EntryFromPathFn)(uint32_t, const char *);
  typedef CFTypeRef (*CopyPropFn)(uint32_t, CFStringRef, CFAllocatorRef, uint32_t);
  typedef int (*ObjReleaseFn)(uint32_t);
  EntryFromPathFn entryFromPath = (EntryFromPathFn)dlsym(iokit, "IORegistryEntryFromPath");
  CopyPropFn copyProp = (CopyPropFn)dlsym(iokit, "IORegistryEntryCreateCFProperty");
  ObjReleaseFn releaseObj = (ObjReleaseFn)dlsym(iokit, "IOObjectRelease");
  if (!entryFromPath || !copyProp || !releaseObj) return nil;

  uint32_t dt = entryFromPath(0, "IODeviceTree:/");
  if (!dt) return nil;
  CFTypeRef val = copyProp(dt, CFSTR("serial-number"), kCFAllocatorDefault, 0);
  releaseObj(dt);
  if (!val) return nil;

  NSString *out = nil;
  if (CFGetTypeID(val) == CFDataGetTypeID()) {
    NSData *d = (__bridge NSData *)val;
    out = [[NSString alloc] initWithBytes:d.bytes length:strnlen((const char *)d.bytes, d.length)
                                 encoding:NSUTF8StringEncoding];
  } else if (CFGetTypeID(val) == CFStringGetTypeID()) {
    out = [(__bridge NSString *)val copy];
  }
  CFRelease(val);
  return out;
}

static NSString *(*gOrigDeviceName)(id, SEL) = NULL;
static NSString *hooked_deviceName(id self, SEL _cmd) {
  (void)self;
  (void)_cmd;
  return @"iPhone 18 Pro";
}

static NSString *(*gOrigLocalizedModel)(id, SEL) = NULL;
static NSString *hooked_localizedModel(id self, SEL _cmd) {
  (void)self;
  (void)_cmd;
  return @"iPhone 18 Pro";
}

static NSString *rewriteAboutText(NSString *s) {
  if (![s isKindOfClass:NSString.class] || !s.length) return s;
  if ([s isEqualToString:@"iPhone 14"]) return @"iPhone 18 Pro";
  if ([s isEqualToString:@"iPhone14,7"]) return @"iPhone 18 Pro";
  if ([s isEqualToString:@"MPUX3CH/A"] || [s isEqualToString:@"MPUX3LL/A"]) return @"MYW13LL/A";
  if ([s isEqualToString:@"A2649"]) return @"A3520";
  if ([s isEqualToString:@"iPhone"]) return @"iPhone 18 Pro";
  return s;
}

static void (*gOrigLabelSetText)(id, SEL, NSString *) = NULL;
static void hooked_labelSetText(id self, SEL _cmd, NSString *text) {
  if (gOrigLabelSetText) gOrigLabelSetText(self, _cmd, rewriteAboutText(text));
}

static void (*gOrigSetContentConfig)(id, SEL, id) = NULL;
static void hooked_setContentConfig(id self, SEL _cmd, id config) {
  if (@available(iOS 14.0, *)) {
    if ([config isKindOfClass:UIListContentConfiguration.class]) {
      UIListContentConfiguration *lc = [(UIListContentConfiguration *)config copy];
      NSString *sec = rewriteAboutText(lc.secondaryText);
      if (sec && ![sec isEqualToString:lc.secondaryText]) lc.secondaryText = sec;
      NSString *prim = lc.text;
      if ([prim isEqualToString:@"iPhone 14"] || [prim isEqualToString:@"iPhone14,7"]) {
        lc.text = @"iPhone 18 Pro";
      }
      if (gOrigSetContentConfig) {
        gOrigSetContentConfig(self, _cmd, lc);
        return;
      }
    }
  }
  if (gOrigSetContentConfig) gOrigSetContentConfig(self, _cmd, config);
}

__attribute__((constructor)) static void installDeviceInfoShim(void) {
  const char *prog = getprogname();
  if (!prog) return;
  const BOOL isPrefs = strcmp(prog, "Preferences") == 0;
  const BOOL isInstall = strcmp(prog, "Install") == 0;
  if (!isPrefs && !isInstall) return;

  // Report "iPhone 18 Pro" through standard UIKit device identity getters.
  Method mName = class_getInstanceMethod(UIDevice.class, @selector(name));
  if (mName) {
    gOrigDeviceName = (NSString *(*)(id, SEL))method_getImplementation(mName);
    method_setImplementation(mName, (IMP)hooked_deviceName);
  }
  Method mLoc = class_getInstanceMethod(UIDevice.class, @selector(localizedModel));
  if (mLoc) {
    gOrigLocalizedModel = (NSString *(*)(id, SEL))method_getImplementation(mLoc);
    method_setImplementation(mLoc, (IMP)hooked_localizedModel);
  }

  if (isPrefs) {
    Method mLabel = class_getInstanceMethod(UILabel.class, @selector(setText:));
    if (mLabel) {
      gOrigLabelSetText = (void (*)(id, SEL, NSString *))method_getImplementation(mLabel);
      method_setImplementation(mLabel, (IMP)hooked_labelSetText);
    }
    if (@available(iOS 14.0, *)) {
      Method mCfg = class_getInstanceMethod(UITableViewCell.class, @selector(setContentConfiguration:));
      if (mCfg) {
        gOrigSetContentConfig = (void (*)(id, SEL, id))method_getImplementation(mCfg);
        method_setImplementation(mCfg, (IMP)hooked_setContentConfig);
      }
    }
  }

  // Expose live verified serial/storage info to Install.app's Device Info card via env.
  NSString *serial = readSerialNumberFromIOKit();
  if (serial.length) setenv("IDROID_SERIAL", serial.UTF8String, 1);
  struct statfs sfs;
  if (statfs("/private/var", &sfs) == 0) {
    unsigned long long gb = ((unsigned long long)sfs.f_blocks * (unsigned long long)sfs.f_bsize) / 1000000000ULL;
    if (gb > 0) {
      char buf[32];
      snprintf(buf, sizeof buf, "%llu GB", gb);
      setenv("IDROID_CAPACITY", buf, 1);
    }
  }
}
