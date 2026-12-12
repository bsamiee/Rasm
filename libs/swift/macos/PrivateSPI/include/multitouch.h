#pragma once

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <IOKit/IOTypes.h>
#include <assert.h>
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

typedef struct CF_BRIDGED_TYPE(id) MTDeviceObject* MTDeviceRef CF_SWIFT_SENDABLE;
typedef struct CF_BRIDGED_TYPE(id) MTActuatorObject* MTActuatorRef CF_SWIFT_SENDABLE;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct MTPoint {
    float x;
    float y;
} MTPoint;

typedef struct MTVector {
    MTPoint position;
    MTPoint velocity;
} MTVector;

typedef struct MTTouch {
    int32_t frame;
    double timestamp;
    int32_t path_index;
    int32_t state;
    int32_t finger_id;
    int32_t hand_id;
    MTVector normalized;
    float z_total;
    int32_t field9;
    float angle;
    float major_axis;
    float minor_axis;
    MTVector absolute;
    int32_t field14;
    int32_t field15;
    float z_density;
} MTTouch;

#define MT_TOUCH_LAYOUT(X) X(path_index, 16) X(state, 20) X(finger_id, 24) X(normalized, 32) X(z_total, 48) X(angle, 56) X(major_axis, 60) X(minor_axis, 64) X(z_density, 92)
#define MT_TOUCH_OFFSET(member, offset) static_assert(offsetof(MTTouch, member) == (offset), #member " offset");
MT_TOUCH_LAYOUT(MT_TOUCH_OFFSET)
#undef MT_TOUCH_OFFSET
#undef MT_TOUCH_LAYOUT
static_assert(sizeof(MTTouch) == 96, "MTTouch size");

// The macOS 27.2.1 arm64e dispatcher copies 96-byte records, counts with a
// 32-bit accumulator and forwards the 64-bit frame sequence unchanged.
typedef int32_t (*MTContactFrameCallback)(MTDeviceRef device, const MTTouch* _Nullable touches, int32_t count, double timestamp, uint64_t frame, void* _Nullable refcon);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEVICES]

SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED CFArrayRef _Nullable, MTDeviceCreateList, void);
SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED MTDeviceRef _Nullable, MTDeviceCreateFromDeviceID, uint64_t device_id);
SPI_WEAK_FUNCTION(int32_t, MTDeviceGetDeviceID, MTDeviceRef device, uint64_t* device_id);
SPI_WEAK_FUNCTION(bool, MTDeviceIsBuiltIn, MTDeviceRef device);
SPI_WEAK_FUNCTION(io_service_t, MTDeviceGetService, MTDeviceRef device);
SPI_WEAK_FUNCTION(int32_t, MTDeviceStart, MTDeviceRef device, int32_t mode);
SPI_WEAK_FUNCTION(int32_t, MTDeviceStop, MTDeviceRef device);
SPI_WEAK_FUNCTION(bool, MTDeviceIsRunning, MTDeviceRef device);
// On macOS 27.2.1 arm64e these functions return 0 or 1 and share the refcon callback table.
SPI_WEAK_FUNCTION(bool, MTRegisterContactFrameCallbackWithRefcon, MTDeviceRef device, MTContactFrameCallback callback, void* _Nullable refcon);
SPI_WEAK_FUNCTION(bool, MTUnregisterContactFrameCallback, MTDeviceRef device, MTContactFrameCallback callback);

// --- [ACTUATOR]

SPI_WEAK_FUNCTION(CF_RETURNS_RETAINED MTActuatorRef _Nullable, MTActuatorCreateFromDeviceID, uint64_t device_id);
SPI_WEAK_FUNCTION(int32_t, MTActuatorOpen, MTActuatorRef actuator);
SPI_WEAK_FUNCTION(int32_t, MTActuatorActuate, MTActuatorRef actuator, int32_t actuation_id, uint32_t flags, float intensity, float duration);
SPI_WEAK_FUNCTION(int32_t, MTActuatorClose, MTActuatorRef actuator);

CF_IMPLICIT_BRIDGING_DISABLED
#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
