#include "raster.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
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
    const auto area = static_cast<double>(finer.width) * finer.height * finer.depth;
    const auto averaged = [&](std::span<Stored> output, const auto& columns, const auto& rows, const auto& slices) {
        std::array<double, 4U> sums{};
        std::ranges::for_each(slices, [&](const auto& slice) {
            std::ranges::for_each(rows, [&](const auto& row) {
                std::ranges::for_each(columns, [&](const auto& column) {
                    const auto weight = column.second * row.second * slice.second;
                    const auto pixel = texel<const Stored>(finer, lanes, column.first, row.first, slice.first);
                    std::ranges::transform(pixel, sums, sums.begin(), [weight](Stored held, double sum) { return sum + weight * static_cast<double>(held); });
                });
            });
        });
        std::ranges::transform(sums | std::views::take(lanes), output.begin(), [area](double sum) {
            const auto mean = sum / area;
            return static_cast<Stored>(std::is_integral_v<Stored> ? std::rint(mean) : mean);
        });
    };
    const auto along = [&](std::uint32_t Image_level::* length, const auto& visit) {
        std::ranges::for_each(std::views::indices(coarser.*length), [&](std::uint32_t at) { visit(at, covered(at, finer.*length, coarser.*length)); });
    };
    along(&Image_level::depth, [&](std::uint32_t z, const auto& slices) {
        along(&Image_level::height, [&](std::uint32_t y, const auto& rows) {
            along(&Image_level::width, [&](std::uint32_t x, const auto& columns) { averaged(texel<Stored>(coarser, lanes, x, y, z), columns, rows, slices); });
        });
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
    auto pixels = pixels_.view();
    std::ranges::for_each(std::views::indices(shape.levels), [&](std::uint32_t at) {
        auto& level = levels_[at];
        level = shape.level(at);
        level.first = pixels.data();
        pixels = pixels.subspan(level.slice * level.depth);
    });
}

auto selected_levels(const Image& image, std::size_t first, std::size_t count, std::optional<std::size_t> plane) -> std::vector<Image_level> {
    const auto levels = data::outcomes::borrowed(image.level, image.levels);
    const auto chosen = first < levels.size() && count <= levels.size() - first ? levels.subspan(first, count) : std::span<const Image_level>{};
    const auto sliced = [&](std::size_t at) {
        const auto slice = [at](Image_level level) {
            const auto bytes = data::outcomes::borrowed(static_cast<std::byte*>(level.first), level.depth * level.slice);
            level.first = bytes.subspan(at * level.slice).data();
            level.depth = 1U;
            return level;
        };
        return std::ranges::all_of(chosen, [at](const Image_level& level) { return at < level.depth; }) ? chosen | std::views::transform(slice) | std::ranges::to<std::vector>()
                                                                                                        : std::vector<Image_level>{};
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
