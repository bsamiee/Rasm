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
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <new>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/shading/primitives.h"
#include "scene.h"
#include "topology.hpp"

namespace geometry::meshes {

// --- [VALUES] --------------------------------------------------------------------------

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

struct Hit {
    mesh_site site;
    float distance;
};

struct Rates {
    Eigen::Matrix<float, 3, 2> scaled;
    float determinant;
};

struct Charts;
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
    Deferred<Fans> fans;
    Deferred<std::vector<mesh_edge>> stated_edges;
    Deferred<std::vector<std::uint32_t>> named_parts;
    Deferred<std::shared_ptr<const Charts>> charts;
    Deferred<std::shared_ptr<const Clusters>> clusters;

    auto corners(std::uint32_t triangle) const -> Eigen::Matrix3f;
    auto face(std::uint32_t triangle) const -> Eigen::Vector3f;
    auto corner_normal(std::uint32_t triangle, std::size_t corner) const -> Eigen::Vector3f;
    auto normal(std::uint32_t triangle, const Eigen::Vector3f& weights) const -> Eigen::Vector3f;
    auto mapped(std::uint32_t triangle) const -> Eigen::Matrix<float, 2, 3>;
    auto rates(std::uint32_t triangle, const Eigen::Matrix<float, 2, 3>& plane) const -> Rates;
    auto texture_axes(std::uint32_t triangle, const Eigen::Vector3f& out) const -> Eigen::Matrix3f;

    auto slot(std::uint32_t triangle) const -> std::uint32_t { return slots.empty() ? 0U : slots[triangle]; }

    auto part(std::uint32_t triangle) const -> std::uint32_t;
    auto edges() const [[clang::lifetimebound]] -> const Topology&;
    auto fan(std::uint32_t point) const [[clang::lifetimebound]] -> std::span<const std::uint32_t>;
    auto way_out(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> std::optional<Hit>;
};

struct Placed {
    std::shared_ptr<const Shape> shape;
    Eigen::Matrix3f turn;
    Eigen::Vector3f origin;
    std::uint32_t identity;
    bool shelters;

    auto outside(const Eigen::Vector3f& place) const -> Eigen::Vector3f { return turn * place + origin; }

    auto inside(const Eigen::Vector3f& place) const -> Eigen::Vector3f { return turn.transpose() * (place - origin); }

    auto corners(std::uint32_t triangle) const -> Eigen::Matrix3f { return (turn * shape->corners(triangle)).colwise() + origin; }

    auto face(std::uint32_t triangle) const -> Eigen::Vector3f { return turn * shape->face(triangle); }

    auto stands_as(const Placed& other) const -> bool { return shape == other.shape && (turn - other.turn).isZero(0.0F) && (origin - other.origin).isZero(0.0F); }

    auto bounds() const -> Eigen::AlignedBox3f;
};

struct Surface_point {
    std::reference_wrapper<const Placed> body;
    std::uint32_t triangle;
    Eigen::Vector3f weights;

    auto within() const -> Eigen::Vector3f { return body.get().shape->corners(triangle) * weights; }

    auto place() const -> Eigen::Vector3f { return body.get().outside(within()); }

    auto face() const -> Eigen::Vector3f { return body.get().face(triangle).stableNormalized(); }

    auto normal() const -> Eigen::Vector3f { return body.get().turn * body.get().shape->normal(triangle, weights); }

    auto textured() const -> Eigen::Matrix3f;
    auto axes(mesh_space space) const -> Eigen::Matrix3f;
    auto part() const -> std::uint32_t;
};

struct Scene {
    std::vector<Placed> bodies;
    std::unique_ptr<RTCDeviceTy, std::constant_wrapper<rtcReleaseDevice>> device;
    std::unique_ptr<RTCSceneTy, std::constant_wrapper<rtcReleaseScene>> tree;

    auto at(const mesh_site& site) const [[clang::lifetimebound]] -> std::optional<Surface_point>;
    auto cast(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> std::optional<Hit>;
    auto blocked(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> bool;
    auto nearest(const Eigen::Vector3f& point, std::uint32_t body, std::uint32_t except, float reach) const -> std::optional<Hit>;
    auto near(const Eigen::Vector3f& point, float reach, const std::function<float(std::uint32_t, std::uint32_t, float)>& visit) const -> void;
};

struct Progress {
    const std::uint32_t* _Nullable cancelled{};
    double* _Nullable share{};
    double start{};
    double part{1.0};

    auto stopped() const noexcept -> bool { return cancelled != nullptr && __atomic_load_n(cancelled, __ATOMIC_RELAXED) != 0U; }

    auto over(double first, double last) const noexcept -> Progress { return {.cancelled = cancelled, .share = share, .start = start + part * first, .part = part * (last - first)}; }

    auto report(double done) const noexcept -> void;
};

}

struct mesh_shape {
    std::shared_ptr<const geometry::meshes::Shape> held;
};

struct mesh_scene {
    std::shared_ptr<const geometry::meshes::Scene> held;
};

namespace geometry::meshes {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto moved(const Scene& before, const Scene& after) -> std::vector<Eigen::AlignedBox3f>;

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

template <std::size_t Lanes>
auto elements(void* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::optional<std::span<std::array<float, Lanes>>> {
    return elements(static_cast<std::array<float, Lanes>*>(first), count);
}

template <std::size_t Lanes>
auto wanted(void* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::span<std::array<float, Lanes>> {
    return wanted(static_cast<std::array<float, Lanes>*>(first), count);
}

template <std::size_t Lanes>
auto wanted(const void* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::span<const std::array<float, Lanes>> {
    return wanted(static_cast<const std::array<float, Lanes>*>(first), count);
}

template <typename Item, std::invocable Make>
auto put(std::span<Item> rows, std::size_t index, const Make& make) -> void {
    std::ranges::for_each(rows.subspan(std::min(index, rows.size())) | std::views::take(1), [&](Item& row) { row = std::invoke(make); });
}

template <typename Item>
auto listed(std::span<const Item> found, std::span<Item> rows, std::size_t& count) -> mesh_status {
    std::ranges::copy(found | std::views::take(static_cast<std::ptrdiff_t>(rows.size())), rows.begin());
    count = found.size();
    return mesh_status_done;
}

inline auto Progress::report(double done) const noexcept -> void {
    std::ranges::for_each(wanted(share, 1UZ), [&](double& held) { std::atomic_ref{held}.store(start + part * done, std::memory_order_relaxed); });
}

inline auto vector_of(packed_float3 value) -> Eigen::Vector3f { return {value.x, value.y, value.z}; }

inline auto packed(const Eigen::Vector3f& value) -> packed_float3 { return {.x = value.x(), .y = value.y(), .z = value.z()}; }

inline auto packed(const Eigen::Vector3f& value, float fourth) -> std::array<float, 4> { return {value.x(), value.y(), value.z(), fourth}; }

inline auto weights_of(const mesh_site& site) -> Eigen::Vector3f { return {1.0F - site.weights.x - site.weights.y, site.weights.x, site.weights.y}; }

// --- [TRAVERSAL]

template <std::invocable<std::size_t> Work>
auto each(std::size_t count, std::size_t grain, const Work& work) -> void {
    oneapi::tbb::parallel_for(oneapi::tbb::blocked_range<std::size_t>{0UZ, count, grain},
        [&](const oneapi::tbb::blocked_range<std::size_t>& range) { std::ranges::for_each(std::views::iota(range.begin(), range.end()), std::ref(work)); });
}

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

template <typename Result, std::invocable<const Surface_point&, const mesh_site&> Measure>
auto measured(const Scene& scene, std::optional<std::span<const mesh_site>> sites, std::optional<std::span<Result>> results, const Result& elsewhere, const Measure& measure) -> mesh_status {
    const auto read = [&](std::size_t index) {
        const auto& site = (*sites)[index];
        (*results)[index] = scene.at(site).transform([&](const Surface_point& point) { return std::invoke(measure, point, site); }).value_or(elsewhere);
    };
    return sites && results ? each(sites->size(), sites_per_task, Progress{}, read) : mesh_status_invalid;
}

inline auto query_at(const Eigen::Vector3f& point, float radius) -> RTCPointQuery { return {.x = point.x(), .y = point.y(), .z = point.z(), .time = 0.0F, .radius = radius}; }

inline auto search(RTCScene _Nonnull tree, RTCPointQuery& query, RTCPointQueryFunction _Nonnull visit, void* _Nonnull asked) -> void {
    RTCPointQueryContext context;
    rtcInitPointQueryContext(&context);
    rtcPointQuery(tree, &query, &context, visit, asked);
}

inline auto narrowed(RTCPointQuery& query, float radius) -> bool {
    const bool shrunk = radius < query.radius;
    query.radius = radius;
    return shrunk;
}

// --- [NUMBERS]

constexpr auto mixed(std::uint64_t held, std::uint64_t next) -> std::uint64_t {
    const std::uint64_t first = (held ^ next) + 0x9E37'79B9'7F4A'7C15U;
    const std::uint64_t second = (first ^ (first >> 30U)) * 0xBF58'476D'1CE4'E5B9U;
    const std::uint64_t third = (second ^ (second >> 27U)) * 0x94D0'49BB'1331'11EBU;
    return third ^ (third >> 31U);
}

inline auto spread_point(std::uint32_t index) -> Eigen::Vector2f {
    const Eigen::Vector2d steps{0.754877666246692760, 0.569840290998053266};
    const Eigen::Vector2d place = (index + 0.5) * steps;
    return (place.array() - place.array().floor()).cast<float>().matrix();
}

inline auto direction_about(const Eigen::Vector3f& axis, float cosine, float turn) -> Eigen::Vector3f {
    const Eigen::Vector3f across = axis.unitOrthogonal();
    const float sine = std::sqrt(std::max(0.0F, 1.0F - cosine * cosine));
    return sine * (std::cos(turn) * across + std::sin(turn) * axis.cross(across)) + cosine * axis;
}

inline auto turned_to(const Eigen::Vector3f& axis) -> Eigen::Matrix3f { return Eigen::Quaternionf::FromTwoVectors(Eigen::Vector3f::UnitZ(), axis).toRotationMatrix(); }

inline auto lifted(const Eigen::Vector3f& place, const Eigen::Vector3f& way) -> Eigen::Vector3f {
    return place + (8.0F * std::numeric_limits<float>::epsilon() * (1.0F + place.cwiseAbs().maxCoeff())) * way;
}

}
