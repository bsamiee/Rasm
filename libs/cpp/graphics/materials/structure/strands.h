#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_strand_directions = 96, material_strand_candidates = 5120 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_strands {
    float length PARAMETER(parameter_unit_meter, 0.00001F, 100.0F, "Median length of a strand") USUAL(0.001F, 0.3F);
    float length_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the lengths reach either side of the median");
    float width PARAMETER(parameter_unit_meter, 0.000001F, 0.1F, "Median width of a strand, shoulders included") USUAL(0.00001F, 0.001F);
    float width_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the widths reach either side of the median");
    float depth PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Median rise of a strand's middle line, negative where a tool cut it") USUAL(-0.00001F, 0.0001F);
    float depth_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the depths reach, a wide strand being the deep one");
    float curvature PARAMETER(parameter_unit_per_meter, -10000.0F, 10000.0F, "Mean curvature of a strand against its guide");
    float curvature_spread PARAMETER(parameter_unit_per_meter, 0.0F, 10000.0F, "Farthest a strand's curvature departs from the mean") USUAL(0.0F, 200.0F);
    float orientation PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Mean angle between a strand and its guide, spiraling about a round one");
    float orientation_spread PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Farthest a strand's angle departs from the mean, every direction being equal at half a turn");
    float crossing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the 2 directions strands alternate between, 0 keeping one");
    float density PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Mean number of strands over a point") USUAL(0.01F, 4.0F);
    float density_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the density reaches between bundles");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strand over which its ends narrow and shallow, blunt at 0 and a spindle at 1");
    float displaced PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matter under the middle line that stands in 2 shoulders beside it, 1 moving matter and removing none");
    uint32_t seed MEANING("Draw of the field");
#ifdef __METAL_VERSION__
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
    Dual<2> height;
    float3 spread;
    float clear;
    float2 tangent;
    float2 place;
    float order;
    uint element;

    auto coverage() const -> float { return 1.0F - clear; }

    friend auto operator+(const Strand_sample below, const Strand_sample above) -> Strand_sample {
        const bool upper = above.order > below.order;
        return {below.height + above.height,
            below.spread + above.spread,
            below.clear * above.clear,
            upper ? above.tangent : below.tangent,
            upper ? above.place : below.place,
            metal::max(below.order, above.order),
            upper ? above.element : below.element};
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
    const Strand_guide path = straight_guide(at, angle);
    const float reach = metal::min(metal::abs(path.across.value / radius), 1.0F - FLT_EPSILON);
    const float sine = metal::copysign(reach, path.across.value);
    const float cosine = metal::sqrt((1.0F - reach) * (1.0F + reach));
    const float rate = sine / cosine;
    return {path.across.mapped(radius * metal::asin(sine), 1.0F / cosine, rate / (radius * cosine * cosine)), path.along - path.across.mapped(radius * cosine, -rate, -1.0F / (radius * cosine * cosine * cosine)), false};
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

static inline auto empty_strands() -> Strand_sample { return {0.0F, float3(0.0F), 1.0F, float2(0.0F), float2(0.0F), 0.0F, 0U}; }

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

inline auto material_strands::operator()(const Strand_guide guide) const -> Strand_sample {
    constexpr float finest = 0.015625F;
    constexpr float margin = 0.25F;
    constexpr float directions = 8.0F;
    constexpr float squared_fullness = 13.0F / 35.0F;
    const Strand_section section{Strand_section::conserving * displaced};
    const metal::float2x2 metric = guide.metric();
    const float pixel = metal::length(metric[1]);

    const float longest = length * metal::exp2(length_spread);
    const float widest = width * metal::exp2(width_spread);
    const float held = density / (length * bounded_moment(length_spread) * width * bounded_moment(width_spread) * (1.0F - 0.5F * taper));
    const float bend = metal::abs(curvature) + curvature_spread;
    const float steepest = 0.5F * bend * longest;
    const float close = 0.5F * widest * metal::length(float2(1.0F, steepest)) + 0.25F * steepest * longest;
    const float fan = 0.5F * longest * metal::sin(metal::min(orientation_spread + (guide.closed ? metal::abs(orientation) + 0.5F * crossing : 0.0F), M_PI_2_F));
    const float crowded = held * longest * metal::exp2(density_spread);
    const uint pairs = guide.closed ? 1U : Steps<material_strand_directions>(metal::ceil(metal::max(2.0F * metal::sqrt(crowded * fan), 1.0F))).count;
    const uint sides = crossing > 0.0F ? 2U : 1U;
    const float share = 1.0F / float(sides * pairs);
    const float most = 0.5F * float(material_strand_candidates) * share - 2.0F;

    const float alignment = safe_div(metal::sin(orientation_spread), orientation_spread, 1.0F);
    const float2 turned = bearing(2.0F * orientation) * (alignment * alignment);
    const float steepness = 4.0F * density * section.power(1.0F) * bounded_moment(2.0F * depth_spread - width_spread) / bounded_moment(width_spread) * (depth * depth) / (width * width);
    const float raised = density * depth * section.rise(1.0F) * bounded_moment(depth_spread + width_spread) / bounded_moment(width_spread) * (1.0F - (1.0F - squared_fullness) * taper) / (1.0F - 0.5F * taper);

    const auto family = [&](const uint index, const Strand_sample whole) {
        const float side = (float(index % sides) - 0.5F * float(sides - 1U)) * crossing;
        const float3 rank = (float(index / sides) + float3(0.0F, 0.5F, 1.0F)) / float(pairs);
        const float middle = orientation_spread * bounded_draw(rank.y);
        const float deviation = metal::max(middle - orientation_spread * bounded_draw(rank.x), orientation_spread * bounded_draw(rank.z) - middle);
        const float level = guide.closed ? 0.0F : orientation + side + middle;
        const float reach = close + (guide.closed ? fan : 0.5F * longest * metal::sin(metal::min(deviation, M_PI_2_F)));
        const auto axes = rotation(level);
        const float2 lattice = guide.closed ? float2(guide.along.value, guide.across.value) : float2(guide.along.value, guide.across.value) * axes;
        const metal::float2x2 frame = guide.closed ? metric : metric * axes;
        const float doubling = metal::max(metal::log2(pixel / (margin * reach)), 0.0F);
        const float cross = metal::smoothstep(0.0F, 1.0F, metal::fract(doubling)) * M_PI_2_F;

        const float2 mean_turn = bearing(2.0F * side) * turned.x + float2(-1.0F, 1.0F) * bearing(2.0F * side).yx * turned.y;
        const float3 lie = 0.5F * steepness * share * float3(1.0F - mean_turn.x, 1.0F + mean_turn.x, -mean_turn.y);
        const float3 squares(metric[0].x * metric[0].x, metric[0].y * metric[0].y, metric[0].x * metric[0].y);
        const float3 others(metric[1].x * metric[1].x, metric[1].y * metric[1].y, metric[1].x * metric[1].y);
        const float3 mixed(2.0F * metric[0].x * metric[1].x, 2.0F * metric[0].y * metric[1].y, metric[0].x * metric[1].y + metric[0].y * metric[1].x);
        const Strand_sample mean{Dual<2>(raised * share), lie.x * squares + lie.y * others + lie.z * mixed, metal::exp(-density * share), float2(0.0F), float2(0.0F), 0.0F, 0U};

        const auto drawn = [&](const float scale) {
            const float breadth = 2.0F * (1.0F + margin) * reach * scale;
            const float columns = metal::max(longest, breadth);
            const float stretch = columns / longest;
            const float beyond = reach * scale + 0.5F * pixel;
            const float asked = scale / (crowded * share);
            const float spacing = metal::max(asked, 2.0F * beyond / most);
            const float drawn_share = asked / spacing;
            const float lowest = metal::ceil((lattice.y - beyond) / spacing - 1.0F);
            const float lines = metal::floor((lattice.y + beyond) / spacing) - lowest + 1.0F;
            const uint key = pcg(uint3(seed, index, as_type<uint>(scale))).x;

            const auto placed = [&](const uint candidate, const Strand_sample sum) {
                const float line = lowest + float(candidate >> 1U);
                const float circuit = math_tau * (line + 0.5F) * spacing;
                const float sites = guide.closed ? metal::ceil(circuit / columns) : 0.0F;
                const float extent = guide.closed ? circuit / sites : columns;
                const float position = guide.closed ? lattice.x * sites : lattice.x / columns;
                const float site = metal::floor(position - 0.5F) + float(candidate & 1U);
                const int column = int(guide.closed ? site - sites * metal::floor(site / sites) : site);
                const bool apart = !guide.closed || (line >= 0.0F && (sites > 1.0F || (candidate & 1U) == 0U));
                const uint4 words = pcg(uint4(as_type<uint2>(int2(column, int(line))), key, 0U));
                const auto draws = paired_draws(words);
                const float4 first = draws[0];
                const float4 second = draws[1];
                const auto richness = [&] {
                    const int bundle = int(metal::floor((line + 0.5F) * spacing / breadth));
                    return metal::fast::exp2(density_spread * (bounded_draw(unit_draws(pcg(uint3(as_type<uint2>(int2(column, bundle)), ~key))).x) - 1.0F)) / bounded_moment(density_spread);
                };
                const float occupancy = extent / columns * (density_spread > 0.0F ? richness() : 1.0F);
                const float radius = (line + first.y) * spacing;
                const float drop = lattice.y - radius;

                const auto strand = [&]() -> Strand_sample {
                    const float size = bounded_draw(first.w);
                    const float half_length = 0.5F * metal::min(longest * stretch * metal::fast::exp2(length_spread * (bounded_draw(first.z) - 1.0F)), extent);
                    const float half_width = 0.5F * width * scale * metal::fast::exp2(width_spread * size);
                    const float lean = orientation_spread * bounded_draw(metal::mix(rank.x, rank.z, second.y)) + (guide.closed ? orientation + side : -middle);
                    const float bent = (curvature + curvature_spread * bounded_draw(second.z)) / (scale * stretch);
                    const float shift = position - site - first.x;
                    const float turns = guide.closed ? sites * metal::round(shift / sites) : 0.0F;
                    const auto heading = rotation(float2(metal::fast::cos(lean), metal::fast::sin(lean)));
                    const float2 local = float2((shift - turns) * (guide.closed ? math_tau * radius / sites : extent), drop) * heading;
                    const metal::float2x2 steps = frame * heading;
                    const float arch = bent * local.x;
                    const float slant = metal::fast::rsqrt(1.0F + arch * arch);
                    const float run = metal::abs(local.x) / half_length;
                    const float closing = metal::max(taper, metal::min(metal::length(steps[0]) / half_length, 1.0F));
                    const float end = metal::saturate((1.0F - run) / closing);
                    const float fullness = end * end * (3.0F - 2.0F * end);
                    const float ending = -metal::copysign(6.0F * end * (1.0F - end) / (closing * half_length), local.x);
                    const float narrowing = slant / (half_width * metal::max(fullness, finest));
                    const float t = (local.y - 0.5F * arch * local.x) * narrowing;
                    const float pinch = t * (slant * slant * arch * bent + (fullness > finest ? ending / fullness : 0.0F));
                    const float2 grade = (steps[1] - arch * steps[0]) * narrowing - pinch * steps[0];
                    const float span = metal::max(metal::length(grade), finest);
                    const float2 reached = metal::clamp(t + float2(-0.5F, 0.5F) * span, -1.0F, 1.0F);

                    const auto cut = [&]() -> Strand_sample {
                        const float whole_ends = (1.0F - 0.5F * taper) / (1.0F - 0.5F * closing);
                        const float peak = depth * scale * metal::fast::exp2(depth_spread * size);
                        const float rise = peak * fullness;
                        const float mean_level = (section.rise(reached.y) - section.rise(reached.x)) / span;
                        const float mean_slope = (section.level(reached.y) - section.level(reached.x)) / span;
                        const float mean_power = (section.power(reached.y) - section.power(reached.x)) / span;
                        const float mean_bend = (section.slope(reached.y) - section.slope(reached.x)) / span;
                        const float lost = rise * rise * whole_ends * metal::max(mean_power - mean_slope * mean_slope, 0.0F);
                        const Dual<2> height(rise * mean_level, rise * mean_slope * grade + peak * ending * mean_level * steps[0], Dual<2>::outer(grade, grade * (rise * mean_bend)));
                        return {height * whole_ends,
                            lost * float3(grade * grade, grade.x * grade.y),
                            1.0F - metal::min(whole_ends * (reached.y - reached.x) / span, 1.0F),
                            safe_normalize(steps[0] + arch * steps[1]),
                            float2(metal::copysign(run, local.x), t),
                            second.w,
                            words.x};
                    };
                    return fullness > 0.0F && reached.y > reached.x ? sum + cut() : sum;
                };
                return apart && second.x < occupancy && metal::abs(drop) < beyond ? strand() : sum;
            };
            const float left = 1.0F - drawn_share;
            const Strand_sample unseen{mean.height * (scale * left), mean.spread * left, metal::powr(mean.clear, left), float2(0.0F), float2(0.0F), 0.0F, 0U};
            return fold(Steps<material_strand_candidates>(2.0F * lines), unseen, placed);
        };

        const float sampled = metal::min(directions / float(pairs), 1.0F);
        const bool chosen = metal::floor(float(index / sides + 1U) * sampled) > metal::floor(float(index / sides) * sampled);
        const auto weighed = [&](const Strand_sample part, const float scale, const float weight) -> Strand_sample {
            const float kept = weight * metal::rsqrt((scale > 1.0F ? sampled : 1.0F) * scale * metal::max(1.0F, 2.0F * (1.0F + margin) * reach * scale / longest));
            return {(part.height - mean.height * scale) * kept, (part.spread - mean.spread) * kept, (part.clear - mean.clear) * kept, part.tangent, part.place, part.order * weight, part.element};
        };
        const auto distant = [&] {
            const float scale = metal::exp2(metal::floor(doubling));
            const auto part = [&](const float at, const float weight) -> Strand_sample { return at == 1.0F || chosen ? weighed(drawn(at), at, weight) : Strand_sample{}; };
            const Strand_sample near = part(scale, metal::cos(cross));
            const Strand_sample far = part(2.0F * scale, metal::sin(cross));
            const Strand_sample both = near + far;
            return Strand_sample{mean.height + both.height, metal::max(mean.spread + both.spread, float3(0.0F, 0.0F, -INFINITY)), metal::saturate(mean.clear + near.clear + far.clear), both.tangent, both.place, both.order, both.element};
        };
        return whole + (doubling > 0.0F ? distant() : drawn(1.0F));
    };
    return fold(Steps<2 * material_strand_directions>(sides * pairs), empty_strands(), family);
}

#endif
