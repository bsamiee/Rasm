#include "atlas.h"

#include <oneapi/tbb/parallel_sort.h>

#include <Eigen/Core>
#include <Eigen/Geometry>
#include <Eigen/LU>
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <vector>

#include "atlas.hpp"
#include "graphics/shading/primitives.h"
#include "scene.hpp"
#include "topology.hpp"
#include "walks.hpp"

namespace geometry::meshes {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Beside {
    float distance;
    std::uint32_t border;
    float share;
};

struct Spacing {
    float pitch;
    float texels;
};

struct Texel_weights {
    Eigen::Vector3f center;
    Eigen::Vector3f margin;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHARTS]

auto charted(const Shape& shape) -> std::shared_ptr<const Charts> {
    constexpr auto smooth = 0.2F;
    const auto& edges = shape.edges();
    const auto count = static_cast<std::uint32_t>(shape.triangles.size());
    auto made =
        std::make_shared<Charts>(Charts{.numbers = std::vector<std::uint32_t>(count), .regions = std::vector<std::uint32_t>(count), .joined = std::vector(count, std::array{false, false, false})});
    const auto place = [&](std::uint32_t triangle, std::uint32_t corner) -> Eigen::Vector2f { return shape.coordinates[3UZ * triangle + corner % 3U]; };
    const auto meets = [&](std::uint32_t triangle, std::uint32_t side) {
        const auto same_places = [&](std::uint32_t corner) {
            const auto other = corner / 3U;
            const auto first = corner % 3U;
            const bool along = shape.triangles[triangle][side] == shape.triangles[other][first];
            return (place(triangle, side) - place(other, along ? first : first + 1U)).isZero(0.0F) && (place(triangle, side + 1U) - place(other, along ? first + 1U : first)).isZero(0.0F);
        };
        return edges.beyond(triangle, side).transform(same_places).value_or(false);
    };
    each(count, sites_per_task, [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        made->joined[index] = {meets(triangle, 0U), meets(triangle, 1U), meets(triangle, 2U)};
    });
    Disjoint_sets charts{count};
    Disjoint_sets regions{count};
    std::ranges::for_each(std::views::indices(3U * count) | std::views::filter([&](std::uint32_t corner) { return made->joined[corner / 3U][corner % 3U]; }), [&](std::uint32_t corner) {
        const auto triangle = corner / 3U;
        const auto other = edges.across[triangle][corner % 3U] / 3U;
        const bool level = std::abs(edges.edges[edges.sides[triangle][corner % 3U]].turn) <= smooth;
        charts.join(triangle, other);
        regions.join(triangle, level ? other : triangle);
    });
    std::uint32_t named{};
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t triangle) {
        const auto root = charts.root(triangle);
        named += root == triangle ? 1U : 0U;
        made->numbers[triangle] = root == triangle ? named : made->numbers[root];
        made->regions[triangle] = regions.root(triangle) + 1U;
    });
    return made;
}

// --- [OVERLAPS]

auto touches(const Eigen::Matrix<float, 2, 3>& corners, const Eigen::Vector2f& low, const Eigen::Vector2f& high) -> bool {
    const Eigen::Vector2f middle = 0.5F * (low + high);
    const Eigen::Vector2f half = 0.5F * (high - low);
    const auto apart = [&](int side) {
        const Eigen::Vector2f step = corners.col((side + 1) % 3) - corners.col(side);
        const Eigen::Vector2f across{-step.y(), step.x()};
        const Eigen::RowVector3f heights = across.transpose() * (corners.colwise() - middle);
        const float reach = half.dot(across.cwiseAbs());
        return reach > 0.0F && (heights.minCoeff() >= reach || heights.maxCoeff() <= -reach);
    };
    return !(apart(0) || apart(1) || apart(2));
}

auto tiles_of(const Shape& shape, std::uint32_t slot) -> std::vector<packed_float2> {
    constexpr auto farthest = 0x1p20F;
    std::set<std::array<float, 2>> tiles;
    const auto shown = [&](std::uint32_t triangle) { return slot == absent || shape.slot(triangle) == slot; };
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(shape.triangles.size())) | std::views::filter(shown), [&](std::uint32_t triangle) {
        Eigen::Matrix<float, 2, 3> corners;
        corners << shape.coordinates[3UZ * triangle], shape.coordinates[3UZ * triangle + 1UZ], shape.coordinates[3UZ * triangle + 2UZ];
        const Eigen::Vector2f low = corners.rowwise().minCoeff();
        const Eigen::Vector2f high = corners.rowwise().maxCoeff();
        const bool laid = corners.allFinite() && corners.cwiseAbs().maxCoeff() < farthest && (low.array() < high.array()).all();
        const auto span = [&](int axis) { return laid ? std::views::iota(std::lround(std::floor(low[axis])), std::lround(std::ceil(high[axis]))) : std::views::indices(0L); };
        std::ranges::for_each(span(1), [&](long v) {
            const auto covers = [&](long u) {
                const Eigen::Vector2f corner{static_cast<float>(u), static_cast<float>(v)};
                return touches(corners, corner, corner + Eigen::Vector2f::Ones());
            };
            std::ranges::for_each(span(0) | std::views::filter(covers), [&](long u) { tiles.insert({static_cast<float>(v), static_cast<float>(u)}); });
        });
    });
    return tiles | std::views::transform([](const std::array<float, 2>& tile) static { return packed_float2{.x = tile[1], .y = tile[0]}; }) | std::ranges::to<std::vector>();
}

// --- [BINS]

auto typical(std::vector<Spacing> spacings) -> float {
    struct Middle {
        float pitch;
        double below;
    };

    oneapi::tbb::parallel_sort(spacings, [](const Spacing& a, const Spacing& b) static { return a.pitch < b.pitch; });
    const auto whole = std::ranges::fold_left(spacings, 0.0, [](double held, const Spacing& next) static { return held + static_cast<double>(next.texels); });
    return std::ranges::fold_left(spacings, Middle{}, [&](const Middle& held, const Spacing& next) {
        return Middle{.pitch = held.below < 0.5 * whole ? next.pitch : held.pitch, .below = held.below + static_cast<double>(next.texels)};
    }).pitch;
}

template <std::invocable<std::uint32_t> Corners, std::predicate<const Eigen::Matrix<float, 2, 3>&, const mesh_window&> Meets>
auto binned(const mesh_atlas& atlas, std::span<const std::uint32_t> items, const Corners& corners_of, const Meets& meets) -> Bins {
    const auto each_cell = [&](std::uint32_t item, const std::invocable<std::size_t> auto& visit) {
        const Eigen::Matrix<float, 2, 3> corners = std::invoke(corners_of, item);
        const Eigen::Vector2f low = corners.rowwise().minCoeff();
        const Eigen::Vector2f high = corners.rowwise().maxCoeff();
        const auto place = [](float edge, std::uint32_t count) static {
            return static_cast<std::uint32_t>(std::clamp(std::floor(edge / static_cast<float>(cell_side)), 0.0F, static_cast<float>(count - 1U)));
        };
        std::ranges::for_each(std::views::iota(place(low.y(), atlas.rows()), place(high.y(), atlas.rows()) + 1U), [&](std::uint32_t row) {
            const auto cells = std::views::iota(place(low.x(), atlas.columns()), place(high.x(), atlas.columns()) + 1U)
                               | std::views::transform([&](std::uint32_t column) { return std::size_t{row} * atlas.columns() + column; });
            std::ranges::for_each(
                cells, [&](std::size_t cell) { std::ranges::for_each(std::views::single(cell) | std::views::take(std::invoke(meets, corners, atlas.cell(cell)) ? 1 : 0), std::ref(visit)); });
        });
    };
    Bins bins{.starts = std::vector<std::size_t>(std::size_t{atlas.columns()} * atlas.rows() + 1UZ), .items = {}};
    std::ranges::for_each(items, [&](std::uint32_t item) { each_cell(item, [&](std::size_t cell) { ++bins.starts[cell + 1UZ]; }); });
    std::partial_sum(bins.starts.begin(), bins.starts.end(), bins.starts.begin());
    bins.items.resize(bins.starts.back());
    std::vector<std::size_t> filled(bins.starts.begin(), std::ranges::prev(bins.starts.end()));
    std::ranges::for_each(items, [&](std::uint32_t item) { each_cell(item, [&](std::size_t cell) { bins.items[filled[cell]++] = item; }); });
    return bins;
}

auto laid(const std::shared_ptr<const Shape>& shape, const mesh_raster& raster) -> std::unique_ptr<mesh_atlas> {
    auto atlas = std::make_unique<mesh_atlas>();
    atlas->shape = shape;
    atlas->charts = shape->charts.get([&] { return charted(*shape); });
    atlas->raster = raster;
    std::vector<Spacing> spacings(shape->triangles.size());
    each(spacings.size(), sites_per_task, [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        const auto corners = atlas->texels(triangle);
        const Eigen::Vector2f low = corners.rowwise().minCoeff();
        const Eigen::Vector2f high = corners.rowwise().maxCoeff();
        const bool seen =
            atlas->shows(triangle) && corners.allFinite() && low.x() < static_cast<float>(raster.width) && high.x() > 0.0F && low.y() < static_cast<float>(raster.height) && high.y() > 0.0F;
        const float texels = 0.5F * std::abs((Eigen::Matrix2f{} << corners.col(1) - corners.col(0), corners.col(2) - corners.col(0)).finished().determinant());
        const float area = 0.5F * shape->face(triangle).norm();
        spacings[index] = seen && texels > 0.0F && std::isfinite(area) ? Spacing{.pitch = std::sqrt(area / texels), .texels = texels} : Spacing{};
    });
    const auto seen = std::views::indices(static_cast<std::uint32_t>(spacings.size()))
                      | std::views::filter([&](std::uint32_t triangle) { return spacings[triangle].texels > 0.0F; })
                      | std::ranges::to<std::vector>();
    const auto ends = [&](std::uint32_t triangle) {
        const auto open = [&](std::uint32_t side) { return !atlas->charts->joined[triangle][side] || !atlas->shows(shape->edges().across[triangle][side] / 3U); };
        return std::views::indices(3U) | std::views::filter(open) | std::views::transform([triangle](std::uint32_t side) { return 3U * triangle + side; }) | std::ranges::to<std::vector>();
    };
    const auto borders = seen | std::views::transform(ends) | std::views::join | std::ranges::to<std::vector>();
    atlas->pitch = typical(seen | std::views::transform([&](std::uint32_t triangle) { return spacings[triangle]; }) | std::ranges::to<std::vector>());
    atlas->drawn = binned(
        *atlas,
        seen,
        [&](std::uint32_t triangle) { return atlas->texels(triangle); },
        [](const Eigen::Matrix<float, 2, 3>& corners, const mesh_window& cell) static {
            const Eigen::Vector2f low{static_cast<float>(cell.x), static_cast<float>(cell.y)};
            return touches(corners, low, low + Eigen::Vector2f{static_cast<float>(cell.width), static_cast<float>(cell.height)});
        });
    atlas->borders = binned(
        *atlas,
        borders,
        [&](std::uint32_t border) -> Eigen::Matrix<float, 2, 3> {
            const auto corners = atlas->texels(border / 3U);
            Eigen::Matrix<float, 2, 3> held;
            held << corners.col(border % 3U), corners.col((border % 3U + 1U) % 3U), corners.col(border % 3U);
            return held;
        },
        [](const Eigen::Matrix<float, 2, 3>&, const mesh_window&) static { return true; });
    return atlas;
}

// --- [TEXELS]

auto covered(const Eigen::Matrix<float, 2, 3>& corners) -> float {
    const auto swept = [](float x) static { return x <= 0.0F ? 0.0F : x < 1.0F ? 0.5F * x * x : x - 0.5F; };
    const auto beside = [&](int side) {
        const Eigen::Vector2f from = corners.col(side);
        const Eigen::Vector2f step = corners.col((side + 1) % 3) - from;
        const float start = std::clamp(from.y(), 0.0F, 1.0F);
        const float end = std::clamp(from.y() + step.y(), 0.0F, 1.0F);
        const auto across = [&](float y) { return from.x() + (y - from.y()) * step.x() / step.y(); };
        const auto crossed = [&] {
            const float a = across(start);
            const float b = across(end);
            return (end - start) * (std::abs(b - a) > 1.0e-4F ? (swept(b) - swept(a)) / (b - a) : std::clamp(0.5F * (a + b), 0.0F, 1.0F));
        };
        return std::abs(end - start) > 0.0F ? crossed() : 0.0F;
    };
    return std::abs(beside(0) + beside(1) + beside(2));
}

auto inner_weights(const Eigen::Matrix<float, 2, 3>& corners, const Eigen::Vector3f& weights) -> Eigen::Vector3f {
    const Eigen::Vector2f center = corners * weights;
    const auto along = [&](int from) -> Eigen::Vector3f {
        const int to = (from + 1) % 3;
        const Eigen::Vector2f side = corners.col(to) - corners.col(from);
        const float share = std::clamp(side.dot(center - corners.col(from)) / side.squaredNorm(), 0.0F, 1.0F);
        return (1.0F - share) * Eigen::Vector3f::Unit(from) + share * Eigen::Vector3f::Unit(to);
    };
    const std::array sides{along(0), along(1), along(2)};
    return weights.minCoeff() >= 0.0F ? weights : *std::ranges::min_element(sides, {}, [&](const Eigen::Vector3f& at) { return (corners * at - center).squaredNorm(); });
}

template <std::invocable<std::uint32_t, std::uint32_t, const Texel_weights&> Visit>
auto over_texels(const Eigen::Matrix<float, 2, 3>& corners, const mesh_window& window, const Visit& visit) -> void {
    const Eigen::Vector2f low = corners.rowwise().minCoeff();
    const Eigen::Vector2f high = corners.rowwise().maxCoeff();
    const auto clipped = [](float edge, std::uint32_t least, std::uint32_t most) static { return static_cast<std::uint32_t>(std::clamp(edge, static_cast<float>(least), static_cast<float>(most))); };
    const auto first_column = clipped(std::floor(low.x()), window.x, window.x + window.width);
    const auto first_row = clipped(std::floor(low.y()), window.y, window.y + window.height);
    const mesh_window near{
        .x = first_column,
        .y = first_row,
        .width = clipped(std::ceil(high.x()), window.x, window.x + window.width) - first_column,
        .height = clipped(std::ceil(high.y()), window.y, window.y + window.height) - first_row
    };
    const Eigen::Vector2f across = corners.col(1) - corners.col(0);
    const Eigen::Vector2f down = corners.col(2) - corners.col(0);
    const float doubled = across.x() * down.y() - across.y() * down.x();
    const Eigen::Vector2f second = Eigen::Vector2f{down.y(), -down.x()} / doubled;
    const Eigen::Vector2f third = Eigen::Vector2f{-across.y(), across.x()} / doubled;
    const Eigen::Vector3f margin = 0.5F * Eigen::Vector3f{(second + third).cwiseAbs().sum(), second.cwiseAbs().sum(), third.cwiseAbs().sum()};
    each_texel(near, [&](std::uint32_t column, std::uint32_t row) {
        const Eigen::Vector2f center = Eigen::Vector2f{static_cast<float>(column) + 0.5F, static_cast<float>(row) + 0.5F} - corners.col(0);
        std::invoke(visit, column, row, Texel_weights{.center = {1.0F - center.dot(second) - center.dot(third), center.dot(second), center.dot(third)}, .margin = margin});
    });
}

auto overlays(const mesh_atlas& atlas) -> std::vector<std::uint8_t> {
    std::vector<std::uint8_t> made(std::ranges::fold_left(atlas.charts->numbers, 0U, std::ranges::max) + std::size_t{1U});
    each(atlas.drawn.starts.size() - 1UZ, 1UZ, [&](std::size_t index) {
        const auto cell = atlas.cell(index);
        std::vector<std::uint32_t> shown(std::size_t{cell.width} * cell.height, 0U);
        std::ranges::for_each(atlas.drawn.of(index), [&](std::uint32_t triangle) {
            const auto chart = atlas.charts->numbers[triangle];
            over_texels(atlas.texels(triangle), cell, [&](std::uint32_t column, std::uint32_t row, const Texel_weights& weights) {
                auto& held = shown[std::size_t{row - cell.y} * cell.width + (column - cell.x)];
                const bool lies = weights.center.minCoeff() > 0.0F;
                const auto over = lies && held != 0U && held != chart ? chart : 0U;
                std::atomic_ref{made[over]}.store(1U, std::memory_order_relaxed);
                std::atomic_ref{made[over != 0U ? held : 0U]}.store(1U, std::memory_order_relaxed);
                held = lies && held == 0U ? chart : held;
            });
        });
    });
    return made;
}

// --- [CONTINUATION]

auto next_corner(std::uint32_t border) -> std::uint32_t { return (border % 3U + 1U) % 3U; }

auto displayed(const mesh_atlas& atlas, const Eigen::Vector2f& texel, std::uint32_t triangle) -> bool {
    const bool inside = texel.x() >= 0.0F && texel.x() < static_cast<float>(atlas.raster.width) && texel.y() >= 0.0F && texel.y() < static_cast<float>(atlas.raster.height);
    const auto chart = atlas.charts->numbers[triangle];
    const auto shown = [&] {
        const mesh_window one{.x = static_cast<std::uint32_t>(texel.x()), .y = static_cast<std::uint32_t>(texel.y()), .width = 1U, .height = 1U};
        std::array<mesh_site, 1> site{};
        atlas.draw(atlas.cells(one).front(), one, 0U, site);
        return site.front().body != absent && atlas.charts->numbers[site.front().triangle] == chart;
    };
    return !inside || atlas.overlaid.get([&] { return overlays(atlas); })[chart] == 0U || shown();
}

auto followed(const mesh_atlas& atlas, const Beside& beside, const Eigen::Vector2f& center, std::uint32_t body, std::size_t place) -> std::optional<Continued> {
    constexpr std::uint32_t most_crossings = 256U;
    const auto triangle = beside.border / 3U;
    const Eigen::Vector3f weights = (1.0F - beside.share) * Eigen::Vector3f::Unit(beside.border % 3U) + beside.share * Eigen::Vector3f::Unit(next_corner(beside.border));
    const auto metric = atlas.steps(triangle);
    const Eigen::Vector3f away = metric * (center - atlas.texels(triangle) * weights);
    const auto end = walked(*atlas.shape, {.triangle = triangle, .weights = weights, .heading = away.stableNormalized(), .axes = metric, .left = away.norm(), .crossings = most_crossings});
    const auto there = atlas.steps(end.triangle);
    const Eigen::Matrix2f turn = (there.transpose() * there).inverse() * there.transpose() * end.axes;
    const Eigen::Vector2f texel = atlas.texels(end.triangle) * end.weights;
    const bool found = end.left <= 0.0F && end.triangle != triangle && atlas.shows(end.triangle) && turn.allFinite() && texel.allFinite();
    const auto made = [&] {
        return Continued{
            .place = place,
            .site = {.body = body, .triangle = end.triangle, .weights = {.x = end.weights.y(), .y = end.weights.z()}, .coverage = -1.0F},
            .row = {
                .column = static_cast<std::uint32_t>(center.x()),
                .row = static_cast<std::uint32_t>(center.y()),
                .texel = {.x = texel.x(), .y = texel.y()},
                .right = {.x = turn(0, 0), .y = turn(1, 0)},
                .down = {.x = turn(0, 1), .y = turn(1, 1)}
            }
        };
    };
    return found ? std::optional{made()} : std::nullopt;
}

auto nearest_borders(const mesh_atlas& atlas, const mesh_window& window, std::uint32_t reach) -> std::vector<Beside> {
    const auto limit = static_cast<float>(reach);
    std::vector<Beside> nearest(std::size_t{window.width} * window.height, Beside{.distance = limit, .border = absent, .share = 0.0F});
    const auto low = [&](std::uint32_t edge) { return edge - std::min(edge, reach); };
    const mesh_window around{
        .x = low(window.x),
        .y = low(window.y),
        .width = std::min(window.x + window.width + reach, atlas.raster.width) - low(window.x),
        .height = std::min(window.y + window.height + reach, atlas.raster.height) - low(window.y)
    };
    const auto claim = [&](std::uint32_t border) {
        const auto corners = atlas.texels(border / 3U);
        const Eigen::Vector2f start = corners.col(border % 3U);
        const Eigen::Vector2f side = corners.col(next_corner(border)) - start;
        const float length = side.squaredNorm();
        const Eigen::Vector2f least = (start.cwiseMin(start + side).array() - limit).floor().matrix();
        const Eigen::Vector2f most = (start.cwiseMax(start + side).array() + limit).ceil().matrix();
        const auto clipped = [](float edge, std::uint32_t from, std::uint32_t count) static {
            return static_cast<std::uint32_t>(std::clamp(edge, static_cast<float>(from), static_cast<float>(from + count)));
        };
        const auto column = clipped(least.x(), window.x, window.width);
        const auto row = clipped(least.y(), window.y, window.height);
        const mesh_window touched{.x = column, .y = row, .width = clipped(most.x(), window.x, window.width) - column, .height = clipped(most.y(), window.y, window.height) - row};
        each_texel(touched, [&](std::uint32_t across, std::uint32_t down) {
            const Eigen::Vector2f center{static_cast<float>(across) + 0.5F, static_cast<float>(down) + 0.5F};
            const float share = length > 0.0F ? std::clamp(side.dot(center - start) / length, 0.0F, 1.0F) : 0.0F;
            const Beside found{.distance = (start + share * side - center).norm(), .border = border, .share = share};
            auto& held = nearest[std::size_t{down - window.y} * window.width + (across - window.x)];
            held = std::ranges::min(held, found, {}, &Beside::distance);
        });
    };
    std::ranges::for_each(atlas.cells(around), [&](std::size_t cell) { std::ranges::for_each(atlas.borders.of(cell), claim); });
    return nearest;
}

auto landing(const mesh_atlas& atlas, const mesh_continuation& continuation) -> std::optional<std::size_t> {
    const auto& texel = continuation.texel;
    const bool inside = texel.x >= 0.0F && texel.x < static_cast<float>(atlas.raster.width) && texel.y >= 0.0F && texel.y < static_cast<float>(atlas.raster.height);
    return inside ? std::optional{static_cast<std::size_t>(texel.y) * atlas.raster.width + static_cast<std::size_t>(texel.x)} : std::nullopt;
}

auto crossed(const mesh_atlas& atlas) -> std::vector<Crossing> {
    constexpr std::uint32_t nearest_ring = 2U;
    auto found = atlas.continued(atlas.whole(), nearest_ring)
                 | std::views::transform([&](const mesh_continuation& held) {
                       return landing(atlas, held).transform([&](std::size_t to) { return Crossing{.from = std::size_t{held.row} * atlas.raster.width + held.column, .to = to}; });
                   })
                 | std::views::join
                 | std::ranges::to<std::vector>();
    oneapi::tbb::parallel_sort(found);
    return found;
}

auto paired_with(const mesh_atlas& atlas, const mesh_continuation& continuation) -> std::uint32_t {
    const auto& ring = atlas.crossings.get([&] { return crossed(atlas); });
    const auto beside = [&](std::size_t texel, std::uint32_t bit) -> std::optional<std::size_t> {
        constexpr auto middle = 4U;
        const auto step = bit + (bit >= middle ? 1U : 0U);
        const auto column = texel % atlas.raster.width + step % 3U;
        const auto row = texel / atlas.raster.width + step / 3U;
        const bool inside = column >= 1UZ && column <= atlas.raster.width && row >= 1UZ && row <= atlas.raster.height;
        return inside ? std::optional{(row - 1UZ) * atlas.raster.width + (column - 1UZ)} : std::nullopt;
    };
    const auto leads_to = [&](std::size_t from, std::size_t to) { return std::ranges::binary_search(ring, Crossing{.from = from, .to = to}); };
    const auto here = std::size_t{continuation.row} * atlas.raster.width + continuation.column;
    const auto bits = [&](std::size_t there) {
        const auto returned = [&](std::uint32_t bit) {
            const auto back = [&](std::size_t neighbor) {
                return std::ranges::any_of(
                    std::views::indices(8U), [&](std::uint32_t side) { return beside(there, side).transform([&](std::size_t outside) { return leads_to(outside, neighbor); }).value_or(false); });
            };
            return beside(here, bit).transform(back).value_or(false);
        };
        return std::ranges::fold_left(std::views::indices(8U) | std::views::filter(returned), 0U, [](std::uint32_t mask, std::uint32_t bit) static { return mask | (1U << bit); });
    };
    return landing(atlas, continuation).transform(bits).value_or(0U);
}

// --- [REACH]

auto cell_reach(const mesh_atlas& atlas, std::size_t index) -> std::optional<Cell_reach> {
    const auto cell = atlas.cell(index);
    const auto held = atlas.drawn.of(index);
    const auto part = [&](std::uint32_t triangle) {
        const Eigen::Matrix3f places = atlas.shape->corners(triangle);
        const Eigen::AlignedBox3f own{places.rowwise().minCoeff(), places.rowwise().maxCoeff()};
        const auto corners = atlas.texels(triangle);
        const auto metric = atlas.steps(triangle);
        const Eigen::Vector2f origin{static_cast<float>(cell.x), static_cast<float>(cell.y)};
        const Eigen::Vector2f low = corners.rowwise().minCoeff().cwiseMax(origin);
        const Eigen::Vector2f high = corners.rowwise().maxCoeff().cwiseMin(origin + Eigen::Vector2f{static_cast<float>(cell.width), static_cast<float>(cell.height)});
        const auto place = [&](float x, float y) -> Eigen::Vector3f { return places.col(0) + metric * (Eigen::Vector2f{x, y} - corners.col(0)); };
        const auto shown = Eigen::AlignedBox3f{place(low.x(), low.y())}.extend(place(high.x(), low.y())).extend(place(low.x(), high.y())).extend(place(high.x(), high.y())).intersection(own);
        return shown.isEmpty() ? own : shown;
    };
    const auto& faces = atlas.shape->edges();
    const auto found = [&] {
        const Eigen::Vector3f sum = std::ranges::fold_left(held, Eigen::Vector3f{Eigen::Vector3f::Zero()}, [&](const Eigen::Vector3f& whole, std::uint32_t triangle) -> Eigen::Vector3f {
            return whole + faces.areas[triangle] * faces.normals[triangle];
        });
        const Eigen::Vector3f facing = sum.stableNormalized();
        return Cell_reach{
            .bounds = std::ranges::fold_left(
                held | std::views::transform(part), Eigen::AlignedBox3f{}, [](const Eigen::AlignedBox3f& whole, const Eigen::AlignedBox3f& next) static { return whole.merged(next); }),
            .facing = facing,
            .spread = std::acos(std::clamp(std::ranges::fold_left(held, 1.0F, [&](float least, std::uint32_t triangle) { return std::min(least, facing.dot(faces.normals[triangle])); }), -1.0F, 1.0F))
        };
    };
    return held.empty() ? std::nullopt : std::optional{found()};
}

}

auto shared_part(const mesh_window& first, const mesh_window& second) -> mesh_window {
    const auto column = std::max(first.x, second.x);
    const auto row = std::max(first.y, second.y);
    const auto right = std::max(column, std::min(first.x + first.width, second.x + second.width));
    const auto bottom = std::max(row, std::min(first.y + first.height, second.y + second.height));
    return {.x = column, .y = row, .width = right - column, .height = bottom - row};
}

}

auto mesh_atlas::shows(std::uint32_t triangle) const -> bool { return raster.slot == geometry::meshes::absent || shape->slot(triangle) == raster.slot; }

auto mesh_atlas::texels(std::uint32_t triangle) const -> Eigen::Matrix<float, 2, 3> {
    const auto place = [&](std::size_t corner) {
        const auto& held = shape->coordinates[3UZ * triangle + corner];
        return Eigen::Vector2f{(held.x() - raster.corner.x) * static_cast<float>(raster.width), (1.0F - (held.y() - raster.corner.y)) * static_cast<float>(raster.height)};
    };
    Eigen::Matrix<float, 2, 3> places;
    places << place(0UZ), place(1UZ), place(2UZ);
    return places;
}

auto mesh_atlas::steps(std::uint32_t triangle) const -> Eigen::Matrix<float, 3, 2> {
    const Eigen::Matrix3f places = shape->corners(triangle);
    const auto corners = texels(triangle);
    Eigen::Matrix<float, 3, 2> sides;
    sides << places.col(1) - places.col(0), places.col(2) - places.col(0);
    Eigen::Matrix2f spans;
    spans << corners.col(1) - corners.col(0), corners.col(2) - corners.col(0);
    Eigen::Matrix2f adjugate;
    adjugate << spans(1, 1), -spans(0, 1), -spans(1, 0), spans(0, 0);
    const float determinant = spans.determinant();
    return determinant != 0.0F ? Eigen::Matrix<float, 3, 2>{sides * adjugate / determinant} : Eigen::Matrix<float, 3, 2>::Zero();
}

auto mesh_atlas::cell(std::size_t index) const -> mesh_window {
    const auto column = static_cast<std::uint32_t>(index % columns()) * geometry::meshes::cell_side;
    const auto row = static_cast<std::uint32_t>(index / columns()) * geometry::meshes::cell_side;
    return {.x = column, .y = row, .width = std::min(geometry::meshes::cell_side, raster.width - column), .height = std::min(geometry::meshes::cell_side, raster.height - row)};
}

auto mesh_atlas::cells(const mesh_window& window) const -> std::vector<std::size_t> {
    const auto span = [](std::uint32_t first, std::uint32_t count) static {
        const auto from = first / geometry::meshes::cell_side;
        return std::views::iota(from, count == 0U ? from : (first + count - 1U) / geometry::meshes::cell_side + 1U);
    };
    return span(window.y, window.height)
           | std::views::transform(
               [&](std::uint32_t row) { return span(window.x, window.width) | std::views::transform([this, row](std::uint32_t column) { return std::size_t{row} * columns() + column; }); })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto mesh_atlas::draw(std::size_t index, const mesh_window& window, std::uint32_t body, std::span<mesh_site> sites) const -> void {
    const auto part = geometry::meshes::shared_part(cell(index), window);
    const auto place = [&](std::uint32_t column, std::uint32_t row) { return std::size_t{row - window.y} * window.width + (column - window.x); };
    std::vector<float> best(std::size_t{part.width} * part.height, 0.0F);
    geometry::meshes::each_texel(
        part, [&](std::uint32_t column, std::uint32_t row) { sites[place(column, row)] = {.body = geometry::meshes::absent, .triangle = 0U, .weights = {}, .coverage = 0.0F}; });
    std::ranges::for_each(drawn.of(index), [&](std::uint32_t triangle) {
        const auto corners = texels(triangle);
        geometry::meshes::over_texels(corners, part, [&](std::uint32_t column, std::uint32_t row, const geometry::meshes::Texel_weights& weights) {
            const bool whole = ((weights.center - weights.margin).array() >= 0.0F).all();
            const bool outside = ((weights.center + weights.margin).array() <= 0.0F).any();
            const float area = whole ? 1.0F : outside ? 0.0F : geometry::meshes::covered(corners.colwise() - Eigen::Vector2f{static_cast<float>(column), static_cast<float>(row)});
            const float claim = weights.center.minCoeff() >= 0.0F ? 2.0F : area;
            auto& held = best[std::size_t{row - part.y} * part.width + (column - part.x)];
            auto& site = sites[place(column, row)];
            const bool nearer = claim > held;
            const Eigen::Vector3f inner = nearer ? geometry::meshes::inner_weights(corners, weights.center) : weights.center;
            site = {
                .body = nearer ? body : site.body,
                .triangle = nearer ? triangle : site.triangle,
                .weights = nearer ? packed_float2{.x = inner.y(), .y = inner.z()} : site.weights,
                .coverage = std::min(1.0F, site.coverage + area)
            };
            held = std::max(held, claim);
        });
    });
}

auto mesh_atlas::beyond(const mesh_window& window, std::uint32_t reach, std::uint32_t body, std::span<mesh_site> sites) const -> std::vector<geometry::meshes::Continued> {
    constexpr auto on_center = 1.0e-2F;
    const auto nearest = geometry::meshes::nearest_borders(*this, window, reach);
    const auto past = [&](std::size_t place) {
        const Eigen::Vector2f center{static_cast<float>(window.x + place % window.width) + 0.5F, static_cast<float>(window.y + place / window.width) + 0.5F};
        const auto& site = sites[place];
        const bool own = site.body != geometry::meshes::absent && (texels(site.triangle) * geometry::meshes::weights_of(site) - center).norm() < on_center;
        return own || nearest[place].border == geometry::meshes::absent ? std::nullopt : geometry::meshes::followed(*this, nearest[place], center, body, place);
    };
    return std::views::indices(reach > 0U ? sites.size() : 0UZ) | std::views::transform(past) | std::views::join | std::ranges::to<std::vector>();
}

auto mesh_atlas::patch(std::size_t index) const -> geometry::meshes::Patch {
    const auto own = cell(index);
    const mesh_window window{.x = own.x, .y = own.y, .width = std::min(own.width + 1U, raster.width - own.x), .height = std::min(own.height + 1U, raster.height - own.y)};
    geometry::meshes::Patch made{.window = window, .width = own.width, .height = own.height, .sites = std::vector<mesh_site>(std::size_t{window.width} * window.height), .regions = {}};
    std::ranges::for_each(cells(window), [&](std::size_t part) { draw(part, window, 0U, made.sites); });
    std::ranges::for_each(beyond(window, raster.reach, 0U, made.sites), [&](const geometry::meshes::Continued& held) { made.sites[held.place] = held.site; });
    made.regions =
        made.sites | std::views::transform([&](const mesh_site& site) { return site.body == geometry::meshes::absent ? 0U : charts->regions[site.triangle]; }) | std::ranges::to<std::vector>();
    return made;
}

auto mesh_atlas::continued(const mesh_window& window, std::uint32_t reach) const -> std::vector<mesh_continuation> {
    const auto parts = cells(window);
    std::vector<std::vector<mesh_continuation>> found(parts.size());
    geometry::meshes::each(parts.size(), 1UZ, [&](std::size_t index) {
        const auto part = geometry::meshes::shared_part(cell(parts[index]), window);
        std::vector<mesh_site> sites(std::size_t{part.width} * part.height);
        draw(parts[index], part, 0U, sites);
        const auto shown = [&](const geometry::meshes::Continued& held) { return geometry::meshes::displayed(*this, {held.row.texel.x, held.row.texel.y}, held.site.triangle); };
        found[index] = beyond(part, reach, 0U, sites) | std::views::filter(shown) | std::views::transform([](const geometry::meshes::Continued& held) static {
            return held.row;
        }) | std::ranges::to<std::vector>();
    });
    return found | std::views::join | std::ranges::to<std::vector>();
}

auto mesh_atlas::reached() const -> const std::vector<std::optional<geometry::meshes::Cell_reach>>& {
    return reaches.get([this] {
        shape->edges();
        std::vector<std::optional<geometry::meshes::Cell_reach>> made(drawn.starts.size() - 1UZ);
        geometry::meshes::each(made.size(), 1UZ, [&](std::size_t index) { made[index] = geometry::meshes::cell_reach(*this, index); });
        return made;
    });
}

auto mesh_atlas::windows(const std::vector<std::size_t>& found) const -> std::vector<mesh_window> {
    const auto beside = [this](std::size_t first, std::size_t second) { return second == first + 1UZ && second % columns() != 0UZ; };
    return found | std::views::chunk_by(beside) | std::views::transform([this](const auto& run) {
        const auto first = cell(run.front());
        const auto last = cell(*std::ranges::prev(run.end()));
        return mesh_window{.x = first.x, .y = first.y, .width = last.x + last.width - first.x, .height = first.height};
    }) | std::ranges::to<std::vector>();
}

extern "C" mesh_status mesh_shape_tiles_read(const mesh_shape* shape, uint32_t slot, packed_float2* _Nullable corners, size_t capacity, size_t* count) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = geometry::meshes::elements(corners, capacity);
        return !rows                              ? mesh_status_invalid
               : shape->held->coordinates.empty() ? mesh_status_missing
                                                  : geometry::meshes::listed<packed_float2>(geometry::meshes::tiles_of(*shape->held, slot), *rows, *count);
    });
}

extern "C" mesh_status mesh_atlas_create(const mesh_shape* shape, const mesh_raster* raster, float* _Nullable pitch, mesh_atlas* _Nullable* _Nonnull atlas) noexcept {
    return geometry::meshes::boundary([&] {
        const bool stated = raster->width > 0U && raster->height > 0U;
        const auto made = [&] {
            auto held = geometry::meshes::laid(shape->held, *raster);
            geometry::meshes::put(geometry::meshes::wanted(pitch, 1UZ), 0UZ, [&] { return held->pitch; });
            *atlas = held.release();
            return mesh_status_done;
        };
        return !stated ? mesh_status_invalid : shape->held->coordinates.empty() ? mesh_status_missing : made();
    });
}

extern "C" mesh_status mesh_atlas_sites_read(const mesh_atlas* atlas, const mesh_window* window, uint32_t body, mesh_site* _Nullable sites, uint32_t* _Nullable charts) noexcept {
    return geometry::meshes::boundary([&] {
        const auto count = std::size_t{window->width} * window->height;
        const auto rows = geometry::meshes::elements(sites, count);
        const auto numbers = geometry::meshes::wanted(charts, count);
        const auto read = [&] {
            const auto cells = atlas->cells(*window);
            geometry::meshes::each(cells.size(), 1UZ, [&](std::size_t index) {
                const auto part = geometry::meshes::shared_part(atlas->cell(cells[index]), *window);
                const auto place = [&](std::size_t texel) { return std::size_t{part.y - window->y + texel / part.width} * window->width + part.x - window->x + texel % part.width; };
                std::vector<mesh_site> held(std::size_t{part.width} * part.height);
                atlas->draw(cells[index], part, body, held);
                std::ranges::for_each(std::views::indices(held.size()), [&](std::size_t texel) {
                    (*rows)[place(texel)] = held[texel];
                    geometry::meshes::put(numbers, place(texel), [&] { return held[texel].coverage > 0.0F ? atlas->charts->numbers[held[texel].triangle] : 0U; });
                });
                std::ranges::for_each(atlas->beyond(part, atlas->raster.reach, body, held), [&](const geometry::meshes::Continued& found) {
                    (*rows)[place(found.place)] = found.site;
                    (*rows)[place(found.place)].coverage = held[found.place].coverage > 0.0F ? held[found.place].coverage : found.site.coverage;
                });
            });
            return mesh_status_done;
        };
        return rows && atlas->contains(*window) ? read() : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_atlas_continue(
    const mesh_atlas* atlas, const mesh_window* window, mesh_continuation* _Nullable continuations, uint32_t* _Nullable mutual, size_t capacity, size_t* count) noexcept {
    return geometry::meshes::boundary([&] {
        const auto rows = geometry::meshes::elements(continuations, capacity);
        const auto follow = [&] {
            const auto found = atlas->continued(*window, atlas->raster.reach);
            const auto pairs = geometry::meshes::wanted(mutual, std::min(found.size(), capacity));
            geometry::meshes::each(pairs.size(), geometry::meshes::sites_per_task, [&](std::size_t index) { pairs[index] = geometry::meshes::paired_with(*atlas, found[index]); });
            return geometry::meshes::listed<mesh_continuation>(found, *rows, *count);
        };
        return rows && atlas->contains(*window) ? follow() : mesh_status_invalid;
    });
}

extern "C" void mesh_atlas_destroy(mesh_atlas* _Nullable atlas) noexcept { const std::unique_ptr<mesh_atlas> owned{atlas}; }
