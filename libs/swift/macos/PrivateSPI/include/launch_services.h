#pragma once

#include <CoreFoundation/CFBase.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [CONSTANTS] -----------------------------------------------------------------------

enum : int32_t {
    ls_default_session_id CF_SWIFT_NAME(kLSDefaultSessionID) = -2,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[clang::weak_import, gnu::nothrow]] CF_RETURNS_RETAINED CF_REFINED_FOR_SWIFT CFTypeRef _Nullable ls_copy_meta_application_information_item(int32_t session, CFStringRef key) __asm__(
    "__LSCopyMetaApplicationInformationItem");
static __typeof__(&ls_copy_meta_application_information_item) _Nullable const spi_weak_ls_copy_meta_application_information_item CF_SWIFT_NAME(_LSCopyMetaApplicationInformationItem) = &ls_copy_meta_application_information_item;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
