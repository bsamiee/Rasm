#include <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "graphics/emulation/formats.hxx"
#include "graphics/emulation/raster.hxx"

#pragma clang assume_nonnull begin

using graphics::emulation::Image;
using graphics::emulation::Image_lane;
using graphics::emulation::Image_level;
using graphics::emulation::Image_scalar;

static_assert(std::to_underlying(Image_scalar::float32) == shading_texture_scalar_float32 && std::to_underlying(Image_scalar::unorm8) == shading_texture_scalar_unorm8);

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEMORY]

auto scalar_of(const shading_texture_memory& memory) -> Image_scalar { return static_cast<Image_scalar>(memory.scalar); }

auto spaced(shading_texture_memory memory) -> shading_texture_memory {
    memory.row = memory.row > 0U ? memory.row : std::uint64_t{memory.width} * memory.lanes * graphics::emulation::scalar_size(scalar_of(memory));
    memory.slice = memory.slice > 0U ? memory.slice : memory.row * memory.height;
    return memory;
}

auto level_of(const shading_texture_memory& memory) -> Image_level {
    return {.first = memory.first, .row = memory.row, .slice = memory.slice, .width = memory.width, .height = memory.height, .depth = std::max({memory.depth, memory.pictures, 1U})};
}

auto key_of(const shading_texture_memory& memory) {
    return std::tuple{memory.first, memory.row, memory.slice, memory.width, memory.height, memory.depth, memory.pictures, memory.lanes, memory.scalar};
}

// --- [REGISTRY]

struct Registry {
    std::mutex lock{};
    std::map<decltype(key_of(std::declval<const shading_texture_memory&>())), std::weak_ptr<MTLTexture>> textures{};
};

auto registry() -> Registry& {
    [[clang::no_destroy]] static Registry held{};
    return held;
}

template <std::invocable Make>
auto found_or(const shading_texture_memory& memory, Make make) -> std::shared_ptr<MTLTexture> {
    auto& [lock, textures] = registry();
    const std::unique_lock held{lock};
    std::erase_if(textures, [](const auto& entry) static { return entry.second.expired(); });
    auto& entry = textures[key_of(memory)];
    const auto live = entry.lock();
    const auto texture = live != nullptr ? live : std::invoke(make);
    entry = texture;
    return texture;
}

// --- [SWIZZLES]

auto lane_of(MTLTextureSwizzle stated, const std::array<Image_lane, 4U>& held) -> Image_lane {
    switch (stated) {
    case MTLTextureSwizzleZero:
        return Image_lane::zero;
    case MTLTextureSwizzleOne:
        return Image_lane::one;
    case MTLTextureSwizzleRed:
        return held[0];
    case MTLTextureSwizzleGreen:
        return held[1];
    case MTLTextureSwizzleBlue:
        return held[2];
    case MTLTextureSwizzleAlpha:
        return held[3];
    }
    __builtin_verbose_trap("MTLTextureSwizzle", "a swizzle names no lane");
}

}

// --- [ALLOCATIONS]

auto Occupied::overlaps(const Occupied& other) const -> bool {
    const auto left = std::bit_cast<std::uintptr_t>(first);
    const auto right = std::bit_cast<std::uintptr_t>(other.first);
    const auto& [lower, upper] = left <= right ? std::tie(*this, other) : std::tie(other, *this);
    const auto apart = std::max(left, right) - std::min(left, right);
    const auto column = lower.row > 0U ? apart % lower.row : 0U;
    const bool beside = lower.row == upper.row && column >= lower.width && upper.width <= lower.row - column;
    return first != nullptr && other.first != nullptr && upper.length > 0U && apart < lower.length && !beside;
}

auto MTLCreateSystemDefaultDevice() -> id<MTLDevice> {
    [[clang::no_destroy]] static const id<MTLDevice> device{std::make_shared<MTLDevice>()};
    return device;
}

// --- [TEXTURES]

MTLTexture::MTLTexture(const shading_texture_memory& stated, std::vector<Image_level> levels, std::shared_ptr<const void> kept, std::array<Image_lane, 4U> swizzle)
    : memory_{stated},
      levels_{std::move(levels)},
      kept_{std::move(kept)},
      image_{.level = levels_.data(), .levels = static_cast<std::uint32_t>(levels_.size()), .lanes = stated.lanes, .scalar = scalar_of(stated), .swizzle = swizzle} {}

auto MTLTexture::pixelFormat() const -> MTLPixelFormat { return static_cast<MTLPixelFormat>(graphics::emulation::format_of({.scalar = image_.scalar, .lanes = image_.lanes})); }

auto MTLTexture::occupied() const -> Occupied {
    const auto& [first, row, slice, width, height, depth, lanes, scalar] =
        std::tie(memory_.first, memory_.row, memory_.slice, memory_.width, memory_.height, image_.level->depth, memory_.lanes, image_.scalar);
    const auto across = std::size_t{width} * lanes * graphics::emulation::scalar_size(scalar);
    return {.first = static_cast<const std::byte*>(first), .length = (depth - 1U) * slice + (height - 1U) * row + across, .row = row, .width = across};
}

auto MTLTexture::gpuResourceID() -> MTLResourceID {
    std::call_once(pictured_once_, [&] {
        const bool averages = graphics::emulation::with_image_scalar(image_.scalar, []<typename Stored>(Stored, float full) static { return !std::is_integral_v<Stored> || full > 1.0F; });
        smaller_ = kept_ == nullptr && averages ? graphics::emulation::smaller_levels(image_, memory_.depth > 0U) : nullptr;
        pictured_levels_ = levels_;
        pictured_levels_.append_range(smaller_ != nullptr ? smaller_->levels() : std::span<const Image_level>{});
        pictured_ = image_;
        pictured_.level = pictured_levels_.data();
        pictured_.levels = static_cast<std::uint32_t>(pictured_levels_.size());
    });
    return {std::bit_cast<std::uint64_t>(&pictured_)};
}

auto MTLTexture::view(std::size_t first, std::size_t count, std::optional<std::size_t> plane, const MTLTextureSwizzleChannels& channels) const -> std::shared_ptr<MTLTexture> {
    const auto make = [&] {
        std::vector<Image_level> chosen{std::from_range, levels().subspan(first, count)};
        std::ranges::for_each(plane, [&](std::size_t at) {
            std::ranges::for_each(chosen, [at](Image_level& held) {
#pragma clang unsafe_buffer_usage begin
                held.first = static_cast<std::byte*>(held.first) + at * held.slice;
#pragma clang unsafe_buffer_usage end
                held.depth = 1U;
            });
        });
        const auto& [red, green, blue, alpha] = channels;
        auto memory = memory_;
        const auto& level = chosen.front();
        memory.first = level.first;
        memory.row = level.row;
        memory.slice = level.slice;
        memory.width = level.width;
        memory.height = level.height;
        memory.depth = !plane && memory.depth > 0U ? level.depth : 0U;
        memory.pictures = plane ? 0U : memory.pictures;
        const auto lane = [&](MTLTextureSwizzle stated) { return lane_of(stated, image_.swizzle); };
        return std::make_shared<MTLTexture>(memory, std::move(chosen), kept_, std::array{lane(red), lane(green), lane(blue), lane(alpha)});
    };
    const bool valid = first < levels_.size() && count > 0U && count <= levels_.size() - first && (!plane || *plane < levels_[first + count - 1U].depth);
    return valid ? make() : nullptr;
}

auto registered(std::shared_ptr<MTLTexture> made) -> std::shared_ptr<MTLTexture> {
    return found_or(made->memory(), [&] { return made; });
}

template <>
auto object_at<MTLTexture>(void* _Nullable stated) -> std::shared_ptr<MTLTexture> {
    const auto taken = [](const shading_texture_memory& memory) static { return found_or(memory, [&] { return std::make_shared<MTLTexture>(memory, std::vector{level_of(memory)}); }); };
    return stated != nullptr ? taken(spaced(*static_cast<const shading_texture_memory*>(stated))) : nullptr;
}

#pragma clang assume_nonnull end
