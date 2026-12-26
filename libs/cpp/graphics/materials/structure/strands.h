#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/dual.h"
#include "../../shading/filtered_fields.h"
#include "../../shading/hash.h"
#include "../../shading/surface_location.h"
#include "../../shading/surface_properties.h"
#include "../stage.h"
#endif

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
    float asymmetry PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bias of displaced matter toward one shoulder, 0 splitting it evenly");
    float effaced PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strand lost where a deeper or higher one crosses it, 0 piling both up and 1 leaving the deeper alone, as a later cut does");
    uint32_t seed MEANING("Draw of the field");
#ifdef __METAL_VERSION__
    template <uint32_t Candidates, bool Round = false>
    auto drawn(const struct Strand_guide guide) const -> struct Strand_sample;
    auto operator()(const struct Strand_guide guide) const -> struct Strand_sample;
#endif
} material_strands;

#ifdef __METAL_VERSION__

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
    float2 place = 0.0F;
    metal::float2x2 gradient = metal::float2x2(0.0F);
    float order = 0.0F;
    uint element = 0U;

    auto coverage() const -> float { return 1.0F - clear; }

    auto run() const -> Dual<2> { return {place.x, gradient[0]}; }

    auto offset() const -> Dual<2> { return {place.y, gradient[1]}; }

    auto direction(const Surface_location at) const -> float2 {
        const float2 across = metric_relief(at, offset()).slope;
        const float2 axis = safe_normalize(float2(across.y, -across.x));
        return metal::copysign(1.0F, metal::dot(axis, metric_relief(at, run()).slope)) * axis;
    }

    friend auto operator+(const Strand_sample below, const Strand_sample above) -> Strand_sample {
        return with<&Strand_sample::height, &Strand_sample::spread, &Strand_sample::clear>(
            above.order > below.order ? above : below, below.height + above.height, below.spread + above.spread, below.clear * above.clear);
    }
};

struct Strand_section {
    static constexpr constant float conserving = 7.0F;

    float shoulder;
    float bias;

    auto rise(const float t) const -> float {
        const float s = t * t;
        const float symmetrical = t * (1.0F - s * ((2.0F + shoulder) / 3.0F - s * ((1.0F + 2.0F * shoulder) / 5.0F - s * shoulder / 7.0F)));
        return symmetrical - bias * s * s * (1.0F / 4.0F - s * (1.0F / 3.0F - s / 8.0F));
    }

    auto level(const float t) const -> float {
        const float s = 1.0F - t * t;
        return s * s * (1.0F - (shoulder + bias * t) * t * t);
    }

    auto slope(const float t) const -> float {
        const float s = t * t;
        return (1.0F - s) * (-2.0F * t * (2.0F + shoulder - 3.0F * shoulder * s) - bias * s * (3.0F - 7.0F * s));
    }

    auto power(const float t) const -> float {
        const float s = t * t;
        const float3 a(-2.0F * (2.0F + shoulder), 4.0F * (1.0F + 2.0F * shoulder), -6.0F * shoulder);
        const float symmetrical = t * s
                                  * (a.x * a.x / 3.0F
                                      + s * (2.0F * a.x * a.y / 5.0F
                                          + s * ((a.y * a.y + 2.0F * a.x * a.z) / 7.0F + s * (2.0F * a.y * a.z / 9.0F + s * a.z * a.z / 11.0F))));
        const float cross = 1.5F * a.x
                            + s * ((-10.0F * a.x + 3.0F * a.y) / 3.0F
                                + s * ((7.0F * a.x - 10.0F * a.y + 3.0F * a.z) / 4.0F + s * ((7.0F * a.y - 10.0F * a.z) / 5.0F + s * (7.0F * a.z / 6.0F))));
        const float asymmetric = 9.0F / 5.0F + s * (-60.0F / 7.0F + s * (142.0F / 9.0F + s * (-140.0F / 11.0F + s * (49.0F / 13.0F))));
        return symmetrical + bias * s * s * (bias * t * asymmetric - cross);
    }
};

template <typename Shape>
struct Repeated_section {
    Shape shape;
    float start;
    float period;

    auto feature() const -> float { return shape.feature(); }

    auto turns(const float x) const -> float { return metal::floor(safe_div(x - start, period)); }

    auto integral(const float x) const -> float4 {
        const float count = turns(x);
        const float2 area = shape.integral(start + period).xy - shape.integral(start).xy;
        return shape.integral(x - count * period) + float4(count * area, 0.0F, 0.0F);
    }

    auto steepness(const float x) const -> float {
        const float count = turns(x);
        return shape.steepness(x - count * period) + count * (shape.steepness(start + period) - shape.steepness(start));
    }

    auto bend(const float x) const -> float { return shape.bend(x - turns(x) * period); }

    auto operator()(const Dual<2> x) const -> Dual<2> {
        const Dual<2> local = x - turns(x.value) * period;
        return placed(local.value, 1.0F).averaged(Profile<Repeated_section>{*this}, local);
    }
};

struct Crease_profile {
    float width;
    float repeat = 0.0F;

    auto feature() const -> float { return 1.0F; }

    auto integral(const float t) const -> float4 {
        const float x = metal::clamp(t, -1.0F, 1.0F);
        const float s = x * x;
        const Strand_section section{};
        const float energy = x * (1.0F + s * (-4.0F / 3.0F + s * (6.0F / 5.0F + s * (-4.0F / 7.0F + s / 9.0F))));
        return float4(section.rise(x), energy, section.level(x), section.slope(x));
    }

    auto steepness(const float x) const -> float { return Strand_section{}.power(metal::clamp(x, -1.0F, 1.0F)); }

    auto bend(const float x) const -> float { return metal::abs(x) < 1.0F ? 12.0F * x * x - 4.0F : 0.0F; }

    auto operator()(const Dual<2> across) const -> Dual<2> {
        const float radius = repeat > 0.0F ? metal::min(width, 0.5F * repeat) : width;
        const float period = safe_div(repeat, radius);
        return radius > 0.0F ? Repeated_section<Crease_profile>{*this, -0.5F * period, period}(across / radius) : Dual<2>();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GUIDES]

static inline auto periodic_coverage(const Dual<2> coordinate, const float pitch, const float width) -> float {
    const float band = metal::min(width, pitch);
    const float span = metal::abs(coordinate.slope.x) + metal::abs(coordinate.slope.y);
    const float local = coordinate.value - metal::rint(coordinate.value / pitch) * pitch;
    const auto measured = [&](const float end) {
        const float place = (local + end + 0.5F * band) / pitch;
        const float repeat = metal::floor(place);
        return band * repeat + metal::min((place - repeat) * pitch, band);
    };
    return span > 0x1p-12F * pitch ? metal::saturate((measured(0.5F * span) - measured(-0.5F * span)) / span) : float(metal::abs(local) < 0.5F * band);
}

static inline auto straight_guide(const Surface_location at, const float angle) -> Strand_guide {
    const float2 heading = bearing(angle);
    return {plane_axis(at, heading), plane_axis(at, float2(-heading.y, heading.x)), false};
}

static inline auto round_guide(const Surface_location at, const float2 center) -> Strand_guide {
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F)) - center.x;
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F)) - center.y;
    const float squared = x.value * x.value + y.value * y.value;
    const float turn = squared > 0.0F ? metal::precise::atan2(y.value, x.value) / math_tau : 0.0F;
    return {{turn, safe_div(x.value * y.slope - y.value * x.slope, float2(math_tau * squared))}, length(x, y), true};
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

static inline auto bounded_moment(const float octaves) -> float {
    const float reach = 0.5F * M_LN2_F * octaves;
    const float ratio = metal::abs(reach) > FLT_EPSILON ? metal::sinh(reach) / reach : 1.0F;
    return ratio * ratio;
}

static inline auto empty_strands() -> Strand_sample { return {}; }

// --- [UNRESOLVED_SLOPES]

static inline auto hidden(const float3 spread) -> Dual<2> {
    return {0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, metal::float2x2(spread.x, spread.z, spread.z, spread.y)};
}

static inline auto roughened(const metal_surface_properties surface, const float3 spread, const Surface_location at) -> metal_surface_properties {
    const Dual<2> lost = metric_relief(at, hidden(spread));
    const auto moment = lost.slope_covariance;
    const float squared = surface.roughness * surface.roughness;
    const float power = squared * squared + metal::max(lost.slope_variance(), 0.0F);
    const float2 direction = squared * squared * surface.anisotropy + float2(moment[0].x - moment[1].y, 2.0F * moment[0].y);
    return with<&metal_surface_properties::roughness, &metal_surface_properties::anisotropy>(
        surface, metal::sqrt(metal::sqrt(metal::saturate(power))), safe_div(direction, float2(metal::max(power, metal::length(direction)))));
}

// --- [STRAND_SAMPLING]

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
        constexpr uint batch_size = uint(sizeof(uint)) * 8U;
        constexpr uint rows_per_batch = batch_size / 2U;
        const float shoulder = Strand_section::conserving * displaced;
        const Strand_section section{shoulder, shoulder * asymmetry};
        const metal::float2x2 metric = guide.metric();
        const float pixel = Surface_location{float3(0.0F), float3(metric[0], 0.0F), float3(metric[1], 0.0F)}.footprint();

        const float longest = length * metal::exp2(length_spread);
        const float widest = width * metal::exp2(width_spread);
        const float curvature_limit = metal::abs(curvature) + curvature_spread;
        const float steepest = 0.5F * curvature_limit * longest;
        const float slant_limit = metal::length(float2(1.0F, steepest));
        const float close = 0.5F * widest * slant_limit + 0.25F * steepest * longest;
        const auto reached_by = [&](const float deviation) { return close + 0.5F * longest * metal::sin(metal::min(deviation, M_PI_2_F)); };
        const float fan = orientation_spread + (closed ? metal::abs(orientation) + 0.5F * crossing : 0.0F);
        const float crowded = density * metal::exp2(length_spread + density_spread) / (bounded_moment(length_spread) * width * bounded_moment(width_spread) * (1.0F - 0.5F * taper));
        const float richest = 1.0F / bounded_moment(density_spread);
        const uint sides = crossing > 0.0F ? 2U : 1U;
        const uint directions = closed ? 1U : metal::clamp(Steps<most_families>(metal::ceil(2.0F * metal::sqrt(crowded * (reached_by(fan) - close)))).count, 1U, most_families / sides);
        const uint families = sides * directions;

        const float alignment = safe_div(metal::sin(orientation_spread), orientation_spread, 1.0F);
        const float2 turned = bearing(2.0F * orientation) * (alignment * alignment * metal::cos(crossing));
        const float cutting = metal::rsqrt(metal::max(section.shoulder, 1.0F));
        const float met = density * (1.0F - sparing * 2.0F * cutting * (1.0F - cutting));
        const float shown = metal::mix(1.0F, shading::survival_integral(met), effaced);
        const float power = density * shown * (section.power(1.0F) - section.power(-1.0F)) * bounded_moment(2.0F * depth_spread - width_spread) / bounded_moment(width_spread) * (depth * depth) / (width * width);
        const float3 lie = power * float3(1.0F - turned.x, 1.0F + turned.x, -turned.y);
        const float raised = density * metal::sqrt(shown) * depth * (8.0F / 15.0F) * (1.0F - displaced) * bounded_moment(depth_spread + width_spread) / bounded_moment(width_spread)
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
            uint rows;
            uint key;
            float lean;
            float bundle_step;
            float beyond;
            float lowest;
            float2 rank;
            float2 arc;
            float across;
            float position;
            float base;
            float margin;
            metal::float2x2 frame;
        };

        struct Batch {
            uint mask = 0U;
            int bundle = 0;
            float2 odds = 1.0F;
        };

        struct Laid {
            Strand_sample sum;
            Dual<2> finer;
            Family among;
            uint next;
            uint row;
            Batch batch;
        };

        const float shortest = longest * metal::fast::exp2(-2.0F * length_spread);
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
        const float2 resolved = weights * metal::min(metal::rsqrt(scales * metal::max(1.0F, pixel / longest) * shares), 1.0F);
        const float total = metal::dot(resolved, shares);
        const float2 held = resolved / metal::max(total, 1.0F);
        const float left = metal::saturate(1.0F - total);

        const auto family = [&](const uint index) __attribute__((always_inline)) -> Family {
            const uint octave = index / families;
            const uint own = index % families;
            const Level level{scales[octave], weights[octave], longest * scales[octave], spacings[octave], held[octave]};
            const float side = (float(own % sides) - 0.5F * float(sides - 1U)) * crossing;
            const float3 rank = (float(own / sides) + float3(0.0F, 0.5F, 1.0F)) / float(directions);
            const float3 bin = orientation_spread * triangular_quantile(rank);
            const float2 arc = bearing(metal::min(M_PI_2_F, metal::max(bin.y - bin.x, bin.z - bin.y)));
            const float reach = closed ? farthest : close + 0.5F * longest * arc.y;
            const float beyond = reach * level.scale + 0.5F * pixel;
            const auto axes = rotation(closed ? 0.0F : orientation + side + bin.y);
            const float2 lattice = float2(guide.along.value, guide.across.value) * axes;
            const float lowest = metal::ceil((lattice.y - beyond) / level.spacing - 1.0F);
            const uint rows = Steps<Candidates / 2U>(metal::floor((lattice.y + beyond) / level.spacing) - lowest + 1.0F).count;
            const float position = closed ? lattice.x : lattice.x / level.columns;
            const float edge = 0.5F * widest * level.scale * (1.0F + 0.5F * finest + 0.75F * metal::max(1.0F, 2.0F * pixel / (shortest * level.scale))) + 0.5F * pixel;
            return {level,
                rows,
                pcg(uint3(seed, own, as_type<uint>(level.scale))).x,
                closed ? orientation + side : -bin.y,
                level.spacing / (2.5F * reach * level.scale),
                beyond,
                lowest,
                rank.xz,
                arc,
                lattice.y,
                position,
                metal::floor(position - 0.5F),
                edge * slant_limit + 0.25F * pixel * widest * curvature_limit,
                metric * axes};
        };
        const auto bundle_at = [&](const Family among, const float line) {
            return density_spread > 0.0F ? int(metal::floor((line + 0.5F) * among.bundle_step)) : 0;
        };
        const auto richness = [&](const uint key, const int column, const int bundle) {
            const float draw = unit_draws(pcg(uint3(as_type<uint2>(int2(column, bundle)), ~key))).x;
            return metal::fast::exp2(density_spread * (triangular_quantile(draw) - 1.0F)) * richest;
        };
        const auto scanned = [&](const Family among, const uint row, const Batch batch) __attribute__((always_inline)) -> Batch {
            const Level level = among.level;
            const float2 position = among.position - (among.base + float2(0.0F, 1.0F));
            const int base = int(among.base);
            const float line = among.lowest + float(row);
            const int bundle = bundle_at(among, line);
            const float2 odds = density_spread > 0.0F && (row == 0U || bundle != batch.bundle)
                                    ? float2(richness(among.key, base, bundle), richness(among.key, base + 1, bundle))
                                    : batch.odds;
            const auto words = [&](const float site) { return pcg(uint4(as_type<uint2>(int2(int(site), int(line))), among.key, 0U)).xy; };
            const uint2 left_column = words(among.base);
            const uint2 right_column = words(among.base + 1.0F);
            const uint2 along(left_column.x, right_column.x);
            const float2 chance = unit_draws(along & 0xFFFF0000U);
            const float2 shift = position - unit_draws(along << 16U);
            const float2 drop = among.across - (line + unit_draws(uint2(left_column.y, right_column.y) << 16U)) * level.spacing;
            const float2 dx = metal::abs(shift * level.columns);
            const float2 dy = metal::abs(drop);
            const float2 reach = metal::min(0.5F * level.columns, dx + dy * among.arc.y);
            const float2 bend = metal::max(curvature_spread + metal::sign(drop) * curvature, 0.0F) / level.scale;
            const float2 gap = dy * among.arc.x - dx * among.arc.y - 0.5F * bend * reach * reach;
            const bool2 hit = chance < odds && dy < among.beyond && dx * among.arc.x - dy * among.arc.y < 0.5F * level.columns && gap <= among.margin;
            const uint bits = uint(hit.x) | (uint(hit.y) << 1U);
            return {batch.mask | (bits << (2U * (row % rows_per_batch))), bundle, odds};
        };
        const auto candidate = [&](const Family among, const uint item, const Strand_sample sum) __attribute__((always_inline)) -> Strand_sample {
            const Level level = among.level;
            const float line = among.lowest + float(item >> 1U);
            const float circuit = math_tau * (line + 0.5F) * level.spacing;
            const float sites = closed ? metal::max(1.0F, metal::ceil(circuit / level.columns)) : 1.0F;
            const uint choice = item & 1U;
            const float position = among.position * sites;
            const float site = (closed ? metal::floor(position - 0.5F) : among.base) + float(choice);
            const int column = int(closed ? site - sites * metal::floor(site / sites) : site);
            const bool distinct = !closed || (line >= 0.0F && (sites > 1.0F || choice == 0U));
            const float odds = closed && density_spread > 0.0F ? richness(among.key, column, bundle_at(among, line)) : 1.0F;
            const uint4 words = pcg(uint4(as_type<uint2>(int2(column, int(line))), among.key, 0U));
            const auto draws = paired_draws(words);
            const float4 first = draws[0];
            const float4 second = draws[1];
            const float drop = among.across - (line + first.y) * level.spacing;
            const float shift = position - site - first.x;
            const float2 distance = metal::abs(float2(shift * level.columns, drop));
            const float2 least = distance * among.arc.x - distance.yx * among.arc.y;

            const auto strand = [&](const float half_length, const float bent) __attribute__((always_inline)) -> Strand_sample {
                const float lean = orientation_spread * triangular_quantile(metal::mix(among.rank.x, among.rank.y, second.y)) + among.lean;
                const float apart = closed ? shift - sites * metal::round(shift / sites) : 0.0F;
                const float turn = closed ? math_tau * apart / sites : 0.0F;
                const auto heading = rotation(float2(metal::fast::cos(lean), metal::fast::sin(lean)));
                const float2 local = float2(closed ? turn * guide.across.value : shift * level.columns, drop) * heading;
                const bool wrapped = closed && 2.0F * metal::abs(apart) > metal::abs(local.x) / half_length;
                const float run = wrapped ? 2.0F * apart : local.x / half_length;
                const auto within = [&]() __attribute__((always_inline)) -> Strand_sample {
                    const float size = triangular_quantile(first.w);
                    const float half_width = 0.5F * width * level.scale * metal::fast::exp2(width_spread * size);
                    const metal::float2x2 steps = metal::float2x2(among.frame[0] + turn * among.frame[1], among.frame[1]) * heading;
                    const float arch = bent * local.x;
                    const float slant = metal::fast::rsqrt(1.0F + arch * arch);
                    const float2 advance = wrapped ? 2.0F * sites * guide.along.slope : steps[0] / half_length;
                    const float2 pace = metal::copysign(1.0F, run) * advance;
                    const float closing = metal::max3(taper, metal::min(metal::length(pace), 1.0F), FLT_EPSILON);
                    const float end = metal::saturate((1.0F - metal::abs(run)) / closing);
                    const float fullness = end * end * (3.0F - 2.0F * end);
                    const float2 ending = pace * (-6.0F * end * (1.0F - end) / closing);
                    const float offset = (local.y - 0.5F * arch * local.x) * slant;
                    const float2 normal = (steps[1] - arch * steps[0]) * slant;
                    const float2 turning = slant * slant * arch * bent * steps[0];
                    const float narrowing = 1.0F / (half_width * metal::max(fullness, finest));
                    const float t = offset * narrowing;
                    const float2 pinch = turning + ending * (fullness > finest ? 1.0F / fullness : 0.0F);
                    const float2 grade = normal * narrowing - metal::clamp(t, -1.0F, 1.0F) * pinch;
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
                            float2(run, offset),
                            metal::float2x2(advance, normal - offset * turning),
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
                const float full_length = level.columns * metal::fast::exp2(length_spread * (triangular_quantile(first.z) - 1.0F));
                const float half_length = 0.5F * full_length;
                const float bent = (curvature + curvature_spread * triangular_quantile(second.z)) / level.scale;
                const auto passes = [&] {
                    const float along = metal::min(half_length, distance.x + distance.y * among.arc.y);
                    const float steep = metal::abs(bent) * along;
                    const float sag = drop * bent > 0.0F ? 0.5F * steep * along : 0.0F;
                    const float half_width = 0.5F * widest * level.scale;
                    const float edge = half_width * (1.0F + 0.5F * finest + 0.75F * metal::max(1.0F, pixel / half_length)) + 0.5F * pixel;
                    const float gap = least.y - sag - 0.5F * pixel * half_width * metal::abs(bent);
                    return least.x < half_length && (gap <= 0.0F || gap * gap <= edge * edge * (1.0F + steep * steep));
                };
                const bool meets = closed ? second.x * level.columns < odds * metal::max(full_length, circuit / sites) : passes();
                return meets ? strand(half_length, bent) : sum;
            };
            return !closed || (distinct && second.x < odds && distance.y < among.beyond) ? occupied() : sum;
        };
        const auto advanced = [&](const uint, const Laid laid) __attribute__((always_inline)) -> Laid {
            const auto entered = [&]() __attribute__((always_inline)) -> Laid {
                const Family among = family(laid.next);
                const bool coarser = laid.next == families;
                const Dual<2> finer = coarser ? laid.finer + laid.sum.height : laid.finer;
                const Strand_sample sum = coarser ? with<&Strand_sample::height>(laid.sum, Dual<2>()) : laid.sum;
                return {sum, finer, among, laid.next + 1U, 0U, {}};
            };
            const auto visited = [&]() __attribute__((always_inline)) -> Laid {
                const uint index = laid.row % rows_per_batch;
                const bool scan = laid.row < laid.among.rows && (index != 0U || laid.batch.mask == 0U);
                const auto pair = [&]() __attribute__((always_inline)) -> Batch {
                    return closed ? Batch{laid.batch.mask | (3U << (2U * index))} : scanned(laid.among, laid.row, laid.batch);
                };
                const Batch batch = scan ? pair() : laid.batch;
                const uint row = laid.row + uint(scan);
                const bool draw = !scan || (batch.mask >> (2U * index)) == 3U;
                const auto drawn = [&]() __attribute__((always_inline)) -> Laid {
                    const uint first = (row - 1U) / rows_per_batch * batch_size;
                    const uint item = first + metal::ctz(batch.mask);
                    return {candidate(laid.among, item, laid.sum), laid.finer, laid.among, laid.next, row, {batch.mask & (batch.mask - 1U), batch.bundle, batch.odds}};
                };
                return draw ? drawn() : Laid{laid.sum, laid.finer, laid.among, laid.next, row, batch};
            };
            return laid.row < laid.among.rows || laid.batch.mask != 0U ? visited() : entered();
        };
        const auto pending = [&](const Laid laid) { return laid.row < laid.among.rows || laid.batch.mask != 0U || laid.next < levels * families; };
        const Laid laid = fold(Steps<Candidates + 2U * most_families>(),
            Laid{Strand_sample{Dual<2>(0.0F), spread_mean * left, metal::exp(-density * left)}, Dual<2>(0.0F), {}, 0U, 0U, {}},
            advanced,
            pending);
        return with<&Strand_sample::height, &Strand_sample::clear>(laid.sum, laid.finer + laid.sum.height + raised * left, metal::saturate(laid.sum.clear));
    };
    return metal::min3(density, width, length) > 0.0F ? populated() : empty_strands();
}

inline auto material_strands::operator()(const Strand_guide guide) const -> Strand_sample { return drawn<material_strand_candidates>(guide); }

#endif
