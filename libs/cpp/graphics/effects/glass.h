#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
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

enum { shader_liquid_mass_units = 1U << 9U, shader_widest_glass_exit = 4 };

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

static_assert(sizeof(shader_glass) == 176U && alignof(shader_glass) == 4U);

// --- [LIQUIDS]

typedef struct shader_glass_drops {
    shader_scatter drops;
    shader_glass glass;
    float softness;
} shader_glass_drops;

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

static_assert(sizeof(shader_glass_drops) == 688U && alignof(shader_glass_drops) == 16U);
static_assert(sizeof(shader_liquid_surface) == 188U && alignof(shader_liquid_surface) == 4U);
static_assert(sizeof(shader_caustics) == 80U && alignof(shader_caustics) == 16U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/numerics/special_functions.h"

struct Lit_matter {
    float4 matter;
    float3 light;
};

struct Glass_form {
    float distance;
    float2 slope;
    Lens_surface surface;
    float slope_variance;
    float coverage;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto beveled(const Shape_contour contour, const float bezel, const float thickness, const float pixel) -> Glass_form {
    const float share = metal::saturate(bezel / pixel);
    const auto height = [&](const float step) {
        const float edge = metal::smoothstep(0.0F, 1.0F, 1.0F + metal::min(contour.distance + step * pixel, 0.0F) / metal::max(bezel, pixel));
        return thickness * metal::mix(1.0F, metal::sqrt(1.0F - edge * edge), share);
    };
    const float3 heights(height(-0.5F), height(0.0F), height(0.5F));
    const float2 fall = 2.0F * (heights.xy - heights.yz) / pixel;
    const float bend = fall.y - fall.x;
    const Lens_surface surface{metal::normalize(float3(0.5F * (fall.x + fall.y) * contour.slope, 1.0F)), metal::dot(heights, float3(0.25F, 0.5F, 0.25F))};
    return {contour.distance, contour.slope, surface, bend * bend / 3.0F, shape_coverage(contour.distance, pixel)};
}
#endif
