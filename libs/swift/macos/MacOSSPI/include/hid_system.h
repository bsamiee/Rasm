#pragma once

#include <stdint.h>

#include <CoreFoundation/CFAvailability.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFString.h>
#include <CoreGraphics/CGError.h>
#include <IOKit/hidsystem/IOHIDEventSystemClient.h>
#include <IOKit/hidsystem/IOHIDServiceClient.h>
#include <dispatch/dispatch.h>
#include <os/base.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [VALUES] --------------------------------------------------------------------------

#define kIOConsoleUsersKey "IOConsoleUsers"

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __swift__
typedef struct CF_BRIDGED_TYPE(id) __IOHIDEventSystemClient* IOHIDEventSystemClientRef;
#endif

typedef struct CF_BRIDGED_TYPE(id) hid_event* hid_event_ref CF_SWIFT_NAME(HIDEventReference);

typedef CF_ENUM(int32_t, iohid_event_system_client_type) {
    iohid_event_system_client_type_admin = 0,
    iohid_event_system_client_type_monitor = 1,
    iohid_event_system_client_type_passive = 2,
    iohid_event_system_client_type_rate_controlled OS_SWIFT_NAME(rateControlled) = 3,
    iohid_event_system_client_type_simple = 4
} CF_SWIFT_NAME(IOHIDEventSystemClientType);

#define HID_EVENT_TYPE(name, stem, code) iohid_event_type_##name OS_SWIFT_NAME(kIOHIDEventType##stem) = (code)

enum : int64_t {
    HID_EVENT_TYPE(translation, Translation, 4),
    HID_EVENT_TYPE(rotation, Rotation, 5),
    HID_EVENT_TYPE(scroll, Scroll, 6),
    HID_EVENT_TYPE(scale, Scale, 7),
    HID_EVENT_TYPE(zoom, Zoom, 8),
    HID_EVENT_TYPE(velocity, Velocity, 9),
    HID_EVENT_TYPE(navigation_swipe, NavigationSwipe, 16),
    HID_EVENT_TYPE(zoom_toggle, ZoomToggle, 22),
    HID_EVENT_TYPE(dock_swipe, DockSwipe, 23),
    HID_EVENT_TYPE(fluid_touch_gesture, FluidTouchGesture, 27),
    HID_EVENT_TYPE(boundary_scroll, BoundaryScroll, 28),
    HID_EVENT_TYPE(force, Force, 32),
    HID_EVENT_TYPE(motion_gesture, MotionGesture, 34),
    HID_EVENT_TYPE(generic_gesture, GenericGesture, 39),
    HID_EVENT_TYPE(force_stage, ForceStage, 41)
};

#undef HID_EVENT_TYPE

typedef CF_CLOSED_ENUM(uint32_t, hid_scroll_axis) { hid_scroll_axis_horizontal = iohid_event_type_scroll * (1U << 16U), hid_scroll_axis_vertical, hid_scroll_axis_depth } CF_SWIFT_NAME(HIDScrollAxis);

typedef void (*iohid_property_changed_callback)(void* _Nullable target, void* _Nullable context, CFStringRef property, CFTypeRef _Nullable value)
    CF_SWIFT_NAME(IOHIDEventSystemClientPropertyChangedCallback);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CLIENTS]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(IOHIDEventSystemClient.init(allocator:type:attributes:)) static inline CF_RETURNS_RETAINED IOHIDEventSystemClientRef
    _Nullable iohid_event_system_client_create(CFAllocatorRef _Nullable allocator, iohid_event_system_client_type type, CFDictionaryRef _Nullable attributes) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(iohid_event_system_client_create) IOHIDEventSystemClientCreateWithType CF_RETURNS_RETAINED;
    return &IOHIDEventSystemClientCreateWithType != nullptr ? IOHIDEventSystemClientCreateWithType(allocator, type, attributes) : nullptr;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(IOHIDEventSystemClient.copyService(self:registryID:)) static inline CF_RETURNS_RETAINED IOHIDServiceClientRef
    _Nullable iohid_event_system_client_copy_service(IOHIDEventSystemClientRef client, uint64_t registry_id) {
    extern OS_WEAK_IMPORT OS_NOTHROW __typeof__(iohid_event_system_client_copy_service) IOHIDEventSystemClientCopyServiceForRegistryID CF_RETURNS_RETAINED;
    return &IOHIDEventSystemClientCopyServiceForRegistryID != nullptr ? IOHIDEventSystemClientCopyServiceForRegistryID(client, registry_id) : nullptr;
}

// --- [OBSERVATION]

extern OS_WEAK_IMPORT OS_NOTHROW void IOHIDEventSystemClientRegisterPropertyChangedCallback(
    IOHIDEventSystemClientRef client, CFStringRef property, iohid_property_changed_callback callback, void* _Nullable target, void* _Nullable context)
    CF_SWIFT_NAME(IOHIDEventSystemClient.registerPropertyChangedCallback(self:_:callback:target:context:));
extern OS_WEAK_IMPORT OS_NOTHROW void IOHIDEventSystemClientUnregisterPropertyChangedCallback(
    IOHIDEventSystemClientRef client, CFStringRef property, iohid_property_changed_callback callback, void* _Nullable target, void* _Nullable context)
    CF_SWIFT_NAME(IOHIDEventSystemClient.unregisterPropertyChangedCallback(self:_:callback:target:context:));
extern OS_WEAK_IMPORT OS_NOTHROW void IOHIDEventSystemClientScheduleWithDispatchQueue(IOHIDEventSystemClientRef client, dispatch_queue_t queue)
    CF_SWIFT_NAME(IOHIDEventSystemClient.schedule(self:on:));
extern OS_WEAK_IMPORT OS_NOTHROW void IOHIDEventSystemClientUnscheduleFromDispatchQueue(IOHIDEventSystemClientRef client, dispatch_queue_t queue)
    CF_SWIFT_NAME(IOHIDEventSystemClient.unschedule(self:from:));

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(IOHIDEventSystemClient.canObserveProperties()) static inline bool iohid_event_system_client_can_observe(void) {
    return &IOHIDEventSystemClientRegisterPropertyChangedCallback != nullptr && &IOHIDEventSystemClientUnregisterPropertyChangedCallback != nullptr
           && &IOHIDEventSystemClientScheduleWithDispatchQueue != nullptr && &IOHIDEventSystemClientUnscheduleFromDispatchQueue != nullptr;
}

// --- [EVENTS]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(HIDEventReference.getSenderID(self:_:)) static inline CGError hid_event_get_sender_id(hid_event_ref event, uint64_t* CF_NOESCAPE value) {
    extern OS_WEAK_IMPORT OS_NOTHROW uint64_t IOHIDEventGetSenderID(hid_event_ref event);
    const bool available = &IOHIDEventGetSenderID != nullptr;
    *value = available ? IOHIDEventGetSenderID(event) : 0;
    return available ? kCGErrorSuccess : kCGErrorNotImplemented;
}

extern OS_WEAK_IMPORT OS_NOTHROW double IOHIDEventGetFloatValue(hid_event_ref event, hid_scroll_axis axis) CF_REFINED_FOR_SWIFT;
extern OS_WEAK_IMPORT OS_NOTHROW void IOHIDEventSetFloatValue(hid_event_ref event, hid_scroll_axis axis, double value) CF_REFINED_FOR_SWIFT;

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(getter:HIDEventReference.canRewriteScroll()) static inline bool hid_event_can_rewrite_scroll(void) {
    return &IOHIDEventGetFloatValue != nullptr && &IOHIDEventSetFloatValue != nullptr;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(HIDEventReference.scrollDelta(self:on:)) static inline double hid_event_scroll_delta(hid_event_ref event, hid_scroll_axis axis) {
    return hid_event_can_rewrite_scroll() ? IOHIDEventGetFloatValue(event, axis) : 0.0;
}

[[gnu::nothrow]] CF_SWIFT_NAME(HIDEventReference.setScrollDelta(self:on:to:)) static inline void hid_event_set_scroll_delta(hid_event_ref event, hid_scroll_axis axis, double value) {
    hid_event_can_rewrite_scroll() ? IOHIDEventSetFloatValue(event, axis, value) : (void)0;
}

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
