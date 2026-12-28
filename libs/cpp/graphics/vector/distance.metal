#include <metal_stdlib>

#include "coverage.h"
#include "drawings.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "tiles.h"
#include "windows.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint exposure_parts = sizeof(vector_exposure::first);

// --- [TYPES] ---------------------------------------------------------------------------

struct Nearest_edge {
    float2 offset;
    float distance;
};

struct Tile_arc {
    Quadratic_arc whole;
    float2 range;

    static auto of(const vector_segment segment, const float2 point, const float2 low, const float side) -> Tile_arc {
        const Quadratic_arc whole{float2(segment.start) - point, float2(segment.control) - point, float2(segment.end) - point};
        const float4 cuts = Quadratic_arc::parameters(whole.start.xyxy, whole.control.xyxy, whole.end.xyxy, float4(low, low + side) - point.xyxy);
        const bool2 level = whole.start == whole.end;
        const float2 enters = metal::select(metal::min(cuts.xy, cuts.zw), float2(0.0F), level);
        const float2 leaves = metal::select(metal::max(cuts.xy, cuts.zw), float2(1.0F), level);
        return {whole, float2(metal::max(enters.x, enters.y), metal::min(leaves.x, leaves.y))};
    }

    auto held() const -> bool { return range.x <= range.y; }

    auto arc() const -> Quadratic_arc { return whole.between(range); }
};

struct Occupancy {
    const device uint* sums;
    uint2 extent;

    auto below(const uint2 at) const -> uint { return metal::all(at > 0U) ? sums[(at.y - 1U) * extent.x + at.x - 1U] : 0U; }

    auto any(const uint2 low, const uint2 high) const -> bool {
        const uint2 last = metal::min(high, extent);
        return metal::all(low < last) && below(last) + below(low) != below(uint2(low.x, last.y)) + below(uint2(last.x, low.y));
    }
};

struct Tile_node {
    uint2 at;
    uint path;
    uint level;

    auto quadrant(const float2 point, const uint2 parent, const uint top) const -> uint {
        const uint half_size = 1U << (top - level);
        const bool2 beyond = point >= float2((2U * parent + 1U) * half_size);
        return uint(beyond.x) | (uint(beyond.y) << 1U);
    }

    auto child(const uint2 parent, const uint order, const float2 point, const uint top) const -> uint2 {
        const uint place = order ^ quadrant(point, parent, top);
        return 2U * parent + uint2(place & 1U, place >> 1U);
    }

    auto entered(const float2 point, const uint top) const -> Tile_node {
        const Tile_node below{at, path << 2U, level + 1U};
        return {below.child(at, 0U, point, top), below.path, below.level};
    }

    auto passed(const float2 point, const uint top) const -> Tile_node {
        const uint climb = metal::min(metal::ctz(~path) / 2U, level);
        const Tile_node held{at >> climb, (path >> (2U * climb)) + 1U, level - climb};
        return {held.child(held.at >> 1U, held.path & 3U, point, top), held.path, held.level};
    }

    auto pending() const -> bool { return path >> (2U * level) == 0U; }
};

struct Outline_distance {
    Shape_outlines outlines;
    const device vector_exposure* exposures;
    const device uint* occupied;
    uint shape;
    float2 point;

    auto shown(const uint segment, const Quadratic_arc arc, const float nearest, const Nearest_edge held) const -> Nearest_edge {
        const vector_exposure exposure = exposures[segment];
        const auto span = [&](const uint part) { return (float(part) + float2(exposure.first[part], exposure.last[part]) / 255.0F) / float(exposure_parts); };
        const auto exposed = [&](const uint part) { return exposure.last[part] >= exposure.first[part]; };
        const uint own = metal::min(uint(nearest * float(exposure_parts)), exposure_parts - 1U);
        const auto candidate = [&](const float t, const Nearest_edge best) {
            const float2 offset = arc.at(t);
            const float distance = metal::length(offset);
            return distance < best.distance ? Nearest_edge{offset, distance} : best;
        };
        const float2 around = fold(Steps<exposure_parts>(), float2(-1.0F, 2.0F), [&](const uint part, const float2 best) {
            const float2 within = span(part);
            const float2 clamped(metal::min(within.y, nearest), metal::max(within.x, nearest));
            return !exposed(part) ? best : float2(within.x <= nearest ? metal::max(best.x, clamped.x) : best.x, within.y >= nearest ? metal::min(best.y, clamped.y) : best.y);
        });
        const Nearest_edge before = around.x >= 0.0F ? candidate(around.x, held) : held;
        return exposed(own) && span(own).x <= nearest && span(own).y >= nearest ? candidate(nearest, held) : around.y <= 1.0F ? candidate(around.y, before) : before;
    }

    auto within(const vector_distance_cursor start) const -> vector_distance_cursor {
        const vector_placement placement = outlines.placements[shape];
        const float side = float(outlines.view.tile_size);
        const float2 origin = float2(placement.outline.first) * side;
        const float2 place = (point - origin) / side;
        const uint2 local = uint2(point) / outlines.view.tile_size - placement.outline.first;
        const Occupancy occupancy{occupied, placement.outline.extent};
        const uint longest = metal::max(placement.outline.extent.x, placement.outline.extent.y);
        const uint top = longest > 1U ? metal::numeric_limits<uint>::digits - metal::clz(longest - 1U) : 0U;

        struct Search {
            Nearest_edge edge;
            Tile_node node;
            uint visited;
            int winding;
        };

        const auto measured = [&](const Search held) {
            const vector_tile tile = outlines.tiles[placement.first_tile + held.node.at.y * placement.outline.extent.x + held.node.at.x];
            const uint index = tile.first + held.visited;
            const vector_segment segment = outlines.segments[index];
            const Tile_arc part = Tile_arc::of(segment, point, origin + float2(held.node.at) * side, side);
            const Quadratic_arc arc = part.arc();
            const float2 low = metal::min(arc.control, metal::min(arc.start, arc.end));
            const float2 high = metal::max(arc.control, metal::max(arc.start, arc.end));
            const float2 apart = metal::max(metal::max(low, -high), 0.0F);
            const auto nearer = [&] {
                const Quadratic_nearest nearest = arc.closest(float2(0.0F));
                return metal::length(nearest.offset) < held.edge.distance ? shown(index, arc, nearest.parameter, held.edge) : held.edge;
            };
            const Nearest_edge edge = part.held() && metal::length(apart) < held.edge.distance ? nearer() : held.edge;
            const int winding = held.winding + (metal::all(local == held.node.at) ? Pixel_segment(segment, metal::floor(point)).winding(metal::fract(point)) : 0);
            return held.visited + 1U < tile.count ? Search{edge, held.node, held.visited + 1U, winding} : Search{edge, held.node.passed(place, top), 0U, winding};
        };
        const auto moved = [&](const Search held) {
            const Tile_node node = held.node;
            const uint size = 1U << (top - node.level);
            const uint2 low = node.at * size;
            const float2 gap = metal::max(metal::max(float2(low) - place, place - float2(low + size)), 0.0F) * side;
            const bool near = (metal::all(local - low < size) || metal::length(gap) < held.edge.distance) && occupancy.any(low, low + size);
            return near && node.level == top ? measured(held) : Search{held.edge, near ? node.entered(place, top) : node.passed(place, top), 0U, held.winding};
        };
        const Search cursor{{float2(start.offset), start.distance}, {uint2(start.column, start.row), start.path, start.level}, start.visited, start.winding};
        const bool drawn = metal::all(placement.outline.extent > 0U);
        const Search found = fold(
            Steps<vector_distance_window>(),
            cursor,
            [&](const uint, const Search held) { return held.visited > 0U ? measured(held) : moved(held); },
            [&](const Search held) { return drawn && held.node.pending(); });
        return {packed_float2(found.edge.offset), found.edge.distance, found.visited, ushort(found.node.at.x), ushort(found.node.at.y), found.node.path, found.node.level, found.winding};
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_occupancy(const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    constant vector_distance_request& request [[buffer(5)]],
    device uint* const occupied [[buffer(6)]],
    constant uint& down [[buffer(7)]]) {
    const uint line = grid_index().x;
    const vector_placement placement = placements[request.shape];
    const uint2 extent = placement.outline.extent;
    const auto summed = [&](const uint at, const uint sum) {
        const uint index = down != 0U ? at * extent.x + line : line * extent.x + at;
        const uint next = sum + (down != 0U ? occupied[index] : uint(tiles[placement.first_tile + index].count > 0U));
        occupied[index] = next;
        return next;
    };
    fold(Steps<vector_grid_limit>(line < (down != 0U ? extent.x : extent.y) ? (down != 0U ? extent.y : extent.x) : 0U), 0U, summed);
}

[[kernel]] void vector_exposures(constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    const device vector_segment* const segments [[buffer(4)]],
    constant vector_distance_request& request [[buffer(5)]],
    device vector_exposure* const exposures [[buffer(6)]],
    device vector_exposure_cursor* const cursors [[buffer(7)]]) {
    constexpr uint halvings = metal::numeric_limits<uchar>::digits;
    constexpr uint probes = 1U + exposure_parts * (1U + halvings);
    constexpr uint scale = 1U << halvings;
    constexpr float clearance = 0x1p-7F;
    const uint2 work = grid_position();
    const uint index = work.x;
    const vector_segment segment = segments[index];
    const vector_placement placement = placements[request.shape];
    const uint within = segment.tile - placement.first_tile;
    const bool belongs = within < placement.outline.extent.x * placement.outline.extent.y;
    const vector_exposure_cursor start = belongs && work.y > 1U ? cursors[index] : vector_exposure_cursor{};
    const auto probe = [&] {
        const uint2 tile = placement.outline.first + uint2(within % placement.outline.extent.x, within / placement.outline.extent.x);
        const float side = float(view.tile_size);
        const Shape_outlines outlines{view, shapes, placements, tiles, segments, nullptr};
        const Tile_arc part = Tile_arc::of(segment, float2(0.0F), float2(tile) * side, side);
        const Quadratic_arc arc = part.arc();
        const vector_fill_rule rule = shapes[request.shape].fill_rule;
        const auto measured = [&](const uint, const vector_exposure_cursor held) {
            const bool turning = held.stage > 1U;
            const uint step = turning ? scale >> (uint(held.stage) - 1U) : 0U;
            const float t = (float(held.part) + (turning ? float(held.lower + step) / float(scale) : float(held.stage))) / float(exposure_parts);
            const float2 along = arc.velocity(t);
            const float2 normal = clearance * safe_normalize(float2(-along.y, along.x));
            const float2 point = arc.at(t);
            struct Winding {
                int value;
                bool more;
            };
            const auto winding = [&](const float2 at, const int prior) {
                const float2 pixel = metal::floor(metal::clamp(at, 0.0F, float2(view.width, view.height) - 1.0F));
                const vector_tile entered = tiles[outlines.reference(request.shape, uint2(pixel)).tile];
                const int value = outlines.over_segments<vector_dense_window>(
                    entered, held.first == 0U ? entered.backdrop : prior, [&](const vector_segment piece, const int sum) { return sum + Pixel_segment(piece, pixel).winding(at - pixel); }, held.first);
                return Winding{value, metal::subsat(entered.count, held.first) > vector_dense_window};
            };
            const Winding positive = part.held() ? winding(point + normal, held.positive) : Winding{};
            const Winding negative = part.held() ? winding(point - normal, held.negative) : Winding{};
            const bool edge = winding_filled(positive.value, rule) != winding_filled(negative.value, rule);
            const bool before = held.before != 0U;
            const uint lower = held.lower + (turning && edge == before ? step : 0U);
            const auto finished = [&] {
                const bool after = turning ? !before : edge;
                const float2 turn = float2(lower, lower + 1U) / float(scale);
                const float2 kept = before && after ? float2(0.0F, 1.0F) : before ? float2(0.0F, turn.x) : after ? float2(turn.y, 1.0F) : float2(1.0F, 0.0F);
                exposures[index].first[held.part] = uchar(metal::ceil(kept.x * float(scale - 1U)));
                exposures[index].last[held.part] = uchar(metal::floor(kept.y * float(scale - 1U)));
                return vector_exposure_cursor{0U, 0, 0, uchar(held.part + 1U), 1U, uchar(after), 0U};
            };
            return positive.more || negative.more           ? vector_exposure_cursor{held.first + vector_dense_window, positive.value, negative.value, held.part, held.stage, held.before, held.lower}
                   : held.stage == 0U                       ? vector_exposure_cursor{0U, 0, 0, 0U, 1U, uchar(edge), 0U}
                   : (turning ? step > 1U : edge != before) ? vector_exposure_cursor{0U, 0, 0, held.part, uchar(held.stage + 1U), held.before, uchar(lower)}
                                                            : finished();
        };
        const vector_exposure_cursor found = fold(Steps<probes>(), start, measured, [](const vector_exposure_cursor held) { return held.part < exposure_parts; });
        work.y > 0U ? void(cursors[index] = found) : void();
    };
    belongs&& start.part < exposure_parts ? probe() : void();
}

[[kernel]] void vector_distance(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    const device vector_segment* const segments [[buffer(4)]],
    constant vector_distance_request& request [[buffer(5)]],
    const device vector_exposure* const exposures [[buffer(6)]],
    device uint* const occupied [[buffer(7)]],
    const device uint* const areas [[buffer(8)]]) {
    const uint3 at = grid_index();
    const uint2 pixel = at.xy;
    const Shape_outlines outlines{view, shapes, placements, tiles, segments, areas};
    const float2 point = shading::sample_position(pixel);
    const uint2 extent = placements[request.shape].outline.extent;
    const auto cursor = [&]() -> device vector_distance_cursor& {
        const size_t row = pixel.y % vector_tile_grid(view).y;
        return reinterpret_cast<device vector_distance_cursor*>(occupied + extent.x * extent.y)[row * metal::min(output.get_width(), view.width) + pixel.x];
    };
    const vector_tile_reference own = outlines.reference(request.shape, pixel);
    const vector_distance_cursor start = at.z > 1U ? cursor() : vector_distance_cursor{packed_float2(0.0F), request.reach, 0U, 0U, 0U, 0U, 0U, tiles[own.tile].backdrop};
    const auto searched = [&] {
        const vector_distance_cursor edge = Outline_distance{outlines, exposures, occupied, request.shape, point}.within(start);
        const auto written = [&] {
            const bool inside = winding_filled(edge.winding, shapes[request.shape].fill_rule);
            output.write(float4(inside ? -edge.distance : edge.distance, float2(edge.offset), outlines.area(own, pixel)), pixel);
        };
        at.z > 0U ? void(cursor() = edge) : void();
        at.z == 0U || (edge.path >> (2U * edge.level)) != 0U ? written() : void();
    };
    (start.path >> (2U * start.level)) == 0U ? searched() : void();
}
