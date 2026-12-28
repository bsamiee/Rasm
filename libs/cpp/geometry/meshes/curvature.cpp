#include "curvature.h"

#include <embree4/rtcore_builder.h>
#include <embree4/rtcore_common.h>

#include <Eigen/Core>
#include <Eigen/Eigenvalues>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "atlas.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/requirements.hpp"
#include "graphics/shading/primitives.h"
#include "scene.hpp"

namespace geometry::meshes {

namespace {

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::require;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto facing_most = -0.25F;
constexpr auto facing_least = -0.75F;
constexpr auto turn_least = 1.8234766F;
constexpr auto turn_most = 2.4188584F;
constexpr auto leaf_triangles = 4U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Bending {
    float area{};
    Eigen::Vector3f facing{Eigen::Vector3f::Zero()};
    Eigen::Matrix3f bend{Eigen::Matrix3f::Zero()};

    auto operator+(const Bending& other) const -> Bending { return {.area = area + other.area, .facing = facing + other.facing, .bend = bend + other.bend}; }

    auto operator*(float share) const -> Bending { return {.area = area * share, .facing = facing * share, .bend = bend * share}; }
};

struct Cluster {
    std::array<const Cluster*, 2> children{};
    std::array<std::uint32_t, leaf_triangles> triangles{absent, absent, absent, absent};
    Eigen::AlignedBox3f bounds;
    Bending whole;
    Eigen::Vector3f axis{Eigen::Vector3f::Zero()};
    float spread{};

    auto turn(const Ball& ball) const -> float { return angle_between(axis, ball.facing); }

    auto apart(const Ball& ball) const -> bool { return bounds.squaredExteriorDistance(ball.center) >= ball.radius * ball.radius || turn(ball) - spread >= turn_most; }
};

struct Principal {
    Eigen::Vector2f convexity{Eigen::Vector2f::Zero()};
    Eigen::Vector3f way{Eigen::Vector3f::Zero()};
};

}

struct Clusters {
    std::reference_wrapper<const Shape> shape;
    std::vector<Eigen::Matrix3f> bends;
    std::unique_ptr<RTCBVHTy, std::constant_wrapper<rtcReleaseBVH>> tree;
    const Cluster* root;

    auto bend(std::uint32_t triangle) const -> Eigen::Matrix3f { return bends.empty() ? Eigen::Matrix3f{Eigen::Matrix3f::Zero()} : bends[triangle]; }
};

namespace {

struct Growing : Tree_progress {
    std::reference_wrapper<const Clusters> clusters;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHAPES]

auto shape_bend(const Shape& shape, std::uint32_t triangle) -> Eigen::Matrix3f {
    const auto fitted = [&] -> Eigen::Matrix3f {
        const Eigen::Vector3d along = shape.side(triangle, 0U).cast<double>().normalized();
        Eigen::Matrix<double, 3, 2> plane;
        plane << along, shape.edges().normals[triangle].cast<double>().cross(along);
        Eigen::Matrix<double, 6, 3> steps;
        Eigen::Matrix<double, 6, 1> turns;
        std::ranges::for_each(std::views::indices(3U), [&](std::uint32_t corner) {
            const Eigen::Vector2d side = plane.transpose() * shape.side(triangle, corner).cast<double>();
            steps.block<2, 3>(2U * corner, 0) << side.x(), side.y(), 0.0, 0.0, side.x(), side.y();
            turns.segment<2>(2U * corner) = plane.transpose() * (shape.corner_normal(triangle, (corner + 1U) % 3U) - shape.corner_normal(triangle, corner)).cast<double>();
        });
        const Eigen::Vector3d form = steps.colPivHouseholderQr().solve(turns);
        Eigen::Matrix2d crossed;
        crossed << form.z(), -form.y(), -form.y(), form.x();
        return (plane * crossed * plane.transpose()).cast<float>();
    };
    return shape.edges().areas[triangle] <= 0.0F ? Eigen::Matrix3f::Zero() : fitted();
}

auto edge_bend(const Shape& shape, std::uint32_t edge) -> Eigen::Matrix3f {
    const Eigen::Vector3f side = shape.along(edge);
    const float length = side.norm();
    return length > 0.0F ? Eigen::Matrix3f{side * side.transpose() * (0.5F * shape.edges().dihedrals[edge].turn / length)} : Eigen::Matrix3f::Zero();
}

// --- [CLUSTERS]

auto leaf_of(const Clusters& clusters, std::span<const RTCBuildPrimitive> primitives) -> Cluster {
    const Shape& shape = clusters.shape;
    const auto& edges = shape.edges();
    Cluster leaf;
    std::ranges::transform(primitives, leaf.triangles.begin(), &RTCBuildPrimitive::primID);
    const auto held = leaf.triangles | std::views::take(primitives.size());
    std::ranges::for_each(held, [&](std::uint32_t triangle) {
        leaf.bounds.extend(shape.box(triangle));
        leaf.whole = std::ranges::fold_left(edges.sides[triangle],
            leaf.whole + Bending{.area = 1.0F, .facing = edges.normals[triangle], .bend = clusters.bend(triangle)} * edges.areas[triangle],
            [&](const Bending& sum, std::uint32_t edge) { return sum + Bending{.bend = edge_bend(shape, edge)}; });
    });
    leaf.axis = leaf.whole.facing.stableNormalized();
    leaf.spread = std::ranges::fold_left(held, 0.0F, [&](float most, std::uint32_t triangle) {
        return std::ranges::fold_left(edges.sides[triangle], std::max(most, angle_between(leaf.axis, edges.normals[triangle])), [&](float wider, std::uint32_t edge) {
            return std::max(wider, angle_between(leaf.axis, edges.dihedrals[edge].normal));
        });
    });
    return leaf;
}

auto gather(Cluster& parent, const Cluster& first, const Cluster& second) -> void {
    parent.children = {&first, &second};
    parent.bounds = first.bounds.merged(second.bounds);
    parent.whole = first.whole + second.whole;
    parent.axis = parent.whole.facing.stableNormalized();
    parent.spread = std::min(std::numbers::pi_v<float>, std::max(first.spread + angle_between(parent.axis, first.axis), second.spread + angle_between(parent.axis, second.axis)));
}

auto grown(const Shape& shape, const Progress& progress) -> std::expected<std::shared_ptr<const Clusters>, mesh_status> {
    const auto count = shape.triangles.size();
    const auto made = std::make_shared<Clusters>(Clusters{.shape = shape, .bends = std::vector<Eigen::Matrix3f>(shape.normals.empty() ? 0UZ : count), .tree = {}, .root = nullptr});
    const auto divide = [&] {
        auto primitives = std::views::indices(static_cast<std::uint32_t>(count)) | std::views::transform([&](std::uint32_t triangle) {
            const auto box = shape.box(triangle);
            return RTCBuildPrimitive{
                .lower_x = box.min().x(),
                .lower_y = box.min().y(),
                .lower_z = box.min().z(),
                .geomID = 0U,
                .upper_x = box.max().x(),
                .upper_y = box.max().y(),
                .upper_z = box.max().z(),
                .primID = triangle
            };
        }) | std::ranges::to<std::vector>();
        Growing growing{{.progress = progress.part(0.6)}, *made};
        made->tree.reset(rtcNewBVH(device().get()));
        auto build = rtcDefaultBuildArguments();
        build.maxDepth = 64U;
        build.sahBlockSize = leaf_triangles;
        build.maxLeafSize = leaf_triangles;
        build.bvh = made->tree.get();
        build.primitives = primitives.data();
        build.primitiveCount = primitives.size();
        build.primitiveArrayCapacity = primitives.size();
        build.userPtr = &growing;
        build.buildProgress = [](void* asked, double done) static { return static_cast<Growing*>(asked)->report(done); };
        build.createNode = [](RTCThreadLocalAllocator allocator, unsigned int, void*) static -> void* {
            return std::construct_at(static_cast<Cluster*>(rtcThreadLocalAlloc(allocator, sizeof(Cluster), alignof(Cluster))));
        };
        build.setNodeBounds = [](void*, const RTCBounds**, unsigned int, void*) static {};
        build.setNodeChildren = [](void* node, void** children, unsigned int, void*) static {
            const auto pair = borrowed(children, 2UZ);
            gather(*static_cast<Cluster*>(node), *static_cast<const Cluster*>(pair[0]), *static_cast<const Cluster*>(pair[1]));
        };
        build.createLeaf = [](RTCThreadLocalAllocator allocator, const RTCBuildPrimitive* first, std::size_t size, void* asked) static -> void* {
            const Clusters& clusters = static_cast<const Growing*>(asked)->clusters;
            return std::construct_at(static_cast<Cluster*>(rtcThreadLocalAlloc(allocator, sizeof(Cluster), alignof(Cluster))), leaf_of(clusters, borrowed(first, size)));
        };
        made->root = primitives.empty() ? nullptr : static_cast<const Cluster*>(rtcBuildBVH(&build));
        return device_outcome();
    };
    return each(made->bends.size(), sites_per_task, progress.part(0.4), [&](std::size_t triangle) { made->bends[triangle] = shape_bend(shape, static_cast<std::uint32_t>(triangle)); })
        .and_then(divide)
        .and_then([&] { return require(made->root != nullptr || count == 0UZ, mesh_status_failed); })
        .transform([&] { return std::shared_ptr<const Clusters>{made}; });
}

auto clustered(const Shape& shape, const Progress& progress) -> std::expected<void, mesh_status> {
    return shape.connect(progress.part(0.4)).and_then([&] { return shape.clusters.make(progress.part(0.6), [&](const Progress& part) { return grown(shape, part); }); });
}

// --- [BALLS]

auto facing_share(float cosine) -> float { return std::clamp((cosine - facing_least) / (facing_most - facing_least), 0.0F, 1.0F); }

auto disc_area(const Eigen::Matrix<double, 2, 3>& corners, double radius) -> double {
    const auto cross = [](const Eigen::Vector2d& first, const Eigen::Vector2d& second) static { return first.x() * second.y() - first.y() * second.x(); };
    const auto sector = [&](const Eigen::Vector2d& first, const Eigen::Vector2d& second) { return 0.5 * radius * radius * std::atan2(cross(first, second), first.dot(second)); };
    const auto beside = [&](int corner) {
        const Eigen::Vector2d from = corners.col(corner);
        const Eigen::Vector2d into = corners.col((corner + 1) % 3);
        const Eigen::Vector2d side = into - from;
        const double length = side.squaredNorm();
        const double middle = -from.dot(side);
        const double inside = middle * middle - length * (from.squaredNorm() - radius * radius);
        const auto cut = [&] {
            const double half = std::sqrt(inside);
            const double enter = std::clamp((middle - half) / length, 0.0, 1.0);
            const double leave = std::clamp((middle + half) / length, 0.0, 1.0);
            const Eigen::Vector2d first = from + enter * side;
            const Eigen::Vector2d last = from + leave * side;
            return (enter > 0.0 ? sector(from, first) : 0.0) + 0.5 * cross(first, last) + (leave < 1.0 ? sector(last, into) : 0.0);
        };
        return length > 0.0 && inside > 0.0 ? cut() : sector(from, into);
    };
    return std::abs(beside(0) + beside(1) + beside(2));
}

auto inside_share(const Ball& ball, const Eigen::Vector3f& from, const Eigen::Vector3f& along) -> float {
    const Eigen::Vector3d start = (from - ball.center).cast<double>();
    const Eigen::Vector3d side = along.cast<double>();
    const double length = side.squaredNorm();
    const double middle = -start.dot(side);
    const auto radius = static_cast<double>(ball.radius);
    const double inside = middle * middle - length * (start.squaredNorm() - radius * radius);
    const auto cut = [&] { return std::max(0.0, std::min(1.0, (middle + std::sqrt(inside)) / length) - std::max(0.0, (middle - std::sqrt(inside)) / length)); };
    return length > 0.0 && inside > 0.0 ? static_cast<float>(cut()) : 0.0F;
}

auto exact(const Clusters& clusters, const Ball& ball, std::uint32_t triangle) -> Bending {
    const Shape& shape = clusters.shape;
    const auto& edges = shape.edges();
    const Eigen::Vector3f face = edges.normals[triangle];
    const Eigen::Matrix3f places = shape.corners(triangle);
    const float share = facing_share(face.dot(ball.facing));
    const auto height = static_cast<double>(face.dot(ball.center - places.col(0)));
    const auto radius = static_cast<double>(ball.radius);
    const double level = radius * radius - height * height;
    const auto cut = [&] {
        const Eigen::Vector3f across = face.unitOrthogonal();
        Eigen::Matrix<float, 3, 2> plane;
        plane << across, face.cross(across);
        return share * static_cast<float>(disc_area((plane.transpose() * (places.colwise() - ball.center)).cast<double>(), std::sqrt(level)));
    };
    const float area = level > 0.0 && edges.areas[triangle] > 0.0F ? cut() : 0.0F;
    return std::ranges::fold_left(edges.sides[triangle], Bending{.area = 1.0F, .facing = face, .bend = clusters.bend(triangle)} * area, [&](const Bending& sum, std::uint32_t edge) {
        const auto& [normal, turn] = edges.dihedrals[edge];
        const float held = std::abs(turn) > 0.0F ? std::min(share, facing_share(normal.dot(ball.facing))) : 0.0F;
        return held > 0.0F ? sum + Bending{.bend = edge_bend(shape, edge)} * (held * inside_share(ball, shape.points[edges.edges[edge].ends[0]], shape.along(edge))) : sum;
    });
}

inline constexpr auto within = [](this const auto& self, const Clusters& clusters, const Ball& ball, const Cluster& cluster) -> Bending {
    constexpr auto fine_share = 1.0F / 12.0F;
    const float extent = cluster.bounds.sizes().norm();
    const auto whole = [&] {
        const Eigen::Vector3f farthest = (cluster.bounds.min() - ball.center).cwiseAbs().cwiseMax((cluster.bounds.max() - ball.center).cwiseAbs());
        return farthest.squaredNorm() <= ball.radius * ball.radius && cluster.turn(ball) + cluster.spread <= turn_least;
    };
    const auto fine = [&] {
        const float distance = (cluster.bounds.center() - ball.center).norm();
        return cluster.whole * (facing_share(cluster.axis.dot(ball.facing)) * std::clamp((ball.radius - distance) / extent + 0.5F, 0.0F, 1.0F));
    };
    const auto leaf = [&] {
        return std::ranges::fold_left(cluster.triangles | std::views::take_while([](std::uint32_t triangle) static { return triangle != absent; }) | std::views::transform([&](std::uint32_t triangle) {
            return exact(clusters, ball, triangle);
        }),
            Bending{},
            std::plus{});
    };
    return cluster.apart(ball)                 ? Bending{}
           : whole()                           ? cluster.whole
           : cluster.children[0] == nullptr    ? leaf()
           : extent < fine_share * ball.radius ? fine()
                                               : self(clusters, ball, *cluster.children[0]) + self(clusters, ball, *cluster.children[1]);
};

inline constexpr auto flat = [](this const auto& self, const Ball& ball, const Cluster& cluster) -> bool {
    constexpr auto level = 2.0e-3F;
    return cluster.apart(ball) || (cluster.turn(ball) + cluster.spread <= level && cluster.whole.bend.norm() * ball.radius <= level * cluster.whole.area)
           || (cluster.children[0] != nullptr && self(ball, *cluster.children[0]) && self(ball, *cluster.children[1]));
};

auto principal(const Bending& found) -> Principal {
    const auto solved = [&] {
        const Eigen::Vector3d facing = found.facing.cast<double>().normalized();
        const Eigen::Vector3d across = facing.unitOrthogonal();
        Eigen::Matrix<double, 3, 2> plane;
        plane << across, facing.cross(across);
        const Eigen::Matrix2d crossed = plane.transpose() * found.bend.cast<double>() * plane / static_cast<double>(found.area);
        const Eigen::SelfAdjointEigenSolver<Eigen::Matrix2d> axes = Eigen::SelfAdjointEigenSolver<Eigen::Matrix2d>{}.computeDirect(0.5 * (crossed + crossed.transpose()));
        return Principal{.convexity = axes.eigenvalues().reverse().cast<float>(), .way = (plane * axes.eigenvectors().col(0)).cast<float>()};
    };
    return found.area > 0.0F && !found.facing.isZero() ? solved() : Principal{};
}

}

extern "C" mesh_status mesh_curvature_measure(const mesh_places* places,
    const float* _Nullable radii,
    size_t radius_count,
    float error,
    mesh_space space,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    packed_float2* _Nullable convexities,
    packed_float3* _Nullable directions) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto measure = [&](const Places& held, std::span<const float> sizes) {
            const bool turned = directions != nullptr;
            const auto values = lanes<2>(convexities, held.count * sizes.size());
            const auto ways = borrowed(directions, held.count * sizes.size());
            const auto layers = sizes | std::views::transform([&](float radius) {
                const float width = places->detail > 0.0F ? std::min(0.5F * radius, places->detail) : 0.5F * radius;
                return Accuracy{.error = error, .width = turned ? std::numeric_limits<float>::min() : width};
            }) | std::ranges::to<std::vector>();
            const auto bent = [&](std::size_t layer, const Surface_point& at) -> Eigen::Vector<float, 5> {
                const Shape& shape = *at.body.get().shape;
                const Clusters& clusters = **shape.clusters;
                const auto found = principal(within(clusters, {.center = at.within(), .facing = shape.edges().normals[at.triangle], .radius = sizes[layer]}, *clusters.root));
                Eigen::Vector<float, 5> made;
                made << sizes[layer] * found.convexity, turned ? Eigen::Vector3f{at.axes(space) * (at.body.get().turn * found.way)} : Eigen::Vector3f{Eigen::Vector3f::Zero()};
                return made;
            };
            const auto level = [&](std::size_t layer, const Shape& shape, const Ball& ball) -> std::optional<Eigen::Vector<float, 5>> {
                const bool even = !turned && flat({.center = ball.center, .facing = ball.facing, .radius = ball.radius + sizes[layer]}, *(*shape.clusters)->root);
                return even ? std::optional<Eigen::Vector<float, 5>>{Eigen::Vector<float, 5>::Zero()} : std::nullopt;
            };
            const auto write = [&](std::size_t place, const std::optional<Eigen::Vector<float, 5>>& found) {
                const Eigen::Vector<float, 5> bend = found.value_or(Eigen::Vector<float, 5>::Zero());
                const float radius = sizes[place / held.count];
                put(values, place, [&] { return std::array{bend[0] / radius, bend[1] / radius}; });
                put(ways, place, [&] { return packed(Eigen::Vector3f{bend.tail<3>()}); });
            };
            const bool stated = std::ranges::all_of(sizes, [](float radius) static { return radius > 0.0F && std::isfinite(radius); }) && error > 0.0F && space <= mesh_space_raster;
            return require(stated, mesh_status_invalid).and_then([&] { return each_shape(held, progress.part(0.3), clustered); }).and_then([&] {
                return measured<5>(held, layers, progress.part(0.7), bent, write, level);
            });
        };
        return build_from(measure, places_of(*places, false), elements(radii, radius_count));
    });
}

}
