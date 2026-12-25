#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/vector/coverage.h"
#include "graphics/vector/paths.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Nearest_edge {
    float2 offset;
    float distance;
    uint visited;
};

struct Outline_distance {
    static constexpr constant uint most_visited = 1U << 18U;

    Shape_outlines outlines;
    uint shape;
    float2 point;

    auto divides(const Quadratic_arc arc, const float t) const -> bool {
        constexpr float clearance = 0x1p-7F;
        const float2 along = arc.velocity(t);
        const float2 normal = clearance * safe_normalize(float2(-along.y, along.x));
        const float2 at = point + arc.at(t);
        return outlines.filled(shape, at + normal) != outlines.filled(shape, at - normal);
    }

    auto exposed(const Quadratic_arc arc, const float nearest, const float end) const -> float {
        constexpr uint probes = 8U;
        constexpr uint halvings = 8U;
        const auto at = [&](const uint probe) { return metal::mix(nearest, end, float(probe) / float(probes)); };
        const uint found =
            fold(Steps<probes>(), probes + 1U, [&](const uint step, const uint) { return divides(arc, at(step + 1U)) ? step + 1U : probes + 1U; }, [](const uint held) { return held > probes; });
        const auto narrowed = [&] {
            return fold(Steps<halvings>(), float2(at(found - 1U), at(found)), [&](const uint, const float2 span) {
                const float middle = 0.5F * (span.x + span.y);
                return divides(arc, middle) ? float2(span.x, middle) : float2(middle, span.y);
            }).y;
        };
        return found <= probes ? narrowed() : NAN;
    }

    auto nearer(const vector_segment segment, const uint crowd, const float2 low, const float2 high, const Nearest_edge held) const -> Nearest_edge {
        constexpr uint sides = 2U;
        constexpr uint probed = 33U * sides;
        const Quadratic_arc whole{float2(segment.start) - point, float2(segment.control) - point, float2(segment.end) - point};
        const float2 apart = metal::max(metal::max(metal::min(whole.start, whole.end), -metal::max(whole.start, whole.end)), 0.0F);
        const auto measured = [&](const float2 range) {
            const Quadratic_arc arc = whole.between(range);
            const Quadratic_nearest nearest = arc.closest(float2(0.0F));
            const auto candidate = [&](const float t, const Nearest_edge best) {
                const float2 offset = arc.at(t);
                const float distance = metal::length(offset);
                return distance < best.distance ? Nearest_edge{offset, distance, best.visited} : best;
            };
            const auto around = [&] {
                return candidate(exposed(arc, nearest.parameter, 1.0F), candidate(exposed(arc, nearest.parameter, 0.0F), {held.offset, held.distance, held.visited + probed * crowd}));
            };
            const float distance = metal::length(nearest.offset);
            const bool affordable = held.visited + probed * crowd <= most_visited;
            return distance >= held.distance ? held : !affordable || divides(arc, nearest.parameter) ? Nearest_edge{nearest.offset, distance, held.visited + sides * crowd} : around();
        };
        const auto entered = [&] {
            const float4 cuts = Quadratic_arc::parameters(whole.start.xyxy, whole.control.xyxy, whole.end.xyxy, float4(low - point, high - point));
            const bool2 level = whole.start == whole.end;
            const float2 enters = metal::select(metal::min(cuts.xy, cuts.zw), float2(0.0F), level);
            const float2 leaves = metal::select(metal::max(cuts.xy, cuts.zw), float2(1.0F), level);
            const float2 range(metal::max(enters.x, enters.y), metal::min(leaves.x, leaves.y));
            return range.x <= range.y ? measured(range) : held;
        };
        return metal::length(apart) < held.distance ? entered() : held;
    }

    auto within(const float reach) const -> Nearest_edge {
        struct Search {
            Nearest_edge edge;
            float cleared;
        };

        const float side = float(outlines.view.tile_size);
        const vector_placement placement = outlines.placements[shape];
        const int2 home = int2(point / side);
        const int2 low = int2(placement.outline.first);
        const int2 high = low + int2(placement.outline.extent) - 1;
        const int2 nearest = metal::max(low - home, home - high);
        const int2 farthest = metal::max(home - low, high - home);
        const float2 inset = point - float2(home) * side;
        const float margin = metal::min(metal::min(inset.x, inset.y), metal::min(side - inset.x, side - inset.y));
        const auto visit = [&](const uint2 tile, const Nearest_edge held) {
            const float2 corner = float2(tile) * side;
            const float2 gap = metal::max(metal::max(corner - point, point - corner - side), 0.0F);
            const auto searched = [&] {
                const vector_tile own = outlines.tiles[outline_tile(placement, tile)];
                const Nearest_edge begun{held.offset, held.distance, held.visited + own.count};
                return outlines.over_segments(own, begun, [&](const vector_segment segment, const Nearest_edge best) { return nearer(segment, own.count, corner, corner + side, best); });
            };
            return metal::length(gap) < held.distance && held.visited < most_visited ? searched() : held;
        };
        const uint first = uint(metal::max3(nearest.x, nearest.y, 0));
        const uint limit = uint(metal::max3(farthest.x, farthest.y, -1) + 1);
        return fold(
            Steps<vector_ring_limit>(metal::subsat(limit, first)),
            Search{{float2(0.0F), reach, 0U}, (float(first) - 1.0F) * side + margin},
            [&](const uint step, const Search held) {
                const uint ring = first + step;
                const int radius = int(ring);
                const int2 from = metal::max(home - radius, low);
                const int2 to = metal::min(home + radius, high) + 1;
                const auto edge = fold(Steps<vector_grid_limit>(uint(metal::max(to.y - from.y, 0))), held.edge, [&](const uint down, const Nearest_edge best) {
                    const uint row = uint(from.y) + down;
                    const bool full = metal::abs(int(row) - home.y) == radius;
                    const int start = full || home.x - radius >= low.x ? from.x : home.x + radius;
                    const uint stride = full ? 1U : 2U * ring;
                    const Steps<vector_grid_limit> steps((uint(metal::max(to.x - start, 0)) + stride - 1U) / stride);
                    return fold(steps, best, [&](const uint across, const Nearest_edge at) { return visit(uint2(uint(start) + across * stride, row), at); });
                });
                return Search{edge, float(radius) * side + margin};
            },
            [](const Search held) { return held.cleared < held.edge.distance && held.edge.visited < most_visited; })
            .edge;
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void vector_distance(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant vector_view& view [[buffer(0)]],
    const device vector_shape* const shapes [[buffer(1)]],
    const device vector_placement* const placements [[buffer(2)]],
    const device vector_tile* const tiles [[buffer(3)]],
    const device vector_segment* const segments [[buffer(4)]],
    constant vector_distance_request& request [[buffer(5)]]) {
    const uint2 pixel = grid_position();
    const Shape_outlines outlines{view, shapes, placements, tiles, segments};
    const float2 point = shading::sample_position(pixel);
    const Nearest_edge edge = Outline_distance{outlines, request.shape, point}.within(request.reach);
    const float coverage = outlines.area(outlines.reference(request.shape, pixel), pixel);
    output.write(float4(outlines.filled(request.shape, point) ? -edge.distance : edge.distance, edge.offset, coverage), pixel);
}
