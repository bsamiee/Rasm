#pragma once

#if !__has_feature(objc_arc)
#error "Metal test support requires Objective-C ARC"
#endif

#import <Metal/MTLBuffer.h>

#include <span>
#include <type_traits>

namespace test::metal {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Element>
    requires std::is_trivially_copyable_v<Element>
auto buffer_span(id<MTLBuffer> _Nonnull buffer) noexcept -> std::span<Element> {
    const auto contents = buffer.storageMode == MTLStorageModeShared ? static_cast<Element*>(buffer.contents) : nullptr;
    const auto size = buffer.length;
#pragma clang unsafe_buffer_usage begin
    return contents != nullptr && size % sizeof(Element) == 0U ? std::span<Element>{contents, size / sizeof(Element)} : std::span<Element>{};
#pragma clang unsafe_buffer_usage end
}

}
