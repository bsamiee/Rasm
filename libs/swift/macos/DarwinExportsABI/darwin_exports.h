#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreGraphics/CGImage.h>
#include <os/log.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct darwin_vision_request;
struct darwin_power_observation;
struct darwin_unified_log;

typedef enum [[clang::enum_extensibility(closed)]] __attribute__((swift_name("RecognitionStatus"))) darwin_vision_status : uint8_t {
    darwin_vision_status_pending __attribute__((swift_name("pending"))),
    darwin_vision_status_ready __attribute__((swift_name("ready"))),
    darwin_vision_status_failed __attribute__((swift_name("failed"))),
} darwin_vision_status;

typedef enum [[clang::enum_extensibility(closed)]] __attribute__((swift_name("IntegerRepresentation"))) darwin_cf_integer_representation : uint8_t {
    darwin_cf_integer_representation_invalid __attribute__((swift_name("invalid"))),
    darwin_cf_integer_representation_signed __attribute__((swift_name("signed"))),
    darwin_cf_integer_representation_unsigned __attribute__((swift_name("unsigned"))),
} darwin_cf_integer_representation;

typedef enum [[clang::enum_extensibility(open)]] __attribute__((swift_name("UnifiedLogPrivacy"))) darwin_unified_log_privacy : uint8_t {
    darwin_unified_log_privacy_private __attribute__((swift_name("private"))),
    darwin_unified_log_privacy_public __attribute__((swift_name("public"))),
} darwin_unified_log_privacy;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] darwin_vision_status darwin_vision_document_recognize(CGImageRef image, const uint8_t* options_json, size_t options_count, CFStringRef _Nullable CF_RETURNS_RETAINED* _Nonnull result)
    __attribute__((swift_name("recognizeDocument(_:_:_:_:)")));

[[gnu::nothrow]] darwin_vision_status darwin_vision_text_recognize(CGImageRef image, const uint8_t* options_json, size_t options_count, CFStringRef _Nullable CF_RETURNS_RETAINED* _Nonnull result)
    __attribute__((swift_name("recognizeText(_:_:_:_:)")));

[[gnu::nothrow]] struct darwin_vision_request* _Nullable darwin_vision_document_start(CGImageRef image, const uint8_t* options_json, size_t options_count, const char* notification)
    __attribute__((swift_name("startDocumentRecognition(_:_:_:_:)")));

[[gnu::nothrow]] struct darwin_vision_request* _Nullable darwin_vision_text_start(CGImageRef image, const uint8_t* options_json, size_t options_count, const char* notification)
    __attribute__((swift_name("startTextRecognition(_:_:_:_:)")));

[[gnu::nothrow]] darwin_vision_status darwin_vision_request_copy_result(struct darwin_vision_request* request, CFStringRef _Nullable CF_RETURNS_RETAINED* _Nonnull result)
    __attribute__((swift_name("copyRecognitionResult(_:_:)")));

[[gnu::nothrow]] void darwin_vision_request_close(struct darwin_vision_request* request) __attribute__((swift_name("closeRecognition(_:)")));

[[gnu::nothrow]] bool darwin_low_power_mode_read(void) __attribute__((swift_name("readLowPowerMode()")));

[[gnu::nothrow]] struct darwin_power_observation* _Nullable darwin_low_power_mode_observe(const char* notification) __attribute__((swift_name("observeLowPowerMode(_:)")));

[[gnu::nothrow]] void darwin_low_power_mode_stop(struct darwin_power_observation* observation) __attribute__((swift_name("stopLowPowerModeObservation(_:)")));

[[gnu::nothrow]] void darwin_cf_number_create_uint64(uint64_t value, CFNumberRef _Nullable CF_RETURNS_RETAINED* _Nonnull result) __attribute__((swift_name("createUnsignedNumber(_:_:)")));

[[gnu::nothrow]] darwin_cf_integer_representation darwin_cf_number_read_integer(CFNumberRef number, uint64_t* bits) __attribute__((swift_name("readInteger(_:_:)")));

[[gnu::nothrow]] struct darwin_unified_log* _Nullable darwin_unified_log_open(const char* subsystem, const char* category) __attribute__((swift_name("openUnifiedLog(_:_:)")));

[[gnu::nothrow]] bool darwin_unified_log_is_enabled(struct darwin_unified_log* log, os_log_type_t severity) __attribute__((swift_name("isUnifiedLogEnabled(_:_:)")));

[[gnu::nothrow]] bool darwin_unified_log_write(struct darwin_unified_log* log, os_log_type_t severity, const char* message, darwin_unified_log_privacy privacy)
    __attribute__((swift_name("writeUnifiedLog(_:_:_:_:)")));

[[gnu::nothrow]] void darwin_unified_log_close(struct darwin_unified_log* _Nullable log) __attribute__((swift_name("closeUnifiedLog(_:)")));

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
