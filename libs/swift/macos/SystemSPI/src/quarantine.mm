#include "quarantine.h"

#include <spawn.h>

#include <cstdint>
#include <type_traits>

#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {
extern const char rasm_raw_qtn_xattr_name[] __asm__("__qtn_xattr_name");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

static_assert(std::is_same_v<pid_t, std::int32_t>);
static_assert(std::is_same_v<int, std::int32_t>);

extern "C" {
[[gnu::nothrow]] pid_t rasm_raw_responsibility_pid_get(pid_t process) __asm__("_responsibility_get_pid_responsible_for_pid");
[[gnu::nothrow]] int rasm_raw_responsibility_spawnattrs_disclaim_set(posix_spawnattr_t _Nullable* _Nonnull attributes, int disclaim) __asm__("_responsibility_spawnattrs_setdisclaim");
}

extern "C" const char* rasm_quarantine_xattr_name_get() noexcept { return static_cast<const char*>(rasm_raw_qtn_xattr_name); }

extern "C" std::int32_t rasm_responsibility_pid_get(std::int32_t pid) noexcept { return rasm_raw_responsibility_pid_get(pid); }

extern "C" std::int32_t rasm_responsibility_spawnattrs_disclaim_set(posix_spawnattr_t _Nullable* _Nonnull attributes, bool disclaim) noexcept {
    return rasm_raw_responsibility_spawnattrs_disclaim_set(attributes, static_cast<int>(disclaim));
}
