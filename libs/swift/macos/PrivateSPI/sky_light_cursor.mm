#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "sky_light_cursor.h"

#import <AppKit/NSCursor.h>
#include <CoreFoundation/CFBase.h>
#include <CoreFoundation/CFCGTypes.h>
#include <CoreGraphics/CGError.h>
#import <Foundation/NSObjCRuntime.h>
#import <Foundation/NSObject.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <string_view>

#include "boundary.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

static_assert(sizeof(rasm_sls_cursor_image_info) == 80U);
static_assert(alignof(rasm_sls_cursor_image_info) == 8U);
static_assert(offsetof(rasm_sls_cursor_image_info, reserved) == 76U);

}

@interface NSCursor (RASMSkyLightCursor)
- (NSInteger)_coreCursorType;
@end

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" {

[[gnu::nothrow]] std::int32_t rasm_raw_sls_current_cursor_seed() __asm__("_SLSCurrentCursorSeed") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_current_cursor_location(std::int32_t connection, CGPoint* location) __asm__("_SLSGetCurrentCursorLocation") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_warp_cursor_position(std::int32_t connection, CGPoint location) __asm__("_SLSWarpCursorPosition") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_cursor_scale(std::int32_t connection, float* scale) __asm__("_SLSGetCursorScale") __attribute__((weak_import));
[[gnu::nothrow]] const char* _Nullable rasm_raw_sls_cursor_name_for_system_cursor(std::int32_t cursor) __asm__("_SLSCursorNameForSystemCursor") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_global_cursor_data_size(std::int32_t connection, std::int32_t* length) __asm__("_SLSGetGlobalCursorDataSize") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_global_cursor_data(std::int32_t connection,
                                                                  void* _Nullable data,
                                                                  std::int32_t* length,
                                                                  std::int32_t* _Nullable row_bytes,
                                                                  CGRect* bounds,
                                                                  CGPoint* hot_spot,
                                                                  std::int32_t* _Nullable depth,
                                                                  std::int32_t* _Nullable components,
                                                                  std::int32_t* _Nullable bits) __asm__("_SLSGetGlobalCursorData") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_system_defined_cursor_data_size(std::int32_t connection, std::int32_t cursor, std::int32_t* length) __asm__("_SLSGetSystemDefinedCursorDataSize")
    __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_sls_get_system_defined_cursor_data(std::int32_t connection,
                                                                          std::int32_t cursor,
                                                                          void* _Nullable data,
                                                                          std::int32_t* length,
                                                                          std::int32_t* _Nullable row_bytes,
                                                                          CGRect* bounds,
                                                                          CGPoint* hot_spot,
                                                                          std::int32_t* _Nullable depth,
                                                                          std::int32_t* _Nullable components,
                                                                          std::int32_t* _Nullable bits) __asm__("_SLSGetSystemDefinedCursorData") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_core_cursor_get_data_size(std::int32_t connection, std::int32_t cursor, std::int32_t* length) __asm__("_CoreCursorGetDataSize") __attribute__((weak_import));
[[gnu::nothrow]] std::int32_t rasm_raw_core_cursor_get_data(std::int32_t connection,
                                                            std::int32_t cursor,
                                                            void* _Nullable data,
                                                            std::int32_t* length,
                                                            std::int32_t* _Nullable row_bytes,
                                                            CGSize* size,
                                                            CGPoint* _Nullable hot_spot,
                                                            std::int32_t* _Nullable depth,
                                                            std::int32_t* _Nullable components,
                                                            std::int32_t* _Nullable bits,
                                                            std::int32_t* frames,
                                                            std::int32_t* duration) __asm__("_CoreCursorGetData") __attribute__((weak_import));
}

namespace {

template <typename Read>
auto read_cursor_buffer(const std::size_t capacity, std::size_t& out_length, rasm_sls_cursor_image_info& out_info, Read&& read) noexcept -> std::int32_t {
    out_length = 0U;
    out_info = {};
    if (capacity > static_cast<std::size_t>(INT32_MAX)) {
        return static_cast<std::int32_t>(kCGErrorIllegalArgument);
    }
    auto length = static_cast<std::int32_t>(capacity);
    const std::int32_t status = std::invoke(std::forward<Read>(read), length);
    if (status == kCGErrorSuccess) {
        out_info.length = length;
        out_length = length > 0 ? std::min(static_cast<std::size_t>(length), capacity) : 0U;
    }
    return status;
}

}

extern "C" std::int32_t rasm_sls_cursor_seed_get() noexcept {
    return rasm::private_spi::contain(0, [] { return &rasm_raw_sls_current_cursor_seed != nullptr ? rasm_raw_sls_current_cursor_seed() : 0; });
}

extern "C" std::int32_t rasm_sls_cursor_location_get(const std::int32_t connection, CGPoint* const out_location) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_location = CGPointZero;
        return &rasm_raw_sls_get_current_cursor_location != nullptr ? rasm_raw_sls_get_current_cursor_location(connection, out_location) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_cursor_warp(const std::int32_t connection, const CGPoint location) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return &rasm_raw_sls_warp_cursor_position != nullptr ? rasm_raw_sls_warp_cursor_position(connection, location) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_cursor_scale_get(const std::int32_t connection, float* const out_scale) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_scale = 1.0F;
        return &rasm_raw_sls_get_cursor_scale != nullptr ? rasm_raw_sls_get_cursor_scale(connection, out_scale) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" const char* _Nullable rasm_sls_system_cursor_name_get(const std::int32_t cursor) noexcept {
    return rasm::private_spi::contain(std::optional<std::string_view>{},
                                      [&] -> std::optional<std::string_view> {
                                          const char* const name = &rasm_raw_sls_cursor_name_for_system_cursor != nullptr ? rasm_raw_sls_cursor_name_for_system_cursor(cursor) : nullptr;
                                          return name != nullptr ? std::optional<std::string_view>{name} : std::nullopt;
                                      })
        .transform(&std::string_view::data)
        .value_or(nullptr);
}

extern "C" std::int32_t rasm_sls_global_cursor_data_size_get(const std::int32_t connection, std::int32_t* const out_length) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_length = 0;
        return &rasm_raw_sls_get_global_cursor_data_size != nullptr ? rasm_raw_sls_get_global_cursor_data_size(connection, out_length) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_global_cursor_data_read(
    const std::int32_t connection, std::uint8_t* const data, const std::size_t capacity, std::size_t* const out_length, rasm_sls_cursor_image_info* const out_info) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return read_cursor_buffer(capacity, *out_length, *out_info, [&](std::int32_t& length) noexcept {
            return &rasm_raw_sls_get_global_cursor_data != nullptr
                       ? rasm_raw_sls_get_global_cursor_data(
                             connection, data, &length, &out_info->row_bytes, &out_info->bounds, &out_info->hot_spot, &out_info->depth, &out_info->components, &out_info->bits)
                       : static_cast<std::int32_t>(kCGErrorNotImplemented);
        });
    });
}

extern "C" std::int32_t rasm_sls_system_cursor_data_size_get(const std::int32_t connection, const std::int32_t cursor, std::int32_t* const out_length) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_length = 0;
        return &rasm_raw_sls_get_system_defined_cursor_data_size != nullptr ? rasm_raw_sls_get_system_defined_cursor_data_size(connection, cursor, out_length)
                                                                            : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_system_cursor_data_read(const std::int32_t connection,
                                                         const std::int32_t cursor,
                                                         std::uint8_t* const data,
                                                         const std::size_t capacity,
                                                         std::size_t* const out_length,
                                                         rasm_sls_cursor_image_info* const out_info) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return read_cursor_buffer(capacity, *out_length, *out_info, [&](std::int32_t& length) noexcept {
            return &rasm_raw_sls_get_system_defined_cursor_data != nullptr
                       ? rasm_raw_sls_get_system_defined_cursor_data(
                             connection, cursor, data, &length, &out_info->row_bytes, &out_info->bounds, &out_info->hot_spot, &out_info->depth, &out_info->components, &out_info->bits)
                       : static_cast<std::int32_t>(kCGErrorNotImplemented);
        });
    });
}

extern "C" std::int32_t rasm_sls_core_cursor_data_size_get(const std::int32_t connection, const std::int32_t cursor, std::int32_t* const out_length) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        *out_length = 0;
        return &rasm_raw_core_cursor_get_data_size != nullptr ? rasm_raw_core_cursor_get_data_size(connection, cursor, out_length) : static_cast<std::int32_t>(kCGErrorNotImplemented);
    });
}

extern "C" std::int32_t rasm_sls_core_cursor_data_read(const std::int32_t connection,
                                                       const std::int32_t cursor,
                                                       std::uint8_t* const data,
                                                       const std::size_t capacity,
                                                       std::size_t* const out_length,
                                                       rasm_sls_cursor_image_info* const out_info) noexcept {
    return rasm::private_spi::contain(static_cast<std::int32_t>(kCGErrorNotImplemented), [&] {
        return read_cursor_buffer(capacity, *out_length, *out_info, [&](std::int32_t& length) noexcept {
            if (&rasm_raw_core_cursor_get_data == nullptr) {
                return static_cast<std::int32_t>(kCGErrorNotImplemented);
            }
            CGSize size{};
            const std::int32_t status = rasm_raw_core_cursor_get_data(
                connection, cursor, data, &length, &out_info->row_bytes, &size, &out_info->hot_spot, &out_info->depth, &out_info->components, &out_info->bits, &out_info->frames, &out_info->duration);
            if (status == kCGErrorSuccess) {
                out_info->bounds = CGRect{.origin = CGPointZero, .size = size};
            }
            return status;
        });
    });
}

extern "C" bool rasm_sls_cursor_core_type_get(const CFTypeRef cursor, std::int32_t* const out_type) noexcept {
    return rasm::private_spi::contain(false, [&] {
        *out_type = 0;
        NSCursor* const ns_cursor = rasm::private_spi::objc_cast((__bridge NSObject*)cursor, [NSCursor class]);
        if (ns_cursor == nil || ![ns_cursor respondsToSelector:@selector(_coreCursorType)]) {
            return false;
        }
        const NSInteger raw_type = [ns_cursor _coreCursorType];
        if (raw_type < INT32_MIN || raw_type > INT32_MAX) {
            return false;
        }
        *out_type = static_cast<std::int32_t>(raw_type);
        return true;
    });
}
