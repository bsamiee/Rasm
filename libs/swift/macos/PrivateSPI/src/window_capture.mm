#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <CoreFoundation/CFArray.h>
#include <CoreFoundation/CFBase.h>
#include <CoreGraphics/CGImage.h>

#include <climits>
#include <cstddef>
#include <cstdint>

#include "boundary.hpp"
#include "window_overlay.h"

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
                                                                       const std::uint32_t options) noexcept {
    return rasm::private_spi::contain(
        nullptr, [&]->CFArrayRef _Nullable {
            if (&rasm_raw_sls_hw_capture_window_list == nullptr || count == 0U || count > static_cast<std::size_t>(INT_MAX)) {
                return nullptr;
            }
            return rasm_raw_sls_hw_capture_window_list(connection, window_ids, static_cast<std::int32_t>(count), options);
        });
}

extern "C" void rasm_window_image_caching_flags_set(const CGImageRef image, const std::uint32_t flags) noexcept {
    rasm::private_spi::contain([&] {
        if (&rasm_raw_cg_image_set_caching_flags != nullptr) {
            rasm_raw_cg_image_set_caching_flags(image, flags);
        }
    });
}
