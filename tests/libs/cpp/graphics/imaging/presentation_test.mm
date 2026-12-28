#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstddef>
#include <limits>
#include <optional>
#include <ranges>
#include <source_location>
#include <span>
#include <utility>
#include <vector>

#include "metal/image.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/presentation.h"
}

namespace imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto presented(const Image& image, test::metal::Render_draw draw, std::optional<test::metal::Depth_attachment> depth = {}, std::source_location source = std::source_location::current())
    -> std::vector<std::array<float, 4>> {
    const auto target = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget), source);
    return image.read(target, std::array{Step{test::metal::Render_pass{.colors = {{.texture = target}}, .draws = {std::move(draw)}, .depth = depth}}}, source);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The viewport intersects four crop edges with a directed half plane before flipping the image", "[gpu][present]") {
    const auto flipped = GENERATE(0U, 1U);
    constexpr auto side = 8UZ;
    with_image(side, side, [&](const Image& image) {
        const Present_uniforms settings{
            .opacity = 0.5F, .flipped = flipped, .software_linear = 1, .sections = 0, .half_plane = {.start = {0, 0.25F}, .end = {1, 0.75F}}, .clip = {0.125F, 0.125F, 0.875F, 0.625F}, .color = {}
        };
        const auto uniforms = image.uniform(settings);
        const auto input = std::views::indices(side * side) | std::views::transform([](std::size_t pixel) static {
            constexpr auto step = 1.0F / static_cast<float>(side);
            const auto row = pixel / side;
            return std::array{static_cast<float>(pixel % side) * step, static_cast<float>(row) * step, 0.25F, 1.0F};
        }) | std::ranges::to<std::vector>();
        const auto actual = presented(image,
            {.vertex_entry = "present_vertex",
                .fragment_entry = "present_fragment",
                .vertex_buffers = {{.buffer = uniforms}},
                .fragment_buffers = {{.buffer = uniforms}},
                .fragment_textures = {{.texture = image.plane(input, side)}}});
        constexpr std::array first_column{8U, 1U, 1U, 3U, 5U, 8U, 8U, 8U};
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            const auto source_row = flipped == 0 ? y : side - 1 - y;
            const bool visible = x >= first_column[y] && x < 7U;
            const auto expected = input[source_row * side + x] | std::views::transform([visible](float channel) { return visible ? channel * 0.5F : 0.0F; });
            CAPTURE(flipped, x, y);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
        });
    });
}

TEST_CASE("A picture shown smaller keeps the light of a line between two samples", "[gpu][present]") {
    const auto software = GENERATE(0U, 1U);
    CAPTURE(software);
    constexpr auto side = 8UZ;
    constexpr auto scale = 8UZ;
    with_image(side, side, [&](const Image& image) {
        const Present_uniforms settings{.opacity = 1, .flipped = 0, .software_linear = software, .sections = 0, .half_plane = {}, .clip = {0, 0, 1, 1}, .color = {}};
        const auto uniforms = image.uniform(settings);
        const auto source = image.plane(side * scale, side * scale, [](NSUInteger x, NSUInteger) static { return std::array{x % scale == 0 ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto actual = presented(image,
            {.vertex_entry = "present_vertex",
                .fragment_entry = "present_fragment",
                .vertex_buffers = {{.buffer = uniforms}},
                .fragment_buffers = {{.buffer = uniforms}},
                .fragment_textures = {{.texture = source}}});
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            CAPTURE(x, y);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(std::array{1.0F / scale, 0.0F, 0.0F, 1.0F}, test::Tolerance{1e-4}));
        });
    });
}

TEST_CASE("Projected sheets obey source clipping and scene depth while discarding only cells incident to bad corners", "[gpu][present]") {
    static constexpr auto unlimited_jump = std::numeric_limits<float>::infinity();
    const auto [worn, site, corner, sheet, maximum_jump, visible_cells] = GENERATE(table<unsigned, std::size_t, float, float, float, unsigned>(
        {{0, 0, 0, 2, 0.5F, 0b1111U},
            {0, 0, 0, 2.5F, 0.5F, 0b1111U},
            {0, 0, 0, 3, 0.5F, 0b0000U},
            {1, 4, 2.5F, 3, 0.5F, 0b1111U},
            {1, 0, 1.375F, 3, 0.5F, 0b1110U},
            {1, 8, 0, 3, unlimited_jump, 0b0111U},
            {1, 2, -1, 3, unlimited_jump, 0b1101U},
            {1, 6, unlimited_jump, 3, unlimited_jump, 0b1011U},
            {1, 1, std::numeric_limits<float>::quiet_NaN(), 3, unlimited_jump, 0b1100U}}));
    const auto [flipped, software] = GENERATE(table<unsigned, unsigned>({{0, 1}, {1, 0}}));
    const auto clipped = GENERATE(false, true);
    CAPTURE(worn, site, corner, sheet, maximum_jump, flipped, software, clipped);
    constexpr auto width = 16U;
    constexpr auto height = 8U;
    with_image(width, height, [&](const Image& image) {
        const auto device = image.gpu.device();
        const auto depth = [MTLDepthStencilDescriptor new];
        depth.depthCompareFunction = MTLCompareFunctionLessEqual;
        const auto state = checked(test::metal::present([device newDepthStencilStateWithDescriptor:depth], test::metal::Compute_failure::pipeline, "Cannot create scene depth state"));
        const auto scene = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:image.extent.width height:image.extent.height mipmapped:NO];
        scene.storageMode = MTLStorageModePrivate;
        scene.usage = MTLTextureUsageRenderTarget;
        const auto scene_depth = checked(test::metal::present([device newTextureWithDescriptor:scene], test::metal::Compute_failure::texture, "Cannot allocate scene depth"));
        const std::array<std::array<_Float16, 4>, 4> light{{{0, 0, 1, 1}, {1, 0, 1, 1}, {0, 1, 1, 1}, {1, 1, 1, 1}}};
        const auto source = checked(image.gpu.texture(MTLSizeMake(2, 2, 1), MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{light})));
        const auto depths = std::views::indices(9UZ) | std::views::transform([&](std::size_t node) { return node == site ? corner : 2.0F; }) | std::ranges::to<std::vector>();
        const auto surface = checked(image.gpu.texture(MTLSizeMake(3, 3, 1), MTLPixelFormatR32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{depths})));
        const auto columns = worn + 1U;
        const Present_projected_uniforms uniforms{
            .world_to_clip = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, -0.25F, 0}, {0, 0, 0, 1}}},
            .camera =
                {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
                    .lens =
                        {.kind = metal_projection_code_orthographic,
                            .upright = 0,
                            .width = width,
                            .height = height,
                            .across = metal_wrap_mode_code_black,
                            .down = metal_wrap_mode_code_black,
                            .center = {},
                            .size = {2, 2},
                            .has_distortion = 0,
                            .distortion = {},
                            .sweep = 0,
                            .focal_ratio = 0,
                            .panini = {},
                            .alpha = 0}},
            .sheet_depth = sheet,
            .silhouette_threshold = maximum_jump,
            .columns = columns,
            .rows = columns,
            .worn = worn,
            .presentation = {
                .opacity = 0.5F,
                .flipped = flipped,
                .software_linear = software,
                .sections = 0,
                .half_plane = clipped ? Present_half_plane{.start = {0, 0.25F}, .end = {1, 0.875F}} : Present_half_plane{},
                .clip = clipped ? packed_float4{0.125F, 0.125F, 0.875F, 0.625F} : packed_float4{0, 0, 1, 1},
                .color = {}
            }
        };
        const auto parameters = image.uniform(uniforms);
        const auto actual = presented(image,
            {.vertex_entry = "present_projected_vertex",
                .fragment_entry = "present_fragment",
                .vertex_buffers = {{.buffer = parameters}},
                .fragment_buffers = {{.buffer = image.uniform(uniforms.presentation)}},
                .fragment_textures = {{.texture = source}},
                .vertex_count = 6UZ * uniforms.columns * uniforms.rows,
                .vertex_textures = {{.texture = surface}},
                .depth_stencil_state = state},
            test::metal::Depth_attachment{.texture = scene_depth, .clear = 0.625, .store = MTLStoreActionDontCare});
        constexpr std::array first_column{16U, 2U, 2U, 5U, 8U, 16U, 16U, 16U};
        constexpr std::array red_steps{0U, 0U, 0U, 0U, 1U, 3U, 5U, 7U, 9U, 11U, 13U, 15U, 16U, 16U, 16U, 16U};
        constexpr std::array green_steps{0U, 0U, 1U, 3U, 5U, 7U, 8U, 8U};
        image.each_pixel(actual, [&](NSUInteger x, NSUInteger y, const auto& pixel) {
            const auto sample_y = flipped != 0 ? height - 1 - y : y;
            const auto cell = x / (width / 2) + 2 * (sample_y / (height / 2));
            const bool visible = (visible_cells & (1U << cell)) != 0 && (!clipped || (x >= first_column[y] && x < 14U));
            const auto expected = visible ? std::array{static_cast<float>(red_steps[x]) / 32, static_cast<float>(green_steps[sample_y]) / 16, 0.5F, 0.5F} : std::array<float, 4>{};
            CAPTURE(x, y);
            CHECK_THAT(pixel, Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-6}));
        });
    });
}

}
