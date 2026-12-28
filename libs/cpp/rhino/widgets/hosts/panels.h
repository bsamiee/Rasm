#pragma once

#include <stdint.h>

#include "rhino/errors.h"
#include "rhino/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_panel_visible(uint32_t document, rhino_uuid panel, bool selected, bool* visible);

[[gnu::nothrow]] rhino_status rhino_panel_open(uint32_t document, rhino_uuid panel, bool selected);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
