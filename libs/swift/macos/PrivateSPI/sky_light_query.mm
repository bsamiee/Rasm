#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "sky_light_query.h"

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreFoundation/CFNumber.h>
#include <CoreFoundation/CFUUID.h>
#include <CoreGraphics/CGError.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <optional>
#include <type_traits>
#include <utility>

#include "boundary.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

static_assert(sizeof(rasm_sls_window_snapshot) == 104U);
static_assert(alignof(rasm_sls_window_snapshot) == 8U);
static_assert(offsetof(rasm_sls_window_snapshot, bounds) == 0U);
static_assert(offsetof(rasm_sls_window_snapshot, corner_radii) == 32U);
static_assert(offsetof(rasm_sls_window_snapshot, tags) == 64U);
static_assert(offsetof(rasm_sls_window_snapshot, window_id) == 72U);
static_assert(offsetof(rasm_sls_window_snapshot, has_corner_radii) == 100U);
static_assert(std::is_trivially_copyable_v<rasm_sls_window_snapshot>);

}

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {

[[gnu::nothrow]] rasm_sls_window_query_result _Nullable rasm_raw_sls_window_query_windows(std::int32_t connection, CFArrayRef window_ids, std::uint64_t options) CF_RETURNS_RETAINED
    __asm__("_SLSWindowQueryWindows") __attribute__((weak_import));
[[gnu::nothrow]] rasm_sls_window_iterator _Nullable rasm_raw_sls_window_query_result_copy_windows(rasm_sls_window_query_result result) CF_RETURNS_RETAINED __asm__("_SLSWindowQueryResultCopyWindows")
    __attribute__((weak_import));
[[gnu::nothrow]] bool rasm_raw_sls_window_iterator_advance(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorAdvance") __attribute__((weak_import));
[[gnu::nothrow]] std::uint32_t rasm_raw_sls_window_iterator_get_window_id(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetWindowID") __attribute__((weak_import));
[[gnu::nothrow]] std::uint32_t rasm_raw_sls_window_iterator_get_parent_id(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetParentID") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_window_iterator_get_pid(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetPID") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_window_iterator_get_level(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetLevel") __attribute__((weak_import));
[[gnu::nothrow]] CGRect rasm_raw_sls_window_iterator_get_bounds(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetBounds") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_window_iterator_get_owner(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetOwner") __attribute__((weak_import));
[[gnu::nothrow]] CFStringRef _Nullable rasm_raw_sls_window_iterator_copy_title(rasm_sls_window_iterator iterator) CF_RETURNS_RETAINED __asm__("_SLSWindowIteratorCopyTitle")
    __attribute__((weak_import));
[[gnu::nothrow]] std::uint32_t rasm_raw_sls_window_iterator_get_attributes(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetAttributes") __attribute__((weak_import));
[[gnu::nothrow]] float rasm_raw_sls_window_iterator_get_alpha(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetAlpha") __attribute__((weak_import));
[[gnu::nothrow]] std::uint64_t rasm_raw_sls_window_iterator_get_tags(rasm_sls_window_iterator iterator) __asm__("_SLSWindowIteratorGetTags") __attribute__((weak_import));
[[gnu::nothrow]] CFArrayRef _Nullable rasm_raw_sls_window_iterator_get_resolved_corner_radii(rasm_sls_window_iterator iterator) CF_RETURNS_RETAINED __asm__("_SLSWindowIteratorGetResolvedCornerRadii")
    __attribute__((weak_import));
[[gnu::nothrow]] rasm_sls_space_iterator _Nullable rasm_raw_sls_window_iterator_copy_spaces(rasm_sls_window_iterator iterator) CF_RETURNS_RETAINED __asm__("_SLSWindowIteratorCopySpaces")
    __attribute__((weak_import));

[[gnu::nothrow]] rasm_sls_managed_display_iterator _Nullable rasm_raw_sls_window_query_result_copy_managed_displays(rasm_sls_window_query_result result) CF_RETURNS_RETAINED
    __asm__("_SLSWindowQueryResultCopyManagedDisplays") __attribute__((weak_import));
[[gnu::nothrow]] bool rasm_raw_sls_managed_display_iterator_advance(rasm_sls_managed_display_iterator iterator) __asm__("_SLSManagedDisplayIteratorAdvance") __attribute__((weak_import));
[[gnu::nothrow]] CFUUIDBytes rasm_raw_sls_managed_display_iterator_get_uuid_bytes(rasm_sls_managed_display_iterator iterator) __asm__("_SLSManagedDisplayIteratorGetUUIDBytes")
    __attribute__((weak_import));
[[gnu::nothrow]] rasm_sls_space_iterator _Nullable rasm_raw_sls_managed_display_iterator_copy_managed_spaces(rasm_sls_managed_display_iterator iterator) CF_RETURNS_RETAINED
    __asm__("_SLSManagedDisplayIteratorCopyManagedSpaces") __attribute__((weak_import));
[[gnu::nothrow]] bool rasm_raw_sls_space_iterator_advance(rasm_sls_space_iterator iterator) __asm__("_SLSSpaceIteratorAdvance") __attribute__((weak_import));
[[gnu::nothrow]] std::uint64_t rasm_raw_sls_space_iterator_get_space_id(rasm_sls_space_iterator iterator) __asm__("_SLSSpaceIteratorGetSpaceID") __attribute__((weak_import));
[[gnu::nothrow]] std::uint32_t rasm_raw_sls_space_iterator_get_type(rasm_sls_space_iterator iterator) __asm__("_SLSSpaceIteratorGetType") __attribute__((weak_import));
[[gnu::nothrow]] std::uint64_t rasm_raw_sls_space_iterator_get_attributes(rasm_sls_space_iterator iterator) __asm__("_SLSSpaceIteratorGetAttributes") __attribute__((weak_import));

[[gnu::nothrow]] std::int32_t rasm_raw_sls_find_window_and_owner(std::int32_t connection,
                                                                 std::int32_t zero,
                                                                 std::int32_t one,
                                                                 std::int32_t other,
                                                                 const CGPoint* screen,
                                                                 CGPoint* local,
                                                                 std::uint32_t* window_id,
                                                                 std::int32_t* owner) __asm__("_SLSFindWindowAndOwner") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_find_window_by_geometry(std::int32_t connection,
                                                                   std::int32_t zero,
                                                                   std::int32_t one,
                                                                   std::int32_t other,
                                                                   const CGPoint* screen,
                                                                   CGPoint* local,
                                                                   std::uint32_t* window_id,
                                                                   std::int32_t* _Nullable owner) __asm__("_SLSFindWindowByGeometry") __attribute__((weak_import));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <auto* Symbol, typename Fallback, typename... Args>
auto read_weak(Fallback fallback, Args&&... args) noexcept -> std::invoke_result_t<decltype(Symbol), Args...> {
    using Result = std::invoke_result_t<decltype(Symbol), Args...>;
    return Symbol != nullptr ? Symbol(std::forward<Args>(args)...) : static_cast<Result>(std::move(fallback));
}

auto decode_corner_radius(const CFArrayRef array, const CFIndex index) noexcept -> std::optional<double> {
    const CFTypeRef entry = CFArrayGetValueAtIndex(array, index);
    if (entry == nullptr || CFGetTypeID(entry) != CFNumberGetTypeID()) {
        return std::nullopt;
    }
    double value = 0.0;
    return CFNumberGetValue(static_cast<CFNumberRef>(entry), kCFNumberDoubleType, &value) != 0 ? std::optional<double>{value} : std::nullopt;
}

auto read_corner_radii(const rasm_sls_window_iterator iterator) noexcept -> std::optional<rasm_corner_radii> {
    if (&rasm_raw_sls_window_iterator_get_resolved_corner_radii == nullptr) {
        return std::nullopt;
    }
    const rasm::private_spi::Cf_ptr<CFArrayRef> array{rasm_raw_sls_window_iterator_get_resolved_corner_radii(iterator)};
    if (array == nullptr || CFArrayGetCount(array.get()) != 4) {
        return std::nullopt;
    }
    const std::array values{
        decode_corner_radius(array.get(), 0),
        decode_corner_radius(array.get(), 1),
        decode_corner_radius(array.get(), 2),
        decode_corner_radius(array.get(), 3),
    };
    return std::ranges::all_of(values, [](const std::optional<double> value) static noexcept { return value.has_value(); }) ? std::optional{rasm_corner_radii{
                                                                                                                                  .top_leading = *values[0],
                                                                                                                                  .top_trailing = *values[1],
                                                                                                                                  .bottom_trailing = *values[2],
                                                                                                                                  .bottom_leading = *values[3],
                                                                                                                              }}
                                                                                                                            : std::nullopt;
}

}

// --- [WINDOWS]

extern "C" rasm_sls_window_query_result _Nullable rasm_sls_window_query_windows_create(const std::int32_t connection, const CFArrayRef window_ids, const rasm_sls_window_query_flags options) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_window_query_windows>(nullptr, connection, window_ids, static_cast<std::uint64_t>(options));
}

extern "C" rasm_sls_window_iterator _Nullable rasm_sls_window_query_result_windows_copy(const rasm_sls_window_query_result result) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_window_query_result_copy_windows>(nullptr, result);
}

extern "C" bool rasm_sls_window_iterator_next(const rasm_sls_window_iterator iterator, const rasm_sls_window_snapshot_flags flags, rasm_sls_window_snapshot* const out_snapshot) noexcept {
    return rasm::private_spi::contain(false, [&] {
        *out_snapshot = {};
        if (!read_weak<&rasm_raw_sls_window_iterator_advance>(false, iterator)) {
            return false;
        }
        const std::optional<rasm_corner_radii> radii =
            (static_cast<std::uint32_t>(flags) & static_cast<std::uint32_t>(rasm_sls_window_snapshot_flag_corner_radii)) != 0U ? read_corner_radii(iterator) : std::nullopt;
        *out_snapshot = rasm_sls_window_snapshot{
            .bounds = read_weak<&rasm_raw_sls_window_iterator_get_bounds>(CGRectZero, iterator),
            .corner_radii = radii.value_or(rasm_corner_radii{}),
            .tags = read_weak<&rasm_raw_sls_window_iterator_get_tags>(0ULL, iterator),
            .window_id = read_weak<&rasm_raw_sls_window_iterator_get_window_id>(0U, iterator),
            .parent_id = read_weak<&rasm_raw_sls_window_iterator_get_parent_id>(0U, iterator),
            .owner_pid = read_weak<&rasm_raw_sls_window_iterator_get_pid>(0, iterator),
            .owner_connection = read_weak<&rasm_raw_sls_window_iterator_get_owner>(0, iterator),
            .level = read_weak<&rasm_raw_sls_window_iterator_get_level>(0, iterator),
            .attributes = read_weak<&rasm_raw_sls_window_iterator_get_attributes>(0U, iterator),
            .alpha = read_weak<&rasm_raw_sls_window_iterator_get_alpha>(0.0F, iterator),
            .has_corner_radii = radii.has_value() ? 1U : 0U,
        };
        return true;
    });
}

extern "C" CFStringRef _Nullable rasm_sls_window_iterator_title_copy(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_window_iterator_copy_title>(nullptr, iterator);
}

extern "C" rasm_sls_space_iterator _Nullable rasm_sls_window_iterator_spaces_copy(const rasm_sls_window_iterator iterator) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_window_iterator_copy_spaces>(nullptr, iterator);
}

extern "C" std::int32_t rasm_sls_window_and_owner_find(
    const std::int32_t connection, const CGPoint screen_point, CGPoint* const out_local_point, std::uint32_t* const out_window_id, std::int32_t* const out_owner_connection) noexcept {
    *out_local_point = CGPointZero;
    *out_window_id = 0U;
    *out_owner_connection = 0;
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_find_window_and_owner>(
        static_cast<std::int32_t>(kCGErrorNotImplemented), connection, 0, 1, 0, &screen_point, out_local_point, out_window_id, out_owner_connection);
}

extern "C" std::int32_t rasm_sls_geometry_window_find(
    const std::int32_t connection, const CGPoint screen_point, CGPoint* const out_local_point, std::uint32_t* const out_window_id, std::int32_t* const _Nullable out_owner_connection) noexcept {
    *out_local_point = CGPointZero;
    *out_window_id = 0U;
    if (out_owner_connection != nullptr) {
        *out_owner_connection = 0;
    }
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_find_window_by_geometry>(
        static_cast<std::int32_t>(kCGErrorNotImplemented), connection, 0, 1, 0, &screen_point, out_local_point, out_window_id, out_owner_connection);
}

// --- [SPACES]

extern "C" rasm_sls_managed_display_iterator _Nullable rasm_sls_managed_display_iterator_copy(const rasm_sls_window_query_result result) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_window_query_result_copy_managed_displays>(nullptr, result);
}

extern "C" bool rasm_sls_managed_display_iterator_advance(const rasm_sls_managed_display_iterator iterator) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_managed_display_iterator_advance>(false, iterator);
}

extern "C" CFUUIDBytes rasm_sls_managed_display_iterator_uuid_bytes_get(const rasm_sls_managed_display_iterator iterator) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_managed_display_iterator_get_uuid_bytes>(CFUUIDBytes{}, iterator);
}

extern "C" rasm_sls_space_iterator _Nullable rasm_sls_managed_display_iterator_spaces_copy(const rasm_sls_managed_display_iterator iterator) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_managed_display_iterator_copy_managed_spaces>(nullptr, iterator);
}

extern "C" bool rasm_sls_space_iterator_advance(const rasm_sls_space_iterator iterator) noexcept { return rasm::private_spi::invoke_weak<&rasm_raw_sls_space_iterator_advance>(false, iterator); }

extern "C" std::uint64_t rasm_sls_space_iterator_id_get(const rasm_sls_space_iterator iterator) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_space_iterator_get_space_id>(0ULL, iterator);
}

extern "C" std::uint32_t rasm_sls_space_iterator_type_get(const rasm_sls_space_iterator iterator) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_space_iterator_get_type>(0U, iterator);
}

extern "C" std::uint64_t rasm_sls_space_iterator_attributes_get(const rasm_sls_space_iterator iterator) noexcept {
    return rasm::private_spi::invoke_weak<&rasm_raw_sls_space_iterator_get_attributes>(0ULL, iterator);
}
