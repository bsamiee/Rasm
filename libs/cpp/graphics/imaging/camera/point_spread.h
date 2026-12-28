#pragma once

#include "aperture.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "lens.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/random/hash.h"
#include "graphics/shading/numerics/bessel.h"
#include "graphics/shading/random/sequences.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET float airy_zero = 3.83170597F;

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

static_assert(sizeof(Spread_block) == 16U && sizeof(Eye_spread) == 20U && sizeof(Defocus_spread) == 80U && sizeof(Diffraction_spread) == 120U);
static_assert(__builtin_offsetof(Defocus_spread, radii) == 64U && __builtin_offsetof(Diffraction_spread, radius) == 40U && __builtin_offsetof(Diffraction_spread, gamut) == 48U);

#ifdef __METAL_VERSION__

struct Aperture_edge {
    float2 segment;
    float2 middle;
};

struct Diffraction_aperture {
    Iris_boundary boundary;
    float horizontal_scale;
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
        const uint count = boundary.sector == 0.0F ? 0U : blades * (spread.iris.roundness > 0.0F ? curved_segments_per_blade() : 1U);
        return {boundary, horizontal_scale, count, 1U + uint(blades % 2U == 0U)};
    }

    auto edge(const uint index) const -> Aperture_edge {
        const auto corner = [&](const uint at) {
            const float angle = boundary.phase + math_tau * float(at) / float(count);
            return bearing(angle) * boundary(angle) * float2(horizontal_scale, 1.0F);
        };
        const float2 from = corner(index);
        const float2 to = corner(index + 1U);
        return {to - from, 0.5F * (to + from)};
    }
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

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

inline auto diffraction_intensity(const constant Diffraction_spread& spread, const float2 offset, const Diffraction_aperture pupil, const threadgroup Aperture_edge* edges) -> float4 {
    const metal_spectral_quadrature range = visible_light;
    const float scale = airy_zero / spread.radius;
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
    const bool use_airy_integral = center && pupil.count == 0U && obstruction == 0.0F && scale * pupil.boundary.scale > 1.0F;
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
    const auto power = [&](const float4 frequency, const metal::float2x4 axes) {
        const float4 across = frequency * axes[0];
        const float4 down = frequency * axes[1];
        const Phasor whole = amplitude(across, down);
        const Phasor open = obstruction > 0.0F ? whole - amplitude(obstruction * across, obstruction * down) * (obstruction * obstruction) : whole;
        const float4 energy = metal::select(open.power(), float4(area * area), across * across + down * down < metal::sqrt(FLT_EPSILON));
        return energy * frequency * frequency / (math_tau * math_tau * area);
    };
    const auto monochromatic_pixel_energy = [&] {
        const float4 steps = (0.5F * metal::rsqrt(3.0F)) * float4(-1.0F, 1.0F, -1.0F, 1.0F);
        const float4 energy = power(float4(scale), metal::float2x4(offset.x + steps, offset.y + steps.xxyy));
        return metal::dot(energy, float4(0.25F));
    };
    const auto spectral_intensity = [&] {
        const Sample_sequence places = sample_sequence(uint2(0U), 0U, 0U, range.count);
        const auto light = [&](const Wavelengths at) {
            const uint4 index = uint4(metal::max((at.length - range.shortest) / at.spacing, 0.0F));
            const auto subpixel_position = [&](const int lane) { return offset + places(index[lane]).square - 0.5F; };
            const float4 frequency = scale / metal::mix(float4(1.0F), at.length / photopic_wavelength, spread.dispersion);
            return use_airy_integral ? float4(airy_pixel_energy(frequency.x), airy_pixel_energy(frequency.y), airy_pixel_energy(frequency.z), airy_pixel_energy(frequency.w))
                                     : power(frequency, metal::transpose(metal::float4x2(subpixel_position(0), subpixel_position(1), subpixel_position(2), subpixel_position(3))));
        };
        return observed(range, illuminant_d65, light).reflectance(spread.gamut);
    };
    const auto monochrome = [&] { return float3(use_airy_integral ? airy_pixel_energy(scale) : monochromatic_pixel_energy()); };
    return float4(area <= 0.0F ? float3(0.0F) : spread.dispersion == 0.0F ? monochrome() : spectral_intensity(), float(center));
}
#endif
