#pragma once

#include <os/base.h>
#include <sys/cdefs.h>

__BEGIN_DECLS

// --- [VALUES] --------------------------------------------------------------------------

[[gnu::nothrow]] OS_SWIFT_NAME(quarantineExtendedAttributeName()) static inline const char* _Nullable quarantine_xattr_name_get(void) {
    [[clang::weak_import]] extern const char quarantine_xattr_name[] __asm__("__qtn_xattr_name");
    return quarantine_xattr_name;
}

__END_DECLS
