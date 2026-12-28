#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/reconstruction/frames.h"
#include "metal/compute_harness.hpp"

namespace {

using test::metal::checked;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr float grey = 0.5F;
constexpr std::array<float, 4> even{grey, grey, grey, 1.0F};

struct Shown {
    MTLPixelFormat format;
    std::uint32_t side;
    bool cut;
};

struct Stage {
    test::metal::Compute_harness gpu = checked(test::metal::Compute_harness::open({}));
    id<MTLCommandQueue> classic = [gpu.device() newCommandQueue];
    id<MTL4CommandQueue> modern = [gpu.device() newMTL4CommandQueue];
    id<MTL4CommandAllocator> allocator = [gpu.device() newCommandAllocator];
    id<MTLResidencySet> resident = [gpu.device() newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
    std::unique_ptr<reconstruction_scaler, std::constant_wrapper<reconstruction_scaler_destroy>> scaler{};

    Stage() { REQUIRE(reconstruction_scaler_create(gpu.device(), std::out_ptr(scaler), nullptr) == scheduling_status_done); }

    auto plane(NSUInteger side, MTLPixelFormat format, std::optional<std::array<float, 4>> value = {}, MTLTextureUsage usage = MTLTextureUsageShaderRead) const -> id<MTLTexture> {
        const auto channels = format == MTLPixelFormatRGBA32Float ? 4UZ : format == MTLPixelFormatRG32Float ? 2UZ : 1UZ;
        const auto texels = std::views::indices(value ? side * side * channels : 0UZ) | std::views::transform([&](std::size_t at) { return (*value)[at % channels]; }) | std::ranges::to<std::vector>();
        const auto made = checked(gpu.texture(MTLSizeMake(side, side, 1U), format, usage, std::as_bytes(std::span{texels})));
        [resident addAllocation:made];
        [resident commit];
        return made;
    }

    auto encoded(const reconstruction_frame& frame, id<NSObject> commands) const -> std::pair<scheduling_status, id> {
        void* held = nullptr;
        const auto status = reconstruction_scaler_encode(scaler.get(), &frame, commands, &held, nullptr);
        const id resources = (__bridge_transfer id)held;
        CHECK((status == scheduling_status_done) == (resources != nil));
        return {status, resources};
    }

    auto run(const reconstruction_frame& frame, reconstruction_commands kind) const -> scheduling_status {
        const auto older = [&] {
            const id<MTLCommandBuffer> commands = [classic commandBuffer];
            const auto [status, resources] = encoded(frame, commands);
            [commands commit];
            [commands waitUntilCompleted];
            REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
            return status;
        };
        const auto newer = [&] {
            const id<MTL4CommandBuffer> commands = [gpu.device() newCommandBuffer];
            const id<MTLSharedEvent> ended = [gpu.device() newSharedEvent];
            [commands beginCommandBufferWithAllocator:allocator];
            [commands useResidencySet:resident];
            const auto [status, resources] = encoded(frame, commands);
            [commands endCommandBuffer];
            [modern commit:&commands count:1U];
            [modern signalEvent:ended value:1U];
            REQUIRE([ended waitUntilSignaledValue:1U timeoutMS:60'000U]);
            [allocator reset];
            return status;
        };
        return kind == reconstruction_commands_metal4 ? newer() : older();
    }

    auto stays_grey(id<MTLTexture> image) const -> bool {
        const auto grey_throughout = [](const auto& texels) static {
            return std::ranges::all_of(texels, [](const auto& texel) static { return std::abs(static_cast<float>(texel[0]) - grey) < 0.05F; });
        };
        return image.pixelFormat == MTLPixelFormatRGBA16Float ? grey_throughout(checked(gpu.read_texture<std::array<_Float16, 4>>(image)))
                                                              : grey_throughout(checked(gpu.read_texture<std::array<float, 4>>(image)));
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A view rendered at a third of its size is cleaned, enlarged and interpolated across a cut, a new format and a new size in one frame", "[gpu][reconstruction]") {
    @autoreleasepool {
        const auto kind = GENERATE(reconstruction_commands_metal3, reconstruction_commands_metal4);
        const bool direct = GENERATE(true, false);
        CAPTURE(std::to_underlying(kind), direct);
        const Stage stage{};
        const auto support = reconstruction_support_read(stage.gpu.device());
        const auto serves = [&](const reconstruction_effect_support& effect) { return (kind == reconstruction_commands_metal4 ? effect.metal4 : effect.metal3) != 0U; };
        const auto check = [&](const reconstruction_frame& frame, bool served, bool readable) {
            CHECK(stage.run(frame, kind) == (served ? scheduling_status_done : scheduling_status_unsupported));
            CHECK((!readable || stage.stays_grey(frame.output)));
        };
        std::ranges::for_each(
            std::array{
                Shown{.format = MTLPixelFormatRGBA16Float, .side = 96U, .cut = false},
                Shown{.format = MTLPixelFormatRGBA16Float, .side = 96U, .cut = false},
                Shown{.format = MTLPixelFormatRGBA32Float, .side = 128U, .cut = true},
                Shown{.format = MTLPixelFormatRGBA32Float, .side = 128U, .cut = false}
            },
            [&](const Shown& shown) {
                const auto rendered = reconstruction_render_size(stage.gpu.device(), {.width = shown.side, .height = shown.side}, 3.0F);
                const auto plane = [&](MTLPixelFormat format, std::array<float, 4> value) {
                    return stage.plane(rendered.width, format, value, direct ? MTLTextureUsageShaderRead : MTLTextureUsageRenderTarget);
                };
                const auto albedo = plane(MTLPixelFormatRGBA32Float, even);
                const reconstruction_guides guides{
                    .diffuse_albedo = albedo, .specular_albedo = albedo, .normal = plane(MTLPixelFormatRGBA32Float, {0, 0, 1, 0}), .roughness = plane(MTLPixelFormatR32Float, {1, 0, 0, 0})
                };
                const reconstruction_interval interval{.seconds = 1.0F / 60.0F};
                const reconstruction_frame enlarged{
                    .color = plane(MTLPixelFormatRGBA32Float, even),
                    .output = stage.plane(shown.side, shown.format),
                    .motion = plane(MTLPixelFormatRG32Float, {0, 0, 0, 0}),
                    .depth = plane(MTLPixelFormatR32Float, even),
                    .guides = &guides,
                    .world_to_view = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
                    .view_to_clip = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 0, 0.1F}, {0, 0, -1, 0}}},
                    .depth_reversed = 1U,
                    .reset = shown.cut ? 1U : 0U
                };
                auto between = enlarged;
                between.color = enlarged.output;
                between.output = stage.plane(shown.side, shown.format);
                between.interval = &interval;
                const bool cleans = serves(support.denoised_enlargement);
                const bool interpolates = serves(support.interpolation);
                check(enlarged, cleans, cleans);
                check(between, interpolates, cleans && interpolates);
            });
    }
}

TEST_CASE("A refused frame names the field at fault", "[gpu][reconstruction]") {
    @autoreleasepool {
        constexpr NSUInteger side = 64U;
        const auto [depth_side, output_side, field, status] = GENERATE(table<std::optional<NSUInteger>, NSUInteger, const char*, scheduling_status>(
            {{std::nullopt, 128U, "depth", scheduling_status_missing}, {128U, 128U, "depth", scheduling_status_invalid}, {side, 16U * side, "output", scheduling_status_invalid}}));
        const Stage stage{};
        const reconstruction_frame frame{
            .color = stage.plane(side, MTLPixelFormatRGBA32Float, even),
            .output = stage.plane(output_side, MTLPixelFormatRGBA32Float),
            .motion = stage.plane(side, MTLPixelFormatRG32Float, even),
            .depth = depth_side ? stage.plane(*depth_side, MTLPixelFormatR32Float, even) : nil
        };
        void* refused = nullptr;
        CHECK(reconstruction_scaler_encode(stage.scaler.get(), &frame, [stage.classic commandBuffer], nullptr, &refused) == status);
        NSError* const error = (__bridge_transfer NSError*)refused;
        CHECK([error.userInfo[@SCHEDULING_ERROR_CONTROL_KEY] isEqual:@(field)]);
    }
}

TEST_CASE("The size to render at stays within the enlargement asked for, on sides it does not divide too", "[gpu][reconstruction]") {
    const auto gpu = checked(test::metal::Compute_harness::open({}));
    constexpr reconstruction_size output{.width = 1'919U, .height = 1'081U};
    const auto rendered = reconstruction_render_size(gpu.device(), output, 3.0F);
    CAPTURE(rendered.width, rendered.height);
    CHECK((3U * rendered.width >= output.width && 3U * rendered.height >= output.height));
    CHECK((2U * rendered.width <= output.width && 2U * rendered.height <= output.height));
}

TEST_CASE("The jitter of a view centers on its pixel and repeats after eight samples for each output pixel", "[reconstruction]") {
    const auto growth = GENERATE(1U, 3U);
    CAPTURE(growth);
    const auto phases = 8U * growth * growth;
    const auto offset = [&](std::uint32_t frame) { return reconstruction_jitter(frame, {.width = 100U, .height = 100U}, {.width = 100U * growth, .height = 100U * growth}); };
    const auto drawn = std::views::indices(phases) | std::views::transform(offset) | std::ranges::to<std::vector>();
    const auto mean = [&](auto side) { return std::ranges::fold_left(drawn | std::views::transform(side), 0.0F, std::plus{}) / static_cast<float>(phases); };
    CHECK(std::ranges::all_of(drawn, [](packed_float2 at) static { return std::abs(at.x) < 0.5F && std::abs(at.y) < 0.5F; }));
    CHECK_THAT(mean([](packed_float2 at) static { return at.x; }), Catch::Matchers::WithinAbs(0.0, 0.0625));
    CHECK_THAT(mean([](packed_float2 at) static { return at.y; }), Catch::Matchers::WithinAbs(0.0, 0.0625));
    CHECK(offset(phases).x == offset(0U).x);
    CHECK((offset(8U).x == offset(0U).x) == (growth == 1U));
}
