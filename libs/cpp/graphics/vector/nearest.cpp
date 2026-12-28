#include "nearest.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/vectors.h"
#include "paths.h"
#include "paths.hpp"

namespace graphics::vector {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto snapped(const Quadratic& piece) -> Quadratic {
    constexpr auto steps = double{vector_pixel_steps};
    const auto place = [](simd_double2 at) static { return simd_double2{std::rint(at.x * steps) / steps, std::rint(at.y * steps) / steps}; };
    Quadratic made{.start = place(piece.start), .control = piece.control, .end = place(piece.end)};
    made.control = simd_clamp(made.control, made.low(), made.high());
    return made;
}

auto leaves_over(const Quadratic& piece) -> std::uint32_t {
    constexpr auto side = 4.0;
    return 2U * std::max(static_cast<std::uint32_t>(std::ceil(simd_reduce_max(piece.high() - piece.low()) / side)), 1U);
}

auto each_piece(std::span<const vector_arc> arcs, const auto& emit) -> void {
    std::ranges::for_each(arcs, [&](const vector_arc& arc) {
        const Quadratic whole{.start = wide(arc.start), .control = wide(arc.control), .end = wide(arc.end)};
        std::ranges::for_each(whole.monotone() | std::views::filter(&Quadratic::extended), [&](const Quadratic& piece) { emit(snapped(piece), arc.placed); });
    });
}

auto leaf_count(std::span<const vector_arc> arcs) -> std::uint32_t {
    std::uint32_t count{};
    each_piece(arcs, [&](const Quadratic& piece, std::uint32_t) { count = std::min(count + leaves_over(piece), 2U * field_tree_leaf_limit); });
    return count;
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

size_t vector_outline_tree_size(const vector_arc* _Nullable const arcs, const uint32_t arc_count) noexcept {
    return field_outline_tree_size(graphics::vector::leaf_count(graphics::scheduling::listed(arcs, arc_count)));
}

void vector_outline_tree_write(const vector_arc* _Nullable const arcs, const uint32_t arc_count, field_tree* _Nonnull const tree) noexcept {
    constexpr auto seam = 0x1p-7F;
    const auto traced = graphics::scheduling::listed(arcs, arc_count);
    std::vector<field_tree_leaf> leaves;
    leaves.reserve(graphics::vector::leaf_count(traced));
    graphics::vector::each_piece(traced, [&](const graphics::vector::Quadratic& piece, std::uint32_t placed) {
        const auto count = graphics::vector::leaves_over(piece);
        leaves.append_range(std::views::indices(count) | std::views::transform([&, count](std::uint32_t at) {
            const auto share = [count](std::uint32_t step) { return static_cast<double>(step) / count; };
            return piece.part(share(at), share(at + 1U)).leaf(placed);
        }));
    });
    field_outline_tree_write(leaves.data(), static_cast<std::uint32_t>(leaves.size()), seam, tree);
}
