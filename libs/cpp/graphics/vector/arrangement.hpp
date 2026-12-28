#pragma once

#ifdef __METAL_VERSION__

#include "drawings.h"
#include "drawings.hpp"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "paths.h"
#include "tiles.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

struct Placed_instance {
    uint batch;
    uint copy;
    uint item;
};

struct Placed_space {
    metal::float3x3 matrix;
    float4 tint;
};

struct Arrangement {
    Drawing_block drawing;
    constant vector_window& window;
    constant vector_batch* batches;

    // --- [PLACES]

    static auto affine(const metal::float3x2 matrix) -> metal::float3x3 { return metal::float3x3(float3(matrix[0], 0.0F), float3(matrix[1], 0.0F), float3(matrix[2], 1.0F)); }

    static auto projected(const metal::float3x3 view, const metal::float3x3 plane) -> metal::float3x3 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const auto summed = [](const float3 first, const float3 second) {
            const float3 total = first + second;
            const float3 taken = total - first;
            return metal::float2x3(total, (first - (total - taken)) + (second - taken));
        };
        const float2 at = plane[2].xy;
        const float3 across = view[0] * at.x;
        const float3 down = view[1] * at.y;
        const auto moved = summed(view[2], across);
        const auto whole = summed(moved[0], down);
        const float3 rest = metal::fma(view[0], float3(at.x), -across) + metal::fma(view[1], float3(at.y), -down);
        return metal::float3x3(view * plane[0], view * plane[1], whole[0] + (whole[1] + (moved[1] + rest)));
    }

    auto instance_at(const uint instance) const -> Placed_instance {
        const uint batch = partition_point(0U, window.batch_count, [&](const uint at) { return batches[at].first_instance <= instance; }) - 1U;
        const uint within = instance - batches[batch].first_instance;
        const uint count = batches[batch].item_count;
        return {batch, within / count, batches[batch].first_item + within % count};
    }

    static auto cell_of(constant vector_batch& batch, const uint copy) -> int2 {
        const uint repeat = copy / metal::max(batch.placement_count, 1U);
        return int2(batch.cell[0], batch.cell[1]) + int2(repeat % batch.cells[0], repeat / batch.cells[0]);
    }

    auto seed(const Placed_instance own) const -> uint {
        constant vector_batch& batch = batches[own.batch];
        const uint2 cell = uint2(cell_of(batch, own.copy));
        return branch(branch(branch(own.item, cell.x), cell.y), own.copy % metal::max(batch.placement_count, 1U));
    }

    auto copy_space(const uint at, const uint copy) const -> Placed_space {
        constant vector_batch& batch = batches[at];
        const uint each_repeat = metal::max(batch.placement_count, 1U);
        const float2 cell(cell_of(batch, copy));
        const float shift = metal::abs(metal::fmod(cell.y, 2.0F)) * batch.row_shift;
        const float2 moved = (cell.x + shift) * float2(batch.column) + cell.y * float2(batch.row);
        const auto stated = [&] { return drawing.placements()[batch.first_placement + copy % each_repeat]; };
        const vector_placement one{{{packed_float2(1.0F, 0.0F), packed_float2(0.0F, 1.0F), packed_float2(0.0F)}}, packed_float4(1.0F)};
        const vector_placement placement = batch.placement_count > 0U ? stated() : one;
        const metal::float3x2 placed = transform(placement.transform);
        return {affine(transform(batch.transform)) * affine(metal::float3x2(placed[0], placed[1], placed[2] + moved)), float4(placement.tint)};
    }

    auto space(const Placed_instance own) const -> Placed_space {
        const device vector_item& item = drawing.items()[own.item];
        const metal::float3x3 plane = affine(transform(item.transform));
        const auto copied = [&] {
            const Placed_space copy = copy_space(own.batch, own.copy);
            return Placed_space{copy.matrix * plane, copy.tint * float4(item.tint)};
        };
        const Placed_space placed = own.batch == vector_none ? Placed_space{plane, float4(item.tint)} : copied();
        return {projected(transform(window.matrix), placed.matrix), placed.tint};
    }

    static auto plane_scale(const metal::float3x3 matrix) -> float {
        const float2 across = matrix[0].xy;
        const float2 down = matrix[1].xy;
        const float squared = metal::length_squared(across);
        const float2 skew = metal::abs(float2(metal::dot(across, down), squared - metal::length_squared(down)));
        const bool even = matrix[0].z == 0.0F && matrix[1].z == 0.0F && metal::max(skew.x, skew.y) <= 0x1p-20F * squared;
        return even ? metal::sqrt(squared) / matrix[2].z : metal::sqrt(metal::abs(wedge(across, down))) / metal::abs(matrix[2].z);
    }

    // --- [TILES]

    static auto shared(const vector_tile_range one, const vector_tile_range other) -> vector_tile_range {
        const uint2 first = metal::max(one.first, other.first);
        const uint2 end = metal::min(one.first + one.extent, other.first + other.extent);
        return {first, metal::all(first < end) ? end - first : uint2(0U)};
    }

    auto touched(const uint at, const metal::float3x3 matrix) const -> vector_tile_range {
        const device vector_item& item = drawing.items()[at];
        const vector_stroke stroke = item.stroke != vector_none ? drawing.strokes()[item.stroke] : vector_stroke{};
        const float reach = vector_stroke_reach(stroke);
        const float grown = stroke.space == vector_width_space_path ? reach : 0.0F;
        const float margin = reach - grown;
        const float4 sides = float4(item.bounds) + float4(-grown, -grown, grown, grown);
        const metal::float3x4 corners(sides.xzxz, sides.yyww, float4(1.0F));
        const metal::float4x3 placed = matrix * metal::transpose(corners);
        const float nearest = metal::min(metal::min(placed[0].z, placed[1].z), metal::min(placed[2].z, placed[3].z));
        const float horizon = 0x1p-12F * metal::length(float3(matrix[0].z, matrix[1].z, matrix[2].z));
        const bool ahead = nearest > horizon;
        const auto flat = [&](const uint corner) { return placed[corner].xy / placed[corner].z; };
        const metal::array<float2, 4> points{{flat(0U), flat(1U), flat(2U), flat(3U)}};
        const float2 limit(window.extent[0], window.extent[1]);
        const float2 low = ahead ? metal::min(metal::min(points[0], points[1]), metal::min(points[2], points[3])) - margin : float2(0.0F);
        const float2 high = ahead ? metal::max(metal::max(points[0], points[1]), metal::max(points[2], points[3])) + margin : limit;
        const bool seen = item.curve_count > 0U && metal::any(matrix[0] != 0.0F) && metal::any(matrix[1] != 0.0F) && metal::all(low < limit) && metal::all(high > 0.0F);
        const uint2 first = uint2(metal::clamp(low, 0.0F, limit)) / vector_tile_side;
        const uint2 end = metal::min(uint2(metal::clamp(high, 0.0F, limit)) / vector_tile_side + 1U, window_grid(window));
        return {first, seen && metal::all(first < end) ? end - first : uint2(0U)};
    }

    auto shown(const Placed_instance own, const metal::float3x3 matrix) const -> vector_tile_range {
        struct Walk {
            uint level;
            vector_tile_range tiles;
        };

        constant vector_batch& batch = batches[own.batch];
        const auto clip_of = [&](const uint clip) {
            const bool copied = clip >= batch.first_item && clip - batch.first_item < batch.item_count;
            return Placed_instance{copied ? own.batch : uint(vector_none), own.copy, clip};
        };
        const auto within = [&](const uint, const Walk held) {
            const device vector_level& level = drawing.levels()[held.level];
            const bool clipped = (level.flags & vector_level_flags_clipped) != 0 && level.clip != own.item;
            return Walk{level.parent, clipped ? shared(held.tiles, touched(level.clip, space(clip_of(level.clip)).matrix)) : held.tiles};
        };
        return fold(Steps<vector_nesting_limit>(), Walk{drawing.items()[own.item].level, touched(own.item, matrix)}, within, [&](const Walk held) {
            return held.level != vector_none && held.level != window.root && held.tiles.extent.x > 0U;
        }).tiles;
    }

    // --- [LEVELS]

    auto level_owner(const uint level) const -> uint {
        return partition_point(0U, window.batch_count, [&](const uint at) { return batches[at].first_level <= level; }) - 1U;
    }

    auto placed_level(const uint level, const uint own, const uint copy) const -> uint {
        const auto numbered = [&] {
            const uint owner = level_owner(level);
            constant vector_batch& batch = batches[owner];
            return batch.first_placed_level + level - batch.first_level + (owner == own ? copy * batch.level_count : 0U);
        };
        return level == vector_none || level == window.root ? uint(vector_none) : numbered();
    }
};

#endif
