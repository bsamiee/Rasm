#pragma once

#include "aperture.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "lens.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET float airy_zero = 3.83170597F;

enum { imaging_diffraction_pupil_limit = 4096, imaging_diffraction_ray_limit = 64, imaging_diffraction_tap_limit = 256 };

#ifdef __METAL_VERSION__
constexpr constant float eye_core_degrees = 0.02F;
constexpr constant float eye_core = 0.384F * 2.61e+6F;
constexpr constant float2 eye_scatter(0.478F * 20.91F, 0.138F * 72.37F);
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define SPREAD auto operator()(float2 offset) const->float4;
#else
#define SPREAD
#endif

typedef struct Spread_block {
    int32_t width MEANING("Pixels the whole spread is wide");
    int32_t height MEANING("Pixels the whole spread is high");
    int32_t left MEANING("Column of the spread at which this texture starts");
    int32_t top MEANING("Row of the spread at which this texture starts");
} Spread_block;

typedef struct Eye_spread {
    Spread_block block;
    float degrees_per_pixel MEANING("Angle one pixel spans to the eye");
    SPREAD
} Eye_spread;

typedef struct Defocus_spread {
    Spread_block block;
    Lens_pupil pupil MEANING("Opening seen from the middle of the picture, where barrel and swirl change nothing");
    packed_float4 radii MEANING("Blur of red, green, blue and alpha in pixels");
    SPREAD
} Defocus_spread;

typedef struct Diffraction_spread {
    Spread_block block;
    metal_iris_parameters iris;
    float radius MEANING("Pixels from the middle to the first dark ring of an equally wide round opening, at 0.55 um");
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Growth of the spread with wavelength, 1 as in nature and 0 for a colorless star");
    metal_working_gamut gamut;
} Diffraction_spread;

typedef enum __attribute__((enum_extensibility(closed))) imaging_diffraction_role : uint32_t {
    imaging_diffraction_role_aperture MEANING("Picture hung in the opening, by whose mean light passes: a cut shape, eyelashes, scratches"),
    imaging_diffraction_role_pupil MEANING("Waves each point of the opening lets through, in red, and their power, in blue"),
    imaging_diffraction_role_picture MEANING("Where the light of one point lands, in red, green and blue, around column width / 2 and row height / 2")
} imaging_diffraction_role;

typedef struct imaging_diffraction {
    metal_iris_parameters iris;
    Lens_glass glass MEANING("What stands in the opening beside the blades. A ring, a grain of dust and a soft edge each bend light their own way");
    float radius PARAMETER(parameter_unit_pixel, 0.0F, 65536.0F, "Distance from the middle to the first dark ring of an equally wide round opening, at 0.55 um") USUAL(0.5F, 16.0F);
    float dispersion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Growth of the spread with wavelength, 1 as in nature and 0 for a colorless star");
    metal_working_gamut gamut;
#ifdef __METAL_VERSION__
    auto narrowest() const -> float;
#endif
} imaging_diffraction;

typedef struct imaging_diffraction_axis {
    float spacing MEANING("Pixels of the spread from one row of the result to the next");
    float middle MEANING("Row of the result where the spread has its middle");
    float squeeze MEANING("Size of the opening down its texture over its size along the lines this pass sums");
} imaging_diffraction_axis;

typedef struct imaging_diffraction_view {
    uint32_t rays MEANING("Directions the light leaves in");
    uint32_t taps MEANING("Steps along each of them");
    float threshold PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light at which a highlight starts to spread, 0 for all of it") USUAL(0.0F, 4.0F);
} imaging_diffraction_view;

static_assert(sizeof(imaging_diffraction_axis) == 12U && sizeof(imaging_diffraction_view) == 12U && __builtin_offsetof(imaging_diffraction, glass) == 36U
              && __builtin_offsetof(imaging_diffraction, radius) == 72U);
static_assert(sizeof(Spread_block) == 16U && sizeof(Eye_spread) == 20U && sizeof(Defocus_spread) == 92U && sizeof(Diffraction_spread) == 132U);
static_assert(__builtin_offsetof(Defocus_spread, radii) == 76U && __builtin_offsetof(Diffraction_spread, radius) == 52U && __builtin_offsetof(Diffraction_spread, gamut) == 60U);

#ifdef __METAL_VERSION__

struct Aperture_edge {
    float2 segment;
    float2 middle;
};

struct Diffraction_aperture {
    Iris_boundary boundary;
    float horizontal_scale;
    uint blades;
    uint count;
    uint symmetry_order;

    static auto of(const Diffraction_spread spread) -> Diffraction_aperture {
        const Iris_boundary boundary = iris_radius(spread.iris);
        const float horizontal_scale = 1.0F / spread.iris.squeeze;
        const uint blades = metal::min(uint(metal::max(spread.iris.blades, 3)), uint(iris_most_blades));
        const auto curved_segments_per_blade = [&] {
            const float2 corner = 0.5F * float2(horizontal_scale * float(spread.block.width), float(spread.block.height));
            const float shortest = metal::mix(photopic_wavelength, visible_light.shortest, spread.dispersion);
            const float phase = airy_zero * spread.iris.circumradius * metal::length(corner) * photopic_wavelength / (spread.radius * shortest);
            return uint(metal::clamp(metal::ceil(M_PI_F * metal::sqrt(phase) / float(blades)), 1.0F, float(uint(iris_most_blades) / blades)));
        };
        const uint count = boundary.sector == 0.0F ? 0U : blades * (spread.iris.roundness != 0.0F ? curved_segments_per_blade() : 1U);
        return {boundary, horizontal_scale, blades, count, 1U + uint(blades % 2U == 0U && boundary.nearby == 0)};
    }

    auto edge(const uint index) const -> Aperture_edge {
        const auto corner = [&](const uint at) {
            const auto uneven = [&] {
                const uint parts = count / blades;
                const int blade = int(at / parts);
                const float angle = metal::mix(boundary.corner(blade), boundary.corner(blade + 1), float(at % parts) / float(parts));
                return boundary.reach(angle, blade) * bearing(angle);
            };
            const auto even = [&] {
                const float angle = boundary.phase + math_tau * float(at) / float(count);
                return boundary(angle) * bearing(angle);
            };
            return (boundary.nearby > 0 ? uneven() : even()) * float2(horizontal_scale, 1.0F);
        };
        const float2 from = corner(index);
        const float2 to = corner(index + 1U);
        return {to - from, 0.5F * (to + from)};
    }
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELATIONS]

MEANING("Distance to the first dark ring in pixels, for a picture of this height") static inline float imaging_diffraction_radius(const Lens_focus focus, const float height) {
    return 0.55e-6F * airy_zero / 3.14159265F * focus.f_number / (1.0F - focus.focal_length / focus.distance) * height / focus.sensor_height;
}

MEANING("The star of a lens closed by so many stops, below 0 for one opened. Its spikes grow with the rings. The dust stays where it lies, so it covers more of a smaller opening")

static inline imaging_diffraction imaging_diffraction_stopped(imaging_diffraction star, const float stops) {
    const float narrowed = __builtin_powf(2.0F, 0.5F * stops);
    star.radius *= narrowed;
    star.glass.speck *= narrowed;
    return star;
}

#ifdef __METAL_VERSION__

static inline auto point_spread_center(const Spread_block block) -> int2 { return int2(block.width, block.height) / 2; }

// --- [EYE]

static inline auto gaussian_mass(const float2 offset, const float step) -> float2 {
    const float2 center = step * metal::abs(offset);
    const auto integrated = [&] {
        const float2 before = normal_survival(M_SQRT2_F * (center - 0.5F * step));
        const float2 after = normal_survival(M_SQRT2_F * (center + 0.5F * step));
        return metal::max(before - after, 0.0F) * (metal::sqrt(M_PI_F) / step);
    };
    return step > metal::sqrt(FLT_EPSILON) ? integrated() : metal::exp(-center * center);
}

inline auto Eye_spread::operator()(const float2 offset) const -> float4 {
    const auto scatter = [&](const float2 at) {
        const float inverse = 1.0F / (degrees_per_pixel * metal::length(at) + eye_core_degrees);
        return inverse * inverse * (eye_scatter.x * inverse + eye_scatter.y);
    };
    const auto middle = [&] {
        const float reach = 0.5F * M_2_SQRTPI_F * degrees_per_pixel;
        const float outer = reach + eye_core_degrees;
        return eye_scatter.x / (eye_core_degrees * outer * outer) + 2.0F * eye_scatter.y * (metal::log(outer / eye_core_degrees) - reach / outer) / (reach * reach);
    };
    const float2 core = gaussian_mass(offset, degrees_per_pixel / eye_core_degrees);
    const bool central = metal::all(offset == 0.0F) && degrees_per_pixel > metal::sqrt(FLT_EPSILON);
    return float4(eye_core * core.x * core.y + (central ? middle() : box_average(scatter, offset, float2(1.0F))));
}

// --- [DEFOCUS]

inline auto Defocus_spread::operator()(const float2 offset) const -> float4 {
    const float4 channels = pupil.channels();
    const float4 radial_position = safe_div(float4(iris_outline(pupil.iris)(offset).x), float4(radii) * channels);
    return iris_pixel(pupil.iris, channels.rgb, float4(radii), offset) * spherical_density(radial_position, pupil.aberration());
}

// --- [DIFFRACTION]

template <typename Power>
[[gnu::always_inline]] static inline auto diffracted_energy(const float radius, const float dispersion, const metal_working_gamut gamut, const float2 offset, const Power power) -> float3 {
    const metal_spectral_quadrature range = visible_light;
    const float scale = airy_zero / radius;
    const auto monochrome = [&] {
        const float4 steps = (0.5F * metal::rsqrt(3.0F)) * float4(-1.0F, 1.0F, -1.0F, 1.0F);
        return float3(metal::dot(power(float4(scale), metal::float2x4(offset.x + steps, offset.y + steps.xxyy)), float4(0.25F)));
    };
    const auto spectral = [&] {
        const Sample_sequence places = sample_sequence(uint2(0U), 0U, 0U, range.count);
        const auto light = [&](const Wavelengths at) {
            const uint4 index = uint4(metal::max((at.length - range.shortest) / at.spacing, 0.0F));
            const auto subpixel_position = [&](const int lane) { return offset + places(index[lane]).square - 0.5F; };
            const float4 frequency = scale / metal::mix(float4(1.0F), at.length / photopic_wavelength, dispersion);
            return power(frequency, metal::transpose(metal::float4x2(subpixel_position(0), subpixel_position(1), subpixel_position(2), subpixel_position(3))));
        };
        return observed(range, illuminant_d65, light).reflectance(gamut);
    };
    return dispersion == 0.0F ? monochrome() : spectral();
}

[[gnu::always_inline]] static inline auto diffraction_intensity(const Diffraction_spread spread, const float2 offset, const Diffraction_aperture pupil, const threadgroup Aperture_edge* edges)
    -> float4 {
    const auto amplitude = [&](const float4 across, const float4 down) {
        const auto disk = [&] {
            const float4 x = across * pupil.horizontal_scale;
            const float4 radius = pupil.boundary.scale * metal::sqrt(x * x + down * down);
            const auto jinc = [](const float r) { return safe_div(2.0F * bessel<1U>(r), r, 1.0F); };
            const float area = M_PI_F * pupil.boundary.scale * pupil.boundary.scale * pupil.horizontal_scale;
            return Phasor(area * float4(jinc(radius.x), jinc(radius.y), jinc(radius.z), jinc(radius.w)));
        };
        const auto contour = [&](const Aperture_edge edge) {
            const float4 half_phase_span = 0.5F * (across * edge.segment.x + down * edge.segment.y);
            const float4 sinc = safe_div(metal::sin(half_phase_span), half_phase_span, float4(1.0F));
            const float4 phase = -(across * edge.middle.x + down * edge.middle.y);
            return metal::float2x4(phase, sinc * (across * edge.segment.y - down * edge.segment.x));
        };
        const auto symmetric_contour = [&] {
            const float4 sum = fold(Steps<uint(iris_most_blades) / 2U>(pupil.count / 2U), float4(0.0F), [&](const uint index, const float4 held) {
                const auto edge = contour(edges[index]);
                return metal::fma(edge[1], metal::sin(edge[0]), held);
            });
            return Phasor(float4(0.0F), 2.0F * sum);
        };
        const auto asymmetric_contour = [&] {
            return fold(Steps<uint(iris_most_blades)>(pupil.count), Phasor(), [&](const uint index, const Phasor held) {
                const auto edge = contour(edges[index]);
                return held + Phasor::turned(edge[0] / math_tau) * edge[1];
            });
        };
        return pupil.count == 0U ? disk() : (pupil.symmetry_order == 2U ? symmetric_contour() : asymmetric_contour()) * safe_div(float4(1.0F), across * across + down * down);
    };
    const float area = iris_area(spread.iris);
    const float obstruction = metal::saturate(spread.iris.obstruction);
    const bool center = metal::all(offset == 0.0F);
    const auto airy_pixel_energy = [&](const float frequency) {
        const float2 sides = 0.5F * frequency * pupil.boundary.scale * float2(pupil.horizontal_scale, 1.0F);
        const float2 angles = metal::precise::atan2(sides.yx, sides);
        const auto sector = [](const float width, const float angle) {
            const float2 rays = 0.5F * angle * (1.0F + metal::rsqrt(3.0F) * float2(-1.0F, 1.0F));
            const auto energy = [](const float r) { return metal::saturate(1.0F - metal::length_squared(float2(bessel<0U>(r), bessel<1U>(r)))); };
            return M_1_PI_F * angle * (energy(width / metal::cos(rays.x)) + energy(width / metal::cos(rays.y)));
        };
        return sector(sides.x, angles.x) + sector(sides.y, angles.y);
    };
    const auto wave_power = [&](const float4 frequency, const metal::float2x4 axes) {
        const float4 across = frequency * axes[0];
        const float4 down = frequency * axes[1];
        const Phasor whole = amplitude(across, down);
        const Phasor open = obstruction > 0.0F ? whole - amplitude(obstruction * across, obstruction * down) * (obstruction * obstruction) : whole;
        const float4 energy = metal::select(open.power(), float4(area * area), across * across + down * down < metal::sqrt(FLT_EPSILON));
        return energy * frequency * frequency / (math_tau * math_tau * area);
    };
    const bool whole_pixel = center && pupil.count == 0U && obstruction == 0.0F && airy_zero / spread.radius * pupil.boundary.scale > 1.0F;
    const auto power = [&](const float4 frequency, const metal::float2x4 axes) {
        return whole_pixel ? float4(airy_pixel_energy(frequency.x), airy_pixel_energy(frequency.y), airy_pixel_energy(frequency.z), airy_pixel_energy(frequency.w)) : wave_power(frequency, axes);
    };
    return float4(area > 0.0F ? diffracted_energy(spread.radius, spread.dispersion, spread.gamut, offset, power) : float3(0.0F), float(center));
}

inline auto imaging_diffraction::narrowest() const -> float { return radius * metal::mix(1.0F, visible_light.shortest / photopic_wavelength, dispersion); }

[[gnu::always_inline]] static inline auto diffraction_intensity(const imaging_diffraction record, const float2 offset, const metal::texture2d<float, metal::access::sample> waves, const uint2 extent)
    -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
    const float narrowest = airy_zero / record.narrowest();
    const float side = 2.0F * record.iris.circumradius / math_tau;
    const float2 middle = float2(extent / 2U) + 0.5F;
    const auto power = [&](const float4 frequency, const metal::float2x4 axes) {
        const float4 closer = frequency / narrowest;
        const auto seen = [&](const int lane) {
            const float3 wave = waves.sample(linear, (middle + closer[lane] * float2(axes[0][lane], axes[1][lane])) / float2(extent)).xyz;
            return safe_div(metal::length_squared(wave.xy), wave.z);
        };
        return float4(seen(0), seen(1), seen(2), seen(3)) * frequency * frequency * (side * side / record.iris.squeeze);
    };
    return float4(diffracted_energy(record.radius, record.dispersion, record.gamut, offset, power), float(metal::all(offset == 0.0F)));
}

// --- [VIEWS]

template <typename Tap>
[[gnu::always_inline]] static inline auto diffracted(const imaging_diffraction_view view, const float2 position, const device float4* const profile, const Tap tap) -> float4 {
    const float4 center = tap(position);
    const auto exposed = [&](const float4 light) { return bright_light(light.rgb, view.threshold * light.a, 0.0F); };
    const float3 direct = exposed(center);
    const auto starred = [&] {
        const float3 gained = fold(Steps<uint(imaging_diffraction_ray_limit)>(view.rays), float3(0.0F), [&](const uint ray, const float3 total) {
            const float2 way = profile[view.taps + ray].xy;
            return fold(Steps<uint(imaging_diffraction_tap_limit)>(view.taps), total, [&](const uint step, const float3 sum) {
                const float4 energy = profile[step];
                return metal::fma(exposed(tap(position + energy.w * way)) - direct, energy.rgb, sum);
            });
        });
        return float4(center.a > 0.0F ? center.rgb + gained : float3(0.0F), center.a);
    };
    return view.taps > 0U && view.rays > 0U ? starred() : center;
}
#endif

#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [PLANS]

[[gnu::nothrow]] MEANING("Passes that draw the star a point becomes as its light bends around the edge of the opening and all that stands in it, as the spread of a convolution") size_t
    imaging_diffraction_plan(const imaging_diffraction* diffraction, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#endif
