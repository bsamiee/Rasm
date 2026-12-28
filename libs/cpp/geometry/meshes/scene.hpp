#pragma once

#include <embree4/rtcore.h>
#include <oneapi/tbb/blocked_range.h>
#include <oneapi/tbb/parallel_for.h>
#include <oneapi/tbb/task_arena.h>
#include <oneapi/tbb/task_group.h>

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <mutex>
#include <new>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/shading/primitives.h"
#include "scene.h"
#include "topology.hpp"

namespace geometry::meshes {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr std::size_t sites_per_task = 256UZ;

// --- [TYPES] ---------------------------------------------------------------------------

struct Progress {
    const std::uint32_t* _Nullable cancelled{};
    double* _Nullable share{};
    double weight{1.0};

    auto stopped() const noexcept -> bool { return cancelled != nullptr && __atomic_load_n(cancelled, __ATOMIC_RELAXED) != 0U; }

    auto part(double held) const noexcept -> Progress { return {.cancelled = cancelled, .share = share, .weight = weight * held}; }

    auto stand(double done) const noexcept -> void {
        std::ranges::for_each(data::outcomes::borrowed(share), [&](double& held) { std::atomic_ref{held}.store(done, std::memory_order_relaxed); });
    }

    auto advance(double done) const noexcept -> void {
        std::ranges::for_each(data::outcomes::borrowed(share), [&](double& held) { std::atomic_ref{held}.fetch_add(weight * done, std::memory_order_relaxed); });
    }
};

struct Tree_progress {
    Progress progress;
    std::atomic<double> done{};

    auto report(double share) -> bool {
        progress.advance(share - done.exchange(share, std::memory_order_relaxed));
        return !progress.stopped();
    }
};

template <typename Value>
class Deferred {
public:
    auto operator*() const noexcept [[clang::lifetimebound]] -> const Value& { return *value_; }

    template <std::invocable<const Progress&> Build>
    auto make(const Progress& progress, const Build& build) const -> std::expected<void, mesh_status> {
        const auto turn = [&](bool taken) -> std::expected<std::optional<bool>, mesh_status> {
            constexpr std::chrono::milliseconds patience{20};
            return data::outcomes::require(taken || !progress.stopped(), mesh_status_cancelled).transform([&] { return taken ? std::nullopt : std::optional{turn_.try_lock_for(patience)}; });
        };
        const auto known = [&] {
            progress.advance(1.0);
            return std::expected<void, mesh_status>{};
        };
        const auto built = [&] { return oneapi::tbb::this_task_arena::isolate([&] { return std::invoke(build, progress); }).transform([&](Value&& made) { value_.emplace(std::move(made)); }); };
        return data::outcomes::iterate(false, turn).and_then([&](bool) {
            const std::lock_guard held{turn_, std::adopt_lock};
            return value_ ? known() : built();
        });
    }

private:
    mutable std::timed_mutex turn_;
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
    Deferred<Bins> fans;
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

    auto part(std::uint32_t triangle) const -> std::uint32_t { return parts.empty() ? (*named_parts)[triangle] : parts[triangle]; }

    auto edges() const [[clang::lifetimebound]] -> const Topology& { return *topology; }

    auto fan(std::uint32_t point) const [[clang::lifetimebound]] -> std::span<const std::uint32_t> { return (*fans).of(point); }

    auto connect(const Progress& progress) const -> std::expected<void, mesh_status>;
    auto name_parts(const Progress& progress) const -> std::expected<void, mesh_status>;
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
    std::optional<Eigen::Matrix<float, 3, 2>> ways{};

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

auto outcome_of(RTCDevice _Nonnull device) -> std::expected<void, mesh_status>;

auto axes_along(const Eigen::Matrix<float, 3, 2>& ways, const Eigen::Vector3f& out) -> Eigen::Matrix3f;

// --- [BOUNDARIES]

template <std::invocable<const Progress&> Operation>
auto boundary(const Progress& progress, Operation operation) noexcept -> mesh_status try {
    progress.stand(0.0);
    return data::outcomes::require(!progress.stopped(), mesh_status_cancelled)
        .and_then([&] { return std::invoke(operation, progress); })
        .transform([&] { progress.stand(1.0); })
        .error_or(mesh_status_done);
} catch (const std::bad_alloc&) {
    return mesh_status_out_of_memory;
} catch (...) {
    return mesh_status_failed;
}

template <typename Item>
auto elements(Item* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::expected<std::span<Item>, mesh_status> {
    return data::outcomes::require(first != nullptr || count == 0UZ, mesh_status_invalid).transform([=] { return data::outcomes::borrowed(first, count); });
}

template <typename Packed>
auto lanes(Packed* _Nullable first [[clang::lifetimebound]]) noexcept -> std::array<float, sizeof(Packed) / sizeof(float)>* _Nullable {
    return static_cast<std::array<float, sizeof(Packed) / sizeof(float)>*>(static_cast<void*>(first));
}

template <typename Packed>
auto lanes(const Packed* _Nullable first [[clang::lifetimebound]]) noexcept -> const std::array<float, sizeof(Packed) / sizeof(float)>* _Nullable {
    return static_cast<const std::array<float, sizeof(Packed) / sizeof(float)>*>(static_cast<const void*>(first));
}

template <typename Item, std::invocable Make>
auto put(std::span<Item> rows, std::size_t index, const Make& make) -> void {
    std::ranges::for_each(rows.subspan(std::min(index, rows.size())) | std::views::take(1), [&](Item& row) { row = std::invoke(make); });
}

template <typename Item>
auto list(std::span<const Item> found, std::span<Item> rows, std::size_t& count) -> void {
    std::ranges::copy(found | std::views::take(static_cast<std::ptrdiff_t>(rows.size())), rows.begin());
    count = found.size();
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
auto each(std::size_t count, std::size_t grain, const Progress& progress, const Work& work) -> std::expected<void, mesh_status> {
    oneapi::tbb::task_group_context context;
    oneapi::tbb::parallel_for(
        oneapi::tbb::blocked_range<std::size_t>{0UZ, count, grain},
        [&](const oneapi::tbb::blocked_range<std::size_t>& range) {
            const bool stopped = progress.stopped() && context.cancel_group_execution();
            std::ranges::for_each(std::views::iota(range.begin(), stopped ? range.begin() : range.end()), std::ref(work));
            progress.advance(static_cast<double>(range.size()) / static_cast<double>(count));
        },
        context);
    return data::outcomes::require(!context.is_group_execution_cancelled(), mesh_status_cancelled);
}

template <std::invocable<std::size_t> Work>
auto each_in_turn(std::size_t count, const Progress& progress, const Work& work) -> std::expected<void, mesh_status> {
    constexpr std::size_t run = 1UZ << 16U;
    return data::outcomes::each(std::views::stride(std::views::indices(count), static_cast<std::ptrdiff_t>(run)), [&](std::size_t first) {
        const auto last = std::min(first + run, count);
        std::ranges::for_each(std::views::iota(first, last), std::ref(work));
        progress.advance(static_cast<double>(last - first) / static_cast<double>(count));
        return data::outcomes::require(!progress.stopped(), mesh_status_cancelled);
    });
}

template <typename Item, typename Each>
auto binned(std::size_t bins, std::size_t count, const Progress& progress, const Item& item_at, const Each& each_bin) -> std::expected<Bins, mesh_status> {
    Bins made{.starts = std::vector<std::size_t>(bins + 1UZ), .items = {}};
    const auto tally = [&](std::size_t index) { std::invoke(each_bin, std::invoke(item_at, index), [&](std::size_t bin) { ++made.starts[bin + 1UZ]; }); };
    const auto fill = [&] {
        std::partial_sum(made.starts.begin(), made.starts.end(), made.starts.begin());
        made.items.resize(made.starts.back());
        std::vector<std::size_t> filled(made.starts.begin(), std::ranges::prev(made.starts.end()));
        return each_in_turn(count, progress.part(0.5), [&](std::size_t index) {
            const std::uint32_t item = std::invoke(item_at, index);
            std::invoke(each_bin, item, [&](std::size_t bin) { made.items[filled[bin]++] = item; });
        });
    };
    return each_in_turn(count, progress.part(0.5), tally).and_then(fill).transform([&] { return std::move(made); });
}

template <std::invocable<std::uint32_t, float> Visit>
auto each_near(RTCScene _Nonnull tree, const Eigen::Vector3f& point, float reach, Visit visit) -> float {
    RTCPointQueryContext context;
    rtcInitPointQueryContext(&context);
    RTCPointQuery query{.x = point.x(), .y = point.y(), .z = point.z(), .time = 0.0F, .radius = reach};
    constexpr auto narrow = [](RTCPointQueryFunctionArguments* arguments) static {
        const float radius = std::invoke(*static_cast<Visit*>(arguments->userPtr), arguments->primID, arguments->query->radius);
        return std::exchange(arguments->query->radius, radius) > radius;
    };
    rtcPointQuery(tree, &query, &context, narrow, &visit);
    return query.radius;
}

inline auto bounds_between(const Eigen::Vector3f& low, const Eigen::Vector3f& high) -> RTCBounds {
    return {.lower_x = low.x(), .lower_y = low.y(), .lower_z = low.z(), .align0 = 0.0F, .upper_x = high.x(), .upper_y = high.y(), .upper_z = high.z(), .align1 = 0.0F};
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
