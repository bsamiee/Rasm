#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_regions {
    float belly PARAMETER(parameter_unit_one, -6.0F, 6.0F, "Doublings toward the belly, the flanks and the pits of the limbs, where skin lies loose") USUAL(-2.0F, 2.0F);
    float neck PARAMETER(parameter_unit_one, -6.0F, 6.0F, "Doublings toward the neck") USUAL(-2.0F, 3.0F);
#ifdef __METAL_VERSION__
    auto operator()(const struct Skin_place& skin) const -> Dual<2>;
#endif
} material_regions;

typedef struct SUBJECT(form) material_anatomy {
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the spine, from head to tail");
    float spine PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Distance of the spine from the origin");
    float breadth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance either side of the spine over which the back keeps its skin") USUAL(0.02F, 0.5F);
    float transition PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance beyond it over which back gives way to flank, and flank to belly") USUAL(0.03F, 0.5F);
    float flank PARAMETER(parameter_unit_one, -0.95F, 8.0F, "Width a cell gains from spine to flank, over its width at the spine") USUAL(-0.7F, 2.0F);
    float girth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from the spine around the flank to where the belly starts, 0 for a flank as far as the piece reaches") USUAL(0.0F, 0.5F);
    float underside PARAMETER(parameter_unit_one, -0.95F, 8.0F, "Width a cell gains from spine to belly there, as the scales of a crocodile shrink on its flank and grow again below")
        USUAL(-0.5F, 1.0F);
    float nape PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Distance along the spine from the origin to where the neck starts to give way to the back");
    float neck PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance over which it does, 0 for a piece without a neck") USUAL(0.05F, 0.6F);
    packed_float2 limbs PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Distances along the spine from the origin to the fore and hind limbs, at the edge of the belly");
    float reach PARAMETER(parameter_unit_meter, 0.0F, 5.0F, "Distance over which a limb gathers the skin around it, 0 for none") USUAL(0.02F, 0.3F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 0.9F, "How far a limb draws the lie of the skin toward it, over the distance to it") USUAL(0.0F, 0.6F);
    float bow PARAMETER(parameter_unit_per_meter, 0.0F, 100.0F, "Curvature of a row where it crosses the spine, straightening toward the flanks") USUAL(0.0F, 6.0F);
    float stretch PARAMETER(parameter_unit_one, -0.5F, 1.0F, "Elongation along the spine");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Lie of the skin that strays by small places too at 0, by whole regions alone at 1") USUAL(0.5F, 0.9F);
    float drift PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of how far the lie of the skin strays from the spine, over one region");
    float region PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a region of the animal") USUAL(0.05F, 0.6F);
#ifdef __METAL_VERSION__
    auto lowered() const -> float { return metal::max(girth, breadth + transition); }

    auto widened(const float counted) const -> float;

    auto mapped(const Surface_location at, const uint seed) const -> struct Skin_place;
#endif
} material_anatomy;

#ifdef __METAL_VERSION__
constexpr constant uint row_span = 3U;
constexpr constant uint row_neighbors = row_span * row_span;
#endif

typedef struct SUBJECT(form) material_rows {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between rows along the spine and between neighbors of a row, at the spine") USUAL(0.0002F, 0.03F);
    float nesting PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of its length a scale reaches between those of the next row, none for upright rows and 0.5 for diamonds");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row over the one before, in neighbors, 0.5 for diagonal rows");
    float shuffle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift each row draws for itself, in neighbors, so joints across rows never line up");
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a member from its place, in its own size");
    float division PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Length over width a member keeps as its row splits into 2, then 3, each row at a place of its own, 0 for rows that never split")
        USUAL(0.8F, 2.5F);
    float squareness PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Outline from round at 0 toward square at 1, lost with the area of members that shrink on the flank");
#ifdef __METAL_VERSION__
    auto laid() const -> bool { return metal::min(pitch.x, pitch.y) > 0.0F; }

    auto around(const struct Skin_place& skin, const uint seed, const float scale = 1.0F, const float turn = 0.0F) const -> metal::array<struct Row_member, row_neighbors>;

    auto parts(const float width, const float draw = 0.5F) const -> float { return metal::max(metal::rint(safe_div(pitch.x, pitch.y * width * division) + 0.5F * draw - 0.25F), 1.0F); }
#endif
} material_rows;

typedef struct SUBJECT(relief) material_creases {
    material_fracture_network lines MEANING("Order the creases formed in, each ending on an older one. Their opening is the width of a crease at half its depth, closing by its taper toward an end "
                                            "and toward a line that stayed shut");
    float steepness PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Depth of a crease over half its width, none at 0 and a ridge below it. One shallower than 0.2 opens the skin by as much less")
        USUAL(0.1F, 1.5F);
    float fullness PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Section of a cell, a cushion with sharp creases below 1 and a plate with steep sides above it") USUAL(0.7F, 3.0F);
    float strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far bending opened the skin along these creases");
    material_regions regions MEANING("Depth of the creases on the belly and the neck");
#ifdef __METAL_VERSION__
    auto formed() const -> bool { return steepness != 0.0F && fullness > 0.0F && lines.active(); }
#endif
} material_creases;

typedef struct SUBJECT(color) material_corium {
    material_constituent body MEANING("Fiber of a hide or the dentine of a bead, before any dye");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the grain, horn or enamel that lies over it, 0 for a skin no wear bares") USUAL(0.00002F, 0.0005F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of that thickness between places, over it, which frays the border of a worn one") USUAL(0.1F, 0.4F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between places where it is thick and where it is thin") USUAL(0.002F, 0.03F);
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bared fiber that stands in a fine fuzz") USUAL(0.0F, 0.6F);
    material_strands fibers MEANING("Bundles of fiber thick enough to see one by one, none in a bead, which stays closed where it is bared");
#ifdef __METAL_VERSION__
    template <size_t Parts = 1>
    auto beneath(const Surface_state& grown, const uint seed, const metal::array<Dual<2>, Parts>& ground = {{-INFINITY}}) const -> Surface_state;
#endif
} material_corium;

typedef struct SUBJECT(pattern) material_marking_pattern {
    material_fracture_network lines MEANING("Lines the marking follows, narrowing to a point where one ends");
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Total width the marking extends beyond both sides of a line opening, 0 for no lines");
    material_rows patches MEANING("Rows patches stand in, none without a pitch. Rosettes of a cat keep near their places, and the patches of a cow lie anywhere");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of the outline of a patch, over its radius") USUAL(0.05F, 0.6F);
    float stripe PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from stripe to stripe, 0 for none") USUAL(0.01F, 0.15F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the stripes, from straight across the body");
    float share PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the skin patches or stripes take");
    float border PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the marking around another middle, along both sides of a line as well, 0 for one filled through") USUAL(0.0F, 0.02F);
    float breaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a stripe or a ring breaks up, running on at 0 and in spots at 1");
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the rim beside the marking");
    float scatter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of every border from one scale or hair to the next");
    uint32_t seed SEED("Draw of the patches and stripes");
#ifdef __METAL_VERSION__
    auto drawn() const -> bool { return band > 0.0F || (share > 0.0F && (stripe > 0.0F || patches.laid())); }

    auto shares(const Surface_location& root, const float footprint, const float own) const -> struct Marking_shares;
#endif
} material_marking_pattern;

typedef struct SUBJECT(color) material_marking {
    material_marking_pattern pattern;
    packed_float3 color COLOR("Color of the marked scales, linear Rec.709");
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of the marking");
    packed_float3 rim COLOR("Color of the ones beside them, linear Rec.709");
    float rim_strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of that rim");
    packed_float3 middle COLOR("Color inside a ring, linear Rec.709");
    float middle_strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of that color, 0 for the skin's own");
#ifdef __METAL_VERSION__
    auto over(const float3 bare, const Surface_location& root, const float footprint, const float own) const -> float3;
#endif
} material_marking;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Skin_place {
    material_anatomy body;
    Surface_location at;
    Dual<2> along;
    Dual<2> across;
    Dual<2> counted;
    Dual<2> width;
    Dual<2> belly;
    Dual<2> neck;
    Dual<2> pixel;

    auto drawn(const Dual<2> x, const Dual<2> y) const -> Skin_place;
};

struct Row_member {
    uint4 words;
    float2 offset MEANING("Way here from its middle, along the spine and in the counted coordinate");
    float2 half_extent;
    int2 site MEANING("Its place in its row and the row, where the tile comes round the same");
    float width;

    MEANING("Meters from its middle to here, along the spine and across it") auto apart(const Skin_place& skin) const -> Dual_vector<2, 2> {
        return {{{skin.along.mapped(offset.x, 1.0F), skin.counted.mapped(offset.y, 1.0F) * (0.5F * (skin.width + width))}}};
    }
};

struct Row_borders {
    float falling MEANING("Power by which a farther border stops counting");
    float least = INFINITY;
    Dual<2> mass = 0.0F;
    Dual<2> weighed = 0.0F;

    static auto of(const float rounding) -> Row_borders { return {metal::exp2(3.0F - 2.0F * rounding)}; }

    MEANING("All of them joined into one, so that no line shows where a farther member comes or goes") auto met(const Dual<2> away, const float weight = 1.0F) const -> Row_borders {
        const float next = metal::min(least, away.value);
        const float kept = mass.value > 0.0F ? metal::powr(next / least, falling) : 0.0F;
        const Dual<2> share = powr(away.without_unresolved_variance() / next, -falling);
        return {falling, next, mass * kept + share, weighed * kept + share * weight};
    }

    auto away() const -> Dual<2> { return powr(mass, -1.0F / falling) * least; }

    auto weight() const -> Dual<2> { return weighed / mass; }
};

struct Crease_relief {
    Dual<2> depth = 0.0F;
    Dual<2> edge MEANING("Meters to the nearest crease, negative inside a cell") = -FLT_MAX;
    Dual<2> openness MEANING("Share of the face inside a crease") = 0.0F;

    static auto opening(const Dual<2> steepness) -> Dual<2> {
        constexpr float opened_up = 0.2F;
        return min(abs(steepness) / opened_up, 1.0F);
    }
};

struct Marking_shares {
    float marked = 0.0F;
    float beside = 0.0F;
    float within = 0.0F;

    auto blended(const float3 bare, const float3 inner, const float3 border, const float3 fill, const float3 weights) const -> float3 {
        const float3 hollowed = metal::mix(bare, inner, within * weights.x);
        return metal::mix(metal::mix(hollowed, border, beside * weights.y), fill, marked * weights.z);
    }

    friend auto operator+(const Marking_shares a, const Marking_shares b) -> Marking_shares {
        const float covered = metal::max(a.marked, b.marked);
        const float inside = metal::max(a.within, b.within) * (1.0F - covered);
        return {covered, metal::max(a.beside, b.beside) * (1.0F - covered - inside), inside};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

static inline auto skin_location(const Dual<2> x, const Dual<2> y, const Surface_location& at) -> Surface_location {
    return Surface_location::of({{{x, y, at.along(float3(0.0F, 0.0F, 1.0F))}}}, at.outward, at.sides);
}

[[gnu::always_inline]] inline auto Skin_place::drawn(const Dual<2> x, const Dual<2> y) const -> Skin_place {
    return with<&Skin_place::at, &Skin_place::along, &Skin_place::across, &Skin_place::counted>(*this, skin_location(x, y, at), x, y, counted + (y - across) / width);
}

// --- [BODY]

inline auto material_regions::operator()(const Skin_place& skin) const -> Dual<2> { return belly != 0.0F || neck != 0.0F ? exp(M_LN2_F * (belly * skin.belly + neck * skin.neck)) : Dual<2>(1.0F); }

inline auto material_anatomy::widened(const float counted) const -> float {
    const float past = metal::abs(counted) - breadth;
    const float2 before(0.0F, flank);
    const float2 after(flank, girth > 0.0F ? underside : flank);
    const float2 beyond(past, past - transition / (1.0F + 0.5F * flank) - (lowered() - breadth - transition) / (1.0F + flank));
    return 1.0F + metal::dot(after - before, metal::saturate(safe_div((1.0F + 0.5F * (before + after)) * beyond, float2(transition), float2(beyond > 0.0F))));
}

[[gnu::always_inline]] inline auto material_anatomy::mapped(const Surface_location at, const uint seed) const -> Skin_place {
    return by_reference([&]() __attribute__((always_inline)) -> Skin_place {
        constexpr uint octaves = 3U;

        struct Lie {
            Dual<2> along;
            Dual<2> across;
            Dual<2> gathered;
        };

        struct Span {
            Dual<2> width;
            Dual<2> counted;
            Dual<2> share = 0.0F;
        };

        const auto strayed = [&](const uint lane) __attribute__((always_inline)) {
            return drift * region > 0.0F ? rough<octaves>(at, patch_wavelength * region, softness, branch(seed, lane)).without_unresolved_variance() * drift : Dual<2>();
        };
        const float2 rearward = bearing(heading);
        const float2 drawn_out(1.0F / (1.0F + stretch), metal::sqrt(1.0F + stretch));
        const metal::float2x2 frame = metal::float2x2(float2(drawn_out.x, 0.0F), float2(0.0F, drawn_out.y)) * metal::transpose(rotation(rearward));
        const bool level = flank == 0.0F && girth * underside == 0.0F && bow == 0.0F && reach * gathering == 0.0F;
        const metal::float2x2 sides = level ? frame * at.tile() : metal::float2x2(0.0F);
        const Dual<2> x = strayed(0U);
        const Dual<2> y = strayed(1U);
        const auto lane = [&](const float2 axis) { return plane_axis(at, axis) + x * axis.x + y * axis.y; };
        const Dual<2> behind = lane(rearward);
        const Dual<2> beside = lane(float2(-rearward.y, rearward.x)) - spine;
        const float side = metal::copysign(1.0F, beside.value);
        const float2 joints(limbs);
        const Dual<2> below = side * beside - (breadth + transition);
        const Lie lie = fold(Steps<2U>(reach > 0.0F ? 2U : 0U), Lie{behind, beside, 0.0F}, [&](const uint limb, const Lie held) __attribute__((always_inline)) {
            const Dual<2> past = behind - joints[int(limb)];
            const Dual<2> near = exp((squared(past) + squared(below)) * (-0.5F / (reach * reach)));
            return Lie{held.along + past * near * gathering, held.across + below * near * (side * gathering), max(held.gathered, near)};
        });
        const Dual<2> aside = lie.across * drawn_out.y;
        const Dual<2> turned = aside * bow;
        const Dual<2> secant = sqrt(1.0F + squared(turned));
        const Dual<2> lengthwise = lie.along * drawn_out.x + aside * (turned / (1.0F + secant));
        const Dual<2> away = side * aside;
        const auto crossed = [&](const Span held, const float start, const float own, const float next) __attribute__((always_inline)) {
            const Dual<2> beyond = max(0.0F, away - start);
            const Dual<2> band = min(beyond, transition);
            const Dual<2> share = safe_div(band, transition, float(beyond.value > 0.0F));
            const Dual<2> width = beyond.value > 0.0F ? sqrt(own * own + (next * next - own * own) * share) : held.width;
            return Span{width, held.counted + 2.0F * band / (own + width) + (beyond - band) / next - beyond / own, share};
        };
        const Span flanked = crossed(Span{1.0F, away}, breadth, 1.0F, 1.0F + flank);
        const Span whole = girth > 0.0F ? crossed(flanked, lowered(), 1.0F + flank, 1.0F + underside) : flanked;
        const Surface_location laid = skin_location(lengthwise, aside, with<&Surface_location::sides>(at, metal::array<metal::packed_float3, 2>{{float3(sides[0], 0.0F), float3(sides[1], 0.0F)}}));
        return {
            *this,
            laid,
            lengthwise,
            aside,
            side * whole.counted,
            whole.width,
            breadth + transition > 0.0F ? max(smoothstep(0.0F, 1.0F, flanked.share), lie.gathered) : lie.gathered,
            neck > 0.0F ? 1.0F - smoothstep(nape, nape + neck, lengthwise) : Dual<2>(),
            laid.pixel()
        };
    });
}

// --- [ROWS]

[[gnu::always_inline]] inline auto material_rows::around(const Skin_place& skin, const uint seed, const float scale, const float turn) const -> metal::array<Row_member, row_neighbors> {
    return by_reference([&]() __attribute__((always_inline)) -> metal::array<Row_member, row_neighbors> {
        const float2 spaced = scale * float2(pitch);
        const auto axes = rotation(turn);
        const Strand_guide lie{skin.along, skin.counted, false, 1.0F, metal::transpose(axes) * skin.at.tile()};
        const auto whole = tile_axes(lie.tile);
        const Repeating_lattice repeat = lie.fitted(metal::float2x2(float2(0.0F, spaced.y), spaced * float2(1.0F, stagger)));
        const float2 point = whole * (repeat.stated * (inverted(whole) * (float2(skin.along.value, skin.counted.value) * axes)));
        const float2 block = metal::floor(point / spaced);
        const float2 local = metal::fma(-block, spaced, point);
        const float2 place = local / spaced;
        const auto width_at = [&](const float column) { return skin.body.widened((block.y + column) * spaced.y); };
        constexpr uint center_row = row_span / 2U;
        const auto drawn = collected<row_span>([&](const uint index) {
            const float line = block.x + float(index) - float(center_row);
            const float2 own = unit_draws(int2(wrapped_index(int(line), repeat.rows()), 0), seed).xy;
            return float2(stagger * line + shuffle * own.x, own.y);
        });
        const float home = metal::fract(drawn[center_row].x);
        const auto divisions = collected<row_span>([&](const uint index) {
            const float aside = float(index) - float(center_row);
            return parts(width_at(metal::floor(place.y - home) + aside + 0.5F + home), drawn[center_row].y);
        });
        return collected<row_neighbors>([&](const uint index) {
            const float aside = float(index % row_span) - float(center_row);
            const float near = divisions[index % row_span];
            const float step = metal::floor(place.x * near) + float(index / row_span) - float(center_row);
            const float past = float(step >= near) - float(step < 0.0F);
            const float line = block.x + past;
            const float2 row = drawn[uint(past + float(center_row))];
            const float before = metal::floor(row.x);
            const float shift = row.x - before;
            const float column = metal::floor(place.y - shift) + aside;
            const float middle = column + 0.5F + shift;
            const float count = past == 0.0F ? near : parts(width_at(middle), row.y);
            const float part = past < 0.0F ? count - 1.0F : past > 0.0F ? 0.0F : step;
            const int2 site = repeat.wrapped(int2(int(block.y + column - before), int(line)));
            const uint4 words = hashed(int4(site, int(part), 0), seed);
            const float2 stray = irregularity * (unit_draws(words).xy - 0.5F);
            const float alternate = (metal::fract(stagger * (line * (count - 1.0F) + part)) - 0.5F * stagger) * float(count > 1.0F);
            const float2 center(past + (part + 0.5F + stray.x) / count, middle + alternate + stray.y);
            const float width = width_at(center.y);
            return Row_member{words, axes * metal::fma(-center, spaced, local), 0.5F * float2(spaced.x / count, width * spaced.y), site, width};
        });
    });
}

// --- [ROW_CELLS]

MEANING("Which of them has the least level here") static inline auto least_of(const metal::array<Dual<2>, row_neighbors>& levels) -> uint {
    return unrolled<1, int(row_neighbors)>(0U, [&](const int index, const uint held) { return levels[uint(index)].value < levels[held].value ? uint(index) : held; });
}

MEANING("Meters to where a level passes 0, by its change over a meter") static inline auto meters_to(const Dual<2> level, const metal::float2x3 steps) -> Dual<2> {
    constexpr float farthest = 1.0e3F;
    return safe_div(level, composed<2>(Dual<2>::rooted(level.slope, metal::transpose(steps) * steps), gradient(level)), Dual<2>(metal::copysign(farthest, level.value)));
}

// --- [CREASES]

MEANING("Mean of a crease over its half width, then the square of its slope over a depth of 1, both summed across it") static inline auto crease_moments(const float power) -> float2 {
    constexpr float sharpest = 0.6F;
    const float fullness = metal::max(power, sharpest);
    const float inverse = 1.0F / fullness;
    const float scale = metal::powr(M_LN2_F, inverse);
    return {2.0F * metal::exp(log_gamma(1.0F + inverse)) / scale, 2.0F * fullness * metal::exp2(inverse - 2.0F) * metal::exp(log_gamma(2.0F - inverse)) * scale};
}

template <typename T>
static inline auto crease_profile(const T distance, const T reach, const float fullness) -> T {
    constexpr float faded = 3.1F;
    using metal::exp;
    using metal::log;
    const auto fallen = [&] { return exp(-M_LN2_F * exp(min(fullness * (log(distance) - log(reach)), T(faded)))); };
    return metal::min(primal(reach), fullness) > 0.0F ? (primal(distance) > 0.0F ? fallen() : T(1.0F)) : T(0.0F);
}

static inline auto crease_open(const Dual<2>& distance, const Dual<2>& reach, const float fullness, const Dual<2>& pixel) -> Dual<2> {
    const Dual<2> breadth = length(reach, 0.5F * pixel);
    return breadth.value > 0.0F ? (reach / breadth) * crease_profile(distance, breadth, fullness) : Dual<2>();
}

[[gnu::always_inline]] static inline auto sample_creases(const material_creases& set, const Skin_place& skin) -> Crease_relief {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Crease_relief {
        constexpr float halvings = 12.0F;
        constexpr float sharpest = 0.5F;
        constexpr float vanishing = 1.0e-9F;
        const material_fracture_network& lines = set.lines;
        const material_fractures cracks{.network = lines};
        const Dual<2> pixel = max(skin.at.pixel(), FLT_MIN);
        const float tail = 0.5F * metal::powr(halvings, 1.0F / metal::max(set.fullness, sharpest)) * lines.aperture * metal::exp(lines.aperture_spread);
        const Fracture_frame frame = Fracture_frame::of(cracks, skin.at, tail, 0.5F * lines.finest);
        const auto creased = [&](const Fracture_frame::Approach near, const float radius, const Crease_relief& held) __attribute__((always_inline)) {
            const Fractured line = opened(cracks, frame, near, radius, Fractured{.stock = skin.at});
            const auto pressed = [&]() __attribute__((always_inline)) {
                const Dual<2> away = max(line.edge + line.opening, 0.0F);
                const Dual<2> depth = line.presence * line.opening * crease_profile(length(away, 0.5F * pixel), line.opening, set.fullness);
                const Dual<2> bared = line.presence * crease_open(away, line.opening, set.fullness, pixel);
                const float deepest = metal::max(held.depth.value, depth.value);
                const Dual<2> joined = sqrt(sqrt(squared(squared(held.depth / deepest)) + squared(squared(depth / deepest)))) * deepest;
                return Crease_relief{joined, smooth_maximum(held.edge, -away, radius), max(held.openness, bared)};
            };
            return metal::isfinite(line.edge.value) && line.presence.value * line.opening.value > vanishing ? pressed() : held;
        };
        const Crease_relief found = frame.fractures(lines, Crease_relief{}, creased).state;
        const auto unseen = [&](const float width, const float apart) { return width > 0.0F ? metal::min(width / apart, 1.0F) * (1.0F - frequency_clamp(pixel.value / width)) : 0.0F; };
        const float youngest = lines.divides() ? lines.aperture * metal::powr(lines.youngest(), lines.scaling) : 0.0F;
        const float crowd = fold(Steps<material_fracture_sheets>(lines.sheets), unseen(youngest, 0.5F * lines.finest), [&](const uint generation, const float held) {
            return held + unseen(lines.aperture * metal::powr(lines.scale(generation), lines.scaling), lines.spacing * lines.scale(generation));
        });
        const Dual<2> deepened = set.regions(skin);
        const Dual<2> steep = deepened * set.steepness;
        const float lost = 0.5F * crowd * frame.gathered.value * lines.share * steep.value * steep.value * crease_moments(set.fullness).y / (1.0F + lines.taper);
        return {found.depth * steep + skin.at.unresolved_slopes(lost), found.edge, found.openness * Crease_relief::opening(steep)};
    });
}

// --- [CORIUM]

template <size_t Parts>
MEANING("Shows it wherever wear went through the layer over it, or a grinder that took those meters off equal parts of the face") [[gnu::always_inline]] inline auto material_corium::beneath(
    const Surface_state& grown, const uint seed, const metal::array<Dual<2>, Parts>& ground) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto bared = [&]() __attribute__((always_inline)) {
            const Dual<2> layer = (1.0F + rough(grown.stock, reach, brownian, seed) * spread) * depth;
            const auto through = [&](const Dual<2> left) { return grown.surroundings.pierced(left, metal::sqrt(12.0F * left.variance)); };
            const Dual<2> crowned = unrolled<0, int(Parts)>(Dual<2>(), [&](const int part, const Dual<2> held) { return held + through(layer - ground[uint(part)]) * (1.0F / float(Parts)); });
            const Dual<2> gone = max(through(layer), crowned);
            const Strand_sample bundles = fibers.sampled<4U * material_strand_visits>(straight_guide(grown.stock, 0.0F, grown.period));
            const float fibrous = float(fibers.active());
            const auto matter =
                with<&shading_surface_properties::diffuse_roughness, &shading_surface_properties::fuzz>(body.surface(grown.surface), body.roughness, float4(metal::sqrt(float3(body.color)), fuzz));
            return grown.replaced(matter, gone, grown.constituent, fibrous)
                .raised(bundles.height * gone)
                .with<&Surface_state::wear, &Surface_state::local_visibility>(
                    grown.wear * (1.0F - gone.value), grown.local_visibility * metal::mix(1.0F, 0.5F + 0.5F * bundles.coverage(), gone.value * fibrous));
        };
        return depth > 0.0F && (grown.surroundings.worn.value > 0.0F || ground[0].value > -INFINITY) ? bared() : grown;
    });
}

// --- [MARKINGS]

inline auto material_marking_pattern::shares(const Surface_location& root, const float footprint, const float own) const -> Marking_shares {
    const float2 pitch(patches.pitch);
    const float narrow = metal::min(pitch.x, pitch.y);
    const Surface_location wide = root.widened(safe_div(footprint, root.footprint(), 1.0F));
    const auto classed = [&](const float depth, const float softness, const float width) -> Marking_shares {
        const float inside = depth - scatter * normal_quantile(own);
        const auto beyond = [&](const float level) { return softness > 0.0F ? normal_survival((level - inside) / softness) : float(inside > level); };
        const float whole = beyond(0.0F);
        const float within = border > 0.0F ? beyond(width) : 0.0F;
        return {whole - within, rim_width > 0.0F ? beyond(-rim_width) - whole : 0.0F, within};
    };
    const auto lined = [&] {
        constexpr float farthest = 4.0F;
        const Fractured found = fractures(material_fractures{.network = lines}, wide, 1.0F, band + rim_width + farthest * scatter);
        return classed(0.5F * band * metal::sqrt(found.presence.value) - found.edge.value, 0.0F, border);
    };
    const auto patched = [&]() -> Marking_shares {
        const float2 radius = pitch * metal::sqrt(-log1p(-share) * M_1_PI_F);
        const float smallest = metal::min(radius.x, radius.y);
        const float seen = frequency_clamp(footprint / narrow);
        const float hollow = border > 0.0F ? metal::max(1.0F - border / smallest, 0.0F) : 0.0F;
        const auto near = [&]() -> Marking_shares {
            const auto spots = patches.around(Skin_place{.at = wide, .along = root.point.x, .counted = root.point.y, .width = 1.0F}, branch(seed, 2U));
            const auto strayed = [&](const float amount, const uint lane) {
                return amount > 0.0F ? 1.0F + amount * rough<4U>(wide, patch_wavelength * narrow, brownian, branch(seed, lane)).value : 1.0F;
            };
            const float outline = strayed(0.5F * raggedness, 1U);
            const float depth = unrolled<0, int(row_neighbors)>(-FLT_MAX, [&](const int index, const float deepest) {
                const Row_member spot = spots[uint(index)];
                const float size = 0.75F + 0.5F * unit_draws(spot.words).z;
                return metal::max(deepest, (size * outline - metal::length(spot.offset / radius)) * smallest);
            });
            return classed(depth, 0.0F, border * metal::max(strayed(breaking, 4U), 0.0F));
        };
        const Marking_shares held = seen > 0.0F ? near() : Marking_shares{};
        const float inner = share * hollow * hollow;
        return {metal::mix(share - inner, held.marked, seen), held.beside * seen, metal::mix(inner, held.within, seen)};
    };
    const auto striped = [&]() -> Marking_shares {
        constexpr float repeats = 2.0F;
        const Wavelets<Steady_heading, 3U> waves{.frequency = repeats, .spread = breaking, .impulses = 3U, .heading = {turn}};
        const Dual<2> level = gabor_noise(waves, branch(seed, 3U)).repeating(root.tile(), float2(repeats * stripe))(root.point.xy, footprint);
        const float number = math_tau / stripe;
        const float run = metal::rsqrt(metal::length_squared(level.slope) + number * number * (level.value * level.value + level.variance) + FLT_MIN);
        return classed((level.value + normal_quantile(share)) * run, metal::sqrt(level.variance) * run, border);
    };
    return (band > 0.0F ? lined() : Marking_shares{}) + (share * narrow > 0.0F ? patched() : Marking_shares{}) + (share * stripe > 0.0F ? striped() : Marking_shares{});
}

inline auto material_marking::over(const float3 bare, const Surface_location& root, const float footprint, const float own) const -> float3 {
    return pattern.drawn() ? pattern.shares(root, footprint, own).blended(bare, float3(middle), float3(rim), float3(color), float3(middle_strength, rim_strength, strength)) : bare;
}

#endif
