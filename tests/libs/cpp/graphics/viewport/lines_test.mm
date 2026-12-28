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
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/imaging/depth/surface.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/viewport/bodies.h"
#include "graphics/viewport/lines.h"
#include "graphics/viewport/sections.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr viewport_plane toward_eye{.origin = {.x = 0, .y = 0, .z = -3}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};
constexpr viewport_plane rightward{.origin = {}, .across = {.x = 0, .y = 1, .z = 0}, .up = {.x = 0, .y = 0, .z = 1}};
constexpr viewport_pen cuts{.kinds = viewport_line_flags_cut};
constexpr viewport_pen contours{.kinds = viewport_line_flags_contour};
constexpr viewport_pen edges{.kinds = static_cast<viewport_line_flags>(viewport_line_flags_contour | viewport_line_flags_crease)};

struct Model {
    std::vector<packed_float3> positions;
    std::vector<std::array<std::uint32_t, 3>> triangles;
    std::vector<packed_float3> normals{};
};

struct Net {
    std::vector<viewport_edge> edges;
    std::vector<std::array<std::uint32_t, 3>> sides;
};

struct Study {
    Model model;
    std::vector<packed_float3> origins;
    std::vector<viewport_pen> pens;
    std::vector<viewport_level> levels{};
    std::vector<viewport_plane> planes{};
    bool notched{};
    float mirror{1};
};

struct Drawn {
    std::vector<viewport_segment> segments;
    std::vector<std::uint32_t> next;

    auto length(std::uint32_t body, std::uint32_t pen) const -> float {
        const auto drawn = [](const viewport_segment& segment) static {
            return simd_distance(place(segment.start), place(segment.end)) * (segment.kept.y - segment.kept.x + segment.kept.w - segment.kept.z);
        };
        const auto held = [=](const viewport_segment& segment) { return segment.body == body && segment.pen == pen; };
        return std::ranges::fold_left(segments | std::views::filter(held) | std::views::transform(drawn), 0.0F, std::plus{});
    }

    auto runs_on(std::uint32_t segment) const -> bool {
        const auto joined = [&](std::uint32_t node) {
            const auto after = next[node];
            return after != viewport_none && next[after ^ 1U] == (node ^ 1U) && simd_distance(left(node), entered(after)) < 1e-4F;
        };
        return joined(2U * segment) && joined((2U * segment) + 1U);
    }

    static auto place(const packed_float3& at) -> simd_float3 { return {at.x, at.y, at.z}; }

private:
    auto left(std::uint32_t node) const -> simd_float3 { return place(node % 2U == 0U ? segments[node / 2U].end : segments[node / 2U].start); }

    auto entered(std::uint32_t node) const -> simd_float3 { return place(node % 2U == 0U ? segments[node / 2U].start : segments[node / 2U].end); }
};

auto box() -> Model {
    return {
        .positions = std::views::indices(8U) | std::views::transform([](std::uint32_t at) static {
            return packed_float3{.x = (at & 1U) != 0U ? 1.0F : -1.0F, .y = (at & 2U) != 0U ? 1.0F : -1.0F, .z = (at & 4U) != 0U ? -2.0F : -4.0F};
        }) | std::ranges::to<std::vector>(),
        .triangles = {{0, 4, 6}, {0, 6, 2}, {1, 3, 7}, {1, 7, 5}, {0, 1, 5}, {0, 5, 4}, {2, 6, 7}, {2, 7, 3}, {0, 2, 3}, {0, 3, 1}, {4, 5, 7}, {4, 7, 6}}
    };
}

auto ring(float radius, float thickness) -> Model {
    constexpr std::uint32_t around = 96U;
    constexpr std::uint32_t across = 48U;
    const auto vertex = [](std::uint32_t u, std::uint32_t v) static { return ((u % around) * across) + (v % across); };
    const auto normal = [](std::uint32_t at) static {
        const float turn = 2 * std::numbers::pi_v<float> * static_cast<float>(at / across) / around;
        const float tilt = 2 * std::numbers::pi_v<float> * static_cast<float>(at % across) / across;
        return packed_float3{.x = std::cos(tilt) * std::cos(turn), .y = std::cos(tilt) * std::sin(turn), .z = std::sin(tilt)};
    };
    const auto position = [=](std::uint32_t at) {
        const float turn = 2 * std::numbers::pi_v<float> * static_cast<float>(at / across) / around;
        const auto outward = normal(at);
        return packed_float3{.x = (radius * std::cos(turn)) + (thickness * outward.x), .y = (radius * std::sin(turn)) + (thickness * outward.y), .z = thickness * outward.z};
    };
    const auto triangle = [=](std::uint32_t at) {
        const std::uint32_t u = at / 2U / across;
        const std::uint32_t v = at / 2U % across;
        return at % 2U == 0U ? std::array{vertex(u, v), vertex(u + 1U, v), vertex(u + 1U, v + 1U)} : std::array{vertex(u, v), vertex(u + 1U, v + 1U), vertex(u, v + 1U)};
    };
    const auto triangles = std::views::indices(2U * around * across) | std::views::transform(triangle) | std::ranges::to<std::vector>();
    return {
        .positions = std::views::indices(around * across) | std::views::transform(position) | std::ranges::to<std::vector>(),
        .triangles = triangles,
        .normals = triangles | std::views::join | std::views::transform(normal) | std::ranges::to<std::vector>()
    };
}

auto net_of(std::span<const std::array<std::uint32_t, 3>> triangles) -> Net {
    const auto ends = [=](std::size_t side) { return std::minmax({triangles[side / 3U][side % 3U], triangles[side / 3U][(side + 1U) % 3U]}); };
    auto order = std::views::indices(3U * triangles.size()) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(order, {}, ends);
    Net net{.edges = {}, .sides = std::vector<std::array<std::uint32_t, 3>>(triangles.size())};
    std::ranges::for_each(order | std::views::chunk_by([&](std::size_t left, std::size_t right) { return ends(left) == ends(right); }), [&](auto uses) {
        const auto [low, high] = ends(uses.front());
        const auto edge = static_cast<std::uint32_t>(net.edges.size());
        std::ranges::for_each(uses, [&](std::size_t side) { net.sides[side / 3U][side % 3U] = edge; });
        net.edges.push_back({.ends = {low, high}, .faces = {static_cast<std::uint32_t>(uses.front() / 3U), uses.size() > 1U ? static_cast<std::uint32_t>(uses[1] / 3U) : viewport_none}});
    });
    return net;
}

auto section_of(const Image& image, const Study& study) -> viewport_section {
    auto camera = Surface{.image = image}.camera();
    camera.lens.kind = metal_projection_code_rectilinear;
    viewport_section section{
        .camera = {.camera = camera, .depth = {.scale = 0.1F, .offset = 0, .empty = 0, .reciprocal = 1}, .jitter = {}},
        .planes = {},
        .count = static_cast<std::uint32_t>(study.planes.size()),
        .tolerance = 1e-4F
    };
    std::ranges::copy(study.planes, std::ranges::begin(section.planes));
    return section;
}

auto drawn(const Image& image, const Study& study) -> Drawn {
    const auto counted = [](const auto& rows) static { return static_cast<std::uint32_t>(rows.size()); };
    const auto net = net_of(study.model.triangles);
    const auto bodies = counted(study.origins);
    const viewport_lines lines{
        .bodies = bodies,
        .triangles = bodies * counted(study.model.triangles),
        .vertices = bodies * counted(study.model.positions),
        .pens = counted(study.pens),
        .capacity = bodies * (counted(net.edges) + (counted(study.levels) * counted(study.model.triangles))),
        .crease = 0.5F
    };
    const auto uploaded = [&](const auto& rows) { return checked(image.gpu.upload(rows)); };
    const std::array<id<MTLBuffer>, 5> resident{
        uploaded(study.model.positions), uploaded(study.model.triangles), uploaded(study.model.normals.empty() ? study.model.positions : study.model.normals), uploaded(net.edges), uploaded(net.sides)
    };
    const auto address = [&](std::size_t at) { return resident[at].gpuAddress; };
    const auto body = [&](std::uint32_t at) {
        return viewport_body{
            .positions = address(0),
            .triangles = address(1),
            .normals = study.model.normals.empty() ? 0U : address(2),
            .slots = 0,
            .materials = 0,
            .parts = 0,
            .x = {.x = study.mirror, .y = 0, .z = 0},
            .y = {.x = 0, .y = 1, .z = 0},
            .z = {.x = 0, .y = 0, .z = 1},
            .origin = study.origins[at],
            .object = at + 1U,
            .material = at + 1U,
            .cut_material = 0,
            .precedence = 0,
            .fill = viewport_fill_solid,
            .reserved = 0
        };
    };
    const auto topology = [&](std::uint32_t at) {
        return viewport_topology{
            .edges = address(3),
            .sides = address(4),
            .marks = 0,
            .attributes = 0,
            .first_edge = at * counted(net.edges),
            .first_triangle = at * counted(study.model.triangles),
            .first_vertex = at * counted(study.model.positions),
            .reserved = 0
        };
    };
    const auto each_body = [&](const auto& row) { return uploaded(std::views::indices(bodies) | std::views::transform(row) | std::ranges::to<std::vector>()); };
    const auto section = image.uniform(section_of(image, study));
    const auto placed = each_body(body);
    const auto topologies = each_body(topology);
    const auto stated = image.uniform(lines);
    const auto pens = uploaded(study.pens);
    const auto used = image.uniform(std::uint32_t{});
    const auto segments = uploaded(std::vector<viewport_segment>(lines.capacity));
    const auto levels = study.levels.empty() ? image.uniform(viewport_level{}) : uploaded(study.levels);
    const auto cells = uploaded(std::vector<viewport_level_cell>(std::max(1UZ, study.levels.size()) * lines.triangles));
    const auto pass = [&](std::string entry, MTLSize grid, const auto&... buffers) {
        const std::array<id<MTLBuffer>, sizeof...(buffers)> bound{buffers...};
        return test::metal::Dispatch{
            .entry = std::move(entry),
            .grid = grid,
            .buffers = std::views::zip_transform(
                           [](NSUInteger index, id<MTLBuffer> buffer) static { return test::metal::Buffer_binding{.index = index, .buffer = buffer}; }, std::views::indices(bound.size()), bound)
                       | std::ranges::to<std::vector>(),
            .indirect_resources = resident | std::ranges::to<std::vector<id<MTLAllocation>>>(),
            .constants = {{.index = viewport_section_constant_notched, .value = study.notched}}
        };
    };
    const Step edged{pass("viewport_edge_lines", MTLSizeMake(bodies * net.edges.size(), 1U, 1U), section, placed, topologies, stated, pens, used, segments)};
    const auto leveled = [&] {
        return Step{pass("viewport_level_lines", MTLSizeMake(lines.triangles, study.levels.size(), 1U), section, placed, topologies, stated, pens, used, segments, levels, cells)};
    };
    const auto found = study.levels.empty() ? std::vector{edged} : std::vector{edged, leveled()};
    checked(image.gpu.run(found));
    const auto total = checked(image.gpu.read<std::uint32_t>(used)).front();
    REQUIRE(total > 0U);
    REQUIRE(total <= lines.capacity);
    const auto junctions = uploaded(std::vector<viewport_junction>(static_cast<std::size_t>(lines.pens) * lines.vertices));
    const auto next = uploaded(std::vector<std::uint32_t>(2UZ * total));
    const std::array<Step, 2> chained{
        pass("viewport_line_joints", MTLSizeMake(total, 1U, 1U), topologies, stated, segments, junctions),
        pass("viewport_line_links", MTLSizeMake(total, 1U, 1U), placed, topologies, stated, segments, junctions, cells, next)
    };
    checked(image.gpu.run(chained));
    return {.segments = checked(image.gpu.read<viewport_segment>(segments)) | std::views::take(total) | std::ranges::to<std::vector>(), .next = checked(image.gpu.read<std::uint32_t>(next))};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The contour of a smooth ring lies where its surface stands edge-on to the eye, in closed lines", "[gpu][viewport]") {
    constexpr float radius = 1.5F;
    constexpr float thickness = 0.5F;
    const Study study{
        .model = ring(radius, thickness),
        .origins = {{.x = 0, .y = 0, .z = -5}, {.x = 3, .y = 1, .z = -6}},
        .pens = {contours},
        .levels = {{.field = viewport_field_facing, .kind = viewport_line_flags_contour, .first = 0, .interval = std::numeric_limits<float>::infinity(), .count = 1, .cut = 0}}
    };
    with_image(1U, 1U, [&](const Image& image) {
        const auto result = drawn(image, study);
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(result.segments.size())), [&](std::uint32_t at) {
            const auto& segment = result.segments[at];
            const auto point = Drawn::place(segment.start);
            const auto held = point - Drawn::place(study.origins[segment.body]);
            const auto core = radius * simd_normalize(simd_make_float3(held.x, held.y, 0));
            CAPTURE(at, segment.body, point.x, point.y, point.z);
            CHECK_THAT(simd_distance(held, core), Catch::Matchers::WithinAbs(thickness, 0.005));
            CHECK_THAT(simd_dot(simd_normalize(held - core), simd_normalize(-point)), Catch::Matchers::WithinAbs(0, 0.02));
            CHECK(result.runs_on(at));
        });
    });
}

TEST_CASE("A box draws its outline as one closed line and its other folds one by one", "[gpu][viewport]") {
    const auto mirror = GENERATE(1.0F, -1.0F);
    const Study study{.model = box(), .origins = {{}, {.x = 0, .y = 0, .z = -10}}, .pens = {contours, edges}, .mirror = mirror};
    with_image(1U, 1U, [&](const Image& image) {
        const auto result = drawn(image, study);
        CAPTURE(mirror);
        std::ranges::for_each(std::views::indices(2U), [&](std::uint32_t body) {
            CHECK_THAT(result.length(body, 0U), Catch::Matchers::WithinAbs(8, 1e-4));
            CHECK_THAT(result.length(body, 1U), Catch::Matchers::WithinAbs(16, 1e-4));
        });
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(result.segments.size())), [&](std::uint32_t at) {
            const auto& segment = result.segments[at];
            CAPTURE(at, segment.place);
            CHECK_THAT(segment.turn, Catch::Matchers::WithinAbs(std::numbers::pi / 2, 1e-4));
            CHECK((segment.pen == 0U ? result.runs_on(at) : result.next[2U * at] == viewport_none && result.next[(2U * at) + 1U] == viewport_none));
        });
    });
}

TEST_CASE("A section keeps of each line what it leaves, and draws its cut around the solid", "[gpu][viewport]") {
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
    const Study study{
        .model = box(),
        .origins = {{}, {.x = 0, .y = 0, .z = -10}},
        .pens = {cuts, edges},
        .levels = {{.field = viewport_field_distance, .kind = viewport_line_flags_cut, .first = 0, .interval = std::numeric_limits<float>::infinity(), .count = 1, .cut = 1}},
        .planes = subject.planes,
        .notched = subject.notched,
        .mirror = mirror
    };
    with_image(1U, 1U, [&](const Image& image) {
        const auto result = drawn(image, study);
        CAPTURE(subject.name, mirror);
        CHECK_THAT(result.length(0U, 0U), Catch::Matchers::WithinAbs(subject.cut, 2e-3));
        CHECK(result.length(1U, 0U) == 0.0F);
        CHECK_THAT(result.length(0U, 1U), Catch::Matchers::WithinAbs(subject.left[0], 2e-3));
        CHECK_THAT(result.length(1U, 1U), Catch::Matchers::WithinAbs(subject.left[1], 2e-3));
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(result.segments.size())), [&](std::uint32_t at) {
            CAPTURE(at, result.segments[at].place);
            CHECK((result.segments[at].pen == 1U || result.runs_on(at)));
        });
    });
}

TEST_CASE("Height lines stand at their interval and stop at their count", "[gpu][viewport]") {
    constexpr viewport_plane ground{.origin = {.x = 0, .y = 0, .z = -4}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};
    const Study study{
        .model = box(),
        .origins = {{}},
        .pens = {{.kinds = viewport_line_flags_level}},
        .levels = {{.plane = ground, .field = viewport_field_distance, .kind = viewport_line_flags_level, .first = 0.25F, .interval = 0.5F, .count = 3, .cut = 0}}
    };
    with_image(1U, 1U, [&](const Image& image) {
        const auto result = drawn(image, study);
        CHECK_THAT(result.length(0U, 0U), Catch::Matchers::WithinAbs(24, 1e-4));
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(result.segments.size())), [&](std::uint32_t at) {
            const auto& segment = result.segments[at];
            CAPTURE(at, segment.step);
            CHECK_THAT(segment.start.z, Catch::Matchers::WithinAbs(-3.75F + (0.5F * static_cast<float>(segment.step)), 1e-5));
            CHECK(result.runs_on(at));
        });
    });
}

}
