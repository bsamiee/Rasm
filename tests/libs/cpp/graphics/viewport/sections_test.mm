#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "metal/image.hpp"

extern "C" {
#include "graphics/viewport/bodies.h"
#include "graphics/viewport/sections.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 8U;
constexpr float pitch = 0.25F;
constexpr float narrow = 0.06F;
constexpr std::uint32_t cut_materials = 100U;
constexpr std::size_t face_corners = 6U;
constexpr std::array<std::uint32_t, 36> box_triangles{0, 4, 6, 0, 6, 2, 1, 3, 7, 1, 7, 5, 0, 1, 5, 0, 5, 4, 2, 6, 7, 2, 7, 3, 0, 2, 3, 0, 3, 1, 4, 5, 7, 4, 7, 6};
constexpr viewport_plane toward_eye{.origin = {.x = 0, .y = 0, .z = -3}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};
constexpr viewport_plane away_from_eye{.origin = {.x = 0, .y = 0, .z = -3.1F}, .across = {.x = 0, .y = 1, .z = 0}, .up = {.x = 1, .y = 0, .z = 0}};
constexpr viewport_plane rightward{.origin = {}, .across = {.x = 0, .y = 1, .z = 0}, .up = {.x = 0, .y = 0, .z = 1}};

struct Shell {
    std::array<float, 3> low;
    std::array<float, 3> high;
    bool hollow{};

    auto corner(std::size_t at, float mirror) const -> packed_float3 {
        const auto& across = (mirror < 0) == ((at & 1U) != 0U) ? low : high;
        return {.x = mirror * across[0], .y = ((at >> 1U) & 1U) != 0U ? high[1] : low[1], .z = ((at >> 2U) & 1U) != 0U ? high[2] : low[2]};
    }
};

struct Body {
    std::vector<Shell> shells;
    std::uint32_t precedence{};
    viewport_fill fill{viewport_fill_solid};
    std::vector<std::size_t> faces{0U, 1U, 2U, 3U, 4U, 5U};

    auto corners(float mirror) const -> std::vector<packed_float3> {
        return std::views::indices(8U * shells.size()) | std::views::transform([&](std::size_t at) { return shells[at / 8U].corner(at % 8U, mirror); }) | std::ranges::to<std::vector>();
    }

    auto triangles() const -> std::vector<std::uint32_t> {
        const auto each = face_corners * faces.size();
        return std::views::indices(each * shells.size()) | std::views::transform([&](std::size_t at) {
            const auto corner = at % face_corners;
            const auto turned = shells[at / each].hollow ? (corner / 3U * 3U) + ((3U - (corner % 3U)) % 3U) : corner;
            return box_triangles[(face_corners * faces[at % each / face_corners]) + turned] + static_cast<std::uint32_t>(8U * (at / each));
        }) | std::ranges::to<std::vector>();
    }
};

struct Seen {
    viewport_identity identity{};
    float depth{};
    float facing{};
};

struct Subject {
    std::string name;
    std::vector<Body> bodies;
    std::vector<viewport_plane> planes;
    bool notched{};
    bool perspective{};
    std::function<Seen(float, float)> expected;

    auto step() const -> float { return perspective ? narrow : pitch; }
};

constexpr Shell block{.low = {-1, -1, -4}, .high = {1, 1, -2}};

constexpr auto cut_of(std::uint32_t object, std::uint32_t plane = 1U, float depth = 3, float facing = 1) -> Seen {
    return {.identity = {.object = object, .material = cut_materials + object, .cut = plane}, .depth = depth, .facing = facing};
}

constexpr auto wall_of(std::uint32_t object, float depth) -> Seen { return {.identity = {.object = object, .material = object, .cut = 0}, .depth = depth, .facing = 1}; }

constexpr auto across_x(float x, float sense) -> viewport_plane { return {.origin = {.x = x, .y = 0, .z = 0}, .across = {.x = 0, .y = sense, .z = 0}, .up = {.x = 0, .y = 0, .z = 1}}; }

constexpr auto across_y(float y, float sense) -> viewport_plane { return {.origin = {.x = 0, .y = y, .z = 0}, .across = {.x = 0, .y = 0, .z = sense}, .up = {.x = 1, .y = 0, .z = 0}}; }

constexpr auto across_z(float z, float sense) -> viewport_plane { return {.origin = {.x = 0, .y = 0, .z = z}, .across = {.x = sense, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}}; }

auto section_of(const Subject& subject) -> viewport_section {
    const auto window = static_cast<float>(side) * subject.step();
    viewport_section section{
        .camera =
            {.camera =
                    {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
                        .lens =
                            {.kind = subject.perspective ? metal_projection_code_rectilinear : metal_projection_code_orthographic,
                                .upright = 1,
                                .width = side,
                                .height = side,
                                .across = metal_wrap_mode_code_clamp,
                                .down = metal_wrap_mode_code_clamp,
                                .center = {},
                                .size = {window, window},
                                .has_distortion = 0,
                                .distortion = {},
                                .sweep = 0,
                                .focal_ratio = 0,
                                .panini = {},
                                .alpha = 0}},
                .depth = {.scale = 10, .offset = 0, .empty = subject.perspective ? 0.0F : 1.0F, .reciprocal = subject.perspective ? 1U : 0U},
                .jitter = {}},
        .planes = {},
        .count = static_cast<std::uint32_t>(subject.planes.size()),
        .tolerance = 1e-4F
    };
    std::ranges::copy(subject.planes, std::ranges::begin(section.planes));
    return section;
}

auto depth_state(const Image& image, MTLCompareFunction comparison) -> id<MTLDepthStencilState> {
    const auto descriptor = [MTLDepthStencilDescriptor new];
    descriptor.depthCompareFunction = comparison;
    descriptor.depthWriteEnabled = YES;
    return checked(test::metal::present([image.gpu.device() newDepthStencilStateWithDescriptor:descriptor], test::metal::Compute_failure::pipeline, "Cannot create a depth state"));
}

auto drawn(const Image& image, const Subject& subject, float mirror) -> std::vector<Seen> {
    const auto uploaded = [&](auto rows) { return checked(image.gpu.upload(rows)); };
    const auto positions = subject.bodies | std::views::transform([&](const Body& body) { return uploaded(body.corners(mirror)); }) | std::ranges::to<std::vector>();
    const auto triangles = subject.bodies | std::views::transform([&](const Body& body) { return uploaded(body.triangles()); }) | std::ranges::to<std::vector>();
    const auto bodies = std::views::indices(subject.bodies.size()) | std::views::transform([&](std::size_t at) {
        const auto object = static_cast<std::uint32_t>(at) + 1U;
        return viewport_body{
            .positions = positions[at].gpuAddress,
            .triangles = triangles[at].gpuAddress,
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
            .precedence = subject.bodies[at].precedence,
            .fill = subject.bodies[at].fill,
            .reserved = 0
        };
    }) | std::ranges::to<std::vector>();
    const auto target = [&](MTLPixelFormat format) { return checked(image.gpu.texture(image.extent, format, MTLTextureUsageRenderTarget)); };
    const auto places = target(MTLPixelFormatRGBA32Float);
    const auto normals = target(MTLPixelFormatRGBA32Float);
    const auto identities = target(MTLPixelFormatRG32Uint);
    const auto section = section_of(subject);
    const auto stated = image.uniform(section);
    const auto held = uploaded(bodies);
    const auto nearer = depth_state(image, subject.perspective ? MTLCompareFunctionGreater : MTLCompareFunctionLess);
    const auto placed = [&](test::metal::Render_draw draw) {
        draw.vertex_buffers = {{.index = 0, .buffer = stated}, {.index = 1, .buffer = held}};
        draw.fragment_buffers = draw.vertex_buffers;
        draw.indirect_resources.append_range(positions);
        draw.indirect_resources.append_range(triangles);
        draw.constants = {{.index = viewport_section_constant_notched, .value = subject.notched}};
        return draw;
    };
    const auto counted = [&](std::size_t at) {
        const auto corners = subject.bodies[at].triangles().size();
        const auto planes = subject.planes.size();
        return subject.bodies[at].fill == viewport_fill_solid
                   ? placed({.vertex_entry = "viewport_section_count_vertex", .fragment_entry = "viewport_section_count", .vertex_count = corners, .base_instance = at})
                   : placed(
                         {.vertex_entry = "viewport_section_curve_vertex",
                             .fragment_entry = "viewport_section_curve",
                             .vertex_count = corners / 3U * viewport_section_curve_vertices,
                             .instance_count = planes,
                             .base_instance = at * planes});
    };
    const auto shown = [&](std::size_t at) {
        return placed(
            {.vertex_entry = "viewport_surface_vertex",
                .fragment_entry = "viewport_surface_fragment",
                .vertex_count = subject.bodies[at].triangles().size(),
                .base_instance = at,
                .depth_stencil_state = nearer});
    };
    std::vector<test::metal::Render_draw> draws{placed({.vertex_entry = "viewport_fullscreen_vertex", .fragment_entry = "viewport_section_open"})};
    draws.append_range(std::views::indices(bodies.size()) | std::views::transform(counted));
    draws.push_back(placed({.vertex_entry = "viewport_fullscreen_vertex", .fragment_entry = "viewport_section_fill", .depth_stencil_state = depth_state(image, MTLCompareFunctionAlways)}));
    draws.append_range(std::views::indices(bodies.size()) | std::views::transform(shown));
    const std::array<Step, 1> steps{test::metal::Render_pass{
        .label = "section",
        .colors = {{.texture = places}, {.texture = normals}, {.texture = identities}, {.texture = target(MTLPixelFormatRGBA32Uint)}},
        .draws = std::move(draws),
        .depth = test::metal::Depth_attachment{.texture = target(MTLPixelFormatDepth32Float), .clear = double{section.camera.depth.empty}}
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

auto check(const Subject& subject, float mirror) -> void {
    with_image(side, side, [&](const Image& image) {
        const auto seen = drawn(image, subject, mirror);
        std::ranges::for_each(std::views::enumerate(seen), [&](const auto& row) {
            const auto& [at, actual] = row;
            const auto place = static_cast<NSUInteger>(at);
            const float x = (static_cast<float>(place % side) + 0.5F - (static_cast<float>(side) / 2)) * subject.step();
            const float y = ((static_cast<float>(side) / 2) - 0.5F - static_cast<float>(place / side)) * subject.step();
            const auto expected = subject.expected(x, y);
            CAPTURE(subject.name, mirror, x, y);
            CHECK(actual.identity.object == expected.identity.object);
            CHECK(actual.identity.material == expected.identity.material);
            CHECK(actual.identity.cut == expected.identity.cut);
            CHECK_THAT(actual.depth, Catch::Matchers::WithinAbs(expected.depth, 1e-5));
            CHECK_THAT(actual.facing, Catch::Matchers::WithinAbs(expected.facing, 1e-5));
        });
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A cut shows the solid it opens, whatever lies behind the plane", "[gpu][viewport]") {
    const auto subject = GENERATE(values<Subject>({
        {.name = "two solids that touch",
            .bodies = {{.shells = {{.low = {-1, -1, -4}, .high = {0, 1, -2}}}}, {.shells = {{.low = {0, -1, -4}, .high = {1, 1, -2}}}}},
            .planes = {toward_eye},
            .expected = [](float x, float) static { return cut_of(x < 0 ? 1U : 2U); }},
        {.name = "one bar buried behind the plane and one the plane crosses",
            .bodies =
                {{.shells = {block}},
                    {.shells = {{.low = {-1, -1, -3.5F}, .high = {-0.5F, 1, -3.2F}}}, .precedence = 1},
                    {.shells = {{.low = {0.5F, -1, -3.5F}, .high = {1, 1, -2.5F}}}, .precedence = 1}},
            .planes = {toward_eye},
            .expected = [](float x, float) static { return cut_of(x > 0.5F ? 3U : 1U); }},
        {.name = "a slice thinner than the solid", .bodies = {{.shells = {block}}}, .planes = {toward_eye, away_from_eye}, .expected = [](float, float) static { return cut_of(1U); }},
        {.name = "a notch out of one corner",
            .bodies = {{.shells = {block}}},
            .planes = {rightward, toward_eye},
            .notched = true,
            .expected = [](float x, float) static { return x < 0 ? wall_of(1U, 2) : cut_of(1U, 2U); }},
        {.name = "a core that stands in the void of another solid",
            .bodies =
                {{.shells = {block, {.low = {-0.5F, -0.5F, -3.75F}, .high = {0.5F, 0.5F, -2.25F}, .hollow = true}}}, {.shells = {{.low = {-0.25F, -0.25F, -3.75F}, .high = {0.25F, 0.25F, -2.25F}}}}},
            .planes = {toward_eye},
            .expected =
                [](float x, float y) static {
                    const auto reach = std::max(std::abs(x), std::abs(y));
                    return reach < 0.25F ? cut_of(2U) : reach < 0.5F ? wall_of(1U, 3.75F) : cut_of(1U);
                }},
        {.name = "a room seen from inside its section box",
            .bodies = {{.shells = {{.low = {-3, -2, -5}, .high = {3, 2, 1}}, {.low = {-2.5F, -1.5F, -4}, .high = {2.5F, 1.5F, 0.5F}, .hollow = true}}}},
            .planes = {across_x(2.8F, 1), across_x(-2.8F, -1), across_y(1.8F, 1), across_y(-1.8F, -1), across_z(0.8F, 1), across_z(-4.5F, -1)},
            .perspective = true,
            .expected = [](float, float) static { return wall_of(1U, 4); }},
        {.name = "two crossing planes seen across their edge", .bodies = {{.shells = {block}}}, .planes = {toward_eye, across_x(-0.5F, 1)}, .perspective = true, .expected = [](float x, float) static {
             return x < -0.5F / 3 ? cut_of(1U) : x < -0.5F / 4 ? cut_of(1U, 2U, -0.5F / x, 0) : Seen{};
         }},
    }));
    const auto mirror = GENERATE(1.0F, -1.0F);
    check(subject, mirror);
}

TEST_CASE("The cut of an open mesh fills where its curve closes, whichever faces the sight passes", "[gpu][viewport]") {
    const auto subject = GENERATE(values<Subject>({
        {.name = "a wall without its ends",
            .bodies = {{.shells = {block}, .fill = viewport_fill_enclosed, .faces = {0U, 1U, 2U, 3U}}},
            .planes = {toward_eye},
            .expected = [](float, float) static { return cut_of(1U); }},
        {.name = "a wall that lacks a side too",
            .bodies = {{.shells = {block}, .fill = viewport_fill_enclosed, .faces = {0U, 2U, 3U}}},
            .planes = {toward_eye},
            .expected = [](float, float) static { return Seen{}; }},
        {.name = "earth under a level terrain",
            .bodies = {{.shells = {{.low = {-1, 0, -4}, .high = {1, 0, -2}}}, .fill = viewport_fill_below, .faces = {3U}}},
            .planes = {toward_eye},
            .expected = [](float, float y) static { return y < 0 ? cut_of(1U) : Seen{}; }},
    }));
    check(subject, 1);
}

}
