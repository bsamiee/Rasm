#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto precipitation(const float3 p, const float4 wind_shutter, const float4 rates, const uint seed) -> float {
    const float time = rates.x;
    const float density = rates.y;
    const float ice = rates.z;
    const float scale = rates.w;
    const float fall_speed = metal::mix(18.0F, 1.1F, ice);
    const float3 flow = wind_shutter.xyz - float3(0.0F, fall_speed, 0.0F);
    const float3 world = (p - time * flow) / scale;
    const int3 cell = int3(metal::floor(world));
    const float4 random = unit_draws(int4(cell, 0), seed);
    const auto streak = [&] {
        const float3 local = metal::fract(world) - metal::mix(0.15F, 0.85F, random.xyz);
        const float3 axis = safe_normalize(flow);
        const float length = metal::min(0.45F, fall_speed * wind_shutter.w / scale);
        const float3 offset = local - axis * metal::clamp(metal::dot(local, axis), -length, length);
        const float radius = metal::mix(0.045F, 0.15F, ice);
        return 1.0F - metal::smoothstep(0.45F * radius, radius, metal::fast::length(offset));
    };
    return random.w < density ? streak() : 0.0F;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void weather_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> world [[texture(2)]],
    metal::texture2d<float, metal::access::read> rays [[texture(3)]],
    constant float4& camera_haze [[buffer(0)]],
    constant float4& wind_shutter [[buffer(1)]],
    constant float4& rates [[buffer(2)]],
    constant float4& tint [[buffer(3)]],
    constant float2& view_range [[buffer(4)]],
    constant uint& seed [[buffer(5)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float4 end = world.read(gid);
    const float distance = metal::fast::distance(end.xyz, camera_haze.xyz);
    const float3 direction = safe_normalize(rays.read(gid).xyz);
    const bool seen = metal::length_squared(direction) > 0.5F;
    const float far = end.w > 0.0F ? metal::min(distance, view_range.y) : view_range.y;
    const auto sample = [&](const auto layer) {
        const float t = metal::mix(view_range.x, view_range.y, float(layer) / 7.0F);
        return t < far && seen ? precipitation(camera_haze.xyz + direction * t, wind_shutter, rates, branch(seed, layer)) : 0.0F;
    };
    const auto transmission = [&](const auto... layer) { return (... * (1.0F - sample(layer) * tint.a)); };
    const float transmittance = transmission(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U) * metal::fast::exp(-camera_haze.w * far);
    const float alpha = 1.0F - transmittance;
    output.write(source.read(gid) * transmittance + float4(tint.rgb * alpha, alpha), gid);
}

[[kernel]] void snow_cover(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> exposure [[texture(4)]],
    constant float4& coverage [[buffer(0)]],
    constant float4& tint [[buffer(1)]],
    constant uint& seed [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float4 p = positions.read(gid);
    const float sky = metal::saturate(exposure.read(gid).r) * tint.a;
    const auto settled = [&] {
        const float up = safe_normalize(normals.read(gid).xyz).y;
        const float warp = gradient_noise(3, float4(p.xyz * coverage.y, 0.0F), seed);
        const float h = metal::smoothstep(coverage.z - coverage.w, coverage.z + coverage.w, p.y + warp * coverage.w);
        return h * (1.0F - metal::smoothstep(coverage.x, coverage.x + 0.25F, 1.0F - up + warp * 0.2F));
    };
    const float opacity = p.w > 0.0F && sky > 0.0F ? sky * settled() : 0.0F;
    const float4 base = source.read(gid);
    output.write(float4(metal::mix(base.rgb, tint.rgb * base.a, opacity), base.a), gid);
}
