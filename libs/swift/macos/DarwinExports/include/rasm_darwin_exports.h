#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreGraphics/CGImage.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct rasm_log;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow, clang::cf_returns_retained]] CFStringRef _Nullable rasm_recognize_document(CGImageRef image, const char* options_json);

[[gnu::nothrow, clang::cf_returns_retained]] CFStringRef _Nullable rasm_recognize_text(CGImageRef image, const char* options_json);

[[gnu::nothrow]] uint8_t rasm_host_low_power_mode_read();

[[gnu::nothrow]] CFNumberRef rasm_cf_number_create_uint64(uint64_t value);

[[gnu::nothrow]] struct rasm_log* _Nullable rasm_log_open(const char* subsystem, const char* category);

[[gnu::nothrow]] uint8_t rasm_log_enabled(struct rasm_log* log, uint8_t severity);

[[gnu::nothrow]] void rasm_log_write(struct rasm_log* log, uint8_t severity, const char* message);

[[gnu::nothrow]] void rasm_log_close(struct rasm_log* _Nullable log);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
