#include "curvature.h"

#include <embree4/rtcore.h>

#include <Eigen/Core>
#include <Eigen/Eigenvalues>
#include <Eigen/Geometry>
#include <Eigen/QR>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <new>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/primitives.h"
#include "scene.hpp"

namespace geometry::meshes {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto facing_most = -0.25F;
constexpr auto facing_least = -0.75F;
constexpr auto turn_least = 1.8234766F;
constexpr auto turn_most = 2.4188584F;
constexpr auto fine_share = 1.0F / 12.0F;
constexpr auto leaf_triangles = 4U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Bending {
    double area{};
    Eigen::Vector3d facing{Eigen::Vector3d::Zero()};
    Eigen::Matrix3d bend{Eigen::Matrix3d::Zero()};

    auto operator+(const Bending& other) const -> Bending { return {.area = area + other.area, .facing = facing + other.facing, .bend = bend + other.bend}; }

    auto operator*(double share) const -> Bending { return {.area = area * share, .facing = facing * share, .bend = bend * share}; }
};

struct Cluster {
    Eigen::AlignedBox3f bounds;
    Bending whole;
    Eigen::Vector3f axis{Eigen::Vector3f::Zero()};
    float spread{};
    std::array<const Cluster*, 2> children{};
    std::array<std::uint32_t, leaf_triangles> triangles{absent, absent, absent, absent};
};

}

struct Clusters {
    std::reference_wrapper<const Shape> shape;
    std::vector<Eigen::Matrix3f> bends;
    std::unique_ptr<RTCBVHTy, std::constant_wrapper<rtcReleaseBVH>> tree;
    const Cluster* root;
};

namespace {

struct Principal {
    packed_float2 convexity{};
    Eigen::Vector3f way{Eigen::Vector3f::Zero()};
};

struct Disc {
    Eigen::Vector3f center;
    Eigen::Vector3f facing;
    float radius;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHAPES]

auto shape_bend(const Shape& shape, const Topology& edges, std::uint32_t triangle) -> Eigen::Matrix3f {
    const auto fitted = [&] -> Eigen::Matrix3f {
        const Eigen::Matrix3d places = shape.corners(triangle).cast<double>();
        Eigen::Matrix<double, 3, 2> plane;
        const Eigen::Vector3d face = edges.normals[triangle].cast<double>();
        plane << (places.col(1) - places.col(0)).normalized(), face.cross((places.col(1) - places.col(0)).normalized());
        Eigen::Matrix<double, 6, 3> steps;
        Eigen::Matrix<double, 6, 1> turns;
        std::ranges::for_each(std::views::indices(3), [&](int corner) {
            const int next = (corner + 1) % 3;
            const Eigen::Vector2d side = plane.transpose() * (places.col(next) - places.col(corner));
            const Eigen::Vector2d turn =
                plane.transpose() * (shape.corner_normal(triangle, static_cast<std::size_t>(next)) - shape.corner_normal(triangle, static_cast<std::size_t>(corner))).cast<double>();
            steps.block<2, 3>(2 * corner, 0) << side.x(), side.y(), 0.0, 0.0, side.x(), side.y();
            turns.segment<2>(2 * corner) = turn;
        });
        const Eigen::Vector3d form = steps.colPivHouseholderQr().solve(turns);
        Eigen::Matrix2d crossed;
        crossed << form.z(), -form.y(), -form.y(), form.x();
        return (plane * crossed * plane.transpose()).cast<float>();
    };
    return shape.normals.empty() || edges.areas[triangle] == 0.0F ? Eigen::Matrix3f::Zero() : fitted();
}

auto edge_bend(const Shape& shape, const Edge& edge) -> Eigen::Matrix3d {
    const Eigen::Vector3d side = (shape.points[edge.ends[1]] - shape.points[edge.ends[0]]).cast<double>();
    const double length = side.norm();
    return length > 0.0 ? Eigen::Matrix3d{side * side.transpose() * (static_cast<double>(edge.turn) / length)} : Eigen::Matrix3d::Zero();
}

// --- [CLUSTERS]

auto summed(Cluster& cluster, std::ranges::input_range auto&& facings) -> void {
    cluster.axis = cluster.whole.facing.cast<float>().stableNormalized();
    cluster.spread = std::ranges::fold_left(facings, 0.0F, [&](float held, const Eigen::Vector3f& facing) { return std::max(held, std::acos(std::clamp(cluster.axis.dot(facing), -1.0F, 1.0F))); });
}

auto leaf_of(const Clusters& clusters, std::span<const RTCBuildPrimitive> primitives) -> Cluster {
    const Shape& shape = clusters.shape;
    const auto& edges = shape.edges();
    Cluster leaf;
    std::ranges::transform(primitives, leaf.triangles.begin(), &RTCBuildPrimitive::primID);
    const auto held = leaf.triangles | std::views::take(primitives.size());
    std::ranges::for_each(held, [&](std::uint32_t triangle) {
        const Eigen::Matrix3f places = shape.corners(triangle);
        leaf.bounds.extend(places.rowwise().minCoeff()).extend(places.rowwise().maxCoeff());
        const auto area = static_cast<double>(edges.areas[triangle]);
        const Eigen::Matrix3d turned = std::ranges::fold_left(edges.sides[triangle],
            Eigen::Matrix3d{clusters.bends[triangle].cast<double>() * area},
            [&](const Eigen::Matrix3d& sum, std::uint32_t side) -> Eigen::Matrix3d { return sum + 0.5 * edge_bend(shape, edges.edges[side]); });
        leaf.whole = leaf.whole + Bending{.area = area, .facing = edges.normals[triangle].cast<double>() * area, .bend = turned};
    });
    summed(leaf, held | std::views::transform([&](std::uint32_t triangle) {
        const auto& sides = edges.sides[triangle];
        return std::array{edges.normals[triangle], edges.edges[sides[0]].normal, edges.edges[sides[1]].normal, edges.edges[sides[2]].normal};
    }) | std::views::join);
    return leaf;
}

auto gather(Cluster& parent, const Cluster& first, const Cluster& second) -> void {
    parent.children = {&first, &second};
    parent.bounds = first.bounds.merged(second.bounds);
    parent.whole = first.whole + second.whole;
    parent.axis = parent.whole.facing.cast<float>().stableNormalized();
    const auto reach = [&](const Cluster& child) { return child.spread + std::acos(std::clamp(parent.axis.dot(child.axis), -1.0F, 1.0F)); };
    parent.spread = std::min(std::numbers::pi_v<float>, std::max(reach(first), reach(second)));
}

auto grown(const Shape& shape) -> std::shared_ptr<const Clusters> {
    const auto& edges = shape.edges();
    const auto count = shape.triangles.size();
    auto made = std::make_shared<Clusters>(Clusters{.shape = shape, .bends = std::vector<Eigen::Matrix3f>(count), .tree = {}, .root = nullptr});
    each(count, sites_per_task, {}, [&](std::size_t triangle) { made->bends[triangle] = shape_bend(shape, edges, static_cast<std::uint32_t>(triangle)); });
    made->tree.reset(rtcNewBVH(shape.device.get()));
    auto primitives = std::views::indices(static_cast<std::uint32_t>(count)) | std::views::transform([&](std::uint32_t triangle) {
        const Eigen::Matrix3f places = shape.corners(triangle);
        const Eigen::Vector3f low = places.rowwise().minCoeff();
        const Eigen::Vector3f high = places.rowwise().maxCoeff();
        return RTCBuildPrimitive{.lower_x = low.x(), .lower_y = low.y(), .lower_z = low.z(), .geomID = 0U, .upper_x = high.x(), .upper_y = high.y(), .upper_z = high.z(), .primID = triangle};
    }) | std::ranges::to<std::vector>();
    auto build = rtcDefaultBuildArguments();
    build.maxDepth = 64U;
    build.maxLeafSize = leaf_triangles;
    build.bvh = made->tree.get();
    build.primitives = primitives.data();
    build.primitiveCount = primitives.size();
    build.primitiveArrayCapacity = primitives.size();
    build.userPtr = made.get();
    build.createNode = [](RTCThreadLocalAllocator allocator, unsigned int, void*) static -> void* {
        return std::construct_at(static_cast<Cluster*>(rtcThreadLocalAlloc(allocator, sizeof(Cluster), alignof(Cluster))));
    };
    build.setNodeBounds = [](void*, const RTCBounds**, unsigned int, void*) static {};
    build.setNodeChildren = [](void* node, void** children, unsigned int, void*) static {
        const auto pair = elements(children, 2UZ)->first<2>();
        gather(*static_cast<Cluster*>(node), *static_cast<const Cluster*>(pair[0]), *static_cast<const Cluster*>(pair[1]));
    };
    build.createLeaf = [](RTCThreadLocalAllocator allocator, const RTCBuildPrimitive* first, std::size_t size, void* clusters) static -> void* {
        return std::construct_at(static_cast<Cluster*>(rtcThreadLocalAlloc(allocator, sizeof(Cluster), alignof(Cluster))), leaf_of(*static_cast<const Clusters*>(clusters), *elements(first, size)));
    };
    made->root = primitives.empty() ? nullptr : static_cast<const Cluster*>(rtcBuildBVH(&build));
    return made;
}

// --- [DISCS]

auto facing_share(float cosine) -> float { return std::clamp((cosine - facing_least) / (facing_most - facing_least), 0.0F, 1.0F); }

auto disc_area(const Eigen::Matrix<double, 2, 3>& corners, double radius) -> double {
    const auto cross = [](const Eigen::Vector2d& a, const Eigen::Vector2d& b) static { return a.x() * b.y() - a.y() * b.x(); };
    const auto sector = [&](const Eigen::Vector2d& a, const Eigen::Vector2d& b) { return 0.5 * radius * radius * std::atan2(cross(a, b), a.dot(b)); };
    const auto beside = [&](int corner) {
        const Eigen::Vector2d from = corners.col(corner);
        const Eigen::Vector2d to = corners.col((corner + 1) % 3);
        const Eigen::Vector2d side = to - from;
        const double length = side.squaredNorm();
        const double middle = -from.dot(side);
        const double inside = middle * middle - length * (from.squaredNorm() - radius * radius);
        const auto cut = [&] {
            const double half = std::sqrt(inside);
            const double enter = std::clamp((middle - half) / length, 0.0, 1.0);
            const double leave = std::clamp((middle + half) / length, 0.0, 1.0);
            const Eigen::Vector2d first = from + enter * side;
            const Eigen::Vector2d last = from + leave * side;
            return (enter > 0.0 ? sector(from, first) : 0.0) + 0.5 * cross(first, last) + (leave < 1.0 ? sector(last, to) : 0.0);
        };
        return length > 0.0 && inside > 0.0 ? cut() : sector(from, to);
    };
    return std::abs(beside(0) + beside(1) + beside(2));
}

auto inside_share(const Disc& disc, const Eigen::Vector3f& from, const Eigen::Vector3f& to) -> double {
    const Eigen::Vector3d start = (from - disc.center).cast<double>();
    const Eigen::Vector3d side = (to - from).cast<double>();
    const double length = side.squaredNorm();
    const double middle = -start.dot(side);
    const auto radius = static_cast<double>(disc.radius);
    const double inside = middle * middle - length * (start.squaredNorm() - radius * radius);
    return length > 0.0 && inside > 0.0 ? std::max(0.0, std::min(1.0, (middle + std::sqrt(inside)) / length) - std::max(0.0, (middle - std::sqrt(inside)) / length)) : 0.0;
}

auto exact(const Clusters& clusters, const Disc& disc, std::uint32_t triangle) -> Bending {
    const Shape& shape = clusters.shape;
    const auto& edges = shape.edges();
    const Eigen::Vector3f face = edges.normals[triangle];
    const Eigen::Matrix3f places = shape.corners(triangle);
    const auto share = static_cast<double>(facing_share(face.dot(disc.facing)));
    const auto height = static_cast<double>(face.dot(disc.center - places.col(0)));
    const auto radius = static_cast<double>(disc.radius);
    const double level = radius * radius - height * height;
    const Eigen::Vector3f across = face.unitOrthogonal();
    Eigen::Matrix<float, 3, 2> plane;
    plane << across, face.cross(across);
    const Eigen::Matrix<double, 2, 3> flat = (plane.transpose() * (places.colwise() - disc.center)).cast<double>();
    const double area = level > 0.0 && edges.areas[triangle] > 0.0F ? share * disc_area(flat, std::sqrt(level)) : 0.0;
    const auto side = [&](std::size_t corner) -> Eigen::Matrix3d {
        const auto& edge = edges.edges[edges.sides[triangle][corner]];
        const double held = edge.turn != 0.0F ? std::min(share, static_cast<double>(facing_share(edge.normal.dot(disc.facing)))) : 0.0;
        return held > 0.0 ? Eigen::Matrix3d{0.5 * held * inside_share(disc, shape.points[edge.ends[0]], shape.points[edge.ends[1]]) * edge_bend(shape, edge)} : Eigen::Matrix3d::Zero();
    };
    return {.area = area, .facing = face.cast<double>() * area, .bend = clusters.bends[triangle].cast<double>() * area + side(0UZ) + side(1UZ) + side(2UZ)};
}

inline constexpr auto within = [](this const auto& self, const Clusters& clusters, const Disc& disc, const Cluster& cluster) -> Bending {
    const float turn = std::acos(std::clamp(cluster.axis.dot(disc.facing), -1.0F, 1.0F));
    const float near = cluster.bounds.squaredExteriorDistance(disc.center);
    const Eigen::Vector3f farthest = (cluster.bounds.min() - disc.center).cwiseAbs().cwiseMax((cluster.bounds.max() - disc.center).cwiseAbs());
    const float extent = cluster.bounds.sizes().norm();
    const bool apart = near >= disc.radius * disc.radius || turn - cluster.spread >= turn_most;
    const bool whole = farthest.squaredNorm() <= disc.radius * disc.radius && turn + cluster.spread <= turn_least;
    const auto fine = [&] {
        const float distance = (cluster.bounds.center() - disc.center).norm();
        return cluster.whole * static_cast<double>(facing_share(cluster.axis.dot(disc.facing)) * std::clamp((disc.radius - distance) / extent + 0.5F, 0.0F, 1.0F));
    };
    const auto leaf = [&] {
        return std::ranges::fold_left(cluster.triangles | std::views::take_while([](std::uint32_t triangle) static { return triangle != absent; }) | std::views::transform([&](std::uint32_t triangle) {
            return exact(clusters, disc, triangle);
        }),
            Bending{},
            std::plus{});
    };
    return apart                               ? Bending{}
           : whole                             ? cluster.whole
           : cluster.children[0] == nullptr    ? leaf()
           : extent < fine_share * disc.radius ? fine()
                                               : self(clusters, disc, *cluster.children[0]) + self(clusters, disc, *cluster.children[1]);
};

auto principal(const Bending& found) -> Principal {
    const auto solved = [&] {
        const Eigen::Vector3d facing = found.facing.normalized();
        const Eigen::Vector3d across = facing.unitOrthogonal();
        Eigen::Matrix<double, 3, 2> plane;
        plane << across, facing.cross(across);
        const Eigen::Matrix2d crossed = plane.transpose() * found.bend * plane / found.area;
        const Eigen::SelfAdjointEigenSolver<Eigen::Matrix2d> axes = Eigen::SelfAdjointEigenSolver<Eigen::Matrix2d>{}.computeDirect(0.5 * (crossed + crossed.transpose()));
        return Principal{.convexity = {.x = static_cast<float>(axes.eigenvalues().y()), .y = static_cast<float>(axes.eigenvalues().x())}, .way = (plane * axes.eigenvectors().col(0)).cast<float>()};
    };
    return found.area > 0.0 && !found.facing.isZero() ? solved() : Principal{};
}

}

}

extern "C" mesh_status mesh_curvature_measure(const mesh_scene* scene,
    const mesh_site* _Nullable sites,
    size_t count,
    const float* _Nullable radii,
    size_t radius_count,
    mesh_space space,
    packed_float2* _Nullable convexities,
    packed_float3* _Nullable directions) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = geometry::meshes::elements(sites, count);
        const auto sizes = geometry::meshes::elements(radii, radius_count);
        const auto values = geometry::meshes::wanted(convexities, count * radius_count);
        const auto ways = geometry::meshes::wanted(directions, count * radius_count);
        const bool stated = rows && sizes && space <= mesh_space_texture && std::ranges::all_of(*sizes, [](float radius) static { return radius > 0.0F && std::isfinite(radius); });
        const auto measure = [&] {
            const auto grown = scene->bodies
                               | std::views::transform([](const geometry::meshes::Placed& body) static { return body.shape->clusters.get([&] { return geometry::meshes::grown(*body.shape); }).get(); })
                               | std::ranges::to<std::vector>();
            const bool built = std::ranges::all_of(grown, [](const geometry::meshes::Clusters* clusters) static { return clusters->root != nullptr || clusters->bends.empty(); });
            const auto at_site = [&](std::size_t index) {
                const auto& site = (*rows)[index];
                const auto point = scene->at(site);
                std::ranges::for_each(std::views::indices(radius_count), [&](std::size_t scale) {
                    const auto place = scale * count + index;
                    const auto found = point
                                           .and_then([&](const geometry::meshes::Surface_point& at) {
                                               const auto& clusters = *grown[site.body];
                                               const Eigen::Vector3f facing = clusters.shape.get().edges().normals[site.triangle];
                                               const geometry::meshes::Disc disc{.center = at.within(), .facing = facing, .radius = (*sizes)[scale]};
                                               return clusters.root != nullptr ? std::optional{geometry::meshes::principal(geometry::meshes::within(clusters, disc, *clusters.root))} : std::nullopt;
                                           })
                                           .value_or(geometry::meshes::Principal{});
                    geometry::meshes::put(values, place, [&] { return found.convexity; });
                    geometry::meshes::put(ways, place, [&] {
                        return point.transform([&](const geometry::meshes::Surface_point& at) { return geometry::meshes::packed(at.axes(space) * (at.body.get().turn * found.way)); })
                            .value_or(packed_float3{});
                    });
                });
            };
            return built ? geometry::meshes::each(count, geometry::meshes::sites_per_task, {}, at_site) : mesh_status_out_of_memory;
        };
        return stated ? measure() : mesh_status_invalid;
    });
}
