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

template <uint32_t Candidates, bool Round>
inline auto material_strands::drawn(const Strand_guide guide) const -> Strand_sample {
    const bool closed = Round && guide.closed;
    const auto populated = [&]() -> Strand_sample {
        constexpr float finest = 0x1p-6F;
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

        struct Level {
            float scale;
            float weight;
            float columns;
            float spacing;
            float kept;
        };

        struct Family {
            Level level;
            uint count;
            uint key;
            float side;
            float reach;
            float beyond;
            float lowest;
            float3 rank;
            float3 bin;
            float2 lattice;
            metal::float2x2 frame;
        };

        struct Laid {
            Strand_sample sum;
            Dual<2> finer;
            float scale;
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

        const auto family = [&](const uint index) __attribute__((always_inline)) -> Family {
            const uint octave = index / families;
            const uint own = index % families;
            const Level level{scales[octave], weights[octave], longest * scales[octave], spacings[octave], held[octave]};
            const float side = (float(own % sides) - 0.5F * float(sides - 1U)) * crossing;
            const float3 rank = (float(own / sides) + float3(0.0F, 0.5F, 1.0F)) / float(directions);
            const float3 bin = orientation_spread * float3(bounded_draw(rank.x), bounded_draw(rank.y), bounded_draw(rank.z));
            const float reach = closed ? farthest : reached_by(metal::max(bin.y - bin.x, bin.z - bin.y));
            const float beyond = reach * level.scale + 0.5F * pixel;
            const auto axes = rotation(closed ? 0.0F : orientation + side + bin.y);
            const float2 lattice = float2(guide.along.value, guide.across.value) * axes;
            const float lowest = metal::ceil((lattice.y - beyond) / level.spacing - 1.0F);
            const float lines = metal::floor((lattice.y + beyond) / level.spacing) - lowest + 1.0F;
            return {level, Steps<Candidates>(2.0F * lines).count, pcg(uint3(seed, own, as_type<uint>(level.scale))).x, side, reach, beyond, lowest, rank, bin, lattice, metric * axes};
        };
        const auto candidate = [&](const Family among, const uint item, const Laid laid) __attribute__((always_inline)) -> Laid {
            const Level level = among.level;
            const bool entered = level.scale != laid.scale;
            const Dual<2> finer = entered ? laid.finer + laid.sum.height : laid.finer;
            const Strand_sample sum = entered ? with<&Strand_sample::height>(laid.sum, Dual<2>()) : laid.sum;
            const float line = among.lowest + float(item >> 1U);
            const float circuit = math_tau * (line + 0.5F) * level.spacing;
            const float sites = closed ? metal::ceil(circuit / level.columns) : 0.0F;
            const float position = closed ? among.lattice.x * sites : among.lattice.x / level.columns;
            const float site = metal::floor(position - 0.5F) + float(item & 1U);
            const int column = int(closed ? site - sites * metal::floor(site / sites) : site);
            const bool distinct = !closed || (line >= 0.0F && (sites > 1.0F || (item & 1U) == 0U));
            const uint4 words = pcg(uint4(as_type<uint2>(int2(column, int(line))), among.key, 0U));
            const auto draws = paired_draws(words);
            const float4 first = draws[0];
            const float4 second = draws[1];
            const float radius = (line + first.y) * level.spacing;
            const float drop = among.lattice.y - radius;

            const auto strand = [&](const float full_length) __attribute__((always_inline)) -> Strand_sample {
                const float size = bounded_draw(first.w);
                const float half_length = 0.5F * full_length;
                const float half_width = 0.5F * width * level.scale * metal::fast::exp2(width_spread * size);
                const float lean = orientation_spread * bounded_draw(metal::mix(among.rank.x, among.rank.z, second.y)) + (closed ? orientation + among.side : -among.bin.y);
                const float bent = (curvature + curvature_spread * bounded_draw(second.z)) / level.scale;
                const float shift = position - site - first.x;
                const float apart = closed ? shift - sites * metal::round(shift / sites) : 0.0F;
                const float turn = closed ? math_tau * apart / sites : 0.0F;
                const auto heading = rotation(float2(metal::fast::cos(lean), metal::fast::sin(lean)));
                const float2 local = float2(closed ? turn * guide.across.value : shift * level.columns, drop) * heading;
                const metal::float2x2 steps = metal::float2x2(among.frame[0] + turn * among.frame[1], among.frame[1]) * heading;
                const float arch = bent * local.x;
                const float slant = metal::fast::rsqrt(1.0F + arch * arch);
                const bool wrapped = 2.0F * metal::abs(apart) > metal::abs(local.x) / half_length;
                const float run = wrapped ? 2.0F * apart : local.x / half_length;
                const float2 pace = metal::copysign(1.0F, run) * (wrapped ? 2.0F * sites * guide.along.slope : steps[0] / half_length);
                const auto within = [&]() __attribute__((always_inline)) -> Strand_sample {
                    const float closing = metal::max3(taper, metal::min(metal::length(pace), 1.0F), FLT_EPSILON);
                    const float end = metal::saturate((1.0F - metal::abs(run)) / closing);
                    const float fullness = end * end * (3.0F - 2.0F * end);
                    const float2 ending = pace * (-6.0F * end * (1.0F - end) / closing);
                    const float narrowing = slant / (half_width * metal::max(fullness, finest));
                    const float t = (local.y - 0.5F * arch * local.x) * narrowing;
                    const float2 pinch = slant * slant * arch * bent * steps[0] + ending * (fullness > finest ? 1.0F / fullness : 0.0F);
                    const float2 grade = (steps[1] - arch * steps[0]) * narrowing - metal::clamp(t, -1.0F, 1.0F) * pinch;
                    const float span = metal::max(metal::length(grade), finest);
                    const float inverse = 1.0F / span;
                    const float2 reached = metal::clamp(t + float2(-0.5F, 0.5F) * span, -1.0F, 1.0F);

                    const auto cut = [&]() __attribute__((always_inline)) -> Strand_sample {
                        const float whole_ends = (1.0F - 0.5F * taper) / (1.0F - 0.5F * closing);
                        const float peak = depth * whole_ends * metal::fast::exp2(depth_spread * size);
                        const float rise = peak * fullness;
                        const float mean_level = (section.rise(reached.y) - section.rise(reached.x)) * inverse;
                        const float mean_slope = (section.level(reached.y) - section.level(reached.x)) * inverse;
                        const float mean_power = (section.power(reached.y) - section.power(reached.x)) * inverse;
                        const float mean_bend = (section.slope(reached.y) - section.slope(reached.x)) * inverse;
                        const float lost = shown * level.kept * rise * rise * metal::max(level.scale * level.scale * mean_power / whole_ends - level.kept * mean_slope * mean_slope, 0.0F);
                        const Dual<2> height(rise * mean_level, rise * mean_slope * grade + ending * (peak * mean_level), Dual<2>::outer(grade, grade * (rise * mean_bend)));
                        const Strand_sample own{
                            height * level.kept,
                            lost * outer(grade, grade),
                            1.0F - level.kept * metal::min(whole_ends * (reached.y - reached.x) * inverse, 1.0F),
                            steps[0] + arch * steps[1],
                            float2(run, t),
                            second.w * level.weight,
                            words.x
                        };
                        const Dual<2> lesser = metal::abs(sum.height.value) < metal::abs(own.height.value) ? sum.height : own.height;
                        const bool alike = effaced > 0.0F && sum.height.value * own.height.value > 0.0F;
                        const Strand_sample piled = sum + own;
                        return alike ? with<&Strand_sample::height>(piled, piled.height - lesser * effaced) : piled;
                    };
                    return fullness > 0.0F && reached.y > reached.x ? cut() : sum;
                };
                return metal::abs(run) < 1.0F ? within() : sum;
            };
            const auto occupied = [&]() __attribute__((always_inline)) -> Strand_sample {
                const auto richness = [&]() __attribute__((always_inline)) {
                    const int bundle = int(metal::floor((line + 0.5F) * level.spacing / (2.5F * among.reach * level.scale)));
                    return metal::fast::exp2(density_spread * (bounded_draw(unit_draws(pcg(uint3(as_type<uint2>(int2(column, bundle)), ~among.key))).x) - 1.0F)) * richest;
                };
                const float full_length = level.columns * metal::fast::exp2(length_spread * (bounded_draw(first.z) - 1.0F));
                const float occupancy = (closed ? metal::max(full_length, circuit / sites) / level.columns : 1.0F) * (density_spread > 0.0F ? richness() : 1.0F);
                return second.x < occupancy ? strand(full_length) : sum;
            };
            return {distinct && metal::abs(drop) < among.beyond && second.x < (closed ? metal::max(1.0F, circuit / (sites * level.columns)) : 1.0F) * richest ? occupied() : sum, finer, level.scale};
        };
        const Laid laid = fold_groups(Steps<Candidates + 2U * most_families>(),
            levels * families,
            Laid{Strand_sample{Dual<2>(0.0F), spread_mean * left, metal::exp(-density * left)}, Dual<2>(0.0F), scales.x},
            family,
            candidate);
        return with<&Strand_sample::height, &Strand_sample::spread, &Strand_sample::clear, &Strand_sample::tangent>(
            laid.sum, laid.finer + laid.sum.height + raised * left, metal::max(laid.sum.spread, float3(0.0F, 0.0F, -INFINITY)), metal::saturate(laid.sum.clear), safe_normalize(laid.sum.tangent));
    };
    return metal::min3(density, width, length) > 0.0F ? populated() : empty_strands();
}

inline auto material_strands::operator()(const Strand_guide guide) const -> Strand_sample { return drawn<material_strand_candidates>(guide); }

#endif
