#pragma once

#include "deposits.h"
#include "fronts.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_community_layers = 4, material_lobe_splits = 12, material_vine_forks = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(age) material_crust {
    material_nucleation_sites sites MEANING("Mounds the layer grows in, their growth following that of the layer");
    float relief PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Height of a mound over its radius") USUAL(0.0F, 0.6F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Most a mound rises, over the thickness of the layer it draws from") USUAL(0.5F, 4.0F);
    float crystal PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Size of the crumbs on its skin, 0 for none") USUAL(0.0001F, 0.001F);
    float crumble PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the height of the crumbs over their size");
    float variation PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of the logarithm of the age between places and between mounds");
    material_loss_sizes aging MEANING("Places that age, dry or close together");
    float renewal PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Time in which rain renews the skin between mounds, 0 where it stays");
#ifdef __METAL_VERSION__
    struct Mound {
        Dual<2> radius;
        Dual<2> inward MEANING("Way in from its border to its middle, from 0 to 1");
    };

    static auto mound(const Front& site, const float largest) -> Mound;

    auto place(const Surface_location& at, const uint seed, const uint lane) const -> Dual<2>;

    MEANING("Grows mounds and crumbs on a layer, added to it at 1 and drawn out of the layer around them at 0") auto operator()(
        const material_fronts& fronts, const Surface_state& held, const Dual<2> age, const Deposit under, const float added) const -> struct Grown_crust;
#endif
} material_crust;

typedef struct SUBJECT(age) material_lobes {
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a lobe of the margin, each splitting in two as the colony widens, 0 for a plain margin") USUAL(0.0005F, 0.01F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance behind the front over which lobes stay apart before they grow together") USUAL(0.001F, 0.03F);
    float gap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Ground left bare between two lobes at the front, over their width") USUAL(0.05F, 0.4F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far lobes differ in width and length, all alike at 0") USUAL(0.2F, 0.7F);
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height the free tip of a lobe curls off the ground, 0 where it lies flat") USUAL(0.0001F, 0.002F);
#ifdef __METAL_VERSION__
    struct Margin {
        Dual<2> covered;
        Dual<2> section;
        Dual<2> inside;
        Dual<2> rise{};
    };

    auto operator()(const Front& front, const uint seed) const -> Margin;
#endif
} material_lobes;

typedef struct SUBJECT(age) material_needs {
    float wet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a good year it is wet. More makes it no faster, less slows it in proportion, 0 for what needs none") USUAL(0.3F, 0.7F);
    float store PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of rain it soaks up in a day and dries out from") USUAL(0.0001F, 0.005F);
    float light PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Light it grows best in, over 90 Mlx h a year. Less feeds it less, more dries it sooner after a damp night, 0 for what needs none")
        USUAL(0.2F, 1.2F);
    float fallout PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 100000.0F, "What settles in a good year of the matter it is made of, its rate in proportion, 0 for what needs none");
    float upkeep PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the growth of a good year it spends on staying alive. Nothing grows where a year gives no more") USUAL(0.05F, 0.6F);
} material_needs;

typedef struct SUBJECT(age) material_growing_years {
    float age PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time since the surface was clean, 0 for none");
    float damp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it in which the air alone kept the face wet and free of frost") USUAL(0.02F, 0.6F);
    float rain PARAMETER(parameter_unit_meter, 0.0F, 12.0F, "Depth of rain a year brings to the face as it stands, its lean counted, before what the object keeps off") USUAL(0.0F, 1.0F);
    float rains PARAMETER(parameter_unit_one, 0.0F, 366.0F, "Days a year that bring it") USUAL(10.0F, 200.0F);
    float drying PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth of water a year takes from the wet face") USUAL(0.1F, 1.6F);
    float light PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Light on the open face, over 90 Mlx h a year") USUAL(0.0F, 2.0F);
    float fallout PARAMETER(parameter_unit_milligram_per_square_meter_day, 0.0F, 100000.0F, "What settles in a day of the matter a cover is made of, as sulfur dioxide or soot");
    float damp_season PARAMETER(
        parameter_unit_one, -1.0F, 1.0F, "Midsummer over the mean of that damp, as a share of it, below 0 where winter is the damp half. A cover that lives in one half of the year needs this")
        USUAL(-0.5F, 0.0F);
    float rain_season PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Midsummer over the mean of the rain and of its days, as a share of them");
    float drying_season PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Midsummer over the mean of the drying, as a share of it") USUAL(0.0F, 0.8F);
    float light_season PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Midsummer over the mean of the light, as a share of it, the most on a face that looks away from the sun") USUAL(0.0F, 0.8F);
#ifdef __METAL_VERSION__
    auto vigor(const material_needs needs, const Dual<2> soaked = 0.0F, const Dual<2> open = 1.0F, const float rained = 1.0F) const -> Dual<2>;
#endif
} material_growing_years;

typedef struct SUBJECT(age) material_cover {
    material_deposit matter MEANING("What grows or settles");
    material_fronts fronts MEANING("Its cause and how it spreads, the dose being good years");
    material_crust crust MEANING("Texture of its skin");
    material_strands shoots MEANING("Shoots and threads above the skin, their length and width seen from above and their depth the rise at full growth");
    material_lobes lobes MEANING("Fingers its margin spreads in, around the site each colony started from");
    material_tone margin MEANING("Tone of the hem along its front and where it meets a neighbor");
    material_needs needs MEANING("What makes a year good for it");
    float late PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the surface stands before it can come, as moss waits for soil") USUAL(0.0F, 50.0F);
    float building PARAMETER(parameter_unit_year, 0.0F, 500.0F, "Good years in which a place builds up behind the front");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness it settles at") USUAL(0.00001F, 0.01F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Extra thickness left along the front, over the thickness");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of that rim");
    float hem PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the hem in the tone of the margin, 0 for none") USUAL(0.0002F, 0.003F);
    float season PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Time between the rings its growth leaves, 0 for none") USUAL(0.002F, 2.0F);
    float banding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its thickness missing between two of those rings") USUAL(0.1F, 0.7F);
    float lifetime PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time after which the oldest part falls away and leaves a ring, 0 for never");
    float remains PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth of loose dead matter where it fell away, which later growth can feed on") USUAL(0.00002F, 0.002F);
    float etching PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth it eats into the ground in a year of its life, through paint into what lies under it, seen once it falls away")
        USUAL(0.0F, 0.00001F);
    float bleed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance it soaks past the front");
    float stain PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of what it leaves at the front, thinning out over that distance");
    float soaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores behind the front that fill with liquid");
    float overgrowth PARAMETER(parameter_unit_year, -1000.0F, 1000.0F, "Years it can arrive after another cover of its community and still grow over it, 0 for whichever came first")
        USUAL(0.0F, 20.0F);
    float regrowth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground it covers again once its oldest part has fallen, as new leaves take the place of old. 0 where the middle stays bare")
        USUAL(0.0F, 0.95F);
#ifdef __METAL_VERSION__
    struct Arrival {
        material_lobes::Margin body;
        Dual<2> since;
        Dual<2> depth;
        Dual<2> beyond;
        Dual<2> vigor MEANING("Growth of its years here over that of good ones");
        bool seen MEANING("It covers the place or its stain reaches it");
        bool fed MEANING("Matter it feeds on lies there, which it holds under it, so its hollow sinks that matter with the ground and takes none of it");
    };

    struct Territory {
        Dual<2> share = 1.0F;
        Dual<2> seam MEANING("Meters to the nearest neighbor") = INFINITY;
    };

    auto arrived(const Surface_state& held, const material_growing_years years) const -> Arrival;

    MEANING("Whether it eats the ground it covers, and not matter lying there") auto bites(const Arrival& arrival) const -> bool;

    MEANING("Years after which its oldest part has fallen, when it stops eating") auto fallen_by() const -> float { return lifetime > 0.0F ? lifetime * (1.0F + M_LN2_F) : INFINITY; }

    MEANING("What it ate out of the ground it covers over that share, its lobes parted as they are drawn") auto eaten(const Arrival& arrival, const Dual<2> share = 1.0F) const -> Surface_loss;
    auto living(const Surface_state& held, const Dual<2> since) const -> Dual<2>;
    auto tips(const Surface_location& at, Pattern_period period) const -> Dual<2>;
    MEANING("Laid over its territory, by how much more or less of it lies in what is being formed") auto laid(
        const Surface_state& held, const Arrival& arrival, const uint name, const Territory territory, const Dual<2> shown) const -> Surface_state;
#endif
} material_cover;

ROWS(material_cover);

typedef struct ROLE(wear, 0.5F) SUBJECT(age) material_growth {
    material_cover cover MEANING("What covers the surface and what it needs");
    material_growing_years years MEANING("How long it had and how good its years were, as the place of the surface says");
    MARKS
} material_growth;

typedef struct ROLE(wear, 0.5F) material_community {
    material_cover_rows covers MEANING("Covers that share the ground. A place belongs to the one that reached it first, and two that meet stop at a seam");
    material_growing_years years MEANING("How long they had and how good their years were");
#ifdef __METAL_VERSION__
    struct Claim {
        Dual<2> years = -0x1p40F;
        Dual<2> living;
        float slowness;
        uint cover;
        bool bites;

        auto stands() const -> bool { return years.value > -0x1p39F; }
    };

    MEANING("The covers that reached a place, the first ahead") auto claimed(const Surface_state& held) const -> metal::array<Claim, material_community_layers>;

    MEANING("Ground each of them keeps against the others") static auto parted(const metal::array<Claim, material_community_layers> claims)
        -> metal::array<material_cover::Territory, material_community_layers>;
#endif
    MARKS
} material_community;

static_assert(sizeof(material_crust) == 88U && sizeof(material_needs) == 20U && sizeof(material_growing_years) == 44U);
static_assert(sizeof(material_cover) == 752U && sizeof(material_growth) == 800U && sizeof(material_community) == 64U && alignof(material_community) == 8U);

typedef struct SUBJECT(pattern) material_vine_paths {
    field_stroke path
        MEANING("Wire or line of growth in meters from the root to the tip, in place of a wall or column. Plants straddle the line, offset by start. Reach limits how far they spread to either side");
    float foot PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance of the line the stems start from, from the origin of the material along gravity, where no object states what it stands on");
    float start PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance to the right of the origin at which the wall of the first plant begins");
    material_round_body column MEANING("A column or a trunk they climb, whose way around counts in place of the way across a wall, from the side its first level axis points to");
    uint32_t plants PARAMETER(parameter_unit_one, 0U, 65536U, "Plants side by side from there, as one at the corner of a house, 0 where they follow one another all along") USUAL(0U, 12U);
    float spacing PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Distance between two plants, each branching out over that width of wall") USUAL(0.1F, 3.0F) PER_SURFACE;
    float forking PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance a stem climbs before it forks, 0 for stems that never do") USUAL(0.2F, 1.5F) PER_SURFACE;
    uint32_t forks PARAMETER(parameter_unit_one, 0U, material_vine_forks, "Times a stem forks on its way up, its branches standing half as far apart after each");
    float branching PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the forks where both branches live") USUAL(0.4F, 1.0F);
    float speed PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance a tip climbs in a good year") USUAL(0.1F, 2.0F);
    float speed_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Octaves from the median speed to the fastest and slowest branch, which lets single shoots lead") USUAL(0.0F, 1.0F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a stem lies from the middle of its strip of wall, over the width of the strip") USUAL(0.2F, 0.9F);
    float pull PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance a stem turns aside toward a hollow whose sides fall at 45 degrees, as a raked joint") USUAL(0.0F, 0.05F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the relief it feels") USUAL(0.005F, 0.1F);
    material_growing_years years MEANING("Time since it was planted, and how good its years were");
    material_needs needs MEANING("What makes a year good for it. What a wall keeps wet or dark changes nothing, as its roots drink from the ground");
    float cut PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time since they were cut back, new shoots having climbed from there, 0 where nobody did") USUAL(0.0F, 20.0F);
    float stump PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Height above the line they start from at which they were cut") USUAL(0.0F, 2.0F);
    float tip PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a tip") USUAL(0.001F, 0.004F);
    float thickening PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width a stem gains in a year") USUAL(0.0005F, 0.003F);
    uint32_t seed SEED("Draw of the stems");
    float dormancy PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Years before shoots start again after the cut, longer than cut where the roots were taken up");
#ifdef __METAL_VERSION__
    struct Stem;

    MEANING("The two stems nearest a place, which leave one middle at a fork") auto nearest(const Surface_state& held, const Path_tree tree, const bool former = false) const -> metal::array<Stem, 2>;
#endif
} material_vine_paths;

typedef struct ROLE(field, 1.0F) material_vine_reading {
    material_vine_paths paths MEANING("Stems whose age in years, distance in meters, direction in radians and height climbed in meters are read, as leaves along them do. Joints turn none aside here");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_vine_reading;

typedef struct SUBJECT(age) material_holdfasts {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between clusters along the stem, 0 where the stem came away clean");
    float spread PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length occupied by two rows of roots, or width of a tuft of tendrils");
    packed_float2 length PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Shortest and longest reach of a root or tendril");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of a root or tendril");
    packed_float2 pad PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Smallest and largest diameter of the pad at the tip, both 0 for roots in two rows");
    uint32_t least PARAMETER(parameter_unit_one, 1, 256, "Fewest roots or pads in a cluster");
    uint32_t most PARAMETER(parameter_unit_one, 1, 256, "Most roots or pads in a cluster");
    float tearing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of pulls that take mortar with the roots");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Depth torn out of a mortar joint");
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the remains above the wall");
    material_deposit matter MEANING("Color and texture of the roots or pads as they dry on the wall");
} material_holdfasts;

typedef struct ROLE(wear, 2.0F) SUBJECT(pattern) material_vines {
    material_vine_paths paths;
    material_strands body MEANING("Section, shoulders and curl of a stem, and how stiffly old wood bridges a joint. Its width, height and length come from its path and its age");
    material_tone shoot MEANING("Bark of a tip");
    material_tone wood MEANING("Bark of an old stem");
    float ripening PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Time in which a shoot turns to wood") USUAL(1.0F, 5.0F);
    float rise PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Height of a stem off the wall over its width") USUAL(0.5F, 1.0F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between stems") USUAL(0.0F, 0.5F);
    material_holdfasts holdfasts MEANING("What stays behind where the stems above a cut were torn from the wall");
#ifdef __METAL_VERSION__
    struct Remains {
        Dual<2> attached;
        Dual<2> torn;
    };

    auto pulled(const Surface_state& held) const -> Remains;
#endif
    MARKS
} material_vines;

static_assert(sizeof(material_vine_paths) == 200U && sizeof(material_vine_reading) == 200U && __builtin_offsetof(material_vine_reading, paths.path) == 0U);

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"

struct Grown_crust {
    Deposit layer;
    float3 places MEANING("Standard draws of the place, which a choice between kinds of matter follows");
    float seen MEANING("Share of the spread between places a pixel still shows") = 1.0F;
    Dual<2> surplus MEANING("Local excess in growth between mounds, bounded by the depth already built") = 0.0F;
};

struct material_vine_paths::Stem {
    Dual<2> climbed MEANING("Meters from the line it started at");
    Dual<2> across MEANING("Meters to its middle, across it");
    Dual<2> years MEANING("Years since its tip passed");
    float width;
    float direction MEANING("Angle of growth in the plane of the wall");
    float outside MEANING("Meters to its bark") = INFINITY;
    uint name;
    uint twig;

    auto present() const -> bool { return metal::isfinite(outside); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CRUST]

static inline auto domed(const Dual<2> inward) -> Dual<2> {
    const Dual<2> across = saturate(inward);
    return across * (2.0F - across);
}

inline auto material_crust::mound(const Front& site, const float largest) -> Mound {
    const Dual<2> extent = saturating_growth(max(site.depth, 0.0F) + site.radius, largest);
    return {extent, saturate(min(extent - site.radius, site.seam) / max(extent, FLT_EPSILON)) * site.covered};
}

inline auto material_crust::place(const Surface_location& at, const uint seed, const uint lane) const -> Dual<2> { return aging.field(at, branch(branch(seed, 6U), lane), patch_wavelength); }

[[gnu::always_inline]] inline auto material_crust::operator()(const material_fronts& fronts, const Surface_state& held, const Dual<2> age, const Deposit under, const float added) const
    -> Grown_crust {
    const Front site = fronts.within(sites, 3U)(held, age);
    const auto [radius, inward] = mound(site, 0.5F * site.size);
    const float order = 1.0F + 2.0F * gathering;
    const float resolved = radius.value > 0.0F ? frequency_clamp(held.site.footprint() * metal::sqrt(metal::mix(order, 1.0F, added)) / (2.0F * radius.value)) : 0.0F;
    const Dual<2> crown = domed(inward);
    const float skin = renewal > 0.0F ? saturating_growth(under.age, renewal).value : under.age;
    const float formed = metal::mix(skin, metal::max(site.since, 0.0F), metal::mix(0.5F * site.covered.value, crown.value, resolved));
    const float crumbs = metal::min(crystal, crumble) > 0.0F ? 0.5F : 0.0F;
    const float wavelength = patch_wavelength * crystal;
    const auto places = collected<3U>([&](const uint lane) { return place(held.site, fronts.seed, lane); });
    const auto grains = collected<2U>([&](const uint lane) { return crumbs > 0.0F ? rough(held.site, wavelength, brownian, branch(branch(fronts.seed, 4U), lane), 0x1p-7F * wavelength) : Dual<2>(); });
    const Dual<2> tips = grains[0].without_unresolved_variance();
    const float2 bounds = unit_draws(uint2(0U, UINT_MAX));
    const float drawn = normal_quantile(metal::clamp(metal::mix(0.5F, site.draws.z, resolved), bounds.x, bounds.y));
    const Dual<2> ageing = (places[0].without_unresolved_variance() + crown * drawn) * (variation * M_SQRT1_2_F);

    const Dual<2> peak = saturating_growth(radius * relief, under.depth * gathering);
    const float slope = safe_div(peak.value, radius.value);
    const float power = metal::mix(2.0F * (order + 4.0F) / (2.0F * order - 1.0F), 2.0F, added) * slope * slope;
    const Dual<2> standing = ((1.0F + gathering) * powr(crown, order) - crown) * safe_div(1.0F - added, gathering) + crown * added;
    const Dual<2> rise = peak * (standing * resolved + 0.5F * added * site.covered.value * (1.0F - resolved)) + held.site.unresolved_slopes(site.covered.value * power, resolved);
    const float surplus = metal::precise::tanh(0.5F * ageing.value);
    const float rate = 0.5F * (1.0F - surplus * surplus);
    const Dual<2> excess = ageing.mapped(surplus, rate, -surplus * rate);
    const Dual<2> gathered = under.depth + rise + saturating_growth(under.depth + rise, crystal * crumble) * excess;
    const Dual<2> depth = max(gathered + saturating_growth(gathered, crystal) * crumble * tips, 0.0F);

    const float seen = metal::mix(1.0F - places[0].variance, 1.0F - grains[0].variance, crumbs);
    const float unit = safe_div(1.0F, metal::sqrt(seen));
    const float2 exposure = (float2(places[1].value, places[2].value) * metal::sqrt(1.0F - crumbs) + float2(grains[1].value, -tips.value) * metal::sqrt(crumbs)) * unit;
    return {{depth, formed, {ageing.value, exposure.x, exposure.y}, metal::max(rise.value, 0.0F)}, float3(places[0].value, places[1].value, places[2].value) * unit, seen, excess};
}

// --- [LOBES]

[[gnu::always_inline]] inline auto material_lobes::operator()(const Front& front, const uint seed) const -> Margin {
    return by_reference([&]() __attribute__((always_inline)) -> Margin {
        struct Arc {
            float low;
            float high;
            uint name;
        };

        constexpr float uneven = 0.6F;
        const Margin plain{front.covered, 1.0F, min(front.depth, front.seam)};
        const Dual<2> away = length(front.offset);
        const auto parted = [&]() __attribute__((always_inline)) -> Margin {
            const float half_width = 0.5F * width;
            const Dual<2> round = away * math_tau;
            const float doublings = metal::log2(round.value / width);
            const Steps<material_lobe_splits> splits(metal::max(doublings, 0.0F));
            const float opened = metal::saturate(doublings + 1.0F);
            const float opening = metal::saturate(doublings - float(splits.count));
            const Dual<2> heading = turn(front.offset[0], front.offset[1]).without_unresolved_variance() + unit_draws(front.parent, seed).x;
            const Dual<2> place = heading - metal::floor(heading.value);
            const auto cut = [&](const Arc held) { return metal::mix(held.low, held.high, 0.5F + uneven * variety * (unit_draws(held.name, seed, 1U).x - 0.5F)); };
            const auto child = [](const uint name, const uint step, const bool after) { return pcg(uint3(name, step, uint(after))).x; };
            const auto halved = [&](const uint step, const Arc held) {
                const float middle = cut(held);
                const bool after = place.value >= middle;
                return Arc{after ? middle : held.low, after ? held.high : middle, child(held.name, step, after)};
            };
            const Arc lobe = fold(splits, Arc{0.0F, 1.0F, front.parent}, halved);
            const float fork = cut(lobe);
            const auto shortened = [&](const uint name) { return unit_draws(name, seed, 2U).x; };
            const auto depth = [&](const bool after) {
                const float lost = metal::mix(shortened(lobe.name), shortened(child(lobe.name, splits.count, after)), opening);
                return front.depth - 0.5F * variety * reach * lost;
            };
            const Dual<2> beside = min(place - lobe.low, lobe.high - place) * round;
            const Dual<2> nearest = min(beside, abs(place - fork) * round + (1.0F - opening) * width) + (1.0F - opened) * width;
            const Dual<2> apart = saturate(1.0F - max(front.depth, 0.0F) * (1.0F / reach));
            const Dual<2> inset = apart * (1.0F + gap);
            const Dual<2> edge = half_width - length(max(half_width * inset - nearest, 0.0F), max(half_width - depth(place.value >= fork), 0.0F));
            const float seen = frequency_clamp(metal::max(metal::length(away.slope), round.value * metal::length(heading.slope)) / width);
            const Dual<2> here = shape_coverage(-edge);
            const Dual<2> section = domed(edge * (1.0F / half_width));
            const auto averaged = [&]() {
                const float2 spans = float2(fork - lobe.low, lobe.high - fork) * (round.value / half_width);
                const Dual<2> outer = inset - 2.0F * (1.0F - opened);
                const auto finger = [&](const float span, const float other, const bool after) {
                    const Dual<2> crown = domed(depth(after) * (1.0F / half_width));
                    const float setback = metal::min(2.0F * (1.0F - opening), other);
                    const float ridge = metal::min(0.5F * (span + setback), span);
                    const auto side = [&](const float extent, const Dual<2> start) {
                        const Dual<2> bare = min(max(start - sqrt(crown), 0.0F), extent);
                        const Dual<2> high = max(start - bare, 0.0F);
                        const Dual<2> low = max(start - extent, 0.0F);
                        const Dual<2> missing = (high - low) * (high * high + high * low + low * low) * (1.0F / 3.0F);
                        return Dual_vector<2, 2>{{{extent - bare, max(crown * (extent - bare) - missing, 0.0F)}}};
                    };
                    return crown.value > 0.0F ? side(ridge, outer) + side(span - ridge, outer - setback) : Dual_vector<2, 2>{};
                };
                return (finger(spans.x, spans.y, false) + finger(spans.y, spans.x, true)) * safe_div(1.0F, spans.x + spans.y);
            };
            const auto mean = seen < 1.0F ? averaged() : Dual_vector<2, 2>{};
            const Dual<2> share = mix(mean[0], here, seen);
            const Dual<2> height = seen < 1.0F ? safe_div(mix(mean[1], here * section, seen), share) : section;
            return {front.covered * share, height, mix(plain.inside, min(edge, front.seam), seen), apart * apart * lift};
        };
        return metal::min(width, reach) > 0.0F && away.value > 0.0F && front.covered.value > 0.0F ? parted() : plain;
    });
}

// --- [YEARS]

inline auto material_growing_years::vigor(const material_needs needs, const Dual<2> soaked, const Dual<2> open, const float rained) const -> Dual<2> {
    const auto fed = [](const Dual<2> lit) __attribute__((always_inline)) { return lit * exp(1.0F - lit); };
    const auto gained = [&](const float season) {
        const auto then = [&](const float mean, const float swing) { return mean * metal::max(1.0F + season * swing, 0.0F); };
        const Dual<2> lit = needs.light > 0.0F ? open * (then(light, light_season) / needs.light) : Dual<2>(1.0F);
        const float dried = metal::exp(-safe_div(metal::min(needs.store * then(rains, rain_season), then(rain, rain_season) * rained), then(drying, drying_season)));
        const Dual<2> wet = 1.0F - (1.0F - metal::min(then(damp, damp_season), 1.0F) * fed(max(lit, 1.0F))) * (1.0F - soaked) * dried;
        const Dual<2> grown = min(needs.wet > 0.0F ? wet * (1.0F / needs.wet) : Dual<2>(1.0F), 1.0F) * fed(min(lit, 1.0F)) * safe_div(fallout, needs.fallout, 1.0F);
        return max(grown - needs.upkeep, 0.0F);
    };
    return (gained(-M_SQRT1_2_F) + gained(M_SQRT1_2_F)) * (0.5F / (1.0F - needs.upkeep));
}

// --- [GROWTH]

[[gnu::always_inline]] inline auto material_growth::lost(const Surface_state held) const -> Surface_loss { return cover.etching > 0.0F ? cover.eaten(cover.arrived(held, years)) : Surface_loss(0.0F); }

[[gnu::always_inline]] inline auto material_growth::operator()(const Surface_state held, const Local_loss taken) const -> Surface_state {
    const material_cover::Arrival arrival = cover.arrived(held.raised(taken.depth.without_unresolved_variance()), years);
    return arrival.seen ? cover.laid(held, arrival, held.constituent + 1U, {}, taken.on()) : held;
}

[[gnu::always_inline]] inline auto material_cover::arrived(const Surface_state& held, const material_growing_years years) const -> Arrival {
    return by_reference([&]() __attribute__((always_inline)) -> Arrival {
        constexpr float faded = 8.0F;
        const auto& around = held.surroundings;
        const Dual<2> vigor = years.vigor(needs, soaked_share(held, fronts.preference.reach), around.visibility.field() * held.local_visibility, rain_left(held));
        const Front front = fronts(held, metal::min(years.age, held.age) - late, 0.0F, vigor);
        const material_lobes::Margin body = lobes(front, branch(fronts.seed, 7U));
        return {
            body,
            max(front.age, 0.0F),
            front.depth,
            front.beyond(bleed),
            vigor,
            body.covered.value > 0.0F || (bleed > 0.0F && front.depth.value > -faded * bleed),
            fronts.preference.soil != 0.0F && metal::max(around.loose.value, held.deposit) > 0.0F
        };
    });
}

inline auto material_cover::bites(const Arrival& arrival) const -> bool { return etching > 0.0F && !arrival.fed && arrival.body.covered.value > 0.0F; }

[[gnu::always_inline]] inline auto material_cover::eaten(const Arrival& arrival, const Dual<2> share) const -> Surface_loss {
    const auto bitten = [&]() __attribute__((always_inline)) -> Surface_loss {
        const Dual<2> covered = arrival.body.covered * share;
        return {min(arrival.since, fallen_by()) * covered * etching, covered.value};
    };
    return bites(arrival) ? bitten() : Surface_loss(0.0F);
}

inline auto material_cover::living(const Surface_state& held, const Dual<2> since) const -> Dual<2> {
    const Dual<2> left = lifetime > 0.0F ? exp(-max(since * (1.0F / lifetime) - 1.0F, 0.0F)) : Dual<2>(1.0F);
    const auto renewed = [&] {
        const auto sizes = crust.aging.most > 0.0F ? crust.aging : fronts.sites.sizes;
        return mix(patches(sizes.field(held.site, branch(fronts.seed, 8U), patch_wavelength), saturate(regrowth * sizes.rate(held, branch(fronts.seed, 8U)))), 1.0F, left);
    };
    return regrowth > 0.0F && left.value < 1.0F ? renewed() : left;
}

inline auto material_cover::tips(const Surface_location& at, const Pattern_period period) const -> Dual<2> {
    const float3 normal = at.normal();
    const float3 weights = normal * normal;
    return fold(Steps<3U>(3U), Dual<2>(), [&](const uint axis, const Dual<2> sum) {
        const auto projected = [&] {
            const auto plane = at.mapped([&](const float3 step) { return axis == 0U ? float3(step.yzx) : axis == 1U ? float3(step.zxy) : step; }, 1.0F);
            const material_strands growth = with<&material_strands::seed>(shoots, branch(branch(fronts.seed, shoots.seed), axis));
            return growth.relief(straight_guide(plane, 0.0F, period)) * weights[axis];
        };
        return weights[axis] > 0.0F ? sum + projected() : sum;
    });
}

[[gnu::always_inline]] inline auto material_cover::laid(const Surface_state& held, const Arrival& arrival, const uint name, const Territory territory, const Dual<2> shown) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto& body = arrival.body;
        const Dual<2> area = body.covered * territory.share;
        const Dual<2> covered = body.covered * shown;
        const Dual<2> since = arrival.since;
        const Dual<2> progress = building > 0.0F ? saturating_growth(since * arrival.vigor, building) * (1.0F / building) : Dual<2>(1.0F);
        const bool tufted = shoots.active();
        const float span = tufted ? metal::max(thickness, shoots.length) : width;
        const float resolved = span > 0.0F ? frequency_clamp(held.site.footprint() / span) : 0.0F;
        const Dual<2> inward = max(arrival.depth, 0.0F);
        const Dual<2> edge = width > 0.0F ? saturate(1.0F - inward * (1.0F / width)) : Dual<2>();
        const Dual<2> shoulder = resolved > 0.0F ? mix(1.0F, domed(inward / span), resolved) : Dual<2>(1.0F);
        const Dual<2> stand = tufted ? shoulder * saturate(arrival.vigor) : Dual<2>(1.0F);
        const Dual<2> left = living(held, since);
        const auto ringed = [&]() __attribute__((always_inline)) {
            const Dual<2> rings = since.without_unresolved_variance() * (1.0F / season);
            return 1.0F - (1.0F - cospi(rings * 2.0F) * frequency_clamp(metal::length(rings.slope))) * (0.5F * banding);
        };
        const Dual<2> zoned = season * banding > 0.0F ? ringed() : Dual<2>(1.0F);
        const float years = regrowth > 0.0F ? metal::min(since.value, fallen_by()) : since.value;
        const Dual<2> built = progress * zoned * stand;
        const Dual<2> lip = (1.0F - squared(1.0F - shoulder)) * edge * rim;
        const Deposit even{built * body.section * (1.0F + lip) * thickness, years, {}, 0.0F};
        const Grown_crust skin = thickness > 0.0F ? crust(fronts, held, since, even, 1.0F) : Grown_crust{even, 0.0F};
        const Dual<2> growth = tufted && area.value * left.value > 0.0F && skin.layer.depth.value > 0.0F ? tips(held.site, held.period) * built * body.section : Dual<2>();
        const Dual<2> mat = tufted ? skin.layer.depth * (1.0F + skin.surplus) : skin.layer.depth;
        const auto cushion = [&] {
            const Dual<2> shoots_up = saturate(safe_div(growth, shoots.depth));
            const Dual<2> shelter = saturate(safe_div(mat, thickness));
            return mix(shelter, 1.0F, shoots_up);
        };
        const Dual<2> density = tufted ? cushion() : Dual<2>(1.0F);
        const Deposit whole = with<&Deposit::depth>(skin.layer, (mat + growth) * density);
        const Deposit seen = whole.worn(held.surroundings.worn);
        const float exposed = metal::saturate(safe_div(seen.depth.value, thickness));
        const float young = tufted ? exposed * metal::saturate(safe_div(seen.depth.value - even.depth.value + growth.value, shoots.depth + skin.layer.mound)) : 0.0F;
        const material_deposit living_tone = young > 0.0F ? matter.hemmed(matter.fresh, young) : matter;
        const float margin_share = hem > 0.0F ? shape_coverage(min(body.inside, territory.seam) - hem, hem).value : 0.0F;
        const material_deposit toned = (hem > 0.0F ? living_tone.hemmed(margin, margin_share) : living_tone).parted(skin.seen);
        const Dual<2> lifted = body.rise * area * left * built * safe_div(seen.depth.value, whole.depth.value);
        const Surface_state etched = etching > 0.0F && arrival.fed ? held.raised(min(since, fallen_by()) * area * -etching) : held;
        const Surface_state beside = stained(etched, matter, arrival.beyond * (1.0F - area) * territory.share * stain);
        const float opened = covered.value <= 0.5F ? INFINITY : left.value < 0.5F ? since.value - fallen_by() : seen.hiding(matter) > 0.5F ? since.value : INFINITY;
        const Surface_state grown = seen.laid(beside, toned, covered * left, area * left, name)
                                        .raised(lifted)
                                        .with<&Surface_state::moisture, &Surface_state::age>(max(held.moisture.field(), soaking * exposed * covered * left), metal::min(held.age, opened));
        const auto shed = [&]() __attribute__((always_inline)) {
            const auto fallen = [&](const Dual<2> extent) { return max((1.0F - left) * extent * remains - held.surroundings.worn, 0.0F); };
            return grown.strewn(fallen(area), matter.face(matter.dried), -expm1(fallen(covered) * -matter.scattering), matter.porosity);
        };
        return remains > 0.0F ? shed() : grown;
    });
}

// --- [COMMUNITY]

[[gnu::always_inline]] inline auto material_community::claimed(const Surface_state& held) const -> metal::array<Claim, material_community_layers> {
    return by_reference([&]() __attribute__((always_inline)) -> metal::array<Claim, material_community_layers> {
        constexpr uint layers = material_community_layers;
        return fold(Steps<field_rows_limit>(covers.count), metal::array<Claim, layers>{}, [&](const uint index, const metal::array<Claim, layers> before) __attribute__((always_inline)) {
            const material_cover cover = covers.first[index];
            const material_cover::Arrival arrival = cover.arrived(held, years);
            const Dual<2> since = arrival.since;
            const Claim next{
                since + cover.overgrowth,
                arrival.body.covered * cover.living(held, since),
                metal::length(metric_relief(held.site, since.without_unresolved_variance()).slope),
                index,
                cover.bites(arrival) && since.value > 0.0F
            };
            const uint place = fold(Steps<layers>(), 0U, [&](const uint rank, const uint ahead) { return ahead + uint(before[rank].years.value >= next.years.value); });
            return arrival.seen ? collected<layers>([&](const uint rank) { return rank < place ? before[rank] : rank == place ? next : before[rank - 1U]; }) : before;
        });
    });
}

[[gnu::always_inline]] inline auto material_community::parted(const metal::array<Claim, material_community_layers> claims) -> metal::array<material_cover::Territory, material_community_layers> {
    return by_reference([&]() __attribute__((always_inline)) -> metal::array<material_cover::Territory, material_community_layers> {
        constexpr uint layers = material_community_layers;
        return collected<layers>([&](const uint index) {
            const Claim own = claims[index];
            return fold(Steps<layers>(), material_cover::Territory{}, [&](const uint other, const material_cover::Territory left) {
                const Claim rival = claims[other];
                const auto shared = [&]() -> material_cover::Territory {
                    const Dual<2> sooner = own.years - rival.years;
                    return {left.share * (1.0F - rival.living * positive_share(-sooner)), min(left.seam, sooner * safe_div(1.0F, own.slowness + rival.slowness, 1.0F / FLT_EPSILON))};
                };
                return other != index && rival.living.value > 0.0F ? shared() : left;
            });
        });
    });
}

[[gnu::always_inline]] inline auto material_community::lost(const Surface_state held) const -> Surface_loss {
    const auto bitten = [&]() __attribute__((always_inline)) -> Surface_loss {
        const auto claims = claimed(held);
        const auto grounds = parted(claims);
        return fold(Steps<material_community_layers>(covers.count), Surface_loss(0.0F, 0.0F), [&](const uint index, const Surface_loss before) __attribute__((always_inline)) {
            const material_cover cover = covers.first[claims[index].cover];
            const auto deeper = [&]() __attribute__((always_inline)) -> Surface_loss {
                const Surface_loss next = cover.eaten(cover.arrived(held, years), grounds[index].share);
                return {before.depth + next.depth, metal::min(before.coverage + (next.depth.value > 0.0F ? next.coverage : 0.0F), 1.0F)};
            };
            return cover.etching > 0.0F && claims[index].stands() && grounds[index].share.value > 0.0F ? deeper() : before;
        });
    };
    const bool bites = fold(Steps<field_rows_limit>(covers.count), false, [&](const uint index, const bool before) { return before || covers.first[index].etching > 0.0F; });
    return bites ? bitten() : Surface_loss(0.0F);
}

[[gnu::always_inline]] inline auto material_community::operator()(const Surface_state held, const Local_loss taken) const -> Surface_state {
    constexpr uint layers = material_community_layers;
    const Surface_state whole = held.raised(taken.depth.without_unresolved_variance());
    const auto claims = claimed(whole);
    const auto grounds = parted(claims);
    const auto part = [&](const uint index) { return claims[index].bites ? taken.on() : taken.off(); };
    return fold(Steps<layers>(covers.count), held, [&](const uint index, const Surface_state& ground) __attribute__((always_inline)) {
        const Claim own = claims[index];
        const auto grown = [&]() __attribute__((always_inline)) {
            const material_cover cover = covers.first[own.cover];
            const auto exposed = [&](const bool here) {
                const Dual<2> above = fold(Steps<layers>(), Dual<2>(), [&](const uint other, const Dual<2> sum) {
                    return other > index ? sum + grounds[other].share * claims[other].living * (here ? part(other) : 1.0F) : sum;
                });
                return min(grounds[index].share / max(1.0F - above, FLT_EPSILON), 1.0F);
            };
            const Dual<2> share = exposed(false);
            const Dual<2> shown = taken.whole_texel() ? share : exposed(true) * part(index);
            return cover.laid(ground, cover.arrived(whole, years), held.constituent + 1U + own.cover, {share, grounds[index].seam}, shown);
        };
        return own.stands() && grounds[index].share.value > 0.0F ? grown() : ground;
    });
}

// --- [PATHS]

[[gnu::always_inline]] inline auto material_vine_paths::nearest(const Surface_state& held, const Path_tree tree, const bool former) const -> metal::array<Stem, 2> {
    return by_reference([&]() __attribute__((always_inline)) -> metal::array<Stem, 2> {
        struct Climb {
            float years;
            float slowness;
            bool alive;
        };

        const bool trained = path.waypoints.count > 1U;
        const float span = path.reach > 0.0F ? path.reach : spacing * float(metal::max(plants, 1U));
        const Drawn_stroke wire = trained ? path.drawn(tree, held.site, span) : Drawn_stroke{};
        const Dual<2> climbed = trained ? wire.along : height_over(held, foot);
        const float planted = metal::min(years.age, held.age) - (former ? cut : 0.0F);
        const float climbing = speed * years.vigor(needs).value;
        const auto grown = [&]() __attribute__((always_inline)) {
            const Ground_frame frame = Ground_frame::of(held);
            const Repeating_lattice strips = repeating(metal::float2x2(float2(spacing, 0.0F), float2(0.0F)), held.period, metal::precise::atan2(frame.pull[0].y, frame.pull[0].x));
            const bool round = !trained && column.girth > 0.0F;
            const int count = round ? metal::max(int(metal::rint(column.girth / spacing)), 1) : trained ? 0 : strips.columns();
            const float pitch = round ? column.girth / float(count) : spacing;
            const auto flat = [&] { return material_round_body::Around{held.site.along(frame.axes * float3(strips.stated[0].x, strips.stated[1].x, 0.0F)), 1.0F}; };
            const auto beside = [&]() { return material_round_body::Around{wire.across + 0.5F * pitch * float(metal::max(plants, 1U)), 1.0F}; };
            const material_round_body::Around there = trained ? beside() : round ? column.around(held) : flat();
            const float scale = there.scale;
            const float2 right = trained ? metric_relief(held.site, wire.across).slope : held.surroundings.along_gravity(float2(1.0F, 0.0F));
            const float turned = metal::dot(held.shape(reach).slope, right);
            const float2 heading = trained ? (metal::transpose(frame.axes) * float3(wire.line.heading)).xy : float2(0.0F, -1.0F);
            const Dual<2> place = there.place + (safe_div(pull * turned, scale) - start);
            const float times = safe_div(climbed.value, forking);
            const int fork = int(metal::min(uint(times), metal::min(forks, uint(material_vine_forks))));
            const float along = metal::saturate(times - float(fork));
            const float bump = along * (1.0F - along);
            const auto words = [&](const int strip, const int after) {
                const int first = strip >> after;
                return pcg(uint4(as_type<uint>(strip - (first - wrapped_index(first, count)) * (1 << after)), uint(after), seed, trained ? wire.line.contour : 0U));
            };
            const auto middle = [&](const int strip, const int after) { return (float(strip) + 0.5F + wander * (unit_draws(words(strip, after)).x - 0.5F)) * metal::ldexp(pitch, -after); };
            const int parent = int(metal::floor(metal::ldexp(place.value / pitch, metal::max(fork - 1, 0)))) - 1;
            return fold(Steps<6U>(fork > 0 ? 6U : 3U), metal::array<Stem, 2>{}, [&](const uint index, const metal::array<Stem, 2>& best) __attribute__((always_inline)) {
                const int strip = fork > 0 ? 2 * (parent + int(index >> 1U)) + int(index & 1U) : parent + int(index);
                const float own = middle(strip, fork);
                const float from = fork > 0 ? middle(strip >> 1, fork - 1) : own;
                const float lean = (own - from) * 30.0F * bump * bump * safe_div(1.0F, forking) * scale;
                const bool stands = plants == 0U || uint(wrapped_index(strip >> fork, count)) < plants;
                const Climb climb = fold(Steps<material_vine_forks + 1U>(uint(fork) + 1U), Climb{planted, 0.0F, stands}, [&](const uint step, const Climb before) {
                    const int after = int(step);
                    const int passed = strip >> (fork - after);
                    const float4 draws = unit_draws(words(passed, after));
                    const float slowness = metal::exp2(-speed_spread * (2.0F * draws.y - 1.0F)) / climbing;
                    const float reached = after < fork ? float(step + 1U) * forking : climbed.value;
                    const float length = reached - float(step) * forking;
                    const float fresh = reached - stump;
                    const float left = before.years - length * slowness;
                    const bool second = after > 0 && bool(passed & 1) != (unit_draws(words(passed >> 1, metal::max(after, 1) - 1)).z < 0.5F);
                    return Climb{
                        !former && cut > 0.0F && fresh > 0.0F && fresh <= length ? metal::min(left, cut - dormancy - fresh * slowness) : left,
                        slowness,
                        before.alive && (!second || draws.w < branching)
                    };
                });
                const float width = tip + thickening * climb.years;
                const Dual<2> across = (place * scale - climbed.mapped(metal::mix(from, own, smootherstep(along)) * scale, lean)) * metal::rsqrt(1.0F + lean * lean);
                const float outside = metal::abs(across.value) - 0.5F * width;
                const auto ranked = [&]() __attribute__((always_inline)) -> metal::array<Stem, 2> {
                    const float2 axis = heading + lean * float2(-heading.y, heading.x);
                    const Stem stem{
                        climbed, across, climbed.mapped(climb.years, -climb.slowness), width, metal::precise::atan2(axis.y, axis.x), outside, words(strip >> fork, 0).x, words(strip, fork).x
                    };
                    return outside < best[0].outside ? metal::array<Stem, 2>{{stem, best[0]}} : metal::array<Stem, 2>{{best[0], stem}};
                };
                return climb.alive && climb.years > 0.0F && outside < best[1].outside ? ranked() : best;
            });
        };
        return metal::min3(planted, climbing, spacing) > 0.0F && climbed.value > 0.0F && (!trained || (wire.seen.place.found() && wire.upright > 0.0F)) ? grown() : metal::array<Stem, 2>{};
    });
}

template <typename Read>
[[gnu::always_inline]] inline auto material_vine_reading::operator()(const Field_site, const Read read) const -> Field_sample {
    const Path_tree tree{reinterpret_cast<const device field_tree*>(read.rows(paths.path.waypoints))};
    const material_vine_paths::Stem stem = paths.nearest(read.surface(0U), tree)[0];
    const Dual<2> beside = stem.present() ? max(abs(stem.across) - 0.5F * stem.width, 0.0F) : Dual<2>(paths.spacing);
    return {stem.years, beside, Dual<2>(stem.direction), stem.climbed};
}

// --- [HOLDFASTS]

[[gnu::always_inline]] inline auto material_vines::pulled(const Surface_state& held) const -> Remains {
    const auto& roots = holdfasts;
    const auto left = [&]() __attribute__((always_inline)) -> Remains {
        const auto stems = paths.nearest(held, paths.path.tree(), true);
        const float pixel = held.site.footprint();
        const bool padded = roots.pad.y > 0.0F;
        const auto cluster = [&](const material_vine_paths::Stem& stem) __attribute__((always_inline)) -> Remains {
            const float station = metal::floor(stem.climbed.value / roots.spacing);
            const uint key = branch(stem.twig, as_type<uint>(int(station)));
            const float4 draw = unit_draws(key);
            const float span = metal::min(roots.spread, roots.spacing);
            const Dual<2> along = stem.climbed - (station * roots.spacing + 0.5F * span + draw.x * (roots.spacing - span));
            const float count = metal::max(1.0F, metal::floor(metal::mix(float(roots.least), float(roots.most + 1U), draw.y)));
            const float side = metal::copysign(1.0F, padded ? draw.z - 0.5F : stem.across.value);
            const Dual<2> across = side * stem.across - 0.5F * stem.width;
            const float base_radius = 0.5F * roots.width;
            const float row = padded ? count : metal::floor(0.5F * (count + float((draw.z < 0.5F) == (side < 0.0F))));
            const float step = span / metal::max(row, 1.0F);
            const float place = padded && (along.value != 0.0F || across.value != 0.0F) ? metal::precise::atan2(along.value, across.value) * count / math_tau
                                                                                        : metal::clamp(metal::floor(along.value / step + 0.5F * row), 0.0F, metal::max(row - 1.0F, 0.0F));
            const int index = wrapped_index(int(metal::rint(place)), int(count));
            const float4 part = unit_draws(key, uint(side > 0.0F), as_type<uint>(index));
            const float radius = 0.5F * metal::mix(roots.pad.x, roots.pad.y, part.y);
            const float reach = metal::mix(roots.length.x, roots.length.y, part.x);
            const float2 axis = padded ? bearing(math_tau * (float(index) + 0.5F * (part.z - 0.5F)) / count) : float2(1.0F, 0.0F);
            const float2 end = axis * (padded ? metal::min(reach, metal::max(0.5F * span - radius, 0.0F)) : reach);
            const Dual<2> local = padded ? along : along - step * (place + 0.5F - 0.5F * row);
            const Dual<2> run = across * axis.x + local * axis.y;
            const Dual<2> turn = saturate(run / metal::max(metal::length(end), FLT_EPSILON));
            const Dual<2> curl = turn * (1.0F - turn) * ((part.w - 0.5F) * (padded ? reach : step));
            const Dual<2> fiber = capsule(float2(0.0F), end, base_radius, 0.5F * base_radius)(across - axis.y * curl, local + axis.x * curl).distance;
            const Dual<2> edge = padded ? min(fiber, length(across - end.x, local - end.y) - radius) : fiber;
            const float breadth = padded ? span : roots.length.y;
            const Dual<2> offset = padded ? across : across - 0.5F * breadth;
            const Dual<2> band = shape_coverage(offset - 0.5F * breadth) - shape_coverage(offset + 0.5F * breadth);
            const float area = 0.75F * roots.width * reach + M_PI_F * radius * radius;
            const float filled = metal::saturate(safe_div(area * row, roots.spacing * breadth));
            const float seen = frequency_clamp(pixel / (padded ? metal::max(roots.width, 2.0F * radius) : step));
            const Dual<2> attached = mix(band * filled, shape_coverage(edge), seen);
            const Dual<2> tear = draw.w < roots.tearing ? shape_coverage(edge - base_radius) : Dual<2>();
            const Dual<2> torn = mix(band * (filled * roots.tearing), tear, seen);
            return row > 0.0F ? Remains{attached, torn} : Remains{};
        };
        return fold(Steps<2U>(), Remains{}, [&](const uint index, const Remains before) __attribute__((always_inline)) -> Remains {
            const auto& stem = stems[index];
            const Remains marks = stem.present() && stem.climbed.value > paths.stump && stem.outside < roots.length.y + roots.spread + pixel ? cluster(stem) : Remains{};
            return {max(before.attached, marks.attached), max(before.torn, marks.torn)};
        });
    };
    return paths.cut > 0.0F && metal::min3(roots.spacing, roots.width, roots.spread) > 0.0F ? left() : Remains{};
}

[[gnu::always_inline]] inline auto material_vines::lost(const Surface_state held) const -> Surface_loss {
    const auto broken = [&]() __attribute__((always_inline)) -> Surface_loss {
        const Dual<2> torn = pulled(held).torn * shape_coverage(-held.edge);
        return torn.value > 0.0F ? Surface_loss(torn * holdfasts.depth, torn.value) : Surface_loss(0.0F);
    };
    return held.unit.own.element != 0U && metal::abs(held.gap_depth) <= 0.0F && metal::min(holdfasts.tearing, holdfasts.depth) > 0.0F ? broken() : Surface_loss(0.0F);
}

// --- [STEMS]

[[gnu::always_inline]] inline auto material_vines::operator()(const Surface_state ground, const Local_loss taken) const -> Surface_state {
    const auto scarred = [&]() __attribute__((always_inline)) {
        const Remains marks = pulled(ground.raised(taken.depth.without_unresolved_variance()));
        const Dual<2> mean = max(marks.attached - taken.depth * safe_div(1.0F, holdfasts.depth), 0.0F);
        const Dual<2> share = taken.depth.value > 0.0F ? saturate(mean * taken.off()) : mean;
        const Deposit remains = Deposit{holdfasts.height, paths.cut}.worn(ground.surroundings.worn);
        return mean.value > 0.0F ? remains.laid(ground, holdfasts.matter, share, mean, ground.constituent + 1U) : ground;
    };
    const Surface_state held = paths.cut > 0.0F && holdfasts.spacing > 0.0F ? scarred() : ground;
    const auto stems = paths.nearest(held, paths.path.tree());
    const auto drawn = [&](const material_vine_paths::Stem& stem) __attribute__((always_inline)) -> Strand_sample {
        const float length = 4.0F * (stem.climbed.value + 1.0F);
        const auto grown = with<&material_strands::density, &material_strands::length, &material_strands::width, &material_strands::depth>(body, 1.0F, length, stem.width, rise * stem.width);
        const Dual<2> breadth = (paths.tip + paths.thickening * stem.years) * safe_div(1.0F, stem.width);
        return stem.present() ? grown.placed(Strand_guide{stem.climbed, stem.across, false}, stem.name, breadth) : Strand_sample{};
    };
    const auto climbed = [&]() __attribute__((always_inline)) {
        const Strand_sample nearest = drawn(stems[0]);
        const Strand_sample beside = drawn(stems[1]);
        const bool grafted = !stems[1].present() || stems[0].name == stems[1].name;
        const bool under = stems[0].name < stems[1].name;
        const Strand_sample upper = under && !grafted ? beside : nearest;
        const Strand_sample lower = under && !grafted ? nearest : beside;
        const auto crossed = [&]() __attribute__((always_inline)) { return with<&Strand_sample::height>(upper + lower, rested_on(upper.height, lower.height, upper.clear, body.stiffness)); };
        const Strand_sample vine = grafted ? forked(nearest, beside, 0.5F * (stems[0].width + stems[1].width)) : crossed();
        const float years = beside.height.value > nearest.height.value ? stems[1].years.value : stems[0].years.value;
        const Dual<2> share = saturate(vine.area());
        const float ripe = -expm1(-safe_div(years, ripening, INFINITY));
        const material_tone bark = shoot.turned(wood, ripe);
        const float shade = metal::exp(variety * triangular_quantile(unit_draws(uint2(vine.element)).x));
        const auto rind = dielectric_surface(reflectance_scaled(float3(bark.color), float3(shade)), bark.roughness);
        const uint element = held.dominated_by(rind, share.value) ? vine.element : held.element;
        const auto rested = [&](const Dual<2> bed) { return rested_on(vine.height, bed, vine.clear, body.stiffness * ripe); };
        return held.replaced(rind, share, held.constituent + 1U).with<&Surface_state::element, &Surface_state::height, &Surface_state::coat>(element, rested(held.height), rested(held.coat));
    };
    return stems[0].outside < 0.5F * stems[0].width + held.site.footprint() ? climbed() : held;
}

#endif
