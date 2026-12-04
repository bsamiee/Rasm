#pragma once

#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <memory>
#include <optional>
#include <ranges>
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

inline auto run_on_main_async(dispatch_block_t block) noexcept -> void {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

inline auto run_on_main_sync(dispatch_block_t block) noexcept -> void {
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_sync(dispatch_get_main_queue(), block);
    }
}

inline auto bytes_of(const void* _Nullable first, std::size_t count) noexcept -> std::span<const std::byte> {
    if (first == nullptr || count == 0U) {
        return {};
    }
#pragma clang unsafe_buffer_usage begin
    return std::span<const std::byte>{static_cast<const std::byte*>(first), count};
#pragma clang unsafe_buffer_usage end
}

inline auto bytes_of(CFDataRef data) noexcept -> std::span<const std::byte> { return bytes_of(CFDataGetBytePtr(data), static_cast<std::size_t>(CFDataGetLength(data))); }

template <typename Element = CFTypeRef>
auto elements(CFArrayRef array) noexcept {
    return std::views::iota(CFIndex{0}, CFArrayGetCount(array)) | std::views::transform([array](CFIndex index) noexcept { return static_cast<Element>(CFArrayGetValueAtIndex(array, index)); });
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
