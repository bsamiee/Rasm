#include "windows.h"

#include <simd/common.h>
#include <simd/conversion.h>
#include <simd/matrix.h>
#include <simd/vector_make.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <numeric>
#include <ranges>
#include <span>

#include "drawings.h"
#include "paints.h"
#include "paths.h"
#include "tiles.h"

namespace {

template <typename Item>
auto records(Item* _Nullable first [[clang::lifetimebound]], std::size_t count) noexcept -> std::span<Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, first != nullptr ? count : 0UZ};
#pragma clang unsafe_buffer_usage end
}

auto mesh_passes(const vector_paint& paint) -> uint32_t { return paint.kind == vector_paint_kind_mesh ? vector_mesh_rounds(paint.count, paint.columns) : 0U; }

struct Mask_ancestors {
    using value_type = simd_uint2;
    using difference_type = std::ptrdiff_t;

    std::span<const vector_shape> shapes;
    simd_uint2 masks;

    auto operator*() const -> simd_uint2 { return masks; }

    auto operator==(std::default_sentinel_t) const -> bool { return simd_reduce_max(masks) >= shapes.size(); }

    auto operator++(int) -> void {
        const auto later = masks.y > masks.x ? 1U : 0U;
        const auto parent = shapes[masks[later]].mask;
        masks[later] = parent < masks[later] ? parent : vector_none;
    }

    auto operator++() [[clang::lifetimebound]] -> Mask_ancestors& {
        (*this)++;
        return *this;
    }
};

}

uint32_t vector_distance_rounds(const vector_view view, const vector_totals totals, const simd_uint2 extent, const float reach) noexcept {
    const uint32_t longest = simd_reduce_max(extent);
    const simd_float2 limits = simd_float(simd_make_uint2(view.tile_size, vector_grid_limit));
    const float radius = __builtin_ceilf(reach / limits.x);
    const uint32_t span = radius < limits.y ? 2U * simd_uint(simd_make_float2(radius, 0.0F)).x + 2U : vector_grid_limit;
    const simd_uint2 nearby = simd_min(extent, simd_make_uint2(span, span));
    const uint32_t leaves = nearby.x * nearby.y;
    const uint32_t segments = leaves > 0U && totals.most > totals.segments / leaves ? totals.segments : leaves * totals.most;
    const auto levels = static_cast<uint32_t>(std::bit_width(std::clamp(longest, 1U, uint32_t{vector_grid_limit}) - 1U));
    const auto children = std::ranges::fold_left(std::views::indices(levels), 0U, [&](uint32_t before, uint32_t level) {
        const auto side = 2U << level;
        const auto across = span / side + 2U;
        const simd_uint2 cells = simd_min((extent + side - 1U) / side, simd_make_uint2(across, across));
        return before + 4U * std::min(cells.x * cells.y, totals.segments);
    });
    return 1U + segments / vector_distance_window + (children + segments % vector_distance_window) / vector_distance_window;
}

uint32_t vector_dash_slices(const vector_view view, const vector_shape shape, const vector_stroke* _Nullable const strokes, const float* _Nullable const dashes) noexcept {
    const vector_stroke stroke = vector_stroke_of(shape, strokes);
    const uint32_t entries = std::min(stroke.dash_count, uint32_t{vector_dash_limit});
    const uint32_t doubled = (entries & 1U) + 1U;
    const simd_float4 counts = simd_float(simd_make_uint4(doubled, entries * doubled, vector_none / vector_slice_dashes, vector_slice_dashes));
    const auto pattern = entries > 0U && dashes != nullptr ? records(dashes, std::size_t{stroke.first_dash} + entries).last(entries) : std::span<const float>{};
    const auto period = std::ranges::fold_left(pattern, 0.0F, [&](float before, float length) { return before + (length > 0.0F ? counts.x * length : 0.0F); });
    const float unit = stroke.space == vector_width_space_path ? 1.0F : __builtin_sqrtf(__builtin_fabsf(simd_determinant(vector_shape_matrix(view, shape))));
    const float cycles = period > 0.0F ? (unit * shape.longest_curve + 2.0F * vector_stroke_reach(stroke)) / period + 4.0F : 0.0F;
    const float drawn = cycles * 0.5F * counts.y;
    const float slices = __builtin_ceilf(drawn / counts.w);
    return slices >= counts.z ? vector_none : slices > 1.0F ? simd_uint(simd_make_float2(slices, 0.0F)).x : 1U;
}

uint32_t vector_shared_mask(const vector_shape* _Nullable const shapes, const vector_shape shape, const uint32_t count) noexcept {
    const auto layers = records(shapes, count);
    const Mask_ancestors roots{.shapes = layers, .masks = {shape.mask, shape.over < layers.size() ? layers[shape.over].mask : vector_none}};
    const auto common = std::ranges::find_if(roots, std::default_sentinel, [](simd_uint2 masks) static { return masks.x == masks.y; });
    return common == std::default_sentinel ? vector_none : (*common).x;
}

uint32_t vector_deepest_tile(const vector_view view, const vector_shape* _Nullable const shapes, const vector_placement* _Nullable const placements, uint32_t* _Nullable const changes) noexcept {
    const auto grid = vector_tile_grid(view);
    const auto stride = grid.x + 1UZ;
    const auto corners = records(changes, stride * (grid.y + 1UZ));
    const auto layers = records(placements, view.shape_count);
    const auto entries = records(shapes, view.shape_count);
    const auto drawn = [&](uint32_t index) { return entries[index].drawn != 0U && layers[index].shown.extent.x > 0U; };
    std::ranges::for_each(std::views::indices(view.shape_count) | std::views::filter(drawn), [&](uint32_t index) {
        const auto first = layers[index].shown.first;
        const auto last = first + layers[index].shown.extent;
        ++corners[first.y * stride + first.x];
        --corners[first.y * stride + last.x];
        --corners[last.y * stride + first.x];
        ++corners[last.y * stride + last.x];
    });
    return std::ranges::fold_left(std::views::indices(grid.y), 0U, [&](uint32_t most, uint32_t row) {
        const auto strip = corners.subspan(row * stride, grid.x);
        std::inclusive_scan(strip.begin(), strip.end(), strip.begin());
        const auto above = row > 0U ? corners.subspan((row - 1U) * stride, grid.x) : std::span<uint32_t>{};
        std::ranges::transform(strip, above, strip.begin(), std::plus{});
        return std::ranges::fold_left(strip, most, [](uint32_t held, uint32_t count) static { return std::max(held, count); });
    });
}

uint32_t vector_layer_planes(
    const vector_view view, const vector_shape* _Nullable const shapes, const vector_paint* _Nullable const paints, vector_placement* _Nullable const placements, const uint32_t coverage) noexcept {
    const auto entries = records(shapes, view.shape_count);
    const auto layers = records(placements, view.shape_count);
    const auto count = std::ranges::fold_left(entries, 0UZ, [](std::size_t held, const vector_shape& shape) static { return shape.paint == vector_none ? held : std::max(held, shape.paint + 1UZ); });
    const auto palette = records(paints, count);
    return std::ranges::fold_left(std::views::indices(view.shape_count), coverage, [&](uint32_t planes, uint32_t index) {
        const auto& shape = entries[index];
        auto& placement = layers[index];
        const simd_uint2 extent = vector_tiles_shared(placement.outline, placement.shown).extent;
        const uint32_t outline = extent.x * extent.y;
        const uint32_t shown = placement.shown.extent.x * placement.shown.extent.y;
        const uint32_t mesh = outline > 0U && shape.paint < palette.size() ? mesh_passes(palette[shape.paint]) : 0U;
        const uint32_t shared = placement.shared_mask == vector_none ? 0U : layers[placement.shared_mask].mask_depth + 1U;
        const uint32_t upper = shape.over == vector_none ? 0U : layers[shape.over].mask_depth - shared;
        const uint32_t depth = std::max(placement.mask_depth, upper);
        const uint32_t masks = shape.drawn != 0U && shown > 0U && depth > vector_mask_window ? 1U + (depth - 1U) / vector_mask_window : 0U;
        const auto clipped = vector_accumulated(planes, mesh > 0U ? vector_layer_words * outline : 0U);
        placement.mesh = {.first = planes, .rounds = mesh};
        placement.masks = {.first = clipped, .rounds = masks};
        return vector_accumulated(clipped, masks > 0U ? vector_layer_words * shown : 0U);
    });
}
