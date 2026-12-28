#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "rows.h"
#ifdef __METAL_VERSION__
#include "filtered.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct field_section_corner {
    float place PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Way from one seam to the next of the point where its two flanks would meet") SUBJECT(relief);
    float height PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Height of that point above the seam, over the depth of the figure") USUAL(-1.0F, 2.0F) SUBJECT(relief);
    float rounding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that way to each side of the point over which its flanks are rounded off, 0 for a crease") USUAL(0.0F, 0.5F) SUBJECT(relief);
} field_section_corner;

ROWS(field_section_corner);

static_assert(sizeof(field_section_corner) == 12U && alignof(field_section_corner) == 4U);

#ifdef __METAL_VERSION__

struct Crowned_shape {
    float fullness MEANING("Power by which it falls from its crown at 0 to its foot at 1: 1 a ridge, 2 round, more flatter with steeper sides");
    bool level MEANING("It stays level before its crown, in place of falling to a second foot at -1");
    float fillet MEANING("Share of the fall that curves back out at its foot");
    float fall;
    float flare;

    explicit Crowned_shape(const float power, const bool plain = false, const float curved = 0.0F)
        : fullness(power),
          level(plain),
          fillet(curved),
          fall(2.0F * metal::powr(1.0F - curved, 1.0F - power) / (2.0F * (1.0F - curved) + power * curved)),
          flare(safe_div(power, curved * (2.0F * (1.0F - curved) + power * curved))) {}

    struct Part {
        float body;
        float left;
        float fallen;
        float side;
        bool curving;
    };

    auto part(const float x) const -> Part {
        const float whole = 1.0F - fillet;
        const float away = level ? metal::saturate(x) : metal::min(metal::abs(x), 1.0F);
        const float body = metal::min(away, whole);
        return {body, metal::min(1.0F - away, fillet), fall * metal::powr(body, fullness), x < 0.0F ? -1.0F : 1.0F, away > whole};
    }

    auto feature() const -> float { return metal::min(fillet > 0.0F ? metal::min(fillet, 1.0F - fillet) : 1.0F, 1.0F / metal::max(fullness, 1.0F)); }

    auto integral(const float x) const -> float4 {
        const auto [body, left, fallen, side, curving] = part(x);
        const float flared = flare * left;
        const float area = body * (1.0F - fallen / (fullness + 1.0F)) + flare * (fillet * fillet * fillet - left * left * left) / 3.0F;
        const float energy = body * (1.0F - fallen * (2.0F / (fullness + 1.0F) - fallen / (2.0F * fullness + 1.0F))) + 0.2F * flare * flare * (metal::powr(fillet, 5.0F) - metal::powr(left, 5.0F));
        const float rate = curving ? -2.0F * flared : -fullness * safe_div(fallen, body);
        return float4(level && x < 0.0F ? float2(x) : side * float2(area, energy), curving ? flared * left : 1.0F - fallen, metal::abs(x) < 1.0F ? side * rate : 0.0F);
    }

    auto steepness(const float x) const -> float {
        const auto [body, left, fallen, side, curving] = part(x);
        const float foot = 4.0F / 3.0F * flare * flare * (fillet * fillet * fillet - left * left * left);
        return side * (fullness * fullness / metal::max(2.0F * fullness - 1.0F, 0x1p-4F) * safe_div(fallen * fallen, body) + foot);
    }

    auto bend(const float x) const -> float {
        constexpr float nearest = 0x1p-10F;
        const Part own = part(x);
        const float body = fullness * (1.0F - fullness) * fall * metal::powr(metal::max(own.body, nearest), fullness - 2.0F);
        return x > (level ? 0.0F : -1.0F) && x < 1.0F ? (own.curving ? 2.0F * flare : body) : 0.0F;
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

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto crowned(const float fullness, const bool level = false, const float fillet = 0.0F) -> Profile<Crowned_shape> { return {Crowned_shape(fullness, level, fillet)}; }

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

#endif
