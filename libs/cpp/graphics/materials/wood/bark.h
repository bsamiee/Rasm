#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/tooling/impressions.h"
#include "graphics/materials/weathering/deposits.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/cellular.h"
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
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_bark_part : uint32_t { material_bark_part_scale, material_bark_part_break, material_bark_part_wood } material_bark_part;

// --- [STEM]

typedef struct SUBJECT(form) material_girth {
    float radius PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Radius of the wood at the foot of the stem") USUAL(0.02F, 1.0F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Radius lost over height, 0 for bark alike at every height") USUAL(0.003F, 0.03F);
    float foot PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance of the foot from the origin of the material down the stem");
    float ring PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Growth of the radius in a year, 0 for a stem that thickens no further") USUAL(0.0005F, 0.006F);
    float splitting PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius up to which bark stretches around the stem whole. Past it furrows open and thick bark builds beneath") USUAL(0.01F, 0.3F);
    float dilatation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the later growth that bark takes up by widening between its furrows, as white birch does, the rest opening them")
        USUAL(0.0F, 0.9F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a radius at which bark changes by which that change strays around the stem") USUAL(0.0F, 0.3F);
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Age of the outermost thick bark still on the stem, once the stem is old enough") USUAL(1.0F, 80.0F);
    float laid PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thick bark laid under it in a year") USUAL(0.0001F, 0.003F);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Width thick bark gains around the stem before it splits, over its own") USUAL(0.0F, 0.3F);
    float closing PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Width a wound heals from each side for each unit the radius grows") USUAL(0.3F, 1.1F);
    float sealing PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width it heals from each side in a year besides, however little the stem grows") USUAL(0.0005F, 0.012F);
    float inner PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Living bark between the wood and the thick bark") USUAL(0.002F, 0.008F);
#ifdef __METAL_VERSION__
    auto at(const Dual<2> height) const -> Dual<2> { return max(radius - height * taper, metal::min(radius, 0.002F)); }

    auto widened(const float thick, const float since) const -> float { return 1.0F / metal::max(1.0F - ring * since / thick, 0.05F); }

    auto since(const Dual<2> thick, const Dual<2> stray, const float reached) const -> Dual<2>;

    auto built(const Dual<2> thick, const Dual<2> stray) const -> Dual<2> { return min(max(since(thick, stray, splitting), 0.0F), years); }

    auto split(const material_fracture_network& furrows, const Dual<2> thick, const Dual<2> since) const -> struct Split_bark;

    auto healed(const Dual<2> inside, const float breadth, const float since, const float cut, const float lip) const -> struct Healing;
#endif
} material_girth;

// --- [FACES]

typedef struct SUBJECT(relief) material_bark_scales {
    material_rhythm rhythm MEANING("Layers of cork laid down one under another, a thickness of 0 for bark in one layer");
    material_variation shade MEANING("Change of the depth of color from layer to layer");
    material_fold shedding MEANING("Depth to which scales have fallen, its wavelength running around the stem and its hinge along it");
    material_terraces steps MEANING("Broken edges the layers leave where the face cuts across them");
    float interval PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which one scale leaves the whole of a place") USUAL(0.5F, 10.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Deviation of the logarithm of that interval between scales") USUAL(0.3F, 1.5F);
#ifdef __METAL_VERSION__
    auto shed(const Strata_point& point, const uint plate, const float turning, const uint field) const -> struct Shed_bark;
#endif
} material_bark_scales;

typedef struct SUBJECT(relief) material_bark_plates {
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Height and width of the largest plate or sheet that falls, 0 for bark that drops none") USUAL(0.01F, 0.6F);
    float least PARAMETER(parameter_unit_one, 0.1F, 1.0F, "Smallest plate over the largest") USUAL(0.3F, 0.8F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of its outline over half its width") USUAL(0.05F, 0.35F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Thickness of a plate") USUAL(0.0001F, 0.004F);
    float interval PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which one plate leaves the whole of a place") USUAL(0.5F, 10.0F);
    float season PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Time from one fall to the next, 0 for plates that drop all the year round") USUAL(0.0F, 2.0F);
    float since PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Time since the last fall") USUAL(0.0F, 1.0F);
    float curl PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Height the border of an old plate lifts beside a bare place") USUAL(0.0F, 0.01F);
    float curl_reach PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Distance from that border over which it lifts") USUAL(0.001F, 0.03F);
#ifdef __METAL_VERSION__
    auto active() const -> bool { return metal::min3(size[0], size[1], interval) > 0.0F; }

    auto fallen(const Surface_location& place, const float turning, const uint field) const -> struct Shed_bark;
#endif
} material_bark_plates;

typedef struct SUBJECT(relief) material_bark_face {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius of the stem at which half of the bark before has given way to this one, unread for the first, that of a shoot") USUAL(0.0F, 0.4F);
    float changing PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time that change takes at one place, the lips of the furrows going first, 0 for a sharp line") USUAL(0.0F, 30.0F);
    material_matrix skin MEANING("Weathered face");
    material_tone fresh MEANING("Face the bark above has just left");
    material_tone turned MEANING("What that face turns to before it weathers to the skin");
    float turning PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which light and rain turn a fresh face, and turn it again to a weathered one, 0 where it stays") USUAL(0.1F, 5.0F);
    material_bark_scales scales MEANING("Layers a worn or split face cuts across");
    material_bark_plates plates MEANING("Plates and sheets that fall whole, each baring a face of its own age");
    material_spots lenticels MEANING("Breathing pores as they are on a shoot 25 mm thick, which lengthen around the stem as it grows");
} material_bark_face;

ROWS(material_bark_face);

typedef struct SUBJECT(relief) material_bark_rings {
    material_rhythm rhythm MEANING("Scars of fallen leaves or bands of cork that circle the stem one above another, a thickness of 0 for none");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a ring along the stem") USUAL(0.003F, 0.03F);
    float rise PARAMETER(parameter_unit_meter, -0.02F, 0.02F, "Height it stands, a groove below 0") USUAL(-0.003F, 0.003F);
    float torn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it that shows broken cork");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lenticels between the rings that gather in them instead");
#ifdef __METAL_VERSION__
    auto around(const Surface_location& at, const uint field) const -> Dual<2>;
#endif
} material_bark_rings;

// --- [WOUNDS]

typedef struct SUBJECT(age) material_bark_wound {
    material_silhouette drawing MEANING("What a knife drew, upright as it was cut. A wound that states none is an oval");
    packed_float2 place PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of the wound to the right and down the stem from the origin of the material, unread where wounds are scattered");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height and width it was cut to, or thickness of the branch that broke there, a drawing keeping its own width") USUAL(0.01F, 1.0F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between wounds scattered over the stem, as where branches fell, 0 for one at its place") USUAL(0.1F, 1.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the scattered places that hold one");
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings and doublings the sizes of scattered ones reach either side of that") USUAL(0.0F, 1.0F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of it from upright");
    float years PARAMETER(
        parameter_unit_year, 0.0F, 1000.0F, "Time since the bark was opened, or since the first of scattered ones, growth widening each around the stem and healing it from its sides")
        USUAL(0.0F, 60.0F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Depth it was cut below the face of the bark") USUAL(0.0F, 0.05F);
    float bared PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its floor where wood lay bare, the rest being cork");
    float lip PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Height of the roll that heals over it, over the width it has grown") USUAL(0.0F, 0.6F);
    float crust PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that roll which shows rough cork");
    float flow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far ridges and layers draw aside to pass it");
    float brow PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Length of the two folds of bark that hang from it, over its size, 0 for none") USUAL(0.0F, 4.0F);
    float droop PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between those folds and the stem below") USUAL(0.5F, 1.3F);
#ifdef __METAL_VERSION__
    auto healed(const struct Healed_bark& held, const Dual_vector<3, 2>& at, const Pattern_period tile, const material_girth girth, const float thick, const uint field) const -> struct Healed_bark;
#endif
} material_bark_wound;

ROWS(material_bark_wound);

typedef struct ROLE(substance, 1.0F) SUBJECT(form) material_bark {
    material_bark_face_rows faces MEANING("Barks the stem wears one after another as it thickens, from that of a shoot to that of an old trunk");
    material_bark_wound_rows wounds MEANING("Places where branches fell, blazes, torn strips and carvings, each healing since its own year");
    field_section furrow
        MEANING("Section of a furrow from its floor at -1, half its mean opening away from its lip at 0, to the ridge at 1, a reach away, its heights running from -1 to 0 over its depth");
    material_matrix cork MEANING("Broken cork in a furrow, on the edge of a scale and over a healed wound, and the living bark where the bark over it is gone or cut");
    material_matrix wood MEANING("Dead wood in an open wound and where all of the bark is gone, its grain along the stem");
    material_girth girth MEANING("Growth of the stem, which decides at every height which bark it wears and how wide and deep that has split");
    material_strands fibers MEANING("Fibers along the stem that such a broken face shows, a density of 0 for cork that crumbles");
    material_fracture_network furrows MEANING("Cracks the growing stem opens along it, spaced around it and then along it, no finest distance and no sheets for bark that never splits. Their aperture "
                                              "is what drying alone would open");
    material_fracture_motion motion MEANING("Movement of the plates between the furrows and lift of their lips");
    material_strands strings MEANING("Strings that part from fibrous bark along the stem, a density of 0 for none");
    material_bark_rings rings;
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction down the stem on the surface, 1.57 for a standing tree");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from the lip over which a ridge rounds") USUAL(0.003F, 0.03F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between plates") USUAL(0.0F, 0.4F);
    uint32_t clad PARAMETER(parameter_unit_one, 0U, 1U, "1 where it grows on the log before it, around whose wood and limbs it lies and with whose face it is cut, 0 for a stem unrolled");
    uint32_t seed SEED("Draw of the stem");
#ifdef __METAL_VERSION__
    auto grown(const Surface_state& held, const material_girth trunk, const float2 down) const -> Surface_state;
#endif
    STAGE
} material_bark;

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

template <>
inline constexpr constant bool separate_formation<material_bark> = false;

// --- [TYPES] ---------------------------------------------------------------------------

struct Split_bark {
    Dual<2> opening MEANING("Meters a furrow opens on average") = 0.0F;
    Dual<2> depth = 0.0F;
    float share MEANING("Share of its furrows the stem has opened at this height") = 0.0F;
};

struct Healing {
    Dual<2> cover MEANING("Share of the texel inside its outline") = 0.0F;
    Dual<2> cork = 0.0F;
    Dual<2> open MEANING("Share of the wood nothing has grown over yet") = 0.0F;
    Dual<2> rise = 0.0F;

    [[gnu::always_inline]] auto joined(const Healing other) const -> Healing { return {max(cover, other.cover), max(cork, other.cork), max(open, other.open), rise + other.rise}; }
};

struct Healed_bark {
    Dual_vector<3, 2> point MEANING("Place on the stem, drawn back to where it stood before a branch pushed it aside");
    Healing healing;
};

struct Bark_furrow {
    Surface_location stock;
    uint piece = 0U;
    float light = 1.0F;
    Dual<2> edge = INFINITY;
    Dual<2> open = 0.0F;
    Dual<2> sunk = 0.0F;
    Dual<2> rise = 0.0F;
    Dual<2> influence = 0.0F;

    [[gnu::always_inline]] static auto of(const material_bark& bark, const Surface_location& grown, const Split_bark& parting, const Dual<2>& sound, const float width) -> Bark_furrow {
        return by_reference<true>([&]() __attribute__((always_inline)) -> Bark_furrow {
            const material_fractures cracks{
                .network = with<&material_fracture_network::aperture, &material_fracture_network::share, &material_fracture_network::depth, &material_fracture_network::closing>(
                    bark.furrows, parting.opening.value, bark.furrows.share * parting.share, parting.depth.value, 1.0F),
                .motion = bark.motion,
                .filling = {.open = 1.0F}
            };
            const auto& motion = bark.motion;
            const bool fixed = motion.slip == 0.0F && motion.offset == 0.0F && motion.rotation == 0.0F;
            const auto separated = [&]() __attribute__((always_inline)) -> Fractured {
                const auto& network = bark.furrows;
                const float span = network.spacing;
                const float run = metal::max(network.length, span);
                const float stretch = span / run;
                const Surface_location along = grown * float3(stretch, 1.0F, 1.0F);
                const Dual<2> bow = undulation(along, float3(span), branch(network.seed, 1U)) * (network.bend * span);
                const Dual<2> split = network.walls.amplitude > 0.0F ? network.walls(grown * float3(metal::sqrt(stretch), 1.0F, 1.0F), branch(network.seed, 2U)) : Dual<2>();
                const Surface_location parted = grown.moved(float3(0.0F, 1.0F, 0.0F), bow + split);
                const auto place = placed(in_plane(parted), network.seed).repeating(parted.tile(), float2(run, span));
                const auto plates = Cells<Euclidean_norm, 1U>{{}, network.spread, network.rounding}(place);
                const auto wall = plates.nearest_wall();
                const float projected = metal::length(wall.gap.slope * float2(stretch, 1.0F));
                const Dual<2> border = Fractured::border(plates, wall.gap) * (span / metal::max(projected, stretch));
                const Dual<2> torn = undulation(along, float3(2.0F * span), branch(network.seed, 3U));
                const Dual<2> breadth = parting.opening * uneven(torn, network.aperture_spread) * 0.5F;
                const Dual<2> opened = smoothstep(0.0F, 1.0F, parting.share * network.share * (1.0F + torn * network.turn));
                const uint key = plates.identity();
                const auto rested = [&] {
                    const float3 center = parted.point + float3(plates.first.from * float2(run, span), 0.0F);
                    const Dual<2> tilt = bark.motion.rested(parted, center, metal::float3x3(1.0F), key, network.seed);
                    return plate_relief(tilt, frequency_clamp(grown.footprint() / span)) * smoothstep(0.0F, metal::max(breadth.value, bark.reach), border);
                };
                const Dual<2> settled = bark.motion.rise > 0.0F || bark.motion.tilt > 0.0F ? rested() : Dual<2>();
                return {.edge = border - breadth, .opening = breadth, .presence = opened, .stock = grown, .settled = settled, .piece = key, .deep = parting.depth.value};
            };
            const auto slipped = [&]() __attribute__((always_inline)) {
                return fractures(cracks, grown, parting.opening / parting.opening.value, bark.reach > 0.0F ? -metal::log(least_share) * bark.reach : 0.0F);
            };
            const Fractured crack = fixed && bark.furrows.divides() && bark.furrows.division == 0.0F ? separated() : slipped();
            const bool split = crack.edge.value < INFINITY;
            const auto furrowed = [&] {
                const float shoulder = metal::max(bark.reach, 2.0F * crack.opening.value);
                const float radius = metal::mix(crack.opening.value, shoulder, bark.furrows.rounding);
                const Dual<2> at = crack.edge + crack.opening - radius;
                const Dual<2> distance = at * safe_div(1.0F, at.value < 0.0F ? radius : shoulder, 1.0F / FLT_EPSILON);
                const Dual<2> rounded = smoothstep(-1.0F, 1.0F, distance) * 2.0F - 1.0F;
                return saturate(-bark.furrow(rounded, 1.0F)) * sound * parting.depth * crack.presence;
            };
            const Dual<2> gap = split ? crack.within(crack.opening) * sound * crack.presence : Dual<2>();
            return {
                crack.stock,
                crack.piece,
                split && crack.deep > 0.0F ? slotted(cracks, crack, crack.stock.footprint(), 1.0F).light : 1.0F,
                crack.edge,
                gap,
                split ? furrowed() : Dual<2>(),
                crack.lift(motion, 1.0F - gap) + crack.settled,
                crack.influence(metal::min(0.5F * width, bark.reach)) * sound * crack.presence
            };
        });
    }
};

struct Bark_strand {
    Dual<2> height;
    float coverage;
    float draw;

    [[gnu::noinline]] static auto at(const material_strands& strands, const Surface_location& site, const Pattern_period& period) -> Bark_strand {
        const Strand_sample found = strands.sampled(straight_guide(site, 0.0F, period));
        return {found.height, found.coverage(), unit_draws(uint2(found.element)).x};
    }
};

struct Shed_bark {
    Dual<2> depth;
    Dual<2> broken = 0.0F;
    float2 recent MEANING("Share of the face as fresh as it was bared, then the share turned once") = 0.0F;
    float shade = 1.0F;
    float seen = 1.0F;
    float years MEANING("Years since the face was bared") = INFINITY;

    static auto aging_share(const float gone) -> float2 { return metal::exp(-gone) * float2(1.0F, gone); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROWTH]

inline auto material_girth::since(const Dual<2> thick, const Dual<2> stray, const float reached) const -> Dual<2> {
    const Dual<2> past = thick - (stray * unevenness + 1.0F) * reached;
    return ring > 0.0F ? past * (1.0F / ring) : Dual<2>(past.value > 0.0F ? INFINITY : -INFINITY);
}

inline auto material_girth::split(const material_fracture_network& furrows, const Dual<2> thick, const Dual<2> since) const -> Split_bark {
    constexpr float driest = 0.5F;
    const float opened = ring * (1.0F - dilatation);
    const float tension = (1.0F + stretch) * (1.0F - metal::min(safe_div(furrows.aperture, furrows.spacing), driest));
    const auto gap = [&](const Dual<2> age) __attribute__((always_inline)) { return saturate(1.0F - max(1.0F - age * opened / thick, 0.0F) * tension); };
    const Dual<2> open = gap(since);
    const Dual<2> widest = gap(years);
    const Dual<2> whole = thick * metal::max(safe_div(1.0F - 1.0F / tension, opened), 0.0F);
    const Dual<2> bottom = furrows.depth > 0.0F ? min(thick, furrows.depth) : thick;
    return {sqrt(open * widest) * furrows.spacing, min(max(since - whole, 0.0F) * laid, bottom), metal::sqrt(safe_div(open.value, widest.value))};
}

[[gnu::always_inline]] inline auto material_girth::healed(const Dual<2> inside, const float breadth, const float since, const float cut, const float lip) const -> Healing {
    return by_reference([&]() __attribute__((always_inline)) -> Healing {
        constexpr float squarest = 0.02F;
        const float pace = closing * ring + sealing;
        const float closed = pace * since;
        const float gaping = metal::min(since, safe_div(breadth, pace, since));
        const float reach = metal::max(metal::min(closed, breadth), FLT_EPSILON);
        const Dual<2> across = inside * (1.0F / reach);
        const float sunk = (cut + ring * gaping) * metal::exp(-ring * (since - gaping) / breadth);
        const Dual<2> fall = 1.0F - sqrt(max(1.0F - squared(saturate(across)), squarest));
        const Dual<2> cover = shape_coverage(-inside);
        const Dual<2> collar = exp(-squared(2.0F * across - 1.0F));
        return {cover, cover * (1.0F - collar), closed < breadth ? shape_coverage(closed - inside) : Dual<2>(), collar * (lip * reach) - fall * sunk};
    });
}

[[gnu::always_inline]] static inline auto lengthened(const material_spots shoot, const float thick) -> material_spots {
    constexpr float measured = 0.0125F;
    constexpr float2 rates(0.6F, 0.45F);
    const float2 wider = metal::powr(float2(thick / measured), rates);
    const material_marks grown = shoot.marks;
    return with<&material_spots::marks>(shoot, with<&material_marks::size, &material_marks::stretch>(grown, grown.size * wider.x, metal::max(grown.stretch + metal::log2(wider.x / wider.y), 0.0F)));
}

// --- [HEALING]

[[gnu::always_inline]] inline auto material_bark_wound::healed(
    const Healed_bark& held, const Dual_vector<3, 2>& at, const Pattern_period tile, const material_girth girth, const float thick, const uint field) const -> Healed_bark {
    constexpr float jitter = 0.6F;
    constexpr float narrow = 0.35F;
    const float2 oval(size[0], size[1]);
    const bool scattered = spacing > 0.0F;
    const Lattice_repeat grid = Lattice_repeat::fitted(tile, float2(spacing));
    const float2 first = scattered ? metal::floor(float2(at[0].value, at[1].value) / grid.pitch) - 1.0F : float2(0.0F);
    const float apart = scattered ? metal::min(grid.pitch.x, grid.pitch.y) : 3.0F * metal::max(oval.x, oval.y);
    return fold(Steps<9U>(metal::all(oval > 0.0F) ? scattered ? 9U : 1U : 0U), held, [&](const uint index, const Healed_bark& before) __attribute__((always_inline)) {
        const float2 cell = first + float2(index % 3U, index / 3U);
        const uint4 words = hashed(int4(int2(grid.wrapped(cell)), 0, 0), field);
        const float4 draw = unit_draws(words);
        const float2 middle = scattered ? (cell + 0.5F + jitter * (draw.xy - 0.5F)) * grid.pitch : float2(place[1], -place[0]);
        const float since = metal::min(scattered ? years * unit_draws(pcg(words)).x : years, safe_div(thick, girth.ring, years));
        const Dual<2> below = at[0] - middle.x;
        const Dual<2> beside = at[1] - middle.y;
        const Dual<2> across = beside * (1.0F / girth.widened(thick, since));
        const Dual<2> away = length(below, across);
        const auto opened = [&]() __attribute__((always_inline)) -> Healed_bark {
            const float2 grown = oval * (scattered ? metal::exp2(spread * triangular_quantile(draw.z)) : 1.0F);
            const float breadth = 0.5F * metal::min(grown.x, grown.y);
            const auto local = rotation(-turn) * Dual_vector<2, 2>{{{-across, -below}}};
            const auto carved = [&]() __attribute__((always_inline)) {
                const Outline_sample line = drawing(local, grown.x);
                return girth.healed(-line.edge, metal::max(line.radius.value, FLT_EPSILON), since, depth, lip);
            };
            const auto rounded = [&]() __attribute__((always_inline)) {
                return girth.healed((1.0F - length(local[0] * (2.0F / grown.y), local[1] * (2.0F / grown.x))) * breadth, breadth, since, depth, lip);
            };
            const Healing found = drawing.stated() ? carved() : rounded();
            const Dual<2> window = smootherstep(saturate(2.0F - away * (2.0F / apart)));
            const Dual<2> parted = window * (flow * breadth * breadth) / (squared(away) + breadth * breadth);
            const float2 slant = bearing(droop);
            const auto hanging = [&] {
                const Dual<2> remaining = smootherstep(saturate(1.0F - away * (0.5F / (brow * breadth))));
                const Dual<2> side = abs(across) * slant.x - below * slant.y * remaining;
                return outline_coverage(side, remaining * (2.0F * narrow * breadth)) * remaining * window;
            };
            const Dual<2> folds = brow > 0.0F && below.value > 0.0F ? hanging() : Dual<2>();
            const Dual<2> cork = max(max(found.cork * crust, found.open * (1.0F - bared)), folds);
            return {{{{before.point[0], before.point[1] - beside * parted, before.point[2]}}}, before.healing.joined({found.cover, cork, found.open * bared, found.rise * window})};
        };
        return away.value < apart && (!scattered || draw.w < share) ? opened() : before;
    });
}

// --- [SHEDDING]

[[gnu::noinline]] inline auto material_bark_scales::shed(const Strata_point& point, const uint plate, const float turning, const uint field) const -> Shed_bark {
    const Dual<2> loss = point.depth.pulled_back(point.pixel);
    const auto parted = [&]() -> Shed_bark {
        const Layer scale = layer(rhythm, Layer_grading::of(shade), point, field ^ rhythm.seed);
        const Terrace_sample step = steps.cut(scale, point, loss);
        const auto draw = unit_draws(uint2(scale.key, plate));
        const float aging = safe_div(interval * lognormal(unevenness, normal_quantile(draw.x)), turning);
        const float kept = metal::exp(-aging);
        const float mean = exprel(-aging, kept);
        const float gone = aging * (draw.y + step.through.value);
        return {
            .depth = step.depth - step.lift,
            .broken = step.broken,
            .recent = metal::mix(mean * float2(mean, 2.0F * (mean - kept)), Shed_bark::aging_share(gone), scale.resolved.value),
            .shade = scale.grade[0].value,
            .seen = step.light
        };
    };
    return rhythm.thickness > 0.0F ? parted() : Shed_bark{loss};
}

[[gnu::noinline]] inline auto material_bark_plates::fallen(const Surface_location& place, const float turning, const uint field) const -> Shed_bark {
    constexpr float falls = 3.5F;
    constexpr float outline = 0.74F;
    constexpr float widest = 2.0F;

    struct Fall {
        float years MEANING("Years since the face in view was bared");
        float beneath MEANING("Years since the one under it was");
        Dual<2> cover = 0.0F;
        Dual<2> inside = 0.0F;
        Dual<2> border MEANING("Meters to the nearest place a plate left without uncovering this one") = INFINITY;
        float bordered = INFINITY;
        float seen = 1.0F;

        [[gnu::always_inline]] auto met(const float left, const Dual<2> area, const Dual<2> edge) const -> Fall {
            const bool covering = area.value > 0.0F;
            const bool later = covering && left < years;
            const bool alike = covering && left == years;
            const bool lower = covering && !alike && (later ? cover.value : area.value) > 0.5F;
            const bool nearer = !covering && edge.value < border.value;
            return {
                later ? left : years,
                lower ? metal::min(beneath, metal::max(left, years)) : beneath,
                select(select(cover, max(cover, area), alike), area, later),
                select(select(inside, max(inside, -edge), alike), -edge, later),
                select(border, edge, nearer),
                nearer ? left : bordered,
                seen
            };
        }
    };

    const Surface_location at = place * float3(size[1] / size[0], 1.0F, 1.0F);
    const float pixel = place.footprint();
    const float window = falls * interval;
    const auto dated = [&](const float draw) { return since + (season > 0.0F ? season * metal::floor(draw * window / season) : draw * window); };
    const float stray = metal::min(widest * raggedness, 1.0F);
    const Dual<2> ragged = raggedness > 0.0F ? max(rough(at, size[1], outline, branch(field, 1U)) * raggedness, -stray) : Dual<2>();
    const auto parted = [&](const Fall before, const Boolean_element<2> plate) __attribute__((always_inline)) {
        const Dual<2> edge = (length(plate.local) + ragged - 1.0F) * plate.radius;
        return before.met(dated(plate.draw.y), shape_coverage(edge), edge * safe_div(pixel, metal::length(edge.slope)));
    };
    const Fall none{since + window, since + window};
    const Fall top = boolean_fold<2, boolean_layer_visits>(Boolean_model{.share = falls, .size = size[1], .least = least, .stray = stray},
        at,
        branch(field, 2U),
        none,
        parted,
        [](const Fall, const Fall drawn, const Boolean_level level) __attribute__((always_inline)) { return with<&Fall::seen>(drawn, level.seen); });

    const auto toned = [&](const float years) __attribute__((always_inline)) { return Shed_bark::aging_share(safe_div(years, turning)); };
    const auto regrown = [&](const float years) { return metal::min(years / interval, 1.0F); };
    const float passed = safe_div(since, turning);
    const float quick = safe_div(turning, turning + interval, 1.0F);
    const float2 mean = metal::exp(-passed) * quick * float2(1.0F, passed + 1.0F - quick);
    const bool standing = top.bordered < top.years;
    const float high = regrown(top.years);
    const Dual<2> level = 1.0F - regrown(top.beneath) + top.cover * (regrown(top.beneath) - high);
    const Dual<2> lift = standing && curl_reach > 0.0F ? exp(max(top.border, 0.0F) * (-1.0F / curl_reach)) * (curl * high) : Dual<2>();
    const float beyond = metal::max(top.inside.value, 0.0F);
    const float wall = thickness + curl;
    return {
        .depth = (level * thickness - lift) * top.seen + metal::exp(-1.0F) * thickness * (1.0F - top.seen),
        .broken = standing ? shape_coverage(top.border - thickness) * top.seen : Dual<2>(),
        .recent = metal::mix(mean, metal::mix(toned(top.beneath), toned(top.years), top.cover.value), top.seen),
        .seen = 1.0F - 0.5F * top.cover.value * top.seen * (1.0F - beyond * metal::rsqrt(beyond * beyond + wall * wall + FLT_MIN)),
        .years = metal::mix(since + interval, metal::mix(top.beneath, top.years, top.cover.value), top.seen)
    };
}

[[gnu::noinline]] inline auto material_bark_rings::around(const Surface_location& at, const uint field) const -> Dual<2> {
    const auto circled = [&] {
        const Strata_point stem = Strata_point::framed({.strike = -0.25F * math_tau}, at);
        const Layer internode = layer(rhythm, Layer_grading{}, stem, field ^ rhythm.seed);
        const Dual<2> crown = crowned(2.0F)(internode.contact.pulled_back(stem.pixel) * (2.0F / width));
        return mix(metal::min(2.0F / 3.0F * width / rhythm.thickness, 1.0F), crown, internode.resolved.pulled_back(stem.pixel));
    };
    return metal::min(rhythm.thickness, width) > 0.0F ? circled() : Dual<2>();
}

// --- [SURFACE_SAMPLING]

[[gnu::always_inline]] inline auto material_bark::grown(const Surface_state& held, const material_girth trunk, const float2 down) const -> Surface_state {
    enum Stream : uint { folds = 1U, scales, scarred, ringed, uneven_change, lost };

    struct Change {
        uint under = 0U;
        uint over = 0U;
        Dual<2> share MEANING("Share of the texel the later of two barks has taken") = 1.0F;
    };

    struct Faced {
        Surface_state state;
        Dual<2> depth;
        Dual<2> broken;
        float seen;
        float years;
    };

    const Surface_location stem = metal::transpose(rotation(down)) * held.stock;

    const auto place = stem.coordinates();
    const Dual<2> above = trunk.foot - place[0];
    const Dual<2> thick = trunk.at(above);
    const auto strayed = [&] { return undulation(stem, 2.0F * float3(furrows.length, furrows.spacing, furrows.spacing), branch(seed, uneven_change)); };
    const Dual<2> stray = trunk.unevenness * furrows.spacing > 0.0F ? strayed() : Dual<2>();
    const Dual<2> since = trunk.built(thick, stray);
    const Healed_bark scar = fold(Steps<field_rows_limit>(wounds.count), Healed_bark{place, {}}, [&](const uint index, const Healed_bark& found) __attribute__((always_inline)) {
        const material_bark_wound wound = wounds.first[index];
        return wound.healed(found, place, held.period.on(stem), trunk, thick.value, branch(branch(seed, scarred), index));
    });
    const Healing healing = scar.healing;

    const Surface_location grown = Surface_location::of(scar.point, stem.outward, stem.sides);
    const Split_bark parting = since.value > 0.0F && furrows.active() ? trunk.split(furrows, thick, since) : Split_bark{};
    const Dual<2> sound = 1.0F - healing.cover;
    const float width = 0.5F * (furrows.spacing > 0.0F ? furrows.spacing : thick.value);
    const Bark_furrow groove = parting.opening.value > 0.0F ? Bark_furrow::of(*this, grown, parting, sound, width) : Bark_furrow{.stock = grown};
    const uint plate = furrows.divides() && parting.share > 0.0F ? groove.piece : held.element;
    const Dual<2> thickness = since * trunk.laid;
    const auto ridged = [&] {
        const float span = metal::max(furrows.length, furrows.spacing);
        const Dual<2> thickening = undulation(groove.stock, float3(2.0F * span, span, span), branch(seed, uneven_change));
        return thickness * (uneven(thickening, trunk.unevenness) - 1.0F);
    };
    const Dual<2> ridges = parting.share > 0.0F && furrows.spacing > 0.0F && trunk.unevenness > 0.0F && trunk.laid > 0.0F ? ridged() : Dual<2>();
    const Surface_location& seated = groove.stock;
    const Dual<2> worn = max(held.surroundings.worn, 0.0F);
    const Dual<2> reached = groove.sunk + worn;
    const auto below = [&](const float share) { return worn.value * trunk.inner > 0.0F ? positive_share(reached - (thickness + trunk.inner * share)) : Dual<2>(); };
    const Dual<2> living = below(0.25F);

    const auto point = seated.coordinates();
    const metal::float2x3 pixel(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F));
    const auto spread = [&](const Dual<2> at) __attribute__((always_inline)) { return at.pulled_back(metal::transpose(pixel)); };
    const float across_grain = parting.share > 0.0F ? metal::sqrt(safe_div(furrows.spacing, metal::max(furrows.length, furrows.spacing), 1.0F)) : 1.0F;
    const Strata_point upright{.along = spread(point[1]), .depth = spread(point[2]), .strike = spread(point[0] * across_grain), .pixel = pixel};
    const Dual<2> ring = rings.around(seated, branch(seed, ringed));
    const Bark_strand string = Bark_strand::at(strings, seated, held.period);
    const Dual<2> swell = ridges + groove.rise + healing.rise + ring * rings.rise + string.height * (1.0F - groove.open);
    const auto arrived = [&](const float radius, const float changing, const uint index) -> Dual<2> {
        constexpr float settled = 4.0F;
        constexpr float beside = 2.0F;
        const Dual<2> gone = trunk.since(thick, stray, radius) * safe_div(1.0F, changing, 1.0F / FLT_EPSILON) + groove.influence * beside;
        const material_patches shed{.share = 0.5F, .size = patch_distance * width, .hurst = 0.74F, .stretch = safe_div(furrows.length, furrows.spacing), .seed = branch(branch(seed, lost), index)};
        return metal::abs(gone.value) < settled ? shed(grown, gone) * sound : gone.value > 0.0F ? sound : Dual<2>();
    };
    const Change change = fold(Steps<field_rows_limit>(metal::subsat(faces.count, 1U)), Change{}, [&](const uint before, const Change prior) -> Change {
        const uint next = before + 1U;
        const Dual<2> share = arrived(faces.first[next].radius, faces.first[next].changing, next);
        return share.value >= 1.0F - least_share ? Change{next, next} : share.value > least_share ? Change{prior.over, next, share} : prior;
    });

    const auto matrix = [&](const material_matrix& body, const Surface_location& stock)
                            __attribute__((always_inline)) { return by_reference<true>([&]() __attribute__((always_inline)) { return body.formed(held.with<&Surface_state::stock>(stock)); }); };
    const float pulled = string.coverage * string.draw;
    const float depth = metal::exp(variety * parting.share * triangular_quantile(unit_draws(int4(as_type<int>(plate), 0, 0, 0), seed).x));
    const auto toned = [&](const shading_surface_properties& surface, const float shade, const Band_spectrum further, const float roughness) __attribute__((always_inline)) {
        return by_reference([&]() __attribute__((always_inline)) {
            const Band_spectrum own = Pigment::from(Band_spectrum::reflecting(surface.base.rgb, surface.metamerism)).absorption;
            const Band_spectrum seen = Pigment{own.mapped(further, [&](const float4 had, const float4 more) { return shade * metal::max(had + more, 0.0F); }), 1.0F}.opaque();
            return with<&shading_surface_properties::base, &shading_surface_properties::metamerism, &shading_surface_properties::roughness, &shading_surface_properties::diffuse_roughness>(
                surface, float4(metal::saturate(seen.color()), 1.0F), seen.metamerism(), roughness, roughness);
        });
    };
    const auto faced = [&](const uint step, const Faced& before) __attribute__((always_inline)) -> Faced {
        const uint index = step == 0U ? change.under : change.over;
        const material_bark_face face = index < faces.count ? material_bark_face(faces.first[index]) : material_bark_face{};
        const uint field = branch(branch(seed, scales), index) ^ plate;
        const Strata_point restored_point = face.scales.shedding.restored(upright, branch(field, folds));
        const Shed_bark scale = face.scales.shed(with<&Strata_point::depth>(restored_point, restored_point.depth - upright.depth + spread(reached)), plate, face.turning, field);
        const bool plated = face.plates.active();
        const Shed_bark dropped = plated ? face.plates.fallen(seated, face.turning, branch(field, lost)) : Shed_bark{0.0F};
        const float cork_depth = trunk.laid * metal::min(since.value, face.scales.interval);
        const float proportion = cork_depth > 0.0F ? metal::min(1.0F, safe_div(cork_depth, face.scales.rhythm.thickness, 1.0F)) : 1.0F;
        const Dual<2> intact = 1.0F - (plated ? groove.open : groove.influence);
        const Dual<2> chipped = (scale.depth - reached) * proportion + dropped.depth;
        const float2 newest = plated ? dropped.recent : metal::mix(float2(1.0F, 0.0F), scale.recent, intact.value);
        const Particle_bed formed = matrix(face.skin, seated);
        const float left = face.skin.skin.thickness > 0.0F ? formed.covered.value : 1.0F;
        const float2 recent = metal::mix(float2(1.0F, 0.0F), newest, left * (1.0F - pulled)) * (1.0F - groove.open.value);
        const Surface_state pored = lengthened(face.lenticels, thick.value).settled(formed.surface(), 1.0F - rings.gathering * (1.0F - ring));
        const Band_spectrum ground = Pigment::from(float3(face.skin.body.solved().color)).absorption;
        const auto from_skin = [&](const material_tone& tone) { return Pigment::from(float3(tone.color)).absorption - ground; };
        const float turned = mixed_roughness(pored.surface.roughness, face.turned.roughness, safe_div(recent.y, 1.0F - recent.x));
        const auto weathered = toned(pored.surface, depth * scale.shade, from_skin(face.fresh) * recent.x + from_skin(face.turned) * recent.y, mixed_roughness(turned, face.fresh.roughness, recent.x));
        const Faced found{
            pored.with<&Surface_state::surface, &Surface_state::constituent>(weathered, uint(material_bark_part_scale)),
            reached + intact * chipped,
            either(scale.broken, dropped.broken),
            scale.seen * dropped.seen,
            dropped.years
        };
        const auto joined = [&]() __attribute__((always_inline)) -> Faced {
            return {
                blended(before.state, found.state, change.share),
                mix(before.depth, found.depth, change.share),
                mix(before.broken, found.broken, change.share),
                metal::mix(before.seen, found.seen, change.share.value),
                change.share.value > 0.5F ? found.years : before.years
            };
        };
        return step == 0U ? found : joined();
    };
    const Faced dressed = fold(Steps<2U>(change.under == change.over ? 1U : 2U), Faced{held, 0.0F, 0.0F, 1.0F, INFINITY}, faced);

    const Dual<2> kept = 1.0F - living;
    const Dual<2> bare = either(either(groove.open, dressed.broken), either(healing.cork, either(ring * rings.torn, living)));
    const auto torn = [&]() __attribute__((always_inline)) {
        const Surface_state inside = matrix(cork, stem).surface();
        const Bark_strand fiber = Bark_strand::at(fibers, seated, held.period);
        const float shade = metal::exp(variety * fiber.coverage * triangular_quantile(fiber.draw));
        const auto broken = toned(inside.surface, depth * shade * (1.0F + groove.open.value), 0.0F, inside.surface.roughness);
        return blended(dressed.state, inside.with<&Surface_state::surface, &Surface_state::constituent>(broken, uint(material_bark_part_break)).raised(fiber.height), bare);
    };
    const Surface_state exposed = (bare.value > 0.0F ? torn() : dressed.state).raised(-mix(dressed.depth, worn, living));
    const Dual<2> wooded = max(healing.open, below(1.0F));
    const auto wooden = [&]() __attribute__((always_inline)) {
        constexpr float fibrous = 1.0F / 14.0F;
        const Surface_state inside = matrix(wood, stem * float3(fibrous, 1.0F, 1.0F)).surface();
        return blended(exposed, inside.with<&Surface_state::constituent>(uint(material_bark_part_wood)), wooded);
    };
    const Surface_state opened = wooded.value > 0.0F ? wooden() : exposed;

    return opened
        .with<&Surface_state::stock, &Surface_state::edge, &Surface_state::element, &Surface_state::local_visibility, &Surface_state::age>(held.stock,
            living.value > 0.5F ? held.edge : max(held.edge, -groove.edge),
            plate,
            held.local_visibility * metal::mix(1.0F, dressed.seen * groove.light, kept.value),
            metal::min(held.age, dressed.years))
        .raised(swell * kept);
}

[[gnu::always_inline]] inline auto material_bark::operator()(const Surface_state held) const -> Surface_state {
    const bool wrapped = clad != 0U;
    const auto place = held.stock.coordinates();
    const float around = math_tau * girth.radius;
    const Dual<2> arc = turn(place[1], place[2]) * around;
    const float width = metal::max(held.site.footprint(), footprint_width(metal::float2x2(place[0].slope, arc.slope)));
    const Dual<2> distance = length(place[1], place[2]);
    const Dual<2> thick = max(distance - held.edge, FLT_EPSILON);
    const Dual<2> whole = girth.built(thick, 0.0F) * girth.laid + girth.inner;
    const float worn = metal::clamp(whole.value - held.edge.value, 0.0F, whole.value);
    const auto unrolled = [&]() __attribute__((always_inline)) -> Surface_state {
        const Surface_location chart{float3(-place[0].value, -arc.value, 0.0F), float3(width, 0.0F, 0.0F), float3(0.0F, width, 0.0F), 1.0F, {{float3(0.0F), float3(0.0F, around, 0.0F)}}};
        return held.with<&Surface_state::site,
            &Surface_state::stock,
            &Surface_state::period,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::pore_light,
            &Surface_state::surface,
            &Surface_state::surroundings>(chart,
            chart,
            Pattern_period(float2(0.0F, around)),
            0.0F,
            0.0F,
            0.0F,
            with<&shading_surface_properties::opacity>(held.surface, 1.0F),
            with<&Surface_surroundings::worn>(held.surroundings, worn));
    };
    const auto cut = [&](const Surface_state& bark) __attribute__((always_inline)) -> Surface_state {
        const Dual<2> relief = composed<2>(bark.height, Dual_vector<2, 2>{{{place[0], arc}}} * safe_div(-1.0F, width));
        const Dual<2> air = held.edge - relief - (whole + worn);
        const float facing = safe_div(metal::dot(held.stock.normal(), float3(0.0F, place[1].value, place[2].value)), distance.value);
        const float round = metal::smoothstep(0.3F, 0.7F, facing);
        const Dual<2> share = shape_coverage(-held.edge);
        const float left = metal::mix(1.0F, metal::mix(shape_coverage(air).value, 1.0F, round), share.value);
        const auto shown = [](const Surface_state& found, const float opacity)
                               __attribute__((always_inline)) { return found.with<&Surface_state::surface>(with<&shading_surface_properties::opacity>(found.surface, opacity)); };
        const Surface_state laid =
            bark.with<&Surface_state::site,
                    &Surface_state::stock,
                    &Surface_state::period,
                    &Surface_state::surroundings,
                    &Surface_state::height,
                    &Surface_state::coat,
                    &Surface_state::local_visibility>(held.site, held.stock, held.period, held.surroundings, held.height, held.coat, metal::mix(held.local_visibility, bark.local_visibility, round))
                .raised(max(air, 0.0F) * (-round / metal::max(facing, 0.3F)));
        const Surface_state clothed = blended(shown(held, share.value > 0.0F ? 1.0F : held.surface.opacity), laid, share);
        return shown(clothed, clothed.surface.opacity * left).with<&Surface_state::edge>(share.value > 0.5F ? air : held.edge);
    };
    const auto grew = [&]() __attribute__((always_inline)) {
        const Surface_state bark =
            grown(wrapped ? unrolled() : held, wrapped ? with<&material_girth::radius, &material_girth::taper>(girth, thick.value, 0.0F) : girth, wrapped ? float2(1.0F, 0.0F) : bearing(heading));
        return wrapped ? cut(bark) : bark;
    };
    return wrapped && held.edge.value < -2.0F * held.site.footprint() ? held : grew();
}

#endif
