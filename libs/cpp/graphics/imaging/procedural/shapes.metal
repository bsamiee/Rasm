#include <metal_stdlib>

#include "graphics/imaging/procedural/shapes.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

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

[[kernel]] void bolt_path(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Bolt_path& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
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
    const uint2 position [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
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
    const auto load_nodes = [&](const auto& self, const uint flat) -> uint {
        const uint spill = flat - channel;
        const uint2 texel = flat < channel ? uint2(flat, 0U) : uint2(spill % bolt_fork_nodes, 1U + spill / bolt_fork_nodes);
        const float4 node = paths.read(texel);
        nodes[flat] = float4(node.xyz, texel.x == 0U ? 0.0F : node.w);
        if (flat + group_size >= total) {
            return flat;
        }
        [[clang::musttail]] return self(self, flat + group_size);
    };

    struct Bolt_chain_summary {
        float4 box;
        float2 meta;
    };

    const auto build_chains = [&](const auto& self, const uint chain) -> uint {
        const uint start = bolt_chain_start(chain);
        const float4 first = nodes[start];
        const auto scan = [&](const auto& next, const uint k, const float4 box, const float radius, const bool active) __attribute__((always_inline)) -> Bolt_chain_summary {
            const float4 node = nodes[start + k];
            const float4 grown = float4(metal::min(box.xy, node.xy), metal::max(box.zw, node.xy));
            const float widest = metal::max(radius, node.z);
            const bool any_active = active || node.w != 0.0F;
            if (k == bolt_chain_segments) {
                return {grown, any_active ? float2(widest, 2.0F * widest) : float2(-1.0F, 0.0F)};
            }
            [[clang::musttail]] return next(next, k + 1U, grown, widest, any_active);
        };
        const Bolt_chain_summary summary = scan(scan, 1U, float4(first.xy, first.xy), first.z, false);
        chain_boxes[chain] = summary.box;
        chain_meta[chain] = summary.meta;
        if (chain + group_size >= chain_count) {
            return chain;
        }
        [[clang::musttail]] return self(self, chain + group_size);
    };
    static_cast<void>(lane < total ? load_nodes(load_nodes, lane) : 0U);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    static_cast<void>(lane < chain_count ? build_chains(build_chains, lane) : 0U);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto trace_chain = [&](const Field_sample seed_best, const uint chain) __attribute__((always_inline)) -> Field_sample {
        const uint start = bolt_chain_start(chain);
        const auto step = [&](const auto& self, const Field_sample held, const uint k) __attribute__((always_inline)) -> float2 {
            const float4 a = nodes[start + k];
            const float4 b = nodes[start + k + 1U];
            const Field_sample joined = b.w == 0.0F ? held : field_union(held, field_capsule(point, a.xy, b.xy, a.z, b.z), 0.0F);
            if (k + 1U == bolt_chain_segments) {
                return float2(joined.distance, joined.width);
            }
            [[clang::musttail]] return self(self, joined, k + 1U);
        };
        const float2 res = step(step, seed_best, 0U);
        return Field_sample{res.x, res.y};
    };
    const auto nearest_trunk = [&]() {
        const auto pick = [&](const auto& self, const uint c, const uint best_c, const float best_d2) __attribute__((always_inline)) -> uint {
            const float d2 = box_distance_squared(point, chain_boxes[c]);
            const bool closer = d2 < best_d2;
            const uint next_c = closer ? c : best_c;
            const float next_d2 = closer ? d2 : best_d2;
            if (c + 1U == bolt_trunk_chains) {
                return next_c;
            }
            [[clang::musttail]] return self(self, c + 1U, next_c, next_d2);
        };
        return pick(pick, 1U, 0U, box_distance_squared(point, chain_boxes[0]));
    };
    const uint first_chain = nearest_trunk();
    const Field_sample initial = trace_chain(field_empty(), first_chain);
    const auto sweep_chains = [&](const auto& self, const Field_sample best, const uint chain) __attribute__((always_inline)) -> float2 {
        const float2 meta = chain_meta[chain];
        const bool skip = chain == first_chain || meta.x < 0.0F;
        const float limit = best.distance + meta.x + 1e-5F;
        const bool pruned = skip || ((limit <= 0.0F || box_distance_squared(point, chain_boxes[chain]) >= limit * limit) && meta.y <= best.width);
        const Field_sample next = pruned ? best : trace_chain(best, chain);
        if (chain + 1U == chain_count) {
            return float2(next.distance, next.width);
        }
        [[clang::musttail]] return self(self, next, chain + 1U);
    };
    const float2 stroke = sweep_chains(sweep_chains, initial, 0U);
    const bool glowing = parameters.reach > 0.0F && stroke.y > 0.0F && parameters.gain > 0.0F;
    const float halo = glowing ? bolt_halo(stroke.x, stroke.y, parameters.reach, parameters.gain) : 0.0F;
    const float sheath = glowing ? bolt_sheath(stroke.x, stroke.y, parameters.reach, parameters.gain) : 0.0F;
    output.write(float4(stroke, halo, sheath), position);
}

[[kernel]] void shape_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    metal::texture2d<float, metal::access::read> colors [[texture(2)]],
    constant Shape_layer& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 sampled = distances.read(position);
    const Field_sample field{sampled.x, sampled.y};
    const float2 point = transform(parameters.frame) * float3(float2(position), 1.0F);
    const float2 coverage = shape_coverages(parameters, field, point, seeded(parameters.seed));
    const float4 fill = colors.get_width() > 1U ? colors.read(uint2(1U, 0U)) : float4(0.0F);
    output.write(shape_paint(coverage, fill, colors.read(uint2(0U))), position);
}

[[kernel]] void shape_copies(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    const device uchar* const buffer [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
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
