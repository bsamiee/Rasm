#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "coverage.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/parameter.h"
#include "illumination.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_liquid_mass_units = 1U << 9U, shader_most_glass_drops = 32, shader_widest_glass_exit = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [BODY]

typedef struct shader_glass {
    shader_illumination room;
    metal_lens_glass lens;
    packed_float3 transmittance MEANING("Color of light that crossed the thickness once");
    float scattering PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of light a point of cloudy glass scatters");
    float thickness MEANING("Points of glass over which light takes that color");
    float lift MEANING("Points of air between the glass and the content under it");
    float frost MEANING("Radius in points over which a rough back spreads the content");
    float rim MEANING("Width in points of the line inside the edge");
    float recess PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity of the dark side of that line");
    float shadow MEANING("Points over which the shadow around the glass fades, 0 for none");
    float opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the glass over the content");
} shader_glass;

typedef enum __attribute__((enum_extensibility(closed))) shader_glass_ink : uint32_t { shader_glass_ink_tint, shader_glass_ink_rim, shader_glass_ink_recess, shader_glass_ink_shadow } shader_glass_ink;

// --- [PANELS]

typedef struct shader_glass_panel {
    shader_glass glass;
    packed_float4 radii;
    packed_float2 center MEANING("Share of the bounds the middle of the panel sits at");
    packed_float2 bezel MEANING("Points over which the edge rises to the thickness at least, and share of the corner radius it follows");
    float dome MEANING("Points the middle rises above the bezel");
    float feather MEANING("Points over which the silhouette fades, a pixel at least");
    packed_float2 band MEANING("Angle and width of a streak of light, a width of 0 for none");
    uint32_t continuous;
} shader_glass_panel;

typedef struct shader_glass_relief {
    shader_coverage field;
    shader_glass glass;
    float smoothness;
    uint32_t from_alpha;
} shader_glass_relief;

typedef struct shader_fluted_glass {
    shader_glass glass;
    packed_float2 across;
    packed_float2 contrast;
    float crown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flat tops between shoulders at 0, one even lens from seam to seam at 1");
    float pitch;
    float phase;
    float legibility;
    float cross_blur;
    float valley;
    float shoulder PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a rib its rounded sides take, 1 for a rib that is round throughout");
} shader_fluted_glass;

static_assert(sizeof(shader_glass) == 176U && alignof(shader_glass) == 4U);
static_assert(sizeof(shader_glass_panel) == 228U && alignof(shader_glass_panel) == 4U);
static_assert(sizeof(shader_glass_relief) == 240U && alignof(shader_glass_relief) == 16U);
static_assert(sizeof(shader_fluted_glass) == 220U && alignof(shader_fluted_glass) == 4U);

// --- [LIQUIDS]

typedef struct shader_organic_glass {
    shader_glass glass;
    packed_float2 center;
    float footprint;
    float corner;
    float smoothness;
    float droplet;
} shader_organic_glass;

typedef struct shader_liquid_drops {
    shader_varying density;
    shader_glass glass;
    packed_float2 phase;
    uint32_t count PARAMETER(parameter_unit_one, 1.0F, shader_most_glass_drops, "Drops around the orbit");
    uint32_t seed;
    float radius;
    float orbit;
    float smoothness;
} shader_liquid_drops;

typedef struct shader_glass_drops {
    shader_scatter drops;
    shader_glass glass;
    float softness;
} shader_glass_drops;

typedef struct shader_jelly {
    shader_glass glass;
    packed_float2 phase;
    float frequency;
    float swell;
    float squash;
    float edge;
    float footprint;
} shader_jelly;

typedef struct shader_liquid_surface {
    shader_glass glass;
    float cell MEANING("Pixels a cell of the density grid covers");
    float rest_density MEANING("Mass of a cell full of liquid");
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that mass at which a surface forms");
} shader_liquid_surface;

typedef struct shader_caustics {
    simd_float4 across;
    simd_float4 down;
    simd_float4 phase;
    simd_float4 distance;
    float focusing;
    float turbulence;
    float dispersion;
    uint32_t seed;
} shader_caustics;

static_assert(sizeof(shader_organic_glass) == 200U && alignof(shader_organic_glass) == 4U);
static_assert(sizeof(shader_liquid_drops) == 272U && alignof(shader_liquid_drops) == 16U);
static_assert(sizeof(shader_glass_drops) == 688U && alignof(shader_glass_drops) == 16U);
static_assert(sizeof(shader_jelly) == 204U && alignof(shader_jelly) == 4U);
static_assert(sizeof(shader_liquid_surface) == 188U && alignof(shader_liquid_surface) == 4U);
static_assert(sizeof(shader_caustics) == 80U && alignof(shader_caustics) == 16U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
#include "graphics/shading/color/blending.h"
#include "graphics/shading/numerics/special_functions.h"

struct Lit_matter {
    float4 matter;
    float3 light;
};

static inline auto lean(const Lens_surface surface) -> float2 { return surface.normal.xy / surface.normal.z; }

struct Glass_form {
    float distance;
    float2 slope;
    Lens_surface surface;
    float slope_variance;
    float coverage;

    auto joined(const Lens_surface other) const -> Glass_form {
        return {distance, slope, {safe_normalize(float3(lean(surface) + lean(other), 1.0F)), metal::max(surface.height + other.height, 0.0F)}, slope_variance, coverage};
    }
};

struct Glass_ray {
    float3 run;
    float2 leaving;

    static auto through(const float3 normal, const float index) -> Glass_ray {
        const float bend = metal::max(index, 1.0F);
        const float3 run = Lens_surface{normal, 1.0F}.crossing(bend);
        return {run, run.xy * (bend * metal::rsqrt(metal::length_squared(run)))};
    }

    auto facing() const -> float3 { return float3(-leaving, metal::sqrt(metal::max(1.0F - metal::length_squared(leaving), 0.0F))); }

    auto offset(const float height, const float lift) const -> float2 {
        constexpr float grazing = 1.0F / float(shader_widest_glass_exit * shader_widest_glass_exit);
        const float squared = metal::length_squared(leaving);
        return height * run.xy + lift * leaving * metal::rsqrt(metal::max(1.0F - squared, grazing * squared));
    }
};

constexpr constant uint glass_ink_count = uint(shader_glass_ink_shadow) + 1U;

struct Glass {
    shader_glass held;
    Illumination illumination;
    metal::array<float4, glass_ink_count> inks;

    template <typename Content>
    [[gnu::always_inline]] auto operator()(const Glass_form form, const float2 position, const float pixel, const Content content) const -> Lit_matter {
        constexpr float3 back(0.0F, 0.0F, 1.0F);
        const float3 normal = form.surface.normal;
        const float index = held.lens.reference();
        const Glass_ray ray = Glass_ray::through(normal, index);
        const float3 facing = ray.facing();
        const float path = form.surface.height * metal::length(ray.run);
        const float3 tint = float3(held.transmittance);
        const float3 absorbed = metal::powr(metal::max(tint, FLT_MIN), float3(safe_div(path, held.thickness)));
        const float open = 1.0F - illumination.mirrored(normal.z, index);
        const bool backed = held.lift > 0.0F;
        const float cloud = -expm1(-held.scattering * path);
        const auto place = [&](const float at) { return position + Glass_ray::through(normal, at).offset(form.surface.height, held.lift); };
        const float4 behind = lens_light(content, place, held.lens, metal::max(pixel, held.frost));
        const float4 passed = behind * float4(absorbed * (open * (backed ? 1.0F - illumination.mirrored(facing.z, index) : 1.0F)), 1.0F);
        const float4 body = source_over(passed, premultiply(float4(tint * illumination.room(normal, 1.0F), 1.0F), cloud));
        const auto returned = [&] {
            const float bend = 0.5F * (index - 1.0F);
            const float grain = safe_div(held.frost, 2.0F * held.lift * bend);
            const float3 light = illumination.reflected(back, index, form.slope_variance * bend * bend + grain * grain, facing);
            return (1.0F - cloud) * open * open * absorbed * absorbed * light;
        };
        const float line = outline_coverage(form.distance + 0.5F * held.rim, held.rim, pixel);
        const float away = metal::saturate(-metal::dot(form.slope, float2(held.room.bearing)));
        const float4 tinted = source_over(body, inks[shader_glass_ink_tint]);
        const float4 recessed = source_over(tinted, inks[shader_glass_ink_recess] * (held.recess * line * away));
        return {
            source_over(recessed, inks[shader_glass_ink_rim] * (line * illumination.edge(form.slope))),
            illumination.reflected(normal, index, form.slope_variance) + (backed ? returned() : float3(0.0F))
        };
    }
};
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [SURFACES]

static inline auto domed(const float2 local, const float2 half_size, const float height) -> Lens_surface {
    const float2 reach = metal::max(half_size, float2(FLT_MIN));
    const float2 at = local / reach;
    return {safe_normalize(float3(2.0F * height * at / reach, 1.0F)), height * metal::saturate(1.0F - metal::length_squared(at))};
}

static inline auto beveled(const Shape_contour contour, const float bezel, const float thickness, const float pixel, const float feather = 0.0F) -> Glass_form {
    const auto across = [&](const float step) {
        return convex_lens_surface({float2(0.0F), bezel, thickness, true}, {metal::min(contour.distance + step * pixel, -FLT_EPSILON), contour.slope}, pixel);
    };
    const Lens_surface inner = across(-0.5F);
    const Lens_surface outer = across(0.5F);
    const float share = metal::saturate(bezel / pixel);
    const Lens_surface mean{safe_normalize(float3(0.5F * share * (lean(inner) + lean(outer)), 1.0F)), metal::mix(thickness, 0.5F * (inner.height + outer.height), share)};
    return {contour.distance, contour.slope, mean, share * metal::length_squared(lean(outer) - lean(inner)) / 12.0F, shape_coverage(contour.distance, metal::max(feather, pixel))};
}

// --- [RIBS]

[[gnu::always_inline]] static inline auto rib_footprint(const thread shader_fluted_glass& glass, const float phase, const float footprint) -> float3 {
    const float width = metal::max(0.5F * glass.shoulder, metal::sqrt(FLT_MIN));
    const float crown = glass.crown;
    const float shoulders = glass.shoulder > 0.0F ? 1.0F - crown : 0.0F;
    const float3 reflection(-1.0F, 1.0F, 1.0F);
    const float energy = (16.0F / 3.0F) * crown * crown + shoulders * (2.4F * shoulders / width + 16.0F * crown * (1.0F - width));
    const float3 mean(0.0F, (1.0F - crown) - shoulders * width + (2.0F / 3.0F) * crown, energy);
    const auto interval = [&](const float start, const float length) {
        const auto edge = [&](const float inset) {
            const float share = length > 0.0F ? metal::saturate((width - inset) / length) : float(inset < width);
            const auto integrated = [&] {
                const float size = share * length / width;
                const float middle = metal::saturate(inset / width + 0.5F * size);
                constexpr float gauss_offset = 0.38729833462F;
                const float turn = gauss_offset * size;
                const auto sample = [&](const float position) {
                    const float slope = (6.0F * shoulders / width) * position * (1.0F - position);
                    const float height = -shoulders * (1.0F - metal::smoothstep(0.0F, 1.0F, position));
                    const float crown_slope = 4.0F * crown * (1.0F - 2.0F * width * position);
                    return float3(slope, height, slope * (slope + 2.0F * crown_slope));
                };
                return share * ((5.0F / 18.0F) * (sample(middle - turn) + sample(middle + turn)) + (4.0F / 9.0F) * sample(middle));
            };
            return share > 0.0F ? integrated() : float3(0.0F);
        };
        const float middle = start + 0.5F * length;
        const float lean = 1.0F - 2.0F * middle;
        const float square = length * length / 3.0F;
        const float3 lens(4.0F * crown * lean, (1.0F - crown) + crown * (4.0F * middle * (1.0F - middle) - square), 16.0F * crown * crown * (lean * lean + square));
        return shoulders > 0.0F ? lens + edge(start) + reflection * edge(metal::max(1.0F - start - length, 0.0F)) : lens;
    };
    const float3 filtered = periodic_box_average(phase, metal::abs(footprint), mean, reflection, interval);
    return float3(filtered.x, metal::saturate(filtered.y), metal::max(metal::fma(-filtered.x, filtered.x, filtered.z), 0.0F));
}
#endif
