#pragma once

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] __attribute__((swift_name("quarantineExtendedAttributeName()"))) static inline const char* _Nullable quarantine_xattr_name_get(void) {
    [[clang::weak_import]] extern const char quarantine_xattr_name[] __asm__("__qtn_xattr_name");
    return quarantine_xattr_name;
}

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
