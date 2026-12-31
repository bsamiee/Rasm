#pragma once

#include <stddef.h>
#include <stdint.h>

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreGraphics/CGImage.h>
#include <os/log.h>
#include <ptrcheck.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

struct darwin_vision_request;
struct darwin_power_observation;
struct darwin_unified_log;

typedef enum [[clang::enum_extensibility(closed)]] CF_SWIFT_NAME(RecognitionStatus) darwin_vision_status : uint8_t {
    darwin_vision_status_pending,
    darwin_vision_status_ready,
    darwin_vision_status_failed
} darwin_vision_status;

typedef enum [[clang::enum_extensibility(closed)]] CF_SWIFT_NAME(IntegerRepresentation) darwin_cf_integer_representation : uint8_t {
    darwin_cf_integer_representation_invalid,
    darwin_cf_integer_representation_signed,
    darwin_cf_integer_representation_unsigned
} darwin_cf_integer_representation;

typedef enum [[clang::enum_extensibility(open)]] CF_SWIFT_NAME(UnifiedLogPrivacy) darwin_unified_log_privacy : uint8_t {
    darwin_unified_log_privacy_private,
    darwin_unified_log_privacy_public
} darwin_unified_log_privacy;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VISION]

[[gnu::nothrow]] darwin_vision_status darwin_vision_document_recognize(
    CGImageRef image, const uint8_t* __counted_by(options_count) _Nullable CF_NOESCAPE options_json, size_t options_count, CFStringRef _Nullable CF_RETURNS_RETAINED* _Nonnull CF_NOESCAPE result)
    CF_SWIFT_NAME(recognizeDocument(in:options:count:result:));

[[gnu::nothrow]] darwin_vision_status darwin_vision_text_recognize(
    CGImageRef image, const uint8_t* __counted_by(options_count) _Nullable CF_NOESCAPE options_json, size_t options_count, CFStringRef _Nullable CF_RETURNS_RETAINED* _Nonnull CF_NOESCAPE result)
    CF_SWIFT_NAME(recognizeText(in:options:count:result:));

[[gnu::nothrow]] struct darwin_vision_request* _Nullable darwin_vision_document_start(
    CGImageRef image, const uint8_t* __counted_by(options_count) _Nullable CF_NOESCAPE options_json, size_t options_count, int* CF_NOESCAPE completion)
    CF_SWIFT_NAME(startDocumentRecognition(in:options:count:completion:));

[[gnu::nothrow]] struct darwin_vision_request* _Nullable darwin_vision_text_start(
    CGImageRef image, const uint8_t* __counted_by(options_count) _Nullable CF_NOESCAPE options_json, size_t options_count, int* CF_NOESCAPE completion)
    CF_SWIFT_NAME(startTextRecognition(in:options:count:completion:));

[[gnu::nothrow]] darwin_vision_status darwin_vision_request_copy_result(struct darwin_vision_request* request, CFStringRef _Nullable CF_RETURNS_RETAINED* _Nonnull CF_NOESCAPE result)
    CF_SWIFT_NAME(copyRecognitionResult(of:to:));

[[gnu::nothrow]] void darwin_vision_request_close(struct darwin_vision_request* request) CF_SWIFT_NAME(closeRecognition(_:));

// --- [NOTIFICATIONS]

[[gnu::nothrow]] void darwin_notify_relay(void* _Nullable context) CF_SWIFT_NAME(relayNotification(_:));

[[gnu::nothrow]] bool darwin_low_power_mode_read(void) CF_SWIFT_NAME(readLowPowerMode());
[[gnu::nothrow]] struct darwin_power_observation* _Nullable darwin_low_power_mode_observe(const char* CF_NOESCAPE notification) CF_SWIFT_NAME(observeLowPowerMode(notification:));
[[gnu::nothrow]] void darwin_low_power_mode_stop(struct darwin_power_observation* observation) CF_SWIFT_NAME(stopLowPowerModeObservation(_:));

// --- [NUMBERS]

[[gnu::nothrow]] CFNumberRef darwin_cf_number_create_uint64(uint64_t value) CF_RETURNS_RETAINED CF_SWIFT_NAME(createNumber(_:));
[[gnu::nothrow]] darwin_cf_integer_representation darwin_cf_number_read_integer(CFNumberRef number, uint64_t* CF_NOESCAPE bits) CF_SWIFT_NAME(readInteger(_:bits:));

// --- [LOGS]

[[gnu::nothrow]] struct darwin_unified_log* _Nullable darwin_unified_log_open(const char* CF_NOESCAPE subsystem, const char* CF_NOESCAPE category) CF_SWIFT_NAME(openUnifiedLog(subsystem:category:));
[[gnu::nothrow]] bool darwin_unified_log_is_enabled(struct darwin_unified_log* log, os_log_type_t severity) CF_SWIFT_NAME(isUnifiedLogEnabled(_:severity:));

[[gnu::nothrow]] bool darwin_unified_log_write(struct darwin_unified_log* log, os_log_type_t severity, const char* CF_NOESCAPE message, darwin_unified_log_privacy privacy)
    CF_SWIFT_NAME(writeUnifiedLog(_:severity:message:privacy:));

[[gnu::nothrow]] void darwin_unified_log_close(struct darwin_unified_log* _Nullable log) CF_SWIFT_NAME(closeUnifiedLog(_:));

CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
