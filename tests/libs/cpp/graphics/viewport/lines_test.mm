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
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/session/session.h"
#include "metal/buffer.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/viewport/bodies.h"
#include "graphics/viewport/lines.h"
#include "graphics/viewport/sections.h"
}

namespace imaging {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr viewport_plane toward_eye{.origin = {.x = 0, .y = 0, .z = -3}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};
constexpr viewport_plane rightward{.origin = {}, .across = {.x = 0, .y = 1, .z = 0}, .up = {.x = 0, .y = 0, .z = 1}};
constexpr std::uint32_t side = 256U;
constexpr float endless = std::numeric_limits<float>::infinity();
constexpr viewport_level cut{.field = viewport_field_distance, .kind = viewport_line_flags_cut, .first = 0, .interval = endless, .count = 1, .cut = 1};
constexpr viewport_level silhouette{.field = viewport_field_facing, .kind = viewport_line_flags_contour, .first = 0, .interval = endless, .count = 1, .cut = 0};

constexpr auto stroked(std::uint32_t row) -> viewport_pen_stroke { return {.stroke = row, .beneath = viewport_none, .beneath_paint = viewport_none, .paint = 0, .paints = 0}; }

constexpr auto pen(std::uint32_t kinds, std::uint32_t visible, std::uint32_t hidden = viewport_none, std::uint32_t within = viewport_none) -> viewport_pen {
    return {.kinds = static_cast<viewport_line_flags>(kinds), .visible = stroked(visible), .hidden = stroked(hidden), .within = stroked(within)};
}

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
    std::function<float(std::uint32_t)> depth{};
    std::function<viewport_identity(std::uint32_t, std::uint32_t)> identity{};
};

struct Drawn {
    viewport_line_counts counts;
    std::vector<viewport_segment> segments;
    std::vector<vector_joint> joints;
    std::vector<float> distances;
    std::vector<vector_ribbon_path> paths;
    std::vector<vector_ribbon> ribbons;

    static auto place(const packed_float3& at) -> simd_float3 { return {at.x, at.y, at.z}; }

    auto joint(const vector_ribbon_path& path, std::uint32_t at) const -> simd_float3 { return place(joints[path.first_joint + (at % path.joint_count)].position); }

    auto length(const vector_ribbon& ribbon) const -> float {
        const auto covered = [&](std::uint32_t piece) {
            const float from = piece == ribbon.start.piece ? ribbon.start.share : 0.0F;
            const float to = piece == ribbon.end.piece ? ribbon.end.share : 1.0F;
            return (to - from) * simd_distance(joint(paths[ribbon.path], piece), joint(paths[ribbon.path], piece + 1U));
        };
        return std::ranges::fold_left(std::views::iota(ribbon.start.piece, ribbon.end.piece + 1U) | std::views::transform(covered), 0.0F, std::plus{});
    }

    auto length(std::uint32_t object, std::uint32_t stroke) const -> float {
        const auto drawn = [=](const vector_ribbon& ribbon) { return ribbon.identity == object && ribbon.stroke == stroke; };
        return std::ranges::fold_left(ribbons | std::views::filter(drawn) | std::views::transform([this](const vector_ribbon& ribbon) { return length(ribbon); }), 0.0F, std::plus{});
    }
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

auto can(std::uint32_t around) -> Model {
    const auto rim = [=](std::uint32_t at) {
        const float turn = 2 * std::numbers::pi_v<float> * static_cast<float>(at / 2U % around) / static_cast<float>(around);
        return packed_float3{.x = std::cos(turn), .y = at % 2U == 0U ? -1.0F : 1.0F, .z = -std::sin(turn)};
    };
    const auto faces = [=](std::uint32_t at) {
        const auto [low, high, next_low, next_high] = std::array{2U * at, (2U * at) + 1U, 2U * ((at + 1U) % around), (2U * ((at + 1U) % around)) + 1U};
        return std::array<std::array<std::uint32_t, 3>, 4>{{{low, next_low, next_high}, {low, next_high, high}, {2U * around, next_low, low}, {(2U * around) + 1U, high, next_high}}};
    };
    Model model{
        .positions = std::views::indices(2U * around) | std::views::transform(rim) | std::ranges::to<std::vector>(),
        .triangles = std::views::indices(around) | std::views::transform(faces) | std::views::join | std::ranges::to<std::vector>()
    };
    model.positions.append_range(std::array{packed_float3{.x = 0, .y = -1, .z = 0}, packed_float3{.x = 0, .y = 1, .z = 0}});
    const auto normal = [&](std::size_t corner) {
        const auto face = corner / 3U % 4U;
        const auto& at = model.positions[model.triangles[corner / 3U][corner % 3U]];
        return face < 2U ? packed_float3{.x = at.x, .y = 0, .z = at.z} : packed_float3{.x = 0, .y = face == 2U ? -1.0F : 1.0F, .z = 0};
    };
    model.normals = std::views::indices(3U * model.triangles.size()) | std::views::transform(normal) | std::ranges::to<std::vector>();
    return model;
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

auto section_of(const Study& study) -> viewport_section {
    viewport_section section{
        .camera =
            {.camera =
                    {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}}},
                        .lens =
                            {.kind = metal_projection_code_rectilinear,
                                .upright = 1,
                                .width = side,
                                .height = side,
                                .across = metal_wrap_mode_code_clamp,
                                .down = metal_wrap_mode_code_clamp,
                                .center = {},
                                .size = {2, 2},
                                .has_distortion = 0,
                                .distortion = {},
                                .sweep = 0,
                                .focal_ratio = 0,
                                .panini = {},
                                .alpha = 0}},
                .depth = {.scale = 1, .offset = 0, .empty = 0, .reciprocal = 1},
                .jitter = {}},
        .planes = {},
        .count = static_cast<std::uint32_t>(study.planes.size()),
        .tolerance = 1e-4F
    };
    std::ranges::copy(study.planes, std::ranges::begin(section.planes));
    return section;
}

auto drawn(const Study& study) -> Drawn {
    const Operation_stage stage{side, side};
    const auto counted = [](const auto& rows) static { return static_cast<std::uint32_t>(rows.size()); };
    const auto net = net_of(study.model.triangles);
    const auto bodies = counted(study.origins);
    constexpr std::uint32_t room = 1U << 17U;
    const viewport_drawing drawing{
        .lines =
            {.bodies = bodies,
                .edges = bodies * counted(net.edges),
                .triangles = bodies * counted(study.model.triangles),
                .vertices = bodies * counted(study.model.positions),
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
                .stations = 0},
        .section = section_of(study),
        .pens = study.pens.data(),
        .levels = study.levels.data(),
        .notched = study.notched ? 1U : 0U,
        .reserved = 0
    };
    const std::array<id<MTLResource>, 5> reached{
        stage.buffer(study.model.positions),
        stage.buffer(study.model.triangles),
        stage.buffer(study.model.normals.empty() ? study.model.positions : study.model.normals),
        stage.buffer(net.edges),
        stage.buffer(net.sides)
    };
    const auto address = [&](std::size_t at) { return static_cast<id<MTLBuffer>>(reached[at]).gpuAddress; };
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
            .fill = viewport_fill_solid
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
    const auto each_body = [&](const auto& row) { return stage.buffer(std::views::indices(bodies) | std::views::transform(row) | std::ranges::to<std::vector>()); };
    const auto room_for = [&]<typename Row>(const Row& row, std::size_t count) { return stage.buffer(std::vector(count, row)); };
    const auto identities = [&] {
        const auto texel = [&](std::uint32_t at) { return viewport_identity_packed(study.identity(at % side, at / side)); };
        const auto texels = std::views::indices(side * side) | std::views::transform(texel) | std::ranges::to<std::vector>();
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG32Uint width:side height:side mipmapped:NO];
        const id<MTLTexture> made = [stage.device newTextureWithDescriptor:descriptor];
        [made replaceRegion:MTLRegionMake2D(0U, 0U, side, side) mipmapLevel:0U withBytes:texels.data() bytesPerRow:side * sizeof(texels.front())];
        return made;
    };
    const auto depth = [&] { return stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{study.depth(x), 0.0F, 0.0F, 0.0F}; }); };
    std::array<graphics_resource, viewport_drawing_role_counts + 1U> resources{};
    resources[viewport_drawing_role_bodies].object = each_body(body);
    resources[viewport_drawing_role_topologies].object = each_body(topology);
    resources[viewport_surface_role_depths].object = study.depth ? depth() : nil;
    resources[viewport_surface_role_identities].object = study.identity ? identities() : nil;
    resources[viewport_drawing_role_segments].object = room_for(viewport_segment{}, room);
    resources[viewport_drawing_role_joints].object = room_for(vector_joint{}, room);
    resources[viewport_drawing_role_distances].object = room_for(0.0F, room);
    resources[viewport_drawing_role_paths].object = room_for(vector_ribbon_path{}, room);
    resources[viewport_drawing_role_ribbons].object = room_for(vector_ribbon{}, room);
    resources[viewport_drawing_role_counts].object = room_for(viewport_line_counts{}, 1U);
    const auto bit = [](std::uint32_t role) static { return 1ULL << role; };
    const graphics_operation operation{
        .planner = reinterpret_cast<scheduling_planner>(viewport_drawing_plan),
        .record = &drawing,
        .request =
            {.width = side,
                .height = side,
                .held = bit(viewport_drawing_role_bodies)
                        | bit(viewport_drawing_role_topologies)
                        | (study.depth ? bit(viewport_surface_role_depths) : 0U)
                        | (study.identity ? bit(viewport_surface_role_identities) : 0U),
                .wanted = bit(viewport_drawing_role_segments)
                          | bit(viewport_drawing_role_joints)
                          | bit(viewport_drawing_role_distances)
                          | bit(viewport_drawing_role_paths)
                          | bit(viewport_drawing_role_ribbons)
                          | bit(viewport_drawing_role_counts)},
        .resources = resources.data(),
        .resource_count = resources.size(),
        .reached = reached.data(),
        .reached_count = reached.size()
    };
    REQUIRE(graphics_session_run(stage.session.get(), &operation, 1U, nullptr, nullptr) == scheduling_status_done);
    const auto read = [&]<typename Row>(viewport_drawing_role role, const Row&, std::size_t count) {
        const auto rows = test::metal::buffer_span<const Row>(static_cast<id<MTLBuffer>>(resources[role].object)).first(count);
        return std::vector<Row>(rows.begin(), rows.end());
    };
    const auto counts = read(viewport_drawing_role_counts, viewport_line_counts{}, 1U).front();
    REQUIRE(counts.drawn > 0U);
    return {
        .counts = counts,
        .segments = read(viewport_drawing_role_segments, viewport_segment{}, counts.segments),
        .joints = read(viewport_drawing_role_joints, vector_joint{}, counts.joints),
        .distances = read(viewport_drawing_role_distances, 0.0F, counts.joints),
        .paths = read(viewport_drawing_role_paths, vector_ribbon_path{}, counts.paths),
        .ribbons = read(viewport_drawing_role_ribbons, vector_ribbon{}, counts.drawn)
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The contour of a smooth ring lies where its surface stands edge-on to the eye, and each line runs all the way round", "[gpu][viewport]") {
    constexpr float radius = 1.5F;
    constexpr float thickness = 0.5F;
    const Study study{.model = ring(radius, thickness), .origins = {{.x = 0, .y = 0, .z = -5}, {.x = 3, .y = 1, .z = -7}}, .pens = {pen(viewport_line_flags_contour, 0U)}, .levels = {silhouette}};
    const auto result = drawn(study);
    std::ranges::for_each(std::views::enumerate(result.segments), [&](const auto& row) {
        const auto& [at, segment] = row;
        const auto point = Drawn::place(segment.start);
        const auto held = point - Drawn::place(study.origins[segment.body]);
        const auto core = radius * simd_normalize(simd_make_float3(held.x, held.y, 0));
        CAPTURE(at, segment.body, point.x, point.y, point.z);
        CHECK_THAT(simd_distance(held, core), Catch::Matchers::WithinAbs(thickness, 0.005));
        CHECK_THAT(simd_dot(simd_normalize(held - core), simd_normalize(-point)), Catch::Matchers::WithinAbs(0, 0.02));
    });
    CHECK(result.ribbons.size() == result.paths.size());
    std::ranges::for_each(result.ribbons, [&](const vector_ribbon& ribbon) {
        const auto& path = result.paths[ribbon.path];
        CAPTURE(ribbon.path, path.joint_count);
        CHECK(path.closed == 1U);
        CHECK(ribbon.start.piece == 0U);
        CHECK(ribbon.start.share == 0.0F);
        CHECK(ribbon.end.piece == path.joint_count - 1U);
        CHECK(ribbon.end.share == 1.0F);
        CHECK(std::ranges::all_of(std::views::indices(path.joint_count), [&](std::uint32_t at) { return simd_distance(result.joint(path, at), result.joint(path, at + 1U)) < 0.15F; }));
    });
}

TEST_CASE("A box draws its outline as one closed line and its other folds one by one", "[gpu][viewport]") {
    const auto mirror = GENERATE(1.0F, -1.0F);
    const auto result = drawn(
        {.model = box(),
            .origins = {{}, {.x = 0, .y = 0, .z = -10}},
            .pens = {pen(viewport_line_flags_contour, 0U), pen(viewport_line_flags_contour | viewport_line_flags_crease, 1U)},
            .mirror = mirror});
    CAPTURE(mirror);
    CHECK(result.paths.size() == 18U);
    CHECK(result.ribbons.size() == 18U);
    std::ranges::for_each(std::views::iota(1U, 3U), [&](std::uint32_t object) {
        CHECK_THAT(result.length(object, 0U), Catch::Matchers::WithinAbs(8, 1e-3));
        CHECK_THAT(result.length(object, 1U), Catch::Matchers::WithinAbs(16, 1e-3));
    });
    std::ranges::for_each(result.segments, [&](const viewport_segment& segment) {
        const auto& path = result.paths[segment.chain];
        CAPTURE(segment.place, segment.pen, path.joint_count);
        CHECK_THAT(segment.turn, Catch::Matchers::WithinAbs(std::numbers::pi / 2, 1e-4));
        CHECK(path.closed == (segment.pen == 0U ? 1U : 0U));
        CHECK(std::ranges::all_of(std::views::indices(path.joint_count), [&](std::uint32_t at) { return result.distances[path.first_joint + at] == 2 * static_cast<float>(at); }));
        CHECK(path.joint_count == (segment.pen == 0U ? 4U : 2U));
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
    const auto result = drawn(
        {.model = box(),
            .origins = {{}, {.x = 0, .y = 0, .z = -10}},
            .pens = {pen(viewport_line_flags_cut, 0U), pen(viewport_line_flags_contour | viewport_line_flags_crease, 1U)},
            .levels = {cut},
            .planes = subject.planes,
            .notched = subject.notched,
            .mirror = mirror});
    CAPTURE(subject.name, mirror);
    CHECK_THAT(result.length(1U, 0U), Catch::Matchers::WithinAbs(subject.cut, 2e-3));
    CHECK(result.length(2U, 0U) == 0.0F);
    CHECK_THAT(result.length(1U, 1U), Catch::Matchers::WithinAbs(subject.left[0], 2e-3));
    CHECK_THAT(result.length(2U, 1U), Catch::Matchers::WithinAbs(subject.left[1], 2e-3));
}

TEST_CASE("Height lines stand at their interval and stop at their count", "[gpu][viewport]") {
    constexpr viewport_plane ground{.origin = {.x = 0, .y = 0, .z = -4}, .across = {.x = 1, .y = 0, .z = 0}, .up = {.x = 0, .y = 1, .z = 0}};
    const auto result = drawn(
        {.model = box(),
            .origins = {{}},
            .pens = {pen(viewport_line_flags_level, 0U)},
            .levels = {{.plane = ground, .field = viewport_field_distance, .kind = viewport_line_flags_level, .first = 0.25F, .interval = 0.5F, .count = 3, .cut = 0}}});
    CHECK(result.paths.size() == 3U);
    CHECK_THAT(result.length(1U, 0U), Catch::Matchers::WithinAbs(24, 1e-3));
    std::ranges::for_each(result.segments, [](const viewport_segment& segment) static {
        CAPTURE(segment.place, segment.step);
        CHECK_THAT(segment.start.z, Catch::Matchers::WithinAbs(-3.75F + (0.5F * static_cast<float>(segment.step)), 1e-5));
    });
}

TEST_CASE("An outline behind a wall changes its stroke where it goes under, and knows how deep it lies", "[gpu][viewport]") {
    constexpr float wall = 1.5F;
    const auto left = GENERATE(true, false);
    const auto result =
        drawn({.model = box(), .origins = {{}}, .pens = {pen(viewport_line_flags_contour, 3U, 5U)}, .depth = [left](std::uint32_t x) { return (x < side / 2U) == left ? 1 / wall : 0.0F; }});
    constexpr double pixel = 2.0 * 2.0 / side;
    CAPTURE(left);
    REQUIRE(result.ribbons.size() == 2U);
    CHECK_THAT(result.length(1U, 3U), Catch::Matchers::WithinAbs(4, 4 * pixel));
    CHECK_THAT(result.length(1U, 5U), Catch::Matchers::WithinAbs(4, 4 * pixel));
    std::ranges::for_each(result.ribbons, [&](const vector_ribbon& ribbon) {
        CAPTURE(ribbon.stroke, ribbon.start.piece, ribbon.end.piece);
        std::ranges::for_each(std::array{ribbon.start, ribbon.end}, [&](const vector_ribbon_end& end) {
            CHECK_THAT(end.values.x, Catch::Matchers::WithinAbs(2, 1e-3));
            CHECK_THAT(end.values.z, Catch::Matchers::WithinAbs(ribbon.stroke == 5U ? 2 - wall : 0, 1e-3));
        });
    });
}

TEST_CASE("The outline of a can runs through its smooth sides and along its rims as one closed line", "[gpu][viewport]") {
    const auto around = GENERATE(12U, 13U, 64U);
    const auto away = GENERATE(0.0F, 0.37F);
    const auto result = drawn({.model = can(around), .origins = {{.x = away, .y = 0, .z = -5}}, .pens = {pen(viewport_line_flags_contour, 0U)}, .levels = {silhouette}});
    CAPTURE(around, away);
    REQUIRE(result.paths.size() == 1U);
    CHECK(result.paths.front().closed == 1U);
    REQUIRE(result.ribbons.size() == 1U);
    const auto sides = std::ranges::count_if(result.segments, [](const viewport_segment& segment) static { return segment.level != viewport_none; });
    CHECK(sides == 4);
}

TEST_CASE("Where two cut solids touch, one of them draws the line, and one material on both sides takes its own stroke", "[gpu][viewport]") {
    const auto alike = GENERATE(false, true);
    const auto shown = [alike](std::uint32_t x, std::uint32_t y) {
        const auto place = [](std::uint32_t at) static { return ((static_cast<float>(at) + 0.5F) * 2 / side - 1) * 3; };
        const bool inside = std::abs(place(x)) < 2 && std::abs(place(y)) < 1;
        const std::uint32_t object = place(x) < 0 ? 1U : 2U;
        return inside ? viewport_identity{.object = object, .material = alike ? 0U : object, .cut = 1} : viewport_identity{};
    };
    const auto result = drawn(
        {.model = box(),
            .origins = {{.x = -1, .y = 0, .z = 0}, {.x = 1, .y = 0, .z = 0}},
            .pens = {pen(viewport_line_flags_cut, 3U, viewport_none, 7U)},
            .levels = {cut},
            .planes = {toward_eye},
            .identity = shown});
    constexpr double pixel = 2.0 * 3.0 / side;
    CAPTURE(alike);
    CHECK_THAT(result.length(1U, 3U), Catch::Matchers::WithinAbs(alike ? 6 : 8, 4 * pixel));
    CHECK_THAT(result.length(1U, 7U), Catch::Matchers::WithinAbs(alike ? 2 : 0, 4 * pixel));
    CHECK_THAT(result.length(2U, 3U), Catch::Matchers::WithinAbs(6, 4 * pixel));
    CHECK(result.length(2U, 7U) == 0.0F);
}

TEST_CASE("A cut draws both sides of a plate thinner than a pixel, whether or not a pixel shows it", "[gpu][viewport]") {
    constexpr float pixel = 2.0F * 3.0F / side;
    constexpr float thickness = 0.8F;
    const auto place = GENERATE(0.0F, 0.5F);
    auto plate = box();
    std::ranges::transform(
        plate.positions, plate.positions.begin(), [place](const packed_float3& at) { return packed_float3{.x = pixel * (place + (0.5F * thickness * at.x)), .y = at.y, .z = at.z}; });
    const auto shown = [place](std::uint32_t x, std::uint32_t y) {
        const auto center = [](std::uint32_t at) static { return static_cast<float>(at) + 0.5F - (side / 2.0F); };
        const bool inside = std::abs(center(x) - place) < thickness / 2 && pixel * std::abs(center(y)) < 1;
        return inside ? viewport_identity{.object = 1, .material = 0, .cut = 1} : viewport_identity{};
    };
    const auto result = drawn({.model = plate, .origins = {{}}, .pens = {pen(viewport_line_flags_cut, 3U)}, .levels = {cut}, .planes = {toward_eye}, .identity = shown});
    CAPTURE(place);
    CHECK_THAT(result.length(1U, 3U), Catch::Matchers::WithinAbs(4, 4 * pixel));
}

}
