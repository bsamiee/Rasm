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
    const metal_scatter_parameters scatter = weather.scatter.elements;
    const float length = metal::fast::length(motion);
    const float2 dir = length > 1e-6F ? motion / length : float2(0.0F, 1.0F);
    const float jitter = 1.0F - scatter.evenness;
    const float2 slopes = float2(scatter.growth, scatter.rise);
    const float2 limits = metal::max(float2(scatter.size.value, scatter.gain.value), 0.0F) * metal::max(float2(scatter.size.least, scatter.gain.least), 1.0F);
    const auto opacity = [&](const float held, const Scattered drop, const float2 offset, const Scatter_lattice lattice) __attribute__((always_inline)) {
        const float streak_len = metal::min(length, lattice.cell);
        const float width = metal::max(pixel, drop.size);
        const float resolved = metal::saturate(drop.size / width);
        const float along = metal::dot(offset, dir);
        const float clamped = metal::clamp(along, -streak_len, streak_len);
        const float2 delta = offset - dir * clamped;
        const float distance = metal::fast::length(delta);
        const float head = streak_len > 1e-5F ? metal::saturate(0.5F + 0.5F * clamped / streak_len) : 1.0F;
        const float tapered_width = streak_len > width ? width * metal::mix(0.42F, 1.0F, head) : width;
        const float radial = distance / metal::max(tapered_width, FLT_MIN);
        const float profile = (1.0F - metal::smoothstep(0.35F, 1.0F, radial)) * metal::fast::exp(-1.2F * radial * radial);
        const float streak_fade = streak_len > width ? metal::mix(0.18F, 0.92F, metal::fast::powr(head, 1.25F)) : 1.0F;
        const float coverage = profile * streak_fade * resolved * metal::mix(resolved, 0.82F, metal::saturate(length / width));
        return held + (1.0F - held) * metal::saturate(drop.gain * drop.share * coverage);
    };
    const auto leveled = [&](const auto& self, const float held, const int level) __attribute__((always_inline)) -> float {
        const Scatter_lattice lattice = scatter_lattice(scatter, level);
        const float2 most = limits * metal::fast::exp2(slopes * lattice.depth + metal::max(slopes, 0.0F));
        const float max_width = metal::max(most.x, pixel);
        const float streak_len = metal::min(length, lattice.cell);
        const float bound = 2.0F * lattice.cell;
        const float half_cell = 0.5F * jitter * lattice.cell;
        const float2 extent_reach = metal::min(metal::abs(dir) * streak_len + max_width, float2(bound));
        const float2 point = (at - lattice.origin) / lattice.cell - 0.5F;
        const float2 margin = extent_reach / lattice.cell + 0.5F * jitter;
        const int2 first = int2(metal::ceil(point - margin));
        const int2 last = int2(metal::floor(point + margin));
        const float box_pad = half_cell * (metal::abs(dir.x) + metal::abs(dir.y));
        const float perp_limit = max_width + box_pad;
        const float along_limit = streak_len + max_width + box_pad;
        const bool cull_oriented = streak_len > max_width;
        const auto swept = [&](const auto& again, const float sum, const int2 cell) __attribute__((always_inline)) -> float {
            const float2 center_delta = lattice.origin + lattice.cell * (float2(cell) + 0.5F) - at;
            const float perp = metal::abs(center_delta.x * dir.y - center_delta.y * dir.x);
            const float along = metal::abs(metal::dot(center_delta, dir));
            const bool inside = !cull_oriented || (perp <= perp_limit && along <= along_limit);
            const auto tested = [&]() __attribute__((always_inline)) {
                const Scattered element = scatter_element(scatter, lattice, cell, 0.0F, read);
                return element.share > 0.0F ? opacity(sum, element, at - element.site, lattice) : sum;
            };
            const float next = inside ? tested() : sum;
            if (metal::all(cell == last)) {
                return next;
            }
            [[clang::musttail]] return again(again, next, metal::select(cell + int2(1, 0), int2(first.x, cell.y + 1), bool2(cell.x == last.x)));
        };
        const float painted = metal::all(first <= last) ? swept(swept, held, first) : held;
        if (level + 1 == int(scatter.levels)) {
            return painted;
        }
        [[clang::musttail]] return self(self, painted, level + 1);
    };
    const int start = scatter.flying != 0U && metal::fract(scatter.zoom) > 0.0F ? -1 : 0;
    return scatter.levels == 0U || scatter.spacing <= 0.0F || scatter.density.value <= 0.0F ? 0.0F : leveled(leveled, 0.0F, start);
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
    const float3 normal = safe_normalize(normals.read(at).xyz);
    const float coarse = point.w > 0.0F ? gradient_noise(point.xyz * snow.grain, snow.seed) : 0.0F;
    const float erosion = point.w > 0.0F ? gradient_noise(point.xyz * (3.0F * snow.grain), branch(snow.seed, 1U)) : 0.0F;
    const auto settled = [&] {
        const float up = normal.y;
        const float rim = (0.7F * coarse + 0.3F * erosion) * snow.erosion;
        const float elevation = metal::smoothstep(-snow.feather, snow.feather, point.y - snow.height + rim * snow.feather);
        const float slope = metal::smoothstep(snow.slope.x, snow.slope.y, up + rim);
        return elevation * slope * metal::saturate(up / snow.slope.x);
    };
    const float settle = point.w > 0.0F && sky > 0.0F ? settled() : 0.0F;
    const float opacity = sky * snow.tint.a * snow.amount * settle;
    const float4 base = source.read(at);
    const float3 sun_dir = safe_normalize(float3(0.45F, 0.78F, 0.42F));
    const float3 perturbed = safe_normalize(normal + float3(0.18F * coarse, 0.0F, 0.18F * erosion));
    const float diffuse = metal::saturate(metal::dot(perturbed, sun_dir));
    const float shadow_mix = metal::saturate(sky * (0.35F + 0.65F * diffuse));
    const float3 cool_shadow = float3(0.74F, 0.83F, 0.96F) * (1.0F - 0.55F * snow.shade);
    const float3 warm_sun = float3(1.04F, 1.01F, 0.96F);
    const float3 lighting = metal::mix(cool_shadow, warm_sun, shadow_mix);
    const float sparkle_noise = unit_draws(int4(int3(metal::floor(point.xyz * (snow.grain * 24.0F))), 0), branch(snow.seed, 2U)).x;
    const float sparkle = metal::smoothstep(0.985F, 1.0F, sparkle_noise) * diffuse * sky * 0.55F;
    const float lip_ao = 1.0F - 0.18F * metal::smoothstep(0.0F, 0.45F, settle) * (1.0F - metal::smoothstep(0.45F, 0.92F, settle));
    const float3 snow_rgb = (snow.tint.rgb * lighting + float3(sparkle)) * (base.a * lip_ao);
    output.write(float4(metal::mix(base.rgb * lip_ao, snow_rgb, opacity), base.a), at);
}
