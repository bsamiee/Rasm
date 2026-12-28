#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_roughness {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Standard deviation of the height") SUBJECT(relief);
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Longest distance between rises, 0 for a flat face") SUBJECT(pattern) PER_PIECE;
    float finest PARAMETER(
        parameter_unit_meter, 0.0F, 1000.0F, "Shortest distance between rises, the longest for lumps of one size and 0 for detail down to 0.1 mm, where the roughness of the substance takes over")
        SUBJECT(pattern);
    float hurst PARAMETER(
        parameter_unit_one, 0.0F, 2.0F, "Hurst exponent of the height between those distances, 0.45 for sandstone, 0.8 for broken stone, 1 for smooth swells and 2 for a melt its own tension leveled")
        USUAL(0.4F, 2.0F) SUBJECT(relief);
    float ductility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Facets with sharp kinks at 0 and flowing bends at 1") SUBJECT(relief);
    float skew PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Skewness of the height, lumps standing up from a flat ground above 0 and pits sinking into one below it") USUAL(-2.0F, 2.0F) SUBJECT(relief);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction rises run in") SUBJECT(pattern) PER_PIECE;
    float stretch PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Length of a rise in that direction over its width, alike every way up to 1") USUAL(1.0F, 20.0F) SUBJECT(pattern) PER_PIECE;
#ifdef __METAL_VERSION__
    auto active() const -> bool { return amplitude > 0.0F && wavelength > 0.0F; }

    auto operator()(const Surface_location& at, const uint seed) const -> Dual<2>;
    auto volume(const Surface_location& at, const uint seed) const -> Dual<3>;
#endif
} material_roughness;

typedef struct ROLE(field, 1.0F) SUBJECT(variation) material_patches {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face they cover") SUBJECT(pattern);
    float size PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Longest distance from one patch to the next, across their direction") USUAL(0.005F, 2.0F) SUBJECT(pattern) PER_PIECE;
    float finest PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Shortest distance between two bays of an outline, the longest for round patches of one size and 0 for a border frayed down to 0.1 mm")
        SUBJECT(pattern);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of the outline, 1 for smooth bays and 0.4 for a ragged border that breaks into islands") USUAL(0.4F, 1.0F) SUBJECT(relief);
    float border PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance over which a patch thins out at its edge, 0 for a sharp one") USUAL(0.0F, 0.05F) SUBJECT(pattern);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction patches run in") SUBJECT(pattern) PER_PIECE;
    float stretch PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Length of a patch in that direction over its width, alike every way up to 1") USUAL(1.0F, 20.0F) SUBJECT(pattern) PER_PIECE;
    uint32_t seed SEED("Draw of the patches");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location& at, const Dual<2> lean = 0.0F) const -> Dual<2>;
    auto level(const Surface_location at) const -> Dual<2>;
    auto covered(const Dual<2> level) const -> Dual<2>;

    template <typename Read>
    auto operator()(const Field_site& at, const Read) const -> Field_sample {
        return (*this)(at.location());
    }
#endif
} material_patches;

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float patch_wavelength MEANING("Wavelength of a noise over the size stated for its patches, which then rise 3.3 sizes apart") = M_SQRT2_F;
constexpr constant float patch_distance MEANING("Distance between neighboring patches of a noise over its wavelength") = 2.3F;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

static inline auto lay_axes(const float direction, const float stretch) -> metal::float3x3 {
    const float2 heading = bearing(direction);
    const float along = 1.0F / metal::max(stretch, 1.0F);
    return {float3(heading.x * along, -heading.y, 0.0F), float3(heading.y * along, heading.x, 0.0F), float3(0.0F, 0.0F, 1.0F)};
}

// --- [HEIGHT]

template <uint Octaves = shading_octaves_limit_count>
static inline auto rough(const Surface_location& at, const float3 wavelength, const float hurst, const uint seed, const float finest = finest_relief) -> Dual<2> {
    return self_affine<Octaves>(at, wavelength, hurst, seed, finest).height;
}

template <uint Octaves = shading_octaves_limit_count>
static inline auto rough_volume(const Surface_location& at, const float3 wavelength, const float hurst, const uint seed, const float finest = finest_relief) -> Dual<3> {
    return self_affine<Octaves>(placed(at), at.tile(), wavelength, hurst, finest, 0.0F, gradient_steepness, gradient_noise(seed)).height;
}

static inline auto uneven(const Surface_location& at, const float patch, const float deviation, const uint seed) -> Dual<2> {
    return deviation * patch > 0.0F ? uneven(rough(at, patch_wavelength * patch, brownian, seed), deviation) : Dual<2>(1.0F);
}

MEANING("How far a cut or torn edge lies from its line, by the standard deviation of it") static inline auto ragged_edge(const Surface_location& at, const float deviation, const uint seed)
    -> Dual<2> {
    return deviation > 0.0F ? rough(at, 2.0F * deviation, brownian, seed) * deviation : Dual<2>();
}

inline auto material_roughness::operator()(const Surface_location& at, const uint seed) const -> Dual<2> { return along(volume(at, seed), at); }

inline auto material_roughness::volume(const Surface_location& at, const uint seed) const -> Dual<3> {
    constexpr float oblique = 0.6F;
    const auto drawn = [&] {
        const auto axes = lay_axes(oblique, 1.0F) * lay_axes(direction, stretch);
        const Surface_location place = axes * at;
        const float2 shares = metal::normalize(float2(ductility, 1.0F - ductility));
        const auto noise = field_of([=](const auto octave) __attribute__((always_inline)) {
            const Dual<decltype(octave)::variables> flat;
            return (shares.x > 0.0F ? gradient_noise(seed)(octave) * shares.x : flat) + (shares.y > 0.0F ? facet_noise(seed)(octave) * shares.y : flat);
        });
        const float steepness = metal::dot(shares * shares, float2(gradient_steepness, facet_steepness));
        const auto level = self_affine<shading_octaves_limit_count>(placed(place), place.tile(), wavelength * patch_wavelength, hurst, finest * patch_wavelength, 0.0F, steepness, noise).height;
        return skewed(level, skew).pulled_back(axes) * amplitude;
    };
    return active() ? drawn() : Dual<3>();
}

static inline auto local_relief(const Surface_state& held, const float radius) -> Dual<2> {
    const auto surveyed = [&] {
        const float felt = metal::min(radius / held.surroundings.finest, 1.0F);
        const Surface_shape shape = held.shape(radius);
        const float2 broad = held.site.differential(surface_axes(held.site) * float3(shape.slope, 0.0F));
        return Dual<2>(0.5F * radius * radius * (shape.convexity.x + shape.convexity.y), (held.coat.slope - broad) * (felt * felt), metal::float2x2(0.0F), held.height.variance);
    };
    return held.surroundings.finest > 0.0F ? surveyed() : held.height;
}

MEANING("Share of a face that ink or paint laid on it meets, missing hollows deeper than its reach, and all of it at a reach of 0") static inline auto reached(const Dual<2> height, const float reach)
    -> Dual<2> {
    constexpr float yielding = 0.25F;
    const auto met = [&] { return normal_survival((height.without_unresolved_variance() + reach) * -metal::rsqrt(yielding * yielding * reach * reach + height.variance)); };
    return reach > 0.0F ? met() : Dual<2>(1.0F);
}

// --- [PATCHES]

inline auto material_patches::level(const Surface_location at) const -> Dual<2> { return rough(lay_axes(direction, stretch) * at, size, hurst, seed, finest); }

inline auto material_patches::covered(const Dual<2> level) const -> Dual<2> { return patches(level, share, change_across(border, size, hurst)); }

inline auto material_patches::operator()(const Surface_location& at, const Dual<2> lean) const -> Dual<2> { return share > 0.0F && size > 0.0F ? covered(level(at) + lean) : Dual<2>(); }

#endif
