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
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance from crest to crest of its broadest rises, with finer ones lying on them, 0 for a flat face") SUBJECT(pattern) PER_PIECE;
    float finest PARAMETER(parameter_unit_meter,
        0.0F,
        1000.0F,
        "Distance from crest to crest of its finest rises, that of the broadest for lumps of one size and 0 for detail down to 0.2 mm, where the roughness of the substance takes over")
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
    float size PARAMETER(
        parameter_unit_meter, 0.0F, 1000.0F, "Distance from one patch to the next across their direction, where they cover half the face. Fewer lie farther apart, 1.4 times at a share of 0.2")
        USUAL(0.01F, 5.0F) SUBJECT(pattern) PER_PIECE;
    float finest PARAMETER(parameter_unit_meter,
        0.0F,
        1000.0F,
        "Distance from one bay of an outline to the next where it is finest, that between patches for round ones of one size and 0 for a border frayed down to 0.2 mm") SUBJECT(pattern);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hurst exponent of the outline, 1 for smooth bays and 0.4 for a ragged border that breaks into islands") USUAL(0.4F, 1.0F) SUBJECT(relief);
    float border PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance over which a patch thins out at its edge, 0 for a sharp one") USUAL(0.0F, 0.05F) SUBJECT(pattern);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction patches run in") SUBJECT(pattern) PER_PIECE;
    float stretch PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Length of a patch in that direction over its width, alike every way up to 1") USUAL(1.0F, 20.0F) SUBJECT(pattern) PER_PIECE;
    uint32_t seed SEED("Draw of the patches");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location& at, const Dual<2> lean = 0.0F) const -> Dual<2>;
    auto level(const Surface_location& at) const -> Dual<2>;
    auto covered(const Dual<2> level) const -> Dual<2>;

    template <typename Read>
    auto operator()(const Field_site& at, const Read) const -> Field_sample {
        return (*this)(at.location());
    }
#endif
} material_patches;

#ifdef __METAL_VERSION__

struct Layer_section {
    Dual<2> area MEANING("Share of a pixel the layer still covers");
    Dual<2> thickness MEANING("Meters it stands there");

    MEANING("Area and mean thickness above the cut, including relief smaller than a pixel") [[gnu::noinline]] static auto remaining(const Dual<2> height) -> Layer_section {
        const Dual<2> seen = height.without_unresolved_variance();
        const Dual<2> width = length(length(gradient(seen)), Dual<2>(metal::sqrt(12.0F * height.variance)));
        const auto partial = [&] {
            const Dual<2> position = seen / width + 0.5F;
            const float t = position.value;
            const float inverse = 1.0F / (3.0F - 2.0F * t);
            const float square = inverse * inverse;
            const Dual<2> mean = width * position.mapped(t * (1.0F - 0.5F * t) * inverse, (3.0F - t * (3.0F - t)) * square, 3.0F * square * inverse);
            return Layer_section{smoothstep(0.0F, 1.0F, position), {mean.value, mean.slope, mean.curvature, height.variance * t, height.slope_covariance}};
        };
        const Layer_section whole = height.value > 0.0F ? Layer_section{1.0F, height} : Layer_section{};
        return metal::abs(height.value) < 0.5F * width.value ? partial() : whole;
    }

    MEANING("The same with a share of it cut down to a floor") auto grooved(const Dual<2> gap, const Layer_section& floor) const -> Layer_section {
        const Dual<2> lower = gap * floor.area;
        const Dual<2> kept = (1.0F - gap) * area + lower;
        const Dual<2> depth = lower.value > 0.0F ? mix(thickness, floor.thickness, lower / kept) : thickness;
        return gap.value >= 1.0F ? floor : Layer_section{kept, depth};
    }
};

// --- [VALUES] --------------------------------------------------------------------------

MEANING("Distance from crest to crest of a noise over its wavelength, by the squared slope it states for itself") static constexpr auto rise_distance(const float steepness) -> float {
    constexpr float begun = 2.5F;
    const float square = math_tau * math_tau / steepness;
    const float nearer = 0.5F * (begun + square / begun);
    return 0.5F * (nearer + square / nearer);
}

constexpr constant float patch_distance MEANING("That distance for a noise that flows") = rise_distance(gradient_steepness);
constexpr constant float facet_distance MEANING("That distance for one of facets") = rise_distance(facet_steepness);
constexpr constant float patch_wavelength MEANING("Wavelength of a noise over the size of its patches, the mean width of those that cover a quarter of the face") = 4.0F / (1.2554F * patch_distance);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

static inline auto lay_axes(const float direction, const float stretch) -> metal::float3x3 {
    const float2 heading = bearing(direction);
    const float along = 1.0F / metal::max(stretch, 1.0F);
    return {float3(heading.x * along, -heading.y, 0.0F), float3(heading.y * along, heading.x, 0.0F), float3(0.0F, 0.0F, 1.0F)};
}

// --- [HEIGHT]

static inline auto domed(const Dual<2> inward) -> Dual<2> {
    const Dual<2> across = saturate(inward);
    return across * (2.0F - across);
}

template <uint Octaves = shading_octaves_limit_count>
[[gnu::noinline]] static inline auto rough(const Surface_location& at, const float3 wavelength, const float hurst, const uint seed, const float finest = finest_relief) -> Dual<2> {
    return self_affine<Octaves>(at, wavelength, hurst, seed, finest).height;
}

template <uint Octaves = shading_octaves_limit_count>
static inline auto rough_volume(const Surface_location& at, const float3 wavelength, const float hurst, const uint seed, const float finest = finest_relief) -> Dual<3> {
    return self_affine<Octaves>(placed(at), at.tile(), wavelength, hurst, finest, 0.0F, gradient_steepness, gradient_noise(seed)).height;
}

static inline auto uneven(const Surface_location& at, const float patch, const float deviation, const uint seed) -> Dual<2> {
    return deviation * patch > 0.0F ? uneven(rough(at, patch_wavelength * patch, brownian, seed), deviation) : Dual<2>(1.0F);
}

MEANING("Susceptibility shared by color, loss and deposits. Oxides, broken edges and earlier wear weaken the face, hard inclusions resist") static inline auto surface_weakness(
    const Surface_state& held) -> Dual<2> {
    const Dual<2> broken = max(held.unit.broken.field(), metal::max(held.wear, held.oxide));
    const Dual<2> soft = held.body_hardness > 0.0F ? 1.0F - held.hardness / held.body_hardness : Dual<2>();
    return broken + max(soft, -1.0F);
}

MEANING("Exposure of a surface from -1 in a hollow to 1 on an arris. Reach in meters, local relief and independent variation in point standard deviations") static inline auto surface_exposure(
    const Surface_state& held, const float reach, const float relief, const float variation = 0.0F) -> float {
    const auto& around = held.surroundings;
    const float radius = metal::max(reach, finest_relief);
    const auto bend = [&] {
        const float scale = metal::clamp(radius, around.narrowest, around.narrowest * metal::exp2(float((material_shape_scales - 1) * material_shape_octaves)));
        const float2 curvature = around.shape(scale).convexity * scale;
        return metal::clamp(curvature.x + curvature.y, -1.0F, 1.0F);
    };
    const float edge = metal::min(-held.edge.value, held.boundary_distance);
    const float rim = metal::saturate(1.0F - metal::abs(edge) / radius);
    const float exposed = metal::max(surface_weakness(held).value, rim * float(edge >= 0.0F));
    const float retained = metal::max(held.opened().value * metal::saturate(held.pore_depth.value / radius), 1.0F - around.visibility.value * held.local_visibility);
    const float form = relief + (around.narrowest > 0.0F ? bend() : 0.0F) + exposed - retained - float(edge < 0.0F) * rim;
    return metal::precise::tanh(form + 0.125F * variation);
}

MEANING("Linear albedo multiplier, exp(-contrast) to exp(contrast), neutral at one. Reach in meters, contrast in natural log units, local relief and independent variation in point standard "
        "deviations") static inline auto
surface_tone(const Surface_state& held, const float reach, const float relief, const float contrast, const float variation = 0.0F) -> float {
    return contrast > 0.0F ? metal::exp(contrast * surface_exposure(held, reach, relief, variation)) : 1.0F;
}

MEANING("How far a cut or torn edge lies from its line, by the standard deviation of it") static inline auto ragged_edge(const Surface_location& at, const float deviation, const uint seed)
    -> Dual<2> {
    return deviation > 0.0F ? rough(at, 2.0F * deviation, brownian, seed) * deviation : Dual<2>();
}

MEANING("Relief of a plate and the share of its slope variance left when its face no longer fills a pixel") static inline auto plate_relief(const Dual<2> height, const float seen) -> Dual<2> {
    return height * seen + unresolved_slopes(height, 1.0F, seen);
}

static inline auto grain_height(const Surface_location& at, const Dual<2> height, const float power) -> Dual<2> {
    const float area = 0.5F * (metal::length_squared(at.dx) + metal::length_squared(at.dy));
    return height + at.unresolved_slopes(metal::fdim(power, safe_div(metal::length_squared(height.slope), area)));
}

MEANING("Height averaged across a pixel, returning only the remaining height and slope variance to roughness. Grain pitch is in meters") static inline auto grain_height(
    const Surface_location& at, const Dual<2> resolved, const float pitch, const uint seed) -> Dual<2> {
    const auto scattered = [&] {
        const Dual<2> grain = grain_deviation(at, pitch, 0.0F, 0.0F, branch(seed, shading_octaves_limit_count)) * metal::sqrt(resolved.variance);
        const float left = metal::saturate(1.0F - safe_div(metal::length_squared(grain.slope), resolved.slope_variance()));
        return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(resolved + grain, resolved.variance * (1.0F - 1.0F / grain_population(at, pitch)), resolved.slope_covariance * left);
    };
    return resolved.variance > 0.0F && pitch > 0.0F ? scattered() : resolved;
}

inline auto material_roughness::operator()(const Surface_location& at, const uint seed) const -> Dual<2> {
    return grain_height(at, along(volume(at, seed), at), metal::min(wavelength, metal::max(finest, at.footprint())), seed);
}

inline auto material_roughness::volume(const Surface_location& at, const uint seed) const -> Dual<3> {
    constexpr float oblique = 0.6F;
    const auto drawn = [&] {
        const auto axes = lay_axes(oblique, 1.0F) * lay_axes(direction, stretch);
        const Surface_location place = axes * at;
        const float2 shares = metal::normalize(float2(ductility, 1.0F - ductility));
        const auto risen = [&](const auto noise, const float share, const float distance, const float steepness) __attribute__((always_inline)) -> Dual<3> {
            const auto level = [&] {
                return self_affine<shading_octaves_limit_count>(placed(place), place.tile(), wavelength / distance, hurst, finest / distance, 0.0F, steepness, noise).height * share;
            };
            return share > 0.0F ? level() : Dual<3>();
        };
        const Dual<3> level = risen(gradient_noise(seed), shares.x, patch_distance, gradient_steepness) + risen(facet_noise(seed), shares.y, facet_distance, facet_steepness);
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

inline auto material_patches::level(const Surface_location& at) const -> Dual<2> { return rough(lay_axes(direction, stretch) * at, size / patch_distance, hurst, seed, finest / patch_distance); }

inline auto material_patches::covered(const Dual<2> level) const -> Dual<2> { return patches(level, share, change_across(border, size / patch_distance, hurst)); }

inline auto material_patches::operator()(const Surface_location& at, const Dual<2> lean) const -> Dual<2> { return share > 0.0F && size > 0.0F ? covered(level(at) + lean) : Dual<2>(); }

#endif
