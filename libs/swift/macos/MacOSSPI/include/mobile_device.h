#pragma once

#include <stdbool.h>
#include <stdint.h>

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFPropertyList.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct CF_BRIDGED_TYPE(id) am_device* am_device_ref CF_SWIFT_NAME(AMDevice);
typedef struct CF_BRIDGED_TYPE(id) amd_service_connection* amd_service_connection_ref CF_SWIFT_NAME(AMDServiceConnection);

struct am_device_subscription;

typedef enum [[clang::enum_extensibility(open)]] CF_SWIFT_NAME(AMDeviceEvent) am_device_event : uint32_t {
    am_device_event_connected CF_SWIFT_NAME(connected) = 1,
        am_device_event_disconnected CF_SWIFT_NAME(disconnected) = 2, am_device_event_unsubscribed CF_SWIFT_NAME(unsubscribed) = 3, am_device_event_paired CF_SWIFT_NAME(paired) = 4 } am_device_event;

typedef enum [[clang::enum_extensibility(open)]] CF_SWIFT_NAME(AMDeviceInterface) am_device_interface : int32_t {
    am_device_interface_unknown CF_SWIFT_NAME(unknown) = -1,
        am_device_interface_usb CF_SWIFT_NAME(usb) = 1,
            am_device_interface_network CF_SWIFT_NAME(network) = 2,
                am_device_interface_companion CF_SWIFT_NAME(companion) = 3, am_device_interface_direct CF_SWIFT_NAME(direct) = 4 } am_device_interface;

typedef struct CF_SWIFT_NAME(AMDeviceNotification) am_device_notification {
    am_device_ref _Nullable device;
    am_device_event event;
    struct am_device_subscription* subscription;
} am_device_notification;

typedef void (*am_device_notification_callback)(const am_device_notification* CF_NOESCAPE notification, void* _Nullable context);

// --- [OBSERVATION] ---------------------------------------------------------------------

[[nodiscard, gnu::nothrow]] bool am_device_is_available(void) CF_SWIFT_NAME(AMDevice.isAvailable());

[[nodiscard, gnu::nothrow]] struct am_device_subscription* _Nullable am_device_subscribe(
    am_device_notification_callback callback, void* _Nullable context, CFDictionaryRef _Nullable options, int32_t* CF_NOESCAPE status) CF_SWIFT_NAME(AMDevice.subscribe(_:context:options:status:));

[[nodiscard, gnu::nothrow]] int32_t am_device_unsubscribe(struct am_device_subscription* subscription) CF_SWIFT_NAME(AMDevice.unsubscribe(_:));

// --- [DEVICES] -------------------------------------------------------------------------

#define AM_DEVICE_SENDING_RESULT __attribute__((swift_attr("sending"))) CF_RETURNS_RETAINED

[[nodiscard, gnu::nothrow]] am_device_ref _Nullable am_device_copy(am_device_ref device) AM_DEVICE_SENDING_RESULT CF_SWIFT_NAME(AMDevice.copy(self:));
[[nodiscard, gnu::nothrow]] am_device_ref _Nullable am_device_copy_paired_companion(am_device_ref device) AM_DEVICE_SENDING_RESULT CF_SWIFT_NAME(AMDevice.copyPairedCompanion(self:));
[[nodiscard, gnu::nothrow]] am_device_ref _Nullable am_device_copy_paired_watch(am_device_ref device) AM_DEVICE_SENDING_RESULT CF_SWIFT_NAME(AMDevice.copyPairedWatch(self:));
[[nodiscard, gnu::nothrow]] CFStringRef _Nullable am_device_copy_identifier(am_device_ref device) CF_RETURNS_RETAINED CF_SWIFT_NAME(AMDevice.copyIdentifier(self:));
[[nodiscard, gnu::nothrow]] am_device_interface am_device_get_interface_type(am_device_ref device) CF_SWIFT_NAME(getter:AMDevice.interfaceType(self:));

// --- [SESSIONS] ------------------------------------------------------------------------

[[nodiscard, gnu::nothrow]] int32_t am_device_connect(am_device_ref device) CF_SWIFT_NAME(AMDevice.connect(self:));
[[nodiscard, gnu::nothrow]] int32_t am_device_validate_pairing(am_device_ref device) CF_SWIFT_NAME(AMDevice.validatePairing(self:));
[[nodiscard, gnu::nothrow]] int32_t am_device_start_session(am_device_ref device) CF_SWIFT_NAME(AMDevice.startSession(self:));
[[nodiscard, gnu::nothrow]] int32_t am_device_stop_session(am_device_ref device) CF_SWIFT_NAME(AMDevice.stopSession(self:));
[[nodiscard, gnu::nothrow]] int32_t am_device_disconnect(am_device_ref device) CF_SWIFT_NAME(AMDevice.disconnect(self:));

[[nodiscard, gnu::nothrow]] CFTypeRef _Nullable am_device_copy_value(am_device_ref device, CFStringRef _Nullable domain, CFStringRef _Nullable key, int32_t* CF_NOESCAPE status) CF_RETURNS_RETAINED
    CF_SWIFT_NAME(AMDevice.copyValue(self:domain:key:status:));

// --- [SERVICES] ------------------------------------------------------------------------

[[nodiscard, gnu::nothrow]] bool amd_service_connection_is_available(void) CF_SWIFT_NAME(AMDServiceConnection.isAvailable());

[[nodiscard, gnu::nothrow]] amd_service_connection_ref _Nullable am_device_start_service(
    am_device_ref device, CFStringRef name, CFDictionaryRef _Nullable options, int32_t* CF_NOESCAPE status) AM_DEVICE_SENDING_RESULT CF_SWIFT_NAME(AMDevice.startService(self:_:options:status:));

#undef AM_DEVICE_SENDING_RESULT

[[nodiscard, gnu::nothrow]] int32_t amd_service_connection_get_socket(amd_service_connection_ref service) CF_SWIFT_NAME(getter:AMDServiceConnection.socket(self:));

[[nodiscard, gnu::nothrow]] int32_t amd_service_connection_send(amd_service_connection_ref service, CFPropertyListRef message, CFPropertyListFormat format)
    CF_SWIFT_NAME(AMDServiceConnection.send(self:_:format:));

[[nodiscard, gnu::nothrow]] CFPropertyListRef _Nullable amd_service_connection_receive(
    amd_service_connection_ref service, CFPropertyListFormat* CF_NOESCAPE format, int32_t* CF_NOESCAPE status) CF_RETURNS_RETAINED CF_SWIFT_NAME(AMDServiceConnection.receive(self:format:status:));

[[gnu::nothrow]] void amd_service_connection_invalidate(amd_service_connection_ref service) CF_SWIFT_NAME(AMDServiceConnection.invalidate(self:));

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
