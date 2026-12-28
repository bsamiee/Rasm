#pragma once

#include <embree4/rtcore.h>
#include <oneapi/tbb/blocked_range.h>
#include <oneapi/tbb/collaborative_call_once.h>
#include <oneapi/tbb/parallel_for.h>
#include <oneapi/tbb/task_group.h>

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <new>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/shading/primitives.h"
#include "scene.h"

struct mesh_lines;

namespace geometry::meshes {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto absent = std::numeric_limits<std::uint32_t>::max();
inline constexpr std::size_t sites_per_task = 256UZ;

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
class Deferred {
public:
    template <std::invocable Build>
    auto get(const Build& build) const [[clang::lifetimebound]] -> const Value& {
        oneapi::tbb::collaborative_call_once(made_, [&] { value_.emplace(std::invoke(build)); });
        return *value_;
    }

private:
    mutable oneapi::tbb::collaborative_once_flag made_;
    mutable std::optional<Value> value_;
};

struct Edge {
    std::array<std::uint32_t, 2> ends;
    std::array<std::uint32_t, 2> faces;
    Eigen::Vector3f normal;
    float turn;
    std::uint32_t uses;
};

struct Topology {
    std::vector<Edge> edges;
    std::vector<mesh_edge> stated;
    std::vector<std::array<std::uint32_t, 3>> sides;
    std::vector<Eigen::Vector3f> normals;
    std::vector<float> areas;
    std::vector<std::uint32_t> fan_starts;
    std::vector<std::uint32_t> fans;

    auto fan(std::uint32_t point) const [[clang::lifetimebound]] -> std::span<const std::uint32_t> { return std::span{fans}.subspan(fan_starts[point], fan_starts[point + 1U] - fan_starts[point]); }
};

struct Clusters;

struct Shape {
    std::vector<Eigen::Vector3f> points;
    std::vector<std::uint32_t> vertices;
    std::vector<std::array<std::uint32_t, 3>> triangles;
    std::vector<Eigen::Vector3f> normals;
    std::vector<Eigen::Vector2f> coordinates;
    std::vector<std::uint32_t> slots;
    std::vector<std::uint32_t> parts;
    Eigen::AlignedBox3f bounds;
    float outward;
    std::shared_ptr<RTCDeviceTy> device;
    std::unique_ptr<RTCSceneTy, std::constant_wrapper<rtcReleaseScene>> tree;
    Deferred<Topology> topology;
    Deferred<std::shared_ptr<const Clusters>> clusters;
    Deferred<std::shared_ptr<const mesh_lines>> edges_shed;

    auto corners(std::uint32_t triangle) const -> Eigen::Matrix3f;
    auto face(std::uint32_t triangle) const -> Eigen::Vector3f;
    auto corner_normal(std::uint32_t triangle, std::size_t corner) const -> Eigen::Vector3f;
    auto texture_axes(std::uint32_t triangle, const Eigen::Vector3f& out) const -> Eigen::Matrix3f;
    auto edges() const [[clang::lifetimebound]] -> const Topology&;
    auto rims() const [[clang::lifetimebound]] -> const mesh_lines&;
};

struct Placed {
    std::shared_ptr<const Shape> shape;
    Eigen::Matrix3f turn;
    Eigen::Vector3f origin;
    std::uint32_t identity;

    auto outside(const Eigen::Vector3f& place) const -> Eigen::Vector3f { return turn * place + origin; }

    auto inside(const Eigen::Vector3f& place) const -> Eigen::Vector3f { return turn.transpose() * (place - origin); }

    auto corners(std::uint32_t triangle) const -> Eigen::Matrix3f { return (turn * shape->corners(triangle)).colwise() + origin; }

    auto face(std::uint32_t triangle) const -> Eigen::Vector3f { return turn * shape->face(triangle); }
};

struct Surface_point {
    std::reference_wrapper<const Placed> body;
    std::uint32_t triangle;
    Eigen::Vector3f weights;

    auto within() const -> Eigen::Vector3f { return body.get().shape->corners(triangle) * weights; }

    auto place() const -> Eigen::Vector3f { return body.get().outside(within()); }

    auto face() const -> Eigen::Vector3f { return body.get().face(triangle).stableNormalized(); }

    auto normal() const -> Eigen::Vector3f;
    auto axes(mesh_space space) const -> Eigen::Matrix3f;
    auto part() const -> std::uint32_t;
};

struct Hit {
    mesh_site site;
    float distance;
};

struct Progress {
    const std::uint32_t* _Nullable cancelled{};
    double* _Nullable share{};

    auto stopped() const noexcept -> bool { return cancelled != nullptr && __atomic_load_n(cancelled, __ATOMIC_RELAXED) != 0U; }

    auto report(double done) const noexcept -> void {
        std::ranges::for_each(share != nullptr ? std::optional{std::ref(*share)} : std::nullopt, [&](double& held) { std::atomic_ref{held}.store(done, std::memory_order_relaxed); });
    }
};

}

struct mesh_shape {
    std::shared_ptr<const geometry::meshes::Shape> held;
};

struct mesh_scene {
    std::vector<geometry::meshes::Placed> bodies;
    std::unique_ptr<RTCDeviceTy, std::constant_wrapper<rtcReleaseDevice>> device;
    std::unique_ptr<RTCSceneTy, std::constant_wrapper<rtcReleaseScene>> tree;

    auto at(const mesh_site& site) const [[clang::lifetimebound]] -> std::optional<geometry::meshes::Surface_point>;
    auto cast(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> std::optional<geometry::meshes::Hit>;
    auto blocked(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> bool;
    auto nearest(const Eigen::Vector3f& point, std::uint32_t body, std::uint32_t except, float reach) const -> std::optional<geometry::meshes::Hit>;
    auto near(const Eigen::Vector3f& point, float reach, const std::function<float(std::uint32_t, std::uint32_t, float)>& visit) const -> void;
};

namespace geometry::meshes {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOUNDARIES]

template <std::invocable Operation>
auto boundary(Operation operation) noexcept -> mesh_status try {
    return std::invoke(std::move(operation));
} catch (const std::bad_alloc&) {
    return mesh_status_out_of_memory;
} catch (...) {
    return mesh_status_failed;
}

template <typename Item>
auto elements(Item* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::optional<std::span<Item>> {
#pragma clang unsafe_buffer_usage begin
    return first != nullptr || count == 0UZ ? std::optional{std::span<Item>{first, count}} : std::nullopt;
#pragma clang unsafe_buffer_usage end
}

template <typename Item>
auto wanted(Item* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::span<Item> {
    return *elements(first, first != nullptr ? count : 0UZ);
}

template <typename Item, std::invocable Make>
auto put(std::span<Item> rows, std::size_t index, const Make& make) -> void {
    std::ranges::for_each(rows.subspan(std::min(index, rows.size())) | std::views::take(1), [&](Item& row) { row = std::invoke(make); });
}

inline auto vector_of(packed_float3 value) -> Eigen::Vector3f { return {value.x, value.y, value.z}; }

inline auto packed(const Eigen::Vector3f& value) -> packed_float3 { return {.x = value.x(), .y = value.y(), .z = value.z()}; }

// --- [TRAVERSAL]

template <std::invocable<std::size_t> Work>
auto each(std::size_t count, std::size_t grain, const Progress& progress, const Work& work) -> mesh_status {
    oneapi::tbb::task_group_context context;
    std::atomic<std::size_t> done{};
    oneapi::tbb::parallel_for(
        oneapi::tbb::blocked_range<std::size_t>{0UZ, count, grain},
        [&](const oneapi::tbb::blocked_range<std::size_t>& range) {
            const bool stopped = progress.stopped() && context.cancel_group_execution();
            std::ranges::for_each(std::views::iota(range.begin(), stopped ? range.begin() : range.end()), std::ref(work));
            progress.report(static_cast<double>(done.fetch_add(range.size(), std::memory_order_relaxed) + range.size()) / static_cast<double>(count));
        },
        context);
    return context.is_group_execution_cancelled() ? mesh_status_cancelled : mesh_status_done;
}

template <typename Result, std::invocable<const Surface_point&> Measure>
auto measured(const mesh_scene& scene, std::optional<std::span<const mesh_site>> sites, std::optional<std::span<Result>> results, const Result& elsewhere, const Measure& measure) -> mesh_status {
    return sites && results ? each(sites->size(), sites_per_task, {}, [&](std::size_t index) { (*results)[index] = scene.at((*sites)[index]).transform(measure).value_or(elsewhere); })
                            : mesh_status_invalid;
}

// --- [NUMBERS]

constexpr auto mixed(std::uint64_t held, std::uint64_t next) -> std::uint64_t {
    const std::uint64_t first = (held ^ next) + 0x9E37'79B9'7F4A'7C15U;
    const std::uint64_t second = (first ^ (first >> 30U)) * 0xBF58'476D'1CE4'E5B9U;
    const std::uint64_t third = (second ^ (second >> 27U)) * 0x94D0'49BB'1331'11EBU;
    return third ^ (third >> 31U);
}

constexpr auto draw(std::uint64_t key) -> float { return static_cast<float>(key >> 40U) * 0x1p-24F; }

inline auto spread_point(std::uint64_t key, std::uint32_t index) -> Eigen::Vector2f {
    const Eigen::Vector2d steps{0.754877666246692760, 0.569840290998053266};
    const Eigen::Vector2d shift{static_cast<double>(draw(key)), static_cast<double>(draw(mixed(key, 1U)))};
    const Eigen::Vector2d place = shift + (index + 0.5) * steps;
    return (place.array() - place.array().floor()).cast<float>().matrix();
}

inline auto direction_about(const Eigen::Vector3f& axis, float cosine, float turn) -> Eigen::Vector3f {
    const Eigen::Vector3f across = axis.unitOrthogonal();
    const float sine = std::sqrt(std::max(0.0F, 1.0F - cosine * cosine));
    return sine * (std::cos(turn) * across + std::sin(turn) * axis.cross(across)) + cosine * axis;
}

inline auto lifted(const Eigen::Vector3f& place, const Eigen::Vector3f& way) -> Eigen::Vector3f {
    return place + (8.0F * std::numeric_limits<float>::epsilon() * (1.0F + place.cwiseAbs().maxCoeff())) * way;
}

// --- [SETS]

struct Disjoint_sets {
    std::vector<std::uint32_t> parents;

    explicit Disjoint_sets(std::size_t count)
        : parents(std::from_range, std::views::indices(static_cast<std::uint32_t>(count))) {}

    auto root(std::uint32_t member) -> std::uint32_t {
        return data::outcomes::iterate(member, [this](std::uint32_t at) {
            const auto above = parents[at];
            parents[at] = parents[above];
            return above == at ? std::nullopt : std::optional{parents[at]};
        });
    }

    auto join(std::uint32_t first, std::uint32_t second) -> void {
        const auto [low, high] = std::minmax({root(first), root(second)});
        parents[high] = low;
    }
};

}
