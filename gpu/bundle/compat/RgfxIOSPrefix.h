// SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later

// The prefix of every ObjC++ file of reims-vgpu's guest bundle where it is built for iOS, in
// place of its src/RgfxSdkCompat.h (which declares macOS 27 names for older macOS SDKs).
//
// The bundle is written against the macOS SDK. The iOS SDK declares the same Metal and IOKit
// interfaces and marks the Mac-only members unavailable (managed storage, the 24-bit depth
// formats, the render-target barrier, didModifyRange:, IOConnectAddClient), which makes a use
// of one an error. The bundle's uses stay as they are: they are the paths a Mac application
// takes, and iOS's Metal never hands the device those values. So the two frameworks' headers
// are read here once with the unavailability marks lifted, and nowhere else.
#ifndef IDROID_RGFX_IOS_PREFIX_H_
#define IDROID_RGFX_IOS_PREFIX_H_

#include <Availability.h>
#include <TargetConditionals.h>
#include <os/availability.h>

#pragma push_macro("API_UNAVAILABLE")
#pragma push_macro("__API_UNAVAILABLE")
#undef API_UNAVAILABLE
#undef __API_UNAVAILABLE
#define API_UNAVAILABLE(...)
#define __API_UNAVAILABLE(...)
#import <Metal/Metal.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOReturn.h>
#pragma pop_macro("__API_UNAVAILABLE")
#pragma pop_macro("API_UNAVAILABLE")

#if !TARGET_OS_OSX
// A Mac's GPU location, which the iOS SDK leaves out altogether (MTLDevice.h on macOS).
typedef NS_ENUM(NSUInteger, MTLDeviceLocation) {
	MTLDeviceLocationBuiltIn = 0,
	MTLDeviceLocationSlot = 1,
	MTLDeviceLocationExternal = 2,
	MTLDeviceLocationUnspecified = NSUIntegerMax,
};
#endif

// Metal 27 API names used in reims-vgpu's guest bundle when built against an iOS/macOS 26 SDK.
#if (defined(__IPHONE_OS_VERSION_MAX_ALLOWED) && __IPHONE_OS_VERSION_MAX_ALLOWED < 270000) || \
    (defined(__MAC_OS_X_VERSION_MAX_ALLOWED) && __MAC_OS_X_VERSION_MAX_ALLOWED < 270000)
typedef NSInteger MTLTensorPlaneType;
typedef NSInteger MTLForwardProgressUsage;
@class MTLTensorBufferAttachments;

@interface MTLComputePipelineDescriptor (RgfxSdkCompat)
@property(nonatomic) MTLForwardProgressUsage forwardProgressUsage;
@end

@interface MTLTextureViewDescriptor (RgfxSdkCompat)
@property(nonatomic) float minLOD;
@end
#endif

#endif
