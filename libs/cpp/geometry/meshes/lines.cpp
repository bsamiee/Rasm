#include "lines.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <memory>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include <Eigen/Core>
#include <embree4/rtcore_geometry.h>
#include <oneapi/tbb/enumerable_thread_specific.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/parameters/vectors.h"

#include "atlas.hxx"
#include "lines.hxx"
#include "scene.hxx"

namespace geometry::meshes {

namespace {

using data::outcomes::borrowed;
using data::outcomes::require;

// --- [TYPES] ---------------------------------------------------------------------------

struct Meetings {
    std::size_t triangle{};
    std::vector<Piece> pieces;
};

struct Reading {
    float distance{std::numeric_limits<float>::max()};
    float height{std::numeric_limits<float>::max()};
    std::array<float, 4> stroke{};
    std::uint32_t line{absent};
    std::uint32_t segment{absent};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PIECES]

auto drawn(std::span<const mesh_line_point> points, bool closed, std::uint32_t line) -> std::vector<Piece> {
    const auto steps = std::views::indices(points.size() - (!closed && points.size() > 1UZ ? 1UZ : 0UZ));
    const auto after = [&](std::size_t index) { return points[(index + 1UZ) % points.size()]; };
    const auto lengths = steps | std::views::transform([&](std::size_t index) { return (vector_of(after(index).place) - vector_of(points[index].place)).norm(); });
    std::vector<float> starts(lengths.size() + 1UZ, 0.0F);
    std::partial_sum(lengths.begin(), lengths.end(), std::ranges::next(starts.begin()));
    return steps | std::views::transform([&](std::size_t index) {
        return Piece{
            .segment = {.start = points[index], .end = after(index), .along = {starts[index], starts[index + 1UZ]}, .line = line}, .facings = {Eigen::Vector3f::Zero(), Eigen::Vector3f::Zero()}
        };
    }) | std::ranges::to<std::vector>();
}

auto bare_piece(const std::array<Eigen::Vector3f, 2>& ends, std::uint32_t line, const Eigen::Vector3f& first, const Eigen::Vector3f& second) -> Piece {
    const auto point = [](const Eigen::Vector3f& place) static { return mesh_line_point{.place = packed(place), .width = 0.0F, .pressure = 1.0F}; };
    return {.segment = {.start = point(ends[0]), .end = point(ends[1]), .along = {0.0F, (ends[1] - ends[0]).norm()}, .line = line}, .facings = {first, second}};
}

// --- [CONTACTS]

auto over(const std::array<Eigen::Vector3f, 2>& ends, const Eigen::Matrix3f& corners, const Eigen::Vector3f& face, float gap) -> std::optional<std::array<Eigen::Vector3f, 2>> {
    const auto& [start, end] = ends;
    const auto limit = [&](float from, float into) -> Eigen::Vector2f {
        const float crossing = from / (from - into);
        return {from >= 0.0F ? 0.0F : into > from ? crossing : 2.0F, into >= 0.0F ? 1.0F : from > into ? crossing : -1.0F};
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
    const auto cut = [&](int corner) -> Eigen::Vector3f {
        const int next = (corner + 1) % 3;
        return own.col(corner) + (heights[corner] / (heights[corner] - heights[next])) * (own.col(next) - own.col(corner));
    };
    const bool first = (heights.x() < 0.0F) != (heights.y() < 0.0F);
    const bool last = (heights.z() < 0.0F) != (heights.x() < 0.0F);
    return first || last ? std::optional{std::array{cut(first ? 0 : 1), cut(last ? 2 : 1)}} : std::nullopt;
}

auto meetings(const Scene& scene, std::uint32_t receiver, std::uint32_t triangle, float gap) -> std::vector<Piece> {
    const Eigen::Matrix3f own = scene.bodies[receiver].corners(triangle);
    const Eigen::Vector3f out = scene.bodies[receiver].face(triangle).stableNormalized();
    const auto search = [&] {
        const Eigen::Vector3f center = own.rowwise().mean();
        std::vector<Piece> pieces;
        const auto pair = [&](std::uint32_t body, std::uint32_t index, float radius) {
            const Eigen::Matrix3f other = scene.bodies[body].corners(index);
            const Eigen::Vector3f across = scene.bodies[body].face(index).stableNormalized();
            const auto sides = [&](const Eigen::Matrix3f& from, const Eigen::Matrix3f& onto, const Eigen::Vector3f& face) {
                return std::views::indices(across.isZero() ? 0 : 3)
                       | std::views::transform([&](int corner) { return over({from.col(corner), from.col((corner + 1) % 3)}, onto, face, gap); })
                       | std::views::join;
            };
            const auto cut = across.isZero() ? std::nullopt : crossing(own, other, across).and_then([&](const std::array<Eigen::Vector3f, 2>& ends) { return over(ends, other, across, gap); });
            pieces.append_range(std::views::concat(sides(own, other, across), sides(other, own, out), cut)
                                | std::views::transform([&](const std::array<Eigen::Vector3f, 2>& ends) { return bare_piece(ends, body, out, Eigen::Vector3f::Zero()); }));
            return radius;
        };
        each_near(*scene.tree, center, (own.colwise() - center).colwise().norm().maxCoeff() + gap, [&](std::uint32_t body, std::uint32_t index, float radius) {
            return body != receiver ? pair(body, index, radius) : radius;
        });
        return pieces;
    };
    return out.isZero() ? std::vector<Piece>{} : search();
}

auto contacts(const Scene& scene, const mesh_edge_search& search, const Progress& progress) -> std::expected<std::vector<Piece>, mesh_status> {
    const auto& body = scene.bodies[search.body];
    oneapi::tbb::enumerable_thread_specific<std::vector<Meetings>> parts;
    const auto meet = [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        const float rounding = 8.0F * std::numeric_limits<float>::epsilon() * (1.0F + body.corners(triangle).cwiseAbs().maxCoeff());
        auto pieces = meetings(scene, search.body, triangle, std::max(search.gap, rounding));
        parts.local().append_range((pieces.empty() ? std::nullopt : std::optional{Meetings{.triangle = index, .pieces = std::move(pieces)}}) | std::views::as_rvalue);
    };
    return each(body.shape->triangles.size(), sites_per_task, progress, meet).transform([&] {
        auto ordered = parts | std::views::join | std::views::as_rvalue | std::ranges::to<std::vector>();
        std::ranges::sort(ordered, {}, &Meetings::triangle);
        return ordered | std::views::transform(&Meetings::pieces) | std::views::join | std::views::as_rvalue | std::ranges::to<std::vector>();
    });
}

// --- [EDGES]

auto edges_found(const Placed& body, const mesh_edge_search& search) -> std::vector<Piece> {
    const Shape& shape = *body.shape;
    const auto& edges = shape.edges();
    const auto kept = [&](std::uint32_t edge) -> bool {
        const auto& stated = edges.edges[edge];
        const float turn = edges.dihedrals[edge].turn;
        switch (search.kind) {
        case mesh_edge_kind_convex:
            return stated.faces[1] != absent && turn > search.crease;
        case mesh_edge_kind_concave:
            return stated.faces[1] != absent && turn < -search.crease;
        case mesh_edge_kind_boundary:
            return stated.faces[1] == absent && stated.ends[0] != stated.ends[1] && edges.areas[stated.faces[0]] > 0.0F;
        case mesh_edge_kind_contact:
            return false;
        }
    };
    const auto piece = [&](std::uint32_t edge) {
        const auto& [ends, faces] = edges.edges[edge];
        const Eigen::Vector3f second = faces[1] != absent ? edges.normals[faces[1]] : Eigen::Vector3f{Eigen::Vector3f::Zero()};
        return bare_piece({body.outside(shape.points[ends[0]]), body.outside(shape.points[ends[1]])}, search.body, body.turn * edges.normals[faces[0]], body.turn * second);
    };
    return std::views::indices(static_cast<std::uint32_t>(edges.edges.size())) | std::views::filter(kept) | std::views::transform(piece) | std::ranges::to<std::vector>();
}

// --- [NEAREST]

auto nearest_on(const Lines& lines, const Eigen::Vector3f& point, const Eigen::Vector3f& facing, float reach, std::uint32_t guess) -> std::optional<Nearest> {
    constexpr auto same_way = 1.4F;
    Nearest held;
    const auto closer = [&](const Nearest& found, float radius) {
        const auto& facings = lines.facings[found.segment];
        const bool any_way = (facings[0].isZero() && facings[1].isZero()) || facing.isZero();
        const bool counts = found.outside <= radius && (any_way || std::min(angle_between(facings[0], facing), angle_between(facings[1], facing)) < same_way);
        held = std::ranges::min(held, counts ? found : Nearest{}, [](const Nearest& first, const Nearest& second) static {
            return first.outside < second.outside || (first.outside <= second.outside && first.segment > second.segment);
        });
        return counts ? found.outside : radius;
    };
    lines.near(point, guess < lines.segments.size() ? closer(lines.from(guess, point), reach) : reach, closer);
    return std::isfinite(held.distance) ? std::optional{held} : std::nullopt;
}

auto reading(const Lines& lines, const Nearest& found, const Surface_point& at, const Eigen::Vector3f& up) -> Reading {
    const auto& segment = lines.segments[found.segment];
    const Eigen::Vector3f start = vector_of(segment.start.place);
    const Eigen::Vector3f side = vector_of(segment.end.place) - start;
    const Eigen::Vector3f away = at.place() - (start + found.share * side);
    return {
        .distance = found.distance,
        .height = away.dot(up),
        .stroke =
            {std::lerp(segment.along.x, segment.along.y, found.share),
                side.isZero() ? 0.0F : std::copysign(1.0F, away.dot(at.face().cross(side))),
                std::lerp(segment.start.width, segment.end.width, found.share),
                std::lerp(segment.start.pressure, segment.end.pressure, found.share)},
        .line = segment.line,
        .segment = found.segment
    };
}

}

// --- [LINES]

namespace {

constexpr auto bound = [](const RTCBoundsFunctionArguments* const arguments) static {
    const auto& segment = static_cast<const mesh_lines*>(arguments->geometryUserPtr)->segments[arguments->primID];
    const Eigen::Vector3f reach = Eigen::Vector3f::Constant(0.5F * std::max(segment.start.width, segment.end.width));
    const Eigen::Vector3f low = lifted(vector_of(segment.start.place).cwiseMin(vector_of(segment.end.place)) - reach, Eigen::Vector3f::Constant(-1.0F));
    const Eigen::Vector3f high = lifted(vector_of(segment.start.place).cwiseMax(vector_of(segment.end.place)) + reach, Eigen::Vector3f::Constant(1.0F));
    *arguments->bounds_o = {.lower_x = low.x(), .lower_y = low.y(), .lower_z = low.z(), .upper_x = high.x(), .upper_y = high.y(), .upper_z = high.z()};
};

}

auto Lines::from(std::uint32_t segment, const Eigen::Vector3f& point) const -> Nearest {
    const auto& held = segments[segment];
    const Eigen::Vector3f start = vector_of(held.start.place);
    const Eigen::Vector3f end = vector_of(held.end.place);
    const float share = share_along<3>(start, end, point);
    const float distance = (start + share * (end - start) - point).norm();
    return {.segment = segment, .share = share, .distance = distance, .outside = std::max(0.0F, distance - 0.5F * std::lerp(held.start.width, held.end.width, share))};
}

auto strung(std::span<const Piece> pieces, const Progress& progress) -> std::expected<std::unique_ptr<mesh_lines>, mesh_status> {
    auto made = std::make_unique<mesh_lines>();
    made->segments.assign_range(pieces | std::views::transform(&Piece::segment));
    made->facings.assign_range(pieces | std::views::transform(&Piece::facings));
    const std::array geometry{std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>>{rtcNewGeometry(&device(), RTC_GEOMETRY_TYPE_USER)}};
    rtcSetGeometryUserPrimitiveCount(geometry[0].get(), static_cast<unsigned int>(pieces.size()));
    rtcSetGeometryUserData(geometry[0].get(), made.get());
    rtcSetGeometryBoundsFunction(geometry[0].get(), bound, nullptr);
    return tree_over(geometry, progress).transform([&](auto tree) {
        made->tree = std::move(tree);
        return std::move(made);
    });
}

// --- [INTERFACE]

extern "C" mesh_status mesh_lines_create(const mesh_line* _Nullable lines [[clang::noescape]], size_t count, mesh_lines* _Nullable* _Nonnull made) noexcept {
    return boundary({}, [&](const Progress& progress) {
        const auto make = [&](std::span<const mesh_line> rows) {
            const bool stated = count < absent && std::ranges::all_of(rows, [](const mesh_line& line) static { return line.points != nullptr || line.count == 0UZ; });
            return require(stated, mesh_status_invalid).and_then([&] {
                return strung(std::views::indices(static_cast<std::uint32_t>(count))
                                  | std::views::transform([&](std::uint32_t index) { return drawn(borrowed(rows[index].points, rows[index].count), rows[index].closed != 0U, index); })
                                  | std::views::join
                                  | std::ranges::to<std::vector>(),
                    progress);
            });
        };
        return elements(lines, count).and_then(make).transform([&](std::unique_ptr<mesh_lines> held) { *made = held.release(); });
    });
}

extern "C" mesh_status mesh_lines_find(
    const mesh_scene* scene, const mesh_edge_search* search, const uint32_t* _Nullable cancelled, double* _Nullable share, mesh_lines* _Nullable* _Nonnull found) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto find = [&] {
            const auto& body = scene->held->bodies[search->body];
            return search->kind == mesh_edge_kind_contact ? contacts(*scene->held, *search, progress.part(0.9))
                                                          : body.shape->connect(progress.part(0.9)).transform([&] { return edges_found(body, *search); });
        };
        return require(search->body < scene->held->bodies.size() && search->kind <= mesh_edge_kind_contact && search->crease >= 0.0F
                           && search->crease <= std::numbers::pi_v<float> && search->gap >= 0.0F && std::isfinite(search->gap),
            mesh_status_invalid)
            .and_then(find)
            .and_then([&](const std::vector<Piece>& pieces) { return strung(pieces, progress.part(0.1)); })
            .transform([&](std::unique_ptr<mesh_lines> made) { *found = made.release(); });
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
        const Eigen::Vector3f above = vector_of(up).stableNormalized();
        const auto measure = [&](const Places& held) {
            const auto lengths = borrowed(distances, held.count);
            const auto rises = borrowed(heights, held.count);
            const auto marks = lanes<4>(strokes, held.count);
            const auto names = borrowed(numbers, held.count);
            oneapi::tbb::enumerable_thread_specific<std::uint32_t> last{absent};
            const auto run = [&] {
                return each_place(held, progress, [&](std::size_t index, const Place& at) {
                    auto& guess = last.local();
                    const auto read = [&](const Surface_point& point) {
                        return nearest_on(*lines, point.place(), point.face(), reach, guess).transform([&](const Nearest& nearest) { return reading(*lines, nearest, point, above); });
                    };
                    const auto found = at.point.and_then(read).value_or(Reading{});
                    guess = found.segment;
                    put(lengths, index, found.distance);
                    put(rises, index, found.height);
                    put(marks, index, found.stroke);
                    put(names, index, found.line);
                });
            };
            return require(lengths.empty() && rises.empty() && marks.empty() && names.empty(), run);
        };
        return require(reach >= 0.0F && (heights == nullptr || (above.allFinite() && !above.isZero())), mesh_status_invalid).and_then([&] { return places_of(*places, true); }).and_then(measure);
    });
}

extern "C" void mesh_lines_destroy(mesh_lines* _Nullable lines) noexcept { const std::unique_ptr<mesh_lines> owned{lines}; }

}
