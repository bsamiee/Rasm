#pragma once

#include <CoreFoundation/CFBase.h>
#import <Foundation/NSObject.h>

#include <concepts>
#include <cstddef>
#include <functional>
#include <memory>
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

template <typename Handle, Handle NullValue, auto Release>
class Unique_resource {
public:
    explicit Unique_resource(const Handle handle = NullValue) noexcept
        : handle_{handle} {}

    ~Unique_resource() noexcept { reset(); }

    Unique_resource(const Unique_resource&) = delete;
    auto operator=(const Unique_resource&) -> Unique_resource& = delete;

    Unique_resource(Unique_resource&& other) noexcept
        : handle_{std::exchange(other.handle_, NullValue)} {}

    auto operator=(Unique_resource&& other) noexcept -> Unique_resource& {
        if (this != &other) {
            reset(std::exchange(other.handle_, NullValue));
        }
        return *this;
    }

    auto get() const noexcept -> Handle { return handle_; }

    explicit operator bool() const noexcept { return handle_ != NullValue; }

    auto reset(const Handle next = NullValue) noexcept -> void {
        if (const Handle prior = std::exchange(handle_, next); prior != NullValue) {
            Release(prior);
        }
    }

private:
    Handle handle_;
};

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

template <auto* Symbol, typename... Args>
    requires std::is_void_v<std::invoke_result_t<decltype(Symbol), Args...>>
auto invoke_weak(Args&&... args) noexcept -> void {
    if (Symbol == nullptr) {
        return;
    }
    contain([&] { Symbol(std::forward<Args>(args)...); });
}

template <auto* Symbol, typename Fallback, typename... Args>
    requires(!std::is_void_v<std::invoke_result_t<decltype(Symbol), Args...>>)
auto invoke_weak(Fallback fallback, Args&&... args) noexcept -> std::invoke_result_t<decltype(Symbol), Args...> {
    using Result = std::invoke_result_t<decltype(Symbol), Args...>;
    if (Symbol == nullptr) {
        return static_cast<Result>(std::move(fallback));
    }
    return contain(std::move(fallback), [&] -> Result { return Symbol(std::forward<Args>(args)...); });
}

inline auto objc_cast(const id _Nullable object, const Class _Nullable cls) noexcept -> id _Nullable { return (object != nil && cls != Nil && [object isKindOfClass:cls]) ? object : nil; }

template <typename Element>
auto span_of(Element* const _Nullable data, const std::size_t count) noexcept -> std::span<Element> {
    return data != nullptr ? std::span<Element>{data, count} : std::span<Element>{};
}

inline auto bytes_of(const void* const _Nullable data, const std::size_t length) noexcept -> std::span<const std::byte> { return span_of(static_cast<const std::byte*>(data), length); }

}
