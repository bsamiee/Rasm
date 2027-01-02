#include "curvature.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include <Eigen/Core>
#include <Eigen/Eigenvalues>
#include <Eigen/Geometry>
#include <Eigen/QR>
#include <embree4/rtcore_builder.h>
#include <embree4/rtcore_common.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/parameters/vectors.h"

#include "atlas.hxx"
#include "scene.hxx"

namespace geometry::meshes {

namespace {

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::require;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto facing_most = -0.25F;
constexpr auto facing_least = -0.75F;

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
    std::array<std::uint32_t, 4> triangles{};
    Eigen::AlignedBox3f bounds;
    Bending whole;
    Eigen::Vector3f axis{Eigen::Vector3f::Zero()};
    float spread{};
    std::uint32_t count{};

    auto turn(const Ball& ball) const -> float { return angle_between(axis, ball.facing); }

    auto apart_box(const Ball& ball) const -> bool { return bounds.squaredExteriorDistance(ball.center) >= ball.radius * ball.radius; }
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

auto shape_bend(const Shape& shape, std::uint32_t triangle, const Eigen::Matrix3f& corners) -> Eigen::Matrix3f {
    const auto fitted = [&] -> Eigen::Matrix3f {
        const Eigen::Matrix3d places = corners.cast<double>();
        const Eigen::Vector3d along = (places.col(1) - places.col(0)).normalized();
        const Eigen::Matrix<double, 3, 2> plane = (Eigen::Matrix<double, 3, 2>{} << along, shape.edges().normals[triangle].cast<double>().cross(along)).finished();
        const auto base = 3UZ * triangle;
        Eigen::Matrix<double, 6, 3> steps;
        Eigen::Matrix<double, 6, 1> turns;
        std::ranges::for_each(std::views::indices(3U), [&](std::uint32_t corner) {
            const auto next = (corner + 1U) % 3U;
            const Eigen::Vector2d side = plane.transpose() * (places.col(next) - places.col(corner));
            steps.block<2, 3>(2Z * corner, 0) << side.x(), side.y(), 0.0, 0.0, side.x(), side.y();
            turns.segment<2>(2Z * corner) = plane.transpose() * (shape.normals[base + next] - shape.normals[base + corner]).cast<double>();
        });
        const Eigen::Vector3d form = steps.colPivHouseholderQr().solve(turns);
        Eigen::Matrix2d crossed;
        crossed << form.z(), -form.y(), -form.y(), form.x();
        return (plane * crossed * plane.transpose()).cast<float>();
    };
    return shape.edges().areas[triangle] <= 0.0F ? Eigen::Matrix3f::Zero() : fitted();
}

auto edge_bend(const Shape& shape, std::uint32_t edge) -> Eigen::Matrix3f {
    const float turn = shape.edges().dihedrals[edge].turn;
    const auto bent = [&] {
        const Eigen::Vector3f side = shape.along(edge);
        const float length = side.norm();
        return length > 0.0F ? Eigen::Matrix3f{side * side.transpose() * (0.5F * turn / length)} : Eigen::Matrix3f::Zero();
    };
    return turn != 0.0F ? bent() : Eigen::Matrix3f::Zero();
}

// --- [CLUSTERS]

auto leaf_of(const Clusters& clusters, std::span<const RTCBuildPrimitive> primitives) -> Cluster {
    const Shape& shape = clusters.shape;
    const auto& edges = shape.edges();
    Cluster leaf;
    leaf.count = static_cast<std::uint32_t>(primitives.size());
    std::ranges::for_each(std::views::indices(primitives.size()), [&](std::size_t index) {
        const auto& primitive = primitives[index];
        const auto triangle = primitive.primID;
        leaf.triangles[index] = triangle;
        leaf.bounds.extend(Eigen::AlignedBox3f{Eigen::Vector3f{primitive.lower_x, primitive.lower_y, primitive.lower_z}, Eigen::Vector3f{primitive.upper_x, primitive.upper_y, primitive.upper_z}});
        leaf.whole = std::ranges::fold_left(edges.sides[triangle],
            leaf.whole + Bending{.area = 1.0F, .facing = edges.normals[triangle], .bend = clusters.bend(triangle)} * edges.areas[triangle],
            [&](const Bending& sum, std::uint32_t edge) { return sum + Bending{.bend = edge_bend(shape, edge)}; });
    });
    const auto held = std::span{leaf.triangles}.first(leaf.count);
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
    std::vector<RTCBuildPrimitive> primitives(count);
    const auto prepare = [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        const Eigen::Matrix3f corners = shape.corners(triangle);
        const Eigen::Vector3f low = corners.rowwise().minCoeff();
        const Eigen::Vector3f high = corners.rowwise().maxCoeff();
        primitives[index] = {.lower_x = low.x(), .lower_y = low.y(), .lower_z = low.z(), .geomID = 0U, .upper_x = high.x(), .upper_y = high.y(), .upper_z = high.z(), .primID = triangle};
        put(std::span{made->bends}, index, [&] { return shape_bend(shape, triangle, corners); });
    };
    const auto divide = [&] {
        Growing growing{{.progress = progress.part(0.6)}, *made};
        made->tree.reset(rtcNewBVH(&device()));
        auto build = rtcDefaultBuildArguments();
        build.maxDepth = 64U;
        build.sahBlockSize = std::tuple_size_v<decltype(Cluster::triangles)>;
        build.maxLeafSize = build.sahBlockSize;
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
    return each(count, items_per_task, progress.part(0.4), prepare).and_then(divide).and_then([&] { return require(made->root != nullptr || count == 0UZ, mesh_status_failed); }).transform([&] {
        return std::shared_ptr<const Clusters>{made};
    });
}

auto clustered(const Shape& shape, const Progress& progress) -> std::expected<void, mesh_status> {
    return shape.connect(progress.part(0.4)).and_then([&] { return shape.clusters.make(progress.part(0.6), [&](const Progress& part) { return grown(shape, part); }); });
}

// --- [BALLS]

auto facing_share(float cosine) -> float { return std::clamp((cosine - facing_least) / (facing_most - facing_least), 0.0F, 1.0F); }

template <int Dimensions>
auto clipped(
    const Eigen::Vector<double, Dimensions>& start, const Eigen::Vector<double, Dimensions>& side, double radius, const std::invocable auto& outside, const std::invocable<double, double> auto& inside)
    -> double {
    const double length = side.squaredNorm();
    const double middle = -start.dot(side);
    const double discriminant = middle * middle - length * (start.squaredNorm() - radius * radius);
    const auto cut = [&] {
        const double half = std::sqrt(discriminant);
        return std::invoke(inside, std::clamp((middle - half) / length, 0.0, 1.0), std::clamp((middle + half) / length, 0.0, 1.0));
    };
    return length > 0.0 && discriminant > 0.0 ? cut() : std::invoke(outside);
}

auto disc_area(const Eigen::Matrix<double, 2, 3>& corners, double radius) -> double {
    const auto cross = [](const Eigen::Vector2d& first, const Eigen::Vector2d& second) static { return first.x() * second.y() - first.y() * second.x(); };
    const auto sector = [&](const Eigen::Vector2d& start, const Eigen::Vector2d& end) { return 0.5 * radius * radius * std::atan2(cross(start, end), start.dot(end)); };
    const auto beside = [&](int corner) {
        const Eigen::Vector2d from = corners.col(corner);
        const Eigen::Vector2d into = corners.col((corner + 1) % 3);
        const Eigen::Vector2d side = into - from;
        return clipped(
            from,
            side,
            radius,
            [&] { return sector(from, into); },
            [&](double enter, double leave) {
                const Eigen::Vector2d first = from + enter * side;
                const Eigen::Vector2d last = from + leave * side;
                return (enter > 0.0 ? sector(from, first) : 0.0) + 0.5 * cross(first, last) + (leave < 1.0 ? sector(last, into) : 0.0);
            });
    };
    return std::abs(beside(0) + beside(1) + beside(2));
}

auto inside_share(const Ball& ball, const Eigen::Vector3f& from, const Eigen::Vector3f& along) -> float {
    const Eigen::Vector3d start = (from - ball.center).cast<double>();
    const Eigen::Vector3d side = along.cast<double>();
    return static_cast<float>(clipped(start, side, static_cast<double>(ball.radius), [] static { return 0.0; }, [](double enter, double leave) static { return leave - enter; }));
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
        const Eigen::Matrix<float, 3, 2> plane = tangent_basis(face);
        return share * static_cast<float>(disc_area((plane.transpose() * (places.colwise() - ball.center)).cast<double>(), std::sqrt(level)));
    };
    const float area = level > 0.0 && edges.areas[triangle] > 0.0F ? cut() : 0.0F;
    return std::ranges::fold_left(edges.sides[triangle], Bending{.area = 1.0F, .facing = face, .bend = clusters.bend(triangle)} * area, [&](const Bending& sum, std::uint32_t edge) {
        const auto& [normal, turn] = edges.dihedrals[edge];
        const float held = std::abs(turn) > 0.0F ? std::min(share, facing_share(normal.dot(ball.facing))) : 0.0F;
        return held > 0.0F ? sum + Bending{.bend = edge_bend(shape, edge)} * (held * inside_share(ball, shape.points[edges.edges[edge].ends[0]], shape.along(edge))) : sum;
    });
}

auto within(const Clusters& clusters, const Ball& ball, const Cluster& root) -> Bending {
    constexpr auto fine_share = 1.0F / 12.0F;
    const float least_turn = std::acos(facing_least);
    const float most_turn = std::acos(facing_most);
    const auto walk = [&](this const auto& self, const Cluster& cluster) -> Bending {
        const auto inside = [&] {
            const float turn = cluster.turn(ball);
            const float extent = cluster.bounds.sizes().norm();
            const auto whole = [&] {
                const Eigen::Vector3f farthest = (cluster.bounds.min() - ball.center).cwiseAbs().cwiseMax((cluster.bounds.max() - ball.center).cwiseAbs());
                return farthest.squaredNorm() <= ball.radius * ball.radius && turn + cluster.spread <= most_turn;
            };
            const auto fine = [&] {
                const float distance = (cluster.bounds.center() - ball.center).norm();
                return cluster.whole * (facing_share(cluster.axis.dot(ball.facing)) * std::clamp((ball.radius - distance) / extent + 0.5F, 0.0F, 1.0F));
            };
            const auto leaf = [&] {
                return std::ranges::fold_left(
                    std::span{cluster.triangles}.first(cluster.count), Bending{}, [&](const Bending& held, std::uint32_t triangle) { return held + exact(clusters, ball, triangle); });
            };
            return turn - cluster.spread >= least_turn ? Bending{}
                   : whole()                           ? cluster.whole
                   : cluster.children[0] == nullptr    ? leaf()
                   : extent < fine_share * ball.radius ? fine()
                                                       : self(*cluster.children[0]) + self(*cluster.children[1]);
        };
        return cluster.apart_box(ball) ? Bending{} : inside();
    };
    return walk(root);
}

auto flat(const Ball& ball, const Cluster& root) -> bool {
    constexpr auto level = 2.0e-3F;
    const float least_turn = std::acos(facing_least);
    const auto walk = [&](this const auto& self, const Cluster& cluster) -> bool {
        const auto inside = [&] {
            const float turn = cluster.turn(ball);
            return turn - cluster.spread >= least_turn || (turn + cluster.spread <= level && cluster.whole.bend.norm() * ball.radius <= level * cluster.whole.area)
                   || (cluster.children[0] != nullptr && self(*cluster.children[0]) && self(*cluster.children[1]));
        };
        return cluster.apart_box(ball) || inside();
    };
    return walk(root);
}

auto principal(const Bending& found) -> Principal {
    const auto solved = [&] {
        const Eigen::Matrix<double, 3, 2> plane = tangent_basis(found.facing.cast<double>().normalized().eval());
        const Eigen::Matrix2d crossed = plane.transpose() * found.bend.cast<double>() * plane / static_cast<double>(found.area);
        const Eigen::SelfAdjointEigenSolver<Eigen::Matrix2d> axes = Eigen::SelfAdjointEigenSolver<Eigen::Matrix2d>{}.computeDirect(0.5 * (crossed + crossed.transpose()));
        return Principal{.convexity = axes.eigenvalues().reverse().cast<float>(), .way = (plane * axes.eigenvectors().col(0)).cast<float>()};
    };
    return found.area > 0.0F && !found.facing.isZero() ? solved() : Principal{};
}

}

// --- [INTERFACE]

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
            const auto values = lanes<2>(convexities, held.count * sizes.size());
            const auto ways = borrowed(directions, held.count * sizes.size());
            const auto sample = [](const Surface_point& at, float radius) static {
                const Shape& shape = *at.body.get().shape;
                const Clusters& clusters = **shape.clusters;
                return principal(within(clusters, {.center = at.within(), .facing = shape.edges().normals[at.triangle], .radius = radius}, *clusters.root));
            };
            const auto with_directions = [&] {
                return each_place(held, progress.part(0.7), [&](std::size_t index, const Place& at) {
                    std::ranges::for_each(std::views::indices(sizes.size()), [&](std::size_t layer) {
                        const auto place = layer * held.count + index;
                        const auto found = at.point
                                               .transform([&](const Surface_point& point) {
                                                   const auto bend = sample(point, sizes[layer]);
                                                   return Principal{.convexity = bend.convexity, .way = point.axes(space) * (point.body.get().turn * bend.way)};
                                               })
                                               .value_or(Principal{});
                        put(values, place, {found.convexity.x(), found.convexity.y()});
                        put(ways, place, packed(found.way));
                    });
                });
            };
            const auto convexities_only = [&] {
                const auto layers = sizes | std::views::transform([&](float radius) {
                    return Accuracy{.error = error, .width = places->detail > 0.0F ? std::min(0.5F * radius, places->detail) : 0.5F * radius};
                }) | std::ranges::to<std::vector>();
                const auto bent = [&](std::size_t layer, const Surface_point& at) -> Eigen::Vector2f { return sizes[layer] * sample(at, sizes[layer]).convexity; };
                const auto level = [&](std::size_t layer, const Shape& shape, const auto& around) -> std::optional<Eigen::Vector2f> {
                    const Ball ball = around();
                    return flat({.center = ball.center, .facing = ball.facing, .radius = ball.radius + sizes[layer]}, *(*shape.clusters)->root)
                               ? std::optional<Eigen::Vector2f>{Eigen::Vector2f::Zero()}
                               : std::nullopt;
                };
                const auto write = [&](std::size_t place, const std::optional<Eigen::Vector2f>& found) {
                    const Eigen::Vector2f bend = found.value_or(Eigen::Vector2f::Zero());
                    const float radius = sizes[place / held.count];
                    put(values, place, {bend.x() / radius, bend.y() / radius});
                };
                return measured<2>(held, layers, progress.part(0.7), bent, write, level);
            };
            const auto positive = [](float value) static { return value > 0.0F && std::isfinite(value); };
            const bool stated = std::ranges::all_of(sizes, positive) && positive(error) && space <= mesh_space_raster;
            const auto run = [&] { return each_shape(held, progress.part(0.3), clustered).and_then([&] { return directions != nullptr ? with_directions() : convexities_only(); }); };
            return require(stated, mesh_status_invalid).and_then([&] { return require(values.empty() && ways.empty(), run); });
        };
        return build_from(measure, places_of(*places, false), elements(radii, radius_count));
    });
}

}
