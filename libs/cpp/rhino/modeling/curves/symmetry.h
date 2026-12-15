#pragma once

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_curve_symmetry_read(const void* curve, double tolerance, double angle_tolerance, rasm_rhino_rows planes);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
