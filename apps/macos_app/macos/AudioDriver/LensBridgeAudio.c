// LensBridgeAudio.c
// Minimal, zero-drift macOS CoreAudio AudioServerPlugIn virtual microphone linked to
// CMIOExtension via DeviceLinkedCoreAudioDeviceUID = "LensBridgeAudio_UID".
// Opens POSIX shared memory "/lensbridge_audio_v1" (mode 0644) strictly O_RDONLY.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define LENSBRIDGE_SHM_NAME "/lensbridge_audio_v1"
#define LENSBRIDGE_SHM_MAGIC 0x4C424131u
#define LENSBRIDGE_SHM_RING_SAMPLES 16384u
#define LENSBRIDGE_SAMPLE_RATE 48000.0
#define LENSBRIDGE_CHANNELS 1u
#define LENSBRIDGE_ZERO_PERIOD_FRAMES 1920u

enum {
  kObjectID_PlugIn = kAudioObjectPlugInObject,
  kObjectID_Device = 2,
  kObjectID_Stream_Input = 3,
};

typedef struct LensBridgeAudioShmRegion {
  _Atomic uint32_t magic;
  _Atomic uint32_t version;
  _Atomic uint32_t sample_rate;
  _Atomic uint32_t channels;
  _Atomic uint32_t capacity_frames;
  _Atomic uint32_t stream_active;
  _Atomic uint64_t write_frames_total;
  _Atomic uint64_t host_time_ns;
  float samples[LENSBRIDGE_SHM_RING_SAMPLES];
} LensBridgeAudioShmRegion;

static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static UInt32 gRefCount = 0;
static AudioServerPlugInHostRef gHost = NULL;
static bool gIoRunning = false;
static uint64_t gAnchorHostTicks = 0;
static uint64_t gNumberTimeStamps = 0;
static double gHostTicksPerFrame = 0.0;
static const LensBridgeAudioShmRegion* gMappedShm = NULL;
static uint64_t gReadFrameCursor = 0;

static void TryAttachReadOnlyShm(void) {
  if (gMappedShm != NULL) {
    return;
  }
  int fd = shm_open(LENSBRIDGE_SHM_NAME, O_RDONLY);
  if (fd < 0) {
    return;
  }
  void* ptr = mmap(NULL, sizeof(LensBridgeAudioShmRegion), PROT_READ, MAP_SHARED, fd, 0);
  close(fd);
  if (ptr != MAP_FAILED) {
    gMappedShm = (const LensBridgeAudioShmRegion*)ptr;
  }
}

static HRESULT LB_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
  if (outInterface == NULL) {
    return kAudioHardwareIllegalOperationError;
  }
  CFUUIDRef req = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
  CFUUIDRef iunknown = IUnknownUUID;
  CFUUIDRef pluginUuid = kAudioServerPlugInDriverInterfaceUUID;
  bool match = CFEqual(req, iunknown) || CFEqual(req, pluginUuid);
  CFRelease(req);
  if (!match) {
    *outInterface = NULL;
    return E_NOINTERFACE;
  }
  __sync_add_and_fetch(&gRefCount, 1);
  *outInterface = inDriver;
  return S_OK;
}

static ULONG LB_AddRef(void* inDriver) {
  (void)inDriver;
  return __sync_add_and_fetch(&gRefCount, 1);
}

static ULONG LB_Release(void* inDriver) {
  (void)inDriver;
  UInt32 r = __sync_sub_and_fetch(&gRefCount, 1);
  return r;
}

static OSStatus LB_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
  (void)inDriver;
  pthread_mutex_lock(&gStateMutex);
  gHost = inHost;
  struct mach_timebase_info tb;
  mach_timebase_info(&tb);
  double ticksPerSec = (1.0e9 * (double)tb.denom) / (double)tb.numer;
  gHostTicksPerFrame = ticksPerSec / LENSBRIDGE_SAMPLE_RATE;
  TryAttachReadOnlyShm();
  pthread_mutex_unlock(&gStateMutex);
  return 0;
}

static OSStatus LB_CreateDevice(
    AudioServerPlugInDriverRef inDriver,
    CFDictionaryRef inDescription,
    const AudioServerPlugInClientInfo* inClientInfo,
    AudioObjectID* outDeviceObjectID) {
  (void)inDriver;
  (void)inDescription;
  (void)inClientInfo;
  (void)outDeviceObjectID;
  return kAudioHardwareUnsupportedOperationError;
}

static OSStatus LB_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
  (void)inDriver;
  (void)inDeviceObjectID;
  return kAudioHardwareUnsupportedOperationError;
}

static OSStatus LB_AddDeviceClient(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    const AudioServerPlugInClientInfo* inClientInfo) {
  (void)inDriver;
  (void)inDeviceObjectID;
  (void)inClientInfo;
  return 0;
}

static OSStatus LB_RemoveDeviceClient(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    const AudioServerPlugInClientInfo* inClientInfo) {
  (void)inDriver;
  (void)inDeviceObjectID;
  (void)inClientInfo;
  return 0;
}

static OSStatus LB_PerformDeviceConfigurationChange(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt64 inChangeAction,
    void* inChangeInfo) {
  (void)inDriver;
  (void)inDeviceObjectID;
  (void)inChangeAction;
  (void)inChangeInfo;
  return 0;
}

static OSStatus LB_AbortDeviceConfigurationChange(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt64 inChangeAction,
    void* inChangeInfo) {
  (void)inDriver;
  (void)inDeviceObjectID;
  (void)inChangeAction;
  (void)inChangeInfo;
  return 0;
}

static Boolean LB_HasProperty(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress) {
  (void)inDriver;
  (void)inClientProcessID;
  if (inAddress == NULL) {
    return false;
  }
  switch (inObjectID) {
    case kObjectID_PlugIn:
      return inAddress->mSelector == kAudioObjectPropertyBaseClass ||
             inAddress->mSelector == kAudioObjectPropertyClass ||
             inAddress->mSelector == kAudioObjectPropertyOwner ||
             inAddress->mSelector == kAudioObjectPropertyManufacturer ||
             inAddress->mSelector == kAudioObjectPropertyOwnedObjects ||
             inAddress->mSelector == kAudioPlugInPropertyDeviceList ||
             inAddress->mSelector == kAudioPlugInPropertyTranslateUIDToDevice ||
             inAddress->mSelector == kAudioPlugInPropertyResourceBundle;
    case kObjectID_Device:
      return inAddress->mSelector == kAudioObjectPropertyBaseClass ||
             inAddress->mSelector == kAudioObjectPropertyClass ||
             inAddress->mSelector == kAudioObjectPropertyOwner ||
             inAddress->mSelector == kAudioObjectPropertyName ||
             inAddress->mSelector == kAudioObjectPropertyManufacturer ||
             inAddress->mSelector == kAudioDevicePropertyDeviceUID ||
             inAddress->mSelector == kAudioDevicePropertyModelUID ||
             inAddress->mSelector == kAudioDevicePropertyTransportType ||
             inAddress->mSelector == kAudioDevicePropertyRelatedDevices ||
             inAddress->mSelector == kAudioDevicePropertyClockDomain ||
             inAddress->mSelector == kAudioDevicePropertyDeviceIsAlive ||
             inAddress->mSelector == kAudioDevicePropertyDeviceIsRunning ||
             inAddress->mSelector == kAudioDevicePropertyDeviceCanBeDefaultDevice ||
             inAddress->mSelector == kAudioDevicePropertyDeviceCanBeDefaultSystemDevice ||
             inAddress->mSelector == kAudioDevicePropertyLatency ||
             inAddress->mSelector == kAudioDevicePropertyStreams ||
             inAddress->mSelector == kAudioObjectPropertyControlList ||
             inAddress->mSelector == kAudioDevicePropertySafetyOffset ||
             inAddress->mSelector == kAudioDevicePropertyNominalSampleRate ||
             inAddress->mSelector == kAudioDevicePropertyAvailableNominalSampleRates ||
             inAddress->mSelector == kAudioDevicePropertyZeroTimeStampPeriod;
    case kObjectID_Stream_Input:
      return inAddress->mSelector == kAudioObjectPropertyBaseClass ||
             inAddress->mSelector == kAudioObjectPropertyClass ||
             inAddress->mSelector == kAudioObjectPropertyOwner ||
             inAddress->mSelector == kAudioStreamPropertyIsActive ||
             inAddress->mSelector == kAudioStreamPropertyDirection ||
             inAddress->mSelector == kAudioStreamPropertyTerminalType ||
             inAddress->mSelector == kAudioStreamPropertyStartingChannel ||
             inAddress->mSelector == kAudioStreamPropertyLatency ||
             inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
             inAddress->mSelector == kAudioStreamPropertyPhysicalFormat ||
             inAddress->mSelector == kAudioStreamPropertyAvailableVirtualFormats ||
             inAddress->mSelector == kAudioStreamPropertyAvailablePhysicalFormats;
    default:
      return false;
  }
}

static OSStatus LB_IsPropertySettable(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    Boolean* outIsSettable) {
  (void)inDriver;
  (void)inObjectID;
  (void)inClientProcessID;
  (void)inAddress;
  if (outIsSettable == NULL) {
    return kAudioHardwareIllegalOperationError;
  }
  *outIsSettable = false;
  return 0;
}

static OSStatus LB_GetPropertyDataSize(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    UInt32 inQualifierDataSize,
    const void* inQualifierData,
    UInt32* outDataSize) {
  (void)inDriver;
  (void)inClientProcessID;
  (void)inQualifierDataSize;
  (void)inQualifierData;
  if (inAddress == NULL || outDataSize == NULL) {
    return kAudioHardwareIllegalOperationError;
  }
  switch (inAddress->mSelector) {
    case kAudioObjectPropertyBaseClass:
    case kAudioObjectPropertyClass:
    case kAudioObjectPropertyOwner:
    case kAudioDevicePropertyTransportType:
    case kAudioDevicePropertyClockDomain:
    case kAudioDevicePropertyDeviceIsAlive:
    case kAudioDevicePropertyDeviceIsRunning:
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
    case kAudioDevicePropertyLatency:
    case kAudioDevicePropertySafetyOffset:
    case kAudioDevicePropertyZeroTimeStampPeriod:
    case kAudioStreamPropertyIsActive:
    case kAudioStreamPropertyDirection:
    case kAudioStreamPropertyTerminalType:
    case kAudioStreamPropertyStartingChannel:
      *outDataSize = sizeof(UInt32);
      return 0;
    case kAudioObjectPropertyName:
    case kAudioObjectPropertyManufacturer:
    case kAudioDevicePropertyDeviceUID:
    case kAudioDevicePropertyModelUID:
    case kAudioPlugInPropertyResourceBundle:
      *outDataSize = sizeof(CFStringRef);
      return 0;
    case kAudioPlugInPropertyDeviceList:
    case kAudioDevicePropertyRelatedDevices:
    case kAudioPlugInPropertyTranslateUIDToDevice:
      *outDataSize = sizeof(AudioObjectID);
      return 0;
    case kAudioObjectPropertyOwnedObjects:
      *outDataSize = (inObjectID == kObjectID_PlugIn) ? sizeof(AudioObjectID)
                     : (inObjectID == kObjectID_Device) ? sizeof(AudioObjectID)
                                                        : 0;
      return 0;
    case kAudioDevicePropertyStreams:
      *outDataSize = (inAddress->mScope == kAudioObjectPropertyScopeInput ||
                      inAddress->mScope == kAudioObjectPropertyScopeGlobal)
                         ? sizeof(AudioObjectID)
                         : 0;
      return 0;
    case kAudioObjectPropertyControlList:
      *outDataSize = 0;
      return 0;
    case kAudioDevicePropertyNominalSampleRate:
      *outDataSize = sizeof(Float64);
      return 0;
    case kAudioDevicePropertyAvailableNominalSampleRates:
      *outDataSize = sizeof(AudioValueRange);
      return 0;
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat:
      *outDataSize = sizeof(AudioStreamBasicDescription);
      return 0;
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats:
      *outDataSize = sizeof(AudioStreamRangedDescription);
      return 0;
    default:
      return kAudioHardwareUnknownPropertyError;
  }
}

static void FillStreamFormat(AudioStreamBasicDescription* outFmt) {
  memset(outFmt, 0, sizeof(*outFmt));
  outFmt->mSampleRate = LENSBRIDGE_SAMPLE_RATE;
  outFmt->mFormatID = kAudioFormatLinearPCM;
  outFmt->mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
  outFmt->mBytesPerPacket = sizeof(Float32) * LENSBRIDGE_CHANNELS;
  outFmt->mFramesPerPacket = 1;
  outFmt->mBytesPerFrame = sizeof(Float32) * LENSBRIDGE_CHANNELS;
  outFmt->mChannelsPerFrame = LENSBRIDGE_CHANNELS;
  outFmt->mBitsPerChannel = 32;
}

static OSStatus LB_GetPropertyData(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    UInt32 inQualifierDataSize,
    const void* inQualifierData,
    UInt32 inDataSize,
    UInt32* outDataSize,
    void* outData) {
  (void)inDriver;
  (void)inClientProcessID;
  if (inAddress == NULL || outDataSize == NULL || outData == NULL) {
    return kAudioHardwareIllegalOperationError;
  }

  switch (inAddress->mSelector) {
    case kAudioObjectPropertyBaseClass:
      if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
      *((AudioClassID*)outData) = kAudioObjectClassID;
      *outDataSize = sizeof(AudioClassID);
      return 0;
    case kAudioObjectPropertyClass:
      if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
      *((AudioClassID*)outData) = (inObjectID == kObjectID_PlugIn)   ? kAudioPlugInClassID
                                  : (inObjectID == kObjectID_Device) ? kAudioDeviceClassID
                                                                     : kAudioStreamClassID;
      *outDataSize = sizeof(AudioClassID);
      return 0;
    case kAudioObjectPropertyOwner:
      if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
      *((AudioObjectID*)outData) = (inObjectID == kObjectID_PlugIn)   ? kAudioObjectUnknown
                                   : (inObjectID == kObjectID_Device) ? kObjectID_PlugIn
                                                                      : kObjectID_Device;
      *outDataSize = sizeof(AudioObjectID);
      return 0;
    case kAudioObjectPropertyManufacturer:
      if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
      *((CFStringRef*)outData) = CFSTR("Tekskillz Technology LLC");
      *outDataSize = sizeof(CFStringRef);
      return 0;
    case kAudioObjectPropertyName:
      if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
      *((CFStringRef*)outData) = CFSTR("LensBridge Microphone");
      *outDataSize = sizeof(CFStringRef);
      return 0;
    case kAudioDevicePropertyDeviceUID:
      if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
      *((CFStringRef*)outData) = CFSTR("LensBridgeAudio_UID");
      *outDataSize = sizeof(CFStringRef);
      return 0;
    case kAudioDevicePropertyModelUID:
      if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
      *((CFStringRef*)outData) = CFSTR("LensBridgeAudio_Model_v1");
      *outDataSize = sizeof(CFStringRef);
      return 0;
    case kAudioPlugInPropertyResourceBundle:
      if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
      *((CFStringRef*)outData) = CFSTR("");
      *outDataSize = sizeof(CFStringRef);
      return 0;
    case kAudioPlugInPropertyDeviceList:
    case kAudioDevicePropertyRelatedDevices:
      if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
      *((AudioObjectID*)outData) = kObjectID_Device;
      *outDataSize = sizeof(AudioObjectID);
      return 0;
    case kAudioPlugInPropertyTranslateUIDToDevice: {
      if (inDataSize < sizeof(AudioObjectID) || inQualifierDataSize < sizeof(CFStringRef) ||
          inQualifierData == NULL) {
        return kAudioHardwareBadPropertySizeError;
      }
      CFStringRef uid = *((const CFStringRef*)inQualifierData);
      *((AudioObjectID*)outData) =
          (uid != NULL && CFEqual(uid, CFSTR("LensBridgeAudio_UID"))) ? kObjectID_Device : kAudioObjectUnknown;
      *outDataSize = sizeof(AudioObjectID);
      return 0;
    }
    case kAudioObjectPropertyOwnedObjects:
      if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
      *((AudioObjectID*)outData) =
          (inObjectID == kObjectID_PlugIn) ? kObjectID_Device : kObjectID_Stream_Input;
      *outDataSize = sizeof(AudioObjectID);
      return 0;
    case kAudioDevicePropertyStreams:
      if (inAddress->mScope == kAudioObjectPropertyScopeOutput) {
        *outDataSize = 0;
        return 0;
      }
      if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
      *((AudioObjectID*)outData) = kObjectID_Stream_Input;
      *outDataSize = sizeof(AudioObjectID);
      return 0;
    case kAudioObjectPropertyControlList:
      *outDataSize = 0;
      return 0;
    case kAudioDevicePropertyTransportType:
      if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
      *((UInt32*)outData) = kAudioDeviceTransportTypeVirtual;
      *outDataSize = sizeof(UInt32);
      return 0;
    case kAudioDevicePropertyClockDomain:
    case kAudioDevicePropertyLatency:
      if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
      *((UInt32*)outData) = 0;
      *outDataSize = sizeof(UInt32);
      return 0;
    case kAudioDevicePropertySafetyOffset:
      if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
      *((UInt32*)outData) = 128;
      *outDataSize = sizeof(UInt32);
      return 0;
    case kAudioDevicePropertyDeviceIsAlive:
    case kAudioStreamPropertyIsActive:
    case kAudioStreamPropertyDirection:
    case kAudioStreamPropertyStartingChannel:
      if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
      *((UInt32*)outData) = 1;
      *outDataSize = sizeof(UInt32);
      return 0;
    case kAudioDevicePropertyDeviceIsRunning:
      if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
      pthread_mutex_lock(&gStateMutex);
      *((UInt32*)outData) = gIoRunning ? 1 : 0;
      pthread_mutex_unlock(&gStateMutex);
      *outDataSize = sizeof(UInt32);
      return 0;
    case kAudioDevicePropertyDeviceCanBeDefaultDevice:
    case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
      if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
      *((UInt32*)outData) = (inAddress->mScope == kAudioObjectPropertyScopeInput) ? 1 : 0;
      *outDataSize = sizeof(UInt32);
      return 0;
    case kAudioStreamPropertyTerminalType:
      if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
      *((UInt32*)outData) = kAudioStreamTerminalTypeMicrophone;
      *outDataSize = sizeof(UInt32);
      return 0;
    case kAudioDevicePropertyZeroTimeStampPeriod:
      if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
      *((UInt32*)outData) = LENSBRIDGE_ZERO_PERIOD_FRAMES;
      *outDataSize = sizeof(UInt32);
      return 0;
    case kAudioDevicePropertyNominalSampleRate:
      if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
      *((Float64*)outData) = LENSBRIDGE_SAMPLE_RATE;
      *outDataSize = sizeof(Float64);
      return 0;
    case kAudioDevicePropertyAvailableNominalSampleRates: {
      if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
      AudioValueRange* range = (AudioValueRange*)outData;
      range->mMinimum = LENSBRIDGE_SAMPLE_RATE;
      range->mMaximum = LENSBRIDGE_SAMPLE_RATE;
      *outDataSize = sizeof(AudioValueRange);
      return 0;
    }
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat:
      if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
      FillStreamFormat((AudioStreamBasicDescription*)outData);
      *outDataSize = sizeof(AudioStreamBasicDescription);
      return 0;
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: {
      if (inDataSize < sizeof(AudioStreamRangedDescription)) return kAudioHardwareBadPropertySizeError;
      AudioStreamRangedDescription* ranged = (AudioStreamRangedDescription*)outData;
      FillStreamFormat(&ranged->mFormat);
      ranged->mSampleRateRange.mMinimum = LENSBRIDGE_SAMPLE_RATE;
      ranged->mSampleRateRange.mMaximum = LENSBRIDGE_SAMPLE_RATE;
      *outDataSize = sizeof(AudioStreamRangedDescription);
      return 0;
    }
    default:
      return kAudioHardwareUnknownPropertyError;
  }
}

static OSStatus LB_SetPropertyData(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inObjectID,
    pid_t inClientProcessID,
    const AudioObjectPropertyAddress* inAddress,
    UInt32 inQualifierDataSize,
    const void* inQualifierData,
    UInt32 inDataSize,
    const void* inData) {
  (void)inDriver;
  (void)inObjectID;
  (void)inClientProcessID;
  (void)inAddress;
  (void)inQualifierDataSize;
  (void)inQualifierData;
  (void)inDataSize;
  (void)inData;
  return kAudioHardwareUnsupportedOperationError;
}

static OSStatus LB_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
  (void)inDriver;
  (void)inClientID;
  if (inDeviceObjectID != kObjectID_Device) {
    return kAudioHardwareBadObjectError;
  }
  pthread_mutex_lock(&gStateMutex);
  TryAttachReadOnlyShm();
  if (!gIoRunning) {
    gIoRunning = true;
    gAnchorHostTicks = mach_absolute_time();
    gNumberTimeStamps = 0;
    if (gMappedShm != NULL &&
        atomic_load_explicit(&gMappedShm->magic, memory_order_acquire) == LENSBRIDGE_SHM_MAGIC) {
      gReadFrameCursor = atomic_load_explicit(&gMappedShm->write_frames_total, memory_order_acquire);
    }
  }
  pthread_mutex_unlock(&gStateMutex);
  return 0;
}

static OSStatus LB_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID) {
  (void)inDriver;
  (void)inClientID;
  if (inDeviceObjectID != kObjectID_Device) {
    return kAudioHardwareBadObjectError;
  }
  pthread_mutex_lock(&gStateMutex);
  gIoRunning = false;
  pthread_mutex_unlock(&gStateMutex);
  return 0;
}

static OSStatus LB_GetZeroTimeStamp(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    Float64* outSampleTime,
    UInt64* outHostTime,
    UInt64* outSeed) {
  (void)inDriver;
  (void)inClientID;
  if (inDeviceObjectID != kObjectID_Device || outSampleTime == NULL || outHostTime == NULL ||
      outSeed == NULL) {
    return kAudioHardwareIllegalOperationError;
  }
  pthread_mutex_lock(&gStateMutex);
  uint64_t now = mach_absolute_time();
  double ticksPerPeriod = gHostTicksPerFrame * (double)LENSBRIDGE_ZERO_PERIOD_FRAMES;
  uint64_t elapsed = (now > gAnchorHostTicks) ? (now - gAnchorHostTicks) : 0;
  uint64_t periods = (ticksPerPeriod > 0.0) ? (uint64_t)((double)elapsed / ticksPerPeriod) : 0;
  gNumberTimeStamps = periods;
  *outSampleTime = (Float64)(periods * LENSBRIDGE_ZERO_PERIOD_FRAMES);
  *outHostTime = gAnchorHostTicks + (UInt64)((double)periods * ticksPerPeriod);
  *outSeed = 1;
  pthread_mutex_unlock(&gStateMutex);
  return 0;
}

static OSStatus LB_WillDoIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    Boolean* outWillDo,
    Boolean* outWillDoInPlace) {
  (void)inDriver;
  (void)inDeviceObjectID;
  (void)inClientID;
  if (outWillDo == NULL || outWillDoInPlace == NULL) {
    return kAudioHardwareIllegalOperationError;
  }
  bool doRead = (inOperationID == kAudioServerPlugInIOOperationReadInput);
  *outWillDo = doRead;
  *outWillDoInPlace = true;
  return 0;
}

static OSStatus LB_BeginIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
  (void)inDriver;
  (void)inDeviceObjectID;
  (void)inClientID;
  (void)inOperationID;
  (void)inIOBufferFrameSize;
  (void)inIOCycleInfo;
  return 0;
}

static OSStatus LB_DoIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    AudioObjectID inStreamObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
    void* ioMainBuffer,
    void* ioSecondaryBuffer) {
  (void)inDriver;
  (void)inDeviceObjectID;
  (void)inStreamObjectID;
  (void)inClientID;
  (void)inIOCycleInfo;
  (void)ioSecondaryBuffer;

  if (inOperationID != kAudioServerPlugInIOOperationReadInput || ioMainBuffer == NULL) {
    return 0;
  }
  float* dst = (float*)ioMainBuffer;
  if (gMappedShm == NULL) {
    TryAttachReadOnlyShm();
  }
  const LensBridgeAudioShmRegion* shm = gMappedShm;
  if (shm == NULL ||
      atomic_load_explicit(&shm->magic, memory_order_acquire) != LENSBRIDGE_SHM_MAGIC ||
      atomic_load_explicit(&shm->stream_active, memory_order_relaxed) == 0) {
    memset(dst, 0, sizeof(float) * inIOBufferFrameSize);
    return 0;
  }

  uint32_t channels = atomic_load_explicit(&shm->channels, memory_order_relaxed);
  if (channels == 0 || channels > 2) {
    memset(dst, 0, sizeof(float) * inIOBufferFrameSize);
    return 0;
  }
  uint32_t capFrames = LENSBRIDGE_SHM_RING_SAMPLES / channels;
  uint64_t writeTotal = atomic_load_explicit(&shm->write_frames_total, memory_order_acquire);

  if (gReadFrameCursor > writeTotal || (writeTotal - gReadFrameCursor) > capFrames) {
    gReadFrameCursor = (writeTotal > inIOBufferFrameSize) ? (writeTotal - inIOBufferFrameSize) : 0;
  }

  for (UInt32 i = 0; i < inIOBufferFrameSize; ++i) {
    if (gReadFrameCursor < writeTotal) {
      uint32_t ringIdx = (uint32_t)(gReadFrameCursor % capFrames);
      dst[i] = shm->samples[ringIdx * channels];
      gReadFrameCursor += 1;
    } else {
      dst[i] = 0.0f;
    }
  }
  return 0;
}

static OSStatus LB_EndIOOperation(
    AudioServerPlugInDriverRef inDriver,
    AudioObjectID inDeviceObjectID,
    UInt32 inClientID,
    UInt32 inOperationID,
    UInt32 inIOBufferFrameSize,
    const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
  (void)inDriver;
  (void)inDeviceObjectID;
  (void)inClientID;
  (void)inOperationID;
  (void)inIOBufferFrameSize;
  (void)inIOCycleInfo;
  return 0;
}

static AudioServerPlugInDriverInterface gLensBridgeAudioDriverVTable = {
    NULL,
    LB_QueryInterface,
    LB_AddRef,
    LB_Release,
    LB_Initialize,
    LB_CreateDevice,
    LB_DestroyDevice,
    LB_AddDeviceClient,
    LB_RemoveDeviceClient,
    LB_PerformDeviceConfigurationChange,
    LB_AbortDeviceConfigurationChange,
    LB_HasProperty,
    LB_IsPropertySettable,
    LB_GetPropertyDataSize,
    LB_GetPropertyData,
    LB_SetPropertyData,
    LB_StartIO,
    LB_StopIO,
    LB_GetZeroTimeStamp,
    LB_WillDoIOOperation,
    LB_BeginIOOperation,
    LB_DoIOOperation,
    LB_EndIOOperation,
};

static AudioServerPlugInDriverInterface* gLensBridgeAudioDriverPtr = &gLensBridgeAudioDriverVTable;

__attribute__((visibility("default"))) void* LensBridgeAudioPlugInCreate(
    CFAllocatorRef inAllocator,
    CFUUIDRef inRequestedTypeUUID) {
  (void)inAllocator;
  if (inRequestedTypeUUID == NULL ||
      !CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
    return NULL;
  }
  return &gLensBridgeAudioDriverPtr;
}
