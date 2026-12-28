#pragma once

#include "graphics/shading/fields/rows.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_corner {
    float place PARAMETER(parameter_unit_one, -1024.0F, 1024.0F, "Place across the run of the point where its 2 flats would meet");
    float height PARAMETER(parameter_unit_one, -1024.0F, 1024.0F, "Height of that point");
    float radius PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Radius it is bent to, 0 for a sharp one");
} material_corner;

ROWS(material_corner);

typedef struct material_section {
    material_corner_rows corners MEANING("Corners in the order the outline is drawn, over the size the section is formed at. One can stand above the last for a wall, or behind it where a seam folds "
                                         "over itself. Fewer than 2 leave the face flat");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 to repeat them on the other side of place 0, a first corner at 0 staying one");
    uint32_t closed PARAMETER(parameter_unit_one, 0, 1, "1 to join the last corner to the first, as round a wire or a tube, 0 for a face that runs on level at both ends");
#ifdef __METAL_VERSION__
    auto operator()(const Dual<2> across, const float size, const float repeat = 0.0F) const -> struct Section_sample;
    auto levels() const -> float2;
#endif
} material_section;

static_assert(sizeof(material_section) == 24U && alignof(material_section) == 8U);

#ifdef __METAL_VERSION__

struct Section_sample {
    Dual<2> height MEANING("Mean height the pixel sees from above");
    Dual<2> covered MEANING("Share of the pixel over the section, below 1 beside a closed outline") = 1.0F;
    float girth MEANING("Meters along the outline from its start to the point in view");
    float stretch MEANING("Outline over the distance it covers") = 1.0F;
    float place MEANING("Share of the way across the flat in view");
    float flat MEANING("Meters across that flat, 0 on a bend");
    float power MEANING("Squared sine of the slope, summed across one section in meters");
    uint piece MEANING("Number of that flat or bend along the outline, the same in every repeat");
};

struct Section_layer {
    float2 span = float2(INFINITY, -INFINITY);
    float2 level = 0.0F;
    float2 steepness = 0.0F;
    float seen = 0.0F;
    float area = 0.0F;
    float rise = 0.0F;
    float power = 0.0F;
    float length = 0.0F;

    auto at(const float place) const -> float { return metal::mix(level.x, level.y, metal::saturate(safe_div(place - span.x, span.y - span.x))); }

    auto met(const Section_layer other) const -> Section_layer {
        const auto stacked = [&]() -> Section_layer {
            const float2 shared(metal::max(span.x, other.span.x), metal::min(span.y, other.span.y));
            const float middle = 0.5F * (shared.x + shared.y);
            const bool above = other.at(middle) > at(middle);
            const Section_layer upper = above ? other : *this;
            const Section_layer lower = above ? *this : other;
            const float left = 1.0F - metal::saturate((shared.y - shared.x) / lower.seen);
            const bool2 beyond(lower.span.x<upper.span.x, lower.span.y> upper.span.y);
            const float walls = (beyond.x ? upper.level.x - lower.at(upper.span.x) : 0.0F) + (beyond.y ? lower.at(upper.span.y) - upper.level.y : 0.0F);
            return {
                .span = metal::select(upper.span, lower.span, beyond),
                .level = metal::select(upper.level, lower.level, beyond),
                .steepness = metal::select(upper.steepness, lower.steepness, beyond),
                .seen = upper.seen + left * lower.seen,
                .area = upper.area + left * lower.area,
                .rise = upper.rise + left * lower.rise + walls,
                .power = upper.power + left * lower.power,
                .length = upper.length + left * lower.length
            };
        };
        return other.seen <= 0.0F ? *this : seen <= 0.0F ? other : stacked();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Corner>
static inline auto outlined(const uint count, const Corner corner_of, const bool doubled, const bool joined, const Dual<2> across, const float size, const float repeat = 0.0F) -> Section_sample {
    constexpr float finest = 256.0F * FLT_EPSILON;

    struct Bend {
        float2 entry;
        float2 exit;
        float2 before;
        float2 after;
        float radius;
    };

    struct Windows {
        float4 from = INFINITY;
        float4 to = -INFINITY;
        float4 low = 0.0F;
        float4 high = 0.0F;
        float4 climbing = 0.0F;
        float4 leaving = 0.0F;
        float4 seen = 0.0F;
        float4 area = 0.0F;
        float4 rise = 0.0F;
        float4 power = 0.0F;
        float4 length = 0.0F;

        auto layer(const uint lane, const float origin) const -> Section_layer {
            return {
                .span = float2(from[lane], to[lane]) - origin,
                .level = float2(low[lane], high[lane]),
                .steepness = float2(climbing[lane], leaving[lane]),
                .seen = seen[lane],
                .area = area[lane],
                .rise = rise[lane],
                .power = power[lane],
                .length = length[lane]
            };
        }
    };

    struct Walk {
        Windows run;
        float4 wall = 0.0F;
        float way = 0.0F;
        float travelled = 0.0F;
        Section_layer pixel;
        Section_layer whole;
        float crest = -INFINITY;
        float girth = 0.0F;
        float2 flat = 0.0F;
        uint pieces = 0U;
        uint piece = 0U;

        auto finished(const float4 origins) const -> Walk {
            return with<&Walk::run, &Walk::wall, &Walk::pixel, &Walk::whole>(
                *this, Windows{}, float4(0.0F), pixel.met(run.layer(0U, origins.x)).met(run.layer(1U, origins.y)).met(run.layer(2U, origins.z)), whole.met(run.layer(3U, 0.0F)));
        }
    };

    struct Path {
        Walk walk;
        Bend bend;
    };

    const bool repeating = repeat > 0.0F;
    const int used = int(metal::min(count, uint(field_rows_limit)));
    const auto formed = [&]() -> Section_sample {
        const bool centered = doubled && metal::abs(corner_of(0U).place) <= finest * safe_div(repeat, size);
        const int shared = int(centered);
        const int reflected = doubled ? used - shared : 0;
        const int whole = used + reflected;
        const auto drawn = [&](const int side) -> material_corner {
            const material_corner own = corner_of(uint(side < 0 ? shared - 1 - side : side));
            return {centered && side == 0 ? 0.0F : side < 0 ? -own.place : own.place, own.height, own.radius};
        };
        const float2 bounds = fold(Steps<field_rows_limit>(uint(used)), float2(INFINITY, -INFINITY), [&](const uint index, const float2 held) {
            const float place = corner_of(index).place;
            return float2(metal::min(held.x, doubled ? -metal::abs(place) : place), metal::max(held.y, doubled ? metal::abs(place) : place));
        });
        const float extent = metal::max3(metal::abs(bounds.x), metal::abs(bounds.y), safe_div(repeat, size));
        const float apart = finest * extent;
        const float width = metal::max(metal::length(across.slope) / size, apart);
        const float beyond = bounds.y - bounds.x + 2.0F * width;
        const float period = repeating ? repeat / size : 4.0F * beyond;
        const float order = drawn(used - 1).place < drawn(-reflected).place ? -1.0F : 1.0F;

        const auto corner = [&](const int index) -> material_corner {
            const int outside = metal::min(index, 0) + metal::max(index - whole + 1, 0);
            const bool wraps = repeating || joined;
            const material_corner own = drawn((wraps ? (index + whole) % whole : index - outside) - reflected);
            const float shift = joined ? 0.0F : repeating ? period * float(metal::clamp(outside, -1, 1)) : beyond * float(outside);
            return {own.place + order * shift, own.height, wraps || outside == 0 ? own.radius : 0.0F};
        };
        const auto bend = [&](const int index) -> Bend {
            const material_corner own = corner(index);
            const auto side = [&](const int way) {
                const material_corner other = corner(index + way);
                const float2 run = float(way) * float2(other.place - own.place, other.height - own.height);
                const float span = metal::length(run);
                return span > apart ? float3(run / span, span * safe_div(own.radius, own.radius + other.radius)) : float3(0.0F);
            };
            const float3 back = side(-1);
            const float3 ahead = side(1);
            const float2 before = metal::any(back.xy != 0.0F) ? back.xy : ahead.xy;
            const float2 after = metal::any(ahead.xy != 0.0F) ? ahead.xy : back.xy;
            const float turned = safe_div(wedge(before, after), 1.0F + metal::dot(before, after), metal::copysign(FLT_MAX, wedge(before, after)));
            const float reach = metal::min3(own.radius * metal::abs(turned), back.z, ahead.z);
            const float2 point(own.place, own.height);
            return {point - reach * before, point + reach * after, before, after, safe_div(reach, turned)};
        };

        const int first = repeating || joined ? 0 : -1;
        const Bend opening = bend(first);
        const float start = joined || !repeating ? bounds.x - (joined ? 0.0F : beyond) : metal::min(opening.entry.x, opening.entry.x + order * period);
        const float middle = repeating ? across.value / size : metal::clamp(across.value / size, bounds.x - beyond, bounds.y + beyond);
        const float laps = metal::floor(width / period);
        const float turns = metal::floor((middle - start) / period);
        const float place = middle - turns * period;
        const float low = place - 0.5F * width - period * metal::floor((place - 0.5F * width - start) / period);
        const float part = width - laps * period;
        const float4 copies(0.0F, -period, period, -INFINITY);
        const float4 lows = low + copies;
        const float4 highs(low + part + copies.xyz, INFINITY);
        const float4 centers = place + copies;

        const auto stood = [&](const Walk held, const float2 from, const float2 to) -> Walk {
            const float rise = to.y - from.y;
            return with<&Walk::wall, &Walk::travelled>(held, held.wall + metal::select(float4(0.0F), float4(rise), lows < from.x && highs > from.x), held.travelled + metal::abs(rise));
        };
        const auto crossed = [&](const Walk held, const float2 from, const float2 to, const float2 leaving, const float2 arriving) -> Walk {
            const float way = to.x > from.x ? 1.0F : -1.0F;
            const Walk before = held.way * way < 0.0F ? held.finished(lows) : held;
            const Windows run = before.run;
            const float2 left = way > 0.0F ? from : to;
            const float2 sines = way > 0.0F ? float2(leaving.y, arriving.y) : -float2(arriving.y, leaving.y);
            const float span = metal::abs(to.x - from.x);
            const float bent = (sines.y - sines.x) / span;
            const auto sine = [&](const float4 along) { return sines.x + bent * along; };
            const auto cosine = [&](const float4 along) { return metal::sqrt(metal::max(1.0F - sine(along) * sine(along), FLT_EPSILON)); };
            const auto level = [&](const float4 along) { return left.y + along * (sines.x + sine(along)) / (cosine(float4(0.0F)) + cosine(along)); };
            const auto outline = [&](const float4 near, const float4 far) {
                const float4 both = cosine(near) + cosine(far);
                const float4 slope = (sine(near) + sine(far)) / both;
                const float4 turned = metal::abs(sine(far) - sine(near)) / both;
                return (far - near) * metal::sqrt((1.0F + slope * slope) * (1.0F + turned * turned)) * safe_div(metal::atan(turned), turned, float4(1.0F));
            };
            const float4 near = metal::clamp(lows - left.x, 0.0F, span);
            const float4 far = metal::clamp(highs - left.x, 0.0F, span);
            const float4 across_by = far - near;
            const bool4 hit = across_by > 0.0F;
            const bool4 lower = hit && near + left.x < run.from;
            const bool4 upper = hit && far + left.x > run.to;
            const float4 slope = (sine(near) + sine(far)) / (cosine(near) + cosine(far));
            const float4 length = outline(near, far);
            const float4 inside = centers - left.x;
            const bool4 found = inside >= 0.0F && inside <= span;
            const float4 heights = metal::select(float4(-INFINITY), level(metal::clamp(inside, 0.0F, span)), found);
            const int lane = highest_lane(heights);
            const float reached = found[lane] ? inside[lane] : 0.0F;
            const float ahead = outline(float4(0.0F), float4(reached)).x;
            const bool seen = heights[lane] > before.crest;
            return {
                .run =
                    {.from = metal::select(run.from, near + left.x, lower),
                        .to = metal::select(run.to, far + left.x, upper),
                        .low = metal::select(run.low, level(near), lower),
                        .high = metal::select(run.high, level(far), upper),
                        .climbing = metal::select(run.climbing, sine(near) / cosine(near), lower),
                        .leaving = metal::select(run.leaving, sine(far) / cosine(far), upper),
                        .seen = run.seen + across_by,
                        .area = run.area + across_by * (level(near) + 4.0F * level(0.5F * (near + far)) + level(far)) / 6.0F,
                        .rise = run.rise + across_by * slope + way * before.wall,
                        .power = run.power + across_by * (sine(near) * sine(near) + sine(near) * sine(far) + sine(far) * sine(far)) / 3.0F,
                        .length = run.length + length},
                .wall = 0.0F,
                .way = way,
                .travelled = before.travelled + length.w,
                .pixel = before.pixel,
                .whole = before.whole,
                .crest = seen ? heights[lane] : before.crest,
                .girth = seen ? before.travelled + (way > 0.0F ? ahead : length.w - ahead) : before.girth,
                .flat = seen ? (bent == 0.0F ? float2(reached / span, span) : float2(0.0F)) : before.flat,
                .pieces = before.pieces + 1U,
                .piece = seen ? before.pieces : before.piece
            };
        };
        const auto passed = [&](const Walk held, const float2 from, const float2 to, const float2 leaving, const float2 arriving) {
            return metal::abs(to.x - from.x) > apart ? crossed(held, from, to, leaving, arriving) : stood(held, from, to);
        };
        const auto rounded = [&](const Walk held, const Bend own) {
            const float side = own.before.y + own.after.y < 0.0F ? -1.0F : 1.0F;
            const float2 upright(0.0F, side);
            const float2 widest = own.entry + own.radius * float2(side - own.before.y, own.before.x);
            return own.radius != 0.0F && own.before.x * own.after.x < 0.0F ? passed(passed(held, own.entry, widest, own.before, upright), widest, own.exit, upright, own.after)
                                                                           : passed(held, own.entry, own.exit, own.before, own.after);
        };
        const Path path = fold(Steps<2U * field_rows_limit>(uint(whole - first)), Path{Walk{}, opening}, [&](const uint index, const Path held) {
            const Bend next = bend(first + int(index) + 1);
            return Path{passed(rounded(held.walk, held.bend), held.bend.exit, next.entry, held.bend.after, held.bend.after), next};
        });
        const Walk walked = path.walk.finished(lows);

        const Section_layer pixel = walked.pixel;
        const Section_layer outline = walked.whole;
        const float seen = pixel.seen + laps * outline.seen;
        const float share = safe_div(1.0F, seen);
        const float slope = (pixel.rise + laps * outline.rise) * share;
        const float lost = metal::max((pixel.power + laps * outline.power) * share - slope * slope / (1.0F + slope * slope), 0.0F);
        const float edges = float(pixel.span.y >= part - apart) - float(pixel.span.x <= apart);
        return {
            .height = across.mapped(size * (pixel.area + laps * outline.area) * share, slope, (pixel.steepness.y - pixel.steepness.x) * share / size) + hidden(across, lost),
            .covered = across.mapped(metal::min(seen / width, 1.0F), edges / (width * size)),
            .girth = size * (walked.girth + turns * walked.travelled),
            .stretch = seen > 0.0F ? (pixel.length + laps * outline.length) * share : 1.0F,
            .place = walked.flat.x,
            .flat = size * walked.flat.y,
            .power = size * outline.power,
            .piece = walked.piece
        };
    };
    const bool bounded = used > 1 || (used == 1 && doubled && metal::abs(corner_of(0U).place) > finest);
    return bounded && size > 0.0F ? formed() : Section_sample{.girth = across.value};
}

inline auto material_section::operator()(const Dual<2> across, const float size, const float repeat) const -> Section_sample {
    return outlined(corners.count, [&](const uint index) -> material_corner { return corners.first[index]; }, mirrored != 0U, closed != 0U, across, size, repeat);
}

inline auto material_section::levels() const -> float2 {
    return fold(Steps<field_rows_limit>(corners.count), float2(0.0F), [&](const uint index, const float2 held) {
        const float height = corners.first[index].height;
        return float2(metal::min(held.x, height), metal::max(held.y, height));
    });
}

#endif
