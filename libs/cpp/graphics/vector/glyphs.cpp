#include "glyphs.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/paths.h"

#include "drawings.hxx"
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

    auto add(const std::vector<std::vector<Quadratic>>& drawn) -> std::expected<void, scheduling_refusal> {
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
        constexpr auto maximum = std::numeric_limits<std::uint32_t>::max();
        const auto edge = [&](std::size_t band) { return std::lerp(corners.y, corners.w, static_cast<float>(band) / static_cast<float>(count)); };
        const auto slice = [&](std::size_t band) {
            const auto opened = entries.size();
            const auto low = edge(band);
            const auto high = edge(band + 1UZ);
            const auto rows = [&](std::uint32_t index) { return std::minmax({curves[index].start.y, curves[index].end.y}); };
            const auto crossing = [&](std::uint32_t index) { return rows(index).second >= low && rows(index).first <= high; };
            const auto entry = [&](std::uint32_t index) { return index | (band > 0UZ && rows(index).first <= low ? +vector_glyph_entry_continued : 0U); };
            entries.append_range(std::views::iota(static_cast<std::uint32_t>(first), static_cast<std::uint32_t>(curves.size())) | std::views::filter(crossing) | std::views::transform(entry));
            return scheduling::within("paths.verbs", entries.size(), 0U, maximum).transform([&] {
                bands.push_back({.first = static_cast<std::uint32_t>(opened), .end = static_cast<std::uint32_t>(entries.size())});
            });
        };
        return scheduling::every(
            scheduling::within("paths.verbs", curves.size(), 0U, std::uint32_t{vector_glyph_entry_continued}), scheduling::within("paths.verbs", bands.size() + count, 0U, maximum))
            .and_then([&] {
                outlines.push_back(
                    {.bounds = {corners.x, corners.y, corners.z - corners.x, corners.w - corners.y},
                        .first_band = static_cast<std::uint32_t>(bands.size()),
                        .band_count = static_cast<std::uint32_t>(count)});
                return data::outcomes::each(std::views::indices(count), slice);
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

auto snapped(const Quadratic& piece) -> Quadratic {
    constexpr auto steps = double{vector_pixel_steps};
    const auto place = [](simd_double2 at) static { return simd_double2{std::rint(at.x * steps) / steps, std::rint(at.y * steps) / steps}; };
    Quadratic made{.start = place(piece.start), .control = piece.control, .end = place(piece.end)};
    made.control = simd_clamp(made.control, made.low(), made.high());
    return made;
}

auto tiled(const Outlined_paths& paths, const vector_distance_atlas& atlas, float flatness, float corner, packed_float4& frame) -> std::expected<Outline_tree, scheduling_refusal> {
    constexpr auto leaf_side = 4.0;
    const auto drawn = paths.closed(paths.contours, double{flatness}) | std::ranges::to<std::vector>();
    const auto around = std::ranges::fold_left(drawn | std::views::join, Box{}, [](const Box& held, const Quadratic& piece) static { return held.with(piece.start).with(piece.end); });
    const auto box = around.empty() ? Box{.low = {0, 0}, .high = {1, 1}} : around;
    const simd_double2 tile = simd_double(atlas.tile);
    const simd_double2 extent = simd_max(box.high - box.low, simd_double2{1e-6, 1e-6});
    const auto scale = simd_reduce_min((tile - 2 * (std::ceil(double{atlas.reach}) + 1)) / extent);
    const simd_double2 origin = 0.5 * (tile - scale * extent) - scale * box.low;
    const auto place = [&](simd_double2 at) -> simd_double2 { return origin + scale * at; };
    Outline_tree made{.seam = 0x1p-7F};
    return data::outcomes::each(drawn, [&](const std::vector<Quadratic>& contour) {
        const auto turns = [&](std::size_t at) {
            const auto arriving = contour[at].arriving();
            const auto leaving = contour[(at + 1UZ) % contour.size()].leaving();
            return std::abs(std::atan2(arriving.x * leaving.y - arriving.y * leaving.x, simd_dot(arriving, leaving))) > double{corner};
        };
        return data::outcomes::each(std::views::zip(contour, channels_of(contour.size(), turns)), [&](const auto& row) {
            const auto& [piece, channels] = row;
            const auto placed = snapped({.start = place(piece.start), .control = place(piece.control), .end = place(piece.end)});
            const auto count = 2 * std::max(std::ceil(simd_reduce_max(placed.high() - placed.low()) / leaf_side), 1.0);
            return scheduling::within("paths.points", static_cast<double>(made.leaves.size()) + count, 0, std::uint32_t{field_tree_leaf_limit}).transform([&] {
                made.leaves.append_range(std::views::indices(static_cast<int>(count)) | std::views::transform([&](int at) { return placed.part(at / count, (at + 1) / count).leaf(channels); }));
            });
        });
    }).transform([&] {
        frame = packed_float4(simd_make_float4(simd_float(-origin / scale), simd_float(tile / scale)));
        return std::move(made);
    });
}

}

extern "C" auto vector_glyph_set_write(const vector_paths* _Nonnull outlines, float flatness, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    const auto lettered = [&](const Outlined_paths& paths) {
        Glyph_set set{};
        return data::outcomes::each(std::views::indices(outlines->path_count), [&](std::size_t index) {
            return set.add(paths.closed(paths.path(index), double{flatness}) | std::ranges::to<std::vector>());
        }).transform([&] { return std::move(set); });
    };
    return scheduling::stated([&] { return Outlined_paths::trace(*outlines, flatness).and_then(lettered); }, storage, size, refusal);
}

extern "C" auto vector_outline_tree_write(const vector_paths* _Nonnull letter,
    const vector_distance_atlas* _Nonnull atlas,
    float flatness,
    float corner,
    packed_float4* _Nullable frame,
    void* _Nullable storage,
    std::size_t size,
    scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
    packed_float4 bounds{};
    const auto written = scheduling::stated(
        [&] {
            const auto margin = 2 * (std::ceil(static_cast<double>(atlas->reach)) + 1);
            return Outlined_paths::trace(*letter, flatness).and_then([&](const Outlined_paths& paths) {
                return scheduling::every(scheduling::within("atlas.reach", atlas->reach, scheduling::least_normal, scheduling::greatest_finite),
                    scheduling::within("atlas.tile", simd_reduce_min(atlas->tile), margin + 1, scheduling::greatest_finite))
                    .and_then([&] { return tiled(paths, *atlas, flatness, corner, bounds); });
            });
        },
        storage,
        size,
        refusal);
    std::ranges::fill(data::outcomes::borrowed(frame, storage != nullptr && written != 0UZ && written <= size ? 1UZ : 0UZ), bounds);
    return written;
}

}
