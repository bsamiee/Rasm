#include "raster.hpp"

#include <algorithm>
#include <ranges>

namespace graphics::emulation {

// --- [TYPES] ---------------------------------------------------------------------------

auto Raster_shape::level(std::uint32_t at) const -> Image_level {
    const auto halved = [at](std::uint32_t length) { return std::max(length >> at, 1U); };
    const Image_level extent{.width = halved(width), .height = halved(height), .depth = volume ? halved(depth) : depth};
    const auto row = std::size_t{extent.width} * lanes * scalar_size(scalar);
    return {.row = row, .slice = row * extent.height, .width = extent.width, .height = extent.height, .depth = extent.depth};
}

auto Raster_shape::bytes() const -> std::size_t {
    return std::ranges::fold_left(std::views::indices(levels), 0UZ, [this](std::size_t held, std::uint32_t at) {
        const auto size = level(at);
        return held + size.slice * size.depth;
    });
}

Raster::Raster(const Raster_shape& shape)
    : pixels_{std::make_unique_for_overwrite<std::byte[]>(shape.bytes())}, image_{.levels = shape.levels, .lanes = shape.lanes, .scalar = shape.scalar} {
    levels_.reserve(shape.levels);
    std::ranges::fold_left(std::views::indices(shape.levels), 0UZ, [&](std::size_t offset, std::uint32_t at) {
        auto size = shape.level(at);
#pragma clang unsafe_buffer_usage begin
        size.first = pixels_.get() + offset;
#pragma clang unsafe_buffer_usage end
        levels_.push_back(size);
        return offset + size.slice * size.depth;
    });
    image_.level = levels_.data();
}

}
