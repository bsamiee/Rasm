#include <metal_stdlib>

#include "data/parameters/vectors.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#include "chains.hxx"
#include "coverage.hxx"
#include "drawings.h"
#include "drawings.hxx"
#include "paints.h"
#include "paths.h"
#include "strokes.hxx"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PLACEMENTS]

struct Placed_instance {
    uint batch;
    uint copy;
    uint item;
};

struct Placed_space {
    metal::float3x3 matrix;
    float4 tint;
    float4 axes;
};

struct Arrangement {
    Drawing_block drawing;
    constant vector_window& window;
    constant vector_batch* batches;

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

    auto seed(const Placed_instance own) const -> uint {
        constant vector_batch& batch = batches[own.batch];
        const device vector_item& item = drawing.items()[own.item];
        const uint2 cell = uint2(repeat_of(batch, own.copy));
        return branch(branch(branch(branch(item.seed, item.id), cell.x), cell.y), own.copy % metal::max(batch.placement_count, 1U));
    }

    auto copy_space(const uint at, const uint copy) const -> Placed_space {
        constant vector_batch& batch = batches[at];
        const uint each_repeat = metal::max(batch.placement_count, 1U);
        const int2 cell = repeat_of(batch, copy);
        const float shift = float(as_type<uint>(cell.y) & 1U) * batch.row_shift;
        const float2 moved = float(cell.x) * float2(batch.column) + float(cell.y) * float2(batch.row) + shift * float2(batch.column);
        const auto stated = [&] { return drawing.placements()[batch.first_placement + copy % each_repeat]; };
        const vector_placement one{{{packed_float2(1.0F, 0.0F), packed_float2(0.0F, 1.0F), packed_float2(0.0F)}}, packed_float4(1.0F)};
        const vector_placement placement = batch.placement_count > 0U ? stated() : one;
        const metal::float3x2 placed = transform(placement.transform);
        return {affine(transform(batch.transform)) * affine(metal::float3x2(placed[0], placed[1], placed[2] + moved)), float4(placement.tint), {}};
    }

    auto space(const Placed_instance own) const -> Placed_space {
        const device vector_item& item = drawing.items()[own.item];
        const metal::float3x3 plane = affine(transform(item.transform));
        const auto copied = [&] {
            const Placed_space copy = copy_space(own.batch, own.copy);
            return Placed_space{copy.matrix * plane, copy.tint * float4(item.tint), {}};
        };
        const Placed_space placed = own.batch == vector_none ? Placed_space{plane, float4(item.tint), {}} : copied();
        return {projected(transform(window.matrix), placed.matrix), placed.tint, float4(placed.matrix[0].xy, placed.matrix[1].xy)};
    }

    static auto plane_scale(const metal::float3x3 matrix) -> float {
        const float2 across = matrix[0].xy;
        const float2 down = matrix[1].xy;
        const float squared = metal::length_squared(across);
        const float2 skew = metal::abs(float2(metal::dot(across, down), squared - metal::length_squared(down)));
        const bool even = matrix[0].z == 0.0F && matrix[1].z == 0.0F && metal::max(skew.x, skew.y) <= 0x1p-20F * squared;
        return even ? metal::sqrt(squared) / matrix[2].z : metal::sqrt(metal::abs(wedge(across, down))) / metal::abs(matrix[2].z);
    }

    auto touched(const uint at, const Placed_space space) const -> vector_tile_range {
        const device vector_item& item = drawing.items()[at];
        const vector_stroke stroke = item.stroke != vector_none ? drawing.strokes()[item.stroke] : vector_stroke{};
        const metal::float3x3 matrix = space.matrix;
        const float reach = vector_stroke_reach(stroke);
        const bool in_drawing = stroke.unit == vector_unit_drawing;
        const float area = metal::abs(wedge(space.axes.xy, space.axes.zw));
        const float scale = in_drawing ? safe_div(metal::length(space.axes), area) : 1.0F;
        const float grown = in_drawing || stroke.unit == vector_unit_user ? reach * scale : 0.0F;
        const float margin = in_drawing || stroke.unit == vector_unit_user ? 0.0F : vector_length_in_pixels({reach, stroke.unit}, window.viewport);
        const float4 sides = float4(item.bounds) + float4(-grown, -grown, grown, grown);
        const metal::float3x4 corners(sides.xzxz, sides.yyww, float4(1.0F));
        const metal::float4x3 placed = matrix * metal::transpose(corners);
        const float nearest = metal::min(metal::min(placed[0].z, placed[1].z), metal::min(placed[2].z, placed[3].z));
        const float horizon = 0x1p-12F * metal::length(float3(matrix[0].z, matrix[1].z, matrix[2].z));
        const bool ahead = nearest > horizon && (!in_drawing || area > 0.0F);
        const auto flat = [&](const int corner) { return placed[corner].xy / placed[corner].z; };
        const metal::array<float2, 4> points{{flat(0), flat(1), flat(2), flat(3)}};
        const float2 limit(window.extent[0], window.extent[1]);
        const float2 low = ahead ? metal::min(metal::min(points[0], points[1]), metal::min(points[2], points[3])) - margin : float2(0.0F);
        const float2 high = ahead ? metal::max(metal::max(points[0], points[1]), metal::max(points[2], points[3])) + margin : limit;
        const bool seen = item.curve_count > 0U && metal::any(matrix[0] != 0.0F) && metal::any(matrix[1] != 0.0F) && metal::all(low < limit) && metal::all(high > 0.0F);
        const auto visible = [&] {
            const uint2 first = uint2(metal::clamp(low, 0.0F, limit)) / vector_tile_side;
            const uint2 end = metal::min(uint2(metal::clamp(high, 0.0F, limit)) / vector_tile_side + 1U, window_grid(window));
            return vector_tile_range{first, metal::all(first < end) ? end - first : uint2(0U)};
        };
        return seen ? visible() : vector_tile_range{};
    }

    auto shown(const Placed_instance own, const Placed_space held_space) const -> vector_tile_range {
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
            return Walk{level.parent, clipped ? shared_tiles(held.tiles, touched(level.clip, space(clip_of(level.clip)))) : held.tiles};
        };
        return fold(Steps<vector_nesting_limit>(), Walk{drawing.items()[own.item].level, touched(own.item, held_space)}, within, [&](const Walk held) {
            return held.level != vector_none && held.level != window.root && held.tiles.extent.x > 0U;
        }).tiles;
    }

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

// --- [OUTLINES]

struct Placed_outline {
    Projection projection;
    Region region;

    [[gnu::always_inline]] static auto of(const device vector_placed& placed) -> Placed_outline {
        constexpr float side = float(vector_tile_side);
        const float2 low = float2(placed.tiles.first) * side;
        return {{transform(placed.matrix)}, {low, low + float2(placed.tiles.extent) * side}};
    }
};

struct Outline_rows {
    Drawing_block drawing;
    const device vector_span* view_spans;

    auto curves() const -> const device vector_curve* { return drawing.rows<vector_curve>(drawing.header().curves); }

    auto contour_of(const uint curve) const -> vector_contour {
        const device vector_block& block = drawing.header();
        return drawing.rows<vector_contour>(block.contours)[drawing.rows<vector_span>(block.spans)[curve].contour];
    }

    [[gnu::always_inline]] auto frame(const device vector_placed& placed, const vector_stroke stroke, constant vector_window& window) const -> Pen_frame {
        const metal::float3x3 projection = transform(placed.matrix);
        const metal::float3x3 view = transform(window.matrix);
        const float4 axes(placed.axes);
        const float pixels = vector_length_in_pixels({1.0F, stroke.unit}, window.viewport);
        const bool in_drawing = stroke.unit == vector_unit_drawing;
        const bool user = stroke.unit == vector_unit_user;
        const metal::float3x3 scale(float3(pixels, 0.0F, 0.0F), float3(0.0F, pixels, 0.0F), float3(0.0F, 0.0F, 1.0F));
        const metal::float3x3 plane(float3(axes.xy, 0.0F), float3(axes.zw, 0.0F), scale[2]);
        const metal::float3x3 divided = metal::float3x3(float3(1.0F / pixels, 0.0F, 0.0F), float3(0.0F, 1.0F / pixels, 0.0F), scale[2]);
        const Projection paced{in_drawing ? plane : user ? metal::float3x3(1.0F) : divided * projection};
        const Projection plain{in_drawing ? metal::float3x3(view[0], view[1], projection[2]) : user ? projection : scale};
        return Pen_frame::of(stroke.station_count == 0U ? stroke.tip.nib : vector_nib{}, paced, plain);
    }

    auto source(const device vector_placed& placed, const uint first_curve) const -> Outline_source {
        const device vector_span* const own = drawing.rows<vector_span>(drawing.header().spans) + first_curve;
        return {curves(), placed.first_span == vector_none ? own : view_spans + placed.first_span, first_curve, placed.unit};
    }
};

struct Outline_arc_writer {
    Region region;
    device vector_arc* arcs;
    device vector_totals& totals;
    uint capacity;
    uint placed;
    uint channels;

    [[gnu::noinline]] auto operator()(const Quadratic_curve traced) const -> void;
};

// --- [WALKS]

struct Tile_walk {
    vector_tile_range tiles;

    template <typename Cross, typename Turn>
    auto monotone(const Quadratic_curve arc, const thread Cross& cross, const thread Turn& turn) const -> void {
        constexpr float side = float(vector_tile_side);
        const int2 low = int2(tiles.first);
        const int2 high = low + int2(tiles.extent);
        const float heading = metal::sign(arc.end.y - arc.start.y);
        const float2 top = heading < 0.0F ? arc.end : arc.start;
        const float2 bottom = heading < 0.0F ? arc.start : arc.end;
        const auto cell = [&](const float2 at) { return int2(metal::clamp(metal::floor(at / side), float2(low) - 1.0F, float2(high))); };
        const int2 first = cell(top);
        const int2 last = cell(bottom);
        const int2 reach(metal::min(first.x, last.x), metal::max(first.x, last.x));
        const int2 rows(metal::max(first.y, low.y), metal::min(last.y, high.y - 1));
        const auto column_at = [&](const int row) { return metal::clamp(cell(arc.at(arc.parameters(1U, float4(float(row) * side)).x)).x, reach.x, reach.y); };

        struct Walk {
            int row;
            int column;
            int entry;
            int exit;
        };

        const auto walked = [&](const int row, const int entry) {
            const int exit = row >= last.y ? last.x : column_at(row + 1);
            return Walk{row, metal::max(metal::min(entry, exit), low.x), entry, exit};
        };
        const Steps<3U * vector_window_tiles> cells(
            reach.x < high.x && rows.x <= rows.y ? 2U * uint(rows.y - rows.x + 1) + uint(metal::max(metal::min(reach.y, high.x - 1) - metal::max(reach.x, low.x) + 1, 0)) : 0U);
        const auto visited = [&](const uint, const Walk at) {
            const int least = metal::min(at.entry, at.exit);
            const int most = metal::min(metal::max(at.entry, at.exit), high.x - 1);
            const auto crossing = [&] {
                const float2 span = metal::clamp(float2(float(at.row), float(at.row + 1)) * side, top.y, bottom.y);
                return at.column > least ? metal::clamp(arc.at(arc.parameters(0U, float4(float(at.column) * side)).x).y, span.x, span.y) : NAN;
            };
            (at.column == metal::max(least, low.x) && at.row > first.y && at.entry < high.x) ? turn(at.entry, uint(at.row), int(heading)) : void();
            at.column <= most ? cross(uint2(uint(at.column), uint(at.row)), arc, crossing) : void();
            return at.column < most ? Walk{at.row, at.column + 1, at.entry, at.exit} : walked(at.row + 1, at.exit);
        };
        fold(cells, walked(rows.x, rows.x == first.y ? first.x : column_at(rows.x)), visited, [&](const Walk at) { return at.row <= rows.y; });
    }

    template <typename Cross, typename Turn>
    auto operator()(const vector_arc held, const Cross cross, const Turn turn) const -> void {
        const Quadratic_curve arc{float2(held.start), float2(held.control), float2(held.end)};
        const float2 rise = arc.control - arc.start;
        const float2 bend = (arc.end - arc.control) - rise;
        const float2 turns = metal::select(metal::saturate(-rise / bend), float2(0.0F), bend == 0.0F);
        const float3 cuts(metal::min(turns.x, turns.y), metal::max(turns.x, turns.y), 1.0F);
        fold(Steps<3U>(), float3(arc.start, 0.0F), [&](const uint index, const float3 from) {
            const auto piece = [&] {
                const Quadratic_curve part = arc.between(float2(from.z, cuts[index]));
                const float2 to = snap_to_subpixel_grid(part.end);
                monotone({from.xy, metal::clamp(part.control, metal::min(from.xy, to), metal::max(from.xy, to)), to}, cross, turn);
                return float3(to, cuts[index]);
            };
            return cuts[index] > from.z ? piece() : from;
        });
    }
};

struct Clip_cover {
    uint level;
    uint passed;
    uint depth;
    bool shown;
    bool whole;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto counter(device uint& value) -> device metal::atomic_uint& { return reinterpret_cast<device metal::atomic_uint&>(value); }

auto exceed(device uint& maximum) -> void { metal::atomic_store_explicit(&counter(maximum), uint(vector_none), metal::memory_order_relaxed); }

MEANING("First of the rows added to a count, or vector_none where that would pass 32 bits, which ends the counting") auto claimed(device uint& total, device uint& maximum, const ulong wanted = 1UL)
    -> uint {
    const uint2 range = reserved(counter(total), wanted, vector_none - 1U);
    range.y != 0U ? exceed(maximum) : void();
    return range.y != 0U ? uint(vector_none) : range.x;
}

auto held_in(const uint room, const uint first, const uint count) -> bool { return first <= room && count <= room - first; }

auto columns_between(const uint first, const uint end) -> uint { return end > first ? metal::insert_bits(0U, ~0U, first, end - first) : 0U; }

auto transposed(const uint bits, const uint lane) -> uint {
    return fold(Steps<uint(__builtin_ctz(simd_lanes))>(), uint3(bits, ~0U >> (simd_lanes / 2U), simd_lanes / 2U), [&](const uint, const uint3 held) {
        const uint low = held.y;
        const uint stride = held.z;
        const uint peer = metal::simd_shuffle_xor(held.x, ushort(stride));
        const uint word = (lane & stride) == 0U ? (held.x & low) | ((peer & low) << stride) : (held.x & ~low) | ((peer & ~low) >> stride);
        return uint3(word, low ^ (low << (stride / 2U)), stride / 2U);
    }).x;
}

[[gnu::noinline]] auto Outline_arc_writer::operator()(const Quadratic_curve traced) const -> void {
    const float2 start = snap_to_subpixel_grid(traced.start);
    const float2 end = snap_to_subpixel_grid(traced.end);
    const float2 low = metal::min3(start, traced.control, end);
    const float2 high = metal::max3(start, traced.control, end);
    const float2 control = high.x < region.low.x ? 0.5F * (start + end) : traced.control;
    const auto stored = [&] {
        const uint slot = claimed(totals.found.arcs, totals.most);
        slot < capacity ? void(arcs[slot] = {packed_float2(start), packed_float2(control), packed_float2(end), placed, channels}) : void();
    };
    metal::any(low != high) && metal::all(low <= region.high) && high.y >= region.low.y ? stored() : void();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PLACEMENTS]

[[kernel]] void vector_window_open(device vector_totals& totals [[buffer(0)]],
    const device uint* const places [[buffer(1)]],
    const device uint* const strips [[buffer(2)]],
    const device uint* const curves [[buffer(3)]],
    constant vector_window& window [[buffer(4)]]) {
    const uint count = window.instance_count;
    vector_totals made{};
    made.room = window.room;
    const auto opened = [&] {
        const bool wrapped = wrapped_sum(strips, count, ~0U / (vector_window_tiles * vector_window_strips));
        const auto fits = [&](const uint end) { return places[end] <= window.room.placed && strips[end] <= window.room.strips; };
        const uint last = wrapped ? 0U : fits(count) ? count : partition_point(0U, count, [&](const uint index) { return fits(index + 1U); });
        made.found.placed = places[count];
        made.found.strips = strips[count];
        made.found.curves = curves[count];
        made.strips = strips[last];
        made.most = wrapped ? uint(vector_none) : 0U;
    };
    count > 0U ? opened() : void();
    totals = made;
}

[[kernel]] void vector_place_levels(const device uchar* const drawing [[buffer(0)]],
    device vector_level* const levels [[buffer(1)]],
    constant vector_window& window [[buffer(2)]],
    constant vector_batch* const batches [[buffer(3)]]) {
    const uint index = grid_index().x;
    const Arrangement arrangement{{drawing}, window, batches};
    const uint owner = partition_point(0U, window.batch_count, [&](const uint at) { return batches[at].first_placed_level <= index; }) - 1U;
    constant vector_batch& batch = batches[owner];
    const uint copy = (index - batch.first_placed_level) / batch.level_count;
    const uint level = batch.first_level + (index - batch.first_placed_level) % batch.level_count;
    const device vector_level* const own = arrangement.drawing.levels() + level;
    const vector_level stated = own[0U];
    const uint around = window.root != vector_none ? arrangement.drawing.levels()[window.root].depth : 0U;
    const bool inside = stated.last <= batch.first_level + batch.level_count;
    const auto bare = [&] { return mask_value(own[1U], arrangement.drawing.values(), window.encoding, float4(0.0F)); };
    levels[index] = {
        arrangement.placed_level(stated.parent, owner, copy),
        inside ? index + stated.last - level : arrangement.placed_level(stated.last, vector_none, 0U),
        vector_none,
        stated.depth - metal::min(stated.depth, around),
        stated.first_value,
        stated.value_count,
        stated.opacity,
        (stated.flags & vector_level_flags_masked) != 0 ? bare() : 1.0F,
        stated.backdrop,
        stated.weights,
        stated.id,
        stated.blend_mode,
        stated.flags
    };
}

[[kernel]] void vector_place_counts(const device uchar* const drawing [[buffer(0)]],
    device uint* const places [[buffer(1)]],
    device uint* const strips [[buffer(2)]],
    device uint* const curves [[buffer(3)]],
    constant vector_window& window [[buffer(4)]],
    constant vector_batch* const batches [[buffer(5)]]) {
    const uint index = grid_index().x;
    const Arrangement arrangement{{drawing}, window, batches};
    const Placed_instance own = arrangement.instance_at(index);
    const vector_tile_range tiles = arrangement.shown(own, arrangement.space(own));
    const bool seen = tiles.extent.x > 0U;
    places[index] = uint(seen);
    strips[index] = tiles.extent.y * strips_across(tiles);
    curves[index] = seen ? arrangement.drawing.items()[own.item].curve_count : 0U;
}

[[kernel]] void vector_place(const device uchar* const drawing [[buffer(0)]],
    const device uint* const places [[buffer(1)]],
    const device uint* const strip_rows [[buffer(2)]],
    const device uint* const curves [[buffer(3)]],
    device vector_placed* const placed [[buffer(4)]],
    device vector_strip* const strips [[buffer(5)]],
    device vector_level* const levels [[buffer(6)]],
    const device vector_totals& totals [[buffer(7)]],
    constant vector_window& window [[buffer(8)]],
    constant vector_batch* const batches [[buffer(9)]],
    constant vector_measured_instance* const spans [[buffer(10)]]) {
    const uint index = grid_index().x;
    const Arrangement arrangement{{drawing}, window, batches};
    const Placed_instance own = arrangement.instance_at(index);
    const device vector_item& item = arrangement.drawing.items()[own.item];
    const Placed_space space = arrangement.space(own);
    const vector_tile_range tiles = arrangement.shown(own, space);
    const uint at = places[index];
    const uint first = strip_rows[index];
    const uint count = strip_rows[index + 1U] - first;
    const bool drawn = places[index + 1U] != at && at < window.room.placed;
    const bool fits = first < totals.strips;
    const uint level = arrangement.placed_level(item.level, own.batch, own.copy);
    const auto measured = [&] {
        const uint found = partition_point(0U, window.span_count, [&](const uint row) { return spans[row].instance < index; });
        return found < window.span_count && spans[found].instance == index ? spans[found].first_span : uint(vector_none);
    };
    const auto stored = [&] {
        const uint first_span = measured();
        const vector_tile_range none{uint2(0U), uint2(0U)};
        const packed_float3x3 matrix{packed_float3(space.matrix[0]), packed_float3(space.matrix[1]), packed_float3(space.matrix[2])};
        const uint stroke = item.stroke;
        const vector_unit unit = stroke != vector_none ? arrangement.drawing.strokes()[stroke].unit : vector_unit_user;
        const bool scaled = unit != vector_unit_user && unit != vector_unit_drawing && first_span == vector_none;
        const float pixels = vector_length_in_pixels({1.0F, unit}, window.viewport);
        placed[at] = {
            matrix,
            packed_float4(space.tint),
            own.item,
            own.batch,
            level,
            first,
            curves[index],
            fits ? tiles : none,
            arrangement.seed(own),
            (scaled ? Arrangement::plane_scale(space.matrix) : 1.0F) / pixels,
            first_span,
            packed_float4(space.axes),
            own.copy
        };
        each(Steps<vector_window_tiles * vector_window_strips>(fits ? count : 0U), [&](const uint strip) { strips[first + strip] = {0U, 0U, 0, vector_none, at}; });
    };
    drawn ? stored() : void();
    item.paint == vector_none ? void(levels[level].clip = drawn ? at : uint(vector_none)) : void();
}

// --- [OUTLINES]

[[kernel]] void vector_pieces(const device uchar* const drawing [[buffer(0)]],
    const device vector_placed* const placed [[buffer(1)]],
    device vector_piece* const pieces [[buffer(2)]],
    device vector_totals& totals [[buffer(3)]],
    constant vector_window& window [[buffer(4)]],
    const device vector_span* const view_spans [[buffer(5)]]) {
    const uint position = grid_index().x;
    const Outline_rows rows{{drawing}, view_spans};
    const auto listed = [&](const uint at, const uint curve, const float2 range, const uint dash) {
        const uint slot = claimed(totals.found.pieces, totals.most);
        slot < window.room.pieces ? void(pieces[slot] = {at, curve, dash, range.x, range.y}) : void();
    };
    const auto divided = [&] {
        const uint count = metal::min(totals.found.placed, window.room.placed);
        const uint at = partition_point(0U, count, [&](const uint index) { return placed[index].preceding_curves <= position; }) - 1U;
        const device vector_placed& shape = placed[at];
        const device vector_item& item = rows.drawing.items()[shape.item];
        const uint curve = item.first_curve + position - shape.preceding_curves;
        const auto stroked = [&] {
            const Placed_outline outline = Placed_outline::of(shape);
            const device float* const dashes = rows.drawing.rows<float>(rows.drawing.header().dashes);
            stroke_pieces(rows.source(shape, item.first_curve),
                rows.drawing.strokes()[item.stroke],
                dashes,
                rows.contour_of(curve),
                curve,
                rows.frame(shape, rows.drawing.strokes()[item.stroke], window),
                outline.region,
                [&](const float2 range, const uint dash) { listed(at, curve, range, dash); });
        };
        shape.tiles.extent.x > 0U && curve - item.first_curve < item.curve_count ? (item.stroke != vector_none ? stroked() : listed(at, curve, float2(0.0F), 0U)) : void();
    };
    (position < totals.found.curves && window.room.placed > 0U) ? divided() : void();
}

[[kernel]] void vector_arcs(const device uchar* const drawing [[buffer(0)]],
    const device vector_placed* const placed [[buffer(1)]],
    const device vector_piece* const pieces [[buffer(2)]],
    device vector_arc* const arcs [[buffer(3)]],
    device vector_totals& totals [[buffer(4)]],
    constant vector_window& window [[buffer(5)]],
    const device vector_span* const view_spans [[buffer(6)]]) {
    const uint position = grid_index().x;
    const Outline_rows rows{{drawing}, view_spans};
    const auto drawn = [&] {
        const vector_piece piece = pieces[position];
        const device vector_placed& shape = placed[piece.placed];
        const device vector_item& item = rows.drawing.items()[shape.item];
        const device vector_curve* const curves = rows.curves();
        const Placed_outline outline = Placed_outline::of(shape);
        const float flatness = metal::max(window.flatness, 1.0F / float(vector_pixel_steps));
        const vector_span span = rows.drawing.rows<vector_span>(rows.drawing.header().spans)[piece.curve];
        const auto sink = [&](const uint channels) { return Outline_arc_writer{outline.region, arcs, totals, window.room.arcs, piece.placed, channels}; };
        const auto filled = [&] {
            const vector_contour contour = rows.drawing.rows<vector_contour>(rows.drawing.header().contours)[span.contour];
            const Cubic_curve curve = cubic_curve(curves[piece.curve]);
            Outline_tracer{outline.projection, flatness, sink(span.channels)}.fill(curve, outline.region);
            piece.curve + 1U == contour.first_curve + contour.curve_count ? Outline_tracer{outline.projection, flatness, sink(span.closing)}.side(curve.end, float2(curves[contour.first_curve].start))
                                                                          : void();
        };
        const auto stroked = [&] {
            const device vector_station* const stations = rows.drawing.rows<vector_station>(rows.drawing.header().stations);
            const Placed_stroke held =
                Placed_stroke::of(rows.source(shape, item.first_curve), rows.drawing.strokes()[item.stroke], stations, piece, rows.frame(shape, rows.drawing.strokes()[item.stroke], window));
            Outline_tracer{held.frame.shown(), flatness, sink(span.channels)}.stroke(held, shape.seed, outline.region);
        };
        item.stroke != vector_none ? stroked() : filled();
    };
    position < metal::min(totals.found.pieces, window.room.pieces) ? drawn() : void();
}

[[kernel]] void vector_middles(const device uchar* const drawing [[buffer(0)]],
    const device vector_level* const levels [[buffer(1)]],
    const device vector_placed* const placed [[buffer(2)]],
    const device vector_piece* const pieces [[buffer(3)]],
    device vector_edge* const middles [[buffer(4)]],
    device vector_totals& totals [[buffer(5)]],
    constant vector_window& window [[buffer(6)]],
    constant vector_distance_part& part [[buffer(7)]],
    const device vector_span* const view_spans [[buffer(8)]]) {
    const uint position = grid_index().x;
    const Outline_rows rows{{drawing}, view_spans};
    const auto traced = [&] {
        const vector_piece piece = pieces[position];
        const device vector_placed& shape = placed[piece.placed];
        const device vector_item& item = rows.drawing.items()[shape.item];
        const bool seen = shape.level == vector_none || (levels[shape.level].flags & vector_level_flags_unseen) == 0;
        const float2 extent(window.extent[0], window.extent[1]);
        const auto sink = [&](const Quadratic_curve arc, const vector_run run) {
            const float2 half_width = metal::abs(float2(run.half_width));
            const float reach = metal::max(half_width.x, half_width.y) + part.reach;
            const bool near = metal::all(metal::min3(arc.start, arc.control, arc.end) - reach <= extent) && metal::all(metal::max3(arc.start, arc.control, arc.end) + reach >= 0.0F);
            const auto stored = [&] {
                const uint slot = claimed(totals.found.middles, totals.most);
                const float side = run.half_width.x + run.half_width.y < 0.0F ? -1.0F : 1.0F;
                slot < window.room.middles
                    ? void(middles[slot] = {packed_float2(arc.start), packed_float2(arc.control), packed_float2(arc.end), run.along, packed_float2(half_width), side, field_none})
                    : void();
            };
            near ? stored() : void();
        };
        const auto stroked = [&] {
            const device vector_station* const stations = rows.drawing.rows<vector_station>(rows.drawing.header().stations);
            const float flatness = metal::max(window.flatness, 1.0F / float(vector_pixel_steps));
            const Placed_stroke held =
                Placed_stroke::of(rows.source(shape, item.first_curve), rows.drawing.strokes()[item.stroke], stations, piece, rows.frame(shape, rows.drawing.strokes()[item.stroke], window), true);
            Outline_tracer{held.frame.shown(), flatness, sink}.middle(held);
        };
        (seen && item.stroke != vector_none) ? stroked() : void();
    };
    position < metal::min(totals.found.pieces, window.room.pieces) ? traced() : void();
}

// --- [STRIPS]

[[kernel]] void vector_crossings(const device vector_placed* const placed [[buffer(0)]],
    const device vector_arc* const arcs [[buffer(1)]],
    device vector_strip* const strips [[buffer(2)]],
    const device vector_totals& totals [[buffer(3)]],
    constant vector_window& window [[buffer(4)]]) {
    const uint index = grid_index().x;
    const auto traced = [&] {
        const vector_arc arc = arcs[index];
        const device vector_placed& shape = placed[arc.placed];
        const vector_tile_range tiles = shape.tiles;
        const uint across = strips_across(tiles);
        const auto cross = [&](const uint2 tile, const Quadratic_curve, const auto) {
            const Strip_place at = strip_at(shape, tile);
            metal::atomic_fetch_or_explicit(&counter(strips[at.strip].crossed), at.bit(), metal::memory_order_relaxed);
        };
        const auto turn = [&](const int entry, const uint row, const int heading) {
            const uint from = entry < int(tiles.first.x) ? 0U : uint(entry) / vector_strip_tiles - tiles.first.x / vector_strip_tiles + 1U;
            const uint base = shape.first_strip + (row - tiles.first.y) * across;
            each(Steps<vector_window_strips>(metal::subsat(across, from)),
                [&](const uint strip) { metal::atomic_fetch_add_explicit(&reinterpret_cast<device metal::atomic_int&>(strips[base + from + strip].winding), heading, metal::memory_order_relaxed); });
        };
        Tile_walk{tiles}(arc, cross, turn);
    };
    index < metal::min(totals.found.arcs, window.room.arcs) ? traced() : void();
}

[[kernel]] void vector_tile_rows(
    device vector_strip* const strips [[buffer(0)]], device vector_tile* const tiles [[buffer(1)]], device vector_totals& totals [[buffer(2)]], constant vector_window& window [[buffer(3)]]) {
    const uint index = grid_index().x;
    const bool held = index < totals.strips && strips[index].crossed != 0U;
    const uint count = held ? metal::popcount(strips[index].crossed) : 0U;
    const uint first = claimed(totals.found.tiles, totals.most, count);
    const bool fits = held && held_in(window.room.tiles, first, count);
    fits ? void(strips[index].first_tile = first) : void();
    each(Steps<vector_strip_tiles>(fits ? count : 0U), [&](const uint tile) { tiles[first + tile] = {0, 0U, 0U, vector_none}; });
}

[[kernel]] void vector_tile_counts(const device vector_placed* const placed [[buffer(0)]],
    const device vector_arc* const arcs [[buffer(1)]],
    const device vector_strip* const strips [[buffer(2)]],
    device vector_tile* const tiles [[buffer(3)]],
    device vector_totals& totals [[buffer(4)]],
    constant vector_window& window [[buffer(5)]]) {
    const uint index = grid_index().x;
    const auto traced = [&] {
        const vector_arc arc = arcs[index];
        const vector_tile_range range = placed[arc.placed].tiles;
        const auto cross = [&](const uint2 tile, const Quadratic_curve, const auto) {
            const uint row = shape_tile(placed, strips, arc.placed, tile).row;
            row != vector_none && reserve_range(counter(tiles[row].count), 1UL, vector_none - 1U).y != 0U ? exceed(totals.most) : void();
        };
        const auto turn = [&](const int entry, const uint across, const int heading) {
            const uint row = entry >= int(range.first.x) ? shape_tile(placed, strips, arc.placed, uint2(uint(entry), across)).row : uint(vector_none);
            row != vector_none ? void(metal::atomic_fetch_add_explicit(&reinterpret_cast<device metal::atomic_int&>(tiles[row].backdrop), heading, metal::memory_order_relaxed)) : void();
        };
        Tile_walk{range}(arc, cross, turn);
    };
    index < metal::min(totals.found.arcs, window.room.arcs) ? traced() : void();
}

[[kernel]] void vector_tile_windings(const device uchar* const drawing [[buffer(0)]],
    const device vector_placed* const placed [[buffer(1)]],
    device vector_strip* const strips [[buffer(2)]],
    device vector_tile* const tiles [[buffer(3)]],
    device vector_crowded_tile* const crowded [[buffer(4)]],
    device vector_totals& totals [[buffer(5)]],
    constant vector_window& window [[buffer(6)]]) {
    struct Counts {
        ulong segments;
        uint most;
        uint dense;
        uint partitioned;
    };

    struct Walk {
        uint left;
        int winding;
        uint next;
        uint covered;
        uint slot;
        uint dense;
        uint partitioned;
        uint area;
    };

    const uint index = grid_index().x;
    const bool held = index < totals.strips;
    const vector_strip strip = held ? strips[index] : vector_strip{0U, 0U, 0, vector_none, 0U};
    const device vector_placed& shape = placed[strip.placed];
    const device vector_item& item = Drawing_block{drawing}.items()[held ? shape.item : 0U];
    const vector_tile_range range = held ? shape.tiles : vector_tile_range{};
    const vector_fill_rule rule = held ? item.fill_rule : vector_fill_rule_nonzero;
    const uint count = strip.first_tile != vector_none ? metal::popcount(strip.crossed) : 0U;
    const uint2 within = held ? uint2((index - shape.first_strip) % strips_across(range), (index - shape.first_strip) / strips_across(range)) : uint2(0U);
    const uint base = (range.first.x / vector_strip_tiles + within.x) * vector_strip_tiles;
    const uint low = metal::max(range.first.x, base) - base;
    const uint high = metal::min(range.first.x + range.extent.x, base + vector_strip_tiles) - base;
    const auto partitioned = [](const uint segments) { return uint(segments > vector_dense_segments); };
    const auto dense = [](const uint segments) { return uint(segments > vector_pixel_segments && segments <= vector_dense_segments); };
    const Counts counts = fold(Steps<vector_strip_tiles>(count), Counts{}, [&](const uint tile, const Counts sum) {
        const uint segments = tiles[strip.first_tile + tile].count;
        return Counts{sum.segments + segments, metal::max(sum.most, segments), sum.dense + dense(segments), sum.partitioned + partitioned(segments)};
    });
    const uint slot = claimed(totals.found.segments, totals.most, counts.segments);
    const uint first_area = claimed(totals.found.crowded, totals.most, counts.dense + counts.partitioned);
    const bool fits = held_in(window.room.crowded, first_area, counts.dense + counts.partitioned);
    const uint first_dense = claimed(totals.dense, totals.most, fits ? counts.dense : 0U);
    const uint first_partitioned = claimed(totals.partitioned, totals.most, fits ? counts.partitioned : 0U);
    const bool counted = metal::all(uint4(slot, first_dense, first_partitioned, first_area) != uint(vector_none));
    const auto filled = [&](const int winding, const uint from, const uint to) { return winding_filled(winding, rule) ? columns_between(from, to) : 0U; };
    const Walk start{strip.crossed, strip.winding, low, 0U, slot, first_dense, first_partitioned, first_area};
    const Walk ended = fold(Steps<vector_strip_tiles>(counted ? count : 0U), start, [&](const uint tile, const Walk at) {
        const uint row = strip.first_tile + tile;
        const uint column = metal::ctz(at.left);
        const vector_tile own = tiles[row];
        const bool listed = own.count > vector_pixel_segments;
        const bool late = own.count > vector_dense_segments;
        const uint place = late ? window.room.crowded - 1U - at.partitioned : at.dense;
        tiles[row] = {at.winding, at.slot + own.count, own.count, listed ? at.area : uint(vector_none)};
        (fits && listed) ? void(crowded[place] = {strip.placed, row, (base + column) | ((range.first.y + within.y) << 16U)}) : void();
        return Walk{
            at.left & (at.left - 1U),
            at.winding + own.backdrop,
            column + 1U,
            at.covered | filled(at.winding, at.next, column),
            at.slot + own.count,
            at.dense + dense(own.count),
            at.partitioned + partitioned(own.count),
            at.area + uint(listed)
        };
    });
    const uint covered = held ? ended.covered | filled(ended.winding, ended.next, high) : 0U;
    held ? void(strips[index].covered = covered) : void();
    claimed(totals.found.references, totals.most, held && item.paint != vector_none ? metal::popcount(strip.crossed | covered) : 0U);
    metal::atomic_fetch_max_explicit(&counter(totals.most), counts.most, metal::memory_order_relaxed);
}

[[kernel]] void vector_segments(const device vector_placed* const placed [[buffer(0)]],
    const device vector_arc* const arcs [[buffer(1)]],
    const device vector_strip* const strips [[buffer(2)]],
    device vector_tile* const tiles [[buffer(3)]],
    device vector_segment* const segments [[buffer(4)]],
    const device vector_totals& totals [[buffer(5)]],
    constant vector_window& window [[buffer(6)]]) {
    const uint index = grid_index().x;
    const auto traced = [&] {
        const vector_arc held = arcs[index];
        const auto cross = [&](const uint2 tile, const Quadratic_curve arc, const auto crossing) {
            const uint row = shape_tile(placed, strips, held.placed, tile).row;
            const auto stored = [&] {
                const uint slot = metal::atomic_fetch_sub_explicit(&counter(tiles[row].first), 1U, metal::memory_order_relaxed) - 1U;
                slot < window.room.segments ? void(segments[slot] = {packed_float2(arc.start), packed_float2(arc.control), packed_float2(arc.end), crossing(), index}) : void();
            };
            row != vector_none ? stored() : void();
        };
        Tile_walk{placed[held.placed].tiles}(held, cross, [](const int, const uint, const int) {});
    };
    totals.most != vector_none && index < metal::min(totals.found.arcs, window.room.arcs) ? traced() : void();
}

[[kernel]] void vector_dense_areas(const device uchar* const drawing [[buffer(0)]],
    const device vector_placed* const placed [[buffer(1)]],
    const device vector_tile* const tiles [[buffer(2)]],
    const device vector_segment* const segments [[buffer(3)]],
    const device vector_crowded_tile* const crowded [[buffer(4)]],
    device uint* const areas [[buffer(5)]],
    device int* const checkpoints [[buffer(6)]],
    constant vector_window& window [[buffer(7)]],
    constant vector_dense_request& request [[buffer(8)]]) {
    const uint3 position = grid_index();
    const bool partitioned = request.tail != 0U;
    const vector_crowded_tile own = crowded[partitioned ? request.tail - 1U - position.y : position.y];
    const uint2 pixel = uint2(own.place & 0xFFFFU, own.place >> 16U) * vector_tile_side + uint2(position.x % vector_tile_side, position.x / vector_tile_side);
    const Tile_outlines outlines{window, tiles, segments, areas};
    const vector_tile held = tiles[own.tile];
    const vector_fill_rule rule = Drawing_block{drawing}.items()[placed[own.placed].item].fill_rule;
    device uint* const destination = areas + Tile_outlines::stored(held, pixel);
    const uint first = request.chunk * vector_dense_segments;
    const auto computed = [&] {
        const bool last = held.count - first <= vector_dense_segments;
        const Pixel_winding before = first == 0U ? Pixel_winding::initial(held.backdrop) : Pixel_winding::read(destination);
        const Pixel_winding sum = outlines.winding<vector_dense_segments>(held, float2(pixel), before, first);
        const int least = int(metal::floor(sum.mean));
        const size_t texel = size_t(position.y) * vector_tile_pixels + position.x;
        const uint2 samples = fold(Steps<vector_sample_rows>(), uint2(0U), [&](const uint row, const uint2 prior) {
            device int* const changes = partitioned ? checkpoints + (texel * vector_sample_rows + row) * vector_sample_columns : checkpoints;
            const uint2 seen = outlines.sample_chunk(held, rule, float2(pixel), row, first, least, changes);
            last ? void(destination[row + 1U] = seen.x) : void();
            return prior + uint2(metal::popcount(seen.x), seen.y);
        });
        const bool exact = rule == vector_fill_rule_nonoverlapping || sum.divided_once() || samples.y == 0U;
        const float area = exact ? sum.area(rule) : float(samples.x) / float(vector_sample_rows * vector_sample_columns);
        last ? void(*destination = as_type<uint>(area)) : sum.write(destination);
    };
    first < held.count ? computed() : void();
}

// --- [LISTS]

[[kernel, required_threads_per_threadgroup(simd_lanes, 1U, 1U)]] void vector_row_lists(const device uchar* const drawing [[buffer(0)]],
    const device vector_placed* const placed [[buffer(1)]],
    device vector_row_shapes* const rows [[buffer(2)]],
    device uint* const shapes [[buffer(3)]],
    device vector_totals& totals [[buffer(4)]],
    constant vector_window& window [[buffer(5)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint row = grid_group(group, uint2(simd_lanes, 1U)).x;
    const uint count = metal::min(totals.found.placed, window.room.placed);
    const Steps<vector_instance_limit / simd_lanes> steps(vector_steps(count, simd_lanes));
    const auto meets = [&](const uint batch) {
        const uint shape = batch * simd_lanes + lane;
        const auto crossed = [&] {
            const vector_tile_range tiles = placed[shape].tiles;
            return row >= tiles.first.y && row - tiles.first.y < tiles.extent.y && Drawing_block{drawing}.items()[placed[shape].item].paint != vector_none;
        };
        return uint(shape < count && crossed());
    };
    const uint total = metal::simd_sum(fold(steps, 0U, [&](const uint batch, const uint held) { return held + meets(batch); }));
    const uint first = metal::simd_broadcast_first(claimed(totals.found.row_shapes, totals.most, lane == 0U ? total : 0U));
    const bool fits = held_in(window.room.row_shapes, first, total);
    fold(fits ? steps : Steps<vector_instance_limit / simd_lanes>(0U), first, [&](const uint batch, const uint slot) {
        const uint kept = meets(batch);
        const uint at = slot + metal::simd_prefix_exclusive_sum(kept);
        kept != 0U ? void(shapes[at] = batch * simd_lanes + lane) : void();
        return slot + metal::simd_sum(kept);
    });
    lane == 0U ? void(rows[row] = {first, fits ? total : 0U}) : void();
}

[[kernel, required_threads_per_threadgroup(simd_lanes, 1U, 1U)]] void vector_tile_lists(const device uchar* const drawing [[buffer(0)]],
    const device vector_placed* const placed [[buffer(1)]],
    const device vector_strip* const strips [[buffer(2)]],
    const device vector_level* const levels [[buffer(3)]],
    const device vector_row_shapes* const rows [[buffer(4)]],
    const device uint* const shapes [[buffer(5)]],
    device vector_tile_list* const lists [[buffer(6)]],
    device uint* const deep [[buffer(7)]],
    device vector_reference* const references [[buffer(8)]],
    device vector_totals& totals [[buffer(9)]],
    constant vector_window& window [[buffer(10)]],
    const uint2 local [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    struct Listing {
        uint members;
        uint hidden;
        uint count;
        uint linear;
        ulong steps;
        uint depth;
        Clip_cover clip;
    };

    const uint2 group = grid_group(local, uint2(simd_lanes, 1U));
    const uint2 grid = window_grid(window);
    const uint2 tile(group.x * simd_lanes + lane, group.y);
    const vector_row_shapes row = rows[group.y];
    const Steps<vector_instance_limit / simd_lanes> steps(vector_steps(row.count, simd_lanes));
    const Drawing_block block{drawing};
    const auto strip_of = [&](const uint index) {
        const device vector_placed& shape = placed[shapes[row.first + index]];
        const vector_tile_range tiles = shape.tiles;
        const uint first = tiles.first.x / vector_strip_tiles;
        const uint across = strips_across(tiles);
        return group.x >= first && group.x - first < across ? shape.first_strip + (group.y - tiles.first.y) * across + group.x - first : uint(vector_none);
    };
    const auto members_of = [&](const uint batch) {
        const uint index = batch * simd_lanes + lane;
        const uint strip = index < row.count ? strip_of(index) : uint(vector_none);
        const uint bits = strip != vector_none ? strips[strip].crossed | strips[strip].covered : 0U;
        return metal::simd_any(bits != 0U) ? transposed(bits, lane) : 0U;
    };
    const uint most = fold(steps, 0U, [&](const uint batch, const uint sum) { return sum + metal::popcount(members_of(batch)); });
    const uint first = claimed(totals.listed, totals.most, most);
    const bool fits = held_in(window.room.references, first, most);

    const Tile_region region{levels, placed, strips, nullptr, block, {window, nullptr, nullptr, nullptr}, {}, tile};
    const auto clip_cover = [&](const uint level) {
        const Clip_cover open{level, 0U, level != vector_none ? levels[level].depth : 0U, true, true};
        const auto passed = [](const Shape_tile clip, const uint, const Clip_cover held) {
            return Clip_cover{held.level, held.passed + 1U, held.depth, held.shown && clip.met(), held.whole && clip.covered};
        };
        return region.over_levels(level, open, passed, [](const Clip_cover held) { return held.shown; });
    };
    const auto listed = [&](const uint index, const Listing before) {
        const uint shape = shapes[row.first + index];
        const device vector_item& item = block.items()[placed[shape].item];
        const uint level = placed[shape].level;
        const Clip_cover clip = level == before.clip.level ? before.clip : clip_cover(level);
        const Shape_tile here = shape_tile(placed, strips, shape, tile);
        const vector_level_flags flags = level != vector_none ? levels[level].flags : static_cast<vector_level_flags>(vector_level_flags_opaque | vector_level_flags_linear);
        const auto solid = [&] {
            const device vector_paint& paint = block.paints()[item.paint];
            return (block.header().inks == 0U || item.overprint == 0U) && paint.kind == vector_paint_kind_solid && paint.tint[3] == 1.0F && placed[shape].tint[3] == 1.0F
                   && item.blend_mode == shading_blend_mode_normal;
        };
        const bool hides = here.covered && clip.whole && (flags & vector_level_flags_opaque) != 0 && solid();
        const uint slot = hides ? 0U : before.count;
        const bool plain = vector_mode_linear_below(item.blend_mode);
        const uint linear = (flags & vector_level_flags_linear) == 0 ? slot + 2U : !plain ? slot + 1U : hides ? 0U : before.linear;
        (fits && clip.shown) ? void(references[first + before.hidden + before.count] = {shape, here.row}) : void();
        return clip.shown
                   ? Listing{before.members, before.hidden + (hides ? before.count : 0U), slot + 1U, linear, (hides ? 1UL : before.steps) + 1UL + 2UL * clip.passed, metal::max(before.depth, clip.depth), clip}
                   : Listing{before.members, before.hidden, before.count, before.linear, before.steps, before.depth, clip};
    };
    const Listing start{0U, 0U, 0U, 0U, 1UL, 0U, {vector_none, 0U, 0U, true, true}};
    const Listing ended = fold(steps, start, [&](const uint batch, const Listing before) {
        const uint members = members_of(batch);
        const auto among = [](const uint left, const Listing held) { return Listing{left, held.hidden, held.count, held.linear, held.steps, held.depth, held.clip}; };
        return fold(Steps<simd_lanes>(uint(metal::popcount(members))), among(members, before), [&](const uint, const Listing held) {
            return among(held.members & (held.members - 1U), listed(batch * simd_lanes + metal::ctz(held.members), held));
        });
    });
    const bool own = tile.x < grid.x;
    const ulong held_steps = own ? ended.steps * (window.regions + 1U) : 0UL;
    const bool is_deep = own && (held_steps > vector_composite_steps || ended.depth > vector_held_levels);
    const uint place = claimed(totals.deep, totals.most, uint(is_deep));
    const auto stored = [&] {
        const uint at = tile_index(window, tile);
        lists[at] = {first, first + (fits ? ended.hidden : 0U), fits ? ended.count : 0U, ended.linear, is_deep ? place : uint(vector_none)};
        is_deep && place != vector_none ? void(deep[place] = at) : void();
        metal::atomic_fetch_max_explicit(&counter(totals.steps), uint(metal::min(held_steps, vector_none - 1UL)), metal::memory_order_relaxed);
        held_steps >= vector_none ? exceed(totals.most) : void();
    };
    own ? stored() : void();
}

// --- [EDGES]

[[kernel]] void vector_edges(const device uchar* const drawing [[buffer(0)]],
    const device vector_level* const levels [[buffer(1)]],
    const device vector_placed* const placed [[buffer(2)]],
    const device vector_strip* const strips [[buffer(3)]],
    const device vector_tile* const tiles [[buffer(4)]],
    const device vector_arc* const arcs [[buffer(5)]],
    const device vector_segment* const segments [[buffer(6)]],
    const device vector_tile_list* const lists [[buffer(7)]],
    const device vector_reference* const references [[buffer(8)]],
    device vector_edge* const edges [[buffer(9)]],
    device vector_totals& totals [[buffer(10)]],
    constant vector_window& window [[buffer(11)]]) {
    const uint index = grid_index().x;
    const auto traced = [&] {
        const vector_arc held = arcs[index];
        const auto cross = [&](const uint2 tile, const Quadratic_curve arc, const auto) {
            const Tile_region region{levels, placed, strips, references, {drawing}, {window, tiles, segments, nullptr}, lists[tile_index(window, tile)], tile};
            const auto kept = [&](const Quadratic_curve run) {
                const uint slot = claimed(totals.found.edges, totals.most);
                slot < window.room.edges
                    ? void(edges[slot] = {packed_float2(run.start), packed_float2(run.control), packed_float2(run.end), packed_float2(0.0F), packed_float2(0.0F), 1.0F, held.channels})
                    : void();
            };
            (region.list.count > 0U && metal::any(arc.start != arc.end) && !region.whole()) ? Edge_search{region, arc, index}(kept) : void();
        };
        Tile_walk{placed[held.placed].tiles}(held, cross, [](const int, const uint, const int) {});
    };
    const device vector_room& found = totals.found;
    const device vector_room& room = totals.room;
    const bool complete = found.placed <= room.placed && found.curves <= room.curves && found.pieces <= room.pieces && found.arcs <= room.arcs && found.strips <= room.strips
                          && found.tiles <= room.tiles && found.crowded <= room.crowded && found.row_shapes <= room.row_shapes && found.references <= room.references && found.segments <= room.segments
                          && found.middles <= room.middles;
    (complete && index < found.arcs && metal::atomic_load_explicit(&counter(totals.most), metal::memory_order_relaxed) != vector_none) ? traced() : void();
}
