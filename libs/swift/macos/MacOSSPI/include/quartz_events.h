#pragma once

#include <stdint.h>

#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGEventTypes.h>
#include <IOKit/hidsystem/IOLLEvent.h>
#include <os/base.h>

#include "hid_system.h"

#ifdef __OBJC__
#import <AppKit/NSEvent.h>
#endif

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __swift__
enum CGEventField : uint32_t;
enum CGEventType : uint32_t;
typedef struct CF_BRIDGED_TYPE(id) __CGEvent* CGEventRef;
#endif

enum : int64_t { cg_hid_event_type_gesture_started OS_SWIFT_NAME(kCGHIDEventTypeGestureStarted) = 61, cg_hid_event_type_gesture_ended OS_SWIFT_NAME(kCGHIDEventTypeGestureEnded) = 62 };

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __cplusplus
#define QUARTZ_EVENT_MEMBER(kind, name, member, value) \
    static const CGEvent##kind name CF_SWIFT_NAME(CGEvent##kind.member) = CGEvent##kind { value }
#else
#define QUARTZ_EVENT_MEMBER(kind, name, member, value) static const CGEvent##kind name CF_SWIFT_NAME(CGEvent##kind.member) = (CGEvent##kind)(value)
#endif

// --- [EVENT_TYPES]

#ifdef __OBJC__
QUARTZ_EVENT_MEMBER(Type, cg_event_appkit_defined, appKitDefined, NSEventTypeAppKitDefined);
QUARTZ_EVENT_MEMBER(Type, cg_event_gesture, gesture, NSEventTypeGesture);
#endif

QUARTZ_EVENT_MEMBER(Type, cg_event_zoom, zoom, NX_ZOOM);
QUARTZ_EVENT_MEMBER(Type, cg_event_dock_control, dockControl, 30);
QUARTZ_EVENT_MEMBER(Type, cg_event_fluid_touch_gesture, fluidTouchGesture, 31);

// --- [EVENT_FIELDS]

QUARTZ_EVENT_MEMBER(Field, cg_event_window_number, windowNumber, 51);
QUARTZ_EVENT_MEMBER(Field, cg_event_subtype, eventSubtype, 83);
QUARTZ_EVENT_MEMBER(Field, cg_event_source_sender_id, eventSourceSenderID, 87);
QUARTZ_EVENT_MEMBER(Field, cg_event_scroll_gesture_flag_bits, scrollGestureFlagBits, 135);
QUARTZ_EVENT_MEMBER(Field, cg_event_swipe_gesture_flag_bits, swipeGestureFlagBits, 136);
QUARTZ_EVENT_MEMBER(Field, cg_scroll_wheel_event_is_direction_inverted_from_device, scrollWheelEventIsDirectionInvertedFromDevice, 137);
QUARTZ_EVENT_MEMBER(Field, cg_event_transition_progress, transitionProgress, 147);
QUARTZ_EVENT_MEMBER(Field, cg_event_stage_pressure, stagePressure, 148);

#define QUARTZ_GESTURE_FIELD(name, member, value) QUARTZ_EVENT_MEMBER(Field, cg_event_gesture_##name, gesture##member, value)

QUARTZ_GESTURE_FIELD(hid_type, HIDType, 110);
QUARTZ_GESTURE_FIELD(is_preflight, IsPreflight, 111);
QUARTZ_GESTURE_FIELD(zoom_value, ZoomValue, 113);
QUARTZ_GESTURE_FIELD(rotation_value, RotationValue, 114);
QUARTZ_GESTURE_FIELD(swipe_value, SwipeValue, 115);
QUARTZ_GESTURE_FIELD(preflight_progress, PreflightProgress, 116);
QUARTZ_GESTURE_FIELD(start_end_series_type, StartEndSeriesType, 117);
QUARTZ_GESTURE_FIELD(scroll_x, ScrollX, 118);
QUARTZ_GESTURE_FIELD(scroll_y, ScrollY, 119);
QUARTZ_GESTURE_FIELD(scroll_z, ScrollZ, 120);
QUARTZ_GESTURE_FIELD(swipe_motion, SwipeMotion, 123);
QUARTZ_GESTURE_FIELD(swipe_progress, SwipeProgress, 124);
QUARTZ_GESTURE_FIELD(swipe_position_x, SwipePositionX, 125);
QUARTZ_GESTURE_FIELD(swipe_position_y, SwipePositionY, 126);
QUARTZ_GESTURE_FIELD(swipe_velocity_x, SwipeVelocityX, 129);
QUARTZ_GESTURE_FIELD(swipe_velocity_y, SwipeVelocityY, 130);
QUARTZ_GESTURE_FIELD(swipe_velocity_z, SwipeVelocityZ, 131);
QUARTZ_GESTURE_FIELD(phase, Phase, 132);
QUARTZ_GESTURE_FIELD(mask, Mask, 133);
QUARTZ_GESTURE_FIELD(swipe_mask, SwipeMask, 134);
QUARTZ_GESTURE_FIELD(flavor, Flavor, 138);
QUARTZ_GESTURE_FIELD(zoom_delta_x, ZoomDeltaX, 139);
QUARTZ_GESTURE_FIELD(zoom_delta_y, ZoomDeltaY, 140);
QUARTZ_GESTURE_FIELD(progress, Progress, 142);
QUARTZ_GESTURE_FIELD(stage, Stage, 143);
QUARTZ_GESTURE_FIELD(behavior, Behavior, 144);

#undef QUARTZ_GESTURE_FIELD
#undef QUARTZ_EVENT_MEMBER

// --- [OPERATIONS] ----------------------------------------------------------------------

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(CGEvent.copyHIDEvent(self:)) static inline CF_RETURNS_RETAINED hid_event_ref _Nullable cg_event_copy_hid_event(CGEventRef event) {
    extern OS_WEAK_IMPORT OS_NOTHROW CF_RETURNS_RETAINED hid_event_ref _Nullable CGEventCopyIOHIDEvent(CGEventRef event);
    return &CGEventCopyIOHIDEvent != nullptr ? CGEventCopyIOHIDEvent(event) : nullptr;
}

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
