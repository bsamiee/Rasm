#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/gradient_noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_strand_directions = 96, material_strand_tooled = 320, material_strand_candidates = 1280 };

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
    auto active() const -> bool { return metal::min3(density, width, length) > 0.0F; }

    auto operator()(const struct Strand_guide guide) const -> struct Strand_sample;

    template <uint32_t Candidates, typename Sample = Strand_sample, bool Round = false, typename Finish = struct Smooth_strand>
    auto drawn(const Strand_guide guide, const Finish finish = {}) const -> Sample;
#endif
} material_strands;

#ifdef __METAL_VERSION__

struct Strand_guide {
    Dual<2> along;
    Dual<2> across;
    bool closed;

    auto steered(const Dual<2> offset) const -> Strand_guide { return {along, across + offset, closed}; }

    auto metric() const -> metal::float2x2 { return {along.slope * (closed ? math_tau * across.value : 1.0F), across.slope}; }

    auto footprint() const -> Dual_vector<2, 2> {
        const auto tangent = gradient(along.without_unresolved_variance());
        const auto x = closed ? tangent * (math_tau * across.without_unresolved_variance()) : tangent;
        const auto y = gradient(across.without_unresolved_variance());
        const Dual<2> a = length_squared(x);
        const Dual<2> b = length_squared(y);
        const Dual<2> major = sqrt(0.5F * (a + b + length(a - b, 2.0F * dot(x, y))));
        return {{{major, safe_div(abs(x[0] * y[1] - x[1] * y[0]), major)}}};
    }
};

struct Tooled_relief {
    Dual<2> height;
    float3 spread;

    friend auto operator+(const Tooled_relief a, const Tooled_relief b) -> Tooled_relief { return {a.height + b.height, a.spread + b.spread}; }
};

struct Strand_contact {
    Dual<2> height;
    float3 spread;
    float clear = 1.0F;
    float2 edge = 0.0F;

    auto coverage() const -> float { return 1.0F - clear; }

    auto area() const -> Dual<2> { return {coverage(), edge}; }

    friend auto operator+(const Strand_contact below, const Strand_contact above) -> Strand_contact {
        return {below.height + above.height, below.spread + above.spread, below.clear * above.clear, below.edge * above.clear + above.edge * below.clear};
    }
};

struct Strand_texture {
    Differential rise;
    float3 spread = 0.0F;
    float tone = 0.0F;
    float drift = 0.0F;

    auto over(const Strand_texture back, const Dual<2> clear) const -> Strand_texture {
        return {rise.field() + clear * back.rise.field(), spread + clear.value * back.spread, tone + clear.value * back.tone, drift + clear.value * back.drift};
    }
};

struct Smooth_strand {
    auto operator()(const Dual<2>, const Dual<2>, const Dual<2>, const uint) const -> Strand_texture { return {}; }
};

struct Strand_sample {
    Dual<2> height = 0.0F;
    float3 spread = 0.0F;
    float clear = 1.0F;
    float2 place = 0.0F;
    metal::float2x2 gradient = metal::float2x2(0.0F);
    float order = 0.0F;
    uint element = 0U;
    float2 edge = 0.0F;
    float half_length = 0.0F;
    metal::float2x2 run_bend = metal::float2x2(0.0F);
    metal::float2x2 offset_bend = metal::float2x2(0.0F);
    Dual<2> loft = 0.0F;
    Strand_texture texture;

    auto coverage() const -> float { return 1.0F - clear; }

    auto area() const -> Dual<2> { return {coverage(), edge}; }

    auto run() const -> Dual<2> { return {place.x, gradient[0], run_bend}; }

    auto offset() const -> Dual<2> { return {place.y, gradient[1], offset_bend}; }

    auto direction(const Surface_location at) const -> float2 {
        const float2 across = metric_relief(at, offset()).slope;
        const float2 axis = safe_normalize(float2(across.y, -across.x));
        return metal::copysign(1.0F, metal::dot(axis, metric_relief(at, run()).slope)) * axis;
    }

    [[gnu::always_inline]] friend auto operator+(const Strand_sample below, const Strand_sample above) -> Strand_sample {
        const bool raised = above.order > below.order;
        const Strand_sample front = raised ? above : below;
        const Strand_sample back = raised ? below : above;
        const Dual<2> open(front.clear, -front.edge);
        return with<&Strand_sample::height, &Strand_sample::spread, &Strand_sample::clear, &Strand_sample::edge, &Strand_sample::loft, &Strand_sample::texture>(front,
            below.height + above.height,
            below.spread + above.spread,
            below.clear * above.clear,
            below.edge * above.clear + above.edge * below.clear,
            front.loft + open * back.loft,
            front.texture.over(back.texture, open));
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
        const float symmetrical = t * s * (a.x * a.x / 3.0F + s * (2.0F * a.x * a.y / 5.0F + s * ((a.y * a.y + 2.0F * a.x * a.z) / 7.0F + s * (2.0F * a.y * a.z / 9.0F + s * a.z * a.z / 11.0F))));
        const float cross =
            1.5F * a.x + s * ((-10.0F * a.x + 3.0F * a.y) / 3.0F + s * ((7.0F * a.x - 10.0F * a.y + 3.0F * a.z) / 4.0F + s * ((7.0F * a.y - 10.0F * a.z) / 5.0F + s * (7.0F * a.z / 6.0F))));
        const float asymmetric = 9.0F / 5.0F + s * (-60.0F / 7.0F + s * (142.0F / 9.0F + s * (-140.0F / 11.0F + s * (49.0F / 13.0F))));
        return symmetrical + bias * s * s * (bias * t * asymmetric - cross);
    }

    auto integral(const float t) const -> float4 { return float4(rise(t), level(t), power(t), slope(t)); }

    auto whole() const -> float2 { return float2((16.0F / 15.0F) * (1.0F - shoulder / conserving), (256.0F / 105.0F) * (1.0F + shoulder * shoulder / 11.0F + (17.0F / 429.0F) * bias * bias)); }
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

static inline auto periodic_coverage(const Dual<2> coordinate, const float pitch, const float width, const metal::float2x2 pixel = metal::float2x2(1.0F)) -> Dual<2> {
    const float band = metal::min(width, pitch);
    const float2 steps = coordinate.slope * pixel;
    const Dual<2> span(metal::abs(steps.x) + metal::abs(steps.y), coordinate.curvature * (pixel * metal::sign(steps)));
    const Dual<2> local = coordinate - metal::rint(coordinate.value / pitch) * pitch;
    const auto measured = [&](const Dual<2> end) {
        const Dual<2> place = local + end + 0.5F * band;
        const float repeat = metal::floor(place.value / pitch);
        return band * repeat + min(place - repeat * pitch, band);
    };
    return span.value > 0x1p-12F * pitch ? saturate((measured(0.5F * span) - measured(-0.5F * span)) / span) : Dual<2>(float(metal::abs(local.value) < 0.5F * band));
}

static inline auto straight_guide(const Surface_location at, const float angle) -> Strand_guide {
    const float2 heading = bearing(angle);
    return {plane_axis(at, heading), plane_axis(at, float2(-heading.y, heading.x)), false};
}

static inline auto round_guide(const Surface_location at, const float2 center) -> Strand_guide {
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F)) - center.x;
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F)) - center.y;
    const float squared = x.value * x.value + y.value * y.value;
    return {squared > 0.0F ? turn(x, y) : Dual<2>(), length(x, y), true};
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

static inline auto hidden(const float3 spread) -> Dual<2> { return {0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, metal::float2x2(spread.x, spread.z, spread.z, spread.y)}; }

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

template <uint32_t Candidates, typename Sample, bool Round, typename Finish>
[[gnu::always_inline]] inline auto material_strands::drawn(const Strand_guide guide, const Finish finish) const -> Sample {
    const bool closed = Round && guide.closed;
    const auto populated = [&]() __attribute__((always_inline)) -> Sample {
        constexpr float finest = 0x1p-6F;
        constexpr float sparing = 0.8F;
        constexpr float squared_fullness = 13.0F / 35.0F;
        constexpr float bundle_span = 2.5F;
        constexpr uint most_families = Candidates / 16U < uint(material_strand_directions) ? Candidates / 16U : uint(material_strand_directions);
        const float shoulder = Strand_section::conserving * displaced;
        const Strand_section section{shoulder, shoulder * asymmetry};
        const float2 whole = section.whole();
        const float2 center = section.bias * float2(-1.0F / 24.0F, (1.0F + 2.0F * shoulder) / 15.0F);
        const float2 start_edge = center - 0.5F * whole;
        const float2 end_edge = center + 0.5F * whole;
        const metal::float2x2 metric = guide.metric();
        const auto footprint = guide.footprint();
        const float pixel = footprint[0].value;

        const float longest = length * metal::exp2(length_spread);
        const float widest = width * metal::exp2(width_spread);
        const float ending = metal::max(taper, FLT_EPSILON);
        const auto reaches = [&](const float gap, const float step, const float half_width, const float steep, const float bend, const float rate) {
            const float distance = gap - 0.5F * step * half_width * metal::abs(bend);
            const float margin = half_width * (1.0F + 0.5F * finest + 0.75F * rate) + 0.5F * step;
            return distance <= 0.0F || distance * distance <= margin * margin * (1.0F + steep * steep);
        };
        const float curvature_limit = metal::abs(curvature) + curvature_spread;
        const float steepest = 0.5F * curvature_limit * longest;
        const float slant_limit = metal::length(float2(1.0F, steepest));
        const float close = 0.5F * widest * slant_limit + 0.25F * steepest * longest;
        const auto reached_by = [&](const float deviation) { return close + 0.5F * longest * metal::sin(metal::min(deviation, M_PI_2_F)); };
        const float fan = orientation_spread + (closed ? metal::abs(orientation) + 0.5F * crossing : 0.0F);
        const float mean_width = bounded_moment(width_spread);
        const float crowded = density * metal::exp2(length_spread + density_spread) / (bounded_moment(length_spread) * width * mean_width * (1.0F - 0.5F * taper));
        const float richest = 1.0F / bounded_moment(density_spread);
        const uint sides = crossing > 0.0F ? 2U : 1U;
        const uint directions = closed ? 1U : metal::clamp(Steps<most_families>(metal::ceil(2.0F * metal::sqrt(crowded * (reached_by(fan) - close)))).count, 1U, most_families / sides);
        const uint families = sides * directions;

        const float alignment = safe_div(metal::sin(orientation_spread), orientation_spread, 1.0F);
        const float2 turned = bearing(2.0F * orientation) * (alignment * alignment * metal::cos(crossing));
        const float cutting = metal::rsqrt(metal::max(section.shoulder, 1.0F));
        const float met = density * (1.0F - sparing * 2.0F * cutting * (1.0F - cutting));
        const float shown = metal::mix(1.0F, exprel(-met), effaced);
        const float aspect = depth / width;
        const float power = density * shown * whole.y * bounded_moment(2.0F * depth_spread - width_spread) / mean_width * (aspect * aspect);
        const float3 lie = power * float3(1.0F - turned.x, 1.0F + turned.x, -turned.y);
        const float raised =
            density * metal::sqrt(shown) * depth * (0.5F * whole.x) * bounded_moment(depth_spread + width_spread) / mean_width * (1.0F - (1.0F - squared_fullness) * taper) / (1.0F - 0.5F * taper);
        const auto outer = [](const float2 a, const float2 b) { return float3(a * b, 0.5F * (a.x * b.y + a.y * b.x)); };
        const float3 spread_mean = lie.x * outer(metric[0], metric[0]) + lie.y * outer(metric[1], metric[1]) + 2.0F * lie.z * outer(metric[0], metric[1]);

        struct Family {
            uint count;
            uint key;
            uint parity;
            float lean;
            float bundle_step;
            float beyond;
            float lowest;
            float2 rank;
            float2 arc;
            float across;
            float position;
            float base;
            metal::float2x2 axes;
        };

        struct Laid {
            Sample sum;
            int bundle = 0;
            float2 odds = 1.0F;
        };

        const float shortest = longest * metal::fast::exp2(-2.0F * length_spread);
        const float farthest = reached_by(closed ? fan : orientation_spread * metal::rsqrt(float(directions)));
        const float support = metal::max(longest, (density_spread > 0.0F ? bundle_span : 2.0F) * farthest);
        const Dual<2> visible = noise_visibility(footprint[1] / support);
        const float pitch = width * mean_width * (1.0F - 0.5F * taper) / density;
        const float resolution = metal::min(support, metal::max(widest, pitch));
        const float requested = float(families) / crowded;
        constexpr uint visits = Candidates / 2U;
        const float capacity = float(visits - families) / float(families) - 2.0F;
        const float room = metal::max(2.0F * resolution, capacity * requested - 2.0F * farthest);
        const float spacing = metal::max(requested, (2.0F * farthest + 2.0F * resolution) / capacity);
        const Dual<2> detail = max(1.0F, footprint[1] / resolution);
        const Dual<2> demand = max(detail, 2.0F * footprint[0] / room);
        const Dual<2> doubling = log(demand) * M_LOG2E_F;
        const float octave = metal::floor(doubling.value);
        const float stride = metal::exp2(octave);
        const Dual<2> blend = 0.25F * smoothstep(0.0F, 1.0F, doubling - octave);
        const Dual<2> amplitude = visible * (metal::sqrt(stride) * sqrt(detail / demand));
        const Dual<2> average = amplitude * cospi(blend);
        const Dual<2> contrast = amplitude * cospi(0.5F - blend);
        const Dual<2> retained = average + contrast;
        const Dual<2> fading = average - contrast;
        const float priority = visible.value * safe_div(fading.value, retained.value);
        const Dual<2> left = saturate(1.0F - average * (requested / spacing / stride));
        const float edge = 0.5F * widest * (1.0F + 0.5F * finest + 0.75F * metal::max(1.0F, 2.0F * pixel / shortest)) + 0.5F * pixel;
        const float margin = edge * slant_limit + 0.25F * pixel * widest * curvature_limit;

        const auto family = [&](const uint own) __attribute__((always_inline)) -> Family {
            const uint3 key = pcg(uint3(seed, own, as_type<uint>(1.0F)));
            const float side = (float(own & 1U) - 0.5F) * crossing;
            const float3 rank = (float(own >> (sides - 1U)) + float3(0.0F, 0.5F, 1.0F)) / float(directions);
            const float3 bin = orientation_spread * triangular_quantile(rank);
            const float2 arc = bearing(metal::min(M_PI_2_F, metal::max(bin.y - bin.x, bin.z - bin.y)));
            const float reach = closed ? farthest : close + 0.5F * longest * arc.y;
            const float beyond = reach + 0.5F * pixel;
            const auto axes = rotation(closed ? 0.0F : orientation + side + bin.y);
            const float2 lattice = float2(guide.along.value, guide.across.value) * axes;
            const float phase = metal::fmod(float(key.y >> 9U), 2.0F * stride);
            const float first = metal::ceil(((lattice.y - beyond) / spacing - 1.0F - phase) / stride);
            const float lowest = phase + stride * first;
            const uint rows = Steps<visits>(metal::floor(((lattice.y + beyond) / spacing - lowest) / stride) + 1.0F).count;
            const float position = closed ? lattice.x : lattice.x / longest;
            return {
                rows,
                key.x,
                uint(first - 2.0F * metal::floor(0.5F * first)),
                closed ? orientation + side : -bin.y,
                spacing / (bundle_span * reach),
                beyond,
                lowest,
                rank.xz,
                arc,
                lattice.y,
                position,
                metal::floor(position - 0.5F),
                axes
            };
        };
        const auto richness = [&](const uint key, const int column, const int bundle) {
            const float draw = unit_draws(pcg(uint3(as_type<uint2>(int2(column, bundle)), ~key))).x;
            return metal::fast::exp2(density_spread * (triangular_quantile(draw) - 1.0F)) * richest;
        };
        const auto visited = [&](const Family among, const uint row, const Laid laid) __attribute__((always_inline)) -> Laid {
            const float line = among.lowest + stride * float(row);
            const float circuit = math_tau * (line + 0.5F) * spacing;
            const float sites = closed ? metal::max(1.0F, metal::ceil(circuit / longest)) : 1.0F;
            const float position = among.position * sites;
            const float2 site = (closed ? metal::floor(position - 0.5F) : among.base) + float2(0.0F, 1.0F);
            const int2 columns = int2(closed ? site - sites * metal::floor(site / sites) : site);
            const int bundle = density_spread > 0.0F ? int(metal::floor((line + 0.5F) * among.bundle_step)) : 0;
            const auto bundled = [&] { return float2(richness(among.key, columns.x, bundle), richness(among.key, columns.y, bundle)); };
            const float2 odds = density_spread > 0.0F && (closed || row == 0U || bundle != laid.bundle) ? bundled() : laid.odds;
            const auto column_words = [&](const int column) { return pcg(uint4(as_type<uint2>(int2(column, int(line))), among.key, 0U)); };
            const uint4 left_column = column_words(columns.x);
            const uint4 right_column = column_words(columns.y);
            const uint2 along(left_column.x, right_column.x);
            const float2 chance = unit_draws(along & 0xFFFF0000U);
            const float2 shifts = position - site - unit_draws(along << 16U);
            const float2 rows = line + unit_draws(uint2(left_column.y, right_column.y) << 16U);
            const float2 drops = among.across - rows * spacing;
            const float2 dx = metal::abs(shifts * longest);
            const float2 dy = metal::abs(drops);
            const float2 lengthwise = dx * among.arc.x - dy * among.arc.y;
            const float2 sideways = dy * among.arc.x - dx * among.arc.y;
            const auto reachable = [&] {
                const float2 reach = metal::min(0.5F * longest, dx + dy * among.arc.y);
                const float2 bend = metal::max(curvature_spread + metal::sign(drops) * curvature, 0.0F);
                return lengthwise < 0.5F * longest && sideways - 0.5F * bend * reach * reach <= margin;
            };
            const bool2 distinct = closed ? bool2(line >= 0.0F, line >= 0.0F && sites > 1.0F) : reachable();
            const bool2 hit = distinct && chance < odds && dy < among.beyond;
            const auto candidate = [&](const uint index, const Sample sum) __attribute__((always_inline)) -> Sample {
                const uint choice = index + uint(!hit.x);
                const uint4 words = choice == 0U ? left_column : right_column;
                const auto draws = paired_draws(words);
                const float4 first = draws[0];
                const float4 second = draws[1];
                const float drop = drops[choice];
                const float shift = shifts[choice];

                const auto strand = [&](const float half_length, const float bent) __attribute__((always_inline)) -> Sample {
                    const float lean = orientation_spread * triangular_quantile(metal::mix(among.rank.x, among.rank.y, second.y)) + among.lean;
                    const float apart = closed ? shift - sites * metal::round(shift / sites) : 0.0F;
                    const float turn = closed ? math_tau * apart / sites : 0.0F;
                    const auto heading = rotation(float2(metal::fast::cos(lean), metal::fast::sin(lean)));
                    const float2 local = float2(closed ? turn * guide.across.value : shift * longest, drop) * heading;
                    const bool wrapped = closed && 2.0F * metal::abs(apart) > metal::abs(local.x) / half_length;
                    const float run = wrapped ? 2.0F * apart : local.x / half_length;
                    const float size = triangular_quantile(first.w);
                    const float width_scale = width_spread > 0.0F ? metal::fast::exp2(width_spread * size) : 1.0F;
                    const float half_width = 0.5F * width * width_scale;
                    const auto nearby = [&] {
                        const float speed = pixel / half_length;
                        const float tilt = bent * local.x;
                        return speed > ending || reaches(metal::abs(local.y - 0.5F * tilt * local.x), pixel, half_width, tilt, bent, speed / ending);
                    };
                    const auto within = [&]() __attribute__((always_inline)) -> Sample {
                        const auto component = [&](const float2 axis) { return guide.along.without_unresolved_variance() * axis.x + guide.across.without_unresolved_variance() * axis.y; };
                        const Dual<2> linear = component(among.axes[0]);
                        const Dual<2> radial = component(among.axes[1]) - rows[choice] * spacing;
                        const Dual<2> angle(turn, math_tau * guide.along.slope, math_tau * guide.along.curvature);
                        const Dual<2> path = closed ? angle * guide.across.without_unresolved_variance() : Dual<2>(shift * longest, linear.slope, linear.curvature);
                        const Dual<2> x = path * heading[0].x + radial * heading[0].y;
                        const Dual<2> y = path * heading[1].x + radial * heading[1].y;
                        const Dual<2> travel = wrapped ? Dual<2>(run, 2.0F * sites * guide.along.slope, 2.0F * sites * guide.along.curvature) : x / half_length;
                        const float speed = metal::length_squared(travel.slope);
                        const Dual<2> closing = speed <= ending * ending ? Dual<2>(ending) : speed > 1.0F ? Dual<2>(1.0F) : sqrt(travel.slope_energy());
                        const Dual<2> fullness = 1.0F - metal::abs(travel.value) >= closing.value ? Dual<2>(1.0F) : smoothstep(0.0F, 1.0F, (1.0F - abs(travel)) / closing);
                        const Dual<2> gap = y - 0.5F * bent * squared(x);
                        const Dual<2> stretch = sqrt(1.0F + squared(bent * x));
                        const Dual<2> radius = half_width * max(fullness, finest) * stretch;
                        const float side = metal::copysign(1.0F, gap.value);
                        const float outside = 2.0F * (metal::abs(gap.value) - radius.value);
                        const bool touches = outside < finest * radius.value || outside * outside < metal::length_squared(gap.slope - side * radius.slope);

                        const auto cut = [&]() __attribute__((always_inline)) -> Sample {
                            struct Section {
                                Dual<2> height;
                                Dual<2> width;
                                float2 moments;
                            };

                            const Dual<2> at = outside < 0.0F ? gap / radius : Dual<2>(side);
                            const auto grade = gradient(gap) - gradient(radius) * at;
                            const Dual<2> span = max(sqrt(length_squared(grade)), finest * radius);
                            const Dual<2> fraction = radius / span;
                            const auto partial = [&]() __attribute__((always_inline)) -> Section {
                                const Dual<2> first_edge = gap - 0.5F * span;
                                const Dual<2> last_edge = gap + 0.5F * span;
                                const Dual<2> low = first_edge.value < -radius.value ? Dual<2>(-1.0F) : first_edge / radius;
                                const Dual<2> high = last_edge.value > radius.value ? Dual<2>(1.0F) : last_edge / radius;
                                const float4 lower = low.value == -1.0F ? float4(start_edge.x, 0.0F, start_edge.y, 0.0F) : section.integral(low.value);
                                const float4 upper = high.value == 1.0F ? float4(end_edge.x, 0.0F, end_edge.y, 0.0F) : section.integral(high.value);
                                return {high.mapped(upper.x, upper.y, upper.w) - low.mapped(lower.x, lower.y, lower.w), high - low, upper.yz - lower.yz};
                            };
                            const Section seen = 0.5F * span.value >= metal::abs(gap.value) + radius.value ? Section{whole.x, 2.0F, float2(0.0F, whole.y)} : partial();
                            const Dual<2> whole_ends = closing.value == taper ? Dual<2>(1.0F) : (1.0F - 0.5F * taper) / (1.0F - 0.5F * closing);
                            const float depth_scale = depth_spread == width_spread ? width_scale : metal::fast::exp2(depth_spread * size);
                            const Dual<2> rise = depth * depth_scale * fullness;
                            const Dual<2> share = whole_ends * fraction;
                            const float2 mean = seen.moments * fraction.value;
                            const bool alternate = ((among.parity + row) & 1U) != 0U;
                            const Dual<2> weight = alternate ? fading : retained;
                            const float lost = shown * weight.value * metal::max(mean.y / whole_ends.value - weight.value * mean.x * mean.x, 0.0F);
                            const float2 tilt = (rise.value * whole_ends.value / radius.value) * grade.value();
                            const auto sampled = [&]() __attribute__((always_inline)) -> Sample {
                                const Dual<2> height = rise * seen.height * share * weight;
                                const float3 spread = lost * outer(tilt, tilt);
                                if constexpr (metal::is_same_v<Sample, Tooled_relief>) {
                                    return {height, spread};
                                } else {
                                    const Dual<2> area = min(1.0F, weight * min(1.0F, share * seen.width));
                                    if constexpr (metal::is_same_v<Sample, Strand_contact>) {
                                        return {height, spread, 1.0F - area.value, area.slope};
                                    } else {
                                        const Dual<2> offset = gap / stretch;
                                        const Strand_texture texture = finish(offset, half_length * travel, 2.0F * half_width * fullness, words.x);
                                        return {
                                            height,
                                            spread,
                                            1.0F - area.value,
                                            float2(run, offset.value),
                                            metal::float2x2(travel.slope, offset.slope),
                                            second.w * (alternate ? priority : visible.value),
                                            words.x,
                                            area.slope,
                                            half_length,
                                            travel.curvature,
                                            offset.curvature,
                                            area * squared(1.0F - squared(travel)),
                                            Strand_texture{}.over(texture, area)
                                        };
                                    }
                                }
                            };
                            const Sample own = sampled();
                            const Dual<2> lesser = metal::abs(sum.height.value) < metal::abs(own.height.value) ? sum.height : own.height;
                            const bool alike = effaced > 0.0F && sum.height.value * own.height.value > 0.0F;
                            const Sample piled = sum + own;
                            return alike ? with<&Sample::height>(piled, piled.height - lesser * effaced) : piled;
                        };
                        return fullness.value > 0.0F && touches ? cut() : sum;
                    };
                    return metal::abs(run) < 1.0F && (closed || nearby()) ? within() : sum;
                };
                const float full_length = longest * metal::fast::exp2(length_spread * (triangular_quantile(first.z) - 1.0F));
                const float half_length = 0.5F * full_length;
                const float bent = curvature + curvature_spread * triangular_quantile(second.z);
                const auto passes = [&] {
                    const float extent = metal::min(half_length, dx[choice] + dy[choice] * among.arc.y);
                    const float steep = metal::abs(bent) * extent;
                    const float sag = drop * bent > 0.0F ? 0.5F * steep * extent : 0.0F;
                    return lengthwise[choice] < half_length && reaches(sideways[choice] - sag, pixel, 0.5F * widest, steep, bent, metal::max(1.0F, pixel / half_length));
                };
                const bool meets = closed ? chance[choice] * longest < odds[choice] * metal::max(full_length, circuit / sites) : passes();
                return meets ? strand(half_length, bent) : sum;
            };
            return {fold(Steps<2U>(uint(hit.x) + uint(hit.y)), laid.sum, candidate), bundle, odds};
        };
        const auto unresolved = [&]() -> Sample {
            const float3 spread = spread_mean * left.value;
            if constexpr (metal::is_same_v<Sample, Tooled_relief>) {
                return {0.0F, spread};
            } else {
                const Dual<2> clear = exp(-density * left);
                if constexpr (metal::is_same_v<Sample, Strand_contact>) {
                    return {0.0F, spread, clear.value, -clear.slope};
                } else {
                    return {.spread = spread, .clear = clear.value, .edge = -clear.slope, .loft = (8.0F / 15.0F) * (1.0F - clear)};
                }
            }
        };
        const Laid laid = fold_groups(Steps<visits>(), retained.value > 0.0F ? families : 0U, Laid{unresolved()}, family, visited);
        const Dual<2> height = laid.sum.height + raised * left;
        if constexpr (metal::is_same_v<Sample, Tooled_relief>) {
            return {height, laid.sum.spread};
        } else {
            const Dual<2> area = saturate(laid.sum.area());
            return with<&Sample::height, &Sample::clear, &Sample::edge>(laid.sum, height, 1.0F - area.value, area.slope);
        }
    };
    return active() ? populated() : Sample{};
}

[[gnu::always_inline]] inline auto material_strands::operator()(const Strand_guide guide) const -> Strand_sample { return drawn<material_strand_candidates>(guide); }

#endif
