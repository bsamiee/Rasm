#include "openness.h"

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <vector>

#include "atlas.hpp"
#include "graphics/shading/primitives.h"
#include "refinement.hpp"
#include "scene.hpp"
#include "topology.hpp"

namespace geometry::meshes {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Look {
    std::vector<Eigen::Vector3f> ways;
    Eigen::Vector3f center;
    float reach;
    bool own;
};

struct Way_out {
    float thinness{};
    Hit end{.site = {.body = absent, .triangle = 0U, .weights = {}, .coverage = 0.0F}, .distance = std::numeric_limits<float>::infinity()};
};

struct Depth {
    float meters;
    mesh_site end;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto look_of(const mesh_openness& asked) -> Look {
    const Eigen::Vector3f stated = vector_of(asked.toward);
    const bool own = stated.isZero();
    const Eigen::Vector3f center = own ? Eigen::Vector3f{Eigen::Vector3f::UnitZ()} : Eigen::Vector3f{stated.normalized()};
    const float narrow = std::cos(asked.spread);
    const float level = std::max(0.0F, narrow);
    const auto way = [&](std::uint32_t index) -> Eigen::Vector3f {
        const Eigen::Vector2f share = spread_point(index);
        return direction_about(center, own ? std::sqrt(1.0F - share.x() * (1.0F - level * level)) : 1.0F - share.x() * (1.0F - narrow), 2.0F * std::numbers::pi_v<float> * share.y());
    };
    return {
        .ways = std::views::indices(rays_for(asked.error)) | std::views::transform(way) | std::ranges::to<std::vector>(),
        .center = center,
        .reach = asked.reach > 0.0F ? asked.reach : std::numeric_limits<float>::infinity(),
        .own = own
    };
}

auto exposure(const Scene& scene, const Look& look, mesh_space space, const Surface_point& point) -> Eigen::Vector<float, 5> {
    constexpr auto faint = 1.0e-6F;
    const Eigen::Vector3f face = point.face();
    const Eigen::Vector3f out = point.normal();
    const Eigen::Vector3f origin = lifted(point.place(), face);
    const Eigen::Matrix3f turn = look.own ? turned_to(out) : Eigen::Matrix3f{Eigen::Matrix3f::Identity()};
    const auto sum =
        std::ranges::fold_left(look.ways, Eigen::Vector<float, 7>{Eigen::Vector<float, 7>::Zero()}, [&](const Eigen::Vector<float, 7>& held, const Eigen::Vector3f& stated) -> Eigen::Vector<float, 7> {
            const Eigen::Vector3f way = turn * stated;
            const float struck = look.own ? 1.0F : std::max(0.0F, way.dot(out));
            const float open = way.dot(face) >= 0.0F && !scene.blocked(origin, way, look.reach) ? 1.0F : 0.0F;
            Eigen::Vector<float, 7> next;
            next << (open * (struck + faint)) * way, open * (struck + faint), open * struck, struck + faint, look.own ? 1.0F : std::max(0.0F, stated.dot(look.center));
            return held + next;
        });
    Eigen::Vector<float, 5> made;
    made << point.axes(space) * (sum.head<3>() / sum[5] + faint * face), sum[3] / sum[5], sum[6] > 0.0F ? sum[4] / sum[6] : 0.0F;
    return made;
}

auto opened(const Eigen::Vector<float, 5>& found) -> packed_float4 { return packed(found.head<3>().stableNormalized(), found[3]); }

auto depth(const Shape& shape, const Look& look, std::uint32_t triangle, const Eigen::Vector3f& weights) -> Depth {
    const Eigen::Vector3f inward = -shape.face(triangle).stableNormalized();
    const Eigen::Vector3f origin = lifted(shape.corners(triangle) * weights, inward);
    const Eigen::Matrix3f turn = turned_to(inward);
    const auto ways = std::ranges::fold_left(look.ways, Way_out{}, [&](const Way_out& held, const Eigen::Vector3f& way) {
        return shape.way_out(origin, turn * way, look.reach / way.z())
            .transform([&](const Hit& hit) {
                return Way_out{.thinness = held.thinness + 1.0F / std::max(way.z() * hit.distance, std::numeric_limits<float>::min()), .end = std::ranges::min(held.end, hit, {}, &Hit::distance)};
            })
            .value_or(Way_out{.thinness = held.thinness + 1.0F / look.reach, .end = held.end});
    });
    return {.meters = ways.thinness > 0.0F ? static_cast<float>(look.ways.size()) / ways.thinness : 0.0F, .end = ways.end.site};
}

auto inward_look(const mesh_thickness& asked) -> Look { return look_of({.toward = {}, .spread = asked.spread, .reach = asked.reach, .error = asked.error, .space = mesh_space_scene}); }

// --- [CHANGES]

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
    const bool lies_toward = stated.isZero() || std::acos(std::clamp(stated.normalized().dot(away) / distance, -1.0F, 1.0F)) < asked.spread + half;
    return rise > 0.0F && lies_toward && (asked.reach <= 0.0F || gap < asked.reach) && shown > kept_share * asked.error * std::numbers::pi_v<float> * sine * sine * gap * gap;
}

auto changed(const mesh_atlas& atlas, const Scene& before, const Scene& after, std::uint32_t body, const mesh_openness& asked) -> std::vector<mesh_window> {
    const auto& now = after.bodies[body];
    const auto& then = before.bodies[body];
    const auto others = moved(before, after);
    const bool still = (now.turn - then.turn).isZero(0.0F) && (now.origin - then.origin).isZero(0.0F);
    const auto& cells = atlas.reached();
    const auto reached = [&](std::size_t index) {
        return cells[index]
            .transform([&](const Cell_reach& cell) { return !still || std::ranges::any_of(others, [&](const Eigen::AlignedBox3f& other) { return shelters(cell, now, other, asked); }); })
            .value_or(false);
    };
    return atlas.windows(std::views::indices(cells.size()) | std::views::filter(reached) | std::ranges::to<std::vector>());
}

auto valid(const mesh_openness& asked) -> bool {
    return asked.error > 0.0F && asked.spread >= 0.0F && asked.spread <= std::numbers::pi_v<float> && asked.reach >= 0.0F && asked.space <= mesh_space_raster;
}

auto valid(const mesh_thickness& asked) -> bool { return asked.error > 0.0F && asked.spread >= 0.0F && asked.spread < 0.5F * std::numbers::pi_v<float> && asked.reach >= 0.0F; }

constexpr auto unsettled = [](std::size_t, const Ball&) static { return std::nullopt; };

}

}

using geometry::meshes::elements;
using geometry::meshes::put;
using geometry::meshes::wanted;

// --- [OPENNESS]

extern "C" mesh_status mesh_openness_measure(
    const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, const mesh_openness* openness, packed_float4* _Nullable open, float* _Nullable received) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = elements(sites, count);
        const auto shares = wanted(open, count);
        const auto arrivals = wanted(received, count);
        const auto look = geometry::meshes::look_of(*openness);
        const auto measure = [&](std::size_t index) {
            const auto found =
                scene->held->at((*rows)[index]).transform([&](const geometry::meshes::Surface_point& point) { return geometry::meshes::exposure(*scene->held, look, openness->space, point); });
            put(shares, index, [&] { return found.transform(geometry::meshes::opened).value_or(packed_float4{0.0F, 0.0F, 1.0F, 1.0F}); });
            put(arrivals, index, [&] { return found.transform([](const Eigen::Vector<float, 5>& held) static { return held[4]; }).value_or(1.0F); });
        };
        return rows && geometry::meshes::valid(*openness) ? geometry::meshes::each(count, 1UZ, geometry::meshes::Progress{}, measure) : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_atlas_openness_measure(const mesh_atlas* atlas,
    const mesh_scene* scene,
    uint32_t body,
    const mesh_window* window,
    const mesh_openness* openness,
    float detail,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    packed_float4* _Nullable open,
    float* _Nullable received) noexcept {
    return geometry::meshes::boundary([&] {
        const auto& held = *scene->held;
        const auto count = std::size_t{window->width} * window->height;
        const auto shares = wanted(open, count);
        const auto arrivals = wanted(received, count);
        const auto look = geometry::meshes::look_of(*openness);
        const std::array accuracy{geometry::meshes::Accuracy{.error = openness->error, .stride = geometry::meshes::stride_of(detail, atlas->pitch)}};
        const auto measure = [&](std::size_t, std::uint32_t triangle, const Eigen::Vector3f& weights) {
            return geometry::meshes::exposure(held, look, openness->space, {.body = held.bodies[body], .triangle = triangle, .weights = weights});
        };
        const auto write = [&](std::size_t place, const std::optional<Eigen::Vector<float, 5>>& found) {
            put(shares, place, [&] { return found.transform(geometry::meshes::opened).value_or(packed_float4{0.0F, 0.0F, 1.0F, 1.0F}); });
            put(arrivals, place, [&] { return found.transform([](const Eigen::Vector<float, 5>& lanes) static { return lanes[4]; }).value_or(1.0F); });
        };
        return geometry::meshes::valid(*openness) && detail >= 0.0F && atlas->lies_on(held, body) && atlas->contains(*window)
                   ? geometry::meshes::mapped<5>(*atlas, *window, accuracy, {.cancelled = cancelled, .share = share}, measure, geometry::meshes::unsettled, write)
                   : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_openness_changes_find(
    const mesh_atlas* atlas, const mesh_scene* before, const mesh_scene* after, uint32_t body, const mesh_openness* openness, mesh_window* _Nullable windows, size_t capacity, size_t* count) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = elements(windows, capacity);
        const bool stated = rows && geometry::meshes::valid(*openness) && atlas->lies_on(*before->held, body) && atlas->lies_on(*after->held, body);
        return stated ? geometry::meshes::listed<mesh_window>(geometry::meshes::changed(*atlas, *before->held, *after->held, body, *openness), *rows, *count) : mesh_status_invalid;
    });
}

// --- [THICKNESS]

extern "C" mesh_status mesh_thickness_measure(
    const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, const mesh_thickness* thickness, float* _Nullable depths, mesh_site* _Nullable ends) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = elements(sites, count);
        const auto meters = wanted(depths, count);
        const auto places = wanted(ends, count);
        const auto look = geometry::meshes::inward_look(*thickness);
        const auto measure = [&](std::size_t index) {
            const auto& site = (*rows)[index];
            const auto found = scene->held->at(site)
                                   .transform([&](const geometry::meshes::Surface_point& point) { return geometry::meshes::depth(*point.body.get().shape, look, point.triangle, point.weights); })
                                   .value_or(geometry::meshes::Depth{.meters = 0.0F, .end = geometry::meshes::Way_out{}.end.site});
            put(meters, index, [&] { return found.meters; });
            put(places, index, [&] {
                return mesh_site{
                    .body = found.end.body == geometry::meshes::absent ? found.end.body : site.body, .triangle = found.end.triangle, .weights = found.end.weights, .coverage = found.end.coverage
                };
            });
        };
        return rows && geometry::meshes::valid(*thickness) ? geometry::meshes::each(count, 1UZ, geometry::meshes::Progress{}, measure) : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_atlas_thickness_measure(
    const mesh_atlas* atlas, const mesh_window* window, const mesh_thickness* thickness, float detail, const uint32_t* _Nullable cancelled, double* _Nullable share, float* _Nullable depths) noexcept {
    return geometry::meshes::boundary([&] {
        constexpr auto deepest = std::numeric_limits<float>::max();
        const auto meters = elements(depths, std::size_t{window->width} * window->height);
        const auto look = geometry::meshes::inward_look(*thickness);
        const std::array accuracy{geometry::meshes::Accuracy{.error = thickness->error, .stride = geometry::meshes::stride_of(detail, atlas->pitch)}};
        const auto measure = [&](std::size_t, std::uint32_t triangle, const Eigen::Vector3f& weights) {
            const float held = geometry::meshes::depth(*atlas->shape, look, triangle, weights).meters;
            return Eigen::Vector<float, 1>{std::log(held > 0.0F ? held : deepest)};
        };
        const auto write = [&](std::size_t place, const std::optional<Eigen::Vector<float, 1>>& found) {
            (*meters)[place] = found.transform([](const Eigen::Vector<float, 1>& held) static { return held[0] < std::log(deepest) - 1.0F ? std::exp(held[0]) : 0.0F; }).value_or(0.0F);
        };
        return meters && geometry::meshes::valid(*thickness) && detail >= 0.0F && atlas->contains(*window)
                   ? geometry::meshes::mapped<1>(*atlas, *window, accuracy, {.cancelled = cancelled, .share = share}, measure, geometry::meshes::unsettled, write)
                   : mesh_status_invalid;
    });
}
