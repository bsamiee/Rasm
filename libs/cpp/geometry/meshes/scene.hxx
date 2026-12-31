#pragma once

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
#include <type_traits>
#include <utility>
#include <vector>

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <embree4/rtcore_common.h>
#include <embree4/rtcore_device.h>
#include <embree4/rtcore_geometry.h>
#include <embree4/rtcore_scene.h>
#include <oneapi/tbb/blocked_range.h>
#include <oneapi/tbb/parallel_for.h>
#include <oneapi/tbb/parallel_sort.h>
#include <oneapi/tbb/task_arena.h>
#include <oneapi/tbb/task_group.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"

#include "scene.h" // IWYU pragma: export

namespace geometry::meshes {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto absent = std::numeric_limits<std::uint32_t>::max();
inline constexpr mesh_site nowhere{.body = absent, .triangle = 0U, .weights = {}, .coverage = 0.0F};

inline constexpr std::size_t sites_per_task = 256UZ;
inline constexpr std::size_t items_per_task = 4096UZ;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PROGRESS]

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
    auto operator*() const noexcept [[clang::lifetimebound]] -> const Value& { return *ready_.load(std::memory_order_acquire); }

    template <std::invocable<const Progress&> Build>
    auto make(const Progress& progress, const Build& build) const -> std::expected<void, mesh_status> {
        constexpr std::chrono::milliseconds patience{20};
        const auto known = [&] {
            progress.advance(1.0);
            return std::expected<void, mesh_status>{};
        };
        const auto build_locked = [&] {
            std::unique_lock held{turn_, std::defer_lock};
            const bool taken = data::outcomes::iterate(false, [&](bool locked) { return locked || progress.stopped() ? std::nullopt : std::optional{held.try_lock_for(patience)}; });
            return data::outcomes::require(taken, mesh_status_cancelled).and_then([&] {
                return value_ ? known() : oneapi::tbb::this_task_arena::isolate([&] { return std::invoke(build, progress); }).transform([&](Value&& made) {
                    value_ = std::make_unique<const Value>(std::move(made));
                    ready_.store(value_.get(), std::memory_order_release);
                });
            });
        };
        return data::outcomes::require(!progress.stopped(), mesh_status_cancelled).and_then([&] { return ready_.load(std::memory_order_acquire) != nullptr ? known() : build_locked(); });
    }

private:
    mutable std::timed_mutex turn_;
    mutable std::unique_ptr<const Value> value_;
    mutable std::atomic<const Value*> ready_{nullptr};
};

// --- [EDGES]

struct Dihedral {
    Eigen::Vector3f normal;
    float turn{};
};

struct Topology {
    std::vector<mesh_edge> edges;
    std::vector<Dihedral> dihedrals;
    std::vector<std::array<std::uint32_t, 3>> sides;
    std::vector<std::array<std::uint32_t, 3>> across;
    std::vector<Eigen::Vector3f> normals;
    std::vector<float> areas;

    auto beyond(std::uint32_t triangle, std::uint32_t side) const -> std::optional<std::uint32_t> {
        const auto corner = across[triangle][side];
        return corner != absent ? std::optional{corner} : std::nullopt;
    }
};

struct Entry {
    std::uint32_t triangle{};
    std::uint32_t side{};
    Eigen::Vector3f weights;
};

struct Walk {
    std::uint32_t triangle{};
    Eigen::Vector3f weights;
    Eigen::Vector3f heading;
    Eigen::Matrix<float, 3, 2> axes;
    float left{};
    std::uint32_t crossings{};
};

// --- [TRAVERSAL]

struct Bins {
    std::vector<std::size_t> starts;
    std::vector<std::uint32_t> items;

    auto count() const noexcept -> std::size_t { return starts.size() - 1UZ; }

    auto of(std::size_t bin) const [[clang::lifetimebound]] -> std::span<const std::uint32_t> { return std::span{items}.subspan(starts[bin], starts[bin + 1UZ] - starts[bin]); }
};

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

// --- [SHAPES]

struct Hit {
    mesh_site site;
    float distance;
};

struct Rates {
    Eigen::Matrix<float, 3, 2> scaled;
    float determinant{};
};

struct Charts;
struct Clusters;

struct Shape {
    std::vector<Eigen::Vector3f> points;
    std::vector<std::array<std::uint32_t, 3>> triangles;
    std::vector<Eigen::Vector3f> normals;
    std::vector<Eigen::Vector2f> coordinates;
    std::vector<std::uint32_t> slots;
    std::vector<std::uint32_t> parts;
    Eigen::AlignedBox3f bounds;
    float outward{1.0F};
    Deferred<std::unique_ptr<RTCSceneTy, std::constant_wrapper<rtcReleaseScene>>> tree;
    Deferred<Topology> topology;
    Deferred<Bins> fans;
    Deferred<std::vector<std::uint32_t>> named_parts;
    Deferred<std::shared_ptr<const Charts>> charts;
    Deferred<std::shared_ptr<const Clusters>> clusters;

    auto edges() const [[clang::lifetimebound]] -> const Topology& { return *topology; }

    auto fan(std::uint32_t point) const [[clang::lifetimebound]] -> std::span<const std::uint32_t> { return (*fans).of(point); }

    auto slot(std::uint32_t triangle) const -> std::uint32_t { return slots.empty() ? 0U : slots[triangle]; }

    auto along(std::uint32_t edge) const -> Eigen::Vector3f { return points[edges().edges[edge].ends[1]] - points[edges().edges[edge].ends[0]]; }

    auto side(std::uint32_t triangle, std::uint32_t corner) const -> Eigen::Vector3f { return points[triangles[triangle][(corner + 1U) % 3U]] - points[triangles[triangle][corner]]; }

    auto corners(std::uint32_t triangle) const -> Eigen::Matrix3f {
        const auto& [first, second, third] = triangles[triangle];
        return (Eigen::Matrix3f{} << points[first], points[second], points[third]).finished();
    }

    auto face(std::uint32_t triangle) const -> Eigen::Vector3f { return outward * side(triangle, 0U).cross(-side(triangle, 2U)); }

    auto mapped(std::uint32_t triangle) const -> Eigen::Matrix<float, 2, 3> {
        const auto first = 3UZ * triangle;
        return (Eigen::Matrix<float, 2, 3>{} << coordinates[first], coordinates[first + 1UZ], coordinates[first + 2UZ]).finished();
    }

    auto rates(std::uint32_t triangle, const Eigen::Matrix<float, 2, 3>& plane) const -> Rates;
    auto normal(std::uint32_t triangle, const Eigen::Vector3f& weights) const -> Eigen::Vector3f;

    auto connect(const Progress& progress) const -> std::expected<void, mesh_status>;
    auto grow(const Progress& progress) const -> std::expected<void, mesh_status>;
    auto name_parts(const Progress& progress) const -> std::expected<void, mesh_status>;

    auto way_out(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> std::optional<Hit>;
};

// --- [PLACES]

struct Placed {
    std::shared_ptr<const Shape> shape;
    Eigen::Matrix3f turn;
    Eigen::Vector3f origin;
    std::uint32_t identity{};
    bool shelters{};

    auto frame() const -> Eigen::Matrix<float, 3, 4> { return (Eigen::Matrix<float, 3, 4>{} << turn, origin).finished(); }

    auto outside(const Eigen::Vector3f& place) const -> Eigen::Vector3f { return turn * place + origin; }

    auto corners(std::uint32_t triangle) const -> Eigen::Matrix3f { return (turn * shape->corners(triangle)).colwise() + origin; }

    auto face(std::uint32_t triangle) const -> Eigen::Vector3f { return turn * shape->face(triangle); }

    auto stands_as(const Placed& other) const -> bool { return shape == other.shape && (frame() - other.frame()).isZero(0.0F); }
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

    auto axes(mesh_space space) const -> Eigen::Matrix3f;
    auto part() const -> std::uint32_t;
};

struct Scene {
    std::vector<Placed> bodies;
    std::unique_ptr<RTCSceneTy, std::constant_wrapper<rtcReleaseScene>> tree;

    auto at(const mesh_site& site) const [[clang::lifetimebound]] -> std::optional<Surface_point>;

    auto cast(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> std::optional<Hit>;
    auto blocked(const Eigen::Vector3f& origin, const Eigen::Vector3f& direction, float reach) const -> bool;
    auto nearest(const Eigen::Vector3f& point, std::uint32_t body, std::uint32_t except, float reach) const -> std::optional<Hit>;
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

// --- [SCENES]

auto moved(const Scene& before, const Scene& after) -> std::vector<Eigen::AlignedBox3f>;

// --- [EDGES]

auto connected(const Shape& shape, const Progress& progress) -> std::expected<Topology, mesh_status>;
auto entered(const Shape& shape, const Entry& from) -> std::optional<Entry>;
auto walked(const Shape& shape, const Walk& start) -> Walk;

template <int Rows>
auto share_along(const Eigen::Vector<float, Rows>& start, const Eigen::Vector<float, Rows>& end, const Eigen::Vector<float, Rows>& point) -> float {
    const Eigen::Vector<float, Rows> side = end - start;
    const float length = side.squaredNorm();
    return length > 0.0F ? std::clamp(side.dot(point - start) / length, 0.0F, 1.0F) : 0.0F;
}

inline auto on_side(std::uint32_t side, float share) -> Eigen::Vector3f { return (1.0F - share) * Eigen::Vector3f::Unit(side) + share * Eigen::Vector3f::Unit((side + 1U) % 3U); }

template <int Rows>
auto nearest_on_side(const Eigen::Matrix<float, Rows, 3>& corners, std::uint32_t side, const Eigen::Vector<float, Rows>& point) -> Eigen::Vector3f {
    return on_side(side, share_along<Rows>(corners.col(side), corners.col((side + 1U) % 3U), point));
}

template <int Rows>
auto nearest_on_rim(const Eigen::Matrix<float, Rows, 3>& corners, const Eigen::Vector<float, Rows>& point) -> Eigen::Vector3f {
    const std::array sides{nearest_on_side<Rows>(corners, 0U, point), nearest_on_side<Rows>(corners, 1U, point), nearest_on_side<Rows>(corners, 2U, point)};
    return *std::ranges::min_element(sides, {}, [&](const Eigen::Vector3f& weights) { return (corners * weights - point).squaredNorm(); });
}

// --- [TREES]

auto device() -> RTCDeviceTy&;
auto device_outcome() -> std::expected<void, mesh_status>;

auto tree_over(std::span<const std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>>> geometries, const Progress& progress)
    -> std::expected<std::unique_ptr<RTCSceneTy, std::constant_wrapper<rtcReleaseScene>>, mesh_status>;

template <std::invocable<std::uint32_t, std::uint32_t, float> Visit>
auto each_near(RTCSceneTy& tree, const Eigen::Vector3f& point, float reach, Visit visit) -> void {
    RTCPointQueryContext context{};
    rtcInitPointQueryContext(&context);
    RTCPointQuery query{.x = point.x(), .y = point.y(), .z = point.z(), .time = 0.0F, .radius = reach};
    constexpr auto narrow = [](RTCPointQueryFunctionArguments* arguments) static {
        const float radius = std::invoke(*static_cast<Visit*>(arguments->userPtr), arguments->context->instID[0], arguments->primID, arguments->query->radius);
        return std::exchange(arguments->query->radius, radius) > radius;
    };
    rtcPointQuery(&tree, &query, &context, narrow, &visit);
}

// --- [BOUNDARIES]

template <std::invocable Operation>
auto attempted(Operation operation) noexcept -> std::invoke_result_t<Operation&> try {
    return std::invoke(operation);
} catch (const std::bad_alloc&) {
    return std::unexpected{mesh_status_out_of_memory};
} catch (...) {
    return std::unexpected{mesh_status_failed};
}

template <std::invocable<const Progress&> Operation>
auto boundary(const Progress& progress, Operation operation) noexcept -> mesh_status {
    return attempted([&] {
        progress.stand(0.0);
        return data::outcomes::require(!progress.stopped(), mesh_status_cancelled).and_then([&] { return std::invoke(operation, progress); }).transform([&] { progress.stand(1.0); });
    }).error_or(mesh_status_done);
}

template <typename Item>
auto elements(Item* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::expected<std::span<Item>, mesh_status> {
    return data::outcomes::require(first != nullptr || count == 0UZ, mesh_status_invalid).transform([=] { return data::outcomes::borrowed(first, count); });
}

template <std::size_t Lanes>
auto lanes(void* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::span<std::array<float, Lanes>> {
    return data::outcomes::borrowed(static_cast<std::array<float, Lanes>*>(first), count);
}

template <std::size_t Lanes>
auto lanes(const void* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::span<const std::array<float, Lanes>> {
    return data::outcomes::borrowed(static_cast<const std::array<float, Lanes>*>(first), count);
}

template <typename Item, std::invocable Make>
auto put(std::span<Item> rows, std::size_t index, const Make& make) -> void {
    std::ranges::for_each(data::outcomes::at(rows, index), [&](Item& row) { row = std::invoke(make); });
}

template <typename Item>
auto put(std::span<Item> rows, std::size_t index, const std::type_identity_t<Item>& value) -> void {
    std::ranges::for_each(data::outcomes::at(rows, index), [&](Item& row) { row = value; });
}

template <typename Item>
auto list(std::span<const Item> found, std::span<Item> rows, std::size_t& count) -> void {
    std::ranges::copy(found.first(std::min(found.size(), rows.size())), rows.begin());
    count = found.size();
}

inline auto vector_of(packed_float3 value) -> Eigen::Vector3f { return {value.x, value.y, value.z}; }

inline auto packed(const Eigen::Vector3f& value) -> packed_float3 { return {.x = value.x(), .y = value.y(), .z = value.z()}; }

inline auto packed(const Eigen::Vector3f& value, float fourth) -> std::array<float, 4> { return {value.x(), value.y(), value.z(), fourth}; }

inline auto weights_of(const mesh_site& site) -> Eigen::Vector3f { return {1.0F - site.weights.x - site.weights.y, site.weights.x, site.weights.y}; }

// --- [TRAVERSAL]

template <std::invocable<std::size_t> Work>
auto each(std::size_t count, std::size_t grain, const Progress& progress, const Work& work) -> std::expected<void, mesh_status> {
    const auto serial = [&] {
        std::ranges::for_each(std::views::indices(count), std::ref(work));
        progress.advance(1.0);
        return data::outcomes::require(!progress.stopped(), mesh_status_cancelled);
    };
    const auto parallel = [&] {
        oneapi::tbb::task_group_context context;
        oneapi::tbb::parallel_for(
            oneapi::tbb::blocked_range<std::size_t>{0UZ, count, grain},
            [&](const oneapi::tbb::blocked_range<std::size_t>& range) {
                const bool stopped = progress.stopped() && (context.cancel_group_execution() || context.is_group_execution_cancelled());
                std::ranges::for_each(std::views::iota(range.begin(), stopped ? range.begin() : range.end()), std::ref(work));
                progress.advance(static_cast<double>(range.size()) / static_cast<double>(count));
            },
            context);
        return data::outcomes::require(!context.is_group_execution_cancelled(), mesh_status_cancelled);
    };
    return data::outcomes::require(!progress.stopped(), mesh_status_cancelled).and_then([&] { return count <= grain ? serial() : parallel(); });
}

template <std::ranges::random_access_range Rows, typename Compare = std::ranges::less>
    requires std::ranges::sized_range<Rows>
auto sort_range(Rows& rows, Compare compare = {}) -> void {
    const auto serial = [&] { std::ranges::sort(rows, compare); };
    const auto parallel = [&] { oneapi::tbb::parallel_sort(std::ranges::begin(rows), std::ranges::end(rows), compare); };
    std::ranges::size(rows) < items_per_task ? serial() : parallel();
}

template <typename Item>
auto deduplicate(std::vector<Item>& rows) -> void {
    sort_range(rows);
    const auto extra = std::ranges::unique(rows);
    rows.erase(extra.begin(), extra.end());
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

template <typename Items, typename Each>
    requires std::ranges::random_access_range<const Items> && std::ranges::sized_range<const Items>
auto binned(std::size_t bins, const Items& items, const Progress& progress, const Each& each_bin) -> std::expected<Bins, mesh_status> {
    Bins made{.starts = std::vector<std::size_t>(bins + 1UZ), .items = {}};
    const auto item_at = [first = std::ranges::begin(items)](std::size_t index) { return *std::ranges::next(first, static_cast<std::ranges::range_difference_t<const Items>>(index)); };
    const auto tally = [&](std::size_t index) { std::invoke(each_bin, item_at(index), [&](std::size_t bin) { ++made.starts[bin + 1UZ]; }); };
    const auto fill = [&] {
        std::partial_sum(made.starts.begin(), made.starts.end(), made.starts.begin());
        made.items.resize(made.starts.back());
        std::vector<std::size_t> filled(made.starts.begin(), std::ranges::prev(made.starts.end()));
        return each_in_turn(std::ranges::size(items), progress.part(0.5), [&](std::size_t index) {
            const auto item = item_at(index);
            std::invoke(each_bin, item, [&](std::size_t bin) { made.items[filled[bin]++] = item; });
        });
    };
    return each_in_turn(std::ranges::size(items), progress.part(0.5), tally).and_then(fill).transform([&] { return std::move(made); });
}

// --- [NUMBERS]

inline auto spread_point(std::uint32_t index) -> Eigen::Vector2f {
    const Eigen::Vector2d steps{0.754877666246692760, 0.569840290998053266};
    const Eigen::Vector2d place = (index + 0.5) * steps;
    return (place.array() - place.array().floor()).cast<float>().matrix();
}

template <typename Scalar>
auto tangent_basis(const Eigen::Vector3<Scalar>& normal) -> Eigen::Matrix<Scalar, 3, 2> {
    const Eigen::Vector3<Scalar> across = normal.unitOrthogonal();
    return (Eigen::Matrix<Scalar, 3, 2>{} << across, normal.cross(across)).finished();
}

inline auto direction_about(const Eigen::Vector3f& axis, float cosine, float turn) -> Eigen::Vector3f {
    return std::sqrt(std::max(0.0F, 1.0F - cosine * cosine)) * (tangent_basis(axis) * Eigen::Vector2f{std::cos(turn), std::sin(turn)}) + cosine * axis;
}

inline auto turned_to(const Eigen::Vector3f& axis) -> Eigen::Matrix3f { return Eigen::Quaternionf::FromTwoVectors(Eigen::Vector3f::UnitZ(), axis).toRotationMatrix(); }

inline auto angle_between(const Eigen::Vector3f& first, const Eigen::Vector3f& second) -> float { return std::acos(std::clamp(first.dot(second), -1.0F, 1.0F)); }

inline auto lifted(const Eigen::Vector3f& place, const Eigen::Vector3f& way) -> Eigen::Vector3f {
    return place + (8.0F * std::numeric_limits<float>::epsilon() * (1.0F + place.cwiseAbs().maxCoeff())) * way;
}

}
