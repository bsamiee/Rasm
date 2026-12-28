#include <metal_stdlib>

#include "arrangement.hpp"
#include "drawings.h"
#include "drawings.hpp"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "paints.h"
#include "paths.h"
#include "tiles.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint simd_lanes = vector_strip_tiles;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto counter(device uint& value) -> device metal::atomic_uint& { return reinterpret_cast<device metal::atomic_uint&>(value); }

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

// --- [TYPES] ---------------------------------------------------------------------------

struct Tile_walk {
    vector_tile_range tiles;

    template <typename Cross, typename Turn>
    auto monotone(const Quadratic_arc arc, const thread Cross& cross, const thread Turn& turn) const -> void {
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
        const Quadratic_arc arc{float2(held.start), float2(held.control), float2(held.end)};
        const float2 rise = arc.control - arc.start;
        const float2 bend = (arc.end - arc.control) - rise;
        const float2 turns = metal::select(metal::saturate(-rise / bend), float2(0.0F), bend == 0.0F);
        const float3 cuts(metal::min(turns.x, turns.y), metal::max(turns.x, turns.y), 1.0F);
        fold(Steps<3U>(), float3(arc.start, 0.0F), [&](const uint index, const float3 from) {
            const auto piece = [&] {
                const Quadratic_arc part = arc.between(float2(from.z, cuts[index]));
                const float2 to = snap_to_subpixel_grid(part.end);
                monotone({from.xy, metal::clamp(part.control, metal::min(from.xy, to), metal::max(from.xy, to)), to}, cross, turn);
                return float3(to, cuts[index]);
            };
            return cuts[index] > from.z ? piece() : from;
        });
    }
};

struct Placed_strips {
    const device vector_placed* placed;
    const device vector_strip* strips;

    auto held(const uint shape, const uint2 tile) const -> Strip_place { return strip_at(placed[shape], tile); }

    auto tile_row(const Strip_place at) const -> uint { return at.strip != vector_none && strips[at.strip].first_tile != vector_none ? at.row_in(strips[at.strip]) : uint(vector_none); }
};

struct Clip_cover {
    uint level;
    uint passed;
    uint depth;
    bool shown;
    bool whole;
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PLACING]

[[kernel]] void vector_window_open(device vector_totals& totals [[buffer(0)]], constant vector_window& window [[buffer(1)]]) { totals = {window.room, {}, 0U, 0U, 0U, 0U, 0U, 0U, 0U, 0U, {}}; }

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
    const vector_level stated = arrangement.drawing.levels()[level];
    const uint around = window.root != vector_none ? arrangement.drawing.levels()[window.root].depth : 0U;
    const bool inside = stated.last <= batch.first_level + batch.level_count;
    levels[index] = {
        arrangement.placed_level(stated.parent, owner, copy),
        inside ? index + stated.last - level : arrangement.placed_level(stated.last, vector_none, 0U),
        vector_none,
        stated.depth - metal::min(stated.depth, around),
        stated.first_value,
        stated.value_count,
        stated.opacity,
        stated.outside,
        stated.backdrop,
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
    const vector_tile_range tiles = arrangement.shown(own, arrangement.space(own).matrix);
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
    device vector_totals& totals [[buffer(7)]],
    constant vector_window& window [[buffer(8)]],
    constant vector_batch* const batches [[buffer(9)]],
    constant vector_measured_instance* const spans [[buffer(10)]]) {
    const uint index = grid_index().x;
    const Arrangement arrangement{{drawing}, window, batches};
    const Placed_instance own = arrangement.instance_at(index);
    const device vector_item& item = arrangement.drawing.items()[own.item];
    const Placed_space space = arrangement.space(own);
    const vector_tile_range tiles = arrangement.shown(own, space.matrix);
    const uint at = places[index];
    const uint first = strip_rows[index];
    const uint count = strip_rows[index + 1U] - first;
    const bool drawn = places[index + 1U] != at && at < window.room.placed;
    const bool fits = first + count <= window.room.strips;
    const uint level = arrangement.placed_level(item.level, own.batch, own.copy);
    const auto measured = [&] {
        const uint found = partition_point(0U, window.span_count, [&](const uint row) { return spans[row].instance < index; });
        return found < window.span_count && spans[found].instance == index ? spans[found].first_span : uint(vector_none);
    };
    const auto stored = [&] {
        const uint first_span = measured();
        const vector_tile_range none{uint2(0U), uint2(0U)};
        const metal_packed_float3x3 matrix{packed_float3(space.matrix[0]), packed_float3(space.matrix[1]), packed_float3(space.matrix[2])};
        const uint stroke = item.stroke;
        const bool scaled = stroke != vector_none && arrangement.drawing.strokes()[stroke].space == vector_width_space_pixels && first_span == vector_none;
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
            scaled ? Arrangement::plane_scale(space.matrix) : 1.0F,
            first_span
        };
        each(Steps<vector_window_tiles * vector_window_strips>(fits ? count : 0U), [&](const uint strip) { strips[first + strip] = {0U, 0U, 0, vector_none, at}; });
    };
    const auto counted = [&] {
        totals.found.placed = places[window.instance_count];
        totals.found.strips = strip_rows[window.instance_count];
        totals.found.curves = curves[window.instance_count];
    };
    drawn ? stored() : void();
    item.paint == vector_none ? void(levels[level].clip = drawn ? at : uint(vector_none)) : void();
    index == 0U ? counted() : void();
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
        const auto cross = [&](const uint2 tile, const Quadratic_arc, const auto) {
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
    const bool held = index < metal::min(totals.found.strips, window.room.strips) && strips[index].crossed != 0U;
    const uint count = held ? metal::popcount(strips[index].crossed) : 0U;
    const uint first = reserved(counter(totals.found.tiles), count);
    const bool fits = held && first + count <= window.room.tiles;
    fits ? void(strips[index].first_tile = first) : void();
    each(Steps<vector_strip_tiles>(fits ? count : 0U), [&](const uint tile) { tiles[first + tile] = {0, 0U, 0U, vector_none}; });
}

[[kernel]] void vector_tile_counts(const device vector_placed* const placed [[buffer(0)]],
    const device vector_arc* const arcs [[buffer(1)]],
    const device vector_strip* const strips [[buffer(2)]],
    device vector_tile* const tiles [[buffer(3)]],
    const device vector_totals& totals [[buffer(4)]],
    constant vector_window& window [[buffer(5)]]) {
    const uint index = grid_index().x;
    const auto traced = [&] {
        const vector_arc arc = arcs[index];
        const Placed_strips outline{placed, strips};
        const vector_tile_range range = placed[arc.placed].tiles;
        const auto cross = [&](const uint2 tile, const Quadratic_arc, const auto) {
            const uint row = outline.tile_row(outline.held(arc.placed, tile));
            row != vector_none ? void(metal::atomic_fetch_add_explicit(&counter(tiles[row].count), 1U, metal::memory_order_relaxed)) : void();
        };
        const auto turn = [&](const int entry, const uint across, const int heading) {
            const uint row = entry >= int(range.first.x) ? outline.tile_row(outline.held(arc.placed, uint2(uint(entry), across))) : uint(vector_none);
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
        uint segments;
        uint most;
        uint dense;
        uint partitioned;
        uint words;
    };

    struct Walk {
        uint left;
        int winding;
        uint next;
        uint covered;
        uint slot;
        uint dense;
        uint partitioned;
        uint words;
    };

    const uint index = grid_index().x;
    const bool held = index < metal::min(totals.found.strips, window.room.strips);
    const vector_strip strip = held ? strips[index] : vector_strip{0U, 0U, 0, vector_none, 0U};
    const device vector_placed& shape = placed[strip.placed];
    const device vector_item& item = Drawing_block{drawing}.items()[shape.item];
    const vector_fill_rule rule = held ? item.fill_rule : vector_fill_rule_nonzero;
    const uint count = strip.first_tile != vector_none ? metal::popcount(strip.crossed) : 0U;
    const uint2 within = held ? uint2((index - shape.first_strip) % strips_across(shape.tiles), (index - shape.first_strip) / strips_across(shape.tiles)) : uint2(0U);
    const uint base = (shape.tiles.first.x / vector_strip_tiles + within.x) * vector_strip_tiles;
    const uint low = metal::max(shape.tiles.first.x, base) - base;
    const uint high = metal::min(shape.tiles.first.x + shape.tiles.extent.x, base + vector_strip_tiles) - base;
    const auto partitioned = [](const uint segments) { return uint(segments > vector_dense_segments); };
    const auto dense = [](const uint segments) { return uint(segments > vector_tile_segments && segments <= vector_dense_segments); };
    const Counts counts = fold(Steps<vector_strip_tiles>(count), Counts{}, [&](const uint tile, const Counts sum) {
        const uint segments = tiles[strip.first_tile + tile].count;
        return Counts{metal::addsat(sum.segments, segments), metal::max(sum.most, segments), sum.dense + dense(segments), sum.partitioned + partitioned(segments), sum.words + area_words(segments)};
    });
    const uint slot = reserved(counter(totals.segments), counts.segments);
    const uint first_dense = reserved(counter(totals.dense), counts.dense);
    const uint first_partitioned = reserved(counter(totals.partitioned), counts.partitioned);
    const uint first_word = reserved(counter(totals.areas), counts.words);
    reserved(counter(totals.found.crowded), counts.dense + counts.partitioned);
    const auto filled = [&](const int winding, const uint from, const uint to) { return winding_filled(winding, rule) ? columns_between(from, to) : 0U; };
    const Walk start{strip.crossed, strip.winding, low, 0U, slot, first_dense, first_partitioned, first_word};
    const Walk ended = fold(Steps<vector_strip_tiles>(count), start, [&](const uint tile, const Walk at) {
        const uint row = strip.first_tile + tile;
        const uint column = metal::ctz(at.left);
        const vector_tile own = tiles[row];
        const bool listed = own.count > vector_tile_segments;
        const bool late = own.count > vector_dense_segments;
        const uint place = late ? window.room.crowded - 1U - at.partitioned : at.dense;
        tiles[row] = {at.winding, at.slot + own.count, own.count, listed ? at.words : uint(vector_none)};
        (listed && place < window.room.crowded) ? void(crowded[place] = {strip.placed, row, (base + column) | ((shape.tiles.first.y + within.y) << 16U)}) : void();
        return Walk{
            at.left & (at.left - 1U),
            at.winding + own.backdrop,
            column + 1U,
            at.covered | filled(at.winding, at.next, column),
            at.slot + own.count,
            at.dense + dense(own.count),
            at.partitioned + partitioned(own.count),
            at.words + area_words(own.count)
        };
    });
    const uint covered = held ? ended.covered | filled(ended.winding, ended.next, high) : 0U;
    held ? void(strips[index].covered = covered) : void();
    reserved(counter(totals.found.references), held && item.paint != vector_none ? metal::popcount(strip.crossed | covered) : 0U);
    const uint most = counts.segments >= vector_none - slot ? uint(vector_none) : counts.most;
    metal::atomic_fetch_max_explicit(&counter(totals.most), most, metal::memory_order_relaxed);
}

[[kernel]] void vector_segments(const device vector_placed* const placed [[buffer(0)]],
    const device vector_arc* const arcs [[buffer(1)]],
    const device vector_strip* const strips [[buffer(2)]],
    device vector_tile* const tiles [[buffer(3)]],
    device vector_segment* const segments [[buffer(4)]],
    constant vector_window& window [[buffer(5)]]) {
    const uint index = grid_index().x;
    const vector_arc held = arcs[index];
    const Placed_strips outline{placed, strips};
    const auto cross = [&](const uint2 tile, const Quadratic_arc arc, const auto crossing) {
        const uint row = outline.tile_row(outline.held(held.placed, tile));
        const auto stored = [&] {
            const uint slot = metal::atomic_fetch_sub_explicit(&counter(tiles[row].first), 1U, metal::memory_order_relaxed) - 1U;
            slot < window.segments ? void(segments[slot] = {packed_float2(arc.start), packed_float2(arc.control), packed_float2(arc.end), crossing(), index}) : void();
        };
        row != vector_none ? stored() : void();
    };
    Tile_walk{placed[held.placed].tiles}(held, cross, [](const int, const uint, const int) {});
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
    const Steps<vector_item_limit / simd_lanes> steps(vector_steps(count, simd_lanes));
    const auto meets = [&](const uint batch) {
        const uint shape = batch * simd_lanes + lane;
        const auto crossed = [&] {
            const vector_tile_range tiles = placed[shape].tiles;
            return row >= tiles.first.y && row - tiles.first.y < tiles.extent.y && Drawing_block{drawing}.items()[placed[shape].item].paint != vector_none;
        };
        return uint(shape < count && crossed());
    };
    const uint total = metal::simd_sum(fold(steps, 0U, [&](const uint batch, const uint held) { return held + meets(batch); }));
    const uint first = metal::simd_broadcast_first(metal::simd_is_first() ? metal::atomic_fetch_add_explicit(&counter(totals.found.row_shapes), total, metal::memory_order_relaxed) : 0U);
    const bool fits = first + total <= window.room.row_shapes;
    fold(fits ? steps : Steps<vector_item_limit / simd_lanes>(0U), first, [&](const uint batch, const uint slot) {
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
        uint count;
        uint linear;
        uint steps;
        uint depth;
        Clip_cover clip;
    };

    const uint2 group = grid_group(local, uint2(simd_lanes, 1U));
    const uint2 grid = window_grid(window);
    const uint2 tile(group.x * simd_lanes + lane, group.y);
    const vector_row_shapes row = rows[group.y];
    const Steps<vector_item_limit / simd_lanes> steps(vector_steps(row.count, simd_lanes));
    const Drawing_block block{drawing};
    const Placed_strips outline{placed, strips};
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
    const uint first = reserved(counter(totals.listed), most);
    const bool fits = first + most <= window.room.references;

    const auto clip_cover = [&](const uint level) {
        struct Walk {
            uint level;
            Clip_cover held;
        };

        const auto passed = [&](const uint, const Walk at) {
            const device vector_level& own = levels[at.level];
            const Strip_place clip = own.clip != vector_none ? outline.held(own.clip, tile) : Strip_place{vector_none, 0U};
            const bool crossed = clip.strip != vector_none && (strips[clip.strip].crossed & clip.bit()) != 0U;
            const bool covered = clip.strip != vector_none && (strips[clip.strip].covered & clip.bit()) != 0U;
            const bool free = (own.flags & vector_level_flags_clipped) == 0;
            return Walk{own.parent, {level, at.held.passed + 1U, at.held.depth, at.held.shown && (free || crossed || covered), at.held.whole && (free || covered)}};
        };
        return fold(Steps<vector_nesting_limit>(), Walk{level, {level, 0U, level != vector_none ? levels[level].depth : 0U, true, true}}, passed, [](const Walk at) {
            return at.level != vector_none && at.held.shown;
        }).held;
    };
    const auto listed = [&](const uint index, const Listing before) {
        const uint shape = shapes[row.first + index];
        const device vector_item& item = block.items()[placed[shape].item];
        const uint level = placed[shape].level;
        const Clip_cover clip = level == before.clip.level ? before.clip : clip_cover(level);
        const Strip_place at = outline.held(shape, tile);
        const bool whole = (strips[at.strip].covered & at.bit()) != 0U;
        const vector_level_flags flags = level != vector_none ? levels[level].flags : static_cast<vector_level_flags>(vector_level_flags_opaque | vector_level_flags_linear);
        const auto solid = [&] {
            const device vector_paint& paint = block.paints()[item.paint];
            return paint.kind == vector_paint_kind_solid && paint.tint[3] == 1.0F && placed[shape].tint[3] == 1.0F && item.blend_mode == blending_mode_code_normal;
        };
        const bool hides = whole && clip.whole && (flags & vector_level_flags_opaque) != 0 && solid();
        const uint slot = hides ? 0U : before.count;
        const bool plain = vector_mode_linear_below(item.blend_mode);
        const uint linear = (flags & vector_level_flags_linear) == 0 ? slot + 2U : !plain ? slot + 1U : hides ? 0U : before.linear;
        (fits && clip.shown) ? void(references[first + slot] = {shape, whole ? uint(vector_none) : outline.tile_row(at)}) : void();
        return clip.shown ? Listing{before.members, slot + 1U, linear, (hides ? 0U : before.steps) + 1U + 2U * clip.passed, metal::max(before.depth, clip.depth), clip}
                          : Listing{before.members, before.count, before.linear, before.steps, before.depth, clip};
    };
    const Listing start{0U, 0U, 0U, 1U, 0U, {vector_none, 0U, 0U, true, true}};
    const Listing ended = fold(steps, start, [&](const uint batch, const Listing before) {
        const uint members = members_of(batch);
        const auto among = [](const uint left, const Listing held) { return Listing{left, held.count, held.linear, held.steps, held.depth, held.clip}; };
        return fold(Steps<simd_lanes>(uint(metal::popcount(members))), among(members, before), [&](const uint, const Listing held) {
            return among(held.members & (held.members - 1U), listed(batch * simd_lanes + metal::ctz(held.members), held));
        });
    });
    const bool own = tile.x < grid.x;
    const uint held_steps = own ? ended.steps * (window.regions + 1U) : 0U;
    const bool is_deep = own && (held_steps > vector_composite_steps || ended.depth > vector_held_levels);
    const uint place = reserved(counter(totals.deep), uint(is_deep));
    const auto stored = [&] {
        const uint at = tile.y * grid.x + tile.x;
        lists[at] = {first, fits ? ended.count : 0U, ended.linear, is_deep ? place : uint(vector_none)};
        is_deep ? void(deep[place] = at) : void();
        metal::atomic_fetch_max_explicit(&counter(totals.steps), held_steps, metal::memory_order_relaxed);
    };
    own ? stored() : void();
}
