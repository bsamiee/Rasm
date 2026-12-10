#include "quarantine.h"

#include <spawn.h>
#include <sys/_types/_pid_t.h>

#include <cerrno>
#include <cstdint>
#include <type_traits>

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {
extern const char rasm_raw_qtn_xattr_name[] __asm__("__qtn_xattr_name") __attribute__((weak_import));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

static_assert(std::is_same_v<pid_t, std::int32_t>);
static_assert(std::is_same_v<int, std::int32_t>);

extern "C" {
[[gnu::nothrow]] pid_t rasm_raw_responsibility_pid_get(pid_t process) __asm__("_responsibility_get_pid_responsible_for_pid") __attribute__((weak_import));
[[gnu::nothrow]] int rasm_raw_responsibility_spawnattrs_disclaim_set(posix_spawnattr_t _Nullable* _Nonnull attributes, int disclaim) __asm__("_responsibility_spawnattrs_setdisclaim")
    __attribute__((weak_import));
}

extern "C" const char* _Nullable rasm_quarantine_xattr_name_get() noexcept { return &rasm_raw_qtn_xattr_name != nullptr ? static_cast<const char*>(rasm_raw_qtn_xattr_name) : nullptr; }

extern "C" std::int32_t rasm_responsibility_pid_get(std::int32_t pid) noexcept {
    if (&rasm_raw_responsibility_pid_get == nullptr) {
        errno = ENOSYS;
        return -1;
    }
    return rasm_raw_responsibility_pid_get(pid);
}

extern "C" std::int32_t rasm_responsibility_spawnattrs_disclaim_set(posix_spawnattr_t _Nullable* _Nonnull attributes, bool disclaim) noexcept {
    return &rasm_raw_responsibility_spawnattrs_disclaim_set != nullptr ? rasm_raw_responsibility_spawnattrs_disclaim_set(attributes, static_cast<int>(disclaim)) : ENOSYS;
}
