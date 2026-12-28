#pragma once

#include "graphics/materials/aggregates/matrix.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/impressions.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/structure/section.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/weathering/growth.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_bark_part : uint32_t { material_bark_part_scale, material_bark_part_break, material_bark_part_climber, material_bark_part_wood } material_bark_part;

// --- [STEM]

typedef struct material_girth {
    float radius PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Radius of the wood at the foot of the stem") USUAL(0.02F, 1.0F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Radius lost over height, 0 for bark alike at every height") USUAL(0.003F, 0.03F);
    float foot PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance of the foot from the origin of the material down the stem");
    float ring PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Growth of the radius in a year, 0 for a stem that thickens no further") USUAL(0.0005F, 0.006F);
    float splitting PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius up to which a stem keeps its smooth bark, which stretches around it. Past it that bark splits and thick bark builds beneath")
        USUAL(0.01F, 0.3F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that radius by which the place of the change strays around the stem") USUAL(0.0F, 0.3F);
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Age of the outermost thick bark still on the stem, once the stem is old enough") USUAL(1.0F, 80.0F);
    float laid PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Thick bark laid under it in a year") USUAL(0.0001F, 0.003F);
    float stretch PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Width thick bark gains around the stem before it splits, over its own") USUAL(0.0F, 0.3F);
    float closing PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Width a wound heals from each side for each unit the radius grows") USUAL(0.5F, 1.6F);
#ifdef __METAL_VERSION__
    auto at(const Dual<2> height) const -> Dual<2> { return max(radius - height * taper, metal::min(radius, 0.002F)); }

    auto widened(const float thick, const float since) const -> float { return 1.0F / metal::max(1.0F - ring * since / thick, 0.05F); }

    auto built(const Dual<2> thick, const Dual<2> stray) const -> Dual<2>;

    auto split(const material_fracture_network& furrows, const Dual<2> thick, const Dual<2> since) const -> struct Split_bark;

    auto healed(const Dual<2> inside, const float breadth, const float since, const float cut, const float lip) const -> struct Healing;
#endif
} material_girth;

// --- [FACES]

typedef struct material_bark_scales {
    material_rhythm rhythm MEANING("Layers of cork laid down one under another, a thickness of 0 for bark in one layer");
    material_variation shade MEANING("Change of the depth of color from layer to layer");
    material_fold shedding MEANING("Depth to which scales have fallen, its wavelength running around the stem and its hinge along it");
    float steepness PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Slope of the broken edge of a scale, 0 for scales worn into one slope") USUAL(0.5F, 4.0F);
    float curl PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the free edge of a scale lifts") USUAL(0.0F, 0.004F);
    float curl_reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from its edge over which it lifts") USUAL(0.001F, 0.01F);
    float interval PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which one scale leaves the whole of a place") USUAL(0.5F, 10.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Deviation of the logarithm of that interval between scales") USUAL(0.3F, 1.5F);
#ifdef __METAL_VERSION__
    auto shed(const Strata_point point, const uint plate, const float turning, const uint field) const -> struct Shed_bark;
#endif
} material_bark_scales;

typedef struct material_bark_plates {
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

    auto fallen(const Surface_location place, const float turning, const uint field) const -> struct Shed_bark;
#endif
} material_bark_plates;

typedef struct material_bark_face {
    material_matrix skin MEANING("Weathered face");
    material_tone fresh MEANING("Face the bark above has just left");
    material_tone turned MEANING("What that face turns to before it weathers to the skin");
    float turning PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which light and rain turn a fresh face, and turn it again to a weathered one, 0 where it stays") USUAL(0.1F, 5.0F);
    material_bark_scales scales MEANING("Layers a worn or split face cuts across");
    material_bark_plates plates MEANING("Plates and sheets that fall whole, each baring a face of its own age");
} material_bark_face;

typedef struct material_bark_rings {
    material_rhythm rhythm MEANING("Scars of fallen leaves or bands of cork that circle the stem one above another, a thickness of 0 for none");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a ring along the stem") USUAL(0.003F, 0.03F);
    float rise PARAMETER(parameter_unit_meter, -0.02F, 0.02F, "Height it stands, a groove below 0") USUAL(-0.003F, 0.003F);
    float torn PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it that shows broken cork");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lenticels between the rings that gather in them instead");
#ifdef __METAL_VERSION__
    auto around(const Strata_point stem, const uint field) const -> Dual<2>;
#endif
} material_bark_rings;

// --- [WOUNDS]

typedef struct material_branch_scars {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the places where branches fell, 0 for none") USUAL(0.1F, 1.0F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those places that hold a scar");
    float size PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness of a branch where it broke, growth widening its scar around the stem") USUAL(0.01F, 0.08F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Halvings and doublings their sizes reach either side of that") USUAL(0.0F, 1.0F);
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time since the first of them fell, wood showing where one has not healed over yet") USUAL(5.0F, 60.0F);
    float lip PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Height of the roll that heals over it, over the width it has grown") USUAL(0.0F, 0.6F);
    float flow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far ridges and layers draw aside to pass it");
    float brow PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Length of the two folds of bark that hang from it, over its size, 0 for none") USUAL(0.0F, 4.0F);
    float droop PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between those folds and the stem below") USUAL(0.5F, 1.3F);
#ifdef __METAL_VERSION__
    auto healed(const Dual_vector<3, 2>& at, const Lattice_repeat grid, const material_girth girth, const float thick, const uint field) const -> struct Healed_bark;
#endif
} material_branch_scars;

typedef struct material_bark_wound {
    material_silhouette drawing MEANING("What a knife drew, upright as it was cut. A wound that states none is an oval");
    packed_float2 place PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of the wound to the right and down the stem from the origin of the material");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height and width it was cut to, a drawing keeping its own width") USUAL(0.02F, 1.0F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of it from upright");
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time since the bark was opened, growth widening the wound around the stem and healing it from its sides") USUAL(0.0F, 60.0F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Depth it was cut below the face of the bark") USUAL(0.002F, 0.05F);
    float bared PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its floor where wood lay bare, the rest being cork");
    float lip PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Height of the roll that heals over it, over the width it has grown") USUAL(0.0F, 0.6F);
    float crust PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that roll which shows rough cork");
#ifdef __METAL_VERSION__
    auto healed(const Dual_vector<3, 2>& at, const material_girth girth, const float thick) const -> struct Healing;
#endif
} material_bark_wound;

ROWS(material_bark_wound);

typedef struct material_bark_stripping {
    material_bark_face mother MEANING("Layer the cork was stripped from, which dries, darkens and lays new cork beneath it");
    float height PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Height above the foot up to which the bark was stripped, 0 for a stem left alone") USUAL(0.0F, 3.0F);
    float years PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time since it was stripped") USUAL(0.0F, 12.0F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the cut strays from level around the stem") USUAL(0.0F, 0.03F);
#ifdef __METAL_VERSION__
    auto cut(const Dual<2> height, const Surface_location stem, const Dual<2> step, const uint field) const -> struct Stripped_bark;
#endif
} material_bark_stripping;

// --- [COVER]

typedef struct material_climbers {
    material_strands stems MEANING("Stems that climb along the trunk, a density of 0 for none");
    packed_float3 color COLOR("Color of their own bark, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that bark") USUAL(0.5F, 0.95F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between stems") USUAL(0.0F, 0.5F);
#ifdef __METAL_VERSION__
    auto over(const Surface_state held, const Surface_location stem) const -> Surface_state;
#endif
} material_climbers;

typedef struct material_bark_damp {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its open pores water keeps filled on the shaded side at the foot, 0 for a dry stem");
    float north PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Place of the shaded side around the stem, to the right from the origin of the material");
    float height PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Height above the foot over which that share falls to 1/e") USUAL(0.5F, 10.0F);
#ifdef __METAL_VERSION__
    auto held(const Dual<2> right, const Dual<2> above, const float thick) const -> Dual<2>;
#endif
} material_bark_damp;

typedef struct ROLE(substance, 1.0F) material_bark {
    material_girth girth MEANING("Growth of the stem, which decides at every height whether its bark is smooth or thick and how wide and deep it has split");
    material_bark_face smooth MEANING("Bark of a young stem, which stretches around it until it splits");
    material_bark_face rough MEANING("Thick bark of an old stem");
    material_matrix cork MEANING("Broken cork in a furrow, on the edge of a scale and over a healed wound");
    material_matrix wood MEANING("Dead wood in an open wound, its grain along the stem");
    material_spots lenticels MEANING("Breathing pores of smooth bark as they are on a shoot 25 mm thick, which lengthen around the stem as it grows");
    material_fracture_network furrows MEANING(
        "Cracks the growing stem opens along it, spaced around it and then along it, no divisions and no sheets for bark that never splits. Their aperture is what drying alone would open");
    material_section furrow MEANING(
        "Section of a furrow from its floor at -1, half its mean opening away from its lip at 0, to the ridge at 1, a reach away, its heights running from -1 to 0 over its depth");
    material_fracture_motion motion MEANING("Movement of the plates between the furrows and lift of their lips");
    material_strands strings MEANING("Strings that part from fibrous bark along the stem, a density of 0 for none");
    material_bark_rings rings;
    material_branch_scars scars;
    material_bark_wound_rows wounds MEANING("Blazes, torn strips and carvings, each healing since its own year");
    material_bark_stripping stripping MEANING("Harvest of cork");
    material_bark_damp damp;
    material_growth growth MEANING("Moss, lichen or algae on the finished bark, an age of 0 for none");
    material_climbers climbers;
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction down the stem on the surface, 1.57 for a standing tree");
    float lasting PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time half the smooth bark stays on once it split, the lips of the furrows losing it first") USUAL(0.0F, 20.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from the lip over which a ridge rounds") USUAL(0.003F, 0.03F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between plates") USUAL(0.0F, 0.4F);
    uint32_t seed SEED("Draw of the stem");
    STAGE
} material_bark;

#ifdef __METAL_VERSION__

#include "graphics/materials/composition.h"
#include "graphics/materials/structure/detachment.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"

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

    auto joined(const Healing other) const -> Healing { return {max(cover, other.cover), max(cork, other.cork), max(open, other.open), rise + other.rise}; }
};

struct Healed_bark {
    Dual_vector<3, 2> point MEANING("Place on the stem, drawn back to where it stood before a branch pushed it aside");
    Healing healing;
};

struct Stripped_bark {
    bool bare = false;
    Dual<2> edge MEANING("Share of the texel on the cut through the old cork") = 0.0F;
    Dual<2> sunk = 0.0F;
};

struct Shed_bark {
    Dual<2> depth;
    Dual<2> broken = 0.0F;
    float2 recent MEANING("Share of the face as fresh as it was bared, then the share turned once") = 0.0F;
    float shade = 1.0F;
    float seen = 1.0F;
    float years MEANING("Years since the face was bared") = INFINITY;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GROWTH]

inline auto material_girth::built(const Dual<2> thick, const Dual<2> stray) const -> Dual<2> {
    const Dual<2> past = thick - (stray * unevenness + 1.0F) * splitting;
    return ring > 0.0F ? min(max(past * (1.0F / ring), 0.0F), years) : Dual<2>(past.value > 0.0F ? years : 0.0F);
}

inline auto material_girth::split(const material_fracture_network& furrows, const Dual<2> thick, const Dual<2> since) const -> Split_bark {
    constexpr float driest = 0.5F;
    const float tension = (1.0F + stretch) * (1.0F - metal::min(safe_div(furrows.aperture, furrows.across), driest));
    const auto gap = [&](const Dual<2> age) { return saturate(1.0F - max(1.0F - age * ring / thick, 0.0F) * tension); };
    const Dual<2> open = gap(since);
    const Dual<2> widest = gap(years);
    const Dual<2> whole = thick * metal::max(safe_div(1.0F - 1.0F / tension, ring), 0.0F);
    return {sqrt(open * widest) * furrows.across, min(max(since - whole, 0.0F) * laid, thick), metal::sqrt(safe_div(open.value, widest.value))};
}

[[gnu::always_inline]] inline auto material_girth::healed(const Dual<2> inside, const float breadth, const float since, const float cut, const float lip) const -> Healing {
    constexpr float squarest = 0.02F;
    const float grown = ring * since;
    const float closed = closing * grown;
    const float reach = metal::max(metal::min(closed, breadth), FLT_EPSILON);
    const Dual<2> across = inside * (1.0F / reach);
    const float sunk = (cut + grown) * metal::exp(-metal::max(closed - breadth, 0.0F) / breadth);
    const Dual<2> fall = 1.0F - sqrt(max(1.0F - squared(saturate(across)), squarest));
    const Dual<2> cover = coverage(-inside);
    return {cover, cover, closed < breadth ? coverage(closed - inside) : Dual<2>(), exp(-squared(across - 0.5F)) * (lip * reach) - fall * sunk};
}

static inline auto lengthened(const material_spots shoot, const float thick) -> material_spots {
    constexpr float measured = 0.0125F;
    constexpr float2 rates(0.6F, 0.45F);
    const float2 wider = metal::powr(float2(thick / measured), rates);
    return with<&material_spots::size, &material_spots::running>(shoot, shoot.size * wider.y, metal::max((1.0F + shoot.running) * wider.x / wider.y - 1.0F, 0.0F));
}

// --- [HEALING]

[[gnu::always_inline]] inline auto material_branch_scars::healed(const Dual_vector<3, 2>& at, const Lattice_repeat grid, const material_girth girth, const float thick, const uint field) const
    -> Healed_bark {
    const bool scarred = metal::min3(spacing, share, size) > 0.0F;
    const float2 first = scarred ? metal::floor(float2(at[0].value, at[1].value) / grid.pitch) - 1.0F : float2(0.0F);
    const float2 slant = bearing(droop);
    const float apart = metal::min(grid.pitch.x, grid.pitch.y);
    return fold(Steps<9U>(scarred ? 9U : 0U), Healed_bark{at, {}}, [&](const uint index, const Healed_bark held) {
        constexpr float jitter = 0.6F;
        constexpr float narrow = 0.35F;
        const float2 cell = first + float2(index % 3U, index / 3U);
        const uint4 words = hashed(int4(int2(grid.wrapped(cell)), 0, 0), field);
        const float4 draw = unit_draws(words);
        const float2 center = (cell + 0.5F + jitter * (draw.xy - 0.5F)) * grid.pitch;
        const auto drawn_aside = [&]() -> Healed_bark {
            const float radius = 0.5F * size * metal::exp2(spread * triangular_quantile(draw.z));
            const float since = metal::min(years * unit_draws(pcg(words)).x, safe_div(thick, girth.ring, years));
            const Dual<2> below = at[0] - center.x;
            const Dual<2> beside = at[1] - center.y;
            const Dual<2> across = beside * (1.0F / girth.widened(thick, since));
            const Dual<2> away = length(below, across);
            const Dual<2> window = smootherstep(saturate(2.0F - away * (2.0F / apart)));
            const Dual<2> parted = window * (flow * radius * radius) / (squared(away) + radius * radius);
            const Dual<2> crease = abs(across) * slant.x - below * slant.y;
            const auto hanging = [&] { return band_coverage(crease, saturate(1.0F - below * (0.5F / (brow * radius))) * (narrow * radius)); };
            const Dual<2> folds = brow > 0.0F && below.value > 0.0F ? hanging() : Dual<2>();
            const Healing scar = girth.healed(radius - away, radius, since, 0.0F, lip);
            return {{{{held.point[0], held.point[1] - beside * parted, held.point[2]}}}, held.healing.joined({scar.cover, max(scar.cork, folds * window), scar.open, scar.rise * window})};
        };
        return draw.w < share ? drawn_aside() : held;
    });
}

[[gnu::always_inline]] inline auto material_bark_wound::healed(const Dual_vector<3, 2>& at, const material_girth girth, const float thick) const -> Healing {
    constexpr float nearby = 1.5F;
    const float since = metal::min(years, safe_div(thick, girth.ring, years));
    const Dual_vector<2, 2> from{{{(at[1] + place[0]) * (-1.0F / girth.widened(thick, since)), place[1] - at[0]}}};
    const auto local = rotation(-turn) * from;
    const auto carved = [&] {
        const Outline_sample line = drawing(local, size[0]);
        return girth.healed(-line.edge, metal::max(line.radius.value, FLT_EPSILON), since, depth, lip);
    };
    const auto oval = [&] {
        const float breadth = 0.5F * metal::min(size[0], size[1]);
        return girth.healed((1.0F - length(local[0] * (2.0F / size[1]), local[1] * (2.0F / size[0]))) * breadth, breadth, since, depth, lip);
    };
    const auto opened = [&]() -> Healing {
        const Healing found = drawing.stated() ? carved() : oval();
        return {found.cover, max(found.cork * crust, found.open * (1.0F - bared)), found.open * bared, found.rise};
    };
    return metal::min(size[0], size[1]) > 0.0F && metal::length(local.value()) < nearby * metal::max(size[0], size[1]) ? opened() : Healing{};
}

[[gnu::always_inline]] inline auto material_bark_stripping::cut(const Dual<2> above, const Surface_location stem, const Dual<2> step, const uint field) const -> Stripped_bark {
    constexpr float span = 0.25F;
    constexpr float slant = 0.3F;
    const auto stripped = [&]() -> Stripped_bark {
        const Dual<2> beyond = above - height - (wander > 0.0F ? undulation(stem, float3(span), field) * wander : Dual<2>());
        const float width = slant * step.value;
        const Dual<2> taken = coverage(beyond, width);
        return {beyond.value < 0.0F, band_coverage(beyond, 0.5F * width), taken * step};
    };
    return height > 0.0F ? stripped() : Stripped_bark{};
}

// --- [SHEDDING]

[[gnu::always_inline]] inline auto material_bark_scales::shed(const Strata_point point, const uint plate, const float turning, const uint field) const -> Shed_bark {
    const auto projected = [&](const Dual<3> axis) { return along(axis, point.pixel[0], point.pixel[1]); };
    const Dual<2> loss = projected(point.depth);
    const auto parted = [&]() -> Shed_bark {
        const Layer scale = layer(rhythm, Layer_grading::of(shade), point, field ^ rhythm.seed);
        const Dual<2> place = projected(scale.place);
        const Dual<2> thickness = projected(scale.span);
        const auto span = [](const Dual<2> axis) { return length(gradient(axis.without_unresolved_variance())); };
        const Dual<2> stride = M_SQRT1_2_F * length(span(projected(point.along)), span(projected(point.strike)));
        const Dual<2> grade = stride.value > 0.0F ? span(loss) / stride : Dual<2>();
        const Dual<2> ramp = steepness > 0.0F ? max(FLT_EPSILON, min(grade / steepness, 1.0F)) : Dual<2>(1.0F);
        const Dual<2> width = max(span(place), FLT_EPSILON);
        const Dual<2> left = place.without_unresolved_variance() - 0.5F * width;
        const Dual<2> start = left - metal::floor(left.value);
        const Dual<2> end = start + width;
        const float count = metal::floor(end.value);
        const Dual<2> tail = min(1.0F - start, ramp);
        const Dual<2> head = max(end - count - 1.0F + ramp, 0.0F);
        const Dual<2> run = count > 0.0F ? tail + (count - 1.0F) * ramp + head : min(head, width);
        const Dual<2> area =
            count > 0.0F ? tail * (1.0F - 0.5F * tail / ramp) + 0.5F * (count - 1.0F) * (count + ramp) + count * (end - count) + 0.5F * squared(head) / ramp : run * (head - 0.5F * run) / ramp;
        const Dual<2> broken = saturate(run / width);
        const float unresolved = broken.value * (1.0F - broken.value) * metal::length_squared(loss.slope) / (ramp.value * ramp.value);
        const bool lifted = curl * grade.value * curl_reach > 0.0F;
        const Dual<2> held = place - metal::floor(place.value);
        const auto curled = [&] { return held * min((1.0F - held) / ramp, 1.0F) * exp((held - 1.0F) * thickness / (grade * curl_reach)) * frequency_clamp(width); };
        const auto shadowed = [&] {
            const float beyond = held.value * thickness.value / grade.value;
            return 0.5F * (1.0F - beyond * metal::rsqrt(beyond * beyond + curl * curl)) * scale.resolved.value;
        };
        const auto draw = unit_draws(uint2(scale.key, plate));
        const float aging = safe_div(interval * lognormal(unevenness, normal_quantile(draw.x)), turning);
        const float kept = metal::exp(-aging);
        const float mean = exprel(-aging, kept);
        const float gone = aging * (draw.y + held.value);
        return {
            .depth = loss + thickness * (area / width - start - 0.5F * width) + Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, unresolved) - (lifted ? curled() * curl : Dual<2>()),
            .broken = broken,
            .recent = metal::mix(mean * float2(mean, 2.0F * (mean - kept)), metal::exp(-gone) * float2(1.0F, gone), scale.resolved.value),
            .shade = scale.grade[0].value,
            .seen = lifted ? 1.0F - shadowed() : 1.0F
        };
    };
    return rhythm.thickness > 0.0F ? parted() : Shed_bark{loss};
}

[[gnu::always_inline]] inline auto material_bark_plates::fallen(const Surface_location place, const float turning, const uint field) const -> Shed_bark {
    constexpr float falls = 3.5F;
    constexpr float outline = 0.6F;
    constexpr float widest = 2.0F;

    struct Fall {
        float years MEANING("Years since the face in view was bared");
        float beneath MEANING("Years since the one under it was");
        Dual<2> cover = 0.0F;
        Dual<2> inside = 0.0F;
        Dual<2> border MEANING("Meters to the nearest place a plate left without uncovering this one") = INFINITY;
        float bordered = INFINITY;
        float seen = 1.0F;

        auto met(const float left, const Dual<2> area, const Dual<2> edge) const -> Fall {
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
    const Dual<2> ragged = raggedness > 0.0F ? max(ruggedness(at, float3(size[1]), outline, branch(field, 1U)) * raggedness, -stray) : Dual<2>();
    const auto parted = [&](const Fall before, const Boolean_element<2> plate) {
        const Dual<2> edge = (length(plate.local) + ragged - 1.0F) * plate.radius;
        return before.met(dated(plate.draw.y), coverage(edge), edge * safe_div(pixel, metal::length(edge.slope)));
    };
    const Fall none{since + window, since + window};
    const Fall top = boolean_fold<2, boolean_layer_visits>(
        Boolean_model{.share = falls, .size = size[1], .least = least, .stray = stray}, at, branch(field, 2U), none, parted, [](const Fall, const Fall drawn, const Boolean_level level) {
            return with<&Fall::seen>(drawn, level.seen);
        });

    const auto toned = [&](const float years) {
        const float gone = safe_div(years, turning);
        return metal::exp(-gone) * float2(1.0F, gone);
    };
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
        .broken = standing ? coverage(top.border - thickness) * top.seen : Dual<2>(),
        .recent = metal::mix(mean, metal::mix(toned(top.beneath), toned(top.years), top.cover.value), top.seen),
        .seen = 1.0F - 0.5F * top.cover.value * top.seen * (1.0F - beyond * metal::rsqrt(beyond * beyond + wall * wall + FLT_MIN)),
        .years = metal::mix(since + interval, metal::mix(top.beneath, top.years, top.cover.value), top.seen)
    };
}

[[gnu::always_inline]] inline auto material_bark_rings::around(const Strata_point stem, const uint field) const -> Dual<2> {
    const auto circled = [&] {
        const Layer internode = layer(rhythm, Layer_grading{}, stem, field ^ rhythm.seed);
        const auto projected = [&](const Dual<3> axis) { return along(axis, stem.pixel[0], stem.pixel[1]); };
        const Dual<2> crown = placed(0.0F, 1.0F).averaged(Profile<Crowned_shape>{{2.0F}}, projected(internode.contact) * (2.0F / width));
        return mix(metal::min(2.0F / 3.0F * width / rhythm.thickness, 1.0F), crown, projected(internode.resolved));
    };
    return metal::min(rhythm.thickness, width) > 0.0F ? circled() : Dual<2>();
}

// --- [COVER]

[[gnu::always_inline]] inline auto material_climbers::over(const Surface_state held, const Surface_location stem) const -> Surface_state {
    const auto climbed = [&] {
        const Strand_sample vine = stems.sampled(straight_guide(stem, 0.0F));
        const Dual<2> share = saturate(vine.area());
        const float shade = metal::exp(variety * triangular_quantile(unit_draws(uint2(vine.element)).x));
        const auto rind = dielectric_surface(reflectance_scaled(float3(color), float3(shade)), roughness);
        return held.replaced(rind, share, uint(material_bark_part_climber)).with<&Surface_state::element>(held.dominated_by(rind, share.value) ? vine.element : held.element).raised(vine.height);
    };
    return stems.active() ? climbed() : held;
}

inline auto material_bark_damp::held(const Dual<2> right, const Dual<2> above, const float thick) const -> Dual<2> {
    const auto soaked = [&] { return squared(0.5F + 0.5F * cos(right * (1.0F / thick) - north)) * exp(-max(above, 0.0F) / height) * share; };
    return share > 0.0F ? soaked() : Dual<2>();
}

// --- [SURFACE_SAMPLING]

[[gnu::always_inline]] inline auto material_bark::operator()(const Surface_state held) const -> Surface_state {
    enum Stream : uint { folds = 1U, scales, scarred, ringed, uneven_change, harvested, lost };

    struct Faced {
        Surface_state state;
        Dual<2> broken;
        float seen;
        float years;
    };

    const float2 down = bearing(heading);
    const Surface_location stem = metal::float3x3(float3(down.x, -down.y, 0.0F), float3(down.y, down.x, 0.0F), float3(0.0F, 0.0F, 1.0F)) * held.stock;

    // --- [STEM]

    const auto place = stem.coordinates();
    const Dual<2> above = girth.foot - place[0];
    const Dual<2> thick = girth.at(above);
    const auto strayed = [&] { return undulation(stem, 2.0F * float3(furrows.along, furrows.across, furrows.across), branch(seed, uneven_change)); };
    const Dual<2> built = girth.built(thick, girth.unevenness * furrows.across > 0.0F ? strayed() : Dual<2>());
    const Stripped_bark harvest = stripping.cut(above, stem, max(built - stripping.years, 0.0F) * girth.laid, branch(seed, harvested));
    const Dual<2> since = harvest.bare ? min(built, stripping.years) : built;
    const float2 tile = metal::abs(down.y) > metal::abs(down.x) ? held.period.length.yx : held.period.length;
    const Lattice_repeat grid = Lattice_repeat::fitted(Pattern_period(tile, held.period.stretch), float2(scars.spacing));
    const Healed_bark scar = scars.healed(place, grid, girth, thick.value, branch(seed, scarred));
    const Healing healing = fold(Steps<material_rows_limit>(wounds.count), scar.healing, [&](const uint index, const Healing found) {
        const material_bark_wound wound = wounds.first[index];
        return found.joined(wound.healed(place, girth, thick.value));
    });

    // --- [FURROWS]

    const Surface_location grown = Surface_location::of(scar.point);
    const Split_bark parting = since.value > 0.0F && furrows.active() ? girth.split(furrows, thick, since) : Split_bark{};
    const material_fractures cracks{
        .network = with<&material_fracture_network::aperture, &material_fracture_network::share, &material_fracture_network::down, &material_fracture_network::closing>(
            furrows, parting.opening.value, furrows.share * parting.share, parting.depth.value, 1.0F),
        .motion = motion,
        .filling = {.open = 1.0F}
    };
    const auto cracked = [&] { return fractures(cracks, grown, parting.opening * (1.0F / parting.opening.value), reach > 0.0F ? -metal::log(least_share) * reach : 0.0F); };
    const Fractured crack = parting.opening.value > 0.0F ? cracked() : Fractured{.edge = INFINITY, .stock = grown};
    const uint plate = furrows.divides() && parting.share > 0.0F ? crack.piece : held.element;
    const Surface_location seated = with<&Surface_location::curvature>(crack.stock, crack.stock.curvature + crack.bend);
    const bool split = crack.edge.value < INFINITY;
    const Dual<2> sound = 1.0F - healing.cover;
    const Dual<2> open = split ? crack.within(crack.opening) * sound : Dual<2>();
    const auto furrowed = [&] {
        const float across = crack.edge.value < 0.0F ? 0.5F * parting.opening.value : reach;
        return furrow(crack.edge * safe_div(1.0F, across, 1.0F / FLT_EPSILON), 1.0F).height * sound * -parting.depth;
    };
    const Dual<2> sunk = split ? furrowed() : Dual<2>();
    const float light = split ? slotted(cracks, crack, seated.footprint(), 1.0F).light : 1.0F;

    // --- [LAYERS]

    const auto point = seated.coordinates();
    const metal::float2x3 pixel(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F));
    const auto spread = [&](const Dual<2> at) { return at.pulled_back(metal::transpose(pixel)); };
    const Strata_point upright{spread(point[1]), spread(point[2]), spread(point[0]), 0.0F, pixel};
    const Dual<2> ring = rings.around({upright.along, upright.strike, upright.depth, 0.0F, pixel}, branch(seed, ringed));
    const Strand_sample string = strings.active() ? strings.sampled(straight_guide(seated, 0.0F)) : empty_strands();
    const Dual<2> swell = crack.lift(motion, 1.0F - open) + crack.settled + healing.rise + ring * rings.rise + string.height * (1.0F - open) - harvest.sunk;
    const auto bared = [&] {
        constexpr float sharpness = 3.0F;
        constexpr float beside = 2.0F;
        const material_detachment loss{.share = 0.5F, .size = packed_float2(0.5F * float2(furrows.along, furrows.across)), .raggedness = 0.6F, .seed = branch(seed, lost)};
        return loss.torn(grown, (since * (1.0F / lasting) - 1.0F) * sharpness + (split ? crack.influence(0.25F * furrows.across) * beside : Dual<2>())).share;
    };
    const Dual<2> old = harvest.bare || since.value <= 0.0F ? Dual<2>() : lasting > 0.0F ? bared() * sound : sound;

    // --- [FACES]

    const Surface_state bed = held.with<&Surface_state::stock>(seated);
    const float pulled = string.coverage() * unit_draws(uint2(string.element)).x;
    const float depth = metal::exp(variety * parting.share * triangular_quantile(unit_draws(int4(as_type<int>(plate), 0, 0, 0), seed).x));
    const auto toned = [&](const metal_surface_properties surface, const float shade, const float3 further, const float roughness) {
        const float3 absorbed = shade * metal::max(kubelka_munk_ratio(surface.base.rgb) + further, 0.0F);
        return with<&metal_surface_properties::base, &metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
            surface, float4(kubelka_munk_reflectance(absorbed, float3(1.0F)), 1.0F), roughness, roughness);
    };
    const bool youthful = old.value < 1.0F - least_share;
    const auto faced = [&](const uint index, const Faced before) __attribute__((always_inline)) -> Faced {
        const uint kind = harvest.bare ? 2U : youthful ? index : 1U;
        const material_bark_face face = kind == 0U ? smooth : kind == 1U ? rough : stripping.mother;
        const uint field = branch(branch(seed, scales), kind);
        const Strata_point worn = unfolded(face.scales.shedding, upright, branch(field, folds));
        const Shed_bark scale = face.scales.shed(with<&Strata_point::depth>(worn, worn.depth - upright.depth + spread(sunk)), plate, face.turning, field);
        const Shed_bark dropped = face.plates.active() ? face.plates.fallen(seated, face.turning, branch(field, lost)) : Shed_bark{0.0F};
        const auto aged = [&] {
            const float gone = safe_div(stripping.years, face.turning);
            return metal::exp(-gone) * float2(1.0F, gone);
        };
        const float2 newest = harvest.bare ? aged() : face.plates.active() ? dropped.recent : scale.recent;
        const float2 recent = metal::mix(newest, float2(1.0F, 0.0F), pulled) * (1.0F - open.value);
        const auto skin = face.skin.formed(bed).surface();
        const Surface_state pored = kind == 0U ? lengthened(lenticels, thick.value).settled(skin, 1.0F - rings.gathering * (1.0F - ring)) : skin;
        const auto from_skin = [&](const material_tone tone) { return kubelka_munk_ratio(float3(tone.color)) - kubelka_munk_ratio(float3(face.skin.body.color)); };
        const float turned = mixed_roughness(pored.surface.roughness, face.turned.roughness, safe_div(recent.y, 1.0F - recent.x));
        const auto weathered = toned(pored.surface, depth * scale.shade, recent.x * from_skin(face.fresh) + recent.y * from_skin(face.turned), mixed_roughness(turned, face.fresh.roughness, recent.x));
        const Faced found{
            pored.with<&Surface_state::surface, &Surface_state::constituent>(weathered, uint(material_bark_part_scale)).raised(-scale.depth - dropped.depth),
            1.0F - (1.0F - scale.broken) * (1.0F - dropped.broken),
            scale.seen * dropped.seen,
            harvest.bare ? stripping.years : dropped.years
        };
        const auto joined = [&]() __attribute__((always_inline)) -> Faced {
            return {blended(before.state, found.state, old), mix(before.broken, found.broken, old), metal::mix(before.seen, found.seen, old.value), old.value > 0.5F ? found.years : before.years};
        };
        return index == 0U ? found : joined();
    };
    const Faced dressed = fold(Steps<2U>(youthful && old.value > least_share ? 2U : 1U), Faced{bed, 0.0F, 1.0F, INFINITY}, faced);

    // --- [BREAKS]

    const Dual<2> bare = 1.0F - (1.0F - open) * (1.0F - dressed.broken) * (1.0F - healing.cork) * (1.0F - ring * rings.torn) * (1.0F - harvest.edge);
    const auto torn = [&]() __attribute__((always_inline)) {
        const Surface_state inside = held.with<&Surface_state::stock>(stem) >> cork;
        const auto broken = toned(inside.surface, depth, float3(0.0F), inside.surface.roughness);
        return blended(dressed.state, inside.with<&Surface_state::surface, &Surface_state::constituent>(broken, uint(material_bark_part_break)), bare);
    };
    const Surface_state exposed = bare.value > 0.0F ? torn() : dressed.state;
    const auto wooden = [&]() __attribute__((always_inline)) {
        constexpr float fibrous = 1.0F / 14.0F;
        const Surface_state inside = held.with<&Surface_state::stock>(stem * float3(fibrous, 1.0F, 1.0F)) >> wood;
        return blended(exposed, inside.with<&Surface_state::constituent>(uint(material_bark_part_wood)), healing.open);
    };
    const Surface_state opened = healing.open.value > 0.0F ? wooden() : exposed;

    // --- [SURFACE]

    const Surface_state bark =
        opened
            .with<&Surface_state::stock, &Surface_state::edge, &Surface_state::element, &Surface_state::local_visibility, &Surface_state::moisture, &Surface_state::age>(held.stock,
                max(held.edge, -crack.edge),
                plate,
                held.local_visibility * dressed.seen * light,
                max(held.moisture.field(), damp.held(-place[1], above, thick.value)),
                metal::min(held.age, dressed.years))
            .raised(swell);
    const float pitch = metal::max3(rough.skin.pitch, cork.pitch, rough.scales.rhythm.thickness);
    const float detail = frequency_clamp(safe_div(growth.fronts.preference.reach, pitch));
    return climbers.over(growth.over(bark, mix(held.height + swell - sunk, bark.height, detail)), stem);
}

#endif
