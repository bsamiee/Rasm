#pragma once

#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <memory>
#include <optional>
#include <span>
#include <type_traits>

#pragma clang assume_nonnull begin

namespace ca {

// --- [TYPES] ---------------------------------------------------------------------------

struct CfDeleter {
    auto operator()(CFTypeRef ref) const noexcept -> void { CFRelease(ref); }
};

template <typename Ref>
using CfRef = std::unique_ptr<std::remove_pointer_t<Ref>, CfDeleter>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pointee>
auto bridge_release(std::unique_ptr<Pointee, CfDeleter> ref) noexcept -> id _Nullable {
    return CFBridgingRelease(ref.release());
}

template <typename Ref, CFTypeID (*TypeID)()>
auto cast_cf(id value) noexcept -> Ref _Nullable {
    const auto ref = (__bridge CFTypeRef)value;
    return CFGetTypeID(ref) == TypeID() ? (__bridge_retained Ref)value : nullptr;
}

inline auto bytes_of(const void* _Nullable first, std::size_t count) noexcept -> std::span<const std::byte> {
    if (first == nullptr || count == 0U) {
        return {};
    }
#pragma clang unsafe_buffer_usage begin
    return std::span<const std::byte>{static_cast<const std::byte*>(first), count};
#pragma clang unsafe_buffer_usage end
}

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto read_pod(std::span<const std::byte> bytes, std::size_t offset) noexcept -> std::optional<Value> {
    if (offset > bytes.size() || sizeof(Value) > bytes.size() - offset) {
        return std::nullopt;
    }
    std::array<std::byte, sizeof(Value)> storage{};
    std::ranges::copy(bytes.subspan(offset, sizeof(Value)), storage.begin());
    return std::bit_cast<Value>(storage);
}

}

#pragma clang assume_nonnull end
