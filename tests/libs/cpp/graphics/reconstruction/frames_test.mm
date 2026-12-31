#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

#include "graphics/reconstruction/frames.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/camera.h"
#include "metal/bindings.hxx"
#include "metal/buffer.hxx"
#include "metal/compute.hxx"
#include "metal/compute_harness.hxx"
#include "metal/operation.hxx"

namespace {

using test::metal::checked;
using test::metal::Compute_failure;
using test::metal::default_device;
using test::metal::pixel_format;
using test::metal::present;
using test::metal::supporting;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float grey = 0.5F;
constexpr std::array<float, 4> even{grey, grey, grey, 1.0F};

constexpr shading_camera_view ahead{
    .camera = {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}}, .lens = {.kind = shading_camera_projection_rectilinear, .size = {2.0F, 2.0F}}},
    .depth = {.scale = 10.0F, .reciprocal = 1U}
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto metal4_device() -> id<MTLDevice> {
    const auto device = checked(default_device());
    checked(supporting(device, "MTLGPUFamilyMetal4 command queues", [device supportsFamily:MTLGPUFamilyMetal4]));
    return device;
}

struct Stage {
    id<MTLDevice> device = metal4_device();
    id<MTLCommandQueue> classic = checked(present([device newCommandQueue], Compute_failure::queue, "Cannot create a command queue"));
    test::metal::Submission modern{checked(present([device newMTL4CommandQueue], Compute_failure::queue, "Cannot create a Metal 4 command queue"))};
    std::unique_ptr<reconstruction_scaler, std::constant_wrapper<reconstruction_scaler_destroy>> scaler{};

    Stage() { test::metal::done(reconstruction_scaler_create, device, std::out_ptr(scaler)); }

    auto plane(std::uint32_t side, MTLPixelFormat format, MTLTextureUsage usage = MTLTextureUsageShaderRead) const -> id<MTLTexture> {
        const test::metal::Extent extent{.width = side, .height = side};
        const auto made = checked(present(extent.texture(device, format, MTLStorageModeShared, false, usage), Compute_failure::texture, "Cannot allocate shared texture"));
        modern.keep(made);
        return made;
    }

    template <typename Texel>
    auto solid(std::uint32_t side, Texel value, MTLTextureUsage usage = MTLTextureUsageShaderRead) const -> id<MTLTexture> {
        const auto made = plane(side, pixel_format<Texel>, usage);
        test::metal::write_texels(made, std::vector(made.width * made.height, value));
        return made;
    }

    auto command_buffer() const -> id<MTLCommandBuffer> { return checked(present([classic commandBuffer], Compute_failure::command, "Cannot create a command buffer")); }

    auto run(const reconstruction_frame& frame, reconstruction_commands kind) -> scheduling_status {
        const auto encode = [&](id<NSObject> _Nonnull commands) -> std::expected<id, scheduling_status> {
            void* held = nullptr;
            const auto status = reconstruction_scaler_encode(scaler.get(), &frame, commands, &held, nullptr);
            const id _Nullable resources = (__bridge_transfer id)held;
            CHECK((status == scheduling_status_done) == (resources != nil));
            return status == scheduling_status_done && resources != nil ? std::expected<id, scheduling_status>{resources} : std::unexpected{status};
        };
        const auto older = [&] {
            const auto commands = command_buffer();
            return encode(commands).transform([commands](id) {
                [commands commit];
                [commands waitUntilCompleted];
                REQUIRE(commands.status == MTLCommandBufferStatusCompleted);
            });
        };
        @autoreleasepool {
            return (kind == reconstruction_commands_metal4 ? modern.run(std::chrono::minutes{1}, encode) : older()).error_or(scheduling_status_done);
        }
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A view rendered at a third of its size is cleaned, enlarged and interpolated across a cut, a new format and a new size in one frame", "[gpu][reconstruction]") {
    @autoreleasepool {
        const auto kind = GENERATE(reconstruction_commands_metal3, reconstruction_commands_metal4);
        const bool direct = GENERATE(true, false);
        CAPTURE(std::to_underlying(kind), direct);
        Stage stage{};
        const auto support = reconstruction_support_read(stage.device);
        const auto supported = kind == reconstruction_commands_metal4 ? &reconstruction_effect_support::metal4 : &reconstruction_effect_support::metal3;
        const bool cleans = support.denoised_enlargement.*supported != 0U;
        const bool interpolates = support.interpolation.*supported != 0U;
        const auto usage = direct ? MTLTextureUsageShaderRead : MTLTextureUsageRenderTarget;
        const reconstruction_interval interval{.seconds = 1.0F / 60.0F};
        const auto sequence = [&]<typename Channel>(Channel, std::uint32_t side, bool cut) {
            const auto rendered = reconstruction_render_size(stage.device, {.width = side, .height = side}, 3.0F);
            const auto input = [&](auto value) { return stage.solid(rendered.width, value, usage); };
            const auto stays_grey = [&](id<MTLTexture> image) {
                return image.device == stage.device && image.storageMode == MTLStorageModeShared && image.pixelFormat == pixel_format<std::array<Channel, 4>>
                       && std::ranges::all_of(test::metal::texels<std::array<Channel, 4>>(image), [](const auto& texel) static { return std::abs(static_cast<float>(texel[0]) - grey) < 0.05F; });
            };
            std::ranges::for_each(std::array{cut, false}, [&](bool reset) {
                const auto albedo = input(even);
                const reconstruction_guides guides{.diffuse_albedo = albedo, .specular_albedo = albedo, .normal = input(std::array{0.0F, 0.0F, 1.0F, 0.0F}), .roughness = input(1.0F)};
                const auto motion = input(std::array{0.0F, 0.0F});
                const auto depth = input(grey);
                const auto check = [&](id<MTLTexture> color, id<MTLTexture> output, const reconstruction_interval* _Nullable timing, bool served) {
                    const reconstruction_frame frame{.color = color, .output = output, .motion = motion, .depth = depth, .guides = &guides, .interval = timing, .view = ahead, .reset = reset};
                    CHECK(stage.run(frame, kind) == (served ? scheduling_status_done : scheduling_status_unsupported));
                    CHECK((!cleans || !served || stays_grey(output)));
                };
                const auto enlarged = stage.plane(side, pixel_format<std::array<Channel, 4>>);
                const auto between = stage.plane(side, pixel_format<std::array<Channel, 4>>);
                check(input(even), enlarged, nullptr, cleans);
                check(enlarged, between, &interval, interpolates);
            });
        };
        sequence(_Float16{}, 96U, false);
        sequence(float{}, 128U, true);
    }
}

TEST_CASE("A refused frame names the field at fault", "[gpu][reconstruction]") {
    @autoreleasepool {
        static constexpr std::uint32_t side = 64U;
        const auto [depth_side, output_side, field, status] = GENERATE(table<std::optional<std::uint32_t>, std::uint32_t, const char*, scheduling_status>(
            {{std::nullopt, 128U, "depth", scheduling_status_missing}, {128U, 128U, "depth", scheduling_status_invalid}, {side, 16U * side, "output", scheduling_status_invalid}}));
        CAPTURE(output_side, field);
        const Stage stage{};
        const reconstruction_frame frame{
            .color = stage.solid(side, even),
            .output = stage.plane(output_side, MTLPixelFormatRGBA32Float),
            .motion = stage.solid(side, std::array{grey, grey}),
            .depth = depth_side ? stage.solid(*depth_side, grey) : nil,
            .view = ahead
        };
        const auto [refused, error] = test::metal::answered(reconstruction_scaler_encode, stage.scaler.get(), &frame, static_cast<id<NSObject>>(stage.command_buffer()), nullptr);
        CHECK(refused == status);
        NSString* const control = error.userInfo[@SCHEDULING_ERROR_CONTROL_KEY];
        CHECK(graphics::scheduling::text(control) == field);
    }
}

TEST_CASE("The size to render at stays within the enlargement asked for, on sides it does not divide too", "[gpu][reconstruction]") {
    @autoreleasepool {
        const auto device = metal4_device();
        constexpr reconstruction_size output{.width = 1'919U, .height = 1'081U};
        const auto rendered = reconstruction_render_size(device, output, 3.0F);
        CAPTURE(rendered.width, rendered.height);
        CHECK((3U * rendered.width >= output.width && 3U * rendered.height >= output.height));
        CHECK((2U * rendered.width <= output.width && 2U * rendered.height <= output.height));
    }
}
