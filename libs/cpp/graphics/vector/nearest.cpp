#include "nearest.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/shading/fields/paths.h"
#include "paths.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Point {
    float x;
    float y;

    friend auto mixed(Point from, Point to, float share) -> Point { return {std::lerp(from.x, to.x, share), std::lerp(from.y, to.y, share)}; }

    auto snapped() const -> Point {
        constexpr auto steps = static_cast<float>(vector_pixel_steps);
        return {std::rint(x * steps) / steps, std::rint(y * steps) / steps};
    }

    auto between(Point one, Point other) const -> Point {
        const auto held = [](float value, float first, float last) static { return std::clamp(value, std::min(first, last), std::max(first, last)); };
        return {held(x, one.x, other.x), held(y, one.y, other.y)};
    }

    auto packed() const -> packed_float3 { return {x, y, 0.0F}; }
};

struct Arc {
    Point start;
    Point control;
    Point end;

    auto at(float t) const -> Point { return mixed(mixed(start, control, t), mixed(control, end, t), t); }

    auto part(float from, float to) const -> Arc { return {at(from), mixed(mixed(start, control, from), mixed(control, end, from), to), at(to)}; }

    auto leaves() const -> std::uint32_t {
        constexpr auto side = 4.0F;
        const auto longest = std::max(std::abs(end.x - start.x), std::abs(end.y - start.y));
        return 2U * std::max(static_cast<std::uint32_t>(std::ceil(longest / side)), 1U);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto traced(const vector_arc* _Nullable arcs, std::uint32_t count) -> std::span<const vector_arc> {
#pragma clang unsafe_buffer_usage begin
    return {arcs, arcs != nullptr ? count : 0UZ};
#pragma clang unsafe_buffer_usage end
}

auto each_monotone(const vector_arc& traced_arc, auto emit) -> void {
    const Arc arc{.start = {traced_arc.start.x, traced_arc.start.y}, .control = {traced_arc.control.x, traced_arc.control.y}, .end = {traced_arc.end.x, traced_arc.end.y}};
    const auto turn = [](float start, float control, float end) static {
        const auto bend = start - 2.0F * control + end;
        return bend == 0.0F ? 1.0F : std::clamp((start - control) / bend, 0.0F, 1.0F);
    };
    std::array cuts{0.0F, turn(arc.start.x, arc.control.x, arc.end.x), turn(arc.start.y, arc.control.y, arc.end.y), 1.0F};
    std::ranges::sort(cuts);
    std::ranges::for_each(std::views::indices(cuts.size() - 1UZ) | std::views::filter([&](std::size_t cut) { return cuts[cut] < cuts[cut + 1UZ]; }), [&](std::size_t cut) {
        const auto piece = arc.part(cuts[cut], cuts[cut + 1UZ]);
        const auto start = piece.start.snapped();
        const auto end = piece.end.snapped();
        emit(Arc{.start = start, .control = piece.control.between(start, end), .end = end});
    });
}

auto leaf_count(std::span<const vector_arc> arcs) -> std::uint32_t {
    std::uint32_t count{};
    std::ranges::for_each(arcs, [&](const vector_arc& arc) { each_monotone(arc, [&](const Arc& piece) { count = std::min(count + piece.leaves(), 2U * field_tree_leaf_limit); }); });
    return count;
}

}

size_t vector_outline_tree_size(const vector_arc* _Nullable const arcs, const uint32_t arc_count) noexcept { return field_outline_tree_size(leaf_count(traced(arcs, arc_count))); }

void vector_outline_tree_write(const vector_arc* _Nullable const arcs, const uint32_t arc_count, field_tree* _Nonnull const tree) noexcept {
    constexpr auto seam = 0x1p-7F;
    std::vector<field_tree_leaf> leaves;
    leaves.reserve(leaf_count(traced(arcs, arc_count)));
    std::ranges::for_each(traced(arcs, arc_count), [&](const vector_arc& arc) {
        each_monotone(arc, [&](const Arc& piece) {
            const auto count = piece.leaves();
            leaves.append_range(std::views::indices(count) | std::views::transform([&](std::uint32_t at) {
                const auto share = [&](std::uint32_t step) { return static_cast<float>(step) / static_cast<float>(count); };
                const auto part = piece.part(share(at), share(at + 1U));
                return field_tree_leaf{
                    .start = part.start.packed(),
                    .start_along = 0.0F,
                    .control = part.control.packed(),
                    .end_along = 0.0F,
                    .end = part.end.packed(),
                    .source = arc.placed,
                    .widths = {0.0F, 0.0F},
                    .shares = {0.0F, 1.0F},
                    .contour = field_none,
                };
            }));
        });
    });
    field_outline_tree_write(leaves.data(), static_cast<std::uint32_t>(leaves.size()), seam, tree);
}
