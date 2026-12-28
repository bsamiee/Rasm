#pragma once

#include "constituents.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "relief.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fold_generations = 3, material_fold_octaves = 12, material_rhythm_doublings = 16 };

#ifdef __METAL_VERSION__
constexpr constant float2 laguerre_nodes = 2.0F + float2(-M_SQRT2_F, M_SQRT2_F);
constexpr constant float2 laguerre_weights = 0.25F * float2(2.0F + M_SQRT2_F, 2.0F - M_SQRT2_F);
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_fold {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Rise of a crest above its undisturbed layer") USUAL(0.0F, 0.1F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance between crests across their hinges") USUAL(0.01F, 1.0F);
    float hinge PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance a crest runs along its hinge") USUAL(0.05F, 3.0F);
    float persistence PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance through the layers over which one fold gives way to another") USUAL(0.02F, 1.0F);
    float bearing PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the hinges about the pole of the layers, crossing generations interfering");
    float vergence PARAMETER(parameter_unit_one, -3.0F, 3.0F, "Sideways lean of a crest over its rise");
    float cuspation PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Domes meeting in cusps at 1, basins meeting in ridges at -1");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Amplitude each halving of the wavelength keeps") USUAL(0.0F, 0.6F);
    float calm PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the block the folds leave undisturbed");
    uint32_t octaves PARAMETER(parameter_unit_one, 0, material_fold_octaves, "Halvings of the wavelength, none leaving the layers flat");
} material_fold;

typedef struct material_variation {
    float contrast PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Coefficient of variation of a constituent's concentration between layers");
    float coherence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that variation each thicker group takes, layers of a group being alike at 1");
} material_variation;

typedef struct material_rhythm {
    float thickness PARAMETER(parameter_unit_meter, 0.000001F, 10.0F, "Mean thickness of a layer");
    float variation PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Coefficient of variation of the thickness") USUAL(0.3F, 1.0F);
    float correlation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thickness variation each thicker group takes, neighbors being alike at 1") USUAL(0.1F, 0.5F);
    float extent PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Distance along a layer over its thickness at which it changes") USUAL(5.0F, 60.0F);
    float pinching PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Greatest change of thickness and concentration along a layer over their deviation between layers, wedging it out") USUAL(0.0F, 1.5F);
    float gradation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thinner half of a group over which its contact with the other half grades") USUAL(0.0F, 0.4F);
    float fading PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Side a contact grades to: the layer above at 1, sharp at its base, the layer below at -1, both alike at 0");
    uint32_t doublings PARAMETER(parameter_unit_one, 0, material_rhythm_doublings, "Halvings from the thickest group down to a layer");
    uint32_t seed MEANING("Draw of the sequence");
} material_rhythm;

typedef struct material_accretion {
    packed_float2 nuclei PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the places growth started from, along the floor and across it, 0 for growth from a level floor")
        USUAL(0.0F, 0.4F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Fall of the first bands from such a place to the hollow beside it, half the distance between them growing round domes")
        USUAL(0.0F, 0.08F);
    float leveling PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Growth that levels the hollows before the next floor begins, 0 for one floor alone") USUAL(0.02F, 0.6F);
#ifdef __METAL_VERSION__
    auto active() const -> bool { return metal::min(nuclei.x, nuclei.y) * relief > 0.0F; }

    auto grown(const struct Strata_point floor, const uint field) const -> struct Strata_point;
#endif
} material_accretion;

typedef enum material_contact : uint32_t { material_contact_lamina, material_contact_bed } material_contact;

typedef struct material_seam {
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Mean thickness of the seam on a contact") USUAL(0.0F, 0.02F);
    float occupancy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the contacts that hold one");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance along a contact over which its seam swells and dies, or length of the lenses it broke into, 0 for a seam alike everywhere")
        USUAL(0.0F, 0.3F);
    float swelling PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Rise and fall of the seam along its reach over its thickness") USUAL(0.0F, 3.0F);
    float necking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Seam that swells gently at 0, stretched until it parted into a string of lenses at 1");
    float suture PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the teeth that pressure dissolved into the contact, 0 for a plain seam") USUAL(0.0F, 0.02F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Width of a tooth, 0 for none") USUAL(0.0F, 0.02F);
    float gradation PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width over which the seam grades into its host on each side") USUAL(0.0F, 0.01F);
    material_contact contact MEANING("Contacts it lies on");
#ifdef __METAL_VERSION__
    auto laid(const struct Stratigraphy_sample layers, const uint field) const -> struct Seam_sample;
#endif
} material_seam;

typedef struct material_layering {
    material_fold folds[material_fold_generations];
    material_rhythm beds;
    material_rhythm laminae;
    float inclination PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Angle from the block's depth to the pole of the layers, 0 cutting along them");
    float azimuth PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the pole across the block's face");
    float curvature PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Curvature of the first layer about the hinge, 0 growing planes and more growing rings");
    float shear PARAMETER(parameter_unit_one, -10.0F, 10.0F, "Sideways travel over distance through the layers");
    float foreset PARAMETER(parameter_unit_radian, 0.0F, 0.7F, "Steepest dip of laminae inside a bed") USUAL(0.0F, 0.6F);
    float tangency PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Flattening of a dipping lamina toward the base of its bed");
    float wander PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Spread of the dip direction between beds");
    uint32_t seed MEANING("Draw of the block");
#ifdef __METAL_VERSION__
    auto bed(const struct Strata_point at, const struct Layer_grading graded) const -> struct Layer;
    auto graded_layer(const struct Strata_point at, const material_variation variation) const -> struct Layer;
    auto laminated(const struct Strata_point at, const struct Layer bed, const struct Layer_grading graded, const bool renewed = false) const -> struct Stratigraphy_sample;
#endif
} material_layering;

typedef struct material_cloud {
    float size PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness of the largest cloud across the layers, 0 for none") USUAL(0.002F, 0.5F);
    float stretch PARAMETER(parameter_unit_one, 0.05F, 100.0F, "Length of a cloud along the layers over its thickness, below 1 for columns through them") USUAL(1.0F, 12.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of the content between clouds");
    float persistence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength each halving of a cloud keeps, soft clouds at 0 and wisps toward 1");
#ifdef __METAL_VERSION__
    auto drift(const struct Strata_point at, const uint field) const -> Dual<2>;

    auto density(const struct Strata_point at, const uint field) const -> Dual<2>;
#endif
} material_cloud;

typedef struct material_dispersion {
    material_variation grading MEANING("Change of the content from layer to layer");
    material_cloud clouds MEANING("Broad clouds that drift through the layers");
    material_cloud veils MEANING("Fine veils within them");
    float straining PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Content gathered at unit strain over that of the resting body");
#ifdef __METAL_VERSION__
    auto content(const material_layering& layers, const struct Strata_point at, const Dual<2> strain, const uint field) const -> Dual<2>;
#endif
} material_dispersion;

// --- [LAYUP]

typedef enum __attribute__((enum_extensibility(closed))) material_ply_body : uint32_t {
    material_ply_body_sheet MEANING("Veneer or cloth, its grain or warp along the turn of the ply"),
    material_ply_body_mat MEANING("Flakes, strands or chopped tow pressed flat over one another"),
    material_ply_body_core MEANING("Honeycomb or another light body between the skins")
} material_ply_body;

typedef struct material_ply {
    material_ply_body body MEANING("What it is made of");
    uint32_t count PARAMETER(parameter_unit_one, 0, 1024, "Plies alike laid one under another, a single one below 2") USUAL(1, 24);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness of one of them once pressed or cured, a flake's or a tow's in a mat") USUAL(0.0001F, 0.02F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the first of them in the panel");
    float crossing PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Further turn of each one against the one over it, a quarter turn in plywood");
    float coarsening PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Doublings of the length and width of its flakes over those the panel states, finer below 0") USUAL(-1.0F, 1.0F);
#ifdef __METAL_VERSION__
    auto plies() const -> uint { return metal::max(count, 1U); }

    auto depth() const -> float { return float(plies()) * thickness; }
#endif
} material_ply;

ROWS(material_ply);

typedef enum __attribute__((enum_extensibility(closed))) material_layup_symmetry : uint32_t {
    material_layup_symmetry_none MEANING("Laid once through"),
    material_layup_symmetry_even MEANING("Turned back at its middle, so its last ply lies there twice"),
    material_layup_symmetry_odd MEANING("Turned back within its last ply, as skins about one core or veneers about the middle one")
} material_layup_symmetry;

typedef struct material_layup {
    material_ply_rows plies MEANING("Plies from the face inward, each row a run of equal ones");
    uint32_t repeats PARAMETER(parameter_unit_one, 0, 1024, "Times the order is laid before it turns back, once below 2") USUAL(1, 12);
    material_layup_symmetry symmetry MEANING("Whether the other half mirrors this one, as in a panel that stays flat");
    float waviness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a ply's height from a flat one, fading out at both faces") USUAL(0.0F, 0.0005F);
    float wave PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between two rises of a ply, 30 times their height or more") USUAL(0.005F, 0.5F);
    material_constituent adhesive MEANING("Glue or resin between the plies, as a cut shows it");
    float bond PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of it between two plies") USUAL(0.0F, 0.0002F);
    float voids PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a bond left without it") USUAL(0.0F, 0.1F);
    float void_size PARAMETER(parameter_unit_meter, 0.0F, 3.0F, "Distance between the places left without it") USUAL(0.005F, 0.1F);
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth such a place runs in from a cut edge") USUAL(0.0F, 0.002F);
    uint32_t seed SEED("Draw of the layup");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto whole() const -> struct Ply_stack;
    auto holds(const material_ply_body body) const -> bool;
    auto laid(const uint index, const struct Ply_stack stack) const -> struct Laid_ply;

    template <typename Form>
    auto cut(const Surface_state held, const uint joint, const Form form) const -> Surface_state;

private:
    template <typename Beyond>
    auto run(const Beyond beyond) const -> struct Ply_run;

    auto met(const float below, const struct Ply_stack stack) const -> uint;
#endif
} material_layup;

static_assert(sizeof(material_ply) == 24U && sizeof(material_layup) == 104U && alignof(material_layup) == 8U);

#ifdef __METAL_VERSION__

struct Layer_grading {
    float4 contrast;
    float4 coherence;

    static auto of(
        const material_variation first = {0.0F, 0.0F}, const material_variation second = {0.0F, 0.0F}, const material_variation third = {0.0F, 0.0F}, const material_variation fourth = {0.0F, 0.0F})
        -> Layer_grading {
        return {float4(first.contrast, second.contrast, third.contrast, fourth.contrast), float4(first.coherence, second.coherence, third.coherence, fourth.coherence)};
    }
};

struct Strata_point {
    Dual<3> along;
    Dual<3> depth;
    Dual<3> strike;
    Dual<3> bulge;
    metal::float2x3 pixel;
    float3 origin = 0.0F;
    Dual<3> lift = 0.0F;
    float3 outward = 0.0F;

    static auto framed(const metal::float3x3 axes, const Surface_location at, const float3 origin = 0.0F) -> Strata_point {
        const auto axis = [&](const int index) { return Dual<3>(metal::dot(at.point, axes[index]), axes[index]); };
        return {axis(0), axis(1), axis(2), 0.0F, metal::float2x3(at.dx, at.dy), origin * axes};
    }

    auto position() const -> float3 { return origin + float3(along.value, depth.value, strike.value); }

    auto lattice(const float3 pitch) const -> Lattice<3> {
        const float3 local(along.value, depth.value, strike.value);
        const float3 first = metal::floor(origin / pitch);
        return Lattice<3>::at(first).shifted((metal::fma(-first, pitch, origin) + local) / pitch);
    }

    auto place() const -> Place<3, 3, true> { return {{{{along + origin.x, depth + origin.y, strike + origin.z}}}, pixel, int3(0), 0U, 0U}; }

    auto surface(const uint field) const -> Place<2, 3, true> { return {{{{along + origin.x, strike + origin.z}}}, pixel, int2(0), field, 0U}; }

    auto location() const -> Surface_location {
        const metal::float3x3 axes(along.slope, depth.slope, strike.slope);
        return {position(), pixel[0] * axes, pixel[1] * axes};
    }

    auto axes() const -> metal::float3x3 {
        const auto step = [&](const Dual<3> level) {
            const float3 rate = physical(level.without_unresolved_variance()).value();
            return rate * safe_div(1.0F, metal::length_squared(rate));
        };
        return {step(along), step(depth), step(strike)};
    }

    auto raised(const Dual<3> height, const float3 normal) const -> Strata_point {
        const auto rise = height.pulled_back(metal::float3x3(1.0F) - Dual<3>::outer(normal, normal));
        const auto moved = [&](const Dual<3> axis) { return axis + metal::dot(normal, axis.slope) * rise; };
        return {moved(along), moved(depth), moved(strike), moved(bulge), pixel, origin, rise, normal};
    }

    auto physical(const Dual<3> level) const -> Dual_vector<3, 3> {
        const auto rate = gradient(level);
        return rate - gradient(lift.without_unresolved_variance()) * dot(rate, outward);
    }

    template <typename Travel>
    auto displaced(const Travel travel) const -> Strata_point {
        const auto carried = [&](const Dual<3> axis) { return axis + dot(physical(axis.without_unresolved_variance()), travel); };
        return {carried(along), carried(depth), carried(strike), carried(bulge), pixel, origin, lift, outward};
    }

    auto turned(const float2 heading) const -> Strata_point {
        return {
            along * heading.x + strike * heading.y,
            depth,
            strike * heading.x - along * heading.y,
            bulge,
            pixel,
            float3(metal::dot(origin.xz, heading), origin.y, origin.z * heading.x - origin.x * heading.y),
            lift,
            outward
        };
    }

    auto drift(const float reach, const uint field) const -> Dual<3> {
        const auto wave = gradient_noise(field).scaled(safe_div(1.0F, reach));
        const auto flat = surface(0U);
        return metal::any(bulge.slope != 0.0F) ? wave(Place<3, 3, true>{{{{flat.at[0], flat.at[1], bulge}}}, pixel, int3(0), 0U, 0U}) : wave(flat);
    }

    auto blur(const Dual<3> level) const -> Dual<3> { return max(place().blur(level), FLT_MIN); }
};

struct Layer_group {
    Dual<3> base;
    Dual<3> roof;
    Dual_vector<4, 3> grade;
    Dual_vector<4, 3> unseen;
    float4 enrichment;
    float unevenness;
    Dual<3> resolved;
    int index;
    uint key;
};

struct Layer {
    Dual<3> height;
    Dual<3> span;
    Dual<3> place;
    Dual<3> contact;
    float3 normal;
    Dual<3> thickness;
    Dual<3> resolved;
    Dual_vector<4, 3> grade;
    Dual_vector<4, 3> unseen;
    int nearest;
    int index;
    uint key;
    uint beside;
    Dual<3> inside;

    auto above() const -> Dual<3> { return nearest == index ? contact : -contact; }
};

struct Seam_sample {
    Dual<2> share;
    Dual<2> depth;
};

struct Stratigraphy_sample {
    Strata_point point;
    Layer bed;
    Layer lamina;
    Dual_vector<4, 3> grade;
    Dual_vector<4, 3> unseen;
};

struct Ply_run {
    material_ply ply;
    uint first;
    float top;
};

struct Ply_stack {
    uint order;
    float period;
    uint laps;
    uint count;
    float depth;
};

struct Laid_ply {
    material_ply ply;
    uint index;
    float top;
    float turn;

    auto seat(const Surface_location at, const float turned = 0.0F, const float above = 0.0F) const -> Surface_location {
        const auto axis = rotation(turned - turn);
        const auto into = [&](const float3 way) { return float3(axis * way.xy, way.z); };
        return {into(at.point) + float3(0.0F, 0.0F, top - above), into(at.dx), into(at.dy)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DEFORMATION]

template <uint Most>
static inline auto octave_weight(const Steps<Most> steps, const float kept) -> float {
    return fold(steps, 0.0F, [&](const uint, const float sum) { return sum * kept + 1.0F; });
}

static inline auto unfolded(const material_fold wave, const Strata_point held, const uint field) -> Strata_point {
    constexpr float lacunarity = 2.0F;
    const Steps<material_fold_octaves> steps(wave.octaves);
    const auto folded = [&] {
        const float2 heading = bearing(wave.bearing);
        const auto place = held.turned(heading).place().scaled(safe_div(float3(1.0F), float3(wave.wavelength, wave.persistence, wave.hinge)));
        const auto crests = gradient_noise(field).then([cuspation = wave.cuspation](const auto level, const auto at) {
            const auto cusped = [&] { return (noise_deviation * metal::sqrt(M_2_PI_F) - at.magnitude(level)) * metal::copysign(metal::rsqrt(1.0F - M_2_PI_F), cuspation); };
            return cuspation != 0.0F ? mix(level, cusped(), metal::abs(cuspation)) : level;
        });
        const Octaves<> octaves{.spectrum = {.detail = float(steps.count) - 1.0F, .roughness = wave.roughness, .lacunarity = lacunarity, .turn = math_golden_angle}};
        const Dual<3> swell = crests.octaves(octaves)(place) * (wave.amplitude * octave_weight(steps, wave.roughness));
        const auto zoned = [&] {
            const float still = noise_deviation * normal_quantile(wave.calm);
            return swell * gradient_noise(field).scaled(1.0F / lacunarity).shaped(smooth_step(still, still + noise_deviation))(place);
        };
        const Dual<3> rise = wave.calm > 0.0F ? zoned() : swell;
        const Dual<3> slip = rise * wave.vergence;
        return with<&Strata_point::along, &Strata_point::depth, &Strata_point::strike>(held, held.along + slip * heading.x, held.depth + rise, held.strike + slip * heading.y);
    };
    return steps.count > 0U && wave.amplitude > 0.0F && wave.calm < 1.0F ? folded() : held;
}

static inline auto undeformed(const material_layering layers, const Surface_location at, const float3 origin = 0.0F) -> Strata_point {
    const float2 dip = bearing(layers.inclination);
    const float2 facing = bearing(layers.azimuth);
    const float3 pole(dip.y * facing, dip.x);
    const float3 lateral(facing.y, -facing.x, 0.0F);
    return Strata_point::framed(metal::float3x3(lateral, pole, metal::cross(pole, lateral)), at, origin);
}

static inline auto restored(const material_layering layers, const Strata_point block) -> Strata_point {
    const Strata_point sheared = with<&Strata_point::along, &Strata_point::origin>(block, block.along - block.depth * layers.shear, block.origin - float3(block.origin.y * layers.shear, 0.0F, 0.0F));
    const Strata_point flat =
        fold(Steps<material_fold_generations>(), sheared, [&](const uint generation, const Strata_point held) { return unfolded(layers.folds[generation], held, branch(layers.seed, generation)); });
    const auto ringed = [&] {
        const Dual<3> along = flat.along + flat.origin.x;
        const Dual<3> height = flat.depth + flat.origin.y;
        const Dual<3> radius = length(along * layers.curvature, height * layers.curvature + 1.0F);
        const Dual<3> spoke = max(radius, FLT_EPSILON);
        const Dual<3> depth = ((squared(along) + squared(height)) * layers.curvature + height * 2.0F) / (radius + 1.0F);
        return Strata_point{along / spoke, depth, flat.strike + flat.origin.z, (height - depth) / spoke, flat.pixel, 0.0F, flat.lift, flat.outward};
    };
    return layers.curvature > 0.0F ? ringed() : flat;
}

static inline auto restored(const material_layering layers, const Surface_location at) -> Strata_point { return restored(layers, undeformed(layers, at)); }

inline auto material_accretion::grown(const Strata_point floor, const uint field) const -> Strata_point {
    const float2 pitch(nuclei);

    struct Growth {
        Dual<3> reach;
        Dual_vector<2, 3> from;
        float base;
    };

    const auto domed = [&] {
        constexpr float finest = 0x1p-6F;
        const float2 flank = 2.0F * relief / pitch;
        const float cycle = leveling > 0.0F ? leveling : 0.5F * (pitch.x + pitch.y);
        const auto grown_from = [&](const float index) {
            const auto place = floor.surface(branch(field, as_type<uint>(int(index)))).scaled(1.0F / pitch);
            const auto near = Cells<Euclidean_norm, 1U>{{}, 1.0F, 0.0F}(place);
            const auto from = Dual_vector<2, 3>::made([&](const int axis) { return place.at[axis].mapped(-near.first.from[axis] * pitch[axis], pitch[axis]); });
            const float base = metal::fma(index, cycle, -floor.origin.y);
            return Growth{length(Dual_vector<3, 3>{{{floor.depth - base, from[0] * flank.x, from[1] * flank.y}}}), from, base};
        };
        const float index = leveling > 0.0F ? metal::floor(floor.position().y / cycle) : 0.0F;
        const Growth lower = grown_from(index);
        const Growth crust = leveling > 0.0F && lower.reach.value > cycle ? grown_from(index + 1.0F) : lower;
        const auto fanned = [&](const Dual<3> axis, const int lane) {
            const Dual<3> spread = powr(cycle / max(crust.reach, finest * cycle), metal::min(flank[lane] * flank[lane], 1.0F));
            return crust.from[lane] * spread + (axis.value - crust.from[lane].value);
        };
        return with<&Strata_point::along, &Strata_point::depth, &Strata_point::strike>(floor, fanned(floor.along, 0), crust.base + crust.reach, fanned(floor.strike, 1));
    };
    return active() ? domed() : floor;
}

// --- [DEPOSITION]

template <typename T>
static inline auto log_variance(const T variation) -> T {
    return metal::log(1.0F + variation * variation);
}

static inline auto sample_layer_group(const material_rhythm sequence, const Layer_grading gradings, const Strata_point at, const Dual<3> depth, const uint field) -> Layer_group {
    const Steps<material_rhythm_doublings> steps(sequence.doublings);
    const auto portioned = [&](const auto left, const auto share, const uint step) { return left * metal::mix(share, decltype(share)(1.0F), float(step == steps.count)); };
    const auto deviation = [](const auto variance) { return metal::sqrt(metal::exp(variance) - 1.0F); };
    const auto standard = [](const auto draw) { return metal::sqrt(3.0F) * (2.0F * draw - 1.0F); };
    const Dual<3> pixel = at.blur(at.depth);
    const auto shown = [&](const Dual<3> thickness) { return thickness.value >= 2.0F * pixel.value ? Dual<3>(1.0F) : saturate(thickness / pixel - 1.0F); };

    const float size = (sequence.thickness > 0.0F ? sequence.thickness : 1.0F / FLT_EPSILON) * metal::exp2(float(steps.count));
    const float4 enrichment = log_variance(gradings.contrast);
    const float unevenness = log_variance(sequence.variation);
    const float4 rich = portioned(enrichment, gradings.coherence, 0U);
    const float loose = portioned(unevenness, sequence.correlation, 0U);
    const auto boundary = [&](const float index) {
        const float shift = metal::clamp(M_SQRT1_2_F * deviation(loose) * standard(unit_draws(int2(int(index), 0), field).x), -0.5F, 0.5F);
        return (metal::fma(size, index, -at.origin.y) - at.depth.value) + size * shift;
    };
    const float nearest = metal::rint((at.position().y + depth.value) / size);
    const float pivot = boundary(nearest);
    const bool before = depth.value < pivot;
    const float first = nearest - float(before);
    const Dual<3> whole = shown(2.0F * size);
    const float4 concentration = metal::clamp(deviation(rich) * standard(unit_draws(int2(int(first), 1), field)), -1.0F, 1.0F);
    const Layer_group group{
        .base = before ? boundary(first) : pivot,
        .roof = before ? pivot : boundary(first + 1.0F),
        .grade = Dual_vector<4, 3>::made([&](const int axis) { return 1.0F + whole * concentration[axis]; }),
        .unseen = Dual_vector<4, 3>::made([&](const int axis) { return enrichment[axis] - rich[axis] * squared(whole); }),
        .enrichment = enrichment - rich,
        .unevenness = unevenness - loose,
        .resolved = whole,
        .index = int(first),
        .key = branch(field, as_type<uint>(int(first)))
    };

    const float wedge = sequence.pinching * noise_deviation;
    const float gain = metal::rsqrt(1.0F + wedge * wedge);
    const auto halved = [&](const uint step, const Layer_group held) {
        const Dual<3> body = held.roof - held.base;
        const float4 mineral = portioned(held.enrichment, gradings.coherence, step + 1U);
        const float spread = portioned(held.unevenness, sequence.correlation, step + 1U);
        const Dual<3> change = sequence.pinching > 0.0F ? at.drift(sequence.extent * size * metal::exp2(-float(step)), held.key) * sequence.pinching : Dual<3>(0.0F);
        const Dual<3> share = saturate((change + standard(unit_draws(uint2(held.key)).x)) * (0.5F * gain * deviation(spread)) + 0.5F);
        const Dual<3> contact = held.base + body * share;
        const Dual<3> offset = depth - contact;
        const bool upper = offset.value >= 0.0F;
        const Dual<3> graded = min(share, 1.0F - share) * (sequence.gradation / (1.0F + metal::abs(sequence.fading)));
        const Dual<3> ramp = graded * body;
        const Dual<3> lower = ramp.value > 0.0F ? 1.0F - smootherstep(saturate(0.5F * (offset / ramp + (1.0F - sequence.fading)))) : Dual<3>(float(!upper));
        const float4 draw = standard(unit_draws(int2(0), held.key));
        const float4 swing = 2.0F * gain * deviation(mineral);
        const Dual<3> mean = share + sequence.fading * graded;
        const Dual<3> least = -1.0F / (1.0F - mean + FLT_EPSILON);
        const Dual<3> most = 1.0F / (mean + FLT_EPSILON);
        const Dual<3> resolved = shown(body);
        const Dual<3> contrast = resolved * (lower - mean);
        const auto grade = [&](const int axis) {
            const Dual<3> enriched = min(most, max(least, swing[axis] * (draw[axis] + change)));
            return max(0.0F, held.grade[axis] * (1.0F + enriched * contrast));
        };
        const Dual<3> visible = squared(resolved) * (1.0F - gain * gain * change.variance);
        return Layer_group{
            .base = select(held.base, contact, upper),
            .roof = select(contact, held.roof, upper),
            .grade = Dual_vector<4, 3>::made(grade),
            .unseen = Dual_vector<4, 3>::made([&](const int axis) { return held.unseen[axis] - mineral[axis] * visible; }),
            .enrichment = held.enrichment - mineral,
            .unevenness = held.unevenness - spread,
            .resolved = resolved,
            .index = 2 * held.index + int(upper),
            .key = branch(held.key, uint(upper))
        };
    };
    return fold(steps, group, halved, [](const Layer_group held) { return held.resolved.value > 0.0F; });
}

static inline auto layer(const material_rhythm sequence, const Layer_grading gradings, const Strata_point at, const uint field) -> Layer {
    const Dual<3> depth = with<&Dual<3>::value>(at.depth, 0.0F);
    const Layer_group own = sample_layer_group(sequence, gradings, at, depth, field);
    const Dual<3> above = depth - own.base;
    const Dual<3> below = own.roof - depth;
    const Dual<3> thickness = own.roof - own.base;
    const bool upper = below.value < above.value;
    const Dual<3> margin = select(above, below, upper);
    const auto direction = at.physical(margin.without_unresolved_variance());
    const Dual<3> rate = length(direction);
    const Dual<3> unit = rate.value > 0.0F ? 1.0F / rate : Dual<3>(1.0F);
    const Dual<3> width = at.blur(margin);
    const bool near = margin.value < 0.5F * width.value;
    const Dual<3> inside = near ? saturate(0.5F + margin / width) : Dual<3>(1.0F);
    const Layer_group other = near ? sample_layer_group(sequence, gradings, at, depth + (upper ? 2.0F : -2.0F) * margin, field) : own;
    const auto blended = [&] { return Dual_vector<4, 3>::made([&](const int axis) { return mix(other.grade[axis], own.grade[axis], inside); }); };
    return {
        .height = above,
        .span = thickness,
        .place = above / max(thickness, FLT_EPSILON),
        .contact = margin * unit,
        .normal = (upper ? -unit.value : unit.value) * direction.value(),
        .thickness = own.resolved.value > 0.0F ? thickness * unit : Dual<3>(sequence.thickness),
        .resolved = own.resolved,
        .grade = near && metal::any(gradings.contrast > 0.0F) ? blended() : own.grade,
        .unseen = own.unseen,
        .nearest = own.index + int(upper),
        .index = own.index,
        .key = own.key,
        .beside = other.key,
        .inside = inside
    };
}

static inline auto dipping(const material_layering layers, const Strata_point at, const Layer bed) -> Strata_point {
    const float4 draw = unit_draws(int2(0), bed.key);
    const float2 dip = bearing(layers.foreset * draw.y);
    const Strata_point run = at.turned(bearing(layers.wander * (2.0F * draw.x - 1.0F)));
    const Dual<3> rise = bed.height * powr(max(bed.place, FLT_EPSILON), -layers.tangency) / (1.0F - layers.tangency);
    return {
        run.along * dip.x + rise * dip.y, rise * dip.x - run.along * dip.y, run.strike, run.bulge, run.pixel, float3(run.origin.x * dip.x, -run.origin.x * dip.y, run.origin.z), run.lift, run.outward
    };
}

inline auto material_layering::bed(const Strata_point at, const Layer_grading graded) const -> Layer { return layer(beds, graded, at, branch(seed, beds.seed)); }

inline auto material_layering::laminated(const Strata_point at, const Layer bed, const Layer_grading graded, const bool renewed) const -> Stratigraphy_sample {
    const bool dipped = foreset > 0.0F && beds.thickness > 0.0F;
    const bool own = dipped || renewed;
    const Layer lamina = layer(laminae, graded, dipped ? dipping(*this, at, bed) : at, branch(own ? bed.key : branch(seed, beds.seed), laminae.seed));
    const Dual<3> seen = own ? saturate(2.0F * bed.contact / at.blur(bed.contact)) : Dual<3>(1.0F);
    const float4 variance = log_variance(graded.contrast);
    const auto grade = [&](const int axis) { return bed.grade[axis] * mix(1.0F, lamina.grade[axis], seen); };
    const auto unseen = [&](const int axis) { return bed.unseen[axis] + mix(variance[axis], lamina.unseen[axis], squared(seen)); };
    return {at, bed, lamina, Dual_vector<4, 3>::made(grade), Dual_vector<4, 3>::made(unseen)};
}

inline auto material_layering::graded_layer(const Strata_point at, const material_variation variation) const -> Layer {
    const bool bedded = beds.thickness > 0.0F;
    const bool laminated = laminae.thickness > 0.0F;
    const float contrast = variation.contrast;
    const float scale = bedded && laminated ? metal::rsqrt(1.0F + metal::sqrt(1.0F + contrast * contrast)) : 1.0F;
    const Layer_grading graded = Layer_grading::of({contrast * scale, variation.coherence});
    const auto fine = [&] {
        const auto both = this->laminated(at, bed(at, bedded ? graded : Layer_grading{}), graded);
        return with<&Layer::grade, &Layer::unseen>(both.lamina, both.grade, both.unseen);
    };
    return laminated ? fine() : bed(at, bedded ? graded : Layer_grading{});
}

// --- [DISPERSION]

inline auto material_cloud::drift(const Strata_point at, const uint field) const -> Dual<2> { return ruggedness(at.location(), size * float3(stretch, 1.0F, stretch), persistence, field); }

inline auto material_cloud::density(const Strata_point at, const uint field) const -> Dual<2> {
    const auto drifting = [&] {
        const Dual<2> level = drift(at, field);
        return exp((level - 0.5F * contrast * metal::saturate(1.0F - level.variance)) * contrast);
    };
    return size * contrast > 0.0F ? drifting() : Dual<2>(1.0F);
}

inline auto material_dispersion::content(const material_layering& layers, const Strata_point at, const Dual<2> strain, const uint field) const -> Dual<2> {
    const Dual<2> graded = grading.contrast > 0.0F ? layers.graded_layer(at, grading).grade[0].pulled_back(at.pixel) : Dual<2>(1.0F);
    return max(graded * clouds.density(at, branch(field, 0U)) * veils.density(at, branch(field, 1U)) * (1.0F + straining * strain), 0.0F);
}

// --- [CONTACTS]

inline auto material_seam::laid(const Stratigraphy_sample layers, const uint field) const -> Seam_sample {
    const bool bedded = contact == material_contact_bed;
    const Layer host = bedded ? layers.bed : layers.lamina;
    const Strata_point at = layers.point;
    const float4 draw = unit_draws(int2(host.nearest, 0), branch(field, bedded ? 0U : layers.bed.key));
    const auto covered = [&] {
        const auto place = at.place();
        const auto rate = float3(safe_div(1.0F, reach));
        const auto toothed = [&] {
            const float2 pitch(safe_div(1.0F, tooth), 0.0F);
            return (gradient_noise(branch(field, 1U)).scaled(pitch.xyx).shaped(smooth_step(-noise_deviation, noise_deviation))(place) - 0.5F) * suture;
        };
        const auto parted = [&] {
            const Dual<3> inside = min(2.0F * Cells<Euclidean_norm, 1U>{{}, 1.0F, 0.0F}(at.surface(branch(field, as_type<uint>(host.nearest))).scaled(rate.xy)).border(), 1.0F);
            return inside * (2.0F - inside) * (2.0F * draw.y * (1.0F + swelling));
        };
        const Dual<3> distance = suture > 0.0F ? host.above() - toothed() : host.above();
        const Dual<3> swelled = necking < 1.0F ? draw.y + gradient_noise(field).scaled(rate)(place) * swelling : Dual<3>();
        const Dual<3> level = necking > 0.0F && reach > 0.0F ? mix(swelled, parted(), necking) : swelled;
        const Dual<3> half_width = max(level, 0.0F) * thickness;
        const auto transition = smooth_step(-0.5F * gradation, 0.5F * gradation);
        const auto fraction = [&](const Dual<3> edge) { return place.averaged(transition, edge); };
        const Dual<3> share = host.resolved * saturate(fraction(distance + half_width) - fraction(distance - half_width));
        return Seam_sample{share.pulled_back(at.pixel), (host.resolved * max(half_width - abs(distance), 0.0F)).pulled_back(at.pixel)};
    };
    return thickness > 0.0F && draw.x < occupancy ? covered() : Seam_sample{};
}

#endif
