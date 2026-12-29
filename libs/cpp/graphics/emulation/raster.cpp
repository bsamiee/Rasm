#include "raster.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "image.hxx"

namespace graphics::emulation {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto covered(std::uint32_t at, std::uint32_t wide, std::uint32_t narrow) {
    const auto first = std::uint64_t{at} * wide;
    const auto last = first + wide;
    return std::views::iota(first / narrow, (last + narrow - 1U) / narrow) | std::views::transform([=](std::uint64_t index) {
        const auto start = index * narrow;
        return std::pair{index, static_cast<double>(std::min(last, start + narrow) - std::max(first, start))};
    });
}

template <typename Stored>
auto texel(const Image_level& level, std::uint32_t lanes, std::uint64_t x, std::uint64_t y, std::uint64_t z) -> std::span<Stored> {
    const auto stride = sizeof(Stored) * lanes;
    const auto length = (level.depth - 1U) * level.slice + (level.height - 1U) * level.row + level.width * stride;
    const auto bytes = data::outcomes::borrowed(static_cast<std::byte*>(level.first), length);
    const auto pixel = bytes.subspan(z * level.slice + y * level.row + x * stride, stride);
    return data::outcomes::borrowed(static_cast<Stored*>(__builtin_assume_aligned(pixel.data(), alignof(Stored))), lanes);
}

template <typename Stored>
auto reduce(const Image_level& finer, const Image_level& coarser, std::uint32_t lanes) -> void {
    const auto averaged = [&](std::uint32_t x, std::uint32_t y, std::uint32_t z) {
        std::array<double, 4U> sums{};
        double area{};
        std::ranges::for_each(covered(z, finer.depth, coarser.depth), [&](const auto& slice) {
            std::ranges::for_each(covered(y, finer.height, coarser.height), [&](const auto& row) {
                std::ranges::for_each(covered(x, finer.width, coarser.width), [&](const auto& column) {
                    const auto weight = column.second * row.second * slice.second;
                    std::ranges::transform(texel<const Stored>(finer, lanes, column.first, row.first, slice.first), sums, sums.begin(), [weight](Stored held, double sum) {
                        return sum + weight * static_cast<double>(held);
                    });
                    area += weight;
                });
            });
        });
        std::ranges::transform(sums | std::views::take(lanes), texel<Stored>(coarser, lanes, x, y, z).begin(), [&](double sum) {
            const auto mean = sum / area;
            return static_cast<Stored>(std::is_integral_v<Stored> ? std::rint(mean) : mean);
        });
    };
    std::ranges::for_each(std::views::indices(coarser.depth), [&](std::uint32_t z) {
        std::ranges::for_each(std::views::indices(coarser.height), [&](std::uint32_t y) { std::ranges::for_each(std::views::indices(coarser.width), [&](std::uint32_t x) { averaged(x, y, z); }); });
    });
}

}

// --- [SHAPES]

auto Raster_shape::level(std::uint32_t at) const -> Image_level {
    const auto halved = [at](std::uint32_t length) { return std::cmp_less(at, std::bit_width(length)) ? length >> at : 1U; };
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

// --- [PIXELS]

Raster::Raster(const Raster_shape& shape)
    : pixels_{shape.bytes()}, levels_(shape.levels), image_{.level = levels_.data(), .levels = shape.levels, .lanes = shape.lanes, .scalar = shape.scalar} {
    std::ranges::transform(std::views::indices(shape.levels), levels_.begin(), [&](std::uint32_t at) { return shape.level(at); });
    std::vector<std::size_t> offsets(levels_.size());
    std::transform_exclusive_scan(levels_.begin(), levels_.end(), offsets.begin(), 0UZ, std::plus{}, [](const Image_level& size) static { return size.slice * size.depth; });
    std::ranges::transform(levels_, offsets, levels_.begin(), [this](Image_level size, std::size_t offset) {
        size.first = pixels_.view().subspan(offset, size.slice * size.depth).data();
        return size;
    });
}

auto selected_levels(const Image& image, std::size_t first, std::size_t count, std::optional<std::size_t> plane) -> std::vector<Image_level> {
    const auto levels = data::outcomes::borrowed(image.level, image.levels);
    const auto chosen = first < levels.size() && count <= levels.size() - first ? levels.subspan(first, count) : std::span<const Image_level>{};
    const auto sliced = [&](std::size_t at) {
        const auto slice = [at](Image_level level) {
#pragma clang unsafe_buffer_usage begin
            level.first = static_cast<std::byte*>(level.first) + at * level.slice;
#pragma clang unsafe_buffer_usage end
            level.depth = 1U;
            return level;
        };
        return !chosen.empty() && at < chosen.back().depth ? chosen | std::views::transform(slice) | std::ranges::to<std::vector>() : std::vector<Image_level>{};
    };
    return plane ? sliced(*plane) : std::vector<Image_level>{std::from_range, chosen};
}

auto smaller_levels(const Image& picture, bool volume) -> std::unique_ptr<const Raster> {
    const auto& whole = *picture.level;
    const auto halved = [](std::uint32_t length) static { return std::max(length / 2U, 1U); };
    const auto longest = std::max({whole.width, whole.height, volume ? whole.depth : 1U});
    const auto made = [&] {
        auto smaller = std::make_unique<Raster>(Raster_shape{
            .scalar = picture.scalar,
            .volume = volume,
            .lanes = picture.lanes,
            .width = halved(whole.width),
            .height = halved(whole.height),
            .depth = volume ? halved(whole.depth) : whole.depth,
            .levels = static_cast<std::uint32_t>(std::bit_width(longest)) - 1U,
        });
        const auto levels = smaller->levels();
        with_image_scalar(picture.scalar, [&]<typename Stored>(Stored, float) {
            std::ranges::for_each(std::views::indices(levels.size()), [&](std::size_t at) { reduce<Stored>(at > 0U ? levels[at - 1U] : whole, levels[at], picture.lanes); });
        });
        return smaller;
    };
    return longest > 1U ? made() : nullptr;
}

}
