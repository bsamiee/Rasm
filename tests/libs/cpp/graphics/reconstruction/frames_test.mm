#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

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
#include "graphics/scheduling/errors.hxx"
#include "graphics/shading/camera.h"
#include "metal/compute.hxx"
#include "metal/compute_harness.hxx"

namespace {

using test::metal::checked;
using test::metal::Compute_failure;
using test::metal::present;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr float grey = 0.5F;
constexpr std::array<float, 4> even{grey, grey, grey, 1.0F};
constexpr shading_camera_view ahead{
    .camera = {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}}, .lens = {.kind = shading_camera_projection_rectilinear, .size = {2.0F, 2.0F}}},
    .depth = {.scale = 10.0F, .reciprocal = 1U}
};

struct Shown {
    MTLPixelFormat format;
    std::uint32_t side;
    bool cut;
};

struct Encoding {
    scheduling_status status{};
    id resources;
};

struct Stage {
    test::metal::Compute_harness gpu = checked(test::metal::Compute_harness::open({}));
    id<MTLCommandQueue> classic = [gpu.device() newCommandQueue];
    id<MTL4CommandQueue> modern = [gpu.device() newMTL4CommandQueue];
    id<MTL4CommandAllocator> allocator = checked(present([gpu.device() newCommandAllocator], Compute_failure::command, "Cannot create a Metal 4 command allocator"));
    id<MTLResidencySet> resident =
        checked(present([gpu.device() newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil], Compute_failure::command, "Cannot create a Metal residency set"));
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

    auto encoded(const reconstruction_frame& frame, id<NSObject> _Nonnull commands) const -> Encoding {
        void* held = nullptr;
        const auto status = reconstruction_scaler_encode(scaler.get(), &frame, commands, &held, nullptr);
        const id resources = (__bridge_transfer id)held;
        CHECK((status == scheduling_status_done) == (resources != nil));
        return {.status = status, .resources = resources};
    }

    auto run(const reconstruction_frame& frame, reconstruction_commands kind) const -> scheduling_status {
        const auto older = [&] {
            const auto commands = checked(present([classic commandBuffer], Compute_failure::command, "Cannot create a Metal command buffer"));
            const auto encoding = encoded(frame, commands);
            [commands commit];
            [commands waitUntilCompleted];
            REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
            return encoding.status;
        };
        const auto newer = [&] {
            const id<MTL4CommandBuffer> commands = checked(present([gpu.device() newCommandBuffer], Compute_failure::command, "Cannot create a Metal 4 command buffer"));
            const auto ended = checked(present([gpu.device() newSharedEvent], Compute_failure::command, "Cannot create a Metal completion event"));
            [commands beginCommandBufferWithAllocator:allocator];
            [commands useResidencySet:resident];
            const auto encoding = encoded(frame, commands);
            [commands endCommandBuffer];
            [modern commit:&commands count:1U];
            [modern signalEvent:ended value:1U];
            REQUIRE([ended waitUntilSignaledValue:1U timeoutMS:60'000U]);
            [allocator reset];
            return encoding.status;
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
                    .view = ahead,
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
        static constexpr NSUInteger side = 64U;
        const auto [depth_side, output_side, field, status] = GENERATE(table<std::optional<NSUInteger>, NSUInteger, const char*, scheduling_status>(
            {{std::nullopt, 128U, "depth", scheduling_status_missing}, {128U, 128U, "depth", scheduling_status_invalid}, {side, 16U * side, "output", scheduling_status_invalid}}));
        const Stage stage{};
        const reconstruction_frame frame{
            .color = stage.plane(side, MTLPixelFormatRGBA32Float, even),
            .output = stage.plane(output_side, MTLPixelFormatRGBA32Float),
            .motion = stage.plane(side, MTLPixelFormatRG32Float, even),
            .depth = depth_side ? stage.plane(*depth_side, MTLPixelFormatR32Float, even) : nil,
            .view = ahead
        };
        void* refused = nullptr;
        const auto commands = checked(present([stage.classic commandBuffer], Compute_failure::command, "Cannot create a Metal command buffer"));
        CHECK(reconstruction_scaler_encode(stage.scaler.get(), &frame, commands, nullptr, &refused) == status);
        NSError* const error = (__bridge_transfer NSError*)refused;
        NSString* const control = error.userInfo[@SCHEDULING_ERROR_CONTROL_KEY];
        CHECK(graphics::scheduling::text(control) == field);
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
