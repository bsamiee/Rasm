#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(variation) UNUSED_WHEN_ZERO imaging_film_variation {
    float amount PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the film as a share of its thickness");
    float width PARAMETER(parameter_unit_meter, 1.0e-5F, 1.0F, "Distance between changes across the direction");
    float length PARAMETER(parameter_unit_meter, 1.0e-5F, 10.0F, "Distance between changes along the direction");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction the pattern runs in") USUAL(-3.1415927F, 3.1415927F);
} imaging_film_variation;

typedef enum __attribute__((enum_extensibility(closed))) imaging_mark_shape : uint32_t {
    imaging_mark_shape_spot MEANING("Drop, bubble, stain or speck, an area with a ragged outline"),
    imaging_mark_shape_line MEANING("Fiber, hair or ridge, bent and thinning toward its ends"),
    imaging_mark_shape_lap MEANING("Pleat, with a ramp on one side and a cut edge on the other"),
    imaging_mark_shape_run MEANING("Water that ran down and stopped in a bead")
} imaging_mark_shape;

typedef struct SUBJECT(variation) UNUSED_WHEN_ZERO imaging_scattered_marks {
    imaging_mark_shape shape;
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Mean distance between marks, 0 for none") USUAL(0.0F, 0.2F);
    float clear PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the area left clear between bursts of marks, 0 spreads them evenly");
    float burst PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Size of a burst");
    float size PARAMETER(parameter_unit_meter, 1.0e-6F, 2.0F, "Median diameter of a spot or length of any other mark") USUAL(1.0e-4F, 0.3F);
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of size");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a line, a run or the ramp of a pleat") USUAL(2.0e-5F, 0.01F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of a spot's outline as a share of its radius, or of the way of a run as a share of its width");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its radius over which a spot fades out, 0 for a clear edge");
    float curl PARAMETER(parameter_unit_radian, 0.0F, 6.0F, "Most a line or a pleat turns from one end to the other");
    float fork PARAMETER(parameter_unit_radian, 0.0F, 1.2F, "Angle at which a line or a pleat parts in two halfway, 0 for none");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of their length, from the right edge toward the foot at a quarter turn") USUAL(-3.1415927F, 3.1415927F);
    float angle_spread PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of that direction. Past 1 every direction up to it is as likely");
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the strength that differs from mark to mark");
    uint32_t seed SEED("Draw of these marks alone, so they can be dealt again while the others stay");
} imaging_scattered_marks;

static_assert(sizeof(imaging_film_variation) == 16U && alignof(imaging_film_variation) == 4U && sizeof(imaging_scattered_marks) == 60U && alignof(imaging_scattered_marks) == 4U);

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint mark_crowd = 64U;
constexpr constant float frayed_reach = 2.5F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Dried_rim {
    float width;
    float inset;

    auto operator()(const float inside, const float texel) const -> float { return (gathered(inside + 0.5F * texel) - gathered(inside - 0.5F * texel)) / texel; }

private:
    auto gathered(const float inside) const -> float {
        const float start = metal::min(inset - 0.125F * width, 0.0F);
        const float rise = inset - start;
        const float risen = metal::clamp(inside - start, 0.0F, rise);
        return 0.5F * risen * risen / rise - width * expm1(-metal::max(inside - inset, 0.0F) / width);
    }
};

struct Mark_cover {
    float covered = 0.0F;
    float rim MEANING("Share of a line where the mark dried, thickest at its edge") = 0.0F;
    float level MEANING("Height of the mark over its highest place") = 0.0F;
    float2 slope = float2(0.0F);

    static auto disc_area(const float radius, const float fade) -> float {
        const float edge = radius / fade + 0.5F;
        const float across = fade * edge * edge;
        return M_PI_F * (radius < 0.5F * fade ? across * across * (0.5F - 0.2F * edge) : radius * radius + 0.05F * fade * fade);
    }

    static auto spread(const float inside, const float2 outward, const float fade, const float sunk, const Dried_rim rim, const float texel) -> Mark_cover {
        const float deep = metal::saturate((inside - sunk) / fade + 0.5F);
        const float level = metal::smoothstep(0.0F, 1.0F, deep);
        return {level, rim.width > 0.0F ? rim(inside, texel) : 0.0F, level, -6.0F * deep * (1.0F - deep) / fade * outward};
    }

    auto scaled(const float strength) const -> Mark_cover { return {covered * strength, rim * strength, level * strength, slope * strength}; }

    auto over(const Mark_cover held) const -> Mark_cover {
        const bool higher = level > held.level;
        return {metal::max(covered, held.covered), metal::max(rim, held.rim), higher ? level : held.level, higher ? slope : held.slope};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILMS]

static inline auto varied(const imaging_film_variation variation, const float2 point, const float texel, const uint field) -> float {
    const auto turn = rotation(-variation.angle);
    const float2 size(variation.length, variation.width);
    const auto drawn = [&] { return gradient_noise(field)(turn * point / size, metal::float2x2(turn[0] * texel / size, turn[1] * texel / size)).value; };
    return variation.amount > 0.0F ? drawn() : 0.0F;
}

static inline auto roughened(const float2 point, const float size, const float texel, const uint field, const float falloff = 0.8F) -> float {
    return fbm(field, {.detail = 6.0F, .roughness = metal::exp2(-falloff), .lacunarity = 2.0F})(point / size, texel / size).value;
}

static inline auto tide_mark(const float distance, const float width) -> float { return metal::exp(-metal::abs(distance) / width); }

static inline auto share_below(const float share, const Dual<2> level) -> float {
    return share <= 0.0F ? 0.0F : share >= 1.0F ? 1.0F : normal_survival((level.value - normal_quantile(share)) * metal::rsqrt(metal::max(level.variance, FLT_EPSILON)));
}

static inline auto share_below(const float share, const float level, const float grains_per_texel) -> float {
    const float seen = frequency_clamp(grains_per_texel);
    return share_below(share, Dual<2>(level * seen, float2(0.0F), metal::float2x2(0.0F), 1.0F - seen * seen + grains_per_texel * grains_per_texel));
}

// --- [MARKS]

static inline auto ragged_radius(const float radius, const float2 outward, const float roughness, const float texel, const uint field) -> float {
    const float ragged = roughness > 0.0F ? roughness * roughened(radius * outward, 0.8F * radius, texel, field) : 0.0F;
    return radius * metal::max(1.0F + ragged, 0.1F);
}

static inline auto marked(const imaging_scattered_marks& marks, const float size, const float4 draw, const uint key, const float2 local, const Dried_rim rim, const float texel) -> Mark_cover {
    const float reach = 0.5F * size;
    const float share = local.x / reach;
    const float side = draw.y < 0.5F ? 1.0F : -1.0F;
    const float bow = 0.25F * marks.curl * (2.0F * draw.x - 1.0F) / reach;
    const float offset = local.y - bow * local.x * local.x;
    const float lean = 2.0F * bow * local.x;
    const float parted = marks.fork > 0.0F ? side * metal::tan(marks.fork) : 0.0F;
    const bool parts = marks.fork > 0.0F && share > 0.0F;
    const auto spotted = [&] {
        const float radius = metal::length(local);
        const float2 outward = safe_div(local, float2(radius), float2(1.0F, 0.0F));
        const float own = marks.softness * reach;
        const float fade = metal::max(own, texel);
        const float sunk = 0.5F * marks.softness * own;
        return Mark_cover::spread(ragged_radius(reach, outward, marks.roughness, texel, key) - radius, outward, fade, sunk, rim, texel)
            .scaled(Mark_cover::disc_area(reach - sunk, own) / Mark_cover::disc_area(reach - sunk, fade));
    };
    const auto lined = [&] {
        const float branched = parts ? offset - parted * local.x : INFINITY;
        const bool forked = metal::abs(branched) < metal::abs(offset);
        const float beside = forked ? branched : offset;
        const float rate = -lean - (forked ? parted : 0.0F);
        const float half_width = 0.5F * marks.width;
        const float spread = metal::length(float2(half_width, 0.5F * texel));
        const float kept = metal::sqrt(metal::saturate((forked ? 0.8F : 1.0F) - share * share));
        const float level = kept * half_width / spread * metal::exp(-beside * beside / (spread * spread));
        const float fall = -2.0F * beside / (spread * spread) * level;
        return Mark_cover{kept * outline_coverage(metal::abs(beside) * metal::rsqrt(1.0F + rate * rate), marks.width, texel), 0.0F, level, float2(fall * rate, fall)};
    };
    const auto lapped = [&] {
        const float width = marks.width * (0.35F + 0.65F * draw.z) * metal::max(share + 1.0F, 0.05F);
        const auto pleated = [&](const float beside, const float rate) {
            const float ramp = side * beside / width;
            const float raised = ramp < 1.0F ? shape_coverage(-side * beside, texel) * metal::sqrt(metal::saturate(1.0F - share * share)) : 0.0F;
            const float fall = -raised * side / width;
            return Mark_cover{raised, 0.0F, raised * (1.0F - metal::max(ramp, 0.0F)), float2(-fall * rate, fall)};
        };
        const Mark_cover whole = pleated(offset, lean);
        return parts ? pleated(offset - parted * local.x, lean + parted).over(whole) : whole;
    };
    const auto ran = [&] {
        const float passed = local.x + reach;
        const float wander = marks.roughness * marks.width * gradient_noise(float2(local.x / (14.0F * marks.width), 0.5F), key);
        const float half_width = 0.5F * marks.width * metal::mix(0.5F, 1.0F, draw.z) * (0.65F + 0.35F * metal::smoothstep(0.75F, 1.0F, passed / size));
        const float2 beyond(metal::max(passed - size + half_width, 0.0F) - metal::max(half_width - passed, 0.0F), local.y - wander);
        return Mark_cover::spread(half_width - metal::length(beyond), safe_normalize(beyond), texel, 0.0F, rim, texel);
    };
    const auto traced = [&] {
        switch (marks.shape) {
        case imaging_mark_shape_spot:
            return spotted();
        case imaging_mark_shape_line:
            return lined();
        case imaging_mark_shape_lap:
            return lapped();
        case imaging_mark_shape_run:
            return ran();
        }
    };
    return traced().scaled(1.0F - marks.variation * draw.w);
}

MEANING("Distance outside the nearest of the drops that make a tone, below 0 inside one. The tone at its middle says whether a drop is there") template <typename Tone>
[[gnu::always_inline]] static inline auto thrown(const Mark_law law, const Mark_bursts bursts, const float roughness, const float2 point, const float texel, const uint field, const Tone tone)
    -> float {
    constexpr uint most_steps = 4096U;
    constexpr float densest = 5.0F;
    constexpr float crowded = 16.0F;
    const float reach = 0.5F * law.longest() * (1.0F + frayed_reach * roughness);
    const float filled = M_PI_4_F * law.mean(2.0F) * (1.0F + roughness * roughness);
    const float2 cell(metal::sqrt(crowded * filled / (densest * bursts.strongest())));
    const auto search = Poisson_points<2>::around(lattice_at(point / cell), cell, reach + texel, crowded, mark_crowd, field);
    return fold(Steps<most_steps>(search.count()), reach, [&](const uint step, const float held) {
        const Poisson_point<2> drop = search(step);
        const auto met = [&] {
            const uint4 words = pcg(uint4(drop.words.w, 0U, 0U, 1U));
            const float radius = 0.5F * law.sized(unit_draws(words).x);
            const float away = metal::length(drop.apart);
            const bool rough = roughness > 0.0F && away < radius * (1.0F + frayed_reach * roughness) + texel;
            return away - ragged_radius(radius, safe_div(drop.apart, float2(away), float2(1.0F, 0.0F)), rough ? roughness : 0.0F, texel, words.w);
        };
        const auto wanted = [&] {
            const float density = metal::min(-log1p(-metal::min(tone(point - drop.apart), 1.0F - FLT_EPSILON)), densest) / filled;
            return search.wanted(density * bursts(search.site(drop), branch(field, 1U)));
        };
        const float edge = search.near(drop) ? met() : held;
        return edge < held && drop.rank() < wanted() ? edge : held;
    });
}

static inline auto scattered(const imaging_scattered_marks marks, const float2 point, const float texel, const uint field, const Dried_rim rim = {0.0F, 0.0F}) -> Mark_cover {
    constexpr uint most_steps = 1024U;
    const uint own = branch(field, marks.seed);
    const auto found = [&] {
        const bool round = marks.shape == imaging_mark_shape_spot;
        const Mark_law law{marks.size, marks.size_spread, 0.0F, marks.angle_spread};
        const Mark_bursts bursts{marks.clear, marks.burst};
        const metal::float2x2 frame = rotation(marks.angle);
        const float2 laid = point * frame;
        const float length = law.longest();
        const float reach = 0.5F * length * (round ? 1.0F + frayed_reach * marks.roughness : 1.0F);
        const float leaning = round ? 1.0F : law.leaning(marks.fork);
        const float2 box = float2(reach, reach * leaning + (round ? 0.0F : 0.125F * marks.curl * length + (2.0F + frayed_reach * marks.roughness) * marks.width));
        const float density = 1.0F / (marks.spacing * marks.spacing);
        const float filled = round ? 0.25F * law.mean(2.0F) * (1.0F + marks.roughness * marks.roughness) * Mark_cover::disc_area(1.0F - 0.5F * marks.softness * marks.softness, marks.softness)
                                   : M_PI_4_F * marks.width * law.mean(1.0F);
        const float seen = frequency_clamp(texel / law.carrying(round ? 2.0F : 1.0F));
        const float2 cell = Poisson_points<2>::cell_of(box, marks.spacing);
        const auto search = Poisson_points<2>::around(lattice_at(laid / cell), cell, box + texel, density * bursts.strongest() * cell.x * cell.y, mark_crowd, own);
        const Mark_cover near = fold(Steps<most_steps>(seen > 0.0F ? search.count() : 0U), Mark_cover{}, [&](const uint step, const Mark_cover held) {
            const Poisson_point<2> mark = search(step);
            const auto met = [&] {
                const uint4 words = pcg(uint4(mark.words.w, 0U, 0U, 1U));
                const float4 body = unit_draws(words);
                const metal::float2x2 turned = rotation(law.turned(body.y));
                const Mark_cover drawn = marked(marks, law.sized(body.x), unit_draws(pcg(words)), words.w, mark.apart * turned, rim, texel);
                return with<&Mark_cover::slope>(drawn, turned * drawn.slope).over(held);
            };
            return search.near(mark) && mark.rank() < search.wanted(density * bursts(search.site(mark), branch(own, 1U))) ? met() : held;
        });
        const auto unseen = [&] {
            const float power = round ? 2.0F : 1.0F;
            const float held = law.mean(power);
            const float along = round ? metal::sqrt(filled) : held;
            const float lying = density * filled * metal::mix(1.0F, bursts(laid, branch(own, 1U)), frequency_clamp(texel / marks.burst));
            const float variance = law.mean(2.0F * power) / (held * held) * safe_div(1.0F + seen, (1.0F - seen) * lying);
            const Shot_noise number = shot_noise(laid, texel * metal::transpose(frame), metal::float2x2(0.0F), float2(along, filled / along), variance, branch(own, 2U), leaning);
            return Poisson_points<2>::mean_share(lying, number.share * (1.0F + 0.5F * lying * number.variance), seen) * (1.0F - 0.5F * marks.variation);
        };
        const float mean = seen < 1.0F && filled > 0.0F ? unseen() : 0.0F;
        return Mark_cover{mean + seen * near.covered, seen * near.rim, seen * near.level, seen * (frame * near.slope)};
    };
    return marks.spacing > 0.0F && marks.size > 0.0F ? found() : Mark_cover{};
}

#endif
