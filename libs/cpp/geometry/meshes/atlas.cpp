#include "atlas.h"

#include <oneapi/tbb/parallel_sort.h>

#include <Eigen/Core>
#include <Eigen/LU>
#include <algorithm>
#include <array>
#include <bit>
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

#include "atlas.hpp"
#include "scene.hpp"
#include "walks.hpp"

namespace geometry::meshes {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Beside {
    float distance;
    std::uint32_t border;
    float share;
};

struct Seam_side {
    std::array<std::uint32_t, 2> ends;
    std::array<std::uint32_t, 4> places;
    std::uint32_t triangle;
    std::uint32_t corner;

    auto operator<=>(const Seam_side&) const = default;
};

struct Charts {
    std::vector<std::uint32_t> numbers;
    std::vector<std::uint32_t> borders;
};

struct Spacing {
    float pitch;
    float texels;
};

struct Span {
    std::uint32_t first;
    std::uint32_t last;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHARTS]

auto seam_side(const Shape& shape, std::uint32_t triangle, std::uint32_t corner) -> Seam_side {
    const auto next = (corner + 1U) % 3U;
    const auto place = [&](std::uint32_t at) {
        const auto& held = shape.coordinates[3UZ * triangle + at];
        return std::array{std::bit_cast<std::uint32_t>(held.x() + 0.0F), std::bit_cast<std::uint32_t>(held.y() + 0.0F)};
    };
    const std::array ends{shape.triangles[triangle][corner], shape.triangles[triangle][next]};
    const auto [first, last] = ends[0] < ends[1] ? std::array{corner, next} : std::array{next, corner};
    const auto from = place(first);
    const auto to = place(last);
    return {.ends = {std::min(ends[0], ends[1]), std::max(ends[0], ends[1])}, .places = {from[0], from[1], to[0], to[1]}, .triangle = triangle, .corner = corner};
}

auto numbered(const Shape& shape, std::uint32_t slot) -> Charts {
    const auto count = static_cast<std::uint32_t>(shape.triangles.size());
    const auto shown = [&](std::uint32_t triangle) { return slot == absent || (shape.slots.empty() ? 0U : shape.slots[triangle]) == slot; };
    auto sides = std::views::indices(count)
                 | std::views::filter(shown)
                 | std::views::transform([&](std::uint32_t triangle) { return std::array{seam_side(shape, triangle, 0U), seam_side(shape, triangle, 1U), seam_side(shape, triangle, 2U)}; })
                 | std::views::join
                 | std::ranges::to<std::vector>();
    oneapi::tbb::parallel_sort(sides);
    Disjoint_sets sets{count};
    std::vector<std::uint32_t> borders;
    std::ranges::for_each(sides | std::views::chunk_by([](const Seam_side& a, const Seam_side& b) static { return a.ends == b.ends && a.places == b.places; }), [&](const auto& joined) {
        std::ranges::for_each(joined, [&](const Seam_side& side) { sets.join(joined.front().triangle, side.triangle); });
        borders.append_range(joined | std::views::take(std::ranges::size(joined) == 1U ? 1 : 0) | std::views::transform([](const Seam_side& side) static { return 3U * side.triangle + side.corner; }));
    });
    std::vector<std::uint32_t> numbers(count, 0U);
    std::uint32_t charts{};
    std::ranges::for_each(std::views::indices(count) | std::views::filter(shown), [&](std::uint32_t triangle) {
        const auto root = sets.root(triangle);
        charts += root == triangle ? 1U : 0U;
        numbers[triangle] = root == triangle ? charts : numbers[root];
    });
    return {.numbers = std::move(numbers), .borders = std::move(borders)};
}

// --- [SPACING]

auto typical(std::vector<Spacing> spacings) -> float {
    std::ranges::sort(spacings, {}, &Spacing::pitch);
    const auto whole = std::ranges::fold_left(spacings | std::views::transform(&Spacing::texels), 0.0, std::plus{});

    struct Middle {
        float pitch;
        double below;
    };

    return std::ranges::fold_left(spacings, Middle{}, [&](const Middle& held, const Spacing& next) {
        return Middle{.pitch = held.below < 0.5 * whole ? next.pitch : held.pitch, .below = held.below + static_cast<double>(next.texels)};
    }).pitch;
}

auto laid(const std::shared_ptr<const Shape>& shape, const mesh_raster& raster) -> std::unique_ptr<mesh_atlas> {
    auto [numbers, borders] = numbered(*shape, raster.slot);
    auto atlas = std::make_unique<mesh_atlas>(mesh_atlas{
        .shape = shape,
        .raster = raster,
        .charts = std::move(numbers),
        .drawn = {},
        .starts = {},
        .borders = std::move(borders),
        .pitch = 0.0F,
        .crossings = std::make_unique<Deferred<std::vector<Crossing>>>()
    });
    const auto bands = (raster.height + band_rows - 1U) / band_rows;
    const auto count = atlas->charts.size();
    std::vector<Span> spans(count);
    std::vector<Spacing> spacings(count);
    each(count, sites_per_task, {}, [&](std::size_t index) {
        const auto triangle = static_cast<std::uint32_t>(index);
        const auto corners = atlas->texels(triangle);
        const Eigen::Vector2f low = corners.rowwise().minCoeff();
        const Eigen::Vector2f high = corners.rowwise().maxCoeff();
        const bool seen =
            atlas->charts[index] != 0U && corners.allFinite() && low.x() < static_cast<float>(raster.width) && high.x() > 0.0F && low.y() < static_cast<float>(raster.height) && high.y() > 0.0F;
        const auto row = [&](float edge) { return static_cast<std::uint32_t>(std::clamp(edge, 0.0F, static_cast<float>(raster.height - 1U))) / band_rows; };
        const float texels = 0.5F * std::abs((Eigen::Matrix2f{} << corners.col(1) - corners.col(0), corners.col(2) - corners.col(0)).finished().determinant());
        const float area = 0.5F * atlas->shape->face(triangle).norm();
        spans[index] = seen ? Span{.first = row(low.y()), .last = row(high.y()) + 1U} : Span{};
        spacings[index] = seen && texels > 0.0F && std::isfinite(area) ? Spacing{.pitch = std::sqrt(area / texels), .texels = texels} : Spacing{};
    });
    atlas->pitch = typical(std::move(spacings));
    atlas->starts.assign(bands + 1UZ, 0UZ);
    std::ranges::for_each(spans, [&](const Span& span) { std::ranges::for_each(std::views::iota(span.first, span.last), [&](std::uint32_t band) { ++atlas->starts[band + 1UZ]; }); });
    std::partial_sum(atlas->starts.begin(), atlas->starts.end(), atlas->starts.begin());
    atlas->drawn.resize(atlas->starts.back());
    std::vector<std::size_t> filled(atlas->starts.begin(), std::ranges::prev(atlas->starts.end()));
    std::ranges::for_each(std::views::zip(std::views::indices(static_cast<std::uint32_t>(count)), spans), [&](const auto& entry) {
        const auto& [triangle, span] = entry;
        std::ranges::for_each(std::views::iota(span.first, span.last), [&](std::uint32_t band) { atlas->drawn[filled[band]++] = triangle; });
    });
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

}

}

auto mesh_atlas::texels(std::uint32_t triangle) const -> Eigen::Matrix<float, 2, 3> {
    const auto& coordinates = shape->coordinates;
    const auto place = [&](std::size_t corner) {
        const auto& held = coordinates[3UZ * triangle + corner];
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

auto mesh_atlas::sites(const mesh_window& window, std::uint32_t body, std::span<mesh_site> sites, std::span<std::uint32_t> numbers) const -> mesh_status {
    const auto first_band = window.y / geometry::meshes::band_rows;
    const auto bands = window.height > 0U ? (window.y + window.height - 1U) / geometry::meshes::band_rows + 1U - first_band : 0U;
    return geometry::meshes::each(bands, 1UZ, {}, [&](std::size_t offset) {
        const auto band = first_band + static_cast<std::uint32_t>(offset);
        const auto top = std::max(window.y, band * geometry::meshes::band_rows);
        const auto bottom = std::min(window.y + window.height, (band + 1U) * geometry::meshes::band_rows);
        const auto place = [&](std::uint32_t x, std::uint32_t y) { return std::size_t{y - window.y} * window.width + (x - window.x); };
        std::vector<float> best(std::size_t{bottom - top} * window.width, 0.0F);
        std::ranges::fill(sites.subspan(place(window.x, top), best.size()), mesh_site{.body = geometry::meshes::absent, .triangle = 0U, .weights = {}, .coverage = 0.0F});
        std::ranges::fill(numbers.subspan(std::min(numbers.size(), place(window.x, top)), std::min(numbers.size(), best.size())), 0U);

        std::ranges::for_each(std::span{drawn}.subspan(starts[band], starts[band + 1UZ] - starts[band]), [&](std::uint32_t triangle) {
            const auto corners = texels(triangle);
            const Eigen::Vector2f low = corners.rowwise().minCoeff();
            const Eigen::Vector2f high = corners.rowwise().maxCoeff();
            const auto clipped = [](float edge, std::uint32_t least, std::uint32_t most) static {
                return static_cast<std::uint32_t>(std::clamp(edge, static_cast<float>(least), static_cast<float>(most)));
            };
            const auto columns = std::views::iota(clipped(std::floor(low.x()), window.x, window.x + window.width), clipped(std::ceil(high.x()), window.x, window.x + window.width));
            const auto rows = std::views::iota(clipped(std::floor(low.y()), top, bottom), clipped(std::ceil(high.y()), top, bottom));
            const Eigen::Vector2f across = corners.col(1) - corners.col(0);
            const Eigen::Vector2f down = corners.col(2) - corners.col(0);
            const float doubled = across.x() * down.y() - across.y() * down.x();
            const Eigen::Vector2f second = Eigen::Vector2f{down.y(), -down.x()} / doubled;
            const Eigen::Vector2f third = Eigen::Vector2f{-across.y(), across.x()} / doubled;
            const Eigen::Vector3f margin = 0.5F * Eigen::Vector3f{(second + third).cwiseAbs().sum(), second.cwiseAbs().sum(), third.cwiseAbs().sum()};
            const auto draw = [&](std::uint32_t x, std::uint32_t y) {
                const Eigen::Vector2f corner{static_cast<float>(x), static_cast<float>(y)};
                const Eigen::Vector2f center = corner + Eigen::Vector2f::Constant(0.5F) - corners.col(0);
                const Eigen::Vector3f weights{1.0F - center.dot(second) - center.dot(third), center.dot(second), center.dot(third)};
                const float area = ((weights - margin).array() >= 0.0F).all() ? 1.0F : ((weights + margin).array() <= 0.0F).any() ? 0.0F : geometry::meshes::covered(corners.colwise() - corner);
                const float claim = weights.minCoeff() >= 0.0F ? 2.0F : area;
                const auto at = place(x, y);
                auto& held = best[at - place(window.x, top)];
                auto& site = sites[at];
                const bool nearer = claim > held;
                const Eigen::Vector3f inner = nearer ? geometry::meshes::inner_weights(corners, weights) : weights;
                site = {
                    .body = nearer ? body : site.body,
                    .triangle = nearer ? triangle : site.triangle,
                    .weights = nearer ? packed_float2{.x = inner.y(), .y = inner.z()} : site.weights,
                    .coverage = std::min(1.0F, site.coverage + area)
                };
                held = std::max(held, claim);
                std::ranges::for_each(numbers.subspan(std::min(numbers.size(), at)) | std::views::take(nearer ? 1 : 0), [&](std::uint32_t& number) { number = charts[triangle]; });
            };
            std::ranges::for_each(doubled != 0.0F ? rows : std::views::iota(top, top), [&](std::uint32_t y) { std::ranges::for_each(columns, [&](std::uint32_t x) { draw(x, y); }); });
        });
    });
}

auto mesh_atlas::traced(const mesh_window& window, std::uint32_t reach, std::span<mesh_continuation> continuations) const -> mesh_status {
    constexpr std::uint32_t most_crossings = 256U;
    constexpr auto nowhere = std::numeric_limits<float>::max();
    constexpr mesh_continuation nothing{.texel = {.x = nowhere, .y = nowhere}, .right = {}, .down = {}, .mutual = 0U};
    const auto count = std::size_t{window.width} * window.height;
    std::vector<mesh_site> held(count);
    const auto placed = sites(window, 0U, held, {});
    const auto across = [&](std::uint32_t triangle, const Eigen::Vector3f& weights, const Eigen::Vector2f& center) -> mesh_continuation {
        const auto corners = texels(triangle);
        const auto metric = steps(triangle);
        const Eigen::Vector3f away = metric * (center - corners * weights);
        const auto end =
            geometry::meshes::walked(*shape, {.triangle = triangle, .weights = weights, .heading = away.stableNormalized(), .axes = metric, .left = away.norm(), .crossings = most_crossings});
        const auto there = steps(end.triangle);
        const Eigen::Matrix2f turn = (there.transpose() * there).inverse() * there.transpose() * end.axes;
        const Eigen::Vector2f texel = texels(end.triangle) * end.weights;
        const bool found = end.left <= 0.0F && end.triangle != triangle && charts[end.triangle] != 0U && turn.allFinite();
        return found ? mesh_continuation{.texel = {.x = texel.x(), .y = texel.y()}, .right = {.x = turn(0, 0), .y = turn(1, 0)}, .down = {.x = turn(0, 1), .y = turn(1, 1)}, .mutual = 0U} : nothing;
    };
    const auto limit = static_cast<float>(reach);
    const Eigen::Vector2f low = Eigen::Vector2f{static_cast<float>(window.x), static_cast<float>(window.y)} - Eigen::Vector2f::Constant(limit);
    const Eigen::Vector2f high = Eigen::Vector2f{static_cast<float>(window.x + window.width), static_cast<float>(window.y + window.height)} + Eigen::Vector2f::Constant(limit);
    const auto end_of = [](std::uint32_t border) static { return (border % 3U + 1U) % 3U; };
    const auto close = borders | std::views::filter([&](std::uint32_t border) {
        const auto corners = texels(border / 3U);
        const Eigen::Vector2f start = corners.col(border % 3U);
        const Eigen::Vector2f end = corners.col(end_of(border));
        return (start.cwiseMin(end).array() < high.array()).all() && (start.cwiseMax(end).array() > low.array()).all();
    }) | std::ranges::to<std::vector>();
    const auto row = [&](std::size_t offset) {
        const float middle = static_cast<float>(window.y + offset) + 0.5F;
        std::vector<geometry::meshes::Beside> nearest(window.width, {.distance = limit, .border = geometry::meshes::absent, .share = 0.0F});
        auto near = close | std::views::filter([&](std::uint32_t border) {
            const auto corners = texels(border / 3U);
            const auto [first, last] = std::minmax({corners(1, border % 3U), corners(1, end_of(border))});
            return first - limit <= middle && last + limit >= middle;
        });
        std::ranges::for_each(near, [&](std::uint32_t border) {
            const auto corners = texels(border / 3U);
            const Eigen::Vector2f start = corners.col(border % 3U);
            const Eigen::Vector2f side = corners.col(end_of(border)) - start;
            const float length = side.squaredNorm();
            const auto column = [&](float edge) { return static_cast<std::uint32_t>(std::clamp(edge - static_cast<float>(window.x), 0.0F, static_cast<float>(window.width))); };
            const auto from = column(std::floor(std::min(start.x(), start.x() + side.x()) - limit));
            const auto to = column(std::ceil(std::max(start.x(), start.x() + side.x()) + limit));
            std::ranges::for_each(std::views::iota(from, to), [&](std::uint32_t index) {
                const Eigen::Vector2f center{static_cast<float>(window.x + index) + 0.5F, middle};
                const float share = length > 0.0F ? std::clamp(side.dot(center - start) / length, 0.0F, 1.0F) : 0.0F;
                const geometry::meshes::Beside found{.distance = (start + share * side - center).norm(), .border = border, .share = share};
                nearest[index] = found.distance < nearest[index].distance ? found : nearest[index];
            });
        });
        std::ranges::for_each(std::views::indices(window.width), [&](std::uint32_t column) {
            const Eigen::Vector2f center{static_cast<float>(window.x + column) + 0.5F, middle};
            const auto& site = held[offset * window.width + column];
            const auto& beside = nearest[column];
            const auto own = [&] { return (texels(site.triangle) * Eigen::Vector3f{1.0F - site.weights.x - site.weights.y, site.weights.x, site.weights.y} - center).norm() < 1.0e-2F; };
            const auto outside = [&] {
                const Eigen::Vector3f weights = (1.0F - beside.share) * Eigen::Vector3f::Unit(beside.border % 3U) + beside.share * Eigen::Vector3f::Unit(end_of(beside.border));
                return across(beside.border / 3U, weights, center);
            };
            continuations[offset * window.width + column] =
                site.body != geometry::meshes::absent && own()
                    ? mesh_continuation{.texel = {.x = center.x(), .y = center.y()}, .right = {.x = 1.0F, .y = 0.0F}, .down = {.x = 0.0F, .y = 1.0F}, .mutual = 0U}
                : beside.border != geometry::meshes::absent ? outside()
                                                            : nothing;
        });
    };
    return placed == mesh_status_done ? geometry::meshes::each(window.height, 1UZ, {}, row) : placed;
}

auto mesh_atlas::landing(const mesh_continuation& continuation) const -> std::optional<std::size_t> {
    const auto& texel = continuation.texel;
    const bool inside = texel.x >= 0.0F && texel.x < static_cast<float>(raster.width) && texel.y >= 0.0F && texel.y < static_cast<float>(raster.height);
    return inside ? std::optional{static_cast<std::size_t>(texel.y) * raster.width + static_cast<std::size_t>(texel.x)} : std::nullopt;
}

auto mesh_atlas::border_crossings() const -> std::vector<geometry::meshes::Crossing> {
    constexpr std::uint32_t nearest_ring = 2U;
    const auto bands = (raster.height + geometry::meshes::band_rows - 1U) / geometry::meshes::band_rows;
    return std::views::indices(bands)
           | std::views::transform([&](std::uint32_t band) {
                 const auto top = band * geometry::meshes::band_rows;
                 const mesh_window window{.x = 0U, .y = top, .width = raster.width, .height = std::min(geometry::meshes::band_rows, raster.height - top)};
                 std::vector<mesh_continuation> found(std::size_t{window.width} * window.height);
                 const bool made = traced(window, nearest_ring, found) == mesh_status_done;
                 const auto first = std::size_t{top} * raster.width;
                 const auto crossing = [&](std::size_t index) {
                     return landing(found[index]).and_then([&](std::size_t to) {
                         return to != first + index ? std::optional{geometry::meshes::Crossing{.from = first + index, .to = to}} : std::nullopt;
                     });
                 };
                 return std::views::indices(made ? found.size() : 0UZ) | std::views::transform(crossing) | std::views::join | std::ranges::to<std::vector>();
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto mesh_atlas::continued(const mesh_window& window, std::uint32_t reach, std::span<mesh_continuation> continuations) const -> mesh_status {
    const auto& ring = crossings->get([this] { return border_crossings(); });
    const auto width = static_cast<std::ptrdiff_t>(raster.width);
    const auto height = static_cast<std::ptrdiff_t>(raster.height);
    const auto beside = [&](std::size_t texel, std::uint32_t bit) -> std::optional<std::size_t> {
        constexpr auto middle = 4;
        const auto step = static_cast<std::ptrdiff_t>(bit) + (bit >= middle ? 1 : 0);
        const auto x = static_cast<std::ptrdiff_t>(texel) % width + step % 3 - 1;
        const auto y = static_cast<std::ptrdiff_t>(texel) / width + step / 3 - 1;
        return x >= 0 && x < width && y >= 0 && y < height ? std::optional{static_cast<std::size_t>(y * width + x)} : std::nullopt;
    };
    const auto leads_to = [&](std::size_t from, std::size_t to) {
        const auto found = std::ranges::lower_bound(ring, from, {}, &geometry::meshes::Crossing::from);
        return found != ring.end() && found->from == from && found->to == to;
    };
    const auto pair = [&](std::size_t index) {
        auto& held = continuations[index];
        const auto here = (window.y + index / window.width) * raster.width + window.x + index % window.width;
        const auto there = landing(held);
        const auto returned = [&](std::uint32_t bit) {
            return beside(here, bit)
                .transform([&](std::size_t neighbor) {
                    return std::ranges::any_of(
                        std::views::indices(8U), [&](std::uint32_t back) { return beside(*there, back).transform([&](std::size_t outside) { return leads_to(outside, neighbor); }).value_or(false); });
                })
                .value_or(false);
        };
        held.mutual = !there || *there == here
                          ? 0U
                          : std::ranges::fold_left(std::views::indices(8U) | std::views::filter(returned), 0U, [](std::uint32_t mask, std::uint32_t bit) static { return mask | (1U << bit); });
    };
    const auto made = traced(window, reach, continuations);
    return made == mesh_status_done ? geometry::meshes::each(continuations.size(), geometry::meshes::sites_per_task, {}, pair) : made;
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
        const auto& raster = atlas->raster;
        const auto count = std::size_t{window->width} * window->height;
        const auto rows = geometry::meshes::elements(sites, count);
        const auto numbers = geometry::meshes::wanted(charts, count);
        const bool inside = window->x <= raster.width && window->width <= raster.width - window->x && window->y <= raster.height && window->height <= raster.height - window->y;
        return rows && inside ? atlas->sites(*window, body, *rows, numbers) : mesh_status_invalid;
    });
}

extern "C" mesh_status mesh_atlas_continue(const mesh_atlas* atlas, const mesh_window* window, uint32_t reach, mesh_continuation* _Nullable continuations) noexcept {
    return geometry::meshes::boundary([&] {
        const auto& raster = atlas->raster;
        const auto rows = geometry::meshes::elements(continuations, std::size_t{window->width} * window->height);
        const bool inside = window->x <= raster.width && window->width <= raster.width - window->x && window->y <= raster.height && window->height <= raster.height - window->y;
        return rows && inside ? atlas->continued(*window, reach, *rows) : mesh_status_invalid;
    });
}

extern "C" void mesh_atlas_destroy(mesh_atlas* _Nullable atlas) noexcept { const std::unique_ptr<mesh_atlas> owned{atlas}; }
