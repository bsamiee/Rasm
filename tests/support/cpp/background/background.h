#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] bool rasm_background_install(const char* _Nullable preferences, const char* _Nullable alerts);
[[gnu::nothrow]] void rasm_background_license_progress_set(int32_t active);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
