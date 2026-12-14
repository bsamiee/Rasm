#pragma once

#include <CoreFoundation/CFBase.h>
#include <stdint.h>

#include "weak_symbol.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [CONSTANTS] -----------------------------------------------------------------------

enum : int32_t {
    ls_default_session_id = -2,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

SPI_WEAK_SYMBOL(CF_RETURNS_RETAINED CFTypeRef _Nullable, ls_copy_meta_application_information_item, _LSCopyMetaApplicationInformationItem, int32_t session, CFStringRef key);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
