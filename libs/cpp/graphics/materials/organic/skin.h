#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"

constexpr constant uint row_neighbors = 9U;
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
    float transition PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance beyond it over which back gives way to belly") USUAL(0.03F, 0.5F);
    float flank PARAMETER(parameter_unit_one, -0.95F, 8.0F, "Width a cell gains from spine to belly, over its width at the spine") USUAL(-0.7F, 2.0F);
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
    auto widened(const float counted) const -> float;

    auto mapped(const Surface_location at, const uint seed) const -> struct Skin_place;
#endif
} material_anatomy;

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

    template <typename Size>
    auto nearest(const struct Skin_place& skin, const struct Row_outline outline, const uint seed, const Size size) const -> struct Row_element;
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

#ifdef __METAL_VERSION__

struct Skin_place {
    material_anatomy body;
    Surface_location at;
    Dual<2> along;
    Dual<2> across;
    Dual<2> tilt;
    Dual<2> counted;
    Dual<2> width;
    Dual<2> belly;
    Dual<2> neck;
    Dual<2> pixel;

    auto kept() const -> Dual<2> { return min(squared(width), 1.0F); }

    auto drawn(const Dual<2> x, const Dual<2> y) const -> Skin_place;
};

struct Row_member {
    float2 offset MEANING("Way here from its middle, along the spine and in the counted coordinate");
    float2 half_extent;
    float width;
    int2 site MEANING("Its place in its row and the row, where the tile comes round the same");
    uint4 words;

    MEANING("Meters from its middle to here, along the spine and across it") auto apart(const Skin_place& skin) const -> Dual_vector<2, 2> {
        return {{{skin.along.mapped(offset.x, 1.0F), skin.counted.mapped(offset.y, 1.0F) * (0.5F * (skin.width + width))}}};
    }
};

struct Row_outline {
    float corner;
    float overlap;
};

struct Row_element {
    Dual<2> along;
    Dual<2> across;
    Dual<2> edge;
    float2 half_extent;
    Dual<2> rear;
    Dual<2> rise;
    float4 draw;
    uint element;
};

struct Crease_relief {
    Dual<2> depth = 0.0F;
    Dual<2> edge MEANING("Meters to the nearest crease, negative inside a cell") = -FLT_MAX;
    Dual<2> openness MEANING("Share of the face inside a crease") = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COORDINATES]

static inline auto skin_location(const Dual<2> x, const Dual<2> y, const Surface_location at) -> Surface_location {
    return Surface_location::of({{{x, y, at.along(float3(0.0F, 0.0F, 1.0F))}}}, at.outward, at.sides);
}

inline auto Skin_place::drawn(const Dual<2> x, const Dual<2> y) const -> Skin_place {
    return with<&Skin_place::at, &Skin_place::along, &Skin_place::across, &Skin_place::counted>(*this, skin_location(x, y, at), x, y, counted + (y - across) / width);
}

// --- [BODY]

inline auto material_regions::operator()(const Skin_place& skin) const -> Dual<2> { return belly != 0.0F || neck != 0.0F ? exp(M_LN2_F * (belly * skin.belly + neck * skin.neck)) : Dual<2>(1.0F); }

inline auto material_anatomy::widened(const float counted) const -> float {
    const float beyond = metal::abs(counted) - breadth;
    return 1.0F + flank * metal::saturate(safe_div((1.0F + 0.5F * flank) * beyond, transition, float(beyond > 0.0F)));
}

inline auto material_anatomy::mapped(const Surface_location at, const uint seed) const -> Skin_place {
    constexpr uint octaves = 3U;

    struct Lie {
        Dual<2> along;
        Dual<2> across;
        Dual<2> gathered;
    };

    const auto strayed = [&](const uint lane) {
        return drift * region > 0.0F ? rough<octaves>(at, patch_wavelength * region, softness, branch(seed, lane)).without_unresolved_variance() * drift : Dual<2>();
    };
    const float2 rearward = bearing(heading);
    const float2 drawn_out(1.0F / (1.0F + stretch), metal::sqrt(1.0F + stretch));
    const metal::float2x2 frame = metal::float2x2(float2(drawn_out.x, 0.0F), float2(0.0F, drawn_out.y)) * metal::transpose(rotation(rearward));
    const bool level = flank == 0.0F && bow == 0.0F && reach * gathering == 0.0F;
    const metal::float2x2 sides = level ? frame * at.tile() : metal::float2x2(0.0F);
    const Dual<2> x = strayed(0U);
    const Dual<2> y = strayed(1U);
    const auto lane = [&](const float2 axis) { return plane_axis(at, axis) + x * axis.x + y * axis.y; };
    const Dual<2> behind = lane(rearward);
    const Dual<2> beside = lane(float2(-rearward.y, rearward.x)) - spine;
    const float side = metal::copysign(1.0F, beside.value);
    const auto drawn_to_limbs = [&] {
        const float2 joints(limbs);
        const Dual<2> below = side * beside - (breadth + transition);
        return fold(Steps<2U>(), Lie{behind, beside, 0.0F}, [&](const uint limb, const Lie held) {
            const Dual<2> past = behind - joints[int(limb)];
            const Dual<2> near = exp((squared(past) + squared(below)) * (-0.5F / (reach * reach)));
            return Lie{held.along + past * near * gathering, held.across + below * near * (side * gathering), max(held.gathered, near)};
        });
    };
    const Lie lie = reach > 0.0F ? drawn_to_limbs() : Lie{behind, beside, 0.0F};
    const Dual<2> aside = lie.across * drawn_out.y;
    const Dual<2> turned = aside * bow;
    const Dual<2> secant = sqrt(1.0F + squared(turned));
    const Dual<2> lengthwise = lie.along * drawn_out.x + aside * (turned / (1.0F + secant));
    const Dual<2> away = side * aside;
    const Dual<2> beyond = max(0.0F, away - breadth);
    const Dual<2> band = min(beyond, transition);
    const Dual<2> lowered = safe_div(band, transition, float(beyond.value > 0.0F));
    const Dual<2> width = sqrt(1.0F + flank * (2.0F + flank) * lowered);
    const Dual<2> counted = min(away, breadth) + 2.0F * band / (1.0F + width) + (beyond - band) / (1.0F + flank);
    const Surface_location laid = skin_location(lengthwise, aside, with<&Surface_location::sides>(at, metal::array<metal::packed_float3, 2>{{float3(sides[0], 0.0F), float3(sides[1], 0.0F)}}));
    return {
        *this,
        laid,
        lengthwise,
        aside,
        turned / secant,
        side * counted,
        width,
        breadth + transition > 0.0F ? max(smoothstep(0.0F, 1.0F, lowered), lie.gathered) : lie.gathered,
        neck > 0.0F ? 1.0F - smoothstep(nape, nape + neck, lengthwise) : Dual<2>(),
        laid.pixel()
    };
}

// --- [ROWS]

inline auto material_rows::around(const Skin_place& skin, const uint seed, const float scale, const float turn) const -> metal::array<Row_member, row_neighbors> {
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
    const auto drawn = collected<3U>([&](const uint index) {
        const float line = block.x + float(index) - 1.0F;
        const float2 own = unit_draws(int2(wrapped_index(int(line), repeat.rows()), 0), seed).xy;
        return float2(stagger * line + shuffle * own.x, own.y);
    });
    const float home = metal::fract(drawn[1].x);
    return collected<row_neighbors>([&](const uint index) {
        const float aside = float(index % 3U) - 1.0F;
        const float near = parts(width_at(metal::floor(place.y - home) + aside + 0.5F + home), drawn[1].y);
        const float step = metal::floor(place.x * near) + float(index / 3U) - 1.0F;
        const float turn = float(step >= near) - float(step < 0.0F);
        const float line = block.x + turn;
        const float2 row = drawn[uint(turn + 1.0F)];
        const float before = metal::floor(row.x);
        const float shift = row.x - before;
        const float column = metal::floor(place.y - shift) + aside;
        const float middle = column + 0.5F + shift;
        const float count = turn == 0.0F ? near : parts(width_at(middle), row.y);
        const float part = turn < 0.0F ? count - 1.0F : turn > 0.0F ? 0.0F : step;
        const int2 site = repeat.wrapped(int2(int(block.y + column - before), int(line)));
        const uint4 words = hashed(int4(site, int(part), 0), seed);
        const float2 stray = irregularity * (unit_draws(words).xy - 0.5F);
        const float alternate = (metal::fract(stagger * (line * (count - 1.0F) + part)) - 0.5F * stagger) * float(count > 1.0F);
        const float2 center(turn + (part + 0.5F + stray.x) / count, middle + alternate + stray.y);
        const float width = width_at(center.y);
        return Row_member{axes * metal::fma(-center, spaced, local), 0.5F * float2(spaced.x / count, width * spaced.y), width, site, words};
    });
}

template <typename Size>
inline auto material_rows::nearest(const Skin_place& skin, const Row_outline outline, const uint seed, const Size size) const -> Row_element {
    constexpr uint stacked = 4U;
    constexpr float shortest = 1.0F / 3.0F;

    struct Contour {
        Dual<2> along;
        Dual<2> across;
        Dual<2> radius;
        Dual_vector<2, 2> outward;
    };

    struct Candidate {
        Row_member member;
        float radius;
        float2 outward;
    };

    struct Boundary {
        uint neighbor;
        float gap = INFINITY;
    };

    struct Pile {
        uint home = 0U;
        Dual<2> clear = 1.0F;
        Dual<2> rise = 0.0F;
        float shown = 0.0F;
    };

    const auto members = around(skin, seed);
    const float2 point(skin.along.value, skin.counted.value);
    const Dual<2> open = 1.0F - squareness * skin.kept();
    const Dual<2> power = 2.0F / open;
    const float lengthened = 1.0F / metal::max((1.0F - nesting) * (1.0F - outline.overlap), shortest);
    const auto contour = [&](const Row_member own) __attribute__((always_inline)) {
        const auto place = own.apart(skin);
        const Dual<2> u = place[0] / own.half_extent.x;
        const Dual<2> v = place[1] / own.half_extent.y;
        const bool across = metal::abs(v.value) > metal::abs(u.value);
        const Dual<2> major = across ? v : u;
        const Dual<2> ratio = safe_div(across ? u : v, major);
        const Dual<2> side = power.value == 2.0F ? ratio : ratio.value != 0.0F ? ratio * exp((power - 2.0F) * log(abs(ratio))) : Dual<2>();
        const Dual<2> sum = 1.0F + ratio * side;
        const Dual<2> norm = exp(0.5F * open * log(sum));
        const Dual<2> primary = metal::sign(major.value) * norm / sum;
        const Dual<2> secondary = primary * side;
        return Contour{place[0], place[1], abs(major) * norm, {{{(across ? secondary : primary) / own.half_extent.x, (across ? primary : secondary) / own.half_extent.y}}}};
    };
    const auto cells = collected<row_neighbors>([&](const uint index) {
        const Row_member own = members[index];
        const float2 grown = own.half_extent * float2(lengthened, 1.0F) * size(point - own.offset, unit_draws(own.words).z);
        const Row_member member = with<&Row_member::half_extent>(own, grown);
        const Contour shape = contour(member);
        return Candidate{member, shape.radius.value, shape.outward.value()};
    });
    const auto measured = [&](const Dual<2> level, const Dual_vector<2, 2> rate) { return safe_div(level, length(rate[0], rate[1] + rate[0] * skin.tilt)); };
    const auto steepness = [&](const float2 rate) { return metal::length(float2(rate.x, rate.y + rate.x * skin.tilt.value)); };
    const auto closest = [&](const auto gap) {
        return unrolled<0, int(row_neighbors)>(Boundary{0U}, [&](const int index, const Boundary best) {
            const float distance = gap(cells[uint(index)]);
            return distance < best.gap ? Boundary{uint(index), distance} : best;
        });
    };
    const auto described = [&](const Row_member own, const Contour home, const Dual<2> edge, const Dual_vector<2, 2> facing, const Dual<2> rise) {
        return Row_element{home.along, home.across, edge, own.half_extent, safe_div(facing[0], length(facing)), rise, unit_draws(pcg(own.words)), own.words.x};
    };
    const Candidate inner = cells[closest([](const Candidate cell) { return cell.radius; }).neighbor];
    const auto abutting = [&] {
        const auto apart = [&](const Candidate cell) { return safe_div(cell.radius - inner.radius, steepness(inner.outward - cell.outward), INFINITY); };
        const Boundary next = closest(apart);
        const Boundary second = closest([&](const Candidate cell) { return apart(cell) > next.gap ? apart(cell) : INFINITY; });
        const Contour home = contour(inner.member);
        const Contour beside = contour(cells[next.neighbor].member);
        const Contour behind = contour(cells[second.neighbor].member);
        const auto parting = home.outward - beside.outward;
        const float blend = 0.5F * outline.corner * metal::min(inner.member.half_extent.x, inner.member.half_extent.y);
        const Dual<2> border = smooth_minimum(measured(beside.radius - home.radius, parting), measured(behind.radius - home.radius, home.outward - behind.outward), blend);
        const Dual<2> rim = measured(exp(0.5F * M_LN2_F * open * (1.0F - 2.0F * nesting - outline.corner * open)) - home.radius, home.outward);
        const bool drawn_back = outline.corner > 0.0F && inner.radius > 0.0F && rim.value < border.value;
        return described(inner.member, home, drawn_back ? rim : border, drawn_back ? home.outward : parting, 0.0F);
    };
    const auto shingled = [&] {
        const auto outside = [&](const Candidate cell) { return safe_div(cell.radius - 1.0F, steepness(cell.outward), -1.0F); };
        const Ranking<stacked> order = unrolled<0, int(row_neighbors)>(Ranking<stacked>{}, [&](const int index, const Ranking<stacked> held) {
            const Candidate cell = cells[uint(index)];
            return outside(cell) < 0.5F * skin.pixel.value ? held.met(-cell.member.offset.x, uint(index)) : held;
        });
        const Pile pile = unrolled<0, int(stacked)>(Pile{}, [&](const int rank, const Pile held) {
            const auto covered = [&] {
                const uint index = order.visit(uint(rank));
                const Contour shape = contour(cells[index].member);
                const Dual<2> area = shape_coverage(measured(shape.radius - 1.0F, shape.outward));
                const Dual<2> shown = held.clear * area;
                const Dual<2> lifted = saturate(0.5F + 0.5F * shape.along / cells[index].member.half_extent.x);
                return Pile{shown.value > held.shown ? index : held.home, held.clear * (1.0F - area), held.rise + shown * lifted, metal::max(shown.value, held.shown)};
            };
            return metal::isfinite(order.order(uint(rank))) && held.clear.value > 0.0F ? covered() : held;
        });
        const Candidate cell = pile.shown > 0.0F ? cells[pile.home] : inner;
        const Contour home = contour(cell.member);
        const Dual<2> rim = measured(1.0F - home.radius, home.outward);
        const Boundary above = closest([&](const Candidate other) { return other.member.offset.x > cell.member.offset.x && other.radius > 1.0F ? outside(other) : INFINITY; });
        const auto beneath = [&] {
            const Contour front = contour(cells[above.neighbor].member);
            return described(cell.member, home, measured(front.radius - 1.0F, front.outward), front.outward * -1.0F, pile.rise);
        };
        return above.gap < rim.value ? beneath() : described(cell.member, home, rim, home.outward, pile.rise);
    };
    return outline.overlap > 0.0F ? shingled() : abutting();
}

// --- [CREASES]

MEANING("Mean of a crease over its half width, then the square of its slope over a depth of 1, both summed across it") static inline auto crease_moments(const float power) -> float2 {
    constexpr float sharpest = 0.6F;
    const float fullness = metal::max(power, sharpest);
    const float inverse = 1.0F / fullness;
    const float scale = metal::powr(M_LN2_F, inverse);
    return {2.0F * metal::exp(log_gamma(1.0F + inverse)) / scale, 2.0F * fullness * metal::exp2(inverse - 2.0F) * metal::exp(log_gamma(2.0F - inverse)) * scale};
}

static inline auto crease_profile(const Dual<2> distance, const Dual<2> reach, const float fullness, const Dual<2> pixel) -> Dual<2> {
    constexpr float faded = 3.8F;
    const auto fallen = [&] {
        const Dual<2> span = length(distance, 0.5F * pixel);
        return span.value > 0.0F ? exp(-M_LN2_F * exp(min(fullness * (log(span) - log(reach)), faded))) : Dual<2>(1.0F);
    };
    return metal::min(reach.value, fullness) > 0.0F ? fallen() : Dual<2>();
}

static inline auto sample_creases(const material_creases& set, const Skin_place& skin) -> Crease_relief {
    constexpr float halvings = 12.0F;
    constexpr float sharpest = 0.5F;
    constexpr float opened_up = 0.2F;
    const material_fracture_network& lines = set.lines;
    const material_fractures cracks{.network = lines};
    const Dual<2> pixel = max(skin.at.pixel(), FLT_MIN);
    const float tail = 0.5F * metal::powr(halvings, 1.0F / metal::max(set.fullness, sharpest)) * lines.aperture * metal::exp(lines.aperture_spread);
    const Fracture_frame frame = framed(cracks, skin.at, tail, 0.5F * lines.finest);
    const Crease_relief found = fractures(lines, frame, Crease_relief{}, [&](const Fracture_approach near, const float radius, const Crease_relief& held) {
        const Fractured line = opened(cracks, frame, near, radius, Fractured{.stock = skin.at});
        const auto pressed = [&] {
            const Dual<2> away = max(line.edge + line.opening, 0.0F);
            const Dual<2> breadth = length(line.opening, 0.5F * pixel);
            const Dual<2> depth = line.presence * line.opening * crease_profile(away, line.opening, set.fullness, pixel);
            const Dual<2> bared = line.presence * (line.opening / breadth) * crease_profile(away, breadth, set.fullness, 0.0F);
            return Crease_relief{held.depth + squared(squared(depth)), smooth_maximum(held.edge, -away, radius), max(held.openness, bared)};
        };
        return metal::isfinite(line.edge.value) && line.presence.value * line.opening.value > 0.0F ? pressed() : held;
    }).state;
    const auto unseen = [&](const float width, const float apart) { return width > 0.0F ? metal::min(width / apart, 1.0F) * (1.0F - frequency_clamp(pixel.value / width)) : 0.0F; };
    const float youngest = lines.divides() ? lines.aperture * metal::powr(lines.finest / metal::sqrt(lines.spacing * lines.length), lines.scaling) : 0.0F;
    const float crowd = fold(Steps<material_fracture_sheets>(lines.sheets), unseen(youngest, 0.5F * lines.finest), [&](const uint generation, const float held) {
        const float scale = lines.ratio > 0.0F ? metal::powr(lines.ratio, float(generation)) : 1.0F;
        return held + unseen(lines.aperture * metal::powr(scale, lines.scaling), lines.spacing * scale);
    });
    const Dual<2> deepened = set.regions(skin);
    const Dual<2> steep = deepened * set.steepness;
    const float lost = 0.5F * crowd * frame.gathered.value * lines.share * steep.value * steep.value * crease_moments(set.fullness).y / (1.0F + lines.taper);
    return {sqrt(sqrt(found.depth)) * steep + skin.at.hidden(lost), found.edge, found.openness * min(abs(steep) / opened_up, 1.0F)};
}

#endif
