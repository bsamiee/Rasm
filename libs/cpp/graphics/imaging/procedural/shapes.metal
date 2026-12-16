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

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto bolt_draw(const Bolt_path parameters, const int3 cell) -> float { return 0.5F + 0.5F * gradient_noise(float4(2.0F * float3(cell) + 0.5F, parameters.clock), seeded(parameters.seed)); }

template <int Levels>
inline auto bolt_vertex(const Bolt_path parameters, const int2 at, const float2 start, const float2 direction, const float length) -> float2 {
    constexpr int segments = 1 << Levels;
    const auto displaced = [&](const auto& self, const float offset, const int level) __attribute__((always_inline)) -> float {
        const int step = segments >> level;
        const int middle = (at.x & -2 * step) + step;
        const float tent = 1.0F - float(metal::abs(at.x - middle) << level) / float(segments);
        return level <= metal::min(Levels, parameters.depth)
                   ? self(self, offset + tent * parameters.displacement * (2.0F * float(step) * length / float(segments)) * (2.0F * bolt_draw(parameters, int3(middle, at.y, 0)) - 1.0F), level + 1)
                   : offset;
    };
    return start + float(at.x) * length / float(segments) * direction + displaced(displaced, 0.0F, 1) * float2(-direction.y, direction.x);
}

inline auto bolt_channel(const Bolt_path parameters, const int node) -> float2 {
    return bolt_vertex<bolt_limit_levels>(parameters, int2(node, 0), float2(0.0F, parameters.length), float2(0.0F, -1.0F), 2.0F * parameters.length);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void bolt_path(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Bolt_path& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    constexpr int forks = 1 << bolt_limit_forks;
    const int2 at = int2(position);
    const auto forked = [&] {
        const int level = 31 - metal::clz(at.y);
        const float2 turn = bearing(metal::select(-1.0F, 1.0F, at.y % 2 == 0) * parameters.spread * (0.5F + bolt_draw(parameters, int3(at.y, 0, 1))));
        return bolt_vertex<bolt_limit_forks>(parameters,
            at,
            bolt_channel(parameters, (2 * (at.y - (1 << level)) + 1) * (1 << bolt_limit_levels) >> (level + 1)),
            float2(turn.y, -turn.x),
            parameters.reach * 2.0F * parameters.length * (0.5F + bolt_draw(parameters, int3(at.y, 0, 2))));
    };
    output.write(at.y == 0       ? float4(bolt_channel(parameters, at.x), parameters.thickness / 2.0F, 1.0F)
                 : at.x <= forks ? float4(forked(), parameters.taper * parameters.thickness * (1.0F - float(at.x) / float(forks)) / 2.0F, 1.0F)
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
        nodes[lane] = float4(paths.read(texel).xyz, float(texel.x != 0U));
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return nodes[0];
    };
    const auto traced = [&](const auto& self, const Field_sample bolt, const float4 start, const uint flat, const uint slot) -> float2 {
        const float4 end = slot == 0U ? staged(flat) : nodes[slot];
        const Field_sample joined = end.w == 0.0F ? bolt : field_union(bolt, field_capsule(point, start.xy, end.xy, start.z, end.z), 0.0F);
        return flat + 1U < total ? self(self, joined, end, flat + 1U, metal::select(slot + 1U, 0U, slot + 1U == size.x * size.y)) : float2(joined.distance, joined.width);
    };
    output.write(float4(traced(traced, field_empty(), float4(0.0F), 0U, 0U), 0.0F, 1.0F), position);
}

[[kernel]] void shape_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> distances [[texture(1)]],
    metal::texture2d<float, metal::access::read> colors [[texture(2)]],
    constant Shape_layer& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 sampled = distances.read(position);
    const Field_sample field{sampled.x, sampled.y};
    const Field_sample shape = parameters.inverted != 0U ? field_inverted(field) : field;
    const float margin = parameters.roughness + parameters.band * 0.5F;
    const float outer = parameters.outline_offset + parameters.outline_width;
    const bool banded = shape.distance >= metal::min(parameters.outline_offset, 0.0F) - margin && shape.distance <= metal::max(outer, 0.0F) + margin;
    const auto gated = [&] {
        return metal::saturate(basis_sample(parameters.gate, float4(2.5F * (transform(parameters.frame) * float3(float2(position), 1.0F)), 0.0F, 0.0F), seeded(parameters.seed)).value);
    };
    const float growth = parameters.roughness == 0.0F || !banded ? 0.0F : -parameters.roughness * (2.0F * gated() - 1.0F);
    const auto coverage = [&](const float offset) { return field_coverage(shape, offset + growth, parameters.band); };
    const float fill = colors.get_width() > 1U ? coverage(0.0F) : 0.0F;
    const float inner = parameters.outline_offset == 0.0F && colors.get_width() > 1U ? fill : coverage(parameters.outline_offset);
    const float ring = parameters.outline_width == 0.0F ? 0.0F : coverage(outer) - inner;
    const float3 interior = fill > 0.0F ? fill * colors.read(uint2(1U, 0U)).rgb : float3(0.0F);
    output.write(float4(interior + ring * colors.read(uint2(0U)).rgb, fill + ring), position);
}
