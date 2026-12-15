#pragma once

#include "rhino/values/cancellation.h"
#include "rhino/values/errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_search_tree_build(const void* geometry, rasm_rhino_cancellation cancellation);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
