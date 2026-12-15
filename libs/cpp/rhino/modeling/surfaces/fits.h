#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_fit_kind : uint32_t { rasm_rhino_fit_kind_straighten, rasm_rhino_fit_kind_linearize, rasm_rhino_fit_kind_polyline } rasm_rhino_fit_kind;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_fit_create(const void* geometry, rasm_rhino_fit_kind kind, double tolerance, void* _Nullable* _Nonnull fit);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
