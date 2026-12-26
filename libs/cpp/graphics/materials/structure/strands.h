#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_strand_directions = 96, material_strand_tooled = 384, material_strand_candidates = 1280, material_strand_wiped = 2816, material_strand_furred = 5120 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_strands {
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Median length of a strand") USUAL(0.001F, 0.3F);
    float length_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the lengths reach either side of the median");
    float width PARAMETER(parameter_unit_meter, 0.000001F, 1.0F, "Median width of a strand, shoulders included") USUAL(0.00001F, 0.001F);
    float width_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the widths reach either side of the median");
    float depth PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Median rise of a strand's middle line, negative where a tool cut it") USUAL(-0.00001F, 0.0001F);
    float depth_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the depths reach, a wide strand being the deep one");
    float curvature PARAMETER(parameter_unit_per_meter, -10000.0F, 10000.0F, "Mean curvature of a strand against its guide");
    float curvature_spread PARAMETER(parameter_unit_per_meter, 0.0F, 10000.0F, "Farthest a strand's curvature departs from the mean") USUAL(0.0F, 200.0F);
    float orientation PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Mean angle between a strand and its guide, spiraling about a round one");
    float orientation_spread PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Farthest a strand's angle departs from the mean, every direction being equal at half a turn");
    float crossing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the 2 directions strands alternate between, 0 keeping one");
    float density PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Mean number of strands over a point, 0 for none") USUAL(0.01F, 4.0F);
    float density_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the density reaches between bundles");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strand over which its ends narrow and shallow, blunt at 0 and a spindle at 1");
    float displaced PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matter under the middle line that stands in 2 shoulders beside it, 1 moving matter and removing none");
    float effaced PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strand lost where a deeper or higher one crosses it, 0 piling both up and 1 leaving the deeper alone, as a later cut does");
    uint32_t seed MEANING("Draw of the field");
#ifdef __METAL_VERSION__
    template <uint32_t Candidates, bool Round = false>
    auto drawn(const struct Strand_guide guide) const -> struct Strand_sample;
    auto operator()(const struct Strand_guide guide) const -> struct Strand_sample;
#endif
} material_strands;

#ifdef __METAL_VERSION__

#include "../../shading/dual.h"
#include "../../shading/hash.h"
#include "../../shading/surface_location.h"
#include "../../shading/surface_properties.h"

struct Strand_guide {
    Dual<2> along;
    Dual<2> across;
    bool closed;

    auto steered(const Dual<2> offset) const -> Strand_guide { return {along, across + offset, closed}; }

    auto metric() const -> metal::float2x2 { return {along.slope * (closed ? math_tau * across.value : 1.0F), across.slope}; }
};

struct Strand_sample {
    Dual<2> height = 0.0F;
    float3 spread = 0.0F;
    float clear = 1.0F;
    float2 tangent = 0.0F;
    float2 place = 0.0F;
    float order = 0.0F;
    uint element = 0U;

    auto coverage() const -> float { return 1.0F - clear; }

    friend auto operator+(const Strand_sample below, const Strand_sample above) -> Strand_sample {
        const Strand_sample upper = above.order > below.order ? above : below;
        return {below.height + above.height, below.spread + above.spread, below.clear * above.clear, upper.tangent, upper.place, upper.order, upper.element};
    }
};

struct Strand_section {
    static constexpr constant float conserving = 7.0F;

    float shoulder;

    auto rise(const float t) const -> float {
        const float s = t * t;
        return t * (1.0F - s * ((2.0F + shoulder) / 3.0F - s * ((1.0F + 2.0F * shoulder) / 5.0F - s * shoulder / 7.0F)));
    }

    auto level(const float t) const -> float {
        const float s = 1.0F - t * t;
        return s * s * (1.0F - shoulder * t * t);
    }

    auto slope(const float t) const -> float {
        const float s = t * t;
        return -2.0F * t * (1.0F - s) * (2.0F + shoulder - 3.0F * shoulder * s);
    }

    auto power(const float t) const -> float {
        const float s = t * t;
        const float3 a(-2.0F * (2.0F + shoulder), 4.0F * (1.0F + 2.0F * shoulder), -6.0F * shoulder);
        return t * s * (a.x * a.x / 3.0F + s * (2.0F * a.x * a.y / 5.0F + s * ((a.y * a.y + 2.0F * a.x * a.z) / 7.0F + s * (2.0F * a.y * a.z / 9.0F + s * a.z * a.z / 11.0F))));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GUIDES]

static inline auto straight_guide(const Surface_location at, const float angle) -> Strand_guide {
    const float2 heading = bearing(angle);
    return {plane_axis(at, heading), plane_axis(at, float2(-heading.y, heading.x)), false};
}

static inline auto round_guide(const Surface_location at, const float2 center) -> Strand_guide {
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F)) - center.x;
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F)) - center.y;
    const float squared = x.value * x.value + y.value * y.value;
    return {{metal::precise::atan2(y.value, x.value) / math_tau, safe_div(x.value * y.slope - y.value * x.slope, float2(math_tau * squared))}, length(x, y), true};
}

static inline auto swept_guide(const Surface_location at, const float angle, const float radius) -> Strand_guide {
    constexpr float widest = M_PI_F / 3.0F;
    const float2 border = bearing(widest);
    const Strand_guide path = straight_guide(at, angle);
    const float lane = metal::rint(path.along.value / (2.0F * border.y * radius));
    const float sine = path.along.value / radius - 2.0F * border.y * lane;
    const float cosine = metal::sqrt((1.0F - sine) * (1.0F + sine));
    const float bend = 1.0F / (radius * cosine * cosine * cosine);
    const Dual<2> bow = path.along.mapped(radius * (cosine - border.x), -sine / cosine, -bend);
    return {path.along.mapped(radius * (2.0F * widest * lane + metal::asin(sine)), 1.0F / cosine, sine * bend), path.across - bow * metal::cospi(lane), false};
}

// --- [POPULATIONS]

static inline auto paired_draws(const uint4 words) -> metal::float2x4 { return {unit_draws(words << 16U), unit_draws(words & 0xFFFF0000U)}; }

static inline auto bounded_draw(const float draw) -> float {
    const float centered = 2.0F * draw - 1.0F;
    return metal::copysign(1.0F - metal::fast::sqrt(1.0F - metal::abs(centered)), centered);
}

static inline auto bounded_moment(const float octaves) -> float {
    const float reach = 0.5F * M_LN2_F * octaves;
    const float ratio = metal::abs(reach) > FLT_EPSILON ? metal::sinh(reach) / reach : 1.0F;
    return ratio * ratio;
}

static inline auto empty_strands() -> Strand_sample { return {}; }

static inline auto roughened(const metal_surface_properties surface, const float3 spread, const Surface_location at) -> metal_surface_properties {
    const float2 step(metal::length(at.dx), metal::length(at.dy));
    const float3 lost = spread / float3(step * step, step.x * step.y);
    const float squared = surface.roughness * surface.roughness;
    const float power = squared * squared + lost.x + lost.y;
    metal_surface_properties next = surface;
    next.roughness = metal::min(metal::sqrt(metal::sqrt(power)), 1.0F);
    const float2 moment = safe_div(squared * squared * surface.anisotropy + float2(lost.x - lost.y, 2.0F * lost.z), float2(power));
    next.anisotropy = moment / metal::max(metal::length(moment), 1.0F);
    return next;
}

struct Strand_emit {
    metal::float2x2 frame;
    float2 along_slope;
    float width_scaled;
    float width_spread;
    float depth;
    float depth_spread;
    float taper;
    float effaced;
    float shoulder;
    float shown;
    float scale;
    float weight;
    float kept;
    float columns;
    float across_value;
    float orientation_spread;
    float rank_x;
    float inv_directions;
    float lean_offset;
    float widest_scaled;
    float metric_bound;
    bool closed;
};

static inline auto scalar_unit_draw(const uint word) -> float { return metal::fma(float(word >> 9U), 0x1p-23F, 0x1p-24F); }

static inline auto strand_within_y(const float excess, const float half_len, const float arch_bound, const float abs_bent, const float widest_scaled, const float metric_bound) -> bool {
    constexpr float finest = 0x1p-6F;
    const float max_hw = 0.5F * widest_scaled;
    const float y_base = max_hw * (1.0F + 0.5F * finest + 0.75F * metal::max(1.0F, metric_bound / metal::max(half_len, FLT_MIN))) + 0.5F * metric_bound;
    const float rem = excess * (1.0F / 1.01F) - abs_bent * (0.5F * metric_bound * max_hw);
    return rem <= 0.0F || rem * rem < y_base * y_base * (1.0F + arch_bound * arch_bound);
}

[[gnu::noinline]] static void emit_strand_into(thread Strand_sample& acc, const thread Strand_emit& ctx, const uint4 scrambled, const uint3 words, const float4 geom, const float bent) {
    constexpr float finest = 0x1p-6F;
    const float sites = geom.x;
    const float drop = geom.y;
    const float shift = geom.z;
    const float half_len = geom.w;
    const float inv_half_length = 1.0F / half_len;
    const float second_y = scalar_unit_draw(words.y & 0xFFFF0000U);
    const float lean = ctx.orientation_spread * bounded_draw(ctx.rank_x + ctx.inv_directions * second_y) + ctx.lean_offset;
    const float apart = ctx.closed ? shift - sites * metal::round(shift / sites) : 0.0F;
    const float turn = ctx.closed ? math_tau * apart / sites : 0.0F;
    const auto heading = rotation(float2(metal::fast::cos(lean), metal::fast::sin(lean)));
    const float2 local = float2(ctx.closed ? turn * ctx.across_value : shift * ctx.columns, drop) * heading;
    const bool wrapped = ctx.closed && 2.0F * metal::abs(apart) > metal::abs(local.x) * inv_half_length;
    const float run = wrapped ? 2.0F * apart : local.x * inv_half_length;
    const auto outer = [](const float2 a, const float2 b) { return float3(a * b, 0.5F * (a.x * b.y + a.y * b.x)); };
    const auto within = [&]() __attribute__((always_inline)) -> Strand_sample {
        const float arch = bent * local.x;
        const float offset = local.y - 0.5F * arch * local.x;
        const auto measure = [&]() __attribute__((always_inline)) -> Strand_sample {
            const uint word_w = scrambled.w + words.y * words.z;
            const float size = bounded_draw(scalar_unit_draw(word_w << 16U));
            const float half_width = 0.5F * ctx.width_scaled * metal::fast::exp2(ctx.width_spread * size);
            const metal::float2x2 steps = metal::float2x2(ctx.frame[0] + turn * ctx.frame[1], ctx.frame[1]) * heading;
            const float slant = metal::fast::rsqrt(1.0F + arch * arch);
            const float2 pace = metal::copysign(1.0F, run) * (wrapped ? 2.0F * sites * ctx.along_slope : steps[0] * inv_half_length);
            const float closing = metal::max3(ctx.taper, metal::min(metal::length(pace), 1.0F), FLT_EPSILON);
            const float end = metal::saturate((1.0F - metal::abs(run)) / closing);
            const float fullness = end * end * (3.0F - 2.0F * end);
            const float2 ending = pace * (-6.0F * end * (1.0F - end) / closing);
            const float narrowing = slant / (half_width * metal::max(fullness, finest));
            const float t = offset * narrowing;
            const float2 pinch = slant * slant * arch * bent * steps[0] + ending * (fullness > finest ? 1.0F / fullness : 0.0F);
            const float2 grade = (steps[1] - arch * steps[0]) * narrowing - metal::clamp(t, -1.0F, 1.0F) * pinch;
            const float span = metal::max(metal::length(grade), finest);
            const float inverse = 1.0F / span;
            const float2 reached = metal::clamp(t + float2(-0.5F, 0.5F) * span, -1.0F, 1.0F);

            const auto cut = [&]() __attribute__((always_inline)) -> Strand_sample {
                const Strand_section section{ctx.shoulder};
                const float whole_ends = (1.0F - 0.5F * ctx.taper) / (1.0F - 0.5F * closing);
                const float peak = ctx.depth * whole_ends * metal::fast::exp2(ctx.depth_spread * size);
                const float rise = peak * fullness;
                const float mean_level = (section.rise(reached.y) - section.rise(reached.x)) * inverse;
                const float mean_slope = (section.level(reached.y) - section.level(reached.x)) * inverse;
                const float mean_power = (section.power(reached.y) - section.power(reached.x)) * inverse;
                const float mean_bend = (section.slope(reached.y) - section.slope(reached.x)) * inverse;
                const float lost = ctx.shown * ctx.kept * rise * rise * metal::max(ctx.scale * ctx.scale * mean_power / whole_ends - ctx.kept * mean_slope * mean_slope, 0.0F);
                const Dual<2> height(rise * mean_level, rise * mean_slope * grade + ending * (peak * mean_level), Dual<2>::outer(grade, grade * (rise * mean_bend)));
                const float second_w = scalar_unit_draw(word_w & 0xFFFF0000U);
                const Strand_sample own{
                    height * ctx.kept,
                    lost * outer(grade, grade),
                    1.0F - ctx.kept * metal::min(whole_ends * (reached.y - reached.x) * inverse, 1.0F),
                    steps[0] + arch * steps[1],
                    float2(run, t),
                    second_w * ctx.weight,
                    words.x
                };
                const Dual<2> lesser = metal::abs(acc.height.value) < metal::abs(own.height.value) ? acc.height : own.height;
                const bool alike = ctx.effaced > 0.0F && acc.height.value * own.height.value > 0.0F;
                const Strand_sample piled = acc + own;
                return alike ? with<&Strand_sample::height>(piled, piled.height - lesser * ctx.effaced) : piled;
            };
            return fullness > 0.0F && reached.y > reached.x ? cut() : acc;
        };
        return ctx.closed || strand_within_y(metal::abs(offset), half_len, metal::abs(arch), metal::abs(bent), ctx.widest_scaled, ctx.metric_bound) ? measure() : acc;
    };
    acc = metal::abs(run) < 1.0F ? within() : acc;
}

template <uint32_t Candidates, bool Round>
inline auto material_strands::drawn(const Strand_guide guide) const -> Strand_sample {
    const bool closed = Round && guide.closed;
    const auto populated = [&]() -> Strand_sample {
        constexpr float handover = 0.25F;
        constexpr float coarse_directions = 8.0F;
        constexpr float sparing = 0.8F;
        constexpr float squared_fullness = 13.0F / 35.0F;
        constexpr uint most_families = Candidates / 16U < uint(material_strand_directions) ? Candidates / 16U : uint(material_strand_directions);
        const Strand_section section{Strand_section::conserving * displaced};
        const metal::float2x2 metric = guide.metric();
        const float pixel = metal::length(metric[1]);

        const float longest = length * metal::exp2(length_spread);
        const float widest = width * metal::exp2(width_spread);
        const float steepest = 0.5F * (metal::abs(curvature) + curvature_spread) * longest;
        const float close = 0.5F * widest * metal::length(float2(1.0F, steepest)) + 0.25F * steepest * longest;
        const auto reached_by = [&](const float deviation) { return close + 0.5F * longest * metal::sin(metal::min(deviation, M_PI_2_F)); };
        const float fan = orientation_spread + (closed ? metal::abs(orientation) + 0.5F * crossing : 0.0F);
        const float crowded = density * metal::exp2(length_spread + density_spread) / (bounded_moment(length_spread) * width * bounded_moment(width_spread) * (1.0F - 0.5F * taper));
        const float richest = 1.0F / bounded_moment(density_spread);
        const uint sides = crossing > 0.0F ? 2U : 1U;
        const uint directions = closed ? 1U : metal::clamp(Steps<most_families>(metal::ceil(2.0F * metal::sqrt(crowded * (reached_by(fan) - close)))).count, 1U, most_families / sides);
        const uint families = sides * directions;

        const float alignment = safe_div(metal::sin(orientation_spread), orientation_spread, 1.0F);
        const float2 turned = bearing(2.0F * orientation) * (alignment * alignment * metal::cos(crossing));
        const float cutting = metal::min(metal::rsqrt(section.shoulder), 1.0F);
        const float met = density * (1.0F - sparing * 2.0F * cutting * (1.0F - cutting));
        const float shown = metal::mix(1.0F, safe_div(1.0F - metal::exp(-met), met, 1.0F), effaced);
        const float power = 2.0F * density * shown * section.power(1.0F) * bounded_moment(2.0F * depth_spread - width_spread) / bounded_moment(width_spread) * (depth * depth) / (width * width);
        const float3 lie = power * float3(1.0F - turned.x, 1.0F + turned.x, -turned.y);
        const float raised = density * metal::sqrt(shown) * depth * section.rise(1.0F) * bounded_moment(depth_spread + width_spread) / bounded_moment(width_spread)
                             * (1.0F - (1.0F - squared_fullness) * taper) / (1.0F - 0.5F * taper);
        const auto outer = [](const float2 a, const float2 b) { return float3(a * b, 0.5F * (a.x * b.y + a.y * b.x)); };
        const float3 spread_mean = lie.x * outer(metric[0], metric[0]) + lie.y * outer(metric[1], metric[1]) + 2.0F * lie.z * outer(metric[0], metric[1]);

        const float m00 = metal::length_squared(metric[0]);
        const float m11 = metal::length_squared(metric[1]);
        const float m01 = metal::dot(metric[0], metric[1]);
        const float metric_bound = metal::sqrt(0.5F * (m00 + m11 + metal::sqrt((m00 - m11) * (m00 - m11) + 4.0F * m01 * m01)));

        struct Level {
            float scale;
            float weight;
            float columns;
            float spacing;
            float kept;
        };

        struct Laid {
            Strand_sample sum;
            Dual<2> finer;
            float scale;
            uint remaining;
        };

        const float farthest = reached_by(closed ? fan : orientation_spread * metal::rsqrt(float(directions)));
        const float doubling = metal::max(metal::log2(pixel / (handover * farthest)), 0.0F);
        const float2 weights = bearing(metal::smoothstep(0.0F, 1.0F, metal::fract(doubling)) * M_PI_2_F);
        const uint levels = weights.y > 0.0F ? 2U : 1U;
        const float2 scales = metal::exp2(metal::floor(doubling)) * float2(1.0F, 2.0F);
        const float2 asked = scales * float(families) / crowded;
        const float2 parted = asked / metal::select(float2(1.0F), metal::min(coarse_directions / float(directions), 1.0F), scales > 1.0F);
        const float2 lined = (2.0F * farthest * scales + pixel) / parted;
        const float crowding = metal::max((lined.x + (levels > 1U ? lined.y : 0.0F)) / (0.5F * float(Candidates) / float(families) - 2.0F * float(levels)), 1.0F);
        const float2 spacings = parted * crowding;
        const float2 shares = asked / spacings;
        const float2 held = weights * metal::min(metal::rsqrt(scales * metal::max(1.0F, pixel / longest) * shares), 1.0F);
        const float left = 1.0F - metal::dot(held, shares);
        const float inv_directions = 1.0F / float(directions);
        const float mid_len_ratio = metal::min(1.0F, metal::exp2(-length_spread) * 1.001F);
        const float min_len_ratio = metal::exp2(-2.0F * length_spread) * 0.99F;
        const float zero_t = curvature_spread > 0.0F ? metal::clamp(-curvature / curvature_spread, -1.0F, 1.0F) : 0.0F;
        const float zero_u = 0.5F + 0.5F * metal::copysign(metal::abs(zero_t) * (2.0F - metal::abs(zero_t)), zero_t);
        const uint hi_pos_min = curvature_spread > 0.0F ? (curvature >= curvature_spread       ? 0U
                                                              : curvature <= -curvature_spread ? 65536U
                                                                                               : uint(metal::max(metal::floor(zero_u * 65536.0F) - 4.0F, 0.0F)))
                                                        : (curvature > 0.0F ? 0U : 65536U);
        const uint hi_neg_end = curvature_spread > 0.0F ? (curvature <= -curvature_spread     ? 65536U
                                                              : curvature >= curvature_spread ? 0U
                                                                                              : uint(metal::min(metal::ceil(zero_u * 65536.0F) + 4.0F, 65536.0F)))
                                                        : (curvature < 0.0F ? 65536U : 0U);

        const auto bundle_value = [&](const int column, const int bundle, const uint key) __attribute__((always_inline)) {
            return metal::fast::exp2(density_spread * (bounded_draw(unit_draws(pcg(uint3(as_type<uint2>(int2(column, bundle)), ~key))).x) - 1.0F)) * richest;
        };
        const auto run_family = [&](const uint index, const Laid laid) __attribute__((always_inline)) -> Laid {
            const uint octave = index / families;
            const uint member = index % families;
            const float scale = scales[octave];
            const Level level{scale, weights[octave], longest * scale, spacings[octave], held[octave]};
            const bool entered = level.scale != laid.scale;
            const Dual<2> finer = entered ? laid.finer + laid.sum.height : laid.finer;
            const Strand_sample start = entered ? with<&Strand_sample::height>(laid.sum, Dual<2>()) : laid.sum;
            const float side = (float(member % sides) - 0.5F * float(sides - 1U)) * crossing;
            const float rank_x = float(member / sides) * inv_directions;
            const float3 bin = orientation_spread * float3(bounded_draw(rank_x), bounded_draw(rank_x + 0.5F * inv_directions), bounded_draw(rank_x + inv_directions));
            const float bin_half = metal::max(bin.y - bin.x, bin.z - bin.y);
            const float clamped_half = metal::min(bin_half, M_PI_2_F);
            const float2 bin_arc = closed ? float2(0.0F, 1.0F) : bearing(clamped_half);
            const float reach = closed ? farthest : close + 0.5F * longest * bin_arc.y;
            const float beyond = reach * level.scale + 0.5F * pixel;
            const float2 axis_dir = bearing(closed ? 0.0F : orientation + side + bin.y);
            const auto axes = rotation(axis_dir);
            const float2 lattice = float2(guide.along.value, guide.across.value) * axes;
            const float lowest = metal::ceil((lattice.y - beyond) / level.spacing - 1.0F);
            const int lowest_int = int(lowest);
            const float lines = metal::floor((lattice.y + beyond) / level.spacing) - lowest + 1.0F;
            const uint count = metal::min(Steps<Candidates>(2.0F * lines).count, laid.remaining);
            const uint key = pcg(uint3(seed, member, as_type<uint>(level.scale))).x;
            const float bundle_step = level.spacing / (2.5F * reach * level.scale);
            const float base_position = closed ? lattice.x : lattice.x / level.columns;
            const int base_site = closed ? 0 : int(metal::floor(base_position - 0.5F));
            const float base_shift = closed ? 0.0F : base_position - float(base_site);
            const auto rich_limit = [](const float rich) __attribute__((always_inline)) { return uint(metal::clamp(metal::ceil((rich - 0x1p-24F) * 0x1p16F), 0.0F, 65536.0F)); };
            const float shift_limit = closed ? INFINITY : (0.5F * level.columns + beyond * bin_arc.y) / metal::max(level.columns * bin_arc.x, FLT_MIN);
            const float lean_offset = closed ? orientation + side : -bin.y;
            const float widest_scaled = widest * level.scale;
            const uint key_lcg = key * 1664525U + 1013904223U;
            const auto make_emit = [&]() __attribute__((always_inline)) {
                return Strand_emit{
                    .frame = metric * axes,
                    .along_slope = guide.along.slope,
                    .width_scaled = width * level.scale,
                    .width_spread = width_spread,
                    .depth = depth,
                    .depth_spread = depth_spread,
                    .taper = taper,
                    .effaced = effaced,
                    .shoulder = section.shoulder,
                    .shown = shown,
                    .scale = level.scale,
                    .weight = level.weight,
                    .kept = level.kept,
                    .columns = level.columns,
                    .across_value = guide.across.value,
                    .orientation_spread = orientation_spread,
                    .rank_x = rank_x,
                    .inv_directions = inv_directions,
                    .lean_offset = lean_offset,
                    .widest_scaled = widest_scaled,
                    .metric_bound = metric_bound,
                    .closed = closed
                };
            };
            const auto run_closed = [&]() __attribute__((always_inline)) -> Strand_sample {
                const Strand_emit emit_ctx = make_emit();
                return fold(Steps<Candidates>(count), start, [&](const uint item, Strand_sample acc) __attribute__((always_inline)) -> Strand_sample {
                    const int row = lowest_int + int(item >> 1U);
                    const float line = float(row);
                    const uint lane = item & 1U;
                    const float circuit = math_tau * (line + 0.5F) * level.spacing;
                    const float sites = metal::ceil(circuit / level.columns);
                    const float position = base_position * sites;
                    const float site = metal::floor(position - 0.5F) + float(lane);
                    const int column = int(site - sites * metal::floor(site / sites));
                    const bool distinct = line >= 0.0F && (sites > 1.0F || lane == 0U);
                    const uint4 mixed = pcg_round(uint4(as_type<uint>(column) * 1664525U + 1013904223U, as_type<uint>(row) * 1664525U + 1013904223U, key_lcg, 1013904223U));
                    const uint4 scrambled = mixed ^ (mixed >> 16U);
                    const uint word_x = scrambled.x + scrambled.y * scrambled.w;
                    const uint word_y = scrambled.y + scrambled.z * word_x;
                    const float second_x = scalar_unit_draw(word_x & 0xFFFF0000U);
                    const float drop = lattice.y - (line + scalar_unit_draw(word_y << 16U)) * level.spacing;
                    const auto entered_closed = [&]() __attribute__((always_inline)) -> Strand_sample {
                        const uint word_z = scrambled.z + word_x * word_y;
                        const int bundle = int(metal::floor((line + 0.5F) * bundle_step));
                        const float rich = density_spread > 0.0F ? bundle_value(column, bundle, key) : 1.0F;
                        const float shift = position - site - scalar_unit_draw(word_x << 16U);
                        const float full_length = level.columns * metal::fast::exp2(length_spread * (bounded_draw(scalar_unit_draw(word_z << 16U)) - 1.0F));
                        const float bent = (curvature + curvature_spread * bounded_draw(scalar_unit_draw(word_z & 0xFFFF0000U))) / level.scale;
                        const auto applied = [&]() __attribute__((always_inline)) -> Strand_sample {
                            Strand_sample next = acc;
                            emit_strand_into(next, emit_ctx, scrambled, uint3(word_x, word_y, word_z), float4(sites, drop, shift, 0.5F * full_length), bent);
                            return next;
                        };
                        return second_x < metal::max(full_length, circuit / sites) / level.columns * rich ? applied() : acc;
                    };
                    return distinct && metal::abs(drop) < beyond && second_x < metal::max(1.0F, circuit / (sites * level.columns)) * richest ? entered_closed() : acc;
                });
            };
            const auto run_open = [&]() __attribute__((always_inline)) -> Strand_sample {
                struct Chunk {
                    uint item;
                    Strand_sample acc;
                };

                constexpr uint x_row_step = 1664525U * 1013904223U;
                const int row_limit = lowest_int + int((count + 1U) >> 1U);
                const uint2 col_lcg(as_type<uint>(base_site) * 1664525U + 1013904223U, as_type<uint>(base_site + 1) * 1664525U + 1013904223U);
                const float2 base_pair(base_shift, base_shift - 1.0F);
                const float2 shift_lo_f = metal::clamp(metal::floor((base_pair - shift_limit) * 65536.0F - 1.0F), 0.0F, 65536.0F);
                const float2 shift_hi_f = metal::clamp(metal::ceil((base_pair + shift_limit) * 65536.0F), 0.0F, 65536.0F);
                const uint2 shift_lo = uint2(shift_lo_f);
                const uint2 shift_span = uint2(metal::max(shift_hi_f - shift_lo_f, 0.0F));
                const float half_col = 0.5F * level.columns;
                const float mid_half_col = half_col * mid_len_ratio;
                const float min_half_len = half_col * min_len_ratio;
                const float inv_scale = 1.0F / level.scale;
                const float curv_s = curvature * inv_scale;
                const float curv_spread_s = curvature_spread * inv_scale;
                const float max_abs_bent = metal::abs(curv_s) + curv_spread_s;
                const float mid_abs_bent = metal::abs(curv_s) + 0.30F * curv_spread_s;
                const float max_hw = 0.5F * widest_scaled;
                const float bend_pad = 0.5F * metric_bound * max_hw;
                const float y_base0 = max_hw * (1.0F + 0.5F * 0x1p-6F + 0.75F * metal::max(1.0F, metric_bound / metal::max(min_half_len, FLT_MIN))) + 0.5F * metric_bound;
                const float y_base0_sq = y_base0 * y_base0;
                const float max_arch = max_abs_bent * half_col;
                const float y_pad_max = 1.015F * (max_abs_bent * bend_pad + y_base0 * metal::sqrt(1.0F + max_arch * max_arch));
                return fold(
                    Steps<Candidates>(),
                    Chunk{0U, start},
                    [&](const uint, const Chunk chunk) __attribute__((always_inline)) -> Chunk {
                        const int row_cur = lowest_int + int(chunk.item >> 1U);
                        const int bundle = density_spread > 0.0F ? int(metal::floor((float(row_cur) + 0.5F) * bundle_step)) : 0;
                        const uint2 cut_pair = density_spread > 0.0F ? uint2(rich_limit(bundle_value(base_site, bundle, key)), rich_limit(bundle_value(base_site + 1, bundle, key))) : uint2(65536U);
                        const float boundary = float(bundle + 1);
                        const int guess = density_spread > 0.0F ? metal::max(row_cur + 1, int(metal::ceil(boundary / bundle_step - 0.5F))) : row_limit;
                        const int r_end = density_spread == 0.0F                                                       ? row_limit
                                          : guess - 1 > row_cur && (float(guess - 1) + 0.5F) * bundle_step >= boundary ? guess - 1
                                          : (float(guess) + 0.5F) * bundle_step >= boundary                            ? guess
                                                                                                                       : guess + 1;
                        const uint item_end = metal::min(count, uint(metal::min(row_limit, r_end) - lowest_int) * 2U);
                        const uint span_items = item_end - chunk.item;
                        const uint batch_count = (span_items + 31U) >> 5U;
                        const Strand_sample next =
                            fold(Steps<(Candidates + 31U) / 32U>(batch_count), chunk.acc, [&](const uint batch, const Strand_sample batch_acc) __attribute__((always_inline)) -> Strand_sample {
                                struct Scan {
                                    uint mask;
                                    uint ry;
                                    uint2 x;
                                };

                                struct Drain {
                                    uint bits;
                                    Strand_sample acc;
                                };

                                const uint base = batch << 5U;
                                const uint take = metal::min(32U, span_items - base);
                                const uint take_rows = (take + 1U) >> 1U;
                                const int batch_row = row_cur + int(base >> 1U);
                                const float drop_hi = lattice.y - float(batch_row) * level.spacing;
                                const float drop_lo = lattice.y - float(batch_row + int(take_rows)) * level.spacing;
                                const float min_abs_dy = drop_lo > 0.0F ? drop_lo : drop_hi < 0.0F ? -drop_hi : 0.0F;
                                const float max_abs_dy = metal::min(beyond, metal::max(metal::abs(drop_lo), metal::abs(drop_hi)));
                                const float side_bent = drop_lo > 0.0F ? metal::max(0.0F, curv_s + curv_spread_s) : drop_hi < 0.0F ? metal::max(0.0F, curv_spread_s - curv_s) : max_abs_bent;
                                const float rhs = min_abs_dy * bin_arc.x - y_pad_max;
                                const float s_term = max_abs_dy * bin_arc.y;
                                const float c_term = rhs + bin_arc.y * s_term;
                                const float denom = bin_arc.y + metal::sqrt(bin_arc.y * bin_arc.y + 2.0F * side_bent * metal::max(c_term, 0.0F));
                                const float min_abs_dx = rhs <= 0.0F ? 0.0F : denom > 0.0F ? metal::max(0.0F, 2.0F * c_term / denom - s_term) * 0.998F : INFINITY;
                                const bool batch_skip =
                                    min_abs_dx >= shift_limit * level.columns || min_abs_dy * bin_arc.x - shift_limit * level.columns * bin_arc.y - 0.5F * side_bent * half_col * half_col >= y_pad_max;
                                const auto run_batch = [&]() __attribute__((always_inline)) -> Strand_sample {
                                    const float min_shift = min_abs_dx / level.columns;
                                    const float2 hole_lo_f = min_shift > 0.0F ? metal::clamp(metal::ceil((base_pair - min_shift) * 65536.0F), 0.0F, 65536.0F) : float2(0.0F);
                                    const float2 hole_hi_f = min_shift > 0.0F ? metal::clamp(metal::floor((base_pair + min_shift) * 65536.0F - 1.0F), 0.0F, 65536.0F) : float2(0.0F);
                                    const uint2 hole_lo = uint2(hole_lo_f);
                                    const uint2 hole_span = uint2(metal::max(hole_hi_f - hole_lo_f, 0.0F));
                                    const uint ry_start = as_type<uint>(batch_row) * 1664525U + 1013904223U;
                                    const uint mask =
                                        fold(Steps<16U>(take_rows), Scan{0U, ry_start, col_lcg + ry_start * 1013904223U}, [&](const uint j, const Scan so) __attribute__((always_inline)) -> Scan {
                                            const uint2 y = so.ry + key_lcg * so.x;
                                            const uint2 z = key_lcg + so.x * y;
                                            const uint2 w = 1013904223U + y * z;
                                            const uint2 wx = (so.x ^ (so.x >> 16U)) + (y ^ (y >> 16U)) * (w ^ (w >> 16U));
                                            const uint2 u = wx & 0xFFFFU;
                                            const bool2 ok = (wx >> 16U) < cut_pair && (u - shift_lo) < shift_span && (u - hole_lo) >= hole_span;
                                            const uint bits = uint(ok.x) | (uint(ok.y && (2U * j + 1U < take)) << 1U);
                                            return {so.mask | (bits << (2U * j)), so.ry + 1664525U, so.x + x_row_step};
                                        }).mask;
                                    const uint survivors = fold(
                                        Steps<32U>(),
                                        uint2(mask, 0U),
                                        [&](const uint, const uint2 cur) __attribute__((always_inline)) -> uint2 {
                                            const uint bit = metal::ctz(cur.x);
                                            const int row = batch_row + int(bit >> 1U);
                                            const uint lane = bit & 1U;
                                            const uint4 mixed = pcg_round(uint4(lane == 0U ? col_lcg.x : col_lcg.y, ry_start + (bit >> 1U) * 1664525U, key_lcg, 1013904223U));
                                            const uint4 scrambled = mixed ^ (mixed >> 16U);
                                            const uint word_x = scrambled.x + scrambled.y * scrambled.w;
                                            const uint word_y = scrambled.y + scrambled.z * word_x;
                                            const uint word_z = scrambled.z + word_x * word_y;
                                            const float drop = lattice.y - (float(row) + scalar_unit_draw(word_y << 16U)) * level.spacing;
                                            const float abs_dy = metal::abs(drop);
                                            const float abs_dx = metal::abs(base_shift - float(lane) - scalar_unit_draw(word_x << 16U)) * level.columns;
                                            const float half_cap = (word_z & 0x8000U) == 0U ? mid_half_col : half_col;
                                            const float x_lower = abs_dx * bin_arc.x - abs_dy * bin_arc.y;
                                            const float y_lower = abs_dy * bin_arc.x - abs_dx * bin_arc.y;
                                            const uint hi_curv = word_z >> 16U;
                                            const float curv_cap = (hi_curv - 16384U) < 32768U ? mid_abs_bent : max_abs_bent;
                                            const bool same_sign = (drop > 0.0F && hi_curv >= hi_pos_min) || (drop < 0.0F && hi_curv < hi_neg_end);
                                            const float tight_x = metal::min(half_cap, abs_dx + abs_dy * bin_arc.y);
                                            const float sag_cap = same_sign ? 0.5F * curv_cap * tight_x * tight_x : 0.0F;
                                            const bool keep = abs_dy < beyond && x_lower < half_cap && (y_lower - sag_cap) < y_pad_max;
                                            return {cur.x & (cur.x - 1U), cur.y | (uint(keep) << bit)};
                                        },
                                        [](const uint2 cur) {
                                            return cur.x != 0U;
                                        }).y;
                                    const auto drained = [&]() __attribute__((always_inline)) -> Strand_sample {
                                        const Strand_emit emit_ctx = make_emit();
                                        return fold(
                                            Steps<32U>(),
                                            Drain{survivors, batch_acc},
                                            [&](const uint, const Drain cur) __attribute__((always_inline)) -> Drain {
                                                const uint bit = metal::ctz(cur.bits);
                                                const int row = batch_row + int(bit >> 1U);
                                                const uint lane = bit & 1U;
                                                const uint4 mixed = pcg_round(uint4(lane == 0U ? col_lcg.x : col_lcg.y, ry_start + (bit >> 1U) * 1664525U, key_lcg, 1013904223U));
                                                const uint4 scrambled = mixed ^ (mixed >> 16U);
                                                const uint word_x = scrambled.x + scrambled.y * scrambled.w;
                                                const uint word_y = scrambled.y + scrambled.z * word_x;
                                                const uint word_z = scrambled.z + word_x * word_y;
                                                const float drop = lattice.y - (float(row) + scalar_unit_draw(word_y << 16U)) * level.spacing;
                                                const float abs_dy = metal::abs(drop);
                                                const float shift = base_shift - float(lane) - scalar_unit_draw(word_x << 16U);
                                                const float abs_dx = metal::abs(shift * level.columns);
                                                const float x_lower = abs_dx * bin_arc.x - abs_dy * bin_arc.y;
                                                const float y_lower = abs_dy * bin_arc.x - abs_dx * bin_arc.y;
                                                const float bent = curv_s + curv_spread_s * bounded_draw(scalar_unit_draw(word_z & 0xFFFF0000U));
                                                const float abs_bent = metal::abs(bent);
                                                const float tight_x0 = metal::min(half_col, abs_dx + abs_dy * bin_arc.y);
                                                const float tight_sag0 = drop * bent > 0.0F ? 0.5F * abs_bent * tight_x0 * tight_x0 : 0.0F;
                                                const float rem0 = (y_lower - tight_sag0) * (1.0F / 1.01F) - abs_bent * bend_pad;
                                                const float arch0 = abs_bent * tight_x0;
                                                const auto emitted = [&]() __attribute__((always_inline)) -> Strand_sample {
                                                    const float half_len = half_col * metal::fast::exp2(length_spread * (bounded_draw(scalar_unit_draw(word_z << 16U)) - 1.0F));
                                                    const auto applied = [&]() __attribute__((always_inline)) -> Strand_sample {
                                                        const float tight_x = metal::min(half_len, abs_dx + abs_dy * bin_arc.y);
                                                        const float tight_sag = drop * bent > 0.0F ? 0.5F * abs_bent * tight_x * tight_x : 0.0F;
                                                        const auto committed = [&]() __attribute__((always_inline)) -> Strand_sample {
                                                            Strand_sample updated = cur.acc;
                                                            emit_strand_into(updated, emit_ctx, scrambled, uint3(word_x, word_y, word_z), float4(0.0F, drop, shift, half_len), bent);
                                                            return updated;
                                                        };
                                                        return strand_within_y(y_lower - tight_sag, half_len, abs_bent * tight_x, abs_bent, widest_scaled, metric_bound) ? committed() : cur.acc;
                                                    };
                                                    return x_lower < half_len ? applied() : cur.acc;
                                                };
                                                const Strand_sample next_acc = rem0 <= 0.0F || rem0 * rem0 < y_base0_sq * (1.0F + arch0 * arch0) ? emitted() : cur.acc;
                                                return {cur.bits & (cur.bits - 1U), next_acc};
                                            },
                                            [](const Drain cur) { return cur.bits != 0U; })
                                            .acc;
                                    };
                                    return survivors != 0U ? drained() : batch_acc;
                                };
                                return batch_skip ? batch_acc : run_batch();
                            });
                        return {item_end, next};
                    },
                    [&](const Chunk chunk) { return chunk.item < count; })
                    .acc;
            };
            const Strand_sample sum = closed ? run_closed() : run_open();
            return {sum, finer, level.scale, laid.remaining - count};
        };
        const Laid laid = fold(Steps<2U * most_families>(levels * families),
            Laid{Strand_sample{Dual<2>(0.0F), spread_mean * left, metal::exp(-density * left)}, Dual<2>(0.0F), scales.x, Candidates},
            run_family,
            [](const Laid state) { return state.remaining > 0U; });
        return with<&Strand_sample::height, &Strand_sample::spread, &Strand_sample::clear, &Strand_sample::tangent>(
            laid.sum, laid.finer + laid.sum.height + raised * left, metal::max(laid.sum.spread, float3(0.0F, 0.0F, -INFINITY)), metal::saturate(laid.sum.clear), safe_normalize(laid.sum.tangent));
    };
    return metal::min3(density, width, length) > 0.0F ? populated() : empty_strands();
}

inline auto material_strands::operator()(const Strand_guide guide) const -> Strand_sample { return drawn<material_strand_candidates>(guide); }

#endif
