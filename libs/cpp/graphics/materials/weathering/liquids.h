#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#include "deposits.h"
#include "fronts.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/tooling/impressions.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_condensation_grades = 10 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_liquid_constituent : uint32_t {
    material_liquid_constituent_liquid = material_solid_constituent_count,
    material_liquid_constituent_foam
} material_liquid_constituent;

typedef struct SUBJECT(age) material_foam {
    packed_float3 color COLOR("Color of a dry raft of bubbles, linear Rec.709");
    float returned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that raft turns back");
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the liquid a raft covers at its edge, 0 for none");
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of the logarithm of that share between places") USUAL(0.0F, 1.5F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Depth of liquid by which rafts have parted, 0 keeping them everywhere alike");
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a raft") USUAL(0.02F, 1.0F);
    float hole PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean size of the holes in the lace a raft breaks into, 0 for a raft that thins alike everywhere") USUAL(0.005F, 0.1F);
    float sizes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the sizes of those holes, 0 for holes alike and 1 for small ones beside large ones");
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Farthest a wall of the lace departs from the mean width, over it. Past 1 some are missing and their holes run together") USUAL(0.0F, 1.0F);
    float corner PARAMETER(parameter_unit_one, 0.0F, 0.6F, "Radius of the corners of a hole over the mean size, which thickens the lace where its walls meet") USUAL(0.0F, 0.5F);
    float bubble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Diameter of the largest bubbles") USUAL(0.0005F, 0.01F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a bubble's skin with the finer bubbles on it");
    uint32_t seed SEED("Draw of the rafts");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_state& wet, const Dual<2> depth) const -> Surface_state;
#endif
} material_foam;

typedef struct SUBJECT(age) material_slick {
    material_patches lenses MEANING("Lenses of oil, stretched along the runoff where water moves. Without a spacing the oil covers the liquid");
    float thickness PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Thickness of the interference film on the liquid, 0 for none") USUAL(0.1F, 1.0F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Fraction by which a lens thickens toward its middle and thins at its edge");
    float ior PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of the film");
} material_slick;

typedef struct ROLE(wear, 1.0F) SUBJECT(age) material_liquid {
    material_constituent body;
    material_foam foam;
    material_slick oil;
    float level PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Height the liquid stands at over the same zero as the ground, adding to what flowed there");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Film left on ground above that level") USUAL(0.0F, 0.0002F);
    material_roughness waves MEANING("Waves on it where it stands deep enough, none for a still one") PER_SURFACE;
    float contact PARAMETER(parameter_unit_radian, 0.0F, 1.57F, "Angle its edge meets the ground at");
    float capillary PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height surface tension lifts its edge over, 0.0027 for water");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height above the level that pores draw it to") USUAL(0.0F, 0.1F);
    float porosity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ground's volume that is open to the liquid, where the ground itself states less");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face");
    float frozen PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it that froze, on which later snow lies, from which a broom takes nothing and which a thaw takes. 0 for a liquid");
    uint32_t seed SEED("Draw of the waves");
    STAGE
} material_liquid;

typedef struct ROLE(wear, 0.1F) SUBJECT(age) material_condensation {
    float largest PARAMETER(parameter_unit_meter, 0.00001F, 0.05F, "Diameter of the largest drops. On an upright face one runs past about 5 mm on clean glass") USUAL(0.001F, 0.008F);
    uint32_t grades PARAMETER(parameter_unit_one, 1, material_condensation_grades, "Halvings from the largest drops to the finest");
    float coverage PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the free face drops of one size cover, each size in the gaps larger ones left") USUAL(0.2F, 0.6F);
    float contact PARAMETER(parameter_unit_radian, 0.05F, 1.5F, "Angle a drop meets the face at, small on a clean one") USUAL(0.5F, 1.4F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a drop strays from round, the length of the longest over its breadth less one") USUAL(0.0F, 0.4F);
    float hanging PARAMETER(
        parameter_unit_meter, 0.0F, 0.01F, "Width at which a drop lets go of an edge it hangs from, at its lowest points and in a row where it lies level, 0 for none. Some 5 mm for water")
        USUAL(0.002F, 0.006F);
    material_constituent body MEANING("The liquid");
    float runs PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between drops that ran down the face, 0 for none");
    float run_share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places where one ran");
    float run_length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Longest run");
    float regrowth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Size drops grew to again in the way of one that ran, over the largest, 0 for a bare way") USUAL(0.0F, 0.5F);
    float tail PARAMETER(parameter_unit_one, 1.0F, 10.0F, "Length of the half a running drop trails over the half it leads with") USUAL(1.0F, 3.0F);
    float meander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Steepest slope of a run against the way it fell") USUAL(0.0F, 0.4F);
    material_deposit matter MEANING("What the drops leave, as lime, salt or fat");
    float dried PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the time the largest drops take to dry that has passed. Small ones leave their rings first");
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the ring a drop leaves at its edge, thinning out inward") USUAL(0.00001F, 0.0005F);
    float crust PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Thickness of that ring") USUAL(0.000001F, 0.00003F);
    uint32_t seed SEED("Draw of the drops");
    STAGE
} material_condensation;

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_stain {
    packed_float3 color COLOR("Color the liquid leaves on white cloth, linear Rec.709");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between spills, 0 for none") USUAL(0.05F, 1.0F);
    material_loss_sizes sizes MEANING("Radii of the spills, the largest also the reach behind a drawn front");
    float front PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Distance inside one more wetted place, as a corner or an edge a shape or stroke draws, 0 and below where that water never came");
    float strength PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Matter left inside a spill against a full stain") USUAL(0.05F, 1.0F);
    float tide PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Matter drying carried to the edge") USUAL(0.0F, 2.0F);
    float washing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the body's own browning, size or dye the liquid dissolved and carried to the edge") USUAL(0.0F, 0.4F);
    float rim PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of that edge") USUAL(0.0005F, 0.004F);
    float inset PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance inside the edge at which that matter gave out, near 0 for sugar and more for gum, size and salt") USUAL(0.0F, 0.004F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the edge strays, over the radius") USUAL(0.05F, 0.4F);
    uint32_t rewettings PARAMETER(parameter_unit_one, 0, 7, "Further times each place was wetted and dried");
    float shrinking PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Reach of each such time over the one before, a larger one taking up the lines it covers") USUAL(0.5F, 1.1F);
    float wet PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores inside that still hold the liquid, 0 for water that dried and most of them for oil");
    float ior PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Refractive index of that liquid, 1.47 for oil, 0 taken as that of water") USUAL(1.3F, 1.55F);
    material_deposit matter MEANING("What the liquid leaves lying on the face, as lime of hard water or salt of the road");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of that matter where a full stain stays, 0 where all of it goes into the body") USUAL(0.000001F, 0.0005F);
    uint32_t seed SEED("Draw of the spills");
    STAGE
} material_stain;

typedef struct SUBJECT(age) material_spring {
    packed_float2 place PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Where water leaves, right and down from the origin of the material: a bolt, or the middle of the lower edge of a ledge");
    float size PARAMETER(parameter_unit_one, 0.01F, 10.0F, "Width and length of its run over those stated") USUAL(0.3F, 2.0F);
    float load PARAMETER(parameter_unit_one, 0.0F, 10.0F, "What it leaves over a full run") USUAL(0.2F, 1.0F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Length of a sill, a gutter or a course, which water leaves at its ends and joints, 0 for one point") USUAL(0.0F, 3.0F);
    float piece PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance between two joints of it, 0 for an edge in one piece") USUAL(0.2F, 3.0F);
    float band PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height of the wall below all of it that stays wet and takes the matter, 0 for none") USUAL(0.0F, 0.15F);
    float fall PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Distance below it at which the next ledge ends its runs, 0 where none does") USUAL(0.0F, 3.0F);
} material_spring;

ROWS(material_spring);

typedef struct SUBJECT(age) material_run {
    float length PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Distance a run from the largest sources keeps its load over until it dries, on an upright face") USUAL(0.05F, 3.0F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Half width of that run at its source, beyond the source itself") USUAL(0.001F, 0.01F);
    float spreading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width a run gains down to its end over that distance, most of it near the end") USUAL(0.0F, 0.1F);
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction water runs in, 1.5708 down the picture");
    float filling PARAMETER(parameter_unit_year, 0.001F, 500.0F, "Time in which a run builds up");
    float drip PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the hard lines water gathers into within a run") USUAL(0.0005F, 0.005F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the load that goes into them, the rest an even film") USUAL(0.0F, 0.8F);
    float tide PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Matter drying carried to its sides and its end, over that of a full run, as in a drip that dried on the way. 0 for a run that fades out")
        USUAL(0.0F, 2.0F);
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of that edge") USUAL(0.0005F, 0.004F);
#ifdef __METAL_VERSION__
    enum { most_steps = 24 };

    auto farthest() const -> float { return 1.5F * length; }

    auto filled(const Dual<2> since) const -> Dual<2> { return filling > 0.0F ? saturating_growth(max(since, 0.0F), filling) / filling : shape_coverage(-since); }

    struct Course;

    auto on(const Surface_state& held) const -> Course;
    auto below(const Dual<2> down, const Dual<2> aside, const float scale = 1.0F, const float opening = 0.0F, const float stop = 0.0F) const -> Dual<2>;
    auto operator()(const Front_ground& field, const Surface_state& held, const Dual<2> years, const float retention = 0.0F) const -> Dual<2>;
    auto operator()(const material_line_source& line, const Surface_state& held, const Dual<2> years) const -> Dual<2>;
    auto operator()(const material_spring_rows springs, const material_fronts& sites, const Surface_state& held, const Dual<2> years) const -> Dual<2>;
#endif
} material_run;

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_leaks {
    material_deposit matter MEANING("What the water carries and leaves behind");
    material_fronts sources MEANING("Places it leaks from, the dose being years: drawn ones, and any line stated, as a crack, a joint or a stroke. Failing coats add theirs. Without any, all water of "
                                    "the storm carries the matter");
    float age PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the sources have been open, 0 for none");
    material_run run MEANING("Shape the water draws below each");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness left at the source of a full run") USUAL(0.000001F, 0.0005F);
    float retention PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius a source must reach before water carries its residue away, 0 for immediate drainage");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of water still running down the middle of a full run, which soaks the wall and feeds what grows there. 0 for a leak that dried")
        USUAL(0.0F, 0.0005F);
    float hanging PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the water that stays along an edge that looks down and leaves twice as much there, 0 for none") USUAL(0.0F, 0.006F);
    float passing PARAMETER(
        parameter_unit_meter, 0.0F, 10.0F, "Water the storm before it sends past a meter of width where it leaves most. Less leaves less and far more washes the wall clean. 0 without a storm")
        USUAL(0.0F, 0.05F);
    float slip PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matter that a closed face as glaze lets go and an open joint holds") USUAL(0.0F, 0.9F);
    packed_float3 up PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction that is up, into the face for a soffit drawn flat, 0 for the way the surface stands");
    uint32_t reserved;
    material_spring_rows springs MEANING("Points and ledges it leaks from that somebody chose one by one, beside the drawn ones");
    STAGE
#ifdef __METAL_VERSION__
    auto over(const Surface_state& held, const Surface_state& fed, const material_fronts& opened, const Dual<2> years) const -> Surface_state;
#endif
} material_leaks;

static_assert(sizeof(material_spring) == 32U && sizeof(material_run) == 36U && sizeof(material_leaks) == 528U && __builtin_offsetof(material_leaks, springs) == 512U);

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Dried_edge {
    Dual<2> reached MEANING("Share of the place the liquid came to");
    Dual<2> line MEANING("Matter drying carried to the edge there, 1 at its crest where a pixel shows it");

    static auto of(const Dual<2> inside, const float rim, const float pixel, const float inset = 0.0F) -> Dried_edge {
        constexpr float sharpness = 0.15F;
        const float breadth = metal::max3(rim, pixel, FLT_MIN);
        const float edge = metal::max3(sharpness * rim, pixel, FLT_MIN);
        const Dual<2> reached = smoothstep(0.0F, 2.0F * edge, inside);
        const Dual<2> past = inside - edge - inset;
        return {reached, reached * exp(max(past, past * (-1.0F / sharpness)) * (-1.0F / breadth)) * (rim / breadth)};
    }
};

struct material_run::Course {
    material_run run MEANING("The run as long as the slope of the face lets it be");
    float2 way MEANING("Way down the face, along the right and the down of the raster");
    float3 down MEANING("That way in the coordinates of the material");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STANDING]

static inline auto sets_overburden(const material_liquid& liquid) -> bool { return liquid.frozen > 0.0F; }

[[gnu::always_inline]] inline auto material_foam::operator()(const Surface_state& wet, const Dual<2> depth) const -> Surface_state {
    const auto floating = [&]() __attribute__((always_inline)) {
        const Dual<2> dense = min(amount * uneven(wet.site, patch, unevenness, branch(seed, 1U)) * exp(depth * -safe_div(1.0F, reach)), 1.0F);
        const auto laced = [&]() -> Dual<2> {
            const Cells<Euclidean_norm, 1U> holes{{}, 1.0F, sizes};
            const auto level = placed(in_plane(wet.site), branch(seed, 2U));
            return walled(holes, Cell_walls{0.0F, spread, corner}.covering(dense.value, sizes), level.repeating(wet.site.tile(), float2(hole))).covered;
        };
        const Dual<2> lace = hole > 0.0F ? laced() : dense;
        const float packed = -metal::log(1.0F - 0.5F * M_PI_F * metal::rsqrt(3.0F));
        const auto domed = [](const Dual<2> over, const Boolean_element<2>& place) {
            const Dual<2> inside = 1.0F - length_squared(place.local);
            return inside.value > 0.0F ? max(over, sqrt(inside) * place.radius) : over;
        };
        const Dual<2> domes = boolean_fold<2>(Boolean_model{.share = packed * float(bubble > 0.0F), .size = bubble, .least = 0.0F},
            wet.site,
            branch(seed, 3U),
            Dual<2>(0.0F),
            domed,
            [](const Dual<2> over, const Dual<2> drawn_domes, const Boolean_level sieve) { return over + drawn_domes * sieve.seen; });
        const Surface_state covered = wet.replaced(dielectric_surface(float3(color), roughness), lace * returned, material_liquid_constituent_foam);
        return covered.with<&Surface_state::coat>(covered.coat + domes * lace);
    };
    return amount > 0.0F && depth.value > 0.0F ? floating() : wet;
}

[[gnu::always_inline]] inline auto material_liquid::operator()(const Surface_state held) const -> Surface_state {
    constexpr float shallows = 0.23F;
    constexpr float skin = 1.0e-4F;
    const Dual<2> water = held.surroundings.water;
    const Dual<2> above = held.coat - level;
    const Dual<2> ground = select(above, min(above, 0.0F) - water, water.value > 0.0F);
    const auto wetted_edge = [&] {
        const Dual<2> steepness = length(slope_field(held.site, ground));
        const float2 angle = bearing(0.5F * (metal::atan(steepness.value) - contact));
        const float rate = 1.0F / (1.0F + steepness.value * steepness.value);
        const Dual<2> lifted = steepness.mapped(2.0F * capillary * angle.y, capillary * angle.x * rate, -capillary * rate * rate * (2.0F * steepness.value * angle.x + 0.5F * angle.y));
        const Dual<2> span = steepness * capillary;
        return ground.value >= lifted.value ? lifted : span.value > 0.0F ? exp((ground - lifted) / span) * lifted : Dual<2>();
    };
    const Dual<2> meniscus = capillary > 0.0F ? wetted_edge() : Dual<2>();
    const Dual<2> standing = meniscus - ground;
    const Dual<2> swell = waves(held.site, seed) * saturate(standing * safe_div(shallows, waves.amplitude));
    const Dual<2> gone = max(held.surroundings.worn, 0.0F);
    const float coating = metal::max(film - gone.value, 0.0F);
    const Dual<2> depth = max(standing + swell - gone, coating);
    const bool flooded = standing.value > film;
    const float filmed = -expm1(-safe_div(film, metal::max(held.pores.value, porosity) * skin));
    const Dual<2> damp = max(flooded || rise <= 0.0F ? Dual<2>(float(flooded)) : 1.0F - smootherstep(saturate(ground / rise)), filmed);
    const auto imbibed = [&]() __attribute__((always_inline)) {
        return held.with<&Surface_state::pores, &Surface_state::moisture, &Surface_state::moisture_ior>(
            max(held.pores, porosity), max(held.moisture.field(), damp), damp.value > held.moisture.value ? body.index() : held.moisture_ior);
    };
    const Surface_state soaked = damp.value > 0.0F ? imbibed() : held;
    const auto poured = [&]() __attribute__((always_inline)) {
        const auto clear = body.over(soaked.surface, depth.value, roughness);
        const auto floating = [&]() __attribute__((always_inline)) {
            const float2 flow(held.surroundings.runoff[0].value, held.surroundings.runoff[1].value);
            const float direction = metal::length_squared(flow) > 0.0F ? metal::precise::atan2(flow.y, flow.x) : oil.lenses.direction;
            const auto lenses = with<&material_patches::direction>(oil.lenses, direction);
            const Dual<2> level_here = lenses.size > 0.0F ? lenses.level(held.site) : Dual<2>();
            const float share = lenses.size > 0.0F ? lenses.covered(level_here).value : 1.0F;
            const float width = oil.thickness * (1.0F + oil.spread * metal::precise::tanh(level_here.value));
            return with<&shading_surface_properties::film_thickness, &shading_surface_properties::film_ior, &shading_surface_properties::film_weight, &shading_surface_properties::film_on_coat>(
                clear, width, oil.ior, share, 1.0F);
        };
        const auto liquid = oil.thickness > 0.0F && oil.ior > 1.0F ? floating() : clear;
        const Dual<2> still = water.value > 0.0F ? max(held.coat, level) + water : Dual<2>(level);
        const Dual<2> top = max(still + meniscus + swell, held.coat + film);
        const float cover = metal::max(float(coating > 0.0F), shape_coverage(-depth).value);
        const material_constituent matter = body.solved();
        const float3 own = matter.over(float3(0.0F), depth.value) * (1.0F - matter.transmitted(2.0F * depth.value).a);
        const float met = metal::saturate(1.0F - metal::dot(safe_div(own, shading_surface_color(liquid) * liquid.coat.rgb), float3(1.0F / 3.0F)));
        const Surface_state wet = soaked.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::coat, &Surface_state::pores>(
            phase_mixed(soaked.surface, liquid, cover), flooded ? uint(material_liquid_constituent_liquid) : held.constituent, top, soaked.pores * metal::mix(1.0F, met, cover));
        return foam(wet, standing);
    };
    const Surface_state filled = depth.value > 0.0F ? poured() : soaked;
    const Dual<2> thickness = max(standing + swell, film);
    const auto iced = [&]() __attribute__((always_inline)) {
        const Snowpack older = Snowpack::of(held, held.coat);
        const bool snowed = older.depth.value > 0.0F;
        const bool stands = depth.value > Snowpack::thinnest;
        const Dual<2> ice = older.joined(thickness, frozen);
        return filled.with<&Surface_state::surroundings, &Surface_state::hardness, &Surface_state::bed, &Surface_state::ice, &Surface_state::overburden, &Surface_state::lying>(
            with<&Surface_surroundings::loose>(held.surroundings, stands ? Dual<2>() : held.surroundings.loose),
            stands ? body.resistance(held.hardness) : held.hardness,
            snowed ? held.bed : held.coat,
            stands                            ? Differential(ice)
            : snowed && held.ice.value > 0.0F ? held.ice
                                              : Differential(-ice),
            snowed ? held.overburden : Differential(),
            stands ? 1.0F : held.lying);
    };
    return frozen > 0.0F && thickness.value > Snowpack::thinnest ? iced() : filled;
}

// --- [DROPS]

static inline auto planar_gravity(const Surface_location& at, const Surface_surroundings& around) -> float2 {
    const float2 gravity = raster_plane(at) * around.facing.xy;
    return present(gravity) ? gravity : float2(0.0F);
}

static inline auto drop_width(const float largest, const float volume, const float pull, const float level = 1.0F) -> float { return largest * metal::powr(volume, 1.0F / 3.0F) * level * pull; }

MEANING("Drop that hangs by its top from a point that far right and down of here, clear against the air and lying over whatever stands behind it") [[gnu::always_inline]] static inline auto hung(
    const Surface_state& held, const material_constituent liquid, const Surface_location& at, const float2 from, const float2 down, const float width) -> Surface_state {
    const float radius = 0.5F * width;
    const auto drawn = [&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float neck = 1.3F;
        const metal::float2x2 axes = rotation(down);
        const float2 local = -from * axes / radius;
        const Dual<2> along(local.x - neck, at.differential(float3(down, 0.0F)) / radius);
        const Dual<2> across(local.y, at.differential(float3(axes[1], 0.0F)) / radius);
        const Dual<2> square = squared(across) + squared(along * (along.value < 0.0F ? 1.0F / neck : 1.0F));
        const auto wetted = [&]() __attribute__((always_inline)) {
            const Dual<2> area = shape_coverage(sqrt(square) - 1.0F);
            const Dual<2> rise = sqrt(max(1.0F - square, 0.0F)) * radius;
            const float open = 1.0F - held.surface.opacity;
            const auto solid = with<&shading_surface_properties::opacity>(held.surface, 1.0F);
            const float depth = 2.0F * rise.value;
            const auto drop = phase_mixed(open < 1.0F ? liquid.over(solid, depth, 0.0F) : solid, open > 0.0F ? liquid.filling(dielectric_surface(float3(1.0F), 0.0F), depth) : solid, open);
            return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat>(phase_mixed(held.surface, drop, area.value), held.height + rise * open, held.coat + rise);
        };
        return square.value < 1.0F + metal::length(square.slope) ? wetted() : held;
    };
    return radius > FLT_MIN && metal::isfinite(radius) ? by_reference(drawn) : held;
}

[[gnu::always_inline]] static inline auto hung_water(const Surface_state& held, const Surface_state& source, const float2 from, const float2 down, const float width) -> Surface_state {
    const material_constituent water{.absorption = float3(material_constituent::clearest), .ior = source.moisture_ior};
    return hung(held, water, source.stock, from - source.stock.point.xy, down, width);
}

[[gnu::always_inline]] inline auto material_condensation::operator()(const Surface_state held) const -> Surface_state {
    struct Drops {
        Dual<2> rise MEANING("Water standing over the face");
        Dual<2> water MEANING("Share of the face under it");
        Dual<2> ring MEANING("Share under the lime of what dried");
        Dual<2> clear MEANING("Meters to the border of the nearest drop, below 0 inside") = INFINITY;
        float open MEANING("Share of the face that drops too small to draw leave between them") = 1.0F;
        float hidden = 0.0F;
        Dual<2> way MEANING("Meters to the border of the way a run cleared") = INFINITY;

        [[gnu::always_inline]] auto beside(const Drops next) const -> Drops {
            return {max(rise, next.rise), water + next.water, ring + next.ring, min(clear, next.clear), open * next.open, hidden + next.hidden, min(way, next.way)};
        }
    };

    struct Joined_drops {
        Dual<2> pull MEANING("Union of the pulls of drops of one size, which joins those that touch");
        Dual<2> weighed MEANING("Their radii weighed by it");
        Dual<2> clear = INFINITY;
        Boolean_level sieve;
    };

    constexpr float margin = 1.15F;
    constexpr float strewn = 0.75F;
    const Surface_location at = held.site;
    const float widest = 0.5F * largest;
    const float pixel = at.footprint();
    const Cap_shape cap = Cap_shape::meeting(contact);
    const auto left = [&](const float base) { return metal::saturate(1.0F - dried * (widest / base) * (widest / base)); };
    const auto limed = [&](const float base) __attribute__((always_inline)) { return (1.0F - left(base)) * metal::min(base / widest, 1.0F); };
    const auto resting = [&](const Dual<2> square, const Dual<2> base) __attribute__((always_inline)) {
        const Dual<2> full = cap(max(1.0F - square, 0.0F)) * base;
        const Dual<2> edge = sqrt(square) - 1.0F;
        const Dual<2> clear = edge * base;
        const float standing = left(base.value);
        return Drops{.rise = full * standing, .water = shape_coverage(edge) * float(standing > 0.0F), .ring = Dried_edge::of(-clear, rim, pixel).line * limed(base.value), .clear = clear};
    };
    const float2 gravity = planar_gravity(at, held.surroundings);
    const metal::float2x2 pixels = inverted(at.plane_jacobian());
    const float pull = metal::length(gravity);
    const float share = run_share * pull;
    const auto trailed = [&]() __attribute__((always_inline)) {
        const auto lanes = repeating(metal::float2x2(float2(2.0F * run_length, 0.0F), float2(0.0F, runs)), held.period, metal::precise::atan2(gravity.y, gravity.x));
        const auto place = lanes.inverse * in_plane(at);
        const float span = metal::length(lanes.cell[0]);
        const float2 heading = lanes.cell[0] / span;
        const float pitch = wedge(heading, lanes.cell[1]);
        const float lean = metal::dot(heading, lanes.cell[1]);
        const float longest = metal::max(metal::min(run_length, span - widest * (1.0F + tail)), 0.0F);
        const float bend = 0.5F * runs;
        return fold(Steps<3U>(), Drops{}, [&](const uint index, const Drops over) __attribute__((always_inline)) {
            const int2 cell = int2(metal::floor(place.value())) + int2(0, int(index) - 1);
            const uint4 words = hashed(int4(lanes.wrapped(cell), 0, 5), seed);
            const float4 draw = unit_draws(words);
            const auto ran = [&]() __attribute__((always_inline)) {
                const float trail = longest * draw.z;
                const Dual<2> aside = place[1] - float(cell.y) - draw.x;
                const Dual<2> down = (place[0] - float(cell.x)) * span + aside * lean;
                const Dual<2> stray =
                    meander > 0.0F ? perlin_noise(branch(seed, 2U))(placed_at<2, false>(Dual_vector<2, 2>{{{down * (1.0F / bend), float(words.x % 4096U) + 0.5F}}}, metal::float2x2(0.0F))) : Dual<2>();
                const Dual<2> across = aside * pitch - stray * (meander * bend);
                const Dual<2> beyond = down - metal::mix(trail + widest * tail, metal::max(span - widest, trail + widest * tail), draw.y);
                const Dual<2> behind = beyond * (beyond.value < 0.0F ? 1.0F / tail : 1.0F);
                const Dual<2> square = length_squared(Dual_vector<2, 2>{{{across, behind}}} * (1.0F / widest));
                return over.beside(with<&Drops::way>(resting(square, widest), max(abs(across) - widest, max(beyond, -beyond - trail))));
            };
            return draw.w < share ? ran() : over;
        });
    };
    const Drops ran = metal::min3(runs, run_length, share) > 0.0F ? trailed() : Drops{};

    const Drops wet = fold(Steps<material_condensation_grades>(coverage > 0.0F ? grades : 0U), ran, [&](const uint grade, const Drops& over) __attribute__((always_inline)) {
        const float size = metal::ldexp(largest * margin, -int(grade));
        const Dual<2> room = size < regrowth * largest * margin ? over.clear : min(over.clear, over.way);
        const auto grown = [&](const Joined_drops drawn, const Boolean_element<2> place) __attribute__((always_inline)) {
            const float2 middle = pixels * (place.local.value() * place.radius);
            const float radius = metal::min(place.radius, margin * (room.value - metal::dot(room.slope, middle)));
            const auto joined = [&]() __attribute__((always_inline)) {
                const auto lying = rotation(math_tau * place.draw.z) * place.local * (place.radius / radius);
                const Dual<2> square = squared(lying[0]) + squared(lying[1] * (1.0F + unevenness * place.draw.y));
                const Dual<2> pulled = squared(max(1.0F - square, 0.0F)) * (1.0F - drawn.pull);
                return Joined_drops{drawn.pull + pulled, drawn.weighed + pulled * (radius / margin), min(drawn.clear, (sqrt(square) - 1.0F / margin) * radius), drawn.sieve};
            };
            return radius > 0.0F ? joined() : drawn;
        };
        const Joined_drops drawn = boolean_fold<2>(Boolean_model{.share = coverage * margin * margin, .size = size, .least = 0.5F, .stray = 2.0F, .staggered = true, .scatter = strewn},
            at,
            branch(seed, 3U + grade),
            Joined_drops{},
            grown,
            [](const Joined_drops, const Joined_drops laid, const Boolean_level sieve) __attribute__((always_inline)) { return with<&Joined_drops::sieve>(laid, sieve); });
        const float seen = drawn.sieve.seen;
        const float base = drawn.sieve.radius / margin;
        const float standing = left(base);
        const float covering = coverage * over.open * (1.0F - shape_coverage(room).value);
        const float lost = covering * (1.0F - seen);
        const Drops found = drawn.pull.value > 0.0F ? resting((1.0F - sqrt(drawn.pull)) * (margin * margin), drawn.weighed / drawn.pull) : Drops{};
        return over.beside(
            {found.rise * seen,
                found.water * seen + lost * float(standing > 0.0F),
                found.ring * seen + lost * metal::min(2.0F * rim / base, 1.0F) * limed(base),
                drawn.clear,
                1.0F - coverage * (1.0F - seen),
                covering * drawn.sieve.hidden() * cap.steepness() * standing});
    });

    const auto dripping = [&](const Surface_state& wetted) __attribute__((always_inline)) {
        constexpr float level = 0.05F;
        constexpr float apart = 0.024F;
        constexpr float gathering = 8.0F * level / apart;
        const Dual<2> edge = held.edge.pulled_back(pixels);
        const float2 down = safe_normalize(gravity);
        const float2 side(down.y, -down.x);
        const float slope_length = metal::length(edge.slope);
        const float2 out = safe_normalize(edge.slope);
        const float2 lean = out * metal::float2x2(side, down);
        const float2 foot = -out * safe_div(edge.value, slope_length);
        const float2 run(-out.y, out.x);
        const float bend = metal::max(safe_div(metal::dot(run, edge.curvature * run), slope_length), 0.0F);
        const float drawn = 1.0F / (bend / metal::max(1.0F + bend * metal::dot(foot, out), FLT_EPSILON) + gathering);
        const auto bead = [&]() __attribute__((always_inline)) {
            const float place = metal::dot(at.point.xy + foot, side);
            const float crest = gathering * (apart * metal::rint(place / apart) - place);
            const float2 lowest = drawn * float2(crest - lean.x, 1.0F - lean.y - crest * safe_div(lean.x, lean.y));
            const float volume = unit_draws(int2(int(metal::rint((place + lowest.x) / apart)), 0), branch(seed, 1U)).x;
            return hung(wetted, body, at, foot + side * lowest.x + down * lowest.y, down, drop_width(hanging, volume, pull));
        };
        return lean.y > 0.0F && gathering * drawn * metal::abs(lean.x) < level && metal::length(foot) < 1.25F * hanging ? bead() : wetted;
    };

    const Dual<2> water = min(wet.water, 1.0F) * held.surface.opacity;
    const Deposit ring = Deposit{min(wet.ring, 1.0F) * crust}.worn(held.surroundings.worn);
    const Dual<2> beaded = at.unresolved_slopes(wet.hidden);
    const Surface_state damp = held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::moisture>(
        water.value > 0.0F ? phase_mixed(held.surface, body.over(held.surface, wet.rise.value, 0.0F), water.value) : held.surface,
        held.height + beaded,
        held.coat + wet.rise * held.surface.opacity + beaded,
        max(held.moisture.field(), water));
    const Surface_state rimmed = ring.depth.value > 0.0F ? ring.laid(damp, matter, 1.0F, held.constituent) : damp;
    return hanging > 0.0F && pull > 0.0F && metal::abs(held.edge.value) < FLT_MAX ? dripping(rimmed) : rimmed;
}

// --- [SPILLS]

[[gnu::always_inline]] inline auto material_stain::operator()(const Surface_state held) const -> Surface_state {
    struct Dried_matter {
        float kept MEANING("Color of the body here over what it held before") = 1.0F;
        Dual<2> left MEANING("Matter of the liquid");
        float reached MEANING("Share of the pixel the liquid came to") = 0.0F;
    };

    const float size = sizes.most;
    constexpr float smoothness = 0.65F;
    const Surface_location at = held.site;
    const float pixel = at.footprint();
    const auto dried = [&](const Dried_matter first, const Dual<2> inside, const float radius) {
        return fold(Steps<8U>(1U + rewettings), first, [&](const uint index, const Dried_matter before) -> Dried_matter {
            const Dried_edge edge = Dried_edge::of(inside + radius * (metal::powr(metal::max(shrinking, FLT_EPSILON), float(index)) - 1.0F), rim, pixel, inset);
            const float came = edge.reached.value;
            const float undissolved = 1.0F - washing * came;
            return {
                before.kept * undissolved + washing * radius / (2.0F * rim) * edge.line.value, before.left * undissolved + edge.reached * strength + edge.line * tide, metal::max(before.reached, came)
            };
        });
    };
    const Dual<2> stray = raggedness > 0.0F ? rough(at, size, smoothness, branch(seed, 1U)).without_unresolved_variance() * raggedness : Dual<2>();
    const Dried_matter spilled = sizes.scattered<boolean_visits>(
        held,
        at,
        spacing,
        raggedness,
        seed,
        Dried_matter{},
        [&](const Dried_matter before, const Boolean_element<2>& spill) { return dried(before, (1.0F + stray - length(spill.local)) * spill.radius, spill.radius); },
        [&](const Dried_matter& before, const Dried_matter after, const Boolean_level level) -> Dried_matter {
            const float share = 1.0F - level.bare();
            return {
                before.kept * metal::mix(1.0F, after.kept, level.seen),
                before.left + mix(Dual<2>(share * strength), after.left, level.seen),
                metal::max(before.reached, metal::mix(share, after.reached, level.seen))
            };
        });
    const Dried_matter found = front > 0.0F ? dried(spilled, front - abs(stray) * size, size) : spilled;
    const auto stained_by = [&]() __attribute__((always_inline)) {
        const float filled = wet * found.reached;
        const auto dye = [&](const Band_spectrum own) { return own * found.kept + Pigment::from(float3(color)).absorption * found.left.value; };
        const Surface_state dyed = washing > 0.0F || metal::any(float3(color) < 1.0F) ? redyed(held, dye) : held;
        const Surface_state soaked =
            dyed.with<&Surface_state::moisture, &Surface_state::moisture_ior>(max(held.moisture.field(), Dual<2>(filled)), ior > 0.0F && filled > held.moisture.value ? ior : held.moisture_ior);
        const Deposit lying = Deposit{found.left * thickness}.worn(held.surroundings.worn);
        return lying.depth.value > 0.0F ? lying.laid(soaked, matter, 1.0F, held.constituent) : soaked;
    };
    return found.reached > 0.0F ? stained_by() : held;
}

// --- [RUNS]

inline auto material_run::on(const Surface_state& held) const -> Course {
    const auto& around = held.surroundings;
    const float2 direction = bearing(fall);
    const float2 pulled = around.along_gravity(direction);
    const float steep = metal::length(pulled);
    const float2 way = safe_div(pulled, float2(steep), float2(around.rightward, 1.0F) * direction);
    return {with<&material_run::length>(*this, metal::max(length * steep, width)), way, surface_axes(held.site) * float3(way, 0.0F)};
}

inline auto material_run::below(const Dual<2> down, const Dual<2> aside, const float scale, const float opening, const float stop) const -> Dual<2> {
    const float dry = length * scale;
    const Dual<2> fallen = max(down, 0.0F);
    const Dual<2> half_width = squared(fallen) * (spreading / (stop > 0.0F ? metal::min(stop, dry) : dry)) + metal::length(float2(width * scale, opening));
    const Dual<2> seen = squared(half_width) + aside.without_unresolved_variance().slope_energy() * (1.0F / 6.0F);
    const Dual<2> spent = (squared(aside) + squared(min(down, 0.0F))) / seen + squared(squared(fallen * (1.0F / dry)));
    const Dual<2> load = exp(-spent) * half_width / sqrt(seen);
    const auto dried = [&] {
        const float pixel = metal::length(aside.slope);
        const Dried_edge edge = Dried_edge::of((1.0F - spent) * safe_div(pixel, metal::length(spent.slope), 1.0F / FLT_EPSILON), rim, pixel);
        return load * mix(Dual<2>(1.0F), edge.reached, metal::min(tide, 1.0F)) + edge.line * tide;
    };
    const Dual<2> left = tide > 0.0F ? dried() : load;
    return stop > 0.0F ? left * shape_coverage(down - stop) : left;
}

inline auto material_run::operator()(const material_line_source& line, const Surface_state& held, const Dual<2> years) const -> Dual<2> {
    struct Climb {
        float up;
        Dual<2> load;
    };

    const Course face = on(held);
    const Dual<2> strength = filled(years - (line.arrival.stated() ? line.arrival(held.site) : Dual<2>()));
    const auto climbed = [&](const uint, const Climb before) {
        const Dual<2> beside = max(line.distance(held.site.shifted(face.down * -before.up)).without_unresolved_variance(), 0.0F);
        return Climb{before.up + metal::max(beside.value, 0.5F * (width + spreading * before.up)), max(before.load, face.run.below(Dual<2>(before.up, held.site.differential(face.down)), beside))};
    };
    const auto traced = [&] { return fold(Steps<most_steps>(), Climb{}, climbed, [&](const Climb before) { return before.up < face.run.farthest(); }).load * strength; };
    return strength.value > 0.0F ? traced() : Dual<2>();
}

inline auto material_run::operator()(const material_spring_rows springs, const material_fronts& sites, const Surface_state& held, const Dual<2> years) const -> Dual<2> {
    constexpr float pooled = 1.5F;
    const Course face = on(held);
    const float2 down = face.down.xy;
    const auto poured = [&](const uint index, const Dual<2> sum) {
        const material_spring spring = springs.first[index];
        const float pieces = spring.length > 0.0F ? metal::max(metal::rint(safe_div(spring.length, spring.piece)), 1.0F) : 0.0F;
        const auto leaked = [&](const Dual_vector<2, 2>& at, const Dual<2> before) {
            const Dual<2> fallen = dot(at, down);
            const Dual<2> along = dot(at, float2(down.y, -down.x));
            const float joint = metal::clamp(metal::rint(safe_div(along.value * pieces, spring.length) + 0.5F * pieces), 0.0F, pieces);
            const float open = pieces > 0.0F ? metal::exp2(sites.sites.speed_spread * (unit_draws(index, uint(joint), branch(sites.seed, 5U)).x - 0.5F)) : 1.0F;
            const Dual<2> beside = along + (0.5F - safe_div(joint, pieces)) * spring.length;
            const auto banded = [&] { return exp(-squared(fallen * (1.0F / spring.band))) * shape_coverage(abs(along) - 0.5F * spring.length) * shape_coverage(-fallen) * pooled; };
            return before + face.run.below(fallen, beside, spring.size * open, 0.0F, spring.fall) + (spring.band > 0.0F ? banded() : Dual<2>());
        };
        return sum + over_copies(in_plane(held.site) - float2(spring.place), held.period.length, Dual<2>(), leaked) * spring.load;
    };
    return fold(Steps<field_rows_limit>(springs.count), Dual<2>(), poured) * filled(years);
}

inline auto material_run::operator()(const Front_ground& field, const Surface_state& held, const Dual<2> years, const float retention) const -> Dual<2> {
    constexpr float lasting = 0.9064F;
    constexpr float widening = 0.3064F;
    constexpr float outside = 0.1573F;
    const Course face = on(held);
    const material_run run = face.run;
    const Dual<2> exposure = (years * field.rate).without_unresolved_variance();
    const auto course = Dual_vector<2, 2>::made([&](const int axis) { return held.surroundings.runoff[uint(axis)].field() + held.surroundings.water * face.way[axis]; });
    const Dual<2> flow = ::length(course);
    const metal::float3x3 raster = surface_axes(held.site);
    const metal::float2x2 toward((raster[0] * field.axes).xy, (raster[1] * field.axes).xy);
    const auto heading = toward * Dual_vector<2, 2>::made([&](const int axis) { return safe_div(course[axis], flow, face.way[axis]); });
    const float3 forward = field.cells(field.axes[0]);
    const float3 sideways = field.cells(field.axes[1]);
    const float3 rate = forward * heading[0].value + sideways * heading[1].value;
    const int lane = highest_lane(metal::abs(rate));
    const int3 beside = lane == 0 ? int3(0, 1, 0) : int3(1, 0, 0);
    const int3 behind = lane == 2 ? int3(0, 1, 0) : int3(0, 0, 1);
    const Dual<2> row_pitch = 1.0F / abs(heading[0] * forward[lane] + heading[1] * sideways[lane]);
    const float mean_speed = field.sites.speed * field.sites.speed_moment(1.0F);
    const float started = field.started();
    const float longest = run.farthest() * metal::sqrt(safe_div(field.sites.speed * metal::exp2(field.sites.speed_spread), mean_speed, 1.0F));
    const Steps<most_steps> rows(2.0F + metal::ceil(longest / row_pitch.value));
    const float walked = (float(rows.count) - 2.0F) * row_pitch.value;
    const Dual<2> pixel = field.footprint();
    const auto drainage_age = [&](const float pace) { return exposure - safe_div(retention, pace); };
    const auto average_load = [&](const float pace) __attribute__((always_inline)) {
        const Dual<2> elapsed = max(drainage_age(pace), 0.0F);
        const auto empty = [&](const float time) __attribute__((always_inline)) { return time > 0.0F ? exp(elapsed * (-1.0F / time)) : Dual<2>(); };
        const Dual<2> waiting = empty(field.sites.delay);
        const float settling = metal::abs(field.sites.delay - filling) > 0.01F * field.sites.delay ? filling : 1.02F * filling;
        const Dual<2> delayed = (waiting - empty(settling)) * safe_div(settling, field.sites.delay - settling);
        const Dual<2> opened = saturating_growth(elapsed * (0.5F * pace), row_pitch);
        const Dual<2> breadth = (sqrt(squared(opened) + width * width) * lasting + widening * spreading * run.length) * (1.0F - outside * metal::min(tide, 1.0F)) + M_2_SQRTPI_F * tide * rim;
        return elapsed.value > 0.0F ? saturate(1.0F - waiting - delayed) * breadth * (started * metal::sqrt(M_PI_F) * run.length / (field.cell.x * field.cell.y)) : Dual<2>();
    };
    const uint generations = retention == 0.0F || field.sites.speed > 0.0F ? field.sites.sizes.count() : 0U;
    return fold(Steps<Boolean_model::most_levels>(generations), Dual<2>(), [&](const uint generation, const Dual<2> whole) {
        const float size = metal::ldexp(1.0F, -int(generation));
        const Dual<2> mean = average_load(size * mean_speed) * field.sites.sizes.fraction(generation);
        const Dual<2> visible = frequency_clamp(pixel / size);
        const float3 place = field.place(int(generation));
        const auto resolved = [&] {
            const Dual<2> outline = field.strayed(int(generation));
            return fold(rows, mean * metal::exp(-metal::pow(walked / run.length, 4.0F)), [&](const uint row, const Dual<2> summed) {
                const int3 center = field.corner(place - (float(row) - 1.0F) * row_pitch.value * rate);
                const auto joined = [&](const uint column, const Dual<2> sum) -> Dual<2> {
                    const Colony spring = field.colony(int4(center + beside * (int(column % 3U) - 1) + (field.flat ? int3(0) : behind * (int(column / 3U) - 1)), int(generation)));
                    const float scale = size * metal::sqrt(safe_div(spring.pace, size * mean_speed, 1.0F));
                    const Dual<2> drain = spring.outlet + abs(heading[0]) * (float(heading[0].value > 0.0F) - spring.outlet);
                    const Dual<2> along = field.along - spring.origin.x;
                    const Dual<2> x = along + spring.cut.x - (spring.cut.x + spring.cut.y) * drain;
                    const Dual<2> y = field.across - spring.origin.y;
                    const Dual<2> grown = max(exposure - spring.wait, 0.0F) * (spring.pace * max(1.0F + heading[0] * field.carry, 0.0F));
                    const Dual<2> radius = field.sites.raggedness > 0.0F && grown.value > 0.0F ? Front_outline(field.away(along, y, int(generation)), outline).radius(grown) : grown;
                    const Dual<2> down = x * heading[0] + y * heading[1] - saturating_growth(radius, row_pitch * size);
                    const Dual<2> aside = y * heading[0] - x * heading[1];
                    const Dual<2> seen = 1.0F - smoothstep(0.9F * walked * size, walked * size, down);
                    return sum + filled(drainage_age(spring.pace) - spring.wait) * run.below(down, aside, scale, radius.value) * seen * spring.near;
                };
                return fold(Steps<9U>(field.flat ? 3U : 9U), summed, joined);
            });
        };
        return whole + (visible.value > 0.0F ? mix(mean, resolved(), visible) : mean);
    });
}

// --- [RESIDUE]

[[gnu::always_inline]] inline auto material_leaks::over(const Surface_state& held, const Surface_state& fed, const material_fronts& opened, const Dual<2> years) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float closed = 0.05F;
        constexpr float parting = 1.2F;
        const float exposure = metal::max(years.value, age);
        const auto left = [&]() __attribute__((always_inline)) {
            const float3 facing = metal::any(float3(up) != 0.0F) ? safe_normalize(float3(up)) * float3(-1.0F, -1.0F, 1.0F) : fed.surroundings.facing;
            const Surface_state source = fed.with<&Surface_state::surroundings>(with<&Surface_surroundings::facing>(fed.surroundings, facing));
            const auto& around = source.surroundings;
            const material_run::Course face = run.on(source);
            const auto spilt = [&](const material_fronts& from, const material_spring_rows chosen, const Dual<2> elapsed) {
                const auto poured = [&] {
                    const Dual<2> scattered = from.sites.sizes.most > 0.0F ? run(from.drawn(source), source, elapsed, retention) : Dual<2>();
                    return (chosen.count > 0U ? run(chosen, from, source, elapsed) : Dual<2>()) + scattered + (from.line.distance.stated() ? run(from.line, source, elapsed) : Dual<2>());
                };
                return metal::min3(run.length, run.width, elapsed.value) > 0.0F ? poured() : Dual<2>();
            };
            const auto lower = [&]() __attribute__((always_inline)) {
                const float here = metal::saturate(metal::dot(safe_normalize(metric_relief(held.site, held.edge).slope), face.way));
                const auto of_the_sides = [&]() __attribute__((always_inline)) {
                    const float2 extent = float3(held.unit.half_extent).xy;
                    return metal::dot(metal::abs(raster_plane(held.unit.within) * face.way), extent.yx) / (2.0F * (extent.x + extent.y));
                };
                const float seen = outline_seen(held);
                return seen < 1.0F ? metal::mix(of_the_sides(), here, seen) : here;
            };
            const Dual<2> hung = hanging > 0.0F ? bordering(held, -min(held.edge, 0.0F), hanging, held.gap.value) * lower() + 1.0F : Dual<2>(1.0F);
            const auto lines = [&]() __attribute__((always_inline)) {
                const Dual<2> drawn =
                    rough(source.site, metal::mix(float3(run.drip), float3(face.run.length), metal::abs(face.down)), brownian, branch(sources.seed, 3U)).without_unresolved_variance();
                return 1.0F + (exp(drawn * parting - 0.5F * parting * parting) - 1.0F) * (run.gathering * frequency_clamp(source.site.footprint() / run.drip));
            };
            const float transported = metal::max(around.washed - source.deposit, 0.0F);
            const auto carried = [&]() __attribute__((always_inline)) {
                const Dual<2> stream = length(around.runoff[0].field(), around.runoff[1].field()) * safe_div(1.0F, passing);
                return stream * exp(1.0F - stream);
            };
            const float heaped = 1.0F + metal::max(-facing.z, 0.0F) * (safe_div(run.length, face.run.length, 1.0F) - 1.0F);
            const Dual<2> shaped = (run.gathering * run.drip > 0.0F ? lines() : Dual<2>(1.0F)) * (passing > 0.0F ? carried() : Dual<2>(1.0F)) * hung * heaped;
            const bool sourced = passing <= 0.0F || springs.count > 0U || sources.sites.sizes.most > 0.0F || sources.line.distance.stated();
            const Dual<2> prior = (sourced ? spilt(sources, springs, age) : run.filled(age)) * shaped;
            const Dual<2> fresh = spilt(opened, {}, years) * (1.0F - held.oxide) * shaped;
            const Dual<2> leaked = prior + fresh;
            const Dual<2> load = leaked + transported;
            const float elapsed = safe_div(age * prior.value + years.value * fresh.value + exposure * transported, load.value);
            const Dual<2> depth = max(load * (1.0F - exp(held.opened() * (-1.0F / closed)) * slip) * thickness - held.surroundings.worn, 0.0F);
            const Surface_state dried = Deposit{depth, elapsed, {}, depth.value}.laid(held, matter, 1.0F, held.constituent);
            const Dual<2> running = min(leaked.without_unresolved_variance(), 1.0F);
            const auto wetted = [&](const uint axis) -> Differential { return held.surroundings.runoff[axis].field() + running * (film * face.way[int(axis)]); };
            const auto wet = [&]() __attribute__((always_inline)) { return with<&Surface_surroundings::runoff>(held.surroundings, metal::array<Differential, 2>{{wetted(0U), wetted(1U)}}); };
            return film > 0.0F ? dried.with<&Surface_state::surroundings, &Surface_state::moisture>(wet(), max(held.moisture.field(), running)) : dried;
        };
        return exposure > 0.0F && metal::max(thickness, film) > 0.0F ? left() : held;
    });
}

[[gnu::always_inline]] inline auto material_leaks::operator()(const Surface_state held) const -> Surface_state { return over(held, held, {}, 0.0F); }

#endif
