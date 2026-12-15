#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_view_content_read(uint32_t view, void* _Nullable* _Nonnull content);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
