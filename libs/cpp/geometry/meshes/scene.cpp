#include "scene.h"

#include <embree4/rtcore.h>
#include <oneapi/tbb/parallel_sort.h>

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <Eigen/LU>
#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/shading/primitives.h"
#include "scene.hpp"

namespace geometry::meshes {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto flat_share = 1.0e-5F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Rows {
    std::span<const packed_float3> positions;
    std::span<const std::uint32_t> triangles;
    std::span<const packed_float3> normals;
    std::span<const packed_float2> coordinates;
    std::span<const std::uint32_t> slots;
    std::span<const std::uint32_t> parts;
};

struct Vertex_place {
    std::array<std::uint32_t, 3> bits;
    std::uint32_t vertex;

    auto operator<=>(const Vertex_place&) const = default;
};

struct Half_edge {
    std::array<std::uint32_t, 2> ends;
    std::uint32_t triangle;
    std::uint32_t corner;

    auto operator<=>(const Half_edge&) const = default;
};

struct Sliver {
    std::uint32_t triangle;
    std::uint32_t left;
};

struct Search {
    std::reference_wrapper<const mesh_scene> scene;
    std::reference_wrapper<const std::function<float(std::uint32_t, std::uint32_t, float)>> visit;
    std::uint32_t body;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHAPES]

auto matrix_of(const mesh_frame& frame) -> Eigen::Matrix3f {
    Eigen::Matrix3f linear;
    linear << vector_of(frame.x), vector_of(frame.y), vector_of(frame.z);
    return linear;
}

auto rows_of(const mesh_body& body, const mesh_frame& frame) -> std::optional<Rows> {
    const Eigen::Matrix3f linear = matrix_of(frame);
    const Eigen::Vector3f origin = vector_of(frame.origin);
    const auto corner_count = 3UZ * body.triangle_count;
    const auto positions = elements(body.positions, body.vertex_count);
    const auto triangles = elements(body.triangles, corner_count);
    const bool countable = body.vertex_count < absent && body.triangle_count < absent / 3U && positions && triangles;
    const auto solid = [&] {
        return linear.determinant() != 0.0F && std::ranges::all_of(*positions, [&](packed_float3 position) { return (linear * vector_of(position) + origin).allFinite(); })
               && std::ranges::all_of(*triangles, [&](std::uint32_t vertex) { return vertex < body.vertex_count; });
    };
    const auto stated = [&] {
        return Rows{
            .positions = *positions,
            .triangles = *triangles,
            .normals = wanted(body.normals, corner_count),
            .coordinates = wanted(body.coordinates, corner_count),
            .slots = wanted(body.slots, body.triangle_count),
            .parts = wanted(body.parts, body.triangle_count)
        };
    };
    return countable && linear.allFinite() && origin.allFinite() && solid() ? std::optional{stated()} : std::nullopt;
}

auto part_names(const Shape& shape, const Rows& rows, std::span<const std::uint32_t> welded) -> std::vector<std::uint32_t> {
    Disjoint_sets sets{shape.points.size()};
    std::ranges::for_each(shape.triangles, [&](const std::array<std::uint32_t, 3>& corners) {
        sets.join(corners[0], corners[1]);
        sets.join(corners[0], corners[2]);
    });
    const auto ordered = [](packed_float3 place) static { return std::array{place.x + 0.0F, place.y + 0.0F, place.z + 0.0F}; };
    std::vector<std::array<float, 3>> lowest(shape.points.size(), std::array{INFINITY, INFINITY, INFINITY});
    std::ranges::for_each(std::views::zip(welded, rows.positions), [&](const auto& entry) {
        const auto& [point, position] = entry;
        auto& held = lowest[sets.root(point)];
        held = std::ranges::min(held, ordered(position));
    });
    return shape.triangles | std::views::transform([&](const std::array<std::uint32_t, 3>& corners) {
        const auto name = std::ranges::fold_left(lowest[sets.root(corners[0])], std::uint64_t{}, [](std::uint64_t held, float lane) static { return mixed(held, std::bit_cast<std::uint32_t>(lane)); });
        return static_cast<std::uint32_t>(name >> 32U);
    }) | std::ranges::to<std::vector>();
}

auto weld(Shape& shape, std::span<const packed_float3> positions) -> std::vector<std::uint32_t> {
    std::vector<Vertex_place> places(positions.size());
    each(positions.size(), sites_per_task, {}, [&](std::size_t vertex) {
        const auto bits = [](float lane) static { return std::bit_cast<std::uint32_t>(lane + 0.0F); };
        const auto position = positions[vertex];
        places[vertex] = {.bits = {bits(position.x), bits(position.y), bits(position.z)}, .vertex = static_cast<std::uint32_t>(vertex)};
    });
    oneapi::tbb::parallel_sort(places);
    std::vector<std::uint32_t> held(positions.size());
    std::ranges::for_each(places | std::views::chunk_by([](const Vertex_place& a, const Vertex_place& b) static { return a.bits == b.bits; }),
        [&](const auto& joined) { std::ranges::for_each(joined, [&](const Vertex_place& place) { held[place.vertex] = joined.front().vertex; }); });
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(held.size())), [&](std::uint32_t vertex) {
        const bool first = held[vertex] == vertex;
        held[vertex] = first ? static_cast<std::uint32_t>(shape.vertices.size()) : held[held[vertex]];
        shape.vertices.append_range(std::views::single(vertex) | std::views::take(first ? 1 : 0));
    });
    return held;
}

auto fill(Shape& shape, const Rows& rows, const mesh_frame& frame) -> void {
    const Eigen::Matrix3f linear = matrix_of(frame);
    const Eigen::Matrix3f covariant = linear.inverse().transpose();
    const Eigen::Vector3f origin = vector_of(frame.origin);
    shape.outward = std::copysign(1.0F, linear.determinant());
    const auto welded = weld(shape, rows.positions);
    shape.points.reserve(shape.vertices.size() + 1UZ);
    shape.points.resize(shape.vertices.size());
    std::ranges::for_each(std::views::zip(welded, rows.positions), [&](const auto& entry) {
        const auto& [point, position] = entry;
        shape.points[point] = linear * vector_of(position) + origin;
    });
    shape.bounds = std::ranges::fold_left(shape.points, Eigen::AlignedBox3f{}, [](Eigen::AlignedBox3f box, const Eigen::Vector3f& point) static { return box.extend(point); });
    shape.points.push_back(Eigen::Vector3f::Zero());
    shape.triangles = std::views::indices(rows.triangles.size() / 3UZ) | std::views::transform([&](std::size_t triangle) {
        const auto corners = rows.triangles.subspan(3UZ * triangle).first<3>();
        return std::array{welded[corners[0]], welded[corners[1]], welded[corners[2]]};
    }) | std::ranges::to<std::vector>();
    shape.normals = rows.normals | std::views::transform([&](packed_float3 normal) -> Eigen::Vector3f { return (covariant * vector_of(normal)).stableNormalized(); }) | std::ranges::to<std::vector>();
    shape.coordinates = rows.coordinates | std::views::transform([](packed_float2 place) static { return Eigen::Vector2f{place.x, place.y}; }) | std::ranges::to<std::vector>();
    shape.slots.assign_range(rows.slots);
    shape.parts = rows.parts.empty() ? part_names(shape, rows, welded) : std::vector(std::from_range, rows.parts);
}

auto outcome(RTCDevice _Nonnull device) -> mesh_status {
    const auto error = rtcGetDeviceError(device);
    return error == RTC_ERROR_NONE ? mesh_status_done : error == RTC_ERROR_CANCELLED ? mesh_status_cancelled : error == RTC_ERROR_OUT_OF_MEMORY ? mesh_status_out_of_memory : mesh_status_failed;
}

auto committed(RTCScene _Nonnull tree, Progress progress) -> void {
    rtcSetSceneFlags(tree, RTC_SCENE_FLAG_ROBUST);
    rtcSetSceneBuildQuality(tree, RTC_BUILD_QUALITY_HIGH);
    rtcSetSceneProgressMonitorFunction(
        tree,
        [](void* asked, double done) static {
            const auto& held = *static_cast<const Progress*>(asked);
            held.report(done);
            return !held.stopped();
        },
        &progress);
    rtcCommitScene(tree);
    rtcSetSceneProgressMonitorFunction(tree, nullptr, nullptr);
}

auto prepare(Shape& shape, const Progress& progress) -> mesh_status {
    shape.tree.reset(rtcNewScene(shape.device.get()));
    std::ranges::for_each(shape.triangles.empty() ? std::nullopt : std::optional{std::ref(shape)}, [](const Shape& solid) static {
        const std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>> geometry{rtcNewGeometry(solid.device.get(), RTC_GEOMETRY_TYPE_TRIANGLE)};
        rtcSetSharedGeometryBuffer(geometry.get(), RTC_BUFFER_TYPE_VERTEX, 0U, RTC_FORMAT_FLOAT3, solid.points.data(), 0UZ, sizeof(Eigen::Vector3f), solid.points.size() - 1UZ);
        rtcSetSharedGeometryBuffer(geometry.get(), RTC_BUFFER_TYPE_INDEX, 0U, RTC_FORMAT_UINT3, solid.triangles.data(), 0UZ, sizeof(solid.triangles[0]), solid.triangles.size());
        rtcCommitGeometry(geometry.get());
        rtcAttachGeometry(solid.tree.get(), geometry.get());
    });
    committed(shape.tree.get(), {.cancelled = progress.cancelled});
    return outcome(shape.device.get());
}

auto shaped(std::span<const mesh_body> bodies, const Progress& progress, std::span<std::size_t> refused) -> std::expected<std::vector<std::shared_ptr<const Shape>>, mesh_status> {
    constexpr mesh_frame meters{.x = {.x = 1.0F}, .y = {.y = 1.0F}, .z = {.z = 1.0F}, .origin = {}};
    const auto frame_of = [&](const mesh_body& body) { return body.frame != nullptr ? *body.frame : meters; };
    const auto rows = bodies | std::views::transform([&](const mesh_body& body) { return rows_of(body, frame_of(body)); }) | std::ranges::to<std::vector>();
    const auto rejected = std::ranges::find(rows, false, &std::optional<Rows>::has_value);
    std::ranges::fill(refused, static_cast<std::size_t>(std::distance(rows.begin(), rejected)));
    const auto make = [&] {
        const std::shared_ptr<RTCDeviceTy> device{rtcNewDevice(nullptr), rtcReleaseDevice};
        std::vector<std::shared_ptr<const Shape>> shapes(bodies.size());
        std::vector<mesh_status> built(bodies.size(), mesh_status_done);
        const auto status = each(bodies.size(), 1UZ, progress, [&](std::size_t index) {
            auto shape = std::make_shared<Shape>();
            shape->device = device;
            fill(*shape, *rows[index], frame_of(bodies[index]));
            built[index] = prepare(*shape, progress);
            shapes[index] = std::move(shape);
        });
        const auto failed = std::ranges::find_if_not(built, [](mesh_status held) static { return held == mesh_status_done; });
        const auto last = status != mesh_status_done ? status : failed != built.end() ? *failed : mesh_status_done;
        return last == mesh_status_done ? std::expected<std::vector<std::shared_ptr<const Shape>>, mesh_status>{std::move(shapes)} : std::unexpected{last};
    };
    return rejected != rows.end() ? std::unexpected{mesh_status_invalid} : progress.stopped() ? std::unexpected{mesh_status_cancelled} : make();
}

// --- [PLACEMENTS]

auto placed(const mesh_placement& stated) -> std::optional<Placed> {
    constexpr auto slack = 1.0e-3F;
    const Eigen::Matrix3f turn = matrix_of(stated.frame);
    const Eigen::Vector3f origin = vector_of(stated.frame.origin);
    const bool rigid = turn.allFinite() && origin.allFinite() && (turn.transpose() * turn - Eigen::Matrix3f::Identity()).cwiseAbs().maxCoeff() < slack;
    return rigid ? std::optional{Placed{.shape = stated.shape->held, .turn = turn, .origin = origin, .identity = stated.identity}} : std::nullopt;
}

auto ray_of(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) -> RTCRay {
    return {
        .org_x = origin.x(),
        .org_y = origin.y(),
        .org_z = origin.z(),
        .tnear = 0.0F,
        .dir_x = direction.x(),
        .dir_y = direction.y(),
        .dir_z = direction.z(),
        .time = 0.0F,
        .tfar = reach,
        .mask = absent,
        .id = 0U,
        .flags = 0U
    };
}

auto ray_within(const Placed& body, RTCRayN* ray) -> RTCRay {
    const Eigen::Vector3f origin{RTCRayN_org_x(ray, 1U, 0U), RTCRayN_org_y(ray, 1U, 0U), RTCRayN_org_z(ray, 1U, 0U)};
    const Eigen::Vector3f direction{RTCRayN_dir_x(ray, 1U, 0U), RTCRayN_dir_y(ray, 1U, 0U), RTCRayN_dir_z(ray, 1U, 0U)};
    return ray_of(body.inside(origin), body.turn.transpose() * direction, RTCRayN_tfar(ray, 1U, 0U));
}

auto strike(const RTCIntersectFunctionNArguments* arguments) -> void {
    const auto& body = static_cast<const mesh_scene*>(arguments->geometryUserPtr)->bodies[arguments->primID];
    auto* const ray = RTCRayHitN_RayN(arguments->rayhit, 1U);
    auto* const hit = RTCRayHitN_HitN(arguments->rayhit, 1U);
    RTCRayHit found{.ray = ray_within(body, ray), .hit = {}};
    found.hit.geomID = RTC_INVALID_GEOMETRY_ID;
    rtcIntersect1(body.shape->tree.get(), &found, nullptr);
    std::ranges::for_each(found.hit.geomID != RTC_INVALID_GEOMETRY_ID ? std::optional{found} : std::nullopt, [&](const RTCRayHit& struck) {
        RTCRayN_tfar(ray, 1U, 0U) = struck.ray.tfar;
        RTCHitN_geomID(hit, 1U, 0U) = arguments->primID;
        RTCHitN_primID(hit, 1U, 0U) = struck.hit.primID;
        RTCHitN_u(hit, 1U, 0U) = struck.hit.u;
        RTCHitN_v(hit, 1U, 0U) = struck.hit.v;
    });
}

auto occlude(const RTCOccludedFunctionNArguments* arguments) -> void {
    const auto& body = static_cast<const mesh_scene*>(arguments->geometryUserPtr)->bodies[arguments->primID];
    auto ray = ray_within(body, arguments->ray);
    rtcOccluded1(body.shape->tree.get(), &ray, nullptr);
    RTCRayN_tfar(arguments->ray, 1U, 0U) = ray.tfar;
}

auto enclose(const RTCBoundsFunctionArguments* arguments) -> void {
    const auto& body = static_cast<const mesh_scene*>(arguments->geometryUserPtr)->bodies[arguments->primID];
    const auto& bounds = body.shape->bounds;
    const Eigen::Vector3f center = body.outside(bounds.center());
    const Eigen::Vector3f half = body.turn.cwiseAbs() * (0.5F * bounds.sizes());
    const Eigen::Vector3f low = lifted(center - half, Eigen::Vector3f::Constant(-1.0F));
    const Eigen::Vector3f high = lifted(center + half, Eigen::Vector3f::Constant(1.0F));
    *arguments->bounds_o = {.lower_x = low.x(), .lower_y = low.y(), .lower_z = low.z(), .align0 = 0.0F, .upper_x = high.x(), .upper_y = high.y(), .upper_z = high.z(), .align1 = 0.0F};
}

auto opened(std::span<const mesh_placement> placements, const Progress& progress, std::span<std::size_t> refused) -> std::expected<std::unique_ptr<mesh_scene>, mesh_status> {
    const auto rows = placements | std::views::transform(placed) | std::ranges::to<std::vector>();
    const auto rejected = std::ranges::find(rows, false, &std::optional<Placed>::has_value);
    std::ranges::fill(refused, static_cast<std::size_t>(std::distance(rows.begin(), rejected)));
    auto scene = std::make_unique<mesh_scene>();
    scene->bodies.assign_range(rows | std::views::join);
    const auto build = [&] {
        scene->device.reset(rtcNewDevice(nullptr));
        scene->tree.reset(rtcNewScene(scene->device.get()));
        const std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>> geometry{rtcNewGeometry(scene->device.get(), RTC_GEOMETRY_TYPE_USER)};
        rtcSetGeometryUserPrimitiveCount(geometry.get(), static_cast<unsigned int>(scene->bodies.size()));
        rtcSetGeometryUserData(geometry.get(), scene.get());
        rtcSetGeometryBoundsFunction(geometry.get(), enclose, nullptr);
        rtcSetGeometryIntersectFunction(geometry.get(), strike);
        rtcSetGeometryOccludedFunction(geometry.get(), occlude);
        rtcCommitGeometry(geometry.get());
        rtcAttachGeometry(scene->tree.get(), geometry.get());
        committed(scene->tree.get(), progress);
        return outcome(scene->device.get());
    };
    const auto status = rejected != rows.end() ? mesh_status_invalid : progress.stopped() ? mesh_status_cancelled : build();
    return status == mesh_status_done ? std::expected<std::unique_ptr<mesh_scene>, mesh_status>{std::move(scene)} : std::unexpected{status};
}

// --- [EDGES]

auto edge_normal(const Shape& shape, const Topology& made, std::uint32_t triangle, std::uint32_t corner) -> Eigen::Vector3f {
    const auto between = [&] -> Eigen::Vector3f { return (shape.corner_normal(triangle, corner) + shape.corner_normal(triangle, (corner + 1U) % 3U)).stableNormalized(); };
    return shape.normals.empty() ? made.normals[triangle] : between();
}

auto turned(const Shape& shape, const Topology& made, std::span<const Half_edge> halves) -> Edge {
    const auto& first = halves.front();
    const auto& second = halves.size() > 1UZ ? halves[1] : first;
    const Eigen::Vector3f here = edge_normal(shape, made, first.triangle, first.corner);
    const Eigen::Vector3f there = edge_normal(shape, made, second.triangle, second.corner);
    const Eigen::Vector3f start = shape.points[first.ends[0]];
    const Eigen::Vector3f along = (shape.points[first.ends[1]] - start).stableNormalized();
    const auto inward = [&](const Half_edge& half) -> Eigen::Vector3f {
        const Eigen::Vector3f inside = shape.points[shape.triangles[half.triangle][(half.corner + 2U) % 3U]] - start;
        return inside - along * along.dot(inside);
    };
    const float angle = std::atan2(here.cross(there).norm(), here.dot(there));
    return {
        .ends = first.ends,
        .faces = {first.triangle, halves.size() > 1UZ ? second.triangle : absent},
        .normal = (here + there).stableNormalized(),
        .turn = halves.size() == 2UZ && first.ends[0] != first.ends[1] ? std::copysign(angle, (inward(second) - inward(first)).dot(there - here)) : 0.0F,
        .uses = static_cast<std::uint32_t>(halves.size())
    };
}

auto connected(const Shape& shape) -> Topology {
    const auto count = shape.triangles.size();
    std::vector<Half_edge> halves(3UZ * count);
    Topology made{
        .edges = {},
        .stated = {},
        .sides = std::vector(count, std::array{absent, absent, absent}),
        .normals = std::vector<Eigen::Vector3f>(count),
        .areas = std::vector<float>(count),
        .fan_starts = {},
        .fans = {}
    };
    std::vector<std::uint32_t> longest(count, absent);
    each(count, sites_per_task, {}, [&](std::size_t triangle) {
        const auto& corners = shape.triangles[triangle];
        const Eigen::Matrix3f places = shape.corners(static_cast<std::uint32_t>(triangle));
        const Eigen::Vector3f lengths{(places.col(1) - places.col(0)).norm(), (places.col(2) - places.col(1)).norm(), (places.col(0) - places.col(2)).norm()};
        const Eigen::Vector3f face = shape.face(static_cast<std::uint32_t>(triangle));
        const float size = lengths.maxCoeff();
        const float doubled = face.norm();
        const bool flat = !(doubled > flat_share * size * size);
        made.normals[triangle] = flat ? Eigen::Vector3f::Zero() : Eigen::Vector3f{face / doubled};
        made.areas[triangle] = flat ? 0.0F : 0.5F * doubled;
        longest[triangle] = flat ? static_cast<std::uint32_t>(std::distance(lengths.begin(), std::ranges::max_element(lengths))) : absent;
        std::ranges::for_each(std::views::indices(3U), [&](std::uint32_t corner) {
            const auto [low, high] = std::minmax({corners[corner], corners[(corner + 1U) % 3U]});
            halves[3UZ * triangle + corner] = {.ends = {low, high}, .triangle = static_cast<std::uint32_t>(triangle), .corner = corner};
        });
    });
    oneapi::tbb::parallel_sort(halves);
    const auto groups = halves | std::views::chunk_by([](const Half_edge& a, const Half_edge& b) static { return a.ends == b.ends; }) | std::ranges::to<std::vector>();
    std::ranges::for_each(std::views::zip(std::views::indices(static_cast<std::uint32_t>(groups.size())), groups), [&](const auto& entry) {
        const auto& [index, group] = entry;
        std::ranges::for_each(group, [&](const Half_edge& half) { made.sides[half.triangle][half.corner] = index; });
    });

    const auto beyond = [&](std::uint32_t triangle) -> std::optional<std::uint32_t> {
        const auto side = longest[triangle];
        const auto other = side == absent ? groups.front().end() : std::ranges::find_if(groups[made.sides[triangle][side]], [&](const Half_edge& half) { return half.triangle != triangle; });
        return side != absent && other != groups[made.sides[triangle][side]].end() ? std::optional{other->triangle} : std::nullopt;
    };
    constexpr std::uint32_t most_slivers = 16U;
    std::ranges::for_each(
        std::views::indices(static_cast<std::uint32_t>(count)) | std::views::filter([&](std::uint32_t triangle) { return longest[triangle] != absent; }), [&](std::uint32_t triangle) {
            const auto last = data::outcomes::iterate(Sliver{.triangle = triangle, .left = most_slivers},
                [&](const Sliver& at) { return at.left == 0U ? std::nullopt : beyond(at.triangle).transform([&](std::uint32_t next) { return Sliver{.triangle = next, .left = at.left - 1U}; }); });
            made.normals[triangle] = made.normals[last.triangle];
        });

    made.edges.resize(groups.size());
    each(groups.size(), sites_per_task, {}, [&](std::size_t index) { made.edges[index] = turned(shape, made, groups[index]); });

    made.stated = made.edges
                  | std::views::transform([&](const Edge& edge) { return mesh_edge{.ends = {shape.vertices[edge.ends[0]], shape.vertices[edge.ends[1]]}, .faces = {edge.faces[0], edge.faces[1]}}; })
                  | std::ranges::to<std::vector>();

    made.fan_starts.assign(shape.points.size() + 1UZ, 0U);
    std::ranges::for_each(shape.triangles | std::views::join, [&](std::uint32_t point) { ++made.fan_starts[point + 1U]; });
    std::partial_sum(made.fan_starts.begin(), made.fan_starts.end(), made.fan_starts.begin());
    made.fans.resize(3UZ * count);
    std::vector<std::uint32_t> filled(made.fan_starts.begin(), std::ranges::prev(made.fan_starts.end()));
    std::ranges::for_each(std::views::indices(3UZ * count), [&](std::size_t corner) { made.fans[filled[shape.triangles[corner / 3UZ][corner % 3UZ]]++] = static_cast<std::uint32_t>(corner / 3UZ); });
    return made;
}

// --- [SITES]

auto nearest_weights(const Eigen::Matrix3f& corners, const Eigen::Vector3f& point) -> Eigen::Vector3f {
    const auto along = [&](int from, int to) -> Eigen::Vector3f {
        const Eigen::Vector3f side = corners.col(to) - corners.col(from);
        const float length = side.squaredNorm();
        const float share = length > 0.0F ? std::clamp(side.dot(point - corners.col(from)) / length, 0.0F, 1.0F) : 0.0F;
        return (1.0F - share) * Eigen::Vector3f::Unit(from) + share * Eigen::Vector3f::Unit(to);
    };
    const std::array sides{along(0, 1), along(1, 2), along(2, 0)};
    const auto away = [&](const Eigen::Vector3f& weights) { return (corners * weights - point).squaredNorm(); };
    const Eigen::Vector3f face = (corners.col(1) - corners.col(0)).cross(corners.col(2) - corners.col(0));
    const float doubled = face.squaredNorm();
    const auto part = [&](int from, int to) { return (corners.col(to) - corners.col(from)).cross(point - corners.col(from)).dot(face); };
    const Eigen::Vector3f within{part(1, 2), part(2, 0), part(0, 1)};
    return doubled > 0.0F && within.minCoeff() >= 0.0F ? Eigen::Vector3f{within / within.sum()} : *std::ranges::min_element(sides, {}, away);
}

auto each_triangle(RTCPointQueryFunctionArguments* arguments) -> bool {
    auto& search = *static_cast<Search*>(arguments->userPtr);
    const float radius = search.visit.get()(search.body, arguments->primID, arguments->query->radius);
    const bool shrunk = radius < arguments->query->radius;
    arguments->query->radius = radius;
    return shrunk;
}

auto each_body(RTCPointQueryFunctionArguments* arguments) -> bool {
    auto& search = *static_cast<Search*>(arguments->userPtr);
    const auto& body = search.scene.get().bodies[arguments->primID];
    const Eigen::Vector3f point = body.inside({arguments->query->x, arguments->query->y, arguments->query->z});
    RTCPointQuery query{.x = point.x(), .y = point.y(), .z = point.z(), .time = 0.0F, .radius = arguments->query->radius};
    RTCPointQueryContext context;
    rtcInitPointQueryContext(&context);
    search.body = arguments->primID;
    const bool shrunk = rtcPointQuery(body.shape->tree.get(), &query, &context, each_triangle, &search);
    arguments->query->radius = query.radius;
    return shrunk;
}

}

// --- [GEOMETRY]

auto Shape::corners(std::uint32_t triangle) const -> Eigen::Matrix3f {
    const auto& [first, second, third] = triangles[triangle];
    Eigen::Matrix3f places;
    places << points[first], points[second], points[third];
    return places;
}

auto Shape::face(std::uint32_t triangle) const -> Eigen::Vector3f {
    const Eigen::Matrix3f places = corners(triangle);
    return outward * (places.col(1) - places.col(0)).cross(places.col(2) - places.col(0));
}

auto Shape::corner_normal(std::uint32_t triangle, std::size_t corner) const -> Eigen::Vector3f {
    return normals.empty() ? Eigen::Vector3f{face(triangle).stableNormalized()} : normals[3UZ * triangle + corner];
}

auto Shape::texture_axes(std::uint32_t triangle, const Eigen::Vector3f& out) const -> Eigen::Matrix3f {
    const auto textured = [&] -> Eigen::Matrix3f {
        const Eigen::Matrix3f places = corners(triangle);
        const auto held = std::span{coordinates}.subspan(3UZ * triangle).first<3>();
        Eigen::Matrix<float, 3, 2> sides;
        sides << places.col(1) - places.col(0), places.col(2) - places.col(0);
        Eigen::Matrix2f steps;
        steps << held[1] - held[0], held[2] - held[0];
        Eigen::Matrix2f adjugate;
        adjugate << steps(1, 1), -steps(0, 1), -steps(1, 0), steps(0, 0);
        const Eigen::Matrix<float, 3, 2> rates = std::copysign(1.0F, steps.determinant()) * sides * adjugate;
        const Eigen::Vector3f right = (rates.col(0) - out * out.dot(rates.col(0))).stableNormalized();
        const Eigen::Vector3f rising = rates.col(1) - out * out.dot(rates.col(1));
        Eigen::Matrix3f made;
        made << right.transpose(), (rising - right * right.dot(rising)).stableNormalized().transpose(), out.transpose();
        return made;
    };
    const auto plain = [&] -> Eigen::Matrix3f {
        const Eigen::Vector3f right = out.unitOrthogonal();
        Eigen::Matrix3f made;
        made << right.transpose(), out.cross(right).transpose(), out.transpose();
        return made;
    };
    return coordinates.empty() ? plain() : textured();
}

auto Shape::edges() const -> const Topology& {
    return topology.get([this] { return connected(*this); });
}

auto Surface_point::normal() const -> Eigen::Vector3f {
    const auto& shape = *body.get().shape;
    const auto smooth = [&] -> Eigen::Vector3f {
        return body.get().turn
               * (weights.x() * shape.corner_normal(triangle, 0UZ) + weights.y() * shape.corner_normal(triangle, 1UZ) + weights.z() * shape.corner_normal(triangle, 2UZ)).stableNormalized();
    };
    return shape.normals.empty() ? face() : smooth();
}

auto Surface_point::axes(mesh_space space) const -> Eigen::Matrix3f {
    const Placed& held = body;
    switch (space) {
    case mesh_space_scene:
        return Eigen::Matrix3f::Identity();
    case mesh_space_body:
        return held.turn.transpose();
    case mesh_space_texture:
        return held.shape->texture_axes(triangle, held.turn.transpose() * normal()) * held.turn.transpose();
    }
}

auto Surface_point::part() const -> std::uint32_t {
    const Placed& held = body;
    return static_cast<std::uint32_t>(mixed(held.identity, held.shape->parts[triangle]) >> 32U);
}

}

auto mesh_scene::at(const mesh_site& site) const -> std::optional<geometry::meshes::Surface_point> {
    return site.body < bodies.size() && site.triangle < bodies[site.body].shape->triangles.size()
               ? std::optional<
                     geometry::meshes::Surface_point>{std::in_place, bodies[site.body], site.triangle, Eigen::Vector3f{1.0F - site.weights.x - site.weights.y, site.weights.x, site.weights.y}}
               : std::nullopt;
}

auto mesh_scene::cast(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> std::optional<geometry::meshes::Hit> {
    RTCRayHit struck{.ray = geometry::meshes::ray_of(origin, direction, reach), .hit = {}};
    struck.hit.geomID = RTC_INVALID_GEOMETRY_ID;
    rtcIntersect1(tree.get(), &struck, nullptr);
    const auto& hit = struck.hit;
    return hit.geomID != RTC_INVALID_GEOMETRY_ID
               ? std::optional{geometry::meshes::Hit{.site = {.body = hit.geomID, .triangle = hit.primID, .weights = {.x = hit.u, .y = hit.v}, .coverage = 1.0F}, .distance = struck.ray.tfar}}
               : std::nullopt;
}

auto mesh_scene::blocked(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> bool {
    auto ray = geometry::meshes::ray_of(origin, direction, reach);
    rtcOccluded1(tree.get(), &ray, nullptr);
    return ray.tfar < 0.0F;
}

auto mesh_scene::near(const Eigen::Vector3f& point, float reach, const std::function<float(std::uint32_t, std::uint32_t, float)>& visit) const -> void {
    geometry::meshes::Search search{.scene = *this, .visit = visit, .body = geometry::meshes::absent};
    RTCPointQuery query{.x = point.x(), .y = point.y(), .z = point.z(), .time = 0.0F, .radius = reach};
    RTCPointQueryContext context;
    rtcInitPointQueryContext(&context);
    rtcPointQuery(tree.get(), &query, &context, geometry::meshes::each_body, &search);
}

auto mesh_scene::nearest(const Eigen::Vector3f& point, std::uint32_t body, std::uint32_t except, float reach) const -> std::optional<geometry::meshes::Hit> {
    std::optional<geometry::meshes::Hit> found;
    const auto closer = [&](std::uint32_t index, std::uint32_t triangle, float radius) {
        const Eigen::Matrix3f corners = bodies[index].corners(triangle);
        const Eigen::Vector3f weights = geometry::meshes::nearest_weights(corners, point);
        const float distance = (corners * weights - point).norm();
        const bool nearer = distance <= radius && index != except && (body == geometry::meshes::absent || body == index);
        found = nearer ? std::optional{geometry::meshes::Hit{.site = {.body = index, .triangle = triangle, .weights = {.x = weights.y(), .y = weights.z()}, .coverage = 1.0F}, .distance = distance}}
                       : found;
        return nearer ? distance : radius;
    };
    near(point, reach, std::ref(closer));
    return found;
}

using geometry::meshes::elements;
using geometry::meshes::put;
using geometry::meshes::wanted;

// --- [FAILURES]

extern "C" const char* mesh_status_describe(mesh_status status) noexcept {
    switch (status) {
    case mesh_status_done:
        return "The work is done";
    case mesh_status_invalid:
        return "A row, range or setting lies outside what the call accepts";
    case mesh_status_missing:
        return "The shape states no texture coordinates";
    case mesh_status_out_of_memory:
        return "Memory ran out";
    case mesh_status_cancelled:
        return "The caller abandoned the work";
    case mesh_status_failed:
        return "The ray tracing library failed";
    }
}

// --- [SHAPES]

extern "C" mesh_status mesh_shapes_create(
    const mesh_body* _Nullable bodies, size_t count, const uint32_t* _Nullable cancelled, double* _Nullable share, size_t* _Nullable refused, mesh_shape* _Nullable* _Nullable shapes) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = elements(bodies, count);
        const auto results = elements(shapes, count);
        const auto make = [&] {
            return geometry::meshes::shaped(*rows, {.cancelled = cancelled, .share = share}, wanted(refused, 1UZ))
                .transform([&](const std::vector<std::shared_ptr<const geometry::meshes::Shape>>& made) {
                    auto owned = made | std::views::transform([](const auto& shape) static { return std::make_unique<mesh_shape>(shape); }) | std::ranges::to<std::vector>();
                    std::ranges::transform(owned, results->begin(), [](std::unique_ptr<mesh_shape>& shape) static { return shape.release(); });
                })
                .error_or(mesh_status_done);
        };
        return rows && results ? make() : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_shape_edges_read(const mesh_shape* shape, const mesh_edge* _Nullable* _Nonnull edges, size_t* count, const uint32_t* _Nullable* _Nonnull sides) noexcept {
    return geometry::meshes::boundary([&] {
        const auto& held = shape->held->edges();
        *edges = held.stated.data();
        *count = held.stated.size();
        *sides = held.sides.empty() ? nullptr : held.sides.front().data();
        return mesh_status_done;
    });
}

extern "C" void mesh_shape_destroy(mesh_shape* _Nullable shape) noexcept { const std::unique_ptr<mesh_shape> owned{shape}; }

// --- [SCENES]

extern "C" mesh_status mesh_scene_create(
    const mesh_placement* _Nullable placements, size_t count, const uint32_t* _Nullable cancelled, double* _Nullable share, size_t* _Nullable refused, mesh_scene* _Nullable* _Nonnull scene) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = elements(placements, count);
        return rows ? geometry::meshes::opened(*rows, {.cancelled = cancelled, .share = share}, wanted(refused, 1UZ))
                          .transform([&](std::unique_ptr<mesh_scene> made) { *scene = made.release(); })
                          .error_or(mesh_status_done)
                    : mesh_status_invalid;
    });
}

extern "C" void mesh_scene_destroy(mesh_scene* _Nullable scene) noexcept { const std::unique_ptr<mesh_scene> owned{scene}; }

// --- [SITES]

extern "C" mesh_status mesh_sites_find(
    const mesh_scene* scene, const packed_float3* _Nullable points, size_t count, uint32_t body, uint32_t except, float reach, mesh_site* _Nullable sites, float* _Nullable distances) noexcept {
    return geometry::meshes::boundary([&] {
        const auto places = elements(points, count);
        const auto results = wanted(sites, count);
        const auto lengths = wanted(distances, count);
        const bool stated = (body == geometry::meshes::absent || body < scene->bodies.size()) && reach >= 0.0F;
        const auto find = [&](std::size_t index) {
            const auto found =
                scene->nearest(geometry::meshes::vector_of((*places)[index]), body, except, reach)
                    .value_or(geometry::meshes::Hit{.site = {.body = geometry::meshes::absent, .triangle = 0U, .weights = {}, .coverage = 0.0F}, .distance = std::numeric_limits<float>::max()});
            put(results, index, [&] { return found.site; });
            put(lengths, index, [&] { return found.distance; });
        };
        return places && stated ? geometry::meshes::each(count, geometry::meshes::sites_per_task, {}, find) : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_sites_read(const mesh_scene* scene,
    const mesh_site* _Nullable sites,
    size_t count,
    mesh_space space,
    packed_float4* _Nullable positions,
    metal_packed_float3x3* _Nullable frames,
    uint32_t* _Nullable parts) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = elements(sites, count);
        const auto places = wanted(positions, count);
        const auto axes = wanted(frames, count);
        const auto names = wanted(parts, count);
        const auto read = [&](std::size_t index) {
            const auto& site = (*rows)[index];
            const auto point = scene->at(site);
            put(places, index, [&] {
                const auto placed = point.transform([&](const geometry::meshes::Surface_point& at) -> Eigen::Vector3f { return space == mesh_space_body ? at.within() : at.place(); })
                                        .value_or(Eigen::Vector3f::Zero());
                return packed_float4{placed.x(), placed.y(), placed.z(), point ? site.coverage : 0.0F};
            });
            put(axes, index, [&] {
                const Eigen::Matrix3f held = point.transform([&](const geometry::meshes::Surface_point& at) -> Eigen::Matrix3f { return at.axes(space) * at.axes(mesh_space_texture).transpose(); })
                                                 .value_or(Eigen::Matrix3f::Identity());
                return metal_packed_float3x3{.c0 = geometry::meshes::packed(held.col(0)), .c1 = geometry::meshes::packed(held.col(1)), .c2 = geometry::meshes::packed(held.col(2))};
            });
            put(names, index, [&] { return point.transform(&geometry::meshes::Surface_point::part).value_or(0U); });
        };
        return rows && space != mesh_space_texture ? geometry::meshes::each(count, geometry::meshes::sites_per_task, {}, read) : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_sites_face(const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, packed_float3 up, packed_float3* _Nullable facings) noexcept {
    return geometry::meshes::boundary([&] {
        const Eigen::Vector3f above = geometry::meshes::vector_of(up).stableNormalized();
        const auto faced = [&](const geometry::meshes::Surface_point& point) {
            const Eigen::Vector3f risen = point.axes(mesh_space_texture) * above;
            return packed_float3{.x = -risen.x(), .y = risen.y(), .z = risen.z()};
        };
        return !above.isZero() ? geometry::meshes::measured(*scene, elements(sites, count), elements(facings, count), packed_float3{.x = 0.0F, .y = 0.0F, .z = 1.0F}, faced) : mesh_status_invalid;
    });
}
