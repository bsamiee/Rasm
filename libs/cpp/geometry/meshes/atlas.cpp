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
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <utility>
#include <vector>

#include "atlas.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/requirements.hpp"
#include "graphics/shading/primitives.h"
#include "scene.hpp"
#include "topology.hpp"

namespace geometry::meshes {

namespace {

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;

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

auto charted(const Shape& shape, const Progress& progress) -> std::expected<std::shared_ptr<const Charts>, mesh_status> {
    constexpr auto smooth = 0.2F;
    const auto& edges = shape.edges();
    const auto count = static_cast<std::uint32_t>(shape.triangles.size());
    auto made = std::make_shared<Charts>(
        Charts{.numbers = std::vector<std::uint32_t>(count), .regions = std::vector<std::uint32_t>(count), .joined = std::vector(count, std::array{false, false, false}), .mirrored = {}});
    std::vector<float> spans(count);
    Disjoint_sets charts{count};
    Disjoint_sets regions{count};
    const auto span = [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        const float held = shape.outward * shape.rates(triangle, shape.mapped(triangle)).determinant;
        spans[index] = std::isfinite(held) ? held : 0.0F;
    };
    const auto place = [&](std::uint32_t triangle, std::uint32_t corner) { return shape.coordinates[3UZ * triangle + corner % 3U]; };
    const auto meets = [&](std::uint32_t triangle, std::uint32_t side) {
        const auto same_places = [&](std::uint32_t corner) {
            const auto other = corner / 3U;
            const auto first = corner % 3U;
            const bool along = shape.triangles[triangle][side] == shape.triangles[other][first];
            const bool folded = std::min(spans[triangle], spans[other]) < 0.0F && std::max(spans[triangle], spans[other]) > 0.0F;
            return !folded && (place(triangle, side) - place(other, along ? first : first + 1U)).isZero(0.0F) && (place(triangle, side + 1U) - place(other, along ? first + 1U : first)).isZero(0.0F);
        };
        return edges.beyond(triangle, side).transform(same_places).value_or(false);
    };
    const auto meet = [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        made->joined[index] = {meets(triangle, 0U), meets(triangle, 1U), meets(triangle, 2U)};
    };
    const auto join = [&](std::size_t corner) {
        const auto triangle = static_cast<std::uint32_t>(corner / 3UZ);
        const auto side = corner % 3UZ;
        const auto other = made->joined[triangle][side] ? edges.across[triangle][side] / 3U : triangle;
        const bool level = std::abs(edges.edges[edges.sides[triangle][side]].turn) <= smooth;
        charts.join(triangle, other);
        regions.join(triangle, level ? other : triangle);
    };
    std::uint32_t named{};
    const auto name = [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        const auto root = charts.root(triangle);
        named += root == triangle ? 1U : 0U;
        made->numbers[triangle] = root == triangle ? named : made->numbers[root];
        made->regions[triangle] = regions.root(triangle) + 1U;
    };
    const auto mirror = [&] {
        std::vector<double> sums(named + std::size_t{1U});
        std::ranges::for_each(std::views::indices(std::size_t{count}), [&](std::size_t triangle) { sums[made->numbers[triangle]] += static_cast<double>(spans[triangle]); });
        made->mirrored = sums | std::views::transform([](double sum) static { return sum < 0.0 ? 1U << 31U : 0U; }) | std::ranges::to<std::vector>();
        return std::shared_ptr<const Charts>{made};
    };
    return each(count, sites_per_task, progress.part(0.1), span)
        .and_then([&] { return each(count, sites_per_task, progress.part(0.2), meet); })
        .and_then([&] { return each_in_turn(3UZ * count, progress.part(0.5), join); })
        .and_then([&] { return each_in_turn(count, progress.part(0.2), name); })
        .transform(mirror);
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

auto tiles_of(const Shape& shape, std::uint32_t slot) -> std::vector<std::array<float, 2>> {
    constexpr auto farthest = 0x1p20F;
    std::set<std::array<float, 2>> tiles;
    const auto shown = [&](std::uint32_t triangle) { return slot == absent || shape.slot(triangle) == slot; };
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(shape.triangles.size())) | std::views::filter(shown), [&](std::uint32_t triangle) {
        const auto corners = shape.mapped(triangle);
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
    return tiles | std::views::transform([](const std::array<float, 2>& tile) static { return std::array{tile[1], tile[0]}; }) | std::ranges::to<std::vector>();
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
auto celled(const Atlas& atlas, std::span<const std::uint32_t> items, const Progress& progress, const Corners& corners_of, const Meets& meets) -> std::expected<Bins, mesh_status> {
    const auto place = [](float edge, std::uint32_t count) static {
        return static_cast<std::uint32_t>(std::clamp(std::floor(edge / static_cast<float>(cell_side)), 0.0F, static_cast<float>(count - 1U)));
    };
    const auto each_cell = [&](std::uint32_t item, const auto& visit) {
        const Eigen::Matrix<float, 2, 3> corners = std::invoke(corners_of, item);
        const Eigen::Vector2f low = corners.rowwise().minCoeff();
        const Eigen::Vector2f high = corners.rowwise().maxCoeff();
        std::ranges::for_each(std::views::iota(place(low.y(), atlas.rows()), place(high.y(), atlas.rows()) + 1U), [&](std::uint32_t row) {
            const auto cells = std::views::iota(place(low.x(), atlas.columns()), place(high.x(), atlas.columns()) + 1U)
                               | std::views::transform([&](std::uint32_t column) { return std::size_t{row} * atlas.columns() + column; })
                               | std::views::filter([&](std::size_t cell) { return std::invoke(meets, corners, atlas.cell(cell)); });
            std::ranges::for_each(cells, std::ref(visit));
        });
    };
    return binned(std::size_t{atlas.columns()} * atlas.rows(), items.size(), progress, [&](std::size_t index) { return items[index]; }, each_cell);
}

auto laid(const std::shared_ptr<const Shape>& shape, const mesh_raster& raster, const Progress& progress) -> std::expected<std::unique_ptr<mesh_atlas>, mesh_status> {
    auto atlas = std::make_unique<mesh_atlas>();
    std::vector<Spacing> spacings(shape->triangles.size());
    const auto space = [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        const auto corners = atlas->texels(triangle);
        const Eigen::Vector2f low = corners.rowwise().minCoeff();
        const Eigen::Vector2f high = corners.rowwise().maxCoeff();
        const bool seen =
            atlas->shows(triangle) && corners.allFinite() && low.x() < static_cast<float>(raster.width) && high.x() > 0.0F && low.y() < static_cast<float>(raster.height) && high.y() > 0.0F;
        const float texels = 0.5F * std::abs((Eigen::Matrix2f{} << corners.col(1) - corners.col(0), corners.col(2) - corners.col(0)).finished().determinant());
        const float area = 0.5F * shape->face(triangle).norm();
        spacings[index] = seen && texels > 0.0F && std::isfinite(area) ? Spacing{.pitch = std::sqrt(area / texels), .texels = texels} : Spacing{};
    };
    const auto touches_cell = [](const Eigen::Matrix<float, 2, 3>& corners, const mesh_window& cell) static {
        const Eigen::Vector2f low{static_cast<float>(cell.x), static_cast<float>(cell.y)};
        return touches(corners, low, low + Eigen::Vector2f{static_cast<float>(cell.width), static_cast<float>(cell.height)});
    };
    const auto border_corners = [&](std::uint32_t border) -> Eigen::Matrix<float, 2, 3> {
        const auto corners = atlas->texels(border / 3U);
        Eigen::Matrix<float, 2, 3> held;
        held << corners.col(border % 3U), corners.col((border % 3U + 1U) % 3U), corners.col(border % 3U);
        return held;
    };
    const auto ends = [&](std::uint32_t triangle) {
        const auto open = [&](std::uint32_t side) { return !atlas->charts->joined[triangle][side] || !atlas->shows(shape->edges().across[triangle][side] / 3U); };
        return std::views::indices(3U) | std::views::filter(open) | std::views::transform([triangle](std::uint32_t side) { return 3U * triangle + side; }) | std::ranges::to<std::vector>();
    };
    const auto bin = [&] {
        const auto seen = std::views::indices(static_cast<std::uint32_t>(spacings.size()))
                          | std::views::filter([&](std::uint32_t triangle) { return spacings[triangle].texels > 0.0F; })
                          | std::ranges::to<std::vector>();
        const auto borders = seen | std::views::transform(ends) | std::views::join | std::ranges::to<std::vector>();
        atlas->pitch = typical(seen | std::views::transform([&](std::uint32_t triangle) { return spacings[triangle]; }) | std::ranges::to<std::vector>());
        return build_from(
            [&](Bins drawn, Bins limits) {
                atlas->drawn = std::move(drawn);
                atlas->borders = std::move(limits);
                return std::move(atlas);
            },
            binned(
                *atlas, seen, progress.part(0.2), [&](std::uint32_t triangle) { return atlas->texels(triangle); }, touches_cell),
            celled(*atlas, borders, progress.part(0.1), border_corners, [](const Eigen::Matrix<float, 2, 3>&, const mesh_window&) static { return true; }));
    };
    atlas->shape = shape;
    atlas->raster = raster;
    return shape->connect(progress.part(0.4))
        .and_then([&] { return shape->charts.make(progress.part(0.2), [&](const Progress& part) { return charted(*shape, part); }); })
        .and_then([&] {
            atlas->charts = *shape->charts;
            return each(spacings.size(), sites_per_task, progress.part(0.1), space);
        })
        .and_then(bin);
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

auto touched(const Eigen::Vector2f& low, const Eigen::Vector2f& high, const mesh_window& window) -> mesh_window {
    const Eigen::Vector2f least{static_cast<float>(window.x), static_cast<float>(window.y)};
    const Eigen::Vector2f most{static_cast<float>(window.x + window.width), static_cast<float>(window.y + window.height)};
    const Eigen::Vector2f first = low.array().floor().matrix().cwiseMax(least).cwiseMin(most);
    const Eigen::Vector2f spans = high.array().ceil().matrix().cwiseMax(least).cwiseMin(most) - first;
    return {.x = static_cast<std::uint32_t>(first.x()), .y = static_cast<std::uint32_t>(first.y()), .width = static_cast<std::uint32_t>(spans.x()), .height = static_cast<std::uint32_t>(spans.y())};
}

template <std::invocable<std::uint32_t, std::uint32_t, const Texel_weights&> Visit>
auto over_texels(const Eigen::Matrix<float, 2, 3>& corners, const mesh_window& window, const Visit& visit) -> void {
    const Eigen::Vector2f across = corners.col(1) - corners.col(0);
    const Eigen::Vector2f down = corners.col(2) - corners.col(0);
    const float doubled = across.x() * down.y() - across.y() * down.x();
    const Eigen::Vector2f second = Eigen::Vector2f{down.y(), -down.x()} / doubled;
    const Eigen::Vector2f third = Eigen::Vector2f{-across.y(), across.x()} / doubled;
    const Eigen::Vector3f margin = 0.5F * Eigen::Vector3f{(second + third).cwiseAbs().sum(), second.cwiseAbs().sum(), third.cwiseAbs().sum()};
    each_texel(touched(corners.rowwise().minCoeff(), corners.rowwise().maxCoeff(), window), [&](std::uint32_t column, std::uint32_t row) {
        const Eigen::Vector2f center = Eigen::Vector2f{static_cast<float>(column) + 0.5F, static_cast<float>(row) + 0.5F} - corners.col(0);
        std::invoke(visit, column, row, Texel_weights{.center = {1.0F - center.dot(second) - center.dot(third), center.dot(second), center.dot(third)}, .margin = margin});
    });
}

auto overlays(const Atlas& atlas, const Progress& progress) -> std::expected<std::vector<std::uint8_t>, mesh_status> {
    std::vector<std::uint8_t> made(std::ranges::fold_left(atlas.charts->numbers, 0U, std::ranges::max) + std::size_t{1U});
    const auto lay = [&](std::size_t index) {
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
    };
    return each(atlas.drawn.starts.size() - 1UZ, 1UZ, progress, lay).transform([&] { return std::move(made); });
}

// --- [CONTINUATION]

auto displayed(const Atlas& atlas, const Eigen::Vector2f& texel, std::uint32_t triangle) -> bool {
    const auto chart = atlas.charts->numbers[triangle];
    const auto shown = [&] {
        const mesh_window one{.x = static_cast<std::uint32_t>(texel.x()), .y = static_cast<std::uint32_t>(texel.y()), .width = 1U, .height = 1U};
        std::array<mesh_site, 1> site{};
        atlas.draw(atlas.cells(one).front(), one, 0U, site);
        return site.front().body != absent && atlas.charts->numbers[site.front().triangle] == chart;
    };
    return !atlas.lies_within(texel) || (*atlas.overlaid)[chart] == 0U || shown();
}

auto followed(const Atlas& atlas, const Beside& beside, const Eigen::Vector2f& center, std::uint32_t body, std::size_t place) -> std::optional<Continued> {
    constexpr std::uint32_t most_crossings = 256U;
    const auto triangle = beside.border / 3U;
    const Eigen::Vector3f weights = on_side(beside.border % 3U, beside.share);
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
            .chart = atlas.charts->stated(triangle),
            .site = {.body = body, .triangle = end.triangle, .weights = {end.weights.y(), end.weights.z()}, .coverage = -1.0F},
            .row =
                {.column = static_cast<std::uint32_t>(center.x()),
                    .row = static_cast<std::uint32_t>(center.y()),
                    .texel = {texel.x(), texel.y()},
                    .right = {turn(0, 0), turn(1, 0)},
                    .down = {turn(0, 1), turn(1, 1)}},
            .ways = end.axes * Eigen::Vector2f{1.0F, -1.0F}.asDiagonal()
        };
    };
    return found ? std::optional{made()} : std::nullopt;
}

auto nearest_borders(const Atlas& atlas, const mesh_window& window, std::uint32_t reach) -> std::vector<Beside> {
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
        const Eigen::Vector2f end = corners.col((border % 3U + 1U) % 3U);
        const Eigen::Vector2f margin = Eigen::Vector2f::Constant(limit);
        each_texel(touched(start.cwiseMin(end) - margin, start.cwiseMax(end) + margin, window), [&](std::uint32_t across, std::uint32_t down) {
            const Eigen::Vector2f center{static_cast<float>(across) + 0.5F, static_cast<float>(down) + 0.5F};
            const float share = share_along<2>(start, end, center);
            const Beside found{.distance = (start + share * (end - start) - center).norm(), .border = border, .share = share};
            auto& held = nearest[std::size_t{down - window.y} * window.width + (across - window.x)];
            held = std::ranges::min(held, found, {}, &Beside::distance);
        });
    };
    std::ranges::for_each(atlas.cells(around), [&](std::size_t cell) { std::ranges::for_each(atlas.borders.of(cell), claim); });
    return nearest;
}

auto landing(const Atlas& atlas, const mesh_continuation& continuation) -> std::optional<std::size_t> {
    const Eigen::Vector2f texel{continuation.texel.x, continuation.texel.y};
    return atlas.lies_within(texel) ? std::optional{static_cast<std::size_t>(texel.y()) * atlas.raster.width + static_cast<std::size_t>(texel.x())} : std::nullopt;
}

auto crossed(const Atlas& atlas, const Progress& progress) -> std::expected<std::vector<Crossing>, mesh_status> {
    constexpr std::uint32_t nearest_ring = 2U;
    return atlas.continued(atlas.whole(), nearest_ring, progress).transform([&](const std::vector<mesh_continuation>& rows) {
        auto found = rows
                     | std::views::transform([&](const mesh_continuation& held) {
                           return landing(atlas, held).transform([&](std::size_t to) { return Crossing{.from = std::size_t{held.row} * atlas.raster.width + held.column, .to = to}; });
                       })
                     | std::views::join
                     | std::ranges::to<std::vector>();
        oneapi::tbb::parallel_sort(found);
        return found;
    });
}

auto paired_with(const Atlas& atlas, const mesh_continuation& continuation) -> std::uint32_t {
    const auto& ring = *atlas.crossings;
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

auto cell_reach(const Atlas& atlas, std::size_t index) -> std::optional<Cell_reach> {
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

auto Atlas::shows(std::uint32_t triangle) const -> bool { return raster.slot == absent || shape->slot(triangle) == raster.slot; }

auto Atlas::texels(std::uint32_t triangle) const -> Eigen::Matrix<float, 2, 3> {
    const Eigen::Vector2f top{raster.corner.x, raster.corner.y + 1.0F};
    const Eigen::Vector2f scale{static_cast<float>(raster.width), -static_cast<float>(raster.height)};
    return scale.asDiagonal() * (shape->mapped(triangle).colwise() - top);
}

auto Atlas::steps(std::uint32_t triangle) const -> Eigen::Matrix<float, 3, 2> {
    const auto [scaled, determinant] = shape->rates(triangle, texels(triangle));
    return determinant != 0.0F ? Eigen::Matrix<float, 3, 2>{scaled / determinant} : Eigen::Matrix<float, 3, 2>::Zero();
}

auto Atlas::cell(std::size_t index) const -> mesh_window {
    const auto column = static_cast<std::uint32_t>(index % columns()) * cell_side;
    const auto row = static_cast<std::uint32_t>(index / columns()) * cell_side;
    return {.x = column, .y = row, .width = std::min(cell_side, raster.width - column), .height = std::min(cell_side, raster.height - row)};
}

auto Atlas::cells(const mesh_window& window) const -> std::vector<std::size_t> {
    const auto span = [](std::uint32_t first, std::uint32_t count) static {
        const auto from = first / cell_side;
        return std::views::iota(from, count == 0U ? from : (first + count - 1U) / cell_side + 1U);
    };
    return span(window.y, window.height)
           | std::views::transform(
               [&](std::uint32_t row) { return span(window.x, window.width) | std::views::transform([this, row](std::uint32_t column) { return std::size_t{row} * columns() + column; }); })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto Atlas::draw(std::size_t index, const mesh_window& window, std::uint32_t body, std::span<mesh_site> sites) const -> void {
    const auto part = shared_part(cell(index), window);
    const auto place = [&](std::uint32_t column, std::uint32_t row) { return std::size_t{row - window.y} * window.width + (column - window.x); };
    std::vector<float> best(std::size_t{part.width} * part.height, 0.0F);
    each_texel(part, [&](std::uint32_t column, std::uint32_t row) { sites[place(column, row)] = {.body = absent, .triangle = 0U, .weights = {}, .coverage = 0.0F}; });
    std::ranges::for_each(drawn.of(index), [&](std::uint32_t triangle) {
        const auto corners = texels(triangle);
        over_texels(corners, part, [&](std::uint32_t column, std::uint32_t row, const Texel_weights& weights) {
            const bool whole = ((weights.center - weights.margin).array() >= 0.0F).all();
            const bool outside = ((weights.center + weights.margin).array() <= 0.0F).any();
            const float area = whole ? 1.0F : outside ? 0.0F : covered(corners.colwise() - Eigen::Vector2f{static_cast<float>(column), static_cast<float>(row)});
            const float claim = weights.center.minCoeff() >= 0.0F ? 2.0F : area;
            auto& held = best[std::size_t{row - part.y} * part.width + (column - part.x)];
            auto& site = sites[place(column, row)];
            const bool nearer = claim > held;
            const Eigen::Vector3f inner = nearer && weights.center.minCoeff() < 0.0F ? nearest_on_rim<2>(corners, corners * weights.center) : weights.center;
            site = {
                .body = nearer ? body : site.body,
                .triangle = nearer ? triangle : site.triangle,
                .weights = nearer ? packed_float2{inner.y(), inner.z()} : site.weights,
                .coverage = std::min(1.0F, site.coverage + area)
            };
            held = std::max(held, claim);
        });
    });
}

auto Atlas::beyond(const mesh_window& window, std::uint32_t reach, std::uint32_t body, std::span<const mesh_site> sites) const -> std::vector<Continued> {
    constexpr auto on_center = 1.0e-2F;
    const auto nearest = nearest_borders(*this, window, reach);
    const auto past = [&](std::size_t place) {
        const Eigen::Vector2f center{static_cast<float>(window.x + place % window.width) + 0.5F, static_cast<float>(window.y + place / window.width) + 0.5F};
        const auto& site = sites[place];
        const bool own = site.body != absent && (texels(site.triangle) * weights_of(site) - center).norm() < on_center;
        return own || nearest[place].border == absent ? std::nullopt : followed(*this, nearest[place], center, body, place);
    };
    return std::views::indices(reach > 0U ? sites.size() : 0UZ) | std::views::transform(past) | std::views::join | std::ranges::to<std::vector>();
}

auto Atlas::drawn_part(std::size_t index, const mesh_window& window, std::uint32_t body) const -> Drawn {
    const auto part = shared_part(cell(index), window);
    Drawn made{.window = part, .sites = std::vector<mesh_site>(std::size_t{part.width} * part.height), .continued = {}};
    draw(index, part, body, made.sites);
    made.continued = beyond(part, raster.reach, body, made.sites);
    std::ranges::for_each(made.continued, [&](const Continued& found) {
        auto& site = made.sites[found.place];
        const float own = site.coverage;
        site = found.site;
        site.coverage = own > 0.0F ? own : found.site.coverage;
    });
    return made;
}

auto Atlas::patch(std::size_t index) const -> Patch {
    const auto own = cell(index);
    const mesh_window window{.x = own.x, .y = own.y, .width = std::min(own.width + 1U, raster.width - own.x), .height = std::min(own.height + 1U, raster.height - own.y)};
    Drawn made{.window = window, .sites = std::vector<mesh_site>(std::size_t{window.width} * window.height), .continued = {}};
    std::ranges::for_each(cells(window), [&](std::size_t part) { draw(part, window, 0U, made.sites); });
    made.continued = beyond(window, raster.reach, 0U, made.sites);
    std::ranges::for_each(made.continued, [&](const Continued& found) { made.sites[found.place] = found.site; });
    auto regions = made.sites | std::views::transform([&](const mesh_site& site) { return site.body == absent ? std::uint64_t{} : charts->regions[site.triangle]; }) | std::ranges::to<std::vector>();
    std::ranges::for_each(made.continued, [&](const Continued& found) { regions[found.place] |= std::uint64_t{found.chart} << 32U; });
    return {.drawn = std::move(made), .width = own.width, .height = own.height, .regions = std::move(regions)};
}

auto Atlas::continued(const mesh_window& window, std::uint32_t reach, const Progress& progress) const -> std::expected<std::vector<mesh_continuation>, mesh_status> {
    const auto parts = cells(window);
    std::vector<std::vector<mesh_continuation>> found(parts.size());
    const auto follow = [&](std::size_t index) {
        const auto part = shared_part(cell(parts[index]), window);
        std::vector<mesh_site> sites(std::size_t{part.width} * part.height);
        draw(parts[index], part, 0U, sites);
        const auto shown = [&](const Continued& held) { return displayed(*this, {held.row.texel.x, held.row.texel.y}, held.site.triangle); };
        found[index] = beyond(part, reach, 0U, sites) | std::views::filter(shown) | std::views::transform([](const Continued& held) static { return held.row; }) | std::ranges::to<std::vector>();
    };
    return overlaid.make(progress.part(0.3), [this](const Progress& part) { return overlays(*this, part); })
        .and_then([&] { return each(parts.size(), 1UZ, progress.part(0.7), follow); })
        .transform([&] { return found | std::views::join | std::ranges::to<std::vector>(); });
}

auto Atlas::windows(const std::function<bool(std::size_t, const Cell_reach&)>& changed, const Progress& progress) const -> std::expected<std::vector<mesh_window>, mesh_status> {
    const auto count = drawn.starts.size() - 1UZ;
    std::vector<std::uint8_t> found(count);
    const auto reach = [&](const Progress& part) {
        std::vector<std::optional<Cell_reach>> made(count);
        return each(count, 1UZ, part, [&](std::size_t index) { made[index] = cell_reach(*this, index); }).transform([&] { return std::move(made); });
    };
    const auto compare = [&](std::size_t index) { found[index] = (*reaches)[index].transform([&](const auto& held) { return changed(index, held); }).value_or(false) ? 1U : 0U; };
    const auto beside = [this](std::size_t first, std::size_t second) { return second == first + 1UZ && second % columns() != 0UZ; };
    const auto run = [this](const auto& held) {
        const auto first = cell(held.front());
        const auto last = cell(held.back());
        return mesh_window{.x = first.x, .y = first.y, .width = last.x + last.width - first.x, .height = first.height};
    };
    return reaches.make(progress.part(0.5), reach).and_then([&] { return each(count, 1UZ, progress.part(0.5), compare); }).transform([&] {
        const auto listed = std::views::indices(count) | std::views::filter([&](std::size_t index) { return found[index] != 0U; }) | std::ranges::to<std::vector>();
        return listed | std::views::chunk_by(beside) | std::views::transform(run) | std::ranges::to<std::vector>();
    });
}

// --- [PLACES]

auto Drawn::point(std::size_t place, const Placed& body) const -> std::optional<Surface_point> {
    const auto& site = sites[place];
    const auto beyond = std::ranges::lower_bound(continued, place, {}, &Continued::place);
    const auto ways = beyond != continued.end() && beyond->place == place ? std::optional{beyond->ways} : std::nullopt;
    return site.body != absent ? std::optional{Surface_point{.body = body, .triangle = site.triangle, .weights = weights_of(site), .ways = ways}} : std::nullopt;
}

auto Places::count() const -> std::size_t {
    return held.visit(Overloaded{
        [](const Listed_places& listed) static { return listed.sites.size(); }, [](const Charted_places& charted) static { return std::size_t{charted.window.width} * charted.window.height; }
    });
}

auto Places::stride(float width) const -> std::uint32_t {
    return held.visit(Overloaded{[](const Listed_places&) static { return 1U; }, [width](const Charted_places& charted) { return stride_of(width, charted.atlas.get().pitch); }});
}

auto place_in(const mesh_window& window, const mesh_window& part, std::size_t place) -> std::size_t {
    return std::size_t{part.y - window.y + place / part.width} * window.width + part.x - window.x + place % part.width;
}

auto places_of(const mesh_places& places, std::optional<const Scene&> scene, bool surrounded) -> std::expected<Places, mesh_status> {
    const auto listed = [&] {
        return build_from([](std::reference_wrapper<const Scene> held, std::span<const mesh_site> sites) static { return Places{.held = Listed_places{.scene = held, .sites = sites}}; },
            present(scene, mesh_status_invalid),
            elements(places.sites, places.count));
    };
    const auto charted = [&](const Atlas& atlas) {
        const bool stands = scene ? atlas.lies_on(*scene, places.body) : !surrounded;
        const auto placed = [&] {
            return scene ? scene->bodies[places.body] : Placed{.shape = atlas.shape, .turn = Eigen::Matrix3f::Identity(), .origin = Eigen::Vector3f::Zero(), .identity = 0U, .shelters = false};
        };
        return require(stands && places.detail >= 0.0F && atlas.contains(places.window), mesh_status_invalid).transform([&] {
            return Places{.held = Charted_places{.atlas = atlas, .body = placed(), .index = places.body, .window = places.window}};
        });
    };
    return places.atlas != nullptr ? charted(*places.atlas) : listed();
}

auto places_of(const mesh_places& places, bool surrounded) -> std::expected<Places, mesh_status> {
    return places_of(places, borrowed(places.scene).transform([](const mesh_scene& scene) static -> const Scene& { return *scene.held; }), surrounded);
}

// --- [INTERFACE]

extern "C" mesh_status mesh_shape_tiles_read(const mesh_shape* shape, uint32_t slot, packed_float2* _Nullable corners, size_t capacity, size_t* count) noexcept {
    return boundary({}, [&](const Progress&) {
        return elements(lanes(corners), capacity).and_then([&](std::span<std::array<float, 2>> rows) {
            return require(!shape->held->coordinates.empty(), mesh_status_missing).transform([&] { list<std::array<float, 2>>(tiles_of(*shape->held, slot), rows, *count); });
        });
    });
}

extern "C" mesh_status mesh_atlas_create(
    const mesh_shape* shape, const mesh_raster* raster, const uint32_t* _Nullable cancelled, double* _Nullable share, float* _Nullable pitch, mesh_atlas* _Nullable* _Nonnull atlas) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        return require(raster->width > 0U && raster->height > 0U, mesh_status_invalid)
            .and_then([&] { return require(!shape->held->coordinates.empty(), mesh_status_missing); })
            .and_then([&] { return laid(shape->held, *raster, progress); })
            .transform([&](std::unique_ptr<mesh_atlas> made) {
                std::ranges::for_each(borrowed(pitch), [&](float& meters) { meters = made->pitch; });
                *atlas = made.release();
            });
    });
}

extern "C" mesh_status mesh_atlas_sites_read(
    const mesh_atlas* atlas, const mesh_window* window, uint32_t body, const uint32_t* _Nullable cancelled, double* _Nullable share, mesh_site* _Nullable sites, uint32_t* _Nullable charts) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto count = std::size_t{window->width} * window->height;
        const auto rows = borrowed(sites, count);
        const auto numbers = borrowed(charts, count);
        const auto read = [&] {
            const auto cells = atlas->cells(*window);
            return each(cells.size(), 1UZ, progress, [&](std::size_t index) {
                const auto drawn = atlas->drawn_part(cells[index], *window, body);
                std::ranges::for_each(std::views::indices(drawn.sites.size()), [&](std::size_t texel) {
                    const auto& site = drawn.sites[texel];
                    put(rows, place_in(*window, drawn.window, texel), [&] { return site; });
                    put(numbers, place_in(*window, drawn.window, texel), [&] { return site.coverage > 0.0F ? atlas->charts->stated(site.triangle) : 0U; });
                });
                std::ranges::for_each(drawn.continued, [&](const Continued& found) { put(numbers, place_in(*window, drawn.window, found.place), [&] { return found.chart; }); });
            });
        };
        return require(atlas->contains(*window), mesh_status_invalid).and_then(read);
    });
}

extern "C" mesh_status mesh_atlas_continue(const mesh_atlas* atlas,
    const mesh_window* window,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_continuation* _Nullable continuations,
    uint32_t* _Nullable mutual,
    size_t capacity,
    size_t* count) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        const auto follow = [&](std::span<mesh_continuation> rows) {
            return atlas->continued(*window, atlas->raster.reach, progress.part(0.4)).and_then([&](const std::vector<mesh_continuation>& found) {
                const auto pairs = borrowed(mutual, std::min(found.size(), capacity));
                return require(pairs.empty(), [&] {
                    return atlas->crossings.make(progress.part(0.4), [&](const Progress& part) { return crossed(*atlas, part); }).and_then([&] {
                        return each(pairs.size(), sites_per_task, progress.part(0.2), [&](std::size_t index) { pairs[index] = paired_with(*atlas, found[index]); });
                    });
                }).transform([&] { list<mesh_continuation>(found, rows, *count); });
            });
        };
        return require(atlas->contains(*window), mesh_status_invalid).and_then([&] { return elements(continuations, capacity); }).and_then(follow);
    });
}

extern "C" void mesh_atlas_destroy(mesh_atlas* _Nullable atlas) noexcept { const std::unique_ptr<mesh_atlas> owned{atlas}; }

}
