#pragma once

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGEventTypes.h>
#include <IOKit/IOTypes.h>
#include <ptrcheck.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "weak_symbol.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin
CF_IMPLICIT_BRIDGING_ENABLED

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct CF_BRIDGED_TYPE(id) mt_device* mt_device_ref CF_SWIFT_SENDABLE;
typedef struct CF_BRIDGED_TYPE(id) mt_actuator* mt_actuator_ref CF_SWIFT_SENDABLE;
typedef struct CF_BRIDGED_TYPE(id) hid_event* hid_event_ref;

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

#define MT_TOUCH_LAYOUT(X) X(path_index, 16) X(state, 20) X(finger_id, 24) X(normalized, 32) X(z_total, 48) X(force, 52) X(angle, 56) X(major_axis, 60) X(minor_axis, 64) X(z_density, 92)
#define MT_TOUCH_OFFSET(member, offset) static_assert(offsetof(mt_touch, member) == (offset), #member " offset");
MT_TOUCH_LAYOUT(MT_TOUCH_OFFSET)
#undef MT_TOUCH_OFFSET
#undef MT_TOUCH_LAYOUT
static_assert(sizeof(mt_touch) == 96, "mt_touch size");

typedef int32_t (*mt_contact_frame_callback)(
    mt_device_ref device, const mt_touch* __counted_by_or_null(count) _Nullable CF_NOESCAPE touches, int32_t count, double timestamp, uint64_t frame, void* _Nullable refcon);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EVENTS]

SPI_WEAK_IMPORT(CF_RETURNS_RETAINED hid_event_ref _Nullable, cg_event_copy_iohid_event, CGEventCopyIOHIDEvent, CGEventRef event);
SPI_WEAK_IMPORT(uint64_t, iohid_event_get_sender_id, IOHIDEventGetSenderID, hid_event_ref event);

[[gnu::nothrow]] static inline bool hid_event_is_available(void) { return &cg_event_copy_iohid_event != nullptr && &iohid_event_get_sender_id != nullptr; }

// --- [DEVICES]

SPI_WEAK_IMPORT(CF_RETURNS_RETAINED CFArrayRef _Nullable, mt_device_create_list, MTDeviceCreateList, void);
SPI_WEAK_IMPORT(CF_RETURNS_RETAINED mt_device_ref _Nullable, mt_device_create_from_device_id, MTDeviceCreateFromDeviceID, uint64_t device_id);
SPI_WEAK_IMPORT(int32_t, mt_device_get_device_id, MTDeviceGetDeviceID, mt_device_ref device, uint64_t* device_id);
SPI_WEAK_IMPORT(bool, mt_device_is_built_in, MTDeviceIsBuiltIn, mt_device_ref device);
SPI_WEAK_IMPORT(bool, mt_device_supports_force, MTDeviceSupportsForce, mt_device_ref device);
SPI_WEAK_IMPORT(io_service_t, mt_device_get_service, MTDeviceGetService, mt_device_ref device);
SPI_WEAK_IMPORT(int32_t, mt_device_start, MTDeviceStart, mt_device_ref device, int32_t mode);
SPI_WEAK_IMPORT(int32_t, mt_device_stop, MTDeviceStop, mt_device_ref device);
SPI_WEAK_IMPORT(bool, mt_device_is_running, MTDeviceIsRunning, mt_device_ref device);
SPI_WEAK_IMPORT(bool, mt_register_contact_frame_callback_with_refcon, MTRegisterContactFrameCallbackWithRefcon, mt_device_ref device, mt_contact_frame_callback callback, void* _Nullable refcon);
SPI_WEAK_IMPORT(bool, mt_unregister_contact_frame_callback, MTUnregisterContactFrameCallback, mt_device_ref device, mt_contact_frame_callback callback);

[[gnu::nothrow]] static inline bool mt_device_is_available(void) {
    return &mt_device_create_list != nullptr && &mt_device_create_from_device_id != nullptr && &mt_device_get_device_id != nullptr && &mt_device_is_built_in != nullptr
           && &mt_device_supports_force != nullptr && &mt_device_get_service != nullptr && &mt_device_start != nullptr && &mt_device_stop != nullptr && &mt_device_is_running != nullptr
           && &mt_register_contact_frame_callback_with_refcon != nullptr && &mt_unregister_contact_frame_callback != nullptr;
}

// --- [ACTUATORS]

SPI_WEAK_IMPORT(CF_RETURNS_RETAINED mt_actuator_ref _Nullable, mt_actuator_create_from_device_id, MTActuatorCreateFromDeviceID, uint64_t device_id);
SPI_WEAK_IMPORT(int32_t, mt_actuator_open, MTActuatorOpen, mt_actuator_ref actuator);
SPI_WEAK_IMPORT(int32_t, mt_actuator_actuate, MTActuatorActuate, mt_actuator_ref actuator, int32_t actuation_id, uint32_t flags, float intensity, float duration);
SPI_WEAK_IMPORT(int32_t, mt_actuator_close, MTActuatorClose, mt_actuator_ref actuator);

[[gnu::nothrow]] static inline bool mt_actuator_is_available(void) {
    return &mt_actuator_create_from_device_id != nullptr && &mt_actuator_open != nullptr && &mt_actuator_actuate != nullptr && &mt_actuator_close != nullptr;
}

CF_IMPLICIT_BRIDGING_DISABLED
#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
