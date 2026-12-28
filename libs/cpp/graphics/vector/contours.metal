#include <metal_stdlib>

#include "contours.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reservation.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "paths.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint cell_edges = 4U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Level_crossing {
    float2 point;
    float2 heading;
};

struct Field_corners {
    float2 origin;
    float4 values;
    float4 across;
    float4 down;

    static auto place(const uint corner) -> float2 { return float2(((corner + 1U) >> 1U) & 1U, corner >> 1U); }

    auto falling(const float level) const -> bool4 { return values >= level && values.yzwx < level; }

    auto rising(const float level) const -> bool4 { return values < level && values.yzwx >= level; }

    auto exit_of(const uint entry, const float level) const -> uint {
        const float4 above = values - level;
        const float saddle = (above.x * above.z - above.y * above.w) * metal::sign(above.x + above.z - above.y - above.w);
        const uint3 turns = (entry + (saddle >= 0.0F ? uint3(1U, 2U, 3U) : uint3(3U, 2U, 1U))) % cell_edges;
        const bool4 open = rising(level);
        return open[turns.x] ? turns.x : open[turns.y] ? turns.y : turns.z;
    }

    auto crossing(const uint edge, const float level) const -> Level_crossing {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const uint2 ends = edge < 2U ? uint2(edge, edge + 1U) : uint2((edge + 1U) % cell_edges, edge);
        const float share = (level - values[ends.x]) / (values[ends.y] - values[ends.x]);
        const float2 slope = metal::mix(float2(across[ends.x], down[ends.x]), float2(across[ends.y], down[ends.y]), share);
        return {(origin + place(ends.x)) + share * (place(ends.y) - place(ends.x)), safe_normalize(float2(slope.y, -slope.x))};
    }

    auto curve(const uint entry, const uint exit, const float level, const float smoothness, const metal::float3x2 frame) const -> vector_curve {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const Level_crossing from = crossing(entry, level);
        const Level_crossing to = crossing(exit, level);
        const float2 chord = to.point - from.point;
        const float length = metal::length(chord);
        const auto handle = [&](const float2 heading) { return (metal::dot(heading, chord) > 0.0F ? metal::mix(chord, length * heading, smoothness) : chord) / 3.0F; };
        const auto placed = [&](const float2 at) { return packed_float2((frame[0] * at.x + frame[1] * at.y) + frame[2]); };
        return {placed(from.point), placed(from.point + handle(from.heading)), placed(to.point - handle(to.heading)), placed(to.point)};
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_contours(const metal::texture2d<float, metal::access::read> field [[texture(0)]],
    constant vector_field_view& view [[buffer(0)]],
    const device float* const levels [[buffer(1)]],
    device vector_field_cell* const cells [[buffer(2)]],
    device vector_contour_piece* const pieces [[buffer(3)]],
    device metal::atomic_uint& used [[buffer(4)]],
    device vector_curve* const curves [[buffer(5)]],
    device vector_contour* const contours [[buffer(6)]]) {
    const uint2 cell = grid_position();
    const uint2 extent = texture_extent(field);
    const auto row = [&](const int down) {
        const auto [a, b] = clamped_pair<2, 1>(field, int2(cell), int2(-1, down));
        const auto [c, d] = clamped_pair<2, 1>(field, int2(cell), int2(1, down));
        return float4(view.channels) * metal::float4x4(a, b, c, d);
    };
    const auto rate = [&](const uint2 at) { return 1.0F / float2(metal::min(at + 1U, extent - 1U) - metal::subsat(at, uint2(1U))); };
    const metal::float4x4 window(row(-1), row(0), row(1), row(2));
    const float4 upper = window[1];
    const float4 lower = window[2];
    const float2 leading = rate(cell);
    const float2 trailing = rate(cell + 1U);
    const Field_corners corners{
        shading::sample_position(cell),
        float4(upper.yz, lower.zy),
        float4(upper.zw - upper.xy, lower.w - lower.y, lower.z - lower.x) * float4(leading.x, trailing.xx, leading.x),
        float4(lower.yz - window[0].yz, window[3].zy - upper.zy) * float4(leading.yy, trailing.yy)
    };
    const float4 values = corners.values;
    const float least = metal::min(metal::min(values.x, values.y), metal::min(values.z, values.w));
    const float most = metal::max(metal::max(values.x, values.y), metal::max(values.z, values.w));
    const uint level_count = metal::min(view.level_count, uint(vector_level_limit));
    const uint first = partition_point(0U, level_count, [&](const uint index) { return levels[index] <= least; });
    const uint last = present(values) ? partition_point(first, level_count, [&](const uint index) { return levels[index] <= most; }) : first;
    const uint count =
        fold(Steps<vector_level_limit>(last - first), 0U, [&](const uint index, const uint sum) { return sum + uint(metal::dot(float4(corners.falling(levels[first + index])), float4(1.0F))); });
    const uint start = reserved(used, count);
    const uint position = cell.y * (extent.x - 1U) + cell.x;
    const metal::float3x2 frame = transform(view.frame);
    cells[position] = {start, metal::min(count, metal::subsat(view.capacity, start))};
    fold(Steps<cell_edges * vector_level_limit>(cell_edges * (last - first)), start, [&](const uint slot, const uint piece) {
        const uint index = first + slot / cell_edges;
        const uint entry = slot % cell_edges;
        const float level = levels[index];
        const bool entered = corners.falling(level)[entry];
        const auto stored = [&] {
            const uint exit = corners.exit_of(entry, level);
            curves[piece] = corners.curve(entry, exit, level, view.smoothness, frame);
            contours[piece] = {piece, 1U, 0U, 0.0F};
            pieces[piece] = {position, index, ushort(entry), ushort(exit), vector_none};
        };
        entered&& piece < view.capacity ? stored() : void();
        return piece + uint(entered);
    });
}

[[kernel]] void vector_contour_links(constant uint2& grid [[buffer(0)]], const device vector_field_cell* const cells [[buffer(2)]], device vector_contour_piece* const pieces [[buffer(3)]]) {
    const uint index = grid_index().x;
    constexpr metal::array<int2, cell_edges> steps{{int2(0, -1), int2(1, 0), int2(0, 1), int2(-1, 0)}};
    const uint exit = pieces[index].exit_edge;
    const uint own = pieces[index].cell;
    const int2 beside = int2(uint2(own % grid.x, own / grid.x)) + steps[exit];
    const vector_field_cell cell = metal::all(beside >= 0) && metal::all(uint2(beside) < grid) ? cells[uint(beside.y) * grid.x + uint(beside.x)] : vector_field_cell{0U, 0U};
    const uint end = cell.first + cell.count;
    const auto rank = [](const uint level, const uint edge) { return cell_edges * level + edge; };
    const auto rank_at = [&](const uint slot) { return rank(pieces[slot].level, pieces[slot].entry_edge); };
    const uint sought = rank(pieces[index].level, exit ^ 2U);
    const uint found = partition_point(cell.first, end, [&](const uint slot) { return rank_at(slot) < sought; });
    pieces[index].next = found < end && rank_at(found) == sought ? found : uint(vector_none);
}
