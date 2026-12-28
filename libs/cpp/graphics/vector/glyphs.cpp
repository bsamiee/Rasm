#include "glyphs.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "drawings.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/vectors.h"
#include "outlines.h"
#include "paths.h"
#include "paths.hxx"

namespace graphics::vector {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Glyph_set {
    std::vector<vector_glyph_outline> outlines{};
    std::vector<vector_glyph_curve> curves{};
    std::vector<vector_glyph_band> bands{};
    std::vector<std::uint32_t> entries{};

    auto add(std::span<const vector_curve> stated, std::span<const vector_contour> contours, double flatness) -> void {
        const auto drawn = contours
                           | std::views::transform([&](const vector_contour& contour) { return closed_pieces(stated.subspan(contour.first_curve, contour.curve_count), flatness); })
                           | std::ranges::to<std::vector>();
        const auto wedge = [](simd_double2 one, simd_double2 other) static { return one.x * other.y - one.y * other.x; };
        const auto area = std::ranges::fold_left(drawn | std::views::join, 0.0, [&](double sum, const Quadratic& piece) {
            return sum + 2 * wedge(piece.start, piece.control) + 2 * wedge(piece.control, piece.end) + wedge(piece.start, piece.end);
        });
        const auto first = curves.size();
        std::ranges::for_each(drawn, [&](const std::vector<Quadratic>& contour) {
            const auto count = contour.size();
            const auto piece = [&](std::size_t at) { return area < 0 ? contour[count - 1UZ - at % count].reversed() : contour[at % count]; };
            curves.append_range(std::views::indices(count) | std::views::transform([&](std::size_t at) {
                const auto own = piece(at);
                return vector_glyph_curve{.start = packed(own.start), .control = packed(own.control), .end = packed(own.end), .following = packed(piece(at + 1UZ).leaving())};
            }));
        });
        const auto own = std::span{curves}.subspan(first);
        std::ranges::sort(own, std::ranges::less{}, [](const vector_glyph_curve& curve) static { return std::min(curve.start.x, curve.end.x); });
        const auto box = std::ranges::fold_left(own, Box{}, [](const Box& held, const vector_glyph_curve& curve) static { return held.with(wide(curve.start)).with(wide(curve.end)); });
        const auto corners = box.packed();
        const auto count = own.empty() ? 0UZ : std::clamp(own.size() / 8UZ, 1UZ, std::size_t{vector_glyph_most_bands});
        outlines.push_back(
            {.bounds = {corners.x, corners.y, corners.z - corners.x, corners.w - corners.y}, .first_band = static_cast<std::uint32_t>(bands.size()), .band_count = static_cast<std::uint32_t>(count)});
        const auto edge = [&](std::size_t band) { return std::lerp(corners.y, corners.w, static_cast<float>(band) / static_cast<float>(count)); };
        std::ranges::for_each(std::views::indices(count), [&](std::size_t band) {
            const auto opened = static_cast<std::uint32_t>(entries.size());
            const auto low = edge(band);
            const auto high = edge(band + 1UZ);
            const auto rows = [&](std::uint32_t index) { return std::minmax({curves[index].start.y, curves[index].end.y}); };
            const auto crossing = [&](std::uint32_t index) { return rows(index).second >= low && rows(index).first <= high; };
            const auto entry = [&](std::uint32_t index) { return index | (band > 0UZ && rows(index).first <= low ? +vector_glyph_entry_continued : 0U); };
            entries.append_range(std::views::iota(static_cast<std::uint32_t>(first), static_cast<std::uint32_t>(curves.size())) | std::views::filter(crossing) | std::views::transform(entry));
            bands.push_back({.first = opened, .end = static_cast<std::uint32_t>(entries.size())});
        });
    }

    auto write(std::span<std::byte> room) const -> std::size_t {
        const auto count = [](const auto& rows) static { return static_cast<std::uint32_t>(rows.size()); };
        Rows_writer writer{room, sizeof(vector_glyph_set)};
        writer.store(outlines);
        writer.store(curves);
        writer.store(bands);
        writer.store(entries);
        return writer.finish(vector_glyph_set{.outline_count = count(outlines), .curve_count = count(curves), .band_count = count(bands), .entry_count = count(entries)});
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto lettered(const vector_paths& paths, float flatness) -> Glyph_set {
    const auto [curves, contours, before] = outlined(paths);
    Glyph_set set{};
    std::ranges::for_each(before | std::views::adjacent<2>, [&](const auto& range) {
        const auto [first, end] = range;
        set.add(curves, std::span{contours}.subspan(first, end - first), double{flatness});
    });
    return set;
}

MEANING("Channels each piece of a contour counts in, one bit each. All between two corners share a pair, and pieces that meet at a corner share one channel") auto channels_of(
    std::span<const Quadratic> contour, double corner) -> std::vector<std::uint32_t> {
    constexpr std::array pairs{0b011U, 0b110U, 0b101U};
    std::vector<std::uint32_t> passed(contour.size());
    std::ranges::transform(std::views::indices(contour.size()), passed.begin(), [&](std::size_t at) {
        const auto arriving = contour[at].arriving();
        const auto leaving = contour[(at + 1UZ) % contour.size()].leaving();
        return std::abs(std::atan2(arriving.x * leaving.y - arriving.y * leaving.x, simd_dot(arriving, leaving))) > corner ? 1U : 0U;
    });
    const auto corners = std::ranges::fold_left(passed, 0U, std::plus{});
    const auto last = corners > 0U ? (corners - 1U) % pairs.size() : 0UZ;
    const auto seam = corners < 2U ? 0b111U : pairs[last == 0UZ ? 1UZ : last];
    std::exclusive_scan(passed.begin(), passed.end(), passed.begin(), 0U);
    std::ranges::transform(passed, passed.begin(), [&](std::uint32_t turned) { return turned == 0U || turned == corners ? seam : pairs[(turned - 1U) % pairs.size()]; });
    return passed;
}

auto snapped(const Quadratic& piece) -> Quadratic {
    constexpr auto steps = double{vector_pixel_steps};
    const auto place = [](simd_double2 at) static { return simd_double2{std::rint(at.x * steps) / steps, std::rint(at.y * steps) / steps}; };
    Quadratic made{.start = place(piece.start), .control = piece.control, .end = place(piece.end)};
    made.control = simd_clamp(made.control, made.low(), made.high());
    return made;
}

auto tiled(const vector_paths& paths, const vector_distance_atlas& atlas, float flatness, float corner, std::span<packed_float4> frame) -> std::expected<Outline_tree, scheduling_refusal> {
    constexpr auto leaf_side = 4.0;
    const auto [curves, contours, before] = outlined(paths);
    const auto drawn = contours
                       | std::views::transform([&](const vector_contour& contour) { return closed_pieces(std::span{curves}.subspan(contour.first_curve, contour.curve_count), double{flatness}); })
                       | std::ranges::to<std::vector>();
    const auto around = std::ranges::fold_left(drawn | std::views::join, Box{}, [](const Box& held, const Quadratic& piece) static { return held.with(piece.start).with(piece.end); });
    const auto box = around.empty() ? Box{.low = {0, 0}, .high = {1, 1}} : around;
    const simd_double2 tile = simd_double(atlas.tile);
    const simd_double2 extent = simd_max(box.high - box.low, simd_double2{1e-6, 1e-6});
    const auto scale = simd_reduce_min((tile - 2 * (std::ceil(double{atlas.reach}) + 1)) / extent);
    const simd_double2 origin = 0.5 * (tile - scale * extent) - scale * box.low;
    const auto place = [&](simd_double2 at) -> simd_double2 { return origin + scale * at; };
    Outline_tree made{.seam = 0x1p-7F};
    std::ranges::for_each(drawn, [&](const std::vector<Quadratic>& contour) {
        std::ranges::for_each(std::views::zip(contour, channels_of(contour, double{corner})), [&](const auto& row) {
            const auto& [piece, channels] = row;
            const auto placed = snapped({.start = place(piece.start), .control = place(piece.control), .end = place(piece.end)});
            const auto count = 2 * std::max(static_cast<int>(std::ceil(simd_reduce_max(placed.high() - placed.low()) / leaf_side)), 1);
            made.leaves.append_range(std::views::indices(count) | std::views::transform([&, count](int at) {
                const auto share = [count](int step) { return static_cast<double>(step) / count; };
                return placed.part(share(at), share(at + 1)).leaf(channels);
            }));
        });
    });
    std::ranges::fill(frame, packed_float4(simd_make_float4(simd_float(-origin / scale), simd_float(tile / scale))));
    return scheduling::within("paths.points", made.leaves.size(), 0, std::uint32_t{field_tree_leaf_limit}).transform([&] { return std::move(made); });
}

}

// --- [INTERFACE]

extern "C" auto vector_glyph_set_write(const vector_paths* _Nonnull outlines, float flatness, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return traceable(*outlines, flatness).transform([&] { return lettered(*outlines, flatness); }); }, storage, size, refusal);
}

extern "C" auto vector_outline_tree_write(const vector_paths* _Nonnull letter,
    const vector_distance_atlas* _Nonnull atlas,
    float flatness,
    float corner,
    packed_float4* _Nullable frame,
    void* _Nullable storage,
    std::size_t size,
    scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
    return scheduling::stated(
        [&] {
            const auto margin = 2 * (std::ceil(static_cast<double>(atlas->reach)) + 1);
            return scheduling::every(traceable(*letter, flatness), scheduling::within("atlas.tile", simd_reduce_min(atlas->tile), margin + 1, scheduling::greatest_finite)).and_then([&] {
                return tiled(*letter, *atlas, flatness, corner, data::outcomes::borrowed(frame, 1UZ));
            });
        },
        storage,
        size,
        refusal);
}

}
