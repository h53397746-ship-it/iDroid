// SPDX-License-Identifier: GPL-3.0-or-later
// Fallback CoreAudio AudioServerPlugIn ABI declarations for iOS SDKs prior to
// iOS 27 (Xcode 26 ships AudioServerPlugIn.h only in MacOSX SDK).
#ifndef IDROID_AUDIO_SERVER_PLUGIN_COMPAT_H_
#define IDROID_AUDIO_SERVER_PLUGIN_COMPAT_H_

#include <CoreAudioTypes/CoreAudioTypes.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <CoreFoundation/CoreFoundation.h>
#include <sys/types.h>

typedef UInt32 AudioObjectID;
typedef UInt32 AudioClassID;
typedef UInt32 AudioObjectPropertySelector;
typedef UInt32 AudioObjectPropertyScope;
typedef UInt32 AudioObjectPropertyElement;

typedef struct AudioStreamRangedDescription {
  AudioStreamBasicDescription mFormat;
  AudioValueRange mSampleRateRange;
} AudioStreamRangedDescription;

typedef struct AudioObjectPropertyAddress {
  AudioObjectPropertySelector mSelector;
  AudioObjectPropertyScope mScope;
  AudioObjectPropertyElement mElement;
} AudioObjectPropertyAddress;

typedef struct AudioServerPlugInClientInfo {
  UInt32 mClientID;
  pid_t mProcessID;
  Boolean mIsNativeEndian;
  CFStringRef mBundleID;
} AudioServerPlugInClientInfo;

typedef struct AudioServerPlugInIOCycleInfo {
  UInt64 mIOCycleCounter;
  UInt32 mNominalIOBufferFrameSize;
  AudioTimeStamp mCurrentTime;
  AudioTimeStamp mInputTime;
  AudioTimeStamp mOutputTime;
  Float64 mMainHostTicksPerFrame;
} AudioServerPlugInIOCycleInfo;

typedef struct AudioServerPlugInHostInterface AudioServerPlugInHostInterface;
typedef const AudioServerPlugInHostInterface* AudioServerPlugInHostRef;

struct AudioServerPlugInHostInterface {
  OSStatus (*PropertiesChanged)(AudioServerPlugInHostRef inHost, AudioObjectID inObjectID,
                                UInt32 inNumberAddresses, const AudioObjectPropertyAddress* inAddresses);
  OSStatus (*CopyFromStorage)(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef* outData);
  OSStatus (*WriteToStorage)(AudioServerPlugInHostRef inHost, CFStringRef inKey, CFPropertyListRef inData);
  OSStatus (*DeleteFromStorage)(AudioServerPlugInHostRef inHost, CFStringRef inKey);
  OSStatus (*RequestDeviceConfigurationChange)(AudioServerPlugInHostRef inHost, AudioObjectID inDeviceObjectID,
                                               UInt64 inChangeAction, void* inChangeInfo);
};

typedef struct AudioServerPlugInDriverInterface AudioServerPlugInDriverInterface;
typedef AudioServerPlugInDriverInterface** AudioServerPlugInDriverRef;

struct AudioServerPlugInDriverInterface {
  void* _reserved;
  HRESULT (*QueryInterface)(void* inDriver, REFIID inUUID, LPVOID* outInterface);
  ULONG (*AddRef)(void* inDriver);
  ULONG (*Release)(void* inDriver);
  OSStatus (*Initialize)(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
  OSStatus (*CreateDevice)(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                           const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
  OSStatus (*DestroyDevice)(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
  OSStatus (*AddDeviceClient)(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                              const AudioServerPlugInClientInfo* inClientInfo);
  OSStatus (*RemoveDeviceClient)(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                 const AudioServerPlugInClientInfo* inClientInfo);
  OSStatus (*PerformDeviceConfigurationChange)(AudioServerPlugInDriverRef inDriver,
                                               AudioObjectID inDeviceObjectID, UInt64 inChangeAction,
                                               void* inChangeInfo);
  OSStatus (*AbortDeviceConfigurationChange)(AudioServerPlugInDriverRef inDriver,
                                             AudioObjectID inDeviceObjectID, UInt64 inChangeAction,
                                             void* inChangeInfo);
  Boolean (*HasProperty)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                         pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
  OSStatus (*IsPropertySettable)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                 pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                                 Boolean* outIsSettable);
  OSStatus (*GetPropertyDataSize)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                  pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                                  UInt32 inQualifierDataSize, const void* inQualifierData,
                                  UInt32* outDataSize);
  OSStatus (*GetPropertyData)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                              pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                              UInt32 inQualifierDataSize, const void* inQualifierData,
                              UInt32 inDataSize, UInt32* outDataSize, void* outData);
  OSStatus (*SetPropertyData)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                              pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress,
                              UInt32 inQualifierDataSize, const void* inQualifierData,
                              UInt32 inDataSize, const void* inData);
  OSStatus (*StartIO)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, UInt32 inClientID);
  OSStatus (*StopIO)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, UInt32 inClientID);
  OSStatus (*GetZeroTimeStamp)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                               UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime,
                               UInt64* outSeed);
  OSStatus (*WillDoIOOperation)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo,
                                Boolean* outWillDoInPlace);
  OSStatus (*BeginIOOperation)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                               UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                               const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
  OSStatus (*DoIOOperation)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                            AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID,
                            UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
                            void* ioMainBuffer, void* ioSecondaryBuffer);
  OSStatus (*EndIOOperation)(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                             UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                             const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
};

#define kAudioServerPlugInTypeUUID \
  CFUUIDGetConstantUUIDWithBytes(NULL, 0x44, 0x3A, 0xBA, 0xB8, 0xE7, 0xB3, 0x49, 0x1A, \
                                 0xB9, 0x85, 0xBE, 0xB9, 0x18, 0x70, 0x30, 0xDB)
#define kAudioServerPlugInDriverInterfaceUUID \
  CFUUIDGetConstantUUIDWithBytes(NULL, 0xEE, 0xA5, 0x77, 0x3D, 0xCC, 0x43, 0x49, 0xF1, \
                                 0x8E, 0x00, 0x8F, 0x96, 0xE7, 0xD2, 0x3B, 0x17)

enum {
  kAudioHardwareNoError = 0,
  kAudioHardwareUnknownPropertyError = 'who?',
  kAudioHardwareBadPropertySizeError = '!siz',
  kAudioHardwareIllegalOperationError = 'nope',
  kAudioHardwareBadObjectError = '!obj',
  kAudioHardwareUnsupportedOperationError = 'unop',
  kAudioDeviceUnsupportedFormatError = '!dat',

  kAudioObjectClassID = 'aobj',
  kAudioPlugInClassID = 'aplg',
  kAudioDeviceClassID = 'adev',
  kAudioStreamClassID = 'astr',
  kAudioLevelControlClassID = 'levl',
  kAudioVolumeControlClassID = 'vlme',
  kAudioBooleanControlClassID = 'togl',
  kAudioMuteControlClassID = 'mute',
  kAudioSelectorControlClassID = 'slct',
  kAudioDataSourceControlClassID = 'dsrc',

  kAudioObjectUnknown = 0,
  kAudioObjectPlugInObject = 1,
  kAudioObjectPropertyScopeGlobal = 'glob',
  kAudioObjectPropertyScopeInput = 'inpt',
  kAudioObjectPropertyScopeOutput = 'outp',
  kAudioObjectPropertyElementMain = 0,

  kAudioObjectPropertyBaseClass = 'bcls',
  kAudioObjectPropertyClass = 'clas',
  kAudioObjectPropertyOwner = 'stdv',
  kAudioObjectPropertyName = 'lnam',
  kAudioObjectPropertyManufacturer = 'lmak',
  kAudioObjectPropertyOwnedObjects = 'ownd',
  kAudioObjectPropertyControlList = 'ctrl',

  kAudioPlugInPropertyDeviceList = 'dev#',
  kAudioPlugInPropertyTranslateUIDToDevice = 'uidd',
  kAudioPlugInPropertyBoxList = 'box#',
  kAudioPlugInPropertyTranslateUIDToBox = 'uidb',
  kAudioPlugInPropertyResourceBundle = 'rsrc',

  kAudioControlPropertyScope = 'cscp',
  kAudioControlPropertyElement = 'celm',

  kAudioLevelControlPropertyScalarValue = 'lcsv',
  kAudioLevelControlPropertyDecibelValue = 'lcdv',
  kAudioLevelControlPropertyDecibelRange = 'lcdr',
  kAudioLevelControlPropertyConvertScalarToDecibels = 'lcsd',
  kAudioLevelControlPropertyConvertDecibelsToScalar = 'lcds',

  kAudioBooleanControlPropertyValue = 'bcvl',

  kAudioSelectorControlPropertyCurrentItem = 'scci',
  kAudioSelectorControlPropertyAvailableItems = 'scai',
  kAudioSelectorControlPropertyItemName = 'scin',
  kAudioSelectorControlPropertyItemKind = 'clkk',

  kAudioDevicePropertyDeviceUID = 'uid ',
  kAudioDevicePropertyModelUID = 'muid',
  kAudioDevicePropertyTransportType = 'tran',
  kAudioDeviceTransportTypeBuiltIn = 'bltn',
  kAudioDevicePropertyRelatedDevices = 'akin',
  kAudioDevicePropertyClockDomain = 'clkd',
  kAudioDevicePropertyClockIsStable = 'cstb',
  kAudioDevicePropertyDeviceIsAlive = 'livn',
  kAudioDevicePropertyDeviceIsRunning = 'goin',
  kAudioDevicePropertyDeviceCanBeDefaultDevice = 'dflt',
  kAudioDevicePropertyDeviceCanBeDefaultSystemDevice = 'sflt',
  kAudioDevicePropertyLatency = 'ltnc',
  kAudioDevicePropertySafetyOffset = 'saft',
  kAudioDevicePropertyBufferFrameSize = 'fsiz',
  kAudioDevicePropertyBufferFrameSizeRange = 'fsz#',
  kAudioDevicePropertyStreams = 'stm#',
  kAudioDevicePropertyNominalSampleRate = 'nsrt',
  kAudioDevicePropertyAvailableNominalSampleRates = 'nsr#',
  kAudioDevicePropertyIsHidden = 'hidn',
  kAudioDevicePropertyZeroTimeStampPeriod = 'ring',
  kAudioDevicePropertyPreferredChannelsForStereo = 'dch2',
  kAudioDevicePropertyPreferredChannelLayout = 'srnd',

  kAudioStreamPropertyIsActive = 'sact',
  kAudioStreamPropertyDirection = 'sdir',
  kAudioStreamPropertyTerminalType = 'term',
  kAudioStreamTerminalTypeUnknown = 0,
  kAudioStreamTerminalTypeSpeaker = 'spkr',
  kAudioStreamTerminalTypeMicrophone = 'micr',
  kAudioStreamPropertyStartingChannel = 'schn',
  kAudioStreamPropertyLatency = kAudioDevicePropertyLatency,
  kAudioStreamPropertyVirtualFormat = 'sfmt',
  kAudioStreamPropertyAvailableVirtualFormats = 'sfma',
  kAudioStreamPropertyPhysicalFormat = 'pft ',
  kAudioStreamPropertyAvailablePhysicalFormats = 'pfta',

  kAudioServerPlugInIOOperationReadInput = 'read',
  kAudioServerPlugInIOOperationWriteMix = 'rite',
};

#endif
