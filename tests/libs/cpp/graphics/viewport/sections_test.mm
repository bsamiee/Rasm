#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/viewport/sections.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 8U;
constexpr float pitch = 0.25F;
constexpr std::uint32_t cut_materials = 100U;
constexpr std::array<std::uint32_t, 36> box_triangles{0, 4, 6, 0, 6, 2, 1, 3, 7, 1, 7, 5, 0, 1, 5, 0, 5, 4, 2, 6, 7, 2, 7, 3, 0, 2, 3, 0, 3, 1, 4, 5, 7, 4, 7, 6};
constexpr viewport_plane toward_eye{.origin = {.x = 0, .y = 0, .z = -3}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};
constexpr viewport_plane away_from_eye{.origin = {.x = 0, .y = 0, .z = -3.1F}, .across = {.x = 0, .y = 1, .z = 0}, .up = {.x = 1, .y = 0, .z = 0}};
constexpr viewport_plane rightward{.origin = {}, .across = {.x = 0, .y = 1, .z = 0}, .up = {.x = 0, .y = 0, .z = 1}};

struct Box {
    std::array<float, 3> low;
    std::array<float, 3> high;
    std::uint32_t precedence{};

    auto corner(std::size_t at, float mirror) const -> packed_float3 {
        const auto& across = (mirror < 0) == ((at & 1U) != 0U) ? low : high;
        return {.x = mirror * across[0], .y = ((at >> 1U) & 1U) != 0U ? high[1] : low[1], .z = ((at >> 2U) & 1U) != 0U ? high[2] : low[2]};
    }
};

struct Seen {
    viewport_identity identity;
    float depth;
    float facing;
};

struct Subject {
    std::string name;
    std::vector<Box> boxes;
    std::vector<viewport_plane> planes;
    bool notched{};
    std::function<Seen(float)> expected;
};

constexpr Box block{.low = {-1, -1, -4}, .high = {1, 1, -2}};

constexpr auto cut_of(std::uint32_t object, std::uint32_t plane = 1U) -> Seen { return {.identity = {.object = object, .material = cut_materials + object, .cut = plane}, .depth = 3, .facing = 1}; }

auto section_of(std::span<const viewport_plane> planes) -> viewport_section {
    viewport_section section{
        .camera =
            {.camera =
                    {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
                        .lens =
                            {.kind = metal_projection_code_orthographic,
                                .upright = 1,
                                .width = side,
                                .height = side,
                                .across = metal_wrap_mode_code_clamp,
                                .down = metal_wrap_mode_code_clamp,
                                .center = {},
                                .size = {side * pitch, side * pitch},
                                .has_distortion = 0,
                                .distortion = {},
                                .sweep = 0,
                                .focal_ratio = 0,
                                .panini = {},
                                .alpha = 0}},
                .depth = {.scale = 10, .offset = 0, .empty = 1, .reciprocal = 0},
                .jitter = {}},
        .planes = {},
        .count = static_cast<std::uint32_t>(planes.size()),
        .open = 0,
        .tolerance = 1e-4F
    };
    std::ranges::copy(planes, std::ranges::begin(section.planes));
    return section;
}

auto depth_state(const Image& image, MTLCompareFunction comparison) -> id<MTLDepthStencilState> {
    const auto descriptor = [MTLDepthStencilDescriptor new];
    descriptor.depthCompareFunction = comparison;
    descriptor.depthWriteEnabled = YES;
    return checked(test::metal::present([image.gpu.device() newDepthStencilStateWithDescriptor:descriptor], test::metal::Compute_failure::pipeline, "Cannot create a depth state"));
}

auto drawn(const Image& image, const Subject& subject, float mirror) -> std::vector<Seen> {
    const auto triangles = checked(image.gpu.upload(box_triangles));
    const auto positions = subject.boxes | std::views::transform([&](const Box& box) {
        return checked(image.gpu.upload(std::views::indices(8UZ) | std::views::transform([&](std::size_t at) { return box.corner(at, mirror); }) | std::ranges::to<std::vector>()));
    }) | std::ranges::to<std::vector>();
    const auto bodies = std::views::indices(subject.boxes.size()) | std::views::transform([&](std::size_t at) {
        const auto object = static_cast<std::uint32_t>(at) + 1U;
        return viewport_body{
            .positions = positions[at].gpuAddress,
            .triangles = triangles.gpuAddress,
            .normals = 0,
            .slots = 0,
            .materials = 0,
            .parts = 0,
            .x = {.x = mirror, .y = 0, .z = 0},
            .y = {.x = 0, .y = 1, .z = 0},
            .z = {.x = 0, .y = 0, .z = 1},
            .origin = {},
            .object = object,
            .material = object,
            .cut_material = cut_materials + object,
            .precedence = subject.boxes[at].precedence,
            .closed = 1,
            .reserved = 0
        };
    }) | std::ranges::to<std::vector>();
    const auto target = [&](MTLPixelFormat format) { return checked(image.gpu.texture(image.extent, format, MTLTextureUsageRenderTarget)); };
    const auto places = target(MTLPixelFormatRGBA32Float);
    const auto normals = target(MTLPixelFormatRGBA32Float);
    const auto identities = target(MTLPixelFormatRG32Uint);
    const auto stated = image.uniform(section_of(subject.planes));
    const auto held = checked(image.gpu.upload(bodies));
    const auto draw = [&](std::string vertex, std::string fragment, NSUInteger vertices, id<MTLDepthStencilState> state) {
        std::vector<id<MTLAllocation>> resident{triangles};
        resident.append_range(positions);
        return test::metal::Render_draw{
            .vertex_entry = std::move(vertex),
            .fragment_entry = std::move(fragment),
            .vertex_buffers = {{.index = 0, .buffer = stated}, {.index = 1, .buffer = held}},
            .fragment_buffers = {{.index = 0, .buffer = stated}, {.index = 1, .buffer = held}},
            .vertex_count = vertices,
            .instance_count = vertices == box_triangles.size() ? bodies.size() : 1U,
            .indirect_resources = std::move(resident),
            .depth_stencil_state = state,
            .constants = {{.index = viewport_section_constant_notched, .value = subject.notched}}
        };
    };
    const std::array<Step, 1> steps{test::metal::Render_pass{
        .label = "section",
        .colors = {{.texture = places}, {.texture = normals}, {.texture = identities}, {.texture = target(MTLPixelFormatRGBA32Uint)}},
        .draws =
            {draw("viewport_section_count_vertex", "viewport_section_count", box_triangles.size(), nil),
                draw("viewport_fullscreen_vertex", "viewport_section_fill", 3U, depth_state(image, MTLCompareFunctionAlways)),
                draw("viewport_surface_vertex", "viewport_surface_fragment", box_triangles.size(), depth_state(image, MTLCompareFunctionLess))},
        .depth = test::metal::Depth_attachment{.texture = target(MTLPixelFormatDepth32Float)}
    }};
    const auto reached = image.read(places, steps);
    const auto facing = checked(image.gpu.read_texture<std::array<float, 4>>(normals));
    const auto named = checked(image.gpu.read_texture<std::array<std::uint32_t, 2>>(identities));
    return std::views::zip_transform(
               [](const auto& place, const auto& normal, const auto& name) static { return Seen{.identity = viewport_identity_unpacked({name[0], name[1]}), .depth = -place[2], .facing = normal[2]}; },
               reached,
               facing,
               named)
           | std::ranges::to<std::vector>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A cut shows the solid it opens, whatever lies behind the plane", "[gpu][viewport]") {
    const auto subject = GENERATE(values<Subject>({
        {.name = "two solids that touch",
            .boxes = {{.low = {-1, -1, -4}, .high = {0, 1, -2}}, {.low = {0, -1, -4}, .high = {1, 1, -2}}},
            .planes = {toward_eye},
            .expected = [](float x) static { return cut_of(x < 0 ? 1U : 2U); }},
        {.name = "one bar buried behind the plane and one the plane crosses",
            .boxes = {block, {.low = {-1, -1, -3.5F}, .high = {-0.5F, 1, -3.2F}, .precedence = 1}, {.low = {0.5F, -1, -3.5F}, .high = {1, 1, -2.5F}, .precedence = 1}},
            .planes = {toward_eye},
            .expected = [](float x) static { return cut_of(x > 0.5F ? 3U : 1U); }},
        {.name = "a slice thinner than the solid", .boxes = {block}, .planes = {toward_eye, away_from_eye}, .expected = [](float) static { return cut_of(1U); }},
        {.name = "a notch out of one corner", .boxes = {block}, .planes = {rightward, toward_eye}, .notched = true, .expected = [](float x) static {
             return x < 0 ? Seen{.identity = {.object = 1, .material = 1, .cut = 0}, .depth = 2, .facing = 1} : cut_of(1U, 2U);
         }},
    }));
    const auto mirror = GENERATE(1.0F, -1.0F);
    with_image(side, side, [&](const Image& image) {
        const auto seen = drawn(image, subject, mirror);
        std::ranges::for_each(std::views::enumerate(seen), [&](const auto& row) {
            const auto& [at, actual] = row;
            const float x = (static_cast<float>(at % side) + 0.5F - static_cast<float>(side) / 2) * pitch;
            const auto expected = subject.expected(x);
            CAPTURE(subject.name, mirror, x, at / side);
            CHECK(actual.identity.object == expected.identity.object);
            CHECK(actual.identity.material == expected.identity.material);
            CHECK(actual.identity.cut == expected.identity.cut);
            CHECK_THAT(actual.depth, Catch::Matchers::WithinAbs(expected.depth, 1e-5));
            CHECK_THAT(actual.facing, Catch::Matchers::WithinAbs(expected.facing, 1e-5));
        });
    });
}

}
