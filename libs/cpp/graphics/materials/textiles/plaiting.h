#pragma once

#include "cordage.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/interlacing.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_plait_way {
    material_strand_stretch_rows stretches MEANING("Stretches of single strands cut out, or mended with another cord");
    uint32_t cord ENTRY("cords", "Rod, cane, strip, rush or cord laid this way, none leaving the way out");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the strands run in");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from one strand to the next, or from group to group") USUAL(0.001F, 0.05F);
    float shift PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of the first strand, in pitches");
    uint32_t grouped PARAMETER(parameter_unit_one, 0, 16, "Strands laid side by side in a group, below 2 for single ones");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the strands of a group");
    float crimp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bending these strands take where two ways cross, 0 for stiff stakes") USUAL(0.0F, 1.0F);
} material_plait_way;

ROWS(material_plait_way);

typedef struct ROLE(substance, 0.3F) material_plaiting {
    material_cord_rows cords MEANING("Cords the ways are laid from, and those that mend them");
    material_plait_way_rows ways MEANING("Ways the strands run, in the order they are laid");
    material_crossing_rows crossings MEANING("Order in which pairs of ways pass over and under each other");
    material_strand_wear wear;
    uint32_t seed SEED("Draw of the strands");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1>;

private:
    auto form(uint way) const -> Cord_form;
    auto strand(uint way) const -> struct Strand_way;
#endif
} material_plaiting;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"

struct Strand_closing {
    int lines MEANING("Strands that differ before the tile comes round");
    int2 step MEANING("Sides of the tile crossed from one of those rounds to the next") = 0;
    int2 loop MEANING("Sides crossed before a strand meets itself") = 0;
    float2 along MEANING("Meters along the strand each side takes") = 0.0F;

    static auto of(const int2 moved, const float2 along) -> Strand_closing {
        struct Division {
            int2 left;
            int2 across;
            int2 down;
        };

        const Division found = fold(
            Steps<40U>(),
            Division{moved, int2(1, 0), int2(0, 1)},
            [](const uint, const Division held) {
                const int whole = held.left.x / held.left.y;
                const auto next = [&](const int2 pair) { return int2(pair.y, pair.x - whole * pair.y); };
                return Division{next(held.left), next(held.across), next(held.down)};
            },
            [](const Division held) { return held.left.y != 0; });
        const int lines = found.left.x;
        return {metal::abs(lines), int2(found.across.x, found.down.x) * (lines < 0 ? -1 : 1), lines != 0 ? int2(moved.y, -moved.x) / lines : int2(1, 0), along};
    }

    auto round() const -> float { return metal::abs(metal::dot(along, float2(loop))); }

    auto shift(const float number) const -> float {
        const int home = wrapped_index(int(number), lines);
        const int2 sides = lines > 0 ? step * ((home - int(number)) / lines) : int2(0);
        const int turns = loop.x != 0 ? sides.x / loop.x : 0;
        return metal::dot(along, float2(sides - loop * turns));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_plaiting::form(const uint way) const -> Cord_form {
    const uint named = ways.first[way].cord;
    return named > 0U && named <= cords.count ? cords.first[named - 1U].formed() : Cord_form{};
}

inline auto material_plaiting::strand(const uint way) const -> Strand_way {
    const material_plait_way own = ways.first[way];
    const float rise = form(way).rise;
    return rise * own.pitch > 0.0F
               ? Strand_way{.direction = own.direction, .pitch = own.pitch, .shift = own.shift, .spacing = own.spacing, .members = metal::max(own.grouped, 1U), .rise = rise, .crimp = own.crimp}
               : Strand_way{};
}

inline auto material_plaiting::spacings() const -> metal::array<Pattern_steps, 1> {
    const metal::float2x2 cell = strand_crossings(metal::min(ways.count, interlaced_ways_limit), [&](const uint way) { return strand(way); }, crossings, Pattern_period{}).repeat();
    return {{{cell[0], cell[1], 0.0F}}};
}

inline auto material_plaiting::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint beside = 6U;
    constexpr float loosest = 1.3F;
    const uint count = metal::min(ways.count, interlaced_ways_limit);
    const Steps<interlaced_ways_limit> every(count);
    const auto named = [&](const uint way) { return ways.first[way].cord; };
    const auto way_of = [&](const uint way) { return strand(way); };
    const auto weave = strand_crossings(count, way_of, crossings, held.period);

    const auto highest = [&] {
        return fold(every, float2(0.0F), [&](const uint way, const float2 reached) {
            const Strand_way own = way_of(way);
            const auto standing = [&] {
                const float bent = fold(every, 0.0F, [&](const uint other, const float most) {
                    return other != way && way_of(other).laid() && weave.over(way, other) > 0.0F ? metal::max(most, own.bending(way_of(other))) : most;
                });
                return metal::max(reached, own.rise * float2(1.0F, 3.0F * cords.first[named(way) - 1U].strand.unevenness) + float2(bent, 0.0F));
            };
            return own.laid() ? standing() : reached;
        });
    };
    const float finest = fold(every, INFINITY, [&](const uint way, const float least) { return way_of(way).laid() ? metal::min(least, cords.first[named(way) - 1U].strand.diameter) : least; });
    const Rubbed_crowns rubbed = wear.rubbed(held, highest());

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float2 site = weave.stated * point;
        const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        return fold(every, Cloth_sample{}, [&](const uint way, const Cloth_sample below) {
            const Strand_way own = way_of(way);
            const auto crossed = [&] {
                const metal::float2x2 turn = own.turn();
                const float place = metal::dot(site, turn[1]);
                const float reach = loosest * form(way).breadth + pixel;
                const float first = own.below(place - reach) + 1.0F;
                const float between = own.members > 1U ? own.spacing : own.pitch;
                const metal::float2x2 sides(weave.cell * float2(weave.steps[0]), weave.cell * float2(weave.steps[1]));
                const Strand_closing closing = Strand_closing::of(int2(int(weave.moved(way, sides[0])), int(weave.moved(way, sides[1]))), turn[0] * sides);
                const Dual<2> run(metal::dot(site, turn[0]), turn[0] * weave.stated);
                const auto laid = [&](const uint index, const Cloth_sample stack) {
                    const float number = first + float(index);
                    const float center = own.center(number);
                    const Crossing_contacts contacts = weave.met(way, number, run.value);
                    const Dual<2> lift = contacts.lift(run);
                    const Crossing_contact nearest = contacts.nearest(run.value);
                    const float shift = closing.shift(number);
                    const Dual<2> along = run + shift;
                    const Crossing_contact other = nearest.place == contacts.before.place ? contacts.after : contacts.before;
                    const Crossing_contact high = nearest.side > 0.0F ? nearest : other;
                    const auto crown = [&]() -> Strand_crown {
                        const Strand_way beyond = way_of(high.way);
                        const float apart = beyond.pitch / (float(beyond.members) * metal::abs(metal::dot(turn[0], beyond.turn()[1])));
                        return {high.place + shift, high.lift + own.rise, apart, pcg(uint3(high.way, weave.numbered(high.way, high.number), 14U)).x};
                    };
                    const Cut_stretch cut = cut_stretch(ways.first[way].stretches, point, held.period.length, along, 0.5F * between, [&](const float2 at) {
                        const float2 stated = weave.stated * at;
                        return float2(metal::dot(stated, turn[0]) + shift, metal::dot(stated, turn[1]) - center);
                    });
                    const Cloth_sample seen = strung(cords,
                        named(way),
                        cut,
                        wear,
                        rubbed,
                        {.along = along,
                            .across = {place - center, turn[1] * weave.stated},
                            .heading = turn[0],
                            .lift = lift,
                            .key = pcg(uint4(weave.numbered(way, number), seed, way, 10U)).x,
                            .pitch = between,
                            .crown = high.side > 0.0F ? crown() : Strand_crown{},
                            .round = closing.round()},
                        {.point = point, .heading = turn[0], .pixel = pixel},
                        footprint);
                    const float sunk = metal::max(own.rise - lift.value, 0.0F);
                    return stacked(stack, with<&Cloth_sample::open>(seen, seen.open * (1.0F - fiber_horizon(sunk, own.pitch))), footprint);
                };
                return fold(Steps<beside>(own.below(place + reach) - first + 1.0F), below, laid);
            };
            return own.laid() ? crossed() : below;
        });
    };
    const auto far = [&](const float) {
        const auto cover_of = [&](const uint way) {
            const Strand_way own = way_of(way);
            return own.laid() ? metal::saturate(2.0F * form(way).breadth * float(own.members) / own.pitch) : 0.0F;
        };
        return fold(every, Cloth_sample{}, [&](const uint way, const Cloth_sample sum) {
            const Strand_way own = way_of(way);
            const auto seen = [&] {
                const device material_cord& cord = cords.first[named(way) - 1U];
                const float gone = wear.missing(rubbed, cord.breaking, 2.0F * own.rise, own.pitch);
                return sum + cord.averaged(form(way), own.turn()[0], rubbed.depth.value) * (weave.shown(way, cover_of) * (1.0F - gone));
            };
            return own.laid() ? seen() : sum;
        });
    };
    const Cloth_sample sample = sample_filtered_cloth<3U>(held.stock, finest, near, far);
    return rubbed.marked(sample.over(held, 0.0F), sample, 0.1F * finest);
}

#endif
