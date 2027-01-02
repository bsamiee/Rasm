#include "scene.h"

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
#include <tuple>
#include <utility>
#include <vector>

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <embree4/rtcore_buffer.h>
#include <embree4/rtcore_common.h>
#include <embree4/rtcore_device.h>
#include <embree4/rtcore_geometry.h>
#include <embree4/rtcore_ray.h>
#include <embree4/rtcore_scene.h>
#include <xxhash.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "geometry/meshes/interface_digest.h"

#include "atlas.hxx"
#include "scene.hxx"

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
    mesh_frame frame{};
    std::array<std::uint64_t, 2> digest{};

    auto size() const -> double { return static_cast<double>(positions.size() + triangles.size() + 1UZ); }
};

struct Vertex_place {
    std::array<std::uint32_t, 3> bits;
    std::uint32_t vertex;

    auto operator<=>(const Vertex_place&) const = default;
};

class Living_shapes {
public:
    auto find(const std::array<std::uint64_t, 2>& digest) -> std::shared_ptr<const Shape> {
        const std::scoped_lock held{guard_};
        return cached(digest);
    }

    auto keep(const std::array<std::uint64_t, 2>& digest, std::shared_ptr<const Shape> shape) -> std::shared_ptr<const Shape> {
        const std::scoped_lock held{guard_};
        std::erase_if(shapes_, [](const auto& entry) static { return entry.second.expired(); });
        const auto store = [&] {
            shapes_.insert_or_assign(digest, shape);
            return std::move(shape);
        };
        const auto existing = cached(digest);
        return existing != nullptr ? existing : store();
    }

private:
    auto cached(const std::array<std::uint64_t, 2>& digest) -> std::shared_ptr<const Shape> {
        return data::outcomes::find(shapes_, digest).transform([](const std::weak_ptr<const Shape>& stored) static { return stored.lock(); }).value_or(nullptr);
    }

    std::mutex guard_;
    std::map<std::array<std::uint64_t, 2>, std::weak_ptr<const Shape>> shapes_;
};

struct Preparing {
    std::reference_wrapper<const Rows> rows;
    std::expected<std::shared_ptr<const Shape>, mesh_status> shape;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto matrix_of(const mesh_frame& frame) -> Eigen::Matrix3f { return (Eigen::Matrix3f{} << vector_of(frame.x), vector_of(frame.y), vector_of(frame.z)).finished(); }

auto ray_of(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) -> RTCRay {
    return {.org_x = origin.x(), .org_y = origin.y(), .org_z = origin.z(), .dir_x = direction.x(), .dir_y = direction.y(), .dir_z = direction.z(), .tfar = reach, .mask = absent};
}

auto struck(RTCSceneTy& tree, const RTCRay& ray) -> std::optional<Hit> {
    RTCRayHit found{.ray = ray, .hit = {}};
    found.hit.geomID = RTC_INVALID_GEOMETRY_ID;
    found.hit.instID[0] = RTC_INVALID_GEOMETRY_ID;
    rtcIntersect1(&tree, &found, nullptr);
    const auto& hit = found.hit;
    return hit.geomID != RTC_INVALID_GEOMETRY_ID ? std::optional{Hit{.site = {.body = hit.instID[0], .triangle = hit.primID, .weights = {hit.u, hit.v}, .coverage = 1.0F}, .distance = found.ray.tfar}}
                                                 : std::nullopt;
}

}

// --- [TREES]

auto device() -> RTCDeviceTy& {
    [[clang::no_destroy]] static const std::unique_ptr<RTCDeviceTy, std::constant_wrapper<rtcReleaseDevice>> held{rtcNewDevice(nullptr)};
    return *held;
}

auto device_outcome() -> std::expected<void, mesh_status> {
    const auto error = rtcGetDeviceError(&device());
    return require(error == RTC_ERROR_NONE, error == RTC_ERROR_CANCELLED ? mesh_status_cancelled : error == RTC_ERROR_OUT_OF_MEMORY ? mesh_status_out_of_memory : mesh_status_failed);
}

auto tree_over(std::span<const std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>>> geometries, const Progress& progress)
    -> std::expected<std::unique_ptr<RTCSceneTy, std::constant_wrapper<rtcReleaseScene>>, mesh_status> {
    std::unique_ptr<RTCSceneTy, std::constant_wrapper<rtcReleaseScene>> tree{rtcNewScene(&device())};
    Tree_progress watched{.progress = progress};
    std::ranges::for_each(geometries, [&](const auto& geometry) {
        rtcCommitGeometry(geometry.get());
        rtcAttachGeometry(tree.get(), geometry.get());
    });
    rtcSetSceneFlags(tree.get(), RTC_SCENE_FLAG_ROBUST);
    rtcSetSceneProgressMonitorFunction(tree.get(), [](void* asked, double done) static { return static_cast<Tree_progress*>(asked)->report(done); }, &watched);
    rtcCommitScene(tree.get());
    rtcSetSceneProgressMonitorFunction(tree.get(), nullptr, nullptr);
    return device_outcome().transform([&] { return std::move(tree); });
}

// --- [SHAPES]

namespace {

auto living() -> Living_shapes& {
    [[clang::no_destroy]] static Living_shapes held;
    return held;
}

auto digest_of(const Rows& rows) -> std::array<std::uint64_t, 2> {
    const std::array bytes{
        std::as_bytes(rows.positions),
        std::as_bytes(rows.triangles),
        std::as_bytes(rows.normals),
        std::as_bytes(rows.coordinates),
        std::as_bytes(rows.slots),
        std::as_bytes(rows.parts),
        std::as_bytes(std::span{&rows.frame, 1UZ})
    };
    std::array<XXH128_hash_t, bytes.size()> parts{};
    std::ranges::transform(bytes, parts.begin(), [](std::span<const std::byte> held) static { return XXH3_128bits(held.data(), held.size()); });
    const auto whole = XXH3_128bits(parts.data(), sizeof(parts));
    return {whole.low64, whole.high64};
}

auto rows_of(const mesh_body& body) -> std::optional<Rows> {
    constexpr mesh_frame meters{.x = {.x = 1.0F}, .y = {.y = 1.0F}, .z = {.z = 1.0F}, .origin = {}};
    const bool identity = body.frame == nullptr;
    const mesh_frame frame = borrowed(body.frame).value_or(meters);
    const Eigen::Matrix3f linear = matrix_of(frame);
    const Eigen::Vector3f origin = vector_of(frame.origin);
    const bool bounded = body.vertex_count < absent && body.triangle_count < absent / 3U;
    const auto corner_count = bounded ? 3UZ * body.triangle_count : 0UZ;
    const auto positions = elements(body.positions, body.vertex_count);
    const auto triangles = elements(body.triangles, corner_count);
    const bool countable = bounded && positions && triangles;
    const auto solid = [&] {
        return linear.determinant() != 0.0F
               && std::ranges::all_of(*positions, [&](packed_float3 position) { return (identity ? vector_of(position) : Eigen::Vector3f{linear * vector_of(position) + origin}).allFinite(); })
               && std::ranges::all_of(*triangles, [&](std::uint32_t vertex) { return vertex < body.vertex_count; });
    };
    const auto stated = [&] {
        Rows rows{
            .positions = *positions,
            .triangles = *triangles,
            .normals = borrowed(body.normals, corner_count),
            .coordinates = lanes<2>(body.coordinates, corner_count),
            .slots = borrowed(body.slots, body.triangle_count),
            .parts = borrowed(body.parts, body.triangle_count),
            .frame = frame,
            .digest = {}
        };
        rows.digest = digest_of(rows);
        return rows;
    };
    return countable && linear.allFinite() && origin.allFinite() && solid() ? std::optional{stated()} : std::nullopt;
}

auto prepared(const Rows& rows, const Progress& progress) -> std::expected<std::shared_ptr<const Shape>, mesh_status> {
    const Eigen::Matrix3f linear = matrix_of(rows.frame);
    const Eigen::Matrix3f covariant = linear.inverse().transpose();
    const Eigen::Vector3f origin = vector_of(rows.frame.origin);
    const auto made = std::make_shared<Shape>();
    Shape& shape = *made;
    std::vector<Vertex_place> places(rows.positions.size());
    const auto place = [&](std::size_t vertex) {
        const auto bits = [](float lane) static { return std::bit_cast<std::uint32_t>(lane + 0.0F); };
        const auto position = rows.positions[vertex];
        places[vertex] = {.bits = {bits(position.x), bits(position.y), bits(position.z)}, .vertex = static_cast<std::uint32_t>(vertex)};
        shape.points[vertex] = linear * vector_of(position) + origin;
    };
    const auto weld = [&] {
        sort_range(places);
        shape.bounds = std::ranges::fold_left(
            shape.points | std::views::take(std::max(1Z, std::ssize(places))), Eigen::AlignedBox3f{}, [](Eigen::AlignedBox3f box, const Eigen::Vector3f& point) static { return box.extend(point); });
        const auto fill = [&](const auto& vertex_of) {
            return each(shape.triangles.size(), items_per_task, progress.part(0.4), [&](std::size_t triangle) {
                const auto corners = rows.triangles.subspan(3UZ * triangle).first<3>();
                shape.triangles[triangle] = {vertex_of(corners[0]), vertex_of(corners[1]), vertex_of(corners[2])};
            });
        };
        const auto remap = [&] {
            std::vector<std::uint32_t> welded(places.size());
            std::ranges::for_each(places | std::views::chunk_by([](const Vertex_place& first, const Vertex_place& second) static { return first.bits == second.bits; }),
                [&](const auto& joined) { std::ranges::for_each(joined, [&](const Vertex_place& held) { welded[held.vertex] = joined.front().vertex; }); });
            return fill([&](std::uint32_t vertex) { return welded[vertex]; });
        };
        return std::ranges::adjacent_find(places, {}, &Vertex_place::bits) != places.end() ? remap() : fill(std::identity{});
    };
    const auto turn = [&] {
        return each(rows.normals.size(), items_per_task, progress.part(0.2), [&](std::size_t corner) { shape.normals[corner] = (covariant * vector_of(rows.normals[corner])).stableNormalized(); });
    };
    shape.outward = std::copysign(1.0F, linear.determinant());
    shape.points.resize(places.size() + 1UZ, Eigen::Vector3f::Zero());
    shape.triangles.resize(rows.triangles.size() / 3UZ);
    shape.normals.resize(rows.normals.size());
    shape.coordinates = rows.coordinates | std::views::transform([](const std::array<float, 2>& held) static { return Eigen::Vector2f{held[0], held[1]}; }) | std::ranges::to<std::vector>();
    shape.slots.assign_range(rows.slots);
    shape.parts.assign_range(rows.parts);
    return each(places.size(), items_per_task, progress.part(0.4), place).and_then(weld).and_then(turn).transform([&] { return living().keep(rows.digest, made); });
}

auto shaped(std::span<const mesh_body> bodies, const Progress& progress, std::span<std::size_t> refused) -> std::expected<std::vector<std::shared_ptr<const Shape>>, mesh_status> {
    std::vector<std::optional<Rows>> stated(bodies.size());
    const auto make = [&] {
        auto given = stated | std::views::join;
        std::map<std::array<std::uint64_t, 2>, Preparing> shapes;
        std::ranges::for_each(given, [&](const Rows& rows) { shapes.try_emplace(rows.digest, std::cref(rows), living().find(rows.digest)); });
        const auto fresh =
            shapes | std::views::values | std::views::filter([](const Preparing& held) static { return held.shape == nullptr; }) | std::ranges::to<std::vector<std::reference_wrapper<Preparing>>>();
        constexpr auto size = [](const Preparing& held) static { return held.rows.get().size(); };
        const double whole = std::ranges::fold_left(fresh | std::views::transform(size), 0.0, std::plus{});
        return each(fresh.size(), 1UZ, progress.part(0.0), [&](std::size_t place) {
            auto& held = fresh[place].get();
            held.shape = prepared(held.rows, progress.part(0.95 * size(held) / whole));
        }).and_then([&] { return data::outcomes::traverse(given, [&](const Rows& rows) { return shapes.find(rows.digest)->second.shape; }); });
    };
    return each(bodies.size(), 1UZ, progress.part(0.05), [&](std::size_t index) { stated[index] = rows_of(bodies[index]); })
        .and_then([&] {
            const auto rejected = std::ranges::find(stated, false, &std::optional<Rows>::has_value);
            std::ranges::fill(refused, static_cast<std::size_t>(std::distance(stated.begin(), rejected)));
            return require(rejected == stated.end(), mesh_status_invalid);
        })
        .and_then(make);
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
        const auto& place = lowest[sets.root(corners[0])];
        return static_cast<std::uint32_t>(XXH3_64bits(place.data(), sizeof(place)));
    };
    return each_in_turn(shape.triangles.size(), progress.part(0.6), join).and_then([&] { return each_in_turn(shape.points.size(), progress.part(0.4), lower); }).transform([&] {
        return shape.triangles | std::views::transform(name) | std::ranges::to<std::vector>();
    });
}

auto corner_areas(const Eigen::Matrix3f& places) -> Eigen::Vector3f {
    const Eigen::Matrix3d corners = places.cast<double>();
    const auto side = [&](int from, int into) -> Eigen::Vector3d { return corners.col(into) - corners.col(from); };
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

}

auto Shape::rates(std::uint32_t triangle, const Eigen::Matrix<float, 2, 3>& plane) const -> Rates {
    const Eigen::Matrix3f places = corners(triangle);
    const Eigen::Vector2f first = plane.col(1) - plane.col(0);
    const Eigen::Vector2f second = plane.col(2) - plane.col(0);
    Eigen::Matrix2f adjugate;
    adjugate << second.y(), -second.x(), -first.y(), first.x();
    return {.scaled = (places.rightCols<2>().colwise() - places.col(0)) * adjugate, .determinant = first.x() * second.y() - second.x() * first.y()};
}

auto Shape::normal(std::uint32_t triangle, const Eigen::Vector3f& weights) const -> Eigen::Vector3f {
    const auto first = 3UZ * triangle;
    const auto blended = [&] -> Eigen::Vector3f { return weights.x() * normals[first] + weights.y() * normals[first + 1UZ] + weights.z() * normals[first + 2UZ]; };
    const Eigen::Vector3f smooth = normals.empty() ? Eigen::Vector3f::Zero() : blended();
    return (smooth.isZero() ? face(triangle) : smooth).stableNormalized();
}

auto Shape::connect(const Progress& progress) const -> std::expected<void, mesh_status> {
    return topology.make(progress, [this](const Progress& held) { return connected(*this, held); });
}

auto Shape::grow(const Progress& progress) const -> std::expected<void, mesh_status> {
    return tree.make(progress, [this](const Progress& held) {
        const std::array geometry{std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>>{rtcNewGeometry(&device(), RTC_GEOMETRY_TYPE_TRIANGLE)}};
        rtcSetSharedGeometryBuffer(geometry[0].get(), RTC_BUFFER_TYPE_VERTEX, 0U, RTC_FORMAT_FLOAT3, points.data(), 0UZ, sizeof(points[0]), points.size() - 1UZ);
        rtcSetSharedGeometryBuffer(geometry[0].get(), RTC_BUFFER_TYPE_INDEX, 0U, RTC_FORMAT_UINT3, triangles.data(), 0UZ, sizeof(triangles[0]), triangles.size());
        return tree_over(geometry, held);
    });
}

auto Shape::name_parts(const Progress& progress) const -> std::expected<void, mesh_status> {
    return require(!parts.empty(), [&] { return named_parts.make(progress, [this](const Progress& held) { return part_names(*this, held); }); });
}

auto Shape::way_out(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> std::optional<Hit> {
    struct Passage {
        float from{};
        std::uint32_t left{};
        std::optional<Hit> end;
    };

    constexpr std::uint32_t most_entries = 16U;
    const auto next = [&](const Passage& at) -> std::optional<Passage> {
        auto ray = ray_of(origin, direction, reach);
        ray.tnear = at.from;
        return struck(**tree, ray).transform([&](const Hit& hit) {
            const bool leaves = face(hit.site.triangle).dot(direction) > 0.0F;
            return Passage{.from = hit.distance + 4.0F * std::numeric_limits<float>::epsilon() * (1.0F + hit.distance), .left = at.left - 1U, .end = leaves ? std::optional{hit} : std::nullopt};
        });
    };
    return data::outcomes::iterate(Passage{.from = 0.0F, .left = most_entries, .end = {}}, [&](const Passage& at) { return at.end || at.left == 0U ? std::nullopt : next(at); }).end;
}

// --- [PLACES]

namespace {

auto axes_along(const Eigen::Matrix<float, 3, 2>& ways, const Eigen::Vector3f& out) -> Eigen::Matrix3f {
    const Eigen::Vector3f right = (ways.col(0) - out * out.dot(ways.col(0))).stableNormalized();
    const Eigen::Vector3f rising = ways.col(1) - out * out.dot(ways.col(1));
    return (Eigen::Matrix3f{} << right.transpose(), (rising - right * right.dot(rising)).stableNormalized().transpose(), out.transpose()).finished();
}

auto textured(const Surface_point& point) -> Eigen::Matrix3f {
    const Placed& held = point.body;
    const Shape& shape = *held.shape;
    const Eigen::Vector3f out = shape.normal(point.triangle, point.weights);
    const auto from_uv = [&] {
        const auto [scaled, determinant] = shape.rates(point.triangle, shape.mapped(point.triangle));
        return axes_along(std::copysign(1.0F, determinant) * scaled, out);
    };
    return (point.ways ? axes_along(*point.ways, out) : shape.coordinates.empty() ? axes_along(tangent_basis(out), out) : from_uv()) * held.turn.transpose();
}

}

auto Surface_point::axes(mesh_space space) const -> Eigen::Matrix3f {
    switch (space) {
    case mesh_space_scene:
        return Eigen::Matrix3f::Identity();
    case mesh_space_body:
        return body.get().turn.transpose();
    case mesh_space_raster:
        return Eigen::Vector3f{1.0F, -1.0F, 1.0F}.asDiagonal() * textured(*this);
    }
}

auto Surface_point::part() const -> std::uint32_t {
    const Shape& shape = *body.get().shape;
    const auto held = shape.parts.empty() ? (*shape.named_parts)[triangle] : shape.parts[triangle];
    return static_cast<std::uint32_t>(XXH3_64bits_withSeed(&held, sizeof(held), body.get().identity));
}

// --- [SCENES]

namespace {

auto placed(const mesh_placement& stated) -> std::optional<Placed> {
    constexpr auto slack = 1.0e-3F;
    const Eigen::Matrix3f turn = matrix_of(stated.frame);
    const Eigen::Vector3f origin = vector_of(stated.frame.origin);
    const bool rigid = turn.allFinite() && origin.allFinite() && (turn.transpose() * turn - Eigen::Matrix3f::Identity()).cwiseAbs().maxCoeff() < slack;
    const auto straightened = [&] -> Eigen::Matrix3f {
        const Eigen::Vector3f first = turn.col(0).normalized();
        const Eigen::Vector3f second = (turn.col(1) - first * first.dot(turn.col(1))).normalized();
        return (Eigen::Matrix3f{} << first, second, std::copysign(1.0F, turn.determinant()) * first.cross(second)).finished();
    };
    return rigid ? std::optional{Placed{.shape = stated.shape->held, .turn = straightened(), .origin = origin, .identity = stated.identity, .shelters = stated.shelters != 0U}} : std::nullopt;
}

auto instance_of(const Placed& body) -> std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>> {
    const Eigen::Matrix<float, 3, 4> frame = body.frame();
    std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>> made{rtcNewGeometry(&device(), RTC_GEOMETRY_TYPE_INSTANCE)};
    rtcSetGeometryInstancedScene(made.get(), (*body.shape->tree).get());
    rtcSetGeometryTransform(made.get(), 0U, RTC_FORMAT_FLOAT3X4_COLUMN_MAJOR, frame.data());
    return made;
}

auto opened(std::span<const mesh_placement> placements, const Progress& progress, std::span<std::size_t> refused) -> std::expected<std::shared_ptr<const Scene>, mesh_status> {
    const auto rows = placements | std::views::transform(placed) | std::ranges::to<std::vector>();
    const auto rejected = std::ranges::find(rows, false, &std::optional<Placed>::has_value);
    const auto scene = std::make_shared<Scene>();
    const auto grow = [&] {
        scene->bodies.assign_range(rows | std::views::join);
        auto shapes = scene->bodies | std::views::transform(&Placed::shape) | std::ranges::to<std::vector>();
        deduplicate(shapes);
        std::vector<std::expected<void, mesh_status>> grown(shapes.size());
        return each(shapes.size(), 1UZ, progress.part(0.0), [&](std::size_t index) { grown[index] = shapes[index]->grow(progress.part(0.8 / static_cast<double>(shapes.size()))); }).and_then([&] {
            return data::outcomes::each(grown);
        });
    };
    std::ranges::fill(refused, static_cast<std::size_t>(std::distance(rows.begin(), rejected)));
    return require(rejected == rows.end(), mesh_status_invalid)
        .and_then(grow)
        .and_then([&] { return tree_over(scene->bodies | std::views::transform(instance_of) | std::ranges::to<std::vector>(), progress.part(0.2)); })
        .transform([&](auto tree) {
            scene->tree = std::move(tree);
            return std::shared_ptr<const Scene>{scene};
        });
}

auto nearest_weights(const Eigen::Matrix3f& corners, const Eigen::Vector3f& point) -> Eigen::Vector3f {
    const Eigen::Vector3f face = (corners.col(1) - corners.col(0)).cross(corners.col(2) - corners.col(0));
    const float doubled = face.squaredNorm();
    const auto part = [&](int from, int into) { return (corners.col(into) - corners.col(from)).cross(point - corners.col(from)).dot(face); };
    const Eigen::Vector3f within{part(1, 2), part(2, 0), part(0, 1)};
    return doubled > 0.0F && within.minCoeff() >= 0.0F ? Eigen::Vector3f{within / within.sum()} : nearest_on_rim<3>(corners, point);
}

}

auto moved(const Scene& before, const Scene& after) -> std::vector<Eigen::AlignedBox3f> {
    struct Stand {
        const Shape* _Nullable shape{};
        std::array<float, 12> frame{};
        Eigen::AlignedBox3f bounds;
    };

    constexpr auto standing = [](const Stand& held) static { return std::tie(held.shape, held.frame); };
    const auto stands = [&](const Scene& scene) {
        auto held = scene.bodies | std::views::transform([](const Placed& body) static {
            const Eigen::Vector3f center = body.outside(body.shape->bounds.center());
            const Eigen::Vector3f half = body.turn.cwiseAbs() * (0.5F * body.shape->bounds.sizes());
            Stand made{.shape = body.shape.get(), .frame = {}, .bounds = {center - half, center + half}};
            Eigen::Map<Eigen::Matrix<float, 3, 4>>{made.frame.data()} = body.frame();
            return made;
        }) | std::ranges::to<std::vector>();
        std::ranges::sort(held, {}, standing);
        return held;
    };
    std::vector<Stand> changed;
    std::ranges::set_symmetric_difference(stands(before), stands(after), std::back_inserter(changed), {}, standing, standing);
    return changed | std::views::transform(&Stand::bounds) | std::ranges::to<std::vector>();
}

auto Scene::at(const mesh_site& site) const -> std::optional<Surface_point> {
    const bool stands = site.body < bodies.size() && site.triangle < bodies[site.body].shape->triangles.size();
    return stands ? std::optional<Surface_point>{Surface_point{.body = bodies[site.body], .triangle = site.triangle, .weights = weights_of(site)}} : std::nullopt;
}

auto Scene::cast(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> std::optional<Hit> { return struck(*tree, ray_of(origin, direction, reach)); }

auto Scene::blocked(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> bool {
    auto ray = ray_of(origin, direction, reach);
    rtcOccluded1(tree.get(), &ray, nullptr);
    return ray.tfar < 0.0F;
}

auto Scene::nearest(const Eigen::Vector3f& point, std::uint32_t body, std::uint32_t except, float reach) const -> std::optional<Hit> {
    const auto closest = [&](RTCSceneTy& target, const Eigen::Vector3f& query, const auto& corners_at) -> std::optional<Hit> {
        Hit found{.site = nowhere, .distance = std::numeric_limits<float>::infinity()};
        each_near(target, query, reach, [&](std::uint32_t index, std::uint32_t triangle, float radius) {
            return std::invoke(corners_at, index, triangle)
                .and_then([&](const Eigen::Matrix3f& places) -> std::optional<Hit> {
                    const Eigen::Vector3f weights = nearest_weights(places, query);
                    const float distance = (places * weights - query).norm();
                    return distance <= radius ? std::optional{Hit{
                                                    .site = {.body = body == absent ? index : body, .triangle = triangle, .weights = {weights.y(), weights.z()}, .coverage = 1.0F}, .distance = distance
                                                }}
                                              : std::nullopt;
                })
                .transform([&](const Hit& here) {
                    found = std::ranges::min(found, here, {}, &Hit::distance);
                    return here.distance;
                })
                .value_or(radius);
        });
        return found.site.body != absent ? std::optional{found} : std::nullopt;
    };
    const auto on_body = [&] {
        const auto& held = bodies[body];
        return closest(**held.shape->tree, held.turn.transpose() * (point - held.origin), [&](std::uint32_t, std::uint32_t triangle) { return std::optional{held.shape->corners(triangle)}; });
    };
    const auto on_scene = [&] {
        return closest(*tree, point, [&](std::uint32_t index, std::uint32_t triangle) { return index != except ? std::optional{bodies[index].corners(triangle)} : std::nullopt; });
    };
    return body == absent ? on_scene() : body == except ? std::nullopt : on_body();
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

extern "C" mesh_status mesh_shapes_create(const mesh_body* _Nullable bodies [[clang::noescape]],
    size_t count,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    size_t* _Nullable refused,
    mesh_shape* _Nullable* _Nullable shapes) noexcept {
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
        return shape->held->connect(progress).transform([&] {
            const auto& held = shape->held->edges();
            *edges = held.edges.data();
            *count = held.edges.size();
            *sides = held.sides.empty() ? nullptr : held.sides.front().data();
        });
    });
}

extern "C" mesh_status mesh_shape_areas_read(const mesh_shape* shape, const uint32_t* _Nullable cancelled, double* _Nullable share, packed_float3* _Nullable areas) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto rows = borrowed(areas, shape->held->triangles.size());
        return each(rows.size(), items_per_task, progress, [&](std::size_t triangle) { rows[triangle] = packed(corner_areas(shape->held->corners(static_cast<std::uint32_t>(triangle)))); });
    });
}

extern "C" void mesh_shape_destroy(mesh_shape* _Nullable shape) noexcept { const std::unique_ptr<mesh_shape> owned{shape}; }

extern "C" mesh_status mesh_scene_create(const mesh_placement* _Nullable placements [[clang::noescape]],
    size_t count,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    size_t* _Nullable refused,
    mesh_scene* _Nullable* _Nonnull scene) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        return elements(placements, count)
            .and_then([&](std::span<const mesh_placement> rows) { return opened(rows, progress, borrowed(refused, 1UZ)); })
            .transform([&](std::shared_ptr<const Scene> made) { *scene = std::make_unique<mesh_scene>(std::move(made)).release(); });
    });
}

extern "C" void mesh_scene_destroy(mesh_scene* _Nullable scene) noexcept { const std::unique_ptr<mesh_scene> owned{scene}; }

extern "C" mesh_status mesh_sites_find(const mesh_scene* scene,
    const packed_float3* _Nullable points [[clang::noescape]],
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
            const auto query = [&](std::size_t index) {
                const auto found = scene->held->nearest(vector_of(places[index]), body, except, reach).value_or(Hit{.site = nowhere, .distance = std::numeric_limits<float>::max()});
                put(results, index, found.site);
                put(lengths, index, found.distance);
            };
            return require(std::ranges::all_of(places, [](packed_float3 point) static { return vector_of(point).allFinite(); }), mesh_status_invalid).and_then([&] {
                return require(results.empty() && lengths.empty(), [&] { return each(count, sites_per_task, progress, query); });
            });
        };
        const auto valid = [&](std::uint32_t index) { return index == absent || index < scene->held->bodies.size(); };
        return require(valid(body) && valid(except) && reach >= 0.0F, mesh_status_invalid).and_then([&] { return elements(points, count); }).and_then(find);
    });
}

extern "C" mesh_status mesh_sites_read(const mesh_places* places,
    mesh_space space,
    packed_float3 up,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_site* _Nullable sites,
    uint32_t* _Nullable charts,
    packed_float4* _Nullable positions,
    packed_float4* _Nullable normals,
    packed_float4* _Nullable tangents,
    packed_float4* _Nullable facings,
    uint32_t* _Nullable parts) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const Eigen::Vector3f above = vector_of(up).stableNormalized();
        const auto read = [&](const Places& held) {
            const auto rows = borrowed(sites, held.count);
            const auto numbers = borrowed(charts, held.count);
            const auto points = lanes<4>(positions, held.count);
            const auto outward = lanes<4>(normals, held.count);
            const auto ways = lanes<4>(tangents, held.count);
            const auto falls = lanes<4>(facings, held.count);
            const auto names = borrowed(parts, held.count);
            const auto each_read = [&](std::size_t index, const Place& at) {
                const auto write = [&](auto output, auto fallback, const auto& read_point) { put(output, index, [&] { return at.point.transform(read_point).value_or(fallback); }); };
                put(rows, index, at.site);
                put(numbers, index, at.chart);
                write(points, std::array<float, 4>{}, [&](const Surface_point& point) { return packed(space == mesh_space_body ? point.within() : point.place(), at.site.coverage); });
                write(outward, std::array{0.0F, 0.0F, 1.0F, 0.0F}, [&](const Surface_point& point) { return packed(point.axes(space) * point.normal(), at.site.coverage); });
                write(ways, std::array{1.0F, 0.0F, 0.0F, 0.0F}, [&](const Surface_point& point) {
                    const Eigen::Matrix3f turned = point.axes(space) * textured(point).transpose();
                    return packed(turned.col(0), turned.col(2).cross(turned.col(0)).dot(turned.col(1)) < 0.0F ? -1.0F : 1.0F);
                });
                write(falls, std::array{0.0F, 1.0F, 0.0F, 0.0F}, [&](const Surface_point& point) {
                    const Eigen::Vector3f risen = point.axes(mesh_space_raster) * above;
                    return std::array{-risen.x(), -risen.y(), risen.z(), at.site.coverage};
                });
                write(names, 0U, &Surface_point::part);
            };
            return require(names.empty(), [&] { return each_shape(held, progress.part(0.2), &Shape::name_parts); }).and_then([&] { return each_place(held, progress.part(0.8), each_read); });
        };
        return require(space < mesh_space_raster && (facings == nullptr || (above.allFinite() && !above.isZero())), mesh_status_invalid)
            .and_then([&] { return places_of(*places, false); })
            .and_then(read);
    });
}

}
