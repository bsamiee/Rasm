#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/sample.h"
#include "graphics/shading/fields/site.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_roughness {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Standard deviation of the height") SUBJECT(relief);
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Longest distance between rises, 0 for a flat face") SUBJECT(pattern);
    float finest PARAMETER(
        parameter_unit_meter, 0.0F, 1000.0F, "Shortest distance between rises, the longest for lumps of one size and 0 for detail down to 0.1 mm, where the roughness of the substance takes over")
        SUBJECT(pattern);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of the height between those distances, 0.8 for broken stone, 0.45 for sandstone and 1 for smooth swells") USUAL(0.4F, 1.0F)
        SUBJECT(relief);
    float ductility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Facets with sharp kinks at 0 and flowing bends at 1") SUBJECT(relief);
    float skew PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Skewness of the height, lumps standing up from a flat ground above 0 and pits sinking into one below it") USUAL(-2.0F, 2.0F) SUBJECT(relief);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction rises run in") SUBJECT(pattern);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Length of a rise in that direction over its width, alike every way up to 1") USUAL(1.0F, 20.0F) SUBJECT(pattern);
#ifdef __METAL_VERSION__
    auto active() const -> bool { return amplitude > 0.0F && wavelength > 0.0F; }

    auto operator()(const Surface_location at, const uint seed, const metal::float3x3 bend = metal::float3x3(0.0F)) const -> Dual<2>;
    auto volume(const Surface_location at, const uint seed, const float3 origin = 0.0F) const -> Dual<3>;

    template <uint Octaves = 12U>
    auto fields(const Surface_location at, const uint seed, const metal::float3x3 bend = metal::float3x3(0.0F), const float smoothing = 0.0F, const float3 origin = 0.0F) const -> Self_affine_fields;
#endif
} material_roughness;

typedef struct ROLE(field, 1.0F) material_patches {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face they cover") SUBJECT(pattern);
    float size PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Longest distance from one patch to the next, across their direction") USUAL(0.005F, 2.0F) SUBJECT(pattern);
    float finest PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Shortest distance between two bays of an outline, the longest for round patches of one size and 0 for a border frayed down to 0.1 mm")
        SUBJECT(pattern);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of the outline, 1 for smooth bays and 0.4 for a ragged border that breaks into islands") USUAL(0.4F, 1.0F) SUBJECT(relief);
    float border PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance over which a patch thins out at its edge, 0 for a sharp one") USUAL(0.0F, 0.05F) SUBJECT(pattern);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction patches run in") SUBJECT(pattern);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Length of a patch in that direction over its width, alike every way up to 1") USUAL(1.0F, 20.0F) SUBJECT(pattern);
    uint32_t seed SEED("Draw of the patches");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const Dual<2> lean = 0.0F, const metal::float3x3 bend = metal::float3x3(0.0F)) const -> Dual<2>;

    template <typename Read>
    auto operator()(const Field_site at, const Read) const -> Field_sample {
        return (*this)(at.location());
    }
#endif
} material_patches;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

static inline auto lay_axes(const float direction, const float stretch) -> metal::float3x3 {
    const float2 heading = bearing(direction);
    const float along = 1.0F / metal::max(stretch, 1.0F);
    return {float3(heading.x * along, -heading.y, 0.0F), float3(heading.y * along, heading.x, 0.0F), float3(0.0F, 0.0F, 1.0F)};
}

static inline auto bent_point(const Surface_location at, const metal::float3x3 bend = metal::float3x3(0.0F)) -> Dual_vector<3, 2> {
    return Dual_vector<3, 2>::made([&](const int axis) {
        const metal::float2x2 curvature(bend[0][axis], bend[1][axis], bend[1][axis], bend[2][axis]);
        return Dual<2>(at.point[axis], float2(at.dx[axis], at.dy[axis]), curvature);
    });
}

// --- [HEIGHT]

template <uint Octaves = metal_octaves_limit_count>
static inline auto rough(const Surface_location at, const float3 wavelength, const float hurst, const uint seed, const float finest = finest_relief, const metal::float3x3 bend = metal::float3x3(0.0F))
    -> Dual<2> {
    return self_affine<Octaves>(bent_point(at, bend), wavelength, hurst, seed, finest).height;
}

template <uint Octaves>
inline auto material_roughness::fields(const Surface_location at, const uint seed, const metal::float3x3 bend, const float smoothing, const float3 origin) const -> Self_affine_fields {
    const auto axes = lay_axes(direction, stretch);
    return self_affine_fields<Octaves>(axes * at, axes * bend, wavelength, hurst, ductility, seed, metal::max(finest, finest_relief), smoothing, axes * origin);
}

inline auto material_roughness::operator()(const Surface_location at, const uint seed, const metal::float3x3 bend) const -> Dual<2> {
    return active() ? skewed(fields(at, seed, bend)[0], skew) * amplitude : Dual<2>();
}

inline auto material_roughness::volume(const Surface_location at, const uint seed, const float3 origin) const -> Dual<3> {
    return active() ? skewed(fields(at, seed, metal::float3x3(0.0F), 0.0F, origin).volume(0), skew).pulled_back(lay_axes(direction, stretch)) * amplitude : Dual<3>();
}

// --- [PATCHES]

inline auto material_patches::operator()(const Surface_location at, const Dual<2> lean, const metal::float3x3 bend) const -> Dual<2> {
    const auto covered = [&] {
        const auto axes = lay_axes(direction, stretch);
        const Dual<2> field = rough(axes * at, size, hurst, seed, metal::max(finest, finest_relief), axes * bend);
        return patches(field + lean, share, change_across(border, size, hurst));
    };
    return share > 0.0F && size > 0.0F ? covered() : Dual<2>();
}

#endif
