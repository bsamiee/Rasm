#pragma once

#include <CoreFoundation/CFBase.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [CONSTANTS] -----------------------------------------------------------------------

enum : int32_t {
    kLSDefaultSessionID = -2,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[clang::weak_import, gnu::nothrow]] CFTypeRef _Nullable _LSCopyMetaApplicationInformationItem(int32_t session, CFStringRef key) CF_RETURNS_RETAINED;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
