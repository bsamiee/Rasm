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

typedef enum [[clang::enum_extensibility(closed)]] darwin_vision_status : uint8_t { darwin_vision_status_pending, darwin_vision_status_ready, darwin_vision_status_failed } darwin_vision_status;

typedef enum [[clang::enum_extensibility(closed)]] darwin_cf_integer_representation : uint8_t {
    darwin_cf_integer_representation_invalid,
    darwin_cf_integer_representation_signed,
    darwin_cf_integer_representation_unsigned
} darwin_cf_integer_representation;

typedef enum [[clang::enum_extensibility(open)]] darwin_unified_log_privacy : uint8_t { darwin_unified_log_privacy_private, darwin_unified_log_privacy_public } darwin_unified_log_privacy;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VISION]

[[gnu::nothrow]] darwin_vision_status darwin_vision_document_recognize(CGImageRef image, const uint8_t* options_json, size_t options_count, CFStringRef _Nullable CF_RETURNS_RETAINED* _Nonnull result);

[[gnu::nothrow]] darwin_vision_status darwin_vision_text_recognize(CGImageRef image, const uint8_t* options_json, size_t options_count, CFStringRef _Nullable CF_RETURNS_RETAINED* _Nonnull result);

[[gnu::nothrow]] struct darwin_vision_request* _Nullable darwin_vision_document_start(CGImageRef image, const uint8_t* options_json, size_t options_count, const char* notification);

[[gnu::nothrow]] struct darwin_vision_request* _Nullable darwin_vision_text_start(CGImageRef image, const uint8_t* options_json, size_t options_count, const char* notification);

[[gnu::nothrow]] darwin_vision_status darwin_vision_request_copy_result(struct darwin_vision_request* request, CFStringRef _Nullable CF_RETURNS_RETAINED* _Nonnull result);

[[gnu::nothrow]] void darwin_vision_request_close(struct darwin_vision_request* request);

// --- [POWER]

[[gnu::nothrow]] bool darwin_low_power_mode_read();

[[gnu::nothrow]] struct darwin_power_observation* _Nullable darwin_low_power_mode_observe(const char* notification);

[[gnu::nothrow]] void darwin_low_power_mode_stop(struct darwin_power_observation* observation);

// --- [NUMBERS]

[[gnu::nothrow]] void darwin_cf_number_create_uint64(uint64_t value, CFNumberRef _Nullable CF_RETURNS_RETAINED* _Nonnull result);

[[gnu::nothrow]] darwin_cf_integer_representation darwin_cf_number_read_integer(CFNumberRef number, uint64_t* bits);

// --- [LOGS]

[[gnu::nothrow]] struct darwin_unified_log* _Nullable darwin_unified_log_open(const char* subsystem, const char* category);

[[gnu::nothrow]] bool darwin_unified_log_is_enabled(struct darwin_unified_log* log, os_log_type_t severity);

[[gnu::nothrow]] bool darwin_unified_log_write(struct darwin_unified_log* log, os_log_type_t severity, const char* message, darwin_unified_log_privacy privacy);

[[gnu::nothrow]] void darwin_unified_log_close(struct darwin_unified_log* _Nullable log);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
