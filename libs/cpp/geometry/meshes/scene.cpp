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
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/shading/primitives.h"
#include "scene.hpp"
#include "topology.hpp"

namespace geometry::meshes {

namespace {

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

struct Digest {
    std::array<std::uint64_t, 2> lanes{};

    auto operator<=>(const Digest&) const = default;

    auto with(std::uint64_t word) const -> Digest { return {.lanes = {mixed(lanes[0], word), mixed(lanes[1] ^ 0x5851'F42D'4C95'7F2DU, word)}}; }

    auto with(const Digest& other) const -> Digest { return with(other.lanes[0]).with(other.lanes[1]); }
};

class Living_shapes {
public:
    auto find(const Digest& digest) -> std::shared_ptr<const Shape> {
        const std::scoped_lock held{guard_};
        const auto found = shapes_.find(digest);
        return found != shapes_.end() ? found->second.lock() : nullptr;
    }

    auto keep(const Digest& digest, const std::shared_ptr<const Shape>& shape) -> void {
        const std::scoped_lock held{guard_};
        std::erase_if(shapes_, [](const auto& entry) static { return entry.second.expired(); });
        shapes_.insert_or_assign(digest, shape);
    }

private:
    std::mutex guard_;
    std::map<Digest, std::weak_ptr<const Shape>> shapes_;
};

struct Standing {
    const Shape* _Nonnull shape;
    std::array<std::uint32_t, 12> frame;

    auto operator<=>(const Standing&) const = default;
};

struct Stand {
    Standing standing;
    Eigen::AlignedBox3f bounds;
};

struct Passage {
    float from;
    std::uint32_t left;
    std::optional<Hit> end;
};

struct Search {
    std::reference_wrapper<const Scene> scene;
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

auto part_names(const Shape& shape) -> std::vector<std::uint32_t> {
    Disjoint_sets sets{shape.points.size()};
    std::ranges::for_each(shape.triangles, [&](const std::array<std::uint32_t, 3>& corners) {
        sets.join(corners[0], corners[1]);
        sets.join(corners[0], corners[2]);
    });
    std::vector<std::array<float, 3>> lowest(shape.points.size(), std::array{INFINITY, INFINITY, INFINITY});
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(shape.vertices.size())), [&](std::uint32_t point) {
        const Eigen::Vector3f place = (shape.points[point].array() + 0.0F).matrix();
        auto& held = lowest[sets.root(point)];
        held = std::ranges::min(held, std::array{place.x(), place.y(), place.z()});
    });
    return shape.triangles | std::views::transform([&](const std::array<std::uint32_t, 3>& corners) {
        const auto name = std::ranges::fold_left(lowest[sets.root(corners[0])], std::uint64_t{}, [](std::uint64_t held, float lane) static { return mixed(held, std::bit_cast<std::uint32_t>(lane)); });
        return static_cast<std::uint32_t>(name >> 32U);
    }) | std::ranges::to<std::vector>();
}

// --- [IDENTITY]

template <typename Row>
auto digest_of(std::span<const Row> rows) -> Digest {
    constexpr std::size_t block = 1UZ << 20U;
    const auto bytes = std::as_bytes(rows);
    std::vector<Digest> parts(bytes.size() / block + 1UZ);
    each(parts.size(), 1UZ, [&](std::size_t index) {
        const auto held = bytes.subspan(index * block, std::min(block, bytes.size() - index * block));
        const auto word = [&](std::size_t place) {
            std::array<std::byte, sizeof(std::uint64_t)> lane{};
            std::ranges::copy(held.subspan(place * lane.size(), std::min(lane.size(), held.size() - place * lane.size())), lane.begin());
            return std::bit_cast<std::uint64_t>(lane);
        };
        parts[index] = std::ranges::fold_left(
            std::views::indices((held.size() + sizeof(std::uint64_t) - 1UZ) / sizeof(std::uint64_t)), Digest{}, [&](const Digest& sum, std::size_t place) { return sum.with(word(place)); });
    });
    return std::ranges::fold_left(parts, Digest{}.with(bytes.size()), [](const Digest& sum, const Digest& part) static { return sum.with(part); });
}

auto digest_of(const Rows& rows, const mesh_frame& frame) -> Digest {
    return digest_of(rows.positions)
        .with(digest_of(rows.triangles))
        .with(digest_of(rows.normals))
        .with(digest_of(rows.coordinates))
        .with(digest_of(rows.slots))
        .with(digest_of(rows.parts))
        .with(digest_of(std::span<const mesh_frame>{&frame, 1UZ}));
}

auto living() -> Living_shapes& {
    [[clang::no_destroy]] static Living_shapes held;
    return held;
}

// --- [FILLING]

auto weld(Shape& shape, std::span<const packed_float3> positions) -> std::vector<std::uint32_t> {
    std::vector<Vertex_place> places(positions.size());
    each(positions.size(), sites_per_task, [&](std::size_t vertex) {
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
    shape.points.push_back(Eigen::Vector3f::Zero());
    shape.bounds = std::ranges::fold_left(shape.points | std::views::take(std::max(1Z, std::ssize(shape.points) - 1Z)),
        Eigen::AlignedBox3f{},
        [](Eigen::AlignedBox3f box, const Eigen::Vector3f& point) static { return box.extend(point); });
    shape.triangles.resize(rows.triangles.size() / 3UZ);
    each(shape.triangles.size(), sites_per_task, [&](std::size_t triangle) {
        const auto corners = rows.triangles.subspan(3UZ * triangle).first<3>();
        shape.triangles[triangle] = {welded[corners[0]], welded[corners[1]], welded[corners[2]]};
    });
    shape.normals.resize(rows.normals.size());
    each(rows.normals.size(), sites_per_task, [&](std::size_t corner) { shape.normals[corner] = (covariant * vector_of(rows.normals[corner])).stableNormalized(); });
    shape.coordinates = rows.coordinates | std::views::transform([](packed_float2 place) static { return Eigen::Vector2f{place.x, place.y}; }) | std::ranges::to<std::vector>();
    shape.slots.assign_range(rows.slots);
    shape.parts.assign_range(rows.parts);
}

auto outcome(RTCDevice _Nonnull device) -> mesh_status {
    const auto error = rtcGetDeviceError(device);
    return error == RTC_ERROR_NONE ? mesh_status_done : error == RTC_ERROR_CANCELLED ? mesh_status_cancelled : error == RTC_ERROR_OUT_OF_MEMORY ? mesh_status_out_of_memory : mesh_status_failed;
}

auto committed(RTCScene _Nonnull tree, Progress progress) -> void {
    rtcSetSceneFlags(tree, RTC_SCENE_FLAG_ROBUST);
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

auto solid(const Shape& shape [[clang::lifetimebound]]) -> std::optional<std::reference_wrapper<const Shape>> { return shape.triangles.empty() ? std::nullopt : std::optional{std::cref(shape)}; }

auto prepare(Shape& shape, const Progress& progress) -> mesh_status {
    shape.tree.reset(rtcNewScene(shape.device.get()));
    std::ranges::for_each(solid(shape), [](const Shape& held) static {
        const std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>> geometry{rtcNewGeometry(held.device.get(), RTC_GEOMETRY_TYPE_TRIANGLE)};
        rtcSetSharedGeometryBuffer(geometry.get(), RTC_BUFFER_TYPE_VERTEX, 0U, RTC_FORMAT_FLOAT3, held.points.data(), 0UZ, sizeof(Eigen::Vector3f), held.points.size() - 1UZ);
        rtcSetSharedGeometryBuffer(geometry.get(), RTC_BUFFER_TYPE_INDEX, 0U, RTC_FORMAT_UINT3, held.triangles.data(), 0UZ, sizeof(held.triangles[0]), held.triangles.size());
        rtcCommitGeometry(geometry.get());
        rtcAttachGeometry(held.tree.get(), geometry.get());
    });
    committed(shape.tree.get(), {.cancelled = progress.cancelled});
    return outcome(shape.device.get());
}

auto shaped(std::span<const mesh_body> bodies, const Progress& progress, std::span<std::size_t> refused) -> std::expected<std::vector<std::shared_ptr<const Shape>>, mesh_status> {
    constexpr mesh_frame meters{.x = {.x = 1.0F}, .y = {.y = 1.0F}, .z = {.z = 1.0F}, .origin = {}};
    const auto frame_of = [&](std::size_t index) { return bodies[index].frame != nullptr ? *bodies[index].frame : meters; };
    std::vector<std::optional<Rows>> rows(bodies.size());
    each(bodies.size(), 1UZ, [&](std::size_t index) { rows[index] = rows_of(bodies[index], frame_of(index)); });
    const auto rejected = std::ranges::find(rows, false, &std::optional<Rows>::has_value);
    std::ranges::fill(refused, static_cast<std::size_t>(std::distance(rows.begin(), rejected)));
    const auto make = [&] {
        std::vector<Digest> digests(bodies.size());
        each(bodies.size(), 1UZ, [&](std::size_t index) { digests[index] = digest_of(*rows[index], frame_of(index)); });
        auto shapes = digests | std::views::transform([](const Digest& digest) static { return living().find(digest); }) | std::ranges::to<std::vector>();
        std::map<Digest, std::size_t> firsts;
        std::ranges::for_each(std::views::indices(bodies.size()), [&](std::size_t index) { firsts.try_emplace(digests[index], index); });
        const auto fresh = firsts | std::views::values | std::views::filter([&](std::size_t index) { return shapes[index] == nullptr; }) | std::ranges::to<std::vector>();
        const std::shared_ptr<RTCDeviceTy> device{rtcNewDevice(nullptr), rtcReleaseDevice};
        std::vector<mesh_status> built(fresh.size(), mesh_status_done);
        const auto status = each(fresh.size(), 1UZ, progress, [&](std::size_t place) {
            auto shape = std::make_shared<Shape>();
            shape->device = device;
            fill(*shape, *rows[fresh[place]], frame_of(fresh[place]));
            built[place] = prepare(*shape, progress);
            shapes[fresh[place]] = std::move(shape);
        });
        const auto failed = std::ranges::find_if_not(built, [](mesh_status held) static { return held == mesh_status_done; });
        const auto last = status != mesh_status_done ? status : failed != built.end() ? *failed : mesh_status_done;
        const auto handed = [&] {
            progress.report(1.0);
            std::ranges::for_each(fresh, [&](std::size_t index) { living().keep(digests[index], shapes[index]); });
            return digests | std::views::transform([&](const Digest& digest) { return shapes[firsts.find(digest)->second]; }) | std::ranges::to<std::vector>();
        };
        return last == mesh_status_done ? std::expected<std::vector<std::shared_ptr<const Shape>>, mesh_status>{handed()} : std::unexpected{last};
    };
    return rejected != rows.end() ? std::unexpected{mesh_status_invalid} : progress.stopped() ? std::unexpected{mesh_status_cancelled} : make();
}

// --- [PLACEMENTS]

auto placed(const mesh_placement& stated) -> std::optional<Placed> {
    constexpr auto slack = 1.0e-3F;
    const Eigen::Matrix3f turn = matrix_of(stated.frame);
    const Eigen::Vector3f origin = vector_of(stated.frame.origin);
    const bool rigid = turn.allFinite() && origin.allFinite() && (turn.transpose() * turn - Eigen::Matrix3f::Identity()).cwiseAbs().maxCoeff() < slack;
    const auto straightened = [&] -> Eigen::Matrix3f {
        const Eigen::Vector3f first = turn.col(0).normalized();
        const Eigen::Vector3f second = (turn.col(1) - first * first.dot(turn.col(1))).normalized();
        Eigen::Matrix3f held;
        held << first, second, std::copysign(1.0F, turn.determinant()) * first.cross(second);
        return held;
    };
    return rigid ? std::optional{Placed{.shape = stated.shape->held, .turn = straightened(), .origin = origin, .identity = stated.identity, .shelters = stated.shelters != 0U}} : std::nullopt;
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

auto struck(RTCScene _Nonnull tree, const RTCRay& ray) -> std::optional<Hit> {
    RTCRayHit found{.ray = ray, .hit = {}};
    found.hit.geomID = RTC_INVALID_GEOMETRY_ID;
    rtcIntersect1(tree, &found, nullptr);
    const auto& hit = found.hit;
    return hit.geomID != RTC_INVALID_GEOMETRY_ID
               ? std::optional{Hit{.site = {.body = hit.geomID, .triangle = hit.primID, .weights = {.x = hit.u, .y = hit.v}, .coverage = 1.0F}, .distance = found.ray.tfar}}
               : std::nullopt;
}

auto ray_within(const Placed& body, RTCRayN* ray) -> RTCRay {
    const Eigen::Vector3f origin{RTCRayN_org_x(ray, 1U, 0U), RTCRayN_org_y(ray, 1U, 0U), RTCRayN_org_z(ray, 1U, 0U)};
    const Eigen::Vector3f direction{RTCRayN_dir_x(ray, 1U, 0U), RTCRayN_dir_y(ray, 1U, 0U), RTCRayN_dir_z(ray, 1U, 0U)};
    return ray_of(body.inside(origin), body.turn.transpose() * direction, RTCRayN_tfar(ray, 1U, 0U));
}

auto strike(const RTCIntersectFunctionNArguments* arguments) -> void {
    const auto& body = static_cast<const Scene*>(arguments->geometryUserPtr)->bodies[arguments->primID];
    auto* const ray = RTCRayHitN_RayN(arguments->rayhit, 1U);
    auto* const hit = RTCRayHitN_HitN(arguments->rayhit, 1U);
    std::ranges::for_each(struck(body.shape->tree.get(), ray_within(body, ray)), [&](const Hit& found) {
        RTCRayN_tfar(ray, 1U, 0U) = found.distance;
        RTCHitN_geomID(hit, 1U, 0U) = arguments->primID;
        RTCHitN_primID(hit, 1U, 0U) = found.site.triangle;
        RTCHitN_u(hit, 1U, 0U) = found.site.weights.x;
        RTCHitN_v(hit, 1U, 0U) = found.site.weights.y;
    });
}

auto occlude(const RTCOccludedFunctionNArguments* arguments) -> void {
    const auto& body = static_cast<const Scene*>(arguments->geometryUserPtr)->bodies[arguments->primID];
    auto ray = ray_within(body, arguments->ray);
    rtcOccluded1(body.shape->tree.get(), &ray, nullptr);
    RTCRayN_tfar(arguments->ray, 1U, 0U) = ray.tfar;
}

auto enclose(const RTCBoundsFunctionArguments* arguments) -> void {
    const auto& body = static_cast<const Scene*>(arguments->geometryUserPtr)->bodies[arguments->primID];
    const auto bounds = body.bounds();
    const Eigen::Vector3f low = lifted(bounds.min(), Eigen::Vector3f::Constant(-1.0F));
    const Eigen::Vector3f high = lifted(bounds.max(), Eigen::Vector3f::Constant(1.0F));
    *arguments->bounds_o = {.lower_x = low.x(), .lower_y = low.y(), .lower_z = low.z(), .align0 = 0.0F, .upper_x = high.x(), .upper_y = high.y(), .upper_z = high.z(), .align1 = 0.0F};
}

auto opened(std::span<const mesh_placement> placements, const Progress& progress, std::span<std::size_t> refused) -> std::expected<std::shared_ptr<const Scene>, mesh_status> {
    const auto rows = placements | std::views::transform(placed) | std::ranges::to<std::vector>();
    const auto rejected = std::ranges::find(rows, false, &std::optional<Placed>::has_value);
    std::ranges::fill(refused, static_cast<std::size_t>(std::distance(rows.begin(), rejected)));
    const auto scene = std::make_shared<Scene>();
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
    return status == mesh_status_done ? std::expected<std::shared_ptr<const Scene>, mesh_status>{scene} : std::unexpected{status};
}

auto stand_of(const Placed& body) -> Stand {
    const auto bits = [](float lane) static { return std::bit_cast<std::uint32_t>(lane + 0.0F); };
    const auto& turn = body.turn;
    return {
        .standing =
            {.shape = body.shape.get(),
                .frame =
                    {bits(turn(0, 0)),
                        bits(turn(1, 0)),
                        bits(turn(2, 0)),
                        bits(turn(0, 1)),
                        bits(turn(1, 1)),
                        bits(turn(2, 1)),
                        bits(turn(0, 2)),
                        bits(turn(1, 2)),
                        bits(turn(2, 2)),
                        bits(body.origin.x()),
                        bits(body.origin.y()),
                        bits(body.origin.z())}},
        .bounds = body.bounds()
    };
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

auto Shape::normal(std::uint32_t triangle, const Eigen::Vector3f& weights) const -> Eigen::Vector3f {
    const Eigen::Vector3f smooth = weights.x() * corner_normal(triangle, 0UZ) + weights.y() * corner_normal(triangle, 1UZ) + weights.z() * corner_normal(triangle, 2UZ);
    return normals.empty() || smooth.isZero() ? Eigen::Vector3f{face(triangle).stableNormalized()} : Eigen::Vector3f{smooth.stableNormalized()};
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

auto Shape::part(std::uint32_t triangle) const -> std::uint32_t {
    return parts.empty() ? named_parts.get([this] { return part_names(*this); })[triangle] : parts[triangle];
}

auto Shape::edges() const -> const Topology& {
    return topology.get([this] { return connected(*this); });
}

auto Shape::fan(std::uint32_t point) const -> std::span<const std::uint32_t> {
    return fans.get([this] { return fanned(*this); }).of(point);
}

auto Shape::way_out(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> std::optional<Hit> {
    constexpr std::uint32_t most_entries = 16U;
    const auto next = [&](const Passage& at) -> std::optional<Passage> {
        auto ray = ray_of(origin, direction, reach);
        ray.tnear = at.from;
        return struck(tree.get(), ray).transform([&](const Hit& hit) {
            const bool leaves = face(hit.site.triangle).dot(direction) > 0.0F;
            return Passage{.from = hit.distance + 4.0F * std::numeric_limits<float>::epsilon() * (1.0F + hit.distance), .left = at.left - 1U, .end = leaves ? std::optional{hit} : std::nullopt};
        });
    };
    return data::outcomes::iterate(Passage{.from = 0.0F, .left = most_entries, .end = {}}, [&](const Passage& at) { return at.end || at.left == 0U ? std::nullopt : next(at); }).end;
}

// --- [PLACES]

auto Placed::bounds() const -> Eigen::AlignedBox3f {
    const Eigen::Vector3f center = outside(shape->bounds.center());
    const Eigen::Vector3f half = turn.cwiseAbs() * (0.5F * shape->bounds.sizes());
    return {center - half, center + half};
}

auto Surface_point::textured() const -> Eigen::Matrix3f {
    const Placed& held = body;
    return held.shape->texture_axes(triangle, held.shape->normal(triangle, weights)) * held.turn.transpose();
}

auto Surface_point::axes(mesh_space space) const -> Eigen::Matrix3f {
    switch (space) {
    case mesh_space_scene:
        return Eigen::Matrix3f::Identity();
    case mesh_space_body:
        return body.get().turn.transpose();
    case mesh_space_raster:
        return Eigen::Vector3f{1.0F, -1.0F, 1.0F}.asDiagonal() * textured();
    }
}

auto Surface_point::part() const -> std::uint32_t { return static_cast<std::uint32_t>(mixed(body.get().identity, body.get().shape->part(triangle)) >> 32U); }

// --- [SCENES]

auto moved(const Scene& before, const Scene& after) -> std::vector<Eigen::AlignedBox3f> {
    const auto stands = [](const Scene& scene) static {
        auto held = scene.bodies | std::views::transform(stand_of) | std::ranges::to<std::vector>();
        std::ranges::sort(held, {}, &Stand::standing);
        return held;
    };
    std::vector<Stand> changed;
    std::ranges::set_symmetric_difference(stands(before), stands(after), std::back_inserter(changed), {}, &Stand::standing, &Stand::standing);
    return changed | std::views::transform(&Stand::bounds) | std::ranges::to<std::vector>();
}

auto Scene::at(const mesh_site& site) const -> std::optional<Surface_point> {
    const bool stands = site.body < bodies.size() && site.triangle < bodies[site.body].shape->triangles.size();
    return stands ? std::optional<Surface_point>{std::in_place, bodies[site.body], site.triangle, weights_of(site)} : std::nullopt;
}

auto Scene::cast(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> std::optional<Hit> { return struck(tree.get(), ray_of(origin, direction, reach)); }

auto Scene::blocked(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> bool {
    auto ray = ray_of(origin, direction, reach);
    rtcOccluded1(tree.get(), &ray, nullptr);
    return ray.tfar < 0.0F;
}

auto Scene::near(const Eigen::Vector3f& point, float reach, const std::function<float(std::uint32_t, std::uint32_t, float)>& visit) const -> void {
    Search search{.scene = *this, .visit = visit, .body = absent};
    RTCPointQuery query{.x = point.x(), .y = point.y(), .z = point.z(), .time = 0.0F, .radius = reach};
    RTCPointQueryContext context;
    rtcInitPointQueryContext(&context);
    rtcPointQuery(tree.get(), &query, &context, each_body, &search);
}

auto Scene::nearest(const Eigen::Vector3f& point, std::uint32_t body, std::uint32_t except, float reach) const -> std::optional<Hit> {
    Hit found{.site = {.body = absent, .triangle = 0U, .weights = {}, .coverage = 0.0F}, .distance = std::numeric_limits<float>::infinity()};
    const auto closer = [&](std::uint32_t index, std::uint32_t triangle, float radius) {
        const Eigen::Matrix3f corners = bodies[index].corners(triangle);
        const Eigen::Vector3f weights = nearest_weights(corners, point);
        const float distance = (corners * weights - point).norm();
        const bool counts = distance <= radius && index != except && (body == absent || body == index);
        const Hit here{.site = {.body = index, .triangle = triangle, .weights = {.x = weights.y(), .y = weights.z()}, .coverage = 1.0F}, .distance = counts ? distance : found.distance};
        found = std::ranges::min(found, here, {}, &Hit::distance);
        return counts ? distance : radius;
    };
    near(point, reach, std::ref(closer));
    return found.site.body != absent ? std::optional{found} : std::nullopt;
}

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
        const auto& held = *shape->held;
        const auto& stated = held.stated_edges.get([&] {
            return held.edges().edges | std::views::transform([&](const geometry::meshes::Edge& edge) {
                return mesh_edge{.ends = {held.vertices[edge.ends[0]], held.vertices[edge.ends[1]]}, .faces = {edge.faces[0], edge.faces[1]}};
            }) | std::ranges::to<std::vector>();
        });
        *edges = stated.data();
        *count = stated.size();
        *sides = held.edges().sides.empty() ? nullptr : held.edges().sides.front().data();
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
                          .transform([&](const std::shared_ptr<const geometry::meshes::Scene>& made) { *scene = std::make_unique<mesh_scene>(made).release(); })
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
        const bool stated = (body == geometry::meshes::absent || body < scene->held->bodies.size()) && reach >= 0.0F;
        const auto find = [&](std::size_t index) {
            const auto found =
                scene->held->nearest(geometry::meshes::vector_of((*places)[index]), body, except, reach)
                    .value_or(geometry::meshes::Hit{.site = {.body = geometry::meshes::absent, .triangle = 0U, .weights = {}, .coverage = 0.0F}, .distance = std::numeric_limits<float>::max()});
            put(results, index, [&] { return found.site; });
            put(lengths, index, [&] { return found.distance; });
        };
        return places && stated ? geometry::meshes::each(count, geometry::meshes::sites_per_task, geometry::meshes::Progress{}, find) : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_sites_read(const mesh_scene* scene,
    const mesh_site* _Nullable sites,
    size_t count,
    mesh_space space,
    packed_float4* _Nullable positions,
    packed_float4* _Nullable normals,
    packed_float4* _Nullable tangents,
    uint32_t* _Nullable parts) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = elements(sites, count);
        const auto places = wanted(positions, count);
        const auto facings = wanted(normals, count);
        const auto ways = wanted(tangents, count);
        const auto names = wanted(parts, count);
        const auto read = [&](std::size_t index) {
            const auto& site = (*rows)[index];
            const auto point = scene->held->at(site);
            put(places, index, [&] {
                return point.transform([&](const geometry::meshes::Surface_point& at) { return geometry::meshes::packed(space == mesh_space_body ? at.within() : at.place(), site.coverage); })
                    .value_or(packed_float4{});
            });
            put(facings, index, [&] {
                return point.transform([&](const geometry::meshes::Surface_point& at) { return geometry::meshes::packed(at.axes(space) * at.normal(), site.coverage); })
                    .value_or(packed_float4{0.0F, 0.0F, 1.0F, 0.0F});
            });
            put(ways, index, [&] {
                return point
                    .transform([&](const geometry::meshes::Surface_point& at) {
                        const Eigen::Matrix3f held = at.axes(space) * at.textured().transpose();
                        return geometry::meshes::packed(held.col(0), held.col(2).cross(held.col(0)).dot(held.col(1)) < 0.0F ? -1.0F : 1.0F);
                    })
                    .value_or(packed_float4{1.0F, 0.0F, 0.0F, 0.0F});
            });
            put(names, index, [&] { return point.transform(&geometry::meshes::Surface_point::part).value_or(0U); });
        };
        return rows && space != mesh_space_raster ? geometry::meshes::each(count, geometry::meshes::sites_per_task, geometry::meshes::Progress{}, read) : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_sites_face(const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, packed_float3 up, packed_float4* _Nullable facings) noexcept {
    return geometry::meshes::boundary([&] {
        const Eigen::Vector3f above = geometry::meshes::vector_of(up).stableNormalized();
        const auto rows = elements(sites, count);
        const auto results = elements(facings, count);
        const auto face = [&](std::size_t index) {
            const auto& site = (*rows)[index];
            (*results)[index] = scene->held->at(site)
                                    .transform([&](const geometry::meshes::Surface_point& point) {
                                        const Eigen::Vector3f risen = point.axes(mesh_space_raster) * above;
                                        return packed_float4{-risen.x(), -risen.y(), risen.z(), site.coverage};
                                    })
                                    .value_or(packed_float4{0.0F, 1.0F, 0.0F, 0.0F});
        };
        return rows && results && !above.isZero() ? geometry::meshes::each(count, geometry::meshes::sites_per_task, geometry::meshes::Progress{}, face) : mesh_status_invalid;
    });
}
