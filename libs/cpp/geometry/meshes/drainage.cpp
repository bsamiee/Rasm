#include "drainage.h"

#include <oneapi/tbb/enumerable_thread_specific.h>
#include <oneapi/tbb/parallel_sort.h>

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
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

#include "atlas.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/requirements.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/shading/primitives.h"
#include "lines.hpp"
#include "scene.hpp"
#include "topology.hpp"

namespace geometry::meshes {

namespace {

using data::outcomes::borrowed;
using data::outcomes::require;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto level_slope = 1.0e-3F;
constexpr auto capillary_length = 2.7e-3F;
constexpr auto most_columns = 4096.0F;
constexpr auto fixed_unit = 0x1p36;

// --- [TYPES] ---------------------------------------------------------------------------

struct Facet {
    Eigen::Matrix<float, 2, 3> corners;
    Eigen::Vector3f start;
    Eigen::Vector3f across;
    Eigen::Vector3f down;
    Eigen::Vector3f wet;
    std::array<std::uint32_t, 3> order;
    float area;
    float left;
    float width;
    float middle;
    std::uint32_t columns;
    std::uint32_t level_rows;
    bool back;
    bool fans;

    auto level() const -> bool { return level_rows > 0U; }

    auto share(std::uint32_t corner) const -> float { return (corners(0, corner) - left) / width; }

    auto straight(float x) const -> float { return std::lerp(corners(1, order[0]), corners(1, order[2]), x); }

    auto bent(float x) const -> float {
        constexpr auto least = std::numeric_limits<float>::min();
        return x < middle ? std::lerp(corners(1, order[0]), corners(1, order[1]), x / std::max(middle, least))
                          : std::lerp(corners(1, order[1]), corners(1, order[2]), (x - middle) / std::max(1.0F - middle, least));
    }

    auto top(float x) const -> float { return std::min(straight(x), bent(x)); }

    auto length(float x) const -> float { return std::abs(straight(x) - bent(x)); }

    auto swept(float x) const -> float {
        constexpr auto least = std::numeric_limits<float>::min();
        return area * (x < middle ? x * x / std::max(middle, least) : 1.0F - (1.0F - x) * (1.0F - x) / std::max(1.0F - middle, least));
    }

    auto strip_area(std::uint32_t column) const -> float {
        return swept(static_cast<float>(column + 1U) / static_cast<float>(columns)) - swept(static_cast<float>(column) / static_cast<float>(columns));
    }

    auto center(std::uint32_t column) const -> float { return (static_cast<float>(column) + 0.5F) / static_cast<float>(columns); }

    auto place(float x, float y) const -> Eigen::Vector3f { return start + (left + x * width) * across + (top(x) + y * length(x)) * down; }

    auto at(const Eigen::Vector3f& weights) const -> Eigen::Vector2f {
        const Eigen::Vector2f held = corners * weights;
        const float x = std::clamp((held.x() - left) / width, 0.0F, 1.0F);
        return {x, std::clamp((held.y() - top(x)) / std::max(length(x), std::numeric_limits<float>::min()), 0.0F, 1.0F)};
    }

    auto wide(std::uint32_t side) const -> bool {
        constexpr auto parallel = 1.0e-5F;
        return std::abs(share((side + 1U) % 3U) - share(side)) > parallel;
    }

    auto takes(std::uint32_t side) const -> bool { return wide(side) && ((side + 2U) % 3U == order[1]) == fans; }

    auto gives(std::uint32_t side) const -> bool { return wide(side) && ((side + 2U) % 3U == order[1]) != fans; }
};

struct Strip {
    std::uint32_t body;
    std::uint32_t face;
    std::uint32_t index;

    auto channel() const -> bool { return index == absent; }
};

struct Transfer {
    std::uint32_t strip;
    std::uint32_t slot;
    float share;
    bool lands;
};

struct Passing {
    std::uint32_t body;
    std::uint32_t corner;
    float from;
    float to;
    bool back;
};

struct Exits {
    std::unique_ptr<const Lines> lines;
    std::vector<std::uint32_t> corners;
    std::vector<std::uint32_t> regions;
};

struct Courses {
    Eigen::Vector3f up;
    std::uint32_t first_facet;
    std::vector<std::uint32_t> channels;
    Exits exits;
};

struct Flow {
    Eigen::Vector3f run{Eigen::Vector3f::Zero()};
    float arriving{};

    auto operator+(const Flow& other) const -> Flow { return {.run = run + other.run, .arriving = arriving + other.arriving}; }

    auto operator*(float share) const -> Flow { return {.run = run * share, .arriving = arriving * share}; }
};

struct Source {
    std::uint64_t key;
    float volume;
    float area;

    auto operator<=>(const Source&) const = default;
};

struct Turn_at_point {
    std::uint32_t corner;
    std::uint32_t side;
    float slope;
};

struct Returned {
    std::uint32_t from;
    Transfer transfer;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto counted(float length, float step) -> std::uint32_t { return static_cast<std::uint32_t>(std::clamp(std::ceil(length / step), 1.0F, most_columns)); }

auto voxel(const Eigen::Vector3f& place, float size) -> std::uint64_t {
    const auto lane = [&](float held) { return static_cast<std::uint64_t>(static_cast<std::int64_t>(std::floor(held / size)) + (1LL << 20)) & 0x1F'FFFFU; };
    return lane(place.x()) << 42U | lane(place.y()) << 21U | lane(place.z());
}

auto voxel_center(std::uint64_t key, float size) -> Eigen::Vector3f {
    const auto lane = [&](std::uint32_t shift) { return (static_cast<float>(key >> shift & 0x1F'FFFFU) - 0x1p20F + 0.5F) * size; };
    return {lane(42U), lane(21U), lane(0U)};
}

}

struct Drainage {
    std::shared_ptr<const Scene> scene;
    mesh_rain rain;
    float spacing;
    Eigen::Vector3f up;
    Eigen::Vector3f fall;
    std::vector<Eigen::Vector3f> ways;
    std::vector<Courses> courses;
    std::vector<std::uint32_t> first_strip;
    std::vector<Strip> strips;
    std::vector<std::uint32_t> first_slot;
    std::vector<std::uint32_t> first_transfer;
    std::vector<Transfer> transfers;
    std::vector<float> sky;
    std::vector<float> arriving;
    std::vector<float> runoff;
    std::vector<Source> sources;
    std::vector<std::uint64_t> near_sources;

    auto step() const -> float { return 4.0F * spacing; }

    auto shape(std::uint32_t body) const -> const Shape& { return *scene->bodies[body].shape; }

    auto kept() const -> float { return rain.rebound > 0.0F ? 1.0F - rain.splash : 1.0F; }

    auto laid() const -> std::size_t { return first_strip.back(); }

    auto first_of(std::uint32_t body, std::uint32_t triangle) const -> std::uint32_t { return first_strip[courses[body].first_facet + triangle]; }

    auto rows(std::uint32_t strip) const -> std::uint32_t { return first_slot[strip + 1U] - first_slot[strip] - 1U; }

    auto out_of(std::uint32_t strip) const -> std::span<const Transfer> { return std::span{transfers}.subspan(first_transfer[strip], first_transfer[strip + 1U] - first_transfer[strip]); }

    auto facet(std::uint32_t body, std::uint32_t triangle) const -> Facet;
    auto open(const Eigen::Vector3f& wet) const -> float;
    auto divide(const Progress& progress) -> std::expected<void, mesh_status>;
    auto expose(std::optional<const Drainage&> before, const Progress& progress) -> std::expected<void, mesh_status>;
    auto route(const Progress& progress) -> std::expected<void, mesh_status>;
    auto accumulate(const Progress& progress) -> std::expected<void, mesh_status>;
    auto scatter(const Progress& progress) -> std::expected<void, mesh_status>;

    auto at(std::uint32_t body, std::uint32_t triangle, const Eigen::Vector3f& weights) const -> Flow;
    auto splashed(const Surface_point& point) const -> float;
    auto differs(const Drainage& other, std::uint32_t body, std::uint32_t triangle) const -> bool;

private:
    auto channel_end(std::uint32_t body, std::uint32_t edge, bool lower) const -> std::uint32_t;
    auto channel_slot(std::uint32_t body, std::uint32_t edge, const Eigen::Vector3f& place) const -> std::uint32_t;

    auto channel_back(std::uint32_t body, std::uint32_t edge) const -> bool { return facet(body, shape(body).edges().edges[edge].faces[0]).back; }

    auto exits_of(std::uint32_t body, const std::vector<std::uint8_t>& levels) const -> Exits;
    auto valley(std::uint32_t body, std::uint32_t corner) const -> bool;
    auto onward(std::uint32_t body, std::uint32_t corner, float share) const -> std::optional<Entry>;
    auto steepest_face(std::uint32_t body, std::uint32_t point, bool back) const -> std::optional<Turn_at_point>;
    auto steepest_side(std::uint32_t body, std::uint32_t point) const -> std::optional<Turn_at_point>;
    auto entering(std::uint32_t body, std::uint32_t triangle, const Eigen::Vector3f& weights, bool lands) const -> std::vector<Transfer>;
    auto spread(std::uint32_t body, const Entry& entry, float half) const -> std::vector<Transfer>;
    auto dropped(std::uint32_t body, std::uint32_t triangle, const Eigen::Vector3f& weights, bool back) const -> std::vector<Transfer>;
    auto released(const Passing& at) const -> std::vector<Transfer>;
    auto crossed(const Passing& at) const -> std::vector<Transfer>;
    auto from_point(std::uint32_t body, std::uint32_t point, bool back) const -> std::vector<Transfer>;
    auto from_level(const Strip& strip, const Facet& held) const -> std::vector<Transfer>;
    auto from_slope(const Strip& strip, const Facet& held) const -> std::vector<Transfer>;
    auto leaving_strip(std::uint32_t strip) const -> std::vector<Transfer>;
    auto height(std::uint32_t strip) const -> float;
    auto cell(const Facet& held, const Strip& strip, std::uint32_t row, const Eigen::Vector2f& within) const -> Eigen::Vector3f;
    auto cell_area(const Facet& held, std::uint32_t strip) const -> float;
    auto grid(std::uint32_t body, std::uint32_t triangle, const Facet& held, const Eigen::Vector3f& weights) const -> Flow;
};

// --- [FACETS]

auto Drainage::facet(std::uint32_t body, std::uint32_t triangle) const -> Facet {
    const auto& held = shape(body);
    const auto& course = courses[body];
    const Eigen::Vector3f normal = held.edges().normals[triangle];
    const bool back = normal.dot(course.up) < -std::sin(rain.cling) - level_slope;
    const Eigen::Vector3f wet = back ? Eigen::Vector3f{-normal} : normal;
    const Eigen::Vector3f downhill = wet * wet.dot(course.up) - course.up;
    const Eigen::Matrix3f places = held.corners(triangle);
    const bool level = downhill.norm() <= level_slope;
    const Eigen::Vector3f down = level ? Eigen::Vector3f{(places.col(1) - places.col(0)).stableNormalized()} : Eigen::Vector3f{downhill.normalized()};
    const Eigen::Vector3f across = wet.cross(down);
    Eigen::Matrix<float, 2, 3> corners;
    corners << across.transpose() * (places.colwise() - places.col(0)), down.transpose() * (places.colwise() - places.col(0));
    std::array order{0U, 1U, 2U};
    std::ranges::sort(order, {}, [&](std::uint32_t corner) { return corners(0, corner); });
    const float left = corners(0, order[0]);
    const float width = std::max(corners(0, order[2]) - left, std::numeric_limits<float>::min());
    const float middle = (corners(0, order[1]) - left) / width;
    const float area = held.edges().areas[triangle];
    return {
        .corners = corners,
        .start = places.col(0),
        .across = across,
        .down = down,
        .wet = wet,
        .order = order,
        .area = area,
        .left = left,
        .width = width,
        .middle = middle,
        .columns = counted(width, level ? step() : spacing),
        .level_rows = level ? counted(2.0F * area / width, step()) : 0U,
        .back = back,
        .fans = corners(1, order[1]) > std::lerp(corners(1, order[0]), corners(1, order[2]), middle)
    };
}

auto Drainage::cell(const Facet& held, const Strip& strip, std::uint32_t row, const Eigen::Vector2f& within) const -> Eigen::Vector3f {
    const auto column = held.level() ? strip.index / held.level_rows : strip.index;
    const auto down = held.level() ? strip.index % held.level_rows : row;
    const auto count = held.level() ? held.level_rows : rows(first_of(strip.body, strip.face) + strip.index);
    return held.place((static_cast<float>(column) + within.x()) / static_cast<float>(held.columns), (static_cast<float>(down) + within.y()) / static_cast<float>(count));
}

auto Drainage::cell_area(const Facet& held, std::uint32_t strip) const -> float {
    return held.level() ? held.strip_area(strips[strip].index / held.level_rows) / static_cast<float>(held.level_rows) : held.strip_area(strips[strip].index) / static_cast<float>(rows(strip));
}

auto Drainage::channel_end(std::uint32_t body, std::uint32_t edge, bool lower) const -> std::uint32_t {
    const auto& ends = shape(body).edges().edges[edge].ends;
    const bool falls = (shape(body).points[ends[1]] - shape(body).points[ends[0]]).dot(courses[body].up) < 0.0F;
    return ends[falls == lower ? 1U : 0U];
}

auto Drainage::channel_slot(std::uint32_t body, std::uint32_t edge, const Eigen::Vector3f& place) const -> std::uint32_t {
    const auto& points = shape(body).points;
    const auto count = rows(courses[body].channels[edge]);
    const float share = share_along<3>(points[channel_end(body, edge, false)], points[channel_end(body, edge, true)], place);
    return std::min(static_cast<std::uint32_t>(share * static_cast<float>(count)), count - 1U) + 1U;
}

// --- [DIVISION]

auto Drainage::onward(std::uint32_t body, std::uint32_t corner, float share) const -> std::optional<Entry> {
    return entered(shape(body), {.triangle = corner / 3U, .side = corner % 3U, .weights = on_side(corner % 3U, share)});
}

auto Drainage::valley(std::uint32_t body, std::uint32_t corner) const -> bool {
    const auto held = facet(body, corner / 3U);
    const auto& edges = shape(body).edges();
    const auto& ends = edges.edges[edges.sides[corner / 3U][corner % 3U]].ends;
    const float slope = (shape(body).points[ends[1]] - shape(body).points[ends[0]]).stableNormalized().dot(courses[body].up);
    const auto refuses = [&](const Entry& entry) {
        const auto other = facet(body, entry.triangle);
        return !other.level() && other.back == held.back && !other.takes(entry.side);
    };
    return edges.areas[corner / 3U] > 0.0F && std::abs(slope) > level_slope && !held.level() && held.gives(corner % 3U) && onward(body, corner, 0.5F).transform(refuses).value_or(false);
}

auto Drainage::exits_of(std::uint32_t body, const std::vector<std::uint8_t>& levels) const -> Exits {
    const auto& held = shape(body);
    const auto& edges = held.edges();
    const auto count = static_cast<std::uint32_t>(held.triangles.size());
    const auto level =
        std::views::indices(3U * count) | std::views::filter([&](std::uint32_t corner) { return levels[courses[body].first_facet + corner / 3U] != 0U; }) | std::ranges::to<std::vector>();
    Disjoint_sets regions{level.empty() ? 0UZ : count};
    std::ranges::for_each(level, [&](std::uint32_t corner) {
        const auto other = edges.beyond(corner / 3U, corner % 3U).value_or(corner) / 3U;
        regions.join(corner / 3U, levels[courses[body].first_facet + other] != 0U ? other : corner / 3U);
    });
    const auto leads_off = [&](std::uint32_t corner) {
        const bool back = facet(body, corner / 3U).back;
        const auto falls = [&](const Entry& entry) {
            const auto other = facet(body, entry.triangle);
            return !other.level() && (other.back != back || other.takes(entry.side));
        };
        return onward(body, corner, 0.5F).transform(falls).value_or(true);
    };
    auto corners = level | std::views::filter(leads_off) | std::ranges::to<std::vector>();
    const auto pieces = corners | std::views::transform([&](std::uint32_t corner) {
        const auto& triangle = held.triangles[corner / 3U];
        const auto end = [&](std::uint32_t at) { return mesh_line_point{.place = packed(held.points[triangle[at % 3U]]), .width = 0.0F, .pressure = 1.0F}; };
        return Piece{.segment = {.start = end(corner), .end = end(corner % 3U + 1U), .along = {}, .line = regions.root(corner / 3U)}, .facings = {Eigen::Vector3f::Zero(), Eigen::Vector3f::Zero()}};
    }) | std::ranges::to<std::vector>();
    return {
        .lines = std::make_unique<const Lines>(pieces), .corners = std::move(corners), .regions = std::views::indices(level.empty() ? 0U : count) | std::views::transform([&](std::uint32_t triangle) {
            return regions.root(triangle);
        }) | std::ranges::to<std::vector>()
    };
}

auto Drainage::steepest_face(std::uint32_t body, std::uint32_t point, bool back) const -> std::optional<Turn_at_point> {
    const auto down = [&](std::uint32_t corner) -> std::optional<Turn_at_point> {
        const auto held = facet(body, corner / 3U);
        const bool opens = held.area > 0.0F && !held.level() && held.order[1] == corner % 3U && !held.fans && held.middle > 0.0F && held.middle < 1.0F;
        return opens && held.back == back ? std::optional{Turn_at_point{.corner = corner, .side = 0U, .slope = -held.down.dot(courses[body].up)}} : std::nullopt;
    };
    const auto faces = shape(body).fan(point) | std::views::transform(down) | std::views::join | std::ranges::to<std::vector>();
    const auto found = std::ranges::max_element(faces, {}, &Turn_at_point::slope);
    return found != faces.end() ? std::optional{*found} : std::nullopt;
}

auto Drainage::steepest_side(std::uint32_t body, std::uint32_t point) const -> std::optional<Turn_at_point> {
    const auto& held = shape(body);
    const auto along = [&](std::uint32_t corner, std::uint32_t other, std::uint32_t side) {
        const Eigen::Vector3f fall = held.points[point] - held.points[held.triangles[corner / 3U][other]];
        return Turn_at_point{.corner = corner, .side = side, .slope = fall.stableNormalized().dot(courses[body].up)};
    };
    const auto sides = held.fan(point)
                       | std::views::transform([&](std::uint32_t corner) {
                             const auto own = corner % 3U;
                             return std::array{along(corner, (own + 1U) % 3U, own), along(corner, (own + 2U) % 3U, (own + 2U) % 3U)};
                         })
                       | std::views::join
                       | std::ranges::to<std::vector>();
    const auto found = std::ranges::max_element(sides, {}, &Turn_at_point::slope);
    return found != sides.end() && found->slope > level_slope ? std::optional{*found} : std::nullopt;
}

auto Drainage::divide(const Progress& progress) -> std::expected<void, mesh_status> {
    std::vector<std::uint32_t> counts(courses.back().first_facet + 1U);
    std::vector<std::uint8_t> levels(counts.size());
    const auto wet_bodies =
        std::views::indices(static_cast<std::uint32_t>(scene->bodies.size())) | std::views::filter([&](std::uint32_t body) { return !scene->bodies[body].shelters; }) | std::ranges::to<std::vector>();
    std::vector<std::uint32_t> lengths;
    const auto each_face = [&](double part, const std::invocable<std::uint32_t, std::uint32_t> auto& visit) {
        const auto whole = static_cast<double>(std::max(courses.back().first_facet, 1U));
        return data::outcomes::each(wet_bodies, [&](std::uint32_t body) {
            const auto count = shape(body).triangles.size();
            return each(count, sites_per_task, progress.part(part * static_cast<double>(count) / whole), [&](std::size_t face) { std::invoke(visit, body, static_cast<std::uint32_t>(face)); });
        });
    };
    const auto count = [&](std::uint32_t body, std::uint32_t face) {
        const auto held = facet(body, face);
        counts[courses[body].first_facet + face] = held.area > 0.0F ? held.columns * std::max(held.level_rows, 1U) : 0U;
        levels[courses[body].first_facet + face] = held.area > 0.0F && held.level() ? 1U : 0U;
    };
    const auto cut = [&](std::uint32_t body, std::uint32_t face) {
        std::ranges::for_each(
            std::views::indices(counts[courses[body].first_facet + face]), [&](std::uint32_t index) { strips[first_of(body, face) + index] = {.body = body, .face = face, .index = index}; });
    };
    const auto measure = [&](std::size_t strip) {
        const auto held = facet(strips[strip].body, strips[strip].face);
        lengths[strip] = held.level() ? 1U : counted(held.strip_area(strips[strip].index) * static_cast<float>(held.columns) / held.width, step());
    };
    const auto channel = [&](std::uint32_t body) {
        auto& course = courses[body];
        const auto& edges = shape(body).edges();
        course.exits = exits_of(body, levels);
        std::vector<std::uint8_t> valleys(3UZ * shape(body).triangles.size());
        course.channels.assign(edges.edges.size(), absent);
        const auto dig = [&](std::uint32_t edge) {
            const auto& ends = edges.edges[edge].ends;
            course.channels[edge] = static_cast<std::uint32_t>(strips.size());
            strips.push_back({.body = body, .face = edge, .index = absent});
            lengths.push_back(counted((shape(body).points[ends[1]] - shape(body).points[ends[0]]).norm(), step()));
        };
        const auto next = [&](std::uint32_t edge) {
            const auto point = channel_end(body, edge, true);
            const auto along = steepest_face(body, point, channel_back(body, edge)) ? std::nullopt : steepest_side(body, point);
            const auto onto = along.transform([&](const Turn_at_point& held) { return edges.sides[held.corner / 3U][held.side]; }).and_then([&](std::uint32_t other) {
                return other != edge && course.channels[other] == absent ? std::optional{other} : std::nullopt;
            });
            std::ranges::for_each(onto, [&](std::uint32_t) { dig(edge); });
            return onto;
        };
        const auto part = progress.part(0.4 * static_cast<double>(valleys.size()) / static_cast<double>(std::max<std::size_t>(3UZ * courses.back().first_facet, 1UZ)));
        return each(valleys.size(), sites_per_task, part, [&](std::size_t corner) { valleys[corner] = valley(body, static_cast<std::uint32_t>(corner)) ? 1U : 0U; }).transform([&] {
            std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(valleys.size()))
                                      | std::views::filter([&](std::uint32_t corner) { return valleys[corner] != 0U && course.channels[edges.sides[corner / 3U][corner % 3U]] == absent; }),
                [&](std::uint32_t corner) { dig(data::outcomes::iterate(edges.sides[corner / 3U][corner % 3U], next)); });
        });
    };
    return each_face(0.2, count)
        .and_then([&] {
            first_strip.assign(counts.size(), 0U);
            std::exclusive_scan(counts.begin(), counts.end(), first_strip.begin(), 0U);
            strips.resize(first_strip.back());
            lengths.resize(strips.size());
            return each_face(0.2, cut);
        })
        .and_then([&] { return each(strips.size(), sites_per_task, progress.part(0.2), measure); })
        .and_then([&] { return data::outcomes::each(wet_bodies, channel); })
        .transform([&] {
            first_slot.assign(strips.size() + 1UZ, 0U);
            std::transform_inclusive_scan(lengths.begin(), lengths.end(), std::ranges::next(first_slot.begin()), std::plus{}, [](std::uint32_t rows) static { return rows + 1U; });
        });
}

// --- [ROUTES]

auto Drainage::entering(std::uint32_t body, std::uint32_t triangle, const Eigen::Vector3f& weights, bool lands) const -> std::vector<Transfer> {
    const auto stands = [&] {
        const auto held = facet(body, triangle);
        const auto at = held.at(weights);
        const auto column = std::min(static_cast<std::uint32_t>(at.x() * static_cast<float>(held.columns)), held.columns - 1U);
        const auto count = held.level() ? held.level_rows : rows(first_of(body, triangle) + column);
        const auto row = std::min(static_cast<std::uint32_t>(at.y() * static_cast<float>(count)), count - 1U);
        return std::vector{Transfer{.strip = first_of(body, triangle) + (held.level() ? column * held.level_rows + row : column), .slot = held.level() ? 1U : row + 1U, .share = 1.0F, .lands = lands}};
    };
    return scene->bodies[body].shelters || shape(body).edges().areas[triangle] <= 0.0F ? std::vector<Transfer>{} : stands();
}

auto Drainage::spread(std::uint32_t body, const Entry& entry, float half) const -> std::vector<Transfer> {
    const auto held = facet(body, entry.triangle);
    const auto count = static_cast<float>(held.columns);
    const float middle = entry.weights[(entry.side + 1U) % 3U];
    const auto column = [&](float share) { return count * std::clamp(std::lerp(held.share(entry.side), held.share((entry.side + 1U) % 3U), std::clamp(share, 0.0F, 1.0F)), 0.0F, 1.0F); };
    const auto [low, high] = std::minmax({column(middle - half), column(middle + half)});
    const auto first = std::min(static_cast<std::uint32_t>(low), held.columns - 1U);
    const auto last = std::min(static_cast<std::uint32_t>(high), held.columns - 1U);
    const float whole = high - low;
    const auto part = [&](std::uint32_t index) {
        const float overlap = std::min(high, static_cast<float>(index + 1U)) - std::max(low, static_cast<float>(index));
        return Transfer{.strip = first_of(body, entry.triangle) + index, .slot = 0U, .share = first == last ? 1.0F : std::max(0.0F, overlap) / whole, .lands = false};
    };
    return std::views::iota(first, last + 1U) | std::views::transform(part) | std::ranges::to<std::vector>();
}

auto Drainage::dropped(std::uint32_t body, std::uint32_t triangle, const Eigen::Vector3f& weights, bool back) const -> std::vector<Transfer> {
    const Surface_point point{.body = scene->bodies[body], .triangle = triangle, .weights = weights};
    const Eigen::Vector3f place = point.place();
    const Eigen::Vector3f face = (back ? -1.0F : 1.0F) * point.face();
    const auto carries = [&](const Hit& hit) -> std::optional<Hit> {
        const bool own = hit.site.body == body && hit.site.triangle == triangle;
        return own || scene->bodies[hit.site.body].shelters || facet(hit.site.body, hit.site.triangle).back ? std::nullopt : std::optional{hit};
    };
    const auto onto = [&](const Hit& hit, bool lands) { return entering(hit.site.body, hit.site.triangle, weights_of(hit.site), lands); };
    const auto bridged = scene->nearest(place - capillary_length * up, absent, absent, 0.5F * capillary_length).and_then(carries);
    const auto below = [&] { return scene->cast(lifted(place, face - up), -up, std::numeric_limits<float>::infinity()); };
    return bridged ? onto(*bridged, false) : below().transform([&](const Hit& hit) { return onto(hit, true); }).value_or(std::vector<Transfer>{});
}

auto Drainage::released(const Passing& at) const -> std::vector<Transfer> {
    constexpr auto most_drips = 16.0F;
    const auto side = at.corner % 3U;
    const auto places = shape(at.body).corners(at.corner / 3U);
    const float length = (at.to - at.from) * (places.col((side + 1U) % 3U) - places.col(side)).norm();
    const auto count = static_cast<std::uint32_t>(std::clamp(std::ceil(length / step()), 1.0F, most_drips));
    const auto drip = [&](std::uint32_t index) {
        return dropped(at.body, at.corner / 3U, on_side(side, std::lerp(at.from, at.to, (static_cast<float>(index) + 0.5F) / static_cast<float>(count))), at.back);
    };
    return std::views::indices(count) | std::views::transform(drip) | std::views::join | std::views::transform([&](const Transfer& held) {
        return Transfer{.strip = held.strip, .slot = held.slot, .share = held.share / static_cast<float>(count), .lands = held.lands};
    }) | std::ranges::to<std::vector>();
}

auto Drainage::crossed(const Passing& at) const -> std::vector<Transfer> {
    const auto& held = shape(at.body);
    const auto side = at.corner % 3U;
    const float middle = 0.5F * (at.from + at.to);
    const auto length = [&](std::uint32_t triangle, std::uint32_t from) {
        const auto places = held.corners(triangle);
        return (places.col((from + 1U) % 3U) - places.col(from)).norm();
    };
    const auto along = [&](std::uint32_t edge) {
        const auto strip = courses[at.body].channels[edge];
        return strip != absent ? std::vector{Transfer{.strip = strip, .slot = channel_slot(at.body, edge, held.corners(at.corner / 3U) * on_side(side, middle)), .share = 1.0F, .lands = false}}
                               : std::vector<Transfer>{};
    };
    const auto over = [&](const Entry& entry) {
        const auto next = facet(at.body, entry.triangle);
        const float half = 0.5F * (at.to - at.from) * length(at.corner / 3U, side) / std::max(length(entry.triangle, entry.side), std::numeric_limits<float>::min());
        return next.back != at.back     ? released(at)
               : next.level()           ? entering(at.body, entry.triangle, entry.weights, false)
               : next.takes(entry.side) ? spread(at.body, entry, half)
                                        : along(held.edges().sides[at.corner / 3U][side]);
    };
    const auto entry = onward(at.body, at.corner, middle);
    return entry ? over(*entry) : released(at);
}

auto Drainage::from_point(std::uint32_t body, std::uint32_t point, bool back) const -> std::vector<Transfer> {
    const auto& held = shape(body);
    const auto fan = held.fan(point);
    const auto into = [&](const Turn_at_point& face) { return entering(body, face.corner / 3U, Eigen::Vector3f::Unit(face.corner % 3U), false); };
    const auto along = [&](const Turn_at_point& side) {
        const auto strip = courses[body].channels[held.edges().sides[side.corner / 3U][side.side]];
        return strip != absent ? std::vector{Transfer{.strip = strip, .slot = 0U, .share = 1.0F, .lands = false}} : std::vector<Transfer>{};
    };
    const auto resting = [&] {
        const auto open = std::ranges::find_if(fan, [&](std::uint32_t corner) { return held.edges().areas[corner / 3U] > 0.0F && facet(body, corner / 3U).back != back; });
        const auto level = std::ranges::find_if(fan, [&](std::uint32_t corner) { return held.edges().areas[corner / 3U] > 0.0F && facet(body, corner / 3U).level(); });
        const auto free = std::ranges::find_if(fan, [&](std::uint32_t corner) { return !held.edges().beyond(corner / 3U, corner % 3U); });
        return level != fan.end()                       ? entering(body, *level / 3U, Eigen::Vector3f::Unit(*level % 3U), false)
               : open != fan.end() || free != fan.end() ? dropped(body, fan.front() / 3U, Eigen::Vector3f::Unit(fan.front() % 3U), back)
                                                        : std::vector<Transfer>{};
    };
    const auto face = steepest_face(body, point, back);
    const auto side = steepest_side(body, point);
    return face ? into(*face) : side ? along(*side) : resting();
}

auto Drainage::from_level(const Strip& strip, const Facet& held) const -> std::vector<Transfer> {
    const auto& [lines, corners, regions] = courses[strip.body].exits;
    const Eigen::Vector3f place = cell(held, strip, 0U, Eigen::Vector2f::Constant(0.5F));
    const auto region = regions[strip.face];
    Nearest found;
    const auto closer = [&](const Nearest& next, float radius) {
        auto candidate = next;
        candidate.distance = lines->segments[next.segment].line == region ? next.distance : std::numeric_limits<float>::infinity();
        found = std::ranges::min(found, candidate, {}, &Nearest::distance);
        return std::min(radius, candidate.distance);
    };
    lines->near(place, std::numeric_limits<float>::infinity(), std::ref(closer));
    const auto off = [&] {
        const auto& segment = lines->segments[found.segment];
        const float half = 0.5F * step() / std::max((vector_of(segment.end.place) - vector_of(segment.start.place)).norm(), step());
        return crossed({.body = strip.body, .corner = corners[found.segment], .from = std::max(0.0F, found.share - half), .to = std::min(1.0F, found.share + half), .back = held.back});
    };
    return std::isfinite(found.distance) ? off() : std::vector<Transfer>{};
}

auto Drainage::from_slope(const Strip& strip, const Facet& held) const -> std::vector<Transfer> {
    const auto count = static_cast<float>(held.columns);
    const float low = static_cast<float>(strip.index) / count;
    const float high = static_cast<float>(strip.index + 1U) / count;
    const auto through = [&](std::uint32_t side) {
        const float start = held.share(side);
        const float end = held.share((side + 1U) % 3U);
        const float from = std::max(low, std::min(start, end));
        const float to = std::min(high, std::max(start, end));
        const auto place = [&](float x) { return (x - start) / (end - start); };
        const auto passed = [&] {
            const auto [first, last] = std::minmax({place(from), place(to)});
            return crossed({.body = strip.body, .corner = 3U * strip.face + side, .from = first, .to = last, .back = held.back})
                   | std::views::transform([&](const Transfer& next) { return Transfer{.strip = next.strip, .slot = next.slot, .share = next.share * (to - from) * count, .lands = next.lands}; })
                   | std::ranges::to<std::vector>();
        };
        return held.gives(side) && to > from ? passed() : std::vector<Transfer>{};
    };
    return std::array{through(0U), through(1U), through(2U)} | std::views::join | std::ranges::to<std::vector>();
}

auto Drainage::leaving_strip(std::uint32_t strip) const -> std::vector<Transfer> {
    const auto& own = strips[strip];
    const auto off_face = [&] {
        const auto held = facet(own.body, own.face);
        return held.level() ? from_level(own, held) : from_slope(own, held);
    };
    return own.channel() ? from_point(own.body, channel_end(own.body, own.face, true), channel_back(own.body, own.face)) : off_face();
}

auto Drainage::route(const Progress& progress) -> std::expected<void, mesh_status> {
    constexpr std::size_t strips_per_part = 1024UZ;
    const auto parts = (strips.size() + strips_per_part - 1UZ) / strips_per_part;
    std::vector<std::vector<Transfer>> found(parts);
    first_transfer.assign(strips.size() + 1UZ, 0U);
    const auto lead = [&](std::size_t part) {
        std::ranges::for_each(std::views::iota(part * strips_per_part, std::min((part + 1UZ) * strips_per_part, strips.size())), [&](std::size_t strip) {
            const auto next = leaving_strip(static_cast<std::uint32_t>(strip));
            first_transfer[strip + 1UZ] = static_cast<std::uint32_t>(next.size());
            found[part].append_range(next);
        });
    };
    return each(parts, 1UZ, progress, lead).transform([&] {
        std::partial_sum(first_transfer.begin(), first_transfer.end(), first_transfer.begin());
        transfers = found | std::views::join | std::ranges::to<std::vector>();
    });
}

// --- [ARRIVAL]

auto Drainage::open(const Eigen::Vector3f& wet) const -> float {
    constexpr auto grazing = 0.1F;
    return std::ranges::fold_left(ways, 0.0F, [&](float sum, const Eigen::Vector3f& way) { return sum + std::max(0.0F, wet.dot(way)); })
           / (static_cast<float>(ways.size()) * std::max(grazing, -fall.dot(up)));
}

auto Drainage::expose(std::optional<const Drainage&> before, const Progress& progress) -> std::expected<void, mesh_status> {
    constexpr std::uint32_t probes = 4U;
    const auto most_ways = static_cast<std::uint32_t>(ways.size());
    const auto changed = before ? moved(*before->scene, *scene) : std::vector<Eigen::AlignedBox3f>{};
    const auto matches = std::views::indices(before ? scene->bodies.size() : 0UZ) | std::views::transform([&](std::size_t body) {
        const auto& now = scene->bodies[body];
        const auto same = [&](const Placed& then) { return !then.shelters && then.stands_as(now); };
        return static_cast<std::uint32_t>(std::ranges::distance(before->scene->bodies.begin(), std::ranges::find_if(before->scene->bodies, same)));
    }) | std::ranges::to<std::vector>();
    const auto shaded = [&](const Eigen::Vector3f& place) {
        return std::ranges::any_of(changed, [&](const Eigen::AlignedBox3f& box) {
            const Eigen::Vector3f away = box.center() - place;
            const float radius = 0.5F * box.sizes().norm() + step();
            const float along = -fall.dot(away);
            return along > -radius && (away + along * fall).norm() < radius + std::tan(std::min(rain.gusts, 1.4F)) * (along + radius);
        });
    };
    sky.assign(first_slot.back(), 0.0F);
    return each(laid(), sites_per_task, progress, [&](std::size_t index) {
        const auto strip = static_cast<std::uint32_t>(index);
        const auto& own = strips[strip];
        const auto& body = scene->bodies[own.body];
        const auto held = facet(own.body, own.face);
        const Eigen::Vector3f wet = body.turn * held.wet;
        const auto striking = std::views::indices(most_ways) | std::views::filter([&](std::uint32_t way) { return wet.dot(ways[way]) > 0.0F; }) | std::ranges::to<std::vector>();
        const float whole = open(wet);
        const bool known = before.has_value() && matches[own.body] < before->scene->bodies.size();
        std::ranges::for_each(std::views::indices(rows(strip)), [&](std::uint32_t row) {
            const auto clear = [&](std::uint32_t way) {
                return !scene->blocked(lifted(body.outside(cell(held, own, row, spread_point(most_ways + way))), wet), ways[way], std::numeric_limits<float>::infinity());
            };
            const auto searched = [&] {
                const auto seen = std::ranges::count_if(striking | std::views::take(probes), clear);
                const auto each_way = [&] {
                    const auto struck = [&](float sum, std::uint32_t way) { return sum + wet.dot(ways[way]); };
                    return whole * std::ranges::fold_left(striking | std::views::filter(clear), 0.0F, struck) / std::ranges::fold_left(striking, 0.0F, struck);
                };
                return seen == 0 ? 0.0F : seen == std::min(std::ssize(striking), std::ptrdiff_t{probes}) ? whole : each_way();
            };
            const bool same = known && !shaded(body.outside(cell(held, own, row, Eigen::Vector2f::Constant(0.5F))));
            sky[first_slot[strip] + 1U + row] = same ? before->sky[before->first_slot[before->first_of(matches[own.body], own.face) + own.index] + 1U + row] : searched();
        });
    });
}

// --- [FLOWING]

auto Drainage::height(std::uint32_t strip) const -> float {
    const auto& own = strips[strip];
    const auto& body = scene->bodies[own.body];
    const auto low = [&] {
        const auto held = facet(own.body, own.face);
        return held.level() ? up.dot(body.outside(held.start)) - capillary_length : up.dot(body.outside(held.place(held.center(own.index), 1.0F)));
    };
    return own.channel() ? up.dot(body.outside(shape(own.body).points[channel_end(own.body, own.face, true)])) : low();
}

auto Drainage::accumulate(const Progress& progress) -> std::expected<void, mesh_status> {
    constexpr std::size_t strips_per_task = 64UZ;
    constexpr auto most_rounds = 6;
    std::vector<float> heights(strips.size());
    each(strips.size(), sites_per_task, [&](std::size_t strip) { heights[strip] = height(static_cast<std::uint32_t>(strip)); });
    const auto falls = [&](std::uint32_t from, const Transfer& next) { return heights[next.strip] < heights[from] || (heights[next.strip] <= heights[from] && next.strip < from); };

    std::vector<std::uint32_t> waiting(strips.size());
    each(strips.size(), sites_per_task, [&](std::size_t index) {
        const auto strip = static_cast<std::uint32_t>(index);
        std::ranges::for_each(out_of(strip) | std::views::filter([&](const Transfer& next) { return falls(strip, next); }),
            [&](const Transfer& next) { std::atomic_ref{waiting[next.strip]}.fetch_add(1U, std::memory_order_relaxed); });
    });
    auto order = std::views::indices(static_cast<std::uint32_t>(strips.size())) | std::views::filter([&](std::uint32_t strip) { return waiting[strip] == 0U; }) | std::ranges::to<std::vector>();
    std::vector<std::size_t> waves{0UZ};
    const auto next_wave = [&](std::size_t last) -> std::optional<std::size_t> {
        const auto first = waves.back();
        oneapi::tbb::enumerable_thread_specific<std::vector<std::uint32_t>> ready;
        each(last - first, strips_per_task, [&](std::size_t place) {
            const auto strip = order[first + place];
            const auto freed = [&](const Transfer& next) { return falls(strip, next) && std::atomic_ref{waiting[next.strip]}.fetch_sub(1U, std::memory_order_acq_rel) == 1U; };
            std::ranges::for_each(out_of(strip), [&](const Transfer& next) { ready.local().append_range(std::views::single(next.strip) | std::views::take(freed(next) ? 1 : 0)); });
        });
        order.append_range(ready | std::views::join);
        waves.append_range(std::views::single(last) | std::views::take(order.size() > last ? 1 : 0));
        return order.size() > last ? std::optional{order.size()} : std::nullopt;
    };
    waves.push_back(data::outcomes::iterate(order.size(), next_wave));

    std::vector<std::int64_t> amounts(first_slot.back());
    std::vector<std::int64_t> landed(first_slot.back());
    std::vector<double> passed(strips.size());
    runoff.assign(first_slot.back(), 0.0F);
    const auto pour = [&](const Transfer& next, double amount) {
        const auto slot = first_slot[next.strip] + next.slot;
        const double share = amount * static_cast<double>(next.share) * fixed_unit;
        std::atomic_ref{amounts[slot]}.fetch_add(std::llround(next.lands ? share * static_cast<double>(kept()) : share), std::memory_order_relaxed);
        std::atomic_ref{landed[slot]}.fetch_add(next.lands ? std::llround(share) : 0LL, std::memory_order_relaxed);
    };
    const auto run = [&](std::uint32_t strip) {
        struct Bed {
            float length;
            double width;
            double area;
        };

        const auto& own = strips[strip];
        const auto on_face = [&] {
            const auto held = facet(own.body, own.face);
            return Bed{
                .length = held.level() ? step() : held.length(held.center(own.index)),
                .width = static_cast<double>(held.level() ? step() : held.width / static_cast<float>(held.columns)),
                .area = static_cast<double>(cell_area(held, strip))
            };
        };
        const auto in_channel = [&] {
            const auto& ends = shape(own.body).edges().edges[own.face].ends;
            return Bed{.length = (shape(own.body).points[ends[1]] - shape(own.body).points[ends[0]]).norm(), .width = 1.0, .area = 0.0};
        };
        const auto [length, width, area] = own.channel() ? in_channel() : on_face();
        const auto amount = [&](std::uint32_t slot) { return static_cast<double>(amounts[first_slot[strip] + slot]) / fixed_unit; };
        const double half = std::exp(-0.5 * static_cast<double>(rain.absorption * length) / static_cast<double>(rows(strip)));
        passed[strip] = amount(0U);
        std::ranges::for_each(std::views::indices(rows(strip)), [&](std::uint32_t row) {
            const auto slot = first_slot[strip] + row + 1U;
            const double gained = amount(row + 1U) + static_cast<double>(sky[slot] * kept()) * area;
            runoff[slot] = static_cast<float>((passed[strip] + 0.5 * gained) * half / width);
            passed[strip] = (passed[strip] + gained) * half * half;
        });
        std::ranges::for_each(out_of(strip) | std::views::filter([&](const Transfer& next) { return falls(strip, next); }), [&](const Transfer& next) { pour(next, passed[strip]); });
    };
    const auto returns = std::views::indices(static_cast<std::uint32_t>(strips.size())) | std::views::transform([&](std::uint32_t strip) {
        return out_of(strip) | std::views::filter([&falls, strip](const Transfer& next) { return !falls(strip, next); }) | std::views::transform([strip](const Transfer& next) {
            return Returned{.from = strip, .transfer = next};
        }) | std::ranges::to<std::vector>();
    }) | std::views::join | std::ranges::to<std::vector>();
    const auto rounds = returns.empty() ? 1 : most_rounds;
    const auto pass = [&](int) {
        std::ranges::fill(amounts, 0);
        std::ranges::fill(landed, 0);
        std::ranges::for_each(returns, [&](const Returned& held) { pour(held.transfer, passed[held.from]); });
        return data::outcomes::each(std::views::indices(waves.size() - 1UZ), [&](std::size_t wave) {
            const auto count = waves[wave + 1UZ] - waves[wave];
            const auto part = progress.part(static_cast<double>(count) / static_cast<double>(std::max(order.size(), 1UZ)) / rounds);
            return each(count, strips_per_task, part, [&](std::size_t place) { run(order[waves[wave] + place]); });
        });
    };
    const auto land = [&](std::size_t strip) {
        const auto held = facet(strips[strip].body, strips[strip].face);
        const double area = static_cast<double>(std::max(cell_area(held, static_cast<std::uint32_t>(strip)), spacing * spacing)) * fixed_unit;
        std::ranges::for_each(std::views::iota(first_slot[strip], first_slot[strip + 1U]), [&](std::uint32_t slot) { arriving[slot] += static_cast<float>(static_cast<double>(landed[slot]) / area); });
    };
    return data::outcomes::each(std::views::indices(rounds), pass).transform([&] {
        arriving = sky;
        each(laid(), sites_per_task, land);
    });
}

// --- [SPLASH]

auto Drainage::scatter(const Progress& progress) -> std::expected<void, mesh_status> {
    constexpr auto rising = 0.3F;
    const float size = rain.rebound / 6.0F;
    oneapi::tbb::enumerable_thread_specific<std::vector<Source>> found;
    const auto collect = [&](std::size_t index) {
        const auto strip = static_cast<std::uint32_t>(index);
        const auto& own = strips[strip];
        const auto& body = scene->bodies[own.body];
        const auto held = facet(own.body, own.face);
        const float area = cell_area(held, strip);
        found.local().append_range(std::views::indices((body.turn * held.wet).dot(up) > rising ? rows(strip) : 0U) | std::views::transform([&](std::uint32_t row) {
            const auto key = voxel(body.outside(cell(held, own, row, Eigen::Vector2f::Constant(0.5F))), size);
            return Source{.key = key, .volume = rain.splash * arriving[first_slot[strip] + row + 1U] * area, .area = area};
        }));
    };
    const auto wide = [&](const Source& source) { return voxel(voxel_center(source.key, size), 2.5F * rain.rebound); };
    return each(rain.splash > 0.0F && rain.rebound > 0.0F ? laid() : 0UZ, sites_per_task, progress, collect).transform([&] {
        auto cells = found | std::views::join | std::ranges::to<std::vector>();
        oneapi::tbb::parallel_sort(cells);
        sources = cells | std::views::chunk_by([](const Source& a, const Source& b) static { return a.key == b.key; }) | std::views::transform([](const auto& same) static {
            return std::ranges::fold_left(same, Source{.key = same.front().key, .volume = 0.0F, .area = 0.0F}, [](const Source& sum, const Source& next) static {
                return Source{.key = sum.key, .volume = sum.volume + next.volume, .area = sum.area + next.area};
            });
        }) | std::ranges::to<std::vector>();
        near_sources = sources | std::views::filter([](const Source& source) static { return source.volume > 0.0F; }) | std::views::transform(wide) | std::ranges::to<std::vector>();
        std::ranges::sort(near_sources);
        const auto repeated = std::ranges::unique(near_sources);
        near_sources.erase(repeated.begin(), repeated.end());
    });
}

auto Drainage::splashed(const Surface_point& point) const -> float {
    constexpr std::uint32_t arcs = 96U;
    constexpr std::uint32_t arc_steps = 8U;
    constexpr auto least_height = 0.05F;
    const float size = rain.rebound / 6.0F;
    const Eigen::Vector3f place = point.place();
    const auto around = [&](std::uint32_t index) -> Eigen::Vector3f {
        return {static_cast<float>(index % 3U) - 1.0F, static_cast<float>(index / 3U % 3U) - 1.0F, static_cast<float>(index / 9U) - 1.0F};
    };
    const bool near = !near_sources.empty() && std::ranges::any_of(std::views::indices(27U), [&](std::uint32_t index) {
        return std::ranges::binary_search(near_sources, voxel(place + 2.5F * rain.rebound * around(index), 2.5F * rain.rebound));
    });
    const auto thrown = [&](const Eigen::Vector3f& at) {
        const Eigen::Vector3f low = at - Eigen::Vector3f::Constant(0.5F * size);
        const Eigen::Vector3f share = (low / size).array().unaryExpr([](float lane) static { return lane - std::floor(lane); }).matrix();
        const auto part = [&](const Eigen::Vector2f& sum, std::uint32_t corner) -> Eigen::Vector2f {
            const Eigen::Vector3f step{static_cast<float>(corner & 1U), static_cast<float>(corner >> 1U & 1U), static_cast<float>(corner >> 2U)};
            const float weight = (Eigen::Vector3f::Ones() - (step - share).cwiseAbs()).prod();
            const auto key = voxel(low + size * step, size);
            const auto found = std::ranges::lower_bound(sources, key, {}, &Source::key);
            return found != sources.end() && found->key == key ? Eigen::Vector2f{sum + weight * Eigen::Vector2f{found->volume, found->area}} : sum;
        };
        const Eigen::Vector2f sum = std::ranges::fold_left(std::views::indices(8U), Eigen::Vector2f{Eigen::Vector2f::Zero()}, part);
        return sum.y() > 0.0F ? sum.x() / sum.y() : 0.0F;
    };
    const auto caught = [&] {
        const Eigen::Vector3f face = point.face();
        const Eigen::Vector3f origin = lifted(place, face);
        const Eigen::Matrix3f turn = turned_to(face);
        const auto arc = [&](std::uint32_t index) {
            const Eigen::Vector2f share = spread_point(index);
            const float height = rain.rebound * (static_cast<float>(index) + 0.5F) / static_cast<float>(arcs);
            const Eigen::Vector3f speed = std::sqrt(2.0F * height) * (turn * direction_about(Eigen::Vector3f::UnitZ(), std::sqrt(1.0F - share.x()), 2.0F * std::numbers::pi_v<float> * share.y()));
            const float rise = speed.dot(up);
            const float time = rise + std::sqrt(rise * rise + 2.0F * std::max(0.0F, rain.rebound - height));
            const auto along = [&](std::uint32_t step) -> Eigen::Vector3f {
                const float at = time * static_cast<float>(step) / static_cast<float>(arc_steps);
                return origin + at * speed - (0.5F * at * at) * up;
            };
            const auto strike = [&](std::uint32_t step) {
                const Eigen::Vector3f side = along(step + 1U) - along(step);
                return scene->cast(along(step), side.stableNormalized(), side.norm()).transform([&](const Hit& hit) {
                    const auto source = scene->at(hit.site);
                    const Eigen::Vector3f from = source->place();
                    const float launched = height + (place - from).dot(up);
                    const bool leaves = source->face().dot(side) < 0.0F && launched > 0.0F && launched <= rain.rebound;
                    return leaves ? thrown(from) * height / std::max(launched, least_height * rain.rebound) : 0.0F;
                });
            };
            auto struck = std::views::indices(arc_steps) | std::views::transform(strike) | std::views::join | std::views::take(1);
            return std::ranges::fold_left(struck, 0.0F, std::plus{});
        };
        return std::ranges::fold_left(std::views::indices(arcs) | std::views::transform(arc), 0.0F, std::plus{}) / static_cast<float>(arcs);
    };
    return near ? caught() : 0.0F;
}

// --- [READING]

auto Drainage::grid(std::uint32_t body, std::uint32_t triangle, const Facet& held, const Eigen::Vector3f& weights) const -> Flow {
    const auto at = held.at(weights);
    const auto between = [](float share, std::uint32_t count) static {
        const float place = std::clamp(share * static_cast<float>(count) - 0.5F, 0.0F, static_cast<float>(count - 1U));
        const auto first = static_cast<std::uint32_t>(place);
        return std::pair{std::array{first, std::min(first + 1U, count - 1U)}, place - static_cast<float>(first)};
    };
    const auto [columns, beside] = between(at.x(), held.columns);
    const auto column = [&](std::uint32_t index) {
        const auto strip = first_of(body, triangle) + index * std::max(held.level_rows, 1U);
        const auto [lines, below] = between(at.y(), held.level() ? held.level_rows : rows(strip));
        const auto read = [&](std::uint32_t row) {
            const auto slot = held.level() ? first_slot[strip + row] + 1U : first_slot[strip] + 1U + row;
            return Flow{.run = held.level() ? Eigen::Vector3f{Eigen::Vector3f::Zero()} : Eigen::Vector3f{runoff[slot] * held.down}, .arriving = arriving[slot]};
        };
        return read(lines[0]) * (1.0F - below) + read(lines[1]) * below;
    };
    return column(columns[0]) * (1.0F - beside) + column(columns[1]) * beside;
}

auto Drainage::at(std::uint32_t body, std::uint32_t triangle, const Eigen::Vector3f& weights) const -> Flow {
    constexpr auto bend = 0.8F;
    const auto& held = shape(body);
    const auto& edges = held.edges();
    const auto own = facet(body, triangle);
    const auto smooth = [&](std::uint32_t corner) {
        struct Mean {
            Flow sum;
            float area{};
        };

        const auto mean = std::ranges::fold_left(held.fan(held.triangles[triangle][corner]), Mean{}, [&](const Mean& sum, std::uint32_t other) {
            const auto beside = facet(body, other / 3U);
            const float area = beside.back == own.back && edges.normals[other / 3U].dot(edges.normals[triangle]) > bend ? std::min(edges.areas[other / 3U], spacing * step()) : 0.0F;
            return area > 0.0F ? Mean{.sum = sum.sum + grid(body, other / 3U, beside, Eigen::Vector3f::Unit(other % 3U)) * area, .area = sum.area + area} : sum;
        });
        return mean.sum * (1.0F / std::max(mean.area, std::numeric_limits<float>::min()));
    };
    const auto beside_channel = [&](std::uint32_t side) {
        const auto strip = courses[body].channels[edges.sides[triangle][side]];
        const Eigen::Matrix3f places = held.corners(triangle);
        const float height = 2.0F * own.area / (places.col((side + 1U) % 3U) - places.col(side)).norm();
        const float near = strip != absent ? std::max(0.0F, 1.0F - weights[(side + 2U) % 3U] * height / spacing) / spacing : 0.0F;
        const auto carried = [&] {
            const auto edge = edges.sides[triangle][side];
            const Eigen::Vector3f fall = held.points[channel_end(body, edge, true)] - held.points[channel_end(body, edge, false)];
            return Flow{.run = (near * runoff[first_slot[strip] + channel_slot(body, edge, places * weights)]) * fall.normalized(), .arriving = 0.0F};
        };
        return near > 0.0F ? carried() : Flow{};
    };
    const auto read = [&] {
        const bool single = own.columns == 1U && (own.level() ? own.level_rows : rows(first_of(body, triangle))) == 1U;
        const auto spread_flow = single ? smooth(0U) * weights.x() + smooth(1U) * weights.y() + smooth(2U) * weights.z() : grid(body, triangle, own, weights);
        return spread_flow + beside_channel(0U) + beside_channel(1U) + beside_channel(2U);
    };
    return own.area > 0.0F && !own.back && !scene->bodies[body].shelters ? read() : Flow{};
}

auto Drainage::differs(const Drainage& other, std::uint32_t body, std::uint32_t triangle) const -> bool {
    constexpr auto slight = 1.0e-3F;
    const auto apart = [](float a, float b) static { return std::abs(a - b) > slight * std::max({1.0F, std::abs(a), std::abs(b)}); };
    const auto first = first_of(body, triangle);
    const auto last = first_strip[courses[body].first_facet + triangle + 1U];
    const auto offset = other.first_slot[other.first_of(body, triangle)];
    const auto own = std::ranges::any_of(std::views::iota(first_slot[first], first_slot[last]), [&](std::uint32_t slot) {
        const auto same = offset + (slot - first_slot[first]);
        return apart(runoff[slot], other.runoff[same]) || apart(arriving[slot], other.arriving[same]);
    });
    return own || std::ranges::any_of(shape(body).edges().sides[triangle], [&](std::uint32_t edge) {
        const auto strip = courses[body].channels[edge];
        const auto then = other.courses[body].channels[edge];
        return strip != absent && then != absent
               && std::ranges::any_of(std::views::indices(rows(strip) + 1U), [&](std::uint32_t slot) { return apart(runoff[first_slot[strip] + slot], other.runoff[other.first_slot[then] + slot]); });
    });
}

namespace {

// --- [DRAINING]

auto drained(const std::shared_ptr<const Scene>& scene, const mesh_rain& rain, std::optional<const Drainage&> before, const Progress& progress)
    -> std::expected<std::shared_ptr<const Drainage>, mesh_status> {
    const auto lanes = [](const mesh_rain& held) static { return std::bit_cast<std::array<std::uint32_t, sizeof(mesh_rain) / sizeof(std::uint32_t)>>(held); };
    const auto known = before.and_then([&](const Drainage& held) { return lanes(held.rain) == lanes(rain) ? std::optional<const Drainage&>{held} : std::nullopt; });
    const auto made = std::make_shared<Drainage>();
    const auto connect = [&](const Placed& body) {
        const auto part = progress.part(0.2 / static_cast<double>(std::max(scene->bodies.size(), 1UZ)));
        const Shape& shape = *body.shape;
        const auto fan = [&](const Progress& held) {
            const auto beside = [&](std::uint32_t corner, const auto& visit) { std::invoke(visit, shape.triangles[corner / 3U][corner % 3U]); };
            return binned(shape.points.size(), 3UZ * shape.triangles.size(), held, [](std::size_t corner) static { return static_cast<std::uint32_t>(corner); }, beside);
        };
        return require(body.shelters, [&] { return shape.connect(part.part(0.8)).and_then([&] { return shape.fans.make(part.part(0.2), fan); }); });
    };
    const auto open = [&] {
        constexpr std::uint32_t most_ways = 32U;
        constexpr auto least_spacing = 2.0e-3;
        constexpr auto most_cells = 0x1p22;
        const auto wetted = [](double sum, const Placed& body) static {
            return sum + std::ranges::fold_left(body.shape->edges().areas, 0.0, [](double held, float next) static { return held + static_cast<double>(next); });
        };
        const double area = std::ranges::fold_left(scene->bodies | std::views::filter([](const Placed& body) static { return !body.shelters; }), 0.0, wetted);
        const auto suited = [&] { return rain.spacing > 0.0F ? rain.spacing : static_cast<float>(std::max(least_spacing, std::sqrt(area / (4.0 * most_cells)))); };
        const Eigen::Vector3f stated = vector_of(rain.fall);
        made->scene = scene;
        made->rain = rain;
        made->spacing = known ? known->spacing : suited();
        made->up = vector_of(rain.up).normalized();
        made->fall = stated.isZero() ? Eigen::Vector3f{-made->up} : Eigen::Vector3f{stated.normalized()};
        made->ways = std::views::indices(most_ways) | std::views::transform([&](std::uint32_t index) -> Eigen::Vector3f {
            const Eigen::Vector2f share = spread_point(index);
            return -direction_about(made->fall, std::cos(rain.gusts * std::sqrt(share.x())), 2.0F * std::numbers::pi_v<float> * share.y());
        }) | std::ranges::to<std::vector>();
        std::uint32_t facets{};
        made->courses.reserve(scene->bodies.size() + 1UZ);
        std::ranges::for_each(scene->bodies, [&](const Placed& body) {
            made->courses.push_back({.up = body.turn.transpose() * made->up, .first_facet = facets, .channels = {}, .exits = {}});
            facets += body.shelters ? 0U : static_cast<std::uint32_t>(body.shape->triangles.size());
        });
        made->courses.push_back({.up = made->up, .first_facet = facets, .channels = {}, .exits = {}});
    };
    return data::outcomes::each(scene->bodies, connect)
        .transform(open)
        .and_then([&] { return made->divide(progress.part(0.15)); })
        .and_then([&] { return made->expose(known, progress.part(0.4)); })
        .and_then([&] { return made->route(progress.part(0.1)); })
        .and_then([&] { return made->accumulate(progress.part(0.1)); })
        .and_then([&] { return made->scatter(progress.part(0.05)); })
        .transform([&] { return std::shared_ptr<const Drainage>{made}; });
}

auto on_raster(const Flow& flow, const Surface_point& at) -> std::array<float, 2> {
    const Eigen::Vector3f lanes = at.textured() * (at.body.get().turn * flow.run);
    return {lanes.x(), -lanes.y()};
}

auto changed(const Atlas& atlas, const Drainage& before, const Drainage& after, std::uint32_t body, const Progress& progress) -> std::expected<std::vector<mesh_window>, mesh_status> {
    const auto& now = after.scene->bodies[body];
    const auto& then = before.scene->bodies[body];
    const bool alike = std::abs(before.spacing - after.spacing) <= 0.0F && now.stands_as(then) && now.shelters == then.shelters;
    const float reach = 2.5F * after.rain.rebound;
    std::vector<Source> thrown;
    std::ranges::set_symmetric_difference(before.sources, after.sources, std::back_inserter(thrown));
    const float size = after.rain.rebound / 6.0F;
    const auto beside = [&](const Cell_reach& cell) {
        const Eigen::Vector3f center = now.outside(cell.bounds.center());
        const float radius = 0.5F * cell.bounds.sizes().norm() + reach + size;
        return std::ranges::any_of(thrown, [&](const Source& source) { return (voxel_center(source.key, size) - center).norm() < radius; });
    };
    const auto wetter = [&](std::uint32_t triangle) { return after.differs(before, body, triangle); };
    return atlas.windows([&](std::size_t index, const Cell_reach& cell) { return !now.shelters && (!alike || std::ranges::any_of(atlas.drawn.of(index), wetter) || beside(cell)); }, progress);
}

auto valid(const mesh_rain& rain) -> bool {
    return !vector_of(rain.up).isZero() && rain.gusts >= 0.0F && rain.gusts <= 0.5F * std::numbers::pi_v<float> && rain.spacing >= 0.0F && rain.cling >= 0.0F && rain.absorption >= 0.0F
           && rain.splash >= 0.0F && rain.splash <= 1.0F && rain.rebound >= 0.0F;
}

}

}

struct mesh_drainage {
    std::shared_ptr<const geometry::meshes::Drainage> held;
};

namespace geometry::meshes {

extern "C" mesh_status mesh_drainage_create(const mesh_scene* scene,
    const mesh_rain* rain,
    const mesh_drainage* _Nullable before,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_drainage* _Nullable* _Nonnull drainage) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto earlier = borrowed(before).transform([](const mesh_drainage& held) static -> const Drainage& { return *held.held; });
        return require(valid(*rain), mesh_status_invalid).and_then([&] { return drained(scene->held, *rain, earlier, progress); }).transform([&](std::shared_ptr<const Drainage> made) {
            *drainage = std::make_unique<mesh_drainage>(std::move(made)).release();
        });
    });
}

extern "C" mesh_status mesh_drainage_measure(const mesh_drainage* drainage,
    const mesh_places* places,
    float error,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    packed_float2* _Nullable runoff,
    float* _Nullable arriving,
    float* _Nullable unsheltered,
    float* _Nullable splash) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const Drainage& water = *drainage->held;
        const auto measure = [&](const Places& held) {
            const auto flows = borrowed(lanes(runoff), held.count());
            const auto depths = borrowed(arriving, held.count());
            const auto bare = borrowed(unsheltered, held.count());
            const auto thrown = borrowed(splash, held.count());
            const auto read = [&](std::size_t index, const mesh_site& site, const std::optional<Surface_point>& point) {
                const auto flow_at = [&](const Surface_point& at) { return water.at(site.body, at.triangle, at.weights); };
                const auto flow = flows.empty() && depths.empty() ? std::nullopt : point.transform(flow_at);
                put(flows, index, [&] { return point.transform([&](const Surface_point& at) { return on_raster(*flow, at); }).value_or(std::array<float, 2>{}); });
                put(depths, index, [&] { return flow.transform([](const Flow& found) static { return found.arriving; }).value_or(1.0F); });
                put(bare, index, [&] { return point.transform([&](const Surface_point& at) { return water.open(at.face()); }).value_or(1.0F); });
            };
            const auto splashes = [&] {
                const std::array accuracy{Accuracy{.error = error, .stride = held.stride(places->detail)}};
                return measured<1>(
                    held,
                    accuracy,
                    progress.part(0.7),
                    [&](std::size_t, const Surface_point& at) { return Eigen::Vector<float, 1>{water.splashed(at)}; },
                    unsettled,
                    [&](std::size_t place, const std::optional<Eigen::Vector<float, 1>>& found) {
                        put(thrown, place, [&] { return found.transform([](const Eigen::Vector<float, 1>& held_depth) static { return held_depth[0]; }).value_or(0.0F); });
                    });
            };
            return require(flows.empty() && depths.empty() && bare.empty(), [&] { return each_place(held, progress.part(0.3), read); }).and_then([&] { return require(thrown.empty(), splashes); });
        };
        return require(error > 0.0F, mesh_status_invalid).and_then([&] { return places_of(*places, *water.scene, true); }).and_then(measure);
    });
}

extern "C" mesh_status mesh_drainage_changes_find(const mesh_atlas* atlas,
    const mesh_drainage* before,
    const mesh_drainage* after,
    uint32_t body,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_window* _Nullable windows,
    size_t capacity,
    size_t* count) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto find = [&](std::span<mesh_window> rows) {
            return changed(*atlas, *before->held, *after->held, body, progress).transform([&](const std::vector<mesh_window>& found) { list<mesh_window>(found, rows, *count); });
        };
        return require(atlas->lies_on(*before->held->scene, body) && atlas->lies_on(*after->held->scene, body), mesh_status_invalid)
            .and_then([&] { return elements(windows, capacity); })
            .and_then(find);
    });
}

extern "C" void mesh_drainage_destroy(mesh_drainage* _Nullable drainage) noexcept { const std::unique_ptr<mesh_drainage> owned{drainage}; }

}
