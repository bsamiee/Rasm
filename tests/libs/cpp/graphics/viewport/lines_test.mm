#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/shading/camera.h"
#include "graphics/vector/ribbons.h"
#include "graphics/viewport/lines.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
#include "meshes/solids.hxx"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"
#include "scene.hxx"

namespace graphics::viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::metal::buffer_span;
using test::metal::Supplied;

constexpr std::uint32_t side = 256U;
constexpr viewport_pen_stroke unseen{.stroke = viewport_none, .beneath = viewport_none, .beneath_paint = viewport_none};

struct Study {
    test::meshes::Solid solid;
    viewport_line_flags kind{};
    viewport_cut cut{};
    std::vector<viewport_level> levels{};
    std::vector<Supplied> surfaces{};
    float reach{};
};

auto drawn_length(const Scene& scene, const Study& study) -> float {
    constexpr std::uint32_t room = 1U << 17U;
    const auto& [solid, kind, cut, levels, surfaces, reach] = study;
    const auto& stage = scene.stage;
    const auto corners = static_cast<std::uint32_t>(solid.triangles.size());
    const auto vertices = static_cast<std::uint32_t>(solid.positions.size());

    // --- [MODEL]

    std::vector<viewport_edge> edges(corners);
    std::vector<std::uint32_t> sides(corners);
    const viewport_mesh mesh{.positions = solid.positions.data(), .triangles = solid.triangles.data(), .vertex_count = vertices, .triangle_count = corners / 3U};
    const auto found = viewport_edges_write(&mesh, edges.data(), sides.data(), nullptr);
    const auto placed = scene.body(solid);
    const std::array nets{stage.buffer(edges), stage.buffer(sides)};
    const viewport_topology topology{.edges = nets[0].gpuAddress, .sides = nets[1].gpuAddress, .drawn_edges = found.drawn};
    auto supplied = surfaces;
    supplied.push_back({.role = viewport_drawing_role_bodies, .object = stage.buffer(std::array{placed.row})});
    supplied.push_back({.role = viewport_drawing_role_topologies, .object = stage.buffer(std::array{topology})});

    // --- [DRAWING]

    const viewport_pen pen{.kinds = kind, .visible = {.stroke = 0U, .beneath = viewport_none, .beneath_paint = viewport_none}, .hidden = unseen, .within = unseen};
    const viewport_drawing drawing{
        .lines =
            {.section = {.camera = scene.camera(shading_camera_projection_rectilinear), .cut = cut, .tolerance = 1e-4F},
                .bodies = 1U,
                .edges = found.drawn,
                .triangles = corners / 3U,
                .vertices = vertices,
                .pens = 1U,
                .levels = static_cast<std::uint32_t>(levels.size()),
                .segments = room,
                .samples = room,
                .joints = room,
                .ribbons = room,
                .crease = 0.5F,
                .spacing = 1,
                .margin = 4,
                .bias = 0.001F,
                .steadied = 2U,
                .reach = reach},
        .pens = &pen,
        .levels = levels.data()
    };
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> joints = stage.buffer(std::vector<vector_joint>(room));
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> paths = stage.buffer(std::vector<vector_ribbon_path>(room));
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> ribbons = stage.buffer(std::vector<vector_ribbon>(room));
    const auto counts = stage.buffer(std::array{viewport_line_counts{}});
    stage.run(viewport_drawing_plan,
        drawing,
        std::array{
            Supplied{.role = viewport_drawing_role_joints, .object = joints},
            Supplied{.role = viewport_drawing_role_paths, .object = paths},
            Supplied{.role = viewport_drawing_role_ribbons, .object = ribbons},
            Supplied{.role = viewport_drawing_role_counts, .object = counts}
        },
        supplied,
        std::array<id<MTLResource>, 4>{placed.reached[0], placed.reached[1], nets[0], nets[1]});

    // --- [LENGTH]

    const auto length = [&](const vector_ribbon& ribbon) {
        const auto& path = buffer_span<const vector_ribbon_path>(paths)[ribbon.path];
        const auto joint = [&](std::uint32_t at) {
            const auto& place = buffer_span<const vector_joint>(joints)[path.first_joint + (at % path.joint_count)].position;
            return simd_float3{place.x, place.y, place.z};
        };
        const auto covered = [&](std::uint32_t piece) {
            const float from = piece == ribbon.start.piece ? ribbon.start.share : 0.0F;
            const float to = piece == ribbon.end.piece ? ribbon.end.share : 1.0F;
            return (to - from) * simd_distance(joint(piece), joint(piece + 1U));
        };
        return std::ranges::fold_left(std::views::iota(ribbon.start.piece, ribbon.end.piece + 1U) | std::views::transform(covered), 0.0F, std::plus{});
    };
    const auto shown = buffer_span<const vector_ribbon>(ribbons).first(buffer_span<const viewport_line_counts>(counts).front().drawn);
    return std::ranges::fold_left(shown | std::views::transform(length), 0.0F, std::plus{});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A line that leaves the picture ends its margin beyond the edge, and as many meters more as its stroke reaches", "[gpu][viewport]") {
    const auto reach = GENERATE(0.0F, 0.5F);
    CAPTURE(reach);
    const auto length = drawn_length({.side = side, .pitch = 2.0F / side},
        {.solid = {.positions = {{.x = -20, .y = 0, .z = -5}, {.x = 20, .y = 0, .z = -5}, {.x = 0, .y = 200, .z = -5}}, .triangles = {0, 1, 2}}, .kind = viewport_line_flags_boundary, .reach = reach});
    CHECK_THAT(length, Catch::Matchers::WithinAbs(2 * (5 + (5 * 4 * 2.0 / side) + double{reach}), 1e-3));
}

TEST_CASE("A cut draws both sides of a plate thinner than a pixel, whether or not a pixel shows it", "[gpu][viewport]") {
    constexpr float pixel = 2.0F * 3.0F / side;
    constexpr float half = 0.4F;
    constexpr viewport_level first{
        .field = viewport_field_distance, .kind = viewport_line_flags_cut, .interval = std::numeric_limits<float>::infinity(), .count = 1, .cut = 1, .material = viewport_every_surface
    };
    const auto place = GENERATE(0.0F, 0.5F);
    CAPTURE(place);
    const Scene scene{.side = side, .pitch = 2.0F / side};
    const auto shown = scene.named(
        [&](float x, float y) { return std::abs((x / scene.pitch) - place) < half && 3 * std::abs(y) < 1 ? viewport_identity{.object = 1, .material = 0, .cut = 1} : viewport_identity{}; });
    const auto length = drawn_length(scene,
        {.solid = test::meshes::box({.x = pixel * (place - half), .y = -1, .z = -4}, {.x = pixel * (place + half), .y = 1, .z = -2}),
            .kind = viewport_line_flags_cut,
            .cut = {.planes = {toward_eye}, .count = 1U},
            .levels = {first},
            .surfaces = {shown}});
    CHECK_THAT(length, Catch::Matchers::WithinAbs(4, 4 * double{pixel}));
}

}
