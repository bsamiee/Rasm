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
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/requirements.hpp"
#include "graphics/shading/primitives.h"
#include "lines.hpp"
#include "scene.hpp"
#include "topology.hpp"

namespace geometry::meshes {

namespace {

using data::outcomes::borrowed;
using data::outcomes::Overloaded;
using data::outcomes::require;

// --- [TYPES] ---------------------------------------------------------------------------

struct Texel_place {
    Eigen::Vector3f place;
    Eigen::Vector3f facing;
};

struct Reading {
    float distance{std::numeric_limits<float>::max()};
    float height{std::numeric_limits<float>::max()};
    std::array<float, 4> stroke{};
    std::uint32_t line{absent};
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
    const auto meet = [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        const float rounding = 8.0F * std::numeric_limits<float>::epsilon() * (1.0F + body.corners(triangle).cwiseAbs().maxCoeff());
        auto pieces = meetings(scene, search.body, triangle, std::max(search.gap, rounding));
        parts.local().append_range(pieces.empty() ? std::nullopt : std::optional{Meetings{.triangle = index, .pieces = std::move(pieces)}});
    };
    return each(body.shape->triangles.size(), sites_per_task, progress, meet).transform([&] {
        auto ordered = parts | std::views::join | std::ranges::to<std::vector>();
        std::ranges::sort(ordered, {}, &Meetings::triangle);
        return ordered | std::views::transform(&Meetings::pieces) | std::views::join | std::ranges::to<std::vector>();
    });
}

// --- [NEAREST]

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
    *arguments->bounds_o = bounds_between(low, high);
}

auto reading(const Lines& lines, const Nearest& found, const Texel_place& at, const Eigen::Vector3f& up) -> Reading {
    const auto& segment = lines.segments[found.segment];
    const Eigen::Vector3f away = at.place - lines.place(found);
    const Eigen::Vector3f side = vector_of(segment.end.place) - vector_of(segment.start.place);
    return {
        .distance = found.distance,
        .height = away.dot(up),
        .stroke =
            {std::lerp(segment.along.x, segment.along.y, found.share),
                side.isZero() ? 0.0F : std::copysign(1.0F, away.dot(at.facing.cross(side))),
                std::lerp(segment.start.width, segment.end.width, found.share),
                std::lerp(segment.start.pressure, segment.end.pressure, found.share)},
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
    const auto edges = [&] { return edges_found(*body.shape, search.kind, search.crease) | std::views::transform(outside) | std::ranges::to<std::vector>(); };
    return search.kind == mesh_edge_kind_contact ? contacts(scene, search, progress) : body.shape->connect(progress).transform(edges);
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
    each_near(tree.get(), point, reach, [&](std::uint32_t segment, float radius) { return visit(from(segment, point), radius); });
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
    return boundary({}, [&](const Progress&) {
        const auto make = [&](std::span<const mesh_line> rows) {
            const auto stated = [&] { return std::ranges::all_of(rows, [](const mesh_line& line) static { return line.points != nullptr || line.count == 0UZ; }); };
            return require(count < absent && stated(), mesh_status_invalid).transform([&] {
                const auto pieces = std::views::indices(static_cast<std::uint32_t>(count))
                                    | std::views::transform([&](std::uint32_t index) { return drawn(borrowed(rows[index].points, rows[index].count), rows[index].closed != 0U, index); })
                                    | std::views::join
                                    | std::ranges::to<std::vector>();
                *made = std::make_unique<mesh_lines>(pieces).release();
            });
        };
        return elements(lines, count).and_then(make);
    });
}

extern "C" mesh_status mesh_lines_find(
    const mesh_scene* scene, const mesh_edge_search* search, const uint32_t* _Nullable cancelled, double* _Nullable share, mesh_lines* _Nullable* _Nonnull found) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const bool stated = search->body < scene->held->bodies.size() && search->kind <= mesh_edge_kind_contact && search->crease >= 0.0F && search->gap >= 0.0F;
        return require(stated, mesh_status_invalid).and_then([&] { return lines_found(*scene->held, *search, progress); }).transform([&](const std::vector<Piece>& pieces) {
            *found = std::make_unique<mesh_lines>(pieces).release();
        });
    });
}

extern "C" size_t mesh_lines_segments_read(const mesh_lines* lines, const mesh_segment* _Nullable* _Nonnull segments) noexcept {
    *segments = lines->segments.data();
    return lines->segments.size();
}

extern "C" mesh_status mesh_lines_measure(const mesh_lines* lines,
    const mesh_places* places,
    float reach,
    packed_float3 up,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    float* _Nullable distances,
    float* _Nullable heights,
    packed_float4* _Nullable strokes,
    uint32_t* _Nullable numbers) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto measure = [&](const Places& held) {
            const auto lengths = borrowed(distances, held.count());
            const auto rises = borrowed(heights, held.count());
            const auto drawn = borrowed(lanes(strokes), held.count());
            const auto names = borrowed(numbers, held.count());
            const Eigen::Vector3f above = vector_of(up).stableNormalized();
            const auto placed = [](const Surface_point& point) static { return Texel_place{.place = point.place(), .facing = point.face()}; };
            const auto read = [&](const std::optional<Nearest>& found, const Texel_place& at) {
                return found.transform([&](const Nearest& nearest) { return reading(*lines, nearest, at, above); }).value_or(Reading{});
            };
            const auto write = [&](std::size_t place, const Reading& found) {
                put(lengths, place, [&] { return found.distance; });
                put(rises, place, [&] { return found.height; });
                put(drawn, place, [&] { return found.stroke; });
                put(names, place, [&] { return found.line; });
            };
            const auto listed = [&](const Listed_places&) {
                return each_place(held, progress, [&](std::size_t index, const mesh_site&, const std::optional<Surface_point>& point) {
                    write(index, point.transform(placed).transform([&](const Texel_place& at) { return read(lines->nearest(at.place, at.facing, reach), at); }).value_or(Reading{}));
                });
            };
            const auto charted = [&](const Charted_places& window) {
                const Atlas& atlas = window.atlas;
                const auto cells = atlas.cells(window.window);
                return each(cells.size(), 1UZ, progress, [&](std::size_t index) {
                    constexpr std::uint32_t largest = 16U;
                    const auto patch = atlas.patch(cells[index]);
                    const auto across = patch.drawn.window.width;
                    std::vector<std::optional<Texel_place>> texels(patch.drawn.sites.size());
                    std::vector<Reading> readings(texels.size());
                    over(patch, window.window, [&](std::size_t, std::size_t texel) { texels[texel] = patch.drawn.point(texel, window.body).transform(placed); });
                    const auto shown = std::views::indices(static_cast<std::uint32_t>(texels.size()))
                                       | std::views::filter([&](std::uint32_t texel) { return texels[texel].has_value(); })
                                       | std::ranges::to<std::vector>();
                    const auto visit = [&](std::uint32_t texel, const std::optional<Nearest>& found) { readings[texel] = read(found, *texels[texel]); };
                    parted({.x = 0U, .y = 0U, .side = cell_side}, largest, shown, across, [&](const Block& block, const std::vector<std::uint32_t>& members) {
                        each_nearest(*lines, texels, across, block, members, reach, visit);
                    });
                    over(patch, window.window, [&](std::size_t place, std::size_t texel) { write(place, readings[texel]); });
                });
            };
            return held.held.visit(Overloaded{listed, charted});
        };
        return require(reach >= 0.0F, mesh_status_invalid).and_then([&] { return places_of(*places, true); }).and_then(measure);
    });
}

extern "C" void mesh_lines_destroy(mesh_lines* _Nullable lines) noexcept { const std::unique_ptr<mesh_lines> owned{lines}; }

}
