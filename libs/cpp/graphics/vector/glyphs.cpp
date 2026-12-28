#include "glyphs.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/vectors.h"
#include "paths.h"
#include "paths.hpp"

namespace graphics::vector {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Glyph_set {
    std::vector<vector_glyph_outline> outlines{};
    std::vector<vector_glyph_curve> curves{};
    std::vector<vector_glyph_band> bands{};
    std::vector<std::uint32_t> entries{};

    auto add(std::span<const vector_curve> stated, std::span<const vector_contour> contours, double tolerance) -> void {
        const auto drawn = contours
                           | std::views::transform([&](const vector_contour& contour) { return closed_pieces(stated.subspan(contour.first_curve, contour.curve_count), tolerance); })
                           | std::ranges::to<std::vector>();
        const auto wedge = [](simd_double2 a, simd_double2 b) static { return a.x * b.y - a.y * b.x; };
        const auto area = std::ranges::fold_left(drawn | std::views::join, 0.0, [&](double sum, const Quadratic& piece) {
            return sum + 2 * wedge(piece.start, piece.control) + 2 * wedge(piece.control, piece.end) + wedge(piece.start, piece.end);
        });
        const auto first = curves.size();
        std::ranges::for_each(drawn, [&](const std::vector<Quadratic>& contour) {
            const auto count = contour.size();
            const auto piece = [&](std::size_t at) { return area < 0 ? contour[count - 1UZ - at % count].reversed() : contour[at % count]; };
            curves.append_range(std::views::indices(count) | std::views::transform([&](std::size_t at) {
                const auto own = piece(at);
                const auto next = piece(at + 1UZ);
                const auto leaving = (met(next.start, next.control) ? next.end : next.control) - next.start;
                return vector_glyph_curve{.start = packed(own.start), .control = packed(own.control), .end = packed(own.end), .following = packed(leaving)};
            }));
        });
        const auto own = std::span{curves}.subspan(first);
        std::ranges::sort(own, std::ranges::less{}, [](const vector_glyph_curve& curve) static { return std::min(curve.start.x, curve.end.x); });
        const simd_float2 none{std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity()};
        const auto low =
            std::ranges::fold_left(own, none, [](simd_float2 held, const vector_glyph_curve& curve) static { return simd_min(held, simd_min(simd_float2(curve.start), simd_float2(curve.end))); });
        const auto high =
            std::ranges::fold_left(own, -none, [](simd_float2 held, const vector_glyph_curve& curve) static { return simd_max(held, simd_max(simd_float2(curve.start), simd_float2(curve.end))); });
        const auto count = own.empty() ? 0UZ : std::clamp(own.size() / 8UZ, 1UZ, std::size_t{vector_glyph_most_bands});
        const auto bounds = own.empty() ? packed_float4{0, 0, 0, 0} : packed_float4{low.x, low.y, high.x - low.x, high.y - low.y};
        outlines.push_back({.bounds = bounds, .first_band = static_cast<std::uint32_t>(bands.size()), .band_count = static_cast<std::uint32_t>(count)});
        const auto edge = [&](std::size_t band) { return std::lerp(low.y, high.y, static_cast<float>(band) / static_cast<float>(count)); };
        std::ranges::for_each(std::views::indices(count), [&](std::size_t band) {
            const auto opened = static_cast<std::uint32_t>(entries.size());
            const auto bottom = edge(band);
            const auto top = edge(band + 1UZ);
            const auto rows = [&](std::uint32_t index) { return std::minmax({curves[index].start.y, curves[index].end.y}); };
            const auto crossing = [&](std::uint32_t index) { return rows(index).second >= bottom && rows(index).first <= top; };
            const auto entry = [&](std::uint32_t index) { return index | (band > 0UZ && rows(index).first <= bottom ? +vector_glyph_entry_continued : 0U); };
            entries.append_range(std::views::iota(static_cast<std::uint32_t>(first), static_cast<std::uint32_t>(curves.size())) | std::views::filter(crossing) | std::views::transform(entry));
            bands.push_back({.first = opened, .end = static_cast<std::uint32_t>(entries.size())});
        });
    }

    auto write(std::span<std::byte> room) const -> std::size_t {
        const auto count = [](const auto& rows) static { return static_cast<std::uint32_t>(rows.size()); };
        const vector_glyph_set header{.outline_count = count(outlines), .curve_count = count(curves), .band_count = count(bands), .entry_count = count(entries)};
        const std::array parts{
            std::as_bytes(std::span{&header, 1UZ}), std::as_bytes(std::span{outlines}), std::as_bytes(std::span{curves}), std::as_bytes(std::span{bands}), std::as_bytes(std::span{entries})
        };
        const auto needed = std::ranges::fold_left(parts, 0UZ, [](std::size_t sum, std::span<const std::byte> part) static { return sum + part.size(); });
        std::ranges::for_each(std::span{parts}.first(needed <= room.size() ? parts.size() : 0UZ), [&, used = 0UZ](std::span<const std::byte> part) mutable {
            std::ranges::copy(part, room.subspan(used).begin());
            used += part.size();
        });
        return needed;
    }
};

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

size_t vector_glyph_set_write(const vector_curve* _Nullable const curves,
    const vector_contour* _Nullable const contours,
    const uint32_t* _Nullable const contour_counts,
    const uint32_t outline_count,
    const float tolerance,
    void* _Nullable const storage,
    const size_t size) noexcept {
    using data::outcomes::borrowed;
    const auto counts = borrowed(contour_counts, outline_count);
    const auto drawn = borrowed(contours, std::ranges::fold_left(counts, 0UZ, std::plus{}));
    const auto taken =
        std::ranges::fold_left(drawn, 0UZ, [](std::size_t most, const vector_contour& contour) static { return std::max(most, std::size_t{contour.first_curve} + contour.curve_count); });
    graphics::vector::Glyph_set set{};
    std::ranges::for_each(counts, [&, first = 0UZ](std::uint32_t count) mutable {
        set.add(borrowed(curves, taken), drawn.subspan(first, count), double{tolerance});
        first += count;
    });
    return set.write(std::views::counted(static_cast<std::byte*>(storage), storage != nullptr ? static_cast<std::ptrdiff_t>(size) : 0));
}
