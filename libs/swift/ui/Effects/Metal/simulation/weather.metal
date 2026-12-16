#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/background.h"
#include "graphics/shading/color.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Read>
[[gnu::always_inline]] static inline auto precipitation(const shader_weather weather, const float2 at, const float2 motion, const float pixel, const Read read) -> float {
    const float length = metal::fast::length(motion);
    const auto reach = [&](const float radius, const float, const Scatter_lattice lattice) { return metal::min(2.0F * lattice.cell, radius + pixel + length); };
    const auto opacity = [&](const float held, const Scattered drop, const float2 offset, const Scatter_lattice lattice) __attribute__((always_inline)) {
        const float2 streak = motion * metal::min(1.0F, lattice.cell / metal::max(FLT_EPSILON, length));
        const float2 delta = segment_offset(offset, -streak, streak);
        const float distance = metal::fast::length(delta);
        const float width = metal::max(pixel, drop.size);
        const float resolved = metal::saturate(drop.size / width);
        const float coverage = (1.0F - metal::smoothstep(0.2F * width, width, distance)) * resolved * metal::mix(resolved, 1.0F, metal::saturate(length / width));
        return held + (1.0F - held) * metal::saturate(drop.gain * drop.share * coverage);
    };
    return scatter_fold(weather.scatter.elements, at, reach, 0.0F, read, 0.0F, opacity);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void weather_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> world [[texture(2)]],
    metal::texture2d<float, metal::access::read> rays [[texture(3)]],
    constant shader_weather& weather [[buffer(0)]],
    const uint2 at [[thread_position_in_grid]]) {
    const uint2 size(output.get_width(), output.get_height());
    const uint2 center = (size - 1U) / 2U;
    const float2 extent = float2(size);
    const float side = metal::min(extent.x, extent.y);
    const float3 forward = safe_normalize(rays.read(center).xyz);
    const float3 neighbor_x = safe_normalize(rays.read(metal::min(center + uint2(1U, 0U), size - 1U)).xyz);
    const float3 neighbor_y = safe_normalize(rays.read(metal::min(center + uint2(0U, 1U), size - 1U)).xyz);
    const float3 axis_x = neighbor_x - forward * metal::dot(neighbor_x, forward);
    const float3 axis_y = neighbor_y - forward * metal::dot(neighbor_y, forward);
    const float3 right = safe_normalize(metal::length_squared(axis_x) > 0.0F ? axis_x : metal::cross(forward, float3(0.0F, 1.0F, 0.0F)));
    const float3 down = safe_normalize(metal::length_squared(axis_y) > 0.0F ? axis_y : metal::cross(right, forward));
    const float angle = metal::max(metal::fast::length(axis_x), metal::max(metal::fast::length(axis_y), 1.0F / side));
    const auto projected = [&](const float3 world_point) { return float2(metal::dot(world_point, right), metal::dot(world_point, down)); };
    const float3 direction = safe_normalize(rays.read(at).xyz);
    const float along = metal::dot(direction, forward);
    const float4 surface = world.read(at);
    const float far = surface.w > 0.0F ? metal::min(weather.view.y, metal::fast::distance(weather.camera, surface.xyz)) : weather.view.y;
    const float pitch = (weather.view.y - weather.view.x) / float(weather.layers);
    const float camera_depth = metal::dot(weather.camera, forward);
    const int first = int(metal::floor((camera_depth + weather.view.x) / pitch)) + 1;
    const float2 wind = projected(weather.wind);
    const float rate = metal::fast::length(wind) / pitch;
    const float now = weather.scatter.elements.time;
    const float tint = weather.tint.a;
    const auto layers = [&](const auto& self, const float transmission, const uint layer) __attribute__((always_inline)) -> float {
        const int plane = first + int(layer);
        const float depth = float(plane) * pitch - camera_depth;
        const float distance = depth / along;
        const auto active = [&] {
            const uint key = branch(seeded(weather.scatter.elements.seed), as_type<uint>(plane));
            const float phase = 2.0F * (now * rate + unit_draws(int4(plane, 0, 0, 0), key).x);
            const float excursion = weather.sway + weather.gusts * pitch / math_tau;
            const float2 travel = wind * now + float2(excursion * metal::fast::sinpi(phase), 0.0F) - projected(weather.camera);
            const float2 velocity = wind + float2(excursion * math_tau * rate * metal::fast::cospi(phase), 0.0F);
            const float scale = 1.0F / (depth * angle * side);
            const float2 point = projected(direction) * (distance * scale);
            shader_weather local = weather;
            local.scatter.elements.spacing *= scale;
            local.scatter.elements.size.value *= scale;
            local.scatter.elements.travel = packed_float2(travel * scale);
            local.scatter.elements.seed.stream = key;
            const auto read = scatter_reader(local.scatter, {float4(0.0F, 0.0F, extent), float2(at) + 0.5F, 1.0F, metal_display_encoding_linear_srgb, {}}, [&](const float2 position) {
                return source.read(uint2(metal::clamp(position, 0.0F, extent - 1.0F)));
            });
            const float opacity = precipitation(local, point, velocity * (0.5F * weather.shutter * scale), 0.65F / side, read);
            const float edge = metal::saturate((distance - weather.view.x) / pitch) * metal::saturate((far - distance) / pitch);
            return transmission * (1.0F - opacity * tint * edge);
        };
        const float next = distance > weather.view.x && distance < far ? active() : transmission;
        return layer + 1U < weather.layers && distance < far ? self(self, next, layer + 1U) : next;
    };
    const auto transmission = [&] {
        const float particles = weather.scatter.elements.density.value > 0.0F && tint > 0.0F ? layers(layers, 1.0F, 0U) : 1.0F;
        return particles * metal::fast::exp(-weather.haze * far);
    };
    const float held = along > 0.0F && far > 0.0F ? transmission() : 1.0F;
    output.write(source.read(at) * held + float4(weather.tint.rgb, 1.0F) * (1.0F - held), at);
}

[[kernel]] void snow_cover(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> exposure [[texture(4)]],
    constant shader_snow_cover& snow [[buffer(0)]],
    const uint2 at [[thread_position_in_grid]]) {
    const float4 point = positions.read(at);
    const float sky = metal::saturate(exposure.read(at).r);
    const auto settled = [&] {
        const float up = safe_normalize(normals.read(at).xyz).y;
        const float coarse = gradient_noise(point.xyz * snow.grain, snow.seed);
        const float erosion = gradient_noise(point.xyz * (3.0F * snow.grain), branch(snow.seed, 1U));
        const float rim = (0.7F * coarse + 0.3F * erosion) * snow.erosion;
        const float elevation = metal::smoothstep(-snow.feather, snow.feather, point.y - snow.height + rim * snow.feather);
        const float slope = metal::smoothstep(snow.slope.x, snow.slope.y, up + rim);
        return elevation * slope * metal::saturate(up / snow.slope.x);
    };
    const float opacity = point.w > 0.0F && sky > 0.0F ? sky * snow.tint.a * snow.amount * settled() : 0.0F;
    const float4 base = source.read(at);
    const float dim = metal::mix(1.0F - snow.shade, 1.0F, sky);
    output.write(float4(metal::mix(base.rgb, snow.tint.rgb * (base.a * dim), opacity), base.a), at);
}
