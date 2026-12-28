#pragma once

#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "section.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "strands.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
constexpr constant uint interlaced_ways_limit = 64U;
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_crossing {
    uint32_t first ENTRY("ways", "Way whose strands are followed");
    uint32_t second ENTRY("ways", "Way they cross. A pair of ways no row names lies as it was laid, the later over the earlier");
    uint32_t over PARAMETER(parameter_unit_one, 0, 64, "Strands of the second way one of the first passes over in a row");
    uint32_t under PARAMETER(parameter_unit_one, 0, 64, "Strands it then passes under. Both at 0 let the two ways lie at one level");
    int32_t step PARAMETER(parameter_unit_one, -64, 64, "Places that order moves on from one strand of the first way to the next, 1 for a plain weave or a twill");
    int32_t phase PARAMETER(parameter_unit_one, -64, 64, "Place in the order the first strands meet at");
#ifdef __METAL_VERSION__
    auto side(const float followed, const float crossed) const -> float;
#endif
} material_crossing;

ROWS(material_crossing);

typedef struct material_interlaced_way {
    material_section section MEANING("Section across a strand over its width, none for one known by its cover alone");
    material_section path MEANING("Course of a strand along one wavelength, its place and its bend both over that wavelength, none for one the crossings alone bend");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a strand, 0 for no strands this way") USUAL(0.0002F, 0.01F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of a strand, which sets how far the ones that cross it bend") USUAL(0.00005F, 0.01F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from one strand to the next, or from group to group") USUAL(0.001F, 0.06F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the strands run in");
    float shift PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of the first strand, in pitches");
    uint32_t grouped PARAMETER(parameter_unit_one, 0, 16, "Strands laid side by side in a group, below 2 for single ones");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the strands of a group");
    float crimp PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bending these strands take where two ways cross, 0 for stiff ones") USUAL(0.0F, 1.0F);
    float wavelength PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance along a strand after which its path repeats, 0 for none") USUAL(0.002F, 0.12F);
    float advance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance each strand is shifted over the one before");
    float sway PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Share of the bend of its path a strand takes aside in the sheet, where metal was slit and drawn or a wire was coiled");
    float lift PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Share of that bend it takes out of the sheet");
    float lead PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wavelength by which the bend out of the sheet runs ahead of the bend aside, a quarter for a flattened coil");
    float twist PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length over which a strand turns once round its neighbor where the two run together, 0 for none") USUAL(0.0F, 0.02F);
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a strand from its place") USUAL(0.0F, 0.0005F);
#ifdef __METAL_VERSION__
    auto laid() const -> bool { return metal::min(width, pitch) > 0.0F; }

    auto bent() const -> bool { return wavelength > 0.0F && path.corners.count > 1U; }

    auto apart() const -> float { return pitch / float(metal::max(grouped, 1U)); }

    auto course(const Dual<2> along, const float ahead) const -> Dual<2>;
    auto cut(const Dual<2> offset, const float repeat = 0.0F) const -> Section_sample;
#endif
} material_interlaced_way;

ROWS(material_interlaced_way);

typedef struct material_interlacing {
    material_interlaced_way_rows ways MEANING("Ways the strands run, in the order they are laid. One alone makes an expanded or a linked sheet");
    material_crossing_rows crossings MEANING("Order in which pairs of ways pass over and under each other");
    float level PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the way between two crossings a strand runs level");
    float sunk PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of their thickness strands press into each other where they cross, as at a weld");
    uint32_t seed SEED("Draw of the strands");
#ifdef __METAL_VERSION__
    auto strand(const uint way) const -> struct Strand_way;
    auto step() const -> Pattern_steps;
    auto operator()(const Surface_location at, const Pattern_period period) const -> struct Interlacing_sample;
#endif
} material_interlacing;

static_assert(sizeof(material_crossing) == 24U && sizeof(material_interlaced_way) == 112U && sizeof(material_interlacing) == 48U);

#ifdef __METAL_VERSION__

// --- [STACKS]

struct Topmost {
    float4 level = -INFINITY;
    uint4 place = 0U;

    auto with(const float height, const uint found) const -> Topmost {
        const bool4 above = level >= height;
        const bool4 reached(true, above.x, above.y, above.z);
        return {metal::select(metal::select(level.xxyz, float4(height), reached), level, above), metal::select(metal::select(place.xxyz, uint4(found), reached), place, above)};
    }
};

// --- [CROSSINGS]

struct Strand_way {
    float direction = 0.0F;
    float pitch = 0.0F;
    float shift = 0.0F;
    float spacing = 0.0F;
    uint members = 1U;
    float rise MEANING("Half the thickness of a strand") = 0.0F;
    float crimp = 0.0F;
    float wavelength = 0.0F;
    float advance = 0.0F;

    auto laid() const -> bool { return pitch > 0.0F; }

    auto turn() const -> metal::float2x2 { return rotation(direction); }

    auto center(const float number) const -> float {
        const float group = metal::floor(number / float(members));
        return (group + shift) * pitch + (number - group * float(members) - 0.5F * float(members - 1U)) * spacing;
    }

    auto below(const float place) const -> float {
        const float start = place - center(0.0F);
        const float group = metal::floor(start / pitch);
        return group * float(members) + metal::min(metal::floor(safe_div(start - group * pitch, spacing)), float(members - 1U));
    }

    auto bending(const Strand_way other) const -> float { return (rise + other.rise) * (crimp + other.crimp > 0.0F ? crimp / (crimp + other.crimp) : 0.5F); }
};

struct Crossing_contact {
    float place MEANING("Meters along the strand");
    uint way;
    float number;
    float side MEANING("1 where the strand passes over, -1 under, 0 where both lie at one level");
    float lift MEANING("Meters the strand is bent there");
};

struct Crossing_contacts {
    Crossing_contact before = {-0x1p20F, 0U, 0.0F, 0.0F, 0.0F};
    Crossing_contact after = {0x1p20F, 0U, 0.0F, 0.0F, 0.0F};

    auto lift(const Dual<2> along, const float level = 0.0F) const -> Dual<2> {
        const Dual<2> passed = (along - before.place) / metal::max(after.place - before.place, FLT_EPSILON);
        const Dual<2> share = level > 0.0F ? saturate((passed - 0.5F * level) / (1.0F - level)) : passed;
        return before.lift + (after.lift - before.lift) * (0.5F - 0.5F * cospi(share));
    }

    auto nearest(const float along) const -> Crossing_contact { return along - before.place < after.place - along ? before : after; }
};

template <typename Way_of>
struct Strand_crossings {
    uint count;
    Way_of way_of;
    material_crossing_rows crossings;
    metal::float2x2 stated MEANING("Takes a place on the tile to its place in the pattern");
    metal::float2x2 cell;
    metal::array<int2, 2> steps;

    static auto shared(const uint first, const uint second) -> uint {
        return fold(Steps<40U>(), uint2(first, second), [](const uint, const uint2 held) { return uint2(held.y, held.x % held.y); }, [](const uint2 held) { return held.y > 0U; }).x;
    }

    auto moved(const uint way, const float2 travel) const -> float {
        const Strand_way own = way_of(way);
        return metal::rint(metal::dot(own.turn()[1], travel) / own.pitch) * float(own.members);
    }

    auto side(const uint way, const uint other, const float number, const float crossed) const -> float {
        return fold(Steps<field_rows_limit>(crossings.count), way > other ? 1.0F : -1.0F, [&](const uint index, const float held) {
            const material_crossing order = crossings.first[index];
            const bool followed = order.first == way + 1U && order.second == other + 1U;
            const bool met = order.first == other + 1U && order.second == way + 1U;
            return followed ? order.side(number, crossed) : met ? -order.side(crossed, number) : held;
        });
    }

    auto over(const uint way, const uint other) const -> float {
        return fold(Steps<field_rows_limit>(crossings.count), float(way > other), [&](const uint index, const float held) {
            const material_crossing order = crossings.first[index];
            const float share = order.over + order.under > 0U ? float(order.over) / float(order.over + order.under) : 0.5F;
            const bool followed = order.first == way + 1U && order.second == other + 1U;
            const bool met = order.first == other + 1U && order.second == way + 1U;
            return followed ? share : met ? 1.0F - share : held;
        });
    }

    auto numbered(const uint way, const float number) const -> uint {
        const float round = float(shared(uint(metal::abs(moved(way, cell * float2(steps[0])))), uint(metal::abs(moved(way, cell * float2(steps[1]))))));
        return as_type<uint>(int(round > 0.0F ? number - round * metal::floor(number / round) : number));
    }

    auto repeat() const -> metal::float2x2;

    auto met(const uint way, const float number, const float along) const -> Crossing_contacts {
        const Strand_way own = way_of(way);
        const metal::float2x2 turn = own.turn();
        const float center = own.center(number);
        return fold(Steps<interlaced_ways_limit>(count), Crossing_contacts{}, [&](const uint other, const Crossing_contacts found) {
            const Strand_way beyond = way_of(other);
            const metal::float2x2 across = beyond.turn();
            const float leaning = metal::dot(turn[0], across[1]);
            const auto touched = [&]() -> Crossing_contacts {
                const float start = center * metal::dot(turn[1], across[1]);
                const float lower = beyond.below(start + along * leaning);
                const float2 numbers = leaning > 0.0F ? float2(lower, lower + 1.0F) : float2(lower + 1.0F, lower);
                const auto contact = [&](const float crossed) -> Crossing_contact {
                    const float passed = side(way, other, number, crossed);
                    return {(beyond.center(crossed) - start) / leaning, other, crossed, passed, passed * own.bending(beyond)};
                };
                const Crossing_contact last = contact(numbers.x);
                const Crossing_contact next = contact(numbers.y);
                return {last.place > found.before.place ? last : found.before, next.place < found.after.place ? next : found.after};
            };
            return other != way && beyond.laid() && metal::abs(leaning) > FLT_EPSILON ? touched() : found;
        });
    }

    template <typename Cover>
    auto shown(const uint way, const Cover cover) const {
        return fold(Steps<interlaced_ways_limit>(count), cover(way), [&](const uint other, const auto left) {
            return other != way && way_of(other).laid() ? left * (1.0F - cover(other) * (1.0F - over(way, other))) : left;
        });
    }
};

struct Interlacing_sample {
    Dual<2> height MEANING("Mean height over the plane the strands rest on, 0 in the openings");
    Dual<2> area MEANING("Share of the pixel under strands");
    Dual<2> edge MEANING("Meters beyond the nearest strand, negative on one") = INFINITY;
    float2 heading MEANING("Cosine and sine of twice the direction of the strands in view, 0 where they cancel");
    float contact MEANING("Meters through the air from the strand in view to the one that crosses it") = INFINITY;
    float visibility MEANING("Share of the sky the strand that passes over leaves the one in view") = 1.0F;
    Strand_guide run MEANING("Meters along the strand in view and from its middle");
    uint key;
    uint way;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CROSSINGS]

inline auto material_crossing::side(const float followed, const float crossed) const -> float {
    const float run = float(over + under);
    const float place = crossed + float(step) * followed + float(phase);
    return run > 0.0F ? (place - run * metal::floor(place / run) < float(over) ? 1.0F : -1.0F) : 0.0F;
}

template <typename Way_of>
inline auto Strand_crossings<Way_of>::repeat() const -> metal::float2x2 {
    constexpr uint none = ~0U;
    const Steps<interlaced_ways_limit> ways(count);
    const uint lead = fold(ways, none, [&](const uint way, const uint found) { return found == none && way_of(way).laid() ? way : found; });
    const auto closed = [&]() -> metal::float2x2 {
        const Strand_way own = way_of(lead);
        const metal::float2x2 turn = own.turn();
        const uint second = fold(ways, none, [&](const uint way, const uint found) {
            const Strand_way other = way_of(way);
            return found == none && way != lead && other.laid() && metal::abs(metal::dot(turn[0], other.turn()[1])) > FLT_EPSILON ? way : found;
        });
        const auto alone = [&] {
            const float wave = own.wavelength > 0.0F ? own.wavelength : own.pitch;
            return metal::float2x2(turn[0] * wave, turn[1] * own.pitch - turn[0] * (own.advance * own.wavelength));
        };
        const auto crossed = [&] {
            const Strand_way other = way_of(second);
            const float slant = metal::dot(turn[0], other.turn()[1]);
            const metal::float2x2 group(turn[0] * (other.pitch / slant), other.turn()[0] * (own.pitch / slant));
            const auto returning = [&](const float2 side) {
                return float(fold(Steps<field_rows_limit>(crossings.count), 1U, [&](const uint index, const uint held) {
                    const material_crossing order = crossings.first[index];
                    const uint cycle = order.over + order.under;
                    const bool named = order.first > 0U && order.second > 0U && metal::max(order.first, order.second) <= count;
                    const auto repeated = [&] {
                        const float change = moved(order.second - 1U, side) + float(order.step) * moved(order.first - 1U, side);
                        const uint rounds = cycle / shared(uint(metal::abs(change)) % cycle, cycle);
                        return held / shared(held, rounds) * rounds;
                    };
                    return named && cycle > 1U && way_of(order.first - 1U).laid() && way_of(order.second - 1U).laid() ? repeated() : held;
                }));
            };
            return metal::float2x2(group[0] * returning(group[0]), group[1] * returning(group[1]));
        };
        return second == none ? alone() : crossed();
    };
    return lead != none ? closed() : metal::float2x2(0.0F);
}

template <typename Way_of>
static inline auto strand_crossings(const uint count, const Way_of way_of, const material_crossing_rows crossings, const Pattern_period period) -> Strand_crossings<Way_of> {
    const Strand_crossings<Way_of> open{count, way_of, crossings, metal::float2x2(1.0F), metal::float2x2(0.0F), {{int2(0), int2(0)}}};
    const auto closed = [&]() -> Strand_crossings<Way_of> {
        const metal::float2x2 cell = open.repeat();
        const Repeating_lattice lattice = repeating(cell, period);
        return {count, way_of, crossings, lattice.stated, cell, lattice.steps};
    };
    return count > 0U && metal::any(period.length > 0.0F) ? closed() : open;
}

// --- [STRANDS]

inline auto material_interlaced_way::course(const Dual<2> along, const float ahead) const -> Dual<2> { return bent() ? path(along + ahead * wavelength, wavelength, wavelength).height : Dual<2>(); }

inline auto material_interlaced_way::cut(const Dual<2> offset, const float repeat) const -> Section_sample {
    const bool drawn = section.corners.count > 0U;
    const auto banded = [&] { return repeat > 0.0F ? periodic_coverage(offset, repeat, width) : outline_coverage(offset, width); };
    const Section_sample bar = drawn ? section(offset, width, repeat) : Section_sample{.height = 0.5F * thickness};
    return with<&Section_sample::covered>(bar, drawn && section.closed != 0U ? bar.covered : banded());
}

inline auto material_interlacing::strand(const uint way) const -> Strand_way {
    const material_interlaced_way own = ways.first[way];
    const Strand_way held{
        own.direction, own.pitch, own.shift, own.spacing, metal::max(own.grouped, 1U), 0.5F * own.thickness * (1.0F - sunk), own.crimp, own.bent() ? own.wavelength : 0.0F, own.advance
    };
    return own.laid() ? held : Strand_way{};
}

inline auto material_interlacing::step() const -> Pattern_steps {
    const metal::float2x2 cell = strand_crossings(metal::min(ways.count, interlaced_ways_limit), [&](const uint way) { return strand(way); }, crossings, Pattern_period{}).repeat();
    return {cell[0], cell[1], 0.0F};
}

inline auto material_interlacing::operator()(const Surface_location at, const Pattern_period period) const -> Interlacing_sample {
    constexpr uint beside = 2U;
    constexpr uint seen_strands = 4U;
    constexpr float parted = 0.35F;
    constexpr float shaded = 0.5F;
    constexpr float cosine_power = 0.125F * M_PI_F * M_PI_F;

    struct Strand {
        Dual<2> height;
        Dual<2> area;
        Dual<2> along;
        Dual<2> offset;
        float2 heading;
        float contact;
        float visibility;
        uint key;
    };

    struct Distant {
        Dual<2> area;
        Dual<2> height;
        float2 heading;
    };

    struct Reached {
        Topmost stack;
        Dual<2> edge;
    };

    struct Woven {
        Dual<2> height;
        Dual<2> area;
        float2 heading;
        float largest;
        uint lane;
    };

    const uint count = metal::min(ways.count, interlaced_ways_limit);
    const Steps<interlaced_ways_limit> every(count);
    const auto way_of = [&](const uint way) { return strand(way); };
    const auto weave = strand_crossings(count, way_of, crossings, period);
    const float2 site = weave.stated * at.point.xy;
    const metal::float2x2 pixel = weave.stated * metal::float2x2(at.dx.xy, at.dy.xy);
    const auto axis = [&](const float2 heading) { return Dual<2>(metal::dot(site, heading), heading * pixel); };

    const float rest = fold(every, 0.0F, [&](const uint way, const float deepest) {
        const material_interlaced_way own = ways.first[way];
        const Strand_way strand = way_of(way);
        const float2 bends = own.bent() ? own.path.levels() * (own.lift * own.wavelength) : float2(0.0F);
        const float bend = fold(every, 0.0F, [&](const uint other, const float most) {
            const Strand_way beyond = way_of(other);
            const float upper = weave.over(way, other);
            return other != way && beyond.laid() ? metal::max(most, strand.bending(beyond) * (upper < 1.0F ? 1.0F : -1.0F)) : most;
        });
        return own.laid() ? metal::max(deepest, bend + (own.twist > 0.0F ? 1.0F : 0.5F) * own.thickness - metal::min3(bends.x, bends.y, 0.0F)) : deepest;
    });

    const auto strand_at = [&](const uint index) -> Strand {
        const uint way = index / beside;
        const material_interlaced_way own = ways.first[way];
        const Strand_way strand = way_of(way);
        const metal::float2x2 turn = strand.turn();
        const Dual<2> along = axis(turn[0]);
        const Dual<2> across = axis(turn[1]);
        const float number = strand.below(across.value) + float(index % beside);
        const uint4 words = pcg(uint4(weave.numbered(way, number), seed, way, 0U));
        const float2 forward = along.slope * safe_div(1.0F, metal::length_squared(along.slope));
        const Dual<2> phase = along + own.advance * own.wavelength * number;
        const Dual<2> path = own.course(phase, 0.0F);
        const Dual<2> raised = own.lift == 0.0F ? Dual<2>() : (own.lead > 0.0F ? own.course(phase, own.lead) : path) * own.lift;
        const float together = 1.0F - metal::smoothstep(0.0F, parted, metal::abs(own.sway * metal::dot(path.slope, forward)));
        const auto coiled = [&](const float quarter, const float reach) { return own.twist > 0.0F ? cospi(along * (2.0F / own.twist) + (number - quarter)) * (0.5F * reach * together) : Dual<2>(); };
        const float drift = own.tolerance > 0.0F ? own.tolerance * normal_quantile(unit_draws(words)).x : 0.0F;
        const Dual<2> aside = path * own.sway + coiled(0.0F, own.width) + drift;
        const float slant = metal::dot(aside.slope, forward);
        const float narrowing = metal::rsqrt(1.0F + slant * slant);
        const Dual<2> offset = (across - strand.center(number) - aside) * Dual<2>(narrowing, aside.curvature * forward * (-slant * narrowing * narrowing * narrowing));

        const Crossing_contacts met = weave.met(way, number, along.value);
        const Crossing_contact crossed = met.nearest(along.value);
        const Section_sample bar = own.cut(offset);
        const auto touching = [&] {
            const material_interlaced_way beyond = ways.first[crossed.way];
            const float leaning = metal::abs(metal::sin(own.direction - beyond.direction));
            const float past = metal::max(metal::abs(along.value - crossed.place) * leaning - 0.5F * beyond.width, 0.0F);
            const float round = crossed.side > 0.0F ? metal::max(0.5F * own.width - metal::abs(offset.value), 0.0F) : 0.0F;
            return float2(past + round, crossed.side < 0.0F ? 1.0F - shaded * metal::exp(-safe_div(past, beyond.thickness, INFINITY)) : 1.0F);
        };
        const float2 near = crossed.side != 0.0F ? touching() : float2(INFINITY, 1.0F);
        return {
            .height = met.lift(along, level) + raised + coiled(0.5F, own.thickness) + rest + bar.height,
            .area = bar.covered,
            .along = Dual<2>(along.value, along.slope / narrowing),
            .offset = offset,
            .heading = bearing(2.0F * (own.direction + metal::atan(slant))),
            .contact = near.x,
            .visibility = near.y,
            .key = words.x
        };
    };

    const auto distant = [&](const uint way) -> Distant {
        const material_interlaced_way own = ways.first[way];
        const Strand_way strand = way_of(way);
        const Dual<2> along = axis(strand.turn()[0]);
        const Dual<2> across = axis(strand.turn()[1]);
        const float bend = own.bent() ? own.path(along, own.wavelength, own.wavelength).power / own.wavelength : 0.0F;
        const float straightness = metal::max(1.0F - own.sway * own.sway * bend, FLT_EPSILON);
        const bool regular = !own.bent() && own.twist <= 0.0F && strand.members == 1U;
        const Section_sample bar = own.cut(across - strand.center(0.0F), own.apart());
        const float2 climbed = fold(every, float2(0.0F), [&](const uint other, const float2 sum) {
            const Strand_way beyond = way_of(other);
            const auto crossed = [&] {
                const float upper = weave.over(way, other);
                const float rise = strand.bending(beyond);
                const float steep = 2.0F * rise * float(beyond.members) / beyond.pitch;
                return float2((2.0F * upper - 1.0F) * rise, cosine_power * 4.0F * upper * (1.0F - upper) * steep * steep / (1.0F - level));
            };
            return other != way && beyond.laid() ? sum + crossed() : sum;
        });
        const float crossways = bar.power / own.width;
        return {
            .area = regular ? bar.covered : Dual<2>(metal::min(own.width / own.apart() * metal::rsqrt(straightness), 1.0F)),
            .height = bar.height.without_unresolved_variance() + (rest + climbed.x) + hidden(across, straightness * crossways)
                      + hidden(along, own.lift * own.lift * bend + climbed.y + (1.0F - straightness) * crossways),
            .heading = bearing(2.0F * own.direction) * (2.0F * straightness - 1.0F)
        };
    };

    const auto interlaced = [&](const float finest) -> Interlacing_sample {
        const float seen = frequency_clamp(2.0F * at.footprint() / finest);
        const Distant canopy = fold(every, Distant{}, [&](const uint way, const Distant sum) {
            const auto added = [&]() -> Distant {
                const Distant own = distant(way);
                const Dual<2> front = weave.shown(way, [&](const uint other) { return distant(other).area; });
                const Dual<2> part = front * own.height.without_unresolved_variance();
                const Dual<2> shared = with<&Dual<2>::slope_covariance>(part, part.slope_covariance + front.value * own.height.slope_covariance);
                return {sum.area + front, sum.height + shared, sum.heading + front.value * own.heading};
            };
            return seen < 1.0F && ways.first[way].laid() ? added() : sum;
        });
        const auto resolved = [&]() -> Interlacing_sample {
            const Reached reached = fold(Steps<beside * interlaced_ways_limit>(beside * count), Reached{Topmost{}, INFINITY}, [&](const uint index, const Reached before) {
                const auto passed = [&]() -> Reached {
                    const Strand own = strand_at(index);
                    const Dual<2> beyond = abs(own.offset) - 0.5F * ways.first[index / beside].width;
                    return {own.area.value > 0.0F ? before.stack.with(own.height.value, index) : before.stack, min(before.edge, beyond)};
                };
                return ways.first[index / beside].laid() ? passed() : before;
            });
            const Topmost stack = reached.stack;
            const Woven woven = fold(Steps<seen_strands>(), Woven{}, [&](const uint step, const Woven before) {
                const uint lane = seen_strands - 1U - step;
                const auto laid = [&]() -> Woven {
                    const Strand own = strand_at(stack.place[lane]);
                    const float share = own.area.value;
                    const float remaining = before.largest * (1.0F - share);
                    return {
                        .height = share < 1.0F ? mix(before.height, own.height, with<&Dual<2>::variance>(own.area, share * (1.0F - share))) : own.height,
                        .area = before.area + own.area * (1.0F - before.area),
                        .heading = metal::mix(before.heading, own.heading, share),
                        .largest = metal::max(remaining, share),
                        .lane = share >= remaining ? lane : before.lane
                    };
                };
                return stack.level[lane] > -INFINITY ? laid() : before;
            });
            const bool met = woven.largest > 0.0F;
            const uint index = stack.place[woven.lane];
            const Strand front = met ? strand_at(index) : Strand{};
            return {
                .height = woven.height,
                .area = woven.area,
                .edge = reached.edge,
                .heading = safe_div(woven.heading, float2(woven.area.value)),
                .contact = met ? front.contact : INFINITY,
                .visibility = met ? front.visibility : 1.0F,
                .run = {front.along, front.offset, false},
                .key = front.key,
                .way = index / beside
            };
        };
        const Interlacing_sample far{.height = canopy.height, .area = canopy.area, .heading = safe_div(canopy.heading, float2(canopy.area.value))};
        const auto blended = [&]() -> Interlacing_sample {
            const Interlacing_sample close = resolved();
            return with<&Interlacing_sample::height, &Interlacing_sample::area, &Interlacing_sample::heading, &Interlacing_sample::visibility>(
                close, mix(far.height, close.height, Dual<2>(seen)), mix(far.area, close.area, Dual<2>(seen)), metal::mix(far.heading, close.heading, seen), metal::mix(1.0F, close.visibility, seen));
        };
        return seen <= 0.0F ? far : seen < 1.0F ? blended() : resolved();
    };
    const float finest = fold(every, INFINITY, [&](const uint way, const float least) {
        const material_interlaced_way own = ways.first[way];
        return own.laid() ? metal::min(least, own.apart()) : least;
    });
    return finest < INFINITY ? interlaced(finest) : Interlacing_sample{};
}

#endif
