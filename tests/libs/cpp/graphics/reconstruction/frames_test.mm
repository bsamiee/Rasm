#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/reconstruction/frames.h"
#include "graphics/shading/kernel.h"
#include "metal/compute_harness.hpp"

namespace {

using test::metal::checked;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr NSUInteger small = 64U;
constexpr NSUInteger large = 128U;
constexpr float grey = 0.5F;
constexpr metal_packed_float4x4 still{.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}};
constexpr metal_packed_float4x4 lens{.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 0, 0.1F}, {0, 0, -1, 0}}};

enum class Kind : std::uint8_t { still, moving, between };

struct Stage {
    test::metal::Compute_harness gpu = checked(test::metal::Compute_harness::open({}));
    id<MTLCommandQueue> queue = [gpu.device() newCommandQueue];

    auto flat(NSUInteger side, MTLPixelFormat format, std::array<float, 4> value) const -> id<MTLTexture> {
        const auto channels = format == MTLPixelFormatRGBA32Float ? 4UZ : format == MTLPixelFormatRG32Float ? 2UZ : 1UZ;
        const auto texels = std::views::indices(side * side * channels) | std::views::transform([&](std::size_t at) { return value[at % channels]; }) | std::ranges::to<std::vector>();
        return checked(gpu.texture(MTLSizeMake(side, side, 1U), format, MTLTextureUsageShaderRead, std::as_bytes(std::span{texels})));
    }

    auto run(reconstruction_scaler* scaler, const reconstruction_frame& frame) const -> scheduling_status {
        const id<MTLCommandBuffer> commands = [queue commandBuffer];
        void* held = nullptr;
        const auto status = reconstruction_scaler_encode(scaler, &frame, commands, &held, nullptr);
        const id resources = (__bridge_transfer id)held;
        [commands commit];
        [commands waitUntilCompleted];
        CHECK((status == scheduling_status_done) == (resources != nil));
        REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
        return status;
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("One scaler enlarges a still picture and a moving one, and makes the picture between two, into any output", "[gpu][reconstruction]") {
    @autoreleasepool {
        const Stage stage{};
        const auto support = reconstruction_support_read(stage.gpu.device());
        std::unique_ptr<reconstruction_scaler, std::constant_wrapper<reconstruction_scaler_destroy>> scaler;
        REQUIRE(reconstruction_scaler_create(stage.gpu.device(), std::out_ptr(scaler), nullptr) == scheduling_status_done);
        const auto color = stage.flat(small, MTLPixelFormatRGBA32Float, {grey, grey, grey, 1});
        const auto enlarged = stage.flat(large, MTLPixelFormatRGBA32Float, {grey, grey, grey, 1});
        const auto depth = stage.flat(small, MTLPixelFormatR32Float, {grey, 0, 0, 0});
        const auto motion = stage.flat(small, MTLPixelFormatRG32Float, {0, 0, 0, 0});
        std::ranges::for_each(std::array{Kind::still, Kind::moving, Kind::between, Kind::moving}, [&](Kind kind) {
            const auto usable = kind == Kind::still ? support.enlargement.metal3 : kind == Kind::moving ? support.temporal_enlargement.metal3 : support.interpolation.metal3;
            const bool moves = kind != Kind::still;
            const reconstruction_interval interval{.previous = nil, .overlay = nil, .distortion = nil, .seconds = 1.0F / 60.0F, .overlay_composited = 0U};
            const auto output = checked(stage.gpu.texture(MTLSizeMake(large, large, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead));
            const reconstruction_frame frame{
                .color = kind == Kind::between ? enlarged : color,
                .output = output,
                .motion = moves ? motion : nil,
                .depth = moves ? depth : nil,
                .interval = kind == Kind::between ? &interval : nullptr,
                .world_to_view = still,
                .view_to_clip = lens,
                .motion_scale = {1, 1},
                .pre_exposure = 1,
                .color_mode = reconstruction_color_mode_linear,
                .depth_reversed = 1U
            };
            CAPTURE(std::to_underlying(kind), usable);
            CHECK(stage.run(scaler.get(), frame) == (usable != 0U ? scheduling_status_done : scheduling_status_unsupported));
            const auto shown = checked(stage.gpu.read_texture<std::array<float, 4>>(output));
            CHECK((usable == 0U || std::ranges::all_of(shown, [](const auto& texel) static { return std::abs(texel[0] - grey) < 0.02F; })));
        });
    }
}

TEST_CASE("A frame whose guides differ in size is refused before anything is recorded", "[gpu][reconstruction]") {
    @autoreleasepool {
        const Stage stage{};
        std::unique_ptr<reconstruction_scaler, std::constant_wrapper<reconstruction_scaler_destroy>> scaler;
        REQUIRE(reconstruction_scaler_create(stage.gpu.device(), std::out_ptr(scaler), nullptr) == scheduling_status_done);
        const reconstruction_frame frame{
            .color = stage.flat(small, MTLPixelFormatRGBA32Float, {grey, grey, grey, 1}),
            .output = checked(stage.gpu.texture(MTLSizeMake(large, large, 1U), MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead)),
            .motion = stage.flat(small, MTLPixelFormatRG32Float, {0, 0, 0, 0}),
            .depth = stage.flat(large, MTLPixelFormatR32Float, {grey, 0, 0, 0}),
            .motion_scale = {1, 1},
            .pre_exposure = 1
        };
        CHECK(stage.run(scaler.get(), frame) == scheduling_status_invalid);
    }
}

TEST_CASE("The jitter of a frame centers on its pixel and repeats after eight samples for each output pixel", "[reconstruction]") {
    const auto growth = GENERATE(1U, 2U, 3U);
    const metal_grid_origin color{.x = 100, .y = 100};
    const metal_grid_origin output{.x = 100U * growth, .y = 100U * growth};
    const auto phases = 8U * growth * growth;
    const auto drawn = std::views::indices(phases) | std::views::transform([&](std::uint32_t frame) { return reconstruction_jitter(frame, color, output); }) | std::ranges::to<std::vector>();
    const auto mean = std::ranges::fold_left(drawn, 0.0F, [](float sum, packed_float2 offset) static { return sum + offset.x; }) / static_cast<float>(phases);
    CAPTURE(growth);
    CHECK(std::ranges::all_of(drawn, [](packed_float2 offset) static { return std::abs(offset.x) < 0.5F && std::abs(offset.y) < 0.5F; }));
    CHECK_THAT(mean, Catch::Matchers::WithinAbs(0, 0.05));
    CHECK(reconstruction_jitter(phases, color, output).x == drawn.front().x);
}
