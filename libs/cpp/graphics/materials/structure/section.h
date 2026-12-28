#pragma once

#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_corner {
    float place PARAMETER(parameter_unit_one, -1024.0F, 1024.0F, "Place across the run of the point where its 2 flats would meet");
    float height PARAMETER(parameter_unit_one, -1024.0F, 1024.0F, "Height of that point");
    float radius PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Radius it is bent to, 0 for a sharp one");
} material_corner;

ROWS(material_corner);

typedef struct SUBJECT(form) material_section {
    material_corner_rows corners MEANING("Corners in the order the outline is drawn, over the size the section is formed at. One can stand above the last for a wall, or behind it where a seam folds "
                                         "over itself. Fewer than 2 leave the face flat");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 to repeat them on the other side of place 0, a first corner at 0 staying one");
    uint32_t closed PARAMETER(parameter_unit_one, 0, 1, "1 to join the last corner to the first, as round a wire or a tube, 0 for a face that runs on level at both ends");
#ifdef __METAL_VERSION__
    auto operator()(const Dual<2> across, const float size, const float repeat = 0.0F) const -> struct Section_sample;
    auto energy(const float repeat = 0.0F) const -> float;
    auto levels() const -> float2;
#endif
} material_section;

static_assert(sizeof(material_section) == 24U && alignof(material_section) == 8U);

#ifdef __METAL_VERSION__

struct Section_sample {
    Dual<2> height MEANING("Mean height the pixel sees from above");
    float girth MEANING("Meters along the outline from its start to the point in view");
    float whole MEANING("Meters along all of it, or along one repeat");
    float stretch MEANING("Outline over the distance it covers") = 1.0F;
    float place MEANING("Share of the way across the flat in view");
    float flat MEANING("Meters across that flat, 0 on a bend");
    uint piece MEANING("Number of that flat or bend along the outline, the same in every repeat");
};

struct Outline_arc {
    float level;
    float sine;
    float bent MEANING("Change of the sine of its slope along the way, 0 for a flat");

    static auto cosine(const float sine) -> float { return metal::sqrt(metal::max(1.0F - sine * sine, FLT_EPSILON)); }

    auto sloped(const float along) const -> float { return sine + bent * along; }

    auto at(const float along, const float lost = 0.0F) const -> Section_moments {
        const float reached = sloped(along);
        const float upright = cosine(reached);
        return Section_moments::at(level + along * (sine + reached) / (cosine(sine) + upright), reached / upright, bent / (upright * upright * upright), lost);
    }

    auto over(const float near, const float width) const -> Section_moments {
        const Section_moments first = at(near);
        const Section_moments middle = at(near + 0.5F * width);
        const Section_moments last = at(near + width);
        const float2 sines(sloped(near), sloped(near + width));
        const float slope = (sines.x + sines.y) / (cosine(sines.x) + cosine(sines.y));
        const Section_moments mean = (first + middle * 4.0F + last) * (1.0F / 6.0F);
        return Section_moments{mean.height, mean.square, (sines.x * sines.x + sines.x * sines.y + sines.y * sines.y) / 3.0F, slope, 0.5F * slope * (first.height + last.height)} * width;
    }

    auto length(const float width) const -> float {
        const float2 cosines(cosine(sine), cosine(sloped(width)));
        const float slope = (sine + sloped(width)) / (cosines.x + cosines.y);
        const float turned = metal::abs(bent * width) / (cosines.x + cosines.y);
        return width * metal::sqrt((1.0F + slope * slope) * (1.0F + turned * turned)) * safe_div(metal::atan(turned), turned, 1.0F);
    }
};

struct Listed_corners {
    const device material_corner* first;

    auto operator()(const uint index) const -> material_corner { return first[index]; }
};

template <typename Corners>
struct Outline_section {
    Corners corners;
    int used MEANING("Corners as they are listed");
    int reflected MEANING("Corners repeated on the other side of place 0");
    bool centered MEANING("The first corner stands on place 0 and is not repeated");
    bool reversed MEANING("It is drawn from right to left");
    bool joined;
    float period MEANING("Distance after which it repeats, 0 for one that stands alone");
    float2 bounds;

    struct Bend {
        float2 entry;
        float2 exit;
        float2 before;
        float2 after;
        float radius;
    };

    struct Piece {
        float2 from;
        float2 to;
        float2 leaving;
        float2 arriving;

        auto way() const -> float { return to.x > from.x ? 1.0F : -1.0F; }

        auto start() const -> float { return metal::min(from.x, to.x); }

        auto width() const -> float { return metal::abs(to.x - from.x); }

        auto arc() const -> Outline_arc {
            const bool ahead = to.x > from.x;
            const float2 sines = ahead ? float2(leaving.y, arriving.y) : -float2(arriving.y, leaving.y);
            return {ahead ? from.y : to.y, sines.x, (sines.y - sines.x) / width()};
        }
    };

    struct Seen {
        Outline_arc arc;
        float along = 0.0F;
        float crest = -INFINITY;
        float girth = 0.0F;
        float2 flat = 0.0F;
        float travelled = 0.0F;
        uint piece = 0U;
        uint passed = 0U;
    };

    struct Run {
        float2 span = float2(INFINITY, -INFINITY);
        float2 level = 0.0F;
        float2 steepness = 0.0F;
        float seen = 0.0F;
        Section_moments sum;

        auto at(const float place) const -> float { return metal::mix(level.x, level.y, metal::saturate(safe_div(place - span.x, span.y - span.x))); }

        auto over(const Run other) const -> Run {
            const auto stacked = [&]() -> Run {
                const float2 shared(metal::max(span.x, other.span.x), metal::min(span.y, other.span.y));
                const float middle = 0.5F * (shared.x + shared.y);
                const bool above = other.at(middle) > at(middle);
                const Run upper = above ? other : *this;
                const Run lower = above ? *this : other;
                const float left = 1.0F - metal::saturate((shared.y - shared.x) / lower.seen);
                const bool2 beyond(lower.span.x<upper.span.x, lower.span.y> upper.span.y);
                const float walls = (beyond.x ? upper.level.x - lower.at(upper.span.x) : 0.0F) + (beyond.y ? lower.at(upper.span.y) - upper.level.y : 0.0F);
                return {
                    metal::select(upper.span, lower.span, beyond),
                    metal::select(upper.level, lower.level, beyond),
                    metal::select(upper.steepness, lower.steepness, beyond),
                    upper.seen + left * lower.seen,
                    upper.sum + lower.sum * left + Section_moments{.slope = walls}
                };
            };
            return other.seen <= 0.0F ? *this : seen <= 0.0F ? other : stacked();
        }
    };

    static auto of(const uint count, const Corners listed, const bool doubled, const bool joined, const float period) -> Outline_section {
        const Steps<field_rows_limit> rows(count);
        const float2 bounds = fold(rows, float2(INFINITY, -INFINITY), [&](const uint index, const float2 held) {
            const float place = listed(index).place;
            return float2(metal::min(held.x, doubled ? -metal::abs(place) : place), metal::max(held.y, doubled ? metal::abs(place) : place));
        });
        const bool centered = doubled && metal::abs(listed(0U).place) <= 0x1p-15F * metal::max(bounds.y, period);
        const int used = int(rows.count);
        const float first = doubled ? -listed(rows.count - 1U).place : listed(0U).place;
        return {listed, used, doubled ? used - int(centered) : 0, centered, listed(rows.count - 1U).place < first, joined, period, bounds};
    }

    static auto drawn(const uint count, const Corners listed, const bool doubled) -> bool { return count > 1U || (count == 1U && doubled && listed(0U).place != 0.0F); }

    auto extent() const -> float { return metal::max3(metal::abs(bounds.x), metal::abs(bounds.y), period); }

    auto apart() const -> float { return 0x1p-15F * extent(); }

    auto finest(const float) const -> float { return apart(); }

    // --- [CORNERS]

    auto corner(const int index) const -> material_corner {
        const int whole = used + reflected;
        const int outside = metal::min(index, 0) + metal::max(index - whole + 1, 0);
        const bool wraps = period > 0.0F || joined;
        const int place = wraps ? (index + whole) % whole : index - outside;
        const int side = (reversed ? whole - 1 - place : place) - reflected;
        const material_corner own = corners(uint(side < 0 ? int(centered) - 1 - side : side));
        const float shift = joined ? 0.0F : period > 0.0F ? period * float(metal::clamp(outside, -1, 1)) : 0x1p10F * extent() * float(outside);
        return {(centered && side == 0 ? 0.0F : side < 0 ? -own.place : own.place) + shift, own.height, wraps || outside == 0 ? own.radius : 0.0F};
    }

    auto bend(const int index) const -> Bend {
        const material_corner own = corner(index);
        const auto side = [&](const int way) {
            const material_corner other = corner(index + way);
            const float2 run = float(way) * float2(other.place - own.place, other.height - own.height);
            const float span = metal::length(run);
            return span > apart() ? float3(run / span, span * safe_div(own.radius, own.radius + other.radius)) : float3(0.0F);
        };
        const float3 back = side(-1);
        const float3 ahead = side(1);
        const float2 before = metal::any(back.xy != 0.0F) ? back.xy : ahead.xy;
        const float2 after = metal::any(ahead.xy != 0.0F) ? ahead.xy : back.xy;
        const float turned = safe_div(wedge(before, after), 1.0F + metal::dot(before, after), metal::copysign(FLT_MAX, wedge(before, after)));
        const float reach = metal::min3(own.radius * metal::abs(turned), back.z, ahead.z);
        const float2 point(own.place, own.height);
        return {point - reach * before, point + reach * after, before, after, safe_div(reach, turned)};
    }

    auto start() const -> float { return bend(0).entry.x; }

    template <typename State, typename Step>
    auto walked(const State held, const Step step) const -> State {
        struct Walk {
            State state;
            Bend bend;
        };

        const int first = period > 0.0F || joined ? 0 : -1;
        const auto rounded = [&](const State state, const Bend own) {
            const float side = own.before.y + own.after.y < 0.0F ? -1.0F : 1.0F;
            const float2 upright(0.0F, side);
            const float2 widest = own.entry + own.radius * float2(side - own.before.y, own.before.x);
            return own.radius != 0.0F && own.before.x * own.after.x < 0.0F ? step(step(state, Piece{own.entry, widest, own.before, upright}), Piece{widest, own.exit, upright, own.after})
                                                                           : step(state, Piece{own.entry, own.exit, own.before, own.after});
        };
        return fold(Steps<2U * field_rows_limit>(uint(used + reflected - first)), Walk{held, bend(first)}, [&](const uint index, const Walk walk) {
            const Bend next = bend(first + int(index) + 1);
            return Walk{step(rounded(walk.state, walk.bend), Piece{walk.bend.exit, next.entry, walk.bend.after, walk.bend.after}), next};
        }).state;
    }

    // --- [READINGS]

    auto seen(const float x) const -> Seen {
        return walked(Seen{}, [&](const Seen held, const Piece piece) -> Seen {
            const float width = piece.width();
            const auto passed = [&]() -> Seen {
                const Outline_arc arc = piece.arc();
                const float along = x - piece.start();
                const float level = along >= 0.0F && along <= width ? arc.at(along).height : -INFINITY;
                const float length = arc.length(width);
                const auto shown = [&]() -> Seen {
                    const float ahead = arc.length(along);
                    return {
                        arc,
                        along,
                        level,
                        held.travelled + (piece.way() > 0.0F ? ahead : length - ahead),
                        arc.bent == 0.0F ? float2(along / width, width) : float2(0.0F),
                        held.travelled + length,
                        held.passed,
                        held.passed + 1U
                    };
                };
                return level > held.crest ? shown() : with<&Seen::travelled, &Seen::passed>(held, held.travelled + length, held.passed + 1U);
            };
            return width > apart() ? passed() : with<&Seen::travelled>(held, held.travelled + metal::abs(piece.to.y - piece.from.y));
        });
    }

    auto at(const float x, const float lost = 0.0F) const -> Section_moments {
        const Seen met = seen(x);
        return met.arc.at(met.along, lost);
    }

    auto ending(const float x) const -> Section_moments { return at(x); }

    auto over(const float x, const float from, const float to) const -> Section_moments {
        struct Walk {
            Run run;
            Run top;
            float way = 0.0F;
            float wall = 0.0F;
        };

        const Walk walk = walked(Walk{}, [&](const Walk held, const Piece piece) -> Walk {
            const float ahead = piece.start() - x;
            const auto passed = [&]() -> Walk {
                const float way = piece.way();
                const bool turned = held.way * way < 0.0F;
                const Run run = turned ? Run{} : held.run;
                const Outline_arc arc = piece.arc();
                const float near = metal::max(from, ahead);
                const float far = metal::min(to, ahead + piece.width());
                const auto entered = [&]() -> Run {
                    const Section_moments first = arc.at(near - ahead);
                    const Section_moments last = arc.at(far - ahead);
                    const bool lower = near < run.span.x;
                    const bool upper = far > run.span.y;
                    return {
                        float2(lower ? near : run.span.x, upper ? far : run.span.y),
                        float2(lower ? first.height : run.level.x, upper ? last.height : run.level.y),
                        float2(lower ? first.slope : run.steepness.x, upper ? last.slope : run.steepness.y),
                        run.seen + (far - near),
                        run.sum + arc.over(near - ahead, far - near) + Section_moments{.slope = turned ? 0.0F : way * held.wall}
                    };
                };
                return {far > near ? entered() : run, turned ? held.top.over(held.run) : held.top, way, 0.0F};
            };
            return piece.width() > apart() ? passed() : with<&Walk::wall>(held, held.wall + (ahead > from && ahead < to ? piece.to.y - piece.from.y : 0.0F));
        });
        const Run top = walk.top.over(walk.run);
        return with<&Section_moments::bend>(top.sum, top.steepness.y - top.steepness.x) * safe_div(to - from, top.seen);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Corners>
static inline auto outlined(const uint count, const Corners corner_of, const bool doubled, const bool joined, const Dual<2> across, const float size, const float repeat = 0.0F) -> Section_sample {
    const auto formed = [&]() -> Section_sample {
        const auto outline = Outline_section<Corners>::of(count, corner_of, doubled, joined, repeat / size);
        const Dual<2> place = across / size;
        const Blur blur = Blur::of(place.slope, place.variance);
        const auto laps = repeated(outline, outline.period, outline.period > 0.0F ? outline.start() : 0.0F);
        const auto met = [&](const float x) { return outline.seen(x - laps.lap(x) * outline.period); };
        const auto girth = [&](const float x) {
            const auto held = met(x);
            return held.girth + laps.lap(x) * held.travelled;
        };
        const auto shown = met(place.value);
        const float slope = shown.arc.at(shown.along).slope;
        const float width = metal::sqrt(12.0F * blur.variance());
        const Response<float> mean = outline.period > 0.0F ? laps.averaged(place.value, blur) : Section_mean::under(outline, place.value, blur).response();
        return {
            .height = mean.applied(place) * size,
            .girth = size * girth(place.value),
            .whole = size * shown.travelled,
            .stretch = width < 32.0F * outline.apart() ? metal::sqrt(1.0F + slope * slope) : (girth(place.value + 0.5F * width) - girth(place.value - 0.5F * width)) / width,
            .place = shown.flat.x,
            .flat = size * shown.flat.y,
            .piece = shown.piece
        };
    };
    return size > 0.0F && Outline_section<Corners>::drawn(count, corner_of, doubled) ? formed() : Section_sample{.girth = across.value, .whole = repeat};
}

inline auto material_section::operator()(const Dual<2> across, const float size, const float repeat) const -> Section_sample {
    return outlined(corners.count, Listed_corners{corners.first}, mirrored != 0U, closed != 0U, across, size, repeat);
}

MEANING("Squared sine of the slope summed across one section, over the size it is formed at") inline auto material_section::energy(const float repeat) const -> float {
    const auto summed = [&] {
        const auto outline = Outline_section<Listed_corners>::of(corners.count, {corners.first}, mirrored != 0U, closed != 0U, repeat);
        return outline.over(repeat > 0.0F ? outline.start() : outline.bounds.x, 0.0F, repeat > 0.0F ? repeat : outline.bounds.y - outline.bounds.x).power;
    };
    return Outline_section<Listed_corners>::drawn(corners.count, {corners.first}, mirrored != 0U) ? summed() : 0.0F;
}

inline auto material_section::levels() const -> float2 {
    return fold(Steps<field_rows_limit>(corners.count), float2(0.0F), [&](const uint index, const float2 held) {
        const float height = corners.first[index].height;
        return float2(metal::min(held.x, height), metal::max(held.y, height));
    });
}

#endif
