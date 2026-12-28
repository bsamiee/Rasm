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

#include "atlas.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "geometry/meshes/interface_digest.h"
#include "graphics/shading/primitives.h"
#include "scene.hpp"
#include "topology.hpp"

namespace geometry::meshes {

namespace {

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::require;

// --- [TYPES] ---------------------------------------------------------------------------

struct Rows {
    std::span<const packed_float3> positions;
    std::span<const std::uint32_t> triangles;
    std::span<const packed_float3> normals;
    std::span<const std::array<float, 2>> coordinates;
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
    std::array<float, 12> frame;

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
            .normals = borrowed(body.normals, corner_count),
            .coordinates = borrowed(lanes(body.coordinates), corner_count),
            .slots = borrowed(body.slots, body.triangle_count),
            .parts = borrowed(body.parts, body.triangle_count)
        };
    };
    return countable && linear.allFinite() && origin.allFinite() && solid() ? std::optional{stated()} : std::nullopt;
}

auto part_names(const Shape& shape, const Progress& progress) -> std::expected<std::vector<std::uint32_t>, mesh_status> {
    Disjoint_sets sets{shape.points.size()};
    std::vector<std::array<float, 3>> lowest(shape.points.size(), std::array{INFINITY, INFINITY, INFINITY});
    const auto join = [&](std::size_t triangle) {
        const auto& corners = shape.triangles[triangle];
        sets.join(corners[0], corners[1]);
        sets.join(corners[0], corners[2]);
    };
    const auto lower = [&](std::size_t point) {
        const Eigen::Vector3f place = (shape.points[point].array() + 0.0F).matrix();
        auto& held = lowest[sets.root(static_cast<std::uint32_t>(point))];
        held = std::ranges::min(held, std::array{place.x(), place.y(), place.z()});
    };
    const auto name = [&](const std::array<std::uint32_t, 3>& corners) {
        const auto digest =
            std::ranges::fold_left(lowest[sets.root(corners[0])], std::uint64_t{}, [](std::uint64_t held, float lane) static { return mixed(held, std::bit_cast<std::uint32_t>(lane)); });
        return static_cast<std::uint32_t>(digest >> 32U);
    };
    return each_in_turn(shape.triangles.size(), progress.part(0.6), join).and_then([&] { return each_in_turn(shape.vertices.size(), progress.part(0.4), lower); }).transform([&] {
        return shape.triangles | std::views::transform(name) | std::ranges::to<std::vector>();
    });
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

auto weld(Shape& shape, std::span<const packed_float3> positions, const Progress& progress) -> std::expected<std::vector<std::uint32_t>, mesh_status> {
    std::vector<Vertex_place> places(positions.size());
    const auto placed = [&](std::size_t vertex) {
        const auto bits = [](float lane) static { return std::bit_cast<std::uint32_t>(lane + 0.0F); };
        const auto position = positions[vertex];
        places[vertex] = {.bits = {bits(position.x), bits(position.y), bits(position.z)}, .vertex = static_cast<std::uint32_t>(vertex)};
    };
    return each(positions.size(), sites_per_task, progress, placed).transform([&] {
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
    });
}

auto fill(Shape& shape, const Rows& rows, const mesh_frame& frame, const Progress& progress) -> std::expected<void, mesh_status> {
    const Eigen::Matrix3f linear = matrix_of(frame);
    const Eigen::Matrix3f covariant = linear.inverse().transpose();
    const Eigen::Vector3f origin = vector_of(frame.origin);
    const auto place = [&](const std::vector<std::uint32_t>& welded) {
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
        return each(shape.triangles.size(), sites_per_task, progress.part(0.4), [&](std::size_t triangle) {
            const auto corners = rows.triangles.subspan(3UZ * triangle).first<3>();
            shape.triangles[triangle] = {welded[corners[0]], welded[corners[1]], welded[corners[2]]};
        });
    };
    const auto face = [&] {
        shape.normals.resize(rows.normals.size());
        return each(rows.normals.size(), sites_per_task, progress.part(0.2), [&](std::size_t corner) { shape.normals[corner] = (covariant * vector_of(rows.normals[corner])).stableNormalized(); });
    };
    shape.outward = std::copysign(1.0F, linear.determinant());
    return weld(shape, rows.positions, progress.part(0.4)).and_then(place).and_then(face).transform([&] {
        shape.coordinates = rows.coordinates | std::views::transform([](const std::array<float, 2>& held) static { return Eigen::Vector2f{held[0], held[1]}; }) | std::ranges::to<std::vector>();
        shape.slots.assign_range(rows.slots);
        shape.parts.assign_range(rows.parts);
    });
}

auto committed(RTCScene _Nonnull tree, RTCDevice _Nonnull device, const Progress& progress) -> std::expected<void, mesh_status> {
    Tree_progress watched{.progress = progress};
    rtcSetSceneFlags(tree, RTC_SCENE_FLAG_ROBUST);
    rtcSetSceneProgressMonitorFunction(tree, [](void* asked, double done) static { return static_cast<Tree_progress*>(asked)->report(done); }, &watched);
    rtcCommitScene(tree);
    rtcSetSceneProgressMonitorFunction(tree, nullptr, nullptr);
    return outcome_of(device);
}

auto solid(const Shape& shape [[clang::lifetimebound]]) -> std::optional<std::reference_wrapper<const Shape>> { return shape.triangles.empty() ? std::nullopt : std::optional{std::cref(shape)}; }

auto prepared(const Rows& rows, const mesh_frame& frame, const std::shared_ptr<RTCDeviceTy>& device, const Progress& progress) -> std::expected<std::shared_ptr<const Shape>, mesh_status> {
    const auto shape = std::make_shared<Shape>();
    const auto grow = [&] {
        shape->device = device;
        shape->tree.reset(rtcNewScene(device.get()));
        std::ranges::for_each(solid(*shape), [](const Shape& held) static {
            const std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>> geometry{rtcNewGeometry(held.device.get(), RTC_GEOMETRY_TYPE_TRIANGLE)};
            rtcSetSharedGeometryBuffer(geometry.get(), RTC_BUFFER_TYPE_VERTEX, 0U, RTC_FORMAT_FLOAT3, held.points.data(), 0UZ, sizeof(Eigen::Vector3f), held.points.size() - 1UZ);
            rtcSetSharedGeometryBuffer(geometry.get(), RTC_BUFFER_TYPE_INDEX, 0U, RTC_FORMAT_UINT3, held.triangles.data(), 0UZ, sizeof(held.triangles[0]), held.triangles.size());
            rtcCommitGeometry(geometry.get());
            rtcAttachGeometry(held.tree.get(), geometry.get());
        });
        return committed(shape->tree.get(), device.get(), progress.part(0.5));
    };
    return fill(*shape, rows, frame, progress.part(0.5)).and_then(grow).transform([&] { return std::shared_ptr<const Shape>{shape}; });
}

auto shaped(std::span<const mesh_body> bodies, const Progress& progress, std::span<std::size_t> refused) -> std::expected<std::vector<std::shared_ptr<const Shape>>, mesh_status> {
    constexpr mesh_frame meters{.x = {.x = 1.0F}, .y = {.y = 1.0F}, .z = {.z = 1.0F}, .origin = {}};
    const auto frame_of = [&](std::size_t index) { return bodies[index].frame != nullptr ? *bodies[index].frame : meters; };
    std::vector<std::optional<Rows>> rows(bodies.size());
    std::vector<Digest> digests(bodies.size());
    each(bodies.size(), 1UZ, [&](std::size_t index) { rows[index] = rows_of(bodies[index], frame_of(index)); });
    const auto rejected = std::ranges::find(rows, false, &std::optional<Rows>::has_value);
    std::ranges::fill(refused, static_cast<std::size_t>(std::distance(rows.begin(), rejected)));
    const auto identify = [&] { return each(bodies.size(), 1UZ, progress.part(0.05), [&](std::size_t index) { digests[index] = digest_of(*rows[index], frame_of(index)); }); };
    const auto make = [&] {
        auto shapes = digests | std::views::transform([](const Digest& digest) static { return living().find(digest); }) | std::ranges::to<std::vector>();
        std::map<Digest, std::size_t> firsts;
        std::ranges::for_each(std::views::indices(bodies.size()), [&](std::size_t index) { firsts.try_emplace(digests[index], index); });
        const auto fresh = firsts | std::views::values | std::views::filter([&](std::size_t index) { return shapes[index] == nullptr; }) | std::ranges::to<std::vector>();
        const auto size = [&](std::size_t index) { return static_cast<double>(bodies[index].vertex_count + bodies[index].triangle_count + 1UZ); };
        const double whole = std::ranges::fold_left(fresh | std::views::transform(size), 0.0, std::plus{});
        const std::shared_ptr<RTCDeviceTy> device{rtcNewDevice(nullptr), rtcReleaseDevice};
        std::vector<std::expected<std::shared_ptr<const Shape>, mesh_status>> built(fresh.size());
        each(fresh.size(), 1UZ, [&](std::size_t place) {
            const auto index = fresh[place];
            built[place] = prepared(*rows[index], frame_of(index), device, progress.part(0.95 * size(index) / whole));
        });
        return data::outcomes::traverse(built).transform([&](const std::vector<std::shared_ptr<const Shape>>& made) {
            std::ranges::for_each(std::views::indices(fresh.size()), [&](std::size_t place) {
                living().keep(digests[fresh[place]], made[place]);
                shapes[fresh[place]] = made[place];
            });
            return digests | std::views::transform([&](const Digest& digest) { return shapes[firsts.find(digest)->second]; }) | std::ranges::to<std::vector>();
        });
    };
    return require(rejected == rows.end(), mesh_status_invalid).and_then(identify).and_then(make);
}

auto corner_areas(const Eigen::Matrix3f& places) -> Eigen::Vector3f {
    const Eigen::Matrix3d corners = places.cast<double>();
    const auto side = [&](int from, int to) -> Eigen::Vector3d { return corners.col(to) - corners.col(from); };
    const double doubled = side(0, 1).cross(side(0, 2)).norm();
    const Eigen::Vector3d spans{side(0, 1).dot(side(0, 2)), side(1, 2).dot(side(1, 0)), side(2, 0).dot(side(2, 1))};
    int widest{};
    const double least = spans.minCoeff(&widest);
    const auto beside = [&](int corner) {
        const int other = 3 - widest - corner;
        const double near = side(corner, widest).squaredNorm();
        return 0.125 * (least < 0.0 ? near * doubled / spans[corner] : (near * spans[other] + side(corner, other).squaredNorm() * least) / doubled);
    };
    const auto shared = [&] -> Eigen::Vector3f {
        const int next = (widest + 1) % 3;
        const int last = (widest + 2) % 3;
        const double first = beside(next);
        const double second = beside(last);
        return (first * Eigen::Vector3d::Unit(next) + second * Eigen::Vector3d::Unit(last) + (0.5 * doubled - first - second) * Eigen::Vector3d::Unit(widest)).cast<float>();
    };
    return doubled > 0.0 ? shared() : Eigen::Vector3f::Zero();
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
    return hit.geomID != RTC_INVALID_GEOMETRY_ID ? std::optional{Hit{.site = {.body = hit.geomID, .triangle = hit.primID, .weights = {hit.u, hit.v}, .coverage = 1.0F}, .distance = found.ray.tfar}}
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
    *arguments->bounds_o = bounds_between(low, high);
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
        return committed(scene->tree.get(), scene->device.get(), progress);
    };
    return require(rejected == rows.end(), mesh_status_invalid).and_then(build).transform([&] { return std::shared_ptr<const Scene>{scene}; });
}

auto stand_of(const Placed& body) -> Stand {
    Stand made{.standing = {.shape = body.shape.get(), .frame = {}}, .bounds = body.bounds()};
    Eigen::Map<Eigen::Matrix<float, 3, 4>>{made.standing.frame.data()} << body.turn, body.origin;
    return made;
}

// --- [SITES]

auto nearest_weights(const Eigen::Matrix3f& corners, const Eigen::Vector3f& point) -> Eigen::Vector3f {
    const Eigen::Vector3f face = (corners.col(1) - corners.col(0)).cross(corners.col(2) - corners.col(0));
    const float doubled = face.squaredNorm();
    const auto part = [&](int from, int to) { return (corners.col(to) - corners.col(from)).cross(point - corners.col(from)).dot(face); };
    const Eigen::Vector3f within{part(1, 2), part(2, 0), part(0, 1)};
    return doubled > 0.0F && within.minCoeff() >= 0.0F ? Eigen::Vector3f{within / within.sum()} : nearest_on_rim<3>(corners, point);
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

auto Shape::mapped(std::uint32_t triangle) const -> Eigen::Matrix<float, 2, 3> {
    const auto held = std::span{coordinates}.subspan(3UZ * triangle).first<3>();
    Eigen::Matrix<float, 2, 3> places;
    places << held[0], held[1], held[2];
    return places;
}

auto Shape::rates(std::uint32_t triangle, const Eigen::Matrix<float, 2, 3>& plane) const -> Rates {
    const Eigen::Matrix3f places = corners(triangle);
    const Eigen::Vector2f first = plane.col(1) - plane.col(0);
    const Eigen::Vector2f second = plane.col(2) - plane.col(0);
    Eigen::Matrix2f adjugate;
    adjugate << second.y(), -second.x(), -first.y(), first.x();
    return {.scaled = (places.rightCols<2>().colwise() - places.col(0)) * adjugate, .determinant = first.x() * second.y() - second.x() * first.y()};
}

auto axes_along(const Eigen::Matrix<float, 3, 2>& ways, const Eigen::Vector3f& out) -> Eigen::Matrix3f {
    const Eigen::Vector3f right = (ways.col(0) - out * out.dot(ways.col(0))).stableNormalized();
    const Eigen::Vector3f rising = ways.col(1) - out * out.dot(ways.col(1));
    Eigen::Matrix3f made;
    made << right.transpose(), (rising - right * right.dot(rising)).stableNormalized().transpose(), out.transpose();
    return made;
}

auto Shape::texture_axes(std::uint32_t triangle, const Eigen::Vector3f& out) const -> Eigen::Matrix3f {
    const auto textured = [&] {
        const auto [scaled, determinant] = rates(triangle, mapped(triangle));
        return axes_along(std::copysign(1.0F, determinant) * scaled, out);
    };
    const auto plain = [&] {
        const Eigen::Vector3f right = out.unitOrthogonal();
        return axes_along((Eigen::Matrix<float, 3, 2>{} << right, out.cross(right)).finished(), out);
    };
    return coordinates.empty() ? plain() : textured();
}

auto Shape::connect(const Progress& progress) const -> std::expected<void, mesh_status> {
    return topology.make(progress, [this](const Progress& part) { return connected(*this, part); });
}

auto Shape::name_parts(const Progress& progress) const -> std::expected<void, mesh_status> {
    return require(!parts.empty(), [&] { return named_parts.make(progress, [this](const Progress& part) { return part_names(*this, part); }); });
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
    const Eigen::Vector3f out = held.shape->normal(triangle, weights);
    return (ways ? axes_along(*ways, out) : held.shape->texture_axes(triangle, out)) * held.turn.transpose();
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

auto outcome_of(RTCDevice _Nonnull device) -> std::expected<void, mesh_status> {
    const auto error = rtcGetDeviceError(device);
    return require(error == RTC_ERROR_NONE, error == RTC_ERROR_CANCELLED ? mesh_status_cancelled : error == RTC_ERROR_OUT_OF_MEMORY ? mesh_status_out_of_memory : mesh_status_failed);
}

auto Scene::at(const mesh_site& site) const -> std::optional<Surface_point> {
    const bool stands = site.body < bodies.size() && site.triangle < bodies[site.body].shape->triangles.size();
    return stands ? std::optional<Surface_point>{Surface_point{.body = bodies[site.body], .triangle = site.triangle, .weights = weights_of(site)}} : std::nullopt;
}

auto Scene::cast(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> std::optional<Hit> { return struck(tree.get(), ray_of(origin, direction, reach)); }

auto Scene::blocked(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> bool {
    auto ray = ray_of(origin, direction, reach);
    rtcOccluded1(tree.get(), &ray, nullptr);
    return ray.tfar < 0.0F;
}

auto Scene::near(const Eigen::Vector3f& point, float reach, const std::function<float(std::uint32_t, std::uint32_t, float)>& visit) const -> void {
    each_near(tree.get(), point, reach, [&](std::uint32_t body, float radius) {
        return each_near(bodies[body].shape->tree.get(), bodies[body].inside(point), radius, [&](std::uint32_t triangle, float held) { return visit(body, triangle, held); });
    });
}

auto Scene::nearest(const Eigen::Vector3f& point, std::uint32_t body, std::uint32_t except, float reach) const -> std::optional<Hit> {
    Hit found{.site = {.body = absent, .triangle = 0U, .weights = {}, .coverage = 0.0F}, .distance = std::numeric_limits<float>::infinity()};
    const auto closer = [&](std::uint32_t index, std::uint32_t triangle, float radius) {
        const Eigen::Matrix3f corners = bodies[index].corners(triangle);
        const Eigen::Vector3f weights = nearest_weights(corners, point);
        const float distance = (corners * weights - point).norm();
        const bool counts = distance <= radius && index != except && (body == absent || body == index);
        const Hit here{.site = {.body = index, .triangle = triangle, .weights = {weights.y(), weights.z()}, .coverage = 1.0F}, .distance = counts ? distance : found.distance};
        found = std::ranges::min(found, here, {}, &Hit::distance);
        return counts ? distance : radius;
    };
    near(point, reach, std::ref(closer));
    return found.site.body != absent ? std::optional{found} : std::nullopt;
}

// --- [INTERFACE]

extern "C" mesh_status mesh_interface_verify(uint64_t digest) noexcept { return digest == meshes_interface_digest ? mesh_status_done : mesh_status_unsupported; }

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
    case mesh_status_unsupported:
        return "The library was built from other headers than its caller";
    }
}

// --- [SHAPES]

extern "C" mesh_status mesh_shapes_create(
    const mesh_body* _Nullable bodies, size_t count, const uint32_t* _Nullable cancelled, double* _Nullable share, size_t* _Nullable refused, mesh_shape* _Nullable* _Nullable shapes) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto make = [&](std::span<const mesh_body> rows, const auto& results) {
            return shaped(rows, progress, borrowed(refused, 1UZ)).transform([&](const std::vector<std::shared_ptr<const Shape>>& made) {
                auto owned = made | std::views::transform([](const auto& shape) static { return std::make_unique<mesh_shape>(shape); }) | std::ranges::to<std::vector>();
                std::ranges::transform(owned, results.begin(), [](std::unique_ptr<mesh_shape>& shape) static { return shape.release(); });
            });
        };
        return build_from(make, elements(bodies, count), elements(shapes, count));
    });
}

extern "C" mesh_status mesh_shape_edges_read(const mesh_shape* shape,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    const mesh_edge* _Nullable* _Nonnull edges,
    size_t* count,
    const uint32_t* _Nullable* _Nonnull sides) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto& held = *shape->held;
        const auto state = [&](const Progress& part) {
            std::vector<mesh_edge> stated(held.edges().edges.size());
            const auto named = [&](std::size_t index) {
                const auto& edge = held.edges().edges[index];
                stated[index] = {.ends = {held.vertices[edge.ends[0]], held.vertices[edge.ends[1]]}, .faces = {edge.faces[0], edge.faces[1]}};
            };
            return each(stated.size(), sites_per_task, part, named).transform([&] { return std::move(stated); });
        };
        return held.connect(progress.part(0.9)).and_then([&] { return held.stated_edges.make(progress.part(0.1), state); }).transform([&] {
            *edges = (*held.stated_edges).data();
            *count = (*held.stated_edges).size();
            *sides = held.edges().sides.empty() ? nullptr : held.edges().sides.front().data();
        });
    });
}

extern "C" mesh_status mesh_shape_areas_read(const mesh_shape* shape, const uint32_t* _Nullable cancelled, double* _Nullable share, packed_float3* _Nullable areas) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto& held = *shape->held;
        return elements(areas, held.triangles.size()).and_then([&](std::span<packed_float3> rows) {
            return each(rows.size(), sites_per_task, progress, [&](std::size_t triangle) { rows[triangle] = packed(corner_areas(held.corners(static_cast<std::uint32_t>(triangle)))); });
        });
    });
}

extern "C" void mesh_shape_destroy(mesh_shape* _Nullable shape) noexcept { const std::unique_ptr<mesh_shape> owned{shape}; }

// --- [SCENES]

extern "C" mesh_status mesh_scene_create(
    const mesh_placement* _Nullable placements, size_t count, const uint32_t* _Nullable cancelled, double* _Nullable share, size_t* _Nullable refused, mesh_scene* _Nullable* _Nonnull scene) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        return elements(placements, count)
            .and_then([&](std::span<const mesh_placement> rows) { return opened(rows, progress, borrowed(refused, 1UZ)); })
            .transform([&](std::shared_ptr<const Scene> made) { *scene = std::make_unique<mesh_scene>(std::move(made)).release(); });
    });
}

extern "C" void mesh_scene_destroy(mesh_scene* _Nullable scene) noexcept { const std::unique_ptr<mesh_scene> owned{scene}; }

// --- [SITES]

extern "C" mesh_status mesh_sites_find(const mesh_scene* scene,
    const packed_float3* _Nullable points,
    size_t count,
    uint32_t body,
    uint32_t except,
    float reach,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_site* _Nullable sites,
    float* _Nullable distances) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto results = borrowed(sites, count);
        const auto lengths = borrowed(distances, count);
        const auto find = [&](std::span<const packed_float3> places) {
            return each(count, sites_per_task, progress, [&](std::size_t index) {
                const auto found = scene->held->nearest(vector_of(places[index]), body, except, reach)
                                       .value_or(Hit{.site = {.body = absent, .triangle = 0U, .weights = {}, .coverage = 0.0F}, .distance = std::numeric_limits<float>::max()});
                put(results, index, [&] { return found.site; });
                put(lengths, index, [&] { return found.distance; });
            });
        };
        return require((body == absent || body < scene->held->bodies.size()) && reach >= 0.0F, mesh_status_invalid).and_then([&] { return elements(points, count); }).and_then(find);
    });
}

extern "C" mesh_status mesh_sites_read(const mesh_places* places,
    mesh_space space,
    packed_float3 up,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    packed_float4* _Nullable positions,
    packed_float4* _Nullable normals,
    packed_float4* _Nullable tangents,
    packed_float4* _Nullable facings,
    uint32_t* _Nullable parts) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const Eigen::Vector3f above = vector_of(up).stableNormalized();
        const auto read = [&](const Places& held) {
            const auto count = held.count();
            const auto points = borrowed(lanes(positions), count);
            const auto outward = borrowed(lanes(normals), count);
            const auto ways = borrowed(lanes(tangents), count);
            const auto falls = borrowed(lanes(facings), count);
            const auto names = borrowed(parts, count);
            const auto name = [](const Shape& shape, const Progress& part) static { return shape.name_parts(part); };
            const auto each_read = [&](std::size_t index, const mesh_site& site, const std::optional<Surface_point>& point) {
                put(points, index, [&] {
                    return point.transform([&](const Surface_point& at) { return packed(space == mesh_space_body ? at.within() : at.place(), site.coverage); }).value_or(std::array<float, 4>{});
                });
                put(outward, index, [&] {
                    return point.transform([&](const Surface_point& at) { return packed(at.axes(space) * at.normal(), site.coverage); }).value_or(std::array{0.0F, 0.0F, 1.0F, 0.0F});
                });
                put(ways, index, [&] {
                    return point
                        .transform([&](const Surface_point& at) {
                            const Eigen::Matrix3f axes = at.axes(space) * at.textured().transpose();
                            return packed(axes.col(0), axes.col(2).cross(axes.col(0)).dot(axes.col(1)) < 0.0F ? -1.0F : 1.0F);
                        })
                        .value_or(std::array{1.0F, 0.0F, 0.0F, 0.0F});
                });
                put(falls, index, [&] {
                    return point
                        .transform([&](const Surface_point& at) {
                            const Eigen::Vector3f risen = at.axes(mesh_space_raster) * above;
                            return std::array{-risen.x(), -risen.y(), risen.z(), site.coverage};
                        })
                        .value_or(std::array{0.0F, 1.0F, 0.0F, 0.0F});
                });
                put(names, index, [&] { return point.transform(&Surface_point::part).value_or(0U); });
            };
            return require(parts == nullptr, [&] { return each_shape(held, progress.part(0.2), name); }).and_then([&] { return each_place(held, progress.part(0.8), each_read); });
        };
        return require(space < mesh_space_raster && (facings == nullptr || !above.isZero()), mesh_status_invalid).and_then([&] { return places_of(*places, false); }).and_then(read);
    });
}

}
