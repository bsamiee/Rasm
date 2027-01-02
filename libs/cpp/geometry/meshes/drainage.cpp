#include "drainage.h"

#include <algorithm>
#include <array>
#include <atomic>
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

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <oneapi/tbb/enumerable_thread_specific.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"

#include "atlas.hxx"
#include "lines.hxx"
#include "scene.hxx"

namespace geometry::meshes {

namespace {

using data::outcomes::borrowed;
using data::outcomes::require;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t rain_ways = 32U;
constexpr auto level_slope = 1.0e-3F;
constexpr auto capillary_length = 2.7e-3F;
constexpr auto most_columns = 4096.0F;
constexpr auto fixed_unit = 0x1p36;
constexpr std::uint32_t lane_bits = std::numeric_limits<std::uint64_t>::digits / Eigen::Vector3f::SizeAtCompileTime;
constexpr auto lane_bias = 1ULL << (lane_bits - 1U);
constexpr auto lane_mask = 2ULL * lane_bias - 1ULL;

// --- [TYPES] ---------------------------------------------------------------------------

struct Facet {
    Eigen::Matrix<float, 2, 3> corners;
    Eigen::Vector3f start;
    Eigen::Vector3f across;
    Eigen::Vector3f down;
    Eigen::Vector3f wet;
    std::array<std::uint32_t, 3> order{};
    float area{};
    float left{};
    float width{};
    float middle{};
    std::uint32_t columns{};
    std::uint32_t level_rows{};
    bool back{};
    bool fans{};

    auto level() const -> bool { return level_rows > 0U; }

    auto share(std::uint32_t corner) const -> float { return (corners(0, corner) - left) / width; }

    auto span(float x) const -> Eigen::Vector2f {
        constexpr auto least = std::numeric_limits<float>::min();
        const float flat = std::lerp(corners(1, order[0]), corners(1, order[2]), x);
        const float bent = x < middle ? std::lerp(corners(1, order[0]), corners(1, order[1]), x / std::max(middle, least))
                                      : std::lerp(corners(1, order[1]), corners(1, order[2]), (x - middle) / std::max(1.0F - middle, least));
        return {std::min(flat, bent), std::abs(flat - bent)};
    }

    auto strip_area(std::uint32_t column) const -> float {
        constexpr auto least = std::numeric_limits<float>::min();
        const auto swept = [&](float x) { return area * (x < middle ? x * x / std::max(middle, least) : 1.0F - (1.0F - x) * (1.0F - x) / std::max(1.0F - middle, least)); };
        return swept(static_cast<float>(column + 1U) / static_cast<float>(columns)) - swept(static_cast<float>(column) / static_cast<float>(columns));
    }

    auto center(std::uint32_t column) const -> float { return (static_cast<float>(column) + 0.5F) / static_cast<float>(columns); }

    auto place(float x, float y) const -> Eigen::Vector3f {
        const Eigen::Vector2f along = span(x);
        return start + (left + x * width) * across + (along.x() + y * along.y()) * down;
    }

    auto at(const Eigen::Vector3f& weights) const -> Eigen::Vector2f {
        const Eigen::Vector2f held = corners * weights;
        const float x = std::clamp((held.x() - left) / width, 0.0F, 1.0F);
        const Eigen::Vector2f along = span(x);
        return {x, std::clamp((held.y() - along.x()) / std::max(along.y(), std::numeric_limits<float>::min()), 0.0F, 1.0F)};
    }

    auto wide(std::uint32_t side) const -> bool {
        constexpr auto parallel = 1.0e-5F;
        return std::abs(share((side + 1U) % 3U) - share(side)) > parallel;
    }

    auto takes(std::uint32_t side) const -> bool { return wide(side) && ((side + 2U) % 3U == order[1]) == fans; }

    auto gives(std::uint32_t side) const -> bool { return wide(side) && ((side + 2U) % 3U == order[1]) != fans; }
};

struct Strip {
    std::uint32_t body{};
    std::uint32_t face{};
    std::uint32_t index{};

    auto channel() const -> bool { return index == absent; }
};

struct Transfer {
    std::uint32_t strip{};
    std::uint32_t slot{};
    float share{};
    bool lands{};

    auto operator*(float held) const -> Transfer { return {.strip = strip, .slot = slot, .share = share * held, .lands = lands}; }
};

struct Passing {
    std::uint32_t body{};
    std::uint32_t corner{};
    float from{};
    float to{};
    float share{1.0F};
    bool back{};
};

struct Exits {
    std::unique_ptr<const mesh_lines> lines;
    std::vector<std::uint32_t> corners;
    std::vector<std::uint32_t> regions;
};

struct Courses {
    std::vector<std::uint32_t> channels;
    Exits exits;
    Eigen::Vector3f up;
    std::uint32_t first_facet{};
};

struct Flow {
    Eigen::Vector3f run{Eigen::Vector3f::Zero()};
    float arriving{};

    auto operator+(const Flow& other) const -> Flow { return {.run = run + other.run, .arriving = arriving + other.arriving}; }

    auto operator*(float share) const -> Flow { return {.run = run * share, .arriving = arriving * share}; }
};

struct Source {
    std::uint64_t key{};
    float volume{};
    float area{};

    auto operator<=>(const Source&) const = default;
};

struct Turn_at_point {
    std::uint32_t corner{};
    std::uint32_t side{};
    float slope{};
};

struct Drainage {
    std::shared_ptr<const Scene> scene;
    std::vector<Eigen::Vector3f> ways;
    std::vector<Courses> courses;
    std::vector<std::uint32_t> wet_bodies;
    std::vector<Facet> facets;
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
    mesh_rain rain{};
    Eigen::Vector3f up;
    Eigen::Vector3f fall;
    float sky_scale{};

    auto step() const -> float { return 4.0F * rain.spacing; }

    auto voxel_size() const -> float { return rain.rebound / 6.0F; }

    auto splash_reach() const -> float { return 2.5F * rain.rebound; }

    auto same_settings(const Drainage& other) const -> bool {
        constexpr std::array controls{&mesh_rain::gusts, &mesh_rain::spacing, &mesh_rain::cling, &mesh_rain::absorption, &mesh_rain::splash, &mesh_rain::rebound};
        return up == other.up && fall == other.fall && std::ranges::all_of(controls, [&](auto field) { return std::equal_to{}(rain.*field, other.rain.*field); });
    }

    auto shape(std::uint32_t body) const -> const Shape& { return *scene->bodies[body].shape; }

    auto laid() const -> std::size_t { return first_strip.back(); }

    auto facet(std::uint32_t body, std::uint32_t triangle) const [[clang::lifetimebound]] -> const Facet& { return facets[courses[body].first_facet + triangle]; }

    auto first_of(std::uint32_t body, std::uint32_t triangle) const -> std::uint32_t { return first_strip[courses[body].first_facet + triangle]; }

    auto rows(std::uint32_t strip) const -> std::uint32_t { return first_slot[strip + 1U] - first_slot[strip] - 1U; }

    auto out_of(std::uint32_t strip) const [[clang::lifetimebound]] -> std::span<const Transfer> {
        return std::span{transfers}.subspan(first_transfer[strip], first_transfer[strip + 1U] - first_transfer[strip]);
    }

    // --- [FACETS]

    static auto counted(float length, float step) -> std::uint32_t { return static_cast<std::uint32_t>(std::clamp(std::ceil(length / step), 1.0F, most_columns)); }

    static auto bucket(float share, std::uint32_t count) -> std::uint32_t { return std::min(static_cast<std::uint32_t>(share * static_cast<float>(count)), count - 1U); }

    auto make_facet(std::uint32_t body, std::uint32_t triangle, float overhang) const -> Facet {
        const auto& held = shape(body);
        const auto& course = courses[body];
        const Eigen::Vector3f normal = held.edges().normals[triangle];
        const bool back = normal.dot(course.up) < overhang;
        const Eigen::Vector3f wet = back ? Eigen::Vector3f{-normal} : normal;
        const Eigen::Vector3f downhill = wet * wet.dot(course.up) - course.up;
        const Eigen::Matrix3f places = held.corners(triangle);
        const bool level = downhill.norm() <= level_slope;
        const Eigen::Vector3f down = level ? Eigen::Vector3f{(places.col(1) - places.col(0)).stableNormalized()} : Eigen::Vector3f{downhill.normalized()};
        const Eigen::Vector3f across = wet.cross(down);
        const Eigen::Matrix3f delta = places.colwise() - places.col(0);
        Eigen::Matrix<float, 2, 3> corners;
        corners << across.transpose() * delta, down.transpose() * delta;
        const auto ordered = [&](std::uint32_t first, std::uint32_t second) { return corners(0, first) <= corners(0, second) ? std::array{first, second} : std::array{second, first}; };
        const auto [low, high] = ordered(0U, 1U);
        const auto [mid, last] = ordered(high, 2U);
        const auto [first, second] = ordered(low, mid);
        const std::array order{first, second, last};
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
            .columns = counted(width, level ? step() : rain.spacing),
            .level_rows = level ? counted(2.0F * area / width, step()) : 0U,
            .back = back,
            .fans = corners(1, order[1]) > std::lerp(corners(1, order[0]), corners(1, order[2]), middle)
        };
    }

    auto cell(const Facet& held, const Strip& strip, std::uint32_t row, const Eigen::Vector2f& within) const -> Eigen::Vector3f {
        const auto column = held.level() ? strip.index / held.level_rows : strip.index;
        const auto down = held.level() ? strip.index % held.level_rows : row;
        const auto count = held.level() ? held.level_rows : rows(first_of(strip.body, strip.face) + strip.index);
        return held.place((static_cast<float>(column) + within.x()) / static_cast<float>(held.columns), (static_cast<float>(down) + within.y()) / static_cast<float>(count));
    }

    auto cell_area(const Facet& held, std::uint32_t strip) const -> float {
        return held.level() ? held.strip_area(strips[strip].index / held.level_rows) / static_cast<float>(held.level_rows) : held.strip_area(strips[strip].index) / static_cast<float>(rows(strip));
    }

    auto channel_ends(std::uint32_t body, std::uint32_t edge) const -> std::array<std::uint32_t, 2> {
        const auto& [ends, faces] = shape(body).edges().edges[edge];
        return shape(body).along(edge).dot(courses[body].up) < 0.0F ? std::to_array(ends) : std::array{ends[1], ends[0]};
    }

    auto channel_slot(std::uint32_t body, std::uint32_t edge, const Eigen::Vector3f& place) const -> std::uint32_t {
        const auto& points = shape(body).points;
        const auto [high, low] = channel_ends(body, edge);
        return bucket(share_along<3>(points[high], points[low], place), rows(courses[body].channels[edge])) + 1U;
    }

    // --- [DIVISION]

    auto onward(std::uint32_t body, std::uint32_t corner, float share) const -> std::optional<Entry> {
        return entered(shape(body), {.triangle = corner / 3U, .side = corner % 3U, .weights = on_side(corner % 3U, share)});
    }

    auto exits_of(std::uint32_t body, const Progress& progress) const -> std::expected<Exits, mesh_status> {
        const auto& held = shape(body);
        const auto count = static_cast<std::uint32_t>(held.triangles.size());
        const auto is_level = [&](std::uint32_t triangle) {
            const auto& face = facet(body, triangle);
            return face.area > 0.0F && face.level();
        };
        const auto level = std::views::indices(3U * count) | std::views::filter([&](std::uint32_t corner) { return is_level(corner / 3U); }) | std::ranges::to<std::vector>();
        Disjoint_sets regions{level.empty() ? 0UZ : count};
        std::ranges::for_each(level, [&](std::uint32_t corner) {
            const auto other = held.edges().beyond(corner / 3U, corner % 3U).value_or(corner) / 3U;
            regions.join(corner / 3U, is_level(other) ? other : corner / 3U);
        });
        const auto leads_off = [&](std::uint32_t corner) {
            const bool back = facet(body, corner / 3U).back;
            const auto falls = [&](const Entry& entry) {
                const auto& other = facet(body, entry.triangle);
                return !other.level() && (other.back != back || other.takes(entry.side));
            };
            return onward(body, corner, 0.5F).transform(falls).value_or(true);
        };
        auto corners = level | std::views::filter(leads_off) | std::ranges::to<std::vector>();
        const auto pieces = corners | std::views::transform([&](std::uint32_t corner) {
            const auto end = [&](std::uint32_t at) { return mesh_line_point{.place = packed(held.points[held.triangles[corner / 3U][at % 3U]]), .width = 0.0F, .pressure = 1.0F}; };
            return Piece{.segment = {.start = end(corner), .end = end(corner % 3U + 1U), .along = {}, .line = regions.root(corner / 3U)}};
        }) | std::ranges::to<std::vector>();
        return strung(pieces, progress).transform([&](std::unique_ptr<mesh_lines> lines) {
            return Exits{
                .lines = std::move(lines),
                .corners = std::move(corners),
                .regions = std::views::indices(static_cast<std::uint32_t>(regions.parents.size())) | std::views::transform([&](std::uint32_t triangle) {
                    return regions.root(triangle);
                }) | std::ranges::to<std::vector>()
            };
        });
    }

    auto steepest_face(std::uint32_t body, std::uint32_t point, bool back) const -> std::optional<Turn_at_point> {
        const auto down = [&](std::uint32_t corner) -> std::optional<Turn_at_point> {
            const auto& held = facet(body, corner / 3U);
            const bool opens = held.area > 0.0F && !held.level() && held.order[1] == corner % 3U && !held.fans && held.middle > 0.0F && held.middle < 1.0F;
            return opens && held.back == back ? std::optional{Turn_at_point{.corner = corner, .side = 0U, .slope = -held.down.dot(courses[body].up)}} : std::nullopt;
        };
        return std::ranges::fold_left_first(
            shape(body).fan(point) | std::views::transform(down) | std::views::join, [](const Turn_at_point& best, const Turn_at_point& next) static { return next.slope > best.slope ? next : best; });
    }

    auto steepest_side(std::uint32_t body, std::uint32_t point) const -> std::optional<Turn_at_point> {
        const auto rise = [&](std::uint32_t corner, std::uint32_t side, float toward) {
            return Turn_at_point{.corner = corner, .side = side, .slope = toward * shape(body).side(corner / 3U, side).stableNormalized().dot(courses[body].up)};
        };
        return std::ranges::fold_left_first(shape(body).fan(point) | std::views::transform([&](std::uint32_t corner) {
            return std::array{rise(corner, corner % 3U, -1.0F), rise(corner, (corner % 3U + 2U) % 3U, 1.0F)};
        }) | std::views::join,
            [](const Turn_at_point& best, const Turn_at_point& next) static { return next.slope > best.slope ? next : best; })
            .and_then([](const Turn_at_point& found) static { return found.slope > level_slope ? std::optional{found} : std::nullopt; });
    }

    auto divide(const Progress& progress) -> std::expected<void, mesh_status> {
        const auto whole = static_cast<double>(std::max(courses.back().first_facet, 1U));
        const float overhang = -std::sin(rain.cling) - level_slope;
        facets.resize(courses.back().first_facet);
        std::vector<std::uint32_t> counts(facets.size() + 1UZ);
        std::vector<std::uint32_t> lengths;
        const auto each_face = [&](double part, const std::invocable<std::uint32_t, std::uint32_t> auto& visit) {
            return data::outcomes::each(wet_bodies, [&](std::uint32_t body) {
                const auto count = shape(body).triangles.size();
                return each(count, sites_per_task, progress.part(part * static_cast<double>(count) / whole), [&](std::size_t face) { std::invoke(visit, body, static_cast<std::uint32_t>(face)); });
            });
        };
        const auto build = [&](std::uint32_t body, std::uint32_t face) {
            const auto slot = courses[body].first_facet + face;
            const auto& held = facets[slot] = make_facet(body, face, overhang);
            counts[slot] = held.area > 0.0F ? held.columns * std::max(held.level_rows, 1U) : 0U;
        };
        const auto cut = [&](std::uint32_t body, std::uint32_t face) {
            const auto& held = facet(body, face);
            const auto first = first_of(body, face);
            std::ranges::for_each(std::views::indices(counts[courses[body].first_facet + face]), [&](std::uint32_t index) {
                strips[first + index] = {.body = body, .face = face, .index = index};
                lengths[first + index] = held.level() ? 1U : counted(held.strip_area(index) * static_cast<float>(held.columns) / held.width, step());
            });
        };
        const auto channel = [&](std::uint32_t body) {
            auto& channels = courses[body].channels;
            const auto& edges = shape(body).edges();
            const auto faces = shape(body).triangles.size();
            std::vector<std::uint8_t> valleys(3UZ * faces);
            const auto dig = [&](std::uint32_t edge) {
                channels[edge] = static_cast<std::uint32_t>(strips.size());
                strips.push_back({.body = body, .face = edge, .index = absent});
                lengths.push_back(counted(shape(body).along(edge).norm(), step()));
            };
            const auto next = [&](std::uint32_t edge) {
                const auto point = channel_ends(body, edge)[1];
                const auto along = steepest_face(body, point, facet(body, edges.edges[edge].faces[0]).back) ? std::nullopt : steepest_side(body, point);
                const auto onto = along.transform([&](const Turn_at_point& held) { return edges.sides[held.corner / 3U][held.side]; }).and_then([&](std::uint32_t other) {
                    return other != edge && channels[other] == absent ? std::optional{other} : std::nullopt;
                });
                std::ranges::for_each(onto, [&](std::uint32_t) { dig(edge); });
                return onto;
            };
            const auto find_valleys = [&](std::size_t index) {
                const auto face = static_cast<std::uint32_t>(index);
                const auto& held = facet(body, face);
                const auto refuses = [&](const Entry& entry) {
                    const auto& other = facet(body, entry.triangle);
                    return !other.level() && other.back == held.back && !other.takes(entry.side);
                };
                std::ranges::for_each(std::views::indices(held.area > 0.0F && !held.level() ? 3U : 0U), [&](std::uint32_t side) {
                    const bool runs = held.gives(side) && std::abs(shape(body).side(face, side).stableNormalized().dot(courses[body].up)) > level_slope;
                    valleys[3UZ * index + side] = runs && onward(body, 3U * face + side, 0.5F).transform(refuses).value_or(false) ? 1U : 0U;
                });
            };
            const auto part = progress.part(0.4 * static_cast<double>(faces) / whole);
            channels.assign(edges.edges.size(), absent);
            return exits_of(body, part.part(0.2))
                .transform([&](Exits found) { courses[body].exits = std::move(found); })
                .and_then([&] { return each(faces, sites_per_task, part.part(0.8), find_valleys); })
                .transform([&] {
                    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(valleys.size()))
                                              | std::views::filter([&](std::uint32_t corner) { return valleys[corner] != 0U && channels[edges.sides[corner / 3U][corner % 3U]] == absent; }),
                        [&](std::uint32_t corner) { dig(data::outcomes::iterate(edges.sides[corner / 3U][corner % 3U], next)); });
                });
        };
        return each_face(0.2, build)
            .and_then([&] { return require(std::ranges::fold_left(counts, 0UZ, std::plus{}) < absent, mesh_status_out_of_memory); })
            .and_then([&] {
                first_strip.assign(counts.size(), 0U);
                std::exclusive_scan(counts.begin(), counts.end(), first_strip.begin(), 0U);
                strips.resize(first_strip.back());
                lengths.resize(strips.size());
                return each_face(0.4, cut);
            })
            .and_then([&] { return data::outcomes::each(wet_bodies, channel); })
            .and_then([&] { return require(std::ranges::fold_left(lengths, strips.size(), std::plus{}) < absent, mesh_status_out_of_memory); })
            .transform([&] {
                first_slot.assign(strips.size() + 1UZ, 0U);
                std::transform_inclusive_scan(lengths.begin(), lengths.end(), std::ranges::next(first_slot.begin()), std::plus{}, [](std::uint32_t held) static { return held + 1U; });
            });
    }

    // --- [ROUTES]

    auto entering(std::uint32_t body, std::uint32_t triangle, const Eigen::Vector3f& weights, bool lands) const -> std::optional<Transfer> {
        const auto stands = [&] {
            const auto& held = facet(body, triangle);
            const auto at = held.at(weights);
            const auto column = bucket(at.x(), held.columns);
            const auto row = bucket(at.y(), held.level() ? held.level_rows : rows(first_of(body, triangle) + column));
            return Transfer{.strip = first_of(body, triangle) + (held.level() ? column * held.level_rows + row : column), .slot = held.level() ? 1U : row + 1U, .share = 1.0F, .lands = lands};
        };
        return scene->bodies[body].shelters || shape(body).edges().areas[triangle] <= 0.0F ? std::nullopt : std::optional{stands()};
    }

    auto dropped(std::uint32_t body, std::uint32_t triangle, const Eigen::Vector3f& weights, bool back) const -> std::optional<Transfer> {
        const Surface_point point{.body = scene->bodies[body], .triangle = triangle, .weights = weights};
        const Eigen::Vector3f place = point.place();
        const Eigen::Vector3f face = (back ? -1.0F : 1.0F) * point.face();
        const auto carries = [&](const Hit& hit) -> std::optional<Hit> {
            const bool own = hit.site.body == body && hit.site.triangle == triangle;
            return own || scene->bodies[hit.site.body].shelters || facet(hit.site.body, hit.site.triangle).back ? std::nullopt : std::optional{hit};
        };
        const auto onto = [&](const Hit& hit, bool lands) { return entering(hit.site.body, hit.site.triangle, weights_of(hit.site), lands); };
        const auto bridged = scene->nearest(place - capillary_length * up, absent, absent, 0.5F * capillary_length).and_then(carries);
        const auto below = [&] { return scene->cast(lifted(place, face - up), -up, std::numeric_limits<float>::infinity()).and_then([&](const Hit& hit) { return onto(hit, true); }); };
        return bridged ? onto(*bridged, false) : below();
    }

    auto from_point(std::uint32_t body, std::uint32_t point, bool back) const -> std::optional<Transfer> {
        const auto& held = shape(body);
        const auto fan = held.fan(point);
        const auto into = [&](std::uint32_t corner) { return entering(body, corner / 3U, Eigen::Vector3f::Unit(corner % 3U), false); };
        const auto along = [&](const Turn_at_point& side) -> std::optional<Transfer> {
            const auto strip = courses[body].channels[held.edges().sides[side.corner / 3U][side.side]];
            return strip != absent ? std::optional{Transfer{.strip = strip, .slot = 0U, .share = 1.0F, .lands = false}} : std::nullopt;
        };
        const auto resting = [&] {
            const auto solid = [&](std::uint32_t corner) { return held.edges().areas[corner / 3U] > 0.0F; };
            const auto level = std::ranges::find_if(fan, [&](std::uint32_t corner) { return solid(corner) && facet(body, corner / 3U).level(); });
            const bool hangs =
                std::ranges::any_of(fan, [&](std::uint32_t corner) { return (solid(corner) && facet(body, corner / 3U).back != back) || !held.edges().beyond(corner / 3U, corner % 3U); });
            return level != fan.end() ? into(*level) : hangs ? dropped(body, fan.front() / 3U, Eigen::Vector3f::Unit(fan.front() % 3U), back) : std::nullopt;
        };
        const auto fallback = [&] {
            const auto side = steepest_side(body, point);
            return side ? along(*side) : resting();
        };
        const auto face = steepest_face(body, point, back);
        return face ? into(face->corner) : fallback();
    }

    auto emit_crossed(const Passing& at, std::vector<Transfer>& out) const -> void {
        const auto& held = shape(at.body);
        const auto side = at.corner % 3U;
        const float middle = 0.5F * (at.from + at.to);
        const auto push = [&](const std::optional<Transfer>& found) { out.append_range(found.transform([&](const Transfer& next) { return next * at.share; })); };
        const auto spread = [&](const Entry& entry, float half) {
            const auto& next = facet(at.body, entry.triangle);
            const auto count = static_cast<float>(next.columns);
            const float center = entry.weights[(entry.side + 1U) % 3U];
            const auto column = [&](float share) { return count * std::clamp(std::lerp(next.share(entry.side), next.share((entry.side + 1U) % 3U), std::clamp(share, 0.0F, 1.0F)), 0.0F, 1.0F); };
            const auto [low, high] = std::minmax({column(center - half), column(center + half)});
            const auto first = std::min(static_cast<std::uint32_t>(low), next.columns - 1U);
            const auto last = std::min(static_cast<std::uint32_t>(high), next.columns - 1U);
            const float whole = high - low;
            out.append_range(std::views::iota(first, last + 1U) | std::views::transform([&](std::uint32_t index) {
                const float overlap = std::min(high, static_cast<float>(index + 1U)) - std::max(low, static_cast<float>(index));
                return Transfer{.strip = first_of(at.body, entry.triangle) + index, .slot = 0U, .share = at.share * (first == last ? 1.0F : std::max(0.0F, overlap) / whole), .lands = false};
            }));
        };
        const auto released = [&] {
            constexpr auto most_drips = 16.0F;
            const auto count = static_cast<std::uint32_t>(std::clamp(std::ceil((at.to - at.from) * held.side(at.corner / 3U, side).norm() / step()), 1.0F, most_drips));
            const float share = at.share / static_cast<float>(count);
            std::ranges::for_each(std::views::indices(count), [&](std::uint32_t index) {
                out.append_range(dropped(at.body, at.corner / 3U, on_side(side, std::lerp(at.from, at.to, (static_cast<float>(index) + 0.5F) / static_cast<float>(count))), at.back)
                        .transform([&](const Transfer& next) { return next * share; }));
            });
        };
        const auto along = [&](std::uint32_t edge) {
            const auto strip = courses[at.body].channels[edge];
            out.append_range(strip != absent
                                 ? std::optional{Transfer{.strip = strip, .slot = channel_slot(at.body, edge, held.corners(at.corner / 3U) * on_side(side, middle)), .share = at.share, .lands = false}}
                                 : std::nullopt);
        };
        const auto over = [&](const Entry& entry) {
            const auto& next = facet(at.body, entry.triangle);
            const float half = 0.5F * (at.to - at.from) * held.side(at.corner / 3U, side).norm() / std::max(held.side(entry.triangle, entry.side).norm(), std::numeric_limits<float>::min());
            next.back != at.back     ? released()
            : next.level()           ? push(entering(at.body, entry.triangle, entry.weights, false))
            : next.takes(entry.side) ? spread(entry, half)
                                     : along(held.edges().sides[at.corner / 3U][side]);
        };
        const auto entry = onward(at.body, at.corner, middle);
        entry ? over(*entry) : released();
    }

    auto emit_leaving(std::uint32_t strip, std::vector<Transfer>& out) const -> void {
        const auto& own = strips[strip];
        const auto off_face = [&] {
            const auto& held = facet(own.body, own.face);
            const auto on_level = [&] {
                const auto& [lines, corners, regions] = courses[own.body].exits;
                const auto region = regions[own.face];
                Nearest found;
                lines->near(cell(held, own, 0U, Eigen::Vector2f::Constant(0.5F)), std::numeric_limits<float>::infinity(), [&](const Nearest& next, float radius) {
                    auto candidate = next;
                    candidate.distance = lines->segments[next.segment].line == region ? next.distance : std::numeric_limits<float>::infinity();
                    found = std::ranges::min(found, candidate, {}, &Nearest::distance);
                    return std::min(radius, candidate.distance);
                });
                const auto exit = [&] {
                    const auto& segment = lines->segments[found.segment];
                    const float half = 0.5F * step() / std::max((vector_of(segment.end.place) - vector_of(segment.start.place)).norm(), step());
                    return Passing{.body = own.body, .corner = corners[found.segment], .from = std::max(0.0F, found.share - half), .to = std::min(1.0F, found.share + half), .back = held.back};
                };
                return std::isfinite(found.distance) ? std::optional{exit()} : std::nullopt;
            };
            const auto on_slope = [&] {
                const auto count = static_cast<float>(held.columns);
                const float low = static_cast<float>(own.index) / count;
                const float high = static_cast<float>(own.index + 1U) / count;
                const auto through = [&](std::uint32_t side) -> std::optional<Passing> {
                    const float start = held.share(side);
                    const float end = held.share((side + 1U) % 3U);
                    const float from = std::max(low, std::min(start, end));
                    const float to = std::min(high, std::max(start, end));
                    const auto passed = [&] {
                        const auto place = [&](float x) { return (x - start) / (end - start); };
                        const auto [first, last] = std::minmax({place(from), place(to)});
                        return Passing{.body = own.body, .corner = 3U * own.face + side, .from = first, .to = last, .share = (to - from) * count, .back = held.back};
                    };
                    return held.gives(side) && to > from ? std::optional{passed()} : std::nullopt;
                };
                std::ranges::for_each(std::views::indices(3U) | std::views::transform(through) | std::views::join, [&](const Passing& at) { emit_crossed(at, out); });
            };
            const auto horizontal = [&] { std::ranges::for_each(on_level(), [&](const Passing& at) { emit_crossed(at, out); }); };
            held.level() ? horizontal() : on_slope();
        };
        own.channel() ? out.append_range(from_point(own.body, channel_ends(own.body, own.face)[1], facet(own.body, shape(own.body).edges().edges[own.face].faces[0]).back)) : off_face();
    }

    auto route(const Progress& progress) -> std::expected<void, mesh_status> {
        constexpr std::size_t strips_per_part = 1024UZ;
        std::vector<std::vector<Transfer>> found((strips.size() + strips_per_part - 1UZ) / strips_per_part);
        first_transfer.assign(strips.size() + 1UZ, 0U);
        const auto lead = [&](std::size_t part) {
            auto& bucket = found[part];
            std::ranges::for_each(std::views::iota(part * strips_per_part, std::min((part + 1UZ) * strips_per_part, strips.size())), [&](std::size_t strip) {
                const auto start = bucket.size();
                emit_leaving(static_cast<std::uint32_t>(strip), bucket);
                first_transfer[strip + 1UZ] = static_cast<std::uint32_t>(bucket.size() - start);
            });
        };
        return each(found.size(), 1UZ, progress, lead).transform([&] {
            std::partial_sum(first_transfer.begin(), first_transfer.end(), first_transfer.begin());
            transfers.reserve(first_transfer.back());
            std::ranges::for_each(found, [&](const std::vector<Transfer>& bucket) { transfers.append_range(bucket); });
        });
    }

    // --- [ARRIVAL]

    auto open(const Eigen::Vector3f& wet) const -> float {
        return std::ranges::fold_left(ways, 0.0F, [&](float sum, const Eigen::Vector3f& way) { return sum + std::max(0.0F, wet.dot(way)); }) / sky_scale;
    }

    auto expose(std::optional<const Drainage&> before, const Progress& progress) -> std::expected<void, mesh_status> {
        struct Probe_sum {
            std::uint32_t hits{};
            float weight{};
        };

        constexpr std::uint32_t probes = 4U;
        constexpr auto widest = 1.57F;
        const float gust_tan = std::tan(std::min(rain.gusts, widest));
        const auto changed = before ? moved(*before->scene, *scene) : std::vector<Eigen::AlignedBox3f>{};
        const auto match_bodies = [&](const Drainage& then) {
            return scene->bodies | std::views::transform([&](const Placed& now) {
                const auto found = std::ranges::find_if(then.scene->bodies, [&](const Placed& held) { return !held.shelters && held.stands_as(now); });
                return found != then.scene->bodies.end() ? static_cast<std::uint32_t>(std::ranges::distance(then.scene->bodies.begin(), found)) : absent;
            }) | std::ranges::to<std::vector>();
        };
        const auto matches = before ? match_bodies(*before) : std::vector<std::uint32_t>{};
        const auto shaded = [&](const Eigen::Vector3f& place) {
            return std::ranges::any_of(changed, [&](const Eigen::AlignedBox3f& box) {
                const Eigen::Vector3f away = box.center() - place;
                const float radius = 0.5F * box.sizes().norm() + step();
                const float along = -fall.dot(away);
                return along > -radius && (away + along * fall).norm() < radius + gust_tan * (along + radius);
            });
        };
        sky.assign(first_slot.back(), 0.0F);
        return each(laid(), sites_per_task, progress, [&](std::size_t index) {
            const auto strip = static_cast<std::uint32_t>(index);
            const auto& own = strips[strip];
            const auto& body = scene->bodies[own.body];
            const auto& held = facet(own.body, own.face);
            const Eigen::Vector3f wet = body.turn * held.wet;
            std::array<std::uint32_t, rain_ways> striking{};
            std::uint32_t struck_count{};
            float struck_weight{};
            std::ranges::for_each(std::views::indices(rain_ways) | std::views::filter([&](std::uint32_t way) { return wet.dot(ways[way]) > 0.0F; }), [&](std::uint32_t way) {
                striking[struck_count++] = way;
                struck_weight += wet.dot(ways[way]);
            });
            const float whole = struck_weight / sky_scale;
            const auto head = std::span{striking}.first(std::min(struck_count, probes));
            const auto tail = std::span{striking}.subspan(head.size(), struck_count - head.size());
            std::ranges::for_each(std::views::indices(rows(strip)), [&](std::uint32_t row) {
                const auto clear = [&](std::uint32_t way) {
                    return !scene->blocked(lifted(body.outside(cell(held, own, row, spread_point(rain_ways + way))), wet), ways[way], std::numeric_limits<float>::infinity());
                };
                const auto searched = [&] {
                    const auto probe = std::ranges::fold_left(
                        head, Probe_sum{}, [&](const Probe_sum& sum, std::uint32_t way) { return clear(way) ? Probe_sum{.hits = sum.hits + 1U, .weight = sum.weight + wet.dot(ways[way])} : sum; });
                    const auto rest = [&] {
                        const float total = std::ranges::fold_left(tail, probe.weight, [&](float sum, std::uint32_t way) { return clear(way) ? sum + wet.dot(ways[way]) : sum; });
                        return whole * total / struck_weight;
                    };
                    return probe.hits == 0U ? 0.0F : probe.hits == head.size() ? whole : rest();
                };
                const auto known = [&](const Drainage& then) -> std::optional<float> {
                    const bool same = matches[own.body] != absent && !shaded(body.outside(cell(held, own, row, Eigen::Vector2f::Constant(0.5F))));
                    return same ? std::optional{then.sky[then.first_slot[then.first_of(matches[own.body], own.face) + own.index] + 1U + row]} : std::nullopt;
                };
                const auto arrived = before.and_then(known);
                sky[first_slot[strip] + 1U + row] = arrived ? *arrived : searched();
            });
        });
    }

    // --- [FLOWING]

    auto accumulate(const Progress& progress) -> std::expected<void, mesh_status> {
        struct Returned {
            std::uint32_t from{};
            Transfer transfer{};
        };

        constexpr std::size_t strips_per_task = 64UZ;
        constexpr auto most_rounds = 6;
        const double keep = rain.rebound > 0.0F ? 1.0 - static_cast<double>(rain.splash) : 1.0;
        const auto part_of = [&](std::size_t count) { return static_cast<double>(count) / static_cast<double>(std::max(strips.size(), 1UZ)); };
        std::vector<float> heights(strips.size());
        std::vector<std::uint32_t> waiting(strips.size());
        std::vector<std::uint32_t> order;
        std::vector<std::size_t> waves{0UZ};
        std::vector<std::int64_t> amounts(first_slot.back());
        std::vector<std::int64_t> landed(first_slot.back());
        std::vector<double> passed(strips.size());
        const auto falls = [&](std::uint32_t from, const Transfer& next) { return heights[next.strip] < heights[from] || (heights[next.strip] <= heights[from] && next.strip < from); };
        const auto level_of = [&](std::size_t strip) {
            const auto& own = strips[strip];
            const auto& body = scene->bodies[own.body];
            const auto low = [&] {
                const auto& held = facet(own.body, own.face);
                return held.level() ? up.dot(body.outside(held.start)) - capillary_length : up.dot(body.outside(held.place(held.center(own.index), 1.0F)));
            };
            heights[strip] = own.channel() ? up.dot(body.outside(shape(own.body).points[channel_ends(own.body, own.face)[1]])) : low();
        };
        const auto wait = [&](std::size_t index) {
            const auto strip = static_cast<std::uint32_t>(index);
            std::ranges::for_each(out_of(strip) | std::views::filter([&](const Transfer& next) { return falls(strip, next); }),
                [&](const Transfer& next) { std::atomic_ref{waiting[next.strip]}.fetch_add(1U, std::memory_order_relaxed); });
        };
        const auto next_wave = [&](std::size_t last) {
            const auto first = waves.back();
            oneapi::tbb::enumerable_thread_specific<std::vector<std::uint32_t>> ready;
            waves.push_back(last);
            return each(last - first, strips_per_task, progress.part(0.1 * part_of(last - first)), [&](std::size_t place) {
                const auto strip = order[first + place];
                const auto freed = [&](const Transfer& next) { return falls(strip, next) && std::atomic_ref{waiting[next.strip]}.fetch_sub(1U, std::memory_order_acq_rel) == 1U; };
                std::ranges::for_each(out_of(strip), [&](const Transfer& next) { ready.local().append_range(std::views::single(next.strip) | std::views::take(freed(next) ? 1 : 0)); });
            }).transform([&] {
                order.append_range(ready | std::views::join);
                return order.size() > last ? std::optional{order.size()} : std::nullopt;
            });
        };
        const auto pour = [&](const Transfer& next, double amount) {
            const auto slot = first_slot[next.strip] + next.slot;
            const double share = amount * static_cast<double>(next.share) * fixed_unit;
            std::atomic_ref{amounts[slot]}.fetch_add(std::llround(next.lands ? share * keep : share), std::memory_order_relaxed);
            std::atomic_ref{landed[slot]}.fetch_add(next.lands ? std::llround(share) : 0LL, std::memory_order_relaxed);
        };
        const auto run = [&](std::uint32_t strip) {
            struct Bed {
                float length{};
                double width{};
                double area{};
            };

            const auto& own = strips[strip];
            const auto on_face = [&] {
                const auto& held = facet(own.body, own.face);
                return Bed{
                    .length = held.level() ? step() : held.span(held.center(own.index)).y(),
                    .width = static_cast<double>(held.level() ? step() : held.width / static_cast<float>(held.columns)),
                    .area = static_cast<double>(cell_area(held, strip))
                };
            };
            const auto [length, width, area] = own.channel() ? Bed{.length = shape(own.body).along(own.face).norm(), .width = 1.0, .area = 0.0} : on_face();
            const auto amount = [&](std::uint32_t slot) { return static_cast<double>(amounts[first_slot[strip] + slot]) / fixed_unit; };
            const double half = std::exp(-0.5 * static_cast<double>(rain.absorption * length) / static_cast<double>(rows(strip)));
            passed[strip] = amount(0U);
            std::ranges::for_each(std::views::indices(rows(strip)), [&](std::uint32_t row) {
                const auto slot = first_slot[strip] + row + 1U;
                const double gained = amount(row + 1U) + static_cast<double>(sky[slot]) * keep * area;
                runoff[slot] = static_cast<float>((passed[strip] + 0.5 * gained) * half / width);
                passed[strip] = (passed[strip] + gained) * half * half;
            });
            std::ranges::for_each(out_of(strip) | std::views::filter([&](const Transfer& next) { return falls(strip, next); }), [&](const Transfer& next) { pour(next, passed[strip]); });
        };
        const auto flow = [&](std::size_t) {
            const auto returns = std::views::indices(static_cast<std::uint32_t>(strips.size())) | std::views::transform([&](std::uint32_t strip) {
                return out_of(strip)
                       | std::views::filter([&falls, strip](const Transfer& next) { return !falls(strip, next); })
                       | std::views::transform([strip](const Transfer& next) { return Returned{.from = strip, .transfer = next}; });
            }) | std::views::join | std::ranges::to<std::vector>();
            const auto rounds = returns.empty() ? 1 : most_rounds;
            const auto pass = [&](int) {
                std::ranges::fill(amounts, 0);
                std::ranges::fill(landed, 0);
                std::ranges::for_each(returns, [&](const Returned& held) { pour(held.transfer, passed[held.from]); });
                return data::outcomes::each(std::views::indices(waves.size() - 1UZ), [&](std::size_t wave) {
                    const auto count = waves[wave + 1UZ] - waves[wave];
                    return each(count, strips_per_task, progress.part(0.7 * part_of(count) / rounds), [&](std::size_t place) { run(order[waves[wave] + place]); });
                });
            };
            return data::outcomes::each(std::views::indices(rounds), pass);
        };
        const auto land = [&](std::size_t strip) {
            const auto& held = facet(strips[strip].body, strips[strip].face);
            const double area = static_cast<double>(std::max(cell_area(held, static_cast<std::uint32_t>(strip)), rain.spacing * rain.spacing)) * fixed_unit;
            std::ranges::for_each(
                std::views::iota(first_slot[strip], first_slot[strip + 1U]), [&](std::uint32_t slot) { arriving[slot] += static_cast<float>(static_cast<double>(landed[slot]) / area); });
        };
        runoff.assign(first_slot.back(), 0.0F);
        arriving = sky;
        return each(strips.size(), items_per_task, progress.part(0.1), level_of)
            .and_then([&] { return each(strips.size(), items_per_task, progress.part(0.05), wait); })
            .and_then([&] {
                order = std::views::indices(static_cast<std::uint32_t>(strips.size())) | std::views::filter([&](std::uint32_t strip) { return waiting[strip] == 0U; }) | std::ranges::to<std::vector>();
                return data::outcomes::iterate(order.size(), next_wave);
            })
            .and_then(flow)
            .and_then([&] { return each(laid(), items_per_task, progress.part(0.05), land); });
    }

    // --- [SPLASH]

    static auto voxel(const Eigen::Vector3f& place, float size) -> std::uint64_t {
        const auto lane = [&](float held) { return (static_cast<std::uint64_t>(static_cast<std::int64_t>(std::floor(held / size))) + lane_bias) & lane_mask; };
        return lane(place.x()) << (2U * lane_bits) | lane(place.y()) << lane_bits | lane(place.z());
    }

    static auto voxel_center(std::uint64_t key, float size) -> Eigen::Vector3f {
        const auto lane = [&](std::uint32_t shift) { return (static_cast<float>(key >> shift & lane_mask) - static_cast<float>(lane_bias) + 0.5F) * size; };
        return {lane(2U * lane_bits), lane(lane_bits), lane(0U)};
    }

    auto scatter(const Progress& progress) -> std::expected<void, mesh_status> {
        constexpr auto rising = 0.3F;
        const float size = voxel_size();
        oneapi::tbb::enumerable_thread_specific<std::vector<Source>> found;
        const auto collect = [&](std::size_t index) {
            const auto strip = static_cast<std::uint32_t>(index);
            const auto& own = strips[strip];
            const auto& body = scene->bodies[own.body];
            const auto& held = facet(own.body, own.face);
            const float area = cell_area(held, strip);
            found.local().append_range(std::views::indices((body.turn * held.wet).dot(up) > rising ? rows(strip) : 0U) | std::views::transform([&](std::uint32_t row) {
                const auto key = voxel(body.outside(cell(held, own, row, Eigen::Vector2f::Constant(0.5F))), size);
                return Source{.key = key, .volume = rain.splash * arriving[first_slot[strip] + row + 1U] * area, .area = area};
            }));
        };
        const auto wide = [&](const Source& source) { return voxel(voxel_center(source.key, size), splash_reach()); };
        return each(rain.splash > 0.0F && rain.rebound > 0.0F ? laid() : 0UZ, sites_per_task, progress, collect).transform([&] {
            auto cells = found | std::views::join | std::ranges::to<std::vector>();
            sort_range(cells);
            sources = cells | std::views::chunk_by([](const Source& first, const Source& second) static { return first.key == second.key; }) | std::views::transform([](const auto& same) static {
                return std::ranges::fold_left(same, Source{.key = same.front().key, .volume = 0.0F, .area = 0.0F}, [](const Source& sum, const Source& next) static {
                    return Source{.key = sum.key, .volume = sum.volume + next.volume, .area = sum.area + next.area};
                });
            }) | std::ranges::to<std::vector>();
            near_sources = sources | std::views::filter([](const Source& source) static { return source.volume > 0.0F; }) | std::views::transform(wide) | std::ranges::to<std::vector>();
            deduplicate(near_sources);
        });
    }

    auto splashed(const Surface_point& point) const -> float {
        constexpr std::uint32_t arcs = 96U;
        constexpr std::uint32_t arc_steps = 8U;
        constexpr auto least_height = 0.05F;
        const float size = voxel_size();
        const Eigen::Vector3f place = point.place();
        const auto around = [](std::uint32_t index) static -> Eigen::Vector3f {
            return Eigen::Vector3<std::uint32_t>{index % 3U, index / 3U % 3U, index / 9U}.cast<float>() - Eigen::Vector3f::Ones();
        };
        const bool near = !near_sources.empty() && std::ranges::any_of(std::views::indices(27U), [&](std::uint32_t index) {
            return std::ranges::binary_search(near_sources, voxel(place + splash_reach() * around(index), splash_reach()));
        });
        const auto thrown = [&](const Eigen::Vector3f& at) {
            const Eigen::Vector3f low = at - Eigen::Vector3f::Constant(0.5F * size);
            const Eigen::Vector3f share = (low / size).array().unaryExpr([](float lane) static { return lane - std::floor(lane); }).matrix();
            const auto part = [&](const Eigen::Vector2f& sum, std::uint32_t corner) -> Eigen::Vector2f {
                const Eigen::Vector3f corner_step = Eigen::Vector3<std::uint32_t>{corner & 1U, corner >> 1U & 1U, corner >> 2U}.cast<float>();
                const float weight = (Eigen::Vector3f::Ones() - (corner_step - share).cwiseAbs()).prod();
                const auto key = voxel(low + size * corner_step, size);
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
                const float height_gained = rain.rebound * (static_cast<float>(index) + 0.5F) / static_cast<float>(arcs);
                const Eigen::Vector3f speed =
                    std::sqrt(2.0F * height_gained) * (turn * direction_about(Eigen::Vector3f::UnitZ(), std::sqrt(1.0F - share.x()), 2.0F * std::numbers::pi_v<float> * share.y()));
                const float rise = speed.dot(up);
                const float time = rise + std::sqrt(rise * rise + 2.0F * std::max(0.0F, rain.rebound - height_gained));
                const auto along = [&](std::uint32_t moment) -> Eigen::Vector3f {
                    const float at = time * static_cast<float>(moment) / static_cast<float>(arc_steps);
                    return origin + at * speed - (0.5F * at * at) * up;
                };
                const auto strike = [&](std::uint32_t moment) {
                    const Eigen::Vector3f side = along(moment + 1U) - along(moment);
                    return scene->cast(along(moment), side.stableNormalized(), side.norm()).transform([&](const Hit& hit) {
                        const Surface_point source{.body = scene->bodies[hit.site.body], .triangle = hit.site.triangle, .weights = weights_of(hit.site)};
                        const Eigen::Vector3f from = source.place();
                        const float launched = height_gained + (place - from).dot(up);
                        const bool leaves = source.face().dot(side) < 0.0F && launched > 0.0F && launched <= rain.rebound;
                        return leaves ? thrown(from) * height_gained / std::max(launched, least_height * rain.rebound) : 0.0F;
                    });
                };
                auto struck = std::views::indices(arc_steps) | std::views::transform(strike) | std::views::join;
                const auto first = struck.begin();
                return first == struck.end() ? 0.0F : *first;
            };
            return std::ranges::fold_left(std::views::indices(arcs) | std::views::transform(arc), 0.0F, std::plus{}) / static_cast<float>(arcs);
        };
        return near ? caught() : 0.0F;
    }

    // --- [READING]

    auto grid(std::uint32_t body, std::uint32_t triangle, const Facet& held, const Eigen::Vector3f& weights) const -> Flow {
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

    auto at(std::uint32_t body, std::uint32_t triangle, const Eigen::Vector3f& weights) const -> Flow {
        constexpr auto bend = 0.8F;
        const auto& held = shape(body);
        const auto& edges = held.edges();
        const auto& own = facet(body, triangle);
        const auto smooth = [&](std::uint32_t corner) {
            struct Mean {
                Flow sum;
                float area{};
            };

            const auto mean = std::ranges::fold_left(held.fan(held.triangles[triangle][corner]), Mean{}, [&](const Mean& sum, std::uint32_t other) {
                const auto& beside = facet(body, other / 3U);
                const float area = beside.back == own.back && edges.normals[other / 3U].dot(edges.normals[triangle]) > bend ? std::min(edges.areas[other / 3U], rain.spacing * step()) : 0.0F;
                return area > 0.0F ? Mean{.sum = sum.sum + grid(body, other / 3U, beside, Eigen::Vector3f::Unit(other % 3U)) * area, .area = sum.area + area} : sum;
            });
            return mean.sum * (1.0F / std::max(mean.area, std::numeric_limits<float>::min()));
        };
        const auto beside_channel = [&](std::uint32_t side) {
            const auto edge = edges.sides[triangle][side];
            const auto strip = courses[body].channels[edge];
            const auto carried = [&] {
                const float from_side = 2.0F * own.area / held.side(triangle, side).norm();
                const float near = std::max(0.0F, 1.0F - weights[(side + 2U) % 3U] * from_side / rain.spacing) / rain.spacing;
                const auto flow = [&] {
                    const auto [high, low] = channel_ends(body, edge);
                    const Eigen::Vector3f course = held.points[low] - held.points[high];
                    return Flow{.run = (near * runoff[first_slot[strip] + channel_slot(body, edge, held.corners(triangle) * weights)]) * course.normalized(), .arriving = 0.0F};
                };
                return near > 0.0F ? flow() : Flow{};
            };
            return strip != absent ? carried() : Flow{};
        };
        const auto read = [&] {
            const bool single = own.columns == 1U && (own.level() ? own.level_rows : rows(first_of(body, triangle))) == 1U;
            const auto spread_flow = single ? smooth(0U) * weights.x() + smooth(1U) * weights.y() + smooth(2U) * weights.z() : grid(body, triangle, own, weights);
            return spread_flow + beside_channel(0U) + beside_channel(1U) + beside_channel(2U);
        };
        return own.area > 0.0F && !own.back ? read() : Flow{};
    }

    auto differs(const Drainage& other, std::uint32_t body, std::uint32_t previous, std::uint32_t triangle) const -> bool {
        constexpr auto slight = 1.0e-3F;
        const auto apart = [](float one, float two) static { return std::abs(one - two) > slight * std::max({1.0F, std::abs(one), std::abs(two)}); };
        const auto first = first_of(body, triangle);
        const auto last = first_strip[courses[body].first_facet + triangle + 1U];
        const auto offset = other.first_slot[other.first_of(previous, triangle)];
        const auto own = std::ranges::any_of(std::views::iota(first_slot[first], first_slot[last]), [&](std::uint32_t slot) {
            const auto same = offset + (slot - first_slot[first]);
            return apart(runoff[slot], other.runoff[same]) || apart(arriving[slot], other.arriving[same]);
        });
        return own || std::ranges::any_of(shape(body).edges().sides[triangle], [&](std::uint32_t edge) {
            const auto strip = courses[body].channels[edge];
            const auto then = other.courses[previous].channels[edge];
            return strip != absent && then != absent && std::ranges::any_of(std::views::indices(rows(strip) + 1U), [&](std::uint32_t slot) {
                return apart(runoff[first_slot[strip] + slot], other.runoff[other.first_slot[then] + slot]);
            });
        });
    }
};

}

}

struct mesh_drainage : geometry::meshes::Drainage {};

namespace geometry::meshes {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto drained(const std::shared_ptr<const Scene>& scene, const mesh_rain& rain, std::optional<const mesh_drainage&> before, const Progress& progress)
    -> std::expected<std::unique_ptr<mesh_drainage>, mesh_status> {
    auto made = std::make_unique<mesh_drainage>();
    const auto connect = [&](const Placed& body) {
        const auto part = progress.part(0.2 / static_cast<double>(scene->bodies.size()));
        const Shape& shape = *body.shape;
        const auto fan = [&](const Progress& held) {
            const auto beside = [&](std::uint32_t corner, const auto& visit) { std::invoke(visit, shape.triangles[corner / 3U][corner % 3U]); };
            return binned(shape.points.size(), std::views::indices(static_cast<std::uint32_t>(3UZ * shape.triangles.size())), held, beside);
        };
        return require(body.shelters, [&] { return shape.connect(part.part(0.8)).and_then([&] { return shape.fans.make(part.part(0.2), fan); }); });
    };
    const auto open = [&] {
        constexpr auto grazing = 0.1F;
        constexpr auto least_spacing = 2.0e-3;
        constexpr auto most_cells = 0x1p22;
        const auto suited = [&] {
            const auto wetted = [](double sum, const Placed& body) static {
                return sum + std::ranges::fold_left(body.shape->edges().areas, 0.0, [](double held, float next) static { return held + static_cast<double>(next); });
            };
            const double area = std::ranges::fold_left(scene->bodies | std::views::filter([](const Placed& body) static { return !body.shelters; }), 0.0, wetted);
            return static_cast<float>(std::max(least_spacing, std::exp2(0.125 * std::ceil(4.0 * std::log2(area / (4.0 * most_cells))))));
        };
        const Eigen::Vector3f stated = vector_of(rain.fall);
        made->scene = scene;
        made->rain = rain;
        made->rain.spacing = rain.spacing > 0.0F ? rain.spacing : suited();
        made->up = vector_of(rain.up).stableNormalized();
        made->fall = stated.isZero(0.0F) ? Eigen::Vector3f{-made->up} : Eigen::Vector3f{stated.stableNormalized()};
        made->sky_scale = static_cast<float>(rain_ways) * std::max(grazing, -made->fall.dot(made->up));
        made->ways = std::views::indices(rain_ways) | std::views::transform([&](std::uint32_t index) -> Eigen::Vector3f {
            const Eigen::Vector2f share = spread_point(index);
            return -direction_about(made->fall, std::cos(rain.gusts * std::sqrt(share.x())), 2.0F * std::numbers::pi_v<float> * share.y());
        }) | std::ranges::to<std::vector>();
        std::uint32_t facets{};
        made->courses.reserve(scene->bodies.size() + 1UZ);
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(scene->bodies.size())), [&](std::uint32_t index) {
            const auto& body = scene->bodies[index];
            made->courses.push_back({.channels = {}, .exits = {}, .up = body.turn.transpose() * made->up, .first_facet = facets});
            made->wet_bodies.append_range(body.shelters ? std::nullopt : std::optional{index});
            facets += body.shelters ? 0U : static_cast<std::uint32_t>(body.shape->triangles.size());
        });
        made->courses.push_back({.channels = {}, .exits = {}, .up = made->up, .first_facet = facets});
    };
    const auto expose = [&] {
        const auto alike = [&](const mesh_drainage& held [[clang::lifetimebound]]) { return held.same_settings(*made) ? std::optional<const Drainage&>{held} : std::nullopt; };
        return made->expose(before.and_then(alike), progress.part(0.4));
    };
    return data::outcomes::each(scene->bodies, connect)
        .transform(open)
        .and_then([&] { return made->divide(progress.part(0.15)); })
        .and_then(expose)
        .and_then([&] { return made->route(progress.part(0.1)); })
        .and_then([&] { return made->accumulate(progress.part(0.1)); })
        .and_then([&] { return made->scatter(progress.part(0.05)); })
        .transform([&] { return std::move(made); });
}

auto changed(const mesh_atlas& atlas, const Drainage& before, const Drainage& after, std::uint32_t before_body, std::uint32_t after_body, const Progress& progress)
    -> std::expected<std::vector<mesh_window>, mesh_status> {
    const auto& now = after.scene->bodies[after_body];
    const auto& then = before.scene->bodies[before_body];
    const bool alike = before.same_settings(after) && now.stands_as(then) && now.shelters == then.shelters;
    const float size = after.voxel_size();
    const auto diff_sources = [&] {
        std::vector<Source> diff;
        std::ranges::set_symmetric_difference(before.sources, after.sources, std::back_inserter(diff));
        return diff;
    };
    const auto thrown = alike ? diff_sources() : std::vector<Source>{};
    const auto beside = [&](const Cell_reach& cell) {
        const Eigen::Vector3f center = now.outside(cell.bounds.center());
        const float radius = 0.5F * cell.bounds.sizes().norm() + after.splash_reach() + size;
        return std::ranges::any_of(thrown, [&](const Source& source) { return (Drainage::voxel_center(source.key, size) - center).norm() < radius; });
    };
    const auto wetter = [&](std::uint32_t triangle) { return after.differs(before, after_body, before_body, triangle); };
    return changed_windows(
        atlas, [&](std::span<const std::uint32_t> triangles, const Cell_reach& cell) { return !alike || (!now.shelters && std::ranges::any_of(triangles, wetter)) || beside(cell); }, progress);
}

auto valid(const mesh_rain& rain) -> bool {
    const auto angle = [](float value) static { return value >= 0.0F && value <= 0.5F * std::numbers::pi_v<float>; };
    const auto up = vector_of(rain.up);
    return up.allFinite() && !up.isZero(0.0F) && vector_of(rain.fall).allFinite() && angle(rain.gusts) && angle(rain.cling) && std::isfinite(rain.spacing) && rain.spacing >= 0.0F
           && rain.absorption >= 0.0F && rain.absorption <= 1.0e6F && rain.splash >= 0.0F && rain.splash <= 1.0F && rain.rebound >= 0.0F && rain.rebound <= 10.0F;
}

}

extern "C" mesh_status mesh_drainage_create(const mesh_scene* scene,
    const mesh_rain* rain,
    const mesh_drainage* _Nullable before,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_drainage* _Nullable* _Nonnull drainage) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        return require(valid(*rain), mesh_status_invalid).and_then([&] { return drained(scene->held, *rain, borrowed(before), progress); }).transform([&](std::unique_ptr<mesh_drainage> made) {
            *drainage = made.release();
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
        const auto measure = [&](const Places& held) {
            const auto flows = lanes<2>(runoff, held.count);
            const auto depths = borrowed(arriving, held.count);
            const auto bare = borrowed(unsheltered, held.count);
            const auto thrown = borrowed(splash, held.count);
            const bool flowing = !flows.empty() || !depths.empty();
            const auto read = [&](std::size_t index, const Place& at) {
                const auto running = [&](const Surface_point& point) {
                    const auto flow = point.body.get().shelters ? Flow{} : drainage->at(at.site.body, point.triangle, point.weights);
                    return Flow{.run = point.axes(mesh_space_raster) * (point.body.get().turn * flow.run), .arriving = flow.arriving};
                };
                const auto flow = flowing ? at.point.transform(running).value_or(Flow{.arriving = 1.0F}) : Flow{};
                put(flows, index, {flow.run.x(), flow.run.y()});
                put(depths, index, flow.arriving);
                put(bare, index, [&] { return at.point.transform([&](const Surface_point& point) { return drainage->open(point.face()); }).value_or(1.0F); });
            };
            const auto splashes = [&] {
                const auto zero = [&] {
                    std::ranges::fill(thrown, 0.0F);
                    progress.part(0.7).advance(1.0);
                    return require(!progress.stopped(), mesh_status_cancelled);
                };
                const auto trace = [&] {
                    return measured(
                        held,
                        Accuracy{.error = error, .width = places->detail},
                        progress.part(0.7),
                        [&](const Surface_point& at) { return drainage->splashed(at); },
                        [&](std::size_t place, std::optional<float> found) { put(thrown, place, found.value_or(0.0F)); });
                };
                return drainage->near_sources.empty() ? zero() : trace();
            };
            return require(!flowing && bare.empty(), [&] { return each_place(held, progress.part(0.3), read); }).and_then([&] { return require(thrown.empty(), splashes); });
        };
        return require(splash == nullptr || (error > 0.0F && std::isfinite(error)), mesh_status_invalid).and_then([&] { return places_of(*places, true, *drainage->scene); }).and_then(measure);
    });
}

extern "C" mesh_status mesh_drainage_changes_find(const mesh_atlas* atlas,
    const mesh_drainage* before,
    const mesh_drainage* after,
    uint32_t before_body,
    uint32_t after_body,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_window* _Nullable windows,
    size_t capacity,
    size_t* count) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        return require(lies_on(*atlas, *before->scene, before_body) && lies_on(*atlas, *after->scene, after_body), mesh_status_invalid)
            .and_then([&] { return changed(*atlas, *before, *after, before_body, after_body, progress); })
            .transform([&](const std::vector<mesh_window>& found) { list<mesh_window>(found, borrowed(windows, capacity), *count); });
    });
}

extern "C" void mesh_drainage_destroy(mesh_drainage* _Nullable drainage) noexcept { const std::unique_ptr<mesh_drainage> owned{drainage}; }

}
