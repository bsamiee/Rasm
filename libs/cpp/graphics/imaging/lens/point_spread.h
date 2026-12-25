#pragma once

#include "lens.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { pupil_edge_limit = 128, pupil_wavelengths = 16 };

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
    Lens_pupil pupil;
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
constexpr constant float eye_core_degrees = 0.02F;
constexpr constant float2 eye_core(0.384F, 2.61E+6F);
constexpr constant metal::float2x2 eye_scatter(float2(0.478F, 20.91F), float2(0.138F, 72.37F));

static inline auto spread_center(const Spread_block block) -> int2 { return int2(block.width, block.height) / 2; }

// --- [EYE]

static inline auto gaussian_mass(const float2 offset, const float step) -> float2 {
    const auto tail = [](const float2 t) {
        const float2 x = 1.0F / metal::fma(0.3275911F, t, 1.0F);
        return ((((1.061405429F * x - 1.453152027F) * x + 1.421413741F) * x - 0.284496736F) * x + 0.254829592F) * x * metal::exp(-t * t);
    };
    const float2 center = step * metal::abs(offset);
    const float2 upper = tail(center + 0.5F * step);
    const float2 mass = metal::select(tail(metal::max(center - 0.5F * step, 0.0F)) - upper, 2.0F * (1.0F - upper), offset == 0.0F) * (0.5F * metal::sqrt(M_PI_F) / step);
    return step > metal::sqrt(FLT_EPSILON) ? metal::max(mass, 0.0F) : metal::exp(-center * center);
}

inline auto Eye_spread::operator()(const float2 offset) const -> float4 {
    const auto scatter = [&](const float2 at) {
        const float inverse = 1.0F / (degrees_per_pixel * metal::length(at) + eye_core_degrees);
        return metal::dot(float2(eye_scatter[0].x * eye_scatter[0].y * inverse, eye_scatter[1].x * eye_scatter[1].y), float2(inverse * inverse));
    };
    const float node = 0.5F * metal::rsqrt(3.0F);
    const auto halo = [&](const auto... corner) { return (... + scatter(offset + node * (2.0F * float2(corner & 1, corner >> 1) - 1.0F))) / float(sizeof...(corner)); };
    const float2 core = gaussian_mass(offset, degrees_per_pixel / eye_core_degrees);
    return float4(eye_core.x * eye_core.y * core.x * core.y + halo(0, 1, 2, 3));
}

// --- [OPENING]

inline auto Defocus_spread::operator()(const float2 offset) const -> float4 {
    return iris_pixel(pupil.iris, iris_radii(1.0F, metal::clamp(pupil.axial_color, -1.0F, 1.0F)), float4(radii), offset);
}

struct Pupil_transform {
    Iris_boundary boundary;
    float squeeze;
    float obstruction;
    float area;
    uint edges;

    static auto of(const metal_iris_parameters iris, const float farthest) -> Pupil_transform {
        const uint blades = uint(metal::clamp(iris.blades, 3, int(pupil_edge_limit)));
        const uint wanted = uint(metal::ceil(M_PI_F * metal::sqrt(farthest)));
        const uint each_blade = iris.roundness > 0.0F ? metal::clamp((wanted + blades - 1U) / blades, 1U, metal::max(uint(pupil_edge_limit) / blades, 1U)) : 1U;
        return {iris_radius(iris), iris.squeeze, metal::saturate(iris.obstruction), iris_area(iris), blades * each_blade};
    }

    auto corner(const uint index) const -> float2 {
        const float angle = boundary.phase + math_tau * float(index) / float(edges);
        return bearing(angle) * boundary(angle) * float2(1.0F / squeeze, 1.0F);
    }

    auto amplitude(const float4 across, const float4 down) const -> Phasor {
        struct Outline {
            Phasor sum;
            float2 corner;
        };
        return fold(Steps<uint(pupil_edge_limit)>(edges), Outline{Phasor(), corner(0U)}, [&](const uint index, const Outline held) {
            const float2 next = corner(index + 1U);
            const float2 edge = next - held.corner;
            const float2 middle = 0.5F * (next + held.corner);
            const float4 swept = 0.5F * (across * edge.x + down * edge.y);
            const float4 slit = metal::select(metal::sin(swept) / swept, float4(1.0F), metal::abs(swept) < metal::sqrt(FLT_EPSILON));
            return Outline{held.sum + Phasor::turned((across * middle.x + down * middle.y) / -math_tau) * (slit * (across * edge.y - down * edge.x)), next};
        }).sum * (1.0F / (across * across + down * down));
    }

    auto energy(const float4 across, const float4 down) const -> float4 {
        const auto hollow = [&] { return amplitude(across, down) - amplitude(obstruction * across, obstruction * down) * (obstruction * obstruction); };
        const float4 light = (obstruction > 0.0F ? hollow() : amplitude(across, down)).power();
        return metal::select(light, float4(area * area), across * across + down * down < metal::sqrt(FLT_EPSILON));
    }
};

inline auto Diffraction_spread::operator()(const float2 offset) const -> float4 {
    const metal_spectral_quadrature range = visible_light;
    const float scale = airy_zero / radius;
    const float farthest = scale * photopic_wavelength / range.shortest * 0.5F * metal::length(float2(block.width, block.height));
    const Pupil_transform pupil = Pupil_transform::of(iris, farthest);
    const Sample_sequence places = sample_sequence(uint2(0U), 0U, 0U, pupil_wavelengths);
    const auto light = [&](const Wavelengths at) -> float4 {
        const uint4 index = uint4(metal::max((at.length - range.shortest) / at.spacing, 0.0F));
        const auto placed = [&](const int lane) { return offset + places(index[lane]).square - 0.5F; };
        const metal::float4x2 place(placed(0), placed(1), placed(2), placed(3));
        const metal::float2x4 axes = metal::transpose(place);
        const float4 frequency = scale / metal::mix(float4(1.0F), at.length / photopic_wavelength, dispersion);
        return pupil.energy(frequency * axes[0], frequency * axes[1]) * frequency * frequency / (math_tau * math_tau * pupil.area);
    };
    const metal_daylight white = illuminant_d65;
    return float4(observed(range, white, light).reflectance(gamut), float(metal::all(offset == 0.0F)));
}
#endif
