#pragma once

#include <stddef.h>
#include <stdint.h>

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGEventTypes.h>
#include <IOKit/IOTypes.h>
#include <ptrcheck.h>

#include "weak_symbol.h"

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { cgs_event_dock_control CF_SWIFT_NAME(kCGSEventDockControl) = 30 };

enum : uint32_t {
    cg_event_gesture_hid_type CF_SWIFT_NAME(kCGEventGestureHIDType) = 110,
        cg_event_gesture_swipe_motion CF_SWIFT_NAME(kCGEventGestureSwipeMotion) = 123, cg_event_gesture_phase CF_SWIFT_NAME(kCGEventGesturePhase) = 132 };

enum : int64_t { iohid_event_type_dock_swipe CF_SWIFT_NAME(kIOHIDEventTypeDockSwipe) = 23 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct CF_BRIDGED_TYPE(id) mt_device* mt_device_ref CF_SWIFT_NAME(MTDevice) CF_SWIFT_SENDABLE;
typedef struct CF_BRIDGED_TYPE(id) mt_actuator* mt_actuator_ref CF_SWIFT_NAME(MTActuator) CF_SWIFT_SENDABLE;
typedef struct CF_BRIDGED_TYPE(id) hid_event* hid_event_ref CF_SWIFT_NAME(HIDEventReference);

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

typedef int32_t (*mt_contact_frame_callback)(
    mt_device_ref device, const mt_touch* __counted_by_or_null(count) _Nullable CF_NOESCAPE touches, int32_t count, double timestamp, uint64_t frame, void* _Nullable refcon);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EVENTS]

SPI_WEAK_IMPORT(CF_RETURNS_RETAINED hid_event_ref _Nullable, cg_event_copy_iohid_event, CGEventCopyIOHIDEvent, CGEventRef event) CF_SWIFT_NAME(copyHIDEvent(of:));
SPI_WEAK_IMPORT(uint64_t, iohid_event_get_sender_id, IOHIDEventGetSenderID, hid_event_ref event) CF_SWIFT_NAME(getter:HIDEventReference.senderID(self:));

[[gnu::nothrow]] CF_SWIFT_NAME(HIDEventReference.isAvailable()) static inline bool hid_event_is_available(void) {
    return &cg_event_copy_iohid_event != nullptr && &iohid_event_get_sender_id != nullptr;
}

// --- [DEVICES]

SPI_WEAK_IMPORT(CF_RETURNS_RETAINED CFArrayRef _Nullable, mt_device_create_list, MTDeviceCreateList, void) CF_SWIFT_NAME(MTDevice.copyList());
SPI_WEAK_IMPORT(CF_RETURNS_RETAINED mt_device_ref _Nullable, mt_device_create_from_device_id, MTDeviceCreateFromDeviceID, uint64_t device_id) CF_SWIFT_NAME(MTDevice.init(deviceID:));
SPI_WEAK_IMPORT(int32_t, mt_device_get_device_id, MTDeviceGetDeviceID, mt_device_ref device, uint64_t* device_id) CF_SWIFT_NAME(MTDevice.getDeviceID(self:_:));
SPI_WEAK_IMPORT(bool, mt_device_is_built_in, MTDeviceIsBuiltIn, mt_device_ref device) CF_SWIFT_NAME(getter:MTDevice.isBuiltIn(self:));
SPI_WEAK_IMPORT(bool, mt_device_supports_force, MTDeviceSupportsForce, mt_device_ref device) CF_SWIFT_NAME(getter:MTDevice.supportsForce(self:));
SPI_WEAK_IMPORT(io_service_t, mt_device_get_service, MTDeviceGetService, mt_device_ref device) CF_SWIFT_NAME(getter:MTDevice.service(self:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canList()) static inline bool mt_device_can_list(void) {
    return &mt_device_create_list != nullptr && &mt_device_get_device_id != nullptr && &mt_device_is_built_in != nullptr && &mt_device_supports_force != nullptr;
}

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canOpen()) static inline bool mt_device_can_open(void) { return &mt_device_create_from_device_id != nullptr; }

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canReadService()) static inline bool mt_device_can_read_service(void) { return &mt_device_get_service != nullptr; }

// --- [STREAMING]

SPI_WEAK_IMPORT(int32_t, mt_device_start, MTDeviceStart, mt_device_ref device, int32_t mode) CF_SWIFT_NAME(MTDevice.start(self:mode:));
SPI_WEAK_IMPORT(int32_t, mt_device_stop, MTDeviceStop, mt_device_ref device) CF_SWIFT_NAME(MTDevice.stop(self:));
SPI_WEAK_IMPORT(bool, mt_device_is_running, MTDeviceIsRunning, mt_device_ref device) CF_SWIFT_NAME(getter:MTDevice.isRunning(self:));

SPI_WEAK_IMPORT(bool, mt_register_contact_frame_callback_with_refcon, MTRegisterContactFrameCallbackWithRefcon, mt_device_ref device, mt_contact_frame_callback callback, void* _Nullable refcon)
CF_SWIFT_NAME(MTDevice.register(self:_:context:));

SPI_WEAK_IMPORT(bool, mt_unregister_contact_frame_callback, MTUnregisterContactFrameCallback, mt_device_ref device, mt_contact_frame_callback callback) CF_SWIFT_NAME(MTDevice.unregister(self:_:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTDevice.canStream()) static inline bool mt_device_can_stream(void) {
    return &mt_device_is_running != nullptr && &mt_register_contact_frame_callback_with_refcon != nullptr && &mt_device_start != nullptr && &mt_device_stop != nullptr
           && &mt_unregister_contact_frame_callback != nullptr;
}

// --- [ACTUATORS]

SPI_WEAK_IMPORT(CF_RETURNS_RETAINED mt_actuator_ref _Nullable, mt_actuator_create_from_device_id, MTActuatorCreateFromDeviceID, uint64_t device_id) CF_SWIFT_NAME(MTActuator.init(deviceID:));
SPI_WEAK_IMPORT(int32_t, mt_actuator_open, MTActuatorOpen, mt_actuator_ref actuator) CF_SWIFT_NAME(MTActuator.open(self:));

SPI_WEAK_IMPORT(int32_t, mt_actuator_actuate, MTActuatorActuate, mt_actuator_ref actuator, int32_t actuation_id, uint32_t flags, float intensity, float duration)
CF_SWIFT_NAME(MTActuator.actuate(self:_:flags:intensity:duration:));

SPI_WEAK_IMPORT(int32_t, mt_actuator_close, MTActuatorClose, mt_actuator_ref actuator) CF_SWIFT_NAME(MTActuator.close(self:));

[[gnu::nothrow]] CF_SWIFT_NAME(MTActuator.isAvailable()) static inline bool mt_actuator_is_available(void) {
    return &mt_actuator_create_from_device_id != nullptr && &mt_actuator_open != nullptr && &mt_actuator_actuate != nullptr && &mt_actuator_close != nullptr;
}

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
