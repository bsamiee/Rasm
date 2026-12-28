#include <metal_stdlib>

#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "shapes.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint bolt_threads = 256U;
constexpr constant uint bolt_trunk_nodes = (1U << bolt_limit_levels) + 1U;
constexpr constant uint bolt_chain_segments = 1U << bolt_limit_forks;
constexpr constant uint bolt_fork_nodes = bolt_chain_segments + 1U;
constexpr constant uint bolt_trunk_chains = (bolt_trunk_nodes - 1U) / bolt_chain_segments;
constexpr constant uint bolt_max_forks = (1U << bolt_limit_levels) - 1U;
constexpr constant uint bolt_max_nodes = bolt_trunk_nodes + bolt_max_forks * bolt_fork_nodes;
constexpr constant uint bolt_max_chains = bolt_trunk_chains + bolt_max_forks;
constexpr constant uint copies_most = 24U;
constexpr constant uint copies_taps = 5U;
constexpr constant uint copies_steps = 4096U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Bolt_chain {
    float4 bounds;
    float radius;
    bool active;
};

struct Placed_copy {
    Scattered element;
    float2 offset;
    float scale;
};

struct Copies {
    metal::array<Placed_copy, copies_most> latest;
    metal::array<Shape_sample<float>, copies_most> fields;
    metal::array<float2, copies_most> slopes;
    metal::array<float2, copies_most> covers;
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
    const float rim = metal::max(0.0F, inverted ? -style.outline_offset : style.outline_offset + style.outline_width) + metal::abs(style.roughness) + 0.5F * style.band;
    const auto reach = [rim](const float size, const float, const Scatter_lattice) { return size + rim; };
    const float4 fill = colors.get_width() > 1U ? colors.read(uint2(1U, 0U)) : float4(0.0F);
    const float4 outline = colors.read(uint2(0U));
    const uint seed = seeded(style.seed);
    const device uchar* const instructions = step_after<Shape_copies>(buffer);
    Copies copies;
    const auto near = [&](const uint held, const Scattered item, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) -> uint {
        const float size = item.size * (1.0F - parameters.size_spread * item.draw.y);
        const float limit = size + rim;
        const bool seen = size > 0.0F && metal::length_squared(offset) <= limit * limit && metal::all(metal::abs(item.site) + limit <= half_frame);
        const auto kept = [&] {
            copies.latest[held % copies_most] = {item, offset, size / parameters.radius};
            return held + 1U;
        };
        return seen ? kept() : held;
    };
    const uint found = scatter_fold(parameters.elements, at, reach, pixel, Scatter_frame::across(extent), 0U, near);
    const uint count = metal::min(found, copies_most);
    const auto place = [&](const uint age) { return (found - 1U - age) % copies_most; };
    const auto facing_of = [&](const uint slot) { return Facing(scatter_attitude(parameters.elements, copies.latest[slot].element, float2(0.0F)), parameters.thinness); };
    const auto placed = [&](const uint slot, const float2 offset) {
        return rotation(parameters.turn * (2.0F * copies.latest[slot].element.draw.x - 1.0F)) * (facing_of(slot).local(offset) * float2(1.0F, -1.0F));
    };

    struct Tap {
        float2 point;
        uint slot;
        uint side;
        uint count;
    };

    each(Steps<copies_most>(count), [&](const uint slot) { copies.fields[slot] = shape_empty(); });
    const auto opened = [&](const uint group) {
        constexpr metal::array<float2, copies_taps> beside{{float2(0.0F), float2(0.5F, 0.0F), float2(-0.5F, 0.0F), float2(0.0F, 0.5F), float2(0.0F, -0.5F)}};
        const uint slot = place(group / copies_taps);
        const uint side = group % copies_taps;
        const bool read = side == 0U || !facing_of(slot).upright();
        return Tap{placed(slot, copies.latest[slot].offset + pixel * beside[side]) / copies.latest[slot].scale, slot, side, read ? parameters.program.count : 0U};
    };
    fold_groups(Steps<copies_steps>(), count * copies_taps, Shape_walk<>{instructions}, opened, [&](const Tap tap, const uint step, const Shape_walk<> held) __attribute__((always_inline)) {
        const Shape_walk<> walk = (step == 0U ? Shape_walk<>{instructions} : held).stepped(tap.point.x, tap.point.y);
        const Shape_sample<float> top = walk.stack.samples[0];
        const auto closed = [&]() __attribute__((always_inline)) {
            const float scale = copies.latest[tap.slot].scale;
            const float risen = (tap.side % 2U == 1U ? scale : -scale) * top.distance;
            copies.fields[tap.slot] = tap.side == 0U ? top.scaled(scale) : copies.fields[tap.slot];
            copies.slopes[tap.slot] = tap.side == 0U ? float2(0.0F) : copies.slopes[tap.slot] + (tap.side < 3U ? float2(risen, 0.0F) : float2(0.0F, risen));
            return walk;
        };
        return step + 1U == tap.count ? closed() : walk;
    });
    const auto styled = [&](const uint slot) __attribute__((always_inline)) {
        return with<&Shape_layer::band>(style, style.band * (facing_of(slot).upright() ? 1.0F : metal::max(metal::length(copies.slopes[slot]) / pixel, 1.0F)));
    };
    const auto oriented = [&](const uint slot) { return inverted ? shape_inverted(copies.fields[slot]) : copies.fields[slot]; };
    const uint2 rough = fold(Steps<copies_most>(count), uint2(copies_most), [&](const uint rank, const uint2 held) {
        const uint slot = place(count - 1U - rank);
        copies.covers[slot] = shape_coverages(styled(slot), oriented(slot), 0.0F);
        return shape_banded(styled(slot), oriented(slot)) ? uint2(slot, held.x) : held;
    });
    each(Steps<2U>(), [&](const uint index) {
        const uint slot = rough[index];
        const auto torn = [&] {
            const Placed_copy copy = copies.latest[slot];
            copies.covers[slot] = shape_coverages(styled(slot), copies.fields[slot], placed(slot, copy.offset), branch(seed, copy.element.key), pixel);
        };
        slot < copies_most ? torn() : void();
    });
    const float4 drawn = fold(Steps<copies_most>(count), float4(0.0F), [&](const uint rank, const float4 held) {
        const uint slot = place(count - 1U - rank);
        const float2 coverage = copies.covers[slot];
        const float weight = metal::saturate(copies.latest[slot].element.gain * copies.latest[slot].element.share);
        return inverted ? metal::max(held, float4(1.0F - coverage.x, coverage.y, 0.0F, 0.0F) * weight) : source_over(held, shape_paint(coverage, fill, outline) * weight);
    });
    output.write(inverted ? shape_paint(float2(1.0F - drawn.x, drawn.y), fill, outline) : drawn, position);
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

[[kernel]] void scatter_coverage(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_scatter_coverage_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    constexpr float resolved_radius = 0.5F;
    const auto band = [=, softness = parameters.softness](const float radius) { return metal::max(pixel, softness * radius); };
    const auto reach = [=](const float radius, const float, const Scatter_lattice) { return radius + metal::max(band(radius) * 0.5F, M_SQRT1_2_F * pixel); };
    const auto paint = [=](const float held, const Scattered site, const float2 offset, const Scatter_lattice) {
        const float ratio = site.size / pixel;
        const float resolved = shape_coverage(metal::length(offset) - site.size, band(site.size));
        const auto integrated = [&] { return iris_disc_mass(ratio, float4(offset / pixel - 0.5F, offset / pixel + 0.5F)); };
        const float coverage = ratio < resolved_radius ? metal::mix(integrated(), resolved, metal::smoothstep(0.5F * resolved_radius, resolved_radius, ratio)) : resolved;
        return metal::fma(1.0F - held, metal::saturate(coverage * site.gain * site.share), held);
    };
    const float alpha = scatter_fold(parameters.scatter, pixel_offset(position, extent) * pixel, reach, 0.0F, Scatter_frame::across(extent), 0.0F, paint);
    output.write(float4(float3(alpha), 1.0F), position);
}
