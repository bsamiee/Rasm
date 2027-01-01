#include "mobile_device.h"

#include <cstdint>
#include <memory>
#include <type_traits>

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFDictionary.h>
#include <CoreFoundation/CFPropertyList.h>
#include <mach/kern_return.h>
#include <os/log.h>

#include "runtime.hxx"

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" {
[[clang::weak_import]] std::int32_t AMDeviceNotificationSubscribeWithOptions(am_device_notification_callback callback,
    std::uint32_t reserved,
    std::uint32_t connection_type,
    void* _Nullable context,
    am_device_subscription* _Nullable* _Nonnull subscription,
    CFDictionaryRef _Nullable options);
[[clang::weak_import]] std::int32_t AMDeviceNotificationUnsubscribe(am_device_subscription* subscription);
[[clang::weak_import]] am_device_ref _Nullable AMDeviceCreateCopy(am_device_ref device) CF_RETURNS_RETAINED;
[[clang::weak_import]] CFStringRef _Nullable AMDeviceCopyDeviceIdentifier(am_device_ref device) CF_RETURNS_RETAINED;
[[clang::weak_import]] am_device_interface AMDeviceGetInterfaceType(am_device_ref device);
[[clang::weak_import]] am_device_ref _Nullable AMDeviceCopyPairedCompanion(am_device_ref device) CF_RETURNS_RETAINED;
[[clang::weak_import]] am_device_ref _Nullable AMDeviceCopyPairedWatch(am_device_ref device) CF_RETURNS_RETAINED;
[[clang::weak_import]] std::int32_t AMDeviceConnect(am_device_ref device);
[[clang::weak_import]] std::int32_t AMDeviceValidatePairing(am_device_ref device);
[[clang::weak_import]] std::int32_t AMDeviceStartSession(am_device_ref device);
[[clang::weak_import]] std::int32_t AMDeviceStopSession(am_device_ref device);
[[clang::weak_import]] std::int32_t AMDeviceDisconnect(am_device_ref device);
[[clang::weak_import]] CFTypeRef _Nullable AMDeviceCopyValueWithError(am_device_ref device, CFStringRef _Nullable domain, CFStringRef _Nullable key, std::int32_t* status) CF_RETURNS_RETAINED;
[[clang::weak_import]] std::int32_t AMDeviceSecureStartService(am_device_ref device, CFStringRef name, CFDictionaryRef _Nullable options, amd_service_connection_ref _Nullable* _Nonnull service);
[[clang::weak_import]] std::int32_t AMDServiceConnectionGetSocket(amd_service_connection_ref service);
[[clang::weak_import]] std::int32_t AMDServiceConnectionSendMessage(amd_service_connection_ref service, CFPropertyListRef message, CFPropertyListFormat format);
[[clang::weak_import]] std::int32_t AMDServiceConnectionReceiveMessage(amd_service_connection_ref service, CFPropertyListRef _Nullable* _Nonnull message, CFPropertyListFormat* _Nullable format);
[[clang::weak_import]] void AMDServiceConnectionInvalidate(amd_service_connection_ref service);
}

namespace {

auto available(const auto... operations) noexcept -> bool { return ((operations != nullptr) && ...); }

auto opening(const auto start, const auto finish) noexcept { return finish != nullptr ? start : nullptr; }

auto property(const auto getter, const auto receiver, const auto missing) noexcept { return getter != nullptr ? spi::contain(missing, getter, receiver) : missing; }

auto perform(const auto operation, const auto... arguments) noexcept -> std::int32_t { return operation != nullptr ? spi::contain(KERN_FAILURE, operation, arguments...) : KERN_NOT_SUPPORTED; }

constexpr auto release = [](const CFTypeRef resource) static noexcept { spi::contain(CFRelease, resource); };

template <typename Reference>
auto copy_device(Reference (*const _Nullable copy)(am_device_ref), const am_device_ref device) noexcept -> Reference {
    const auto own = [](const Reference reference = nullptr) static noexcept { return std::unique_ptr<std::remove_pointer_t<Reference>, decltype(release)>{reference}; };
    return copy != nullptr ? spi::invoke_or(own, [&] { return own(copy(device)); }).release() : nullptr;
}

template <typename Reference, typename Cleanup>
auto acquire(std::int32_t& status, const auto operation, const Cleanup cleanup, const auto read) noexcept -> Reference {
    std::unique_ptr<std::remove_pointer_t<Reference>, Cleanup> result{nullptr, cleanup};
    status = operation != nullptr ? spi::contain(KERN_FAILURE, read, operation, std::out_ptr(result)) : KERN_NOT_SUPPORTED;
    return status == KERN_SUCCESS ? result.release() : nullptr;
}

}

// --- [OBSERVATION] ---------------------------------------------------------------------

extern "C" bool am_device_is_available() noexcept {
    return available(&AMDeviceNotificationSubscribeWithOptions,
        &AMDeviceNotificationUnsubscribe,
        &AMDeviceCreateCopy,
        &AMDeviceCopyDeviceIdentifier,
        &AMDeviceGetInterfaceType,
        &AMDeviceConnect,
        &AMDeviceValidatePairing,
        &AMDeviceStartSession,
        &AMDeviceCopyValueWithError,
        &AMDeviceStopSession,
        &AMDeviceDisconnect);
}

extern "C" am_device_subscription* _Nullable am_device_subscribe(
    const am_device_notification_callback callback, void* const _Nullable context, const CFDictionaryRef _Nullable options, std::int32_t* const CF_NOESCAPE status) noexcept {
    const auto cancel = [](am_device_subscription* const subscription) static noexcept {
        const auto code = am_device_unsubscribe(subscription);
        os_log_with_type(OS_LOG_DEFAULT, code == KERN_SUCCESS ? OS_LOG_TYPE_DEBUG : OS_LOG_TYPE_ERROR, "MobileDevice subscription cleanup returned %{public}d", code);
    };
    return acquire<am_device_subscription*>(*status, opening(&AMDeviceNotificationSubscribeWithOptions, &AMDeviceNotificationUnsubscribe), cancel, [&](const auto subscribe, const auto& result) {
        return subscribe(callback, {}, {}, context, result, options);
    });
}

extern "C" std::int32_t am_device_unsubscribe(am_device_subscription* const subscription) noexcept { return perform(&AMDeviceNotificationUnsubscribe, subscription); }

// --- [DEVICES] -------------------------------------------------------------------------

extern "C" am_device_ref _Nullable am_device_copy(const am_device_ref device) noexcept { return copy_device(&AMDeviceCreateCopy, device); }

extern "C" CFStringRef _Nullable am_device_copy_identifier(const am_device_ref device) noexcept { return copy_device(&AMDeviceCopyDeviceIdentifier, device); }

extern "C" am_device_interface am_device_get_interface_type(const am_device_ref device) noexcept { return property(&AMDeviceGetInterfaceType, device, am_device_interface_unknown); }

extern "C" am_device_ref _Nullable am_device_copy_paired_companion(const am_device_ref device) noexcept { return copy_device(&AMDeviceCopyPairedCompanion, device); }

extern "C" am_device_ref _Nullable am_device_copy_paired_watch(const am_device_ref device) noexcept { return copy_device(&AMDeviceCopyPairedWatch, device); }

// --- [SESSIONS] ------------------------------------------------------------------------

extern "C" std::int32_t am_device_connect(const am_device_ref device) noexcept { return perform(opening(&AMDeviceConnect, &AMDeviceDisconnect), device); }

extern "C" std::int32_t am_device_validate_pairing(const am_device_ref device) noexcept { return perform(&AMDeviceValidatePairing, device); }

extern "C" std::int32_t am_device_start_session(const am_device_ref device) noexcept { return perform(opening(&AMDeviceStartSession, &AMDeviceStopSession), device); }

extern "C" std::int32_t am_device_stop_session(const am_device_ref device) noexcept { return perform(&AMDeviceStopSession, device); }

extern "C" std::int32_t am_device_disconnect(const am_device_ref device) noexcept { return perform(&AMDeviceDisconnect, device); }

extern "C" CFTypeRef _Nullable am_device_copy_value(const am_device_ref device, const CFStringRef _Nullable domain, const CFStringRef _Nullable key, std::int32_t* const CF_NOESCAPE status) noexcept {
    return acquire<CFTypeRef>(*status, &AMDeviceCopyValueWithError, release, [&](const auto copy, CFTypeRef _Nullable* const _Nonnull result) {
        std::int32_t code = KERN_SUCCESS;
        *result = copy(device, domain, key, &code);
        return code;
    });
}

// --- [SERVICES] ------------------------------------------------------------------------

extern "C" bool amd_service_connection_is_available() noexcept {
    return available(&AMDeviceSecureStartService, &AMDServiceConnectionGetSocket, &AMDServiceConnectionSendMessage, &AMDServiceConnectionReceiveMessage, &AMDServiceConnectionInvalidate);
}

extern "C" amd_service_connection_ref _Nullable am_device_start_service(
    const am_device_ref device, const CFStringRef name, const CFDictionaryRef _Nullable options, std::int32_t* const CF_NOESCAPE status) noexcept {
    const auto close = [](amd_service_connection* const service) static noexcept {
        amd_service_connection_invalidate(service);
        release(service);
    };
    return acquire<amd_service_connection_ref>(
        *status, opening(&AMDeviceSecureStartService, &AMDServiceConnectionInvalidate), close, [&](const auto start, const auto& result) { return start(device, name, options, result); });
}

extern "C" std::int32_t amd_service_connection_get_socket(const amd_service_connection_ref service) noexcept { return property(&AMDServiceConnectionGetSocket, service, -1); }

extern "C" std::int32_t amd_service_connection_send(const amd_service_connection_ref service, const CFPropertyListRef message, const CFPropertyListFormat format) noexcept {
    return perform(&AMDServiceConnectionSendMessage, service, message, format);
}

extern "C" CFPropertyListRef _Nullable amd_service_connection_receive(
    const amd_service_connection_ref service, CFPropertyListFormat* const CF_NOESCAPE format, std::int32_t* const CF_NOESCAPE status) noexcept {
    return acquire<CFPropertyListRef>(*status, &AMDServiceConnectionReceiveMessage, release, [&](const auto receive, const auto& result) { return receive(service, result, format); });
}

extern "C" void amd_service_connection_invalidate(const amd_service_connection_ref service) noexcept {
    const auto unavailable = [](amd_service_connection_ref) static { os_log_fault(OS_LOG_DEFAULT, "MobileDevice service invalidation is unavailable"); };
    spi::contain(&AMDServiceConnectionInvalidate != nullptr ? &AMDServiceConnectionInvalidate : unavailable, service);
}

#pragma clang assume_nonnull end
