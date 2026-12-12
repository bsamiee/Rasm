#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto limit_speed(const float2 v, const float limit) -> float2 { return v * metal::min(1.0F, limit / metal::max(metal::length(v), FLT_MIN)); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void liquid_particles_seed(device float4* const points [[buffer(0)]],
    const device uint& initialized [[buffer(1)]],
    constant float4& spawn [[buffer(2)]],
    constant uint& seed [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    if (initialized == 0U) {
        points[index] = float4(spawn.xy + unit_draws(pcg(uint3(index, seed, 0U))).xy * spawn.zw, 0.0F, 0.0F);
    }
}

[[kernel]] void liquid_grid_scatter(const device float4* const points [[buffer(0)]],
    device metal::atomic_int* const grid [[buffer(1)]],
    constant uint2& size [[buffer(2)]],
    constant float2& scale [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const float4 point = points[index];
    const float2 sample = metal::clamp(point.xy / scale.x - 0.5F, 0.0F, float2(size.x - 1U, size.y - 1U));
    const uint2 first = uint2(sample);
    const float2 fraction = metal::fract(sample);
    const auto deposit = [&](const auto corner) {
        const uint2 next = metal::min(first + uint2(corner % 2U, corner / 2U), size - 1U);
        const float2 blend = metal::select(1.0F - fraction, fraction, bool2(corner % 2U, corner / 2U));
        const int mass = int(metal::round(512.0F * blend.x * blend.y));
        const int2 momentum = int2(metal::round(float(mass) * metal::clamp(point.zw / scale.y, -1.0F, 1.0F)));
        device metal::atomic_int* const target = grid + 3U * (next.y * size.x + next.x);
        metal::atomic_fetch_add_explicit(target, mass, metal::memory_order_relaxed);
        metal::atomic_fetch_add_explicit(target + 1U, momentum.x, metal::memory_order_relaxed);
        metal::atomic_fetch_add_explicit(target + 2U, momentum.y, metal::memory_order_relaxed);
    };
    const auto splat = [&](const auto... corners) { (deposit(corners), ...); };
    splat(0U, 1U, 2U, 3U);
}

[[kernel]] void liquid_grid_density(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const device int* const grid [[buffer(0)]],
    constant float2& scale [[buffer(1)]],
    constant float& rest_density [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const device int* const cell = grid + 3U * (gid.y * output.get_width() + gid.x);
    const float mass = float(cell[0]) * (1.0F / 512.0F);
    const float2 velocity = float2(cell[1], cell[2]) * (scale.y / float(metal::max(1, cell[0])));
    output.write(float4(velocity, mass, metal::max(mass - rest_density, 0.0F)), gid);
}

[[kernel]] void liquid_particles(device float4* const points [[buffer(0)]],
    constant float2& scale [[buffer(1)]],
    constant float4& solver [[buffer(2)]],
    constant float2& gravity [[buffer(3)]],
    metal::texture2d<float, metal::access::sample> grid [[texture(0)]],
    metal::texture2d<float, metal::access::sample> container [[texture(1)]],
    const uint index [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float4 point = points[index];
    const float2 p = point.xy;
    const float2 cell = p / scale.x;
    const float2 pressure(grid.sample(linear, cell + float2(1.0F, 0.0F)).a - grid.sample(linear, cell - float2(1.0F, 0.0F)).a,
        grid.sample(linear, cell + float2(0.0F, 1.0F)).a - grid.sample(linear, cell - float2(0.0F, 1.0F)).a);
    const float2 fluid = grid.sample(linear, cell).xy;
    const float2 velocity = limit_speed(metal::mix(point.zw, fluid, solver.z) + solver.x * (gravity - pressure * solver.y / (2.0F * scale.x)), scale.y);
    const float2 proposed = p + solver.x * velocity;
    const float2 extent(container.get_width(), container.get_height());
    const float2 clipped = metal::clamp(proposed, 0.5F, extent - 0.5F);
    const float clearance = container.sample(linear, clipped).r;
    const float2 gradient = safe_normalize(float2(container.sample(linear, clipped + float2(1.0F, 0.0F)).r - container.sample(linear, clipped - float2(1.0F, 0.0F)).r,
        container.sample(linear, clipped + float2(0.0F, 1.0F)).r - container.sample(linear, clipped - float2(0.0F, 1.0F)).r));
    const float2 normal = metal::select(float2(0.0F), metal::sign(proposed - clipped), proposed != clipped);
    const float2 wall = clearance > 0.0F ? gradient : normal;
    const float2 resolved = clearance > 0.0F ? metal::clamp(clipped - clearance * gradient, 0.5F, extent - 0.5F) : clipped;
    const float2 bounce = velocity - (1.0F + solver.w) * metal::max(0.0F, metal::dot(velocity, wall)) * wall;
    points[index] = float4(resolved, bounce);
}

[[kernel]] void liquid_particles_surface(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> density [[texture(1)]],
    metal::texture2d<float, metal::access::sample> background [[texture(2)]],
    constant float4& tint [[buffer(0)]],
    constant float4& surface [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 p = float2(gid) + 0.5F;
    const float2 cell = p / surface.x;
    const auto depth = [&](const float2 at) {
        const float diagonal = 0.5F;
        return 0.5F * density.sample(linear, at).b
               + 0.125F
                     * (density.sample(linear, at + diagonal).b + density.sample(linear, at - diagonal).b + density.sample(linear, at + float2(diagonal, -diagonal)).b
                         + density.sample(linear, at + float2(-diagonal, diagonal)).b);
    };
    const float level = depth(cell);
    const float2 slope(depth(cell + float2(0.5F, 0.0F)) - depth(cell - float2(0.5F, 0.0F)), depth(cell + float2(0.0F, 0.5F)) - depth(cell - float2(0.0F, 0.5F)));
    const float area = metal::smoothstep(0.4F * surface.y, surface.y, level);
    const float2 distortion = slope * (surface.z / (level + surface.y));
    const float4 back = background.sample(linear, p + distortion);
    const float3 attenuation = metal::exp(-metal::max(1.0F - tint.rgb, 0.0F) * (level * tint.a));
    const float3 normal = safe_normalize(float3(-slope, 1.0F));
    const float highlight = metal::powr(metal::saturate(metal::dot(normal, float3(0.2357F, -0.2357F, 0.9428F))), 24.0F) * surface.w;
    const float4 liquid = float4(back.rgb * attenuation + highlight, metal::max(back.a, area));
    output.write(metal::mix(background.read(gid), liquid, area), gid);
}
