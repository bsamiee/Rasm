#include "lines.h"

#include <embree4/rtcore.h>
#include <oneapi/tbb/enumerable_thread_specific.h>

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "atlas.hpp"
#include "data/outcomes/borrowed.hpp"
#include "graphics/shading/primitives.h"
#include "lines.hpp"
#include "scene.hpp"
#include "topology.hpp"

namespace geometry::meshes {

namespace {

using data::outcomes::borrowed;

// --- [VALUES] --------------------------------------------------------------------------

constexpr mesh_line_reading nowhere{
    .distance = std::numeric_limits<float>::max(), .height = std::numeric_limits<float>::max(), .along = 0.0F, .side = 0.0F, .width = 0.0F, .pressure = 0.0F, .line = absent
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Search {
    std::reference_wrapper<const Lines> lines;
    std::reference_wrapper<const std::function<float(const Nearest&, float)>> visit;
    Eigen::Vector3f point;
};

struct Facing_cone {
    Eigen::Vector3f axis;
    float spread;
};

struct Texel_place {
    Eigen::Vector3f place;
    Eigen::Vector3f facing;
};

struct Meetings {
    std::size_t triangle;
    std::vector<Piece> pieces;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAWN_LINES]

auto drawn(std::span<const mesh_line_point> points, bool closed, std::uint32_t line) -> std::vector<Piece> {
    const auto steps = points.size() < 2UZ ? points.size() : points.size() - (closed ? 0UZ : 1UZ);
    const auto after = [&](std::size_t index) { return points[(index + 1UZ) % points.size()]; };
    auto lengths =
        std::views::indices(steps) | std::views::transform([&](std::size_t index) { return (vector_of(after(index).place) - vector_of(points[index].place)).norm(); }) | std::ranges::to<std::vector>();
    std::vector<float> starts(lengths.size() + 1UZ, 0.0F);
    std::partial_sum(lengths.begin(), lengths.end(), std::ranges::next(starts.begin()));
    return std::views::indices(steps) | std::views::transform([&](std::size_t index) {
        return Piece{
            .segment = {.start = points[index], .end = after(index), .along = {starts[index], starts[index + 1UZ]}, .line = line}, .facings = {Eigen::Vector3f::Zero(), Eigen::Vector3f::Zero()}
        };
    }) | std::ranges::to<std::vector>();
}

auto bare_piece(const Eigen::Vector3f& start, const Eigen::Vector3f& end, std::uint32_t line, const Eigen::Vector3f& first, const Eigen::Vector3f& second) -> Piece {
    return {
        .segment =
            {.start = {.place = packed(start), .width = 0.0F, .pressure = 1.0F}, .end = {.place = packed(end), .width = 0.0F, .pressure = 1.0F}, .along = {0.0F, (end - start).norm()}, .line = line},
        .facings = {first, second}
    };
}

// --- [CONTACTS]

auto over(const Eigen::Vector3f& start, const Eigen::Vector3f& end, const Eigen::Matrix3f& corners, const Eigen::Vector3f& face, float gap) -> std::optional<std::array<Eigen::Vector3f, 2>> {
    const auto limit = [&](float from, float to) -> Eigen::Vector2f {
        const float crossing = from / (from - to);
        return {from >= 0.0F ? 0.0F : to > from ? crossing : 2.0F, to >= 0.0F ? 1.0F : from > to ? crossing : -1.0F};
    };
    const auto beside = [&](int corner) -> Eigen::Vector2f {
        const Eigen::Vector3f inward = face.cross(corners.col((corner + 1) % 3) - corners.col(corner)).stableNormalized();
        return limit(inward.dot(start - corners.col(corner)) + gap, inward.dot(end - corners.col(corner)) + gap);
    };
    const float low = face.dot(start - corners.col(0));
    const float high = face.dot(end - corners.col(0));
    const std::array limits{beside(0), beside(1), beside(2), limit(gap - low, gap - high), limit(gap + low, gap + high)};
    const float enter = std::ranges::max(limits | std::views::transform([](const Eigen::Vector2f& held) static { return held.x(); }));
    const float leave = std::ranges::min(limits | std::views::transform([](const Eigen::Vector2f& held) static { return held.y(); }));
    return enter < leave ? std::optional{std::array<Eigen::Vector3f, 2>{start + enter * (end - start), start + leave * (end - start)}} : std::nullopt;
}

auto crossing(const Eigen::Matrix3f& own, const Eigen::Matrix3f& other, const Eigen::Vector3f& face) -> std::optional<std::array<Eigen::Vector3f, 2>> {
    const Eigen::Vector3f heights = (face.transpose() * (own.colwise() - other.col(0))).transpose();
    const auto cut = [&](int corner) -> std::optional<Eigen::Vector3f> {
        const int next = (corner + 1) % 3;
        const bool parted = (heights[corner] < 0.0F) != (heights[next] < 0.0F);
        return parted ? std::optional<Eigen::Vector3f>{own.col(corner) + (heights[corner] / (heights[corner] - heights[next])) * (own.col(next) - own.col(corner))} : std::nullopt;
    };
    const auto ends = std::array{cut(0), cut(1), cut(2)} | std::views::join | std::ranges::to<std::vector>();
    return ends.size() == 2UZ ? std::optional{std::array<Eigen::Vector3f, 2>{ends[0], ends[1]}} : std::nullopt;
}

auto meetings(const Scene& scene, std::uint32_t receiver, std::uint32_t triangle, float gap) -> std::vector<Piece> {
    const Eigen::Matrix3f own = scene.bodies[receiver].corners(triangle);
    const Eigen::Vector3f out = scene.bodies[receiver].face(triangle).stableNormalized();
    const Eigen::Vector3f center = own.rowwise().mean();
    std::vector<Piece> pieces;
    const auto meet = [&](std::uint32_t body, std::uint32_t index, float radius) {
        const Eigen::Matrix3f other = scene.bodies[body].corners(index);
        const Eigen::Vector3f across = scene.bodies[body].face(index).stableNormalized();
        const auto side = [&](const Eigen::Matrix3f& from, int corner, const Eigen::Matrix3f& onto, const Eigen::Vector3f& face) {
            return over(from.col(corner), from.col((corner + 1) % 3), onto, face, gap);
        };
        const auto clipped = [&](const std::array<Eigen::Vector3f, 2>& ends) { return over(ends[0], ends[1], other, across, gap); };
        const auto found = [&] {
            return std::array{
                       side(own, 0, other, across),
                       side(own, 1, other, across),
                       side(own, 2, other, across),
                       side(other, 0, own, out),
                       side(other, 1, own, out),
                       side(other, 2, own, out),
                       crossing(own, other, across).and_then(clipped)
                   }
                   | std::views::join
                   | std::views::transform([&](const std::array<Eigen::Vector3f, 2>& ends) { return bare_piece(ends[0], ends[1], body, out, Eigen::Vector3f::Zero()); })
                   | std::ranges::to<std::vector>();
        };
        pieces.append_range(body != receiver && !out.isZero() && !across.isZero() ? found() : std::vector<Piece>{});
        return radius;
    };
    scene.near(center, (own.colwise() - center).colwise().norm().maxCoeff() + gap, std::ref(meet));
    return pieces;
}

auto contacts(const Scene& scene, const mesh_edge_search& search, const Progress& progress) -> std::expected<std::vector<Piece>, mesh_status> {
    const auto& body = scene.bodies[search.body];
    oneapi::tbb::enumerable_thread_specific<std::vector<Meetings>> parts;
    const auto status = each(body.shape->triangles.size(), sites_per_task, progress, [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        const float rounding = 8.0F * std::numeric_limits<float>::epsilon() * (1.0F + body.corners(triangle).cwiseAbs().maxCoeff());
        auto pieces = meetings(scene, search.body, triangle, std::max(search.gap, rounding));
        parts.local().append_range(pieces.empty() ? std::nullopt : std::optional{Meetings{.triangle = index, .pieces = std::move(pieces)}});
    });
    auto ordered = parts | std::views::join | std::ranges::to<std::vector>();
    std::ranges::sort(ordered, {}, &Meetings::triangle);
    return status == mesh_status_done ? std::expected<std::vector<Piece>, mesh_status>{ordered | std::views::transform(&Meetings::pieces) | std::views::join | std::ranges::to<std::vector>()}
                                      : std::unexpected{status};
}

// --- [NEAREST]

auto measure(RTCPointQueryFunctionArguments* arguments) -> bool {
    const auto& asked = *static_cast<const Search*>(arguments->userPtr);
    return narrowed(*arguments->query, asked.visit.get()(asked.lines.get().from(arguments->primID, asked.point), arguments->query->radius));
}

auto away_from(const Lines& lines, std::uint32_t segment, const Eigen::Vector3f& axis) -> float {
    const auto& facings = lines.facings[segment];
    const bool any_way = (facings[0].isZero() && facings[1].isZero()) || axis.isZero();
    return any_way ? 0.0F : std::acos(std::clamp(std::max(facings[0].dot(axis), facings[1].dot(axis)), -1.0F, 1.0F));
}

constexpr auto same_way = 1.4F;

auto nearer(const Nearest& first, const Nearest& second) -> Nearest { return second.outside < first.outside || (second.outside <= first.outside && second.segment > first.segment) ? second : first; }

auto found_nearest(const Nearest& found) -> std::optional<Nearest> { return std::isfinite(found.distance) ? std::optional{found} : std::nullopt; }

auto bound(const RTCBoundsFunctionArguments* arguments) -> void {
    const auto& segment = static_cast<const Lines*>(arguments->geometryUserPtr)->segments[arguments->primID];
    const Eigen::Vector3f reach = Eigen::Vector3f::Constant(0.5F * std::max(segment.start.width, segment.end.width));
    const Eigen::Vector3f low = vector_of(segment.start.place).cwiseMin(vector_of(segment.end.place)) - reach;
    const Eigen::Vector3f high = vector_of(segment.start.place).cwiseMax(vector_of(segment.end.place)) + reach;
    *arguments->bounds_o = {.lower_x = low.x(), .lower_y = low.y(), .lower_z = low.z(), .align0 = 0.0F, .upper_x = high.x(), .upper_y = high.y(), .upper_z = high.z(), .align1 = 0.0F};
}

auto reading(const Lines& lines, const Nearest& found, const Texel_place& at, const Eigen::Vector3f& up) -> mesh_line_reading {
    const auto& segment = lines.segments[found.segment];
    const Eigen::Vector3f away = at.place - lines.place(found);
    const Eigen::Vector3f side = vector_of(segment.end.place) - vector_of(segment.start.place);
    return {
        .distance = found.distance,
        .height = away.dot(up),
        .along = std::lerp(segment.along.x, segment.along.y, found.share),
        .side = side.isZero() ? 0.0F : std::copysign(1.0F, away.dot(at.facing.cross(side))),
        .width = std::lerp(segment.start.width, segment.end.width, found.share),
        .pressure = std::lerp(segment.start.pressure, segment.end.pressure, found.share),
        .line = segment.line
    };
}

inline constexpr auto each_nearest = [](this const auto& self,
                                         const Lines& lines,
                                         const std::vector<std::optional<Texel_place>>& places,
                                         std::uint32_t across,
                                         const Block& block,
                                         const std::vector<std::uint32_t>& members,
                                         float reach,
                                         const auto& visit) -> void {
    constexpr auto most_candidates = 24UZ;
    const auto place = [&](std::uint32_t member) -> Eigen::Vector3f { return places[member]->place; };
    const auto box = std::ranges::fold_left(members, Eigen::AlignedBox3f{}, [&](Eigen::AlignedBox3f held, std::uint32_t member) { return held.extend(place(member)); });
    const float radius = 0.5F * box.sizes().norm();
    const Eigen::Vector3f axis = std::ranges::fold_left(members, Eigen::Vector3f{Eigen::Vector3f::Zero()}, [&](const Eigen::Vector3f& sum, std::uint32_t member) -> Eigen::Vector3f {
        return sum + places[member]->facing;
    }).stableNormalized();
    const float spread =
        std::acos(std::clamp(std::ranges::fold_left(members, 1.0F, [&](float least, std::uint32_t member) { return std::min(least, axis.dot(places[member]->facing)); }), -1.0F, 1.0F));
    std::vector<Nearest> candidates;
    float bound = reach + radius;
    const auto gather = [&](const Nearest& found, float held) {
        const float turn = away_from(lines, found.segment, axis);
        candidates.append_range(std::views::single(found) | std::views::take(turn - spread < same_way && found.outside <= held ? 1 : 0));
        bound = turn + spread < same_way ? std::min(bound, found.outside + 2.0F * radius) : bound;
        return std::min(held, bound);
    };
    lines.near(box.center(), bound, std::ref(gather));
    std::erase_if(candidates, [&](const Nearest& found) { return found.outside > bound; });
    const bool read = candidates.size() <= most_candidates || block.side <= 2U;
    std::ranges::for_each(members | std::views::take(read ? std::ssize(members) : 0Z), [&](std::uint32_t member) {
        const auto& at = *places[member];
        std::invoke(visit, member, found_nearest(std::ranges::fold_left(candidates, Nearest{}, [&](const Nearest& held, const Nearest& candidate) {
            const auto here = lines.from(candidate.segment, at.place);
            return here.outside <= reach && away_from(lines, here.segment, at.facing) < same_way ? nearer(held, here) : held;
        })));
    });
    parted(block, block.side / 2U, std::span{members}.first(read ? 0UZ : members.size()), across, [&](const Block& part, const std::vector<std::uint32_t>& inside) {
        self(lines, places, across, part, inside, reach, visit);
    });
};

// --- [FINDING]

auto edges_found(const Shape& shape, mesh_edge_kind kind, float crease) -> std::vector<Piece> {
    const auto matching = [&](const auto& matches) {
        const auto& edges = shape.edges();
        return edges.edges | std::views::filter(matches) | std::views::transform([&](const Edge& edge) {
            const Eigen::Vector3f second = edge.shared() ? edges.normals[edge.faces[1]] : Eigen::Vector3f{Eigen::Vector3f::Zero()};
            return bare_piece(shape.points[edge.ends[0]], shape.points[edge.ends[1]], 0U, edges.normals[edge.faces[0]], second);
        }) | std::ranges::to<std::vector>();
    };
    switch (kind) {
    case mesh_edge_kind_convex:
        return matching([&](const Edge& edge) { return edge.shared() && edge.turn > crease; });
    case mesh_edge_kind_concave:
        return matching([&](const Edge& edge) { return edge.shared() && edge.turn < -crease; });
    case mesh_edge_kind_boundary:
        return matching([&](const Edge& edge) { return !edge.shared() && edge.ends[0] != edge.ends[1] && shape.edges().areas[edge.faces[0]] > 0.0F; });
    case mesh_edge_kind_contact:
        return {};
    }
}

auto lines_found(const Scene& scene, const mesh_edge_search& search, const Progress& progress) -> std::expected<std::vector<Piece>, mesh_status> {
    const auto& body = scene.bodies[search.body];
    const auto outside = [&](const Piece& piece) {
        const auto end = [&](const mesh_line_point& point) { return mesh_line_point{.place = packed(body.outside(vector_of(point.place))), .width = point.width, .pressure = point.pressure}; };
        return Piece{
            .segment = {.start = end(piece.segment.start), .end = end(piece.segment.end), .along = piece.segment.along, .line = search.body},
            .facings = {body.turn * piece.facings[0], body.turn * piece.facings[1]}
        };
    };
    return search.kind == mesh_edge_kind_contact ? contacts(scene, search, progress)
                                                 : edges_found(*body.shape, search.kind, search.crease) | std::views::transform(outside) | std::ranges::to<std::vector>();
}

}

Lines::Lines(const std::vector<Piece>& pieces)
    : segments(std::from_range, pieces | std::views::transform(&Piece::segment)),
      facings(std::from_range, pieces | std::views::transform(&Piece::facings)),
      device(rtcNewDevice(nullptr)),
      tree(rtcNewScene(device.get())) {
    const std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>> shape{rtcNewGeometry(device.get(), RTC_GEOMETRY_TYPE_USER)};
    rtcSetGeometryUserPrimitiveCount(shape.get(), static_cast<unsigned int>(segments.size()));
    rtcSetGeometryUserData(shape.get(), this);
    rtcSetGeometryBoundsFunction(shape.get(), bound, nullptr);
    rtcCommitGeometry(shape.get());
    rtcAttachGeometry(tree.get(), shape.get());
    rtcCommitScene(tree.get());
}

auto Lines::from(std::uint32_t segment, const Eigen::Vector3f& point) const -> Nearest {
    const auto& held = segments[segment];
    const float share = share_along<3>(vector_of(held.start.place), vector_of(held.end.place), point);
    const float distance = (place({.segment = segment, .share = share}) - point).norm();
    return {.segment = segment, .share = share, .distance = distance, .outside = std::max(0.0F, distance - 0.5F * std::lerp(held.start.width, held.end.width, share))};
}

auto Lines::near(const Eigen::Vector3f& point, float reach, const std::function<float(const Nearest&, float)>& visit) const -> void {
    Search asked{.lines = *this, .visit = visit, .point = point};
    auto query = query_at(point, reach);
    search(tree.get(), query, measure, &asked);
}

auto Lines::nearest(const Eigen::Vector3f& point, const Eigen::Vector3f& facing, float reach) const -> std::optional<Nearest> {
    Nearest held;
    const auto closer = [&](const Nearest& found, float radius) {
        const bool counts = found.outside <= radius && away_from(*this, found.segment, facing) < same_way;
        held = nearer(held, counts ? found : Nearest{});
        return counts ? found.outside : radius;
    };
    near(point, reach, std::ref(closer));
    return found_nearest(held);
}

auto Lines::place(const Nearest& found) const -> Eigen::Vector3f {
    const auto& segment = segments[found.segment];
    const Eigen::Vector3f start = vector_of(segment.start.place);
    return start + found.share * (vector_of(segment.end.place) - start);
}

extern "C" mesh_status mesh_lines_create(const mesh_line* _Nullable lines, size_t count, mesh_lines* _Nullable* _Nonnull made) noexcept {
    return boundary([&] {
        const auto rows = elements(lines, count);
        const bool stated = rows && count < absent && std::ranges::all_of(*rows, [](const mesh_line& line) static { return line.points != nullptr || line.count == 0UZ; });
        const auto make = [&] {
            const auto pieces = std::views::zip(std::views::indices(static_cast<uint32_t>(count)), *rows)
                                | std::views::transform([](const auto& entry) static {
                                      const auto& [index, line] = entry;
                                      return drawn(*elements(line.points, line.count), line.closed != 0U, index);
                                  })
                                | std::views::join
                                | std::ranges::to<std::vector>();
            *made = std::make_unique<mesh_lines>(pieces).release();
            return mesh_status_done;
        };
        return stated ? make() : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_lines_find(
    const mesh_scene* scene, const mesh_edge_search* search, const uint32_t* _Nullable cancelled, double* _Nullable share, mesh_lines* _Nullable* _Nonnull found) noexcept {
    return boundary([&] {
        const bool stated = search->body < scene->held->bodies.size() && search->kind <= mesh_edge_kind_contact && search->crease >= 0.0F && search->gap >= 0.0F;
        return stated ? lines_found(*scene->held, *search, {.cancelled = cancelled, .share = share})
                            .transform([&](const std::vector<Piece>& pieces) { *found = std::make_unique<mesh_lines>(pieces).release(); })
                            .error_or(mesh_status_done)
                      : mesh_status_invalid;
    });
}

extern "C" size_t mesh_lines_segments_read(const mesh_lines* lines, const mesh_segment* _Nullable* _Nonnull segments) noexcept {
    *segments = lines->segments.data();
    return lines->segments.size();
}

extern "C" mesh_status mesh_lines_measure(
    const mesh_lines* lines, const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, float reach, packed_float3 up, mesh_line_reading* _Nullable readings) noexcept {
    return boundary([&] {
        const Eigen::Vector3f above = vector_of(up).stableNormalized();
        const auto read = [&](const Surface_point& point, const mesh_site&) {
            const Texel_place at{.place = point.place(), .facing = point.face()};
            return lines->nearest(at.place, at.facing, reach).transform([&](const Nearest& found) { return reading(*lines, found, at, above); }).value_or(nowhere);
        };
        return reach >= 0.0F ? measured(*scene->held, elements(sites, count), elements(readings, count), nowhere, read) : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_atlas_lines_measure(const mesh_atlas* atlas,
    const mesh_scene* scene,
    uint32_t body,
    const mesh_window* window,
    const mesh_lines* lines,
    float reach,
    packed_float3 up,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    const mesh_line_planes* planes) noexcept {
    return boundary([&] {
        const auto count = std::size_t{window->width} * window->height;
        const auto distances = borrowed(planes->distances, count);
        const auto heights = borrowed(planes->heights, count);
        const auto strokes = borrowed(lanes(planes->strokes), count);
        const auto numbers = borrowed(planes->lines, count);
        const Eigen::Vector3f above = vector_of(up).stableNormalized();
        const auto cells = atlas->cells(*window);
        const auto read = [&](std::size_t index) {
            const auto& placed = scene->held->bodies[body];
            const auto patch = atlas->patch(cells[index]);
            std::vector<std::optional<Texel_place>> places(patch.sites.size());
            std::vector<mesh_line_reading> readings(patch.sites.size(), nowhere);
            over(patch, *window, [&](std::size_t, std::size_t texel) {
                const auto& site = patch.sites[texel];
                const auto place = [&] {
                    const Surface_point point{.body = placed, .triangle = site.triangle, .weights = weights_of(site)};
                    return Texel_place{.place = point.place(), .facing = point.face()};
                };
                places[texel] = patch.regions[texel] != 0U ? std::optional{place()} : std::nullopt;
            });
            const auto visit = [&](std::uint32_t texel, const std::optional<Nearest>& found) {
                readings[texel] = found.transform([&](const Nearest& held) { return reading(*lines, held, *places[texel], above); }).value_or(nowhere);
            };
            constexpr std::uint32_t largest = 16U;
            const auto across = patch.window.width;
            const auto shown =
                std::views::indices(static_cast<std::uint32_t>(places.size())) | std::views::filter([&](std::uint32_t texel) { return places[texel].has_value(); }) | std::ranges::to<std::vector>();
            parted({.x = 0U, .y = 0U, .side = cell_side}, largest, shown, across, [&](const Block& block, const std::vector<std::uint32_t>& members) {
                each_nearest(*lines, places, across, block, members, reach, visit);
            });
            over(patch, *window, [&](std::size_t place, std::size_t texel) {
                const auto& held = readings[texel];
                put(distances, place, [&] { return held.distance; });
                put(heights, place, [&] { return held.height; });
                put(strokes, place, [&] { return std::array{held.along, held.side, held.width, held.pressure}; });
                put(numbers, place, [&] { return held.line; });
            });
        };
        return reach >= 0.0F && atlas->lies_on(*scene->held, body) && atlas->contains(*window) ? each(cells.size(), 1UZ, Progress{.cancelled = cancelled, .share = share}, read) : mesh_status_invalid;
    });
}

extern "C" void mesh_lines_destroy(mesh_lines* _Nullable lines) noexcept { const std::unique_ptr<mesh_lines> owned{lines}; }

}
