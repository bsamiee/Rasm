#include "atlas.h"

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
#include <span>
#include <utility>
#include <vector>

#include <Eigen/Core>
#include <Eigen/Geometry>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/parameters/vectors.h"

#include "atlas.hxx"
#include "continuations.hxx"
#include "scene.hxx"

namespace geometry::meshes {

namespace {

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::present;
using data::outcomes::require;

}

// --- [TYPES] ---------------------------------------------------------------------------

struct Charts {
    std::vector<std::uint32_t> numbers;
    std::vector<std::uint32_t> regions;
    std::vector<std::array<bool, 3>> joined;
    std::vector<std::uint32_t> mirrored;

    auto stated(std::uint32_t triangle) const -> std::uint32_t { return numbers[triangle] | mirrored[numbers[triangle]]; }
};

namespace {

struct Crossing {
    std::size_t from{};
    std::size_t to{};

    auto operator<=>(const Crossing&) const = default;
};

struct Continued {
    std::size_t place{};
    std::uint32_t chart{};
    mesh_site site{};
    mesh_continuation row{};
    Eigen::Matrix<float, 3, 2> ways;
};

struct Beside {
    float distance{};
    std::uint32_t border{};
    float share{};
};

struct Spacing {
    float pitch{};
    float texels{};
};

struct Texel_weights {
    Eigen::Vector3f center;
    Eigen::Vector3f margin;
};

struct Atlas {
    std::shared_ptr<const Shape> shape;
    std::shared_ptr<const Charts> charts;
    Bins drawn;
    Bins borders;
    Deferred<std::vector<Crossing>> crossings;
    Deferred<std::vector<std::uint8_t>> overlaid;
    Deferred<std::vector<std::optional<Cell_reach>>> reaches;
    mesh_raster raster{};
    float pitch{};

    auto columns() const -> std::uint32_t { return (raster.width - 1U) / cell_side + 1U; }

    auto rows() const -> std::uint32_t { return (raster.height - 1U) / cell_side + 1U; }

    auto whole() const -> mesh_window { return {.x = 0U, .y = 0U, .width = raster.width, .height = raster.height}; }

    auto contains(const mesh_window& window) const -> bool {
        return window.x <= raster.width && window.width <= raster.width - window.x && window.y <= raster.height && window.height <= raster.height - window.y;
    }

    auto lies_within(const Eigen::Vector2f& texel) const -> bool {
        return texel.x() >= 0.0F && texel.x() < static_cast<float>(raster.width) && texel.y() >= 0.0F && texel.y() < static_cast<float>(raster.height);
    }

    auto shows(std::uint32_t triangle) const -> bool { return raster.slot == absent || shape->slot(triangle) == raster.slot; }

    auto texels(std::uint32_t triangle) const -> Eigen::Matrix<float, 2, 3> {
        const Eigen::Vector2f scale{static_cast<float>(raster.width), -static_cast<float>(raster.height)};
        return scale.asDiagonal() * (shape->mapped(triangle).colwise() - Eigen::Vector2f{raster.corner.x, raster.corner.y + 1.0F});
    }

    auto steps(std::uint32_t triangle) const -> Eigen::Matrix<float, 3, 2> {
        const auto [scaled, determinant] = shape->rates(triangle, texels(triangle));
        return determinant != 0.0F ? Eigen::Matrix<float, 3, 2>{scaled / determinant} : Eigen::Matrix<float, 3, 2>::Zero();
    }

    auto cell(std::size_t index) const -> mesh_window {
        const auto column = static_cast<std::uint32_t>(index % columns()) * cell_side;
        const auto row = static_cast<std::uint32_t>(index / columns()) * cell_side;
        return {.x = column, .y = row, .width = std::min(cell_side, raster.width - column), .height = std::min(cell_side, raster.height - row)};
    }

    auto cells(const mesh_window& window) const -> std::vector<std::size_t> {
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
};

}

}

struct mesh_atlas : geometry::meshes::Atlas {};

namespace geometry::meshes {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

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
        const bool level = std::abs(edges.dihedrals[edges.sides[triangle][side]].turn) <= smooth;
        charts.join(triangle, other);
        regions.join(triangle, level ? other : triangle);
    };
    std::uint32_t named{};
    std::vector<double> sums{0.0};
    const auto name = [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        const auto root = charts.root(triangle);
        named += root == triangle ? 1U : 0U;
        const auto chart = root == triangle ? named : made->numbers[root];
        made->numbers[triangle] = chart;
        made->regions[triangle] = regions.root(triangle) + 1U;
        sums.resize(std::size_t{named} + 1UZ);
        sums[chart] += static_cast<double>(spans[triangle]);
    };
    return each(count, items_per_task, progress.part(0.1), span)
        .and_then([&] { return each(count, items_per_task, progress.part(0.2), meet); })
        .and_then([&] { return each_in_turn(3UZ * count, progress.part(0.5), join); })
        .and_then([&] { return each_in_turn(count, progress.part(0.2), name); })
        .transform([&] {
            made->mirrored = sums | std::views::transform([](double sum) static { return sum < 0.0 ? 1U << 31U : 0U; }) | std::ranges::to<std::vector>();
            return std::shared_ptr<const Charts>{made};
        });
}

// --- [OVERLAPS]

auto shared_part(const mesh_window& first, const mesh_window& second) -> mesh_window {
    const auto column = std::max(first.x, second.x);
    const auto row = std::max(first.y, second.y);
    const auto right = std::max(column, std::min(first.x + first.width, second.x + second.width));
    const auto bottom = std::max(row, std::min(first.y + first.height, second.y + second.height));
    return {.x = column, .y = row, .width = right - column, .height = bottom - row};
}

auto box_of(const Eigen::Matrix<float, 2, 3>& corners) -> Eigen::AlignedBox2f { return {corners.rowwise().minCoeff(), corners.rowwise().maxCoeff()}; }

auto box_of(const mesh_window& window) -> Eigen::AlignedBox2f {
    const Eigen::Vector2f low{static_cast<float>(window.x), static_cast<float>(window.y)};
    return {low, low + Eigen::Vector2f{static_cast<float>(window.width), static_cast<float>(window.height)}};
}

auto touches(const Eigen::Matrix<float, 2, 3>& corners, const Eigen::AlignedBox2f& box) -> bool {
    const Eigen::Vector2f middle = box.center();
    const Eigen::Vector2f half = 0.5F * box.sizes();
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
    std::vector<std::array<float, 2>> tiles;
    const auto shown = [&](std::uint32_t triangle) { return slot == absent || shape.slot(triangle) == slot; };
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(shape.triangles.size())) | std::views::filter(shown), [&](std::uint32_t triangle) {
        const auto corners = shape.mapped(triangle);
        const auto box = box_of(corners);
        const bool laid = corners.allFinite() && corners.cwiseAbs().maxCoeff() < farthest && box.sizes().minCoeff() > 0.0F;
        const auto span = [&](int axis) { return laid ? std::views::iota(std::lround(std::floor(box.min()[axis])), std::lround(std::ceil(box.max()[axis]))) : std::views::indices(0L); };
        std::ranges::for_each(span(1), [&](long v) {
            const auto covers = [&](long u) {
                const Eigen::Vector2f corner{static_cast<float>(u), static_cast<float>(v)};
                return touches(corners, {corner, corner + Eigen::Vector2f::Ones()});
            };
            std::ranges::for_each(span(0) | std::views::filter(covers), [&](long u) { tiles.push_back({static_cast<float>(v), static_cast<float>(u)}); });
        });
    });
    deduplicate(tiles);
    std::ranges::for_each(tiles, [](std::array<float, 2>& tile) static { std::swap(tile[0], tile[1]); });
    return tiles;
}

// --- [BINS]

template <std::invocable<std::uint32_t> Corners, std::predicate<const Eigen::Matrix<float, 2, 3>&, const mesh_window&> Meets>
auto celled(const Atlas& atlas, std::span<const std::uint32_t> items, const Progress& progress, const Corners& corners_of, const Meets& meets) -> std::expected<Bins, mesh_status> {
    const auto place = [](float edge, std::uint32_t count) static {
        return static_cast<std::uint32_t>(std::clamp(std::floor(edge / static_cast<float>(cell_side)), 0.0F, static_cast<float>(count - 1U)));
    };
    const auto each_cell = [&](std::uint32_t item, const auto& visit) {
        const Eigen::Matrix<float, 2, 3> corners = std::invoke(corners_of, item);
        const auto box = box_of(corners);
        std::ranges::for_each(std::views::iota(place(box.min().y(), atlas.rows()), place(box.max().y(), atlas.rows()) + 1U), [&](std::uint32_t row) {
            auto cells = std::views::iota(place(box.min().x(), atlas.columns()), place(box.max().x(), atlas.columns()) + 1U)
                         | std::views::transform([&](std::uint32_t column) { return std::size_t{row} * atlas.columns() + column; })
                         | std::views::filter([&](std::size_t cell) { return std::invoke(meets, corners, atlas.cell(cell)); });
            std::ranges::for_each(cells, std::ref(visit));
        });
    };
    return binned(std::size_t{atlas.columns()} * atlas.rows(), items, progress, each_cell);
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
            const float enter = across(start);
            const float leave = across(end);
            return (end - start) * (std::abs(leave - enter) > 1.0e-4F ? (swept(leave) - swept(enter)) / (leave - enter) : std::clamp(0.5F * (enter + leave), 0.0F, 1.0F));
        };
        return std::abs(end - start) > 0.0F ? crossed() : 0.0F;
    };
    return std::abs(beside(0) + beside(1) + beside(2));
}

auto touched(const Eigen::AlignedBox2f& box, const mesh_window& window) -> mesh_window {
    const auto whole = box_of(window);
    const Eigen::Vector2f first = box.min().array().floor().matrix().cwiseMax(whole.min()).cwiseMin(whole.max());
    const Eigen::Vector2f spans = box.max().array().ceil().matrix().cwiseMax(whole.min()).cwiseMin(whole.max()) - first;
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
    each_texel(touched(box_of(corners), window), [&](std::uint32_t column, std::uint32_t row) {
        const Eigen::Vector2f center = Eigen::Vector2f{static_cast<float>(column) + 0.5F, static_cast<float>(row) + 0.5F} - corners.col(0);
        std::invoke(visit, column, row, Texel_weights{.center = {1.0F - center.dot(second) - center.dot(third), center.dot(second), center.dot(third)}, .margin = margin});
    });
}

auto overlays(const Atlas& atlas, const Progress& progress) -> std::expected<std::vector<std::uint8_t>, mesh_status> {
    std::vector<std::uint8_t> made(std::ranges::fold_left(atlas.charts->numbers, 0U, std::ranges::max) + std::size_t{1U});
    const auto lay = [&](std::size_t index) {
        const auto cell = atlas.cell(index);
        std::array<std::uint32_t, std::size_t{cell_side} * cell_side> shown{};
        std::ranges::for_each(atlas.drawn.of(index), [&](std::uint32_t triangle) {
            const auto chart = atlas.charts->numbers[triangle];
            over_texels(atlas.texels(triangle), cell, [&](std::uint32_t column, std::uint32_t row, const Texel_weights& weights) {
                auto& held = shown[index_in(cell, column, row)];
                const bool lies = weights.center.minCoeff() > 0.0F;
                const auto over = lies && held != 0U && held != chart ? chart : 0U;
                std::atomic_ref{made[over]}.store(1U, std::memory_order_relaxed);
                std::atomic_ref{made[over != 0U ? held : 0U]}.store(1U, std::memory_order_relaxed);
                held = lies && held == 0U ? chart : held;
            });
        });
    };
    return each(atlas.drawn.count(), 1UZ, progress, lay).transform([&] { return std::move(made); });
}

auto draw_cell(const Atlas& atlas, std::size_t index, const mesh_window& window, std::uint32_t body, std::span<mesh_site> sites) -> void {
    const auto part = shared_part(atlas.cell(index), window);
    std::array<float, std::size_t{cell_side} * cell_side> best{};
    std::ranges::for_each(atlas.drawn.of(index), [&](std::uint32_t triangle) {
        const auto corners = atlas.texels(triangle);
        over_texels(corners, part, [&](std::uint32_t column, std::uint32_t row, const Texel_weights& weights) {
            const bool full = ((weights.center - weights.margin).array() >= 0.0F).all();
            const bool outside = ((weights.center + weights.margin).array() <= 0.0F).any();
            const float area = full ? 1.0F : outside ? 0.0F : covered(corners.colwise() - Eigen::Vector2f{static_cast<float>(column), static_cast<float>(row)});
            const float claim = weights.center.minCoeff() >= 0.0F ? 2.0F : area;
            auto& held = best[index_in(part, column, row)];
            auto& site = sites[index_in(window, column, row)];
            const bool nearer = claim > held;
            const Eigen::Vector3f inner = nearer && weights.center.minCoeff() < 0.0F ? nearest_on_rim<2>(corners, {static_cast<float>(column) + 0.5F, static_cast<float>(row) + 0.5F}) : weights.center;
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

}

// --- [CONTINUATION]

namespace {

auto displayed(const Atlas& atlas, const Continued& held) -> bool {
    const Eigen::Vector2f texel{held.row.texel.x, held.row.texel.y};
    const auto chart = atlas.charts->numbers[held.site.triangle];
    const auto shown = [&] {
        const mesh_window one{.x = static_cast<std::uint32_t>(texel.x()), .y = static_cast<std::uint32_t>(texel.y()), .width = 1U, .height = 1U};
        std::array site{nowhere};
        draw_cell(atlas, atlas.cells(one).front(), one, 0U, site);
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

auto beyond_borders(const Atlas& atlas, const mesh_window& window, std::uint32_t reach, std::uint32_t body, std::span<const mesh_site> sites) -> std::vector<Continued> {
    constexpr auto on_center = 1.0e-2F;
    const auto walk = [&] {
        const auto limit = static_cast<float>(reach);
        std::vector<Beside> nearest(sites.size(), Beside{.distance = limit, .border = absent, .share = 0.0F});
        const auto low = [&](std::uint32_t edge) { return edge - std::min(edge, reach); };
        const mesh_window around{
            .x = low(window.x),
            .y = low(window.y),
            .width = window.x + window.width + std::min(reach, atlas.raster.width - window.x - window.width) - low(window.x),
            .height = window.y + window.height + std::min(reach, atlas.raster.height - window.y - window.height) - low(window.y)
        };
        const auto claim = [&](std::uint32_t border) {
            const auto corners = atlas.texels(border / 3U);
            const Eigen::Vector2f start = corners.col(border % 3U);
            const Eigen::Vector2f end = corners.col((border % 3U + 1U) % 3U);
            const Eigen::Vector2f margin = Eigen::Vector2f::Constant(limit);
            each_texel(touched({start.cwiseMin(end) - margin, start.cwiseMax(end) + margin}, window), [&](std::uint32_t column, std::uint32_t row) {
                const Eigen::Vector2f center{static_cast<float>(column) + 0.5F, static_cast<float>(row) + 0.5F};
                const float share = share_along<2>(start, end, center);
                const Beside found{.distance = (start + share * (end - start) - center).norm(), .border = border, .share = share};
                auto& held = nearest[index_in(window, column, row)];
                held = std::ranges::min(held, found, {}, [](const Beside& other) static { return std::pair{other.distance, other.border}; });
            });
        };
        std::ranges::for_each(atlas.cells(around), [&](std::size_t cell) { std::ranges::for_each(atlas.borders.of(cell), claim); });
        const auto past = [&](std::size_t index) {
            const Eigen::Vector2f center = Eigen::Vector2<std::size_t>{window.x + index % window.width, window.y + index / window.width}.cast<float>() + Eigen::Vector2f::Constant(0.5F);
            const auto& site = sites[index];
            const bool own = site.body != absent && (atlas.texels(site.triangle) * weights_of(site) - center).norm() < on_center;
            return own || nearest[index].border == absent ? std::nullopt : followed(atlas, nearest[index], center, body, index);
        };
        return std::views::indices(sites.size()) | std::views::transform(past) | std::views::join | std::ranges::to<std::vector>();
    };
    return reach == 0U ? std::vector<Continued>{} : walk();
}

auto continued_rows(const Atlas& atlas, const mesh_window& window, std::uint32_t reach, const Progress& progress) -> std::expected<std::vector<mesh_continuation>, mesh_status> {
    const auto parts = reach == 0U ? std::vector<std::size_t>{} : atlas.cells(window);
    std::vector<std::vector<mesh_continuation>> found(parts.size());
    const auto follow = [&](std::size_t index) {
        const auto part = shared_part(atlas.cell(parts[index]), window);
        std::vector<mesh_site> sites(std::size_t{part.width} * part.height, nowhere);
        draw_cell(atlas, parts[index], part, 0U, sites);
        found[index] = beyond_borders(atlas, part, reach, 0U, sites)
                       | std::views::filter([&atlas](const Continued& held) { return displayed(atlas, held); })
                       | std::views::transform([](const Continued& held) static { return held.row; })
                       | std::ranges::to<std::vector>();
    };
    return require(parts.empty(), [&] {
        return atlas.overlaid.make(progress.part(0.3), [&atlas](const Progress& part) { return overlays(atlas, part); });
    }).and_then([&] {
          return each(parts.size(), 1UZ, progress.part(0.7), follow);
      }).transform([&] { return found | std::views::join | std::ranges::to<std::vector>(); });
}

auto landing(const Atlas& atlas, const mesh_continuation& continuation) -> std::optional<std::size_t> {
    const Eigen::Vector2f texel{continuation.texel.x, continuation.texel.y};
    return atlas.lies_within(texel) ? std::optional{index_in(atlas.whole(), static_cast<std::uint32_t>(texel.x()), static_cast<std::uint32_t>(texel.y()))} : std::nullopt;
}

auto crossed(const Atlas& atlas, const Progress& progress) -> std::expected<std::vector<Crossing>, mesh_status> {
    constexpr std::uint32_t nearest_ring = 2U;
    return continued_rows(atlas, atlas.whole(), nearest_ring, progress).transform([&](const std::vector<mesh_continuation>& rows) {
        const auto crossing = [&](const mesh_continuation& held) {
            return landing(atlas, held).transform([&](std::size_t into) { return Crossing{.from = index_in(atlas.whole(), held.column, held.row), .to = into}; });
        };
        auto found = rows | std::views::transform(crossing) | std::views::join | std::ranges::to<std::vector>();
        sort_range(found);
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
    const auto leads = [&](std::size_t from, std::size_t into) { return std::ranges::binary_search(ring, Crossing{.from = from, .to = into}); };
    const auto here = index_in(atlas.whole(), continuation.column, continuation.row);
    const auto bits = [&](std::size_t there) {
        const auto returned = [&](std::uint32_t bit) {
            const auto back = [&](std::size_t neighbor) {
                return std::ranges::any_of(
                    std::views::indices(8U), [&](std::uint32_t side) { return beside(there, side).transform([&](std::size_t outside) { return leads(outside, neighbor); }).value_or(false); });
            };
            return beside(here, bit).transform(back).value_or(false);
        };
        return std::ranges::fold_left(std::views::indices(8U) | std::views::filter(returned), 0U, [](std::uint32_t mask, std::uint32_t bit) static { return mask | (1U << bit); });
    };
    return landing(atlas, continuation).transform(bits).value_or(0U);
}

}

auto continuations(const mesh_atlas& atlas) noexcept -> std::expected<std::vector<mesh_continuation>, mesh_status> {
    return attempted([&] { return continued_rows(atlas, atlas.whole(), atlas.raster.reach, {}); });
}

// --- [WINDOWS]

namespace {

auto cell_reach(const Atlas& atlas, std::size_t index) -> std::optional<Cell_reach> {
    struct Gather {
        Eigen::AlignedBox3f bounds;
        Eigen::Vector3f facing{Eigen::Vector3f::Zero()};
    };

    const auto held = atlas.drawn.of(index);
    const auto cell_box = box_of(atlas.cell(index));
    const auto& faces = atlas.shape->edges();
    const auto part = [&](std::uint32_t triangle) {
        const auto corners = atlas.texels(triangle);
        const auto metric = atlas.steps(triangle);
        const Eigen::Matrix3f places = atlas.shape->corners(triangle);
        const Eigen::AlignedBox3f own{places.rowwise().minCoeff(), places.rowwise().maxCoeff()};
        const auto clip = box_of(corners).intersection(cell_box);
        const auto place = [&](float x, float y) -> Eigen::Vector3f { return places.col(0) + metric * (Eigen::Vector2f{x, y} - corners.col(0)); };
        const auto shown = Eigen::AlignedBox3f{place(clip.min().x(), clip.min().y())}
                               .extend(place(clip.max().x(), clip.min().y()))
                               .extend(place(clip.min().x(), clip.max().y()))
                               .extend(place(clip.max().x(), clip.max().y()))
                               .intersection(own);
        return shown.isEmpty() ? own : shown;
    };
    const auto found = [&] {
        const auto gathered = std::ranges::fold_left(held, Gather{}, [&](const Gather& sum, std::uint32_t triangle) {
            return Gather{.bounds = sum.bounds.merged(part(triangle)), .facing = sum.facing + faces.areas[triangle] * faces.normals[triangle]};
        });
        const Eigen::Vector3f facing = gathered.facing.stableNormalized();
        return Cell_reach{.bounds = gathered.bounds, .facing = facing, .spread = std::ranges::fold_left(held, 0.0F, [&](float most, std::uint32_t triangle) {
                              return std::max(most, angle_between(facing, faces.normals[triangle]));
                          })};
    };
    return held.empty() ? std::nullopt : std::optional{found()};
}

}

auto changed_windows(const mesh_atlas& atlas, const std::function<bool(std::span<const std::uint32_t>, const Cell_reach&)>& changed, const Progress& progress)
    -> std::expected<std::vector<mesh_window>, mesh_status> {
    const auto count = atlas.drawn.count();
    std::vector<std::uint8_t> found(count);
    const auto reach = [&](const Progress& part) {
        std::vector<std::optional<Cell_reach>> made(count);
        return each(count, 1UZ, part, [&](std::size_t index) { made[index] = cell_reach(atlas, index); }).transform([&] { return std::move(made); });
    };
    const auto compare = [&](std::size_t index) { found[index] = (*atlas.reaches)[index].transform([&](const auto& held) { return changed(atlas.drawn.of(index), held); }).value_or(false) ? 1U : 0U; };
    const auto beside = [&](std::size_t first, std::size_t second) { return second == first + 1UZ && second % atlas.columns() != 0UZ; };
    const auto run = [&](const auto& held) {
        const auto first = atlas.cell(held.front());
        const auto last = atlas.cell(held.back());
        return mesh_window{.x = first.x, .y = first.y, .width = last.x + last.width - first.x, .height = first.height};
    };
    return atlas.reaches.make(progress.part(0.5), reach).and_then([&] { return each(count, 1UZ, progress.part(0.5), compare); }).transform([&] {
        const auto listed = std::views::indices(count) | std::views::filter([&](std::size_t index) { return found[index] != 0U; }) | std::ranges::to<std::vector>();
        return listed | std::views::chunk_by(beside) | std::views::transform(run) | std::ranges::to<std::vector>();
    });
}

// --- [PATCHES]

namespace {

auto way_at(const Patch& patch [[clang::lifetimebound]], std::size_t texel) -> std::optional<const Way&> {
    const auto found = std::ranges::lower_bound(patch.ways, texel, {}, &Way::place);
    return found != patch.ways.end() && found->place == texel ? std::optional<const Way&>{*found} : std::nullopt;
}

auto point_of(const mesh_site& site, std::optional<const Way&> past, const Placed& body [[clang::lifetimebound]]) -> std::optional<Surface_point> {
    return site.body != absent
               ? std::optional{Surface_point{.body = body, .triangle = site.triangle, .weights = weights_of(site), .ways = past.transform([](const Way& held) static { return held.axes; })}}
               : std::nullopt;
}

}

auto Patch::point(std::size_t texel, const Placed& body) const -> std::optional<Surface_point> { return point_of(sites[texel], way_at(*this, texel), body); }

auto each_patch(const Charted_places& held, bool bordered, const Progress& progress, const std::function<void(const Patch&)>& visit) -> std::expected<void, mesh_status> {
    const mesh_atlas& atlas = held.atlas;
    const auto parts = atlas.cells(held.window);
    return each(parts.size(), 1UZ, progress, [&](std::size_t index) {
        const auto own = atlas.cell(parts[index]);
        const auto wanted = shared_part(own, held.window);
        const auto box = bordered ? shared_part({.x = own.x, .y = own.y, .width = own.width + 1U, .height = own.height + 1U}, atlas.whole()) : wanted;
        Patch made{.sites = std::vector(std::size_t{box.width} * box.height, nowhere), .ways = {}, .regions = {}, .window = box, .wanted = wanted, .pitch = atlas.pitch};
        const auto draw_one = [&] { draw_cell(atlas, parts[index], box, held.index, made.sites); };
        const auto draw_many = [&] { std::ranges::for_each(atlas.cells(box), [&](std::size_t cell) { draw_cell(atlas, cell, box, held.index, made.sites); }); };
        bordered ? draw_many() : draw_one();
        const auto continued = beyond_borders(atlas, box, atlas.raster.reach, held.index, made.sites);
        made.ways.reserve(continued.size());
        std::ranges::for_each(continued, [&](const Continued& found) {
            auto& site = made.sites[found.place];
            const float own_coverage = site.coverage;
            site = found.site;
            site.coverage = own_coverage > 0.0F ? own_coverage : found.site.coverage;
            made.ways.push_back({.place = found.place, .chart = found.chart, .axes = found.ways});
        });
        const auto build_regions = [&] {
            auto regions = made.sites
                           | std::views::transform([&](const mesh_site& site) { return site.body == absent ? std::uint64_t{} : atlas.charts->regions[site.triangle]; })
                           | std::ranges::to<std::vector>();
            std::ranges::for_each(made.ways, [&](const Way& found) { regions[found.place] = std::uint64_t{found.chart} << 32U | atlas.charts->regions[made.sites[found.place].triangle]; });
            return regions;
        };
        made.regions = bordered ? build_regions() : std::vector<std::uint64_t>{};
        visit(made);
    });
}

auto atlas_place(const mesh_atlas& atlas, const Patch& patch, std::size_t texel, const Placed& body) -> Place {
    const auto& site = patch.sites[texel];
    const auto past = way_at(patch, texel);
    return {.site = site, .chart = past ? past->chart : site.coverage > 0.0F ? atlas.charts->stated(site.triangle) : 0U, .point = point_of(site, past, body)};
}

// --- [PLACES]

auto places_of(const mesh_places& places, bool surrounded, std::optional<const Scene&> around) -> std::expected<Places, mesh_status> {
    const auto scene = around.or_else([&] { return borrowed(places.scene).transform([](const mesh_scene& held [[clang::lifetimebound]]) static -> const Scene& { return *held.held; }); });
    const auto listed = [&] {
        return build_from(
            [&](std::reference_wrapper<const Scene> held, std::span<const mesh_site> sites) { return Places{.held = Listed_places{.scene = held, .sites = sites}, .count = places.count}; },
            present(scene, mesh_status_invalid),
            elements(places.sites, places.count));
    };
    const auto charted = [&](const mesh_atlas& atlas) {
        const auto& window = places.window;
        const bool stands = scene ? lies_on(atlas, *scene, places.body) : !surrounded;
        const auto placed = [&] {
            return scene ? scene->bodies[places.body] : Placed{.shape = atlas.shape, .turn = Eigen::Matrix3f::Identity(), .origin = Eigen::Vector3f::Zero(), .identity = 0U, .shelters = false};
        };
        return require(stands && places.detail >= 0.0F && atlas.contains(window), mesh_status_invalid).transform([&] {
            return Places{.held = Charted_places{.atlas = atlas, .body = placed(), .window = window, .index = places.body}, .count = std::size_t{window.width} * window.height};
        });
    };
    return places.atlas != nullptr ? charted(*places.atlas) : listed();
}

auto lies_on(const mesh_atlas& atlas, const Scene& scene, std::uint32_t body) -> bool { return body < scene.bodies.size() && scene.bodies[body].shape == atlas.shape; }

// --- [INTERFACE]

namespace {

auto typical(std::vector<Spacing> spacings) -> float {
    struct Middle {
        float pitch{};
        double below{};
    };

    sort_range(spacings, [](const Spacing& finer, const Spacing& coarser) static { return finer.pitch < coarser.pitch; });
    const auto whole = std::ranges::fold_left(spacings, 0.0, [](double held, const Spacing& next) static { return held + static_cast<double>(next.texels); });
    return std::ranges::fold_left(spacings, Middle{}, [&](const Middle& held, const Spacing& next) {
        return Middle{.pitch = held.below < 0.5 * whole ? next.pitch : held.pitch, .below = held.below + static_cast<double>(next.texels)};
    }).pitch;
}

auto laid(const std::shared_ptr<const Shape>& shape, const mesh_raster& raster, const Progress& progress) -> std::expected<std::unique_ptr<mesh_atlas>, mesh_status> {
    auto atlas = std::make_unique<mesh_atlas>();
    std::vector<Spacing> spacings(shape->triangles.size());
    const auto space = [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        const auto corners = atlas->texels(triangle);
        const auto box = box_of(corners);
        const auto whole = box_of(atlas->whole());
        const bool seen = atlas->shows(triangle) && corners.allFinite() && (box.min().array() < whole.max().array()).all() && (box.max().array() > 0.0F).all();
        const float texels = 0.5F * std::abs((Eigen::Matrix2f{} << corners.col(1) - corners.col(0), corners.col(2) - corners.col(0)).finished().determinant());
        const float area = 0.5F * shape->face(triangle).norm();
        spacings[index] = seen && texels > 0.0F && std::isfinite(texels) && std::isfinite(area) ? Spacing{.pitch = std::sqrt(area / texels), .texels = texels} : Spacing{};
    };
    const auto border_corners = [&](std::uint32_t border) -> Eigen::Matrix<float, 2, 3> {
        const auto corners = atlas->texels(border / 3U);
        return (Eigen::Matrix<float, 2, 3>{} << corners.col(border % 3U), corners.col((border % 3U + 1U) % 3U), corners.col(border % 3U)).finished();
    };
    const auto ends = [&](std::uint32_t triangle) {
        return std::views::indices(3U) | std::views::transform([&, triangle](std::uint32_t side) {
            const bool open = !atlas->charts->joined[triangle][side] || !atlas->shows(shape->edges().across[triangle][side] / 3U);
            return open ? std::optional{3U * triangle + side} : std::nullopt;
        }) | std::views::join;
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
            celled(
                *atlas,
                seen,
                progress.part(0.2),
                [&](std::uint32_t triangle) { return atlas->texels(triangle); },
                [](const Eigen::Matrix<float, 2, 3>& corners, const mesh_window& cell) static { return touches(corners, box_of(cell)); }),
            celled(*atlas, borders, progress.part(0.1), border_corners, [](const Eigen::Matrix<float, 2, 3>&, const mesh_window&) static { return true; }));
    };
    atlas->shape = shape;
    atlas->raster = raster;
    return shape->connect(progress.part(0.4))
        .and_then([&] { return shape->charts.make(progress.part(0.2), [&](const Progress& part) { return charted(*shape, part); }); })
        .and_then([&] {
            atlas->charts = *shape->charts;
            return each(spacings.size(), items_per_task, progress.part(0.1), space);
        })
        .and_then(bin);
}

}

extern "C" mesh_status mesh_shape_tiles_read(const mesh_shape* shape, uint32_t slot, packed_float2* _Nullable corners [[clang::noescape]], size_t capacity, size_t* count) noexcept {
    return boundary({}, [&](const Progress&) {
        return require(!shape->held->coordinates.empty(), mesh_status_missing).transform([&] { list<std::array<float, 2>>(tiles_of(*shape->held, slot), lanes<2>(corners, capacity), *count); });
    });
}

extern "C" mesh_status mesh_atlas_create(
    const mesh_shape* shape, const mesh_raster* raster, const uint32_t* _Nullable cancelled, double* _Nullable share, float* _Nullable pitch, mesh_atlas* _Nullable* _Nonnull atlas) noexcept {
    return boundary({.cancelled = cancelled, .share = share}, [&](const Progress& progress) {
        return require(
            raster->width > 0U && raster->height > 0U && std::in_range<std::int16_t>(raster->reach) && std::isfinite(raster->corner.x) && std::isfinite(raster->corner.y), mesh_status_invalid)
            .and_then([&] { return require(!shape->held->coordinates.empty(), mesh_status_missing); })
            .and_then([&] { return laid(shape->held, *raster, progress); })
            .transform([&](std::unique_ptr<mesh_atlas> made) {
                std::ranges::for_each(borrowed(pitch), [&](float& meters) { meters = made->pitch; });
                *atlas = made.release();
            });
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
        return require(atlas->contains(*window), mesh_status_invalid)
            .and_then([&] { return continued_rows(*atlas, *window, atlas->raster.reach, progress.part(0.4)); })
            .and_then([&](const std::vector<mesh_continuation>& found) {
                const auto pairs = borrowed(mutual, std::min(found.size(), capacity));
                return require(pairs.empty(), [&] {
                    return atlas->crossings.make(progress.part(0.4), [&](const Progress& part) { return crossed(*atlas, part); }).and_then([&] {
                        return each(pairs.size(), sites_per_task, progress.part(0.2), [&](std::size_t index) { pairs[index] = paired_with(*atlas, found[index]); });
                    });
                }).transform([&] { list<mesh_continuation>(found, borrowed(continuations, capacity), *count); });
            });
    });
}

extern "C" void mesh_atlas_destroy(mesh_atlas* _Nullable atlas) noexcept { const std::unique_ptr<mesh_atlas> owned{atlas}; }

}
