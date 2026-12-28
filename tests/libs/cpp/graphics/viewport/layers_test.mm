#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include "meshes/solids.hpp"
#include "metal/compute.hpp"
#include "metal/compute_harness.hpp"
#include "scene.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/shading/primitives.h"
#include "graphics/viewport/model.h"
}

namespace viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::metal::checked;

constexpr std::uint32_t side = 4U;
constexpr float farthest = 10;
constexpr float endless = std::numeric_limits<float>::infinity();
constexpr std::array<float, 3> picture{0.5F, 0.25F, 0.125F};
constexpr std::array<float, 3> red{1, 0, 0};
constexpr std::array<float, 3> blue{0, 0, 1};
constexpr std::array<float, 3> green{0.5F, 1, 0.25F};

struct Sheet {
    float depth;
    std::array<float, 3> color;
    float opacity;
    bool away{};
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

constexpr auto plain(auto change) -> viewport_layers {
    viewport_layers layers{.tint = {.x = 1, .y = 1, .z = 1, .w = 1}, .facing = 1, .rim = 1, .others = 1, .fade = endless, .stain = endless, .ordered = viewport_most_layers, .rest = 1};
    change(layers);
    return layers;
}

auto drawn(const Subject& subject) -> std::vector<std::array<float, 4>> {
    const Scene scene{.side = side};
    const auto& stage = scene.stage;
    const auto gpu = checked(test::metal::Compute_harness::open());
    const auto square = test::meshes::sheet(1U, 1U, [](float across, float up) static { return packed_float3{.x = (2 * across) - 1, .y = (2 * up) - 1, .z = 0}; });
    const auto placed = scene.bodies(subject.sheets | std::views::transform([&](const Sheet& sheet) {
        return Body{.solid = sheet.away ? turned(square) : square, .origin = {.x = 0, .y = 0, .z = -sheet.depth}};
    }) | std::ranges::to<std::vector>());
    const auto color = [](const Sheet& sheet) static { return std::array{sheet.color[0], sheet.color[1], sheet.color[2], sheet.opacity}; };
    const auto colors = std::views::concat(std::views::single(std::array{1.0F, 1.0F, 1.0F, 1.0F}), subject.sheets | std::views::transform(color)) | std::ranges::to<std::vector>();
    viewport_section section{.camera = scene.camera()};
    section.camera.depth = {.scale = farthest, .empty = 1};
    auto layers = subject.layers;
    layers.colors = static_cast<std::uint32_t>(colors.size());
    const std::vector<test::metal::Buffer_binding> read{
        {.index = 0, .buffer = stage.buffer(std::array{section})},
        {.index = 1, .buffer = stage.buffer(placed.rows)},
        {.index = 2, .buffer = stage.buffer(std::array{layers})},
        {.index = 3, .buffer = stage.buffer(colors)}
    };
    const auto target = [&](MTLPixelFormat format) { return checked(gpu.texture(MTLSizeMake(side, side, 1U), format, MTLTextureUsageRenderTarget)); };
    const auto writing = [](bool finishes) static {
        return std::views::indices(6U)
               | std::views::transform([=](unsigned at) { return test::metal::Color_target{.write_mask = (at == 0U) == finishes ? MTLColorWriteMaskAll : MTLColorWriteMaskNone}; })
               | std::ranges::to<std::vector>();
    };
    const auto finished = target(MTLPixelFormatRGBA32Float);
    const std::array<test::metal::Step, 1> steps{test::metal::Render_pass{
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
                .vertex_buffers = {read[0], read[1]},
                .fragment_buffers = read,
                .fragment_textures =
                    {{.index = 0, .texture = subject.scene ? stage.plane([&](std::uint32_t, std::uint32_t) { return std::array{*subject.scene / farthest, 0.0F, 0.0F, 0.0F}; }) : nil}},
                .targets = writing(false),
                .vertex_count = 6U,
                .instance_count = placed.rows.size(),
                .indirect_resources = std::vector<id<MTLAllocation>>(std::from_range, placed.reached),
                .constants = {{.index = viewport_section_constant_notched, .value = false}}},
            {.vertex_entry = "viewport_fullscreen_vertex", .fragment_entry = "viewport_layers_resolve", .fragment_buffers = {read[2]}, .targets = writing(true)}
        }
    }};
    return checked(gpu.run(steps).and_then([&](const auto&) { return gpu.read_texture<std::array<float, 4>>(finished); }));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Surfaces laid over a picture show in the order they stand, by their opacity and what hides them", "[gpu][viewport]") {
    const auto subject = GENERATE(values<Subject>({
        {.name = "two drawn from the back",
            .sheets = {{.depth = 3, .color = blue, .opacity = 0.5F}, {.depth = 2, .color = red, .opacity = 0.5F}},
            .layers = plain([](viewport_layers&) static {}),
            .expected = over(over(picture, blue, 0.5F), red, 0.5F)},
        {.name = "two behind the one kept in order",
            .sheets = {{.depth = 3, .color = blue, .opacity = 0.5F}, {.depth = 2, .color = red, .opacity = 0.5F}, {.depth = 4, .color = red, .opacity = 0.5F}},
            .layers = plain([](viewport_layers& layers) static { layers.ordered = 1; }),
            .expected = over(over(picture, {0.5F, 0, 0.5F}, 0.75F), red, 0.5F)},
        {.name = "a solid that stains what lies behind it",
            .sheets = {{.depth = 2, .color = green, .opacity = 0.1F}, {.depth = 4, .color = green, .opacity = 0.1F, .away = true}},
            .layers = plain([](viewport_layers& layers) static { layers.stain = 2; }),
            .expected = over(times(over(picture, green, 0.1F), green), green, 0.1F)},
        {.name = "one that fades behind the scene",
            .sheets = {{.depth = 5, .color = red, .opacity = 0.8F}},
            .layers = plain([](viewport_layers& layers) static {
                layers.hidden = 0.5F;
                layers.fade = 4;
            }),
            .scene = 3,
            .expected = over(picture, red, 0.2F)},
        {.name = "one in focus that faces the eye",
            .sheets = {{.depth = 2, .color = red, .opacity = 0.8F}, {.depth = 3, .color = blue, .opacity = 0.8F}},
            .layers = plain([](viewport_layers& layers) static {
                layers.facing = 0.25F;
                layers.rim = 2;
                layers.focus = 2;
                layers.focused = 1;
                layers.others = 0;
            }),
            .expected = over(picture, blue, 0.2F)},
    }));
    CAPTURE(subject.name);
    const auto expected = std::array{subject.expected[0], subject.expected[1], subject.expected[2], 1.0F};
    CHECK_THAT(drawn(subject).front(), Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-3}));
}

}
