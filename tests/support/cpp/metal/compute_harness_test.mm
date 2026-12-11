#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstdint>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "metal/compute_harness.hpp"

namespace {

using rasm::test::metal::Buffer_binding;
using rasm::test::metal::Compute_error;
using rasm::test::metal::Compute_failure;
using rasm::test::metal::Compute_harness;
using rasm::test::metal::Texture_binding;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
auto require_ok(std::expected<T, Compute_error> outcome) -> T {
    INFO(outcome.error_or(Compute_error{}).detail);
    REQUIRE(outcome.has_value());
    return *std::move(outcome);
}

auto require_done(std::expected<void, Compute_error> outcome) -> void {
    INFO(outcome.error_or(Compute_error{}).detail);
    REQUIRE(outcome.has_value());
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Compute harness returns every GPU-written element and preserves an extra output canary", "[gpu]") {
    @autoreleasepool {
        const auto partial_simd = std::views::iota(1, 36) | std::ranges::to<std::vector>();
        auto partial_expected = std::views::iota(4, 39) | std::ranges::to<std::vector>();
        partial_expected.push_back(-99);
        auto [grid, group, source, expected] = GENERATE_COPY(table<MTLSize, std::optional<MTLSize>, std::vector<std::int32_t>, std::vector<std::int32_t>>({
            {MTLSizeMake(35, 1, 1), std::nullopt, partial_simd, partial_expected},
            {MTLSizeMake(5, 3, 1), MTLSizeMake(4, 2, 1), {-3, 8, 1, 0, 5}, {0, 11, 4, 3, 8, 0, 22, 8, 6, 16, 0, 33, 12, 9, 24, -99}},
        }));
        CAPTURE(grid.width, grid.height);
        const auto harness = require_ok(Compute_harness::open(RASM_TEST_METALLIB));
        const std::array<std::int32_t, 1> bias{3};
        const std::vector<std::int32_t> initialized(expected.size(), -99);
        const auto input = require_ok(harness.buffer(std::as_bytes(std::span{source})));
        const auto constant = require_ok(harness.buffer(std::as_bytes(std::span{bias})));
        const auto output = require_ok(harness.buffer(std::as_bytes(std::span{initialized})));
        const std::array bindings{
            Buffer_binding{.index = 2, .buffer = input},
            Buffer_binding{.index = 5, .buffer = constant},
            Buffer_binding{.index = 7, .buffer = output},
        };
        require_done(harness.dispatch("compute_probe", grid, bindings, group));
        REQUIRE_THAT(require_ok(harness.read<std::int32_t>(output)), Catch::Matchers::RangeEquals(expected));
    }
}

TEST_CASE("Compute harness creates, binds, and reads back shared 2D textures", "[gpu]") {
    @autoreleasepool {
        using Pixel = std::array<float, 4>;
        const auto harness = require_ok(Compute_harness::open(RASM_TEST_METALLIB));
        const MTLSize extent = MTLSizeMake(3, 2, 1);
        const std::array<Pixel, 6> source{
            {
                {1.0F, 0.5F, 0.25F, 0.0F},
                {0.0F, 2.0F, -1.0F, 0.25F},
                {0.5F, 0.5F, 0.5F, 0.5F},
                {-2.0F, 1.0F, 0.0F, 0.75F},
                {3.0F, -0.5F, 4.0F, 0.125F},
                {0.25F, 0.75F, 1.25F, 0.5F},
            },
        };
        const std::array<float, 1> scale{2.0F};
        const auto input = require_ok(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{source})));
        const auto output = require_ok(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite));
        const auto uniform = require_ok(harness.buffer(std::as_bytes(std::span{scale})));
        const std::array buffers{Buffer_binding{.index = 0, .buffer = uniform}};
        const std::array textures{Texture_binding{.index = 0, .texture = output}, Texture_binding{.index = 1, .texture = input}};
        require_done(harness.dispatch("texture_probe", extent, buffers, std::nullopt, textures));
        const auto expected = source | std::views::transform([](Pixel pixel) { return Pixel{pixel[0] * 2.0F, pixel[1] * 2.0F, pixel[2] * 2.0F, pixel[3] + 0.25F}; }) | std::ranges::to<std::vector>();
        REQUIRE_THAT(require_ok(harness.read_texture<Pixel>(output)), Catch::Matchers::RangeEquals(expected));
    }
}

TEST_CASE("Compute harness classifies invalid function, grid, and binding requests", "[gpu]") {
    @autoreleasepool {
        const auto harness = require_ok(Compute_harness::open(RASM_TEST_METALLIB));
        const auto missing = harness.dispatch("no_such_function", MTLSizeMake(1, 1, 1), {});
        REQUIRE_FALSE(missing.has_value());
        CHECK(missing.error().kind == Compute_failure::function);
        CHECK(missing.error().detail.find("no_such_function") != std::string::npos);

        const auto empty_grid = harness.dispatch("compute_probe", MTLSizeMake(0, 1, 1), {});
        REQUIRE_FALSE(empty_grid.has_value());
        CHECK(empty_grid.error().kind == Compute_failure::grid);

        const std::array<std::int32_t, 1> word{7};
        const auto buf = require_ok(harness.buffer(std::as_bytes(std::span{word})));
        const std::array bad_offset{Buffer_binding{.index = 0, .buffer = buf, .offset = sizeof(word)}};
        const auto rejected = harness.dispatch("compute_probe", MTLSizeMake(1, 1, 1), bad_offset);
        REQUIRE_FALSE(rejected.has_value());
        CHECK(rejected.error().kind == Compute_failure::binding);
    }
}

}
