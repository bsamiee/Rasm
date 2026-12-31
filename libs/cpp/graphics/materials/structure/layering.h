#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#include "constituents.h"
#include "roughness.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fold_octaves = 12, material_rhythm_doublings = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_attitude {
    float strike PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of its trace on the face");
    float lean PARAMETER(parameter_unit_radian, -1.5708F, 1.5708F, "Lean from upright through the face, a quarter turn lying along it");
    float rake PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of its length within itself");
#ifdef __METAL_VERSION__
    auto operator()() const -> metal::float3x3;
#endif
} material_attitude;

typedef struct SUBJECT(relief) material_fold {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Rise of a crest above its undisturbed layer") USUAL(0.0F, 0.1F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance between crests of the widest waves across their hinges") USUAL(0.01F, 1.0F);
    float hinge PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance between those crests along their hinges, where one gives way to the next") USUAL(0.05F, 3.0F);
    float persistence PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance through the layers from one such fold to the next") USUAL(0.02F, 1.0F);
    float bearing PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the hinges about the pole of the layers, crossing generations interfering");
    float vergence PARAMETER(parameter_unit_one, -3.0F, 3.0F, "Sideways lean of a crest over its rise");
    float cuspation PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Domes meeting in cusps at 1, basins meeting in ridges at -1");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Amplitude each halving of the wavelength keeps") USUAL(0.0F, 0.6F);
    float calm PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the block the folds leave undisturbed");
    float shear PARAMETER(parameter_unit_one, -10.0F, 10.0F, "Even shear of the whole block after the fold, its sideways travel over distance through the layers") USUAL(-1.0F, 1.0F);
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the waves that keep an even beat, as curl in wood does, 0 where their distances vary as freely as those of any noise");
    uint32_t octaves PARAMETER(parameter_unit_one, 0, material_fold_octaves, "Halvings of the wavelength, none leaving the layers flat");
#ifdef __METAL_VERSION__
    auto restored(const struct Strata_point& held, const uint field, const float bed = 0.0F, const float contrast = 0.0F) const -> struct Strata_point;
#endif
} material_fold;

ROWS(material_fold);

typedef struct SUBJECT(relief) material_shear {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between bands of shear, 0 for none") USUAL(0.05F, 1.0F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Mean width of a band") USUAL(0.01F, 0.3F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the width");
    float strain PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Mean travel along a band over its width") USUAL(1.0F, 5.0F);
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the travel between bands");
#ifdef __METAL_VERSION__
    auto travel(const Dual<3>& depth, const uint field) const -> Dual<3>;
#endif
} material_shear;

typedef struct ROLE(finish, 1.0F) material_flow {
    material_fold_rows folds MEANING("Folds of the block, youngest first");
    material_shear shear MEANING("Bands it sheared along before they folded it");
    material_attitude attitude MEANING("Direction of the bands and of the travel along them");
    uint32_t seed SEED("Draw of the block");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return shear.spacing > 0.0F || folds.count > 0U; }

    auto restored(const Surface_location& at) const -> struct Flowed;
#endif
    STAGE
} material_flow;

ROWS(material_flow);

typedef struct SUBJECT(variation) material_variation {
    float contrast PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Coefficient of variation of a constituent's concentration between layers");
    float coherence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that variation each thicker group takes, layers of a group being alike at 1");
} material_variation;

typedef struct SUBJECT(pattern) material_rhythm {
    float thickness PARAMETER(parameter_unit_meter, 0.000001F, 10.0F, "Mean thickness of a layer");
    float variation PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Coefficient of variation of the thickness") USUAL(0.3F, 1.0F);
    float correlation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thickness variation each thicker group takes, neighbors being alike at 1") USUAL(0.1F, 0.5F);
    float extent PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Distance along a layer over its thickness at which it changes") USUAL(5.0F, 60.0F);
    float pinching PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Greatest change of thickness and concentration along a layer over their deviation between layers, wedging it out") USUAL(0.0F, 1.5F);
    float gradation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thinner layer over which the contact grades, reduced at sharper contacts by the variation in bedding") USUAL(0.0F, 0.4F);
    float fading PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Side a contact grades to: the layer above at 1, sharp at its base, the layer below at -1, both alike at 0");
    uint32_t doublings PARAMETER(parameter_unit_one, 0, material_rhythm_doublings, "Halvings from the thickest group down to a layer");
    uint32_t seed SEED("Draw of the sequence");
} material_rhythm;

typedef struct SUBJECT(pattern) material_accretion {
    packed_float2 nuclei PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the places growth started from, along the floor and across it, 0 for growth from a level floor")
        USUAL(0.0F, 0.4F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Fall of the first bands from such a place to the hollow beside it, half the distance between them growing round domes")
        USUAL(0.0F, 0.08F);
    float leveling PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Growth that levels the hollows before the next floor begins, 0 for one floor alone") USUAL(0.02F, 0.6F);
#ifdef __METAL_VERSION__
    auto active() const -> bool { return metal::min(nuclei.x, nuclei.y) * relief > 0.0F; }

    auto grown(const struct Strata_point& floor, const uint field) const -> struct Strata_point;
#endif
} material_accretion;

typedef enum __attribute__((enum_extensibility(closed))) material_contact : uint32_t { material_contact_lamina, material_contact_bed } material_contact;

typedef struct SUBJECT(pattern) material_seam {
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
    auto laid(const struct Stratigraphy_sample& layers, const uint field) const -> struct Seam_sample;
#endif
} material_seam;

typedef struct SUBJECT(relief) material_terraces {
    float steepness PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Slope of the broken edge of a layer, 0 for layers worn into one slope") USUAL(0.5F, 4.0F);
    float curl PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the free edge of a layer lifts") USUAL(0.0F, 0.004F);
    float curl_reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from its edge over which it lifts") USUAL(0.001F, 0.01F);
#ifdef __METAL_VERSION__
    auto cut(const struct Layer& layer, const struct Strata_point& at, const Dual<2> loss) const -> struct Terrace_sample;
#endif
} material_terraces;

typedef struct SUBJECT(pattern) material_splitting {
    material_roughness walls MEANING("Shape of the break across the layers, of no amplitude where the body is sawn");
    float riser PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a layer its broken edge slopes over, 0 for steps cut square") USUAL(0.03F, 0.8F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of how far the broken ends of its layers stand out where the face runs across them, over the thickness of each")
        USUAL(0.2F, 1.0F);
    material_contact contact MEANING("Contacts it parts along");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return walls.active(); }

    template <typename Read>
    auto split(const struct Strata_point& sawn, const Surface_location& at, const Read read, const uint field, const float3 origin = 0.0F) const -> struct Split_face;
#endif
} material_splitting;

typedef struct SUBJECT(pattern) material_rings {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the joint that let the water in to the first ring, 0 for none") USUAL(0.002F, 0.05F);
    float growth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Share each ring is wider by than the one before it") USUAL(0.0F, 0.5F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Power by which the mineral rises towards the outer rim of a ring, 0 staining it evenly") USUAL(0.0F, 8.0F);
#ifdef __METAL_VERSION__
    auto settled(const Dual<2> inward) const -> Dual<2>;
#endif
} material_rings;

typedef struct SUBJECT(pattern) material_layering {
    material_fold_rows folds MEANING("Folds of the layers, youngest first");
    material_rhythm beds;
    material_rhythm laminae;
    material_attitude attitude MEANING("Direction of the layers, standing one above another down the face where none is stated");
    float curvature PARAMETER(parameter_unit_per_meter, 0.0F, 1000.0F, "Curvature of the first layer about the hinge, 0 growing planes and more growing rings");
    float foreset PARAMETER(parameter_unit_radian, 0.0F, 0.7F, "Steepest dip of laminae inside a bed") USUAL(0.0F, 0.6F);
    float tangency PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Flattening of a dipping lamina toward the base of its bed");
    float wander PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Spread of the dip direction between beds");
    uint32_t seed SEED("Draw of the block");
#ifdef __METAL_VERSION__
    auto restored(const struct Strata_point& block) const -> struct Strata_point;
    auto restored(const Surface_location& at) const -> struct Strata_point;
    auto bed(const struct Strata_point& at, const struct Layer_grading graded) const -> struct Layer;
    auto graded_layer(const struct Strata_point& at, const material_variation variation) const -> struct Layer;
    auto laminated(const struct Strata_point& at, const struct Layer& bed, const struct Layer_grading graded, const bool renewed = false) const -> struct Stratigraphy_sample;
#endif
} material_layering;

typedef struct SUBJECT(color) material_cloud {
    float size PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness of the largest cloud across the layers, 0 for none") USUAL(0.002F, 0.5F);
    float stretch PARAMETER(parameter_unit_one, 0.05F, 100.0F, "Length of a cloud along the layers over its thickness, below 1 for columns through them") USUAL(1.0F, 12.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of the content between clouds");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Hurst exponent of a cloud, 4 for soft ones and wisps toward 0") USUAL(0.3F, 1.0F);
#ifdef __METAL_VERSION__
    auto active() const -> bool { return size * contrast > 0.0F; }

    auto span() const -> float3 { return size * float3(stretch, 1.0F, stretch); }

    auto drift(const struct Strata_point& at, const uint field) const -> Dual<2>;
    auto volume(const struct Strata_point& at, const uint field) const -> Dual<3>;
    auto density(const struct Strata_point& at, const uint field) const -> Dual<2>;
#endif
} material_cloud;

typedef struct SUBJECT(variation) material_dispersion {
    material_variation grading MEANING("Change of the content from layer to layer");
    material_cloud clouds MEANING("Broad clouds that drift through the layers");
    material_cloud veils MEANING("Fine veils within them");
    float straining PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Content gathered at unit strain over that of the resting body");
#ifdef __METAL_VERSION__
    auto content(const material_layering& layers, const struct Strata_point& at, const Dual<2> strain, const uint field) const -> Dual<2>;
#endif
} material_dispersion;

typedef enum __attribute__((enum_extensibility(closed))) material_ply_body : uint32_t {
    material_ply_body_sheet MEANING("Veneer or cloth, its grain or warp along the turn of the ply"),
    material_ply_body_mat MEANING("Flakes, strands or chopped tow pressed flat over one another"),
    material_ply_body_core MEANING("Honeycomb or another light body between the skins"),
    material_ply_body_fill MEANING("Matter alike all through that holds no fibers, as a gelcoat, a film of glue or a core of foam")
} material_ply_body;

typedef struct SUBJECT(pattern) material_ply {
    material_ply_body body MEANING("What it is made of");
    uint32_t count PARAMETER(parameter_unit_one, 0, 1024, "Plies alike laid one under another, a single one below 2") USUAL(1, 24) SUBJECT(pattern);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness of one of them once pressed or cured, a flake's or a tow's in a mat") USUAL(0.0001F, 0.02F) SUBJECT(form);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the first of them in the panel") SUBJECT(pattern);
    float crossing PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Further turn of each one against the one over it, a quarter turn in plywood") SUBJECT(pattern);
    float coarsening PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Doublings of the length and width of its flakes over those the panel states, finer below 0") USUAL(-1.0F, 1.0F) SUBJECT(form);
    packed_float2 piece PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and width of the strips, lamellae or sheets that lie side by side in it, 0 along an axis it runs on without a joint")
        USUAL(0.0F, 3.0F) SUBJECT(pattern);
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the gap left between two of those") USUAL(0.0F, 0.005F) SUBJECT(joints);
    uint32_t substance ENTRY("substances", "Substance of the panel's list it is made of, the first where none is named");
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

typedef struct SUBJECT(pattern) material_layup {
    material_ply_rows plies MEANING("Plies from the face inward, each row a run of equal ones");
    uint32_t repeats PARAMETER(parameter_unit_one, 0, 1024, "Times the order is laid before it turns back, once below 2") USUAL(1, 12) SUBJECT(pattern);
    material_layup_symmetry symmetry MEANING("Whether the other half mirrors this one, as in a panel that stays flat");
    material_roughness waves MEANING("Rise and fall of the plies inside, fading out at both faces, each rise 30 times as long as it is high or more");
    material_constituent adhesive MEANING("Glue or resin between the plies, as a cut shows it");
    float bond PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of it between two plies") USUAL(0.0F, 0.0002F) SUBJECT(joints);
    material_patches dry MEANING("Places in a bond the adhesive never reached");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth such a place, or a gap between two pieces, runs in from a cut edge") USUAL(0.0F, 0.002F) SUBJECT(joints);
    float relief PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height a bond stands over the plies it joins on a cut face, negative where it sits back") USUAL(-0.0001F, 0.0001F) SUBJECT(relief);
    uint32_t seed SEED("Draw of the layup");
#ifdef __METAL_VERSION__
    auto whole() const -> struct Ply_stack;
    auto holds(const material_ply_body body) const -> bool;
    auto laid(const uint index, const struct Ply_stack stack) const -> struct Laid_ply;
    auto missed(const Surface_location& at, const uint element, const uint line, const Dual<2> parting = 0.0F) const -> Dual<2>;

    template <typename Form>
    auto cut(const Surface_state& held, const uint joint, const Form form, const Dual<2> depth, const Dual<2> parting = 0.0F) const -> Surface_state;

private:
    struct Run {
        material_ply ply;
        uint first;
        float top;
    };

    template <typename Beyond>
    auto run(const Beyond beyond) const -> Run;

    auto seated(const Run held, const float steps, const uint lap, const bool turned, const struct Ply_stack stack) const -> struct Laid_ply;

    auto met(const float below, const struct Ply_stack stack) const -> struct Laid_ply;
#endif
} material_layup;

static_assert(sizeof(material_ply) == 40U && alignof(material_layup) == 8U);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer_grading {
    float4 contrast;
    float4 coherence;

    static auto of(const material_variation first = {}, const material_variation second = {}, const material_variation third = {}, const material_variation fourth = {}) -> Layer_grading {
        return {float4(first.contrast, second.contrast, third.contrast, fourth.contrast), float4(first.coherence, second.coherence, third.coherence, fourth.coherence)};
    }
};

struct Strata_point {
    Dual<3> along;
    Dual<3> depth;
    Dual<3> strike;
    Dual<3> bulge = 0.0F;
    metal::float2x3 pixel;
    float3 origin = 0.0F;
    Dual<3> lift = 0.0F;
    float3 outward = 0.0F;
    metal::float2x3 sides MEANING("Of the tile, along the beds, through them and along the strike") = metal::float2x3(0.0F);
    metal::packed_float3 passed MEANING("Way light goes through the body while it reads this one place, 0 for a face"){0.0F, 0.0F, 0.0F};
    float side MEANING("1 where right crossed with down points out of the body, counted along, through and across the beds, -1 where it points in") = 1.0F;

    [[gnu::always_inline]] static auto framed(const material_attitude attitude, const Surface_location& at, const float3 origin = 0.0F) -> Strata_point {
        const auto axes = attitude();
        const metal::float3x3 frame(axes[1], axes[0], axes[2]);
        const auto axis = [&](const int index) { return Dual<3>(metal::dot(at.point, frame[index]), frame[index]); };
        return {
            .along = axis(0),
            .depth = axis(1),
            .strike = axis(2),
            .pixel = metal::float2x3(at.dx, at.dy),
            .origin = origin * frame,
            .sides = metal::float2x3(float3(at.sides[0]) * frame, float3(at.sides[1]) * frame),
            .side = -at.outward
        };
    }

    auto position() const -> float3 { return origin + float3(along.value, depth.value, strike.value); }

    [[gnu::always_inline]] auto place() const -> Place<3, 3, true> { return placed(Dual_vector<3, 3>{{{along + origin.x, depth + origin.y, strike + origin.z}}}, pixel); }

    [[gnu::always_inline]] auto surface(const uint field) const -> Place<2, 3, true> { return placed(Dual_vector<2, 3>{{{along + origin.x, strike + origin.z}}}, pixel, field); }

    auto location() const -> Surface_location {
        const metal::float3x3 axes(along.slope, depth.slope, strike.slope);
        return {position(), pixel[0] * axes, pixel[1] * axes, side, {{sides[0], sides[1]}}};
    }

    auto axes() const -> metal::float3x3 {
        const auto step = [&](const Dual<3>& level) {
            const float3 rate = physical(level.without_unresolved_variance()).value();
            return rate * safe_div(1.0F, metal::length_squared(rate));
        };
        return {step(along), step(depth), step(strike)};
    }

    [[gnu::always_inline]] auto raised(const Dual<3> height, const float3 normal) const -> Strata_point {
        return by_reference([&]() __attribute__((always_inline)) -> Strata_point {
            const auto rise = height.pulled_back(metal::float3x3(1.0F) - Dual<3>::outer(normal, normal));
            const auto moved = [&](const Dual<3> axis) { return axis + metal::dot(normal, axis.slope) * rise; };
            return with<&Strata_point::along, &Strata_point::depth, &Strata_point::strike, &Strata_point::bulge, &Strata_point::lift, &Strata_point::outward>(
                *this, moved(along), moved(depth), moved(strike), moved(bulge), rise, normal);
        });
    }

    [[gnu::always_inline]] auto physical(const Dual<3> level) const -> Dual_vector<3, 3> {
        const auto rate = gradient(level);
        return rate - gradient(lift.without_unresolved_variance()) * dot(rate, outward);
    }

    template <typename Travel>
    [[gnu::always_inline]] auto displaced(const Travel travel) const -> Strata_point {
        return by_reference([&]() __attribute__((always_inline)) -> Strata_point {
            const auto carried = [&](const Dual<3> axis) __attribute__((always_inline)) { return axis + dot(physical(axis.without_unresolved_variance()), travel); };
            return with<&Strata_point::along, &Strata_point::depth, &Strata_point::strike, &Strata_point::bulge>(*this, carried(along), carried(depth), carried(strike), carried(bulge));
        });
    }

    [[gnu::always_inline]] auto turned(const float2 heading) const -> Strata_point {
        const auto swung = [&](const float3 step) { return float3(metal::dot(step.xz, heading), step.y, step.z * heading.x - step.x * heading.y); };
        return with<&Strata_point::along, &Strata_point::strike, &Strata_point::origin, &Strata_point::sides>(
            *this, along * heading.x + strike * heading.y, strike * heading.x - along * heading.y, swung(origin), metal::float2x3(swung(sides[0]), swung(sides[1])));
    }

    auto drift(const float reach, const uint field) const -> Dual<3> {
        const auto wave = perlin_noise(field).scaled(safe_div(1.0F, reach));
        const auto flat = surface(0U);
        return metal::any(bulge.slope != 0.0F) ? wave(placed(Dual_vector<3, 3>{{{flat.at[0], flat.at[1], bulge}}}, pixel)) : wave(flat);
    }

    auto blur(const Dual<3>& level) const -> Dual<3> {
        const float crossed = metal::dot(level.slope, float3(passed));
        const auto at = place();
        const Dual<3> projected = squared(at.step(level, 0)) + squared(at.step(level, 1));
        return sqrt(max(projected, 12.0F * level.variance + crossed * crossed + FLT_MIN));
    }
};

struct Flowed {
    Surface_location stock;
    Dual<2> strain;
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
    float2 drawn MEANING("Meters thick this layer was laid and the one beside it, before either pinches");
    Dual<3> inside;

    auto above() const -> Dual<3> { return nearest == index ? contact : -contact; }
};

struct Seam_sample {
    Dual<2> share;
    Dual<2> depth;
};

struct Terrace_sample {
    Dual<2> depth MEANING("Meters gone, every tread leveled over the pixel");
    Dual<2> broken MEANING("Share of the pixel on broken edges");
    Dual<2> lift MEANING("Meters the free edge in view stands up");
    Dual<2> through MEANING("Share of its layer the loss went through, 0 at the top");
    float light MEANING("Share of the light the edge beside it leaves");
};

struct Stratigraphy_sample {
    Strata_point point;
    Layer bed;
    Layer lamina;
    Dual_vector<4, 3> grade;
    Dual_vector<4, 3> unseen;
};

struct Split_face {
    Strata_point under MEANING("Place in the layer a tread lies on, or in the broken edge between two");
    Dual<3> relief MEANING("Height of the face over the sawn plane");
};

struct Ply_stack {
    uint order;
    float period;
    uint laps;
    uint count;
    float depth;
};

struct Laid_ply {
    struct Piece {
        float2 middle;
        Dual<2> inside;
        uint key;
    };

    material_ply ply;
    uint index;
    float top;
    float turn;

    auto seat(const Surface_location& at, const float turned = 0.0F, const float above = 0.0F) const -> Surface_location {
        return (lay_axes(turn - turned, 1.0F) * at).moved(float3(0.0F, 0.0F, 1.0F), top - above);
    }

    auto piece(const Surface_location& seat, const uint key) const -> Piece {
        const float2 size(ply.piece);
        const bool2 divided = size > 0.0F;
        const float row = divided.y ? metal::floor(seat.point.y / size.y) : 0.0F;
        const float stagger = divided.x ? unit_draws(key, as_type<uint>(int(row))).x : 0.0F;
        const float column = divided.x ? metal::floor(seat.point.x / size.x + stagger) : 0.0F;
        const float2 middle = metal::select(float2(0.0F), (float2(column - stagger, row) + 0.5F) * size, divided);
        const auto at = in_plane(seat);
        const auto edge = [&](const int axis) __attribute__((always_inline)) { return divided[axis] ? 0.5F * (size[axis] - ply.opening) - abs(at[axis] - middle[axis]) : Dual<2>(INFINITY); };
        return {middle, min(edge(0), edge(1)), metal::any(divided) ? pcg(uint3(key, as_type<uint2>(int2(float2(column, row))))).x : key};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DIRECTION]

static inline auto turned(const float3 axis, const float angle) -> metal::float3x3 {
    const float2 turn = bearing(angle);
    const float3 rest = (1.0F - turn.x) * axis;
    const float3 side = turn.y * axis;
    return metal::float3x3(rest * axis.x + float3(turn.x, side.z, -side.y), rest * axis.y + float3(-side.z, turn.x, side.x), rest * axis.z + float3(side.y, -side.x, turn.x));
}

inline auto material_attitude::operator()() const -> metal::float3x3 {
    const metal::float3x3 face(1.0F);
    return turned(face[2], strike) * turned(face[0], lean) * turned(face[1], rake) * metal::float3x3(face[1], face[0], -face[2]);
}

// --- [DEFORMATION]

[[gnu::always_inline]] inline auto material_fold::restored(const Strata_point& held, const uint field, const float bed, const float contrast) const -> Strata_point {
    return by_reference([&]() __attribute__((always_inline)) -> Strata_point {
        constexpr float lacunarity = 2.0F;
        const Steps<material_fold_octaves> steps(octaves);
        const Strata_point flat = with<&Strata_point::along, &Strata_point::origin>(held, held.along - held.depth * shear, held.origin - float3(held.origin.y * shear, 0.0F, 0.0F));
        const auto unfolded = [&]() __attribute__((always_inline)) {
            const float2 heading = ::bearing(bearing);
            const auto block = flat.turned(heading).place();
            const auto place = block.scaled(safe_div(float3(patch_distance), float3(wavelength, persistence, hinge)));
            const auto crests = perlin_noise(field).then([bent = cuspation](const auto level, const auto at) __attribute__((always_inline)) {
                const auto cusped = [&]() __attribute__((always_inline)) { return (metal::sqrt(M_2_PI_F) / noise_reach - at.magnitude(level)) * metal::copysign(metal::rsqrt(1.0F - M_2_PI_F), bent); };
                return bent != 0.0F ? mix(level, cusped(), metal::abs(bent)) : level;
            });
            const Octaves<> halved{.spectrum = {.detail = float(steps.count) - 1.0F, .roughness = roughness, .lacunarity = lacunarity, .turn = math_golden_angle}};
            const Dual<3> strewn = crests.octaves(halved)(place) * (amplitude * metal::sqrt(summed_octaves(roughness * roughness, float(steps.count))));
            const auto beating = [&] {
                constexpr float apart = 3.0F;
                constexpr float straying = 0.6F;
                const Dual<3> drift = perlin_noise(branch(field, 16U))(block.scaled(safe_div(float3(1.0F), float3(apart * wavelength, persistence, hinge))));
                const Dual<3> level = place.averaged(Wave_profile<shading_wave_profile_sine>{}, place.at[0] * (1.0F / patch_distance) + drift * straying);
                return (level - 0.5F) * (2.0F * M_SQRT2_F / noise_reach * amplitude);
            };
            const Dual<3> swell = evenness > 0.0F ? strewn * metal::sqrt(1.0F - evenness) + beating() * metal::sqrt(evenness) : strewn;
            const auto zoned = [&] {
                const float still = normal_quantile(calm);
                return swell * gradient_noise(field).scaled(1.0F / lacunarity).shaped(smooth_step(still, still + 1.0F))(place);
            };
            const Dual<3> common = calm > 0.0F ? zoned() : swell;
            const auto buckled = [&] {
                const Dual<3> level = (flat.depth + flat.origin.y) / bed;
                const float first = metal::floor(level.value);
                const auto strength = [&](const float index) { return unit_draws(int2(int(index), 1), field).x - 0.5F; };
                const Dual<3> phase = level - first;
                const Dual<3> strength_here = strength(first) + (strength(first + 1.0F) - strength(first)) * squared(phase) * (3.0F - 2.0F * phase);
                const float extent = metal::min(amplitude, 0.5F * bed) * contrast / (1.0F + contrast);
                return common + strength_here * (extent / amplitude) * min(max(common, -amplitude), amplitude) * frequency_clamp(flat.blur(flat.depth) / bed);
            };
            const Dual<3> rise = bed * contrast > 0.0F ? buckled() : common;
            const Dual<3> slip = rise * vergence;
            return with<&Strata_point::along, &Strata_point::depth, &Strata_point::strike>(flat, flat.along + slip * heading.x, flat.depth + rise, flat.strike + slip * heading.y);
        };
        return steps.count > 0U && amplitude > 0.0F && calm < 1.0F ? unfolded() : flat;
    });
}

[[gnu::always_inline]] static inline auto unfolded(const material_fold_rows folds, const Strata_point& block, const uint seed, const float bed = 0.0F, const float contrast = 0.0F) -> Strata_point {
    return fold(Steps<field_rows_limit>(folds.count), block, [&](const uint generation, const Strata_point& held) __attribute__((always_inline)) {
        const material_fold wave = folds.first[generation];
        return wave.restored(held, branch(seed, generation), bed, contrast);
    });
}

inline auto material_shear::travel(const Dual<3>& depth, const uint field) const -> Dual<3> {
    enum Draw : int { travels, bands };

    const auto sheared = [&] {
        const Dual<3> level = depth / spacing;
        const float band = metal::floor(level.value);
        const auto slipped = [&](const float index) { return index + scatter * (unit_draws(int4(int(index), 0, 0, travels), field).x - 0.5F); };
        const float4 draw = unit_draws(int4(int(band), 0, 0, bands), field);
        const float breadth = metal::min(width / spacing * lognormal(spread, normal_quantile(draw.x)), 1.0F);
        const Dual<3> phase = saturate((level - band - (1.0F - breadth) * draw.y) / breadth);
        const float2 ends(slipped(band), slipped(band + 1.0F));
        return (phase * phase * (3.0F - 2.0F * phase) * (ends.y - ends.x) + ends.x) * (strain * width);
    };
    return spacing > 0.0F && strain * width > 0.0F ? sheared() : Dual<3>(0.0F);
}

[[gnu::always_inline]] inline auto material_flow::restored(const Surface_location& at) const -> Flowed {
    return by_reference([&]() __attribute__((always_inline)) -> Flowed {
        const Strata_point block = Strata_point::framed(attitude, at);
        const Strata_point flat = unfolded(folds, block, seed);
        const Dual<3> travel = shear.travel(flat.depth, seed);
        const Strata_point still = with<&Strata_point::along>(flat, flat.along - travel);
        return {metal::float3x3(block.along.slope, block.depth.slope, block.strike.slope) * still.location(), length(gradient(travel)).pulled_back(flat.pixel)};
    });
}

[[gnu::always_inline]] inline auto material_flow::operator()(const Surface_state held) const -> Surface_state {
    const Flowed before = restored(held.stock);
    return held.with<&Surface_state::stock, &Surface_state::strain>(before.stock, Differential(held.strain.field() + before.strain));
}

[[gnu::always_inline]] inline auto material_layering::restored(const Strata_point& block) const -> Strata_point {
    return by_reference([&]() __attribute__((always_inline)) -> Strata_point {
        const Strata_point flat = unfolded(folds, block, seed, beds.thickness, beds.pinching);
        const auto ringed = [&]() __attribute__((always_inline)) {
            const Dual<3> along = flat.along + flat.origin.x;
            const Dual<3> height = flat.depth + flat.origin.y;
            const Dual<3> radius = length(along * curvature, height * curvature + 1.0F);
            const Dual<3> spoke = max(radius, FLT_EPSILON);
            const Dual<3> depth = ((squared(along) + squared(height)) * curvature + height * 2.0F) / (radius + 1.0F);
            return with<&Strata_point::along, &Strata_point::depth, &Strata_point::strike, &Strata_point::bulge, &Strata_point::origin, &Strata_point::sides>(
                flat, along / spoke, depth, flat.strike + flat.origin.z, (height - depth) / spoke, float3(0.0F), metal::float2x3(0.0F));
        };
        return curvature > 0.0F ? ringed() : flat;
    });
}

[[gnu::always_inline]] inline auto material_layering::restored(const Surface_location& at) const -> Strata_point { return restored(Strata_point::framed(attitude, at)); }

[[gnu::always_inline]] inline auto material_accretion::grown(const Strata_point& floor, const uint field) const -> Strata_point {
    return by_reference([&]() __attribute__((always_inline)) -> Strata_point {
        const float2 pitch(nuclei);

        struct Growth {
            Dual<3> reach;
            Dual_vector<2, 3> from;
            float base;
        };

        const auto domed = [&]() __attribute__((always_inline)) {
            constexpr float finest = 0x1p-6F;
            const float2 flank = 2.0F * relief / pitch;
            const float cycle = leveling > 0.0F ? leveling : 0.5F * (pitch.x + pitch.y);
            const auto grown_from = [&](const float index) __attribute__((always_inline)) {
                const auto place = floor.surface(branch(field, as_type<uint>(int(index)))).scaled(1.0F / pitch);
                const auto near = Cells<Euclidean_norm, 1U>{{}, 1.0F, 0.0F}(place);
                const auto from = Dual_vector<2, 3>::made([&](const int axis) { return place.at[axis].mapped(-near.first.from[axis] * pitch[axis], pitch[axis]); });
                const float base = metal::fma(index, cycle, -floor.origin.y);
                return Growth{length(Dual_vector<3, 3>{{{floor.depth - base, from[0] * flank.x, from[1] * flank.y}}}), from, base};
            };
            const float index = leveling > 0.0F ? metal::floor(floor.position().y / cycle) : 0.0F;
            const Growth lower = grown_from(index);
            const Growth crust = leveling > 0.0F && lower.reach.value > cycle ? grown_from(index + 1.0F) : lower;
            const auto fanned = [&](const Dual<3>& axis, const int lane) {
                const Dual<3> spread = powr(cycle / max(crust.reach, finest * cycle), metal::min(flank[lane] * flank[lane], 1.0F));
                return crust.from[lane] * spread + (axis.value - crust.from[lane].value);
            };
            return with<&Strata_point::along, &Strata_point::depth, &Strata_point::strike>(floor, fanned(floor.along, 0), crust.base + crust.reach, fanned(floor.strike, 1));
        };
        return active() ? domed() : floor;
    });
}

// --- [DEPOSITION]

template <typename T>
static inline auto log_variance(const T variation) -> T {
    return metal::log(1.0F + variation * variation);
}

[[gnu::always_inline]] static inline auto layer(const material_rhythm sequence, const Layer_grading gradings, const Strata_point& at, const uint field) -> Layer {
    return by_reference([&]() __attribute__((always_inline)) -> Layer {
        struct Group {
            Dual<3> base;
            Dual<3> roof;
            Dual<3> resolved;
            Dual_vector<4, 3> grade;
            Dual_vector<4, 3> unseen;
            float4 enrichment;
            float unevenness;
            float drawn;
            int index;
            uint key;
        };

        const Steps<material_rhythm_doublings> steps(sequence.doublings);
        const auto portioned = [&](const auto left, const auto share, const uint step) { return left * metal::mix(share, decltype(share)(1.0F), float(step == steps.count)); };
        const auto deviation = [](const auto variance) { return metal::sqrt(expm1(variance)); };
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
        const float wedge = sequence.pinching / noise_reach;
        const float gain = metal::rsqrt(1.0F + wedge * wedge);
        const auto grouped = [&](const Dual<3> place) __attribute__((always_inline)) -> Group {
            return by_reference([&]() __attribute__((always_inline)) -> Group {
                const float nearest = metal::rint((at.position().y + place.value) / size);
                const float pivot = boundary(nearest);
                const bool before = place.value < pivot;
                const float first = nearest - float(before);
                const Dual<3> whole = shown(2.0F * size);
                const float4 concentration = metal::clamp(deviation(rich) * standard(unit_draws(int2(int(first), 1), field)), -1.0F, 1.0F);
                const Group group{
                    .base = before ? boundary(first) : pivot,
                    .roof = before ? pivot : boundary(first + 1.0F),
                    .resolved = whole,
                    .grade = Dual_vector<4, 3>::made([&](const int axis) { return 1.0F + whole * concentration[axis]; }),
                    .unseen = Dual_vector<4, 3>::made([&](const int axis) { return enrichment[axis] - rich[axis] * squared(whole); }),
                    .enrichment = enrichment - rich,
                    .unevenness = unevenness - loose,
                    .drawn = size,
                    .index = int(first),
                    .key = branch(field, as_type<uint>(int(first)))
                };
                const auto halved = [&](const uint step, const Group& held) __attribute__((always_inline)) {
                    const Dual<3> body = held.roof - held.base;
                    const float4 mineral = portioned(held.enrichment, gradings.coherence, step + 1U);
                    const float spread = portioned(held.unevenness, sequence.correlation, step + 1U);
                    const Dual<3> change = sequence.pinching > 0.0F ? at.drift(sequence.extent * size * metal::exp2(-float(step)), held.key) * sequence.pinching : Dual<3>(0.0F);
                    const float laid = standard(unit_draws(uint2(held.key)).x);
                    const float swelling = 0.5F * gain * deviation(spread);
                    const float even = metal::saturate(laid * swelling + 0.5F);
                    const Dual<3> share = saturate((change + laid) * swelling + 0.5F);
                    const Dual<3> contact = held.base + body * share;
                    const Dual<3> offset = place - contact;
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
                    return Group{
                        .base = select(held.base, contact, upper),
                        .roof = select(contact, held.roof, upper),
                        .resolved = resolved,
                        .grade = Dual_vector<4, 3>::made(grade),
                        .unseen = Dual_vector<4, 3>::made([&](const int axis) { return held.unseen[axis] - mineral[axis] * visible; }),
                        .enrichment = held.enrichment - mineral,
                        .unevenness = held.unevenness - spread,
                        .drawn = held.drawn * (upper ? 1.0F - even : even),
                        .index = 2 * held.index + int(upper),
                        .key = branch(held.key, uint(upper))
                    };
                };
                return fold(steps, group, halved, [](const Group& held) { return held.resolved.value > 0.0F; });
            });
        };

        const Dual<3> depth = with<&Dual<3>::value>(at.depth, 0.0F);
        const Group own = grouped(depth);
        const Dual<3> above = depth - own.base;
        const Dual<3> below = own.roof - depth;
        const Dual<3> thickness = own.roof - own.base;
        const bool upper = below.value < above.value;
        const Dual<3> margin = select(above, below, upper);
        const auto direction = at.physical(margin.without_unresolved_variance());
        const Dual<3> rate = length(direction);
        const Dual<3> unit = rate.value > 0.0F ? 1.0F / rate : Dual<3>(1.0F);
        const int nearest = own.index + int(upper);
        const float grade = sequence.gradation * metal::saturate(1.0F + sequence.variation * standard(unit_draws(int2(nearest, 2), field).x));
        const Dual<3> span = at.blur(margin);
        const bool near = 2.0F * margin.value < metal::max(span.value, grade * thickness.value);
        const Group other = near ? grouped(depth + (upper ? 1.0F : -1.0F) * (margin + max(0.25F * span, FLT_EPSILON * size))) : own;
        const Dual<3> width = max(span, grade * min(thickness, other.roof - other.base));
        const Dual<3> inside = near ? saturate(min(0.5F + margin / width, thickness / width)) : Dual<3>(1.0F);
        const auto blended = [&]() __attribute__((always_inline)) { return Dual_vector<4, 3>::made([&](const int axis) { return mix(other.grade[axis], own.grade[axis], inside); }); };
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
            .nearest = nearest,
            .index = own.index,
            .key = own.key,
            .beside = other.key,
            .drawn = float2(own.drawn, other.drawn),
            .inside = inside
        };
    });
}

[[gnu::always_inline]] inline auto material_layering::bed(const Strata_point& at, const Layer_grading graded) const -> Layer { return layer(beds, graded, at, branch(seed, beds.seed)); }

[[gnu::always_inline]] inline auto material_layering::laminated(const Strata_point& at, const Layer& bed, const Layer_grading graded, const bool renewed) const -> Stratigraphy_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Stratigraphy_sample {
        const bool dipped = foreset > 0.0F && beds.thickness > 0.0F;
        const bool own = dipped || renewed;
        const auto dipping = [&]() __attribute__((always_inline)) {
            const float4 draw = unit_draws(int2(0), bed.key);
            const float2 dip = bearing(foreset * draw.y);
            const Strata_point run = at.turned(bearing(wander * (2.0F * draw.x - 1.0F)));
            const Dual<3> rise = bed.height * powr(max(bed.place, FLT_EPSILON), -tangency) / (1.0F - tangency);
            return with<&Strata_point::along, &Strata_point::depth, &Strata_point::origin, &Strata_point::sides>(
                run, run.along * dip.x + rise * dip.y, rise * dip.x - run.along * dip.y, float3(run.origin.x * dip.x, -run.origin.x * dip.y, run.origin.z), metal::float2x3(0.0F));
        };
        const Layer lamina = layer(laminae, graded, dipped ? dipping() : at, branch(own ? bed.key : branch(seed, beds.seed), laminae.seed));
        const Dual<3> seen = own ? saturate(2.0F * bed.contact / at.blur(bed.contact)) : Dual<3>(1.0F);
        const float4 variance = log_variance(graded.contrast);
        const auto grade = [&](const int axis) { return bed.grade[axis] * mix(1.0F, lamina.grade[axis], seen); };
        const auto unseen = [&](const int axis) { return bed.unseen[axis] + mix(variance[axis], lamina.unseen[axis], squared(seen)); };
        return {at, bed, lamina, Dual_vector<4, 3>::made(grade), Dual_vector<4, 3>::made(unseen)};
    });
}

[[gnu::always_inline]] inline auto material_layering::graded_layer(const Strata_point& at, const material_variation variation) const -> Layer {
    return by_reference([&]() __attribute__((always_inline)) -> Layer {
        const bool bedded = beds.thickness > 0.0F;
        const bool layered = laminae.thickness > 0.0F;
        const float contrast = variation.contrast;
        const float scale = bedded && layered ? metal::rsqrt(1.0F + metal::sqrt(1.0F + contrast * contrast)) : 1.0F;
        const Layer_grading graded = Layer_grading::of({contrast * scale, variation.coherence});
        const Layer base = bed(at, bedded ? graded : Layer_grading{});
        const auto fine = [&]() __attribute__((always_inline)) {
            const auto both = laminated(at, base, graded);
            return with<&Layer::grade, &Layer::unseen>(both.lamina, both.grade, both.unseen);
        };
        return layered ? fine() : base;
    });
}

// --- [DISPERSION]

inline auto material_cloud::drift(const Strata_point& at, const uint field) const -> Dual<2> {
    const Surface_location place = at.location();
    const float evened = metal::min(0.25F * metal::length(float3(at.passed)), 0x1p-4F * size);
    return rough(place.widened(metal::max(1.0F, safe_div(evened, place.footprint()))), span(), hurst, field);
}

[[gnu::always_inline]] inline auto material_cloud::volume(const Strata_point& at, const uint field) const -> Dual<3> {
    return rough_volume(at.place(), metal::float2x2(at.sides[0].xy, at.sides[1].xy), span(), hurst, field);
}

inline auto material_cloud::density(const Strata_point& at, const uint field) const -> Dual<2> { return active() ? uneven(drift(at, field), contrast) : Dual<2>(1.0F); }

inline auto material_dispersion::content(const material_layering& layers, const Strata_point& at, const Dual<2> strain, const uint field) const -> Dual<2> {
    const Dual<2> graded = grading.contrast > 0.0F ? layers.graded_layer(at, grading).grade[0].pulled_back(at.pixel) : Dual<2>(1.0F);
    return max(graded * clouds.density(at, branch(field, 0U)) * veils.density(at, branch(field, 1U)) * (1.0F + straining * strain), 0.0F);
}

// --- [CONTACTS]

inline auto material_seam::laid(const Stratigraphy_sample& layers, const uint field) const -> Seam_sample {
    const bool bedded = contact == material_contact_bed;
    const Layer& host = bedded ? layers.bed : layers.lamina;
    const Strata_point& at = layers.point;
    const float4 draw = unit_draws(int2(host.nearest, 0), branch(field, bedded ? 0U : layers.bed.key));
    const auto covered = [&] {
        const auto place = at.place();
        const auto rate = float3(safe_div(1.0F, reach));
        const auto toothed = [&] {
            const float2 pitch(safe_div(1.0F, tooth), 0.0F);
            return (gradient_noise(branch(field, 1U)).scaled(pitch.xyx).shaped(smooth_step(-1.0F, 1.0F))(place) - 0.5F) * suture;
        };
        const auto parted = [&] {
            const Dual<3> inside = min(2.0F * Cells<Euclidean_norm, 1U>{{}, 1.0F, 0.0F}(at.surface(branch(field, as_type<uint>(host.nearest))).scaled(rate.xy)).border(), 1.0F);
            return inside * (2.0F - inside) * (2.0F * draw.y * (1.0F + swelling));
        };
        const Dual<3> distance = suture > 0.0F ? host.above() - toothed() : host.above();
        const Dual<3> swelled = necking < 1.0F ? draw.y + perlin_noise(field).scaled(rate)(place) * swelling : Dual<3>();
        const Dual<3> level = necking > 0.0F && reach > 0.0F ? mix(swelled, parted(), necking) : swelled;
        const Dual<3> half_width = max(level, 0.0F) * thickness;
        const auto transition = smooth_step(-0.5F * gradation, 0.5F * gradation);
        const auto fraction = [&](const Dual<3> edge) { return place.averaged(transition, edge); };
        const Dual<3> share = host.resolved * saturate(fraction(distance + half_width) - fraction(distance - half_width));
        return Seam_sample{share.pulled_back(at.pixel), (host.resolved * max(half_width - abs(distance), 0.0F)).pulled_back(at.pixel)};
    };
    return thickness > 0.0F && draw.x < occupancy ? covered() : Seam_sample{};
}

[[gnu::always_inline]] inline auto material_terraces::cut(const Layer& layer, const Strata_point& at, const Dual<2> loss) const -> Terrace_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Terrace_sample {
        const Dual<2> place = layer.place.pulled_back(at.pixel);
        const Dual<2> thickness = layer.span.pulled_back(at.pixel);
        const float stride = metal::sqrt(0.5F * (metal::length_squared(at.along.slope * at.pixel) + metal::length_squared(at.strike.slope * at.pixel)));
        const float crossed = metal::sqrt(metal::max(metal::length_squared(place.slope), 12.0F * place.variance));
        const float pitch = safe_div(stride, crossed);
        const float riser = metal::saturate(safe_div(thickness.value * crossed, stride * steepness, 1.0F));
        const Blur blur = Blur::of(place.slope, place.variance);
        const auto section = [&](const auto wave) { return wave.averaged(place.value, blur).applied(place); };
        const Dual<2> step = section(wave_form(1.0F - riser, 0.0F, riser));
        const Dual<2> through = place - metal::floor(place.value);
        const bool lifted = curl * pitch * curl_reach > 0.0F;
        const auto curled = [&]() __attribute__((always_inline)) { return step * max(through, 1.0F - riser) * exp((through - 1.0F) * (pitch / curl_reach)) * (frequency_clamp(crossed) * curl); };
        const auto shadowed = [&] {
            const float beyond = through.value * pitch;
            return 0.5F * (1.0F - beyond * metal::rsqrt(beyond * beyond + curl * curl)) * layer.resolved.value;
        };
        return {
            .depth = loss - step * (1.0F - riser) * thickness,
            .broken = 1.0F - section(wave_form(0.0F, 1.0F - riser, 0.0F)),
            .lift = lifted ? curled() : Dual<2>(),
            .through = through,
            .light = lifted ? 1.0F - shadowed() : 1.0F
        };
    });
}

inline auto material_rings::settled(const Dual<2> inward) const -> Dual<2> {
    const auto place = placed(0.0F, 1.0F);
    const Dual<2> soaked = max(inward, 0.0F) / spacing;
    const Dual<2> order = growth > 0.0F ? log(soaked * growth + 1.0F) / log1p(growth) : soaked;
    const auto spread = place.filter(order);
    const Dual<2> width = max(spread.width, metal::sqrt(FLT_EPSILON));
    const float power = gathering + 1.0F;
    const Dual<2> cycle = order - metal::floor(order.value);
    const auto mass = [&](const Dual<2> end) {
        const float whole = metal::floor(end.value);
        return whole + powr(end - whole, power);
    };
    const auto interval = [&](const Dual<2> half_width) { return mass(cycle + half_width) - mass(cycle - half_width); };
    const Dual<2> deposit = mix(interval(0.5F * width), interval(1.5F * width) / 3.0F, 3.0F * spread.shoulder);
    return saturate(deposit / (power * width));
}

template <typename Read>
[[gnu::always_inline]] inline auto material_splitting::split(const Strata_point& sawn, const Surface_location& at, const Read read, const uint field, const float3 origin) const -> Split_face {
    return by_reference([&]() __attribute__((always_inline)) -> Split_face {
        constexpr float steepest = 0.35F;
        constexpr float skin = 0x1p-5F;
        const float3 outward = at.normal();
        const Dual<3> rough = walls.volume(at.shifted(origin), field);
        const Stratigraphy_sample met = read(sawn.raised(rough, outward));
        const Layer& layer = contact == material_contact_bed ? met.bed : met.lamina;
        const float facing = metal::dot(outward, layer.normal);
        const Dual<3> step = layer.thickness * layer.resolved * (metal::abs(facing) / metal::max(facing * facing, steepest * steepest));
        const Dual<3> passed = facing < 0.0F ? 1.0F - layer.place : layer.place;
        const auto standing = [&](const uint key, const float laid) { return laid * triangular_draw(unit_draws(key, field).x); };
        const float beside = standing(layer.beside, layer.drawn.y);
        const Dual<3> ends = (beside + layer.inside * (standing(layer.key, layer.drawn.x) - beside)) * layer.resolved * (raggedness * metal::sqrt(metal::max(1.0F - facing * facing, 0.0F)));
        const Dual<3> relief = rough - met.point.place().averaged(wave_form(1.0F - riser, 0.0F, riser), passed) * (1.0F - riser) * step + ends;
        return {sawn.raised(relief - step * skin, outward), relief};
    });
}

// --- [PLIES]

template <typename Beyond>
inline auto material_layup::run(const Beyond beyond) const -> Run {
    const auto next = [&](const uint index, const Run held) { return Run{plies.first[index + 1U], held.first + held.ply.plies(), held.top + held.ply.depth()}; };
    const material_ply face = plies.count > 0U ? material_ply(plies.first[0]) : material_ply{};
    return fold(Steps<field_rows_limit>(metal::subsat(plies.count, 1U)), Run{face, 0U, 0.0F}, next, beyond);
}

inline auto material_layup::whole() const -> Ply_stack {
    const Run last = run([](const Run) { return true; });
    const uint order = last.first + last.ply.plies();
    const float period = last.top + last.ply.depth();
    const uint laps = metal::max(repeats, 1U);
    const uint sides = symmetry == material_layup_symmetry_none ? 1U : 2U;
    const uint shared = uint(symmetry == material_layup_symmetry_odd);
    return {order, period, laps, sides * order * laps - shared, float(sides * laps) * period - float(shared) * last.ply.thickness};
}

inline auto material_layup::holds(const material_ply_body body) const -> bool {
    return row_where(plies, [&](const uint index) { return plies.first[index].body == body; }) < plies.count;
}

inline auto material_layup::seated(const Run held, const float steps, const uint lap, const bool turned, const Ply_stack stack) const -> Laid_ply {
    const uint place = lap * stack.order + held.first + uint(steps);
    const float above = float(lap) * stack.period + held.top + steps * held.ply.thickness;
    return {held.ply, turned ? stack.count - 1U - place : place, turned ? stack.depth - above - held.ply.thickness : above, held.ply.turn + steps * held.ply.crossing};
}

inline auto material_layup::laid(const uint index, const Ply_stack stack) const -> Laid_ply {
    const bool turned = index >= stack.order * stack.laps;
    const uint place = turned ? stack.count - 1U - index : index;
    const uint within = place % stack.order;
    const Run held = run([&](const Run at) { return within >= at.first + at.ply.plies(); });
    return seated(held, float(within - held.first), place / stack.order, turned, stack);
}

inline auto material_layup::met(const float below, const Ply_stack stack) const -> Laid_ply {
    const bool turned = below > float(stack.laps) * stack.period;
    const float within = turned ? stack.depth - below : below;
    const float lap = metal::clamp(metal::floor(safe_div(within, stack.period)), 0.0F, float(stack.laps - 1U));
    const float rest = within - lap * stack.period;
    const Run held = run([&](const Run at) { return rest >= at.top + at.ply.depth(); });
    return seated(held, metal::clamp(metal::floor(safe_div(rest - held.top, held.ply.thickness)), 0.0F, float(held.ply.plies() - 1U)), uint(lap), turned, stack);
}

inline auto material_layup::missed(const Surface_location& at, const uint element, const uint line, const Dual<2> parting) const -> Dual<2> {
    return with<&material_patches::seed>(dry, branch(element ^ seed ^ dry.seed, line))(at * float3(1.0F, 1.0F, 0.0F), parting);
}

template <typename Form>
[[gnu::always_inline]] inline auto material_layup::cut(const Surface_state& held, const uint joint, const Form form, const Dual<2> depth, const Dual<2> parting) const -> Surface_state {
    constexpr float easing = 8.0F;
    const Surface_location& at = held.stock;
    const Ply_stack stack = whole();
    const uint pressed = held.element ^ seed;
    const Dual<2> below = depth.without_unresolved_variance();
    const auto wandered = [&]() __attribute__((always_inline)) {
        const Dual<2> room = saturate(min(below, stack.depth - below) / (easing * waves.amplitude));
        return below + waves(at, branch(pressed, ~0U)).without_unresolved_variance() * room;
    };
    const Dual<2> level = waves.active() ? wandered() : below;
    const float3 through(0.0F, 0.0F, 1.0F);
    const Surface_location flat = at.moved(through, -level - at.along(through));

    const Laid_ply own = met(level.value, stack);
    const Dual<2> upper = own.index > 0U ? level - own.top : Dual<2>(INFINITY);
    const Dual<2> lower = own.index + 1U < stack.count ? own.top + own.ply.thickness - level : Dual<2>(INFINITY);
    const bool raised = upper.value < lower.value;
    const Dual<2> contact = raised ? upper : lower;
    const uint beside = raised ? own.index - 1U : own.index + 1U;

    const float seen = stack.count > 1U ? frequency_clamp(safe_div(metal::length(level.slope), own.ply.thickness)) : 1.0F;
    const Dual<2> beyond = shape_coverage(contact + 0.5F * bond);
    const Dual<2> filled = bond > 0.0F ? shape_coverage(contact - 0.5F * bond) - beyond : Dual<2>();
    const Dual<2> glued = filled * seen + metal::min(safe_div(bond, own.ply.thickness), 1.0F) * (1.0F - seen);
    const Dual<2> other = beyond / max(1.0F - filled, FLT_EPSILON) * seen + 0.5F * (1.0F - seen);

    const auto unfilled = [&](const uint line, const Dual<2> open) __attribute__((always_inline)) {
        const float hidden = open.value * safe_div(gap * gap, gap * gap + bond * bond);
        return held
            .with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::element, &Surface_state::pores, &Surface_state::hardness, &Surface_state::local_visibility>(
                adhesive.stated() ? adhesive.surface() : held.surface, joint, branch(pressed, 2U * line + 1U), open, adhesive.resistance(held.hardness), held.local_visibility * (1.0F - hidden))
            .raised(relief - open * gap);
    };
    const auto joined = [&](const uint step, const Surface_state& section) __attribute__((always_inline)) {
        const Laid_ply ply = step > 0U ? laid(beside, stack) : own;
        const Surface_location seat = ply.seat(flat);
        const Laid_ply::Piece piece = ply.piece(seat, branch(pressed, 2U * ply.index));
        const Surface_location within = seat.shifted(-float3(piece.middle, 0.0F));
        const auto unit = with<&Surface_unit::within>(held.unit, within * float3(1.0F, -1.0F, 1.0F));
        const Dual<2> open = ply.ply.opening > 0.0F ? shape_coverage(piece.inside) - shape_coverage(piece.inside + ply.ply.opening) : Dual<2>();
        const Surface_state solid = form(ply, held.with<&Surface_state::stock, &Surface_state::element, &Surface_state::unit>(seat, piece.key, unit));
        const Surface_state made = open.value > 0.0F ? covered(solid, unfilled(ply.index, 1.0F), open) : solid;
        return step > 0U ? covered(section, made, other) : made;
    };
    const Surface_state section = fold(Steps<2U>(other.value > 0.0F ? 2U : 1U), held, joined);
    const auto bonded = [&]() __attribute__((always_inline)) {
        const uint line = metal::min(own.index, beside);
        return covered(section, unfilled(line, missed(at, held.element, line, parting)), glued);
    };
    const Surface_state cured = glued.value > 0.0F ? bonded() : section;
    return cured.with<&Surface_state::unit>(held.unit);
}

#endif
