#include "metal/objects.hxx"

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
#include "graphics/emulation/image.hxx"
#include "graphics/emulation/raster.hxx"
#include "graphics/shading/textures.h"

#pragma clang assume_nonnull begin

using graphics::emulation::Image_lane;
using graphics::emulation::Image_level;
using graphics::emulation::Image_scalar;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct By_memory {
    static auto operator()(const shading_texture_memory& left, const shading_texture_memory& right) -> bool {
        const auto layout = [](const shading_texture_memory& item) static {
            return std::tie(item.first, item.row, item.slice, item.width, item.height, item.depth, item.pictures, item.lanes, item.scalar);
        };
        return layout(left) < layout(right);
    }
};

struct Registry {
    std::mutex lock{};
    std::map<shading_texture_memory, std::weak_ptr<MTLTexture>, By_memory> textures{};
};

static_assert(std::to_underlying(Image_scalar::float32) == shading_texture_scalar_float32 && std::to_underlying(Image_scalar::unorm8) == shading_texture_scalar_unorm8);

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

// --- [REGISTRY]

auto registry() -> Registry& {
    [[clang::no_destroy]] static Registry held{};
    return held;
}

template <std::invocable Make>
auto found_or(const shading_texture_memory& memory, Make make) -> std::shared_ptr<MTLTexture> {
    auto& [lock, textures] = registry();
    const std::unique_lock held{lock};
    std::erase_if(textures, [](const auto& entry) static { return entry.second.expired(); });
    auto& entry = textures[memory];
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

// --- [OBJECTS]

NSObject::~NSObject() = default;

MTLDevice::~MTLDevice() = default;

auto MTLDevice::shared() -> id<MTLDevice> {
    [[clang::no_destroy]] static const id<MTLDevice> device{std::make_shared<MTLDevice>()};
    return device;
}

MTLComputePipelineState::~MTLComputePipelineState() = default;

MTLLibrary::~MTLLibrary() = default;

MTL4CommandQueue::~MTL4CommandQueue() = default;

// --- [ALLOCATIONS]

auto MTLAllocation::occupied() const -> Occupied { return {}; }

MTLResource::~MTLResource() = default;

auto MTLBuffer::occupied() const -> Occupied {
    const auto held = bytes_.view();
    return {.first = held.data(), .length = held.size(), .row = held.size(), .width = held.size()};
}

auto Occupied::overlaps(const Occupied& other) const -> bool {
    const auto left = std::bit_cast<std::uintptr_t>(first);
    const auto right = std::bit_cast<std::uintptr_t>(other.first);
    const auto& [lower, upper] = left <= right ? std::tie(*this, other) : std::tie(other, *this);
    const auto apart = std::max(left, right) - std::min(left, right);
    const auto column = lower.row > 0U ? apart % lower.row : 0U;
    const bool beside = lower.row == upper.row && column >= lower.width && upper.width <= lower.row - column;
    return first != nullptr && other.first != nullptr && upper.length > 0U && apart < lower.length && !beside;
}

// --- [TEXTURES]

MTLTexture::MTLTexture(const shading_texture_memory& stated, std::vector<Image_level> levels, std::shared_ptr<const void> kept, std::array<Image_lane, 4U> swizzle)
    : memory_{stated},
      levels_{std::move(levels)},
      kept_{std::move(kept)},
      image_{.level = levels_.data(), .levels = static_cast<std::uint32_t>(levels_.size()), .lanes = stated.lanes, .scalar = scalar_of(stated), .swizzle = swizzle} {}

auto MTLTexture::pixelFormat() const -> MTLPixelFormat { return static_cast<MTLPixelFormat>(graphics::emulation::format_of({.scalar = image_.scalar, .lanes = image_.lanes})); }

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
    return std::bit_cast<MTLResourceID>(&pictured_);
}

auto MTLTexture::allocatedSize() const -> std::uint64_t { return std::ranges::fold_left(levels_ | std::views::transform(&Image_level::bytes), std::uint64_t{}, std::plus{}); }

auto MTLTexture::occupied() const -> Occupied {
    const auto& level = levels_.front();
    const auto across = std::size_t{level.width} * image_.lanes * graphics::emulation::scalar_size(image_.scalar);
    return {.first = static_cast<const std::byte*>(level.first), .length = level.occupied(across), .row = level.row, .width = across};
}

auto MTLTexture::view(std::size_t first, std::size_t count, std::optional<std::size_t> plane, const MTLTextureSwizzleChannels& channels) const -> std::shared_ptr<MTLTexture> {
    auto chosen = graphics::emulation::selected_levels(image_, first, count, plane);
    const auto make = [&] {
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
    return chosen.empty() ? nullptr : make();
}

auto registered(std::shared_ptr<MTLTexture> made) -> std::shared_ptr<MTLTexture> {
    return found_or(made->memory(), [&] { return made; });
}

auto registered(const shading_texture_memory& stated) -> std::shared_ptr<MTLTexture> {
    const auto memory = spaced(stated);
    return found_or(memory, [&] { return std::make_shared<MTLTexture>(memory, std::vector{level_of(memory)}); });
}

#pragma clang assume_nonnull end
