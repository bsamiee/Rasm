#pragma once

#include <errno.h>

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFError.h>
#include <CoreFoundation/CFURL.h>
#include <os/base.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [VALUES] --------------------------------------------------------------------------

#define XATTR_QUARANTINE_NAME "com.apple.quarantine"

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __swift__
typedef const struct CF_BRIDGED_TYPE(NSURL) __CFURL* CFURLRef;
#endif

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(CFURL.copyOriginalPath(self:error:)) static inline CFURLRef
    _Nullable cf_url_copy_original_path(CFURLRef url, CFErrorRef _Nullable* _Nullable CF_NOESCAPE error) CF_RETURNS_RETAINED {
    extern OS_WEAK_IMPORT OS_NOTHROW __attribute__((external_source_symbol(language = "C", defined_in = "Security"))) CFURLRef _Nullable SecTranslocateCreateOriginalPathForURL(
        CFURLRef url, CFErrorRef _Nullable* _Nullable CF_NOESCAPE error) CF_RETURNS_RETAINED;
    return &SecTranslocateCreateOriginalPathForURL != nullptr ? SecTranslocateCreateOriginalPathForURL(url, error)
           : error == nullptr                                 ? nullptr
                                                              : (*error = CFErrorCreate(kCFAllocatorDefault, kCFErrorDomainPOSIX, ENOSYS, nullptr), nullptr);
}

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
