#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] bool background_install(const char* _Nullable preferences_domain, const char* _Nullable alert_log_path);
[[gnu::nothrow]] void background_license_progress_set(int32_t active);
[[gnu::nothrow]] bool background_claim(const char* executable);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
