#include "drainage.h"

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <atomic>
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
#include "data/outcomes/traversal.hpp"
#include "graphics/shading/primitives.h"
#include "lines.hpp"
#include "scene.hpp"
#include "walks.hpp"

namespace geometry::meshes {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto level_slope = 1.0e-3F;
constexpr auto capillary_length = 2.7e-3F;
constexpr std::uint32_t most_steps = 1U << 16U;
constexpr std::uint32_t droplets = 4U;
constexpr std::uint32_t arc_steps = 8U;
constexpr std::size_t drops_per_task = 64UZ;
constexpr std::size_t least_drops = 1UZ << 18U;
constexpr auto rebound_range = 2.5F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Drop {
    std::uint32_t body;
    std::uint32_t triangle;
    std::uint32_t vertex;
    Eigen::Vector3f weights;
    float mass;
    std::uint32_t left;
    bool landing;
};

struct Grid {
    Eigen::Vector2f corner;
    float spacing;
    std::size_t columns;
    std::size_t rows;

    auto count() const -> std::size_t { return columns * rows; }
};

class Plane {
public:
    explicit Plane(std::size_t count)
        : amounts_(count) {}

    auto add(std::size_t index, float amount) -> void { std::atomic_ref{amounts_[index]}.fetch_add(std::llround(static_cast<double>(amount) * unit), std::memory_order_relaxed); }

    auto operator[](std::size_t index) const -> float { return static_cast<float>(static_cast<double>(amounts_[index]) / unit); }

private:
    static constexpr double unit = 0x1p32;
    std::vector<std::int64_t> amounts_;
};

struct Share {
    std::size_t place;
    float weight;
};

class Shower {
public:
    Shower(const mesh_scene& scene [[clang::lifetimebound]], std::uint32_t body, const mesh_atlas& atlas [[clang::lifetimebound]], const mesh_rain& rain)
        : scene_{scene},
          body_{body},
          atlas_{atlas},
          rain_{rain},
          up_{vector_of(rain.up).normalized()},
          charts_(std::size_t{atlas.raster.width} * atlas.raster.height),
          right_{charts_.size()},
          down_{charts_.size()},
          arriving_{charts_.size()},
          splash_{charts_.size()} {}

    Shower(Shower&&) = delete;
    auto operator=(Shower&&) -> Shower& = delete;

    auto prepare() -> mesh_status;
    auto fall(const Progress& progress) -> mesh_status;
    auto write(std::span<packed_float2> runoff, std::span<float> arriving, std::span<float> splash) const -> mesh_status;

private:
    const mesh_scene& scene_;
    std::uint32_t body_;
    const mesh_atlas& atlas_;
    mesh_rain rain_;
    Eigen::Vector3f up_;
    std::vector<std::uint32_t> charts_;
    std::vector<Eigen::Vector3f> ups_;
    Plane right_;
    Plane down_;
    Plane arriving_;
    Plane splash_;

    auto shape(std::uint32_t body) const -> const Shape& { return *scene_.bodies[body].shape; }

    auto texel_area(std::uint32_t triangle) const -> float {
        const auto steps = atlas_.steps(triangle);
        return steps.col(0).cross(steps.col(1)).norm();
    }

    auto drawn(std::uint32_t body, std::uint32_t triangle) const -> bool { return body == body_ && atlas_.charts[triangle] != 0U && texel_area(triangle) > 0.0F; }

    auto settle(const Eigen::Vector2f& texel, std::uint32_t chart, const std::invocable<std::size_t, float> auto& add) const -> void;
    auto wet(Plane& plane, const mesh_site& site, float mass) -> void;
    auto run(const Drop& drop, const Eigen::Vector3f& heading, float length, float share) -> void;
    auto throw_off(const Drop& drop, std::uint64_t key) -> void;
    auto way(const Drop& drop) const -> std::optional<Eigen::Vector3f>;
    auto hangs(std::uint32_t body, std::uint32_t triangle) const -> bool;
    auto released(const Drop& drop) const -> std::optional<Drop>;
    auto channelled(const Drop& drop, std::uint32_t side) -> std::optional<Drop>;
    auto from_vertex(const Drop& drop) -> std::optional<Drop>;
    auto from_edge(const Drop& drop, std::uint32_t side) -> std::optional<Drop>;
    auto advanced(const Drop& drop, std::uint64_t key) -> std::optional<Drop>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto grid_over(const Eigen::Vector2f& low, const Eigen::Vector2f& high, float spacing) -> Grid {
    const Eigen::Vector2f counts = ((high - low) / spacing).array().ceil().cwiseMax(1.0F).matrix();
    return {.corner = low, .spacing = spacing, .columns = static_cast<std::size_t>(counts.x()), .rows = static_cast<std::size_t>(counts.y())};
}

// --- [DEPOSITS]

auto Shower::settle(const Eigen::Vector2f& texel, std::uint32_t chart, const std::invocable<std::size_t, float> auto& add) const -> void {
    const Eigen::Vector2f base = (texel.array() - 0.5F).floor().matrix();
    const Eigen::Vector2f share = texel - base - Eigen::Vector2f::Constant(0.5F);
    const auto corner = [&](int index) {
        const Eigen::Vector2f step{static_cast<float>(index % 2), static_cast<float>(index / 2)};
        const Eigen::Vector2f at = base + step;
        const bool inside = at.x() >= 0.0F && at.y() >= 0.0F && at.x() < static_cast<float>(atlas_.raster.width) && at.y() < static_cast<float>(atlas_.raster.height);
        const auto place = inside ? static_cast<std::size_t>(at.y()) * atlas_.raster.width + static_cast<std::size_t>(at.x()) : 0UZ;
        const float weight = (1.0F - std::abs(share.x() - step.x())) * (1.0F - std::abs(share.y() - step.y()));
        return Share{.place = place, .weight = inside && charts_[place] == chart ? weight : 0.0F};
    };
    const std::array corners{corner(0), corner(1), corner(2), corner(3)};
    const float whole = std::ranges::fold_left(corners | std::views::transform(&Share::weight), 0.0F, std::plus{});
    std::ranges::for_each(corners | std::views::filter([](const Share& held) static { return held.weight > 0.0F; }), [&](const Share& held) { std::invoke(add, held.place, held.weight / whole); });
}

auto Shower::wet(Plane& plane, const mesh_site& site, float mass) -> void {
    const auto deposited = [&](std::uint32_t triangle) {
        const float area = texel_area(triangle);
        const Eigen::Vector2f texel = atlas_.texels(triangle) * Eigen::Vector3f{1.0F - site.weights.x - site.weights.y, site.weights.x, site.weights.y};
        settle(texel, atlas_.charts[triangle], [&](std::size_t index, float share) { plane.add(index, mass * share / area); });
    };
    std::ranges::for_each(drawn(site.body, site.triangle) ? std::optional{site.triangle} : std::nullopt, deposited);
}

auto Shower::run(const Drop& drop, const Eigen::Vector3f& heading, float length, float share) -> void {
    const auto deposited = [&](std::uint32_t triangle) {
        const auto steps = atlas_.steps(triangle);
        const float area = texel_area(triangle);
        const Eigen::Vector3f right = steps.col(0).stableNormalized();
        const Eigen::Vector3f down = (steps.col(1) - right * right.dot(steps.col(1))).stableNormalized();
        const Eigen::Vector3f change = rates(shape(drop.body), triangle, heading);
        const auto pieces = static_cast<std::uint32_t>(std::clamp(std::ceil(2.0F * length / std::sqrt(area)), 1.0F, static_cast<float>(most_steps)));
        const auto corners = atlas_.texels(triangle);
        std::ranges::for_each(std::views::indices(pieces), [&](std::uint32_t piece) {
            const float at = length * (static_cast<float>(piece) + 0.5F) / static_cast<float>(pieces);
            const float carried = share * drop.mass * std::exp(-rain_.absorption * at) * length / (static_cast<float>(pieces) * area);
            settle(corners * (drop.weights + at * change), atlas_.charts[triangle], [&](std::size_t index, float held) {
                right_.add(index, carried * held * heading.dot(right));
                down_.add(index, carried * held * heading.dot(down));
            });
        });
    };
    std::ranges::for_each(drawn(drop.body, drop.triangle) && length > 0.0F ? std::optional{drop.triangle} : std::nullopt, deposited);
}

auto Shower::throw_off(const Drop& drop, std::uint64_t key) -> void {
    const Surface_point point{.body = scene_.bodies[drop.body], .triangle = drop.triangle, .weights = drop.weights};
    const Eigen::Vector3f face = point.face();
    const Eigen::Vector3f origin = lifted(point.place(), face);
    const auto landing = [&](std::uint32_t index) {
        const Eigen::Vector2f share = spread_point(mixed(key, drop.left), index);
        const float height = rain_.rebound * draw(mixed(mixed(key, drop.left), droplets + index));
        const Eigen::Vector3f speed = std::sqrt(2.0F * height) * direction_about(face, std::sqrt(1.0F - share.x()), 2.0F * std::numbers::pi_v<float> * share.y());
        const float rise = speed.dot(up_);
        const float time = rise + std::sqrt(rise * rise + 2.0F * height);
        const auto place = [&](std::uint32_t step) -> Eigen::Vector3f {
            const float at = time * static_cast<float>(step) / static_cast<float>(arc_steps);
            return origin + at * speed - (0.5F * at * at) * up_;
        };
        auto struck = std::views::indices(arc_steps)
                      | std::views::transform([&](std::uint32_t step) {
                            const Eigen::Vector3f side = place(step + 1U) - place(step);
                            return scene_.cast(place(step), side.stableNormalized(), side.norm()).and_then([&](const Hit& hit) {
                                return (scene_.bodies[hit.site.body].turn * shape(hit.site.body).edges().normals[hit.site.triangle]).dot(side) < 0.0F ? std::optional{hit} : std::nullopt;
                            });
                        })
                      | std::views::join
                      | std::views::take(1);
        std::ranges::for_each(struck, [&](const Hit& hit) { wet(splash_, hit.site, rain_.splash * drop.mass / static_cast<float>(droplets)); });
    };
    std::ranges::for_each(std::views::indices(rain_.splash > 0.0F && rain_.rebound > 0.0F ? droplets : 0U), landing);
}

// --- [COURSES]

auto Shower::hangs(std::uint32_t body, std::uint32_t triangle) const -> bool { return shape(body).edges().normals[triangle].dot(ups_[body]) < -std::sin(rain_.cling) - level_slope; }

auto Shower::way(const Drop& drop) const -> std::optional<Eigen::Vector3f> {
    const auto& held = shape(drop.body);
    const auto& up = ups_[drop.body];
    const Eigen::Vector3f face = held.edges().normals[drop.triangle];
    const Eigen::Vector3f downhill = face * face.dot(up) - up;
    const auto level = [&] {
        const Eigen::Vector3f place = held.corners(drop.triangle) * drop.weights;
        return held.rims().nearest(place, face, std::numeric_limits<float>::infinity()).and_then([&](const Nearest& rim) -> std::optional<Eigen::Vector3f> {
            const Eigen::Vector3f toward = held.rims().place(rim) - place;
            const Eigen::Vector3f flat = toward - face * face.dot(toward);
            return flat.norm() > 1.0e-6F ? std::optional<Eigen::Vector3f>{flat.normalized()} : std::nullopt;
        });
    };
    return downhill.norm() > level_slope ? std::optional<Eigen::Vector3f>{downhill.normalized()} : level();
}

auto Shower::released(const Drop& drop) const -> std::optional<Drop> {
    const auto& held = scene_.bodies[drop.body];
    const Eigen::Vector3f place = held.outside(held.shape->corners(drop.triangle) * drop.weights);
    const Eigen::Vector3f face = held.turn * held.shape->edges().normals[drop.triangle];
    const auto onto = [&](const mesh_site& site, bool landing) {
        return Drop{
            .body = site.body,
            .triangle = site.triangle,
            .vertex = absent,
            .weights = {1.0F - site.weights.x - site.weights.y, site.weights.x, site.weights.y},
            .mass = drop.mass,
            .left = drop.left - 1U,
            .landing = landing
        };
    };
    const auto bridged = scene_.nearest(place - capillary_length * up_, absent, absent, 0.5F * capillary_length).and_then([&](const Hit& hit) {
        const bool own = hit.site.body == drop.body && hit.site.triangle == drop.triangle;
        return own || hangs(hit.site.body, hit.site.triangle) ? std::nullopt : std::optional{onto(hit.site, false)};
    });
    return bridged ? bridged : scene_.cast(lifted(place, face - up_), -up_, std::numeric_limits<float>::infinity()).transform([&](const Hit& hit) { return onto(hit.site, true); });
}

auto Shower::channelled(const Drop& drop, std::uint32_t side) -> std::optional<Drop> {
    const auto& held = shape(drop.body);
    const auto& edges = held.edges();
    const auto& ends = held.triangles[drop.triangle];
    const Eigen::Vector3f along = held.points[ends[(side + 1U) % 3U]] - held.points[ends[side]];
    const float slope = along.stableNormalized().dot(ups_[drop.body]);
    const auto corner = slope < 0.0F ? (side + 1U) % 3U : side;
    const Eigen::Vector3f heading = slope < 0.0F ? along.stableNormalized() : Eigen::Vector3f{-along.stableNormalized()};
    const float length = (held.points[ends[corner]] - held.corners(drop.triangle) * drop.weights).norm();
    const auto follow = [&] {
        const auto other = entered(held, edges, {.triangle = drop.triangle, .side = side, .weights = drop.weights});
        run(drop, heading, length, other ? 0.5F : 1.0F);
        std::ranges::for_each(other, [&](const Entry& entry) {
            run({.body = drop.body, .triangle = entry.triangle, .vertex = absent, .weights = entry.weights, .mass = drop.mass, .left = drop.left, .landing = false}, heading, length, 0.5F);
        });
        return Drop{
            .body = drop.body,
            .triangle = drop.triangle,
            .vertex = ends[corner],
            .weights = Eigen::Vector3f::Unit(corner),
            .mass = drop.mass * std::exp(-rain_.absorption * length),
            .left = drop.left - 1U,
            .landing = false
        };
    };
    return std::abs(slope) > level_slope ? std::optional{follow()} : std::nullopt;
}

auto Shower::from_vertex(const Drop& drop) -> std::optional<Drop> {
    struct Course {
        std::uint32_t triangle;
        std::uint32_t corner;
        std::uint32_t side;
        float slope;
    };

    const auto& held = shape(drop.body);
    const auto& edges = held.edges();
    const auto standing = [&](std::uint32_t triangle, std::uint32_t corner) {
        return Drop{.body = drop.body, .triangle = triangle, .vertex = absent, .weights = Eigen::Vector3f::Unit(corner), .mass = drop.mass, .left = drop.left - 1U, .landing = false};
    };
    const auto corner_of = [&](std::uint32_t triangle) {
        return static_cast<std::uint32_t>(std::ranges::distance(held.triangles[triangle].begin(), std::ranges::find(held.triangles[triangle], drop.vertex)));
    };
    const auto over_face = [&](std::uint32_t triangle) -> std::optional<Course> {
        const auto corner = corner_of(triangle);
        return way(standing(triangle, corner)).and_then([&](const Eigen::Vector3f& heading) {
            const Eigen::Vector3f change = rates(held, triangle, heading);
            const bool inside = change[(corner + 1U) % 3U] > 0.0F && change[(corner + 2U) % 3U] > 0.0F;
            return inside ? std::optional{Course{.triangle = triangle, .corner = corner, .side = absent, .slope = -heading.dot(ups_[drop.body])}} : std::nullopt;
        });
    };
    const auto along_edge = [&](std::uint32_t triangle) {
        const auto corner = corner_of(triangle);
        const auto slope = [&](std::uint32_t next) { return (held.points[drop.vertex] - held.points[held.triangles[triangle][next]]).stableNormalized().dot(ups_[drop.body]); };
        const auto first = slope((corner + 1U) % 3U);
        const auto second = slope((corner + 2U) % 3U);
        return Course{.triangle = triangle, .corner = corner, .side = first > second ? corner : (corner + 2U) % 3U, .slope = std::max(first, second)};
    };
    const auto fan = edges.fan(drop.vertex);
    const auto faces = fan | std::views::transform(over_face) | std::views::join | std::ranges::to<std::vector>();
    const auto sides = fan | std::views::transform(along_edge) | std::ranges::to<std::vector>();
    const auto face = std::ranges::max_element(faces, {}, &Course::slope);
    const auto side = std::ranges::max_element(sides, {}, &Course::slope);
    const bool runs = side != sides.end() && side->slope > level_slope;
    return face != faces.end() ? hangs(drop.body, face->triangle) ? released(drop) : std::optional{standing(face->triangle, face->corner)}
           : runs              ? channelled(standing(side->triangle, side->corner), side->side)
                               : std::nullopt;
}

auto Shower::from_edge(const Drop& drop, std::uint32_t side) -> std::optional<Drop> {
    const auto& held = shape(drop.body);
    const auto& edges = held.edges();
    const auto other = entered(held, edges, {.triangle = drop.triangle, .side = side, .weights = drop.weights});
    const auto crossed = [&](const Entry& entry) {
        const Drop next{.body = drop.body, .triangle = entry.triangle, .vertex = absent, .weights = entry.weights, .mass = drop.mass, .left = drop.left - 1U, .landing = false};
        const Eigen::Vector3f within = inward(held, entry.triangle, entry.side);
        const bool enters = way(next).transform([&](const Eigen::Vector3f& heading) { return heading.dot(within) > level_slope; }).value_or(false);
        return hangs(drop.body, entry.triangle) ? released(drop) : enters ? std::optional{next} : channelled(drop, side);
    };
    return other ? crossed(*other) : released(drop);
}

auto Shower::advanced(const Drop& drop, std::uint64_t key) -> std::optional<Drop> {
    std::ranges::for_each(drop.landing ? std::optional{drop} : std::nullopt, [&](const Drop& landed) {
        wet(arriving_, {.body = landed.body, .triangle = landed.triangle, .weights = {.x = landed.weights.y(), .y = landed.weights.z()}, .coverage = 1.0F}, landed.mass);
        throw_off(landed, key);
    });
    const Drop kept{
        .body = drop.body,
        .triangle = drop.triangle,
        .vertex = drop.vertex,
        .weights = drop.weights,
        .mass = drop.landing && rain_.rebound > 0.0F ? drop.mass * (1.0F - rain_.splash) : drop.mass,
        .left = drop.left,
        .landing = false
    };
    const auto over = [&](const Eigen::Vector3f& heading) {
        const auto exit = leaving(shape(kept.body), kept.triangle, kept.weights, heading, std::numeric_limits<float>::max());
        const auto left = [&] {
            run(kept, heading, exit.length, 1.0F);
            const float mass = kept.mass * std::exp(-rain_.absorption * exit.length);
            return from_edge({.body = kept.body, .triangle = kept.triangle, .vertex = absent, .weights = exit.weights, .mass = mass, .left = kept.left, .landing = false}, exit.side);
        };
        return exit.side != absent ? left() : std::nullopt;
    };
    const bool spent = kept.left == 0U || kept.mass <= 0.0F;
    return spent ? std::nullopt : kept.vertex != absent ? from_vertex(kept) : hangs(kept.body, kept.triangle) ? released(kept) : way(kept).and_then(over);
}

// --- [SHOWERS]

auto Shower::prepare() -> mesh_status {
    ups_ = scene_.bodies | std::views::transform([&](const Placed& body) -> Eigen::Vector3f { return body.turn.transpose() * up_; }) | std::ranges::to<std::vector>();
    std::ranges::for_each(scene_.bodies, [](const Placed& body) static { body.shape->rims(); });
    const auto& raster = atlas_.raster;
    return each((raster.height + band_rows - 1U) / band_rows, 1UZ, {}, [&](std::size_t band) {
        const auto top = static_cast<std::uint32_t>(band) * band_rows;
        const mesh_window window{.x = 0U, .y = top, .width = raster.width, .height = std::min(band_rows, raster.height - top)};
        std::vector<mesh_site> sites(std::size_t{window.width} * window.height);
        atlas_.sites(window, body_, sites, std::span{charts_}.subspan(std::size_t{top} * raster.width, sites.size()));
    });
}

auto Shower::fall(const Progress& progress) -> mesh_status {
    const Eigen::Vector3f stated = vector_of(rain_.fall);
    const Eigen::Vector3f fall = stated.isZero() ? Eigen::Vector3f{-up_} : Eigen::Vector3f{stated.normalized()};
    Eigen::Matrix3f axes;
    axes << fall.unitOrthogonal(), fall.cross(fall.unitOrthogonal()), fall;
    const auto extent = [&](const Placed& held) {
        return std::ranges::fold_left(held.shape->points | std::views::take(held.shape->points.size() - 1UZ), Eigen::AlignedBox3f{}, [&](Eigen::AlignedBox3f box, const Eigen::Vector3f& point) {
            return box.extend(axes.transpose() * held.outside(point));
        });
    };
    const auto own = extent(scene_.bodies[body_]);
    const auto whole = std::ranges::fold_left(scene_.bodies, own, [&](const Eigen::AlignedBox3f& box, const Placed& held) { return box.merged(extent(held)); });
    const float height = whole.sizes().z() + 1.0F;
    const float stray = height * std::tan(std::min(rain_.gusts, 1.4F));
    const float margin = stray + (rain_.splash > 0.0F ? rebound_range * rain_.rebound : 0.0F);
    const float spacing = rain_.spacing > 0.0F ? rain_.spacing : atlas_.pitch;
    const auto near = grid_over((own.min().head<2>().array() - margin).matrix(), (own.max().head<2>().array() + margin).matrix(), spacing);
    const float beside = std::sqrt(std::max(0.0F, whole.sizes().head<2>().prod() - own.sizes().head<2>().prod()) / static_cast<float>(std::max(near.count(), least_drops)));
    const auto far = grid_over((whole.min().head<2>().array() - stray).matrix(), (whole.max().head<2>().array() + stray).matrix(), std::max(spacing, beside));
    const Eigen::Vector2f near_end = near.corner + spacing * Eigen::Vector2f{static_cast<float>(near.columns), static_cast<float>(near.rows)};
    const float depth = std::max(0.1F, -fall.dot(up_));
    const auto drop = [&](std::size_t index) {
        const bool first = index < near.count();
        const auto& grid = first ? near : far;
        const auto cell = first ? index : index - near.count();
        const Eigen::Vector2f place = grid.corner + grid.spacing * Eigen::Vector2f{static_cast<float>(cell % grid.columns) + 0.5F, static_cast<float>(cell / grid.columns) + 0.5F};
        const bool covered = !first && (place.array() >= near.corner.array()).all() && (place.array() < near_end.array()).all();
        const auto key = mixed(mixed(rain_.seed, index), first ? 0U : 1U);
        const Eigen::Vector3f way = direction_about(fall, std::cos(rain_.gusts * std::sqrt(draw(key))), 2.0F * std::numbers::pi_v<float> * draw(mixed(key, 1U)));
        const Eigen::Vector3f target = axes * Eigen::Vector3f{place.x(), place.y(), whole.center().z()};
        const auto struck = covered ? std::nullopt : scene_.cast(target - (height / std::max(0.1F, way.dot(fall))) * way, way, std::numeric_limits<float>::infinity());
        std::ranges::for_each(struck, [&](const Hit& hit) {
            data::outcomes::iterate(
                Drop{
                    .body = hit.site.body,
                    .triangle = hit.site.triangle,
                    .vertex = absent,
                    .weights = {1.0F - hit.site.weights.x - hit.site.weights.y, hit.site.weights.x, hit.site.weights.y},
                    .mass = grid.spacing * grid.spacing / depth,
                    .left = most_steps,
                    .landing = true
                },
                [&](const Drop& at) { return advanced(at, key); });
        });
    };
    return spacing > 0.0F ? each(near.count() + far.count(), drops_per_task, progress, drop) : mesh_status_invalid;
}

auto Shower::write(std::span<packed_float2> runoff, std::span<float> arriving, std::span<float> splash) const -> mesh_status {
    return each(charts_.size(), sites_per_task, {}, [&](std::size_t index) {
        put(runoff, index, [&] { return packed_float2{.x = right_[index], .y = down_[index]}; });
        put(arriving, index, [&] { return arriving_[index]; });
        put(splash, index, [&] { return splash_[index]; });
    });
}

}

}

extern "C" mesh_status mesh_drainage_measure(const mesh_scene* scene,
    uint32_t body,
    const mesh_atlas* atlas,
    const mesh_rain* rain,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    packed_float2* _Nullable runoff,
    float* _Nullable arriving,
    float* _Nullable splash) noexcept {
    return geometry::meshes::boundary([&] {
        const auto count = std::size_t{atlas->raster.width} * atlas->raster.height;
        const bool stated = body < scene->bodies.size() && scene->bodies[body].shape == atlas->shape && !geometry::meshes::vector_of(rain->up).isZero() && rain->gusts >= 0.0F && rain->spacing >= 0.0F
                            && rain->absorption >= 0.0F && rain->splash >= 0.0F && rain->splash <= 1.0F && rain->rebound >= 0.0F;
        const auto measure = [&] {
            geometry::meshes::Shower shower{*scene, body, *atlas, *rain};
            const auto prepared = shower.prepare();
            const auto fallen = prepared == mesh_status_done ? shower.fall({.cancelled = cancelled, .share = share}) : prepared;
            return fallen == mesh_status_done ? shower.write(geometry::meshes::wanted(runoff, count), geometry::meshes::wanted(arriving, count), geometry::meshes::wanted(splash, count)) : fallen;
        };
        return stated ? measure() : mesh_status_invalid;
    });
}
