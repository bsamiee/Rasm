#include <metal_stdlib>

#include "atmosphere.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/stars.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/varying.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void fog_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> colors [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant Fog_layer& fog [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 pixel = shading::sample_position(position);
    const float density = varied(fog.density, pixel / float2(texture_extent(output)));
    const auto fogged = [&] {
        const Ray sight = world_ray(fog.view.camera, pixel - float2(fog.view.jitter));
        const float3 rise = fog.falloff * float3(fog.up);
        const shading::Ray_interval crossed{fog.start, metal::min(shading::surface_distance(fog.view, sight, depth, position), fog.cutoff)};
        const float even = shading::exponential_depth(fog.extinction * density, metal::dot(rise, sight.origin), metal::dot(rise, sight.direction), crossed);
        const auto textured = [&] {
            const auto frame = transform(fog.frame);
            const float4 point(frame * float3(pixel, 1.0F), 0.0F, even);
            return even * shading::swung(noise_sample<float>(fog.noise, point, seeded(fog.seed), noise_footprint(frame)), fog.variation);
        };
        const float coverage = -expm1(-(fog.variation != 0.0F && even > 0.0F && metal::isfinite(even) ? textured() : even));
        const auto glowing = [&] {
            const float cosine = metal::clamp(metal::dot(sight.direction, float3(fog.sun)), -1.0F, 1.0F);
            return metal::fma(fog.glow, shading::draine(cosine, {fog.forward, 0.0F}) / shading::isotropic_phase, 1.0F);
        };
        const float4 color = ramp_sample(colors, 0U, colors.get_width(), 0.0F, coverage);
        return premultiply(float4(color.rgb * (fog.glow > 0.0F ? glowing() : 1.0F), color.a), coverage);
    };
    output.write(density > 0.0F && fog.extinction > 0.0F ? fogged() : float4(0.0F), position);
}

[[kernel]] void starfield_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal_table_texture colors [[texture(1)]], constant Starfield_layer& sky [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    const metal::float3x2 frame = transform(sky.frame);
    const float footprint = noise_footprint(frame);
    const float pixel = footprint > 0.0F && metal::isfinite(footprint) ? footprint : 1.0F / float(metal::min(extent.x, extent.y));
    const auto palette = [&](const uint index) { return premultiply(colors.read(uint2(index, 0U))).rgb; };
    const Scatter_frame read{transform(sky.within)};
    const float3 light = starfield_radiance(sky, frame * float3(shading::sample_position(position), 1.0F), pixel, colors.get_width(), read, read, palette);
    output.write(float4(light, sky.dimming), position);
}
