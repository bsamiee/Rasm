#include <metal_stdlib>

#include "graphics/imaging/grid.h"
#include "graphics/imaging/procedural/shapes.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint bolt_threads = 256U;
constexpr constant uint bolt_trunk_nodes = (1U << bolt_limit_levels) + 1U;
constexpr constant uint bolt_fork_nodes = (1U << bolt_limit_forks) + 1U;
constexpr constant uint bolt_chain_segments = 1U << bolt_limit_forks;
constexpr constant uint bolt_trunk_chains = 1U << (bolt_limit_levels - bolt_limit_forks);
constexpr constant uint bolt_max_forks = (1U << bolt_limit_levels) - 1U;
constexpr constant uint bolt_max_nodes = bolt_trunk_nodes + bolt_max_forks * bolt_fork_nodes;
constexpr constant uint bolt_max_chains = bolt_trunk_chains + bolt_max_forks;

static inline auto bolt_chain_start(const uint chain) -> uint { return chain < bolt_trunk_chains ? chain * bolt_chain_segments : bolt_trunk_nodes + (chain - bolt_trunk_chains) * bolt_fork_nodes; }

static inline auto box_distance_squared(const float2 point, const float4 box) -> float {
    const float2 delta = metal::max(metal::max(box.xy - point, point - box.zw), 0.0F);
    return metal::length_squared(delta);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bolt_path(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Bolt_path& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    constexpr int forks = 1 << bolt_limit_forks;
    const int2 at = int2(position);
    const auto forked = [&]() -> float4 {
        const Bolt_subfork branch = bolt_subfork(parameters, at.y);
        return at.x <= forks && branch.active
                   ? float4(bolt_vertex<bolt_limit_forks>(parameters, at, branch.start, branch.direction, branch.reach), bolt_branch_radius(parameters, branch.scale, at.x), 1.0F)
                   : float4(0.0F);
    };
    output.write(at.y == 0 ? float4(bolt_channel(parameters, at.x), bolt_trunk_radius(parameters, at.x), 1.0F) : forked(), position);
}

[[kernel, max_total_threads_per_threadgroup(bolt_threads)]] void bolt_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> paths [[texture(1)]],
    constant Bolt_field& parameters [[buffer(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    const uint2 position = grid_position();
    threadgroup float4 nodes[bolt_max_nodes];
    threadgroup float4 chain_boxes[bolt_max_chains];
    threadgroup float2 chain_meta[bolt_max_chains];
    const uint channel = paths.get_width();
    const uint forks = paths.get_height() - 1U;
    const uint lane = local.y * size.x + local.x;
    const uint group_size = size.x * size.y;
    const uint total = channel + forks * bolt_fork_nodes;
    const uint chain_count = bolt_trunk_chains + forks;
    const float2 point = transform(parameters.frame) * float3(float2(position), 1.0F);
    const auto load_node = [&](const uint flat) {
        const uint spill = flat - channel;
        const uint2 texel = flat < channel ? uint2(flat, 0U) : uint2(spill % bolt_fork_nodes, 1U + spill / bolt_fork_nodes);
        const float4 node = paths.read(texel);
        nodes[flat] = float4(node.xyz, texel.x == 0U ? 0.0F : node.w);
    };

    struct Bolt_chain_summary {
        float4 box;
        float2 meta;
    };

    const auto build_chain = [&](const uint chain) {
        const uint start = bolt_chain_start(chain);
        const float4 first = nodes[start];
        const auto scan = [&](const uint k, const Bolt_chain_summary held) -> Bolt_chain_summary {
            const float4 node = nodes[start + k];
            return {float4(metal::min(held.box.xy, node.xy), metal::max(held.box.zw, node.xy)), metal::max(held.meta, node.zw)};
        };
        const Bolt_chain_summary summary = fold(1U, bolt_chain_segments + 1U, 1U, Bolt_chain_summary{first.xyxy, float2(first.z, 0.0F)}, scan);
        chain_boxes[chain] = summary.box;
        chain_meta[chain] = summary.meta.y != 0.0F ? float2(summary.meta.x, 2.0F * summary.meta.x) : float2(-1.0F, 0.0F);
    };
    each(lane, total, group_size, load_node);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(lane, chain_count, group_size, build_chain);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto joined = [&](const float2 held, const uint chain, const uint k) __attribute__((always_inline)) {
        const float4 a = nodes[bolt_chain_start(chain) + k];
        const float4 b = nodes[bolt_chain_start(chain) + k + 1U];
        const Field_sample merged = field_union(Field_sample{held.x, held.y}, field_capsule(point, a.xy, b.xy, a.z, b.z), 0.0F);
        return b.w == 0.0F ? held : float2(merged.distance, merged.width);
    };
    const auto nearest = [&](const uint chain, const float2 held) {
        const float distance = box_distance_squared(point, chain_boxes[chain]);
        return distance < held.x ? float2(distance, float(chain)) : held;
    };
    const uint first_chain = uint(fold(1U, bolt_trunk_chains, 1U, float2(box_distance_squared(point, chain_boxes[0]), 0.0F), nearest).y);
    const auto trace = [&](const uint chain, const float2 held) { return fold(0U, bolt_chain_segments, 1U, held, [&](const uint k, const float2 stroke) { return joined(stroke, chain, k); }); };
    const auto sweep_chains = [&](const uint chain, const float2 best) {
        const float2 meta = chain_meta[chain];
        const float limit = best.x + meta.x + 1e-5F;
        const bool pruned = chain == first_chain || meta.x < 0.0F || ((limit <= 0.0F || box_distance_squared(point, chain_boxes[chain]) >= limit * limit) && meta.y <= best.y);
        return pruned ? best : trace(chain, best);
    };
    const auto [distance, width] = field_empty();
    const float2 stroke = fold(0U, chain_count, 1U, trace(first_chain, float2(distance, width)), sweep_chains);
    const bool glowing = parameters.reach > 0.0F && stroke.y > 0.0F && parameters.gain > 0.0F;
    const float halo = glowing ? bolt_halo(stroke.x, stroke.y, parameters.reach, parameters.gain) : 0.0F;
    const float sheath = glowing ? bolt_sheath(stroke.x, stroke.y, parameters.reach, parameters.gain) : 0.0F;
    output.write(float4(stroke, halo, sheath), position);
}

[[kernel]] void shape_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    metal::texture2d<float, metal::access::read> colors [[texture(2)]],
    constant Shape_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 sampled = distances.read(position);
    const Field_sample field{sampled.x, sampled.y};
    const float2 point = transform(parameters.frame) * float3(float2(position), 1.0F);
    const float2 coverage = shape_coverages(parameters, field, point, seeded(parameters.seed));
    const float4 fill = colors.get_width() > 1U ? colors.read(uint2(1U, 0U)) : float4(0.0F);
    output.write(shape_paint(coverage, fill, colors.read(uint2(0U))), position);
}

[[kernel]] void shape_copies(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> colors [[texture(1)]], const device uchar* const buffer [[buffer(0)]]) {
    const uint2 position = grid_position();
    const device Shape_copies& parameters = *reinterpret_cast<const device Shape_copies*>(buffer);
    const float2 extent = float2(texture_extent(output));
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    const float2 half_frame = 0.5F * extent * pixel;
    const float2 at = pixel_offset(position, extent) * pixel;
    const Shape_layer style = parameters.style;
    const bool inverted = style.inverted != 0U;
    const float rim = metal::abs(style.outline_offset) + style.outline_width + style.roughness + 0.5F * style.band;
    const auto reach = [rim](const float size, const float, const Scatter_lattice) { return size + rim; };
    const float4 fill = colors.get_width() > 1U ? colors.read(uint2(1U, 0U)) : float4(0.0F);
    const float4 outline = colors.read(uint2(0U));
    const device uchar* const instructions = step_after<Shape_copies>(buffer);
    const auto stamp = [&](const float4 held, const Scattered item, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) -> float4 {
        const float size = item.size * (1.0F - parameters.size_spread * item.draw.y);
        const float limit = size + rim;
        const auto drawn = [&] {
            const float scale = size / parameters.radius;
            const float angle = parameters.turn * (2.0F * item.draw.x - 1.0F);
            const float2 local = rotation(angle) * (offset * float2(1.0F, -1.0F));
            const Field_sample field = field_sample(instructions, parameters.program, local / scale);
            const float2 coverage = shape_coverages(style, {field.distance * scale, field.width * scale}, local, branch(seeded(style.seed), item.key));
            const float weight = metal::saturate(item.gain * item.share);
            const auto over = [&] {
                const float4 painted = shape_paint(coverage, fill, outline) * weight;
                return painted + held * (1.0F - painted.a);
            };
            return inverted ? metal::max(held, float4(1.0F - coverage.x, coverage.y, 0.0F, 0.0F) * weight) : over();
        };
        return size > 0.0F && metal::length_squared(offset) <= limit * limit && metal::all(metal::abs(item.site) + limit <= half_frame) ? drawn() : held;
    };
    const float4 drawn = scatter_fold(parameters.elements, at, reach, pixel, varied_across(extent), float4(0.0F), stamp);
    output.write(inverted ? shape_paint(float2(1.0F - drawn.x, drawn.y), fill, outline) : drawn, position);
}
