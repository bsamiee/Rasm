#include <metal_stdlib>

#include "coverage.hpp"
#include "drawings.h"
#include "drawings.hpp"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "nearest.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Always {
    auto operator()(const bool) const -> float { return 1.0F; }
};

struct Traced_outlines {
    static constexpr constant uint block = 32U;

    Path_tree tree;
    const device uint* rules;
    vector_nearest_request request;

    static auto arc(const field_tree_leaf leaf, const float2 origin) -> Quadratic_arc { return {float3(leaf.start).xy - origin, float3(leaf.control).xy - origin, float3(leaf.end).xy - origin}; }

    static auto crossing(const field_tree_leaf leaf, const float2 at) -> int {
        const Quadratic_arc held = arc(leaf, at);
        const bool2 above(held.start.y <= 0.0F, held.end.y <= 0.0F);
        const auto passed = [&] { return held.at(held.parameters(1U, float4(0.0F)).x).x <= 0.0F; };
        return above.x != above.y && passed() ? (above.x ? 1 : -1) : 0;
    }

    template <typename Step>
    [[gnu::always_inline]] auto along_ray(const float2 low, const float2 high, const Step step) const -> void {
        const auto bound = [&](const device field_tree_node& node) {
            const bool4 met = float4(node.low[0]) <= high.x && float4(node.low[1]) <= high.y && float4(node.high[1]) >= low.y;
            return metal::select(float4(INFINITY), float4(0.0F), met);
        };
        static_cast<void>(tree.walked(true, bound, Always{}, [&](const field_tree_leaf leaf, const uint, const bool held) { return (step(leaf), held); }));
    }

    auto winding(const uint shape, const float2 one, const float2 other) const -> int2 {
        int2 sum(0);
        along_ray(metal::min(one, other), metal::max(one, other), [&](const field_tree_leaf leaf) { sum += leaf.source == shape ? int2(crossing(leaf, one), crossing(leaf, other)) : 0; });
        return sum;
    }

    auto filled(const uint shape, const int2 winding) const -> bool2 {
        const auto rule = static_cast<vector_fill_rule>(rules[shape]);
        return bool2(winding_filled(winding.x, rule), winding_filled(winding.y, rule));
    }

    auto filled(const uint first, const float2 one, const float2 other) const -> metal::array<uint, 2> {
        metal::array<int2, block> sums{};
        along_ray(metal::min(one, other), metal::max(one, other), [&](const field_tree_leaf leaf) {
            const uint slot = leaf.source - first;
            slot < block ? void(sums[slot] += int2(crossing(leaf, one), crossing(leaf, other))) : void();
        });
        return fold(Steps<block>(metal::subsat(request.shape_count, first)), metal::array<uint, 2>{{0U, 0U}}, [&](const uint slot, const metal::array<uint, 2> held) {
            const bool2 inside = filled(first + slot, sums[slot]);
            return metal::array<uint, 2>{{held[0U] | (uint(inside.x) << slot), held[1U] | (uint(inside.y) << slot)}};
        });
    }

    auto blocks() const -> uint { return (request.shape_count + block - 1U) / block; }

    auto inside(const uint shape, const float2 one, const float2 other) const -> bool2 {
        const auto united = [&] {
            return fold(
                Steps<(vector_item_limit + block - 1U) / block>(blocks()),
                bool2(false),
                [&](const uint at, const bool2 held) {
                    const auto found = filled(block * at, one, other);
                    return held || bool2(found[0U] != 0U, found[1U] != 0U);
                },
                [](const bool2 held) { return !metal::all(held); });
        };
        return request.merged != 0U ? united() : filled(shape, winding(shape, one, other));
    }
};

struct Exposed_run {
    float2 range;
    int side;

    auto length() const -> float { return side != 0 ? range.y - range.x : 0.0F; }
};

struct Piece_runs {
    Exposed_run open;
    Exposed_run longest;
    Exposed_run second;

    auto closed(const float at, const int side) const -> Piece_runs {
        const Exposed_run ended{float2(open.range.x, at), open.side};
        const Exposed_run next{float2(at, 1.0F), side};
        return ended.length() > longest.length() ? Piece_runs{next, ended, longest} : ended.length() > second.length() ? Piece_runs{next, longest, ended} : Piece_runs{next, longest, second};
    }
};

struct Edge_distance {
    Path_tree edges;

    auto area(const float2 pixel) const -> float {
        constexpr float reach = 2.0F;
        constexpr float aside = 0x1p-12F;
        const float2 corner = pixel - aside;
        const Path_place beside = edges.nearest(float3(corner, 0.0F), Path_search{reach, 0.0F, float3(0.0F)}, Path_place::beyond(reach));
        const auto bound = [&](const device field_tree_node& node) {
            const bool4 met = float4(node.low[0]) < corner.x + 1.0F && float4(node.high[0]) > corner.x && float4(node.low[1]) < corner.y + 1.0F && float4(node.high[1]) > corner.y;
            return metal::select(float4(INFINITY), float4(0.0F), met);
        };
        const float entered = edges.walked(
            beside.side < 0.0F ? -1.0F : 0.0F,
            bound,
            [](const float) { return 1.0F; },
            [&](const field_tree_leaf leaf, const uint, const float sum) {
                const Quadratic_arc arc = Traced_outlines::arc(leaf, corner);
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
            const bool covered = inside(point.xy);
            return float4(covered ? -reach : reach, 0.0F, 0.0F, float(covered));
        };
        const auto beside = [&] {
            const float distance = found.distance;
            return float4(distance, float3(found.direction).xy, metal::abs(distance) < touching ? area(pixel) : float(distance < 0.0F));
        };
        return found.source != field_none ? beside() : beyond();
    }
};

struct Tree_writer {
    device field_tree* tree;
    constant field_tree& layout;

    auto nodes() const -> device field_tree_node* { return reinterpret_cast<device field_tree_node*>(tree + 1); }

    auto leaves() const -> device field_tree_leaf* { return reinterpret_cast<device field_tree_leaf*>(nodes() + layout.node_count); }

    auto size(const uint level) const -> uint { return (level + 1U < layout.level_count ? layout.first_node[level + 1U] : layout.node_count) - layout.first_node[level]; }

    auto child(const uint level, const uint at) const -> metal::float2x3 {
        const auto leaf = [&] {
            const device field_tree_leaf& held = leaves()[at];
            const float3 start(held.start);
            const float3 control(held.control);
            const float3 end(held.end);
            return metal::float2x3(metal::min3(start, control, end), metal::max3(start, control, end));
        };
        const auto node = [&] {
            const device field_tree_node& held = nodes()[layout.first_node[level - 1U] + at];
            const auto least = [](const float4 lanes) { return metal::min(metal::min(lanes.x, lanes.y), metal::min(lanes.z, lanes.w)); };
            const auto most = [](const float4 lanes) { return metal::max(metal::max(lanes.x, lanes.y), metal::max(lanes.z, lanes.w)); };
            return metal::float2x3(
                float3(least(float4(held.low[0])), least(float4(held.low[1])), least(float4(held.low[2]))), float3(most(float4(held.high[0])), most(float4(held.high[1])), most(float4(held.high[2]))));
        };
        const uint count = level > 0U ? size(level - 1U) : layout.leaf_count;
        return at >= count ? metal::float2x3(float3(INFINITY), float3(-INFINITY)) : level > 0U ? node() : leaf();
    }
};

struct Channel_distances {
    float3 exact;
    float3 extended;

    auto farthest() const -> float { return metal::sqrt(metal::max3(exact.x, exact.y, exact.z)); }

    auto nearer(const Quadratic_arc arc, const uint channels) const -> Channel_distances {
        constexpr float tie = 0x1p-17F;
        const float distance = metal::length_squared(arc.closest(float2(0.0F)).offset);
        const float2 chord = arc.end - arc.start;
        const auto tangent = [&](const float2 along) { return metal::any(along != 0.0F) ? along : chord; };
        const float2 leaving = tangent(arc.control - arc.start);
        const float2 arriving = tangent(arc.end - arc.control);
        const float2 sides(wedge(leaving, arc.start), wedge(arriving, arc.end));
        const float2 lines = safe_div(sides * sides, float2(metal::length_squared(leaving), metal::length_squared(arriving)));
        const float2 ends(metal::length_squared(arc.start), metal::length_squared(arc.end));
        const bool2 past = bool2(metal::dot(leaving, arc.start) > 0.0F, metal::dot(arriving, arc.end) < 0.0F) && ends <= distance * (1.0F + tie);
        const float2 beyond = metal::select(float2(distance), lines, past);
        const float reach = metal::min(beyond.x, beyond.y);
        const bool3 closer = distance < exact * (1.0F - tie) || (distance <= exact * (1.0F + tie) && reach > extended);
        const bool3 taken = bool3(channels & uint3(1U, 2U, 4U)) && closer;
        return {metal::select(exact, float3(distance), taken), metal::select(extended, float3(reach), taken)};
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PICTURES]

[[kernel]] void vector_tree_keys(
    const device vector_arc* const edges [[buffer(0)]], device uint2* const pairs [[buffer(1)]], device vector_arc* const gathered [[buffer(2)]], constant vector_distance_part& part [[buffer(3)]]) {
    constexpr float cells = 0x1p16F;
    const uint index = grid_index().x;
    const uint row = part.first + index;
    const float2 corner(part.corner);
    const vector_arc edge = edges[index];
    const float2 start = float2(edge.start) + corner;
    const float2 end = float2(edge.end) + corner;
    const uint2 cell = uint2(metal::clamp(0.5F * (start + end) / part.extent * cells, 0.0F, cells - 1.0F));
    pairs[row] = uint2(morton_code(cell), row);
    gathered[row] = {packed_float2(start), packed_float2(float2(edge.control) + corner), packed_float2(end), edge.placed};
}

[[kernel]] void vector_tree_leaves(
    const device uint2* const pairs [[buffer(0)]], const device vector_arc* const gathered [[buffer(1)]], device field_tree* const tree [[buffer(2)]], constant field_tree& layout [[buffer(3)]]) {
    const uint index = grid_index().x;
    const auto placed = [&] {
        const vector_arc edge = gathered[pairs[index].y];
        const auto place = [](const packed_float2 at) { return packed_float3(float3(float2(at), 0.0F)); };
        Tree_writer{tree, layout}.leaves()[index] = {place(edge.start), 0.0F, place(edge.control), 0.0F, place(edge.end), 0U, packed_float2(0.0F), packed_float2(0.0F, 1.0F), field_none};
    };
    index == 0U ? void(*tree = layout) : void();
    index < layout.leaf_count ? placed() : void();
}

[[kernel]] void vector_tree_nodes(device field_tree* const tree [[buffer(0)]], constant field_tree& layout [[buffer(1)]], constant uint& level [[buffer(2)]]) {
    const uint index = grid_index().x;
    const Tree_writer writer{tree, layout};
    const auto held = collected<field_tree_children>([&](const uint lane) { return writer.child(level, field_tree_children * index + lane); });
    const auto side = [&](const uint end, const uint axis) { return packed_float4(held[0U][end][axis], held[1U][end][axis], held[2U][end][axis], held[3U][end][axis]); };
    writer.nodes()[layout.first_node[level] + index] = {{side(0U, 0U), side(0U, 1U), side(0U, 2U)}, {side(1U, 0U), side(1U, 1U), side(1U, 2U)}, packed_float4(0.0F)};
}

[[kernel]] void vector_distances(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uchar* const drawing [[buffer(0)]],
    const device vector_level* const levels [[buffer(1)]],
    const device vector_placed* const placed [[buffer(2)]],
    const device vector_strip* const strips [[buffer(3)]],
    const device vector_tile* const tiles [[buffer(4)]],
    const device vector_segment* const segments [[buffer(5)]],
    const device vector_tile_list* const lists [[buffer(6)]],
    const device vector_reference* const references [[buffer(7)]],
    const device field_tree* const tree [[buffer(8)]],
    constant vector_window& window [[buffer(9)]],
    constant vector_distance_part& part [[buffer(10)]]) {
    const uint2 drawn = grid_position();
    const uint2 pixel = uint2(window.first[0], window.first[1]) + drawn;
    const uint2 at = uint2(window.place[0], window.place[1]) + drawn;
    const auto inside = [&](const float2) {
        const uint2 tile = pixel / vector_tile_side;
        const float2 center = shading::sample_position(pixel);
        return Tile_region{levels, placed, strips, references, {drawing}, {window, tiles, segments, nullptr}, lists[tile.y * window_grid(window).x + tile.x], tile}.covered(center, center).x;
    };
    const auto measured = [&] { output.write(Edge_distance{Path_tree{tree}}(float2(pixel) + float2(part.corner), part.reach, inside), at); };
    metal::all(at < uint2(output.get_width(), output.get_height())) ? measured() : void();
}

// --- [OUTLINES]

[[kernel]] void vector_outline_edges(const device field_tree* const traced [[buffer(0)]],
    device field_tree* const edges [[buffer(1)]],
    const device uint* const rules [[buffer(2)]],
    constant vector_nearest_request& request [[buffer(3)]]) {
    constexpr uint probes = 8U;
    constexpr uint halvings = 10U;
    constexpr float clearance = 0x1p-7F;
    const uint piece = grid_index().x;
    const Traced_outlines outlines{Path_tree{traced}, rules, request};
    const device field_tree_leaf* const leaves = outlines.tree.leaves();
    const field_tree_leaf first = leaves[2U * piece];
    const Quadratic_arc opening = Traced_outlines::arc(first, float2(0.0F));
    const Quadratic_arc whole{opening.start, 2.0F * opening.control - opening.start, float3(leaves[2U * piece + 1U].end).xy};
    const float2 low = metal::min(whole.start, whole.end);
    const float2 high = metal::max(whole.start, whole.end);
    const auto near = [&](const device field_tree_node& node) {
        const bool4 met = float4(node.low[0]) <= high.x && float4(node.high[0]) >= low.x && float4(node.low[1]) <= high.y && float4(node.high[1]) >= low.y;
        return metal::select(float4(INFINITY), float4(0.0F), met);
    };
    const bool crowded = outlines.tree.walked(
        false,
        near,
        [](const bool held) { return held ? -INFINITY : 1.0F; },
        [&](const field_tree_leaf leaf, const uint index, const bool held) {
            const Quadratic_arc other = Traced_outlines::arc(leaf, float2(0.0F));
            const float2 least = metal::max(low, metal::min(other.start, other.end));
            const float2 most = metal::min(high, metal::max(other.start, other.end));
            const auto ends = [&](const Quadratic_arc arc) { return metal::all(least == arc.start) || metal::all(least == arc.end); };
            const bool joint = metal::all(least == most) && ends(whole) && ends(other);
            return held || (index / 2U != piece && metal::all(least <= most) && !joint);
        });
    const auto side = [&](const float t) {
        const float2 along = whole.velocity(t);
        const float2 heading = safe_normalize(metal::any(along != 0.0F) ? along : whole.end - whole.start);
        const float2 left = clearance * float2(-heading.y, heading.x);
        const float2 at = whole.at(t);
        const bool2 inside = outlines.inside(first.source, at + left, at - left);
        return int(inside.x) - int(inside.y);
    };
    const uint count = crowded ? probes : 1U;
    const auto place = [&](const uint probe) { return (float(probe) + 0.5F) / float(count); };
    const Exposed_run none{float2(0.0F), 0};
    const Piece_runs runs = fold(Steps<probes>(count - 1U), Piece_runs{{float2(0.0F, 1.0F), side(place(0U))}, none, none}, [&](const uint probe, const Piece_runs held) {
        const int next = side(place(probe + 1U));
        const auto turned = [&] {
            const float2 span = fold(Steps<halvings>(), float2(place(probe), place(probe + 1U)), [&](const uint, const float2 between) {
                const float middle = 0.5F * (between.x + between.y);
                return side(middle) == held.open.side ? float2(middle, between.y) : float2(between.x, middle);
            });
            return held.closed(0.5F * (span.x + span.y), next);
        };
        return next == held.open.side ? held : turned();
    }).closed(1.0F, 0);
    const auto cut = [&](const Exposed_run run) {
        const Quadratic_arc part = whole.between(run.range);
        const Quadratic_arc held = run.side > 0 ? part : Quadratic_arc{part.end, part.control, part.start};
        field_tree_leaf made = first;
        made.start = packed_float3(float3(held.start, 0.0F));
        made.control = packed_float3(float3(held.control, 0.0F));
        made.end = packed_float3(float3(held.end, 0.0F));
        made.source = run.side != 0 ? first.source : uint(field_none);
        return made;
    };
    device field_tree_leaf* const kept = reinterpret_cast<device field_tree_leaf*>(reinterpret_cast<device field_tree_node*>(edges + 1) + traced->node_count);
    kept[2U * piece] = cut(runs.longest);
    kept[2U * piece + 1U] = cut(runs.second);
}

[[kernel]] void vector_nearest_grid(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device field_tree* const traced [[buffer(0)]],
    const device field_tree* const edges [[buffer(1)]],
    const device uint* const rules [[buffer(2)]],
    constant vector_nearest_request& request [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const Traced_outlines outlines{Path_tree{traced}, rules, request};
    const auto inside = [&](const float2 center) { return outlines.inside(0U, center, center).x; };
    output.write(Edge_distance{Path_tree{edges}}(float2(pixel) + float2(request.frame.rows[2]), request.reach, inside), pixel);
}

[[kernel]] void vector_nearest_points(const device field_tree* const traced [[buffer(0)]],
    const device field_tree* const edges [[buffer(1)]],
    const device uint* const rules [[buffer(2)]],
    constant vector_nearest_request& request [[buffer(3)]],
    const device packed_float2* const points [[buffer(4)]],
    device field_nearest* const hits [[buffer(5)]]) {
    constexpr uint block = Traced_outlines::block;
    const uint index = grid_index().x;
    const Path_tree tree{edges};
    const Traced_outlines outlines{Path_tree{traced}, rules, request};
    const float2 at = transform(request.frame) * float3(float2(points[index]), 1.0F);
    const float3 point(at, 0.0F);
    device field_nearest* const own = hits + size_t(index) * request.hit_count;
    const Path_search search{request.reach, 0.0F, float3(0.0F)};
    const auto hit = [&](const uint shape) {
        const Path_place place = tree.walked(
            Path_place::beyond(INFINITY),
            [&](const device field_tree_node& node) { return tree.apart(node, point); },
            [&](const Path_place best) { return best.distance + edges->seam; },
            [&](const field_tree_leaf leaf, const uint leaf_index, const Path_place best) { return leaf.source == shape ? tree.nearer(point, search, leaf, leaf_index, best) : best; });
        return tree.answer(point, place);
    };
    const uint written = fold(
        Steps<(vector_item_limit + block - 1U) / block>(outlines.blocks()),
        0U,
        [&](const uint round, const uint held) {
            const uint first = block * (outlines.blocks() - 1U - round);
            const uint inside = outlines.filled(first, at, at)[0U];
            const auto beside = [&] {
                return tree.walked(
                    0U,
                    [&](const device field_tree_node& node) { return tree.apart(node, point); },
                    [&](const uint) { return request.reach; },
                    [&](const field_tree_leaf leaf, const uint leaf_index, const uint near) {
                        const uint slot = leaf.source - first;
                        const bool asked = slot < block && ((near | inside) >> slot & 1U) == 0U;
                        const auto reached = [&] { return tree.nearer(point, search, leaf, leaf_index, Path_place::beyond(request.reach)).found(); };
                        return asked && reached() ? near | (1U << slot) : near;
                    });
            };
            const uint met = request.reach > 0.0F ? inside | beside() : inside;
            return fold(
                Steps<block>(uint(metal::popcount(met))),
                uint2(met, held),
                [&](const uint, const uint2 left) {
                    const uint slot = block - 1U - metal::clz(left.x);
                    own[left.y] = hit(first + slot);
                    return uint2(left.x & ~(1U << slot), left.y + 1U);
                },
                [&](const uint2 left) { return left.y < request.hit_count; })
                .y;
        },
        [&](const uint held) { return held < request.hit_count; });
    each(Steps<vector_item_limit>(metal::subsat(request.hit_count, written)),
        [&](const uint rest) { own[written + rest] = field_nearest{packed_float3(0.0F), INFINITY, packed_float3(0.0F), 0.0F, 0.0F, 0.0F, 0.0F, field_none, field_none}; });
}

[[kernel]] void vector_multichannel_distance(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device uchar* const trees [[buffer(0)]],
    const device uint* const offsets [[buffer(1)]],
    constant vector_distance_atlas& atlas [[buffer(2)]]) {
    const uint3 place = grid_index();
    const Path_tree tree{reinterpret_cast<const device field_tree*>(trees + offsets[place.z])};
    const Traced_outlines outline{tree, nullptr, vector_nearest_request{}};
    const float2 at = shading::sample_position(uint2(place.x, atlas.tile.y - 1U - place.y));
    int winding = 0;
    outline.along_ray(at, at, [&](const field_tree_leaf leaf) { winding += Traced_outlines::crossing(leaf, at); });
    const Channel_distances nearest = tree.walked(
        Channel_distances{float3(INFINITY), float3(-1.0F)},
        [&](const device field_tree_node& node) { return tree.apart(node, float3(at, 0.0F)); },
        [](const Channel_distances held) { return (1.0F + 0x1p-16F) * held.farthest(); },
        [&](const field_tree_leaf leaf, const uint, const Channel_distances held) { return held.nearer(Traced_outlines::arc(leaf, at), leaf.source); });
    const float exact = metal::min3(nearest.exact.x, nearest.exact.y, nearest.exact.z);
    const float4 squared(metal::select(float3(exact), nearest.extended, nearest.extended >= 0.0F), exact);
    const float4 distance = tree.held->leaf_count > 0U ? (winding == 0 ? 1.0F : -1.0F) * metal::sqrt(squared) : float4(atlas.reach);
    output.write(metal::clamp(distance, -atlas.reach, atlas.reach), uint2(place.z % atlas.columns, place.z / atlas.columns) * atlas.tile + place.xy);
}
