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

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bolt_path(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Bolt_path& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    constexpr int channel = 1 << bolt_limit_levels;
    constexpr int forks = 1 << bolt_limit_forks;
    const int2 at = int2(position);
    const auto forked = [&] {
        const Bolt_fork fork = bolt_fork(parameters, at.y);
        return bolt_vertex<bolt_limit_forks>(parameters, at, bolt_channel(parameters, fork.anchor), fork.direction, fork.reach);
    };
    const float pulse = 0.72F + 0.52F * bolt_draw(parameters, int3(at.x, 0, 4));
    const float trunk = 0.5F * parameters.thickness * pulse * (1.0F - 0.18F * float(at.x) / float(channel));
    const bool active = at.x <= forks && unit_draws(int4(at.y, 0, 0, 3), seeded(parameters.seed)).x < parameters.chance;
    output.write(at.y == 0 ? float4(bolt_channel(parameters, at.x), trunk, 1.0F)
                 : active  ? float4(forked(), parameters.taper * parameters.thickness * (1.0F - float(at.x) / float(forks)) / 2.0F, 1.0F)
                           : float4(0.0F),
        position);
}

[[kernel, max_total_threads_per_threadgroup(bolt_threads)]] void bolt_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> paths [[texture(1)]],
    constant Bolt_field& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 nodes[bolt_threads];
    const uint channel = paths.get_width();
    constexpr uint fork = (1U << bolt_limit_forks) + 1U;
    const uint lane = local.y * size.x + local.x;
    const uint total = channel + (paths.get_height() - 1U) * fork;
    const float2 point = transform(parameters.frame) * float3(float2(position), 1.0F);
    const auto staged = [&](const uint first) {
        const uint flat = metal::min(first + lane, total - 1U);
        const uint spill = flat - channel;
        const uint2 texel = flat < channel ? uint2(flat, 0U) : uint2(spill % fork, 1U + spill / fork);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        const float4 node = paths.read(texel);
        nodes[lane] = float4(node.xyz, texel.x == 0U ? 0.0F : node.w);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return nodes[0];
    };
    const auto traced = [&](const auto& self, const Field_sample bolt, const float4 start, const uint flat, const uint slot) -> float2 {
        const float4 end = slot == 0U ? staged(flat) : nodes[slot];
        const Field_sample joined = end.w == 0.0F ? bolt : field_union(bolt, field_capsule(point, start.xy, end.xy, start.z, end.z), 0.0F);
        return flat + 1U < total ? self(self, joined, end, flat + 1U, metal::select(slot + 1U, 0U, slot + 1U == size.x * size.y)) : float2(joined.distance, joined.width);
    };
    const float2 stroke = traced(traced, field_empty(), float4(0.0F), 0U, 0U);
    output.write(float4(stroke, parameters.reach > 0.0F && stroke.y > 0.0F ? bolt_halo(stroke.x, stroke.y, parameters.reach, parameters.gain) : 0.0F, 1.0F), position);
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
    const Shape_copies parameters = *reinterpret_cast<const device Shape_copies*>(buffer);
    const float2 extent = float2(texture_extent(output));
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    const float2 half_frame = 0.5F * extent * pixel;
    const float2 at = pixel_offset(position, extent) * pixel;
    const Shape_layer style = parameters.style;
    const bool inverted = style.inverted != 0U;
    const float rim = metal::abs(style.outline_offset) + style.outline_width + style.roughness + 0.5F * style.band;
    const auto reach = [rim](const float size, const float, const Scatter_lattice) { return size + rim; };
    const auto sampled = [&](const Scattered item, const float2 offset, const float size) {
        const float scale = size / parameters.radius;
        const float angle = parameters.turn * (2.0F * item.draw.x - 1.0F);
        const float2 local = rotation(angle) * (offset * float2(1.0F, -1.0F));
        const Field_sample field = field_sample(step_after<Shape_copies>(buffer), parameters.program, local / scale);
        return shape_coverages(style, {field.distance * scale, field.width * scale}, local, branch(seeded(style.seed), item.key));
    };
    const float4 fill = colors.get_width() > 1U ? colors.read(uint2(1U, 0U)) : float4(0.0F);
    const float4 outline = colors.read(uint2(0U));
    const auto within_copy = [&](const Scattered item, const float2 offset, const float size) {
        const float limit = size + rim;
        return size > 0.0F && metal::length_squared(offset) <= limit * limit && metal::all(metal::abs(item.site) + limit <= half_frame);
    };
    const auto inverted_copies = [&] {
        const auto stamp = [&](const float2 held, const Scattered item, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) -> float2 {
            const float size = item.size * (1.0F - parameters.size_spread * item.draw.y);
            const auto drawn = [&] {
                const float2 coverage = sampled(item, offset, size);
                return metal::max(held, float2(1.0F - coverage.x, coverage.y) * metal::saturate(item.gain * item.share));
            };
            return within_copy(item, offset, size) ? drawn() : held;
        };
        const float2 drawn = scatter_fold(parameters.elements, at, reach, pixel, varied_across(extent), float2(0.0F), stamp);
        return shape_paint(float2(1.0F - drawn.x, drawn.y), fill, outline);
    };
    const auto layered_copies = [&] {
        const auto stamp = [&](const float4 held, const Scattered item, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) -> float4 {
            const float size = item.size * (1.0F - parameters.size_spread * item.draw.y);
            const auto drawn = [&] {
                const float4 painted = shape_paint(sampled(item, offset, size), fill, outline) * metal::saturate(item.gain * item.share);
                return painted + held * (1.0F - painted.a);
            };
            return within_copy(item, offset, size) ? drawn() : held;
        };
        return scatter_fold(parameters.elements, at, reach, pixel, varied_across(extent), float4(0.0F), stamp);
    };
    output.write(inverted ? inverted_copies() : layered_copies(), position);
}
