#pragma once

#include <stdint.h>

#include <CoreFoundation/CFAvailability.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFPropertyList.h>
#include <CoreFoundation/CFString.h>

#ifdef __OBJC__
#import <Foundation/NSObjCRuntime.h>
#endif

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [VALUES] --------------------------------------------------------------------------

#define kAMNotificationOptionSearchForPairedDevices "NotificationOptionSearchForPairedDevices"
#define kAMNotificationOptionEnableUSBMux "NotificationOptionEnableUSBMux"
#define kAMMobileBatteryDomain "com.apple.mobile.battery"
#define kAMBatteryIsChargingKey "BatteryIsCharging"
#define kAMBatteryCurrentCapacityKey "BatteryCurrentCapacity"
#define kAMErrorKey "Error"
#define kAMPairedDevicesArrayKey "PairedDevicesArray"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct CF_BRIDGED_TYPE(id) am_device* am_device_ref CF_SWIFT_NAME(AMDevice);
typedef struct CF_BRIDGED_TYPE(id) amd_service_connection* amd_service_connection_ref CF_SWIFT_NAME(AMDServiceConnection);

struct am_device_subscription;

typedef CF_ENUM(uint32_t, am_device_event) {
    am_device_event_connected = 1,
    am_device_event_disconnected = 2,
    am_device_event_unsubscribed = 3,
    am_device_event_paired = 4
} CF_SWIFT_NAME(AMDeviceEvent);

typedef CF_ENUM(int32_t, am_device_interface) {
    am_device_interface_unknown = -1,
    am_device_interface_usb = 1,
    am_device_interface_network = 2,
    am_device_interface_companion = 3,
    am_device_interface_direct = 4
} CF_SWIFT_NAME(AMDeviceInterface);

typedef struct CF_SWIFT_NAME(AMDeviceNotification) am_device_notification {
    am_device_ref _Nullable device;
    am_device_event event;
    struct am_device_subscription* subscription;
} am_device_notification;

typedef void (*am_device_notification_callback)(const am_device_notification* CF_NOESCAPE notification, void* _Nullable context);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __OBJC__
#define AMD_SENDING_RETAINED NS_SWIFT_SENDING CF_RETURNS_RETAINED
#else
#define AMD_SENDING_RETAINED CF_RETURNS_RETAINED
#endif

// --- [OBSERVATION]

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(getter:AMDeviceNotification.borrowedDevice(self:)) static inline CF_RETURNS_NOT_RETAINED am_device_ref
    _Nullable am_device_borrowed(am_device_notification note) {
    return note.device;
}

[[nodiscard, gnu::nothrow]] bool am_device_is_available(void) CF_SWIFT_NAME(AMDevice.isAvailable());

[[nodiscard, gnu::nothrow]] struct am_device_subscription* _Nullable am_device_subscribe(
    am_device_notification_callback callback, uint32_t reserved, uint32_t connection_type, void* _Nullable context, CFDictionaryRef _Nullable options, int32_t* CF_NOESCAPE status)
    CF_SWIFT_NAME(AMDevice.subscribe(_:reserved:connectionType:context:options:status:));

[[nodiscard, gnu::nothrow]] int32_t am_device_unsubscribe(struct am_device_subscription* subscription) CF_SWIFT_NAME(AMDevice.unsubscribe(_:));

// --- [DEVICES]

[[nodiscard, gnu::nothrow]] am_device_ref _Nullable am_device_copy(am_device_ref device) AMD_SENDING_RETAINED CF_SWIFT_NAME(AMDevice.copy(self:));
[[nodiscard, gnu::nothrow]] am_device_ref _Nullable am_device_copy_paired_companion(am_device_ref device) AMD_SENDING_RETAINED CF_SWIFT_NAME(AMDevice.copyPairedCompanion(self:));
[[nodiscard, gnu::nothrow]] am_device_ref _Nullable am_device_copy_paired_watch(am_device_ref device) AMD_SENDING_RETAINED CF_SWIFT_NAME(AMDevice.copyPairedWatch(self:));
[[nodiscard, gnu::nothrow]] CFStringRef _Nullable am_device_copy_identifier(am_device_ref device) CF_RETURNS_RETAINED CF_SWIFT_NAME(AMDevice.copyIdentifier(self:));
[[nodiscard, gnu::nothrow]] am_device_interface am_device_get_interface_type(am_device_ref device) CF_SWIFT_NAME(getter:AMDevice.interfaceType(self:));

// --- [SESSIONS]

#define AM_DEVICE_SESSIONS(X) \
    X(connect, Connect, Disconnect, CF_SWIFT_NAME(AMDevice.connect(self:))) \
    X(validate_pairing, ValidatePairing, ValidatePairing, CF_SWIFT_NAME(AMDevice.validatePairing(self:))) \
    X(start_session, StartSession, StopSession, CF_SWIFT_NAME(AMDevice.startSession(self:))) \
    X(stop_session, StopSession, StopSession, CF_SWIFT_NAME(AMDevice.stopSession(self:))) \
    X(disconnect, Disconnect, Disconnect, CF_SWIFT_NAME(AMDevice.disconnect(self:)))

#define AM_DEVICE_SESSION(name, operation, peer, ...) [[nodiscard, gnu::nothrow]] int32_t am_device_##name(am_device_ref device) __VA_ARGS__;
AM_DEVICE_SESSIONS(AM_DEVICE_SESSION)
#undef AM_DEVICE_SESSION

[[nodiscard, gnu::nothrow]] CFTypeRef _Nullable am_device_copy_value(am_device_ref device, CFStringRef _Nullable domain, CFStringRef _Nullable key, int32_t* CF_NOESCAPE status) CF_RETURNS_RETAINED
    CF_SWIFT_NAME(AMDevice.copyValue(self:domain:key:status:));

// --- [SERVICES]

[[nodiscard, gnu::nothrow]] bool amd_service_connection_is_available(void) CF_SWIFT_NAME(AMDServiceConnection.isAvailable());

[[nodiscard, gnu::nothrow]] amd_service_connection_ref _Nullable am_device_start_service(
    am_device_ref device, CFStringRef name, CFDictionaryRef _Nullable options, int32_t* CF_NOESCAPE status) AMD_SENDING_RETAINED CF_SWIFT_NAME(AMDevice.startService(self:_:options:status:));

[[nodiscard, gnu::nothrow]] int32_t amd_service_connection_get_socket(amd_service_connection_ref service) CF_SWIFT_NAME(getter:AMDServiceConnection.socket(self:));

[[nodiscard, gnu::nothrow]] int32_t amd_service_connection_send(amd_service_connection_ref service, CFPropertyListRef message, CFPropertyListFormat format)
    CF_SWIFT_NAME(AMDServiceConnection.send(self:_:format:));

[[nodiscard, gnu::nothrow]] CFPropertyListRef _Nullable amd_service_connection_receive(
    amd_service_connection_ref service, CFPropertyListFormat* CF_NOESCAPE format, int32_t* CF_NOESCAPE status) CF_RETURNS_RETAINED CF_SWIFT_NAME(AMDServiceConnection.receive(self:format:status:));

[[gnu::nothrow]] void amd_service_connection_invalidate(amd_service_connection_ref service) CF_SWIFT_NAME(AMDServiceConnection.invalidate(self:));

#undef AMD_SENDING_RETAINED

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
