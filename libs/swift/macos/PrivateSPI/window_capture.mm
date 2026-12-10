#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "window_capture.h"

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGImage.h>

#include <cstddef>
#include <cstdint>
#include <limits>

#include "boundary.hpp"

// --- [CONSTANTS] -----------------------------------------------------------------------

extern "C" {

[[gnu::nothrow]] CFArrayRef _Nullable rasm_raw_sls_hw_capture_window_list(std::int32_t connection, const std::uint32_t* window_ids, std::int32_t count, std::uint32_t options) CF_RETURNS_RETAINED
    __asm__("_SLSHWCaptureWindowList") __attribute__((weak_import));
[[gnu::nothrow]] void rasm_raw_cg_image_set_caching_flags(CGImageRef image, std::uint32_t flags) __asm__("_CGImageSetCachingFlags") __attribute__((weak_import));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" CFArrayRef _Nullable rasm_window_capture_backing_store_copy(const std::int32_t connection,
                                                                       const std::uint32_t* const window_ids,
                                                                       const std::size_t count,
                                                                       const enum rasm_sls_window_capture_flags options) noexcept {
    return (count == 0U || count > static_cast<std::size_t>(std::numeric_limits<std::int32_t>::max()))
               ? nullptr
               : rasm::private_spi::invoke_weak<&rasm_raw_sls_hw_capture_window_list>(nullptr, connection, window_ids, static_cast<std::int32_t>(count), static_cast<std::uint32_t>(options));
}

extern "C" void rasm_window_image_caching_flags_set(const CGImageRef image, const std::uint32_t flags) noexcept { rasm::private_spi::invoke_weak<&rasm_raw_cg_image_set_caching_flags>(image, flags); }
