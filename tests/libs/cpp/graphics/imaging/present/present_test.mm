#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "../image.hpp"
#include "catch2/tolerance.hpp"

extern "C" {
#include "graphics/imaging/present/present.h"
}

namespace imaging {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The viewport intersects four crop edges with a directed half plane before flipping the image", "[gpu][present]") {
    const auto flip = GENERATE(0U, 1U);
    const Image image{.extent = MTLSizeMake(8, 8, 1)};
    const Present_uniforms settings{.opacity = 0.5F, .flipped = flip, .software_linear = 1, .half_plane = {.start = {0, 0.25F}, .end = {1, 0.75F}}, .clip = {0.125F, 0.125F, 0.875F, 0.625F}};
    const auto uniforms = checked(image.gpu.upload(std::array{settings}));
    const auto input = std::views::indices(64) | std::views::transform([](int pixel) {
        const int row = pixel / 8;
        return std::array{static_cast<float>(pixel % 8) / 8, static_cast<float>(row) / 8, 0.25F, 1.0F};
    }) | std::ranges::to<std::vector>();
    const auto output = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget));
    const test::metal::Render_pass pass{
        .colors = {{.texture = output}},
        .draws = {
            {.vertex_entry = "present_vertex",
                .fragment_entry = "present_fragment",
                .vertex_buffers = {{.index = 0, .buffer = uniforms}},
                .fragment_buffers = {{.index = 0, .buffer = uniforms}},
                .fragment_textures = {{.index = 0, .texture = image.plane(input, 8)}}}
        }
    };
    const auto actual = checked(image.gpu.run(std::array{Step{pass}}).and_then([&](const auto&) { return image.gpu.read_texture<std::array<float, 4>>(output); }));
    std::ranges::for_each(std::views::indices(input.size()), [&](std::size_t pixel) {
        const auto x = pixel % 8;
        const auto y = pixel / 8;
        const bool visible = x >= 1 && x < 7 && y >= 1 && y < 5 && 2 * y < x + 4;
        const auto expected = visible ? std::array{static_cast<float>(x) / 16, static_cast<float>(flip != 0 ? 7 - y : y) / 16, 0.125F, 0.5F} : std::array<float, 4>{};
        CAPTURE(flip, x, y);
        CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
    });
}

TEST_CASE("Projected sheets obey source clipping and scene depth while discarding only cells incident to bad corners", "[gpu][present]") {
    @autoreleasepool {
        const auto [worn, site, corner, sheet, rejected] = GENERATE(table<bool, std::size_t, float, float, bool>(
            {{false, 0, 0, 2, false},
                {false, 0, 0, 3, true},
                {true, 4, 2.5F, 3, false},
                {true, 0, 2.625F, 3, true},
                {true, 8, 0, 3, true},
                {true, 2, -1, 3, true},
                {true, 6, std::numeric_limits<float>::infinity(), 3, true},
                {true, 1, std::numeric_limits<float>::quiet_NaN(), 3, true}}));
        const auto [flipped, software] = GENERATE(table<unsigned, unsigned>({{0, 1}, {1, 0}}));
        const auto clipped = GENERATE(false, true);
        CAPTURE(worn, site, corner, sheet, flipped, software, clipped);
        constexpr auto width = 16U;
        constexpr auto height = 8U;
        const Image image{.extent = MTLSizeMake(width, height, 1)};
        const auto device = image.gpu.device();
        const auto depth = [MTLDepthStencilDescriptor new];
        depth.depthCompareFunction = MTLCompareFunctionLessEqual;
        const auto state = [device newDepthStencilStateWithDescriptor:depth];
        REQUIRE(state != nil);
        const auto target = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget));
        const auto scene = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:target.width height:target.height mipmapped:NO];
        scene.storageMode = MTLStorageModePrivate;
        scene.usage = MTLTextureUsageRenderTarget;
        const auto scene_depth = checked(test::metal::present([device newTextureWithDescriptor:scene], test::metal::Compute_failure::texture, "Cannot allocate scene depth"));
        const std::array<std::array<_Float16, 4>, 4> light{{{0, 0, 1, 1}, {1, 0, 1, 1}, {0, 1, 1, 1}, {1, 1, 1, 1}}};
        const auto source = checked(image.gpu.texture(MTLSizeMake(2, 2, 1), MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{light})));
        const auto depths = std::views::indices(9UZ) | std::views::transform([&](std::size_t node) { return node == site ? corner : 2.0F; }) | std::ranges::to<std::vector>();
        const auto surface = checked(image.gpu.texture(MTLSizeMake(3, 3, 1), MTLPixelFormatR32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{depths})));
        const auto camera = [] static {
            metal_camera_parameters value{};
            value.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}};
            value.lens.kind = metal_projection_code_orthographic;
            value.lens.width = width;
            value.lens.height = height;
            value.lens.size = {2, 2};
            return value;
        }();
        const auto columns = worn ? 2U : 1U;
        const Present_projected_uniforms uniforms{
            .world_to_clip = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, -0.25F, 0}, {0, 0, 0, 1}}},
            .camera = camera,
            .sheet_depth = sheet,
            .silhouette_threshold = 0.5F,
            .columns = columns,
            .rows = columns,
            .worn = static_cast<std::uint32_t>(worn),
            .presentation = {
                .opacity = 0.5F,
                .flipped = flipped,
                .software_linear = software,
                .half_plane = clipped ? Present_half_plane{.start = {0, 0.25F}, .end = {1, 0.75F}} : Present_half_plane{},
                .clip = {clipped ? 0.125F : 0.0F, clipped ? 0.125F : 0.0F, clipped ? 0.875F : 1.0F, clipped ? 0.625F : 1.0F}
            }
        };
        const auto parameters = checked(image.gpu.upload(std::array{uniforms}));
        const std::array steps{Step{test::metal::Render_pass{
            .colors = {{.texture = target}},
            .draws = {{.vertex_entry = "present_projected_vertex",
                .fragment_entry = "present_projected_fragment",
                .vertex_buffers = {{.index = 0, .buffer = parameters}},
                .fragment_buffers = {{.index = 0, .buffer = parameters}},
                .fragment_textures = {{.index = 0, .texture = source}},
                .vertex_count = 6UZ * uniforms.columns * uniforms.rows,
                .vertex_textures = {{.index = 0, .texture = surface}},
                .depth_stencil_state = state}},
            .depth = test::metal::Depth_attachment{.texture = scene_depth, .clear = 0.625, .store = MTLStoreActionDontCare}
        }}};
        const auto actual = checked(image.gpu.run(steps).and_then([&](const auto&) { return image.gpu.read_texture<std::array<float, 4>>(target); }));
        REQUIRE(actual.size() == width * height);
        const auto center = [](std::size_t coordinate, std::size_t size) static { return (static_cast<float>(coordinate) + 0.5F) / static_cast<float>(size); };
        const auto ramp = [](float location) static { return std::clamp(location - 0.25F, 0.0F, 0.5F); };
        const auto touches = [](std::size_t cell, std::size_t node) static { return cell == node || cell + 1 == node; };
        std::ranges::for_each(std::views::indices(width * height), [&](std::size_t pixel) {
            const auto x = pixel % width;
            const auto y = pixel / width;
            const auto u = center(x, width);
            const auto v = center(y, height);
            const auto sample_y = flipped != 0 ? height - 1 - y : y;
            const bool hole = rejected && (!worn || (touches(x / (width / 2), site % 3) && touches(sample_y / (height / 2), site / 3)));
            const bool visible = !clipped || (u >= 0.125F && u < 0.875F && v >= 0.125F && v < 0.625F && 2 * v < u + 0.5F);
            const auto expected = visible && !hole ? std::array{ramp(u), ramp(center(sample_y, height)), 0.5F, 0.5F} : std::array<float, 4>{};
            CAPTURE(x, y);
            CHECK_THAT(actual[pixel], Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
        });
    }
}

}
