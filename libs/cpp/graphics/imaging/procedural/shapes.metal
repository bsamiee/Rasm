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

struct Bolt_chain {
    float4 bounds;
    float radius;
    bool active;
};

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
    threadgroup Bolt_chain chains[bolt_max_chains];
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

    const auto build_chain = [&](const uint chain) {
        const uint start = bolt_chain_start(chain);
        const float4 first = nodes[start];
        const auto scan = [&](const uint k, const Bolt_chain held) -> Bolt_chain {
            const float4 node = nodes[start + k];
            return {float4(metal::min(held.bounds.xy, node.xy), metal::max(held.bounds.zw, node.xy)), metal::max(held.radius, node.z), held.active || node.w != 0.0F};
        };
        chains[chain] = fold(1U, bolt_chain_segments + 1U, 1U, Bolt_chain{first.xyxy, first.z, false}, scan);
    };
    each(lane, total, group_size, load_node);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each(lane, chain_count, group_size, build_chain);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto nearest = [&](const uint chain, const float2 held) {
        const float distance = box_distance_squared(point, chains[chain].bounds);
        return distance < held.x ? float2(distance, float(chain)) : held;
    };
    const uint first_chain = uint(fold(1U, bolt_trunk_chains, 1U, float2(box_distance_squared(point, chains[0].bounds), 0.0F), nearest).y);
    const auto trace = [&](const uint chain, const Field_sample held) {
        const uint first = bolt_chain_start(chain);
        const auto segment = [&](const uint k, const Field_sample stroke) {
            const float4 a = nodes[k];
            const float4 b = nodes[k + 1U];
            return b.w != 0.0F ? bolt_nearer(stroke, field_capsule(point, a.xy, b.xy, a.z, b.z)) : stroke;
        };
        return fold(first, first + bolt_chain_segments, 1U, held, segment);
    };
    const auto sweep_chains = [&](const uint chain, const Field_sample best) {
        const Bolt_chain bounds = chains[chain];
        const float reach = best.distance + bounds.radius;
        return chain != first_chain && bounds.active && reach >= 0.0F && box_distance_squared(point, bounds.bounds) <= reach * reach ? trace(chain, best) : best;
    };
    const auto [distance, width] = fold(0U, chain_count, 1U, trace(first_chain, field_empty()), sweep_chains);
    const bool glowing = parameters.reach > 0.0F && width > 0.0F && parameters.gain > 0.0F;
    const float halo = glowing ? bolt_halo(distance, width, parameters.reach, parameters.gain) : 0.0F;
    const float sheath = glowing ? bolt_sheath(distance, width, parameters.reach, parameters.gain) : 0.0F;
    output.write(float4(distance, width, halo, sheath), position);
}

[[kernel]] void shape_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    metal::texture2d<float, metal::access::read> colors [[texture(2)]],
    constant Shape_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 sampled = distances.read(position);
    const Field_sample field{sampled.x, sampled.y};
    const auto frame = transform(parameters.frame);
    const float2 point = frame * float3(float2(position), 1.0F);
    const float2 coverage = shape_coverages(parameters, field, point, seeded(parameters.seed), noise_footprint(frame));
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
    const float rim = metal::max(0.0F, inverted ? -style.outline_offset : style.outline_offset + style.outline_width) + style.roughness + 0.5F * style.band;
    const auto reach = [rim](const float size, const float, const Scatter_lattice) { return size + rim; };
    const float4 fill = colors.get_width() > 1U ? colors.read(uint2(1U, 0U)) : float4(0.0F);
    const float4 outline = colors.read(uint2(0U));
    const uint seed = seeded(style.seed);
    const device uchar* const instructions = step_after<Shape_copies>(buffer);
    const auto stamp = [&](const float4 held, const Scattered item, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) -> float4 {
        const float size = item.size * (1.0F - parameters.size_spread * item.draw.y);
        const float limit = size + rim;
        const auto drawn = [&] {
            const float scale = size / parameters.radius;
            const float angle = parameters.turn * (2.0F * item.draw.x - 1.0F);
            const float2 local = rotation(angle) * (offset * float2(1.0F, -1.0F));
            const Field_sample field = field_sample(instructions, parameters.program, local / scale);
            const float2 coverage = shape_coverages(style, {field.distance * scale, field.width * scale}, local, branch(seed, item.key), pixel);
            const float weight = metal::saturate(item.gain * item.share);
            const auto over = [&] {
                const float4 painted = shape_paint(coverage, fill, outline) * weight;
                return metal::fma(held, float4(1.0F - painted.a), painted);
            };
            return inverted ? metal::max(held, float4(1.0F - coverage.x, coverage.y, 0.0F, 0.0F) * weight) : over();
        };
        return size > 0.0F && metal::length_squared(offset) <= limit * limit && metal::all(metal::abs(item.site) + limit <= half_frame) ? drawn() : held;
    };
    const float4 drawn = scatter_fold(parameters.elements, at, reach, pixel, varied_across(extent), float4(0.0F), stamp);
    output.write(inverted ? shape_paint(float2(1.0F - drawn.x, drawn.y), fill, outline) : drawn, position);
}
