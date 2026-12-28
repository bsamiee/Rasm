#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_star_forks = 4, material_star_radials = 128 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_blow {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place it landed, from the middle of the piece where the surface is laid in pieces");
    uint32_t radials PARAMETER(parameter_unit_one, 0, material_star_radials, "Cracks that run out from it, more for a faster blow and a thicker plate") USUAL(3U, 40U);
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Median length of those cracks, 0 for cracks that run to the edge") USUAL(0.0F, 0.5F);
} material_blow;

typedef struct material_star {
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a crack from its place over the distance to the next, and of its length from the median") USUAL(0.3F, 0.9F);
    float straying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Wander of a radial crack over the room its neighbors leave it") USUAL(0.0F, 0.6F);
    uint32_t forks PARAMETER(parameter_unit_one, 0, material_star_forks, "Times a radial crack can fork on its way out");
    float forking PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between neighbors at which a crack forks, 0 for none") USUAL(0.02F, 0.3F);
    float fork_angle PARAMETER(parameter_unit_radian, 0.0F, 1.2F, "Angle a branch leaves its crack at") USUAL(0.35F, 0.8F);
    float first PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Radius of the innermost concentric crack") USUAL(0.003F, 0.05F);
    float growth PARAMETER(parameter_unit_one, 1.05F, 10.0F, "Radius of each concentric crack over the one inside it") USUAL(1.3F, 2.2F);
    float concentric PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the shards beside the blow a concentric crack crosses") USUAL(0.2F, 0.9F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Distance over which concentric cracks and loose shards thin out by 2.72") USUAL(0.03F, 1.0F);
    float chord PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Concentric cracks run round at 0 and straight from one radial crack to the next at 1");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return metal::min(first, reach) > 0.0F && growth > 1.0F; }

    auto at(const material_blow blow, const uint key, const Surface_location place) const -> struct Crack_star;
    auto parted(const material_blow blow, const uint key, const Surface_location place, const float2 origin) const -> bool;
    auto kinked(const uint crack, const Dual<2> octave) const -> Dual<2>;
    auto seated(const material_blow blow, const uint key, const int index) const -> struct Radial_crack;
    auto crossing(const uint sector, const int band) const -> struct Concentric_crack;

    template <uint Cuts = 4U, typename State, typename Step>
    auto outlined(const material_blow blow, const uint key, const int index, const int band, const float extent, const State start, const Step step) const -> State;
#endif
} material_star;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"

struct Radial_crack {
    Dual<2> turn;
    float line;
    float from;
    float closing;
    uint key;

    auto left(const Dual<2> radius) const -> Dual<2> { return saturate(1.0F - (radius - from) * closing); }

    auto open(const float radius) const -> bool { return radius >= from && (radius - from) * closing < 1.0F; }
};

struct Concentric_crack {
    float order;
    float radius;
    bool stands;
};

struct Crack_sector {
    Radial_crack low;
    Radial_crack high;
    uint key;
};

struct Crack_star {
    Crack_sector sector;
    Dual<2> radius;
    Dual<2> level;
    Dual<2> octave;
    Dual<2> low;
    Dual<2> high;
    Dual<2> inner = INFINITY;
    Dual<2> outer = INFINITY;
    Dual<2> free;
    float2 hub;
    float2 breadth;
    float fading;
    int index;
    uint shard;

    auto parts() const -> bool { return sector.low.open(radius.value) && sector.high.open(radius.value); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RADIAL_CRACKS]

inline auto material_star::kinked(const uint crack, const Dual<2> octave) const -> Dual<2> {
    return fold(Steps<3U>(), Dual<2>(), [&](const uint level, const Dual<2> held) {
        const float size = metal::exp2(-float(level));
        const Dual<2> run = octave * (1.0F / size);
        const float whole = metal::floor(run.value);
        const auto knot = [&](const float place) { return 2.0F * unit_draws(pcg(uint3(crack, level, as_type<uint>(int(place))))).x - 1.0F; };
        const float start = knot(whole);
        return held + ((run - whole) * (knot(whole + 1.0F) - start) + start) * (0.5F * size);
    });
}

inline auto material_star::seated(const material_blow blow, const uint key, const int index) const -> Radial_crack {
    const float count = float(blow.radials);
    const int around = index - int(blow.radials) * int(metal::floor(float(index) / count));
    const uint4 words = pcg(uint4(key, uint(around), 1U, 0U));
    const float2 draw = unit_draws(words).xy;
    const float line = (float(index) + unevenness * (draw.x - 0.5F)) / count;
    return {line, line, 0.0F, blow.length > 0.0F ? 1.0F / (blow.length * lognormal(unevenness, normal_quantile(draw.y))) : 0.0F, words.w};
}

inline auto material_star::crossing(const uint sector, const int band) const -> Concentric_crack {
    const float offset = unit_draws(uint2(sector)).x;
    const float2 draw = unit_draws(pcg(uint3(sector, as_type<uint>(band), 4U))).xy;
    const float order = float(band) + unevenness * (draw.x - 0.5F);
    const float distance = first * metal::powr(growth, metal::max(order - offset, 0.0F));
    return {order, distance, order > offset && draw.y < concentric * metal::exp(-distance / reach)};
}

inline auto material_star::at(const material_blow blow, const uint key, const Surface_location place) const -> Crack_star {
    constexpr uint bands = 32U;
    constexpr float2 parting(0.3F, 0.45F);
    const material_blow whole_blow = with<&material_blow::radials>(blow, metal::max(blow.radials, 1U));
    const float count = float(whole_blow.radials);
    const Strand_guide polar = round_guide(place, float2(blow.center));
    const Dual<2> turn = polar.along;
    const Dual<2> radius = polar.across;
    const float interval = metal::log(growth);
    const auto octaves = [&](const Dual<2> distance) { return log(max(distance, first) / first) / interval; };
    const Dual<2> octave = octaves(radius);

    const auto radial = [&](const int index) {
        const Radial_crack crack = seated(whole_blow, key, index);
        return with<&Radial_crack::turn>(crack, kinked(crack.key, octave) * (0.5F * straying * (1.0F - unevenness) / count) + crack.line);
    };
    const int whole = int(metal::floor(turn.value * count));
    const Radial_crack near = radial(whole);
    const Radial_crack next = radial(whole + 1);
    const bool before = near.turn.value > turn.value;
    const bool after = next.turn.value <= turn.value;
    const Radial_crack other = before || after ? radial(before ? whole - 1 : whole + 2) : next;
    const int index = whole - int(before) + int(after);
    const Radial_crack low = before ? other : after ? next : near;
    const Radial_crack high = before ? near : after ? other : next;
    const Crack_sector undivided{low, high, branch(low.key, 2U)};

    const float apart = forking * count / math_tau;
    const float climb = metal::tan(fork_angle);
    const Crack_sector sector = fold(Steps<material_star_forks>(apart > 0.0F ? forks : 0U), undivided, [&](const uint level, const Crack_sector held) {
        const Dual<2> gap = held.high.turn - held.low.turn;
        const auto forked = [&](const Radial_crack parent, const float hand) {
            const uint4 words = pcg(uint4(parent.key, level, 3U, 0U));
            const float4 draw = unit_draws(words);
            const float from = apart * metal::exp2(float(level) + draw.x - 0.5F);
            const auto branched = [&] {
                const float share = metal::mix(parting.x, parting.y, draw.z);
                const Dual<2> room = max(gap * radius * (math_tau * share), finest_relief);
                const Dual<2> away = (1.0F - exp((radius - from) * -climb / room)) * gap * (share * hand);
                const float closing = blow.length > 0.0F ? 1.0F / (blow.length * lognormal(unevenness, normal_quantile(draw.w))) : 0.0F;
                return Radial_crack{parent.turn + away, parent.line, from, closing, words.w};
            };
            return (draw.y < 0.5F) == (hand > 0.0F) && radius.value > from && parent.open(from) ? branched() : parent;
        };
        const Radial_crack left = forked(held.low, 1.0F);
        const Radial_crack right = forked(held.high, -1.0F);
        return turn.value < left.turn.value     ? Crack_sector{held.low, left, branch(left.key, 2U)}
               : turn.value >= right.turn.value ? Crack_sector{right, held.high, branch(right.key, 2U)}
                                                : Crack_sector{left, right, held.key};
    });

    const float middle = 0.5F * (low.line + high.line);
    const Dual<2> level = blow.radials > 2U ? radius * mix(Dual<2>(1.0F), max(cospi((turn - middle) * 2.0F), 0.5F), chord) : radius;
    const Dual<2> run = octaves(level) + unit_draws(uint2(sector.key)).x;
    const auto concentric_at = [&](const int band) { return crossing(sector.key, band); };

    const int step = int(metal::floor(run.value));
    const int band = step - int(concentric_at(step).order > run.value) + int(concentric_at(step + 1).order <= run.value);
    const int bed = fold(Steps<bands>(), band, [](const uint, const int held) { return held - 1; }, [&](const int held) { return held > 0 && !concentric_at(held).stands; });
    const Concentric_crack inside = concentric_at(band);
    const Concentric_crack outside = concentric_at(band + 1);
    const auto distance = [&](const Dual<2> bands_away) { return bands_away * level * interval; };
    const auto metric = [&](const Dual<2> gap) { return gap * safe_div(1.0F, metal::length(metric_slope(place, gap.without_unresolved_variance()).xy), 1.0F); };
    const Dual<2> arc = radius * math_tau;
    const Dual<2> free = sector.low.left(radius) * sector.high.left(radius);
    const float hub = concentric_at(bed).radius * metal::sqrt(growth);
    return {
        .sector = sector,
        .radius = radius,
        .level = level,
        .octave = octave,
        .low = metric((turn - sector.low.turn) * arc),
        .high = metric((sector.high.turn - turn) * arc),
        .inner = inside.stands ? distance(run - inside.order) : Dual<2>(INFINITY),
        .outer = outside.stands ? distance(outside.order - run) : Dual<2>(INFINITY),
        .free = free,
        .hub = float2(blow.center) + hub * bearing(math_tau * middle),
        .breadth = float2((sector.high.turn.value - sector.low.turn.value) * arc.value, level.value * interval),
        .fading = metal::exp(-hub / reach),
        .index = index,
        .shard = branch(sector.key, as_type<uint>(metal::max(bed, 0)))
    };
}

// --- [OUTLINES]

template <uint Cuts, typename State, typename Step>
inline auto material_star::outlined(const material_blow blow, const uint key, const int index, const int band, const float extent, const State start, const Step step) const -> State {
    constexpr uint bands = 32U;
    const Radial_crack low = seated(blow, key, index);
    const Radial_crack high = seated(blow, key, index + 1);
    const uint sector = branch(low.key, 2U);
    const float middle = 0.5F * (low.line + high.line);
    const auto shut = [&](const int held) { return !crossing(sector, held).stands && crossing(sector, held).radius < extent; };
    const int last = fold(Steps<bands>(), band + 1, [](const uint, const int held) { return held + 1; }, shut);
    const float2 span(band > 0 ? crossing(sector, band).radius : 0.0F, metal::min(crossing(sector, last).radius, extent));
    return fold(Steps<2U * Cuts>(), start, [&](const uint corner, const State held) {
        const bool outward = corner < Cuts;
        const Radial_crack crack = outward ? low : high;
        const float level = metal::mix(span.x, span.y, float(outward ? corner : 2U * Cuts - 1U - corner) / float(Cuts - 1U));
        const float distance = level / (blow.radials > 2U ? metal::mix(1.0F, metal::max(metal::cospi(2.0F * (crack.line - middle)), 0.5F), chord) : 1.0F);
        const float octave = metal::log(metal::max(distance, first) / first) / metal::log(growth);
        const float turn = crack.line + kinked(crack.key, octave).value * (0.5F * straying * (1.0F - unevenness) / float(blow.radials));
        return step(held, corner, float2(blow.center) + distance * bearing(math_tau * turn));
    });
}

// --- [ORDER_OF_BREAKAGE]

inline auto material_star::parted(const material_blow blow, const uint key, const Surface_location place, const float2 origin) const -> bool {
    const Crack_star here = this->at(blow, key, place);
    const Crack_star there = this->at(blow, key, {float3(origin, 0.0F), float3(0.0F), float3(0.0F)});
    const float2 from = origin - float2(blow.center);
    const float2 to = place.point.xy - float2(blow.center);
    const auto crossed = [&](const Radial_crack crack) {
        const float2 heading = bearing(math_tau * crack.turn.value);
        const float2 sides(wedge(heading, from), wedge(heading, to));
        const float distance = metal::dot(metal::mix(from, to, safe_div(sides.x, sides.x - sides.y)), heading);
        return sides.x * sides.y < 0.0F && distance > 0.0F && crack.open(distance);
    };
    const auto beyond = [&] {
        const bool ahead = wedge(from, to) > 0.0F;
        const int apart = ahead ? here.index - there.index : there.index - here.index;
        const int first_crack = (ahead ? there.index : here.index) + 1;
        const uint between = uint(apart - int(blow.radials) * int(metal::floor(float(apart) / float(blow.radials))));
        return fold(
            Steps<material_star_radials>(between),
            crossed(ahead ? here.sector.low : here.sector.high),
            [&](const uint step, const bool) { return crossed(seated(blow, key, first_crack + int(step))); },
            [](const bool met) { return !met; });
    };
    return blow.radials > 0U && (here.sector.key == there.sector.key ? here.shard != there.shard : beyond());
}

#endif
