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
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/shading/primitives.h"
#include "lines.hpp"
#include "scene.hpp"

namespace geometry::meshes {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr mesh_line_reading nowhere{
    .distance = std::numeric_limits<float>::max(), .height = std::numeric_limits<float>::max(), .along = 0.0F, .side = 0.0F, .width = 0.0F, .pressure = 0.0F, .line = absent
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Search {
    std::reference_wrapper<const mesh_lines> lines;
    Eigen::Vector3f point;
    Eigen::Vector3f facing;
    std::optional<Nearest> nearest;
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
            .segment = {.start = points[index], .end = after(index), .along = {.x = starts[index], .y = starts[index + 1UZ]}, .line = line},
            .facings = {Eigen::Vector3f::Zero(), Eigen::Vector3f::Zero()}
        };
    }) | std::ranges::to<std::vector>();
}

auto bare_piece(const Eigen::Vector3f& start, const Eigen::Vector3f& end, std::uint32_t line, const Eigen::Vector3f& first, const Eigen::Vector3f& second) -> Piece {
    return {
        .segment =
            {.start = {.place = packed(start), .width = 0.0F, .pressure = 1.0F},
                .end = {.place = packed(end), .width = 0.0F, .pressure = 1.0F},
                .along = {.x = 0.0F, .y = (end - start).norm()},
                .line = line},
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

auto meetings(const mesh_scene& scene, std::uint32_t receiver, std::uint32_t triangle, float gap) -> std::vector<Piece> {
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
            };
        };
        const bool meets = body != receiver && !out.isZero() && !across.isZero();
        std::ranges::for_each(meets ? std::optional{found()} : std::nullopt, [&](const auto& held) {
            pieces.append_range(
                held | std::views::join | std::views::transform([&](const std::array<Eigen::Vector3f, 2>& ends) { return bare_piece(ends[0], ends[1], body, out, Eigen::Vector3f::Zero()); }));
        });
        return radius;
    };
    scene.near(center, (own.colwise() - center).colwise().norm().maxCoeff() + gap, std::ref(meet));
    return pieces;
}

auto contacts(const mesh_scene& scene, const mesh_edge_search& search, const Progress& progress) -> std::expected<std::vector<Piece>, mesh_status> {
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
    auto& search = *static_cast<Search*>(arguments->userPtr);
    const auto& segment = search.lines.get().segments[arguments->primID];
    const auto& facings = search.lines.get().facings[arguments->primID];
    const Eigen::Vector3f start = vector_of(segment.start.place);
    const Eigen::Vector3f side = vector_of(segment.end.place) - start;
    const float length = side.squaredNorm();
    const float share = length > 0.0F ? std::clamp(side.dot(search.point - start) / length, 0.0F, 1.0F) : 0.0F;
    const float distance = (start + share * side - search.point).norm();
    const float outside = std::max(0.0F, distance - 0.5F * std::lerp(segment.start.width, segment.end.width, share));
    constexpr auto same_way = 0.17F;
    const bool seen = (facings[0].isZero() && facings[1].isZero()) || search.facing.isZero() || std::max(facings[0].dot(search.facing), facings[1].dot(search.facing)) > same_way;
    const bool nearer = seen && (outside < arguments->query->radius || (outside <= arguments->query->radius && !search.nearest));
    search.nearest = nearer ? std::optional{Nearest{.segment = arguments->primID, .share = share, .distance = distance}} : search.nearest;
    arguments->query->radius = nearer ? outside : arguments->query->radius;
    return nearer;
}

auto bound(const RTCBoundsFunctionArguments* arguments) -> void {
    const auto& segment = static_cast<const mesh_lines*>(arguments->geometryUserPtr)->segments[arguments->primID];
    const Eigen::Vector3f reach = Eigen::Vector3f::Constant(0.5F * std::max(segment.start.width, segment.end.width));
    const Eigen::Vector3f low = vector_of(segment.start.place).cwiseMin(vector_of(segment.end.place)) - reach;
    const Eigen::Vector3f high = vector_of(segment.start.place).cwiseMax(vector_of(segment.end.place)) + reach;
    *arguments->bounds_o = {.lower_x = low.x(), .lower_y = low.y(), .lower_z = low.z(), .align0 = 0.0F, .upper_x = high.x(), .upper_y = high.y(), .upper_z = high.z(), .align1 = 0.0F};
}

auto reading(const mesh_lines& lines, const Surface_point& point, float reach, const Eigen::Vector3f& up) -> mesh_line_reading {
    const Eigen::Vector3f place = point.place();
    const Eigen::Vector3f facing = point.face();
    return lines.nearest(place, facing, reach)
        .transform([&](const Nearest& found) {
            const auto& segment = lines.segments[found.segment];
            const Eigen::Vector3f away = place - lines.place(found);
            const Eigen::Vector3f side = vector_of(segment.end.place) - vector_of(segment.start.place);
            return mesh_line_reading{
                .distance = found.distance,
                .height = away.dot(up),
                .along = std::lerp(segment.along.x, segment.along.y, found.share),
                .side = side.isZero() ? 0.0F : std::copysign(1.0F, away.dot(facing.cross(side))),
                .width = std::lerp(segment.start.width, segment.end.width, found.share),
                .pressure = std::lerp(segment.start.pressure, segment.end.pressure, found.share),
                .line = segment.line
            };
        })
        .value_or(nowhere);
}

}

auto edges_found(const Shape& shape, mesh_edge_kind kind, float crease) -> std::vector<Piece> {
    const auto matching = [&](const auto& matches) {
        const auto& edges = shape.edges();
        return edges.edges | std::views::filter(matches) | std::views::transform([&](const Edge& edge) {
            const Eigen::Vector3f second = edge.faces[1] != absent ? edges.normals[edge.faces[1]] : Eigen::Vector3f{Eigen::Vector3f::Zero()};
            return bare_piece(shape.points[edge.ends[0]], shape.points[edge.ends[1]], 0U, edges.normals[edge.faces[0]], second);
        }) | std::ranges::to<std::vector>();
    };
    switch (kind) {
    case mesh_edge_kind_convex:
        return matching([&](const Edge& edge) { return edge.uses == 2U && edge.turn > crease; });
    case mesh_edge_kind_concave:
        return matching([&](const Edge& edge) { return edge.uses > 2U || (edge.uses == 2U && edge.turn < -crease); });
    case mesh_edge_kind_boundary:
        return matching([](const Edge& edge) static { return edge.uses == 1U && edge.ends[0] != edge.ends[1]; });
    case mesh_edge_kind_contact:
        return {};
    }
}

auto Shape::rims() const -> const mesh_lines& {
    constexpr auto rim_crease = 0.17453293F;
    return *edges_shed.get([this] {
        auto pieces = edges_found(*this, mesh_edge_kind_convex, rim_crease);
        pieces.append_range(edges_found(*this, mesh_edge_kind_boundary, rim_crease));
        return std::shared_ptr<const mesh_lines>{std::make_shared<mesh_lines>(pieces)};
    });
}

namespace {

auto lines_found(const mesh_scene& scene, const mesh_edge_search& search, const Progress& progress) -> std::expected<std::vector<Piece>, mesh_status> {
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

}

mesh_lines::mesh_lines(const std::vector<geometry::meshes::Piece>& pieces)
    : segments(std::from_range, pieces | std::views::transform(&geometry::meshes::Piece::segment)),
      facings(std::from_range, pieces | std::views::transform(&geometry::meshes::Piece::facings)),
      device(rtcNewDevice(nullptr)),
      tree(rtcNewScene(device.get())) {
    const std::unique_ptr<RTCGeometryTy, std::constant_wrapper<rtcReleaseGeometry>> shape{rtcNewGeometry(device.get(), RTC_GEOMETRY_TYPE_USER)};
    rtcSetGeometryUserPrimitiveCount(shape.get(), static_cast<unsigned int>(segments.size()));
    rtcSetGeometryUserData(shape.get(), this);
    rtcSetGeometryBoundsFunction(shape.get(), geometry::meshes::bound, nullptr);
    rtcCommitGeometry(shape.get());
    rtcAttachGeometry(tree.get(), shape.get());
    rtcCommitScene(tree.get());
}

auto mesh_lines::nearest(const Eigen::Vector3f& point, const Eigen::Vector3f& facing, float reach) const -> std::optional<geometry::meshes::Nearest> {
    geometry::meshes::Search search{.lines = *this, .point = point, .facing = facing, .nearest = {}};
    RTCPointQuery query{.x = point.x(), .y = point.y(), .z = point.z(), .time = 0.0F, .radius = reach};
    RTCPointQueryContext context;
    rtcInitPointQueryContext(&context);
    rtcPointQuery(tree.get(), &query, &context, geometry::meshes::measure, &search);
    return search.nearest;
}

auto mesh_lines::place(const geometry::meshes::Nearest& found) const -> Eigen::Vector3f {
    const auto& segment = segments[found.segment];
    const Eigen::Vector3f start = geometry::meshes::vector_of(segment.start.place);
    return start + found.share * (geometry::meshes::vector_of(segment.end.place) - start);
}

extern "C" mesh_status mesh_lines_create(const mesh_line* _Nullable lines, size_t count, mesh_lines* _Nullable* _Nonnull made) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = geometry::meshes::elements(lines, count);
        const bool stated = rows && count < geometry::meshes::absent && std::ranges::all_of(*rows, [](const mesh_line& line) static { return line.points != nullptr || line.count == 0UZ; });
        const auto make = [&] {
            const auto pieces = std::views::zip(std::views::indices(static_cast<uint32_t>(count)), *rows)
                                | std::views::transform([](const auto& entry) static {
                                      const auto& [index, line] = entry;
                                      return geometry::meshes::drawn(*geometry::meshes::elements(line.points, line.count), line.closed != 0U, index);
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
    return geometry::meshes::boundary([&] {
        const bool stated = search->body < scene->bodies.size() && search->kind <= mesh_edge_kind_contact && search->crease >= 0.0F && search->gap >= 0.0F;
        return stated ? geometry::meshes::lines_found(*scene, *search, {.cancelled = cancelled, .share = share})
                            .transform([&](const std::vector<geometry::meshes::Piece>& pieces) { *found = std::make_unique<mesh_lines>(pieces).release(); })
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
    return geometry::meshes::boundary([&] {
        const Eigen::Vector3f above = geometry::meshes::vector_of(up).stableNormalized();
        return reach >= 0.0F ? geometry::meshes::measured(*scene,
                                   geometry::meshes::elements(sites, count),
                                   geometry::meshes::elements(readings, count),
                                   geometry::meshes::nowhere,
                                   [&](const geometry::meshes::Surface_point& point) { return geometry::meshes::reading(*lines, point, reach, above); })
                             : mesh_status_invalid;
    });
}

extern "C" void mesh_lines_destroy(mesh_lines* _Nullable lines) noexcept { const std::unique_ptr<mesh_lines> owned{lines}; }
