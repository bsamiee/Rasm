#pragma once

#import <Metal/MTLBuffer.h>

#include <span>
#include <type_traits>

#include "data/outcomes/borrowed.hxx"

namespace test::metal {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Element>
    requires std::is_trivially_copyable_v<Element>
auto buffer_span(id<MTLBuffer> _Nullable buffer [[clang::lifetimebound]]) noexcept -> std::span<Element> {
    const auto contents = buffer != nil && buffer.storageMode == MTLStorageModeShared ? static_cast<Element*>(buffer.contents) : nullptr;
    return data::outcomes::borrowed(contents, buffer.length / sizeof(Element));
}

}
