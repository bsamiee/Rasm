#pragma once

#include "../stage.h"
#include "../structure/fractures.h"
#include "../structure/nap.h"
#include "../structure/strands.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_crease_generations = 4, material_follicle_kinds = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_creases {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.00001F, 10.0F, "Distance between creases along the grain and across it") USUAL(0.0003F, 0.05F);
    packed_float2 irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of cells from their rows, along and across") USUAL(0.1F, 1.0F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn against the lie of the skin");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row over the one before, in cells");
    float squareness PARAMETER(parameter_unit_one, 1.0F, 16.0F, "Outline of a cell, a lozenge at 1, a polygon at 2 and a tile above it");
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of cell sizes") USUAL(0.0F, 0.4F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance creases stray from their straight line over the pitch") USUAL(0.0F, 0.4F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the creases that folded");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How gradually a crease ends, cut off at 0") USUAL(0.05F, 0.5F);
    float depth PARAMETER(parameter_unit_meter, -0.02F, 0.02F, "Median depth of a crease, a ridge below 0") USUAL(0.00001F, 0.001F);
    float depth_spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Standard deviation of the logarithm of depth between creases");
    float width PARAMETER(parameter_unit_meter, 0.000001F, 0.05F, "Distance over which skin falls into a crease") USUAL(0.00005F, 0.002F);
    float fullness PARAMETER(parameter_unit_one, 0.25F, 8.0F, "Section of a cell, a cushion with sharp creases below 1 and a plate with steep sides above it");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of the skin laid bare between two cells");
    float rounding PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Radius at the bottom of a crease");
    float lap PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height the free end of a cell stands over the root of the next");
    float strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far bending opened the skin along these creases");
} material_creases;

typedef struct material_emboss {
    material_creases plate MEANING("Creases engraved in the plate or mold, none at a depth of 0");
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief below the press irons out");
    uint32_t seed MEANING("Draw of the plate");
    STAGE
} material_emboss;

typedef struct material_follicles {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.00001F, 1.0F, "Distance between groups of hairs along the grain and across it") USUAL(0.0002F, 0.02F);
    packed_float2 offset PARAMETER(parameter_unit_one, -0.5F, 0.5F, "Place of a group in its cell, in pitches from the middle");
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of groups from their rows");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row over the one before, in pitches");
    uint32_t members PARAMETER(parameter_unit_one, 0U, 8U, "Hairs in a group, 0 for bare skin");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance between hairs of a group");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "A group stands in a row across the grain at 0 and in a ring at 1");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hairs that left an open mouth");
    float radius PARAMETER(parameter_unit_meter, 0.000001F, 0.02F, "Radius of a mouth") USUAL(0.00002F, 0.001F);
    float radius_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of that radius over the mean");
    float slant PARAMETER(parameter_unit_one, 1.0F, 6.0F, "Length of a mouth over its width, as hairs leave the skin at an angle");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of a mouth") USUAL(0.00002F, 0.0005F);
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the nodule around a mouth");
    float nodule PARAMETER(parameter_unit_meter, 0.000001F, 0.05F, "Radius of that nodule");
} material_follicles;

typedef struct material_marking {
    simd_float4 color MEANING("Color of the marked cells, linear Rec.709, and the strength of the marking");
    simd_float4 rim MEANING("Color of the cells beside them, and its strength");
    material_creases figure MEANING("Network the marking follows, its depth ignored");
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the marking");
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the rim");
} material_marking;

typedef struct material_sueding {
    material_nap nap MEANING("How the raised fibers lie");
    material_strands fibers MEANING("Bundles of fiber thick enough to see one by one");
    float sanding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain ground away before the fibers rise, all of it on a split");
    STAGE
} material_sueding;

typedef struct material_hide {
    material_constituent body MEANING("Tanned fiber before any dye");
    material_creases creases MEANING("Generations of creases from the broadest to the finest")[material_crease_generations];
    material_follicles follicles MEANING("Coarse hairs, then fine ones")[material_follicle_kinds];
    material_marking marking;
    material_strands scars MEANING("Healed cuts, where no grain grew back");
    material_sueding sueding;
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the spine");
    float drift PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the lie of the skin strays from the spine over one region");
    float region PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of a region of the animal") USUAL(0.05F, 0.6F);
    float looseness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Hand of the skin, 1 as listed, tight below it and loose above it");
    float looseness_spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of looseness between regions");
    float stretch PARAMETER(parameter_unit_one, -0.5F, 1.0F, "Elongation along the spine");
    float uptake PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Porosity of open creases and follicles against that of the domes");
    float tone PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of the body color between regions");
    uint32_t seed MEANING("Draw of the hide");
    STAGE
} material_hide;

#ifdef __METAL_VERSION__

#include "../../shading/gradient_noise.h"

struct Skin_frame {
    float2 place;
    metal::float2x3 climb;
    float regional;
};

struct Creased {
    Dual<2> height;
    Dual<2> wall;
    float openness;
    float2 center;
    uint element;
};

struct Crease_cell {
    float order;
    float2 rate;
    float2 local;
    uint key;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FRAME]

static inline auto wandered_climb(const Wander field, const int lane) -> float3 { return float3(field.rate[0][lane], field.rate[1][lane], field.rate[2][lane]); }

static inline auto skin_frame(const material_hide hide, const Surface_location at) -> Skin_frame {
    const Wander lie = wander(at.point, hide.region, 0.7F, 1.0F, metal::max(at.footprint(), 0.12F * hide.region), branch(hide.seed, 1U));
    const float2 spine = bearing(hide.heading);
    const float2 aside(-spine.y, spine.x);
    const float2 scale = float2(1.0F / (1.0F + hide.stretch), metal::sqrt(1.0F + hide.stretch));
    const float2 moved = at.point.xy + hide.drift * lie.shift.xy;
    const auto climb = [&](const float2 axis) { return float3(axis, 0.0F) + hide.drift * (axis.x * wandered_climb(lie, 0) + axis.y * wandered_climb(lie, 1)); };
    return {float2(metal::dot(moved, spine), metal::dot(moved, aside)) * scale, metal::float2x3(climb(spine) * scale.x, climb(aside) * scale.y), lie.shift.w};
}

// --- [CREASES]

static inline auto crease_cell(const material_creases set, const float2 at, const int2 cell, const float shift, const uint seed) -> Crease_cell {
    const uint4 words = hashed(int4(cell, 0, 0), seed);
    const float4 draw = unit_draws(words);
    const float2 local = at - float2(cell) - float2(shift, 0.0F) - 0.5F - float2(set.irregularity) * (draw.xy - 0.5F);
    const float2 size = metal::abs(local);
    const float peak = metal::max(metal::max(size.x, size.y), FLT_EPSILON);
    const float2 ratio = size / peak;
    const float2 raised = metal::powr(ratio, set.squareness);
    const float total = raised.x + raised.y;
    const float level = metal::powr(total, 2.0F / set.squareness);
    const float2 rate = 2.0F * peak * (level / total) * metal::copysign(safe_div(raised, ratio), local);
    return {peak * peak * level - set.variety * draw.z, rate, local, words.w};
}

static inline auto creased(const material_creases set, const Skin_frame frame, const Surface_location at, const float hand, const uint seed) -> Creased {
    constexpr uint kept = 4U;
    constexpr float swap = 0.12F;
    constexpr metal::array<uint2, 6> pairs{{uint2(0U, 1U), uint2(0U, 2U), uint2(0U, 3U), uint2(1U, 2U), uint2(1U, 3U), uint2(2U, 3U)}};
    const float2 pitch(set.pitch);
    const float mean = metal::sqrt(pitch.x * pitch.y);
    const float pixel = at.footprint();
    const Wander stray = wander(float3(frame.place / pitch, 0.0F), 2.0F, 0.7F, 1.0F, metal::max(pixel / mean, 0.2F), branch(seed, 1U));
    const float2 heading = bearing(set.turn);
    const metal::float2x3 turned = frame.climb * metal::float2x2(heading, float2(-heading.y, heading.x));
    const float2 base = frame.place * metal::float2x2(heading, float2(-heading.y, heading.x)) / pitch;
    const float2 place = base + set.wander * stray.shift.xy;
    const auto bent = [&](const int lane) {
        const float3 rate = wandered_climb(stray, lane);
        return turned[lane] / pitch[lane] + set.wander * (rate.x / pitch.x * frame.climb[0] + rate.y / pitch.y * frame.climb[1]);
    };
    const metal::float2x3 climb(bent(0), bent(1));

    struct Nearest {
        metal::array<Crease_cell, kept> cells;
        float beyond;
    };
    const Crease_cell none{INFINITY, float2(0.0F), float2(0.0F), 0U};
    const int first = int(metal::floor(place.y - 0.5F)) - 1;
    const Nearest near = fold(0U, 16U, 1U, Nearest{{{none, none, none, none}}, INFINITY}, [&](const uint index, const Nearest held) {
        const int row = first + int(index / 4U);
        const float shift = metal::fract(set.stagger * float(row));
        const int column = int(metal::floor(place.x - shift - 0.5F)) - 1 + int(index % 4U);
        const Crease_cell found = crease_cell(set, place, int2(column, row), shift, seed);
        const auto rank = fold(0U, kept, 1U, 0U, [&](const uint slot, const uint sum) { return sum + uint(found.order >= held.cells[slot].order); });
        const auto placed = [&](const uint slot) { return slot < rank ? held.cells[slot] : slot == rank ? found : held.cells[metal::max(slot, 1U) - 1U]; };
        return Nearest{{{placed(0U), placed(1U), placed(2U), placed(3U)}}, rank < kept ? held.cells[kept - 1U].order : metal::min(held.beyond, found.order)};
    });

    const metal::float4x3 rises(climb * near.cells[0].rate, climb * near.cells[1].rate, climb * near.cells[2].rate, climb * near.cells[3].rate);
    const float soft = metal::length(float2(set.rounding, 0.5F * pixel));
    const float farthest = 8.0F * (set.width + set.gap);

    struct Reach {
        float distance;
        float3 heading;
    };
    const auto border = [&](const uint inner, const uint outer) {
        const float3 rise = rises[int(outer)] - rises[int(inner)];
        const float inverse = metal::rsqrt(metal::length_squared(rise) + FLT_MIN);
        return Reach{(near.cells[outer].order - near.cells[inner].order) * inverse, rise * inverse};
    };
    const auto ending = [&](const uint inner, const Reach side, const uint other) {
        const float3 rise = rises[int(inner)] - rises[int(other)];
        const float across = metal::dot(rise, side.heading);
        const float3 lengthwise = rise - across * side.heading;
        const float inverse = metal::rsqrt(metal::length_squared(lengthwise) + FLT_MIN);
        const float past = (near.cells[inner].order - near.cells[other].order - across * side.distance) * inverse;
        return Reach{metal::clamp(past, 0.0F, farthest), past < farthest ? lengthwise * inverse : float3(0.0F)};
    };

    struct Folded {
        float power;
        float2 slope;
        float opened;
    };
    const Folded folds = fold(0U, uint(pairs.size()), 1U, Folded{FLT_MIN, float2(0.0F), 0.0F}, [&](const uint index, const Folded held) {
        const uint2 pair = pairs[index];
        const uint2 others = pairs[uint(pairs.size()) - 1U - index];
        const uint key = near.cells[pair.x].key ^ near.cells[pair.y].key;
        const Reach side = border(pair.x, pair.y);
        const Reach one = ending(pair.x, side, others.x);
        const Reach two = ending(pair.x, side, others.y);
        const Reach end = one.distance > two.distance ? one : two;
        const float radius = metal::sqrt(side.distance * side.distance + end.distance * end.distance + soft * soft);
        const float2 climbing = at.differential((side.distance * side.heading + end.distance * end.heading) / radius);
        const float4 draw = unit_draws(pcg(uint4(key, seed, 0U, 1U)));
        const float relative = metal::exp(set.depth_spread * normal_quantile(draw.y));
        const float opened = metal::smoothstep(-0.5F, 0.5F, (set.share * hand - draw.x) / metal::max(set.taper, FLT_EPSILON) + stray.shift.w) * (pair.y == 3U ? metal::saturate((near.beyond - near.cells[3].order) / swap) : 1.0F);
        const float extent = set.width * metal::sqrt(relative);
        const float travel = metal::max(radius - 0.5F * set.gap, 0.0F);
        const float ratio = metal::powr(travel / extent, set.fullness);
        const float level = opened * relative * metal::exp(-ratio);
        const float cubed = level * level * level;
        const float rate = -level * set.fullness * safe_div(ratio, travel);
        return Folded{held.power + cubed * level, held.slope + cubed * rate * climbing, metal::max(held.opened, opened * metal::exp(-ratio))};
    });
    const float sunk = metal::sqrt(metal::sqrt(folds.power));
    const Reach nearest = border(0U, 1U);
    const Dual<2> wall(-nearest.distance, -at.differential(nearest.heading));
    const float visible = noise_visibility(pixel / metal::min(pitch.x, pitch.y));
    const float depth = set.depth * hand;
    const float steepness = depth * depth / set.width * (1.0F / pitch.x + 1.0F / pitch.y) * set.share * metal::exp(set.depth_spread * set.depth_spread);
    const auto lapped = [&] {
        const float width = metal::max(2.0F * soft, FLT_MIN);
        const float t = metal::saturate(0.5F + nearest.distance / width);
        const float2 rate = at.differential(climb[0]);
        const float2 offsets(near.cells[0].local.x, near.cells[1].local.x);
        return Dual<2>(set.lap * metal::mix(offsets.y, offsets.x, t), set.lap * (rate + float(t < 1.0F) * (offsets.x - offsets.y) / width * -wall.slope));
    };
    const Dual<2> fallen(-depth * sunk, -depth * folds.slope / (sunk * sunk * sunk));
    Dual<2> height = (set.lap != 0.0F ? fallen + lapped() : fallen) * visible;
    height.slope_variance = steepness * (1.0F - visible * visible) * pixel * pixel;
    const float2 aside = near.cells[0].local * pitch;
    return {height, wall, folds.opened * visible, at.point.xy - aside.x * safe_normalize(climb[0]).xy - aside.y * safe_normalize(climb[1]).xy, near.cells[0].key};
}

static inline auto level_frame(const Surface_location at) -> Skin_frame { return {at.point.xy, metal::float2x3(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)), 0.0F}; }

inline auto material_emboss::operator()(const Surface_state held) const -> Surface_state {
    const auto pressed = [&] {
        const Creased found = creased(plate, level_frame(held.stock), held.stock, 1.0F, seed);
        const float kept = 1.0F - flattening;
        return held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores, &Surface_state::edge>(
            held.height * kept + found.height, held.coat * kept + found.height, metal::max(held.pores * kept, found.openness), max(held.edge, found.wall));
    };
    return plate.depth != 0.0F ? pressed() : held;
}

// --- [FOLLICLES]

struct Follicle_sample {
    Dual<2> height;
    float openness;
};

static inline auto follicle(const material_follicles set, const Skin_frame frame, const Surface_location at, const uint seed) -> Follicle_sample {
    const float2 pitch(set.pitch);
    const float2 place = frame.place / pitch;
    const float pixel = at.footprint();
    const float visible = noise_visibility(0.5F * pixel / set.radius);
    const float density = float(set.members) * set.share / (pitch.x * pitch.y);
    const float wide = metal::max(set.nodule, set.radius);
    const float lost = M_PI_F * density * (set.depth * set.depth + set.rise * set.rise) * (1.0F - visible * visible) * pixel * pixel;
    const int first = int(metal::floor(place.y)) - 1;
    const auto grouped = [&](const uint index, const Follicle_sample held) {
        const int row = first + int(index / 3U);
        const float shift = metal::fract(set.stagger * float(row));
        const int2 cell(int(metal::floor(place.x - shift)) - 1 + int(index % 3U), row);
        const uint4 words = hashed(int4(cell, 0, 0), seed);
        const float4 draw = unit_draws(words);
        const float2 middle = float2(cell) + float2(shift, 0.0F) + 0.5F + float2(set.offset) + set.irregularity * (draw.xy - 0.5F);
        const float2 from = (place - middle) * pitch;
        const float turn = math_tau * draw.z;
        return fold(0U, set.members, 1U, held, [&](const uint member, const Follicle_sample sum) {
            const float4 own = unit_draws(pcg(words + member));
            const float rank = float(member) - 0.5F * float(set.members - 1U);
            const float2 lined(-0.35F * metal::abs(rank) * set.spacing, rank * set.spacing);
            const float2 ringed = 0.5F * set.spacing / metal::sin(M_PI_F / metal::max(float(set.members), 2.0F)) * bearing(turn + math_tau * float(member) / float(set.members));
            const float2 local = from - metal::mix(lined, ringed, set.gathering) - 0.25F * set.irregularity * set.spacing * (own.xy - 0.5F);
            const float size = metal::max(1.0F + set.radius_spread * (2.0F * own.z - 1.0F), 0.1F);
            const auto bump = [&](const float2 radii) {
                const float2 scaled = local / (radii * radii);
                const float squared = metal::dot(local, scaled);
                const float level = metal::exp(-squared * squared);
                return Dual<2>(level, at.differential(frame.climb * scaled) * (-4.0F * squared * level));
            };
            const float reach = 2.0F * metal::max(wide, set.radius * set.slant) * size;
            const auto opened = [&] {
                const Dual<2> mouth = bump(set.radius * size * float2(set.slant, 1.0F)) * visible;
                const Dual<2> raised = set.rise > 0.0F ? bump(float2(set.nodule * size)) * set.rise : Dual<2>();
                return Follicle_sample{sum.height + raised - mouth * set.depth, metal::max(sum.openness, mouth.value)};
            };
            return own.w < set.share && metal::length_squared(local) < reach * reach ? opened() : sum;
        });
    };
    Follicle_sample found = fold(0U, 9U, 1U, Follicle_sample{Dual<2>(), 0.0F}, grouped);
    found.height.slope_variance = lost;
    return found;
}

// --- [MARKING]

static inline auto marked(const material_hide hide, const float3 color, const Creased cell, const Surface_location at) -> float3 {
    const material_marking marking = hide.marking;
    const Surface_location middle{float3(cell.center, at.point.z), at.dx, at.dy};
    const Creased figure = creased(marking.figure, skin_frame(hide, middle), middle, 1.0F, branch(hide.seed, 30U));
    const float distance = -figure.wall.value;
    const float inside = float(distance < 0.5F * marking.band);
    const float beside = float(distance < 0.5F * marking.band + marking.rim_width) - inside;
    return color * metal::mix(float3(1.0F), marking.color.rgb / color, inside * marking.color.a) * metal::mix(float3(1.0F), marking.rim.rgb / color, beside * marking.rim.a);
}

// --- [SUEDING]

inline auto material_sueding::operator()(const Surface_state held) const -> Surface_state {
    const auto raised = [&](const Surface_state napped) {
        const Strand_sample found = fibers(straight_guide(napped.stock, nap.direction));
        return napped.raised(found.height).with<&Surface_state::surface>(roughened(napped.surface, found.spread, napped.stock));
    };
    const Surface_state napped = nap(held);
    return fibers.density > 0.0F ? raised(napped) : napped;
}

// --- [HIDE]

inline auto material_hide::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.stock;
    const Skin_frame frame = skin_frame(*this, at);
    const float hand = looseness * metal::exp(2.0F * looseness_spread * frame.regional) / (1.0F + metal::max(stretch, 0.0F));
    const Strand_sample healed = scars.density > 0.0F ? scars(straight_guide(at, heading)) : empty_strands();
    const float grown = 1.0F - metal::saturate(healed.coverage());

    struct Grain {
        Dual<2> height;
        Dual<2> wall;
        Creased cell;
        float openness;
        float strain;
    };
    const Grain bare{Dual<2>(), Dual<2>(-INFINITY), Creased{Dual<2>(), Dual<2>(-INFINITY), 0.0F, at.point.xy, held.element}, 0.0F, 0.0F};
    const Grain folded = fold(0U, uint(material_crease_generations), 1U, bare, [&](const uint index, const Grain sum) {
        const material_creases set = creases[index];
        const auto next = [&] {
            const Creased found = creased(set, frame, at, hand, branch(seed, 10U + index));
            return Grain{sum.height + found.height, max(sum.wall, found.wall), set.lap != 0.0F || set.gap > 0.0F || index == 0U ? found : sum.cell, metal::max(sum.openness, found.openness), metal::max(sum.strain, set.strain * found.openness)};
        };
        return set.depth != 0.0F || set.lap != 0.0F ? next() : sum;
    });
    const Follicle_sample hairs = fold(0U, uint(material_follicle_kinds), 1U, Follicle_sample{Dual<2>(), 0.0F}, [&](const uint index, const Follicle_sample sum) {
        const material_follicles set = follicles[index];
        const auto next = [&] {
            const Follicle_sample found = follicle(set, frame, at, branch(seed, 20U + index));
            return Follicle_sample{sum.height + found.height, metal::max(sum.openness, found.openness)};
        };
        return set.members > 0U ? next() : sum;
    });

    const float left = grown * (1.0F - sueding.sanding);
    const float open = metal::max(folded.openness, hairs.openness) * left;
    const float3 tinted = body.color.rgb * metal::exp(2.0F * tone * float3(0.8F, 1.0F, 1.2F) * frame.regional);
    const float3 color = marking.band > 0.0F ? marked(*this, tinted, folded.cell, at) : tinted;
    auto skin = surfaced(body, held.surface);
    skin.base = float4(color, 1.0F);
    skin.subsurface.rgb = color;
    const Surface_state grained = held.raised((folded.height + hairs.height) * left + healed.height)
                                      .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear, &Surface_state::edge, &Surface_state::element>(
                                          skin, metal::mix(1.0F - uptake, 1.0F, metal::max(open, sueding.sanding)), folded.strain * left, folded.wall, folded.cell.element);
    return sueding(grained);
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_sueding material_sueding_suede = {.nap = {.direction = 0.4F, .lean = 0.7F, .disorder = 0.5F, .strokes = 0.7F, .stroke_length = 0.06F, .stroke_width = 0.025F, .length = 0.0004F, .clump = 0.0008F, .hollow = 0.5F, .cover = 0.6F, .seed = 1U},
        .fibers = {.length = 0.0011F, .length_spread = 0.8F, .width = 0.00007F, .width_spread = 0.6F, .depth = 0.00003F, .depth_spread = 0.6F, .curvature_spread = 900.0F, .orientation_spread = 0.9F, .density = 2.2F, .density_spread = 0.6F, .taper = 0.8F, .seed = 4U},
        .sanding = 1.0F};
PRESET material_sueding material_sueding_nubuck = {.nap = {.direction = 0.4F, .lean = 0.8F, .disorder = 0.3F, .strokes = 0.5F, .stroke_length = 0.07F, .stroke_width = 0.03F, .length = 0.00008F, .clump = 0.0003F, .hollow = 0.35F, .cover = 0.35F, .seed = 2U},
        .fibers = {.length = 0.00035F, .length_spread = 0.8F, .width = 0.00003F, .width_spread = 0.6F, .depth = 0.000008F, .depth_spread = 0.6F, .curvature_spread = 900.0F, .orientation_spread = 0.9F, .density = 1.6F, .density_spread = 0.6F, .taper = 0.8F, .seed = 4U},
        .sanding = 0.35F};
PRESET material_emboss material_emboss_saffiano = {.plate = {.pitch = {0.0011F, 0.0011F}, .irregularity = {0.05F, 0.05F}, .turn = 0.785F, .squareness = 8.0F, .variety = 0.03F, .wander = 0.02F, .share = 1.0F, .taper = 0.1F, .depth = 0.00012F, .depth_spread = 0.1F, .width = 0.0003F, .fullness = 1.6F, .rounding = 0.00004F}, .flattening = 0.9F, .seed = 3U};
PRESET material_emboss material_emboss_haircell = {.plate = {.pitch = {0.0013F, 0.001F}, .irregularity = {0.9F, 0.9F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.15F, .wander = 0.2F, .share = 0.95F, .taper = 0.2F, .depth = 0.00006F, .depth_spread = 0.2F, .width = 0.00018F, .fullness = 1.4F, .rounding = 0.00004F}, .flattening = 0.6F, .seed = 4U};

PRESET material_hide material_hide_calf = {
    .body = {.color = {0.42F, 0.27F, 0.16F, 1.0F}, .radius = {0.0006F, 0.0003F, 0.00015F, 0.25F}, .roughness = 0.55F, .ior = 1.5F},
    .creases = {{.pitch = {0.022F, 0.0045F}, .irregularity = {1.0F, 1.0F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.3F, .wander = 0.45F, .share = 0.28F, .taper = 0.5F, .depth = 0.00012F, .depth_spread = 0.6F, .width = 0.0004F, .fullness = 0.8F, .rounding = 0.00004F, .strain = 1.0F},
        {.pitch = {0.00125F, 0.00095F}, .irregularity = {1.0F, 1.0F}, .turn = 0.3F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.75F, .taper = 0.35F, .depth = 0.000035F, .depth_spread = 0.45F, .width = 0.00016F, .fullness = 0.9F, .rounding = 0.00002F, .strain = 0.15F},
        {.pitch = {0.00042F, 0.00034F}, .irregularity = {1.0F, 1.0F}, .turn = 1.1F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.85F, .taper = 0.4F, .depth = 0.000012F, .depth_spread = 0.4F, .width = 0.00007F, .fullness = 0.9F, .rounding = 0.00001F}},
    .follicles = {{.pitch = {0.00024F, 0.00018F}, .irregularity = 0.5F, .stagger = 0.5F, .members = 1U, .share = 0.95F, .radius = 0.000032F, .radius_spread = 0.3F, .slant = 1.6F, .depth = 0.00003F}},
    .scars = {.length = 0.05F, .length_spread = 1.0F, .width = 0.0011F, .width_spread = 0.8F, .depth = 0.00005F, .depth_spread = 0.7F, .curvature_spread = 14.0F, .orientation_spread = 3.0F, .density = 0.012F, .density_spread = 1.0F, .taper = 0.7F, .seed = 8U},
    .heading = 0.2F,
    .drift = 0.006F,
    .region = 0.12F,
    .looseness = 1.0F,
    .looseness_spread = 0.45F,
    .uptake = 0.6F,
    .tone = 0.06F,
    .seed = 5U
};

PRESET material_hide material_hide_cow = {
    .body = {.color = {0.42F, 0.27F, 0.16F, 1.0F}, .radius = {0.0006F, 0.0003F, 0.00015F, 0.25F}, .roughness = 0.55F, .ior = 1.5F},
    .creases = {{.pitch = {0.003F, 0.0025F}, .irregularity = {0.8F, 0.8F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.22F, .wander = 0.16F, .share = 0.97F, .taper = 0.18F, .depth = 0.00026F, .depth_spread = 0.3F, .width = 0.0003F, .fullness = 0.85F, .rounding = 0.00004F, .strain = 0.3F},
        {.pitch = {0.0014F, 0.0011F}, .irregularity = {1.0F, 1.0F}, .turn = 0.5F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.25F, .share = 0.45F, .taper = 0.35F, .depth = 0.00007F, .depth_spread = 0.45F, .width = 0.00013F, .fullness = 0.8F, .rounding = 0.00002F},
        {.pitch = {0.0005F, 0.0004F}, .irregularity = {1.0F, 1.0F}, .turn = 1.1F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.8F, .taper = 0.4F, .depth = 0.000012F, .depth_spread = 0.4F, .width = 0.00008F, .fullness = 0.9F, .rounding = 0.00001F}},
    .follicles = {{.pitch = {0.00024F, 0.00018F}, .irregularity = 0.5F, .stagger = 0.5F, .members = 1U, .share = 0.95F, .radius = 0.000032F, .radius_spread = 0.3F, .slant = 1.6F, .depth = 0.00003F}},
    .heading = 0.2F,
    .drift = 0.006F,
    .region = 0.12F,
    .looseness = 1.0F,
    .looseness_spread = 0.2F,
    .uptake = 0.6F,
    .tone = 0.06F,
    .seed = 3U
};

PRESET material_hide material_hide_goat = {
    .body = {.color = {0.42F, 0.27F, 0.16F, 1.0F}, .radius = {0.0006F, 0.0003F, 0.00015F, 0.25F}, .roughness = 0.55F, .ior = 1.5F},
    .creases = {{.pitch = {0.0034F, 0.0019F}, .irregularity = {0.9F, 0.9F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.28F, .share = 0.8F, .taper = 0.3F, .depth = 0.00013F, .depth_spread = 0.4F, .width = 0.00033F, .fullness = 1.1F, .rounding = 0.00005F, .strain = 0.4F},
        {.pitch = {0.0011F, 0.0008F}, .irregularity = {1.0F, 1.0F}, .turn = 0.4F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.6F, .taper = 0.4F, .depth = 0.00004F, .depth_spread = 0.4F, .width = 0.00014F, .fullness = 0.85F, .rounding = 0.00002F}},
    .follicles = {{.pitch = {0.0011F, 0.0009F}, .irregularity = 0.35F, .stagger = 0.5F, .members = 3U, .spacing = 0.00022F, .share = 0.95F, .radius = 0.00005F, .radius_spread = 0.3F, .slant = 1.8F, .depth = 0.00006F},
        {.pitch = {0.0011F, 0.0009F}, .offset = {0.22F, 0.0F}, .irregularity = 0.35F, .stagger = 0.5F, .members = 7U, .spacing = 0.0001F, .share = 0.95F, .radius = 0.00002F, .radius_spread = 0.3F, .slant = 1.6F, .depth = 0.00002F}},
    .heading = 0.2F,
    .drift = 0.006F,
    .region = 0.12F,
    .looseness = 1.0F,
    .looseness_spread = 0.2F,
    .uptake = 0.6F,
    .tone = 0.06F,
    .seed = 11U
};

PRESET material_hide material_hide_pig = {
    .body = {.color = {0.42F, 0.27F, 0.16F, 1.0F}, .radius = {0.0006F, 0.0003F, 0.00015F, 0.25F}, .roughness = 0.55F, .ior = 1.5F},
    .creases = {{.pitch = {0.0026F, 0.002F}, .irregularity = {1.0F, 1.0F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.3F, .share = 0.7F, .taper = 0.4F, .depth = 0.00006F, .depth_spread = 0.5F, .width = 0.0003F, .fullness = 0.85F, .rounding = 0.00002F, .strain = 0.3F},
        {.pitch = {0.0008F, 0.0006F}, .irregularity = {1.0F, 1.0F}, .turn = 0.7F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.8F, .taper = 0.4F, .depth = 0.000025F, .depth_spread = 0.4F, .width = 0.00013F, .fullness = 0.85F, .rounding = 0.00002F}},
    .follicles = {{.pitch = {0.0042F, 0.0036F}, .irregularity = 0.4F, .stagger = 0.5F, .members = 3U, .spacing = 0.0011F, .gathering = 1.0F, .share = 0.93F, .radius = 0.00017F, .radius_spread = 0.35F, .slant = 1.5F, .depth = 0.00016F, .rise = 0.00002F, .nodule = 0.0004F}},
    .heading = 0.2F,
    .drift = 0.006F,
    .region = 0.12F,
    .looseness = 1.0F,
    .looseness_spread = 0.2F,
    .uptake = 0.6F,
    .tone = 0.06F,
    .seed = 13U
};

PRESET material_hide material_hide_lamb = {
    .body = {.color = {0.42F, 0.27F, 0.16F, 1.0F}, .radius = {0.0006F, 0.0003F, 0.00015F, 0.25F}, .roughness = 0.55F, .ior = 1.5F},
    .creases = {{.pitch = {0.03F, 0.006F}, .irregularity = {1.0F, 1.0F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.3F, .wander = 0.45F, .share = 0.16F, .taper = 0.5F, .depth = 0.00007F, .depth_spread = 0.6F, .width = 0.0004F, .fullness = 0.8F, .rounding = 0.00004F, .strain = 1.0F},
        {.pitch = {0.0009F, 0.0007F}, .irregularity = {1.0F, 1.0F}, .turn = 0.2F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.75F, .taper = 0.4F, .depth = 0.000016F, .depth_spread = 0.4F, .width = 0.00014F, .fullness = 1.1F, .rounding = 0.00002F, .strain = 0.1F},
        {.pitch = {0.0003F, 0.00025F}, .irregularity = {1.0F, 1.0F}, .turn = 1.0F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.85F, .taper = 0.4F, .depth = 0.000006F, .depth_spread = 0.4F, .width = 0.00006F, .fullness = 1.0F, .rounding = 0.00001F}},
    .follicles = {{.pitch = {0.0005F, 0.0003F}, .irregularity = 0.5F, .stagger = 0.5F, .members = 5U, .spacing = 0.00006F, .share = 0.95F, .radius = 0.000014F, .radius_spread = 0.3F, .slant = 1.6F, .depth = 0.000012F}},
    .heading = 0.2F,
    .drift = 0.006F,
    .region = 0.12F,
    .looseness = 1.0F,
    .looseness_spread = 0.5F,
    .uptake = 0.6F,
    .tone = 0.06F,
    .seed = 17U
};

PRESET material_hide material_hide_ostrich = {
    .body = {.color = {0.42F, 0.27F, 0.16F, 1.0F}, .radius = {0.0006F, 0.0003F, 0.00015F, 0.25F}, .roughness = 0.55F, .ior = 1.5F},
    .creases = {{.pitch = {0.02F, 0.005F}, .irregularity = {1.0F, 1.0F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.3F, .wander = 0.45F, .share = 0.3F, .taper = 0.5F, .depth = 0.00008F, .depth_spread = 0.6F, .width = 0.0004F, .fullness = 0.8F, .rounding = 0.00004F, .strain = 0.6F},
        {.pitch = {0.0021F, 0.0012F}, .irregularity = {1.0F, 1.0F}, .turn = 0.3F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.3F, .share = 0.7F, .taper = 0.4F, .depth = 0.00006F, .depth_spread = 0.4F, .width = 0.00024F, .fullness = 1.0F, .rounding = 0.00002F, .strain = 0.2F},
        {.pitch = {0.0007F, 0.0005F}, .irregularity = {1.0F, 1.0F}, .turn = 0.9F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.8F, .taper = 0.4F, .depth = 0.000015F, .depth_spread = 0.4F, .width = 0.0001F, .fullness = 0.85F, .rounding = 0.00002F}},
    .follicles = {{.pitch = {0.0145F, 0.0128F}, .irregularity = 0.3F, .stagger = 0.5F, .members = 1U, .share = 0.97F, .radius = 0.00055F, .radius_spread = 0.25F, .slant = 1.6F, .depth = 0.0005F, .rise = 0.00075F, .nodule = 0.0021F}},
    .heading = 0.2F,
    .drift = 0.006F,
    .region = 0.12F,
    .looseness = 1.0F,
    .looseness_spread = 0.2F,
    .uptake = 0.6F,
    .tone = 0.06F,
    .seed = 19U
};

PRESET material_hide material_hide_crocodile = {
    .body = {.color = {0.42F, 0.27F, 0.16F, 1.0F}, .radius = {0.0006F, 0.0003F, 0.00015F, 0.25F}, .roughness = 0.55F, .ior = 1.5F},
    .creases = {{.pitch = {0.0195F, 0.0225F}, .irregularity = {0.3F, 0.07F}, .squareness = 6.0F, .variety = 0.05F, .wander = 0.05F, .share = 1.0F, .taper = 0.05F, .depth = 0.0011F, .depth_spread = 0.12F, .width = 0.0014F, .fullness = 1.7F, .gap = 0.0007F, .rounding = 0.0001F, .strain = 0.4F},
        {.pitch = {0.009F, 0.0022F}, .irregularity = {1.0F, 1.0F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.3F, .wander = 0.35F, .share = 0.35F, .taper = 0.5F, .depth = 0.00005F, .depth_spread = 0.5F, .width = 0.0004F, .fullness = 1.0F, .rounding = 0.00002F, .strain = 0.3F},
        {.pitch = {0.0012F, 0.0009F}, .irregularity = {1.0F, 1.0F}, .turn = 0.6F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.6F, .taper = 0.5F, .depth = 0.000012F, .depth_spread = 0.4F, .width = 0.00018F, .fullness = 0.85F, .rounding = 0.00002F}},
    .follicles = {{.pitch = {0.0195F, 0.0225F}, .offset = {0.0F, 0.33F}, .irregularity = 0.12F, .members = 1U, .share = 0.9F, .radius = 0.0004F, .radius_spread = 0.2F, .slant = 1.0F, .depth = 0.00012F}},
    .heading = 0.06F,
    .drift = 0.008F,
    .region = 0.25F,
    .looseness = 1.0F,
    .looseness_spread = 0.0F,
    .uptake = 0.7F,
    .tone = 0.06F,
    .seed = 23U
};

PRESET material_hide material_hide_snake = {
    .body = {.color = {0.5F, 0.42F, 0.3F, 1.0F}, .radius = {0.0006F, 0.0003F, 0.00015F, 0.1F}, .roughness = 0.38F, .ior = 1.5F},
    .creases = {{.pitch = {0.0078F, 0.0036F}, .irregularity = {0.06F, 0.06F}, .stagger = 0.5F, .squareness = 1.7F, .variety = 0.03F, .wander = 0.02F, .share = 1.0F, .taper = 0.05F, .depth = 0.0002F, .depth_spread = 0.1F, .width = 0.00028F, .fullness = 1.5F, .gap = 0.00035F, .rounding = 0.00005F, .lap = 0.00022F, .strain = 0.3F},
        {.pitch = {0.0035F, 0.00045F}, .irregularity = {1.0F, 1.0F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.5F, .taper = 0.5F, .depth = 0.000008F, .depth_spread = 0.4F, .width = 0.0001F, .fullness = 1.0F, .rounding = 0.00002F}},
    .marking = {.color = {0.035F, 0.025F, 0.018F, 0.92F}, .rim = {0.50F, 0.30F, 0.09F, 0.75F},
        .figure = {.pitch = {0.085F, 0.06F}, .irregularity = {0.35F, 0.35F}, .stagger = 0.5F, .squareness = 1.4F, .variety = 0.1F, .wander = 0.12F, .share = 1.0F, .taper = 0.3F, .depth = 0.0001F, .depth_spread = 0.35F, .width = 0.001F, .fullness = 0.85F, .rounding = 0.00002F},
        .band = 0.016F, .rim_width = 0.0045F},
    .heading = 0.2F,
    .drift = 0.01F,
    .region = 0.3F,
    .looseness = 1.0F,
    .looseness_spread = 0.0F,
    .uptake = 0.4F,
    .tone = 0.1F,
    .seed = 29U
};

PRESET material_hide material_hide_suede = {
    .body = {.color = {0.42F, 0.27F, 0.16F, 1.0F}, .radius = {0.0006F, 0.0003F, 0.00015F, 0.15F}, .roughness = 0.85F, .ior = 1.5F},
    .sueding = material_sueding_suede,
    .heading = 0.2F,
    .drift = 0.0F,
    .region = 0.12F,
    .looseness = 1.0F,
    .looseness_spread = 0.0F,
    .uptake = 0.6F,
    .tone = 0.06F,
    .seed = 31U
};

PRESET material_hide material_hide_nubuck = {
    .body = {.color = {0.42F, 0.27F, 0.16F, 1.0F}, .radius = {0.0006F, 0.0003F, 0.00015F, 0.2F}, .roughness = 0.8F, .ior = 1.5F},
    .creases = {{.pitch = {0.022F, 0.0045F}, .irregularity = {1.0F, 1.0F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.3F, .wander = 0.45F, .share = 0.18F, .taper = 0.5F, .depth = 0.00007F, .depth_spread = 0.6F, .width = 0.0004F, .fullness = 0.8F, .rounding = 0.00004F, .strain = 1.0F},
        {.pitch = {0.00125F, 0.00095F}, .irregularity = {1.0F, 1.0F}, .turn = 0.3F, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.7F, .taper = 0.35F, .depth = 0.00003F, .depth_spread = 0.45F, .width = 0.00016F, .fullness = 0.9F, .rounding = 0.00002F}},
    .follicles = {{.pitch = {0.00024F, 0.00018F}, .irregularity = 0.5F, .stagger = 0.5F, .members = 1U, .share = 0.95F, .radius = 0.000032F, .radius_spread = 0.3F, .slant = 1.6F, .depth = 0.00003F}},
    .sueding = material_sueding_nubuck,
    .heading = 0.2F,
    .drift = 0.006F,
    .region = 0.12F,
    .looseness = 1.0F,
    .looseness_spread = 0.2F,
    .uptake = 0.6F,
    .tone = 0.06F,
    .seed = 37U
};
