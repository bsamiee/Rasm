#include "glyphs.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "paths.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Point {
    float x{};
    float y{};

    static auto of(const packed_float2& held) -> Point { return {held.x, held.y}; }

    auto packed() const -> packed_float2 { return {x, y}; }

    friend auto operator+(Point a, Point b) -> Point { return {a.x + b.x, a.y + b.y}; }

    friend auto operator-(Point a, Point b) -> Point { return {a.x - b.x, a.y - b.y}; }

    friend auto operator*(float scale, Point a) -> Point { return {scale * a.x, scale * a.y}; }

    friend auto operator==(Point a, Point b) -> bool { return std::is_eq(a.x <=> b.x) && std::is_eq(a.y <=> b.y); }

    auto wedge(Point other) const -> float { return x * other.y - y * other.x; }

    auto lowest(Point other) const -> Point { return {std::min(x, other.x), std::min(y, other.y)}; }

    auto highest(Point other) const -> Point { return {std::max(x, other.x), std::max(y, other.y)}; }
};

auto mixed(Point from, Point to, float share) -> Point { return {std::lerp(from.x, to.x, share), std::lerp(from.y, to.y, share)}; }

struct Arc {
    Point start;
    Point control;
    Point end;

    auto area() const -> float { return (2.0F * start.wedge(control) + 2.0F * control.wedge(end) + start.wedge(end)) / 6.0F; }

    auto reversed() const -> Arc { return {.start = end, .control = control, .end = start}; }

    auto leaving() const -> Point { return (start == control ? end : control) - start; }

    auto part(float from, float to) const -> Arc {
        const auto at = [this](float share) { return mixed(mixed(start, control, share), mixed(control, end, share), share); };
        return {.start = at(from), .control = mixed(mixed(start, control, from), mixed(control, end, from), to), .end = at(to)};
    }

    auto monotone() const -> std::vector<Arc> {
        const auto turn = [](float first, float middle, float last) static {
            const auto bend = first - 2.0F * middle + last;
            return bend == 0.0F ? 0.0F : std::clamp((first - middle) / bend, 0.0F, 1.0F);
        };
        std::array cuts{0.0F, turn(start.x, control.x, end.x), turn(start.y, control.y, end.y), 1.0F};
        std::ranges::sort(cuts);
        return cuts | std::views::adjacent<2> | std::views::filter([](const auto& range) static { return std::get<0>(range) < std::get<1>(range); }) | std::views::transform([this](const auto& range) {
            auto held = part(std::get<0>(range), std::get<1>(range));
            held.control = held.control.highest(held.start.lowest(held.end)).lowest(held.start.highest(held.end));
            return held;
        }) | std::ranges::to<std::vector>();
    }
};

struct Weighted {
    Point scaled;
    float weight;

    auto placed() const -> Point { return (1.0F / weight) * scaled; }

    auto toward(Weighted other, float share) const -> Weighted { return {.scaled = mixed(scaled, other.scaled, share), .weight = std::lerp(weight, other.weight, share)}; }
};

struct Hull {
    Point low;
    Point high;

    static auto of(const vector_glyph_curve& curve) -> Hull {
        const auto start = Point::of(curve.start);
        const auto end = Point::of(curve.end);
        return {.low = start.lowest(end), .high = start.highest(end)};
    }

    auto joined(const Hull& other) const -> Hull { return {.low = low.lowest(other.low), .high = high.highest(other.high)}; }
};

struct Prepared_outline {
    std::vector<vector_glyph_curve> curves{};
    std::vector<vector_glyph_band> bands{};
    std::vector<std::uint32_t> entries{};
    packed_float4 bounds{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang unsafe_buffer_usage begin

template <typename Item>
auto records(Item* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::span<Item> {
    return {first, first != nullptr ? count : 0UZ};
}

template <typename Item, typename Held>
auto beyond(std::span<Held> held, std::size_t count) noexcept -> std::span<Item> {
    return {static_cast<Item*>(__builtin_assume_aligned(held.data() + held.size(), alignof(Item))), count};
}

#pragma clang unsafe_buffer_usage end

auto quadratics(const vector_curve& curve, float tolerance) -> std::vector<Arc> {
    const std::array corners{Point::of(curve.start), Point::of(curve.start_control), Point::of(curve.end_control), Point::of(curve.end)};
    const std::array weighted{
        Weighted{.scaled = corners[0], .weight = 1.0F},
        Weighted{.scaled = curve.weight * corners[1], .weight = curve.weight},
        Weighted{.scaled = curve.weight * corners[2], .weight = curve.weight},
        Weighted{.scaled = corners[3], .weight = 1.0F}
    };
    constexpr auto most_pieces = 64.0F;
    constexpr auto least_rational_pieces = 4.0F;
    const auto swerve = corners[3] - 3.0F * corners[2] + 3.0F * corners[1] - corners[0];
    const auto error = std::numbers::sqrt3_v<float> / 36.0F * std::hypot(swerve.x, swerve.y);
    const auto wanted = error > 0.0F ? std::ceil(std::cbrt(error / tolerance)) : 1.0F;
    const auto pieces = static_cast<std::uint32_t>(std::clamp(wanted, curve.weight == 1.0F ? 1.0F : least_rational_pieces, most_pieces));
    const auto blossom = [&](float a, float b, float c) {
        const std::array first{weighted[0].toward(weighted[1], a), weighted[1].toward(weighted[2], a), weighted[2].toward(weighted[3], a)};
        return first[0].toward(first[1], b).toward(first[1].toward(first[2], b), c).placed();
    };
    return std::views::indices(pieces) | std::views::transform([&](std::uint32_t piece) {
        const auto from = static_cast<float>(piece) / static_cast<float>(pieces);
        const auto to = static_cast<float>(piece + 1U) / static_cast<float>(pieces);
        const auto start = piece == 0U ? corners[0] : blossom(from, from, from);
        const auto end = piece + 1U == pieces ? corners[3] : blossom(to, to, to);
        return Arc{.start = start, .control = 0.25F * (3.0F * (blossom(from, from, to) + blossom(from, to, to)) - start - end), .end = end};
    }) | std::ranges::to<std::vector>();
}

auto closed(std::span<const vector_curve> curves, float tolerance) -> std::vector<Arc> {
    auto arcs = curves | std::views::transform([tolerance](const vector_curve& curve) { return quadratics(curve, tolerance); }) | std::views::join | std::views::filter([](const Arc& arc) static {
        return arc.start != arc.end || arc.start != arc.control;
    }) | std::ranges::to<std::vector>();
    const bool open = !arcs.empty() && arcs.back().end != arcs.front().start;
    arcs.append_range(open ? std::optional{Arc{.start = arcs.back().end, .control = mixed(arcs.back().end, arcs.front().start, 0.5F), .end = arcs.front().start}} : std::nullopt);
    return arcs;
}

auto banded(Prepared_outline& outline, const Hull& hull) -> void {
    constexpr auto curves_a_band = 8UZ;
    const auto count = std::clamp(outline.curves.size() / curves_a_band, 1UZ, std::size_t{vector_glyph_most_bands});
    const auto edge = [&](std::size_t band) { return std::lerp(hull.low.y, hull.high.y, static_cast<float>(band) / static_cast<float>(count)); };
    std::ranges::for_each(std::views::indices(count), [&](std::size_t band) {
        const auto first = static_cast<std::uint32_t>(outline.entries.size());
        const auto bottom = edge(band);
        const auto top = edge(band + 1UZ);
        const auto rows = [&](std::uint32_t index) { return std::minmax({outline.curves[index].start.y, outline.curves[index].end.y}); };
        const auto crossing = [&](std::uint32_t index) { return rows(index).second >= bottom && rows(index).first <= top; };
        const auto entry = [&](std::uint32_t index) { return index | (band > 0UZ && rows(index).first <= bottom ? +vector_glyph_entry_continued : 0U); };
        outline.entries.append_range(std::views::indices(static_cast<std::uint32_t>(outline.curves.size())) | std::views::filter(crossing) | std::views::transform(entry));
        outline.bands.push_back({.first = first, .end = static_cast<std::uint32_t>(outline.entries.size())});
    });
}

auto prepared(std::span<const vector_curve> curves, std::span<const vector_contour> contours, float tolerance) -> Prepared_outline {
    auto drawn =
        contours | std::views::transform([&](const vector_contour& contour) { return closed(curves.subspan(contour.first_curve, contour.curve_count), tolerance); }) | std::ranges::to<std::vector>();
    const auto area = std::ranges::fold_left(drawn | std::views::join | std::views::transform(&Arc::area), 0.0F, std::plus{});
    Prepared_outline outline{};
    std::ranges::for_each(drawn, [&](const std::vector<Arc>& contour) {
        const auto ordered = area < 0.0F ? contour | std::views::reverse | std::views::transform(&Arc::reversed) | std::ranges::to<std::vector>() : contour;
        const auto pieces = ordered | std::views::transform(&Arc::monotone) | std::views::join | std::ranges::to<std::vector>();
        outline.curves.append_range(std::views::indices(pieces.size()) | std::views::transform([&](std::size_t at) {
            const auto& piece = pieces[at];
            return vector_glyph_curve{.start = piece.start.packed(), .control = piece.control.packed(), .end = piece.end.packed(), .following = pieces[(at + 1UZ) % pieces.size()].leaving().packed()};
        }));
    });
    std::ranges::sort(outline.curves, std::ranges::less{}, [](const vector_glyph_curve& curve) static { return std::min(curve.start.x, curve.end.x); });
    const auto hull = std::ranges::fold_left_first(outline.curves | std::views::transform(Hull::of), [](const Hull& held, const Hull& other) static { return held.joined(other); });
    std::ranges::for_each(hull, [&](const Hull& held) {
        outline.bounds = {held.low.x, held.low.y, held.high.x - held.low.x, held.high.y - held.low.y};
        banded(outline, held);
    });
    return outline;
}

}

size_t vector_glyph_set_write(const vector_curve* _Nullable const curves,
    const vector_contour* _Nullable const contours,
    const uint32_t* _Nullable const contour_counts,
    const uint32_t outline_count,
    const float tolerance,
    vector_glyph_set* _Nullable const set,
    const size_t size) noexcept {
    const auto counts = records(contour_counts, outline_count);
    const auto listed = std::ranges::fold_left(counts, 0UZ, std::plus{});
    const auto drawn = records(contours, listed);
    const auto taken =
        std::ranges::fold_left(drawn, 0UZ, [](std::size_t held, const vector_contour& contour) static { return std::max(held, std::size_t{contour.first_curve} + contour.curve_count); });
    const auto held = records(curves, taken);
    std::vector<Prepared_outline> outlines;
    outlines.reserve(counts.size());
    std::ranges::for_each(counts, [&, first = 0UZ](std::uint32_t count) mutable {
        outlines.push_back(prepared(held, drawn.subspan(first, count), tolerance));
        first += count;
    });
    const auto total = [&](auto member) { return std::ranges::fold_left(outlines, 0UZ, [member](std::size_t sum, const Prepared_outline& outline) { return sum + (outline.*member).size(); }); };
    const auto curve_count = total(&Prepared_outline::curves);
    const auto band_count = total(&Prepared_outline::bands);
    const auto entry_count = total(&Prepared_outline::entries);
    const auto needed = sizeof(vector_glyph_set) + outlines.size() * sizeof(vector_glyph_outline) + curve_count * sizeof(vector_glyph_curve) + band_count * sizeof(vector_glyph_band)
                        + entry_count * sizeof(std::uint32_t);
    const auto write = [&](vector_glyph_set& target) {
        target = {
            .outline_count = outline_count,
            .curve_count = static_cast<std::uint32_t>(curve_count),
            .band_count = static_cast<std::uint32_t>(band_count),
            .entry_count = static_cast<std::uint32_t>(entry_count),
        };
        const auto headers = beyond<vector_glyph_outline>(std::span{&target, 1UZ}, outlines.size());
        const auto curve_rows = beyond<vector_glyph_curve>(headers, curve_count);
        const auto band_rows = beyond<vector_glyph_band>(curve_rows, band_count);
        const auto entry_rows = beyond<std::uint32_t>(band_rows, entry_count);
        std::ranges::transform(outlines, headers.begin(), [&, first_curve = 0U, first_band = 0U, first_entry = 0U](const Prepared_outline& outline) mutable {
            const vector_glyph_outline header{.bounds = outline.bounds, .first_band = first_band, .band_count = static_cast<std::uint32_t>(outline.bands.size())};
            std::ranges::copy(outline.curves, curve_rows.subspan(first_curve).begin());
            std::ranges::transform(outline.bands, band_rows.subspan(first_band).begin(), [first_entry](const vector_glyph_band& band) {
                return vector_glyph_band{.first = band.first + first_entry, .end = band.end + first_entry};
            });
            std::ranges::transform(outline.entries, entry_rows.subspan(first_entry).begin(), [first_curve](std::uint32_t entry) { return entry + first_curve; });
            first_curve += static_cast<std::uint32_t>(outline.curves.size());
            first_band += static_cast<std::uint32_t>(outline.bands.size());
            first_entry += static_cast<std::uint32_t>(outline.entries.size());
            return header;
        });
    };
    std::ranges::for_each(records(set, size >= needed ? 1UZ : 0UZ), write);
    return needed;
}
