#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "metal/compute_harness.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
}

namespace {

using rasm::test::approx_vec;
using rasm::test::expected_value;
using rasm::test::metal::Buffer_binding;
using rasm::test::metal::Compute_error;
using rasm::test::metal::Compute_harness;
using rasm::test::metal::Texture_binding;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double float_tolerance = 0.000002;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto checked = [](auto result) {
    INFO(result.error_or(Compute_error{}).detail);
    REQUIRE(result.has_value());
    return *std::move(result);
};

inline constexpr auto buffer_for = [](const Compute_harness& harness, const auto& values) { return checked(harness.buffer(std::as_bytes(std::span{values}))); };

inline constexpr auto texture_pass =
    [](const Compute_harness& harness, std::string_view entry, MTLSize extent, std::span<const Buffer_binding> buffers, std::span<const std::array<float, 4>> input_pixels) {
        const id<MTLTexture> output = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite));
        const id<MTLTexture> input = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(input_pixels)));
        const std::array pair_textures{Texture_binding{.index = 0, .texture = output}, Texture_binding{.index = 1, .texture = input}};
        const auto dispatched = harness.dispatch(entry, extent, buffers, std::nullopt, pair_textures);
        INFO(dispatched.error_or(Compute_error{}).detail);
        REQUIRE_THAT(dispatched, expected_value());
        return checked(harness.read_texture<std::array<float, 4>>(output));
    };

inline constexpr auto assert_pixels = [](std::span<const std::array<float, 4>> actual, std::span<const std::array<float, 4>> expected, double tolerance) {
    REQUIRE(actual.size() == expected.size());
    std::ranges::for_each(std::views::zip(std::views::iota(std::size_t{0}, actual.size()), actual, expected), [&](const auto& pair) {
        const auto& [index, received, wanted] = pair;
        CAPTURE(index);
        CHECK_THAT(received, approx_vec(wanted, tolerance, 0.0));
    });
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Spans selects inclusive hue and luminance intervals across wrap seams and direction", "[gpu][analysis]") {
    @autoreleasepool {
        const auto [axis, low, high, descending, expected] = GENERATE(table<packed_float3, float, float, std::uint32_t, std::array<std::array<float, 4>, 5>>({
            {{1, 0, 0}, 0.9F, 0.1F, 0U, {{{1.0F / 24, 1, 1, 0}, {23.0F / 24, 1, 0, 0}, {0.5F, 0, 1, 0}, {1.0F / 6, 0, 1, 0}, {0, 0, 0, 0}}}},
            {{1, 0, 0}, 0.9F, 0.1F, 1U, {{{-1.0F / 24, 1, 0, 0}, {-23.0F / 24, 1, 1, 0}, {-0.5F, 0, 0, 0}, {-1.0F / 6, 0, 0, 0}, {0, 0, 0, 0}}}},
            {{1, 0, 0}, 1.0F / 6, 0.5F, 0U, {{{1.0F / 24, 0, 0, 0}, {23.0F / 24, 0, 0, 0}, {0.5F, 1, 0, 0}, {1.0F / 6, 1, 0, 0}, {0, 0, 0, 0}}}},
            {{0, 0, 1}, 0.3F, 0.5F, 0U, {{{0.4375F, 1, 0, 0}, {0.4375F, 1, 0, 0}, {0.5F, 1, 0, 0}, {0.25F, 0, 0, 0}, {0, 0, 0, 0}}}},
        }));
        CAPTURE(axis.x, axis.z, low, high, descending);
        const std::array<std::array<float, 4>, 5> stored{{{0.5F, 0, 0.375F, 0.5F}, {0.375F, 0, 0.5F, 0.5F}, {0, 1, 0, 1}, {1, 0, 0, 1}, {0.5F, 0, 0.5F, 0}}};
        const std::array parameters{
            Spans_parameters{
                .axis = axis,
                .style = {.saturation_scale = 1, .style = grading_style_code_video, .encoding = {}},
                .luminance = {.x = 0.25F, .y = 0.5F, .z = 0.25F},
                .low = low,
                .high = high,
                .descending = descending,
            },
        };
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const std::array bindings{Buffer_binding{.index = 0, .buffer = buffer_for(harness, parameters)}};
        assert_pixels(texture_pass(harness, "spans", MTLSizeMake(stored.size(), 1, 1), bindings, stored), expected, float_tolerance);
    }
}

TEST_CASE("Normal scores invert signed Gaussian tails independently in each channel", "[gpu][analysis]") {
    @autoreleasepool {
        const std::array<std::array<float, 4>, 3> tails{{{0.5F, -0.25F, 0.01F, -0.001F}, {-0.5F, 0.25F, -0.01F, 0.001F}, {1e-6F, -1e-6F, 0.1F, -0.4F}}};
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const auto pixels = texture_pass(harness, "normal_scores", MTLSizeMake(tails.size(), 1, 1), {}, tails);
        REQUIRE(pixels.size() == tails.size());
        const auto quantile = [](float tail) {
            const auto [first, last] = std::ranges::fold_left(std::views::iota(0, 56), std::pair{0.0, 10.0}, [probability = std::abs(static_cast<double>(tail))](auto bounds, int) {
                const auto [lo, hi] = bounds;
                const double mid = (lo + hi) / 2;
                return std::erfc(mid / std::numbers::sqrt2) / 2 > probability ? std::pair{mid, hi} : std::pair{lo, mid};
            });
            return std::copysign((first + last) / 2, static_cast<double>(tail));
        };
        std::ranges::for_each(std::views::zip(pixels, tails), [&](const auto& row) {
            const auto& [actual, source] = row;
            CAPTURE(source);
            CHECK_THAT(actual, approx_vec(source | std::views::transform(quantile), 0.0002, 0.0));
        });
    }
}
