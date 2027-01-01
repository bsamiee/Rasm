#pragma once

#include <stddef.h>
#include <stdint.h>

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <IOKit/IOReturn.h>
#include <IOKit/IOTypes.h>
#include <IOKit/hidsystem/IOHIDEventSystemClient.h>
#include <IOKit/hidsystem/IOHIDServiceClient.h>

#include "weak_symbol.h"

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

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

// --- [DEVICES]

SPI_WEAK_IMPORT(CF_RETURNS_RETAINED CFArrayRef _Nullable, mt_device_create_list, MTDeviceCreateList, void) CF_SWIFT_NAME(MTDevice.copyList());
SPI_WEAK_IMPORT(IOReturn, mt_device_get_device_id, MTDeviceGetDeviceID, mt_device_ref device, uint64_t* CF_NOESCAPE device_id) CF_SWIFT_NAME(MTDevice.getDeviceID(self:_:));
SPI_WEAK_IMPORT(bool, mt_device_is_built_in, MTDeviceIsBuiltIn, mt_device_ref device) CF_SWIFT_NAME(getter:MTDevice.isBuiltIn(self:));
SPI_WEAK_IMPORT(bool, mt_device_supports_force, MTDeviceSupportsForce, mt_device_ref device) CF_SWIFT_NAME(getter:MTDevice.supportsForce(self:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canReadForceSupport()) static inline bool mt_device_can_read_force_support(void) { return &mt_device_supports_force != nullptr; }

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canReadIdentity()) static inline bool mt_device_can_read_identity(void) {
    return &mt_device_get_device_id != nullptr && &mt_device_is_built_in != nullptr && mt_device_can_read_force_support();
}

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canList()) static inline bool mt_device_can_list(void) { return &mt_device_create_list != nullptr && mt_device_can_read_identity(); }

SPI_WEAK_IMPORT(CF_RETURNS_RETAINED mt_device_ref _Nullable, mt_device_create_from_device_id, MTDeviceCreateFromDeviceID, uint64_t device_id) CF_SWIFT_NAME(MTDevice.init(deviceID:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canOpen()) static inline bool mt_device_can_open(void) { return &mt_device_create_from_device_id != nullptr; }

SPI_WEAK_IMPORT(io_service_t, mt_device_get_service, MTDeviceGetService, mt_device_ref device) CF_SWIFT_NAME(getter:MTDevice.service(self:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canReadService()) static inline bool mt_device_can_read_service(void) { return &mt_device_get_service != nullptr; }

// --- [STREAMING]

SPI_WEAK_IMPORT(IOReturn, mt_device_start, MTDeviceStart, mt_device_ref device, int32_t mode) CF_SWIFT_NAME(MTDevice.start(self:mode:));
SPI_WEAK_IMPORT(IOReturn, mt_device_stop, MTDeviceStop, mt_device_ref device) CF_SWIFT_NAME(MTDevice.stop(self:));
SPI_WEAK_IMPORT(bool, mt_device_is_running, MTDeviceIsRunning, mt_device_ref device) CF_SWIFT_NAME(getter:MTDevice.isRunning(self:));

SPI_WEAK_IMPORT(bool, mt_register_contact_frame_callback_with_refcon, MTRegisterContactFrameCallbackWithRefcon, mt_device_ref device, mt_contact_frame_callback callback, void* _Nullable refcon)
CF_SWIFT_NAME(MTDevice.register(self:_:context:));

SPI_WEAK_IMPORT(bool, mt_unregister_contact_frame_callback, MTUnregisterContactFrameCallback, mt_device_ref device, mt_contact_frame_callback callback) CF_SWIFT_NAME(MTDevice.unregister(self:_:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canStream()) static inline bool mt_device_can_stream(void) {
    return &mt_device_start != nullptr && &mt_device_stop != nullptr && &mt_device_is_running != nullptr && &mt_register_contact_frame_callback_with_refcon != nullptr
           && &mt_unregister_contact_frame_callback != nullptr;
}

// --- [ACTUATORS]

SPI_WEAK_IMPORT(bool, mt_device_supports_actuation, MTDeviceSupportsActuation, mt_device_ref device) CF_SWIFT_NAME(getter:MTDevice.supportsActuation(self:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canReadActuationSupport()) static inline bool mt_device_can_read_actuation_support(void) { return &mt_device_supports_actuation != nullptr; }

SPI_WEAK_IMPORT(CF_RETURNS_NOT_RETAINED mt_actuator_ref _Nullable, mt_device_get_actuator, MTDeviceGetMTActuator, mt_device_ref device) CF_SWIFT_NAME(getter:MTDevice.actuator(self:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canAccessActuator()) static inline bool mt_device_can_access_actuator(void) { return &mt_device_get_actuator != nullptr; }

[[gnu::nothrow]] CF_RETURNS_RETAINED CF_SWIFT_NAME(MTActuator.init(deviceID:)) static inline mt_actuator_ref _Nullable mt_actuator_create_from_device_id(uint64_t device_id) {
    SPI_WEAK_IMPORT(CF_RETURNS_RETAINED mt_actuator_ref _Nullable, mt_actuator_create, MTActuatorCreateFromDeviceID, uint64_t);
    return &mt_actuator_create != nullptr ? mt_actuator_create(device_id) : nullptr;
}

SPI_WEAK_IMPORT(IOReturn, mt_actuator_open, MTActuatorOpen, mt_actuator_ref actuator, IOOptionBits options) CF_SWIFT_NAME(MTActuator.open(self:options:));
SPI_WEAK_IMPORT(IOReturn, mt_actuator_close, MTActuatorClose, mt_actuator_ref actuator) CF_SWIFT_NAME(MTActuator.close(self:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTActuator.canOpen()) static inline bool mt_actuator_can_open(void) { return &mt_actuator_open != nullptr && &mt_actuator_close != nullptr; }

SPI_WEAK_IMPORT(bool, mt_actuator_is_open, MTActuatorIsOpen, mt_actuator_ref actuator) CF_SWIFT_NAME(getter:MTActuator.isOpen(self:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTActuator.canReadOpenState()) static inline bool mt_actuator_can_read_open_state(void) { return &mt_actuator_is_open != nullptr; }

SPI_WEAK_IMPORT(io_service_t, mt_actuator_get_service, MTActuatorGetService, mt_actuator_ref actuator) CF_SWIFT_NAME(getter:MTActuator.service(self:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTActuator.canReadService()) static inline bool mt_actuator_can_read_service(void) { return &mt_actuator_get_service != nullptr; }

// --- [ACTUATIONS]

SPI_WEAK_IMPORT(IOReturn, mt_actuator_actuate, MTActuatorActuate, mt_actuator_ref actuator, int32_t actuation_id, IOOptionBits flags, float intensity, float duration)
CF_SWIFT_NAME(MTActuator.actuate(self:_:flags:intensity:duration:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTActuator.isAvailable()) static inline bool mt_actuator_is_available(void) { return mt_actuator_can_open() && &mt_actuator_actuate != nullptr; }

SPI_WEAK_IMPORT(CF_RETURNS_RETAINED mt_actuation_ref _Nullable, mt_actuation_create_from_dictionary, MTActuationCreateFromDictionary, CFDictionaryRef dictionary, uint32_t reserved)
CF_SWIFT_NAME(MTActuation.init(dictionary:reserved:));

SPI_WEAK_IMPORT(IOReturn, mt_actuation_actuate, MTActuationActuate, mt_actuation_ref actuation, mt_actuator_ref actuator, IOOptionBits flags, float intensity, float duration)
CF_SWIFT_NAME(MTActuation.actuate(self:on:flags:intensity:duration:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTActuation.isAvailable()) static inline bool mt_actuation_is_available(void) {
    return mt_actuator_can_open() && &mt_actuation_create_from_dictionary != nullptr && &mt_actuation_actuate != nullptr;
}

// --- [SYSTEM_FEEDBACK]

SPI_WEAK_IMPORT(bool, mt_actuator_get_system_actuations_enabled, MTActuatorGetSystemActuationsEnabled, mt_actuator_ref actuator)
CF_SWIFT_NAME(getter:MTActuator.systemActuationsEnabled(self:));

SPI_WEAK_IMPORT(IOReturn, mt_actuator_set_system_actuations_enabled, MTActuatorSetSystemActuationsEnabled, mt_actuator_ref actuator, bool enabled)
CF_SWIFT_NAME(MTActuator.setSystemActuationsEnabled(self:_:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTActuator.canControlSystemActuations()) static inline bool mt_actuator_can_control_system_actuations(void) {
    return &mt_actuator_get_system_actuations_enabled != nullptr && &mt_actuator_set_system_actuations_enabled != nullptr;
}

SPI_WEAK_IMPORT(bool, mt_device_get_system_force_response_enabled, MTDeviceGetSystemForceResponseEnabled, mt_device_ref device)
CF_SWIFT_NAME(getter:MTDevice.systemForceResponseEnabled(self:));

SPI_WEAK_IMPORT(IOReturn, mt_device_set_system_force_response_enabled, MTDeviceSetSystemForceResponseEnabled, mt_device_ref device, bool enabled)
CF_SWIFT_NAME(MTDevice.setSystemForceResponseEnabled(self:_:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canControlSystemForceResponse()) static inline bool mt_device_can_control_system_force_response(void) {
    return &mt_device_get_system_force_response_enabled != nullptr && &mt_device_set_system_force_response_enabled != nullptr;
}

// --- [HID_SERVICES]

[[gnu::nothrow]] CF_RETURNS_RETAINED CF_SWIFT_NAME(makePassiveHIDEventSystemClient()) static inline IOHIDEventSystemClientRef _Nullable iohid_event_system_client_create_passive(void) {
    constexpr int32_t passive = 2;
    SPI_WEAK_IMPORT(CF_RETURNS_RETAINED IOHIDEventSystemClientRef _Nullable,
        iohid_event_system_client_create_with_type,
        IOHIDEventSystemClientCreateWithType,
        CFAllocatorRef _Nullable allocator,
        int32_t type,
        CFDictionaryRef _Nullable attributes);
    return &iohid_event_system_client_create_with_type != nullptr ? iohid_event_system_client_create_with_type(kCFAllocatorDefault, passive, nullptr) : nullptr;
}

[[gnu::nothrow]] CF_RETURNS_RETAINED CF_SWIFT_NAME(copyHIDService(in:registryID:)) static inline IOHIDServiceClientRef
    _Nullable iohid_service_copy(IOHIDEventSystemClientRef client, uint64_t registry_id) {
    SPI_WEAK_IMPORT(CF_RETURNS_RETAINED IOHIDServiceClientRef _Nullable, iohid_event_system_client_copy_service, IOHIDEventSystemClientCopyServiceForRegistryID, IOHIDEventSystemClientRef, uint64_t);
    return &iohid_event_system_client_copy_service != nullptr ? iohid_event_system_client_copy_service(client, registry_id) : nullptr;
}

// --- [PREFERENCES]

SPI_WEAK_SYMBOL(void, bs_kernel_preference_changed, BSKernelPreferenceChanged, CFStringRef domain);

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
