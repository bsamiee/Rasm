#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rasm_log_handle* rasm_log;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] void* _Nullable rasm_recognize_document(const void* image, const char* options_json);

[[gnu::nothrow]] void* _Nullable rasm_recognize_text(const void* image, const char* options_json);

[[gnu::nothrow]] uint8_t rasm_host_low_power_mode_read();

[[gnu::nothrow]] void* rasm_cf_number_create_uint64(uint64_t value);

[[gnu::nothrow]] rasm_log _Nullable rasm_log_open(const char* subsystem, const char* category);

[[gnu::nothrow]] uint8_t rasm_log_enabled(rasm_log log, uint8_t severity);

[[gnu::nothrow]] void rasm_log_write(rasm_log log, uint8_t severity, const char* message);

[[gnu::nothrow]] void rasm_log_close(rasm_log _Nullable log);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
