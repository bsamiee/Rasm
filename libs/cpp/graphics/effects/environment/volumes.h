#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"
#include "../../shading/transport.h"
#include "../../shading/visibility.h"
#ifdef __METAL_VERSION__
#include "../../shading/medium.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { volume_most_lights = 64, volume_most_shadow_samples = 256, volume_most_screen_samples = 16384 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Volume_density {
    metal_table_texture_3d grid MEANING("Density relative to the medium across the box. No texture fills it evenly");
    packed_float3 lower MEANING("Lowest corner in meters");
    packed_float3 upper MEANING("Highest corner in meters");
    packed_float3 up MEANING("Unit direction away from the ground");
    float base PARAMETER("m", -INFINITY, INFINITY, "Height below which density stays full");
    float falloff PARAMETER("1/m", 0.0F, INFINITY, "Thinning with height. The inverse is the rise that divides density by e") USUAL(0.0F, 0.5F);
    float feather PARAMETER("m", 0.0F, INFINITY, "Distance over which the faces of the box fade");
    metal_noise_source_parameters noise MEANING("Texture of the density over meters");
    metal_seed_parameters seed;
    float variation PARAMETER("1", 0.0F, INFINITY, "Swing of density around its mean") USUAL(0.0F, 2.0F);
} Volume_density;

typedef struct Volume_layer {
    Volume_density density;
    metal_march_parameters march;
    metal_distant_light sun;
    metal_dome_light dome;
    metal_depth_view view;
    float reach PARAMETER("m", 0.0F, 1.0e9F, "Farthest distance a ray marches, and the far face of the froxels");
    uint32_t shadow_samples PARAMETER("1", 1, volume_most_shadow_samples, "Steps toward each light") USUAL(3, 32);
    uint32_t lights PARAMETER("1", 0, volume_most_lights, "Lamps bound");
    uint32_t frame MEANING("Index that moves every sample, so frames average");
    float shadow_growth PARAMETER("1", 0.125F, 8.0F, "Exponent of distance over the steps toward a light") USUAL(1.0F, 3.0F);
    metal_contact_parameters screen MEANING("How surfaces in the picture cut shafts into the light. Equal bias and thickness cut none");
    float screen_reach PARAMETER("m", 0.0F, 1.0e6F, "Distance over which such a surface throws its shaft");
    metal_depth_view sunward MEANING("Camera at the sun, for the depth of the scene drawn from there. It cuts shafts by what the picture does not show");
} Volume_layer;

static_assert(5 * metal_march_most_samples * metal_octaves_limit_count <= metal_march_most_noise && 4 * volume_most_shadow_samples * metal_octaves_limit_count <= metal_march_most_noise);
static_assert(sizeof(Volume_density) == 200U && alignof(Volume_density) == 8U);
static_assert(__builtin_offsetof(Volume_density, noise) == 56U && __builtin_offsetof(Volume_density, variation) == 196U);
static_assert(sizeof(Volume_layer) == 672U && alignof(Volume_layer) == 8U);
static_assert(__builtin_offsetof(Volume_layer, march) == 200U && __builtin_offsetof(Volume_layer, view) == 264U && __builtin_offsetof(Volume_layer, reach) == 440U);
static_assert(__builtin_offsetof(Volume_layer, screen) == 460U && __builtin_offsetof(Volume_layer, sunward) == 496U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
struct Volume {
    Volume_density density;
    shading::Medium medium;

    auto across(const float3 point) const -> float3 { return (point - float3(density.lower)) / (float3(density.upper) - float3(density.lower)); }

    auto path(const float3 point, const float3 toward, const float farthest) const -> shading::Ray_path {
        const auto [first, last] = shading::box_interval(point, toward, float3(density.lower), float3(density.upper));
        return {{first, metal::min(last, farthest)}};
    }

    auto shape(const float3 point) const -> float {
        const float3 within = metal::min(point - float3(density.lower), float3(density.upper) - point);
        const float edge = metal::min3(within.x, within.y, within.z);
        const float height = metal::max(metal::dot(point, float3(density.up)) - density.base, 0.0F);
        const float faded = density.feather > 0.0F ? metal::smoothstep(0.0F, density.feather, edge) : metal::step(0.0F, edge);
        return faded * metal::exp(-density.falloff * height);
    }

    auto operator()(const float3 point, const float width) const -> shading::Medium {
        const auto stored = [&] {
            constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
            return metal::max(density.grid.sample(linear, across(point), metal::level(0.0F)).r, 0.0F);
        };
        const auto textured = [&] { return shading::swung(noise_sample(density.noise, float4(point, 0.0F), seeded(density.seed), width).value, density.variation); };
        const float shaped = shape(point);
        const float filled = shaped > 0.0F && !metal::is_null_texture(density.grid) ? shaped * stored() : shaped;
        return medium * (filled > 0.0F && density.variation != 0.0F ? filled * textured() : filled);
    }
};

struct Volume_budget {
    uint lights;
    uint shadow_samples;
    uint screen_samples;

    static auto within(constant Volume_layer& layer, const uint samples, const bool stored) -> Volume_budget {
        const uint octaves = layer.density.variation != 0.0F ? Steps<metal_octaves_limit_count>(metal::ceil(layer.density.noise.octaves.detail) + 1.0F).count : 1U;
        const uint densities = metal_march_most_noise / (metal::max(Steps<metal_march_most_samples>(samples).count, 1U) * metal::max(octaves, 1U)) - 1U;
        const uint fixed = stored ? 0U : 4U;
        const uint lights = metal::min3(layer.lights, uint(volume_most_lights), (densities - fixed) / 2U);
        const uint screen = volume_most_screen_samples / (metal::max(Steps<metal_march_most_samples>(samples).count, 1U) * (lights + 1U));
        return {lights, metal::clamp(densities / metal::max(2U * lights + fixed, 1U), 1U, metal::max(layer.shadow_samples, 1U)), metal::min(layer.screen.steps, screen)};
    }
};

struct Scene_shade {
    metal_depth_view view;
    metal_depth_view sunward;
    metal_contact_parameters contact;
    float reach;
    metal::texture2d<float, metal::access::read> surfaces;
    metal::texture2d<float, metal::access::read> sunlit;
    uint2 pixel;
    float draw;

    auto passed(const float3 point, const float3 toward, const float distance) const -> float {
        const auto read = [&](const uint2 at) { return shading::Blocker{view.depth(surfaces.read(at).r), 1.0F}; };
        const auto open = [&] { return 1.0F - shading::contact_occlusion(view, texture_extent(surfaces), pixel, contact, draw, point, toward * metal::min(distance, reach), read); };
        return metal::is_null_texture(surfaces) || contact.thickness <= contact.bias || contact.steps == 0U ? 1.0F : open();
    }

    auto sunned(const float3 point) const -> float {
        const auto compared = [&] {
            const Projected at = camera_pixel(sunward, float4(point, 1.0F));
            const float2 foot = at.point - 0.5F;
            const float2 phase = metal::fract(foot);
            const auto lit = [&](const uint corner) {
                const uint2 offset(corner & 1U, corner >> 1U);
                const int2 texel = int2(metal::floor(foot)) + int2(offset);
                const float2 share = metal::mix(1.0F - phase, phase, float2(offset));
                const bool inside = metal::all(texel >= 0 && texel < int2(texture_extent(sunlit)));
                return share.x * share.y * float(!inside || at.depth <= sunward.depth(sunlit.read(uint2(texel)).r) + contact.bias);
            };
            const auto summed = [&](const auto... corner) { return (... + lit(corner)); };
            return present(at.point) ? summed(0U, 1U, 2U, 3U) : 1.0F;
        };
        return metal::is_null_texture(sunlit) ? 1.0F : compared();
    }
};

struct Froxels {
    metal::texture3d<float> radiance;
    metal::texture3d<float> transmission;
    float reach;
    float growth;

    auto operator()(const float2 screen, const float distance) const -> shading::Transported {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float slices(radiance.get_depth());
        const float filled = slices * shading::step_edge(metal::saturate(distance / reach), 1.0F / growth);
        const float3 at(screen, (filled - 0.5F) / slices);
        const float4 lit = radiance.sample(linear, at, metal::level(0.0F));
        const float4 passed = transmission.sample(linear, at, metal::level(0.0F));
        const float entered = metal::saturate(filled);
        return {entered * lit.rgb, metal::mix(float3(1.0F), passed.rgb, entered), entered * float2(lit.a, passed.a)};
    }
};
#endif
