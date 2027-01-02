#include "openness.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include <Eigen/Core>
#include <Eigen/Geometry>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/parameters/vectors.h"

#include "atlas.hxx"
#include "scene.hxx"

namespace geometry::meshes {

namespace {

using data::outcomes::borrowed;
using data::outcomes::require;

// --- [TYPES] ---------------------------------------------------------------------------

struct Look {
    std::vector<Eigen::Vector3f> ways;
    Eigen::Vector3f center;
    float reach{};
    float reference{};
    bool own{};
};

struct Open_sum {
    Eigen::Vector3f way{Eigen::Vector3f::Zero()};
    float open{};
    float received{};
    float total{};
};

struct Way_out {
    float thinness{};
    Hit end{.site = nowhere, .distance = std::numeric_limits<float>::infinity()};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rays_for(float error) -> std::uint32_t {
    constexpr auto least = 16.0F;
    constexpr auto most = 65536.0F;
    return static_cast<std::uint32_t>(std::clamp(std::ceil(std::pow(std::max(error, std::numeric_limits<float>::min()), -4.0F / 3.0F)), least, most));
}

auto look_of(const mesh_openness& asked) -> Look {
    const Eigen::Vector3f stated = vector_of(asked.toward);
    const bool own = stated.isZero(0.0F);
    const Eigen::Vector3f center = own ? Eigen::Vector3f{Eigen::Vector3f::UnitZ()} : Eigen::Vector3f{stated.stableNormalized()};
    const float narrow = std::cos(asked.spread);
    const float level = std::max(0.0F, narrow);
    const auto way = [&](std::uint32_t index) -> Eigen::Vector3f {
        const Eigen::Vector2f share = spread_point(index);
        return direction_about(center, own ? std::sqrt(1.0F - share.x() * (1.0F - level * level)) : 1.0F - share.x() * (1.0F - narrow), 2.0F * std::numbers::pi_v<float> * share.y());
    };
    auto ways = std::views::indices(rays_for(asked.error)) | std::views::transform(way) | std::ranges::to<std::vector>();
    const float reference = own ? static_cast<float>(ways.size()) : std::ranges::fold_left(ways, 0.0F, [&](float sum, const Eigen::Vector3f& dir) { return sum + std::max(0.0F, dir.dot(center)); });
    return {.ways = std::move(ways), .center = center, .reach = asked.reach > 0.0F ? asked.reach : std::numeric_limits<float>::infinity(), .reference = reference, .own = own};
}

auto valid(const mesh_openness& asked) -> bool {
    return vector_of(asked.toward).allFinite() && asked.error > 0.0F && std::isfinite(asked.error) && asked.spread >= 0.0F && asked.spread <= std::numbers::pi_v<float> && asked.reach >= 0.0F
           && std::isfinite(asked.reach) && asked.space <= mesh_space_raster;
}

// --- [OPENNESS]

auto exposure(const Scene& scene, const Look& look, const Surface_point& point, bool with_open) -> Open_sum {
    constexpr auto faint = 1.0e-6F;
    const Eigen::Vector3f face = point.face();
    const Eigen::Vector3f out = point.normal();
    const Eigen::Vector3f origin = lifted(point.place(), face);
    const Eigen::Matrix3f turn = look.own ? turned_to(out) : Eigen::Matrix3f{Eigen::Matrix3f::Identity()};
    const auto sum = std::ranges::fold_left(look.ways, Open_sum{}, [&](const Open_sum& held, const Eigen::Vector3f& stated) {
        const Eigen::Vector3f way = look.own ? Eigen::Vector3f{turn * stated} : stated;
        const float struck = look.own ? 1.0F : std::max(0.0F, way.dot(out));
        const float open = (with_open || struck > 0.0F) && way.dot(face) >= 0.0F && !scene.blocked(origin, way, look.reach) ? 1.0F : 0.0F;
        return Open_sum{
            .way = held.way + (open * (struck + faint)) * way, .open = held.open + open * (struck + faint), .received = held.received + open * struck, .total = held.total + struck + faint
        };
    });
    return {.way = sum.way / sum.total + faint * face, .open = sum.open / sum.total, .received = look.reference > 0.0F ? sum.received / look.reference : 0.0F, .total = 1.0F};
}

auto shelters(const Cell_reach& cell, const Placed& body, const Eigen::AlignedBox3f& other, const mesh_openness& asked) -> bool {
    constexpr auto kept_share = 0.5F;
    constexpr auto least = std::numeric_limits<float>::min();
    const Eigen::Vector3f center = body.outside(cell.bounds.center());
    const Eigen::Vector3f out = body.turn * cell.facing;
    const Eigen::Vector3f away = other.center() - center;
    const Eigen::Vector3f sizes = other.sizes();
    const Eigen::Vector3f stated = vector_of(asked.toward);
    const float radius = 0.5F * cell.bounds.sizes().norm();
    const float distance = std::max(away.norm(), least);
    const float gap = std::max(least, other.exteriorDistance(center) - radius);
    const float half = std::asin(std::min(1.0F, (0.5F * sizes.norm() + radius) / distance));
    const float bulge = std::sin(std::min(cell.spread, 0.5F * std::numbers::pi_v<float>));
    const float rise = out.dot(away) + 0.5F * out.cwiseAbs().dot(sizes) + bulge * radius;
    const float sine = std::sin(std::min(asked.spread, 0.5F * std::numbers::pi_v<float>));
    const float shown = Eigen::Vector3f{sizes.x() * sizes.y(), sizes.y() * sizes.z(), sizes.z() * sizes.x()}.norm() * std::min(1.0F, rise / gap + bulge);
    const bool lies_toward = stated.isZero(0.0F) || angle_between(stated.stableNormalized(), away / distance) < asked.spread + half;
    return rise > 0.0F && lies_toward && (asked.reach <= 0.0F || gap < asked.reach) && shown > kept_share * asked.error * std::numbers::pi_v<float> * sine * sine * gap * gap;
}

}

extern "C" mesh_status mesh_openness_measure(
    const mesh_places* places, const mesh_openness* openness, const uint32_t* _Nullable cancelled, double* _Nullable share, packed_float4* _Nullable open, float* _Nullable received) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto measure = [&](const Places& held) {
            const auto shares = lanes<4>(open, held.count);
            const auto arrivals = borrowed(received, held.count);
            const auto look = look_of(*openness);
            const Accuracy layer{.error = openness->error, .width = places->detail};
            const auto both = [&] {
                return measured<5>(
                    held,
                    std::span{&layer, 1UZ},
                    progress,
                    [&](std::size_t, const Surface_point& at) {
                        const auto sum = exposure(*places->scene->held, look, at, true);
                        Eigen::Vector<float, 5> made;
                        made << at.axes(openness->space) * sum.way, sum.open, sum.received;
                        return made;
                    },
                    [&](std::size_t place, const std::optional<Eigen::Vector<float, 5>>& found) {
                        const Eigen::Vector<float, 5> seen = found.value_or(Eigen::Vector<float, 5>{0.0F, 0.0F, 1.0F, 1.0F, 1.0F});
                        put(shares, place, [&] { return packed(seen.head<3>().stableNormalized(), seen[3]); });
                        put(arrivals, place, seen[4]);
                    });
            };
            const auto arrivals_only = [&] {
                return measured(
                    held,
                    layer,
                    progress,
                    [&](const Surface_point& at) { return exposure(*places->scene->held, look, at, false).received; },
                    [&](std::size_t place, std::optional<float> found) { put(arrivals, place, found.value_or(1.0F)); });
            };
            return require(shares.empty() && arrivals.empty(), [&] { return shares.empty() ? arrivals_only() : both(); });
        };
        return require(valid(*openness), mesh_status_invalid).and_then([&] { return places_of(*places, true); }).and_then(measure);
    });
}

extern "C" mesh_status mesh_openness_changes_find(const mesh_atlas* atlas,
    const mesh_scene* before,
    const mesh_scene* after,
    uint32_t before_body,
    uint32_t after_body,
    const mesh_openness* openness,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_window* _Nullable windows,
    size_t capacity,
    size_t* count) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto find = [&] {
            const auto& now = after->held->bodies[after_body];
            const bool still = now.stands_as(before->held->bodies[before_body]);
            const auto others = moved(*before->held, *after->held);
            const auto changed = [&](std::span<const std::uint32_t>, const Cell_reach& cell) {
                return !still || std::ranges::any_of(others, [&](const Eigen::AlignedBox3f& other) { return shelters(cell, now, other, *openness); });
            };
            return changed_windows(*atlas, changed, progress);
        };
        return require(valid(*openness) && lies_on(*atlas, *before->held, before_body) && lies_on(*atlas, *after->held, after_body), mesh_status_invalid)
            .and_then(find)
            .transform([&](const std::vector<mesh_window>& found) { list<mesh_window>(found, borrowed(windows, capacity), *count); });
    });
}

// --- [THICKNESS]

namespace {

auto depth(const Look& look, const Surface_point& at) -> Hit {
    const Shape& shape = *at.body.get().shape;
    const Eigen::Vector3f inward = -shape.face(at.triangle).stableNormalized();
    const Eigen::Vector3f origin = lifted(at.within(), inward);
    const Eigen::Matrix3f turn = turned_to(inward);
    const auto ways = std::ranges::fold_left(look.ways, Way_out{}, [&](const Way_out& held, const Eigen::Vector3f& way) {
        return shape.way_out(origin, turn * way, look.reach / way.z())
            .transform([&](const Hit& hit) {
                return Way_out{.thinness = held.thinness + 1.0F / std::max(way.z() * hit.distance, std::numeric_limits<float>::min()), .end = std::ranges::min(held.end, hit, {}, &Hit::distance)};
            })
            .value_or(Way_out{.thinness = held.thinness + 1.0F / look.reach, .end = held.end});
    });
    return {.site = ways.end.site, .distance = ways.thinness > 0.0F ? static_cast<float>(look.ways.size()) / ways.thinness : 0.0F};
}

}

extern "C" mesh_status mesh_thickness_measure(
    const mesh_places* places, const mesh_thickness* thickness, const uint32_t* _Nullable cancelled, double* _Nullable share, float* _Nullable depths, mesh_site* _Nullable ends) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const mesh_openness inward{.toward = {}, .spread = thickness->spread, .reach = thickness->reach, .error = thickness->error, .space = mesh_space_scene};
        const auto measure = [&](const Places& held) {
            const auto meters = borrowed(depths, held.count);
            const auto exits = borrowed(ends, held.count);
            const auto look = look_of(inward);
            const auto apart = [&] {
                return each_place(held, progress.part(0.8), [&](std::size_t index, const Place& at) {
                    const auto found = at.point.transform([&](const Surface_point& point) { return depth(look, point); }).value_or(Hit{.site = nowhere, .distance = 0.0F});
                    put(meters, index, found.distance);
                    put(exits,
                        index,
                        mesh_site{.body = found.site.coverage > 0.0F ? at.site.body : absent, .triangle = found.site.triangle, .weights = found.site.weights, .coverage = found.site.coverage});
                });
            };
            const auto joined = [&] {
                const float deepest = std::log(std::numeric_limits<float>::max());
                return measured(
                    held,
                    Accuracy{.error = thickness->error, .width = places->detail},
                    progress.part(0.8),
                    [&](const Surface_point& at) {
                        const float found = depth(look, at).distance;
                        return found > 0.0F ? std::log(found) : deepest;
                    },
                    [&](std::size_t place, std::optional<float> found) {
                        const float level = found.value_or(deepest);
                        put(meters, place, level < deepest - 1.0F ? std::exp(level) : 0.0F);
                    });
            };
            return require(meters.empty() && exits.empty(), [&] { return each_shape(held, progress.part(0.2), &Shape::grow).and_then([&] { return ends != nullptr ? apart() : joined(); }); });
        };
        return require(valid(inward) && inward.spread < 0.5F * std::numbers::pi_v<float>, mesh_status_invalid).and_then([&] { return places_of(*places, false); }).and_then(measure);
    });
}

}
