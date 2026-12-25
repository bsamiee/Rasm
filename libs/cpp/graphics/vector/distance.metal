#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/vector/coverage.h"
#include "graphics/vector/paths.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint exposure_parts = 8U;
constexpr constant uint search_steps = 1U << 13U;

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

    auto within(const float reach) const -> Nearest_edge {
        const vector_placement placement = outlines.placements[shape];
        const float side = float(outlines.view.tile_size);
        const float2 origin = float2(placement.outline.first) * side;
        const float2 place = (point - origin) / side;
        const Occupancy occupancy{occupied, placement.outline.extent};
        const uint longest = metal::max(placement.outline.extent.x, placement.outline.extent.y);
        const uint top = longest > 1U ? metal::numeric_limits<uint>::digits - metal::clz(longest - 1U) : 0U;

        struct Search {
            Nearest_edge edge;
            Tile_node node;
            vector_tile tile;
            uint visited;
        };

        const auto measured = [&](const Search held) {
            const uint index = held.tile.first + held.visited;
            const Tile_arc part = Tile_arc::of(outlines.segments[index], point, origin + float2(held.node.at) * side, side);
            const auto nearer = [&] {
                const Quadratic_arc arc = part.arc();
                const Quadratic_nearest nearest = arc.closest(float2(0.0F));
                return metal::length(nearest.offset) < held.edge.distance ? shown(index, arc, nearest.parameter, held.edge) : held.edge;
            };
            const float2 apart = metal::max(metal::max(metal::min(part.whole.start, part.whole.end), -metal::max(part.whole.start, part.whole.end)), 0.0F);
            return Search{metal::length(apart) < held.edge.distance && part.held() ? nearer() : held.edge, held.node, held.tile, held.visited + 1U};
        };
        const auto moved = [&](const Search held) {
            const Tile_node node = held.node;
            const uint size = 1U << (top - node.level);
            const uint2 low = node.at * size;
            const float2 gap = metal::max(metal::max(float2(low) - place, place - float2(low + size)), 0.0F) * side;
            const bool near = metal::length(gap) < held.edge.distance && occupancy.any(low, low + size);
            const vector_tile none{0, 0U, 0U, vector_none};
            const auto opened = [&] {
                const vector_tile tile = outlines.tiles[placement.first_tile + node.at.y * placement.outline.extent.x + node.at.x];
                return Search{held.edge, node, tile, 0U};
            };
            return near && node.level == top ? opened() : Search{held.edge, near ? node.entered(place, top) : node.passed(place, top), none, 0U};
        };
        const auto step = [&](const uint, const Search held) {
            const auto finished = [&] { return Search{held.edge, held.node.passed(place, top), {0, 0U, 0U, vector_none}, 0U}; };
            return held.visited < held.tile.count ? measured(held) : held.tile.count > 0U ? finished() : moved(held);
        };
        const Search start{{float2(0.0F), reach}, {uint2(0U), 0U, 0U}, {0, 0U, 0U, vector_none}, 0U};
        const bool drawn = metal::all(placement.outline.extent > 0U);
        return fold(Steps<search_steps>(drawn ? search_steps : 0U), start, step, [](const Search held) { return held.node.pending(); }).edge;
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_occupancy(const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    constant vector_distance_request& request [[buffer(5)]],
    device uint* const occupied [[buffer(6)]],
    constant uint& down [[buffer(7)]],
    const uint line [[thread_position_in_grid]]) {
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
    device vector_exposure* const exposures [[buffer(6)]]) {
    constexpr uint probed = 1U << 11U;
    constexpr uint narrowed = 1U << 8U;
    constexpr uint halvings = 8U;
    constexpr float clearance = 0x1p-7F;
    constexpr float finest = 255.0F;
    const uint index = grid_index().x;
    const vector_segment segment = segments[index];
    const vector_placement placement = placements[request.shape];
    const uint within = segment.tile - placement.first_tile;
    const uint2 tile = placement.outline.first + uint2(within % metal::max(placement.outline.extent.x, 1U), within / metal::max(placement.outline.extent.x, 1U));
    const float side = float(view.tile_size);
    const uint count = tiles[segment.tile].count;
    const Shape_outlines outlines{view, shapes, placements, tiles, segments, nullptr};
    const auto probe = [&] {
        const Tile_arc part = Tile_arc::of(segment, float2(0.0F), float2(tile) * side, side);
        const Quadratic_arc arc = part.arc();
        const auto divides = [&](const auto most, const float t) {
            const float2 along = arc.velocity(t);
            const float2 normal = clearance * safe_normalize(float2(-along.y, along.x));
            return outlines.filled<decltype(most)::value>(request.shape, arc.at(t) + normal) != outlines.filled<decltype(most)::value>(request.shape, arc.at(t) - normal);
        };

        struct Edges {
            vector_exposure exposure;
            bool before;
        };

        const auto edge = [&](const uint at) { return part.held() && (count > probed || divides(metal::integral_constant<uint, probed>{}, float(at) / float(exposure_parts))); };
        const Edges found = fold(Steps<exposure_parts>(), Edges{{}, edge(0U)}, [&](const uint at, const Edges held) {
            const bool after = edge(at + 1U);
            const auto turning = [&] {
                return fold(Steps<halvings>(count <= narrowed ? halvings : 0U), float2(0.0F, 1.0F), [&](const uint, const float2 span) {
                    const float middle = 0.5F * (span.x + span.y);
                    const bool same = divides(metal::integral_constant<uint, narrowed>{}, (float(at) + middle) / float(exposure_parts)) == held.before;
                    return same ? float2(middle, span.y) : float2(span.x, middle);
                });
            };
            const float2 turn = held.before != after ? turning() : float2(0.0F, 1.0F);
            const float2 kept = held.before && after ? float2(0.0F, 1.0F) : held.before ? float2(0.0F, turn.x) : after ? float2(turn.y, 1.0F) : float2(1.0F, 0.0F);
            Edges next{held.exposure, after};
            next.exposure.first[at] = uchar(metal::ceil(kept.x * finest));
            next.exposure.last[at] = uchar(metal::floor(kept.y * finest));
            return next;
        });
        exposures[index] = found.exposure;
    };
    index < view.segment_capacity&& within < placement.outline.extent.x* placement.outline.extent.y ? probe() : void();
}

[[kernel]] void vector_distance(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    const device vector_segment* const segments [[buffer(4)]],
    constant vector_distance_request& request [[buffer(5)]],
    const device vector_exposure* const exposures [[buffer(6)]],
    const device uint* const occupied [[buffer(7)]],
    const device float* const areas [[buffer(8)]]) {
    const uint2 pixel = grid_position();
    const Shape_outlines outlines{view, shapes, placements, tiles, segments, areas};
    const float2 point = shading::sample_position(pixel);
    const Nearest_edge edge = Outline_distance{outlines, exposures, occupied, request.shape, point}.within(request.reach);
    const float coverage = outlines.area(outlines.reference(request.shape, pixel), pixel);
    output.write(float4(outlines.filled<vector_dense_segments>(request.shape, point) ? -edge.distance : edge.distance, edge.offset, coverage), pixel);
}
