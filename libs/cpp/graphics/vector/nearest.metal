#include <metal_stdlib>

#include "graphics/shading/fields/paths.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"

#include "coverage.hxx"
#include "distances.hxx"
#include "drawings.h"
#include "drawings.hxx"

// --- [VALUES] --------------------------------------------------------------------------

constant bool multichannel [[function_constant(vector_result_constant_multichannel)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Edge_distance {
    Path_tree edges;

    auto area(const float2 corner, const bool covered) const -> float {
        const auto bound = [&](const device field_tree_node& node) {
            const bool4 met = float4(node.low[0]) < corner.x + 1.0F && float4(node.high[0]) > corner.x && float4(node.low[1]) < corner.y + 1.0F && float4(node.high[1]) > corner.y;
            return metal::select(float4(INFINITY), float4(0.0F), met);
        };
        const float entered = edges.walked(
            covered ? -1.0F : 0.0F,
            bound,
            [](const float) { return 1.0F; },
            [&](const field_tree_leaf leaf, const uint, const float sum) {
                const Quadratic_curve arc{float3(leaf.start).xy - corner, float3(leaf.control).xy - corner, float3(leaf.end).xy - corner};
                const float2 low = metal::min(arc.start, arc.end);
                const float2 high = metal::max(arc.start, arc.end);
                const float2 turn = arc.end - arc.start;
                const bool spans = low.x < 0.0F && high.x > 0.0F;
                const float crossing = spans ? arc.at(arc.parameters(0U, float4(0.0F)).x).y : NAN;
                const bool within = metal::all(low < 1.0F && high > 0.0F) && (!spans || crossing > 0.0F || turn.x * turn.y > 0.0F);
                const auto measured = [&] {
                    const vector_segment segment{packed_float2(arc.start), packed_float2(arc.control), packed_float2(arc.end), crossing > 0.0F ? crossing : NAN, 0U};
                    return sum + Pixel_segment(segment, float2(0.0F)).area();
                };
                return within && leaf.source != field_none ? measured() : sum;
            });
        return metal::saturate(metal::abs(entered));
    }

    template <typename Inside>
    auto operator()(const float2 pixel, const float reach, const Inside inside) const -> float4 {
        constexpr float touching = 0.75F;
        const float3 point(pixel + 0.5F, 0.0F);
        const field_nearest found = edges.answer(point, edges.nearest(point, Path_search{reach, 0.0F, float3(0.0F)}, Path_place::beyond(reach)));
        const auto beyond = [&] {
            const bool covered = inside(float2(0.5F));
            return float4(covered ? -reach : reach, 0.0F, 0.0F, float(covered));
        };
        const auto beside = [&] {
            constexpr float2 offset(0x1p-12F);
            const float distance = found.distance;
            return float4(distance, float3(found.direction).xy, metal::abs(distance) < touching ? area(pixel + offset, inside(offset)) : float(distance < 0.0F));
        };
        return found.source != field_none ? beside() : beyond();
    }
};

struct Tree_child {
    float3 low;
    float3 high;
    float width;
};

struct Tree_writer {
    device uchar* bytes;
    constant field_tree& layout;

    auto nodes() const -> device field_tree_node* { return reinterpret_cast<device field_tree_node*>(bytes + sizeof(field_tree)); }

    auto leaves() const -> device field_tree_leaf* { return reinterpret_cast<device field_tree_leaf*>(nodes() + layout.node_count); }

    auto size(const uint level) const -> uint { return (level + 1U < layout.level_count ? layout.first_node[level + 1U] : layout.node_count) - layout.first_node[level]; }

    auto child(const uint level, const uint at) const -> Tree_child {
        const auto leaf = [&] {
            const device field_tree_leaf& held = leaves()[at];
            const float3 start(held.start);
            const float3 control(held.control);
            const float3 end(held.end);
            return Tree_child{metal::min3(start, control, end), metal::max3(start, control, end), metal::max(held.widths.x, held.widths.y)};
        };
        const auto node = [&] {
            const device field_tree_node& held = nodes()[layout.first_node[level - 1U] + at];
            const auto least = [](const packed_float4 lanes) { return metal::min(metal::min(lanes.x, lanes.y), metal::min(lanes.z, lanes.w)); };
            const auto most = [](const packed_float4 lanes) { return metal::max(metal::max(lanes.x, lanes.y), metal::max(lanes.z, lanes.w)); };
            return Tree_child{float3(least(held.low[0]), least(held.low[1]), least(held.low[2])), float3(most(held.high[0]), most(held.high[1]), most(held.high[2])), most(held.width)};
        };
        const uint count = level > 0U ? size(level - 1U) : layout.leaf_count;
        return at >= count ? Tree_child{float3(INFINITY), float3(-INFINITY), 0.0F} : level > 0U ? node() : leaf();
    }
};

struct Node_reach {
    float squared MEANING("Square of the distance to the edge of what shows of a node");
    float2 offset MEANING("From the point to that edge");
    float2 outward;
    bool inside;
};

struct Node_search {
    Tile_region region;
    vector_reference node;
    float2 point;

    auto level() const -> uint { return region.placed[node.placed].level; }

    auto shown(const float2 one, const float2 other) const -> bool2 { return region.shown(node, region.clipped(level(), one, other), one, other); }

    auto nearer(const vector_segment segment, const Node_reach held) const -> Node_reach {
        const Quadratic_curve arc{float2(segment.start), float2(segment.control), float2(segment.end)};
        const Quadratic_nearest nearest = arc.closest(point);
        const float2 corner = float2(region.tile) * float(vector_tile_side) - edge_clearance;
        const float2 place = point + nearest.offset;
        const float squared = metal::length_squared(nearest.offset);
        const bool here = metal::all(place >= corner) && metal::all(place <= corner + float(vector_tile_side) + 2.0F * edge_clearance);
        const auto faced = [&] {
            const float room = metal::min(2.0F * edge_clearance / metal::max(metal::length(arc.velocity(nearest.parameter)), FLT_MIN), 0.5F);
            const float t = metal::clamp(nearest.parameter, room, 1.0F - room);
            const float2 left = left_of(arc, t);
            const float2 at = arc.at(t);
            const bool2 sides = shown(at + edge_clearance * left, at - edge_clearance * left);
            return sides.x != sides.y ? Node_reach{squared, nearest.offset, sides.x ? -left : left, held.inside} : held;
        };
        return here && squared < held.squared ? faced() : held;
    }

    auto operator()(const Node_reach held) const -> Node_reach {
        const auto searched = [&](const uint row, const Node_reach before) {
            return region.outlines.over_segments<vector_none>(region.outlines.tiles[row], before, [&](const vector_segment segment, const Node_reach nearest) { return nearer(segment, nearest); });
        };
        const Node_reach clipped = region.over_clips(level(), held, searched);
        return node.tile != vector_none ? searched(node.tile, clipped) : clipped;
    }
};

struct Painted_order {
    uint4 copy;
    uint item;

    static auto of(const vector_found found) -> Painted_order {
        return {uint4(found.batch, as_type<uint>(found.hit.cell[1]) ^ 0x80000000U, as_type<uint>(found.hit.cell[0]) ^ 0x80000000U, found.hit.copy), found.item};
    }

    auto same(const Painted_order other) const -> bool { return metal::all(copy == other.copy) && item == other.item; }

    auto below(const Painted_order other) const -> bool {
        const bool4 apart = copy != other.copy;
        const uint lane = apart.x ? 0U : apart.y ? 1U : apart.z ? 2U : 3U;
        return metal::any(apart) ? copy[lane] < other.copy[lane] : item < other.item;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
[[gnu::always_inline]] auto place_result(const metal::texture2d<float, metal::access::write> output, constant vector_window& window, const Value value) -> void {
    const uint2 at = uint2(window.place[0], window.place[1]) + grid_position();
    metal::all(at < uint2(output.get_width(), output.get_height())) ? output.write(value(), at) : void();
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TREES]

[[kernel]] void vector_tree_keys(
    const device vector_edge* const edges [[buffer(0)]], device uint2* const pairs [[buffer(1)]], device vector_edge* const gathered [[buffer(2)]], constant vector_distance_part& part [[buffer(3)]]) {
    constexpr float cells = 0x1p16F;
    const uint index = grid_index().x;
    const uint row = part.first + index;
    const vector_edge edge = edges[index];
    const auto moved = [&](const packed_float2 at) { return packed_float2(float2(at) + float2(part.corner)); };
    const float2 middle = 0.5F * (float2(edge.start) + float2(edge.end)) + float2(part.corner);
    pairs[row] = uint2(morton_code(uint2(metal::clamp(middle / part.extent * cells, 0.0F, cells - 1.0F))), row);
    gathered[row] = {moved(edge.start), moved(edge.control), moved(edge.end), edge.along, edge.half_width, edge.side, edge.channels};
}

[[kernel]] void vector_tree_leaves(
    const device uint2* const pairs [[buffer(0)]], const device vector_edge* const gathered [[buffer(1)]], device uchar* const tree [[buffer(2)]], constant field_tree& layout [[buffer(3)]]) {
    const uint index = grid_index().x;
    const auto placed = [&] {
        const vector_edge edge = gathered[pairs[index].y];
        const auto place = [](const packed_float2 at) { return packed_float3(float3(float2(at), 0.0F)); };
        Tree_writer{tree, layout}.leaves()[index] = {place(edge.start), edge.along.x, place(edge.control), edge.along.y, place(edge.end), 0U, edge.half_width, packed_float2(edge.side), edge.channels};
    };
    index == 0U ? void(*reinterpret_cast<device field_tree*>(tree) = layout) : void();
    index < layout.leaf_count ? placed() : void();
}

[[kernel]] void vector_tree_nodes(device uchar* const tree [[buffer(0)]], constant field_tree& layout [[buffer(1)]], constant uint& level [[buffer(2)]]) {
    const uint index = grid_index().x;
    const Tree_writer writer{tree, layout};
    const auto held = collected<field_tree_children>([&](const uint lane) { return writer.child(level, field_tree_children * index + lane); });
    const auto low = [&](const int axis) { return packed_float4(held[0U].low[axis], held[1U].low[axis], held[2U].low[axis], held[3U].low[axis]); };
    const auto high = [&](const int axis) { return packed_float4(held[0U].high[axis], held[1U].high[axis], held[2U].high[axis], held[3U].high[axis]); };
    writer.nodes()[layout.first_node[level] + index] = {{low(0), low(1), low(2)}, {high(0), high(1), high(2)}, packed_float4(held[0U].width, held[1U].width, held[2U].width, held[3U].width)};
}

// --- [PLACES]

[[kernel]] void vector_distances(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device field_tree* const tree [[buffer(0)]],
    const device uchar* const drawing [[buffer(1)]],
    const device vector_level* const levels [[buffer(2)]],
    const device vector_placed* const placed [[buffer(3)]],
    const device vector_strip* const strips [[buffer(4)]],
    const device vector_tile* const tiles [[buffer(5)]],
    const device vector_segment* const segments [[buffer(6)]],
    const device vector_tile_list* const lists [[buffer(7)]],
    const device vector_reference* const references [[buffer(8)]],
    constant vector_window& window [[buffer(9)]],
    constant vector_distance_part& part [[buffer(10)]]) {
    const uint2 pixel = uint2(window.first[0], window.first[1]) + grid_position();
    const auto inside = [&](const float2 offset) {
        const uint2 tile = pixel / vector_tile_side;
        const float2 center = float2(pixel) + offset;
        return Tile_region{levels, placed, strips, references, {drawing}, {window, tiles, segments, nullptr}, lists[tile_index(window, tile)], tile}.covered(center, center).x;
    };
    place_result(output, window, [&] {
        const float2 corner = float2(pixel) + float2(part.corner);
        const Path_tree edges{tree};
        return is_function_constant_defined(multichannel) && multichannel ? Channel_distances::sample<&field_tree_leaf::contour>(edges, corner + 0.5F, part.reach, inside(float2(0.5F)), part.reach)
                                                                          : Edge_distance{edges}(corner, part.reach, inside);
    });
}

[[kernel]] void vector_stroke_places(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device field_tree* const tree [[buffer(0)]],
    constant vector_window& window [[buffer(9)]],
    constant vector_distance_part& part [[buffer(10)]]) {
    const uint2 pixel = uint2(window.first[0], window.first[1]) + grid_position();
    place_result(output, window, [&] {
        const Path_tree middles{tree};
        const float3 point(graphics::shading::sample_position(pixel) + float2(part.corner), 0.0F);
        const field_nearest found = middles.answer(point, middles.nearest(point, Path_search{part.reach, 1.0F, float3(0.0F)}, Path_place::beyond(part.reach)));
        const float2 heading = float3(found.heading).xy;
        const float turn = metal::any(heading != 0.0F) ? metal::precise::atan2(heading.y, heading.x) : 0.0F;
        return found.source != field_none ? float4(found.along, found.share * found.distance, found.width, turn) : float4(0.0F);
    });
}

// --- [QUERIES]

[[kernel, required_threads_per_threadgroup(simd_lanes, 1U, 1U)]] void vector_query_window(const device uchar* const drawing [[buffer(0)]],
    const device vector_level* const levels [[buffer(1)]],
    const device vector_placed* const placed [[buffer(2)]],
    const device vector_strip* const strips [[buffer(3)]],
    const device vector_tile* const tiles [[buffer(4)]],
    const device vector_segment* const segments [[buffer(5)]],
    const device packed_float2* const points [[buffer(6)]],
    device vector_found* const found [[buffer(7)]],
    const device vector_tile_list* const lists [[buffer(8)]],
    const device vector_reference* const references [[buffer(9)]],
    constant vector_window& window [[buffer(10)]],
    constant vector_batch* const batches [[buffer(11)]],
    constant vector_query_part& part [[buffer(12)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    constexpr float side = float(vector_tile_side);
    const uint index = grid_group(group, uint2(simd_lanes, 1U)).x;
    const float reach = part.query.reach;
    const uint most = part.query.hit_count;
    const Drawing_block block{drawing};
    const float2 point = float2(points[index]) - float2(as_type<int2>(uint2(window.origin[0], window.origin[1])));
    const float2 grid = float2(window_grid(window));
    const float2 low = metal::floor((point - reach) / side);
    const float2 high = metal::floor((point + reach) / side);
    const bool met = metal::all(low < grid) && metal::all(high >= 0.0F);
    const uint2 first = met ? uint2(metal::clamp(low, 0.0F, grid - 1.0F)) : uint2(0U);
    const vector_tile_range asked{first, met ? uint2(metal::clamp(high, 0.0F, grid - 1.0F)) - first + 1U : uint2(0U)};
    device vector_found* const rows = found + (size_t(index) * part.window_count + part.window) * most;
    const Node_reach none{reach * reach, float2(0.0F), float2(0.0F), false};
    const auto searched = [&](const uint shape, const vector_tile_range within) {
        const auto visited = [&](const uint at, const Node_reach before) {
            const uint2 tile = within.first + uint2(at % within.extent.x, at / within.extent.x);
            const Shape_tile here = shape_tile(placed, strips, shape, tile);
            const auto reached = [&] {
                const Tile_region region{levels, placed, strips, nullptr, block, {window, tiles, segments, nullptr}, {}, tile};
                const Node_search search{region, {shape, here.row}, point};
                const bool holds = metal::all(float2(tile) == metal::floor(point / side)) && search.shown(point, point).x;
                const Node_reach known{before.squared, before.offset, before.outward, before.inside || holds};
                return reach > 0.0F ? search(known) : known;
            };
            return here.met() ? reached() : before;
        };
        return fold(Steps<vector_window_tiles * vector_window_tiles>(within.extent.x * within.extent.y), none, visited);
    };
    const auto tested = [&](const uint shape) {
        const vector_tile_range within = shared_tiles(placed[shape].tiles, asked);
        return within.extent.x > 0U && block.items()[placed[shape].item].paint != vector_none ? searched(shape, within) : none;
    };
    const auto stored = [&](const uint shape, const Node_reach reached, const uint place) {
        const device vector_placed& own = placed[shape];
        const float apart = reached.squared < reach * reach ? metal::sqrt(reached.squared) : reach;
        const float2 way = apart > edge_clearance ? reached.offset / apart : reached.outward;
        const float2 outward = metal::dot(way, reached.outward) < 0.0F ? -way : way;
        constant vector_batch& batch = batches[own.batch];
        const device vector_item& item = block.items()[own.item];
        const int2 cell = repeat_of(batch, own.copy);
        rows[place] = {
            {item.id, item.node, own.copy % metal::max(batch.placement_count, 1U), {cell.x, cell.y}, reached.inside ? -apart : apart, packed_float2(outward)}, own.batch, own.item, uint(reached.inside)
        };
    };
    const auto visit = [&](const uint shape, const bool present, const uint before) {
        const Node_reach reached = present ? tested(shape) : none;
        const uint kept = uint(reached.inside || reached.squared < none.squared);
        const uint place = before + metal::simd_prefix_exclusive_sum(kept);
        kept != 0U && place < most ? stored(shape, reached, place) : void();
        return before + metal::simd_sum(kept);
    };
    const auto one = [&] {
        const vector_tile_list list = lists[tile_index(window, first)];
        const uint end = list.first + list.count;
        const uint count = end - list.bottom;
        return fold(
            Steps<vector_instance_limit / simd_lanes>(vector_steps(count, simd_lanes)),
            0U,
            [&](const uint batch, const uint before) {
                const uint above = batch * simd_lanes + lane;
                return visit(above < count ? references[end - 1U - above].placed : 0U, above < count, before);
            },
            [&](const uint held) { return held < most; });
    };
    const uint cells = asked.extent.x * asked.extent.y;
    const auto several = [&] {
        const Steps<vector_window_tiles * vector_window_tiles / simd_lanes> groups(vector_steps(cells, simd_lanes));
        const auto next = [&](const uint, const uint2 cursor) {
            const uint top = fold(groups, 0U, [&](const uint group_index, const uint best) {
                const uint at = group_index * simd_lanes + lane;
                const auto candidate = [&] {
                    const uint2 tile = first + uint2(at % asked.extent.x, at / asked.extent.x);
                    const vector_tile_list list = lists[tile_index(window, tile)];
                    const uint end = partition_point(list.bottom, list.first + list.count, [&](const uint row) { return references[row].placed < cursor.x; });
                    return end > list.bottom ? references[end - 1U].placed + 1U : 0U;
                };
                return at < cells ? metal::max(best, candidate()) : best;
            });
            const uint ceiling = metal::simd_max(top);
            return uint2(metal::subsat(ceiling, simd_lanes), visit(ceiling - lane - 1U, lane < ceiling, cursor.y));
        };
        return fold(Steps<vector_instance_limit / simd_lanes>(vector_steps(part.placed_count, simd_lanes)), uint2(part.placed_count, 0U), next, [&](const uint2 cursor) {
            return cursor.x > 0U && cursor.y < most;
        }).y;
    };
    const uint written = cells == 1U ? one() : cells > 0U ? several() : 0U;
    lane == 0U ? void(each(Steps<vector_hit_limit>(metal::subsat(most, written)), [&](const uint rest) { rows[written + rest].item = vector_none; })) : void();
}

[[kernel]] void vector_query_hits(const device vector_found* const found [[buffer(0)]], device vector_hit* const hits [[buffer(1)]], constant vector_query_part& part [[buffer(2)]]) {
    const uint index = grid_index().x;
    const uint most = part.query.hit_count;
    const device vector_found* const rows = found + size_t(index) * part.window_count * most;
    device vector_hit* const own = hits + size_t(index) * most;
    const vector_hit empty{0U, vector_none, vector_none, {0, 0}, part.query.reach, packed_float2(0.0F)};
    const vector_found none{empty, vector_none, vector_none, 0U};
    fold(Steps<vector_hit_limit>(most), none, [&](const uint rank, const vector_found previous) {
        const auto next = [&](const uint window, const vector_found best) {
            const device vector_found* const list = rows + size_t(window) * most;
            const auto used = [&](const uint at) { return list[at].item != vector_none && !Painted_order::of(list[at]).below(Painted_order::of(previous)); };
            const uint at = rank == 0U ? 0U : part.window_count == 1U ? rank : list[0].item == vector_none ? most : partition_point(0U, rank, used);
            const auto joined = [&] {
                const vector_found other = list[at];
                const Painted_order order = Painted_order::of(other);
                const Painted_order held = Painted_order::of(best);
                const auto both = [&] {
                    const vector_found closer = metal::abs(other.hit.distance) < metal::abs(best.hit.distance) ? other : best;
                    return with<&vector_found::inside>(closer, other.inside | best.inside);
                };
                return best.item == vector_none || held.below(order) ? other : held.same(order) ? both() : best;
            };
            return at < most && list[at].item != vector_none ? joined() : best;
        };
        const vector_found nearest = rank > 0U && previous.item == vector_none ? none : fold(Steps<vector_item_limit>(part.window_count), none, next);
        const float apart = metal::abs(nearest.hit.distance);
        own[rank] = with<&vector_hit::distance>(nearest.hit, nearest.inside != 0U ? -apart : apart);
        return nearest;
    });
}
