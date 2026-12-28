#pragma once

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
    float arc PARAMETER(parameter_unit_radian, 0.0F, 6.2832F, "Turn about the blow over which a concentric crack runs on before it ends, 0 for one cracked anew in each shard") USUAL(0.8F, 3.0F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Radius such a crack gains or loses over a whole turn, over its radius") USUAL(0.2F, 1.5F);
    float stepping PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Median step it takes where it meets a radial crack, over its radius, one in ten reaching six times that") USUAL(0.01F, 0.05F);
#ifdef __METAL_VERSION__
    auto active() const -> bool { return metal::min(first, reach) > 0.0F && growth > 1.0F; }

    auto at(const material_blow blow, const uint key, const Surface_location place) const -> struct Crack_star;
    auto separates(const material_blow blow, const uint key, const float2 first_place, const float2 second_place) const -> bool;

    auto shards(const material_blow blow, const float extent) const -> uint;
    auto address(const material_blow blow, const uint index) const -> struct Shard_address;
    auto shard(const material_blow blow, const uint key, const struct Shard_address address, const float2 half_extent = INFINITY) const -> struct Shard;

    template <uint Cuts = 4U, typename State, typename Step>
    auto outlined(const material_blow blow, const uint key, const struct Shard_address address, const float extent, const State start, const Step step) const -> State;

    auto octaves(const Dual<2> distance) const -> Dual<2>;
    auto facing(const material_blow blow, const Dual<2> aside) const -> Dual<2>;
    auto radial(const material_blow blow, const uint key, const int index, const Dual<2> octave) const -> struct Radial_crack;
    auto kinked(const uint crack, const Dual<2> octave) const -> Dual<2>;
    auto offset(const thread struct Crack_sector& sector) const -> float;
    auto passing(const thread struct Crack_sector& sector, const uint ring) const -> struct Ring_run;
    auto crossing(const thread struct Crack_sector& sector, const int band) const -> struct Concentric_crack;
    auto standing(const thread struct Crack_sector& sector, const int band, const int way) const -> int;
    auto addressed(const material_blow blow, const uint key, const struct Shard_address address, const float distance) const -> struct Crack_sector;

    template <typename Side>
    auto divided(const material_blow blow, const struct Crack_sector whole, const Dual<2> radius, const Side side) const -> struct Crack_sector;
#endif
} material_star;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/guides.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"

// --- [CRACKS]

struct Radial_crack {
    Dual<2> turn;
    float line;
    float from;
    float closing;
    uint key;

    auto left(const Dual<2> radius) const -> Dual<2> { return saturate(1.0F - (radius - from) * closing); }

    auto open(const float radius) const -> bool { return radius >= from && (radius - from) * closing < 1.0F; }

    auto end() const -> float { return from + safe_div(1.0F, closing, float(INFINITY)); }
};

struct Forked_crack {
    Radial_crack crack;
    bool stands;
    bool reached;
};

struct Ring_run {
    uint key;
    float place MEANING("Turns from its middle");
};

struct Concentric_crack {
    float order;
    float radius;
    bool stands;
};

// --- [SHARDS]

enum class Fork_side : uint { between, low, high };

struct Shard_address {
    int index MEANING("Radial crack on its low side before any fork");
    uint path MEANING("Side it takes at each fork, 2 bits for each from the first one out");
    int band MEANING("Concentric crack on its near side, 0 for none");

    auto side(const uint fork) const -> Fork_side { return Fork_side((path >> (2U * fork)) & 3U); }
};

struct Crack_sector {
    Radial_crack low;
    Radial_crack high;
    uint key;
    uint star MEANING("Key of the blow, which concentric cracks share around it");
    float middle MEANING("Turn halfway between the cracks before any fork");
    float apex MEANING("Meters from the blow to the fork it opens at");
    uint path;
    bool stands MEANING("Every fork its path takes is there");

    static auto between(const thread Radial_crack& low, const thread Radial_crack& high, const uint star) -> Crack_sector {
        return {low, high, branch(low.key, 2U), star, 0.5F * (low.line + high.line), 0.0F, 0U, true};
    }
};

struct Shard {
    float2 span MEANING("Meters from the blow to its near and far side");
    float2 middle;
    metal::float2x2 sides MEANING("Its length away from the blow, then its breadth");
    bool stands;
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
    float2 breadth;
    Shard_address address;
    uint shard;

    auto parts() const -> bool { return sector.low.open(radius.value) && sector.high.open(radius.value); }

    auto radial() const -> Dual<2> {
        const Dual<2> none = INFINITY;
        return min(sector.low.open(radius.value) ? low : none, sector.high.open(radius.value) ? high : none);
    }

    auto wall() const -> Dual<2> { return min(radial(), min(inner, outer)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RADIAL_CRACKS]

inline auto material_star::octaves(const Dual<2> distance) const -> Dual<2> { return log(max(distance, first) / first) / metal::log(growth); }

inline auto material_star::facing(const material_blow blow, const Dual<2> aside) const -> Dual<2> {
    return blow.radials > 2U ? mix(Dual<2>(1.0F), max(cospi(aside * 2.0F), 0.5F), chord) : Dual<2>(1.0F);
}

inline auto material_star::kinked(const uint crack, const Dual<2> octave) const -> Dual<2> {
    return fold(Steps<3U>(), Dual<2>(), [&](const uint level, const Dual<2> held) {
        const float size = metal::exp2(-float(level));
        const Dual<2> run = octave * (1.0F / size);
        const float whole = metal::floor(run.value);
        const auto knot = [&](const float place) { return 2.0F * unit_draws(crack, level, as_type<uint>(int(place))).x - 1.0F; };
        const float start = knot(whole);
        return held + ((run - whole) * (knot(whole + 1.0F) - start) + start) * (0.5F * size);
    });
}

inline auto material_star::radial(const material_blow blow, const uint key, const int index, const Dual<2> octave) const -> Radial_crack {
    const float count = float(blow.radials);
    const int around = index - int(blow.radials) * int(metal::floor(float(index) / count));
    const uint4 words = pcg(uint4(key, uint(around), 1U, 0U));
    const float2 draw = unit_draws(words).xy;
    const float line = (float(index) + unevenness * (draw.x - 0.5F)) / count;
    const Dual<2> strayed = kinked(words.w, octave) * (0.5F * straying * (1.0F - unevenness) / count);
    return {strayed + line, line, 0.0F, blow.length > 0.0F ? 1.0F / (blow.length * lognormal(unevenness, normal_quantile(draw.y))) : 0.0F, words.w};
}

template <typename Side>
[[gnu::always_inline]] inline auto material_star::divided(const material_blow blow, const Crack_sector whole, const Dual<2> radius, const Side side) const -> Crack_sector {
    constexpr float2 parting(0.3F, 0.45F);
    const float apart = forking * float(blow.radials) / math_tau;
    const float climb = metal::tan(fork_angle);
    return fold(Steps<material_star_forks>(apart > 0.0F ? forks : 0U), whole, [&](const uint level, const Crack_sector held) {
        const Dual<2> gap = held.high.turn - held.low.turn;
        const auto forked = [&](const Radial_crack parent, const float hand) {
            const uint4 words = pcg(uint4(parent.key, level, 3U, 0U));
            const float4 draw = unit_draws(words);
            const float from = apart * metal::exp2(float(level) + draw.x - 0.5F);
            const bool stands = (draw.y < 0.5F) == (hand > 0.0F) && parent.open(from);
            const bool reached = stands && radius.value > from;
            const auto away = [&] {
                const float share = metal::mix(parting.x, parting.y, draw.z);
                const Dual<2> room = max(gap * radius * (math_tau * share), finest_relief);
                return -expm1((radius - from) * -climb / room) * gap * (share * hand);
            };
            const float closing = blow.length > 0.0F ? 1.0F / (blow.length * lognormal(unevenness, normal_quantile(draw.w))) : 0.0F;
            return Forked_crack{{reached ? parent.turn + away() : parent.turn, parent.line, from, closing, words.w}, stands, reached};
        };
        const Forked_crack left = forked(held.low, 1.0F);
        const Forked_crack right = forked(held.high, -1.0F);
        const Fork_side taken = side(level, left, right);
        const uint path = held.path | uint(taken) << (2U * level);
        const auto beside = [&](const Radial_crack low, const Radial_crack high, const Forked_crack branched) {
            return Crack_sector{low, high, branch(branched.crack.key, 2U), held.star, held.middle, metal::max(held.apex, branched.crack.from), path, held.stands && branched.stands};
        };
        const auto opened = [&]() -> Crack_sector {
            switch (taken) {
            case Fork_side::between:
                return with<&Crack_sector::low, &Crack_sector::high>(held, left.reached ? left.crack : held.low, right.reached ? right.crack : held.high);
            case Fork_side::low:
                return beside(held.low, left.crack, left);
            case Fork_side::high:
                return beside(right.crack, held.high, right);
            }
        };
        return opened();
    });
}

// --- [CONCENTRIC_CRACKS]

inline auto material_star::offset(const thread Crack_sector& sector) const -> float { return unit_draws(arc > 0.0F ? sector.star : sector.key, 5U).x; }

inline auto material_star::passing(const thread Crack_sector& sector, const uint ring) const -> Ring_run {
    constexpr float uneven_ends = 0.8F;
    const float count = metal::max(metal::rint(math_tau / arc), 1.0F);
    const float at = (sector.middle + unit_draws(ring, 6U).x) * count;
    const auto wrapped = [&](const float index) { return uint(index - count * metal::floor(index / count)); };
    const auto end = [&](const float index) { return index + uneven_ends * (unit_draws(ring, wrapped(index), 7U).x - 0.5F); };
    const float whole = metal::floor(at);
    const float index = whole - float(at < end(whole)) + float(at >= end(whole + 1.0F));
    return {branch(ring, wrapped(index)), (at - 0.5F * (end(index) + end(index + 1.0F))) / count};
}

inline auto material_star::crossing(const thread Crack_sector& sector, const int band) const -> Concentric_crack {
    const uint row = as_type<uint>(band);
    const Ring_run run = arc > 0.0F ? passing(sector, branch(sector.star, row)) : Ring_run{branch(sector.key, row), 0.0F};
    const float3 draw = unit_draws(run.key, 4U).xyz;
    const float turned = metal::copysign(metal::log(1.0F + drift), draw.z - 0.5F) * run.place;
    const float stepped = 0.5F * stepping * metal::tan(M_PI_F * (unit_draws(sector.key, row, 4U).x - 0.5F));
    const float strayed = unevenness * (draw.x - 0.5F) + (turned + stepped) / metal::log(growth);
    const float order = float(band) + strayed * metal::rsqrt(1.0F + 4.0F * strayed * strayed);
    const float shift = offset(sector);
    const float distance = first * metal::powr(growth, metal::max(order - shift, 0.0F));
    return {order, distance, order > shift && draw.y < concentric * metal::exp(-distance / reach)};
}

inline auto material_star::standing(const thread Crack_sector& sector, const int band, const int way) const -> int {
    constexpr uint farthest = 32U;
    return fold(Steps<farthest>(), band, [&](const uint, const int held) { return held + way; }, [&](const int held) { return held > 0 && !crossing(sector, held).stands; });
}

// --- [CRACKS_AT_A_PLACE]

[[gnu::always_inline]] inline auto material_star::at(const material_blow blow, const uint key, const Surface_location place) const -> Crack_star {
    const material_blow around = with<&material_blow::radials>(blow, metal::max(blow.radials, 1U));
    const float count = float(around.radials);
    const Strand_guide polar = round_guide(place, float2(blow.center));
    const Dual<2> turn = polar.along;
    const Dual<2> radius = polar.across;
    const Dual<2> octave = octaves(radius);

    const int whole = int(metal::floor(turn.value * count));
    const Radial_crack near = radial(around, key, whole, octave);
    const Radial_crack next = radial(around, key, whole + 1, octave);
    const bool before = near.turn.value > turn.value;
    const bool after = next.turn.value <= turn.value;
    const Radial_crack other = before || after ? radial(around, key, before ? whole - 1 : whole + 2, octave) : next;
    const Radial_crack low = before ? other : after ? next : near;
    const Radial_crack high = before ? near : after ? other : next;
    const Crack_sector sector = divided(around, Crack_sector::between(low, high, key), radius, [&](const uint, const Forked_crack left, const Forked_crack right) {
        return left.reached && turn.value < left.crack.turn.value ? Fork_side::low : right.reached && turn.value >= right.crack.turn.value ? Fork_side::high : Fork_side::between;
    });

    const float interval = metal::log(growth);
    const Dual<2> level = radius * facing(blow, turn - sector.middle);
    const Dual<2> run = octaves(level) + offset(sector);
    const int step = int(metal::floor(run.value));
    const int band = step - int(crossing(sector, step).order > run.value) + int(crossing(sector, step + 1).order <= run.value);
    const Concentric_crack inside = crossing(sector, band);
    const Concentric_crack outside = crossing(sector, band + 1);
    const int bed = metal::max(standing(sector, band, -1), 0);
    const auto beyond = [&](const Dual<2> bands_away) { return bands_away * level * interval; };
    const auto beside = [&](const Dual<2> gap, const Radial_crack crack) {
        const float swerve = math_tau * radius.value * safe_div(metal::dot(crack.turn.slope, radius.slope), metal::length_squared(radius.slope));
        return gap * radius * (math_tau * metal::rsqrt(1.0F + swerve * swerve));
    };
    return {
        .sector = sector,
        .radius = radius,
        .level = level,
        .octave = octave,
        .low = beside(turn - sector.low.turn, sector.low),
        .high = beside(sector.high.turn - turn, sector.high),
        .inner = inside.stands ? beyond(run - inside.order) : Dual<2>(INFINITY),
        .outer = outside.stands ? beyond(outside.order - run) : Dual<2>(INFINITY),
        .free = sector.low.left(radius) * sector.high.left(radius),
        .breadth = float2((sector.high.turn.value - sector.low.turn.value) * math_tau * radius.value, level.value * interval),
        .address = {whole - int(before) + int(after), sector.path, bed},
        .shard = branch(sector.key, as_type<uint>(bed))
    };
}

inline auto material_star::separates(const material_blow blow, const uint key, const float2 first_place, const float2 second_place) const -> bool {
    const auto found = [&](const float2 place) { return this->at(blow, key, {float3(place, 0.0F), float3(0.0F), float3(0.0F)}); };
    const Crack_star start = found(first_place);
    const Crack_star end = found(second_place);
    const float2 from = first_place - float2(blow.center);
    const float2 to = second_place - float2(blow.center);
    const bool ahead = wedge(from, to) > 0.0F;
    const auto crossed = [&](const Radial_crack crack) {
        const float2 heading = bearing(math_tau * crack.turn.value);
        const float2 sides(wedge(heading, from), wedge(heading, to));
        const float distance = metal::dot(metal::mix(from, to, safe_div(sides.x, sides.x - sides.y)), heading);
        return sides.x * sides.y < 0.0F && distance > 0.0F && crack.open(distance);
    };
    const auto beyond = [&] {
        const int apart = ahead ? end.address.index - start.address.index : start.address.index - end.address.index;
        const int nearest = (ahead ? start.address.index : end.address.index) + 1;
        const uint between = uint(apart - int(blow.radials) * int(metal::floor(float(apart) / float(blow.radials))));
        return fold(
            Steps<material_star_radials>(between),
            crossed(ahead ? start.sector.high : start.sector.low) || crossed(ahead ? end.sector.low : end.sector.high),
            [&](const uint step, const bool) { return crossed(radial(blow, key, nearest + int(step), Dual<2>())); },
            [](const bool met) { return !met; });
    };
    return blow.radials > 0U && (start.sector.key == end.sector.key ? start.shard != end.shard : beyond());
}

// --- [PIECES]

inline auto material_star::shards(const material_blow blow, const float extent) const -> uint {
    const auto paths = fold(Steps<material_star_forks>(forking > 0.0F ? forks : 0U), 1U, [](const uint, const uint held) { return 3U * held; });
    return blow.radials * paths * uint(metal::ceil(octaves(extent).value) + 2.0F);
}

inline auto material_star::address(const material_blow blow, const uint index) const -> Shard_address {
    const uint around = metal::max(blow.radials, 1U);
    const Shard_address opened{int(index % around), 0U, int(index / around)};
    return fold(Steps<material_star_forks>(forking > 0.0F ? forks : 0U), opened, [](const uint fork, const Shard_address held) {
        const uint left = uint(held.band);
        return Shard_address{held.index, held.path | (left % 3U) << (2U * fork), int(left / 3U)};
    });
}

[[gnu::always_inline]] inline auto material_star::addressed(const material_blow blow, const uint key, const Shard_address address, const float distance) const -> Crack_sector {
    const Dual<2> octave = octaves(distance);
    const Radial_crack low = radial(blow, key, address.index, octave);
    const Radial_crack high = radial(blow, key, address.index + 1, octave);
    return divided(blow, Crack_sector::between(low, high, key), distance, [&](const uint fork, const Forked_crack, const Forked_crack) { return address.side(fork); });
}

inline auto material_star::shard(const material_blow blow, const uint key, const Shard_address address, const float2 half_extent) const -> Shard {
    const Crack_sector opened = addressed(blow, key, address, 0.0F);
    const Concentric_crack inside = crossing(opened, address.band);
    const Concentric_crack outside = crossing(opened, standing(opened, address.band + 1, 1));
    const float near = metal::max(opened.apex, address.band > 0 ? inside.radius : 0.0F);
    const float far = metal::min3(outside.stands ? outside.radius : float(INFINITY), opened.low.end(), opened.high.end());
    const float usual = metal::max(near, first) * growth;
    const auto heading_at = [&](const float distance) {
        const Crack_sector held = addressed(blow, key, address, distance);
        return 0.5F * float2(held.low.turn.value + held.high.turn.value, held.high.turn.value - held.low.turn.value);
    };
    const float2 outward = bearing(math_tau * heading_at(metal::min(far, usual)).x);
    const float2 room = safe_div(half_extent - metal::sign(outward) * float2(blow.center), metal::abs(outward), float2(INFINITY));
    const float border = metal::max(metal::min(room.x, room.y), near);
    const float shown = metal::min(far, metal::isfinite(border) ? border : usual);
    const float distance = 0.5F * (near + shown);
    const float2 turned = heading_at(distance);
    const float2 heading = bearing(math_tau * turned.x);
    const float breadth = 2.0F * distance * metal::sinpi(metal::min(2.0F * turned.y, 0.5F));
    return {
        float2(near, far),
        float2(blow.center) + distance * heading,
        metal::float2x2((shown - near) * heading, breadth * float2(-heading.y, heading.x)),
        opened.stands && (address.band == 0 || inside.stands) && far > near && opened.low.open(near) && opened.high.open(near)
    };
}

template <uint Cuts, typename State, typename Step>
inline auto material_star::outlined(const material_blow blow, const uint key, const Shard_address address, const float extent, const State start, const Step step) const -> State {
    const Shard held = shard(blow, key, address);
    const float far = metal::min(held.span.y, extent);
    const auto corner = [&](const uint index) {
        const bool outward = index < Cuts;
        const float share = float(outward ? index : 2U * Cuts - 1U - index) / float(Cuts - 1U);
        const float level = metal::mix(held.span.x, far, share);
        const auto aside = [&](const float distance) {
            const Crack_sector sector = addressed(blow, key, address, distance);
            return float2((outward ? sector.low : sector.high).turn.value, sector.middle);
        };
        const float2 straight = aside(level);
        const float distance = level / facing(blow, straight.x - straight.y).value;
        return float2(blow.center) + distance * bearing(math_tau * aside(distance).x);
    };
    return held.stands && far > held.span.x ? fold(Steps<2U * Cuts>(), start, [&](const uint index, const State state) { return step(state, index, corner(index)); }) : start;
}

#endif
