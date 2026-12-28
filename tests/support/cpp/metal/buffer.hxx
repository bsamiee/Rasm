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
auto buffer_span(id<MTLBuffer> _Nullable buffer [[clang::lifetimebound]]) noexcept -> std::span<Element> {
    const auto contents = buffer != nil && buffer.storageMode == MTLStorageModeShared ? static_cast<Element*>(buffer.contents) : nullptr;
#pragma clang unsafe_buffer_usage begin
    return contents != nullptr ? std::span<Element>{contents, buffer.length / sizeof(Element)} : std::span<Element>{};
#pragma clang unsafe_buffer_usage end
}

}
