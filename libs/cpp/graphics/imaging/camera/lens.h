#pragma once

#include "graphics/shading/aperture.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spectra.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/light/optics.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant float caustic_aberration = -0.3F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Lens_focus {
    float focal_length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance behind the lens at which parallel light meets, 0 where a caller states the blur itself") USUAL(0.008F, 0.6F);
    float f_number PARAMETER(parameter_unit_one, 0.5F, 128.0F, "Focal length over the width of the opening") USUAL(1.2F, 22.0F);
    float sensor_height PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height of the picture on the sensor") USUAL(0.005F, 0.056F);
    float distance PARAMETER(parameter_unit_meter, 0.0F, 1.0e+9F, "Distance to what is sharp");
    float residual MEANING("Meters of that distance a single float cannot hold");

#ifdef __METAL_VERSION__
    auto relative(float depth) const -> float;
    auto radius(float height) const -> float;
#endif
} Lens_focus;

typedef struct Lens_pupil {
    metal_iris_parameters iris MEANING("Blades that shape the opening");
    float axial_color PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share by which the blur of red falls short of that of blue behind the focus and exceeds it in front, below 0 the other way")
        USUAL(-0.3F, 0.3F);
    float spherical PARAMETER(parameter_unit_one, -0.3F, 1.0F, "Blur the rim of the opening adds to its middle beyond the focus, which rims highlights below 0 and melts them above")
        USUAL(-0.2F, 0.4F);
    float barrel PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radii by which the barrel shifts over the opening at a corner of the picture");
    float swirl PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Turn of the opening at a corner of the picture");

#ifdef __METAL_VERSION__
    auto channels(float side = 1.0F) const -> float4;
    auto aberration(float side = 1.0F) const -> float;
#endif
} Lens_pupil;

typedef struct Lens {
    metal_projection_parameters projection MEANING("Sensor, field of view and distortion");
    Lens_focus focus;
    Lens_pupil pupil;
} Lens;

typedef struct Lens_face {
    float curvature PARAMETER(parameter_unit_per_meter, -1000.0F, 1000.0F, "Reciprocal radius, above 0 where the face bulges toward the scene, 0 for a flat one");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance to the next face, or to the sensor");
    float index PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Refractive index behind the face at the helium d line, 1 for air");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.1F, "Reciprocal Abbe number behind the face");
    float extent PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Half width of the glass, or of the opening where the blades sit, 0 where nothing clips");
    metal_film_layer coating;
    uint32_t blades MEANING("1 for the place of the blades, which neither bend nor return light");
} Lens_face;

static_assert(sizeof(Lens_focus) == 20U && alignof(Lens_focus) == 4U);
static_assert(sizeof(Lens_pupil) == 40U && alignof(Lens_pupil) == 4U);
static_assert(sizeof(Lens) == 148U && alignof(Lens) == 4U);
static_assert(sizeof(Lens_face) == 40U && alignof(Lens_face) == 4U);
static_assert(__builtin_offsetof(Lens, focus) == 88U && __builtin_offsetof(Lens, pupil) == 108U && __builtin_offsetof(Lens_face, blades) == 36U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [FOCUS]

inline auto Lens_focus::relative(const float depth) const -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    return surface_depth(depth) ? ((depth - distance) - residual) / depth : float(depth >= depth_background_limit);
}

inline auto Lens_focus::radius(const float height) const -> float {
    const float behind = metal::max(distance - focal_length, 0.0F);
    return focal_length > 0.0F ? safe_div(0.5F * focal_length * focal_length * height, f_number * behind * sensor_height) : 1.0F;
}

// --- [OPENING]

inline auto Lens_pupil::channels(const float side) const -> float4 {
    const float3 spread = iris_radii(1.0F, metal::clamp(axial_color * side, -1.0F, 1.0F));
    return float4(spread, metal::sqrt(metal::length_squared(spread) / 3.0F));
}

inline auto Lens_pupil::aberration(const float side) const -> float { return metal::max(spherical * side, caustic_aberration); }

static inline auto pupil_height(const float4 landed, const float aberration) -> float4 {
    return fold(Steps<3U>(), landed, [&](const uint, const float4 held) {
        const float4 bend = aberration * held * held;
        return held - (held * (1.0F + bend) - (1.0F + aberration) * landed) / (1.0F + 3.0F * bend);
    });
}

static inline auto spherical_density(const float4 landed, const float aberration) -> float4 {
    const auto gathered = [&] {
        const float4 height = pupil_height(metal::saturate(landed), aberration);
        const float4 bend = aberration * height * height;
        return (1.0F + aberration) * (1.0F + aberration) / ((1.0F + bend) * (1.0F + 3.0F * bend));
    };
    return aberration == 0.0F ? float4(1.0F) : gathered();
}

static inline auto barrel_opening(const float shift) -> float {
    const float inside = metal::saturate(shift);
    return inside > 0.0F ? M_2_PI_F * (metal::acos(inside) - inside * metal::sqrt(1.0F - inside * inside)) : 1.0F;
}

static inline auto field_offset(const float2 centered, const float2 extent) -> float2 { return 2.0F * centered / metal::length(extent); }

[[gnu::always_inline]] static inline auto lens_opening(const Lens_pupil pupil, const float2 field) {
    const float obstruction = metal::saturate(pupil.iris.obstruction);
    const metal::float2x2 turn = rotation(-pupil.swirl * metal::length_squared(field));
    return [pupil,
               turn,
               hole = obstruction * obstruction,
               axes = float2(pupil.iris.squeeze, 1.0F),
               round = pupil.iris.squeeze == 1.0F && iris_circular(pupil.iris),
               area = iris_area(pupil.iris),
               outline = iris_outline(pupil.iris),
               weights = iris_weights(pupil.iris, 0.0F),
               passed = iris_cat_eye(pupil.iris, pupil.barrel * (turn * field)),
               behind = pupil.channels(),
               before = pupil.channels(-1.0F)](const float2 offset, const float4 radii, const float side = 1.0F, const float softness = 0.0F) __attribute__((always_inline)) -> float4 {
        const float4 channels = side < 0.0F ? before : behind;
        const float4 seen = radii * channels;
        const float4 covered = area * seen * seen;
        const float aberration = pupil.aberration(side);
        const auto middle = [&] {
            const float4 height = pupil_height(metal::sqrt(metal::min((1.0F - hole) / covered, 1.0F)), aberration);
            return metal::max(safe_div(height * height - hole, float4(1.0F - hole), float4(1.0F)), 0.0F);
        };
        const auto around = [&]() __attribute__((always_inline)) {
            const float2 at = turn * (metal::copysign(1.0F, side) * offset);
            const float2 shape = outline(at);
            const float2 across = metal::abs((safe_normalize(at * axes) * axes) * turn);
            const float ramp = softness + (round ? 1.0F : across.x + across.y);
            const float4 color = weights(shape, seen.rgb, ramp);
            const float4 open = float4(color.rgb, metal::all(radii.rgb == radii.a) ? color.a : weights(shape, radii.a * channels.rgb, ramp).a);
            const auto gathered = [&]() __attribute__((always_inline)) {
                const float4 clipped = pupil.barrel > 0.0F ? passed(at, seen) : float4(1.0F);
                return open * clipped * spherical_density(safe_div(float4(shape.x), seen), aberration) / metal::max(covered, 1.0F);
            };
            return metal::any(open > 0.0F) ? gathered() : open;
        };
        return metal::all(offset == 0.0F) ? middle() : around();
    };
}

static inline auto highlight_weight(const float4 color, const float stops) -> float4 {
    const float peak = metal::max3(color.r, color.g, color.b);
    return float4(float3(metal::exp2(stops * metal::saturate(safe_div(peak, color.a, peak)))), 1.0F);
}

// --- [DISPERSION]

template <uint Most = metal_spectral_most_wavelengths, typename Tap>
static inline auto dispersed_along(
    const Tap tap, const float2 position, const float2 reach, const float pixel, const float most = float(visible_light.count), const metal_working_gamut gamut = rec709_gamut) -> float4 {
    const float taps = metal::clamp(metal::ceil(2.0F * metal::length(reach) / metal::max(pixel, FLT_MIN)), 1.0F, metal::max(most, 1.0F));
    const float middle = 0.5F * (visible_light.shortest + visible_light.longest);
    return dispersed<Most>(uint(taps), [&](const float length) { return tap(position + reach * ((length - middle) / (visible_light.longest - middle))); }, gamut);
}

// --- [AVERAGES]

template <typename Field>
static inline auto box_average(const Field field, const float2 middle, const float2 extent) {
    const auto node = [&](const float2 toward) { return field(middle + toward * (0.5F * metal::rsqrt(3.0F)) * extent); };
    return 0.25F * (node(float2(-1.0F)) + node(float2(1.0F, -1.0F)) + node(float2(-1.0F, 1.0F)) + node(float2(1.0F)));
}

// --- [ILLUMINATION]

static inline auto lens_illumination(const Lens lens, const float2 pixel, const float strength) -> float {
    const float2 extent = extent_of(lens.projection);
    const float3 sight = direction(lens.projection, window_of(lens.projection), pixel);
    const float forward = metal::max(-sight.z, 0.0F);
    const float natural = strength > 0.0F ? relative_illumination(forward * forward, strength * metal::length_squared(sight.xy)) : 1.0F;
    return present(sight) ? natural * barrel_opening(lens.pupil.barrel * metal::length(field_offset(pixel - 0.5F * extent, extent))) : 1.0F;
}
#endif
