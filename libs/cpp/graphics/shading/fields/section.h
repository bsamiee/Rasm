#pragma once

#include "field.h"
#include "graphics/shading/parameter.h"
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
    float place PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Way from one seam to the next of the point where its two flanks would meet") SUBJECT(relief);
    float height PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Height of that point above the seam, over the depth of the figure") USUAL(-1.0F, 2.0F) SUBJECT(relief);
    float rounding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that way to each side of the point over which its flanks are rounded off, 0 for a crease") USUAL(0.0F, 0.5F) SUBJECT(relief);
} field_section_corner;

ROWS(field_section_corner);

static_assert(sizeof(field_section_corner) == 12U && alignof(field_section_corner) == 4U);

// --- [RIBS]

typedef struct field_pressing {
    field_section_corner_rows corners MEANING("One rib as it is drawn from seam to seam, by rising place. The first corner stands on the seam. Fewer than 2 give an even round") SUBJECT(relief);
    packed_float2 pitch PARAMETER(
        parameter_unit_drawing, 0.0F, INFINITY, "Distance from seam to seam across the ribs and along them, in the unit of the place. A second distance of 0 runs the ribs on without end")
        SUBJECT(pattern) PER_PIECE;
    packed_float2 origin PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place where two seams cross") SUBJECT(pattern);
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction across the ribs") USUAL(-3.1415927F, 3.1415927F) SUBJECT(pattern) PER_PIECE;
    float depth PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Rise of a height of 1 above the seams, below 0 for flutes that meet in ridges") SUBJECT(relief);
    float fillet PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Breadth to each side of every corner over which it is rounded off further, as by the tip of a tool") SUBJECT(relief);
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
    auto operator()(Surface_location at, Pattern_period period, const device field_section_corner* drawn) const -> Dual<2>;
    auto operator()(Dual<2> x, Dual<2> y, const device field_section_corner* drawn) const -> Dual<2>;
    auto steps() const -> Pattern_steps;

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

template <typename Corners>
struct Drawn_section {
    Corners corners;
    uint count;
    float fillet MEANING("Further rounding of every corner, over the distance from seam to seam");

    struct Bend {
        float place;
        float height;
        float reach;
        float before;
        float after;

        auto level() const -> float { return height + 0.25F * reach * (after - before); }
    };

    struct Piece {
        float start = 0.0F;
        float length = 0.0F;
        float height = 0.0F;
        float slope = 0.0F;
        float turning = 0.0F;

        auto at(const float along, const float lost = 0.0F) const -> Section_moments {
            return Section_moments::at(height + along * (slope + 0.5F * turning * along), slope + turning * along, turning, lost);
        }

        auto over(const float from, const float to) const -> Section_moments {
            const float width = to - from;
            const float spread = width * width / 12.0F;
            const Section_moments middle = at(0.5F * (from + to), spread);
            const float bent = turning * spread;
            return Section_moments{
                       middle.height + 0.5F * bent, middle.square + bent * (middle.height + 0.45F * bent), middle.power, middle.slope, middle.leaning + 0.5F * bent * middle.slope, middle.bend
                   }
                   * width;
        }
    };

    auto finest(const float) const -> float { return 0x1p-20F; }

    auto corner(const int index) const -> field_section_corner {
        const int laps = int(index >= int(count)) - int(index < 0);
        const int own = index - laps * int(count);
        const field_section_corner held = corners(uint(own));
        return {float(laps) + (own == 0 ? 0.0F : held.place), held.height, held.rounding + fillet};
    }

    auto bend(const int index) const -> Bend {
        const field_section_corner own = corner(index);
        const field_section_corner back = corner(index - 1);
        const field_section_corner ahead = corner(index + 1);
        const float2 run(own.place - back.place, ahead.place - own.place);
        const float2 slope = safe_div(float2(own.height - back.height, ahead.height - own.height), run);
        const float2 room = run * safe_div(float2(own.rounding), own.rounding + float2(back.rounding, ahead.rounding));
        return {own.place, own.height, metal::min3(own.rounding, room.x, room.y), slope.x, slope.y};
    }

    template <typename State, typename Step>
    auto walked(const State start, const Step step) const -> State {
        struct Walk {
            Bend bend;
            State state;
        };

        const Bend seam = bend(0);
        const float level = seam.level();
        const auto rounded = [&](const Bend own) -> Piece {
            return {own.place - own.reach, 2.0F * own.reach, own.height - own.reach * own.before - level, own.before, safe_div(0.5F * (own.after - own.before), own.reach)};
        };
        const auto flank = [&](const Bend own, const Bend next) -> Piece {
            const float from = own.place + own.reach;
            return {from, next.place - next.reach - from, own.height + own.reach * own.after - level, own.after};
        };
        const Piece opening{0.0F, seam.reach, 0.0F, 0.5F * (seam.before + seam.after), rounded(seam).turning};
        return fold(Steps<field_rows_limit>(count), Walk{seam, step(start, opening)}, [&](const uint index, const Walk held) -> Walk {
            const Bend next = bend(int(index) + 1);
            return {next, step(step(held.state, flank(held.bend, next)), rounded(next))};
        }).state;
    }

    auto at(const float x, const float lost = 0.0F) const -> Section_moments {
        const Piece met = walked(Piece{}, [&](const Piece held, const Piece next) { return next.start <= x ? next : held; });
        return met.at(metal::clamp(x - met.start, 0.0F, met.length), lost);
    }

    auto ending(const float x) const -> Section_moments {
        const Piece met = walked(Piece{}, [&](const Piece held, const Piece next) { return next.start < x ? next : held; });
        const Section_moments left = met.at(metal::clamp(x - met.start, 0.0F, met.length));
        return corner(int(count) - 1).place < x ? with<&Section_moments::height, &Section_moments::square>(left, 0.0F, 0.0F) : left;
    }

    auto over(const float x, const float from, const float to) const -> Section_moments {
        struct Crossed {
            Section_moments sum;
            Section_moments left;
            float length = 0.0F;
        };

        return walked(Crossed{}, [&](const Crossed held, const Piece next) -> Crossed {
            const float ahead = next.start - x;
            const float near = metal::max(from, ahead);
            const float far = metal::min(to, ahead + next.length);
            const Section_moments right = next.at(0.0F);
            const bool upright = held.length + next.length <= 0.0F;
            const Section_moments step = upright ? held.left.stepped(right) : Section_moments{.bend = right.slope - held.left.slope};
            const Section_moments joined = ahead > from && ahead < to ? held.sum + step : held.sum;
            return {far > near ? joined + next.over(near - ahead, far - ahead) : joined, next.at(next.length), next.length};
        }).sum;
    }

    auto levels() const -> float2 {
        const float seam = bend(0).level();
        return fold(Steps<field_rows_limit>(count), float2(0.0F), [&](const uint index, const float2 held) {
            const float level = bend(int(index)).level() - seam;
            return float2(metal::min(held.x, level), metal::max(held.y, level));
        });
    }
};

// --- [PRESSED_FACES]

struct Pressed_axis {
    Dual<2> place MEANING("Ribs passed from the origin");
    Alternated_moments rib;

    template <typename Section>
    [[gnu::always_inline]] static auto of(const Dual<2>& across, const float pitch, const Section drawn) -> Pressed_axis {
        const Dual<2> passed = across / pitch;
        return {passed, repeated(drawn).alternated(passed.value, Blur::of(passed.slope, passed.variance))};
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

    static auto swelled(const Pressed_axis x, const Pressed_axis y, const float crossing, const float alternation) -> Pressed_face {
        const auto summed = [](const metal::float3x3 a, const metal::float3x3 b) { return metal::dot(a[0], b[0]) + metal::dot(a[1], b[1]) + metal::dot(a[2], b[2]); };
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

    static auto mitred(const Pressed_axis x, const Pressed_axis y, const float2 levels, const float alternation) -> Pressed_face {
        constexpr float finest = 0x1p-20F;
        const Section_moments a = x.rib.even;
        const Section_moments b = y.rib.even;
        const float2 height(a.height, b.height);
        const float2 square(a.square, b.square);
        const float2 rate(a.slope, b.slope);
        const float apart = metal::length(float3(metal::sqrt(metal::fdim(square, height * height)), finest));
        const Normal_excess above = Normal_excess::of(height.x - height.y, apart);
        const float2 share(1.0F - above.share, above.share);
        const float over = levels.x < 0.0F ? 0.0F : safe_div(1.0F, levels.y);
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
static inline auto mound(const Dual<2> from, const Dual<2> breadth, const Dual<2> pixel) -> Dual<2> {
    constexpr float faded = 64.0F;
    const auto spread = [&] {
        const auto width = length(breadth, pixel);
        const auto ratio = breadth / width;
        const auto kept = powr(ratio, float(Axes));
        const auto level = exp(-min(squared(from / width), faded));
        const float lost = level.value * metal::powr(M_SQRT1_2_F, float(2 - Axes)) * kept.value * (1.0F - kept.value * ratio.value * ratio.value) / (breadth.value * breadth.value);
        return level * kept + hidden(from, lost);
    };
    return breadth.value > 0.0F ? spread() : Dual<2>();
}

template <typename Corners>
static inline auto drawn_section(const Corners corners, const uint count, const float fillet = 0.0F) -> Drawn_section<Corners> {
    return {corners, count, fillet};
}

static inline auto drawn_section(const device field_section_corner* const corners, const uint count, const float fillet) {
    const bool round = count < 2U;
    const auto listed = [=](const uint index) {
        const float way = 0.5F * float(index);
        return round ? field_section_corner{way, 4.0F * way, way} : field_section_corner(corners[index]);
    };
    return drawn_section(listed, round ? 2U : count, fillet);
}

// --- [RIBS]

inline auto field_pressing::steps() const -> Pattern_steps {
    const float2 step = (alternation > 0.0F ? 2.0F : 1.0F) * float2(pitch);
    const float2 way = bearing(skew);
    return {float2(step.x, pitch.y > 0.0F ? step.x * way.y / way.x : 0.0F), float2(0.0F, step.y / way.x), turn};
}

inline auto field_pressing::pressed(const Dual<2> across, const Dual<2> along, const device field_section_corner* const drawn) const -> Dual<2> {
    const auto figured = [&] {
        constexpr Section_moments even{.height = 1.0F, .square = 1.0F};
        const auto cut = [&](const Dual<2>& way, const float distance)
                             __attribute__((always_inline)) { return Pressed_axis::of(way, distance, drawn_section(drawn, corners.count, fillet / distance)); };
        const float2 lean = bearing(skew);
        const bool blocks = pitch.y > 0.0F;
        const float flat = blocks ? metal::saturate(crossing - 1.0F) : 0.0F;
        const Pressed_axis x = cut(across, pitch.x);
        const Pressed_axis y = blocks ? cut(along * lean.x - across * lean.y, pitch.y) : Pressed_axis{Dual<2>(), {even, even}};
        const auto swelled = [&] { return Pressed_face::swelled(x, y, metal::min(crossing, 1.0F), alternation); };
        const auto mitred = [&] { return Pressed_face::mitred(x, y, drawn_section(drawn, corners.count, fillet / pitch.x).levels(), alternation); };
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

inline auto field_pressing::operator()(const Surface_location at, const Pattern_period period, const device field_section_corner* const drawn) const -> Dual<2> {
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
