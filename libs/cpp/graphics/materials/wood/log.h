#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/fibers/blades.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "sawing.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_whorl_branches = 32 };

#ifdef __METAL_VERSION__
constexpr constant float wall_density = 1.54F;
constexpr constant float densest_tissue = 1.1F;
constexpr constant float cellulose_index = 1.53F;
constexpr constant float vessel_element = 0.0005F;
constexpr constant float taper_factor = 5.0F / 6.0F;
constexpr constant float mean_sunk = 4.0F * M_1_PI_F / 3.0F;
constexpr constant float light_spread = 2.5F;
constexpr constant float end_absorption = 2.0F;
constexpr constant float2 wood_hardness(0.08F, 0.35F);
constexpr constant float pith_solid = 0.12F;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_wood : uint32_t { material_wood_grain, material_wood_knot, material_wood_joint } material_wood;

// --- [ANATOMY]

typedef struct SUBJECT(pattern) material_rays {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance from one ray to the next along a line around the stem, 0 for none") USUAL(0.0001F, 0.01F);
    float height PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Median height along the stem") USUAL(0.0003F, 0.05F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Median width around the stem") USUAL(0.00001F, 0.0005F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Halvings and doublings their sizes reach either side of the median") USUAL(0.0F, 1.5F);
    float storied PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Rays scattered along the stem at 0, neighbors in level rows at 1, which cross a face as ripple marks");
#ifdef __METAL_VERSION__
    auto share() const -> float { return pitch > 0.0F ? metal::min(2.0F / 3.0F * width * bounded_moment(2.0F * spread) / pitch, 1.0F) : 0.0F; }
#endif
} material_rays;

typedef struct SUBJECT(pattern) material_vessels {
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Median width of a tube or strand that runs along the grain, 0 for none") USUAL(0.00002F, 0.0015F);
    float crowding PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Number of them on a square millimeter, 0 for none") USUAL(0.5F, 200.0F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings and doublings their widths reach either side of the median") USUAL(0.2F, 1.0F);
    float disorder PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Farthest one stands from an even grid, in spacings") USUAL(0.1F, 0.3F);
    float weave PARAMETER(parameter_unit_one, 0.0F, 0.25F, "Distance one weaves aside along the stem, in spacings") USUAL(0.0F, 0.2F);
    float element PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of one open cell, 0 for the half millimeter of a vessel") USUAL(0.0F, 0.001F);
    float run PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance along one from a plug of tyloses or gum to the next, toward which it narrows, 0 for open ones") USUAL(0.005F, 0.03F);
    float plugged PARAMETER(parameter_unit_one, 0.0F, 0.6F, "Share of its length those plugs close");
#ifdef __METAL_VERSION__
    auto cell() const -> float { return element > 0.0F ? element : vessel_element; }

    auto closed() const -> float { return run > 0.0F ? 1.0F - (1.0F - plugged) * taper_factor : 0.0F; }

    auto pitch() const -> float { return metal::sqrt(safe_div(1.0e-6F, crowding, INFINITY)); }

    auto share() const -> float { return M_PI_4_F * 1.0e+6F * diameter * diameter * bounded_moment(2.0F * spread) * crowding * (1.0F - closed()); }

    auto mean(const Dual<2> occupied, const float slant) const -> struct Lumen_sample;

    template <typename Present>
    auto cut(const struct Grain_point& at, const float2 facing, const float straight, const uint field, const Present present) const -> struct Lumen_sample;

    template <typename Present>
    auto seen(const struct Grain_point& at, const float2 facing, const float straight, const uint field, const Dual<2> occupied, const Present present) const -> struct Lumen_sample;
#endif
} material_vessels;

typedef struct SUBJECT(pattern) material_log_anatomy {
    packed_float3 heartwood COLOR("Mean color of planed heartwood, linear Rec.709");
    packed_float3 sapwood COLOR("Mean color of planed sapwood");
    packed_float3 extractive COLOR("Color of wood soaked in extractives");
    packed_float3 deposit COLOR("Color of the gum, chalk, resin or tyloses in a vessel");
    packed_float3 pith COLOR("Color of the soft core of a stem or branch");
    float pith_width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Width of that core, 0 for none") USUAL(0.0F, 0.008F);
    float earlywood_density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Density of the wood that opens a year over that of water") USUAL(0.25F, 1.0F);
    float latewood_density PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Density of the wood that closes a year over that of water") USUAL(0.5F, 1.1F);
    float extractive_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the planed heartwood extractives soak, which its mean color holds") USUAL(0.0F, 0.6F);
    float deposit_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of a vessel deposits fill");
    float ring PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Mean width of a year") USUAL(0.0005F, 0.008F);
    float latewood PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mean share of a year its latewood takes") USUAL(0.05F, 0.7F);
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a year over which earlywood turns into latewood") USUAL(0.02F, 0.8F);
    float affinity PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Side of a year extractives settle in, the latewood at 1, the pores that open it at -1, both alike at 0");
    float living PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Width of the sapwood under the bark") USUAL(0.01F, 0.1F);
    float living_variety PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Further spread of absorption from tree to tree in that sapwood, over that of the heartwood") USUAL(0.0F, 0.8F);
    float fiber PARAMETER(parameter_unit_meter, 0.0F, 0.0002F, "Width of one fiber with its walls, whose cut lumens furrow a face seen close, 0 leaving their mean") USUAL(0.000015F, 0.00006F);
    float fiber_length PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Length of one") USUAL(0.0005F, 0.006F);
    material_vessels earlywood_vessels MEANING("Vessels, or resin canals, where a year opens");
    material_vessels latewood_vessels MEANING("Vessels where a year closes, none stated for wood whose vessels stay alike through it");
    float rows PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Rows of earlywood vessels that open a year, 0 spreading them through it") USUAL(0.0F, 4.0F);
    float spiral PARAMETER(parameter_unit_radian, -0.7854F, 0.7854F, "Mean angle fibers wind about the stem") USUAL(-0.1F, 0.1F);
    float interlock PARAMETER(parameter_unit_radian, 0.0F, 0.7854F, "Angle fibers lean to either side of that mean in turn") USUAL(0.0F, 0.35F);
    float interlock_span PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Growth between two layers leaning the same way") USUAL(0.01F, 0.06F);
    material_rays broad_rays;
    material_rays fine_rays;
    float chatoyance PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Light its fibers flash back over what the mean wood does, less in the denser wood of a year") USUAL(0.5F, 1.8F);
    float ray_tone PARAMETER(parameter_unit_one, -0.9F, 4.0F, "Change of the light ray tissue absorbs from the wood around it, paler below 0") USUAL(-0.5F, 1.0F);
    float radial_shrinkage PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Width lost across the rings from green to ovendry") USUAL(0.02F, 0.06F);
    float tangential_shrinkage PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Width lost along the rings from green to ovendry") USUAL(0.04F, 0.12F);
#ifdef __METAL_VERSION__
    auto zone() const -> float { return rows > 0.0F ? rows * earlywood_vessels.pitch() : INFINITY; }

    auto porous() const -> float { return rows > 0.0F ? metal::min(zone() / ring, 1.0F) : 1.0F - latewood * float(latewood_vessels.diameter > 0.0F); }

    auto closing_density(const float strength) const -> float;

    auto packed(const float late) const -> float {
        const auto between = [](const float density, const material_vessels open) { return metal::min(density / (1.0F - metal::min(open.share(), 0.9F)), densest_tissue); };
        return metal::mix(between(earlywood_density, earlywood_vessels), between(latewood_density, rows > 0.0F || latewood_vessels.diameter > 0.0F ? latewood_vessels : earlywood_vessels), late);
    }

    auto reflectance(const float3 ratio, const float density) const -> float3;

    auto tissue(const float ripe) const -> float3;
#endif
} material_log_anatomy;

// --- [GROWTH]

typedef struct SUBJECT(form) material_branch {
    float height PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place up the stem where one limb leaves the pith, unread where whorls repeat") USUAL(-1.5F, 1.5F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Side of the stem that limb leaves on, 0 toward the face of a board from no other side");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height between whorls grown by chance, 0 for one limb at its place") USUAL(0.2F, 3.0F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Departure of a whorl from its height over the spacing") USUAL(0.1F, 0.4F);
    uint32_t count PARAMETER(parameter_unit_one, 0U, material_whorl_branches, "Branches in a whorl") USUAL(0U, 8U);
    float size PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Growth over that of the stem, near 1 for a fork") USUAL(0.03F, 0.3F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Halvings and doublings the sizes in a whorl reach");
    float rise PARAMETER(parameter_unit_radian, -1.4F, 1.4F, "Angle it climbs from level") USUAL(0.1F, 1.2F);
    float life PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Distance along it at which it died, its knot being loose beyond") USUAL(0.05F, 0.5F);
    float shed PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Distance along it at which the stem grew over its stump") USUAL(0.1F, 1.0F);
} material_branch;

ROWS(material_branch);

typedef struct SUBJECT(pattern) material_branches {
    material_branch_rows limbs MEANING("Whorls that grew by chance and limbs that stand where the maker put them, in every tree");
    packed_float3 color COLOR("Color of branch wood soaked in resin");
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a knot that resin soaks, half as much at its middle");
    float lead PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Growth of the stem over that of the tip of a branch, which closes the rings of a knot into arcs") USUAL(0.03F, 0.2F);
    float collar PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Distance over which rings of stem and branch flow together, over the radius of the knot") USUAL(0.5F, 3.0F);
    float trail PARAMETER(parameter_unit_one, 0.0F, 10.0F, "How much farther along the stem than around it they do") USUAL(0.0F, 3.0F);
    float bark PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Bark a loose knot keeps") USUAL(0.0003F, 0.002F);
} material_branches;

typedef struct SUBJECT(pattern) material_years {
    material_rhythm rhythm MEANING("Years on years, thickness and extent in mean years");
    material_variation latewood MEANING("Share of latewood");
    material_variation extractives MEANING("Load of extractives");
    material_variation density MEANING("Strength of latewood");
    float vigor PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Halvings and doublings the mean width of a year reaches from tree to tree") USUAL(0.0F, 1.2F);
    float youth PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Extra width of the years beside the pith over that of the years far from it") USUAL(0.0F, 1.0F);
    float youth_reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Growth over which that extra width falls to a third") USUAL(0.02F, 0.12F);
} material_years;

typedef struct SUBJECT(form) material_stem {
    material_years years MEANING("Good and bad years");
    material_fold swells MEANING("Undulation of the bark while it grew");
    material_branches branches;
    float radius PARAMETER(parameter_unit_meter, 0.001F, 5.0F, "Radius under the bark") USUAL(0.1F, 0.6F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Radius lost over height") USUAL(0.003F, 0.03F);
    float eccentricity PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Growth on the favored side over the mean, which moves the pith off center") USUAL(0.0F, 0.3F);
    float reaction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a year that turns to dense wood on the favored side, as in a leaning conifer") USUAL(0.0F, 0.5F);
    float sweep PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the pith strays from a straight line") USUAL(0.002F, 0.05F);
    float sweep_span PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Height over which it strays") USUAL(0.3F, 4.0F);
} material_stem;

typedef struct SUBJECT(pattern) material_buds {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between buds over the bark, 0 for none") USUAL(0.004F, 0.03F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the places that hold one");
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the dimple a bud leaves in every year") USUAL(0.001F, 0.01F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of that dimple") USUAL(0.0005F, 0.01F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings and doublings their sizes reach either side of that width") USUAL(0.0F, 1.0F);
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of the dark pin at its middle over its size");
    float cluster PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the clusters buds gather in, 0 spreading them evenly");
    float clustering PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast between those clusters and clear wood");
    float swelling PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height the years rise where buds crowd, which curls the grain around a cluster") USUAL(0.0F, 0.02F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Further light wood absorbs where a dimple turns its years on edge, over what it absorbs lying flat, which rings an eye") USUAL(0.0F, 8.0F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a pin's outline from round, over its size");
    float stretch PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Length of a dimple along the stem over its width, 1 for a round eye and 2 to 4 for the pillows of pommele") USUAL(1.0F, 4.0F);
} material_buds;

typedef struct SUBJECT(pattern) material_fibers {
    float bundle PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Width of the widest bundle of fibers") USUAL(0.0003F, 0.003F);
    float length PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Length of a bundle, and of the run a vessel keeps before it weaves aside") USUAL(0.01F, 0.2F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Hurst exponent of the contrast between bundles, 1 where it drifts smoothly, 0.4 for a ragged one and 4 for bundles of one size alone")
        USUAL(0.3F, 1.0F);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of density between bundles") USUAL(0.02F, 0.3F);
    float fray PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance a bundle strays through the years, which frays their edges on a face") USUAL(0.0F, 0.0005F);
    float swelling PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height solid wood stands above hollow wood once cut") USUAL(0.0F, 0.0001F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness along a cut fiber") USUAL(0.25F, 0.6F);
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the diffuse light of a cut fiber") USUAL(0.2F, 0.8F);
    float slope PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Root mean square slope across the walls of cut fibers, which stretches a highlight") USUAL(0.05F, 0.6F);
    float light_depth PARAMETER(parameter_unit_meter,
        0.0F,
        0.01F,
        "Depth light reaches into cut wood and returns from, over which a ray fades as it dives under the face. It wanders sideways 2.5 times as far, so narrower pores show no light and "
        "shade") USUAL(0.0F, 0.0003F);
    float straying PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Root mean square slope at which rays stray from their radii as the stem grows, which ends a fleck on a face cut along them")
        USUAL(0.0F, 0.05F);
    float luster PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the light wood returns that the mean wood flashes back in a band across its fibers, which turns with them and stays under a clear film")
        USUAL(0.3F, 0.9F);
    float unlikeness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings and doublings that flash reaches from one log to another of its kind") USUAL(0.0F, 0.6F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between boards") USUAL(0.0F, 0.3F);
    float hue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread between boards of how much more blue than red they absorb, which leaves one redder and the next grayer without darkening either")
        USUAL(0.0F, 0.3F);
    float soaking PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of extractives between boards") USUAL(0.0F, 0.6F);
    float clouding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between clouds inside a board") USUAL(0.0F, 0.2F);
    float cloud PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Width of a cloud") USUAL(0.02F, 0.2F);
    float cloud_length PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Length of a cloud along the stem over its width") USUAL(1.0F, 10.0F);
#ifdef __METAL_VERSION__
    auto sample_mottle(const Surface_location& at, const uint field) const -> float;
    auto faced(const Surface_state& held, const Surface_location at, const float3 axis, const struct Cut_wood& wood) const -> Surface_state;
#endif
} material_fibers;

typedef struct SUBJECT(pattern) material_log_grain {
    material_fold waves MEANING("Waves of the fibers, short along the stem for curl");
    material_buds buds;
    material_fibers fibers;
    float direction PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Direction fibers wave in, 0 around the stem for curl and 1.57 outward for quilt");
    float breaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wave lost in the layers where interlocked fibers lean the other way, which breaks curl into stripes, mottle and bee's wing");
} material_log_grain;

// --- [DEFECTS]

typedef struct SUBJECT(age) material_shakes {
    uint32_t count PARAMETER(parameter_unit_one, 0U, 32U, "Radial splits in the stem and each knot, 0 for sound wood");
    float inward PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share that open at the bark and taper toward the pith, the rest opening at the pith");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Median distance they run in the stem, a knot scaling it by its growth") USUAL(0.02F, 0.3F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Halvings and doublings that distance reaches either side of the median") USUAL(0.0F, 1.5F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Mean opening at the wide end of a split") USUAL(0.0005F, 0.004F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Depth of a split over its width") USUAL(2.0F, 10.0F);
#ifdef __METAL_VERSION__
    auto opened(const struct Grain_point& at, const Dual<2> beyond, const float scale, const uint field) const -> struct Lumen_sample;
#endif
} material_shakes;

typedef struct SUBJECT(age) material_borers {
    packed_float3 dust COLOR("Color of the dust packed behind them");
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Median width of a tunnel") USUAL(0.0008F, 0.006F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Halvings and doublings their widths reach either side of the median") USUAL(0.0F, 0.5F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between tunnels, 0 for none") USUAL(0.01F, 0.2F);
    float run PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance a tunnel keeps to one side before it turns") USUAL(0.02F, 0.3F);
    float packed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of a tunnel dust fills");
    float crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tunnels that run across the stem, which open round holes in a face along it");
    float sapwood PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Wood they keep to: sapwood alone at 1, heartwood alone at -1, both at 0");
} material_borers;

typedef struct SUBJECT(age) material_log_stain {
    packed_float3 color COLOR("Color of the wood it soaked");
    packed_float3 border COLOR("Color of the line it ends on");
    material_patches places MEANING("Places in the stem it reached, stretched along the grain, a share of 0 for none");
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way it turned that wood to its color");
    float radial PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Length of such a place along the rays over its width, wedges that narrow toward the pith above 1") USUAL(1.0F, 8.0F);
    float line PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of that line, 0 for none") USUAL(0.0F, 0.0015F);
    float sapwood PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Wood it keeps to: sapwood alone at 1, heartwood alone at -1, both at 0");
#ifdef __METAL_VERSION__
    auto reached(const struct Grain_point& at, const float radius, const uint field) const -> float2;
#endif
} material_log_stain;

typedef struct material_log_defects {
    material_shakes shakes;
    material_borers borers;
    material_log_stain stain MEANING("Mineral streak, blue stain or spalting");
} material_log_defects;

typedef struct ROLE(substance, 0.3F) SUBJECT(form) material_log {
    material_stem stem;
    material_log_anatomy wood;
    material_log_grain grain;
    material_log_defects defects;
    float riven PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way the face follows the waves of the fibers, as wood split along them does, 0 for a sawn face");
    float drying PARAMETER(
        parameter_unit_one, -1.0F, 1.0F, "Share of the way from green to ovendry the boards dried since they were laid, which cups, twists and parts them, damp ones swelling below 0")
        USUAL(-0.1F, 0.4F);
    uint32_t waned PARAMETER(parameter_unit_one, 0U, 1U, "1 where the face ends with the wood of its stem, as a slab with a live edge and the end of a log do, 0 for boards cut square");
    uint32_t trees PARAMETER(parameter_unit_one, 0U, 1000000U, "Further trees the boards come from");
    uint32_t seed SEED("Draw of the trees");
#ifdef __METAL_VERSION__
    auto grown(const Surface_state& held, const struct Wood_cut& cut) const -> Surface_state;
    auto dried(const Surface_state& board, const struct Wood_cut& cut) const -> Surface_state;
#endif
    STAGE
} material_log;

#ifdef __METAL_VERSION__

// --- [SAMPLES]

struct Grain_point {
    Dual<2> growth;
    Dual<2> along;
    Dual<2> across;
    Dual<2> through;

    auto section() const -> float2 { return float2(across.value, through.value); }

    auto pixel() const -> Dual<2> {
        const auto span = [](const Dual<2> axis) { return length(gradient(axis.without_unresolved_variance())); };
        return max(max(span(across), span(through)), metal::sqrt(12.0F * metal::max(across.variance, through.variance)));
    }

    [[gnu::always_inline]] auto coordinates() const -> Dual_vector<3, 2> { return {{{along, across, through}}}; }

    auto location(const float outward = 1.0F) const -> Surface_location { return Surface_location::of(coordinates(), outward); }

    [[gnu::always_inline]] auto wedged(const float reach, const float radial) const -> Grain_point {
        const Dual<2> gain = 1.0F / radial + (reach * (1.0F - 1.0F / radial)) / max(length(across, through), FLT_EPSILON);
        return {growth, along, across * gain, through * gain};
    }

    [[gnu::always_inline]] auto wound(const Dual<2> lean, const float core) const -> Grain_point {
        const Dual<2> radius = length(across, through);
        const Dual<2> angle = along * (lean * M_1_PI_F) / max(radius, core);
        const Dual<2> x = cospi(angle);
        const Dual<2> y = cospi(angle - 0.5F);
        return {growth, along, across * x - through * y, across * y + through * x};
    }
};

struct Stem_point {
    Dual<3> growth;
    Dual<3> along;
    Dual<3> across;
    Dual<3> through;
    Dual<2> knot = 0.0F;
    float bark = 0.0F;
    float resin = 0.0F;
    uint limb MEANING("Name of the branch it lies in, 0 for the stem") = 0U;
    float size MEANING("Growth of that branch over that of the stem") = 1.0F;
    Dual<3> swing MEANING("Way interlocked fibers lean in this layer, from -1 to 1") = 0.0F;
    Dual<3> cleft MEANING("Meters a face split along the fibers stands over a flat one") = 0.0F;

    [[gnu::always_inline]] auto drawn(const Dual<3> thicker, const Dual<3> up, const Dual<3> right, const Dual<3> out) const -> Stem_point {
        return with<&Stem_point::growth, &Stem_point::along, &Stem_point::across, &Stem_point::through>(*this, growth + thicker, along + up, across + right, through + out);
    }

    [[gnu::always_inline]] auto moved(const float3 step) const -> Stem_point {
        const auto carried = [&](const Dual<3> axis) { return Dual<3>(metal::dot(axis.slope, step)); };
        return with<&Stem_point::swing>(drawn(carried(growth), carried(along), carried(across), carried(through)), swing + carried(swing));
    }

    [[gnu::always_inline]] auto on(const Wood_cut& cut) const -> Grain_point {
        return {composed<3>(growth, cut.point) + cut.pith, composed<3>(along, cut.point), composed<3>(across, cut.point), composed<3>(through, cut.point)};
    }
};

struct Lumen_sample {
    Dual<2> share MEANING("Share of the face they open") = 0.0F;
    Dual<2> depth MEANING("Mean meters they reach below the whole face") = 0.0F;
    Dual<2> lit MEANING("Meters of that depth light fills from inside the body, its hidden part what that takes off the relief") = 0.0F;

    [[gnu::always_inline]] friend auto operator*(const Lumen_sample& a, const Dual<2> weight) -> Lumen_sample { return {a.share * weight, a.depth * weight, a.lit * weight}; }

    [[gnu::always_inline]] friend auto operator+(const Lumen_sample& a, const Lumen_sample& b) -> Lumen_sample { return {a.share + b.share, a.depth + b.depth, a.lit + b.lit}; }

    [[gnu::always_inline]] auto crossed(const Lumen_sample& later) const -> Lumen_sample {
        const Dual<2> left = 1.0F - later.share;
        return {share + later.share * (1.0F - share), depth * left + later.depth, lit * left + later.lit};
    }
};

struct Latewood_band {
    Dual<2> share;
    Step_shape onset;

    static auto of(const Dual<2> share, const float onset) -> Latewood_band {
        const float span = metal::max(metal::min(onset, 2.0F * metal::min(share.value, 1.0F - share.value)), FLT_EPSILON);
        return {share, {1.0F - share.value - 0.5F * span, 1.0F - share.value + 0.5F * span}};
    }

    auto at(const float place) const -> float { return onset.integral(metal::fract(place)).z; }

    auto averaged(const Dual<2> phase, const bool resolved) const -> Dual<2> {
        const auto banded = [&] {
            const Repeated<Profile<Step_shape>> years{{onset}};
            const auto whole = years.whole();
            const Dual<2> mean = share + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), whole.variance) + unresolved_slopes(phase, whole.slope_variance);
            return resolved ? years(phase) : mean;
        };
        return share.value > 0.0F && share.value < 1.0F ? banded() : share;
    }
};

struct Growth_ring_sample {
    float phase;
    float width;
    bool resolved;
    Latewood_band rows;
    Dual<2> closed;
    Dual<2> late;
    Dual<2> share;
    float4 grade;
};

struct Wood_sample {
    Dual<2> solid MEANING("Share of the body its cell walls take");
    Lumen_sample pore MEANING("Cells and splits that stand open in the face"){};

    [[gnu::always_inline]] static auto met(const Surface_state& held) -> Wood_sample {
        const Dual<2> open = held.opened();
        return {saturate((held.hardness - wood_hardness.x) * (1.0F / wood_hardness.y)), {open, held.pore_depth * open, held.pore_light}};
    }

    [[gnu::always_inline]] auto split(const Lumen_sample& later) const -> Wood_sample { return {solid, pore.crossed(later)}; }

    [[gnu::always_inline]] auto in(const Surface_state& held) const -> Surface_state {
        return held.with<&Surface_state::pores, &Surface_state::cells, &Surface_state::pore_depth, &Surface_state::pore_light, &Surface_state::hardness>(
            mix(1.0F - solid, 1.0F, pore.share), 1.0F - solid, safe_div(pore.depth, pore.share.without_unresolved_variance()), pore.lit, wood_hardness.x + solid * wood_hardness.y);
    }

    auto softness() const -> Dual<2> {
        constexpr float hollowest = 0.8F;
        return min(squared((1.0F - solid) * (1.0F / hollowest)), 1.0F);
    }
};

struct Cut_wood {
    uint kind;
    Wood_sample cells;
    float3 tint MEANING("Color of the walls between the open cells");
    float3 floor MEANING("Color the open ones show");
    float mouth MEANING("Share of the light in them their mouths let out");
    Dual<2> relief;
    float flash MEANING("Light the whole face flashes back over what the mean wood does");
    Dual<2> furrows MEANING("Single fibers it was cut through, as steep as 1 in the mean, and nothing where they are finer than the pixel") = 0.0F;
    float resolved = 0.0F;
    packed_float3 ray MEANING("Way the cells of a ray run"){0.0F, 0.0F, 0.0F};
    float radiating MEANING("Share of the face those cells take") = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LUMEN_OPTICS]

static inline auto lumen_mouth(const float slant, const float depth, const float sunk = mean_sunk) -> float {
    constexpr float overhung = 0.4F;
    const float closing = metal::saturate(sunk);
    return metal::mix(1.0F / (1.0F + 4.0F * depth), 1.0F - closing * (1.0F - overhung * closing * (1.0F - closing)), slant);
}

MEANING("Share of the depth of an opening that light fills from inside the body, as it soaks through walls that stand closer than it wanders") static inline auto inner_light(
    const float width, const float reach) -> float {
    return 4.0F * reach * reach / (width * width + 4.0F * reach * reach + FLT_MIN);
}

MEANING("What light fills of openings of that depth, to that share of it") static inline auto lit_depth(const Dual<2> depth, const float light) -> Dual<2> {
    const float hidden = light * (2.0F - light);
    return {depth.value * light, depth.slope * light, depth.curvature * light, depth.variance * hidden, depth.slope_covariance * hidden};
}

static inline auto lumen_light(const float3 wall, const float mouth) -> float3 { return wall * mouth / (1.0F - wall * (1.0F - mouth)); }

static inline auto between_lumens(const float3 mean, const float mouth, const float open, const float dark) -> float3 {
    const float3 linear = 1.0F - open + open * (1.0F - dark) * mouth + mean * (1.0F - mouth);
    return safe_div(2.0F * mean, linear + metal::sqrt(metal::max(linear * linear - 4.0F * (1.0F - open) * (1.0F - mouth) * mean, 0.0F)));
}

[[gnu::always_inline]] static inline auto with_lumens(const shading_surface_properties& face, const float3 floor, const float mouth, const float share) -> shading_surface_properties {
    const auto lumen = with<&shading_surface_properties::base, &shading_surface_properties::specular, &shading_surface_properties::roughness>(
        face, float4(floor, face.base.a), float4(face.specular.rgb, face.specular.a * mouth), 1.0F);
    return phase_mixed(face, lumen, share);
}

// --- [GROWTH]

[[gnu::always_inline]] static inline auto sample_buds(const material_buds buds, const Stem_point& stem, const float radius, const metal::float2x3 pixel, const uint field) -> Stem_point {
    const float count = metal::max(metal::rint(math_tau * radius / buds.spacing), 3.0F);
    const Dual<3> around = turn(stem.across, stem.through) * count;
    const Dual<3> along = stem.along / (buds.spacing * buds.stretch);
    const float2 first = metal::floor(float2(along.value, around.value));
    const Dual<3> reach = length(stem.across, stem.through);
    const Dual<3> radial = reach.value > 0.0F ? stem.across / reach : Dual<3>();
    const Dual<3> transverse = reach.value > 0.0F ? stem.through / reach : Dual<3>();
    const auto bark = placed(Dual_vector<3, 3>{{{stem.along, radial * radius, transverse * radius}}}, pixel);
    const auto span = [&](const Dual<3> axis) { return length(bark.step(axis, 0), bark.step(axis, 1)); };
    const Dual<3> width = buds.spacing * max(span(along), span(around));
    const Dual<3> seen = smootherstep(saturate(2.0F * (1.0F - width / metal::min(buds.spacing, buds.size))));
    const auto clustered = [&] {
        const auto crowd = gradient_noise(field).scaled(1.0F / buds.cluster)(bark);
        const float odds = buds.share * metal::exp(buds.clustering * (crowd.value - 0.5F * buds.clustering));
        const float share = odds / (1.0F - buds.share + odds);
        const float rate = buds.clustering * share * (1.0F - share);
        return crowd.mapped(share, rate, buds.clustering * rate * (1.0F - 2.0F * share));
    };
    const Dual<3> likely = buds.cluster * buds.clustering > 0.0F && buds.share < 1.0F ? clustered() : Dual<3>(buds.share);
    const Dual<3> blur = min(span(likely), 2.0F * min(likely, 1.0F - likely));
    const float lobed = buds.raggedness * buds.core > 0.0F ? buds.raggedness * gradient_noise(branch(field, 1U)).scaled(2.0F / buds.size)(bark).value : 0.0F;
    const float core = buds.core * metal::max(1.0F + lobed, 0.0F);
    constexpr uint cells = 3U;
    constexpr float cutoff = float(cells * cells);
    const float diameter = buds.size / buds.spacing;
    const auto averaged = [&] {
        constexpr float tail = 60.0F / (cutoff * cutoff * cutoff);
        constexpr float even = 1.0F + 12.0F / (cutoff * cutoff);
        const float integral = 1.0F - tail * (even - 6.0F / cutoff - metal::exp(-cutoff) * (even + 6.0F / cutoff));
        const float area = M_PI_4_F * diameter * diameter;
        const float lift = metal::min(area * integral * bounded_moment(3.0F * buds.spread), float(cells * cells) * bounded_moment(buds.spread));
        const float pin = 0.7F * metal::saturate(area * likely.value * core * core * bounded_moment(2.0F * buds.spread));
        return float2(buds.depth * lift, pin);
    };
    const float2 mean = seen.value < 1.0F ? averaged() : float2(0.0F);
    const Dual<3> swell = likely * (buds.swelling + (1.0F - seen) * mean.x);
    const float dark = (1.0F - seen.value) * mean.y;
    const Stem_point grown = with<&Stem_point::growth, &Stem_point::resin>(stem, stem.growth + swell, metal::max(stem.resin, dark));
    return fold(Steps<cells * cells>(seen.value > 0.0F ? cells * cells : 0U), grown, [&](const uint index, const Stem_point& held) __attribute__((always_inline)) {
        const float2 cell = first + float2(index % cells, index / cells) - 1.0F;
        const float4 draw = unit_draws(int4(int(cell.x), int(cell.y - count * metal::floor(cell.y / count)), 0, 0), field);
        const auto dimpled = [&]() __attribute__((always_inline)) -> Stem_point {
            const float size = metal::exp2(buds.spread * triangular_quantile(draw.z));
            const Dual<3> present = draw.w > likely.value - 0.5F * blur.value ? smootherstep(saturate(0.5F + (likely - draw.w) / blur)) : Dual<3>(1.0F);
            const Dual<3> u = along.without_unresolved_variance() - cell.x;
            const Dual<3> v = around.without_unresolved_variance() - cell.y;
            const float scale = 2.0F / (diameter * size);
            const Dual<3> apart = (squared(u - draw.x) + squared(v - draw.y)) * (scale * scale);
            const auto window = [](const Dual<3> x) { return smootherstep(saturate(3.0F - 2.0F * abs(x - 0.5F))); };
            const Dual<3> patch = seen * present * window(u) * window(v);
            const float rim = (core - metal::sqrt(apart.value)) * 0.5F * buds.size * size;
            const float paling = metal::mix(1.0F, 0.4F, metal::saturate(safe_div(apart.value, core * core)));
            const float pin = core > 0.0F ? patch.value * paling * metal::saturate(0.5F + safe_div(rim, width.value, metal::sign(rim))) : 0.0F;
            const Dual<3> parting = patch * exp(-apart) * smootherstep(saturate(1.0F - apart / cutoff));
            const Dual<3> aside = (v - draw.y) * buds.spacing * parting;
            return with<&Stem_point::resin>(held.drawn(parting * (buds.depth * size), 0.0F, aside * transverse, -aside * radial), metal::max(held.resin, dark + pin));
        };
        return draw.w < likely.value + 0.5F * blur.value ? dimpled() : held;
    });
}

struct Grown_branch {
    static constexpr constant float influence = 5.0F;
    float seat;
    float2 heading;
    float2 climb;
    float size;
    float life;
    float shed;
    uint name;

    static auto of(const material_branch limb, const int whorl, const uint index, const uint field) -> Grown_branch {
        const bool scattered = limb.spacing > 0.0F;
        const uint4 key = hashed(int4(whorl, int(index), 0, 1), field);
        const float4 shared = scattered ? unit_draws(int4(whorl, 0, 0, 0), field) : float4(0.5F);
        const metal::float2x4 draw = scattered ? paired_draws(key) : metal::float2x4(float4(0.5F), float4(0.5F));
        const float life = limb.life * (0.5F + draw[0].z);
        return {
            scattered ? (float(whorl) + 0.5F + limb.stagger * (shared.y - 0.5F + limb.stagger * (draw[1].x - 0.5F))) * limb.spacing : limb.height,
            bearing(scattered ? math_tau * (shared.x + (float(index) + 0.5F * draw[0].x) / float(limb.count)) : limb.direction + M_PI_2_F),
            bearing(limb.rise),
            limb.size * metal::exp2(limb.spread * triangular_quantile(draw[0].y)),
            life,
            metal::max(limb.shed * (0.5F + draw[0].w), life),
            metal::max(key.w, 1U)
        };
    }

    [[gnu::always_inline]] auto joined(const material_branches& set, const Stem_point& stem, const Stem_point& held, const float eccentricity, const Wood_cut& cut) const -> Stem_point {
        const float flattening = 1.0F / (1.0F + set.trail);
        const float growth = size * (climb.x - set.lead);
        const float level = stem.along.value - seat;
        const float2 plan = float2(stem.across.value, stem.through.value) * rotation(heading);
        const float2 stalk(level * climb.y + plan.x * climb.x, level * climb.x - plan.x * climb.y);
        const float thick = metal::min(stalk.x, life) * growth;
        const bool present =
            stalk.x > 0.0F && metal::length(float2(plan.y, stalk.y * flattening)) + stalk.y * eccentricity < thick * (1.0F + influence * set.collar) && stalk.x < shed + influence * thick;

        const auto met = [&]() __attribute__((always_inline)) -> Stem_point {
            const Dual<3> up = stem.along - seat;
            const Dual<3> out = stem.across * heading.x + stem.through * heading.y;
            const Dual<3> side = stem.through * heading.x - stem.across * heading.y;
            const Dual<3> run = up * climb.y + out * climb.x;
            const Dual<3> rise = up * climb.x - out * climb.y;
            const Dual<3> radius = max(length(side, rise) + rise * eccentricity, FLT_EPSILON);
            const Dual<3> reach = min(run, life) * growth;
            const Dual<3> flow = reach * set.collar;
            const bool live = run.value < life;
            const Dual<3> scar = max(run - shed, 0.0F) / reach;
            const Dual<3> healed = exp(-squared(scar));
            const Dual<3> apart = max(length(side, rise * flattening) + rise * eccentricity - reach, 0.0F);
            const Dual<3> lift = flow.value > 0.0F ? flow * exp(-apart / flow) * healed * 0.5F : Dual<3>(0.0F);
            const Dual<2> rim = composed<3>(Stem_section<3>{radius, 2.0F * reach, run - shed}.edge(reach), cut.point);
            const bool within = run.value < shed && rim.value < 0.0F;
            const Dual<2> knot = run.value < shed ? shape_coverage(rim) : Dual<2>();
            const float bark = run.value < shed && !live ? shape_coverage(rim - set.bark).value - knot.value : 0.0F;
            const float ripening = metal::min(radius.value / reach.value, 1.0F);
            const Dual<3> collar = max(reach + flow, FLT_EPSILON);
            const Dual<3> give = exp(-squared(apart / collar)) * healed;
            const Dual<3> aside = side * give;
            const Dual<3> around = rise * give;
            const float soaked = metal::max(knot.value * set.stain * metal::mix(0.5F, 1.0F, ripening * ripening), bark);
            const auto entered = [&]() __attribute__((always_inline)) {
                return with<&Stem_point::growth, &Stem_point::along, &Stem_point::across, &Stem_point::through, &Stem_point::limb, &Stem_point::size, &Stem_point::swing>(
                    held, live ? held.growth - lift + (radius - reach) / size : radius / size - cut.pith, run, side, rise, name, size, 0.0F);
            };
            return with<&Stem_point::knot, &Stem_point::bark, &Stem_point::resin>(
                within ? entered() : held.drawn(-lift, -around * climb.x, aside * heading.y, -aside * heading.x), max(held.knot, knot), metal::max(held.bark, bark), metal::max(held.resin, soaked));
        };
        return present && size > 0.0F ? met() : held;
    }
};

[[gnu::always_inline]] static inline auto branched(const material_branches& set, const Stem_point& stem, const float eccentricity, const Wood_cut& cut, const uint field) -> Stem_point {
    const float reached = metal::length(float2(stem.across.value, stem.through.value));
    return fold(Steps<field_rows_limit>(set.limbs.count), stem, [&](const uint row, const Stem_point& below) __attribute__((always_inline)) {
        const material_branch limb = set.limbs.first[row];
        const bool scattered = limb.spacing > 0.0F;
        const float2 climb = bearing(limb.rise);
        const float outmost = limb.size * metal::exp2(limb.spread) * limb.life * 1.5F * (climb.x - set.lead) * (1.0F + Grown_branch::influence * set.collar);
        const float middle = stem.along.value - reached * climb.y / climb.x;
        const float margin = metal::max(outmost * (1.0F + set.trail) / climb.x, 0.0F) + 0.5F * limb.stagger * limb.spacing * (1.0F + limb.stagger);
        const int first = scattered ? int(metal::ceil((metal::min(stem.along.value, middle) - margin) / limb.spacing - 0.5F)) : 0;
        const int last = scattered ? int(metal::floor((metal::max(stem.along.value, middle) + margin) / limb.spacing - 0.5F)) : 0;
        return fold(Steps<64U>(limb.size * limb.life > 0.0F ? uint(metal::max(last - first + 1, 0)) : 0U), below, [&](const uint next, const Stem_point& grown) __attribute__((always_inline)) {
            return fold(Steps<material_whorl_branches>(scattered ? limb.count : 1U), grown, [&](const uint index, const Stem_point& held) __attribute__((always_inline)) {
                return Grown_branch::of(limb, first + int(next), index, branch(field, row)).joined(set, stem, held, eccentricity, cut);
            });
        });
    });
}

[[gnu::always_inline]] static inline auto sample_stem(const material_log& tree, const Wood_cut& cut, const uint field) -> Stem_point {
    const material_stem& stem = tree.stem;
    const Surface_location at = cut.location();
    const metal::float2x3 pixel(at.dx, at.dy);
    const Dual<3> x = Dual<3>::variable(at.point.x, 0);
    const auto height = placed(x * safe_div(1.0F, stem.sweep_span), pixel);
    const auto strayed = [&](const int axis) { return Dual<3>::variable(cut.point[axis].value, axis) - gradient_noise(branch(field, uint(axis)))(height) * stem.sweep; };
    const Dual<3> y = strayed(1);
    const Dual<3> z = strayed(2);
    const Dual<3> through = z + cut.pith;
    const Dual<3> level = z - z.value;
    const Strata_point swollen = stem.swells.restored({y, level, x, 0.0F, pixel, float3(0.0F, through.value, 0.0F)}, branch(field, 3U));
    const Dual<3> radius = max(length(swollen.along, through), FLT_EPSILON);
    const Dual<3> radial = cut.pith > 0.0F && through.value > 0.0F ? z + swollen.along * (swollen.along / (radius + through)) : radius - cut.pith;
    const Dual<3> ring = radial + swollen.along * stem.eccentricity + (swollen.depth - level) * min(radius * safe_div(patch_distance, stem.swells.wavelength), 1.0F);
    const Stem_point clear{ring, swollen.strike, swollen.along, through};
    const Stem_point dimpled = metal::min(metal::min3(tree.grain.buds.share, tree.grain.buds.spacing, tree.grain.buds.size), tree.grain.buds.stretch) > 0.0F
                                   ? sample_buds(tree.grain.buds, clear, stem.radius, pixel, branch(field, 4U))
                                   : clear;
    const Dual<3> depth = dimpled.through - dimpled.through.value;
    const Strata_point bent = tree.grain.waves.restored({dimpled.across, depth, dimpled.along, 0.0F, pixel, float3(0.0F, dimpled.through.value, 0.0F)}, branch(field, 5U));
    const Dual<3> reach = max(length(bent.along, dimpled.through), FLT_EPSILON);
    const auto swung = [&]() __attribute__((always_inline)) {
        const Dual<3> layers = dimpled.growth * (1.0F / tree.wood.interlock_span);
        const Dual<3> drift = perlin_noise(branch(field, 7U))(placed(layers, pixel));
        return cospi(2.0F * (layers + drift) - 0.5F);
    };
    const Dual<3> swing = tree.wood.interlock_span > 0.0F ? swung() : Dual<3>(0.0F);
    const Dual<3> wave = (bent.depth - depth) * (1.0F - tree.grain.breaking * (1.0F - smoothstep(-0.35F, 0.35F, swing)));
    const float2 way = bearing(tree.grain.direction);
    const Dual<3> outward = (dimpled.growth + wave * way.y + cut.pith) / reach;
    const Dual<3> tangent = wave * way.x / reach;
    const float3 face = at.normal();
    const auto split = [&] {
        const Dual<3> around = bent.along * face.z - dimpled.through * face.y;
        const Dual<3> out = bent.along * face.y + dimpled.through * face.z;
        return (around * way.x - out * way.y) * wave * tree.riven / reach;
    };
    const Stem_point waved = with<&Stem_point::growth, &Stem_point::along, &Stem_point::across, &Stem_point::through, &Stem_point::swing, &Stem_point::cleft>(dimpled,
        dimpled.growth + dimpled.along * stem.taper,
        bent.strike,
        bent.along * outward + dimpled.through * tangent,
        dimpled.through * outward - bent.along * tangent,
        swing,
        tree.riven > 0.0F ? split() : Dual<3>(0.0F));
    return stem.branches.limbs.count > 0U ? branched(stem.branches, waved, stem.eccentricity, cut, branch(field, 6U)) : waved;
}

// --- [VESSELS]

[[gnu::always_inline]] inline auto material_vessels::mean(const Dual<2> occupied, const float slant) const -> Lumen_sample {
    const Dual<2> covered = saturate(share() * occupied);
    const float width = diameter * bounded_moment(3.0F * spread) / bounded_moment(2.0F * spread);
    const float side = metal::smoothstep(0.0F, metal::max(width, FLT_MIN), slant * cell());
    return {covered, covered * metal::mix(0.5F * cell(), mean_sunk * width / metal::max(slant, width / cell()), side)};
}

template <typename Present>
[[gnu::always_inline]] inline auto material_vessels::cut(const Grain_point& at, const float2 facing, const float straight, const uint field, const Present present) const -> Lumen_sample {
    const float slant = metal::length(facing);
    const float2 down = slant > FLT_EPSILON ? facing / slant : float2(0.0F, 1.0F);
    const float triangle = metal::sqrt(0.5F * metal::sqrt(3.0F));
    const float2 spacing = pitch() * float2(1.0F / triangle, triangle);
    const float2 place = at.section();
    const float2 span = metal::abs(float2(at.across.slope.x, at.through.slope.x)) + metal::abs(float2(at.across.slope.y, at.through.slope.y));
    const float travel = weave * pitch();
    const float stride = M_PI_2_F * (metal::abs(at.along.slope.x) + metal::abs(at.along.slope.y));
    const int row = int(metal::floor(place.y / spacing.y));
    return fold(Steps<9U>(), Lumen_sample{}, [&](const uint index, const Lumen_sample& held) __attribute__((always_inline)) {
        const int line = row + int(index / 3U) - 1;
        const float stagger = 0.5F * float(line & 1);
        const int column = int(metal::floor(place.x / spacing.x - stagger)) + int(index % 3U) - 1;
        const metal::float2x4 draw = paired_draws(hashed(int4(column, line, 0, 0), field));
        const float2 grid(float(column) + stagger + 0.5F, float(line) + 0.5F);
        const float2 offset = metal::fma(-grid, spacing, place) - disorder * (2.0F * draw[0].xy - 1.0F) * spacing;
        const float frequency = safe_div(1.0F + 2.0F * draw[1].x, straight);
        const float radius = 0.5F * diameter * metal::exp2(spread * triangular_quantile(draw[0].z));
        const float2 reach = radius + 0.5F * span + travel * (1.0F + stride * frequency);
        const auto met = [&]() __attribute__((always_inline)) -> Lumen_sample {
            const Dual<2> wave = at.along * frequency + 2.0F * draw[1].y;
            const Dual<2> x = at.across - place.x + offset.x - cospi(wave) * travel;
            const Dual<2> y = at.through - place.y + offset.y - cospi(wave - 0.5F) * travel;
            const float2 local(x.value, y.value);
            const float beyond = safe_div(metal::dot(local, local - 2.0F * place), metal::length(place - local) + metal::length(place));
            const auto between_plugs = [&] {
                const Dual<2> length_along = at.along / run + draw[1].z;
                const float number = metal::floor(length_along.value);
                const float shut = metal::min(plugged * (0.5F + unit_draws(int4(column, line, int(number), 1), field).x), 0.9F);
                const Dual<2> past = saturate((abs(length_along - (number + 0.5F)) - 0.5F * shut) * (4.0F / (1.0F - shut)));
                return max(past * (2.0F - past), 0x1p-10F);
            };
            const Dual<2> wide = closed() > 0.0F ? between_plugs() * radius : Dual<2>(radius);
            const auto opened = [&]() __attribute__((always_inline)) -> Lumen_sample {
                const Disc_moments disc = disc_moments(x / wide, y / wide);
                const Dual<2> covered = disc.covered().without_unresolved_variance();
                const Dual<2> across = disc.first(0U) * down[1] - disc.first(1U) * down[0];
                const Dual<2> through = disc.first(0U) * down[0] + disc.first(1U) * down[1];
                const Dual<2> chord = sqrt(max((covered - across) * (covered + across), 0.0F));
                const Dual<2> wall = wide * max(chord + through, 0.0F);
                const float lost = safe_div(1.0F - covered.value, covered.value);
                const float2 rate = wall.slope - safe_div(wall.value, covered.value) * covered.slope;
                const Dual<2> hollow = wall + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), lost * wall.value * wall.value, Dual<2>::outer(rate, rate * lost));
                const float side = metal::smoothstep(0.0F, 2.0F * radius, slant * cell());
                return {covered, mix(max(disc.bowl(), 0.0F) * cell(), hollow * (1.0F / metal::max(slant, 2.0F * radius / cell())), side)};
            };
            return draw[0].w < present(beyond) ? opened() : Lumen_sample{};
        };
        return radius > 0.0F && metal::all(metal::abs(offset) < reach) ? held + met() : held;
    });
}

template <typename Present>
[[gnu::always_inline]] inline auto material_vessels::seen(const Grain_point& at, const float2 facing, const float straight, const uint field, const Dual<2> occupied, const Present present) const
    -> Lumen_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Lumen_sample {
        const Dual<2> resolved = frequency_clamp(at.pixel() / pitch());
        const auto gathered = [&]() __attribute__((always_inline)) {
            const Surface_location place = at.location();
            const float3 extent(run > 0.0F ? run : straight, float2(pitch()));
            const Shot_noise number =
                shot_noise(place.point, metal::float2x3(place.dx, place.dy), metal::float2x2(0.0F), extent, safe_div(1.0F, occupied.value), branch(field, 2U), weave * extent.y / extent.x);
            return mean(occupied, metal::length(facing)) * (number.share * (1.0F - resolved));
        };
        const Lumen_sample even = resolved.value < 1.0F ? gathered() : Lumen_sample{};
        return resolved.value > 0.0F ? cut(at, facing, straight, field, present) * resolved + even : even;
    });
}

[[gnu::always_inline]] static inline auto sample_vessel_relief(
    const material_log_anatomy& wood, const Grain_point& at, const Growth_ring_sample& year, const float2 facing, const float run, const uint field) -> Lumen_sample {
    const auto population = [&](const material_vessels set, const Dual<2> share, const uint stream, const auto present) __attribute__((always_inline)) -> Lumen_sample {
        return set.crowding * set.diameter > 0.0F && (share.value > 0.0F || year.resolved) ? set.seen(at, facing, run, branch(field, stream), share, present) : Lumen_sample{};
    };
    const auto after = [&](const float beyond) { return year.resolved ? year.rows.at(year.phase + beyond / year.width) : year.closed.value; };
    return population(wood.earlywood_vessels, 1.0F - year.closed, 0U, [&](const float beyond) { return 1.0F - after(beyond); }) + population(wood.latewood_vessels, year.closed, 1U, after);
}

// --- [RAYS]

static inline auto rays_cut(const material_rays set, const Grain_point& at, const uint field, const float sight) -> Dual<2> {
    const float faded = metal::abs(sight);
    const float way = sight > 0.0F ? -1.0F : 1.0F;
    const auto entered = [&](const Dual<2> past) {
        const float left = faded > 0.0F ? metal::exp(-metal::max(past.value, 0.0F) / faded) : 0.0F;
        return past.value > 0.0F ? past.mapped(past.value - faded * (1.0F - left), 1.0F - left, safe_div(left, faded)) : Dual<2>();
    };
    const float tallest = metal::exp2(set.spread);
    const float pitch = set.pitch / tallest;
    const auto cut = [&] {
        const float side = metal::copysign(1.0F, at.through.value);
        const bool across = metal::abs(at.through.value) > metal::abs(at.across.value);
        const Dual<2> around = across ? turn(at.through * side, -at.across * side) : turn(at.across, at.through);
        const Dual<2> radius = length(at.across, at.through).without_unresolved_variance();
        const Dual<2> azimuth = around.without_unresolved_variance();
        const Dual<2> span_angle = max(length(gradient(azimuth)), metal::sqrt(12.0F * around.variance));
        const Dual<2> width = max(span_angle * math_tau * radius, FLT_EPSILON * pitch);
        const Dual<2> crowded = max(width / set.pitch, length(gradient(at.along.without_unresolved_variance())) / set.height);
        const Dual<2> seen = frequency_clamp(0.5F * crowded);
        const Dual<2> mean = set.share();
        const Dual<2> doublings = M_LOG2E_F * log(max(radius / pitch, 1.0F));
        constexpr float2 shift(0.0F, 0.5F);
        const float2 bands = metal::floor(doublings.value + shift);
        const float2 births = bands - shift + 0.5F;
        const float2 counts = metal::rint(math_tau * metal::exp2(births));
        const auto height = at.along / (tallest * set.height);
        const auto near = [&] {
            return fold(Steps<2U>(), Dual<2>(), [&](const uint lane, const Dual<2> held) {
                constexpr uint columns = 8U;
                const float count = counts[lane];
                const float origin = across ? 0.25F * count * side : 0.0F;
                const Dual<2> column = azimuth * count + metal::fract(origin);
                const Dual<2> arc = math_tau * radius / count;
                const Dual<2> span = (width + set.width * tallest + 6.0F * faded) / max(arc, FLT_EPSILON * pitch);
                const Dual<2> folded = smoothstep(float(columns) - 1.5F, float(columns) - 0.5F, span);
                const Dual<2> removed = 2.0F * abs(doublings - births[lane]);
                const auto rows = [&] {
                    const auto blur = max(FLT_EPSILON, min(length(gradient(doublings)), min(removed, 1.0F - removed)));
                    const float first = metal::ceil(column.value - 0.75F - 0.5F * span.value);
                    const float last = metal::floor(column.value - 0.25F + 0.5F * span.value);
                    const float touched = metal::min(last - first + 1.0F, count);
                    return fold(Steps<2U * columns>(2.0F * touched), Dual<2>(), [&](const uint index, const Dual<2> sum) {
                        const float place = first + float(index >> 1U);
                        const float number = place + metal::floor(origin);
                        const float wrapped = number - count * metal::floor(number / count);
                        const Dual<2> level = height + metal::fract(-golden_sequence(uint(wrapped))) * (1.0F - set.storied);
                        const float row = metal::floor(level.value - 0.5F) + float(index & 1U);
                        const float4 draw = unit_draws(int4(int(wrapped), int(2.0F * bands[lane]) + int(lane), int(row), 0), field);
                        const Dual<2> present = smoothstep(-1.0F, 1.0F, (draw.w - removed) / blur);
                        const float size = metal::exp2(set.spread * triangular_quantile(draw.z));
                        const Dual<2> rise = (level - row - 0.5F - (0.5F * draw.y - 0.25F) * (1.0F - 0.75F * set.storied)) * (2.0F * tallest / size);
                        const Dual<2> reach = 0.5F * set.width * size * max(1.0F - squared(rise.without_unresolved_variance()), 0.0F);
                        const Dual<2> offset = (column - place - 0.25F - 0.5F * draw.x) * arc * way;
                        const auto crossed = [&](const Dual<2> border) { return entered(border + 0.5F * width) - entered(border - 0.5F * width); };
                        return reach.value > 0.0F ? sum + present * saturate((crossed(reach - offset) - crossed(-reach - offset)) / width) : sum;
                    });
                };
                return held + mean * ((1.0F - removed) * folded) + (folded.value < 1.0F && removed.value < 1.0F ? rows() * (1.0F - folded) : Dual<2>());
            });
        };
        return seen.value > 0.0F ? near() * seen + mean * (1.0F - seen) : mean;
    };
    return set.pitch * set.height * set.width > 0.0F ? cut() : Dual<2>();
}

// --- [FIBERS]

inline auto material_fibers::sample_mottle(const Surface_location& at, const uint field) const -> float {
    const float3 size = float3(cloud_length, 1.0F, 1.0F) * cloud;
    return clouding * cloud > 0.0F ? clouding * undulation(at, size, field).value : 0.0F;
}

[[gnu::always_inline]] inline auto material_fibers::faced(const Surface_state& held, const Surface_location at, const float3 axis, const Cut_wood& wood) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        struct Cell_run {
            float level;
            float dive;
            float2 lean;
            float2 stretch;
            Dual<2> ribs;
        };

        const float open = wood.cells.pore.share.value;
        const float walls = slope * (1.0F - wood.cells.solid.value);
        const auto run = [&](const float3 way, const float share) -> Cell_run {
            const float3 laid = way * surface_axes(at);
            const float level = metal::max(1.0F - laid.z * laid.z, 0.0F);
            const float dive = -laid.z * metal::rsqrt(metal::max(level, FLT_EPSILON));
            const float2 across = at.differential(metal::cross(at.normal(), way));
            const float power = walls * walls * share * (1.0F - wood.resolved * wood.resolved);
            return {
                share * level,
                dive,
                laid.xy * dive,
                float2(laid.y * laid.y - laid.x * laid.x, -2.0F * laid.x * laid.y),
                at.unresolved_slopes(power * laid.z * laid.z) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, power * Dual<2>::outer(across, across))
            };
        };
        const Cell_run axial = run(axis, 1.0F - wood.radiating);
        const Cell_run radial = run(wood.radiating > 0.0F ? float3(wood.ray) : axis, wood.radiating);
        const float level = axial.level + radial.level;
        const float crossing = safe_div(radial.level, level);
        const float parted = crossing * (1.0F - crossing);
        const float2 apart = radial.lean - axial.lean;
        const float along = roughness_variance(roughness);
        const float broad = 0.5F + 0.5F * along + parted * metal::length_squared(apart);
        const float2 stretched = 0.5F * (1.0F - along) * metal::mix(axial.stretch, radial.stretch, crossing) + parted * float2(apart.x * apart.x - apart.y * apart.y, 2.0F * apart.x * apart.y);
        const auto face = with<&shading_surface_properties::base, &shading_surface_properties::ior, &shading_surface_properties::roughness, &shading_surface_properties::diffuse_roughness>(
            held.surface, float4(wood.tint, 1.0F), cellulose_index, roughness, diffuse_roughness);
        const auto lustrous = with<&shading_surface_properties::haze,
            &shading_surface_properties::haze_roughness,
            &shading_surface_properties::haze_anisotropy,
            &shading_surface_properties::haze_lean,
            &shading_surface_properties::haze_within>(with_lumens(face, wood.floor, wood.mouth, open),
            float4(float3(1.0F), metal::saturate(luster * wood.flash * (1.0F - open) * level)),
            variance_roughness(metal::min(broad, 1.0F)),
            stretched / broad,
            metal::mix(axial.lean, radial.lean, crossing),
            1.0F);
        return wood.cells
            .in(held.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::constituent_cleavage>(
                lustrous, wood.kind, Dual<2>(0.0F, at.differential(axis) * (axial.dive * (1.0F - wood.radiating)))))
            .raised(wood.relief - wood.cells.pore.depth + mix(wood.furrows * walls + axial.ribs + radial.ribs, Dual<2>(), wood.cells.pore.share));
    });
}

// --- [GROWTH_RINGS]

[[gnu::always_inline]] static inline auto sample_growth_ring(
    const material_log_anatomy& wood, const material_stem& stem, const Stem_point& point, const Dual<2> stray, const Wood_cut& cut, const uint field) -> Growth_ring_sample {
    const material_years years = stem.years;
    const float vigor = metal::exp2(years.vigor * triangular_quantile(unit_draws(int4(0, 1, 0, 0), field).x));
    const float rate = 1.0F / (wood.ring * vigor);
    const Dual<3> radial = point.growth + cut.pith;
    const float reach = metal::copysign(years.youth_reach, radial.value);
    const Dual<3> young = years.youth * years.youth_reach > 0.0F ? exp(radial * (-1.0F / reach)) * years.youth : Dual<3>(0.0F);
    const Dual<3> age = point.growth + (log(1.0F + young) - metal::log(1.0F + years.youth)) * reach;
    const float broader = vigor * (1.0F + young.value);
    const Surface_location at = cut.location();
    const Layer year = layer(years.rhythm,
        Layer_grading::of(years.latewood, years.extractives, years.density),
        {point.across * rate, age * rate, point.along * rate, point.through * rate, metal::float2x3(at.dx, at.dy), float3(0.0F, cut.pith * rate, 0.0F)},
        field ^ years.rhythm.seed);
    const Dual<2> usual = (wood.rows > 0.0F ? wood.latewood : wood.latewood / broader) * composed<3>(year.grade[0], cut.point);
    const auto leaning = [&]() __attribute__((always_inline)) {
        return composed<3>(max(-point.across / max(length(point.across, point.through), wood.ring), 0.0F) * year.grade[2], cut.point) * stem.reaction;
    };
    const Dual<2> share = saturate(stem.reaction > 0.0F ? usual + leaning() : usual);
    const bool resolved = year.resolved.value > 0.0F;
    const Dual<2> width = resolved ? composed<3>(year.thickness, cut.point) : Dual<2>(years.rhythm.thickness * wood.ring * broader);
    const Dual<2> center = composed<3>(year.place, cut.point);
    const Dual<2> offset = stray / width;
    const float scale = 1.0F / (width.value * width.value);
    const float spread = stray.variance * scale;
    const Dual<2> phase =
        with<&Dual<2>::variance>(center + offset - metal::floor(center.value + offset.value), center.variance + spread + width.variance * scale * (spread + offset.value * offset.value));
    const Latewood_band rows = Latewood_band::of(wood.rows > 0.0F ? saturate(1.0F - wood.zone() / width) : wood.latewood_vessels.diameter > 0.0F ? share : Dual<2>(), wood.onset);
    return {phase.value, width.value, resolved, rows, rows.averaged(phase, resolved), Latewood_band::of(share, wood.onset).averaged(phase, resolved), share, year.grade.value()};
}

// --- [PIGMENTATION]

static inline auto steepened(const float3 ratio, const float steeper) -> float3 {
    const float3 depth = metal::log(metal::max(ratio, FLT_EPSILON));
    return metal::exp(metal::mix(float3(metal::dot(depth, float3(1.0F / 3.0F))), depth, 1.0F + steeper));
}

static inline auto toned(const float3 color, const float darker, const float steeper) -> float3 {
    return kubelka_munk_reflectance(steepened(kubelka_munk_ratio(color), steeper) * darker, float3(1.0F));
}

inline auto material_log_anatomy::closing_density(const float strength) const -> float {
    const float limit = latewood_density > earlywood_density ? wall_density : 0.0F;
    const float remaining = limit - latewood_density;
    const float extra = metal::abs(latewood_density - earlywood_density) * (strength - 1.0F);
    return strength <= 1.0F ? metal::mix(earlywood_density, latewood_density, strength) : limit - remaining * safe_div(metal::abs(remaining), metal::abs(remaining) + extra);
}

inline auto material_log_anatomy::reflectance(const float3 ratio, const float density) const -> float3 {
    const float mean = packed(latewood);
    const float absorbed = mean > 0.0F ? density * (wall_density - mean) : 1.0F;
    const float scattered = mean > 0.0F ? mean * (wall_density - density) : 1.0F;
    return kubelka_munk_reflectance(ratio * absorbed, float3(scattered));
}

inline auto material_log_anatomy::tissue(const float ripe) const -> float3 {
    constexpr float darkest = 0x1p-10F;
    const float open = metal::saturate(metal::mix(latewood_vessels.share(), earlywood_vessels.share(), porous()));
    const float soaked = ripe * extractive_share;
    const float3 planed = metal::mix(float3(sapwood), float3(heartwood), ripe) - open * deposit_share * float3(deposit);
    const float3 body = between_lumens(metal::max(planed, 0.0F), M_2_PI_F, open, deposit_share);
    const float3 clear = kubelka_munk_ratio(metal::clamp((body - soaked * float3(extractive)) / metal::max(1.0F - soaked, darkest), darkest, 1.0F));
    const auto averaged = [&](const float3 ratio) { return metal::mix(reflectance(ratio, packed(0.0F)), reflectance(ratio, packed(1.0F)), latewood); };
    return fold(Steps<3U>(), clear, [&](const uint, const float3 ratio) { return ratio * safe_div(clear, kubelka_munk_ratio(averaged(ratio)), float3(1.0F)); });
}

// --- [DEFECTS]

static inline auto kept_to(const float sapwood, const float ripe) -> float { return metal::mix(1.0F, sapwood < 0.0F ? ripe : 1.0F - ripe, metal::abs(sapwood)); }

[[gnu::always_inline]] inline auto material_shakes::opened(const Grain_point& at, const Dual<2> beyond, const float scale, const uint field) const -> Lumen_sample {
    const float turns = float(count);
    const Dual<2> radius = length(at.across, at.through);
    const Dual<2> place = turn(at.across, at.through) * turns;
    const float number = metal::floor(place.value);
    const float4 draw = unit_draws(int4(int(number - turns * metal::floor(number / turns)), 0, 0, 0), field);
    const Dual<2> beside = (place - (number + 0.25F + 0.5F * draw.x)) * radius * (math_tau / turns);
    const float farthest = reach * scale * metal::exp2(spread * triangular_quantile(draw.y));
    const Dual<2> travel = draw.w < inward ? abs(beyond) : radius;
    const Dual<2> gape = max(1.0F - travel / farthest, 0.0F) * (width * scale * (0.5F + draw.z));
    const Dual<2> share = gape.value > 0.0F ? outline_coverage(beside, gape) : Dual<2>();
    return {share, share * gape * depth};
}

inline auto material_log_stain::reached(const Grain_point& at, const float radius, const uint field) const -> float2 {
    const Dual<2> outline = with<&material_patches::seed>(places, field).level(at.wedged(radius, radial).location());
    const Dual<2> metric = metric_relief(at.location(), outline);
    const float beside = 0.5F * line * metal::max(metal::sqrt(metal::length_squared(metric.slope) + metric.slope_variance()), 0.5F * patch_distance / places.size);
    const auto beyond = [&](const float shift) { return patches(outline + shift, places.share).value; };
    return float2(places.covered(outline).value, line > 0.0F ? beyond(beside) - beyond(-beside) : 0.0F);
}

// --- [SURFACE_SAMPLING]

[[gnu::always_inline]] inline auto material_log::dried(const Surface_state& board, const Wood_cut& cut) const -> Surface_state {
    const Surface_location within = board.unit.within;
    const metal::float2x2 steps(within.dx.xy, within.dy.xy);
    const float3 half_extent(board.unit.half_extent);
    const auto shrunk = [&]() __attribute__((always_inline)) {
        const Surface_location at = cut.location();
        const metal::float2x3 frame = metal::float2x3(at.dx, at.dy) * inverted(steps);
        const float2 middle = (at.point - frame * within.point.xy).yz;
        const float2 across = frame[1].yz;
        const float2 outward = metal::cross(frame[0], frame[1]).yz;
        const float distance = metal::length(middle);
        const float nearness = safe_div(1.0F, distance);
        const float2 lost = drying * float2(wood.radial_shrinkage, wood.tangential_shrinkage);

        const Dual<2> y = cut.point[1].without_unresolved_variance();
        const Dual<2> z = cut.point[2].without_unresolved_variance() + cut.pith;
        const Dual<2> beside = plane_axis(within, float2(0.0F, 1.0F));
        const Dual<2> swing = safe_div(z * middle.x - y * middle.y, length(y, z)) * nearness;
        const Dual<2> lever = z * outward.x - y * outward.y;
        const float leaning = wedge(middle, across) * nearness * wedge(outward, middle) * nearness;
        const float winding = 2.0F * wood.spiral * lost.y / ((1.0F + lost.y) * metal::length(float2(distance, half_extent.y)));
        const Dual<2> rise = (swing * lever - beside * leaning) * (lost.y - lost.x) + plane_axis(within, float2(1.0F, 0.0F)) * beside * winding;

        const float spanned = half_extent.y * half_extent.y / 3.0F;
        const float inward = metal::dot(across, middle);
        const float strain = metal::mix(lost.y, lost.x, (inward * inward + spanned) / (distance * distance + spanned));
        const float narrowed = metal::max(strain * half_extent.y, -0.5F * (metal::min(board.edge.value, 0.0F) + board.gap.value));
        const float2 inside = half_extent.xy - metal::abs(within.point.xy);
        const auto unit = with<&Surface_unit::half_extent>(board.unit, metal::packed_float3(half_extent - float3(0.0F, narrowed, 0.0F)));
        return board
            .with<&Surface_state::edge, &Surface_state::gap, &Surface_state::unit>(
                inside.y < inside.x ? board.edge + narrowed : board.edge, board.gap + (board.edge.value < 0.0F ? narrowed : 2.0F * narrowed), unit)
            .raised(rise);
    };
    return drying != 0.0F && half_extent.y > 0.0F && metal::isfinite(half_extent.y) && metal::determinant(steps) != 0.0F ? shrunk() : board;
}

[[gnu::always_inline]] inline auto material_log::grown(const Surface_state& held, const Wood_cut& flat) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const uint tree = branch(seed, flat.log % (metal::min(trees, 1000000U) + 1U));
        const Stem_point stood = sample_stem(*this, flat, tree);
        const Dual<2> cleft = riven > 0.0F ? composed<3>(stood.cleft, flat.point) : Dual<2>();
        const Wood_cut cut = riven > 0.0F ? flat.raised(cleft) : flat;
        const Surface_location at = cut.location();
        const float3 normal = at.normal();
        const Stem_point point = riven > 0.0F ? stood.moved(at.point - flat.location().point) : stood;
        const Grain_point straight = point.on(cut);
        const uint body = point.limb != 0U ? branch(tree, point.limb) : tree;
        const material_fibers fibers = grain.fibers;

        // --- [FIBERS]

        const float3 outward = safe_normalize(point.growth.slope);
        const float3 grained = safe_normalize(metal::cross(point.across.slope, point.through.slope));
        const Dual<2> angle = wood.interlock > 0.0F ? wood.spiral + wood.interlock * composed<3>(point.swing, cut.point) : Dual<2>(wood.spiral);
        const float lean = metal::tan(angle.value);
        const float gain = 1.0F + lean * lean;
        const float3 heading = safe_normalize(grained + lean * metal::cross(outward, grained));
        const Grain_point wound = wood.interlock > 0.0F || lean != 0.0F ? straight.wound(angle.mapped(lean, gain, 2.0F * lean * gain), metal::max(fibers.bundle, wood.ring)) : straight;
        const float3 extent(fibers.length, fibers.bundle, fibers.bundle);
        const uint strands = branch(body, 10U);
        const Dual<2> fine = self_affine(wound.coordinates(), extent, fibers.hurst, branch(strands, 2U)).height;
        const auto gathered = [&] {
            const Surface_location place = wound.location();
            const Shot_noise count = shot_noise(place.point, metal::float2x3(place.dx, place.dy), metal::float2x2(0.0F), extent, fine.variance, branch(strands, 3U), fibers.fray / fibers.length);
            return with<&Dual<2>::value, &Dual<2>::variance>(fine, fine.value + (count.share - 1.0F), metal::fdim(fine.variance, count.variance));
        };
        const Dual<2> bundle = fine.variance > 0.0F ? gathered() : fine;
        const Growth_ring_sample year = sample_growth_ring(wood, stem, point, bundle * fibers.fray, cut, branch(tree, 11U));
        const float cloud = fibers.sample_mottle(straight.location(), branch(body, 15U));
        const float ripe = shape_coverage(straight.growth - (stem.radius - wood.living) + cloud * wood.ring, wood.ring).value;

        // --- [CELLS]

        const auto met = [&](const Dual<3> axis) __attribute__((always_inline)) { return metal::dot(normal, safe_normalize(axis.slope)); };
        const float2 facing(met(point.across), met(point.through));
        const auto strayed = [&] {
            constexpr float apart = 0.015F;
            return undulation(straight.location(), float3(apart), branch(body, 20U)) * (fibers.straying * apart * metal::rsqrt(gradient_steepness));
        };
        const Dual<2> swerve = bundle * (0.25F * wood.earlywood_vessels.diameter) + (fibers.straying > 0.0F ? strayed() : Dual<2>());
        const Grain_point bent{straight.growth, straight.along, straight.across - swerve * outward[2], straight.through + swerve * outward[1]};
        const Dual<2> core = wood.pith_width > 0.0F ? shape_coverage(length(straight.across, straight.through) - 0.5F * wood.pith_width * metal::sqrt(point.size)) : Dual<2>();
        const float2 seat = straight.section();
        const float sight = fibers.light_depth * safe_div(wedge(seat, facing), metal::length(seat));
        const Dual<2> ray = rays_cut(wood.broad_rays, bent, branch(body, 13U), sight) + rays_cut(wood.fine_rays, bent, branch(body, 14U), sight);
        const Dual<2> flecks = saturate(ray) * (1.0F - point.knot) * (1.0F - core);
        const Dual<2> radiating = with<&Dual<2>::variance>(flecks, flecks.value * (1.0F - flecks.value));
        const material_vessels opening = wood.latewood_vessels.diameter > 0.0F && year.closed.value > 0.5F ? wood.latewood_vessels : wood.earlywood_vessels;
        const float reach = light_spread * fibers.light_depth;
        const Lumen_sample vessels = sample_vessel_relief(wood, wound, year, facing, fibers.length, branch(body, 12U));

        // --- [HOLES]

        const auto bored = [&]() __attribute__((always_inline)) {
            const material_borers borers = defects.borers;
            const float likely = kept_to(borers.sapwood, ripe);
            const auto tunneled = [&](const Grain_point& run, const float2 turned, const float share, const uint stream) __attribute__((always_inline)) {
                const material_vessels tunnels{
                    .diameter = borers.diameter,
                    .crowding = 1.0e-6F * share / (borers.spacing * borers.spacing),
                    .spread = borers.spread,
                    .disorder = 0.4F,
                    .weave = 0.2F,
                    .element = 5.0F * borers.diameter
                };
                return share > 0.0F ? tunnels.seen(run, turned, borers.run, branch(body, stream), likely, [&](const float) { return likely; }) : Lumen_sample{};
            };
            return tunneled(wound, facing, 1.0F - borers.crossing, 16U) + tunneled({wound.growth, wound.through, wound.along, wound.across}, float2(met(point.along), facing.x), borers.crossing, 19U);
        };
        const Dual<2> beyond = (straight.growth - stem.radius) * point.size;
        const bool shaken = defects.shakes.count > 0U && defects.shakes.reach * defects.shakes.width > 0.0F;
        const Lumen_sample split = shaken ? defects.shakes.opened(wound, beyond, point.size, branch(body, 17U)) : Lumen_sample{};
        const Lumen_sample tunnel = defects.borers.diameter * defects.borers.spacing > 0.0F ? bored() : Lumen_sample{};
        const Dual<2> parted = saturate(split.share);
        const Dual<2> eaten = saturate(tunnel.share) * (1.0F - parted);
        const Dual<2> sound = (1.0F - parted - eaten) * (1.0F - core);
        const Dual<2> porous = saturate(vessels.share) * (1.0F - radiating) * sound;
        const Dual<2> tubes = vessels.depth * ((1.0F - radiating) * sound * (1.0F - wood.deposit_share));
        const Dual<2> bores = tunnel.depth * ((1.0F - parted) * (1.0F - defects.borers.packed));
        const Dual<2> hollow = tubes + bores + split.depth;
        const Dual<2> lit = lit_depth(tubes, inner_light(opening.diameter, reach)) + lit_depth(bores, inner_light(defects.borers.diameter, reach));
        const Lumen_sample pore{saturate(porous + eaten + parted), hollow, lit};

        // --- [COLOR]

        const float4 board = float4(fibers.variety, fibers.soaking, fibers.unlikeness, fibers.hue) * triangular_quantile(unit_draws(int4(as_type<int>(cut.log), 1, 0, 0), tree));
        const float usual = metal::mix(wood.earlywood_density, wood.latewood_density, wood.latewood);
        const Dual<2> gravity = mix(wood.earlywood_density, wood.closing_density(year.grade.z), year.late);
        const Dual<2> fibrous = saturate(mix(mix(gravity * (1.0F + bundle * fibers.contrast), usual, radiating), wood.latewood_density, max(point.knot, radiating)) * (1.0F / wall_density));
        const Dual<2> solid = mix(fibrous, pith_solid, core);
        const float late = year.late.value;
        const float tissue = metal::min(safe_div(gravity.value * wood.packed(late), metal::mix(wood.earlywood_density, wood.latewood_density, late), gravity.value), densest_tissue);
        const float leaning = wood.affinity < 0.0F ? (1.0F - late) / metal::max(1.0F - year.share.value, FLT_EPSILON) : late / metal::max(year.share.value, FLT_EPSILON);
        const float taken = metal::saturate(ripe * wood.extractive_share * year.grade.y * metal::exp(board.y) * metal::mix(1.0F, leaning, metal::abs(wood.affinity))) * (1.0F - point.resin);
        const float3 clear = metal::mix(steepened(wood.tissue(ripe), board.w), kubelka_munk_ratio(float3(stem.branches.color)), point.resin) * (1.0F + point.bark);
        const float upright = metal::dot(outward, safe_normalize(float3(0.0F, at.point.yz)));
        const float ringed = point.limb == 0U ? 1.0F + grain.buds.rim * metal::max(1.0F - upright * upright, 0.0F) : 1.0F;
        const auto furrowed = [&] {
            constexpr float crests = 2.3F;
            const Dual<2> cells = undulation(
                Surface_location::of({{{wound.along * (crests / wood.fiber_length), wound.across * (crests / wood.fiber), wound.through * (crests / wood.fiber)}}}), float3(1.0F), branch(body, 21U));
            return cells * (wood.fiber / crests * metal::rsqrt(gradient_steepness));
        };
        const float resolved = wood.fiber * wood.fiber_length > 0.0F ? frequency_clamp(at.footprint() / wood.fiber) : 0.0F;
        const Dual<2> furrows = resolved > 0.0F ? furrowed() * resolved : Dual<2>();
        const float raised = safe_div(furrows.value - pore.depth.value, wood.fiber);
        const float absorption = board.x * (1.0F + (1.0F - ripe) * safe_div(wood.living_variety, fibers.variety)) + fibers.contrast * bundle.value - cloud;
        const float shade = ringed * metal::exp(absorption) / surface_tone(held, fibers.cloud, raised, fibers.clouding) * (1.0F + wood.ray_tone * radiating.value)
                            / (1.0F + wood.ray_tone * metal::saturate(wood.broad_rays.share() + wood.fine_rays.share()));
        const float3 woody = metal::mix(wood.reflectance(clear * shade, metal::mix(tissue, wood.packed(wood.latewood), radiating.value)), toned(float3(wood.extractive), shade, board.w), taken);
        const float3 grown_color = metal::mix(woody, float3(wood.pith), core.value);
        const auto stained = [&] {
            const material_log_stain spot = defects.stain;
            const float2 spread = spot.reached(straight, stem.radius, branch(body, 18U)) * kept_to(spot.sapwood, ripe);
            const Pigment soaked = mix(Pigment::from(grown_color), Pigment::from(float3(spot.color)), spot.strength * spread.x);
            return mix(soaked, Pigment::from(float3(spot.border)), spread.y).opaque().color();
        };
        const float3 tint = defects.stain.places.share > 0.0F ? stained() : grown_color;

        // --- [SURFACE]

        const Dual<2> banded = year.late - year.share;
        const Dual<2> metric = metric_relief(at, banded);
        const float softened = 1.0F / (1.0F + 4.0F * reach * reach * (metal::length_squared(metric.slope) + metric.slope_variance()));
        const Dual<2> swollen = banded.mapped(banded.value, softened) * ((wood.closing_density(year.grade.z) - wood.earlywood_density) * fibers.swelling / wall_density);
        const float slant = metal::saturate(metal::length(facing));
        const float sunk = safe_div(vessels.depth.value, vessels.share.value * opening.diameter, mean_sunk);
        const float mouth = lumen_mouth(slant, safe_div(opening.cell(), opening.diameter), sunk);
        const float filled = metal::saturate(wood.deposit_share * metal::mix(1.0F, sunk / mean_sunk, slant));
        const float endwise = (1.0F - metal::mix(usual / wall_density, solid.value, metal::max(point.knot.value, core.value)))
                              * metal::mix(metal::abs(metal::dot(heading, normal)), metal::abs(metal::dot(outward, normal)), radiating.value);
        const float3 sawn = reflectance_scaled(tint, float3(1.0F + end_absorption * endwise));
        const float3 cell_floor = metal::mix(lumen_light(tint, mouth), float3(wood.deposit), filled);
        const float3 tunnel_floor = metal::mix(lumen_light(tint, M_2_PI_F), float3(defects.borers.dust), defects.borers.packed);
        const float3 split_floor = lumen_light(tint, lumen_mouth(0.0F, defects.shakes.depth));
        const float3 floors = porous.value * cell_floor + eaten.value * tunnel_floor + parted.value * split_floor;
        const Surface_state faced = fibers.faced(held.with<&Surface_state::stock, &Surface_state::element>(at, held.unit.own.element != 0U ? held.unit.own.element : cut.log),
            at,
            heading,
            {uint(point.knot.value > 0.5F ? material_wood_knot : material_wood_grain),
                {solid, pore},
                sawn,
                safe_div(floors, float3(porous.value + eaten.value + parted.value), cell_floor),
                mouth,
                cleft + swollen,
                wood.chatoyance * metal::exp2(board.z) * (1.0F - fibrous.value) / (1.0F - usual / wall_density) * (1.0F - core.value),
                furrows,
                resolved,
                packed_float3(outward),
                radiating.value});
        const auto ended = [&]() __attribute__((always_inline)) {
            const Surface_location axis = point.limb != 0U ? straight.location(cut.outward) : at;
            return faced.with<&Surface_state::surface, &Surface_state::edge, &Surface_state::stock>(
                with<&shading_surface_properties::opacity>(faced.surface, faced.surface.opacity * shape_coverage(beyond).value), max(faced.edge, beyond), axis);
        };
        return dried(waned != 0U ? ended() : faced, cut);
    });
}

[[gnu::always_inline]] inline auto material_log::operator()(const Surface_state held) const -> Surface_state { return grown(held, {held.stock.coordinates(), held.element, held.stock.outward}); }

#endif
