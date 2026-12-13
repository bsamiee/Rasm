#include "images.hpp"

#include <cmath>
#include <ranges>

#include "bench/deterministic_lcg.hpp"

namespace rasm::bench::imaging {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double highlight_share = 0.002;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto natural_pixels(Extent extent, Deterministic_lcg& lcg) -> std::vector<std::array<float, 4>> {
    const std::array phases{lcg.next_unit() * 6.283, lcg.next_unit() * 6.283, lcg.next_unit() * 6.283};
    return std::views::indices(extent.pixels()) | std::views::transform([&](std::size_t at) {
        const double across = static_cast<double>(at % extent.width) / static_cast<double>(extent.width);
        const double down = static_cast<double>(at / extent.width) / static_cast<double>(extent.height);
        const auto channel = [&](std::size_t plane) {
            const double wave = 0.5 + (0.4 * std::sin((across * (7.0 + static_cast<double>(plane))) + (down * 5.0) + phases[plane]));
            return static_cast<float>(std::max(0.0, wave + (lcg.next_signed_unit() * 0.05)));
        };
        const float boost = lcg.next_unit() < highlight_share ? 8.0F : 1.0F;
        return std::array{channel(0U) * boost, channel(1U) * boost, channel(2U) * boost, 1.0F};
    }) | std::ranges::to<std::vector>();
}

auto flat_pixels(Extent extent, std::uint32_t frame) -> std::vector<std::array<float, 4>> {
    const float level = 0.25F * static_cast<float>(frame + 1U);
    return std::vector(extent.pixels(), std::array{level, level, level, 1.0F});
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto extent_of(const benchmark::State& state) -> Extent { return {.width = static_cast<std::uint32_t>(state.range(0)), .height = static_cast<std::uint32_t>(state.range(1))}; }

auto image_of(const test::metal::Compute_harness& harness, Extent extent, std::uint32_t frame, Content content) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    Deterministic_lcg lcg{imaging_seed ^ (frame * 0x9E37'79B9U) ^ (extent.width * 31U) ^ extent.height};
    const auto pixels = content == Content::flat ? flat_pixels(extent, frame) : natural_pixels(extent, lcg);
    return harness.texture(extent.size(), MTLPixelFormatRGBA32Float, sampled_usage, std::as_bytes(std::span{pixels}));
}

auto plane_of(const test::metal::Compute_harness& harness, Extent extent, MTLPixelFormat format) -> std::expected<id<MTLTexture>, test::metal::Compute_error> {
    return harness.texture(extent.size(), format, sampled_usage);
}

auto sized(benchmark::Benchmark* registered) -> benchmark::Benchmark* {
    std::ranges::for_each(resolutions, [registered](const auto& size) { registered->Args({size[0], size[1]}); });
    return registered->ArgNames({"width", "height"})->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
}

auto swept(benchmark::Benchmark* registered, const std::string& parameter, std::span<const std::array<std::int64_t, 2>> sizes, std::span<const std::int64_t> values) -> benchmark::Benchmark* {
    std::ranges::for_each(sizes, [&](const auto& size) { std::ranges::for_each(values, [&](std::int64_t value) { registered->Args({size[0], size[1], value}); }); });
    return registered->ArgNames({"width", "height", parameter})->UseManualTime()->Unit(benchmark::kMicrosecond);
}

}
