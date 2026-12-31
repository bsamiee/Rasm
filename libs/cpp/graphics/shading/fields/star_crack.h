#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"

#include "repeats.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { field_star_crack_forks = 4, field_star_crack_radials = 128 };

CONSTANT float field_star_crack_widest = 0.45F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) field_star_crack {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place of the blow, from the middle of the piece where the surface is laid in pieces");
    uint32_t radials PARAMETER(parameter_unit_one, 0, field_star_crack_radials, "Cracks that run out from it, more for a faster blow and a thicker plate") USUAL(3U, 40U);
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Median length of those cracks, 0 for cracks that run to the edge") USUAL(0.0F, 0.5F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a crack from its place over the distance to the next, and of its length from the median") USUAL(0.3F, 0.9F);
    float straying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Wander of a radial crack over the room its neighbors leave it") USUAL(0.0F, 0.6F);
    uint32_t forks PARAMETER(parameter_unit_one, 0, field_star_crack_forks, "Times a radial crack can fork on its way out");
    float forking PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between neighbors at which a crack forks, 0 for none") USUAL(0.02F, 0.3F);
    float fork_angle PARAMETER(
        parameter_unit_radian, 0.0F, 2.4F, "Angle between the two arms of a fork, 0.57 where a blow bent the plate and wider the more evenly it was strained, 1.94 in a toughened one")
        USUAL(0.35F, 1.95F);
    float first PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Radius of the innermost concentric crack") USUAL(0.003F, 0.05F);
    float growth PARAMETER(parameter_unit_one, 1.05F, 10.0F, "Radius of each concentric crack over the one inside it") USUAL(1.3F, 2.2F);
    float concentric PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the shards beside the blow a concentric crack crosses") USUAL(0.2F, 0.9F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Distance over which concentric cracks and loose shards thin out by 2.72") USUAL(0.03F, 1.0F);
    float chord PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Concentric cracks run round at 0 and straight from one radial crack to the next at 1");
    float arc PARAMETER(parameter_unit_radian, 0.0F, 6.2832F, "Turn about the blow over which a concentric crack runs on before it ends, 0 for one cracked anew in each shard") USUAL(0.8F, 3.0F);
    float drift PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Radius such a crack gains or loses over a whole turn, over that of the innermost one, so it runs steeper the nearer the blow it lies")
        USUAL(0.5F, 2.5F);
    float stepping PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Median step it takes where it meets a radial crack, over its radius, one in ten reaching six times that") USUAL(0.01F, 0.05F);
#ifdef __METAL_VERSION__
    auto active() const -> bool { return metal::min(first, reach) > 0.0F && growth > 1.0F; }

    auto at(const uint key, const Surface_location place) const -> struct Crack_place;
    auto separates(const uint key, const float2 first_place, const float2 second_place) const -> bool;

    auto kinked(const uint crack, const Dual<2> octave) const -> Dual<2> {
        return fold(Steps<3U>(), Dual<2>(), [&](const uint level, const Dual<2> held) {
            const float size = metal::exp2(-float(level));
            const Dual<2> run = octave * (1.0F / size);
            const float whole = metal::floor(run.value);
            const auto knot = [&](const float place) { return 2.0F * unit_draws(crack, level, as_type<uint>(int(place))).x - 1.0F; };
            const float start = knot(whole);
            return held + ((run - whole) * (knot(whole + 1.0F) - start) + start) * (0.5F * size);
        });
    }

    auto shard(const uint key, const struct Shard_address address, const float2 half_extent = INFINITY) const -> struct Shard;
    auto piece(const uint key, const uint index) const -> struct Shard_piece;

private:
    template <typename Index, typename Item, typename Key>
    [[gnu::always_inline]] static auto bracketed(const Index whole, const float value, const Item item, const Key key) {
        struct Span {
            Index index;
            decltype(item(whole)) low;
            decltype(item(whole)) high;
        };

        const auto near = item(whole);
        const auto next = item(whole + Index(1));
        const bool before = key(near) > value;
        const bool after = key(next) <= value;
        const auto other = before || after ? item(before ? whole - Index(1) : whole + Index(2)) : next;
        return Span{whole - Index(before) + Index(after), before ? other : after ? next : near, before ? near : after ? other : next};
    }

    auto radial_count() const -> uint { return metal::max(radials, 1U); }

    auto octaves(const Dual<2> distance) const -> Dual<2> { return log(max(distance, first) / first) / metal::log(growth); }

    auto facing(const Dual<2> aside) const -> Dual<2> { return radials > 2U ? mix(Dual<2>(1.0F), max(cospi(aside * 2.0F), 0.5F), chord) : Dual<2>(1.0F); }

    auto closing(const float draw) const -> float { return length > 0.0F ? 1.0F / (length * lognormal(unevenness, normal_quantile(draw))) : 0.0F; }

    auto radial(const uint key, const int index, const Dual<2> octave) const -> struct Radial_crack;
    auto offset(const struct Crack_sector& sector) const -> float;
    auto crossing(const struct Crack_sector& sector, const int band) const -> struct Concentric_crack;
    auto standing(const struct Crack_sector& sector, const int band, const int way) const -> int;
    auto addressed(const uint key, const struct Shard_address address, const float distance) const -> struct Crack_sector;

    template <typename Side>
    auto divided(const struct Crack_sector whole, const Dual<2> radius, const Side side) const -> struct Crack_sector;

public:
#endif
} field_star_crack;

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Widest opening two neighboring cracks can leave between them, over that of even ones") static inline float field_star_crack_opening(const field_star_crack* _Nonnull star) {
    return 1.25F + 0.75F * (star->unevenness + star->straying * (1.0F - star->unevenness));
}

MEANING("Pieces the shards fall into out to a distance from the blow, counting those that never came") static inline uint32_t field_star_crack_pieces(
    const field_star_crack* _Nonnull star, const float extent) {
    const uint32_t radials = star->radials > 0U ? star->radials : 1U;
    const float widest = 0.5F * math_tau * __builtin_fminf(field_star_crack_opening(star) / STATIC_CAST(float, radials), field_star_crack_widest);
    const float bands = __builtin_logf(__builtin_fmaxf(extent / (__builtin_cosf(widest) * star->first), 1.0F)) / __builtin_logf(star->growth);
    const uint32_t paths = star->forking > 0.0F ? STATIC_CAST(uint32_t, __builtin_powf(3.0F, STATIC_CAST(float, star->forks)) + 0.5F) : 1U;
    return 3U * radials * paths * (STATIC_CAST(uint32_t, bands) + 1U);
}

#else

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CRACKS]

struct Radial_crack {
    Dual<2> turn;
    float line MEANING("Turn it set out at");
    float from MEANING("Meters from the blow it starts at, infinite for a fork that never came");
    float closing MEANING("One over its length, 0 for a crack that runs to the edge");
    float room MEANING("Turns it can give way to either side before it meets another");
    uint key;

    auto left(const Dual<2> radius) const -> Dual<2> { return saturate(1.0F - (radius - from) * closing); }

    auto open(const float radius) const -> bool { return radius >= from && (radius - from) * closing < 1.0F; }

    auto end() const -> float { return from + safe_div(1.0F, closing, float(INFINITY)); }
};

struct Concentric_crack {
    float order;
    float radius;
    bool stands;
};

struct Nearest_crack {
    Dual<2> distance;
    uint key;
    float side MEANING("Side of a radial crack the place lies on, -1 past it in turn and 1 before it, 0 beside a concentric one");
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
    float apex MEANING("Meters from the blow to the fork it opens at, infinite where its path takes one that never came");
    uint path;

    [[gnu::always_inline]] static auto between(const Radial_crack& low, const Radial_crack& high, const uint star) -> Crack_sector {
        return {low, high, branch(low.key, 2U), star, 0.5F * (low.line + high.line), 0.0F, 0U};
    }
};

struct Shard {
    float2 span MEANING("Meters from the blow to its near and far side");
    float2 middle;
    metal::float2x2 sides MEANING("Its length away from the blow, then its breadth");
    bool stands;
};

struct Shard_piece {
    metal::array<float2, 4> corners MEANING("Meters from the blow, out along its low side and back along its high one");
    float3 near MEANING("Concentric crack on its near side, as the unit way across it out of the piece and how far along that way it lies. Zeros for none");
    float3 far;
    Shard_address shard;
    bool stands;
};

struct Crack_place {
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

    auto spacing() const -> float { return breadth.x * breadth.y / (breadth.x + breadth.y); }

    auto nearest() const -> Nearest_crack {
        const auto nearer = [&](const Nearest_crack held, const Radial_crack& crack, const Dual<2> away, const float side) {
            return crack.open(radius.value) && away.value < held.distance.value ? Nearest_crack{away, crack.key, side} : held;
        };
        return nearer(nearer({min(inner, outer), shard, 0.0F}, sector.low, low, -1.0F), sector.high, high, 1.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RADIAL_CRACKS]

inline auto field_star_crack::radial(const uint key, const int index, const Dual<2> octave) const -> Radial_crack {
    const float whole = float(radial_count());
    const uint4 words = pcg(uint4(key, uint(wrapped_index(index, int(radial_count()))), 1U, 0U));
    const float2 draw = unit_draws(words).xy;
    const float shift = unevenness * (draw.x - 0.5F);
    const float sway = 0.5F * straying * (1.0F - unevenness);
    const float line = (float(index) + shift) / whole;
    return {kinked(words.w, octave) * (sway / whole) + line, line, 0.0F, closing(draw.y), (0.5F - metal::abs(shift) - sway) / whole, words.w};
}

template <typename Side>
[[gnu::always_inline]] inline auto field_star_crack::divided(const Crack_sector whole, const Dual<2> radius, const Side side) const -> Crack_sector {
    struct Fork {
        Radial_crack parent;
        Radial_crack branch;
    };

    constexpr float2 parting(0.3F, 0.45F);
    constexpr float widest = 1.45F;
    const float apart = forking * float(radial_count()) / math_tau;
    const float2 climb(metal::tan(metal::min(fork_angle, widest)), metal::tan(metal::max(fork_angle - widest, 0.0F)));
    return fold(Steps<field_star_crack_forks>(apart > 0.0F ? forks : 0U), whole, [&](const uint level, const Crack_sector held) __attribute__((always_inline)) -> Crack_sector {
        const Dual<2> gap = held.high.turn - held.low.turn;
        const auto forked = [&](const Radial_crack crack, const float hand) __attribute__((always_inline)) -> Fork {
            const uint4 words = pcg(uint4(crack.key, level, 3U, 0U));
            const float4 draw = unit_draws(words);
            const float from = apart * metal::exp2(float(level) + draw.x - 0.5F);
            const float way = draw.y < 0.5F ? 1.0F : -1.0F;
            const bool splits = crack.open(from);
            const auto leaving = [&](const bool leaves, const float slope, const Dual<2> room) {
                return leaves && radius.value > from ? -expm1((radius - from) * -slope / max(room * radius * math_tau, FLT_EPSILON)) * room : Dual<2>();
            };
            const Dual<2> across = leaving(splits && way == hand, climb.x, gap * metal::mix(parting.x, parting.y, draw.z)) * hand;
            const Dual<2> recoil = leaving(splits && climb.y > 0.0F, climb.y, 0.25F * crack.room) * way;
            return {
                with<&Radial_crack::turn, &Radial_crack::room>(crack, crack.turn - recoil, splits ? 0.5F * crack.room : crack.room),
                {crack.turn + across, crack.line, splits && way == hand ? from : float(INFINITY), closing(draw.w), 0.04F * gap.value, words.w}
            };
        };
        const Fork left = forked(held.low, 1.0F);
        const Fork right = forked(held.high, -1.0F);
        const Fork_side taken = side(level, left.branch, right.branch);
        const auto beside = [&](const Radial_crack& low, const Radial_crack& high, const Radial_crack& branched) __attribute__((always_inline)) {
            return Crack_sector{low, high, branch(branched.key, 2U), held.star, held.middle, metal::max(held.apex, branched.from), held.path | uint(taken) << (2U * level)};
        };
        switch (taken) {
        case Fork_side::between:
            return with<&Crack_sector::low, &Crack_sector::high>(held, radius.value > left.branch.from ? left.branch : left.parent, radius.value > right.branch.from ? right.branch : right.parent);
        case Fork_side::low:
            return beside(left.parent, left.branch, left.branch);
        case Fork_side::high:
            return beside(right.branch, right.parent, right.branch);
        }
    });
}

// --- [CONCENTRIC_CRACKS]

inline auto field_star_crack::offset(const Crack_sector& sector) const -> float { return unit_draws(arc > 0.0F ? sector.star : sector.key, 5U).x; }

inline auto field_star_crack::crossing(const Crack_sector& sector, const int band) const -> Concentric_crack {
    struct Run {
        uint key;
        float place MEANING("Turns from its middle");
    };

    const uint row = as_type<uint>(band);
    const auto passing = [&]() -> Run {
        constexpr float uneven_ends = 0.8F;
        const uint ring = branch(sector.star, row);
        const float count = metal::max(metal::rint(math_tau / arc), 1.0F);
        const float at = (sector.middle + unit_draws(ring, 6U).x) * count;
        const auto wrapped = [&](const float index) { return uint(index - count * metal::floor(index / count)); };
        const auto end = [&](const float index) { return index + uneven_ends * (unit_draws(ring, wrapped(index), 7U).x - 0.5F); };
        const auto span = bracketed(metal::floor(at), at, end, [](const float place) { return place; });
        return {branch(ring, wrapped(span.index)), (at - 0.5F * (span.low + span.high)) / count};
    };
    const Run run = arc > 0.0F ? passing() : Run{branch(sector.key, row), 0.0F};
    const float3 draw = unit_draws(run.key, 4U).xyz;
    const float shift = offset(sector);
    const float turned = metal::copysign(drift, draw.z - 0.5F) * metal::powr(growth, shift - float(band)) * run.place;
    const float stepped = 0.5F * stepping * metal::tan(M_PI_F * (unit_draws(sector.key, row, 4U).x - 0.5F));
    const float strayed = unevenness * (draw.x - 0.5F) + (turned + stepped) / metal::log(growth);
    const float order = float(band) + strayed * metal::rsqrt(1.0F + 4.0F * strayed * strayed);
    const float distance = first * metal::powr(growth, metal::max(order - shift, 0.0F));
    return {order, distance, order > shift && draw.y < concentric * metal::exp(-distance / reach)};
}

inline auto field_star_crack::standing(const Crack_sector& sector, const int band, const int way) const -> int {
    return fold(Steps<32U>(), band, [&](const uint, const int held) { return held + way; }, [&](const int held) { return held > 0 && !crossing(sector, held).stands; });
}

// --- [CRACKS_AT_A_PLACE]

[[gnu::always_inline]] inline auto field_star_crack::at(const uint key, const Surface_location place) const -> Crack_place {
    const Strand_guide polar = round_guide(place, float2(center));
    const Dual<2> turn = polar.along;
    const Dual<2> radius = polar.across;
    const Dual<2> octave = octaves(radius);

    const auto rays = bracketed(
        int(metal::floor(turn.value * float(radial_count()))), turn.value, [&](const int index) { return radial(key, index, octave); }, [](const Radial_crack& crack) { return crack.turn.value; });
    const Crack_sector sector = divided(Crack_sector::between(rays.low, rays.high, key), radius, [&](const uint, const Radial_crack& left, const Radial_crack& right) {
        return radius.value > left.from && turn.value < left.turn.value ? Fork_side::low : radius.value > right.from && turn.value >= right.turn.value ? Fork_side::high : Fork_side::between;
    });

    const float interval = metal::log(growth);
    const Dual<2> level = radius * facing(turn - sector.middle);
    const Dual<2> run = octaves(level) + offset(sector);
    const auto ring = bracketed(int(metal::floor(run.value)), run.value, [&](const int step) { return crossing(sector, step); }, [](const Concentric_crack crack) { return crack.order; });
    const int bed = metal::max(standing(sector, ring.index, -1), 0);
    const auto beside = [&](const Dual<2> gap, const Radial_crack& crack) {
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
        .inner = ring.low.stands ? (run - ring.low.order) * level * interval : Dual<2>(INFINITY),
        .outer = ring.high.stands ? (ring.high.order - run) * level * interval : Dual<2>(INFINITY),
        .free = sector.low.left(radius) * sector.high.left(radius),
        .breadth = float2((sector.high.turn.value - sector.low.turn.value) * math_tau * radius.value, level.value * interval),
        .address = {rays.index, sector.path, bed},
        .shard = branch(sector.key, as_type<uint>(bed))
    };
}

inline auto field_star_crack::separates(const uint key, const float2 first_place, const float2 second_place) const -> bool {
    const auto found = [&](const float2 place) __attribute__((always_inline)) { return at(key, {float3(place, 0.0F), float3(0.0F), float3(0.0F)}); };
    const auto checks = [&] {
        const Crack_place start = found(first_place);
        const Crack_place end = start.parts() ? found(second_place) : Crack_place{};
        return start.parts() && end.parts() && start.shard != end.shard;
    };
    return radials > 0U && checks();
}

// --- [SHARDS]

[[gnu::always_inline]] inline auto field_star_crack::addressed(const uint key, const Shard_address address, const float distance) const -> Crack_sector {
    const Dual<2> octave = octaves(distance);
    return divided(Crack_sector::between(radial(key, address.index, octave), radial(key, address.index + 1, octave), key), distance, [&](const uint fork, const Radial_crack&, const Radial_crack&) {
        return address.side(fork);
    });
}

inline auto field_star_crack::shard(const uint key, const Shard_address address, const float2 half_extent) const -> Shard {
    const Crack_sector opened = addressed(key, address, 0.0F);
    const Concentric_crack inside = crossing(opened, address.band);
    const Concentric_crack outside = crossing(opened, standing(opened, address.band + 1, 1));
    const float near = metal::max(opened.apex, address.band > 0 ? inside.radius : 0.0F);
    const float far = metal::min3(outside.stands ? outside.radius : float(INFINITY), opened.low.end(), opened.high.end());
    const float usual = metal::max(near, first) * growth;
    const auto heading_at = [&](const float distance) {
        const Crack_sector held = addressed(key, address, distance);
        return 0.5F * float2(held.low.turn.value + held.high.turn.value, held.high.turn.value - held.low.turn.value);
    };
    const auto bounded = [&] {
        const float2 outward = bearing(math_tau * heading_at(metal::min(far, usual)).x);
        const float2 room = safe_div(half_extent - metal::sign(outward) * float2(center), metal::abs(outward), float2(INFINITY));
        const float border = metal::max(metal::min(room.x, room.y), near);
        return metal::isfinite(border) ? border : usual;
    };
    const float shown = metal::min(far, metal::any(metal::isfinite(half_extent)) ? bounded() : usual);
    const float distance = 0.5F * (near + shown);
    const float2 turned = heading_at(distance);
    const float2 heading = bearing(math_tau * turned.x);
    const float breadth = 2.0F * distance * metal::sinpi(metal::min(2.0F * turned.y, 0.5F));
    return {
        float2(near, far),
        float2(center) + distance * heading,
        metal::float2x2((shown - near) * heading, breadth * float2(-heading.y, heading.x)),
        metal::isfinite(near) && (address.band == 0 || inside.stands) && far > near && opened.low.open(near) && opened.high.open(near)
    };
}

// --- [PIECES]

MEANING("Convex pieces the shards of a pane fall into where every crack runs to the edge, numbered as field_star_crack_pieces counts them. Neighbors share the corners of the crack between them, so "
        "they close without a gap") inline auto
field_star_crack::piece(const uint key, const uint index) const -> Shard_piece {
    const uint around = radial_count();
    const uint stretch = index % 3U;
    const Shard_address cell =
        fold(Steps<field_star_crack_forks>(forking > 0.0F ? forks : 0U), Shard_address{int(index / 3U % around), 0U, int(index / 3U / around)}, [](const uint fork, const Shard_address held) {
            const uint left = uint(held.band);
            return Shard_address{held.index, held.path | (left % 3U) << (2U * fork), int(left / 3U)};
        });
    const float2 ends(cell.band > 0 ? first * metal::powr(growth, float(cell.band)) : 0.0F, first * metal::powr(growth, float(cell.band + 1)));
    const Crack_sector start = addressed(key, cell, ends.x);
    const Crack_sector end = addressed(key, cell, ends.y);
    const auto corner = [&](const Radial_crack& crack, const float distance) { return distance * bearing(math_tau * crack.turn.value); };
    const auto pushed_out = [&](const Radial_crack& crack) { return 1.0F / facing(crack.turn.value - end.middle).value; };
    const float level = float(cell.band) + offset(end) - metal::log(0.5F * (pushed_out(end.low) + pushed_out(end.high))) / metal::log(growth);
    const int lower = int(metal::floor(level + 0.5F));
    const Concentric_crack rings[2]{crossing(end, lower), crossing(end, lower + 1)};
    const auto passed = [&](const uint ring) { return rings[ring].order <= level || rings[ring].radius <= end.apex; };
    const auto cuts = [&](const uint ring) { return rings[ring].stands && lower + int(ring) > 0 && !passed(ring) && rings[ring].order <= level + 1.0F; };
    const auto across = [&](const uint ring) {
        const float radius = rings[ring].radius;
        const Crack_sector sides = addressed(key, cell, radius);
        const float2 low = corner(sides.low, radius * pushed_out(sides.low));
        const float2 line = safe_normalize(corner(sides.high, radius * pushed_out(sides.high)) - low);
        const float2 inward(-line.y, line.x);
        return float3(inward, metal::dot(inward, low));
    };
    const int bed = stretch == 0U ? metal::max(standing(end, lower - int(!passed(0U)) + int(passed(1U)), -1), 0) : lower + int(stretch) - 1;
    const uint next = stretch == 0U && cuts(0U) ? 0U : 1U;
    const bool stands = ends.y > end.apex && (stretch == 0U || cuts(stretch - 1U));
    return {
        .corners = {{corner(start.low, ends.x), corner(end.low, ends.y), corner(end.high, ends.y), corner(start.high, ends.x)}},
        .near = stands && stretch > 0U ? across(stretch - 1U) : float3(0.0F),
        .far = stands && stretch < 2U && cuts(next) ? -across(next) : float3(0.0F),
        .shard = {cell.index, cell.path, bed},
        .stands = stands
    };
}

#endif
