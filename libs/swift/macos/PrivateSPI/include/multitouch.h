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

typedef struct CF_BRIDGED_TYPE(id) mt_device* mt_device_ref CF_SWIFT_NAME(MTDevice) CF_SWIFT_SENDABLE;
typedef struct CF_BRIDGED_TYPE(id) mt_actuator* mt_actuator_ref CF_SWIFT_NAME(MTActuator) CF_SWIFT_SENDABLE;
typedef struct CF_BRIDGED_TYPE(id) __IOHIDEvent* hid_event_ref CF_SWIFT_NAME(HIDEventReference);

// --- [MODELS] --------------------------------------------------------------------------

typedef struct CF_SWIFT_NAME(MTPoint) mt_point {
    float x;
    float y;
} mt_point;

typedef struct CF_SWIFT_NAME(MTVector) mt_vector {
    mt_point position;
    mt_point velocity;
} mt_vector;

typedef struct CF_SWIFT_NAME(MTTouch) mt_touch {
    int32_t frame;
    double timestamp;
    int32_t path_index;
    int32_t state;
    int32_t finger_id;
    int32_t hand_id;
    mt_vector normalized;
    float z_total;
    int32_t field9;
    float angle;
    float major_axis;
    float minor_axis;
    mt_vector absolute;
    int32_t field14;
    int32_t field15;
    float z_density;
} mt_touch;

#define MT_TOUCH_LAYOUT(X) X(path_index, 16) X(state, 20) X(finger_id, 24) X(normalized, 32) X(z_total, 48) X(angle, 56) X(major_axis, 60) X(minor_axis, 64) X(z_density, 92)
#define MT_TOUCH_OFFSET(member, offset) static_assert(offsetof(mt_touch, member) == (offset), #member " offset");
MT_TOUCH_LAYOUT(MT_TOUCH_OFFSET)
#undef MT_TOUCH_OFFSET
#undef MT_TOUCH_LAYOUT
static_assert(sizeof(mt_touch) == 96, "mt_touch size");

// The macOS 27.2.1 arm64e dispatcher copies 96-byte records, counts with a
// 32-bit accumulator and forwards the 64-bit frame sequence unchanged.
typedef int32_t (*mt_contact_frame_callback)(
    mt_device_ref device, const mt_touch* __counted_by_or_null(count) _Nullable CF_NOESCAPE touches, int32_t count, double timestamp, uint64_t frame, void* _Nullable refcon)
    CF_SWIFT_NAME(MTContactFrameCallback);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [EVENT_SOURCE]

SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED hid_event_ref _Nullable, CGEventCopyIOHIDEvent, CGEventRef event);
SPI_WEAK_FUNCTION(uint64_t, IOHIDEventGetSenderID, hid_event_ref event);

// --- [DEVICES]

SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED CFArrayRef _Nullable, MTDeviceCreateList, void);
SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED mt_device_ref _Nullable, MTDeviceCreateFromDeviceID, uint64_t device_id);
SPI_WEAK_FUNCTION(int32_t, MTDeviceGetDeviceID, mt_device_ref device, uint64_t* device_id);
SPI_WEAK_FUNCTION(bool, MTDeviceIsBuiltIn, mt_device_ref device);
SPI_WEAK_FUNCTION(io_service_t, MTDeviceGetService, mt_device_ref device);
SPI_WEAK_FUNCTION(int32_t, MTDeviceStart, mt_device_ref device, int32_t mode);
SPI_WEAK_FUNCTION(int32_t, MTDeviceStop, mt_device_ref device);
SPI_WEAK_FUNCTION(bool, MTDeviceIsRunning, mt_device_ref device);
// On macOS 27.2.1 arm64e these functions return 0 or 1 and share the refcon callback table.
SPI_WEAK_FUNCTION(bool, MTRegisterContactFrameCallbackWithRefcon, mt_device_ref device, mt_contact_frame_callback callback, void* _Nullable refcon);
SPI_WEAK_FUNCTION(bool, MTUnregisterContactFrameCallback, mt_device_ref device, mt_contact_frame_callback callback);

// --- [ACTUATOR]

SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED mt_actuator_ref _Nullable, MTActuatorCreateFromDeviceID, uint64_t device_id);
SPI_WEAK_FUNCTION(int32_t, MTActuatorOpen, mt_actuator_ref actuator);
SPI_WEAK_FUNCTION(int32_t, MTActuatorActuate, mt_actuator_ref actuator, int32_t actuation_id, uint32_t flags, float intensity, float duration);
SPI_WEAK_FUNCTION(int32_t, MTActuatorClose, mt_actuator_ref actuator);

CF_IMPLICIT_BRIDGING_DISABLED
#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
