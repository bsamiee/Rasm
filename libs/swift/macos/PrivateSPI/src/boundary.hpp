#pragma once

#include <CoreFoundation/CFBase.h>
#import <Foundation/NSObject.h>

#include <concepts>
#include <cstddef>
#include <functional>
#include <span>
#include <type_traits>
#include <utility>

#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

namespace rasm::private_spi {

// --- [TYPES] ---------------------------------------------------------------------------

struct Cf_release {
    auto operator()(const CFTypeRef _Nullable object) const noexcept -> void {
        if (object != nullptr) {
            CFRelease(object);
        }
    }
};

template <typename Handle>
using Cf_ptr = std::unique_ptr<std::remove_pointer_t<Handle>, Cf_release>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::invocable Operation>
auto contain(Operation&& operation) noexcept -> void {
    @autoreleasepool {
        try {
            std::invoke(std::forward<Operation>(operation));
        } catch (...) {
            return;
        }
    }
}

template <typename Fallback, std::invocable Operation>
auto contain(Fallback&& fallback, Operation&& operation) noexcept -> std::invoke_result_t<Operation> {
    @autoreleasepool {
        try {
            return std::invoke(std::forward<Operation>(operation));
        } catch (...) {
            return static_cast<std::invoke_result_t<Operation>>(std::forward<Fallback>(fallback));
        }
    }
}

inline auto objc_cast(const id _Nullable object, const Class _Nullable cls) noexcept -> id _Nullable { return (object != nil && cls != Nil && [object isKindOfClass:cls]) ? object : nil; }

#pragma clang unsafe_buffer_usage begin

template <typename Element>
auto span_of(Element* const _Nullable data, std::size_t count) noexcept -> std::span<Element> {
    return data != nullptr ? std::span<Element>{data, count} : std::span<Element>{};
}

inline auto bytes_of(const void* const _Nullable data, std::size_t length) noexcept -> std::span<const std::byte> { return span_of(static_cast<const std::byte*>(data), length); }

#pragma clang unsafe_buffer_usage end

}
