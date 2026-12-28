#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "field.h"
#include "graphics/shading/primitives.h"
#include "repeats.h"
#ifdef __METAL_VERSION__
#include "filtered.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CORNERS]

typedef struct field_section_corner {
    float place PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Place across the section of the point where its two flats would meet, over the size the section is formed at") USUAL(-1.0F, 1.0F)
        SUBJECT(form);
    float height PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Height of that point, over the same size or over the depth of a figure that states one") USUAL(-1.0F, 2.0F) SUBJECT(form);
    float radius PARAMETER(
        parameter_unit_one, 0.0F, INFINITY, "Radius it is bent to, over the size places count in, 0 for a sharp one. A radius the flats beside it leave no room for is as large as they allow")
        USUAL(0.0F, 1.0F) SUBJECT(form);
} field_section_corner;

ROWS(field_section_corner);

static_assert(sizeof(field_section_corner) == 12U && alignof(field_section_corner) == 4U);

// --- [OUTLINES]

typedef struct SUBJECT(form) field_section {
    field_section_corner_rows corners MEANING("Corners in the order the outline is drawn. One can stand above the last for a wall, or behind it where a seam folds over itself. Fewer than 2 leave the "
                                              "face flat");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 to repeat them on the other side of place 0, a first corner at 0 staying one");
    uint32_t closed PARAMETER(parameter_unit_one, 0, 1, "1 to join the last corner to the first, as round a wire or a tube, 0 for a face that runs on level at both ends");
#ifdef __METAL_VERSION__
    auto stated() const -> bool { return corners.count > 1U || (corners.count == 1U && mirrored != 0U && corners.first[0].place != 0.0F); }

    auto operator()(const Dual<2> across, const float size, const float repeat = 0.0F) const -> Dual<2>;
    auto energy(const float repeat = 0.0F) const -> float;
    auto levels() const -> float2;
#endif
} field_section;

static_assert(sizeof(field_section) == 24U && alignof(field_section) == 8U);

// --- [RIBS]

typedef struct field_pressing {
    field_section_corner_rows corners
        MEANING("One rib as it is drawn from seam to seam, places and radii over that distance, by rising place. The first corner stands on the seam. Fewer than 2 give a round") SUBJECT(relief);
    packed_float2 pitch PARAMETER(
        parameter_unit_drawing, 0.0F, INFINITY, "Distance from seam to seam across the ribs and along them, in the unit of the place. A second distance of 0 runs the ribs on without end")
        SUBJECT(pattern) PER_PIECE;
    packed_float2 origin PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place where two seams cross") SUBJECT(pattern);
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction across the ribs") USUAL(-3.1415927F, 3.1415927F) SUBJECT(pattern) PER_PIECE;
    float depth PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Rise of a height of 1 above the seams, below 0 for flutes that meet in ridges") SUBJECT(relief);
    float fillet PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius added to that of every corner, as by the tip of the tool that cut them") SUBJECT(relief);
    float crossing PARAMETER(parameter_unit_one,
        0.0F,
        2.0F,
        "How ribs cut both ways meet. They run on through each other at 0, swell out of level seams as cushions do at 1, and keep flat faces to straight mitres as the points of a knurl do at 2")
        SUBJECT(relief);
    float alternation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "What every other rib or block does: rise like its neighbors at 0, lie flat at one half, sink as far as they rise at 1")
        SUBJECT(pattern);
    float skew PARAMETER(parameter_unit_radian, -1.5F, 1.5F, "Turn of the second ribs from square to the first, as of the two spirals of a knurl") SUBJECT(pattern) PER_PIECE;
    uint32_t path FIELD("Field whose first two lanes give the distance across the ribs and along them, as beside a drawn seam or round a handle, counted from 1, 0 for straight ribs");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
    auto operator()(const Surface_location& at, Pattern_period period, const device field_section_corner* drawn) const -> Dual<2>;
    auto operator()(Dual<2> x, Dual<2> y, const device field_section_corner* drawn) const -> Dual<2>;
    auto steps() const -> shading_pattern_steps;
    auto levels(const device field_section_corner* drawn) const -> float2;

private:
    auto pressed(Dual<2> across, Dual<2> along, const device field_section_corner* drawn) const -> Dual<2>;

public:
#endif
} field_pressing;

static_assert(sizeof(field_pressing) == 64U && alignof(field_pressing) == 8U && __builtin_offsetof(field_pressing, depth) == 36U);

#ifdef __METAL_VERSION__

// --- [SECTIONS]

struct Crowned_shape {
    float fullness MEANING("Power by which it falls from its crown at 0 to its foot at 1: 1 a ridge, 2 round, more flatter with steeper sides");
    bool level MEANING("It stays level before its crown, in place of falling to a second foot at -1");

    auto away(const float x) const -> float { return level ? metal::saturate(x) : metal::min(metal::abs(x), 1.0F); }

    auto feature() const -> float { return 1.0F / metal::max(fullness, 1.0F); }

    auto integral(const float x) const -> float4 {
        const float place = away(x);
        const float side = x < 0.0F ? -1.0F : 1.0F;
        const float fallen = metal::powr(place, fullness);
        const float2 under = place * float2(1.0F - fallen / (fullness + 1.0F), 1.0F - fallen * (2.0F / (fullness + 1.0F) - fallen / (2.0F * fullness + 1.0F)));
        return float4(level && x < 0.0F ? float2(x) : side * under, 1.0F - fallen, metal::abs(x) < 1.0F ? -side * fullness * safe_div(fallen, place) : 0.0F);
    }

    auto steepness(const float x) const -> float {
        const float fallen = metal::powr(away(x), fullness);
        return (x < 0.0F ? -1.0F : 1.0F) * fullness * fullness / metal::max(2.0F * fullness - 1.0F, 0x1p-4F) * safe_div(fallen * fallen, away(x));
    }

    auto bend(const float x) const -> float {
        constexpr float nearest = 0x1p-10F;
        return x > (level ? 0.0F : -1.0F) && x < 1.0F ? fullness * (1.0F - fullness) * metal::powr(metal::max(away(x), nearest), fullness - 2.0F) : 0.0F;
    }
};

struct Developed_section {
    float girth MEANING("Way along the outline from its start to the point in view");
    float whole MEANING("Way along all of it, or along one repeat");
    float stretch MEANING("Outline over the distance it covers") = 1.0F;
    float place MEANING("Share of the way across the flat in view");
    float flat MEANING("Width of that flat, 0 on a bend");
    uint piece MEANING("Number of that flat or bend along the outline, the same in every repeat");
};

struct Drawn_corners {
    const device field_section_corner* first;

    auto operator()(const uint index) const -> field_section_corner { return first[index]; }
};

struct Section_part {
    float3 sum MEANING("Height, its square and the squared slope, each summed across the part");
    float2 left MEANING("Height and sine of the slope at its left end");
    float2 right MEANING("The same at its right end");

    static auto cosine(const float sine) -> float { return metal::sqrt(metal::max(1.0F - sine * sine, FLT_EPSILON)); }

    MEANING("Squared slope a far view takes for roughness, as if none were steeper than 2, since a wall shows nothing from above") static auto hidden(const float squared_slope) -> float {
        return metal::min(squared_slope, 4.0F);
    }

    static auto end(const float2 met) -> float3 { return Section_span::end(met.x, met.y * metal::rsqrt(metal::max(1.0F - met.y * met.y, FLT_EPSILON))); }
};

struct Section_flat {
    float start;
    float width;
    float level MEANING("Height at its left end");
    float rise;
    float2 heading MEANING("Cosine and sine of its slope");

    static constexpr auto flat() -> bool { return true; }

    auto climb() const -> float { return metal::abs(rise); }

    auto length(const float along) const -> float { return along / heading.x; }

    auto at(const float along) const -> float { return level + along * (rise / width); }

    auto met(const float along, const float lost) const -> Section_moments { return Section_moments::at(at(along), rise / width, 0.0F, lost); }

    auto extremes() const -> float2 { return float2(level, level + rise); }

    auto over(const float near, const float far) const -> Section_part {
        const float slope = rise / width;
        const float run = far - near;
        const float risen = slope * run;
        const float first = level + slope * near;
        const float middle = first + 0.5F * risen;
        return {run * float3(middle, middle * middle + risen * risen / 12.0F, Section_part::hidden(slope * slope)), float2(first, heading.y), float2(first + risen, heading.y)};
    }
};

struct Section_arc {
    float start;
    float width;
    float level MEANING("Height at its left end");
    float bent MEANING("Change of the sine of its slope along the way, one over its radius");
    float2 heading MEANING("Cosine and sine of its slope at that end");

    static constexpr auto flat() -> bool { return false; }

    auto sine(const float along) const -> float { return heading.y + bent * along; }

    auto climb() const -> float { return metal::abs(at(width) - level); }

    auto length(const float along) const -> float {
        const float chord = metal::length(float2(along, at(along) - level));
        const float turned = metal::min(0.5F * metal::abs(bent) * chord, 1.0F);
        return chord * safe_div(metal::asin(turned), turned, 1.0F);
    }

    auto at(const float along) const -> float { return level + along * (heading.y + sine(along)) / (heading.x + Section_part::cosine(sine(along))); }

    auto met(const float along, const float lost) const -> Section_moments {
        const float upright = Section_part::cosine(sine(along));
        return Section_moments::at(at(along), sine(along) / upright, bent / (upright * upright * upright), lost);
    }

    auto extremes() const -> float2 {
        const float last = at(width);
        const float turning = heading.y * sine(width) < 0.0F ? at(-heading.y / bent) : level;
        return float2(metal::min3(level, last, turning), metal::max3(level, last, turning));
    }

    auto over(const float near, const float far) const -> Section_part {
        const float2 sines(sine(near), sine(far));
        const float2 cosines(Section_part::cosine(sines.x), Section_part::cosine(sines.y));
        const float2 chord(cosines.x + cosines.y, sines.x + sines.y);
        const float whole = metal::length(chord);
        const float inverse = 1.0F / chord.x;
        const float slope = chord.y * inverse;
        const float leaning = 1.0F + slope * slope;
        const float lost = 1.0F - 0.5F * whole;
        const float run = far - near;
        const float risen = slope * run;
        const float turned = bent * run;
        const float share = 1.0F / 3.0F + lost * (0.2203F + 0.2264F * lost * lost);
        const float spread = 1.0F / 15.0F + lost * (0.0821F + 0.171F * lost * lost);
        const float sag = 0.25F * turned * run * leaning * whole * inverse * share;
        const float first = level + near * (heading.y + sines.x) / (heading.x + cosines.x);
        const float middle = first + 0.5F * risen - sag;
        const float bow = turned * run * leaning;
        const float variance = metal::fdim(risen * risen / 12.0F + 0.125F * bow * bow * spread, sag * sag);
        const float steep = (metal::dot(sines, sines) + sines.x * sines.y) / 3.0F;
        return {run * float3(middle, middle * middle + variance, Section_part::hidden(steep / metal::max(1.0F - steep, FLT_EPSILON))), float2(first, sines.x), float2(first + risen, sines.y)};
    }
};

template <typename Corners, bool Rising>
struct Drawn_section {
    Corners corners;
    int used MEANING("Corners as they are listed");
    int reflected MEANING("Corners repeated on the other side of place 0");
    bool centered MEANING("The first corner stands on place 0 and is not repeated");
    bool reversed MEANING("It is drawn from right to left");
    bool joined MEANING("The last corner leads back to the first");
    float period MEANING("Distance after which it repeats, 0 for one that stands alone");
    float2 bounds;

    struct Flank {
        float2 heading;
        float span;
    };

    struct Bend {
        float2 entry;
        float2 exit;
        float2 before;
        float2 after;
        float bent MEANING("One over its radius, below 0 where it turns down, 0 for a sharp corner");

        auto level(const float place) const -> float { return bent != 0.0F ? Section_arc{entry.x, exit.x - entry.x, entry.y, bent, before}.at(place - entry.x) : entry.y; }
    };

    struct Run {
        Section_part part{float3(0.0F), float2(0.0F), float2(0.0F)};
        float2 span = float2(INFINITY, -INFINITY);
        float seen = 0.0F;

        auto at(const float place) const -> float { return metal::mix(part.left.x, part.right.x, metal::saturate(safe_div(place - span.x, span.y - span.x))); }

        auto joined(const float2 reach, const Section_part next) const -> Run {
            return {
                {part.sum + next.sum, reach.x < span.x ? next.left : part.left, reach.y > span.y ? next.right : part.right},
                float2(metal::min(span.x, reach.x), metal::max(span.y, reach.y)),
                seen + (reach.y - reach.x)
            };
        }

        auto over(const Run other) const -> Run {
            const auto stacked = [&]() -> Run {
                const float2 shared(metal::max(span.x, other.span.x), metal::min(span.y, other.span.y));
                const float middle = 0.5F * (shared.x + shared.y);
                const bool above = other.at(middle) > at(middle);
                const Run upper = above ? other : *this;
                const Run lower = above ? *this : other;
                const float left = 1.0F - metal::saturate((shared.y - shared.x) / lower.seen);
                return {
                    {upper.part.sum + lower.part.sum * left, lower.span.x < upper.span.x ? lower.part.left : upper.part.left, lower.span.y > upper.span.y ? lower.part.right : upper.part.right},
                    float2(metal::min(span.x, other.span.x), metal::max(span.y, other.span.y)),
                    upper.seen + left * lower.seen
                };
            };
            return other.seen <= 0.0F ? *this : seen <= 0.0F ? other : stacked();
        }
    };

    static auto of(const Corners listed, const uint count, const float period, const bool doubled, const bool joined) -> Drawn_section {
        const auto place = [&](const uint index) { return listed(index).place; };
        const float2 ends = Rising && period > 0.0F ? float2(0.0F, period) : float2(place(0U), place(count - 1U));
        const float2 bounds = Rising ? ends : fold(Steps<field_rows_limit>(count), float2(INFINITY, -INFINITY), [&](const uint index, const float2 held) {
            const float2 own = doubled ? float2(-metal::abs(place(index)), metal::abs(place(index))) : float2(place(index));
            return float2(metal::min(held.x, own.x), metal::max(held.y, own.y));
        });
        const bool centered = doubled && metal::abs(ends.x) <= 0x1p-15F * metal::max(bounds.y, period);
        return {listed, int(count), doubled ? int(count) - int(centered) : 0, centered, !Rising && ends.y < (doubled ? -ends.y : ends.x), joined, period, bounds};
    }

    auto extent() const -> float { return metal::max3(metal::abs(bounds.x), metal::abs(bounds.y), period); }

    auto finest(const float = 0.0F) const -> float { return 0x1p-15F * extent(); }

    auto narrowest() const -> float { return 0x1p-20F * extent(); }

    auto wraps() const -> bool { return period > 0.0F || joined; }

    // --- [CORNERS]

    auto corner(const int index) const -> field_section_corner {
        constexpr float level = 0x1p10F;
        const int whole = used + reflected;
        const int beyond = metal::min(index, 0) + metal::max(index - whole + 1, 0);
        const int lap = int(index >= whole) + int(index >= 2 * whole) - int(index < 0);
        const int place = wraps() ? index - lap * whole : index - beyond;
        const int side = (reversed ? whole - 1 - place : place) - reflected;
        const field_section_corner own = corners(uint(side < 0 ? int(centered) - 1 - side : side));
        const float shift = joined ? 0.0F : period > 0.0F ? period * float(lap) : level * extent() * float(beyond);
        return {(centered && side == 0 ? 0.0F : side < 0 ? -own.place : own.place) + shift, own.height, wraps() || beyond == 0 ? own.radius : 0.0F};
    }

    auto flank(const field_section_corner from, const field_section_corner to, const float2 before) const -> Flank {
        const float2 run(to.place - from.place, to.height - from.height);
        const float square = metal::length_squared(run);
        const float inverse = metal::rsqrt(square + FLT_MIN);
        return square > finest() * finest() ? Flank{run * inverse, square * inverse} : Flank{before, 0.0F};
    }

    MEANING("Tangent of half the turn between two flanks") static auto turned(const float2 before, const float2 after) -> float {
        constexpr float returning = 0x1p24F;
        const float across = metal::any(before != 0.0F) ? wedge(before, after) : 0.0F;
        return safe_div(across, 1.0F + metal::dot(before, after), metal::copysign(returning, across));
    }

    MEANING("Share of two bends the flank between them has room for") static auto room(const Flank between, const float near, const float far) -> float {
        return metal::min(safe_div(between.span, near + far, 1.0F), 1.0F);
    }

    static auto bend(const field_section_corner own, const float2 before, const float2 after, const float turn, const float reach) -> Bend {
        const float2 point(own.place, own.height);
        return {point - reach * before, point + reach * after, before, after, safe_div(turn, reach)};
    }

    MEANING("Height it is drawn at over its first corner") auto seam() const -> float {
        const field_section_corner own = corner(0);
        return own.radius > 0.0F ? opening().level(own.place) : own.height;
    }

    MEANING("Bend at the first corner, where the outline starts") auto opening() const -> Bend {
        const field_section_corner last = corner(-1);
        const field_section_corner own = corner(0);
        const field_section_corner next = corner(1);
        const Flank far = flank(corner(-2), last, float2(0.0F));
        const Flank back = flank(last, own, far.heading);
        const Flank ahead = flank(own, next, back.heading);
        const float turn = turned(back.heading, ahead.heading);
        const float reach = own.radius * metal::abs(turn);
        const float near = last.radius * metal::abs(turned(far.heading, back.heading));
        const float beyond = next.radius * metal::abs(turned(ahead.heading, flank(next, corner(2), ahead.heading).heading));
        return bend(own, back.heading, ahead.heading, turn, reach * metal::min(room(back, near, reach), room(ahead, reach, beyond)));
    }

    template <typename State, typename Step>
    [[gnu::always_inline]] auto walked(const State held, const Step step, const float end = INFINITY) const -> State {
        struct Walk {
            State state;
            field_section_corner own;
            field_section_corner next;
            Flank ahead;
            float2 before;
            float2 from;
            float turn MEANING("Tangent of half the turn at its own corner");
            float left MEANING("Share of its bend the flank behind has room for");
        };

        const int first = wraps() ? 0 : -1;
        const int last = used + reflected - first;
        const auto flat = [&](const State state, const float2 from, const float2 to, const float2 heading) __attribute__((always_inline)) {
            const bool ahead = Rising || to.x > from.x;
            const Section_flat piece = ahead ? Section_flat{from.x, to.x - from.x, from.y, to.y - from.y, heading} : Section_flat{to.x, from.x - to.x, to.y, from.y - to.y, -heading};
            return step(state, piece, ahead ? 1.0F : -1.0F);
        };
        const auto arc = [&](const State state, const float2 from, const float2 to, const float2 leaving, const float2 arriving, const float bent) __attribute__((always_inline)) {
            const bool ahead = Rising || to.x > from.x;
            const Section_arc piece = ahead ? Section_arc{from.x, to.x - from.x, from.y, bent, leaving} : Section_arc{to.x, from.x - to.x, to.y, -bent, -arriving};
            return step(state, piece, ahead ? 1.0F : -1.0F);
        };
        const auto begun = [&]() __attribute__((always_inline)) -> Walk {
            const field_section_corner back = corner(first - 1);
            const field_section_corner own = corner(first);
            const field_section_corner next = corner(first + 1);
            const Flank far = flank(corner(first - 2), back, float2(0.0F));
            const Flank behind = flank(back, own, far.heading);
            const Flank ahead = flank(own, next, behind.heading);
            const float turn = turned(behind.heading, ahead.heading);
            const float left = room(behind, back.radius * metal::abs(turned(far.heading, behind.heading)), own.radius * metal::abs(turn));
            return {held, own, next, ahead, behind.heading, float2(-INFINITY, 0.0F), turn, left};
        };
        const auto reached = [&](const thread Walk& walk) { return !Rising || walk.from.x <= end; };
        const auto advanced = [&](const uint index, const thread Walk& walk) __attribute__((always_inline)) -> Walk {
            const field_section_corner far = corner(first + int(index) + 2);
            const Flank beyond = flank(walk.next, far, walk.ahead.heading);
            const float turning = turned(walk.ahead.heading, beyond.heading);
            const float reach = walk.own.radius * metal::abs(walk.turn);
            const float shared = room(walk.ahead, reach, walk.next.radius * metal::abs(turning));
            const Bend made = bend(walk.own, walk.before, walk.ahead.heading, walk.turn, reach * metal::min(walk.left, shared));
            const State led = index > 0U ? flat(walk.state, walk.from, made.entry, made.before) : walk.state;
            const auto rounded = [&]() __attribute__((always_inline)) {
                const bool folded = !Rising && made.before.x * made.after.x < 0.0F;
                const float2 upright(0.0F, made.before.y + made.after.y < 0.0F ? -1.0F : 1.0F);
                const float2 widest = made.entry + float2(upright.y - made.before.y, made.before.x) / made.bent;
                const State leading = arc(led, made.entry, folded ? widest : made.exit, made.before, folded ? upright : made.after, made.bent);
                return folded ? arc(leading, widest, made.exit, upright, made.after, made.bent) : leading;
            };
            return {made.bent != 0.0F && (Rising || int(index) < last) ? rounded() : led, walk.next, far, beyond, walk.ahead.heading, made.exit, turning, shared};
        };
        return fold(Steps<2U * field_rows_limit>(uint(last + 1)), by_reference(begun), advanced, reached).state;
    }

    // --- [READINGS]

    auto at(const float x, const float lost = 0.0F) const -> Section_moments {
        struct Highest {
            Section_moments met;
            float crest = -INFINITY;
        };

        return walked(
            Highest{},
            [&](const Highest held, const auto piece, const float) __attribute__((always_inline)) -> Highest {
                const float along = metal::clamp(x - piece.start, 0.0F, piece.width);
                const bool inside = piece.width > narrowest() && metal::abs(x - piece.start - along) <= metal::max(narrowest(), FLT_EPSILON * piece.width);
                const float level = inside ? piece.at(along) : -INFINITY;
                return level > held.crest ? Highest{piece.met(along, lost), level} : held;
            },
            x)
            .met;
    }

    template <size_t Count>
    [[gnu::always_inline]] auto over(const metal::array<Section_window, Count> windows) const -> metal::array<Section_span, Count> {
        return Rising ? swept(windows) : each_window(windows, [&](const Section_window window) { return stacked(window); });
    }

    MEANING("Lowest and highest it is drawn, 0 among them") auto levels() const -> float2 {
        return walked(float2(0.0F), [&](const float2 held, const auto piece, const float) __attribute__((always_inline)) {
            const auto widened = [&] {
                const float2 own = piece.extremes();
                return float2(metal::min3(held.x, own.x, own.y), metal::max3(held.y, own.x, own.y));
            };
            return piece.width > narrowest() ? widened() : held;
        });
    }

    auto laps() const -> Repeated<Drawn_section> { return {*this, period, !Rising && period > 0.0F ? opening().entry.x : 0.0F}; }

    auto averaged(const float x, const Blur blur) const -> Response<float> { return laps().averaged(x, blur); }

    MEANING("Height across a section formed at a size, in the unit of both") auto operator()(const Dual<2> across, const float size) const -> Dual<2> {
        const Dual<2> place = across / size;
        return averaged(place.value, Blur::of(place.slope, place.variance)).applied(place) * size;
    }

    MEANING("Where a place lies along the outline laid out flat, in the unit of a size it is formed at") auto developed(const Dual<2> across, const float size) const -> Developed_section {
        struct Passed {
            Developed_section seen;
            float crest = -INFINITY;
            float travelled = 0.0F;
            uint pieces = 0U;
        };

        const Dual<2> place = across / size;
        const auto each = laps();
        const auto met = [&](const float x) -> Developed_section {
            const float lap = each.lap(x);
            const Passed walk = walked(Passed{}, [&](const Passed held, const auto piece, const float way) __attribute__((always_inline)) -> Passed {
                const auto passed = [&]() -> Passed {
                    const float beyond = x - lap * period - piece.start;
                    const float along = metal::clamp(beyond, 0.0F, piece.width);
                    const float length = piece.length(piece.width);
                    const auto shown = [&]() -> Developed_section {
                        const float slope = piece.met(along, 0.0F).slope;
                        const float gone = piece.length(along);
                        return {
                            .girth = held.travelled + (way > 0.0F ? gone : length - gone),
                            .stretch = metal::sqrt(1.0F + slope * slope),
                            .place = piece.flat() ? along / piece.width : 0.0F,
                            .flat = piece.flat() ? piece.width : 0.0F,
                            .piece = held.pieces
                        };
                    };
                    const float level = metal::abs(beyond - along) <= metal::max(narrowest(), FLT_EPSILON * piece.width) ? piece.at(along) : -INFINITY;
                    return {level > held.crest ? shown() : held.seen, metal::max(level, held.crest), held.travelled + length, held.pieces + 1U};
                };
                return piece.width > narrowest() ? passed() : with<&Passed::travelled>(held, held.travelled + piece.climb());
            });
            return with<&Developed_section::girth, &Developed_section::whole>(walk.seen, walk.seen.girth + lap * walk.travelled, walk.travelled);
        };
        const Developed_section shown = met(place.value);
        const float width = metal::sqrt(12.0F * Blur::of(place.slope, place.variance).variance());
        const float stretch = width < 32.0F * finest() ? shown.stretch : (met(place.value + 0.5F * width).girth - met(place.value - 0.5F * width).girth) / width;
        return {size * shown.girth, size * shown.whole, stretch, shown.place, size * shown.flat, shown.piece};
    }

private:
    template <size_t Count>
    MEANING("Several windows over an outline of one height at each place, in one walk") [[gnu::always_inline]] auto swept(const metal::array<Section_window, Count> windows) const
        -> metal::array<Section_span, Count> {
        const float end = fold(Steps<Count>(), -INFINITY, [&](const uint index, const float held) { return metal::max(held, windows[index].x + windows[index].to); });
        const auto parts = walked(
            metal::array<Section_part, Count>{},
            [&](const metal::array<Section_part, Count> held, const auto piece, const float) __attribute__((always_inline)) -> metal::array<Section_part, Count> {
                const auto passed = [&](const Section_part before, const Section_window window) -> Section_part {
                    const float ahead = piece.start - window.x;
                    const float2 reach(metal::max(window.from, ahead), metal::min(window.to, ahead + piece.width));
                    const auto entered = [&]() -> Section_part {
                        const Section_part next = piece.over(reach.x - ahead, reach.y - ahead);
                        return {before.sum + next.sum, reach.x - window.from > narrowest() ? before.left : next.left, next.right};
                    };
                    return reach.y > reach.x ? entered() : before;
                };
                return piece.width > narrowest() ? collected<Count>([&](const uint index) { return passed(held[index], windows[index]); }) : held;
            },
            end);
        return collected<Count>([&](const uint index) { return Section_span{parts[index].sum, Section_part::end(parts[index].left), Section_part::end(parts[index].right)}; });
    }

    MEANING("One window over an outline that can fold over itself, its runs one above another") auto stacked(const Section_window window) const -> Section_span {
        struct Walk {
            Run run;
            Run top;
            float way = 0.0F;
        };

        const Walk walk = walked(Walk{}, [&](const Walk held, const auto piece, const float way) __attribute__((always_inline)) -> Walk {
            const auto passed = [&]() -> Walk {
                const bool returned = held.way * way < 0.0F;
                const Run run = returned ? Run{} : held.run;
                const float ahead = piece.start - window.x;
                const float2 reach(metal::max(window.from, ahead), metal::min(window.to, ahead + piece.width));
                return {reach.y > reach.x ? run.joined(reach, piece.over(reach.x - ahead, reach.y - ahead)) : run, returned ? held.top.over(held.run) : held.top, way};
            };
            return piece.width > narrowest() ? passed() : held;
        });
        const Run seen = walk.top.over(walk.run);
        return {seen.part.sum * safe_div(window.to - window.from, seen.seen), Section_part::end(seen.part.left), Section_part::end(seen.part.right)};
    }
};

// --- [PRESSED_FACES]

struct Pressed_rib {
    const device field_section_corner* drawn;
    uint count MEANING("Corners it is drawn by, fewer than 2 for a round");
    float rise MEANING("Depth of the figure over the distance from seam to seam");
    float fillet;
    float seam MEANING("Height the first corner is left at by its bend") = 0.0F;

    [[gnu::always_inline]] static auto of(const device field_section_corner* const drawn, const uint count, const float steepness, const float fillet) -> Drawn_section<Pressed_rib, true> {
        constexpr float deepest = 0.4F;
        const auto stood = [&](const Pressed_rib rib) { return Drawn_section<Pressed_rib, true>::of(rib, metal::max(count, 2U), 1.0F, false, false); };
        const Pressed_rib rib{drawn, count, count > 1U ? steepness : metal::min(steepness, deepest), fillet};
        return stood(with<&Pressed_rib::seam>(rib, stood(rib).seam()));
    }

    auto operator()(const uint index) const -> field_section_corner {
        const auto listed = [&]() -> field_section_corner {
            const field_section_corner own = drawn[index];
            return {index > 0U ? own.place : 0.0F, own.height * rise - seam, own.radius + fillet};
        };
        const auto round = [&]() -> field_section_corner {
            const float folded = 4.0F * rise * rise;
            const float radius = metal::max((1.0F + folded) / (8.0F * rise) - fillet, fillet);
            return index > 0U ? field_section_corner{0.5F, 2.0F * rise / (1.0F - folded) - seam, radius} : field_section_corner{0.0F, -seam, fillet};
        };
        return count > 1U ? listed() : round();
    }
};

struct Pressed_axis {
    Dual<2> place MEANING("Ribs passed from the origin");
    Alternated_moments rib MEANING("Over the depth of the figure");

    static auto of(const Dual<2>& across, const float pitch, const Drawn_section<Pressed_rib, true>& drawn) -> Pressed_axis {
        const Dual<2> passed = across / pitch;
        return {passed, drawn.laps().alternated(passed.value, Blur::of(passed.slope, passed.variance)).stretched(1.0F / drawn.corners.rise)};
    }

    template <auto Moment>
    auto mean(const float plain = 0.0F) const -> float3 {
        return float3(plain, rib.even.*Moment, rib.turned.*Moment);
    }

    template <auto Moment>
    auto product(const float3 plain = 0.0F, const float3 beside = 0.0F) const -> metal::float3x3 {
        const float2 own(rib.even.*Moment, rib.turned.*Moment);
        return {plain, float3(beside.y, own), float3(beside.z, own.yx)};
    }
};

struct Pressed_face {
    float level;
    float variance;
    float2 slope;
    float2 hidden MEANING("Variance of the slope each way");
    float2 bend;
    float twist;
    float shared MEANING("Covariance of the two slopes");

    static auto swelled(const Pressed_axis& x, const Pressed_axis y, const float crossing, const float alternation) -> Pressed_face {
        const auto summed = [](const metal::float3x3 a, const metal::float3x3 b) __attribute__((always_inline)) { return metal::dot(a[0], b[0]) + metal::dot(a[1], b[1]) + metal::dot(a[2], b[2]); };
        const float both = 1.0F - crossing;
        const metal::float3x3 joined(float3(-both, both, 0.0F), float3(both, crossing - alternation, 0.0F), float3(0.0F, 0.0F, alternation));
        const auto across = x.mean<&Section_moments::height>(1.0F);
        const auto along = y.mean<&Section_moments::height>(1.0F);
        const auto rate_across = x.mean<&Section_moments::slope>();
        const auto rate_along = y.mean<&Section_moments::slope>();
        const auto heights = x.product<&Section_moments::square>(across, across);
        const auto beside = joined * y.product<&Section_moments::square>(along, along) * joined;
        const auto leaning = joined * y.product<&Section_moments::leaning>(0.0F, rate_along) * joined;
        const float level = metal::dot(across, joined * along);
        const float2 slope(metal::dot(rate_across, joined * along), metal::dot(across, joined * rate_along));
        const float2 power(summed(x.product<&Section_moments::power>(), beside), summed(joined * heights * joined, y.product<&Section_moments::power>()));
        return {
            level,
            metal::fdim(summed(heights, beside), level * level),
            slope,
            metal::fdim(power, slope * slope),
            float2(metal::dot(x.mean<&Section_moments::bend>(), joined * along), metal::dot(across, joined * y.mean<&Section_moments::bend>())),
            metal::dot(rate_across, joined * rate_along),
            summed(x.product<&Section_moments::leaning>(0.0F, rate_across), metal::transpose(leaning)) - slope.x * slope.y
        };
    }

    static auto mitred(const Pressed_axis& x, const Pressed_axis y, const float2 levels, const float alternation) -> Pressed_face {
        constexpr float finest = 0x1p-20F;
        constexpr float level_seam = 0x1p-6F;
        const Section_moments a = x.rib.even;
        const Section_moments b = y.rib.even;
        const float2 height(a.height, b.height);
        const float2 square(a.square, b.square);
        const float2 rate(a.slope, b.slope);
        const float apart = metal::length(float3(metal::sqrt(metal::fdim(square, height * height)), finest));
        const Normal_excess above = Normal_excess::of(height.x - height.y, apart);
        const float2 share(1.0F - above.share, above.share);
        const float over = levels.x < -level_seam * levels.y ? 0.0F : safe_div(1.0F, levels.y);
        const auto least = [&](const auto met, const auto product) { return over > 0.0F ? metal::max(met, product) : met; };
        const float level = least(height.x - above.mean, height.x * height.y * over);
        const float energy = least(metal::dot(share, square) - (height.x + height.y) * apart * apart * above.bend, square.x * square.y * over * over);
        const float turned = metal::clamp(safe_div(x.rib.turned.height * y.rib.turned.height, height.x * height.y), -1.0F, 1.0F);
        const float kept = metal::mix(1.0F, turned, alternation);
        const float whole = kept * kept + alternation * alternation * (1.0F - turned * turned);
        const float2 slope = share * rate * kept;
        return {
            level * kept,
            metal::fdim(energy * whole, level * level * kept * kept),
            slope,
            metal::fdim(least(share, square.yx * (over * over)) * float2(a.power, b.power) * whole, slope * slope),
            (share * float2(a.bend, b.bend) - above.bend * rate * rate) * kept,
            above.bend * rate.x * rate.y * kept,
            -slope.x * slope.y
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SECTIONS]

static inline auto crowned(const float fullness, const bool level = false) -> Profile<Crowned_shape> { return {{fullness, level}}; }

template <int Axes = 1>
static inline auto mound(const Dual<2>& from, const Dual<2> breadth, const Dual<2> pixel) -> Dual<2> {
    constexpr float faded = 64.0F;
    const auto spread = [&] {
        const auto width = length(breadth, pixel);
        const auto ratio = breadth / width;
        const auto kept = powr(ratio, float(Axes));
        const auto level = exp(-min(squared(from / width), faded));
        const float lost = level.value * metal::powr(M_SQRT1_2_F, float(2 - Axes)) * kept.value * (1.0F - kept.value * ratio.value * ratio.value) / (breadth.value * breadth.value);
        return level * kept + unresolved_slopes(from, lost);
    };
    return breadth.value > 0.0F ? spread() : Dual<2>();
}

template <typename Corners>
static inline auto drawn_section(const Corners rising, const uint count, const float period = 1.0F) -> Drawn_section<Corners, true> {
    return Drawn_section<Corners, true>::of(rising, count, period, false, false);
}

template <typename Corners>
static inline auto drawn_section(const field_section stated, const Corners corners, const float period = 0.0F) -> Drawn_section<Corners, false> {
    return Drawn_section<Corners, false>::of(corners, stated.corners.count, period, stated.mirrored != 0U, stated.closed != 0U);
}

static inline auto drawn_section(const field_section stated, const float period = 0.0F) { return drawn_section(stated, Drawn_corners{stated.corners.first}, period); }

inline auto field_section::operator()(const Dual<2> across, const float size, const float repeat) const -> Dual<2> {
    return stated() && size > 0.0F ? drawn_section(*this, repeat / size)(across, size) : Dual<2>();
}

MEANING("Squared slope a far view hides, summed across one section over the size it is formed at. A whole round counts one half, as the slopes of a cylinder do in a lobe of GGX") inline auto
field_section::energy(const float repeat) const -> float {
    const auto summed = [&] {
        const auto outline = drawn_section(*this, repeat);
        const Section_window alone{outline.bounds.x, 0.0F, outline.bounds.y - outline.bounds.x};
        return repeat > 0.0F ? outline.laps().every().z : outline.over(metal::array<Section_window, 1>{{alone}})[0].sum.z;
    };
    return stated() ? summed() : 0.0F;
}

inline auto field_section::levels() const -> float2 { return stated() ? drawn_section(*this).levels() : float2(0.0F); }

// --- [RIBS]

inline auto field_pressing::steps() const -> shading_pattern_steps {
    const float2 step = (alternation > 0.0F ? 2.0F : 1.0F) * float2(pitch);
    const float2 way = bearing(skew);
    return {float2(step.x, pitch.y > 0.0F ? step.x * way.y / way.x : 0.0F), float2(0.0F, step.y / way.x), turn};
}

MEANING("Lowest and highest the figure reaches from its seams, in the unit of its depth") inline auto field_pressing::levels(const device field_section_corner* const drawn) const -> float2 {
    const auto reached = [&] {
        const auto rib = Pressed_rib::of(drawn, corners.count, metal::abs(depth) / pitch.x, fillet / pitch.x);
        return rib.levels() / rib.corners.rise;
    };
    return pitch.x > 0.0F && depth != 0.0F ? reached() : float2(0.0F);
}

inline auto field_pressing::pressed(const Dual<2> across, const Dual<2> along, const device field_section_corner* const drawn) const -> Dual<2> {
    const auto figured = [&] {
        constexpr Section_moments even{.height = 1.0F, .square = 1.0F};
        const auto rib = [&](const float distance) { return Pressed_rib::of(drawn, corners.count, metal::abs(depth) / distance, fillet / distance); };
        const auto cut = [&](const Dual<2>& way, const float distance) __attribute__((always_inline)) { return Pressed_axis::of(way, distance, rib(distance)); };
        const float2 lean = bearing(skew);
        const bool blocks = pitch.y > 0.0F;
        const float flat = blocks ? metal::saturate(crossing - 1.0F) : 0.0F;
        const Pressed_axis x = cut(across, pitch.x);
        const Pressed_axis y = blocks ? cut(along * lean.x - across * lean.y, pitch.y) : Pressed_axis{Dual<2>(), {even, even}};
        const auto swelled = [&] { return Pressed_face::swelled(x, y, metal::min(crossing, 1.0F), alternation); };
        const auto mitred = [&] { return Pressed_face::mitred(x, y, levels(drawn), alternation); };
        const auto sheared = Dual<2>::outer(x.place.slope, y.place.slope);
        const auto paired = sheared + metal::transpose(sheared);
        const auto along_each = [&](const float2 rate) { return Dual<2>::outer(x.place.slope, x.place.slope * rate.x) + Dual<2>::outer(y.place.slope, y.place.slope * rate.y); };
        const auto raised = [&](const Pressed_face face) -> Dual<2> {
            const float2 power = face.hidden + face.slope * face.slope;
            return {
                depth * face.level,
                depth * (face.slope.x * x.place.slope + face.slope.y * y.place.slope),
                depth * (along_each(face.bend) + paired * face.twist + x.place.curvature * face.slope.x + y.place.curvature * face.slope.y),
                depth * depth * face.variance,
                depth * depth * (along_each(face.hidden) + paired * face.shared + x.place.slope_covariance * power.x + y.place.slope_covariance * power.y)
            };
        };
        return flat <= 0.0F ? raised(swelled()) : flat >= 1.0F ? raised(mitred()) : mix(raised(swelled()), raised(mitred()), Dual<2>(flat), 1.0F);
    };
    return pitch.x > 0.0F && depth != 0.0F ? figured() : Dual<2>();
}

inline auto field_pressing::operator()(const Dual<2> x, const Dual<2> y, const device field_section_corner* const drawn) const -> Dual<2> {
    const float2 heading = bearing(turn);
    return pressed(x * heading.x + y * heading.y - metal::dot(float2(origin), heading), y * heading.x - x * heading.y - wedge(heading, float2(origin)), drawn);
}

inline auto field_pressing::operator()(const Surface_location& at, const Pattern_period period, const device field_section_corner* const drawn) const -> Dual<2> {
    const float2 heading = bearing(turn);
    const metal::float2x2 axes = metal::transpose(repeating(steps(), period.on(at)).stated);
    return pressed(plane_axis(at, axes[0]) - metal::dot(float2(origin), heading), plane_axis(at, axes[1]) - wedge(heading, float2(origin)), drawn);
}

template <typename Read>
[[gnu::always_inline]] inline auto field_pressing::operator()(const Field_site at, const Read read) const -> Field_sample {
    const auto followed = [&] {
        const Field_sample course = read.before(path);
        const auto way = [&](const field_lane lane) {
            const Dual<2> own = course.lane(lane);
            return with<&Dual<2>::variance>(own, own.variance + metal::length_squared(own.slope) / 12.0F);
        };
        return (*this)(way(field_lane_x), way(field_lane_y), read.rows(corners));
    };
    return beyond_slope(path != 0U ? followed() : (*this)(at.location(), Pattern_period(at.period().xy), read.rows(corners)));
}

#endif
