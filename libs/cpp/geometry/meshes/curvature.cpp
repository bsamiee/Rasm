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
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "atlas.hpp"
#include "graphics/shading/primitives.h"
#include "refinement.hpp"
#include "scene.hpp"
#include "topology.hpp"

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
    return shape.normals.empty() || edges.areas[triangle] <= 0.0F ? Eigen::Matrix3f::Zero() : fitted();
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
    each(count, sites_per_task, [&](std::size_t triangle) { made->bends[triangle] = shape_bend(shape, edges, static_cast<std::uint32_t>(triangle)); });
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

// --- [BALLS]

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

auto inside_share(const Ball& ball, const Eigen::Vector3f& from, const Eigen::Vector3f& to) -> double {
    const Eigen::Vector3d start = (from - ball.center).cast<double>();
    const Eigen::Vector3d side = (to - from).cast<double>();
    const double length = side.squaredNorm();
    const double middle = -start.dot(side);
    const auto radius = static_cast<double>(ball.radius);
    const double inside = middle * middle - length * (start.squaredNorm() - radius * radius);
    return length > 0.0 && inside > 0.0 ? std::max(0.0, std::min(1.0, (middle + std::sqrt(inside)) / length) - std::max(0.0, (middle - std::sqrt(inside)) / length)) : 0.0;
}

auto exact(const Clusters& clusters, const Ball& ball, std::uint32_t triangle) -> Bending {
    const Shape& shape = clusters.shape;
    const auto& edges = shape.edges();
    const Eigen::Vector3f face = edges.normals[triangle];
    const Eigen::Matrix3f places = shape.corners(triangle);
    const auto share = static_cast<double>(facing_share(face.dot(ball.facing)));
    const auto height = static_cast<double>(face.dot(ball.center - places.col(0)));
    const auto radius = static_cast<double>(ball.radius);
    const double level = radius * radius - height * height;
    const Eigen::Vector3f across = face.unitOrthogonal();
    Eigen::Matrix<float, 3, 2> plane;
    plane << across, face.cross(across);
    const Eigen::Matrix<double, 2, 3> flat = (plane.transpose() * (places.colwise() - ball.center)).cast<double>();
    const double area = level > 0.0 && edges.areas[triangle] > 0.0F ? share * disc_area(flat, std::sqrt(level)) : 0.0;
    const auto side = [&](std::size_t corner) -> Eigen::Matrix3d {
        const auto& edge = edges.edges[edges.sides[triangle][corner]];
        const double held = edge.turn != 0.0F ? std::min(share, static_cast<double>(facing_share(edge.normal.dot(ball.facing)))) : 0.0;
        return held > 0.0 ? Eigen::Matrix3d{0.5 * held * inside_share(ball, shape.points[edge.ends[0]], shape.points[edge.ends[1]]) * edge_bend(shape, edge)} : Eigen::Matrix3d::Zero();
    };
    return {.area = area, .facing = face.cast<double>() * area, .bend = clusters.bends[triangle].cast<double>() * area + side(0UZ) + side(1UZ) + side(2UZ)};
}

inline constexpr auto within = [](this const auto& self, const Clusters& clusters, const Ball& ball, const Cluster& cluster) -> Bending {
    const float turn = std::acos(std::clamp(cluster.axis.dot(ball.facing), -1.0F, 1.0F));
    const float near = cluster.bounds.squaredExteriorDistance(ball.center);
    const Eigen::Vector3f farthest = (cluster.bounds.min() - ball.center).cwiseAbs().cwiseMax((cluster.bounds.max() - ball.center).cwiseAbs());
    const float extent = cluster.bounds.sizes().norm();
    const bool apart = near >= ball.radius * ball.radius || turn - cluster.spread >= turn_most;
    const bool whole = farthest.squaredNorm() <= ball.radius * ball.radius && turn + cluster.spread <= turn_least;
    const auto fine = [&] {
        const float distance = (cluster.bounds.center() - ball.center).norm();
        return cluster.whole * static_cast<double>(facing_share(cluster.axis.dot(ball.facing)) * std::clamp((ball.radius - distance) / extent + 0.5F, 0.0F, 1.0F));
    };
    const auto leaf = [&] {
        return std::ranges::fold_left(cluster.triangles | std::views::take_while([](std::uint32_t triangle) static { return triangle != absent; }) | std::views::transform([&](std::uint32_t triangle) {
            return exact(clusters, ball, triangle);
        }),
            Bending{},
            std::plus{});
    };
    return apart                               ? Bending{}
           : whole                             ? cluster.whole
           : cluster.children[0] == nullptr    ? leaf()
           : extent < fine_share * ball.radius ? fine()
                                               : self(clusters, ball, *cluster.children[0]) + self(clusters, ball, *cluster.children[1]);
};

inline constexpr auto flat = [](this const auto& self, const Ball& ball, const Cluster& cluster) -> bool {
    constexpr auto level = 2.0e-3F;
    const float turn = std::acos(std::clamp(cluster.axis.dot(ball.facing), -1.0F, 1.0F));
    const bool apart = cluster.bounds.squaredExteriorDistance(ball.center) >= ball.radius * ball.radius || turn - cluster.spread >= turn_most;
    const bool even = turn + cluster.spread <= level && cluster.whole.bend.norm() * static_cast<double>(ball.radius) <= static_cast<double>(level) * cluster.whole.area;
    return apart || even || (cluster.children[0] != nullptr && self(ball, *cluster.children[0]) && self(ball, *cluster.children[1]));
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

auto principal(const Clusters& clusters, std::uint32_t triangle, const Eigen::Vector3f& weights, float radius) -> Principal {
    const Shape& shape = clusters.shape;
    return clusters.root != nullptr ? principal(within(clusters, {.center = shape.corners(triangle) * weights, .facing = shape.edges().normals[triangle], .radius = radius}, *clusters.root))
                                    : Principal{};
}

auto clusters_of(const Shape& shape [[clang::lifetimebound]]) -> const Clusters& {
    return *shape.clusters.get([&] { return grown(shape); });
}

auto built(const Clusters& clusters) -> bool { return clusters.root != nullptr || clusters.bends.empty(); }

auto valid(std::span<const float> radii) -> bool {
    return std::ranges::all_of(radii, [](float radius) static { return radius > 0.0F && std::isfinite(radius); });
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
        const auto measure = [&] {
            const auto& bodies = scene->held->bodies;
            const bool made = std::ranges::all_of(bodies, [](const geometry::meshes::Placed& body) static { return geometry::meshes::built(geometry::meshes::clusters_of(*body.shape)); });
            const auto at_site = [&](std::size_t index) {
                const auto point = scene->held->at((*rows)[index]);
                std::ranges::for_each(std::views::indices(radius_count), [&](std::size_t scale) {
                    const auto place = scale * count + index;
                    const auto found = point.transform([&](const geometry::meshes::Surface_point& at) {
                        return geometry::meshes::principal(geometry::meshes::clusters_of(*at.body.get().shape), at.triangle, at.weights, (*sizes)[scale]);
                    });
                    geometry::meshes::put(values, place, [&] { return found.value_or(geometry::meshes::Principal{}).convexity; });
                    geometry::meshes::put(ways, place, [&] {
                        return point.transform([&](const geometry::meshes::Surface_point& at) { return geometry::meshes::packed(at.axes(space) * (at.body.get().turn * found->way)); })
                            .value_or(packed_float3{});
                    });
                });
            };
            return made ? geometry::meshes::each(count, geometry::meshes::sites_per_task, geometry::meshes::Progress{}, at_site) : mesh_status_out_of_memory;
        };
        return rows && sizes && space <= mesh_space_raster && geometry::meshes::valid(*sizes) ? measure() : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_atlas_curvature_measure(const mesh_atlas* atlas,
    const mesh_window* window,
    const float* _Nullable radii,
    size_t radius_count,
    float error,
    float detail,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    packed_float2* _Nullable convexities) noexcept {
    return geometry::meshes::boundary([&] {
        const auto sizes = geometry::meshes::elements(radii, radius_count);
        const auto values = geometry::meshes::elements(convexities, std::size_t{window->width} * window->height * radius_count);
        const auto measure = [&] {
            const auto& clusters = geometry::meshes::clusters_of(*atlas->shape);
            const auto layers = *sizes | std::views::transform([&](float radius) {
                return geometry::meshes::Accuracy{.error = error, .stride = geometry::meshes::stride_of(0.5F * (detail > 0.0F ? std::min(radius, 2.0F * detail) : radius), atlas->pitch)};
            }) | std::ranges::to<std::vector>();
            const auto bent = [&](std::size_t layer, std::uint32_t triangle, const Eigen::Vector3f& weights) -> Eigen::Vector2f {
                const auto found = geometry::meshes::principal(clusters, triangle, weights, (*sizes)[layer]).convexity;
                return (*sizes)[layer] * Eigen::Vector2f{found.x, found.y};
            };
            const auto level = [&](std::size_t layer, const geometry::meshes::Ball& ball) -> std::optional<Eigen::Vector2f> {
                const bool even = geometry::meshes::flat({.center = ball.center, .facing = ball.facing, .radius = ball.radius + (*sizes)[layer]}, *clusters.root);
                return even ? std::optional<Eigen::Vector2f>{Eigen::Vector2f::Zero()} : std::nullopt;
            };
            const auto write = [&](std::size_t place, const std::optional<Eigen::Vector2f>& found) {
                const Eigen::Vector2f held = found.value_or(Eigen::Vector2f::Zero()) / (*sizes)[place / (values->size() / radius_count)];
                (*values)[place] = {.x = held.x(), .y = held.y()};
            };
            return geometry::meshes::built(clusters) ? geometry::meshes::mapped<2>(*atlas, *window, layers, {.cancelled = cancelled, .share = share}, bent, level, write) : mesh_status_out_of_memory;
        };
        return sizes && values && geometry::meshes::valid(*sizes) && error > 0.0F && detail >= 0.0F && atlas->contains(*window) ? measure() : mesh_status_invalid;
    });
}
