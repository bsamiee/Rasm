#pragma once

#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFBundle.h>
#include <CoreFoundation/CFString.h>
#include <CoreFoundation/CFURL.h>

CF_EXTERN_C_BEGIN
CF_ASSUME_NONNULL_BEGIN
CF_IMPLICIT_BRIDGING_ENABLED

// --- [VALUES] --------------------------------------------------------------------------

#define CF_BUNDLE_KEY(name, stem) \
    [[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(bundle##stem##Key()) static inline CFStringRef cf_bundle_##name##_key(void) { \
        [[clang::weak_import]] \
        __attribute__((external_source_symbol(language = "C", defined_in = "CoreFoundation"))) extern const CFStringRef _Nullable key_##name __asm__("__kCFBundle" #stem "Key"); \
        return &key_##name != nullptr && key_##name != nullptr ? key_##name : CFSTR("CFBundle" #stem); \
    }

CF_BUNDLE_KEY(display_name, DisplayName)
CF_BUNDLE_KEY(document_types, DocumentTypes)
CF_BUNDLE_KEY(short_version_string, ShortVersionString)
CF_BUNDLE_KEY(type_extensions, TypeExtensions)
CF_BUNDLE_KEY(type_role, TypeRole)
CF_BUNDLE_KEY(url_schemes, URLSchemes)
CF_BUNDLE_KEY(url_types, URLTypes)

#undef CF_BUNDLE_KEY

#ifdef __swift__
typedef struct CF_BRIDGED_TYPE(id) __CFBundle* CFBundleRef;
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(createUniqueBundle(_:_:)) static inline CFBundleRef _Nullable cf_bundle_create_unique(CFAllocatorRef _Nullable allocator, CFURLRef url) CF_RETURNS_RETAINED {
    [[clang::weak_import, gnu::nothrow]] __attribute__((external_source_symbol(language = "C", defined_in = "CoreFoundation"))) extern CFBundleRef _Nullable create_unique(
        CFAllocatorRef _Nullable, CFURLRef) __asm__("__CFBundleCreateUnique") CF_RETURNS_RETAINED;
    return &create_unique != nullptr ? create_unique(allocator, url) : nullptr;
}

[[nodiscard, gnu::nothrow]] CF_SWIFT_NAME(CFBundle.copyInfoPlistURL(self:)) static inline CFURLRef _Nullable cf_bundle_copy_info_plist_url(CFBundleRef bundle) CF_RETURNS_RETAINED {
    [[clang::weak_import, gnu::nothrow]] __attribute__((external_source_symbol(language = "C", defined_in = "CoreFoundation"))) extern CFURLRef _Nullable copy_info_plist_url(CFBundleRef) __asm__(
        "__CFBundleCopyInfoPlistURL") CF_RETURNS_RETAINED;
    return &copy_info_plist_url != nullptr ? copy_info_plist_url(bundle) : nullptr;
}

CF_IMPLICIT_BRIDGING_DISABLED
CF_ASSUME_NONNULL_END
CF_EXTERN_C_END
