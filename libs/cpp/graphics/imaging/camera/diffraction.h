#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"

#include "aperture.h"
#include "lens.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

CONSTANT float imaging_airy_zero = 3.83170597F;
CONSTANT float imaging_airy_wavelength = 0.55F;

enum { imaging_diffraction_pupil_limit = 4096, imaging_diffraction_ray_limit = 64, imaging_diffraction_tap_limit = 256, imaging_diffraction_sample_limit = 256, imaging_diffraction_ring_limit = 8193 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_diffraction_role : uint32_t {
    imaging_diffraction_role_aperture MEANING("Picture hung in the opening, by whose mean light passes: a cut shape, eyelashes, scratches"),
    imaging_diffraction_role_pupil MEANING("Waves each point of the opening lets through, in red, and their power, in blue"),
    imaging_diffraction_role_picture MEANING("Where the light of one point lands, in red, green and blue, around column width / 2 and row height / 2"),
    imaging_diffraction_role_reach MEANING("Greatest share of that light on each square ring around the middle or past it, in one row of half the longer side and one texel, from the middle out")
} imaging_diffraction_role;

typedef struct SUBJECT(light) imaging_diffraction {
    imaging_iris iris;
    imaging_lens_glass glass MEANING("What stands in the opening beside the blades. A ring, a grain of dust and a soft edge each bend light their own way");
    float radius PARAMETER(parameter_unit_short_side, 0.0F, 1.0F, "Distance from the middle to the first dark ring of an equally wide round opening, at 0.55 um") USUAL(2.0e-4F, 0.01F);
    float scale SUPPLIED("Pixels across the shorter side of the picture the star falls on");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Growth of the spread with wavelength, 1 as in nature and 0 for a colorless star");
    packed_float3 bands PARAMETER(
        parameter_unit_micrometer, 0.0F, 100.0F, "Wavelengths in the middle of what red, green and blue record, as behind the filters of a telescope. 0 for daylight as the eye sees it")
        LANES("red", "green", "blue") USUAL(0.0F, 1.0F);
    float bandwidth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of such a band over its middle");
    uint32_t samples PARAMETER(
        parameter_unit_one, 0, imaging_diffraction_sample_limit, "Fours of points averaged over a pixel, more for a star whose rings are finer than one. 0 for as many as its size needs");
    shading_color_gamut gamut SUPPLIED("Primaries the light is given in");
} imaging_diffraction;

typedef struct imaging_diffraction_axis {
    float spacing MEANING("Pixels of the spread from one row of the result to the next");
    float middle MEANING("Row of the result where the spread has its middle");
    float squeeze MEANING("Size of the opening down its texture over its size along the lines this pass sums");
} imaging_diffraction_axis;

typedef struct SUBJECT(light) imaging_diffraction_view {
    uint32_t rays MEANING("Directions the light leaves in");
    uint32_t profiles MEANING("Ways the light falls off along them, one for each edge of an uneven opening and one for all edges of an even one");
    uint32_t taps MEANING("Steps along each of them");
    float threshold PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light at which a highlight starts to spread, 0 for all of it") USUAL(0.0F, 4.0F);
} imaging_diffraction_view;

static_assert(sizeof(imaging_diffraction_axis) == 12U && sizeof(imaging_diffraction_view) == 16U && __builtin_offsetof(imaging_diffraction, glass) == 36U
              && __builtin_offsetof(imaging_diffraction, radius) == 84U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELATIONS]

MEANING("Distance to the first dark ring in shorter sides of a picture that is so many of them high") static inline float imaging_diffraction_radius(
    const imaging_lens_focus focus, const float height) {
    return 1.0e-6F * imaging_airy_wavelength * imaging_airy_zero / 3.14159265F * focus.f_number / (1.0F - focus.focal_length / focus.distance) * height / focus.sensor_height;
}

#ifndef __METAL_VERSION__

MEANING("The star a lamp in focus becomes behind this lens at its f-number, for a picture so many of its shorter sides high") static inline imaging_diffraction imaging_diffraction_through(
    imaging_diffraction star, const imaging_lens lens, const float height) {
    const imaging_lens stopped = imaging_lens_stopped(lens, 0U, 0U);
    star.iris = stopped.pupil.iris;
    star.glass = stopped.glass;
    star.radius = imaging_diffraction_radius(stopped.focus, height);
    return star;
}

#endif

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)

MEANING("Distance to the first dark ring of the shortest light that is counted, in pixels") [[gnu::always_inline]] static inline float imaging_diffraction_narrowest(const imaging_diffraction star) {
    const float cold = star.bands.y < star.bands.z ? star.bands.y : star.bands.z;
    const float shortest = star.bands.x > 0.0F ? (star.bands.x < cold ? star.bands.x : cold) * (1.0F - 0.5F * star.bandwidth) : shading_spectrum_samples_visible.shortest;
    return star.radius * star.scale * (1.0F - star.dispersion * (1.0F - shortest / imaging_airy_wavelength));
}

#endif

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [ROWS]

#if __STDC_HOSTED__

[[gnu::nothrow]]
MEANING("Rays and profiles by which a view gathers this star, without steps along them yet") imaging_diffraction_view imaging_diffraction_viewed(const imaging_diffraction* diffraction);

[[gnu::nothrow]]
MEANING("Writes the rows such a view reads, as many as fit, and answers how many there are. First each profile step by step: the red, green and blue that land there, 1 along all of it, and the "
        "distance. Then each ray: its direction, its part of the share of the light that leaves, and the number of its profile. Distances count in the unit of reach, as scale does") size_t
imaging_diffraction_rows_write(const imaging_diffraction* diffraction, const imaging_diffraction_view* view, float reach, float share, packed_float4* _Nullable rows, size_t count);

#endif

// --- [PLANS]

[[gnu::nothrow]] MEANING("Passes that draw the star a point becomes as its light bends around the edge of the opening and all that stands in it, as the spread of a convolution") size_t
imaging_diffraction_plan(const imaging_diffraction* diffraction, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#else

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Tap>
[[gnu::always_inline]] static inline auto diffracted(const imaging_diffraction_view view, const float2 position, const device float4* const rows, const Tap tap) -> float4 {
    const float4 center = tap(position);
    const auto exposed = [&](const float4 light) { return bright_light(light.rgb, view.threshold * light.a, 0.0F); };
    const float3 direct = exposed(center);
    const auto starred = [&] {
        const float3 gained = fold(Steps<uint(imaging_diffraction_ray_limit)>(view.rays), float3(0.0F), [&](const uint ray, const float3 total) {
            const float4 way = rows[view.profiles * view.taps + ray];
            const device float4* const profile = rows + uint(way.w) * view.taps;
            return fold(Steps<uint(imaging_diffraction_tap_limit)>(view.taps), total, [&](const uint step, const float3 sum) {
                const float4 energy = profile[step];
                return metal::fma(exposed(tap(position + energy.w * way.xy)) - direct, way.z * energy.rgb, sum);
            });
        });
        return float4(center.a > 0.0F ? center.rgb + gained : float3(0.0F), center.a);
    };
    return view.taps > 0U && view.rays > 0U ? starred() : center;
}

#endif
