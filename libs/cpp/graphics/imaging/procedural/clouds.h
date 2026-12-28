#pragma once

#include "graphics/shading/fields/noise.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/varying.h"

#ifdef __METAL_VERSION__
#include "graphics/imaging/color/program.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Cloud_picture {
    metal_table_texture colors MEANING("Light and density from the thinnest place to the thickest, straight");
    metal_table_texture glow MEANING("Light by density in place of the color, none to keep the color");
    metal_varying_parameters cover MEANING("Share of the density over the picture");
    metal_noise_source_parameters noise;
    metal_noise_source_parameters bend MEANING("Noise that moves the places the first is read at");
    metal_packed_float3x2 frame MEANING("Pixels to places of the cloud, up along the second axis");
    metal_packed_float3x2 within MEANING("Places of the cloud to shares of the picture");
    metal_seed_parameters seed;
    float bend_reach MEANING("Farthest a place moves, 0 for none");
    float vortex_radius MEANING("Radius of a vortex the cloud winds into, 0 for none");
    float vortex_twist MEANING("Turns between its rim and its middle");
    float vortex_tunnel MEANING("Depth of its funnel over its radius");
    float vortex_turns MEANING("Turns it has made");
    uint32_t vortex_arms;
    packed_float2 envelope MEANING("One over the half width and half height at which the cloud ends, 0 for none");
    float contrast MEANING("Swing of the noise around its mean");
    packed_float3 extinction MEANING("Optical depth of full density for red, green and blue, below 0 to take density as opacity");
    float absorbed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light behind it the cloud takes, 0 for one that only shines");
    packed_float2 toward_light;
    float shadow MEANING("Stops a full rise of density toward the light takes");
    float bank MEANING("Height at which the cloud has thinned to nothing, 0 to leave it whole");
    float threshold_offset PARAMETER(parameter_unit_one, -0.5F, 0.5F, "Shift of the density at the midpoint of the color ramp from half density");
} Cloud_picture;

static_assert(sizeof(Cloud_picture) == 424U && alignof(Cloud_picture) == 8U);
static_assert(__builtin_offsetof(Cloud_picture, noise) == 32U && __builtin_offsetof(Cloud_picture, frame) == 288U && __builtin_offsetof(Cloud_picture, bend_reach) == 348U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Table>
[[gnu::always_inline]] inline auto cloud_picture_from(const float4 color, const float2 pixel, const Cloud_picture cloud, const Table colors, const Table glow) -> float4 {
    const uint field = seeded(cloud.seed);
    const metal::float3x2 frame = transform(cloud.frame);
    const float2 local = frame * float3(pixel, 1.0F);
    const float covered = varied(cloud.cover, transform(cloud.within) * float3(local, 1.0F));
    const float thinned = covered * (cloud.bank > 0.0F ? 1.0F - metal::smoothstep(0.0F, cloud.bank, local.y) : 1.0F);
    const auto painted = [&]() __attribute__((always_inline)) {
        const auto wound = [&](const float2 place) {
            const auto vortex = [&] {
                const float radius = metal::length(place);
                const float angle = radius > 0.0F ? period_product(metal::precise::atan2(place.y, place.x), float(cloud.vortex_arms) / math_tau) : 0.0F;
                const float turn = 2.0F * (angle + period_product(cloud.vortex_twist, 1.0F - radius / cloud.vortex_radius) + cloud.vortex_turns);
                return float4(metal::min(radius, cloud.vortex_radius) * float3(metal::cospi(turn), metal::sinpi(turn), cloud.vortex_tunnel), 0.0F);
            };
            return cloud.vortex_radius > 0.0F ? vortex() : float4(place, 0.0F, 0.0F);
        };
        const metal::float3x4 still(wound(local), wound(local + frame[0]), wound(local + frame[1]));
        const auto spanned = [](const metal::float3x4 places) { return noise_footprint(metal::float2x4(places[1] - places[0], places[2] - places[0])); };
        const auto bent = [&] {
            const float span = spanned(still);
            const uint2 streams(branch(field, 1U), branch(field, 2U));
            const auto moved = [&](const float4 place) {
                const float2 offset = 2.0F * noise_pair(cloud.bend, place, streams, span) - 1.0F;
                return place + float4(cloud.bend_reach * offset, 0.0F, 0.0F);
            };
            return metal::float3x4(moved(still[0]), moved(still[1]), moved(still[2]));
        };
        const metal::float3x4 places = cloud.bend_reach != 0.0F ? bent() : still;
        const float span = spanned(places);
        const auto density_at = [&](const float2 offset) { return noise_sample(cloud.noise, places[0] + float4(offset, 0.0F, 0.0F), branch(field, 0U), span).value; };
        const float density = density_at(float2(0.0F));
        const float inside = metal::saturate(1.0F - metal::length(local * float2(cloud.envelope)));
        const float threshold = 0.5F + cloud.threshold_offset;
        const float4 ink = ramp_sample(colors, 0U, colors.get_width(), 0.0F, metal::fma(density - threshold, cloud.contrast, 0.5F) - (1.0F - inside * inside));
        const auto lit = [&] {
            const float3 light = table_missing(glow) ? ink.rgb : ramp_sample(glow, 0U, glow.get_width(), 0.0F, ink.a).rgb;
            const float2 toward(cloud.toward_light);
            const float shaded = cloud.shadow != 0.0F && metal::any(toward != 0.0F) ? metal::exp2(cloud.shadow * (density - density_at(toward))) : 1.0F;
            const float3 depth(cloud.extinction);
            const float3 opacity = metal::select(-expm1(-metal::max(depth, 0.0F) * (thinned * ink.a)), float3(thinned * ink.a), depth < 0.0F);
            const float3 passed = 1.0F - cloud.absorbed * opacity;
            return float4(color.rgb * passed + light * shaded * opacity, 1.0F - (1.0F - color.a) * metal::dot(passed, float3(1.0F / 3.0F)));
        };
        return ink.a > 0.0F ? lit() : color;
    };
    return thinned > 0.0F ? painted() : color;
}

[[gnu::always_inline]] inline auto cloud_picture_applied(const float4 color, const float2 pixel, const Cloud_picture cloud) -> float4 {
    return cloud_picture_from(color, pixel, cloud, cloud.colors, cloud.glow);
}
#endif
