#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <ranges>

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
constexpr float pitch = 2.0F / side;
constexpr float margin = 4;

struct Study {
    test::meshes::Solid solid;
    viewport_line_flags kind{};
    viewport_cut cut{};
    const viewport_level* _Nullable level{};
    float reach{};
};

auto drawn_length(const Scene& scene, const Study& study, const auto&... surfaces) -> float {
    constexpr std::uint32_t room = 1U << 17U;
    const auto& [solid, kind, cut, level, reach] = study;
    const auto vertices = static_cast<std::uint32_t>(solid.positions.size());

    // --- [MODEL]

    const auto placed = scene.body(solid);
    const auto edges = scene.buffer<viewport_edge>(solid.triangles.size());
    const auto sides = scene.buffer<std::uint32_t>(solid.triangles.size());
    const viewport_mesh mesh{.positions = solid.positions.data(), .triangles = solid.triangles.data(), .vertex_count = vertices, .triangle_count = placed.triangles};
    const auto found = viewport_edges_write(&mesh, buffer_span<viewport_edge>(edges).data(), buffer_span<std::uint32_t>(sides).data(), nullptr);
    const viewport_topology topology{.edges = edges.gpuAddress, .sides = sides.gpuAddress, .drawn_edges = found.drawn};

    // --- [DRAWING]

    constexpr auto stroked = [](std::uint32_t row) static -> viewport_pen_stroke { return {.stroke = row, .beneath = viewport_none, .beneath_paint = viewport_none}; };
    const viewport_pen pen{.kinds = kind, .visible = stroked(0U), .hidden = stroked(viewport_none), .within = stroked(viewport_none)};
    const viewport_drawing drawing{
        .lines =
            {.section = {.camera = scene.camera(shading_camera_projection_rectilinear), .cut = cut, .tolerance = 1e-4F},
                .bodies = 1U,
                .edges = found.drawn,
                .triangles = placed.triangles,
                .vertices = vertices,
                .pens = 1U,
                .levels = static_cast<std::uint32_t>(level != nullptr),
                .segments = room,
                .samples = room,
                .joints = room,
                .ribbons = room,
                .crease = 0.5F,
                .spacing = 1,
                .margin = margin,
                .bias = 0.001F,
                .steadied = 2U,
                .reach = reach},
        .pens = &pen,
        .levels = level
    };
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> joints = scene.buffer<vector_joint>(room);
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> paths = scene.buffer<vector_ribbon_path>(room);
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> ribbons = scene.buffer<vector_ribbon>(room);
    NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> counts = scene.buffer<viewport_line_counts>(1U);
    scene.run(viewport_drawing_plan,
        drawing,
        std::array{
            Supplied{.role = viewport_drawing_role_joints, .object = joints},
            Supplied{.role = viewport_drawing_role_paths, .object = paths},
            Supplied{.role = viewport_drawing_role_ribbons, .object = ribbons},
            Supplied{.role = viewport_drawing_role_counts, .object = counts}
        },
        std::array{
            Supplied{.role = viewport_drawing_role_bodies, .object = placed.table}, Supplied{.role = viewport_drawing_role_topologies, .object = scene.buffer(std::array{topology})}, surfaces...
        },
        std::array<id<MTLResource>, 4>{placed.reached[0], placed.reached[1], edges, sides});

    // --- [LENGTH]

    const auto joint_rows = buffer_span<const vector_joint>(joints);
    const auto path_rows = buffer_span<const vector_ribbon_path>(paths);
    const auto length = [&](float sum, const vector_ribbon& ribbon) {
        const auto& path = path_rows[ribbon.path];
        const auto joint = [&](std::uint32_t at) {
            const auto& place = joint_rows[path.first_joint + (at % path.joint_count)].position;
            return simd_float3{place.x, place.y, place.z};
        };
        return sum + std::ranges::fold_left(std::views::iota(ribbon.start.piece, ribbon.end.piece + 1U), 0.0F, [&](float held, std::uint32_t piece) {
            const float share = (piece == ribbon.end.piece ? ribbon.end.share : 1.0F) - (piece == ribbon.start.piece ? ribbon.start.share : 0.0F);
            return held + (share * simd_distance(joint(piece), joint(piece + 1U)));
        });
    };
    return std::ranges::fold_left(buffer_span<const vector_ribbon>(ribbons).first(buffer_span<const viewport_line_counts>(counts).front().drawn), 0.0F, length);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A line that leaves the picture ends its margin beyond the edge, and as many meters more as its stroke reaches", "[gpu][viewport]") {
    const auto reach = GENERATE(0.0F, 0.5F);
    CAPTURE(reach);
    const auto length = drawn_length(Scene{side, pitch},
        {.solid = {.positions = {{.x = -20, .y = 0, .z = -5}, {.x = 20, .y = 0, .z = -5}, {.x = 0, .y = 200, .z = -5}}, .triangles = {0, 1, 2}}, .kind = viewport_line_flags_boundary, .reach = reach});
    CHECK_THAT(length, Catch::Matchers::WithinAbs(2 * (5 + (5 * double{margin} * double{pitch}) + double{reach}), 1e-3));
}

TEST_CASE("A cut draws both sides of a plate thinner than a pixel, whether or not a pixel shows it", "[gpu][viewport]") {
    constexpr float cut_depth = -cut_toward_eye.planes[0].origin.z;
    constexpr float pixel = cut_depth * pitch;
    constexpr float half = 0.4F;
    constexpr viewport_level first{
        .field = viewport_field_distance, .kind = viewport_line_flags_cut, .interval = std::numeric_limits<float>::infinity(), .count = 1, .cut = 1, .material = viewport_every_surface
    };
    const auto place = GENERATE(0.0F, 0.5F);
    CAPTURE(place);
    const Scene scene{side, pitch};
    const auto shown = scene.named(
        [&](float x, float y) { return std::abs((x / scene.pitch) - place) < half && cut_depth * std::abs(y) < 1 ? viewport_identity{.object = 1, .material = 0, .cut = 1} : viewport_identity{}; });
    const auto length = drawn_length(scene,
        {.solid = test::meshes::box({.x = pixel * (place - half), .y = -1, .z = -cut_depth - 1}, {.x = pixel * (place + half), .y = 1, .z = -cut_depth + 1}),
            .kind = viewport_line_flags_cut,
            .cut = cut_toward_eye,
            .level = &first},
        shown);
    CHECK_THAT(length, Catch::Matchers::WithinAbs(4, 4 * double{pixel}));
}

}
