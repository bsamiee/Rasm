#pragma once

#include <stdint.h>

#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGEventTypes.h>
#include <IOKit/hidsystem/IOLLEvent.h>

#include "weak_symbol.h"

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __swift__
enum CGEventType : uint32_t;
enum CGEventField : uint32_t;
#endif

typedef struct CF_BRIDGED_TYPE(id) hid_event* hid_event_ref CF_SWIFT_NAME(HIDEventReference);

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __cplusplus
#define QUARTZ_EVENT_MEMBER(kind, name, member, value) \
    static const CGEvent##kind name CF_SWIFT_NAME(CGEvent##kind.member) = CGEvent##kind { value }
#else
#define QUARTZ_EVENT_MEMBER(kind, name, member, value) static const CGEvent##kind name CF_SWIFT_NAME(CGEvent##kind.member) = (CGEvent##kind)(value)
#endif

QUARTZ_EVENT_MEMBER(Type, cgs_event_zoom, zoom, NX_ZOOM);
QUARTZ_EVENT_MEMBER(Type, cgs_event_gesture, gesture, 29);
QUARTZ_EVENT_MEMBER(Type, cgs_event_dock_control, dockControl, 30);
QUARTZ_EVENT_MEMBER(Type, cgs_event_fluid_touch_gesture, fluidTouchGesture, 31);

QUARTZ_EVENT_MEMBER(Field, cg_event_source_sender_id, eventSourceSenderID, 87);
QUARTZ_EVENT_MEMBER(Field, cg_scroll_wheel_event_is_direction_inverted_from_device, scrollWheelEventIsDirectionInvertedFromDevice, 137);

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
QUARTZ_EVENT_MEMBER(Field, cg_event_scroll_gesture_flag_bits, scrollGestureFlagBits, 135);
QUARTZ_EVENT_MEMBER(Field, cg_event_swipe_gesture_flag_bits, swipeGestureFlagBits, 136);
QUARTZ_GESTURE_FIELD(flavor, Flavor, 138);
QUARTZ_GESTURE_FIELD(zoom_delta_x, ZoomDeltaX, 139);
QUARTZ_GESTURE_FIELD(zoom_delta_y, ZoomDeltaY, 140);
QUARTZ_GESTURE_FIELD(progress, Progress, 142);
QUARTZ_GESTURE_FIELD(stage, Stage, 143);
QUARTZ_GESTURE_FIELD(behavior, Behavior, 144);
QUARTZ_EVENT_MEMBER(Field, cg_event_transition_progress, transitionProgress, 147);
QUARTZ_EVENT_MEMBER(Field, cg_event_stage_pressure, stagePressure, 148);

#undef QUARTZ_GESTURE_FIELD
#undef QUARTZ_EVENT_MEMBER

#define IOHID_EVENT_TYPE(name, symbol, value) iohid_event_type_##name CF_SWIFT_NAME(kIOHIDEventType##symbol) = value

enum : int64_t {
    IOHID_EVENT_TYPE(translation, Translation, 4),
    IOHID_EVENT_TYPE(rotation, Rotation, 5),
    IOHID_EVENT_TYPE(scroll, Scroll, 6),
    IOHID_EVENT_TYPE(scale, Scale, 7),
    IOHID_EVENT_TYPE(zoom, Zoom, 8),
    IOHID_EVENT_TYPE(velocity, Velocity, 9),
    IOHID_EVENT_TYPE(navigation_swipe, NavigationSwipe, 16),
    IOHID_EVENT_TYPE(zoom_toggle, ZoomToggle, 22),
    IOHID_EVENT_TYPE(dock_swipe, DockSwipe, 23),
    IOHID_EVENT_TYPE(fluid_touch_gesture, FluidTouchGesture, 27),
    IOHID_EVENT_TYPE(boundary_scroll, BoundaryScroll, 28),
    IOHID_EVENT_TYPE(force, Force, 32),
    IOHID_EVENT_TYPE(motion_gesture, MotionGesture, 34),
    IOHID_EVENT_TYPE(generic_gesture, GenericGesture, 39),
    IOHID_EVENT_TYPE(force_stage, ForceStage, 41),
    cg_hid_event_type_gesture_started CF_SWIFT_NAME(kCGHIDEventTypeGestureStarted) = 61, cg_hid_event_type_gesture_ended CF_SWIFT_NAME(kCGHIDEventTypeGestureEnded) = 62 };

#undef IOHID_EVENT_TYPE

typedef enum [[clang::enum_extensibility(closed)]] CF_SWIFT_NAME(HIDScrollAxis) hid_scroll_axis : uint32_t {
    hid_scroll_axis_horizontal CF_SWIFT_NAME(horizontal) = iohid_event_type_scroll * (1U << 16U),
        hid_scroll_axis_vertical CF_SWIFT_NAME(vertical), hid_scroll_axis_depth CF_SWIFT_NAME(depth) } hid_scroll_axis;

// --- [OPERATIONS] ----------------------------------------------------------------------

SPI_WEAK_IMPORT(CF_RETURNS_RETAINED hid_event_ref _Nullable, cg_event_copy_iohid_event, CGEventCopyIOHIDEvent, CGEventRef event) CF_SWIFT_NAME(copyHIDEvent(of:));
SPI_WEAK_IMPORT(uint64_t, iohid_event_get_sender_id, IOHIDEventGetSenderID, hid_event_ref event) CF_SWIFT_NAME(getter:HIDEventReference.senderID(self:));

[[gnu::nothrow]] CF_SWIFT_NAME(HIDEventReference.isAvailable()) static inline bool hid_event_is_available(void) {
    return &cg_event_copy_iohid_event != nullptr && &iohid_event_get_sender_id != nullptr;
}

SPI_WEAK_IMPORT(double, iohid_event_get_float_value, IOHIDEventGetFloatValue, hid_event_ref event, hid_scroll_axis axis) CF_SWIFT_NAME(HIDEventReference.scrollDelta(self:on:));
SPI_WEAK_IMPORT(void, iohid_event_set_float_value, IOHIDEventSetFloatValue, hid_event_ref event, hid_scroll_axis axis, double value) CF_SWIFT_NAME(HIDEventReference.setScrollDelta(self:on:to:));

[[gnu::nothrow]] CF_SWIFT_NAME(HIDEventReference.canRewriteScroll()) static inline bool hid_event_can_rewrite_scroll(void) {
    return &cg_event_copy_iohid_event != nullptr && &iohid_event_get_float_value != nullptr && &iohid_event_set_float_value != nullptr;
}

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
