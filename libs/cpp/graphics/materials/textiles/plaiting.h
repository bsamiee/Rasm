#pragma once

#include "cordage.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_plait_ways = 4, material_plait_pairs = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_plait_way {
    material_cord cord MEANING("Rod, cane, strip, rush or cord laid this way, a diameter of 0 leaving the way out");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the strands run in");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from one strand to the next, or from group to group") USUAL(0.001F, 0.05F);
    float shift PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of the first strand, in pitches");
    uint32_t grouped PARAMETER(parameter_unit_one, 0, 16, "Strands laid side by side in a group, below 2 for single ones");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the strands of a group");
    float crimp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bending these strands take where two ways cross, 0 for stiff stakes") USUAL(0.0F, 1.0F);
#ifdef __METAL_VERSION__
    auto laid() const -> bool { return cord.strand.diameter * pitch > 0.0F; }

    auto center(float number) const -> float;
    auto below(float place) const -> float;
#endif
} material_plait_way;

typedef struct material_crossing {
    uint32_t over PARAMETER(parameter_unit_one, 0, 64, "Strands of the second way one of the first passes over in a row");
    uint32_t under PARAMETER(parameter_unit_one, 0, 64, "Strands it then passes under. Both at 0 let the ways lie at one level");
    int32_t step PARAMETER(parameter_unit_one, -64, 64, "Places that order moves on from one strand of the second way to the next");
    int32_t phase PARAMETER(parameter_unit_one, -64, 64, "Place in the order the first strands meet at");
#ifdef __METAL_VERSION__
    auto rises(float first, float second) const -> float;

    auto shown() const -> float { return over + under > 0U ? float(over) / float(over + under) : 0.5F; }
#endif
} material_crossing;

typedef struct ROLE(substance, 0.3F) material_plaiting {
    material_plait_way ways MEANING("Directions strands run in")[material_plait_ways];
    material_crossing crossings MEANING("Order in which the ways cross, for ways 1 and 2, 1 and 3, 1 and 4, 2 and 3, 2 and 4, then 3 and 4")[material_plait_pairs];
    material_hairs hairs;
    uint32_t seed MEANING("Draw of the strands");
    STAGE
} material_plaiting;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"

struct Plait_contact {
    float before = -0x1p20F;
    float after = 0x1p20F;
    float2 lift = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ORDER]

inline auto material_plait_way::center(const float number) const -> float {
    const float members = float(metal::max(grouped, 1U));
    const float group = metal::floor(number / members);
    return (group + shift) * pitch + (number - group * members - 0.5F * (members - 1.0F)) * spacing;
}

inline auto material_plait_way::below(const float place) const -> float {
    const float members = float(metal::max(grouped, 1U));
    const float start = place - center(0.0F);
    const float group = metal::floor(start / pitch);
    return group * members + metal::min(metal::floor(safe_div(start - group * pitch, spacing)), members - 1.0F);
}

inline auto material_crossing::rises(const float first, const float second) const -> float {
    const float run = float(over + under);
    const auto ordered = [&] { return wrapped(first + float(step) * second + float(phase), run) < float(over) ? 1.0F : -1.0F; };
    return run > 0.0F ? ordered() : 0.0F;
}

// --- [PLAITING]

inline auto material_plaiting::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint beside = 2U;
    const Steps<material_plait_ways> every;
    const auto forms = collected([&](const uint way) { return ways[way].laid() ? ways[way].cord.formed() : Cord_form{}; }, metal::make_integer_sequence<uint, material_plait_ways>{});
    const auto pair_of = [](const uint first, const uint second) { return first * (7U - first) / 2U + second - first - 1U; };
    const auto met = [&](const uint way, const uint other) { return crossings[pair_of(metal::min(way, other), metal::max(way, other))]; };
    const auto rise_of = [&](const uint way, const uint other, const float number, const float crossed) {
        return way < other ? met(way, other).rises(number, crossed) : -met(way, other).rises(crossed, number);
    };

    const auto turn_of = [&](const uint way) { return rotation(ways[way].heading); };
    const metal::float2x2 first = turn_of(0U);
    const metal::float2x2 second = turn_of(1U);
    const float slant = metal::dot(first[0], second[1]);
    const auto repeats = [&](const uint way) {
        const uint run = metal::max(crossings[0].over + crossings[0].under, 1U);
        return float(yarn_repeat(run, metal::max(ways[way].grouped, 1U))) / float(metal::max(ways[way].grouped, 1U));
    };
    const metal::float2x2 cell(first[0] * (repeats(1U) * ways[1].pitch / slant), second[0] * (repeats(0U) * ways[0].pitch / slant));
    const bool joined = metal::any(held.period.length > 0.0F) && ways[1].laid() && metal::abs(slant) > FLT_EPSILON;
    const Repeating_lattice lattice = joined ? repeating(cell, held.period.length) : Repeating_lattice{metal::float2x2(1.0F), {{int2(0), int2(0)}}};
    const auto straightened = [&] {
        const metal::float2x2 fitted = lattice.cell;
        return cell * metal::float2x2(float2(fitted[1].y, -fitted[0].y), float2(-fitted[1].x, fitted[0].x)) * (1.0F / metal::determinant(fitted));
    };
    const metal::float2x2 strain = joined ? straightened() : metal::float2x2(1.0F);
    const auto strands_round = [&](const uint way) {
        const auto moved = [&](const int2 step) { return uint(metal::abs(metal::rint(metal::dot(turn_of(way)[1], cell * float2(step)) / ways[way].pitch))) * metal::max(ways[way].grouped, 1U); };
        return fold(
            Steps<32U>(),
            uint2(moved(lattice.steps[0]), moved(lattice.steps[1])),
            [](const uint, const uint2 pair) { return uint2(pair.y, pair.x % pair.y); },
            [](const uint2 pair) { return pair.y > 0U; })
            .x;
    };
    const auto rounds = collected([&](const uint way) { return joined && ways[way].laid() ? strands_round(way) : 0U; }, metal::make_integer_sequence<uint, material_plait_ways>{});

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float2 site = strain * point;
        const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        const auto laid = [&](const uint index, const Cloth_sample stack) {
            const uint way = index / beside;
            const material_plait_way& own = ways[way];
            const auto strand = [&] {
                const auto turn = turn_of(way);
                const float place = metal::dot(site, turn[1]);
                const float number = own.below(place) + float(index % beside);
                const float center = own.center(number);
                const auto crossed = [&] {
                    const Dual<2> along(metal::dot(site, turn[0]), turn[0] * strain);
                    const Plait_contact contact = fold(every, Plait_contact{}, [&](const uint other, const Plait_contact found) {
                        const auto across = turn_of(other);
                        const float leaning = metal::dot(turn[0], across[1]);
                        const auto touched = [&] {
                            const material_plait_way& beyond = ways[other];
                            const float start = center * metal::dot(turn[1], across[1]);
                            const float share = own.crimp + beyond.crimp > 0.0F ? own.crimp / (own.crimp + beyond.crimp) : 0.5F;
                            const float bend = (forms[way].rise + forms[other].rise) * share;
                            const float lower = beyond.below(start + along.value * leaning);
                            const float2 numbers = leaning > 0.0F ? float2(lower, lower + 1.0F) : float2(lower + 1.0F, lower);
                            const float2 places = (float2(beyond.center(numbers.x), beyond.center(numbers.y)) - start) / leaning;
                            const bool2 closer(places.x > found.before, places.y < found.after);
                            return Plait_contact{
                                closer.x ? places.x : found.before,
                                closer.y ? places.y : found.after,
                                float2(closer.x ? bend * rise_of(way, other, number, numbers.x) : found.lift.x, closer.y ? bend * rise_of(way, other, number, numbers.y) : found.lift.y)
                            };
                        };
                        return other != way && ways[other].laid() && metal::abs(leaning) > FLT_EPSILON ? touched() : found;
                    });
                    const Dual<2> share = (along - contact.before) / metal::max(contact.after - contact.before, FLT_EPSILON);
                    const Dual<2> lift = contact.lift.x + (contact.lift.y - contact.lift.x) * (0.5F - 0.5F * cospi(share));
                    const float round = float(rounds[way]);
                    const uint4 key = pcg(uint4(as_type<uint>(int(round > 0.0F ? wrapped(number, round) : number)), seed, way, 10U));
                    const Cloth_sample seen = own.cord.sampled(forms[way],
                        {.along = along, .across = {place - center, turn[1] * strain}, .heading = turn[0], .lift = lift, .key = key.x, .pitch = own.grouped > 1U ? own.spacing : own.pitch},
                        footprint);
                    const float sunk = metal::max(forms[way].rise - lift.value, 0.0F);
                    return with<&Cloth_sample::open>(seen, seen.open * (1.0F - fiber_horizon(sunk, own.pitch)));
                };
                return metal::abs(place - center) < 1.5F * forms[way].breadth + pixel ? stacked(stack, crossed(), footprint) : stack;
            };
            return own.laid() ? strand() : stack;
        };
        return fold(Steps<material_plait_ways * beside>(), Cloth_sample{}, laid);
    };
    const auto far = [&](const float) {
        const auto cover_of = [&](const uint way) { return ways[way].laid() ? metal::saturate(2.0F * forms[way].breadth * float(metal::max(ways[way].grouped, 1U)) / ways[way].pitch) : 0.0F; };
        return fold(every, Cloth_sample{}, [&](const uint way, const Cloth_sample sum) {
            const float open = fold(every, cover_of(way), [&](const uint other, const float shown) {
                const auto beneath = [&] {
                    const float upper = met(way, other).shown();
                    return shown * (1.0F - cover_of(other) * (way < other ? 1.0F - upper : upper));
                };
                return other != way ? beneath() : shown;
            });
            return open > 0.0F ? sum + ways[way].cord.averaged(forms[way], turn_of(way)[0]) * open : sum;
        });
    };
    const float finest = fold(every, INFINITY, [&](const uint way, const float least) { return ways[way].laid() ? metal::min(least, ways[way].cord.strand.diameter) : least; });
    return hairs(ways[0].cord.hung(sample_filtered_cloth<3U>(held.stock, finest, near, far), held));
}

#endif
