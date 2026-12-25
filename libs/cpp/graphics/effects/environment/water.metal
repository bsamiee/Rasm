#include "graphics/effects/environment/sky.h"
#include "graphics/effects/environment/water.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/lights.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surface_layers.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <bool Sky>
[[kernel]] void shade_ocean(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> wave [[texture(1)]],
    metal::texture2d<float, metal::access::sample> sky [[texture(2)]],
    metal::texture2d_array<float, metal::access::sample> foam_map [[texture(3)]],
    metal::texture2d<float> depth [[texture(4)]],
    const metal::texture2d_array<float, metal::access::read> spectrum [[texture(5)]],
    constant shader_ocean_surface& sea [[buffer(0)]],
    constant shader_sky_air& air [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const float3 sun = Sky ? air.sun : safe_normalize(sea.sun);
    const float horizon = Sky ? horizon_angle(air.medium.planet_radius + air.altitude, air.medium.planet_radius) : 0.0F;
    const float2 size = float2(output.get_width(), output.get_height());
    const float2 uv = (float2(pixel) + 0.5F) / size;
    const float aspect = size.x / size.y;
    const auto direction = [&](const float2 offset) { return view_ray(uv + offset / size, aspect, float4(sea.camera.direction, sea.camera.spread)); };
    const float3 ray = direction(float2(0.0F));
    const auto studio = [](const float3 heading, const float rough) { return shading::studio_radiance(metal_studio_photographic, heading.xzy, rough * rough); };
    const auto environment = [&](const float3 heading) { return Sky ? sky.sample(smooth, sky_coordinate(heading, sun, horizon)).rgb : studio(heading, sea.roughness); };
    const auto water = [&] {
        const auto intersection = [&](const float3 bearing) { return sea.observer.xy + bearing.xz * (sea.observer.z / metal::max(-bearing.y, 0.0001F)); };
        const float2 point = intersection(ray);
        const float3 ahead = direction(float2(1.0F, 0.0F));
        const float3 down = direction(float2(0.0F, 1.0F));
        const float footprint = metal::max(metal::fast::length(intersection(ahead) - point), metal::fast::length(intersection(down) - point));
        const float3 close = 1.0F - metal::smoothstep(0.65F, 3.6F, footprint * float(wave.get_width()) / sea.sizes);
        const auto chop = [&](const uint band, const float2 held) { return held - close[band] * wave.sample(tiled, point / sea.sizes[band], band).yz; };
        const float2 origin = fold(Steps<ocean_bands>(), point, chop);
        const float4 displaced = fold(Steps<ocean_bands>(), float4(0.0F), [&](const uint band, const float4 held) {
            const Ocean_relief relief = Ocean_relief::of(band, [&](const uint map) { return wave.sample(tiled, origin / sea.sizes[band], map); });
            return held + float4(close[band] * float3(relief.slope, relief.compression), (1.0F - close[band]) * spectrum.read(uint2(0U), band).w);
        });
        const float3 normal = safe_normalize(float3(-displaced.x, 1.0F, -displaced.y));
        const float3 reflection = metal::reflect(ray, normal);
        const float fresnel = dielectric_fresnel(metal::saturate(-metal::dot(ray, normal)), sea.refractive_index);
        const float roughness = metal::saturate(metal::sqrt(metal::sqrt(metal::pow(sea.roughness, 4.0F) + displaced.w)));
        const float3 tangent = safe_normalize(metal::cross(normal, float3(0.0F, 0.0F, 1.0F)));
        const auto wet = [&] {
            auto surface = dielectric_surface(float3(0.0F), roughness);
            surface.ior = sea.refractive_index;
            return surface;
        };
        const auto surface = shading::viewed(shading::Base{wet(), shading::basis(normal, tangent)}, {-ray});
        const float3 reflected = Sky ? surface.gathered([&](const float3 heading, const float) { return environment(heading); }, sample_sequence(uint2(0U), 0U, 0U, 16U)) : fresnel * studio(reflection, roughness);
        const auto sun_at_surface = [&] {
            const float3 air_origin(0.0F, air.medium.planet_radius, 0.0F);
            return air.irradiance * solar_transport(air_origin, sun, air.medium, depth, air.solar_radius);
        };
        const float3 irradiance = Sky ? sun_at_surface() : float3(sea.sunlight);
        const float3 sunlight = irradiance * surface(float4(sun, Sky ? metal::fast::sin(air.solar_radius) : 0.0F));
        const float cap = metal::smoothstep(sea.breaking.x, sea.breaking.y, -displaced.z);
        const auto crest = [&](const uint band) { return foam_map.sample(tiled, origin / sea.sizes[band], band).r * close[band]; };
        const float foam = sea.foam_coverage * (metal::is_null_texture(foam_map) ? cap : metal::max(cap, metal::max3(crest(0U), crest(1U), crest(2U))));
        const auto attenuated = [&] {
            const float3 transmitted = metal::refract(ray, normal, 1.0F / sea.refractive_index);
            const float distance = sea.depth / metal::max(-transmitted.y, 0.0001F);
            return sea.water * metal::fast::exp(-sea.absorption * distance);
        };
        const float3 body = metal::any(sea.absorption > 0.0F) ? attenuated() : sea.water;
        const float3 liquid = (1.0F - fresnel) * body * (0.5F + 0.5F * normal.y) + reflected + sunlight;
        const float fade = metal::smoothstep(0.0F, metal::max(sea.horizon, sea.camera.spread / size.y), -ray.y);
        const float3 color = metal::mix(liquid, sea.foam * (0.5F + 0.5F * metal::saturate(metal::dot(normal, sun))), foam);
        return fade >= 1.0F ? color : metal::mix(environment(ray), color, fade);
    };
    const float3 color = ray.y >= 0.0F ? environment(ray) : water();
    output.write(float4(display_encoded(color, sea.encoding), 1.0F), pixel);
}

INSTANTIATE_KERNEL("render_ocean", shade_ocean, false);
INSTANTIATE_KERNEL("render_ocean_with_sky", shade_ocean, true);
