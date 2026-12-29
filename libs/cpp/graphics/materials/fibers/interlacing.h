#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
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

typedef struct SUBJECT(pattern) material_crossing {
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

typedef struct SUBJECT(pattern) material_interlaced_way {
    field_section section MEANING("Section across a strand over its width, none for one known by its cover alone");
    field_section path MEANING("Course of a strand along one wavelength, its place and its bend both over that wavelength, none for one the crossings alone bend");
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

    MEANING("Mean square of the slope its path has") auto energy() const -> float { return bent() ? path.energy(1.0F) : 0.0F; }

    MEANING("Mean square of the cosine between a strand and its way") auto straightness() const -> float { return 1.0F / (1.0F + sway * sway * energy()); }

    auto course(const Dual<2> along, const float ahead) const -> Dual<2>;
    auto cut(const Dual<2> offset, const float repeat = 0.0F) const -> Dual<2>;
    auto cover(const Dual<2> offset, const float repeat = 0.0F) const -> Dual<2>;
#endif
} material_interlaced_way;

ROWS(material_interlaced_way);

typedef struct SUBJECT(pattern) material_interlacing {
    material_interlaced_way_rows ways MEANING("Ways the strands run, in the order they are laid. One alone makes an expanded or a linked sheet");
    material_crossing_rows crossings MEANING("Order in which pairs of ways pass over and under each other");
    float level PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the way between two crossings a strand runs level");
    float sunk PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of their thickness strands press into each other where they cross, as at a weld");
    uint32_t seed SEED("Draw of the strands");
#ifdef __METAL_VERSION__
    auto strand(const uint way) const -> struct Strand_way;
    auto step() const -> shading_pattern_steps;
    auto operator()(const Surface_location at, const Pattern_period period) const -> struct Interlacing_sample;
#endif
} material_interlacing;

static_assert(sizeof(material_crossing) == 24U && sizeof(material_interlaced_way) == 112U && sizeof(material_interlacing) == 48U);

#ifdef __METAL_VERSION__

struct Stacked {
    Dual<2> height MEANING("Mean height of what the pixel sees");
    Dual<2> area MEANING("Share of the pixel under any of them") = 0.0F;
    float largest MEANING("Share the piece in front takes, 0 where none is met") = 0.0F;
    uint front = 0U;
};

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

    MEANING("Numbers of the first and the last strand whose middle lies within reach of a place, of the two beside it for a reach of 0") auto near(const float place, const float reach) const
        -> float2 {
        return {below(place - reach) + float(reach > 0.0F), below(place + reach) + float(reach <= 0.0F)};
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

struct Crossing_strand {
    uint way;
    float number;
    Dual<2> along;
    Dual<2> across MEANING("Meters from its middle");
    Crossing_contacts met;
};

struct Strand_lap {
    float strands MEANING("Strands after which a tile holds the same ones again, 0 where it never does");
    float shift MEANING("Meters a strand has run on where it meets its copy there");
    float round MEANING("Meters after which it comes round to its start, 0 for one that never does");

    MEANING("Laps over the sides of a tile, each counted in runs of so many meters along the strands and in rows of so many strands") static auto of(
        const metal::float2x2 sides, const float run, const float rows = 1.0F) -> Strand_lap {
        const Lattice_tiling tiling = lattice_tiling(sides);
        return {float(tiling.period.y) * rows, float(tiling.slant) * run, float(tiling.period.x) * run};
    }

    MEANING("Number of the strand that stands for one on the tile, then the meters along it that one moves on to get there") auto homed(const float number) const -> float2 {
        const float turns = strands > 0.0F ? metal::floor((number + 0.5F) / strands) : 0.0F;
        return {number - turns * strands, -turns * shift};
    }
};

template <typename Way_of>
struct Strand_crossings {
    uint count;
    Way_of way_of;
    material_crossing_rows crossings;
    metal::float2x2 stated MEANING("Takes a place on the tile to its place in the pattern");
    metal::float2x2 cell MEANING("Steps after which it comes round, in its own frame");
    metal::array<int2, 2> steps MEANING("Times each is taken from edge to edge of the tile");

    // --- [WAYS]

    MEANING("Folds the ways that hold strands") template <typename State, typename Step>
    [[gnu::always_inline]] auto folded(const State start, const Step step) const -> State {
        return fold(Steps<interlaced_ways_limit>(count), start, [&](const uint way, const State held) __attribute__((always_inline)) {
            const Strand_way own = way_of(way);
            return own.laid() ? step(held, way, own) : held;
        });
    }

    auto moved(const uint way, const float2 travel) const -> float {
        const Strand_way own = way_of(way);
        return metal::rint(metal::dot(own.turn()[1], travel) / own.pitch) * float(own.members);
    }

    auto sides() const -> metal::float2x2 { return {cell * float2(steps[0]), cell * float2(steps[1])}; }

    auto repeat() const -> metal::float2x2;

    MEANING("How the strands of a way come round on the tile") auto lap(const uint way) const -> Strand_lap {
        constexpr float finest = 0x1p-20F;
        const metal::float2x2 tile = sides();
        const float2 run = way_of(way).turn()[0] * tile;
        const float unit = metal::length(run) * finest;
        return Strand_lap::of({float2(safe_div(run.x, unit), moved(way, tile[0])), float2(safe_div(run.y, unit), moved(way, tile[1]))}, unit);
    }

    auto numbered(const uint way, const float number) const -> uint {
        const metal::float2x2 tile = sides();
        const float round = float(shared_step(uint2(uint(metal::abs(moved(way, tile[0]))), uint(metal::abs(moved(way, tile[1]))))));
        return as_type<uint>(int(round > 0.0F ? number - round * metal::floor(number / round) : number));
    }

    // --- [ORDER]

    template <typename Value, typename Asked>
    [[gnu::always_inline]] auto named(const uint way, const uint other, const Value none, const Asked asked) const -> Value {
        return fold(Steps<field_rows_limit>(crossings.count), none, [&](const uint index, const Value held) {
            const material_crossing order = crossings.first[index];
            const bool turned = order.first == other + 1U && order.second == way + 1U;
            return turned || (order.first == way + 1U && order.second == other + 1U) ? asked(order, turned) : held;
        });
    }

    auto side(const uint way, const uint other, const float number, const float crossed) const -> float {
        return named(way, other, way > other ? 1.0F : -1.0F, [&](const material_crossing order, const bool turned) { return turned ? -order.side(crossed, number) : order.side(number, crossed); });
    }

    auto over(const uint way, const uint other) const -> float {
        return named(way, other, float(way > other), [](const material_crossing order, const bool turned) {
            const float share = safe_div(float(order.over), float(order.over + order.under), 0.5F);
            return turned ? 1.0F - share : share;
        });
    }

    MEANING("Meters a strand bends below and above the middle of the sheet where others cross it") auto bends(const uint way) const -> float2 {
        const Strand_way own = way_of(way);
        return folded(float2(0.0F), [&](const float2 most, const uint other, const Strand_way beyond) {
            const auto bent = [&] {
                const float2 passed = named(way, other, float2(float(way < other), float(way > other)), [](const material_crossing order, const bool turned) {
                    const float2 strands(float(order.under), float(order.over));
                    return turned ? strands.yx : strands;
                });
                return metal::max(most, own.bending(beyond) * float2(passed > 0.0F));
            };
            return other != way ? bent() : most;
        });
    }

    auto met(const uint way, const float number, const float along) const -> Crossing_contacts {
        const Strand_way own = way_of(way);
        const metal::float2x2 turn = own.turn();
        const float center = own.center(number);
        return folded(Crossing_contacts{}, [&](const Crossing_contacts found, const uint other, const Strand_way beyond) {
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
            return other != way && metal::abs(leaning) > FLT_EPSILON ? touched() : found;
        });
    }

    // --- [STRANDS]

    MEANING("A strand beside a place of the pattern that changes so much from one step to the next") [[gnu::always_inline]] auto strand(
        const uint way, const float number, const float2 site, const metal::float2x2 change) const -> Crossing_strand {
        const Strand_way own = way_of(way);
        const metal::float2x2 turn = own.turn();
        const Dual<2> along(metal::dot(site, turn[0]), turn[0] * change);
        return {way, number, along, {metal::dot(site, turn[1]) - own.center(number), turn[1] * change}, met(way, number, along.value)};
    }

    MEANING("Folds the strands of every way whose middle lies within its reach of a place, or the two beside it for a reach of 0") template <uint Most, typename State, typename Reach, typename Step>
    [[gnu::always_inline]] auto walked(const State start, const float2 site, const metal::float2x2 change, const Reach reach, const Step step) const -> State {
        return folded(start, [&](const State held, const uint way, const Strand_way own) __attribute__((always_inline)) {
            const float2 near = own.near(metal::dot(site, own.turn()[1]), reach(way));
            return fold(Steps<Most>(near.y - near.x + 1.0F), held, [&](const uint index, const State before) __attribute__((always_inline)) {
                return step(before, strand(way, near.x + float(index), site, change));
            });
        });
    }

    MEANING("Folds the ways as they show from afar, each with the share of the face it keeps where the others lie over it") template <typename State, typename Cover, typename Step>
    [[gnu::always_inline]] auto shown(const State start, const Cover cover, const Step step) const -> State {
        return folded(start, [&](const State held, const uint way, const Strand_way) __attribute__((always_inline)) {
            const auto left = folded(cover(way), [&](const auto open, const uint other, const Strand_way) { return other != way ? open * (1.0F - cover(other) * (1.0F - over(way, other))) : open; });
            return step(held, way, left);
        });
    }
};

struct Interlacing_sample {
    Dual<2> height MEANING("Mean height over the plane the strands rest on, 0 in the openings");
    Dual<2> area MEANING("Share of the pixel under strands");
    Dual<2> edge MEANING("Meters beyond the nearest strand, negative on one, the largest distance when there are no strands") = FLT_MAX;
    float2 heading MEANING("Cosine and sine of twice the direction of the strands in view, 0 where they cancel");
    float contact MEANING("Meters through the air from the strand in view to the one that crosses it") = INFINITY;
    float visibility MEANING("Share of the sky the strand that passes over leaves the one in view") = 1.0F;
    Strand_guide run MEANING("Meters along the strand in view and from its middle, its tile the length after which it comes round") = {};
    uint key = 0U;
    uint way = 0U;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STACKS]

MEANING("Lays the pieces of a ranking over each other from the lowest up. Shown gives the height and the area of one") template <uint Kept, typename Shown>
static inline auto stacked(const Ranking<Kept> ranked, const Dual<2> ground, const Shown shown) -> Stacked {
    return fold(Steps<Kept>(), Stacked{ground}, [&](const uint step, const Stacked below) {
        const uint rank = Kept - 1U - step;
        const auto laid = [&]() -> Stacked {
            const uint piece = ranked.visit(rank);
            const auto own = shown(piece);
            const float share = own.area.value;
            const float remaining = below.largest * (1.0F - share);
            return {
                share < 1.0F ? mix(below.height, own.height, with<&Dual<2>::variance>(own.area, share * (1.0F - share))) : own.height,
                below.area + own.area * (1.0F - below.area),
                metal::max(remaining, share),
                share >= remaining ? piece : below.front
            };
        };
        return ranked.order(rank) < INFINITY ? laid() : below;
    });
}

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
                        const uint rounds = cycle / shared_step(uint2(uint(metal::abs(change)) % cycle, cycle));
                        return held / shared_step(uint2(held, rounds)) * rounds;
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

MEANING("Crossings of a list of ways, closed over the sides of a tile") template <typename Way_of>
[[gnu::always_inline]] static inline auto strand_crossings(const uint count, const Way_of way_of, const material_crossing_rows crossings, const Pattern_period period) -> Strand_crossings<Way_of> {
    const Strand_crossings<Way_of> open{metal::min(count, interlaced_ways_limit), way_of, crossings, metal::float2x2(1.0F), metal::float2x2(0.0F), {{int2(0), int2(0)}}};
    const auto closed = [&]() -> Strand_crossings<Way_of> {
        const metal::float2x2 cell = open.repeat();
        const Repeating_lattice lattice = repeating(cell, period);
        return {open.count, way_of, crossings, lattice.stated, cell, lattice.steps};
    };
    return count > 0U && metal::any(period.length > 0.0F) ? closed() : open;
}

// --- [STRANDS]

inline auto material_interlaced_way::course(const Dual<2> along, const float ahead) const -> Dual<2> { return bent() ? path(along + ahead * wavelength, wavelength, wavelength) : Dual<2>(); }

inline auto material_interlaced_way::cut(const Dual<2> offset, const float repeat) const -> Dual<2> { return section.corners.count > 0U ? section(offset, width, repeat) : Dual<2>(0.5F * thickness); }

inline auto material_interlaced_way::cover(const Dual<2> offset, const float repeat) const -> Dual<2> {
    return repeat > 0.0F ? periodic_coverage(offset, repeat, width) : outline_coverage(offset, width);
}

inline auto material_interlacing::strand(const uint way) const -> Strand_way {
    const material_interlaced_way own = ways.first[way];
    const Strand_way held{
        own.direction, own.pitch, own.shift, own.spacing, metal::max(own.grouped, 1U), 0.5F * own.thickness * (1.0F - sunk), own.crimp, own.bent() ? own.wavelength : 0.0F, own.advance
    };
    return own.laid() ? held : Strand_way{};
}

inline auto material_interlacing::step() const -> shading_pattern_steps {
    const metal::float2x2 cell = strand_crossings(ways.count, [&](const uint way) { return strand(way); }, crossings, Pattern_period{}).repeat();
    return {cell[0], cell[1], 0.0F};
}

[[gnu::always_inline]] inline auto material_interlacing::operator()(const Surface_location at, const Pattern_period period) const -> Interlacing_sample {
    constexpr uint beside = 2U;
    constexpr float parted = 0.35F;
    constexpr float shaded = 0.5F;
    constexpr float cosine_power = 0.125F * M_PI_F * M_PI_F;

    struct Reached {
        Ranking<4U> strands;
        Dual<2> edge;
    };

    const auto weave = strand_crossings(ways.count, [&](const uint way) { return strand(way); }, crossings, period.on(at));
    const float2 site = weave.stated * at.point.xy;
    const metal::float2x2 pixel = weave.stated * metal::float2x2(at.dx.xy, at.dy.xy);
    const auto axis = [&](const float2 heading) { return Dual<2>(metal::dot(site, heading), heading * pixel); };
    const float finest = weave.folded(INFINITY, [&](const float least, const uint way, const Strand_way) { return metal::min(least, ways.first[way].apart()); });
    const float rest = weave.folded(0.0F, [&](const float deepest, const uint way, const Strand_way) {
        const material_interlaced_way own = ways.first[way];
        const float2 waved = own.bent() ? own.path.levels() * (own.lift * own.wavelength) : float2(0.0F);
        return metal::max(deepest, weave.bends(way).x + (own.twist > 0.0F ? 1.0F : 0.5F) * own.thickness - metal::min3(waved.x, waved.y, 0.0F));
    });

    const auto drawn = [&](const Crossing_strand laid) __attribute__((always_inline)) -> Interlacing_sample {
        return by_reference([&]() __attribute__((always_inline)) -> Interlacing_sample {
            const material_interlaced_way own = ways.first[laid.way];
            const Dual<2> along = laid.along;
            const uint4 words = pcg(uint4(weave.numbered(laid.way, laid.number), seed, laid.way, 0U));
            const float2 forward = along.slope * safe_div(1.0F, metal::length_squared(along.slope));
            const Dual<2> phase = along + own.advance * own.wavelength * laid.number;
            const Dual<2> path = own.course(phase, 0.0F);
            const Dual<2> raised = own.lift == 0.0F ? Dual<2>() : (own.lead > 0.0F ? own.course(phase, own.lead) : path) * own.lift;
            const float together = 1.0F - metal::smoothstep(0.0F, parted, metal::abs(own.sway * metal::dot(path.slope, forward)));
            const auto coiled = [&](const float quarter, const float reach)
                                    __attribute__((always_inline)) { return own.twist > 0.0F ? cospi(along * (2.0F / own.twist) + (laid.number - quarter)) * (0.5F * reach * together) : Dual<2>(); };
            const float drift = own.tolerance > 0.0F ? own.tolerance * normal_quantile(unit_draws(words)).x : 0.0F;
            const Dual<2> aside = path * own.sway + coiled(0.0F, own.width) + drift;
            const float slant = metal::dot(aside.slope, forward);
            const float narrowing = metal::rsqrt(1.0F + slant * slant);
            const Dual<2> offset = (laid.across - aside) * Dual<2>(narrowing, aside.curvature * forward * (-slant * narrowing * narrowing * narrowing));

            const Crossing_contact crossed = laid.met.nearest(along.value);
            const auto touching = [&] {
                const material_interlaced_way beyond = ways.first[crossed.way];
                const float leaning = metal::abs(metal::sin(own.direction - beyond.direction));
                const float past = metal::max(metal::abs(along.value - crossed.place) * leaning - 0.5F * beyond.width, 0.0F);
                const float round = crossed.side > 0.0F ? metal::max(0.5F * own.width - metal::abs(offset.value), 0.0F) : 0.0F;
                return float2(past + round, crossed.side < 0.0F ? 1.0F - shaded * metal::exp(-safe_div(past, beyond.thickness, INFINITY)) : 1.0F);
            };
            const float2 near = crossed.side != 0.0F ? touching() : float2(INFINITY, 1.0F);
            return {
                .height = laid.met.lift(along, level) + raised + coiled(0.5F, own.thickness) + rest + own.cut(offset),
                .area = own.cover(offset),
                .edge = abs(offset) - 0.5F * own.width,
                .heading = bearing(2.0F * (own.direction + metal::atan(slant))),
                .contact = near.x,
                .visibility = near.y,
                .run = {Dual<2>(along.value, along.slope / narrowing), offset, false},
                .key = words.x,
                .way = laid.way
            };
        });
    };

    const auto covered = [&](const uint way) -> Dual<2> {
        const material_interlaced_way own = ways.first[way];
        const Strand_way strand = weave.way_of(way);
        const bool regular = !own.bent() && own.twist <= 0.0F && strand.members == 1U;
        return regular ? own.cover(axis(strand.turn()[1]) - strand.center(0.0F), own.apart()) : Dual<2>(metal::min(own.width / own.apart() * metal::rsqrt(own.straightness()), 1.0F));
    };
    const auto distant = [&]() __attribute__((always_inline)) -> Interlacing_sample {
        const auto added = [&](const Interlacing_sample sum, const uint way, const Dual<2> front) __attribute__((always_inline)) -> Interlacing_sample {
            const material_interlaced_way own = ways.first[way];
            const Strand_way strand = weave.way_of(way);
            const Dual<2> across = axis(strand.turn()[1]);
            const float straightness = own.straightness();
            const float crossways = own.section.energy();
            const float2 climbed = weave.folded(float2(0.0F), [&](const float2 most, const uint other, const Strand_way beyond) {
                const float upper = weave.over(way, other);
                const float rise = strand.bending(beyond);
                const float steep = 2.0F * rise * float(beyond.members) / beyond.pitch;
                return other != way ? most + float2((2.0F * upper - 1.0F) * rise, cosine_power * 4.0F * upper * (1.0F - upper) * steep * steep / (1.0F - level)) : most;
            });
            const Dual<2> height = own.cut(across - strand.center(0.0F), own.apart()).without_unresolved_variance() + (rest + climbed.x);
            const Dual<2> lost =
                unresolved_slopes(across, straightness * crossways) + unresolved_slopes(axis(strand.turn()[0]), own.lift * own.lift * own.energy() + climbed.y + (1.0F - straightness) * crossways);
            const Dual<2> part = front * height;
            return with<&Interlacing_sample::height, &Interlacing_sample::area, &Interlacing_sample::heading>(sum,
                sum.height + with<&Dual<2>::slope_covariance>(part, part.slope_covariance + front.value * lost.slope_covariance),
                sum.area + front,
                sum.heading + front.value * (2.0F * straightness - 1.0F) * bearing(2.0F * own.direction));
        };
        const Interlacing_sample canopy = weave.shown(Interlacing_sample{}, covered, added);
        return with<&Interlacing_sample::heading>(canopy, safe_div(canopy.heading, float2(canopy.area.value)));
    };

    const auto interlaced = [&]() __attribute__((always_inline)) -> Interlacing_sample {
        const float seen = frequency_clamp(2.0F * at.footprint() / finest);
        const auto first = [&](const uint way) {
            const Strand_way own = weave.way_of(way);
            return own.near(metal::dot(site, own.turn()[1]), 0.0F).x;
        };
        const auto ranked = [&](const uint visit) __attribute__((always_inline)) { return weave.strand(visit / beside, first(visit / beside) + float(visit % beside), site, pixel); };
        const auto visited = [&](const Reached before, const Crossing_strand& laid) -> Reached {
            const Interlacing_sample own = drawn(laid);
            const uint visit = beside * laid.way + uint(laid.number - first(laid.way));
            return {seen > 0.0F && own.area.value > 0.0F ? before.strands.met(-own.height.value, visit) : before.strands, min(before.edge, own.edge)};
        };
        const Reached reached = weave.walked<beside>(Reached{{}, FLT_MAX}, site, pixel, [](const uint) { return 0.0F; }, visited);
        const auto resolved = [&]() __attribute__((always_inline)) -> Interlacing_sample {
            const Stacked woven = stacked(reached.strands, 0.0F, [&](const uint visit) __attribute__((always_inline)) { return drawn(ranked(visit)); });
            const auto fronted = [&]() __attribute__((always_inline)) -> Interlacing_sample {
                const Crossing_strand front = ranked(woven.front);
                const Interlacing_sample own = drawn(front);
                const Strand_lap lap = weave.lap(front.way);
                const metal::float2x2 tile(float2(lap.round, 0.0F), float2(0.0F));
                return with<&Interlacing_sample::run>(own, Strand_guide{own.run.along + lap.homed(front.number).y, own.run.across, false, period.stretch, tile});
            };
            return with<&Interlacing_sample::height, &Interlacing_sample::area>(woven.largest > 0.0F ? fronted() : Interlacing_sample{}, woven.height, woven.area);
        };
        const Interlacing_sample far = seen < 1.0F ? distant() : Interlacing_sample{};
        const Interlacing_sample close = seen > 0.0F ? resolved() : Interlacing_sample{};
        const auto blended = [&]() __attribute__((always_inline)) -> Interlacing_sample {
            return with<&Interlacing_sample::height, &Interlacing_sample::area, &Interlacing_sample::heading, &Interlacing_sample::visibility>(
                close, mix(far.height, close.height, Dual<2>(seen)), mix(far.area, close.area, Dual<2>(seen)), metal::mix(far.heading, close.heading, seen), metal::mix(1.0F, close.visibility, seen));
        };
        return with<&Interlacing_sample::edge>(seen <= 0.0F ? far : seen < 1.0F ? blended() : close, reached.edge);
    };
    return finest < INFINITY ? interlaced() : Interlacing_sample{};
}

#endif
