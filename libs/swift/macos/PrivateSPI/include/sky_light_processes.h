#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGEventTypes.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

enum __attribute__((flag_enum)) rasm_sls_application_responsiveness_flags : uint32_t {
    rasm_sls_application_responsiveness_flag_none = 0U,
    rasm_sls_application_responsiveness_flag_unresponsive = 1U << 1U,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROCESSES]

[[gnu::nothrow]] bool rasm_sls_pid_psn_get(int32_t pid, uint64_t* out_psn);
[[gnu::nothrow]] int32_t rasm_sls_front_psn_get(uint64_t* out_psn);
[[gnu::nothrow]] int32_t rasm_sls_front_process_set(uint64_t psn, uint32_t window_id, uint32_t options);
[[gnu::nothrow]] int32_t rasm_sls_key_focus_psn_get(uint64_t* out_psn, uint8_t* out_flag);
[[gnu::nothrow]] int32_t rasm_sls_front_psn_add(uint64_t psn);
[[gnu::nothrow]] int32_t rasm_sls_front_psn_remove(uint64_t psn);
[[gnu::nothrow]] int32_t rasm_sls_connection_id_for_psn_get(int32_t connection, uint64_t psn, int32_t* out_owner_connection);
[[gnu::nothrow]] int32_t rasm_sls_cg_event_record_post(uint64_t psn, CGEventRef event);
[[gnu::nothrow]] int32_t rasm_sls_app_unresponsive_status_get(int32_t connection, uint64_t psn, double* _Nullable out_seconds, uint32_t* _Nullable out_flags);

// --- [FOCUS]

[[gnu::nothrow]] int32_t rasm_sls_focus_handoff_post(uint64_t psn);
[[gnu::nothrow]] int32_t rasm_sls_focus_key_window_post(uint64_t psn, uint32_t window_id, uint32_t front_options);

// --- [KEYS]

[[gnu::nothrow]] CFStringRef rasm_sls_app_psn_high_key_get() CF_RETURNS_NOT_RETAINED;
[[gnu::nothrow]] CFStringRef rasm_sls_app_psn_low_key_get() CF_RETURNS_NOT_RETAINED;

// --- [HOTKEYS]

[[gnu::nothrow]] bool rasm_sls_symbolic_hotkey_get(uint32_t hot_key);
[[gnu::nothrow]] int32_t rasm_sls_symbolic_hotkey_set(uint32_t hot_key, bool enabled);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
