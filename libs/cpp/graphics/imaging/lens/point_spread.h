#pragma once

#include "lens.h"
#include "../../shading/aperture.h"
#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../../shading/spectra.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { pupil_edge_limit = 128 };

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define SPREAD auto operator()(float2 offset) const -> float4;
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
    SPREAD
} Diffraction_spread;

static_assert(sizeof(Spread_block) == 16U && sizeof(Eye_spread) == 20U && sizeof(Defocus_spread) == 72U && sizeof(Diffraction_spread) == 120U);
static_assert(__builtin_offsetof(Defocus_spread, radii) == 56U && __builtin_offsetof(Diffraction_spread, radius) == 40U && __builtin_offsetof(Diffraction_spread, gamut) == 48U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
#include "../../shading/random/sequences.h"

constexpr constant float airy_zero = 3.83170597F;
constexpr constant float erfc_rate = 0.3275911F;
constexpr constant float erfc_terms[] = {1.061405429F, -1.453152027F, 1.421413741F, -0.284496736F, 0.254829592F};
constexpr constant float eye_core_degrees = 0.02F;
constexpr constant float eye_core = 0.384F * 2.61E+6F;
constexpr constant float2 eye_scatter(0.478F * 20.91F, 0.138F * 72.37F);

static inline auto spread_center(const Spread_block block) -> int2 { return int2(block.width, block.height) / 2; }

// --- [EYE]

static inline auto gaussian_mass(const float2 offset, const float step) -> float2 {
    const auto tail = [](const float2 t) {
        const float2 x = 1.0F / metal::fma(erfc_rate, t, 1.0F);
        return metal::exp(-t * t) * fold(Steps<sizeof(erfc_terms) / sizeof(float)>(), float2(0.0F), [&](const uint term, const float2 sum) { return (sum + erfc_terms[term]) * x; });
    };
    const float2 center = step * metal::abs(offset);
    const float2 upper = tail(center + 0.5F * step);
    const float2 mass = metal::select(tail(metal::max(center - 0.5F * step, 0.0F)) - upper, 2.0F * (1.0F - upper), offset == 0.0F) * (0.5F * metal::sqrt(M_PI_F) / step);
    return step > metal::sqrt(FLT_EPSILON) ? metal::max(mass, 0.0F) : metal::exp(-center * center);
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

// --- [OPENING]

inline auto Defocus_spread::operator()(const float2 offset) const -> float4 {
    const float4 channels = pupil.channels();
    const float4 landed = safe_div(float4(iris_outline(pupil.iris)(offset).x), float4(radii) * channels);
    return iris_pixel(pupil.iris, channels.rgb, float4(radii), offset) * spherical_density(landed, pupil.aberration());
}

inline auto Diffraction_spread::operator()(const float2 offset) const -> float4 {
    const metal_spectral_quadrature range = visible_light;
    const float scale = airy_zero / radius;
    const float farthest = scale * photopic_wavelength / range.shortest * 0.5F * metal::length(float2(block.width, block.height));
    const Iris_boundary boundary = iris_radius(iris);
    const uint blades = uint(metal::clamp(iris.blades, 3, int(pupil_edge_limit)));
    const uint bends = iris.roundness > 0.0F ? uint(metal::ceil(M_PI_F * metal::sqrt(farthest) / float(blades))) : 1U;
    const uint edges = blades * metal::clamp(bends, 1U, uint(pupil_edge_limit) / blades);
    const uint sides = 1U + uint(blades % 2U == 0U);
    const auto corner = [&](const uint index) {
        const float angle = boundary.phase + math_tau * float(index) / float(edges);
        return bearing(angle) * boundary(angle) * float2(1.0F / iris.squeeze, 1.0F);
    };
    const auto amplitude = [&](const float4 across, const float4 down) {
        struct Outline {
            Phasor sum;
            float2 corner;
        };
        const Phasor outline = fold(Steps<uint(pupil_edge_limit)>(edges / sides), Outline{Phasor(), corner(0U)}, [&](const uint index, const Outline held) {
            const float2 next = corner(index + 1U);
            const float2 edge = next - held.corner;
            const float2 middle = 0.5F * (next + held.corner);
            const float4 swept = 0.5F * (across * edge.x + down * edge.y);
            const float4 slit = metal::select(metal::sin(swept) / swept, float4(1.0F), metal::abs(swept) < metal::sqrt(FLT_EPSILON));
            return Outline{held.sum + Phasor::turned((across * middle.x + down * middle.y) / -math_tau) * (slit * (across * edge.y - down * edge.x)), next};
        }).sum;
        return Phasor(sides == 1U ? outline.real : float4(0.0F), float(sides) * outline.imaginary) * (1.0F / (across * across + down * down));
    };
    const Sample_sequence places = sample_sequence(uint2(0U), 0U, 0U, range.count);
    const float area = iris_area(iris);
    const float hole = metal::saturate(iris.obstruction);
    const auto light = [&](const Wavelengths at) -> float4 {
        const uint4 index = uint4(metal::max((at.length - range.shortest) / at.spacing, 0.0F));
        const auto placed = [&](const int lane) { return offset + places(index[lane]).square - 0.5F; };
        const metal::float2x4 axes = metal::transpose(metal::float4x2(placed(0), placed(1), placed(2), placed(3)));
        const float4 frequency = scale / metal::mix(float4(1.0F), at.length / photopic_wavelength, dispersion);
        const float4 across = frequency * axes[0];
        const float4 down = frequency * axes[1];
        const Phasor whole = amplitude(across, down);
        const Phasor open = hole > 0.0F ? whole - amplitude(hole * across, hole * down) * (hole * hole) : whole;
        return metal::select(open.power(), float4(area * area), across * across + down * down < metal::sqrt(FLT_EPSILON)) * frequency * frequency / (math_tau * math_tau * area);
    };
    const metal_daylight white = illuminant_d65;
    return float4(observed(range, white, light).reflectance(gamut), float(metal::all(offset == 0.0F)));
}
#endif
