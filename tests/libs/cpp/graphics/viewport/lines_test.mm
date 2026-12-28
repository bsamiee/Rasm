#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <vector>

#include "meshes/solids.hpp"
#include "metal/buffer.hpp"
#include "metal/operation.hpp"
#include "scene.hpp"

extern "C" {
#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/ribbons.h"
#include "graphics/viewport/lines.h"
#include "graphics/viewport/model.h"
#include "graphics/viewport/plans.h"
#include "graphics/viewport/view.h"
}

namespace viewport {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using test::meshes::Solid;
using test::metal::Supplied;

constexpr std::uint32_t side = 256U;
constexpr float endless = std::numeric_limits<float>::infinity();
constexpr viewport_level cut{.field = viewport_field_distance, .kind = viewport_line_flags_cut, .interval = endless, .count = 1, .cut = 1, .material = viewport_every_surface};
constexpr viewport_level silhouette{.field = viewport_field_facing, .kind = viewport_line_flags_contour, .interval = endless, .count = 1, .material = viewport_every_surface};

constexpr auto pen(std::uint32_t kinds, std::uint32_t visible, std::uint32_t hidden = viewport_none, std::uint32_t within = viewport_none) -> viewport_pen {
    const auto stroked = [](std::uint32_t row) static { return viewport_pen_stroke{.stroke = row, .beneath = viewport_none, .beneath_paint = viewport_none}; };
    return {.kinds = static_cast<viewport_line_flags>(kinds), .visible = stroked(visible), .hidden = stroked(hidden), .within = stroked(within)};
}

struct Net {
    std::vector<viewport_edge> edges;
    std::vector<std::uint32_t> sides;
    std::vector<std::uint32_t> marks;
    std::uint32_t drawn{};

    static auto of(const Solid& solid, std::span<const std::uint32_t> lines = {}) -> Net {
        const auto room = solid.triangles.size() + (lines.size() / 2U);
        Net net{.edges = std::vector<viewport_edge>(room), .sides = std::vector<std::uint32_t>(solid.triangles.size()), .marks = std::vector<std::uint32_t>(room)};
        const viewport_mesh mesh{
            .positions = solid.positions.data(),
            .triangles = solid.triangles.data(),
            .lines = lines.data(),
            .normals = solid.normals.empty() ? nullptr : solid.normals.data(),
            .vertex_count = static_cast<std::uint32_t>(solid.positions.size()),
            .triangle_count = static_cast<std::uint32_t>(solid.triangles.size() / 3U),
            .line_count = static_cast<std::uint32_t>(lines.size() / 2U)
        };
        const auto counts = viewport_edges_write(&mesh, net.edges.data(), net.sides.data(), net.marks.data());
        net.drawn = counts.drawn;
        net.edges.resize(counts.written);
        net.marks.resize(net.edges.size());
        return net;
    }
};

struct Study {
    Solid solid = test::meshes::box({.x = -1, .y = -1, .z = -4}, {.x = 1, .y = 1, .z = -2});
    std::vector<packed_float3> origins{packed_float3{}};
    std::vector<viewport_pen> pens;
    std::vector<viewport_level> levels{};
    std::vector<viewport_plane> planes{};
    bool notched{};
    float mirror{1};
    float reach{};
    std::vector<std::function<Supplied(const Scene&)>> surfaces{};
};

struct Drawn {
    std::vector<viewport_segment> segments;
    std::vector<vector_joint> joints;
    std::vector<float> distances;
    std::vector<vector_ribbon_path> paths;
    std::vector<vector_ribbon> ribbons;

    auto length(const vector_ribbon& ribbon) const -> float {
        const auto& path = paths[ribbon.path];
        const auto joint = [&](std::uint32_t at) {
            const auto& place = joints[path.first_joint + (at % path.joint_count)].position;
            return simd_float3{place.x, place.y, place.z};
        };
        const auto covered = [&](std::uint32_t piece) {
            const float from = piece == ribbon.start.piece ? ribbon.start.share : 0.0F;
            const float to = piece == ribbon.end.piece ? ribbon.end.share : 1.0F;
            return (to - from) * simd_distance(joint(piece), joint(piece + 1U));
        };
        return std::ranges::fold_left(std::views::iota(ribbon.start.piece, ribbon.end.piece + 1U) | std::views::transform(covered), 0.0F, std::plus{});
    }

    auto length(std::uint32_t object, std::uint32_t stroke) const -> float {
        const auto drawn = [=](const vector_ribbon& ribbon) { return ribbon.identity == object && ribbon.stroke == stroke; };
        return std::ranges::fold_left(ribbons | std::views::filter(drawn) | std::views::transform([this](const vector_ribbon& ribbon) { return length(ribbon); }), 0.0F, std::plus{});
    }
};

auto can(std::uint32_t around) -> Solid {
    const auto turning = [](float share) static { return 2 * std::numbers::pi_v<float> * std::fmod(share, 1.0F); };
    auto solid = test::meshes::sheet(around, 3U, [=](float across, float up) {
        const float reach = up > 0 && up < 1 ? 1.0F : 0.0F;
        return packed_float3{.x = reach * std::cos(turning(across)), .y = up < 0.5F ? -1.0F : 1.0F, .z = -reach * std::sin(turning(across))};
    });
    const auto normal = [&](std::size_t corner) {
        const float turn = turning(solid.coordinates[corner].x);
        const auto band = corner / (6U * around);
        return band == 1U ? packed_float3{.x = std::cos(turn), .y = 0, .z = -std::sin(turn)} : packed_float3{.x = 0, .y = band == 0U ? -1.0F : 1.0F, .z = 0};
    };
    solid.normals = std::views::indices(solid.triangles.size()) | std::views::transform(normal) | std::ranges::to<std::vector>();
    return solid;
}

auto drawn(const Study& study) -> Drawn {
    constexpr std::uint32_t room = 1U << 17U;
    const Scene scene{.side = side, .pitch = 2.0F / side};
    const auto& stage = scene.stage;
    const auto counted = [](const auto& rows) static { return static_cast<std::uint32_t>(rows.size()); };
    const auto net = Net::of(study.solid);
    const auto bodies = counted(study.origins);
    const auto triangles = counted(study.solid.triangles) / 3U;
    auto placed =
        scene.bodies(study.origins | std::views::transform([&](const packed_float3& origin) { return Body{.solid = study.solid, .origin = origin}; }) | std::ranges::to<std::vector>(), study.mirror);
    const std::array nets{stage.buffer(net.edges), stage.buffer(net.sides)};
    placed.reached.append_range(nets);
    const auto topology = [&](std::uint32_t at) {
        return viewport_topology{
            .edges = nets[0].gpuAddress,
            .sides = nets[1].gpuAddress,
            .first_edge = at * net.drawn,
            .first_triangle = at * triangles,
            .first_vertex = at * counted(study.solid.positions),
            .drawn_edges = net.drawn
        };
    };
    viewport_drawing drawing{
        .lines =
            {.section = {.camera = scene.camera(shading_camera_projection_rectilinear), .cut = {.count = counted(study.planes), .notched = study.notched ? 1U : 0U}, .tolerance = 1e-4F},
                .bodies = bodies,
                .edges = bodies * net.drawn,
                .triangles = bodies * triangles,
                .vertices = bodies * counted(study.solid.positions),
                .pens = counted(study.pens),
                .levels = counted(study.levels),
                .segments = room,
                .samples = room,
                .joints = room,
                .ribbons = room,
                .crease = 0.5F,
                .spacing = 1,
                .margin = 4,
                .bias = 0.001F,
                .steadied = 2,
                .reach = study.reach},
        .pens = study.pens.data(),
        .levels = study.levels.data()
    };
    std::ranges::copy(study.planes, std::ranges::begin(drawing.lines.section.cut.planes));
    const auto rooms = [&]<typename Row>(viewport_drawing_role role, const Row& row, std::size_t count = room) { return Supplied{.role = role, .object = stage.buffer(std::vector(count, row))}; };
    const std::array results{
        rooms(viewport_drawing_role_segments, viewport_segment{}),
        rooms(viewport_drawing_role_joints, vector_joint{}),
        rooms(viewport_drawing_role_distances, 0.0F),
        rooms(viewport_drawing_role_paths, vector_ribbon_path{}),
        rooms(viewport_drawing_role_ribbons, vector_ribbon{}),
        rooms(viewport_drawing_role_counts, viewport_line_counts{}, 1U)
    };
    std::vector supplied{
        Supplied{.role = viewport_drawing_role_bodies, .object = stage.buffer(placed.rows)},
        Supplied{.role = viewport_drawing_role_topologies, .object = stage.buffer(std::views::indices(bodies) | std::views::transform(topology) | std::ranges::to<std::vector>())}
    };
    supplied.append_range(study.surfaces | std::views::transform([&](const auto& surface) { return surface(scene); }));
    stage.run(viewport_drawing_plan, drawing, results, supplied, placed.reached);
    const auto read = [&]<typename Row>(viewport_drawing_role role, const Row&, std::size_t count) {
        const auto rows = test::metal::buffer_span<const Row>(static_cast<id<MTLBuffer>>(std::ranges::find(results, role, &Supplied::role)->object)).first(count);
        return std::vector<Row>(rows.begin(), rows.end());
    };
    const auto counts = read(viewport_drawing_role_counts, viewport_line_counts{}, 1U).front();
    REQUIRE(counts.drawn > 0U);
    return {
        .segments = read(viewport_drawing_role_segments, viewport_segment{}, counts.segments),
        .joints = read(viewport_drawing_role_joints, vector_joint{}, counts.joints),
        .distances = read(viewport_drawing_role_distances, 0.0F, counts.joints),
        .paths = read(viewport_drawing_role_paths, vector_ribbon_path{}, counts.paths),
        .ribbons = read(viewport_drawing_role_ribbons, vector_ribbon{}, counts.drawn)
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Edges join across a seam of vertices, one inside a flat face comes last, and a drawn line marks an edge or stands alone", "[viewport]") {
    const Solid square{
        .positions = {{.x = 0, .y = 0, .z = 0}, {.x = 1, .y = 0, .z = 0}, {.x = 1, .y = 1, .z = 0}, {.x = 1, .y = 1, .z = 0}, {.x = 0, .y = 1, .z = 0}, {.x = -0.0F, .y = 0, .z = 0}},
        .triangles = {0, 1, 2, 5, 3, 4}
    };
    const auto edges_of = [](const Net& found) static {
        return found.edges
               | std::views::transform([](const viewport_edge& edge) static { return std::array{edge.ends[0], edge.ends[1], edge.faces[0], edge.faces[1]}; })
               | std::ranges::to<std::vector>();
    };
    constexpr std::uint32_t none = viewport_none;
    const auto plain = Net::of(square);
    CHECK(plain.drawn == 4U);
    CHECK(edges_of(plain) == std::vector<std::array<std::uint32_t, 4>>{{0, 1, 0, none}, {0, 4, 1, none}, {1, 2, 0, none}, {2, 4, 1, none}, {0, 2, 0, 1}});
    CHECK(plain.sides == std::vector<std::uint32_t>{0, 2, 4, 4, 3, 1});
    const auto net = Net::of(square, std::array{3U, 5U, 1U, 4U});
    CHECK(net.drawn == 6U);
    CHECK(edges_of(net) == std::vector<std::array<std::uint32_t, 4>>{{0, 1, 0, none}, {0, 2, 0, 1}, {0, 4, 1, none}, {1, 2, 0, none}, {1, 4, none, none}, {2, 4, 1, none}});
    CHECK(net.sides == std::vector<std::uint32_t>{0, 3, 1, 1, 5, 2});
    CHECK(net.marks == std::vector<std::uint32_t>{0, 1, 0, 0, 1, 0});
}

TEST_CASE("The outline of a can runs where the eye grazes its smooth side and on along both rims, as one closed line", "[gpu][viewport]") {
    const auto around = GENERATE(12U, 13U, 64U);
    const auto away = GENERATE(0.0F, 0.37F);
    const auto result = drawn({.solid = can(around), .origins = {{.x = away, .y = 0, .z = -5}}, .pens = {pen(viewport_line_flags_contour, 0U)}, .levels = {silhouette}});
    CAPTURE(around, away);
    REQUIRE(result.paths.size() == 1U);
    REQUIRE(result.ribbons.size() == 1U);
    const auto& ribbon = result.ribbons.front();
    CHECK(result.paths.front().closed == 1U);
    CHECK(ribbon.start.piece == 0U);
    CHECK(ribbon.start.share == 0.0F);
    CHECK(ribbon.end.piece == result.paths.front().joint_count - 1U);
    CHECK(ribbon.end.share == 1.0F);
    const auto smooth = result.segments | std::views::filter([](const viewport_segment& segment) static { return segment.level != viewport_none; }) | std::ranges::to<std::vector>();
    CHECK(smooth.size() == 4U);
    std::ranges::for_each(smooth, [&](const viewport_segment& segment) {
        const simd_float2 outward{segment.start.x - away, segment.start.z + 5};
        CAPTURE(segment.start.x, segment.start.z);
        CHECK_THAT(simd_dot(simd_normalize(outward), simd_normalize(simd_float2{-segment.start.x, -segment.start.z})), Catch::Matchers::WithinAbs(0, 1e-3));
    });
}

TEST_CASE("A box draws its outline as one closed line and its other folds one by one", "[gpu][viewport]") {
    const auto mirror = GENERATE(1.0F, -1.0F);
    const auto result =
        drawn({.origins = {{}, {.x = 0, .y = 0, .z = -10}}, .pens = {pen(viewport_line_flags_contour, 0U), pen(viewport_line_flags_contour | viewport_line_flags_crease, 1U)}, .mirror = mirror});
    CAPTURE(mirror);
    CHECK(result.ribbons.size() == 18U);
    std::ranges::for_each(std::array{1U, 2U}, [&](std::uint32_t object) {
        CHECK_THAT(result.length(object, 0U), Catch::Matchers::WithinAbs(8, 1e-3));
        CHECK_THAT(result.length(object, 1U), Catch::Matchers::WithinAbs(16, 1e-3));
    });
    std::ranges::for_each(result.segments, [&](const viewport_segment& segment) {
        const auto& path = result.paths[segment.chain];
        CAPTURE(segment.place, segment.pen);
        CHECK_THAT(segment.turn, Catch::Matchers::WithinAbs(std::numbers::pi / 2, 1e-4));
        CHECK(path.closed == (segment.pen == 0U ? 1U : 0U));
        CHECK(path.joint_count == (segment.pen == 0U ? 4U : 2U));
        CHECK(std::ranges::all_of(std::views::indices(path.joint_count), [&](std::uint32_t at) { return result.distances[path.first_joint + at] == 2 * static_cast<float>(at); }));
    });
}

TEST_CASE("A section keeps of each line what it leaves, and draws its cut around the solid in one line, across faces that lie in one plane", "[gpu][viewport]") {
    struct Opened {
        std::string name;
        std::vector<viewport_plane> planes;
        bool notched;
        float cut;
        std::array<float, 2> left;
    };

    const auto subject = GENERATE(values<Opened>({
        {.name = "one plane", .planes = {toward_eye}, .notched = false, .cut = 8, .left = {12, 24}},
        {.name = "two planes of a box", .planes = {toward_eye, rightward}, .notched = false, .cut = 4, .left = {6, 12}},
        {.name = "a notch out of one corner", .planes = {toward_eye, rightward}, .notched = true, .cut = 4, .left = {18, 24}},
    }));
    const auto mirror = GENERATE(1.0F, -1.0F);
    const auto result = drawn(
        {.origins = {{}, {.x = 0, .y = 0, .z = -10}},
            .pens = {pen(viewport_line_flags_cut, 0U), pen(viewport_line_flags_contour | viewport_line_flags_crease, 1U)},
            .levels = {cut},
            .planes = subject.planes,
            .notched = subject.notched,
            .mirror = mirror});
    CAPTURE(subject.name, mirror);
    const auto cuts =
        result.segments | std::views::filter([](const viewport_segment& segment) static { return segment.pen == 0U; }) | std::views::transform(&viewport_segment::chain) | std::ranges::to<std::set>();
    CHECK(cuts.size() == 1U);
    CHECK_THAT(result.length(1U, 0U), Catch::Matchers::WithinAbs(subject.cut, 2e-3));
    CHECK(result.length(2U, 0U) == 0.0F);
    CHECK_THAT(result.length(1U, 1U), Catch::Matchers::WithinAbs(subject.left[0], 2e-3));
    CHECK_THAT(result.length(2U, 1U), Catch::Matchers::WithinAbs(subject.left[1], 2e-3));
}

TEST_CASE("Height lines stand at their interval and stop at their count", "[gpu][viewport]") {
    constexpr viewport_plane ground{.origin = {.x = 0, .y = 0, .z = -4}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};
    const auto result = drawn(
        {.pens = {pen(viewport_line_flags_level, 0U)},
            .levels = {{.plane = ground, .field = viewport_field_distance, .kind = viewport_line_flags_level, .first = 0.25F, .interval = 0.5F, .count = 3, .material = viewport_every_surface}}});
    CHECK(result.paths.size() == 3U);
    CHECK_THAT(result.length(1U, 0U), Catch::Matchers::WithinAbs(24, 1e-3));
    std::ranges::for_each(result.segments, [](const viewport_segment& segment) static {
        CAPTURE(segment.place, segment.step);
        CHECK_THAT(segment.start.z, Catch::Matchers::WithinAbs(-3.75F + (0.5F * static_cast<float>(segment.step)), 1e-5));
    });
}

TEST_CASE("A line that leaves the picture ends its margin beyond the edge, and as many meters more as its stroke reaches", "[gpu][viewport]") {
    const auto reach = GENERATE(0.0F, 0.5F);
    CAPTURE(reach);
    const auto result = drawn(
        {.solid = {.positions = {{.x = -20, .y = 0, .z = -5}, {.x = 20, .y = 0, .z = -5}, {.x = 0, .y = 200, .z = -5}}, .triangles = {0, 1, 2}},
            .pens = {pen(viewport_line_flags_boundary, 0U)},
            .reach = reach});
    CHECK_THAT(result.length(1U, 0U), Catch::Matchers::WithinAbs(2 * (5 + (5 * 4 * 2.0 / side) + double{reach}), 1e-3));
}

TEST_CASE("An outline behind a wall changes its stroke where it goes under, and knows how deep it lies", "[gpu][viewport]") {
    constexpr float wall = 1.5F;
    constexpr double pixel = 2.0 * 2.0 / side;
    const auto left = GENERATE(true, false);
    const auto walled = [left](const Scene& scene) {
        return scene.plane(viewport_surface_role_depths, [left](float x, float) { return std::array{(x < 0) == left ? 1 / wall : 0.0F, 0.0F, 0.0F, 0.0F}; });
    };
    const auto result = drawn({.pens = {pen(viewport_line_flags_contour, 3U, 5U)}, .surfaces = {walled}});
    CAPTURE(left);
    REQUIRE(result.ribbons.size() == 2U);
    CHECK_THAT(result.length(1U, 3U), Catch::Matchers::WithinAbs(4, 4 * pixel));
    CHECK_THAT(result.length(1U, 5U), Catch::Matchers::WithinAbs(4, 4 * pixel));
    std::ranges::for_each(result.ribbons, [](const vector_ribbon& ribbon) static {
        std::ranges::for_each(std::array{ribbon.start, ribbon.end}, [&](const vector_ribbon_end& end) {
            CAPTURE(ribbon.stroke, end.piece);
            CHECK_THAT(end.values.x, Catch::Matchers::WithinAbs(2, 1e-3));
            CHECK_THAT(end.values.z, Catch::Matchers::WithinAbs(ribbon.stroke == 5U ? 2 - wall : 0, 1e-3));
        });
    });
}

TEST_CASE("Where two cut solids touch, one of them draws the line, and one material on both sides takes its own stroke", "[gpu][viewport]") {
    constexpr double pixel = 2.0 * 3.0 / side;
    const auto alike = GENERATE(false, true);
    const auto shown = [alike](const Scene& scene) {
        return scene.named([alike](float x, float y) {
            const std::uint32_t object = x < 0 ? 1U : 2U;
            return 3 * std::abs(x) < 2 && 3 * std::abs(y) < 1 ? viewport_identity{.object = object, .material = alike ? 0U : object, .cut = 1} : viewport_identity{};
        });
    };
    const auto result = drawn(
        {.origins = {{.x = -1, .y = 0, .z = 0}, {.x = 1, .y = 0, .z = 0}},
            .pens = {pen(viewport_line_flags_cut, 3U, viewport_none, 7U)},
            .levels = {cut},
            .planes = {toward_eye},
            .surfaces = {shown}});
    CAPTURE(alike);
    CHECK_THAT(result.length(1U, 3U), Catch::Matchers::WithinAbs(alike ? 6 : 8, 4 * pixel));
    CHECK_THAT(result.length(1U, 7U), Catch::Matchers::WithinAbs(alike ? 2 : 0, 4 * pixel));
    CHECK_THAT(result.length(2U, 3U), Catch::Matchers::WithinAbs(6, 4 * pixel));
    CHECK(result.length(2U, 7U) == 0.0F);
}

TEST_CASE("A cut draws both sides of a plate thinner than a pixel, whether or not a pixel shows it", "[gpu][viewport]") {
    constexpr float pixel = 2.0F * 3.0F / side;
    constexpr float half = 0.4F;
    const auto place = GENERATE(0.0F, 0.5F);
    const auto shown = [place](const Scene& scene) {
        return scene.named([place, pitch = scene.pitch](float x, float y) {
            return std::abs((x / pitch) - place) < half && 3 * std::abs(y) < 1 ? viewport_identity{.object = 1, .material = 0, .cut = 1} : viewport_identity{};
        });
    };
    const auto result = drawn(
        {.solid = test::meshes::box({.x = pixel * (place - half), .y = -1, .z = -4}, {.x = pixel * (place + half), .y = 1, .z = -2}),
            .pens = {pen(viewport_line_flags_cut, 3U)},
            .levels = {cut},
            .planes = {toward_eye},
            .surfaces = {shown}});
    CAPTURE(place);
    CHECK_THAT(result.length(1U, 3U), Catch::Matchers::WithinAbs(4, 4 * pixel));
}

}
