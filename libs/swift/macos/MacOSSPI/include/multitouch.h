#pragma once

#include <stddef.h>
#include <stdint.h>

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFString.h>
#include <IOKit/IOReturn.h>
#include <IOKit/IOTypes.h>
#include <os/base.h>
#include <ptrcheck.h>

#ifdef __OBJC__
#import <Foundation/NSNotification.h>
#import <Foundation/NSObjCRuntime.h>
#endif

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [VALUES] --------------------------------------------------------------------------

// --- [DEVICE_KEYS]

#define kMTDeviceActuationSupportedKey CFSTR("ActuationSupported")
#define kMTDeviceApplePreferenceIdentifierKey CFSTR("ApplePreferenceIdentifier")
#define kMTDeviceMultitouchPreferencesKey CFSTR("MultitouchPreferences")
#define kMTDeviceSensorSurfaceHeightKey CFSTR("Sensor Surface Height")
#define kMTDeviceSensorSurfaceWidthKey CFSTR("Sensor Surface Width")
#define kMTDeviceSupportsSilentClickKey CFSTR("SupportsSilentClick")
#define kMTDeviceSystemActuationsKey CFSTR("SystemActuations")

// --- [ACTUATION_KEYS]

#define kMTActuationAmplitudeKey CFSTR("Amplitude")
#define kMTActuationBaseMultipliersKey CFSTR("BaseMultipliers")
#define kMTActuationBaseWaveformKey CFSTR("BaseWaveform")
#define kMTActuationDelayMSKey CFSTR("DelayMS")
#define kMTActuationDurationMSKey CFSTR("DurationMS")
#define kMTActuationFrequencykHzKey CFSTR("FrequencykHz")
#define kMTActuationToneMultipliersKey CFSTR("ToneMultipliers")
#define kMTActuationTonesKey CFSTR("Tones")
#define kMTActuationTypeKey CFSTR("Type")
#define kMTActuationTypeGaussian CFSTR("Gaussian")

// --- [NOTIFICATIONS]

#ifdef __OBJC__

static const NSNotificationName mt_force_suppressed_did_change_notification NS_SWIFT_NAME(forceSuppressedDidChange) = @"com.apple.ForceSuppressedDidChangeNotification";
static const NSNotificationName mt_tap_behavior_did_change_notification NS_SWIFT_NAME(tapBehaviorDidChange) = @"TapBehaviorDidChangeNotification";
static const NSNotificationName mt_three_finger_drag_did_change_notification NS_SWIFT_NAME(threeFingerDragDidChange) = @"3FDragDidChangeNotification";
static const NSNotificationName mt_trackpad_domain_did_change_notification NS_SWIFT_NAME(trackpadDomainDidChange) = @"com.apple.AppleMultitouchTrackpadDomainDidChangeNotification";
static const NSNotificationName mt_trackpad_property_did_change_notification NS_SWIFT_NAME(trackpadPropertyDidChange) = @"com.apple.IOTrackpadPropertyDidChangeNotification";

#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct CF_BRIDGED_TYPE(id) mt_device* mt_device_ref CF_SWIFT_NAME(MTDevice) CF_SWIFT_SENDABLE;
typedef struct CF_BRIDGED_TYPE(id) mt_actuator* mt_actuator_ref CF_SWIFT_NAME(MTActuator) CF_SWIFT_SENDABLE;
typedef struct CF_BRIDGED_TYPE(id) mt_actuation* mt_actuation_ref CF_SWIFT_NAME(MTActuation) CF_SWIFT_SENDABLE;

typedef struct mt_point {
    float x;
    float y;
} mt_point;

typedef struct mt_vector {
    mt_point position;
    mt_point velocity;
} mt_vector;

typedef struct mt_touch {
    uint64_t frame;
    double timestamp;
    int32_t path_index;
    int32_t state;
    int32_t finger_id;
    int32_t hand_id;
    mt_vector normalized;
    float z_total;
    float force;
    float angle;
    float major_axis;
    float minor_axis;
    mt_vector absolute;
    uint16_t flags;
    float secondary_angle;
    float z_density;
} mt_touch;

static_assert(sizeof(mt_touch) == 96 && alignof(mt_touch) == 8);
static_assert(offsetof(mt_touch, path_index) == 16 && offsetof(mt_touch, state) == 20 && offsetof(mt_touch, finger_id) == 24 && offsetof(mt_touch, normalized) == 32);
static_assert(offsetof(mt_touch, z_total) == 48 && offsetof(mt_touch, force) == 52 && offsetof(mt_touch, angle) == 56);
static_assert(offsetof(mt_touch, major_axis) == 60 && offsetof(mt_touch, minor_axis) == 64 && offsetof(mt_touch, absolute) == 68);
static_assert(offsetof(mt_touch, flags) == 84 && offsetof(mt_touch, secondary_angle) == 88 && offsetof(mt_touch, z_density) == 92);

typedef int32_t (*mt_contact_frame_callback)(mt_device_ref device, const mt_touch* _Nullable CF_NOESCAPE touches, int32_t count, double timestamp, uint64_t frame, void* _Nullable refcon);

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MT_READING(receiver, member, type, name, symbol, ...) \
    [[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(receiver.member(self:_:)) static inline IOReturn name(type object, bool* CF_NOESCAPE value) { \
        const bool available = &(symbol) != nullptr __VA_OPT__(&&(__VA_ARGS__)); \
        *value = available && (symbol)(object); \
        return available ? kIOReturnSuccess : kIOReturnUnsupported; \
    }

#define MT_LOOKUP(name, operation, result, input, missing, ...) \
    [[nodiscard, gnu::nothrow]] static inline __VA_ARGS__ result mt_##name(input argument) { \
        extern OS_WEAK_IMPORT OS_NOTHROW result MT##operation(input argument); \
        return &MT##operation != nullptr ? MT##operation(argument) : (missing); \
    }

// --- [DEVICES]

extern OS_WEAK_IMPORT OS_NOTHROW IOReturn MTDeviceGetDeviceID(mt_device_ref device, uint64_t* CF_NOESCAPE device_id) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW bool MTDeviceIsBuiltIn(mt_device_ref device) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW bool MTDeviceSupportsForce(mt_device_ref device) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW io_service_t MTDeviceGetService(mt_device_ref device) CF_REFINED_FOR_SWIFT;

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(MTDevice.copyList()) static inline CF_RETURNS_RETAINED CFArrayRef _Nullable mt_device_create_list(void) {
    extern OS_WEAK_IMPORT OS_NOTHROW CFArrayRef _Nullable MTDeviceCreateList(void) CF_RETURNS_RETAINED;
    const bool identity = &MTDeviceGetDeviceID != nullptr && &MTDeviceIsBuiltIn != nullptr && &MTDeviceSupportsForce != nullptr && &MTDeviceGetService != nullptr;
    return identity && &MTDeviceCreateList != nullptr ? MTDeviceCreateList() : nullptr;
}

MT_LOOKUP(device_create_from_device_id, DeviceCreateFromDeviceID, CF_RETURNS_RETAINED mt_device_ref _Nullable, uint64_t, nullptr, CF_SWIFT_NAME(MTDevice.init(deviceID:)))

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(MTDevice.getDeviceID(self:_:)) static inline IOReturn mt_device_get_device_id(mt_device_ref device, uint64_t* CF_NOESCAPE device_id) {
    return &MTDeviceGetDeviceID != nullptr ? MTDeviceGetDeviceID(device, device_id) : kIOReturnUnsupported;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(getter:MTDevice.service(self:)) static inline io_service_t mt_device_get_service(mt_device_ref device) {
    return &MTDeviceGetService != nullptr ? MTDeviceGetService(device) : IO_OBJECT_NULL;
}

MT_READING(MTDevice, getBuiltIn, mt_device_ref, mt_device_get_built_in, MTDeviceIsBuiltIn)
MT_READING(MTDevice, getSupportsForce, mt_device_ref, mt_device_get_supports_force, MTDeviceSupportsForce)

// --- [CONTACT_FRAMES]

extern OS_WEAK_IMPORT OS_NOTHROW bool MTDeviceIsRunning(mt_device_ref device) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW IOReturn MTDeviceStart(mt_device_ref device, int32_t mode) CF_WARN_UNUSED_RESULT CF_SWIFT_NAME(MTDevice.start(self:mode:));
extern OS_WEAK_IMPORT OS_NOTHROW IOReturn MTDeviceStop(mt_device_ref device) CF_WARN_UNUSED_RESULT CF_SWIFT_NAME(MTDevice.stop(self:));
extern OS_WEAK_IMPORT OS_NOTHROW bool MTUnregisterContactFrameCallback(mt_device_ref device, mt_contact_frame_callback callback) CF_WARN_UNUSED_RESULT CF_SWIFT_NAME(MTDevice.unregister(self:_:));

MT_READING(MTDevice, getRunning, mt_device_ref, mt_device_get_running, MTDeviceIsRunning)

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(MTDevice.register(self:_:context:)) static inline bool mt_register_contact_frame_callback(
    mt_device_ref device, mt_contact_frame_callback callback, void* _Nullable refcon) {
    extern OS_WEAK_IMPORT OS_NOTHROW bool MTRegisterContactFrameCallbackWithRefcon(mt_device_ref device, mt_contact_frame_callback callback, void* _Nullable refcon);
    const bool can_stream = &MTDeviceIsRunning != nullptr && &MTDeviceStart != nullptr && &MTDeviceStop != nullptr && &MTUnregisterContactFrameCallback != nullptr;
    return can_stream && &MTRegisterContactFrameCallbackWithRefcon != nullptr && MTRegisterContactFrameCallbackWithRefcon(device, callback, refcon);
}

// --- [ACTUATORS]

MT_LOOKUP(device_supports_actuation, DeviceSupportsActuation, bool, mt_device_ref, false, CF_SWIFT_NAME(getter:MTDevice.supportsActuation(self:)))
MT_LOOKUP(device_get_actuator, DeviceGetMTActuator, CF_RETURNS_NOT_RETAINED mt_actuator_ref _Nullable, mt_device_ref, nullptr, CF_SWIFT_NAME(getter:MTDevice.actuator(self:)))
MT_LOOKUP(actuator_create, ActuatorCreateFromDeviceID, CF_RETURNS_RETAINED mt_actuator_ref _Nullable, uint64_t, nullptr, CF_SWIFT_NAME(MTActuator.init(deviceID:)))
MT_LOOKUP(actuator_get_service, ActuatorGetService, io_service_t, mt_actuator_ref, IO_OBJECT_NULL, CF_SWIFT_NAME(getter:MTActuator.service(self:)))

#undef MT_LOOKUP

extern OS_WEAK_IMPORT OS_NOTHROW IOReturn MTActuatorOpen(mt_actuator_ref actuator, IOOptionBits options) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW bool MTActuatorIsOpen(mt_actuator_ref actuator) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW IOReturn MTActuatorClose(mt_actuator_ref actuator) CF_REFINED_FOR_SWIFT;
MT_READING(MTActuator, getOpen, mt_actuator_ref, mt_actuator_get_open, MTActuatorIsOpen, &MTActuatorOpen != nullptr && &MTActuatorClose != nullptr)

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(MTActuator.open(self:options:)) static inline IOReturn mt_actuator_open(mt_actuator_ref actuator, IOOptionBits options) {
    return &MTActuatorOpen != nullptr && &MTActuatorClose != nullptr && &MTActuatorIsOpen != nullptr ? MTActuatorOpen(actuator, options) : kIOReturnUnsupported;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(MTActuator.close(self:)) static inline IOReturn mt_actuator_close(mt_actuator_ref actuator) {
    return &MTActuatorClose != nullptr ? MTActuatorClose(actuator) : kIOReturnUnsupported;
}

// --- [ACTUATIONS]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(MTActuator.actuate(self:_:flags:intensity:duration:)) static inline IOReturn
    mt_actuator_actuate(mt_actuator_ref actuator, int32_t actuation_id, IOOptionBits flags, float intensity, float duration) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(mt_actuator_actuate) MTActuatorActuate;
    return &MTActuatorActuate != nullptr ? MTActuatorActuate(actuator, actuation_id, flags, intensity, duration) : kIOReturnUnsupported;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(MTActuation.init(dictionary:reserved:)) static inline CF_RETURNS_RETAINED mt_actuation_ref
    _Nullable mt_actuation_create_from_dictionary(CFDictionaryRef dictionary, uint32_t reserved) {
    extern OS_WEAK_IMPORT OS_NOTHROW mt_actuation_ref _Nullable MTActuationCreateFromDictionary(CFDictionaryRef dictionary, uint32_t reserved) CF_RETURNS_RETAINED;
    return &MTActuationCreateFromDictionary != nullptr ? MTActuationCreateFromDictionary(dictionary, reserved) : nullptr;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(MTActuation.actuate(self:on:flags:intensity:duration:)) static inline IOReturn
    mt_actuation_actuate(mt_actuation_ref actuation, mt_actuator_ref actuator, IOOptionBits flags, float intensity, float duration) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(mt_actuation_actuate) MTActuationActuate;
    return &MTActuationActuate != nullptr ? MTActuationActuate(actuation, actuator, flags, intensity, duration) : kIOReturnUnsupported;
}

// --- [SYSTEM_FEEDBACK]

extern OS_WEAK_IMPORT OS_NOTHROW bool MTActuatorGetSystemActuationsEnabled(mt_actuator_ref actuator) CF_REFINED_FOR_SWIFT;
MT_READING(MTActuator, getSystemActuationsEnabled, mt_actuator_ref, mt_actuator_get_system_actuations, MTActuatorGetSystemActuationsEnabled)

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(MTActuator.setSystemActuationsEnabled(self:_:)) static inline IOReturn mt_actuator_set_system_actuations(mt_actuator_ref actuator, bool value) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(mt_actuator_set_system_actuations) MTActuatorSetSystemActuationsEnabled;
    return &MTActuatorSetSystemActuationsEnabled != nullptr ? MTActuatorSetSystemActuationsEnabled(actuator, value) : kIOReturnUnsupported;
}

extern OS_WEAK_IMPORT OS_NOTHROW bool MTDeviceGetSystemForceResponseEnabled(mt_device_ref device) CF_REFINED_FOR_SWIFT;
MT_READING(MTDevice, getSystemForceResponseEnabled, mt_device_ref, mt_device_get_system_force_response, MTDeviceGetSystemForceResponseEnabled)

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(MTDevice.setSystemForceResponseEnabled(self:_:)) static inline IOReturn mt_device_set_system_force_response(mt_device_ref device, bool value) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(mt_device_set_system_force_response) MTDeviceSetSystemForceResponseEnabled;
    return &MTDeviceSetSystemForceResponseEnabled != nullptr ? MTDeviceSetSystemForceResponseEnabled(device, value) : kIOReturnUnsupported;
}

#undef MT_READING

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
