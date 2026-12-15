#pragma once

#include "rhino/values/errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_surface_indicators_set(const bool* _Nullable shown, bool* prior);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
