#include <metal_stdlib>

#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "shapes.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint bolt_threads = 256U;
constexpr constant uint bolt_trunk_nodes = (1U << bolt_limit_levels) + 1U;
constexpr constant uint bolt_chain_segments = 1U << bolt_limit_forks;
constexpr constant uint bolt_fork_nodes = bolt_chain_segments + 1U;
constexpr constant uint bolt_trunk_chains = (bolt_trunk_nodes - 1U) / bolt_chain_segments;
constexpr constant uint bolt_max_forks = (1U << bolt_limit_levels) - 1U;
constexpr constant uint bolt_max_nodes = bolt_trunk_nodes + bolt_max_forks * bolt_fork_nodes;
constexpr constant uint bolt_max_chains = bolt_trunk_chains + bolt_max_forks;

// --- [TYPES] ---------------------------------------------------------------------------

struct Bolt_chain {
    float4 bounds;
    float radius;
    bool active;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto box_distance_squared(const float2 point, const float4 box) -> float { return metal::length_squared(metal::max(metal::max(box.xy - point, point - box.zw), 0.0F)); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void bolt_path(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Bolt_path& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    constexpr int forks = 1 << bolt_limit_forks;
    const int2 at = int2(position);
    const auto forked = [&]() -> float4 {
        const Bolt_subfork branch = bolt_subfork(parameters, at.y);
        return branch.active ? float4(bolt_vertex<bolt_limit_forks>(parameters, at, branch.start, branch.direction, branch.reach), bolt_branch_radius(parameters, branch.scale, at.x), 1.0F)
                             : float4(0.0F);
    };
    output.write(at.y == 0 ? float4(bolt_channel(parameters, at.x), bolt_trunk_radius(parameters, at.x), 1.0F) : at.x <= forks ? forked() : float4(0.0F), position);
}

[[kernel, max_total_threads_per_threadgroup(bolt_threads)]] void bolt_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> paths [[texture(1)]],
    constant Bolt_field& parameters [[buffer(0)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    const uint2 position = grid_position();
    threadgroup float4 nodes[bolt_max_nodes];
    threadgroup Bolt_chain chains[bolt_max_chains];
    const uint channel = metal::min(paths.get_width(), bolt_trunk_nodes);
    const uint branches = metal::min(paths.get_height() - 1U, bolt_max_forks);
    const uint fork_nodes = metal::min(channel, bolt_fork_nodes);
    const uint trunk_chains = metal::max(1U, (channel + bolt_chain_segments - 2U) / bolt_chain_segments);
    const Worker worker{local.y * size.x + local.x, size.x * size.y};
    const uint total = channel + branches * fork_nodes;
    const uint chain_count = trunk_chains + branches;
    const float2 point = transform(parameters.frame) * float3(shading::sample_position(position), 1.0F);
    const auto load_node = [&](const uint flat) {
        const uint spill = flat - channel;
        nodes[flat] = paths.read(flat < channel ? uint2(flat, 0U) : uint2(spill % fork_nodes, 1U + spill / fork_nodes));
    };
    const auto chain_range = [=](const uint chain) {
        const uint first = chain < trunk_chains ? chain * bolt_chain_segments : channel + (chain - trunk_chains) * fork_nodes;
        return uint2(first, chain < trunk_chains ? metal::min(first + bolt_fork_nodes, channel) : first + fork_nodes);
    };
    const auto build_chain = [&](const uint chain) {
        const uint2 span = chain_range(chain);
        const float4 first = nodes[span.x];
        const auto scan = [&](const uint step, const Bolt_chain held) -> Bolt_chain {
            const float4 node = nodes[span.x + 1U + step];
            return {float4(metal::min(held.bounds.xy, node.xy), metal::max(held.bounds.zw, node.xy)), metal::max(held.radius, node.z), held.active || node.w != 0.0F};
        };
        chains[chain] = fold(Steps<bolt_chain_segments>(metal::subsat(span.y, span.x + 1U)), Bolt_chain{first.xyxy, first.z, first.w != 0.0F}, scan);
    };
    each_share<bolt_max_nodes>(total, worker, load_node);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    each_share<bolt_max_chains>(chain_count, worker, build_chain);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto nearest = [&](const uint chain, const float2 held) {
        const float distance = box_distance_squared(point, chains[chain].bounds);
        return distance < held.x ? float2(distance, float(chain)) : held;
    };
    const uint first_chain = uint(fold(Steps<bolt_trunk_chains>(trunk_chains), float2(INFINITY, 0.0F), nearest).y);
    const auto trace = [&](const uint chain, const Shape_sample<float> held) {
        const uint2 span = chain_range(chain);
        const uint segments = metal::max(span.y - span.x, 2U) - 1U;
        return fold(Steps<bolt_chain_segments>(segments), held, [&](const uint step, const Shape_sample<float> stroke) {
            const float4 a = nodes[span.x + step];
            const float4 b = nodes[metal::min(span.x + step + 1U, span.y - 1U)];
            return b.w != 0.0F ? bolt_nearer(stroke, shape_sample(capsule(a.xy, b.xy, a.z, b.z), point)) : stroke;
        });
    };
    const auto sweep_chains = [&](const uint chain, const Shape_sample<float> best) {
        const Bolt_chain bounds = chains[chain];
        const float reach = best.distance + bounds.radius;
        return chain != first_chain && bounds.active && reach >= 0.0F && box_distance_squared(point, bounds.bounds) <= reach * reach ? trace(chain, best) : best;
    };
    const Shape_sample<float> stroke = fold(Steps<bolt_max_chains>(chain_count), trace(first_chain, shape_empty()), sweep_chains);
    const float corona = parameters.gain * bolt_corona(stroke, parameters.reach);
    output.write(float4(stroke.distance, stroke.width, corona, metal::saturate(corona)), position);
}

[[kernel]] void shape_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    metal::texture2d<float, metal::access::read> colors [[texture(2)]],
    constant Shape_layer& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 sampled = distances.read(position);
    const Shape_sample<float> field{sampled.x, sampled.y};
    const auto frame = transform(parameters.frame);
    const float2 point = frame * float3(shading::sample_position(position), 1.0F);
    const float2 coverage = shape_coverages(parameters, field, point, seeded(parameters.seed), noise_footprint(frame));
    const float4 fill = colors.get_width() > 1U ? colors.read(uint2(1U, 0U)) : float4(0.0F);
    output.write(shape_paint(coverage, fill, colors.read(uint2(0U))), position);
}

[[kernel]] void distance(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device metal_field_program_parameters& program [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto field = shape_sample(Shape_program{step_after(program), program}, shading::sample_position(position));
    output.write(float4(field.distance, field.width, 0.0F, 1.0F), position);
}

[[kernel]] void focus(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device metal_focus_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto defocus = [&] {
        return parameters.cap
               * defocus_fraction(shape_sample(Shape_program{step_after(parameters), parameters.program}, shading::sample_position(position)).distance, parameters.feather, float(parameters.power));
    };
    output.write(float4(float3(parameters.cap > 0.0F ? defocus() : 0.0F), 1.0F), position);
}
