#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
#define BACKGROUND_NOEXCEPT noexcept
extern "C" {
#else
#define BACKGROUND_NOEXCEPT __attribute__((__nothrow__))
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

bool background_install(const char* _Nullable preferences_domain, const char* _Nullable alert_log_path) BACKGROUND_NOEXCEPT;
void background_license_progress_set(int32_t active) BACKGROUND_NOEXCEPT;
bool background_claim(const char* _Nonnull executable) BACKGROUND_NOEXCEPT;

#undef BACKGROUND_NOEXCEPT

#ifdef __cplusplus
}
#endif
