#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <string>
#include <vector>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/viewport/bodies.h"
#include "graphics/viewport/layers.h"
#include "graphics/viewport/sections.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 4U;
constexpr float farthest = 10;
constexpr float endless = std::numeric_limits<float>::infinity();
constexpr std::array<float, 3> picture{0.5F, 0.25F, 0.125F};
constexpr std::array<float, 3> red{1, 0, 0};
constexpr std::array<float, 3> blue{0, 0, 1};
constexpr std::array<float, 3> green{0.5F, 1, 0.25F};
constexpr viewport_layers plain{
    .tint = {.x = 1, .y = 1, .z = 1, .w = 1},
    .facing = 1,
    .rim = 1,
    .focus = 0,
    .focused = 0,
    .others = 1,
    .hidden = 0,
    .fade = endless,
    .bias = 0,
    .stain = endless,
    .ordered = viewport_most_layers,
    .falloff = 0,
    .rest = 1,
    .colors = 0
};

struct Sheet {
    float depth;
    std::array<float, 3> color;
    float opacity;
    bool turned{};
    float aside{};
    std::optional<std::array<float, 3>> painted{};
};

struct Subject {
    std::string name;
    std::vector<Sheet> sheets;
    viewport_layers layers;
    std::optional<float> scene{};
    std::array<float, 3> expected;
};

constexpr auto over(std::array<float, 3> behind, std::array<float, 3> color, float opacity) -> std::array<float, 3> {
    const auto channel = [&](std::size_t at) { return (color[at] * opacity) + (behind[at] * (1 - opacity)); };
    return {channel(0), channel(1), channel(2)};
}

constexpr auto times(std::array<float, 3> left, std::array<float, 3> right) -> std::array<float, 3> { return {left[0] * right[0], left[1] * right[1], left[2] * right[2]}; }

constexpr auto with(viewport_layers layers, auto change) -> viewport_layers {
    change(layers);
    return layers;
}

auto drawn(const Image& image, const Subject& subject) -> std::vector<std::array<float, 4>> {
    const auto positions = checked(image.gpu.upload(std::to_array<packed_float3>({{.x = -1, .y = -1, .z = 0}, {.x = 1, .y = -1, .z = 0}, {.x = -1, .y = 1, .z = 0}, {.x = 1, .y = 1, .z = 0}})));
    const auto triangles = checked(image.gpu.upload(std::to_array<std::uint32_t>({0, 1, 3, 0, 3, 2})));
    const auto paint = [&](const Sheet& sheet) {
        const auto [red, green, blue] = sheet.painted.value_or(std::array{1.0F, 1.0F, 1.0F});
        return checked(image.gpu.upload(std::vector(6UZ, packed_float4{.x = red, .y = green, .z = blue, .w = 1})));
    };
    const auto painted = subject.sheets | std::views::transform(paint) | std::ranges::to<std::vector>();
    std::vector<id<MTLAllocation>> reached{positions, triangles};
    reached.append_range(painted);
    const auto body = [&](std::uint32_t at) {
        const auto& sheet = subject.sheets[at];
        const float way = sheet.turned ? -1.0F : 1.0F;
        return viewport_body{
            .positions = positions.gpuAddress,
            .triangles = triangles.gpuAddress,
            .normals = 0,
            .slots = 0,
            .materials = 0,
            .parts = 0,
            .colors = sheet.painted ? painted[at].gpuAddress : 0U,
            .x = {.x = way, .y = 0, .z = 0},
            .y = {.x = 0, .y = 1, .z = 0},
            .z = {.x = 0, .y = 0, .z = way},
            .origin = {.x = sheet.aside, .y = 0, .z = -sheet.depth},
            .object = at + 1U,
            .material = at,
            .cut_material = at,
            .precedence = 0,
            .fill = viewport_fill_none,
            .count = 0
        };
    };
    const auto color = [](const Sheet& sheet) static { return std::array{sheet.color[0], sheet.color[1], sheet.color[2], sheet.opacity}; };
    const auto count = static_cast<std::uint32_t>(subject.sheets.size());
    const auto section = image.uniform(viewport_section{
        .camera = {.camera = Surface{.image = image}.camera(), .depth = {.scale = farthest, .offset = 0, .empty = 1, .reciprocal = 0}, .jitter = {}}, .planes = {}, .count = 0, .tolerance = 0
    });
    const auto bodies = checked(image.gpu.upload(std::views::indices(count) | std::views::transform(body) | std::ranges::to<std::vector>()));
    const auto layers = image.uniform(with(subject.layers, [&](viewport_layers& held) { held.colors = count; }));
    const auto colors = checked(image.gpu.upload(subject.sheets | std::views::transform(color) | std::ranges::to<std::vector>()));
    const auto target = [&](MTLPixelFormat format) { return checked(image.gpu.texture(image.extent, format, MTLTextureUsageRenderTarget)); };
    const auto finished = target(MTLPixelFormatRGBA32Float);
    const auto writing = [](bool finishes) static {
        return std::views::indices(6U)
               | std::views::transform([=](unsigned at) { return test::metal::Color_target{.write_mask = (at == 0U) == finishes ? MTLColorWriteMaskAll : MTLColorWriteMaskNone}; })
               | std::ranges::to<std::vector>();
    };
    const std::vector<test::metal::Buffer_binding> read{{.index = 0, .buffer = section}, {.index = 1, .buffer = bodies}, {.index = 2, .buffer = layers}, {.index = 3, .buffer = colors}};
    const std::array<Step, 1> steps{test::metal::Render_pass{
        .label = "layers",
        .colors =
            {{.texture = finished, .clear = MTLClearColorMake(picture[0], picture[1], picture[2], 1)},
                {.texture = target(MTLPixelFormatRGBA32Uint)},
                {.texture = target(MTLPixelFormatRGBA32Uint)},
                {.texture = target(MTLPixelFormatRGBA32Float)},
                {.texture = target(MTLPixelFormatRGBA32Float)},
                {.texture = target(MTLPixelFormatR32Float)}},
        .draws = {
            {.vertex_entry = "viewport_surface_vertex",
                .fragment_entry = "viewport_layers_gather",
                .vertex_buffers = {{.index = 0, .buffer = section}, {.index = 1, .buffer = bodies}},
                .fragment_buffers = read,
                .fragment_textures = {{.index = 0, .texture = subject.scene ? image.solid({*subject.scene / farthest, 0, 0, 0}, side, side) : nil}},
                .targets = writing(false),
                .vertex_count = 6U,
                .instance_count = count,
                .indirect_resources = reached,
                .constants = {{.index = viewport_section_constant_notched, .value = false}}},
            {.vertex_entry = "viewport_fullscreen_vertex", .fragment_entry = "viewport_layers_resolve", .fragment_buffers = {{.index = 2, .buffer = layers}}, .targets = writing(true)}
        }
    }};
    return image.read(finished, steps);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Surfaces laid over a picture show in the order they stand, by their opacity and what hides them", "[gpu][viewport]") {
    const auto subject = GENERATE(values<Subject>({
        {.name = "one beside the view", .sheets = {{.depth = 2, .color = red, .opacity = 0.5F, .aside = 5}}, .layers = plain, .expected = picture},
        {.name = "two in order", .sheets = {{.depth = 2, .color = red, .opacity = 0.5F}, {.depth = 3, .color = blue, .opacity = 0.5F}}, .layers = plain, .expected = over(over(picture, blue, 0.5F), red, 0.5F)},
        {.name = "two drawn from the back",
            .sheets = {{.depth = 3, .color = blue, .opacity = 0.5F}, {.depth = 2, .color = red, .opacity = 0.5F}},
            .layers = plain,
            .expected = over(over(picture, blue, 0.5F), red, 0.5F)},
        {.name = "two behind the one kept in order",
            .sheets = {{.depth = 3, .color = blue, .opacity = 0.5F}, {.depth = 2, .color = red, .opacity = 0.5F}, {.depth = 4, .color = red, .opacity = 0.5F}},
            .layers = with(plain, [](viewport_layers& layers) static { layers.ordered = 1; }),
            .expected = over(over(picture, {0.5F, 0, 0.5F}, 0.75F), red, 0.5F)},
        {.name = "two mixed by density",
            .sheets = {{.depth = 3, .color = blue, .opacity = 0.5F}, {.depth = 2, .color = red, .opacity = 0.5F}},
            .layers = with(plain, [](viewport_layers& layers) static { layers.ordered = 0; }),
            .expected = over(picture, {0.5F, 0, 0.5F}, 0.75F)},
        {.name = "a solid that stains what lies behind it",
            .sheets = {{.depth = 2, .color = green, .opacity = 0.1F}, {.depth = 4, .color = green, .opacity = 0.1F, .turned = true}},
            .layers = with(plain, [](viewport_layers& layers) static { layers.stain = 2; }),
            .expected = over(times(over(picture, green, 0.1F), green), green, 0.1F)},
        {.name = "one painted at its corners",
            .sheets = {{.depth = 2, .color = green, .opacity = 0.5F, .painted = std::array{0.5F, 0.25F, 1.0F}}},
            .layers = plain,
            .expected = over(picture, times(green, {0.5F, 0.25F, 1.0F}), 0.5F)},
        {.name = "one that fades behind the scene",
            .sheets = {{.depth = 5, .color = red, .opacity = 0.8F}},
            .layers = with(plain,
                [](viewport_layers& layers) static {
                    layers.hidden = 0.5F;
                    layers.fade = 4;
                }),
            .scene = 3,
            .expected = over(picture, red, 0.2F)},
        {.name = "one in focus that faces the eye",
            .sheets = {{.depth = 2, .color = red, .opacity = 0.8F}, {.depth = 3, .color = blue, .opacity = 0.8F}},
            .layers = with(plain,
                [](viewport_layers& layers) static {
                    layers.facing = 0.25F;
                    layers.rim = 2;
                    layers.focus = 2;
                    layers.focused = 1;
                    layers.others = 0;
                }),
            .expected = over(picture, blue, 0.2F)},
    }));
    with_image(side, side, [&](const Image& image) {
        image.each_pixel(drawn(image, subject), [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(subject.name, x, y);
            CHECK_THAT(texel[0], Catch::Matchers::WithinAbs(subject.expected[0], 1e-3));
            CHECK_THAT(texel[1], Catch::Matchers::WithinAbs(subject.expected[1], 1e-3));
            CHECK_THAT(texel[2], Catch::Matchers::WithinAbs(subject.expected[2], 1e-3));
            CHECK_THAT(texel[3], Catch::Matchers::WithinAbs(1, 1e-3));
        });
    });
}

}
