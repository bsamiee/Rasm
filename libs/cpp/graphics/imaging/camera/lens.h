#pragma once

#include "aperture.h"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "exposure.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_lens_face_limit MEMBER(imaging_lens_prescription, maximum_faces) = 24, imaging_lens_vane_limit = 12, imaging_lens_opening_side = 64, imaging_lens_opening_group = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_lens_focus {
    float focal_length PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Distance behind the lens at which light from far away meets") USUAL(0.008F, 0.6F);
    float f_number PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Focal length over the width of the opening") USUAL(1.2F, 22.0F);
    float sensor_height PARAMETER(parameter_unit_meter, 0x1p-126F, __FLT_MAX__, "Height of the picture on the sensor") USUAL(0.005F, 0.056F);
    float distance PARAMETER(parameter_unit_meter, 1.0e-3F, 1.0e+9F, "Distance to what is sharp in the middle of the view") USUAL(0.3F, 100.0F);
    packed_float2 tilt LANES("across", "up") PARAMETER(parameter_unit_radian, -1.5F, 1.5F, "Turn of the lens toward the right and the top of the picture, which leans the plane that is sharp")
        USUAL(-0.14F, 0.14F);
    float curvature PARAMETER(parameter_unit_per_meter, -100.0F, 100.0F, "One over the distance by which the sharp surface comes closer toward a corner, below 0 where it falls away")
        USUAL(-0.5F, 0.5F);
} imaging_lens_focus;

typedef struct imaging_lens_pupil {
    imaging_iris iris MEANING("Blades that shape the opening");
    float axial_color PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share by which the blur of red falls short of that of blue behind the focus and exceeds it in front, below 0 the other way")
        USUAL(-0.3F, 0.3F);
    float spherical PARAMETER(parameter_unit_one, -0.3F, 1.0F, "Blur the rim of the opening adds to its middle beyond the focus, which rims highlights below 0 and melts them above")
        USUAL(-0.2F, 0.4F);
    float coma PARAMETER(parameter_unit_one, -0.3F, 0.3F, "Share of the blur by which a ring of the opening lands away from its middle at a corner, which draws a point out to a comet")
        USUAL(-0.1F, 0.1F);
    float astigmatism PARAMETER(parameter_unit_one, -0.8F, 0.8F, "Share by which the blur grows along the line to the middle of the picture and shrinks across it at a corner") USUAL(-0.3F, 0.3F);
    float barrel PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Radii of the opening by which the barrel shifts over it at a corner of the picture") USUAL(0.0F, 1.0F);
    float barrel_radius PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Radius of the barrel over that of the opening, by which a lens clears its corners as it closes. 0 counts as 1")
        USUAL(1.0F, 4.0F);
    float swirl PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Turn of the opening at a corner of the picture");

#ifdef __METAL_VERSION__
    auto channels(float side = 1.0F) const -> float4;
    auto aberration(float side = 1.0F) const -> float;
    static auto height(float4 landed, float aberration) -> float4;
    static auto density(float4 landed, float aberration) -> float4;
    static auto point(float2 landed, float2 field, float coma, float astigmatism) -> float3;

    auto around() const -> float { return barrel_radius > 0.0F ? barrel_radius : 1.0F; }
#endif
} imaging_lens_pupil;

typedef struct imaging_lens_glass {
    float rings PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Rings a molded face leaves across the radius of a highlight") USUAL(0.0F, 12.0F);
    float ring_depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which light swings from ring to ring") USUAL(0.0F, 0.3F);
    float density PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density at the rim of a filter that is clear in the middle, which softens the edge of a blur") USUAL(0.0F, 2.0F);
    float closed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its size the opening loses during the exposure, 0 for blades that stay");
    float dust PARAMETER(parameter_unit_one, 0.0F, 0.75F, "Share of the opening that dust covers") USUAL(0.0F, 0.2F);
    float speck PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Radius of a grain of dust over that of the opening") USUAL(0.03F, 0.2F);
    uint32_t vanes PARAMETER(parameter_unit_one, 0, imaging_lens_vane_limit, "Vanes that hold a mirror in the middle, evenly turned. Each draws two spikes at a right angle to it");
    float vane_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of a vane over that of the opening") USUAL(0.0F, 0.03F);
    float vane_turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the first vane from the right, the way the opening turns") USUAL(-3.1415927F, 3.1415927F);
    shading_random_seed seed;

#ifdef __METAL_VERSION__
    auto dusted(float2 point, float width) const -> float;
    auto barred(float2 point, float width) const -> float;
    auto passed(float2 point, float rim, float width) const -> float;
#endif
} imaging_lens_glass;

typedef struct imaging_lens {
    shading_camera_lens projection SUPPLIED("Sensor window, field of view and distortion. A center away from 0 is a shift of the lens");
    imaging_lens_focus focus;
    imaging_lens_pupil pupil;
    imaging_lens_glass glass MEANING("What the glass takes from the light on its way through the opening, which highlights, ghosts and stars all show");
    imaging_exposure exposure;
    float widest PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Smallest f-number of the lens, at which its pupil and its glass are stated. 0 where they are stated at the one it has")
        USUAL(0.95F, 8.0F);
    imaging_iris_closing closing
        MEANING("Shape and turn of the blades from stop to stop as measured on one lens. Without stops each blade keeps its curve, so the opening grows straighter as it closes");

#ifdef __METAL_VERSION__
    auto axis(float2 extent) const -> float2;
    auto field(float2 pixel, float2 extent) const -> float2;
    auto sharp(float2 pixel) const -> float;
#endif
} imaging_lens;

typedef struct imaging_lens_face {
    float curvature PARAMETER(parameter_unit_per_meter, -1000.0F, 1000.0F, "Reciprocal radius, above 0 where the face bulges toward the scene, 0 for a flat one");
    float cylinder PARAMETER(
        parameter_unit_per_meter, -1000.0F, 1000.0F, "Curvature along the width of the picture alone, over that of the whole face, as the cylinders of an anamorphic lens have it");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance to the next face, or to the sensor");
    float index PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Refractive index behind the face at the helium d line, 1 for air");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 0.1F, "Reciprocal Abbe number behind the face");
    float extent PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Half width of the glass, or the widest opening of the blades where they sit, 0 where nothing clips");
    shading_thin_film coating;
    uint32_t blades MEANING("1 for the place of the blades, which neither bend nor return light");
} imaging_lens_face;

typedef struct imaging_lens_prescription {
    imaging_lens_face faces MEANING("Faces in order from the scene, the blades among them. The last may be the sensor, which returns more light than a coated face")[imaging_lens_face_limit];
    uint32_t count COUNTS("faces");
} imaging_lens_prescription;

static_assert(sizeof(imaging_lens_focus) == 28U && alignof(imaging_lens_focus) == 4U);
static_assert(sizeof(imaging_lens_pupil) == 64U && alignof(imaging_lens_pupil) == 4U);
static_assert(sizeof(imaging_lens_glass) == 48U && alignof(imaging_lens_glass) == 4U);
static_assert(sizeof(imaging_lens) == 396U && alignof(imaging_lens) == 4U);
static_assert(sizeof(imaging_lens_face) == 44U && alignof(imaging_lens_face) == 4U && sizeof(imaging_lens_prescription) == 1060U);
static_assert(__builtin_offsetof(imaging_lens, focus) == 72U && __builtin_offsetof(imaging_lens, pupil) == 100U && __builtin_offsetof(imaging_lens, glass) == 164U
              && __builtin_offsetof(imaging_lens, exposure) == 212U && __builtin_offsetof(imaging_lens, closing) == 248U && __builtin_offsetof(imaging_lens_face, blades) == 40U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELATIONS]

static inline float imaging_lens_spread(const imaging_lens_focus focus) {
    const float behind = focus.distance - focus.focal_length;
    return behind > 0.0F ? 0.5F * focus.focal_length * focus.focal_length * focus.distance / (focus.f_number * focus.sensor_height * behind) : 0.0F;
}

static inline float imaging_lens_f_number(const imaging_lens_focus focus, const float blur) {
    return 0.5F * focus.focal_length * focus.focal_length / (focus.sensor_height * (focus.distance - focus.focal_length) * blur);
}

static inline float imaging_lens_tilt(const imaging_lens_focus focus, const float across, const float forward) {
    const float sine = -focus.focal_length * across / (forward * focus.distance);
    return __builtin_asinf(sine > 1.0F ? 1.0F : sine < -1.0F ? -1.0F : sine);
}

static inline imaging_lens_focus imaging_lens_pulled(const imaging_lens_focus from, const imaging_lens_focus to, const float share) {
    const float left = 1.0F - share;
    const imaging_lens_focus pulled = {
        .focal_length = __builtin_powf(from.focal_length, left) * __builtin_powf(to.focal_length, share),
        .f_number = __builtin_powf(from.f_number, left) * __builtin_powf(to.f_number, share),
        .sensor_height = left * from.sensor_height + share * to.sensor_height,
        .distance = 1.0F / (left / from.distance + share / to.distance),
        .tilt = {left * from.tilt.x + share * to.tilt.x, left * from.tilt.y + share * to.tilt.y},
        .curvature = left * from.curvature + share * to.curvature
    };
    return pulled;
}

static inline packed_float2 imaging_lens_breathing(const imaging_lens_focus focus, const float squeeze) {
    const float nearness = focus.focal_length / focus.distance;
    const packed_float2 shown = {1.0F - nearness / squeeze, 1.0F - nearness};
    return shown;
}

static inline float imaging_lens_exposed(const imaging_lens lens) {
    const packed_float2 shown = imaging_lens_breathing(lens.focus, lens.pupil.iris.squeeze);
    const float received = 0.785398163F * shown.x * shown.y / (lens.focus.f_number * lens.focus.f_number) * lens.exposure.transmission * imaging_shutter_light(lens.exposure.shutter);
    return received / imaging_white_exposure(lens.exposure.sensitivity);
}

static inline bool imaging_lens_glass_bare(const imaging_lens_glass glass) {
    return glass.ring_depth == 0.0F && glass.density == 0.0F && glass.closed == 0.0F && glass.dust == 0.0F && glass.vanes == 0U;
}

static inline float imaging_lens_reach(const imaging_lens_pupil pupil) {
    const float bent = 1.0F + 3.0F * __builtin_fabsf(pupil.coma) + __builtin_fabsf(pupil.astigmatism);
    return bent * pupil.iris.circumradius / (pupil.iris.squeeze < 1.0F ? pupil.iris.squeeze : 1.0F);
}

MEANING("Factor by which the opening is narrower than the widest one of the lens") static inline float imaging_lens_narrowed(const float f_number, const float widest) {
    return widest > 0.0F && f_number > widest ? f_number / widest : 1.0F;
}

#ifndef __METAL_VERSION__

MEANING("The lens at its f-number before a picture so many pixels large. As it closes, its blades straighten, its corners clear, rings, spherical error and coma fade with the rim, and dust and vanes "
        "stay where they lie. A view without a width spans the sensor at that focus") static inline imaging_lens imaging_lens_stopped(imaging_lens lens, const uint32_t width, const uint32_t height) {
    const float narrowed = imaging_lens_narrowed(lens.focus.f_number, lens.widest);
    const float around = lens.pupil.barrel_radius > 0.0F ? lens.pupil.barrel_radius : 1.0F;
    const float rise = lens.focus.sensor_height / lens.focus.focal_length;
    const float across = height > 0U ? STATIC_CAST(float, width) / STATIC_CAST(float, height) : 0.0F;
    const packed_float2 shown = imaging_lens_breathing(lens.focus, lens.pupil.iris.squeeze > 0.0F ? lens.pupil.iris.squeeze : 1.0F);
    const packed_float2 window = {across * rise * shown.x, rise * shown.y};
    const bool spans = lens.projection.width == 0U;
    lens.projection.size = spans && lens.focus.focal_length > 0.0F ? window : lens.projection.size;
    lens.projection.height = spans ? height : lens.projection.height;
    lens.projection.width = spans ? width : lens.projection.width;
    lens.pupil.iris.roundness /= lens.closing.count > 0U ? 1.0F : narrowed;
    lens.pupil.iris = imaging_iris_closed(lens.pupil.iris, lens.closing, lens.focus.f_number);
    lens.pupil.spherical /= narrowed * narrowed;
    lens.pupil.coma /= narrowed;
    lens.pupil.barrel *= narrowed;
    lens.pupil.barrel_radius = around * narrowed;
    lens.glass.rings /= narrowed;
    lens.glass.density /= narrowed * narrowed;
    lens.glass.speck *= narrowed;
    lens.glass.vane_width *= narrowed;
    lens.widest = 0.0F;
    lens.closing.count = 0U;
    return lens;
}

#endif

#ifdef __METAL_VERSION__
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"

// --- [FIELD]

static inline auto field_offset(const float2 centered, const float2 extent) -> float2 { return 2.0F * centered / metal::length(extent); }

inline auto imaging_lens::axis(const float2 extent) const -> float2 {
    const float2 size = float2(projection.size);
    const bool flat = projection.kind == shading_camera_projection_rectilinear && metal::all(size > 0.0F);
    return extent * (0.5F + (flat ? image_to_view_axis * (metal::tan(float2(focus.tilt)) - float2(projection.center)) / size : float2(0.0F)));
}

inline auto imaging_lens::field(const float2 pixel, const float2 extent) const -> float2 { return field_offset(pixel - axis(extent), extent); }

// --- [FOCUS]

static inline auto inverse_distance(const float distance) -> float { return is_surface(distance) ? 1.0F / distance : distance >= depth_background_limit ? 0.0F : NAN; }

inline auto imaging_lens::sharp(const float2 pixel) const -> float {
    const float middle = 1.0F / focus.distance;
    const auto leaned = [&] {
        const Ray sight = view_ray(projection, pixel);
        const float2 slope = metal::sin(float2(focus.tilt)) / focus.focal_length;
        const bool parallel = projection.kind == shading_camera_projection_orthographic;
        const float plane =
            parallel ? middle / metal::max(1.0F - metal::dot(slope, sight.origin.xy), FLT_EPSILON) : middle + metal::dot(slope, sight.direction.xy) / view_depth(projection, sight.direction);
        return plane + focus.curvature * metal::length_squared(field(pixel, extent_of(projection)));
    };
    return metal::any(float2(focus.tilt) != 0.0F) || focus.curvature != 0.0F ? leaned() : middle;
}

// --- [ABERRATIONS]

inline auto imaging_lens_pupil::channels(const float side) const -> float4 {
    const float3 spread = iris_radii(1.0F, metal::clamp(axial_color * side, -1.0F, 1.0F));
    return float4(spread, metal::sqrt(metal::length_squared(spread) / 3.0F));
}

inline auto imaging_lens_pupil::aberration(const float side) const -> float {
    constexpr float caustic = -0.3F;
    return metal::max(spherical * side, caustic);
}

inline auto imaging_lens_pupil::height(const float4 landed, const float aberration) -> float4 {
    return fold(Steps<3U>(), landed, [&](const uint, const float4 held) {
        const float4 bend = aberration * held * held;
        return held - (held * (1.0F + bend) - (1.0F + aberration) * landed) / (1.0F + 3.0F * bend);
    });
}

inline auto imaging_lens_pupil::density(const float4 landed, const float aberration) -> float4 {
    const auto gathered = [&] {
        const float4 raised = height(metal::saturate(landed), aberration);
        const float4 bend = aberration * raised * raised;
        return (1.0F + aberration) * (1.0F + aberration) / ((1.0F + bend) * (1.0F + 3.0F * bend));
    };
    return aberration == 0.0F ? float4(1.0F) : gathered();
}

inline auto imaging_lens_pupil::point(const float2 landed, const float2 field, const float coma, const float astigmatism) -> float3 {
    constexpr float caustic_gain = 8.0F;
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

inline auto imaging_lens_glass::dusted(const float2 point, const float width) const -> float {
    const float2 at = point / (2.0F * speck);
    const float likely = metal::min(4.0F * M_1_PI_F * dust, 1.0F);
    const uint field = seeded(seed);
    return fold(Steps<9U>(), 0.0F, [&](const uint index, const float held) {
        const float2 cell = metal::floor(at) + float2(uint2(index % 3U, index / 3U)) - 1.0F;
        const float4 draw = unit_draws(int4(int2(cell), 0, 0), field);
        const float edge = 0.5F - metal::distance(at, cell + draw.xy);
        return draw.z < likely ? metal::max(held, metal::saturate(2.0F * speck * edge / width + 0.5F)) : held;
    });
}

inline auto imaging_lens_glass::barred(const float2 point, const float width) const -> float {
    const float sector = math_tau / float(vanes);
    const float angle = metal::precise::atan2(point.y, point.x) + vane_turn;
    const float2 apart = metal::length(point) * bearing(angle - sector * metal::rint(angle / sector));
    const float beside = apart.x > 0.0F ? metal::abs(apart.y) : metal::length(apart);
    return metal::min(metal::saturate((vane_width - beside) / width + 0.5F), 2.0F * vane_width / width);
}

inline auto imaging_lens_glass::passed(const float2 point, const float rim, const float width) const -> float {
    const float height = metal::length(point);
    const float ringed = 1.0F + ring_depth * sinc(rings * width) * metal::cospi(2.0F * rings * height);
    const float held = closed > 0.0F ? metal::saturate((1.0F - rim) / closed) : 1.0F;
    const float beside = (dust > 0.0F ? 1.0F - dusted(point, width) : 1.0F) * (vanes > 0U ? 1.0F - barred(point, width) : 1.0F);
    return ringed * metal::exp10(-density * height * height) * held * beside;
}

static inline auto opening_light(
    const metal::texture2d<float, metal::access::read> hung, const imaging_lens_glass glass, const float circumradius, const float2 point, const float rim, const float width) -> float4 {
    const auto drawn = [&] {
        const float2 extent = float2(texture_extent(hung));
        return iris_channels(area_average(hung, (0.5F + 0.5F * point / circumradius) * extent, (0.5F * width / circumradius) * extent).rgb);
    };
    return (metal::is_null_texture(hung) ? float4(1.0F) : drawn()) * glass.passed(point, rim, width);
}

[[gnu::always_inline]] static inline auto opening_glass(const metal::texture2d<float, metal::access::sample> opening, const float circumradius) {
    return [=](const float2 point, const float spacing) {
        constexpr metal::sampler trilinear(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
        const float across = 0.5F / circumradius;
        const float deviation = metal::rsqrt(12.0F) * across * spacing * float(uint(imaging_lens_opening_side));
        return metal::is_null_texture(opening) ? float4(1.0F) : opening.sample(trilinear, across * point + 0.5F, metal::level(imaging_downsample_level(deviation)));
    };
}

struct Clear_glass {
    auto operator()(const float2, const float) const -> float4 { return float4(1.0F); }
};

template <typename Glass>
[[gnu::always_inline]] static inline auto lens_opening(const imaging_lens_pupil pupil, const float2 field, const Glass glass) {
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
               passed = iris_cat_eye(pupil.iris, pupil.barrel * (turn * field), pupil.around()),
               behind = pupil.channels(),
               before = pupil.channels(-1.0F)](const float2 offset, const float4 radii, const float side = 1.0F, const float softness = 0.0F) -> float4 {
        const float4 channels = side < 0.0F ? before : behind;
        const float4 seen = radii * channels;
        const float4 covered = area * seen * seen;
        const float sign = metal::copysign(1.0F, side);
        const float aberration = pupil.aberration(side);
        const float spacing = 1.0F / metal::max(seen.a, FLT_MIN);
        const float2 at = turn * (sign * offset);
        const auto middle = [&]() __attribute__((always_inline)) {
            const float4 height = imaging_lens_pupil::height(metal::sqrt(metal::min((1.0F - hole) / covered, 1.0F)), aberration);
            return metal::max(safe_div(height * height - hole, float4(1.0F - hole), float4(1.0F)), 0.0F) * metal::select(float4(1.0F), glass(float2(0.0F), spacing), covered > 1.0F);
        };
        const auto around = [&](const float2 landed) {
            const float2 shape = outline(landed);
            const float2 across = metal::abs((safe_normalize(landed * axes) * axes) * turn);
            const float ramp = softness + (round ? 1.0F : across.x + across.y);
            const float4 color = weights(shape, seen.rgb, ramp);
            const float4 open = float4(color.rgb, metal::all(radii.rgb == radii.a) ? color.a : weights(shape, radii.a * channels.rgb, ramp).a);
            const auto gathered = [&]() __attribute__((always_inline)) {
                const float4 clipped = pupil.barrel > 0.0F ? passed(landed, seen) : float4(1.0F);
                return open * clipped * glass(landed * axes * spacing, spacing) * imaging_lens_pupil::density(safe_div(float4(shape.x), seen), aberration) / metal::max(covered, 1.0F);
            };
            return metal::any(open > 0.0F) ? gathered() : open;
        };
        const auto along = [&](const float radius) __attribute__((always_inline)) {
            const float3 point = imaging_lens_pupil::point(at * axes / metal::max(radius, FLT_MIN), outward, sign * pupil.coma, sign * pupil.astigmatism);
            return point.z * around(point.xy * radius / axes);
        };
        const auto comatic = [&] { return metal::all(seen == seen.a) ? along(seen.a) : float4(along(seen.r).r, along(seen.g).g, along(seen.b).b, along(seen.a).a); };
        return bent && metal::any(covered > 1.0F) ? comatic() : metal::all(offset == 0.0F) ? middle() : around(at);
    };
}

[[gnu::always_inline]] static inline auto lens_opening(const imaging_lens_pupil pupil, const float2 field) { return lens_opening(pupil, field, Clear_glass{}); }

// --- [ILLUMINATION]

[[gnu::always_inline]] static inline auto lens_illumination(const imaging_lens lens, const float2 pixel, const float strength) -> float {
    const float2 extent = extent_of(lens.projection);
    const float3 sight = direction(lens.projection, pixel);
    const auto arriving = [&](const float3 facing) {
        const float cosine = metal::max(metal::dot(sight, facing), 0.0F);
        return relative_illumination(cosine * cosine, strength * (1.0F - cosine * cosine));
    };
    const auto natural = [&] {
        const float sensor = arriving(float3(0.0F, 0.0F, -1.0F));
        return metal::sqrt(sensor * metal::sqrt(sensor * arriving(metal::normalize(float3(metal::tan(float2(lens.focus.tilt)), -1.0F)))));
    };
    const auto open = [&] {
        const float narrowed = imaging_lens_narrowed(lens.focus.f_number, lens.widest);
        const float shift = narrowed * lens.pupil.barrel * metal::length(lens.field(pixel, extent));
        const float around = narrowed * lens.pupil.around();
        const float met = metal::saturate(safe_div(around * around - 1.0F - shift * shift, 2.0F * shift, 1.0F));
        const auto past = [](const float at) { return metal::acos(at) - at * metal::sqrt(1.0F - at * at); };
        return met < 1.0F ? 1.0F + M_2_PI_F * (around * around * past(metal::min((met + shift) / around, 1.0F)) - past(met)) : 1.0F;
    };
    return present(sight) ? (strength > 0.0F ? natural() : 1.0F) * open() : 1.0F;
}
#endif
