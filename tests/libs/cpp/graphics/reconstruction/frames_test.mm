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
constexpr metal_packed_float4x4 still{.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}};
constexpr metal_packed_float4x4 lens{.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 0, 0.1F}, {0, 0, -1, 0}}};

struct Shown {
    MTLPixelFormat format;
    std::uint32_t side;
    bool cut;
};

struct Pictures {
    id<MTLTexture> color;
    id<MTLTexture> depth;
    id<MTLTexture> motion;
    id<MTLTexture> albedo;
    id<MTLTexture> normal;
    id<MTLTexture> roughness;
    id<MTLTexture> enlarged;
    id<MTLTexture> between;
};

struct Stage {
    test::metal::Compute_harness gpu = checked(test::metal::Compute_harness::open({}));
    id<MTLCommandQueue> classic = [gpu.device() newCommandQueue];
    id<MTL4CommandQueue> modern = [gpu.device() newMTL4CommandQueue];
    id<MTL4CommandAllocator> allocator = [gpu.device() newCommandAllocator];
    id<MTLResidencySet> resident = [gpu.device() newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
    std::unique_ptr<reconstruction_scaler, std::constant_wrapper<reconstruction_scaler_destroy>> scaler{};

    Stage() { REQUIRE(reconstruction_scaler_create(gpu.device(), std::out_ptr(scaler), nullptr) == scheduling_status_done); }

    auto kept(id<MTLTexture> made) const -> id<MTLTexture> {
        [resident addAllocation:made];
        [resident commit];
        return made;
    }

    auto flat(NSUInteger side, MTLPixelFormat format, MTLTextureUsage usage, std::array<float, 4> value) const -> id<MTLTexture> {
        const auto channels = format == MTLPixelFormatRGBA32Float ? 4UZ : format == MTLPixelFormatRG32Float ? 2UZ : 1UZ;
        const auto texels = std::views::indices(side * side * channels) | std::views::transform([&](std::size_t at) { return value[at % channels]; }) | std::ranges::to<std::vector>();
        return kept(checked(gpu.texture(MTLSizeMake(side, side, 1U), format, usage, std::as_bytes(std::span{texels}))));
    }

    auto blank(NSUInteger side, MTLPixelFormat format) const -> id<MTLTexture> { return kept(checked(gpu.texture(MTLSizeMake(side, side, 1U), format, MTLTextureUsageShaderRead))); }

    auto run(const reconstruction_frame& frame, reconstruction_commands kind) const -> scheduling_status {
        const auto encoded = [&](id<NSObject> commands) {
            void* held = nullptr;
            const auto status = reconstruction_scaler_encode(scaler.get(), &frame, commands, &held, nullptr);
            const id resources = (__bridge_transfer id)held;
            CHECK((status == scheduling_status_done) == (resources != nil));
            return std::pair{status, resources};
        };
        const auto older = [&] {
            const id<MTLCommandBuffer> commands = [classic commandBuffer];
            const auto [status, resources] = encoded(commands);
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
            const auto [status, resources] = encoded(commands);
            [commands endCommandBuffer];
            [modern commit:&commands count:1U];
            [modern signalEvent:ended value:1U];
            REQUIRE([ended waitUntilSignaledValue:1U timeoutMS:60'000U]);
            [allocator reset];
            return status;
        };
        return kind == reconstruction_commands_metal4 ? newer() : older();
    }

    auto levels(id<MTLTexture> image) const -> std::vector<float> {
        const auto first = [](const auto& texel) static { return static_cast<float>(texel[0]); };
        return image.pixelFormat == MTLPixelFormatRGBA16Float ? checked(gpu.read_texture<std::array<_Float16, 4>>(image)) | std::views::transform(first) | std::ranges::to<std::vector>()
                                                              : checked(gpu.read_texture<std::array<float, 4>>(image)) | std::views::transform(first) | std::ranges::to<std::vector>();
    }
};

auto grey_throughout(std::span<const float> levels) -> bool {
    return std::ranges::all_of(levels, [](float level) static { return std::abs(level - grey) < 0.05F; });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A view rendered at a third of its size is cleaned, enlarged and interpolated across a cut, a new format and a new size in one frame", "[gpu][reconstruction]") {
    @autoreleasepool {
        const auto kind = GENERATE(reconstruction_commands_metal3, reconstruction_commands_metal4);
        const bool direct = GENERATE(true, false);
        const Stage stage{};
        const auto support = reconstruction_support_read(stage.gpu.device());
        const auto served = [&](const reconstruction_effect_support& effect) {
            return (kind == reconstruction_commands_metal4 ? effect.metal4 : effect.metal3) != 0U ? scheduling_status_done : scheduling_status_unsupported;
        };
        const auto read = direct ? MTLTextureUsageShaderRead : MTLTextureUsageRenderTarget;
        CAPTURE(std::to_underlying(kind), direct);
        std::ranges::for_each(
            std::array{
                Shown{.format = MTLPixelFormatRGBA16Float, .side = 96U, .cut = false},
                Shown{.format = MTLPixelFormatRGBA16Float, .side = 96U, .cut = false},
                Shown{.format = MTLPixelFormatRGBA32Float, .side = 128U, .cut = true},
                Shown{.format = MTLPixelFormatRGBA32Float, .side = 128U, .cut = false}
            },
            [&](const Shown& shown) {
                const auto rendered = reconstruction_render_size(stage.gpu.device(), {.width = shown.side, .height = shown.side}, 3.0F);
                const auto plane = [&](MTLPixelFormat format, std::array<float, 4> value) { return stage.flat(rendered.width, format, read, value); };
                const Pictures pictures{
                    .color = plane(MTLPixelFormatRGBA32Float, {grey, grey, grey, 1}),
                    .depth = plane(MTLPixelFormatR32Float, {grey, 0, 0, 0}),
                    .motion = plane(MTLPixelFormatRG32Float, {0, 0, 0, 0}),
                    .albedo = plane(MTLPixelFormatRGBA32Float, {grey, grey, grey, 1}),
                    .normal = plane(MTLPixelFormatRGBA32Float, {0, 0, 1, 0}),
                    .roughness = plane(MTLPixelFormatR32Float, {1, 0, 0, 0}),
                    .enlarged = stage.blank(shown.side, shown.format),
                    .between = stage.blank(shown.side, shown.format)
                };
                const reconstruction_guides guides{.diffuse_albedo = pictures.albedo, .specular_albedo = pictures.albedo, .normal = pictures.normal, .roughness = pictures.roughness};
                const reconstruction_interval interval{.seconds = 1.0F / 60.0F};
                const reconstruction_frame enlarged{
                    .color = pictures.color,
                    .output = pictures.enlarged,
                    .motion = pictures.motion,
                    .depth = pictures.depth,
                    .guides = &guides,
                    .world_to_view = still,
                    .view_to_clip = lens,
                    .depth_reversed = 1U,
                    .reset = shown.cut ? 1U : 0U
                };
                auto between = enlarged;
                between.color = pictures.enlarged;
                between.output = pictures.between;
                between.interval = &interval;
                CHECK(stage.run(enlarged, kind) == served(support.denoised_enlargement));
                const bool cleaned = served(support.denoised_enlargement) == scheduling_status_done;
                CHECK((!cleaned || grey_throughout(stage.levels(pictures.enlarged))));
                CHECK(stage.run(between, kind) == served(support.interpolation));
                CHECK((!cleaned || served(support.interpolation) != scheduling_status_done || grey_throughout(stage.levels(pictures.between))));
            });
    }
}

TEST_CASE("A refused frame names the field at fault", "[gpu][reconstruction]") {
    @autoreleasepool {
        constexpr NSUInteger side = 64U;
        const auto [depth_side, output_side, field, status] = GENERATE(table<std::optional<NSUInteger>, NSUInteger, const char*, scheduling_status>({
            {std::nullopt, 128U, "depth", scheduling_status_missing},
            {128U, 128U, "depth", scheduling_status_invalid},
            {side, 16U * side, "output", scheduling_status_invalid},
        }));
        const Stage stage{};
        const auto color = stage.flat(side, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, {grey, grey, grey, 1});
        const auto motion = stage.flat(side, MTLPixelFormatRG32Float, MTLTextureUsageShaderRead, {0, 0, 0, 0});
        const auto depth = depth_side ? stage.flat(*depth_side, MTLPixelFormatR32Float, MTLTextureUsageShaderRead, {grey, 0, 0, 0}) : nil;
        const auto output = stage.blank(output_side, MTLPixelFormatRGBA32Float);
        const reconstruction_frame frame{.color = color, .output = output, .motion = motion, .depth = depth};
        const id<MTLCommandBuffer> commands = [stage.classic commandBuffer];
        void* refused = nullptr;
        CHECK(reconstruction_scaler_encode(stage.scaler.get(), &frame, commands, nullptr, &refused) == status);
        NSError* const error = (__bridge_transfer NSError*)refused;
        CHECK([error.userInfo[@SCHEDULING_ERROR_CONTROL_KEY] isEqual:@(field)]);
    }
}

TEST_CASE("The size to render at stays within the enlargement asked for whatever the output", "[gpu][reconstruction]") {
    const auto gpu = checked(test::metal::Compute_harness::open({}));
    const auto output =
        GENERATE(reconstruction_size{.width = 2'560U, .height = 1'440U}, reconstruction_size{.width = 1'919U, .height = 1'081U}, reconstruction_size{.width = 3'008U, .height = 1'692U});
    const auto rendered = reconstruction_render_size(gpu.device(), output, 3.0F);
    CAPTURE(output.width, output.height, rendered.width, rendered.height);
    CHECK((3U * rendered.width >= output.width && 3U * rendered.height >= output.height));
    CHECK(reconstruction_render_size(gpu.device(), output, 1.0F).width == output.width);
}

TEST_CASE("The jitter of a frame centers on its pixel and repeats after eight samples for each output pixel", "[reconstruction]") {
    const auto growth = GENERATE(1U, 2U, 3U);
    const reconstruction_size color{.width = 100, .height = 100};
    const reconstruction_size output{.width = 100U * growth, .height = 100U * growth};
    const auto phases = 8U * growth * growth;
    const auto drawn = std::views::indices(phases) | std::views::transform([&](std::uint32_t frame) { return reconstruction_jitter(frame, color, output); }) | std::ranges::to<std::vector>();
    const auto mean = std::ranges::fold_left(drawn, 0.0F, [](float sum, packed_float2 offset) static { return sum + offset.x; }) / static_cast<float>(phases);
    CAPTURE(growth);
    CHECK(std::ranges::all_of(drawn, [](packed_float2 offset) static { return std::abs(offset.x) < 0.5F && std::abs(offset.y) < 0.5F; }));
    CHECK_THAT(mean, Catch::Matchers::WithinAbs(0, 0.05));
    CHECK(reconstruction_jitter(phases, color, output).x == drawn.front().x);
}
