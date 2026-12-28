#pragma once

#include "aperture.h"
#include "exposure.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { lens_face_limit = 24, lens_opening_side = 64, lens_opening_group = 32 };

#ifdef __METAL_VERSION__
constexpr constant float caustic_aberration = -0.3F;
constexpr constant float caustic_gain = 8.0F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Lens_focus {
    float focal_length PARAMETER(parameter_unit_meter, 1.0e-4F, 10.0F, "Distance behind the lens at which light from far away meets") USUAL(0.008F, 0.6F);
    float f_number PARAMETER(parameter_unit_one, 1.0e-4F, 1.0e+9F, "Focal length over the width of the opening") USUAL(1.2F, 22.0F);
    float sensor_height PARAMETER(parameter_unit_meter, 1.0e-5F, 1.0F, "Height of the picture on the sensor") USUAL(0.005F, 0.056F);
    float distance PARAMETER(parameter_unit_meter, 1.0e-3F, 1.0e+9F, "Distance to what is sharp in the middle of the view") USUAL(0.3F, 100.0F);
    packed_float2 tilt PARAMETER(parameter_unit_radian, -1.5F, 1.5F, "Turn of the lens toward the right and the top of the picture, which leans the plane that is sharp") USUAL(-0.14F, 0.14F);
    float curvature PARAMETER(parameter_unit_per_meter, -100.0F, 100.0F, "One over the distance by which the sharp surface comes closer toward a corner, below 0 where it falls away")
        USUAL(-0.5F, 0.5F);
} Lens_focus;

typedef struct Lens_pupil {
    metal_iris_parameters iris MEANING("Blades that shape the opening");
    float axial_color PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share by which the blur of red falls short of that of blue behind the focus and exceeds it in front, below 0 the other way")
        USUAL(-0.3F, 0.3F);
    float spherical PARAMETER(parameter_unit_one, -0.3F, 1.0F, "Blur the rim of the opening adds to its middle beyond the focus, which rims highlights below 0 and melts them above")
        USUAL(-0.2F, 0.4F);
    float coma PARAMETER(parameter_unit_one, -0.3F, 0.3F, "Share of the blur by which a ring of the opening lands away from its middle at a corner, which draws a point out to a comet")
        USUAL(-0.1F, 0.1F);
    float astigmatism PARAMETER(parameter_unit_one, -0.8F, 0.8F, "Share by which the blur grows along the line to the middle of the picture and shrinks across it at a corner") USUAL(-0.3F, 0.3F);
    float barrel PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radii by which the barrel shifts over the opening at a corner of the picture");
    float swirl PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Turn of the opening at a corner of the picture");

#ifdef __METAL_VERSION__
    auto channels(float side = 1.0F) const -> float4;
    auto aberration(float side = 1.0F) const -> float;
#endif
} Lens_pupil;

typedef struct Lens_glass {
    float rings PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Rings a molded face leaves across the radius of a highlight") USUAL(0.0F, 12.0F);
    float ring_depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which light swings from ring to ring") USUAL(0.0F, 0.3F);
    float density PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density at the rim of a filter that is clear in the middle, which softens the edge of a blur") USUAL(0.0F, 2.0F);
    float closing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Size of the opening at the end of the exposure over that at its start, 1 for blades that stay");
    float dust PARAMETER(parameter_unit_one, 0.0F, 0.75F, "Share of the opening that dust covers") USUAL(0.0F, 0.2F);
    float speck PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Radius of a grain of dust over that of the opening") USUAL(0.03F, 0.2F);
    metal_seed_parameters seed;
} Lens_glass;

typedef struct Lens {
    metal_projection_parameters projection MEANING("Sensor window, field of view and distortion. A center away from 0 is a shift of the lens");
    Lens_focus focus;
    Lens_pupil pupil;
    imaging_exposure exposure;

#ifdef __METAL_VERSION__
    auto axis(float2 extent) const -> float2;
    auto field(float2 pixel, float2 extent) const -> float2;
    auto sharp(float2 pixel) const -> float;
#endif
} Lens;

typedef struct Lens_face {
    float curvature PARAMETER(parameter_unit_per_meter, -1000.0F, 1000.0F, "Reciprocal radius, above 0 where the face bulges toward the scene, 0 for a flat one");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance to the next face, or to the sensor");
    float index PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Refractive index behind the face at the helium d line, 1 for air");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.1F, "Reciprocal Abbe number behind the face");
    float extent PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Half width of the glass, or the widest opening of the blades where they sit, 0 where nothing clips");
    metal_film_layer coating;
    uint32_t blades MEANING("1 for the place of the blades, which neither bend nor return light");
} Lens_face;

typedef struct Lens_prescription {
    Lens_face faces MEANING("Faces in order from the scene, the blades among them")[lens_face_limit];
    uint32_t count;
} Lens_prescription;

static_assert(sizeof(Lens_focus) == 28U && alignof(Lens_focus) == 4U);
static_assert(sizeof(Lens_pupil) == 48U && alignof(Lens_pupil) == 4U);
static_assert(sizeof(Lens_glass) == 36U && alignof(Lens_glass) == 4U);
static_assert(sizeof(Lens) == 196U && alignof(Lens) == 4U);
static_assert(sizeof(Lens_face) == 40U && alignof(Lens_face) == 4U && sizeof(Lens_prescription) == 964U);
static_assert(__builtin_offsetof(Lens, focus) == 88U && __builtin_offsetof(Lens, pupil) == 116U && __builtin_offsetof(Lens, exposure) == 164U && __builtin_offsetof(Lens_face, blades) == 36U);

// --- [PRESCRIPTIONS]

PRESET metal_film_layer lens_coating_magnesium_fluoride = {.thickness = 0.1F, .index = 1.38F, .dispersion = 1.0F / 106.0F};

PRESET metal_film_layer lens_coating_amber = {.thickness = 0.085F, .index = 1.38F, .dispersion = 1.0F / 106.0F};

PRESET metal_film_layer lens_coating_blue = {.thickness = 0.13F, .index = 1.38F, .dispersion = 1.0F / 106.0F};

PRESET metal_film_layer lens_coating_none = {.thickness = 0.0F, .index = 1.0F, .dispersion = 0.0F};

PRESET Lens_prescription lens_double_gauss = {
    .faces =
        {{.curvature = 1.0F / 0.054153F, .thickness = 0.008747F, .index = 1.60738F, .dispersion = 1.0F / 56.65F, .extent = 0.029225F, .coating = lens_coating_magnesium_fluoride},
            {.curvature = 1.0F / 0.152522F, .thickness = 0.0005F, .index = 1.0F, .extent = 0.028141F, .coating = lens_coating_amber},
            {.curvature = 1.0F / 0.035951F, .thickness = 0.014F, .index = 1.62041F, .dispersion = 1.0F / 60.32F, .extent = 0.024296F, .coating = lens_coating_blue},
            {.thickness = 0.003777F, .index = 1.60342F, .dispersion = 1.0F / 38.03F, .extent = 0.021297F, .coating = lens_coating_none},
            {.curvature = 1.0F / 0.02227F, .thickness = 0.014253F, .index = 1.0F, .extent = 0.014919F, .coating = lens_coating_magnesium_fluoride},
            {.thickness = 0.012428F, .index = 1.0F, .extent = 0.010229F, .coating = lens_coating_none, .blades = 1U},
            {.curvature = 1.0F / -0.025685F, .thickness = 0.003777F, .index = 1.60342F, .dispersion = 1.0F / 38.03F, .extent = 0.013188F, .coating = lens_coating_amber},
            {.thickness = 0.010834F, .index = 1.62041F, .dispersion = 1.0F / 60.32F, .extent = 0.016468F, .coating = lens_coating_none},
            {.curvature = 1.0F / -0.03698F, .thickness = 0.0005F, .index = 1.0F, .extent = 0.01893F, .coating = lens_coating_blue},
            {.curvature = 1.0F / 0.196417F, .thickness = 0.006858F, .index = 1.62041F, .dispersion = 1.0F / 60.32F, .extent = 0.021311F, .coating = lens_coating_magnesium_fluoride},
            {.curvature = 1.0F / -0.067148F, .thickness = 0.057315F, .index = 1.0F, .extent = 0.021646F, .coating = lens_coating_amber}},
    .count = 11U
};

PRESET Lens_focus lens_focus_double_gauss = {.focal_length = 0.0995F, .f_number = 5.0F, .sensor_height = 0.0496F, .distance = 1.0e+9F};

PRESET Lens_prescription lens_triplet = {
    .faces =
        {{.curvature = 1.0F / 0.02201359F, .thickness = 0.00325896F, .index = 1.62041F, .dispersion = 1.0F / 60.32F, .extent = 0.0095F, .coating = lens_coating_amber},
            {.curvature = 1.0F / -0.43576044F, .thickness = 0.00600755F, .index = 1.0F, .extent = 0.0095F, .coating = lens_coating_magnesium_fluoride},
            {.curvature = 1.0F / -0.02221328F, .thickness = 0.00099997F, .index = 1.62004F, .dispersion = 1.0F / 36.37F, .extent = 0.005F, .coating = lens_coating_none},
            {.curvature = 1.0F / 0.02029192F, .index = 1.0F, .extent = 0.005F, .coating = lens_coating_none},
            {.thickness = 0.00475041F, .index = 1.0F, .extent = 0.005F, .coating = lens_coating_none, .blades = 1U},
            {.curvature = 1.0F / 0.0796836F, .thickness = 0.00295208F, .index = 1.62041F, .dispersion = 1.0F / 60.32F, .extent = 0.0075F, .coating = lens_coating_blue},
            {.curvature = 1.0F / -0.01839533F, .thickness = 0.04220778F, .index = 1.0F, .extent = 0.0075F, .coating = lens_coating_magnesium_fluoride}},
    .count = 7U
};

PRESET Lens_focus lens_focus_triplet = {.focal_length = 0.05F, .f_number = 5.0F, .sensor_height = 0.024F, .distance = 1.0e+9F};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELATIONS]

static inline float lens_spread(const Lens_focus focus) {
    const float behind = focus.distance - focus.focal_length;
    return behind > 0.0F ? 0.5F * focus.focal_length * focus.focal_length * focus.distance / (focus.f_number * focus.sensor_height * behind) : 0.0F;
}

static inline float lens_f_number(const Lens_focus focus, const float blur) {
    return 0.5F * focus.focal_length * focus.focal_length / (focus.sensor_height * (focus.distance - focus.focal_length) * blur);
}

static inline float lens_tilt(const Lens_focus focus, const float across, const float forward) {
    const float sine = -focus.focal_length * across / (forward * focus.distance);
    return __builtin_asinf(sine > 1.0F ? 1.0F : sine < -1.0F ? -1.0F : sine);
}

static inline Lens_focus lens_pulled(const Lens_focus from, const Lens_focus to, const float share) {
    const float left = 1.0F - share;
    const Lens_focus pulled = {
        .focal_length = __builtin_powf(from.focal_length, left) * __builtin_powf(to.focal_length, share),
        .f_number = __builtin_powf(from.f_number, left) * __builtin_powf(to.f_number, share),
        .sensor_height = left * from.sensor_height + share * to.sensor_height,
        .distance = 1.0F / (left / from.distance + share / to.distance),
        .tilt = {left * from.tilt.x + share * to.tilt.x, left * from.tilt.y + share * to.tilt.y},
        .curvature = left * from.curvature + share * to.curvature
    };
    return pulled;
}

static inline packed_float2 lens_breathing(const Lens_focus focus, const float squeeze) {
    const float nearness = focus.focal_length / focus.distance;
    const packed_float2 shown = {1.0F - nearness / squeeze, 1.0F - nearness};
    return shown;
}

static inline metal_projection_parameters lens_squeezed(metal_projection_parameters projection, const float squeeze) {
    projection.center.x /= squeeze;
    projection.size.x /= squeeze;
    return projection;
}

static inline float lens_exposed(const Lens lens) {
    const packed_float2 shown = lens_breathing(lens.focus, lens.pupil.iris.squeeze);
    return 0.0141371669F * shown.x * shown.y / (lens.focus.f_number * lens.focus.f_number) * lens.exposure.transmission * lens.exposure.sensitivity * imaging_shutter_light(lens.exposure.shutter);
}

static inline bool lens_glass_clear(const Lens_glass glass) { return glass.ring_depth == 0.0F && glass.density == 0.0F && glass.closing >= 1.0F && glass.dust == 0.0F; }

static inline float lens_reach(const Lens_pupil pupil) {
    const float bent = 1.0F + 3.0F * __builtin_fabsf(pupil.coma) + __builtin_fabsf(pupil.astigmatism);
    return bent * pupil.iris.circumradius / (pupil.iris.squeeze < 1.0F ? pupil.iris.squeeze : 1.0F);
}

#ifdef __METAL_VERSION__
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/special_functions.h"

// --- [FIELD]

static inline auto field_offset(const float2 centered, const float2 extent) -> float2 { return 2.0F * centered / metal::length(extent); }

inline auto Lens::axis(const float2 extent) const -> float2 {
    const Window window = window_of(projection);
    const bool flat = (projection.kind == metal_projection_code_rectilinear || projection.kind == metal_projection_code_fitted) && metal::all(window.size > 0.0F);
    return extent * (0.5F + (flat ? image_to_view_axis * (metal::tan(float2(focus.tilt)) - window.center) / window.size : float2(0.0F)));
}

inline auto Lens::field(const float2 pixel, const float2 extent) const -> float2 { return field_offset(pixel - axis(extent), extent); }

// --- [FOCUS]

static inline auto inverse_distance(const float distance) -> float { return surface_depth(distance) ? 1.0F / distance : distance >= depth_background_limit ? 0.0F : NAN; }

inline auto Lens::sharp(const float2 pixel) const -> float {
    const float middle = 1.0F / focus.distance;
    const auto leaned = [&] {
        const Ray sight = ray(projection, window_of(projection), pixel);
        const float2 slope = metal::sin(float2(focus.tilt)) / focus.focal_length;
        const bool parallel = projection.kind == metal_projection_code_orthographic;
        const float plane =
            parallel ? middle / metal::max(1.0F - metal::dot(slope, sight.origin.xy), FLT_EPSILON) : middle + metal::dot(slope, sight.direction.xy) / view_depth(projection, sight.direction);
        return plane + focus.curvature * metal::length_squared(field(pixel, extent_of(projection)));
    };
    return metal::any(float2(focus.tilt) != 0.0F) || focus.curvature != 0.0F ? leaned() : middle;
}

// --- [ABERRATIONS]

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

static inline auto pupil_point(const float2 landed, const float2 field, const float coma, const float astigmatism) -> float3 {
    const float squared_field = metal::length_squared(field);
    const auto refined = [&](const uint, const float3 held) {
        const float2 point = held.xy;
        const float along = metal::dot(point, field);
        const float even = 1.0F + 2.0F * coma * along - astigmatism * squared_field;
        const float2 miss = even * point + (coma * metal::length_squared(point) + 2.0F * astigmatism * along) * field - landed;
        const float2 lean = 2.0F * coma * point + astigmatism * field;
        const float2 own = even + 2.0F * lean * field;
        const float shared = lean.x * field.y + lean.y * field.x;
        const float area = own.x * own.y - shared * shared;
        const float2 step(own.y * miss.x - shared * miss.y, own.x * miss.y - shared * miss.x);
        return float3(point - safe_div(step, float2(area)), metal::min(safe_div(1.0F, metal::abs(area), caustic_gain), caustic_gain));
    };
    return fold(Steps<4U>(), float3(landed, 1.0F), refined);
}

// --- [OPENING]

static inline auto barrel_opening(const float shift) -> float {
    const float inside = metal::saturate(shift);
    return inside > 0.0F ? M_2_PI_F * (metal::acos(inside) - inside * metal::sqrt(1.0F - inside * inside)) : 1.0F;
}

static inline auto dust_cover(const Lens_glass glass, const float2 point, const float width) -> float {
    const float2 at = point / (2.0F * glass.speck);
    const float likely = metal::min(4.0F * M_1_PI_F * glass.dust, 1.0F);
    const uint field = seeded(glass.seed);
    return fold(Steps<9U>(), 0.0F, [&](const uint index, const float held) {
        const float2 cell = metal::floor(at) + float2(uint2(index % 3U, index / 3U)) - 1.0F;
        const float4 draw = unit_draws(int4(int2(cell), 0, 0), field);
        const float edge = 0.5F - metal::distance(at, cell + draw.xy);
        return draw.z < likely ? metal::max(held, metal::saturate(2.0F * glass.speck * edge / width + 0.5F)) : held;
    });
}

static inline auto glass_passed(const Lens_glass glass, const float2 point, const float rim, const float width) -> float {
    const float height = metal::length(point);
    const float ringed = 1.0F + glass.ring_depth * sinc(glass.rings * width) * metal::cospi(2.0F * glass.rings * height);
    const float held = glass.closing < 1.0F ? metal::saturate((1.0F - rim) / (1.0F - glass.closing)) : 1.0F;
    return ringed * metal::exp10(-glass.density * height * height) * held * (glass.dust > 0.0F ? 1.0F - dust_cover(glass, point, width) : 1.0F);
}

struct Clear_glass {
    auto operator()(const float2) const -> float4 { return float4(1.0F); }
};

template <typename Glass>
[[gnu::always_inline]] static inline auto lens_opening(const Lens_pupil pupil, const float2 field, const Glass glass) {
    const float obstruction = metal::saturate(pupil.iris.obstruction);
    const metal::float2x2 turn = rotation(-pupil.swirl * metal::length_squared(field));
    return [pupil,
               glass,
               turn,
               hole = obstruction * obstruction,
               axes = float2(pupil.iris.squeeze, 1.0F),
               round = pupil.iris.squeeze == 1.0F && iris_circular(pupil.iris),
               area = iris_area(pupil.iris),
               outline = iris_outline(pupil.iris),
               weights = iris_weights(pupil.iris, 0.0F),
               outward = turn * field,
               bent = metal::any(field != 0.0F) && (pupil.coma != 0.0F || pupil.astigmatism != 0.0F),
               passed = iris_cat_eye(pupil.iris, pupil.barrel * (turn * field)),
               behind = pupil.channels(),
               before = pupil.channels(-1.0F)](const float2 offset, const float4 radii, const float side = 1.0F, const float softness = 0.0F) __attribute__((always_inline)) -> float4 {
        const float4 channels = side < 0.0F ? before : behind;
        const float4 seen = radii * channels;
        const float4 covered = area * seen * seen;
        const float sign = metal::copysign(1.0F, side);
        const float aberration = pupil.aberration(side);
        const float2 at = turn * (sign * offset);
        const auto middle = [&] {
            const float4 height = pupil_height(metal::sqrt(metal::min((1.0F - hole) / covered, 1.0F)), aberration);
            return metal::max(safe_div(height * height - hole, float4(1.0F - hole), float4(1.0F)), 0.0F) * metal::select(float4(1.0F), glass(float2(0.0F)), covered > 1.0F);
        };
        const auto around = [&](const float2 landed) __attribute__((always_inline)) {
            const float2 shape = outline(landed);
            const float2 across = metal::abs((safe_normalize(landed * axes) * axes) * turn);
            const float ramp = softness + (round ? 1.0F : across.x + across.y);
            const float4 color = weights(shape, seen.rgb, ramp);
            const float4 open = float4(color.rgb, metal::all(radii.rgb == radii.a) ? color.a : weights(shape, radii.a * channels.rgb, ramp).a);
            const auto gathered = [&]() __attribute__((always_inline)) {
                const float4 clipped = pupil.barrel > 0.0F ? passed(landed, seen) : float4(1.0F);
                return open * clipped * glass(landed * axes / metal::max(seen.a, FLT_MIN)) * spherical_density(safe_div(float4(shape.x), seen), aberration) / metal::max(covered, 1.0F);
            };
            return metal::any(open > 0.0F) ? gathered() : open;
        };
        const auto along = [&](const float radius) __attribute__((always_inline)) {
            const float3 point = pupil_point(at * axes / metal::max(radius, FLT_MIN), outward, sign * pupil.coma, sign * pupil.astigmatism);
            return point.z * around(point.xy * radius / axes);
        };
        const auto comatic = [&] { return metal::all(seen == seen.a) ? along(seen.a) : float4(along(seen.r).r, along(seen.g).g, along(seen.b).b, along(seen.a).a); };
        return bent && metal::any(covered > 1.0F) ? comatic() : metal::all(offset == 0.0F) ? middle() : around(at);
    };
}

[[gnu::always_inline]] static inline auto lens_opening(const Lens_pupil pupil, const float2 field) { return lens_opening(pupil, field, Clear_glass{}); }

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
    const auto arriving = [&](const float3 facing) {
        const float cosine = metal::max(metal::dot(sight, facing), 0.0F);
        return relative_illumination(cosine * cosine, strength * (1.0F - cosine * cosine));
    };
    const auto natural = [&] {
        const float sensor = arriving(float3(0.0F, 0.0F, -1.0F));
        return metal::sqrt(sensor * metal::sqrt(sensor * arriving(metal::normalize(float3(metal::tan(float2(lens.focus.tilt)), -1.0F)))));
    };
    return present(sight) ? (strength > 0.0F ? natural() : 1.0F) * barrel_opening(lens.pupil.barrel * metal::length(lens.field(pixel, extent))) : 1.0F;
}
#endif
