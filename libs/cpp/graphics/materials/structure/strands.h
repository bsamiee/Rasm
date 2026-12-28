#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_strand_directions = 96, material_strand_visits = 160, material_strand_lines = 7 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_strands {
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
    float pitch PARAMETER(
        parameter_unit_meter, 0.0F, 100.0F, "Distance between the lines strands follow one another along, the density then the share of places that hold one, 0 for strands strewn at random")
        USUAL(0.0F, 0.05F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a line lies from its place over the pitch") USUAL(0.0F, 0.4F);
    float gap PARAMETER(parameter_unit_meter,
        0.0F,
        100.0F,
        "Least distance along a line from the end of one strand to the start of the next. Places stand one longest strand apart, so lengths that vary leave longer ones");
    float repeat PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance along the guide after which the strands return, as marks of a roll do, 0 for ones that never do") USUAL(0.0F, 2.5F);
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strand over which its ends narrow and shallow, blunt at 0 and a spindle at 1");
    float blunt PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Which end stays whole, the far one at 1, as where a dragged stone tears out, and the near one at -1. Both narrow alike at 0");
    float thinning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its width and depth a strand has lost by its far end, as a hair does toward its tip") USUAL(0.0F, 0.8F);
    float flat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its width a strand keeps level across its middle, 0 for a round back and 1 for square sides, as a notched blade leaves");
    float displaced PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matter under the middle line that stands in 2 shoulders beside it, 1 moving matter and removing none");
    float asymmetry PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bias of displaced matter toward one shoulder, 0 splitting it evenly");
    float effaced PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a strand lost where a deeper or higher one crosses it, 0 piling both up and 1 leaving the deeper alone, as a later cut does");
    float stiffness PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "How far a strand bridges those it lies on, showing none of their shape at 1 as straw does, and following it at 0 as a cut or wet pulp does");
    uint32_t seed SEED("Draw of the field");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return metal::min3(density, width, length) > 0.0F; }

    auto narrowed() const -> float { return taper * (1.0F - 0.5F * metal::abs(blunt)); }

    auto filling() const -> float { return (1.0F - 0.5F * narrowed()) * (1.0F - 0.5F * thinning); }

    auto thinned(const Dual<2> travel) const -> Dual<2> { return 1.0F - (0.5F * thinning) * (1.0F + travel); }

    template <uint Visits = material_strand_visits>
    auto relief(const Strand_guide guide) const -> Dual<2>;

    template <uint Visits = material_strand_visits>
    auto contact(const Strand_guide guide) const -> struct Strand_contact;

    template <uint Visits = material_strand_visits, typename Finish = struct Smooth_strand>
    auto sampled(const Strand_guide guide, const Finish finish = {}) const -> struct Strand_sample;

    template <typename Finish = struct Smooth_strand>
    auto placed(const Strand_guide middle, const uint key, const Dual<2> breadth = 1.0F, const Finish finish = {}) const -> struct Strand_sample;

    auto bend(const metal::float2x4 draws) const -> float { return curvature + curvature_spread * triangular_quantile(draws[1].z); }

    auto chord(const Dual<2> path, const Dual<2> beside, const float2 lean, const float half_length, const float bent, const float size, const uint key) const -> struct Strand_chord;

    template <typename Sample, typename Finish>
    auto met(const struct Strand_chord chord, const struct Strand_shape shape, const struct Strand_weight weight, const Sample sum, const Finish finish) const -> Sample;

    template <typename Sample, typename Finish>
    auto paced(const Strand_guide guide, const Finish finish) const -> Sample;

    template <uint Visits, typename Sample, typename Finish>
    auto strewn(const Strand_guide guide, const Finish finish) const -> Sample;

    template <uint Visits, typename Sample, typename Finish>
    auto gathered(const Strand_guide guide, const Finish finish) const -> Sample;

    auto mean(const Strand_guide guide, const struct Strand_shape shape, const float covering, const float shown) const -> struct Strand_mean;
#endif
} material_strands;

#ifdef __METAL_VERSION__

struct Strand_contact {
    Dual<2> height;
    float clear = 1.0F;
    float2 edge = 0.0F;

    auto coverage() const -> float { return 1.0F - clear; }

    auto area() const -> Dual<2> { return {coverage(), edge}; }

    friend auto operator+(const Strand_contact below, const Strand_contact above) -> Strand_contact {
        return {.height = below.height + above.height, .clear = below.clear * above.clear, .edge = below.edge * above.clear + above.edge * below.clear};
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
        return with<&Strand_sample::height, &Strand_sample::clear, &Strand_sample::edge, &Strand_sample::loft, &Strand_sample::texture>(
            front, below.height + above.height, below.clear * above.clear, below.edge * above.clear + above.edge * below.clear, front.loft + open * back.loft, front.texture.over(back.texture, open));
    }
};

struct Strand_section {
    static constexpr constant float conserving = 7.0F;
    static constexpr constant float finest_side = 0x1p-6F;

    float shoulder;
    float bias;
    float flat = 0.0F;

    static auto of(const float displaced, const float asymmetry, const float wanted) -> Strand_section {
        const float held = metal::min(wanted, 1.0F - finest_side);
        const float shoulder = conserving * displaced * (1.0F + 1.875F * held / (1.0F - held));
        return {shoulder, shoulder * asymmetry, held};
    }

    auto beyond(const float t) const -> float { return metal::copysign(metal::max(metal::abs(t) - flat, 0.0F) / (1.0F - flat), t); }

    auto rise_beyond(const float t) const -> float {
        const float s = t * t;
        const float symmetrical = t * (1.0F - s * ((2.0F + shoulder) / 3.0F - s * ((1.0F + 2.0F * shoulder) / 5.0F - s * shoulder / 7.0F)));
        return symmetrical - bias * s * s * (1.0F / 4.0F - s * (1.0F / 3.0F - s / 8.0F));
    }

    auto level_beyond(const float t) const -> float {
        const float s = 1.0F - t * t;
        return s * s * (1.0F - (shoulder + bias * t) * t * t);
    }

    auto slope_beyond(const float t) const -> float {
        const float s = t * t;
        return (1.0F - s) * (-2.0F * t * (2.0F + shoulder - 3.0F * shoulder * s) - bias * s * (3.0F - 7.0F * s));
    }

    auto power_beyond(const float t) const -> float {
        const float s = t * t;
        const float3 a(-2.0F * (2.0F + shoulder), 4.0F * (1.0F + 2.0F * shoulder), -6.0F * shoulder);
        const float symmetrical = t * s * (a.x * a.x / 3.0F + s * (2.0F * a.x * a.y / 5.0F + s * ((a.y * a.y + 2.0F * a.x * a.z) / 7.0F + s * (2.0F * a.y * a.z / 9.0F + s * a.z * a.z / 11.0F))));
        const float cross =
            1.5F * a.x + s * ((-10.0F * a.x + 3.0F * a.y) / 3.0F + s * ((7.0F * a.x - 10.0F * a.y + 3.0F * a.z) / 4.0F + s * ((7.0F * a.y - 10.0F * a.z) / 5.0F + s * (7.0F * a.z / 6.0F))));
        const float asymmetric = 9.0F / 5.0F + s * (-60.0F / 7.0F + s * (142.0F / 9.0F + s * (-140.0F / 11.0F + s * (49.0F / 13.0F))));
        return symmetrical + bias * s * s * (bias * t * asymmetric - cross);
    }

    auto integral(const float t) const -> float4 {
        const float side = 1.0F - flat;
        const float u = beyond(t);
        return float4(metal::clamp(t, -flat, flat) + side * rise_beyond(u), level_beyond(u), power_beyond(u) / side, slope_beyond(u) / side);
    }

    auto whole() const -> float2 {
        const float2 sides = float2((16.0F / 15.0F) * (1.0F - shoulder / conserving), (256.0F / 105.0F) * (1.0F + shoulder * shoulder / 11.0F + (17.0F / 429.0F) * bias * bias));
        return float2(2.0F * flat + (1.0F - flat) * sides.x, sides.y / (1.0F - flat));
    }

    auto height_power() const -> float {
        const float sides = (256.0F / 315.0F) * (1.0F - shoulder * (2.0F / 11.0F - shoulder * (3.0F / 143.0F)) + bias * bias / 143.0F);
        return metal::mix(sides, 2.0F, flat);
    }

    auto center() const -> float2 { return bias * float2((1.0F - flat) / -24.0F, (1.0F + 2.0F * shoulder) / (15.0F * (1.0F - flat))); }

    auto crossing() const -> float { return flat + (1.0F - flat) * metal::rsqrt(metal::max(shoulder, 1.0F)); }
};

struct Strand_shape {
    Strand_section section;
    float2 whole;
    float2 start;
    float2 end;
    float reach MEANING("Mean square of its height over that of its slope, in half widths");

    static auto of(const material_strands strands) -> Strand_shape {
        const Strand_section section = Strand_section::of(strands.displaced, strands.asymmetry, strands.flat);
        const float2 whole = section.whole();
        const float2 center = section.center();
        return {section, whole, center - 0.5F * whole, center + 0.5F * whole, section.height_power() / whole.y};
    }
};

struct Strand_chord {
    Dual<2> along MEANING("Meters from the middle of the strand, along the line between its ends");
    Dual<2> across;
    Dual<2> travel MEANING("From -1 at its near end to 1 at its far one");
    float half_length;
    float bent;
    float size MEANING("Draw of its width and depth, from -1 to 1");
    uint key;
    Dual<2> breadth MEANING("Width and depth here over those of the whole strand") = 1.0F;
};

struct Strand_sway {
    static constexpr constant float steepness MEANING("Deviation of its slope over that of its value") = 1.9097F;
    static constexpr constant float deviation = 0.51106F;

    float4 value MEANING("Strays that change along a strand, each with a deviation of 1");
    float4 slope;
    float4 bend;

    static auto drawn(const uint key, const float at, const int cells = 0, const uint stream = 0U) -> Strand_sway {
        const float whole = metal::floor(at);
        const float local = at - whole;
        const auto draw = [&](const int corner) { return (2.0F * unit_draws(key, as_type<uint>(wrapped_index(int(whole) + corner, cells)), stream, 1U) - 1.0F) / deviation; };
        const float4 first = draw(0);
        const float4 rise = draw(1) - first;
        const float rest = local * (1.0F - local);
        return {first + rise * smootherstep(local), rise * (30.0F * rest * rest), rise * (60.0F * rest * (1.0F - 2.0F * local))};
    }

    auto at(const float, const uint lane) const -> float { return value[lane]; }

    auto at(const Dual<2> distance, const uint lane) const -> Dual<2> { return distance.mapped(value[lane], slope[lane], bend[lane]); }
};

struct Strand_weight {
    Dual<2> seen = 1.0F;
    float shown MEANING("Share of its depth that later strands leave") = 1.0F;
    float order MEANING("The highest lies in front") = 1.0F;
};

struct Strand_mean {
    Dual<2> hidden MEANING("Height and slopes of strands no pixel tells apart, about their mean");
    float raised;
};

struct Crease_profile {
    float width;
    float repeat = 0.0F;

    auto feature() const -> float { return 1.0F; }

    auto integral(const float t) const -> float4 {
        const float x = metal::clamp(t, -1.0F, 1.0F);
        const float s = x * x;
        const float4 section = Strand_section{}.integral(x);
        const float energy = x * (1.0F + s * (-4.0F / 3.0F + s * (6.0F / 5.0F + s * (-4.0F / 7.0F + s / 9.0F))));
        return float4(section.x, energy, section.y, section.w);
    }

    auto steepness(const float x) const -> float { return Strand_section{}.integral(metal::clamp(x, -1.0F, 1.0F)).z; }

    auto bend(const float x) const -> float { return metal::abs(x) < 1.0F ? 12.0F * x * x - 4.0F : 0.0F; }

    auto operator()(const Dual<2> across) const -> Dual<2> {
        const float radius = repeat > 0.0F ? metal::min(width, 0.5F * repeat) : width;
        const float period = safe_div(repeat, radius);
        return radius > 0.0F ? Repeated<Profile<Crease_profile>>{{*this}, period, -0.5F * period}(across / radius) : Dual<2>();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POPULATIONS]

static inline auto paired_draws(const uint4 words) -> metal::float2x4 { return {unit_draws(words << 16U), unit_draws(words & 0xFFFF0000U)}; }

static inline auto bounded_moment(const float octaves) -> float {
    const float reach = 0.5F * M_LN2_F * octaves;
    const float ratio = metal::abs(reach) > FLT_EPSILON ? metal::sinh(reach) / reach : 1.0F;
    return ratio * ratio;
}

static inline auto empty_strands() -> Strand_sample { return {}; }

// --- [UNRESOLVED_SLOPES]

static inline auto hidden(const float3 slopes) -> Dual<2> { return {0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, metal::float2x2(slopes.x, slopes.z, slopes.z, slopes.y)}; }

MEANING("Widens each highlight by the slopes in meters hidden under it, the coat by all of them and the body where it is bare") [[gnu::always_inline]] static inline auto widened(
    const metal_surface_properties surface, const metal::float2x2 slopes) -> metal_surface_properties {
    const float power = slopes[0].x + slopes[1].y;
    const float2 leaning(slopes[0].x - slopes[1].y, slopes[0].y + slopes[1].x);
    const auto resolved = [&](const float roughness, const float2 moment, const float met) {
        return material_highlight_resolved(material_highlight{roughness, packed_float2(moment)}, met * power, packed_float2(met * leaning));
    };
    const float bare = 1.0F - surface.coat.a;
    const material_highlight core = resolved(surface.roughness, surface.anisotropy, bare);
    const material_highlight broad = resolved(surface.haze_roughness, surface.haze_anisotropy, bare);
    const material_highlight coat = resolved(surface.coat_roughness, surface.coat_anisotropy, 1.0F);
    return with<&metal_surface_properties::roughness,
        &metal_surface_properties::anisotropy,
        &metal_surface_properties::haze_roughness,
        &metal_surface_properties::haze_anisotropy,
        &metal_surface_properties::coat_roughness,
        &metal_surface_properties::coat_anisotropy>(surface, core.roughness, float2(core.moment), broad.roughness, float2(broad.moment), coat.roughness, float2(coat.moment));
}

// --- [ONE_STRAND]

static inline auto rested_on(const Dual<2> strand, const Dual<2> ground, const float clear, const float stiffness) -> Dual<2> {
    const Dual<2> shown = strand + ground * metal::mix(1.0F, clear, stiffness);
    return with<&Dual<2>::value>(shown, strand.value + ground.value);
}

[[gnu::always_inline]] inline auto material_strands::chord(
    const Dual<2> path, const Dual<2> beside, const float2 lean, const float half_length, const float bent, const float size, const uint key) const -> Strand_chord {
    const Dual<2> along = path * lean.x + beside * lean.y;
    const Dual<2> travel = along / half_length;
    return {along, beside * lean.x - path * lean.y, travel, half_length, bent, size, key, thinned(travel)};
}

template <typename Sample, typename Finish>
[[gnu::always_inline]] inline auto material_strands::met(const Strand_chord chord, const Strand_shape shape, const Strand_weight weight, const Sample sum, const Finish finish) const -> Sample {
    constexpr float finest = 0x1p-6F;
    const auto outer = [](const float2 a, const float2 b) { return Dual<2>::outer(a, b); };
    const float width_scale = width_spread > 0.0F ? metal::fast::exp2(width_spread * chord.size) : 1.0F;
    const float half_width = 0.5F * width * width_scale;
    const float ending = metal::max(taper * (1.0F - metal::saturate(blunt * metal::sign(chord.travel.value))), FLT_EPSILON);
    const Dual<2> travel = chord.travel;
    const float speed = metal::length_squared(travel.slope);
    const Dual<2> closing = speed <= ending * ending ? Dual<2>(ending) : speed > 1.0F ? Dual<2>(1.0F) : sqrt(travel.slope_energy());
    const Dual<2> fullness = 1.0F - metal::abs(travel.value) >= closing.value ? Dual<2>(1.0F) : smoothstep(0.0F, 1.0F, (1.0F - abs(travel)) / closing);
    const Dual<2> beside = chord.across - 0.5F * chord.bent * squared(chord.along);
    const Dual<2> stretch = sqrt(1.0F + squared(chord.bent * chord.along));
    const Dual<2> breadth = half_width * chord.breadth * fullness;
    const Dual<2> radius = max(breadth, half_width * finest) * stretch;
    const float side = metal::copysign(1.0F, beside.value);
    const float outside = 2.0F * (metal::abs(beside.value) - radius.value);
    const bool touches = outside < finest * radius.value || outside * outside < metal::length_squared(beside.slope - side * radius.slope);

    const auto cut = [&]() __attribute__((always_inline)) -> Sample {
        struct Section {
            Dual<2> height;
            Dual<2> width;
            float2 moments;
        };

        const Dual<2> at = outside < 0.0F ? beside / radius : Dual<2>(side);
        const auto grade = gradient(beside) - gradient(radius) * at;
        const Dual<2> span = max(sqrt(length_squared(grade)), finest * radius);
        const Dual<2> fraction = radius / span;
        const auto partial = [&]() __attribute__((always_inline)) -> Section {
            const Dual<2> first_edge = beside - 0.5F * span;
            const Dual<2> last_edge = beside + 0.5F * span;
            const Dual<2> low = first_edge.value < -radius.value ? Dual<2>(-1.0F) : first_edge / radius;
            const Dual<2> high = last_edge.value > radius.value ? Dual<2>(1.0F) : last_edge / radius;
            const float4 lower = low.value == -1.0F ? float4(shape.start.x, 0.0F, shape.start.y, 0.0F) : shape.section.integral(low.value);
            const float4 upper = high.value == 1.0F ? float4(shape.end.x, 0.0F, shape.end.y, 0.0F) : shape.section.integral(high.value);
            return {high.mapped(upper.x, upper.y, upper.w) - low.mapped(lower.x, lower.y, lower.w), high - low, upper.yz - lower.yz};
        };
        const Section seen = 0.5F * span.value >= metal::abs(beside.value) + radius.value ? Section{shape.whole.x, 2.0F, float2(0.0F, shape.whole.y)} : partial();
        const Dual<2> whole_ends = closing.value == ending ? Dual<2>(1.0F) : (1.0F - 0.5F * ending) / (1.0F - 0.5F * closing);
        const float depth_scale = depth_spread == width_spread ? width_scale : metal::fast::exp2(depth_spread * chord.size);
        const Dual<2> rise = depth * depth_scale * chord.breadth * fullness;
        const Dual<2> share = whole_ends * fraction;
        const float2 averages = seen.moments * fraction.value;
        const float lost = weight.shown * weight.seen.value * metal::max(averages.y / whole_ends.value - weight.seen.value * averages.x * averages.x, 0.0F);
        const float peak = rise.value * whole_ends.value;
        const float2 tilt = (peak / radius.value) * grade.value();
        const auto formed = [&]() __attribute__((always_inline)) -> Sample {
            const Dual<2> height = rise * seen.height * share * weight.seen + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), lost * shape.reach * peak * peak, lost * outer(tilt, tilt));
            const Dual<2> area = min(1.0F, weight.seen * min(1.0F, share * seen.width));
            if constexpr (metal::is_same_v<Sample, Strand_contact>) {
                return {.height = height, .clear = 1.0F - area.value, .edge = area.slope};
            } else {
                const Dual<2> offset = beside / stretch;
                const Strand_texture texture = finish(offset, chord.half_length * travel, 2.0F * breadth, chord.key);
                return {
                    height,
                    1.0F - area.value,
                    float2(travel.value, offset.value),
                    metal::float2x2(travel.slope, offset.slope),
                    weight.order,
                    chord.key,
                    area.slope,
                    chord.half_length,
                    travel.curvature,
                    offset.curvature,
                    area * squared(1.0F - squared(travel)),
                    Strand_texture{}.over(texture, area)
                };
            }
        };
        const Sample own = formed();
        const Dual<2> lesser = (metal::abs(sum.height.value) < metal::abs(own.height.value) ? sum.height : own.height).without_unresolved_variance();
        const bool alike = effaced > 0.0F && sum.height.value * own.height.value > 0.0F;
        const auto stacked = [&]() -> Sample {
            const Sample both = sum + own;
            if constexpr (metal::is_same_v<Sample, Strand_sample>) {
                const bool raised = own.order > sum.order;
                const Dual<2> rested = raised ? rested_on(own.height, sum.height, own.clear, stiffness) : rested_on(sum.height, own.height, sum.clear, stiffness);
                return with<&Sample::height>(both, rested);
            } else {
                return both;
            }
        };
        const Sample piled = stacked();
        return alike ? with<&Sample::height>(piled, piled.height - lesser * effaced) : piled;
    };
    return fullness.value > 0.0F && touches ? cut() : sum;
}

template <typename Finish>
[[gnu::always_inline]] inline auto material_strands::placed(const Strand_guide middle, const uint key, const Dual<2> breadth, const Finish finish) const -> Strand_sample {
    const auto draws = paired_draws(pcg(uint4(key, seed, 0U, 3U)));
    const float half_length = 0.5F * length * metal::exp2(length_spread * triangular_quantile(draws[0].z));
    const float2 lean = bearing(orientation + orientation_spread * triangular_quantile(draws[1].y));
    const Strand_chord whole = chord(middle.along, middle.across, lean, half_length, bend(draws), triangular_quantile(draws[0].w), key);
    const Strand_chord broad = with<&Strand_chord::breadth>(whole, breadth * whole.breadth);
    return active() && metal::abs(whole.travel.value) < 1.0F ? met(broad, Strand_shape::of(*this), Strand_weight{}, Strand_sample{}, finish) : Strand_sample{};
}

[[gnu::always_inline]] static inline auto forked(const Strand_sample first, const Strand_sample second, const float parting) -> Strand_sample {
    const bool raised = second.height.value > first.height.value;
    const Strand_sample front = raised ? second : first;
    const Strand_sample back = raised ? first : second;
    const Dual<2> apart = smoothstep(0.0F, metal::max(parting, FLT_MIN), abs(first.offset() - second.offset()));
    const Dual<2> reach = (0.5F * apart) * (first.height + second.height).without_unresolved_variance();
    const Dual<2> valley = (front.height - back.height).without_unresolved_variance();
    const Dual<2> web = valley.value < reach.value ? 0.25F * reach * squared(1.0F - valley / reach) : Dual<2>();
    const bool wider = first.clear < second.clear;
    const Strand_sample most = wider ? first : second;
    const Strand_sample least = wider ? second : first;
    const Dual<2> area = min(most.area() + least.area() * apart.value, 1.0F);
    const float bared = safe_div(area.value - most.coverage(), least.coverage());
    return with<&Strand_sample::height, &Strand_sample::clear, &Strand_sample::edge, &Strand_sample::loft>(
        front, front.height + web + back.height * bared, 1.0F - area.value, area.slope, max(first.loft, second.loft));
}

// --- [MANY_STRANDS]

[[gnu::always_inline]] inline auto material_strands::mean(const Strand_guide guide, const Strand_shape shape, const float covering, const float shown) const -> Strand_mean {
    constexpr float squared_fullness = 13.0F / 35.0F;
    const auto outer = [](const float2 a, const float2 b) { return Dual<2>::outer(a, b); };
    const metal::float2x2 metric = guide.metric();
    const float mean_width = bounded_moment(width_spread);
    const float alignment = safe_div(metal::sin(orientation_spread), orientation_spread, 1.0F);
    const float2 turned = bearing(2.0F * orientation) * (alignment * alignment * metal::cos(crossing));
    const float aspect = depth / width;
    const float fullness = (1.0F - (1.0F - squared_fullness) * narrowed()) * (1.0F - thinning * (1.0F - thinning / 3.0F)) / filling();
    const float bared = metal::mix(1.0F, exprel(-covering), stiffness);
    const float crowd = covering * shown * bared * shape.whole.y / mean_width;
    const float power = crowd * bounded_moment(2.0F * depth_spread - width_spread) * (aspect * aspect);
    const float3 lie = power * float3(1.0F - turned.x, 1.0F + turned.x, -turned.y);
    const auto slopes = lie.x * outer(metric[0], metric[0]) + lie.y * outer(metric[1], metric[1]) + lie.z * (outer(metric[0], metric[1]) + outer(metric[1], metric[0]));
    const float variance = 0.5F * crowd * shape.reach * bounded_moment(2.0F * depth_spread + width_spread) * fullness * (depth * depth);
    return {
        Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), variance, slopes),
        covering * metal::sqrt(shown) * depth * (0.5F * shape.whole.x) * bounded_moment(depth_spread + width_spread) / mean_width * fullness
    };
}

template <typename Sample>
static inline auto strand_ground(const Strand_mean blurred, const Dual<2> left, const Dual<2> clear) -> Sample {
    const Dual<2> height(0.0F, 0.0F, metal::float2x2(0.0F), blurred.hidden.variance * left.value, blurred.hidden.slope_covariance * left.value);
    if constexpr (metal::is_same_v<Sample, Strand_contact>) {
        return {.height = height, .clear = clear.value, .edge = -clear.slope};
    } else {
        return {.height = height, .clear = clear.value, .edge = -clear.slope, .loft = (8.0F / 15.0F) * (1.0F - clear)};
    }
}

template <typename Sample>
static inline auto strand_total(const Sample sum, const Dual<2> raised) -> Sample {
    const Dual<2> area = saturate(sum.area());
    return with<&Sample::height, &Sample::clear, &Sample::edge>(sum, sum.height + raised, 1.0F - area.value, area.slope);
}

// --- [STRANDS_AT_A_PITCH]

template <typename Sample, typename Finish>
[[gnu::always_inline]] inline auto material_strands::paced(const Strand_guide guide, const Finish finish) const -> Sample {
    constexpr float averaged = float(material_strand_lines) - 2.0F;
    const bool closed = guide.closed;
    const Strand_shape shape = Strand_shape::of(*this);
    const float longest = length * metal::exp2(length_spread);
    const float widest = width * metal::exp2(width_spread);
    const float least_stride = longest + gap;
    const uint ways = crossing > 0.0F ? 2U : 1U;
    const float share = metal::min(density, 1.0F);
    const float pixel = guide.footprint()[0].value;
    const float steepest = 0.5F * (metal::abs(curvature) + curvature_spread) * longest;
    const float fan = orientation_spread + (closed ? metal::abs(orientation) + 0.5F * crossing : 0.0F);
    const float swept = 0.5F * longest * metal::sin(metal::min(fan, M_PI_2_F)) + 0.25F * steepest * longest;
    const float reach = 0.5F * widest * metal::length(float2(1.0F, steepest)) + swept + 0.5F * (wander * pitch + pixel);
    const float covering = share * float(ways) * width * bounded_moment(width_spread) * length * bounded_moment(length_spread) * filling() / (pitch * least_stride);
    const Dual<2> seen = frequency_clamp(guide.footprint()[0] / (averaged * pitch));
    const Dual<2> left = 1.0F - seen;
    const Strand_mean blurred = mean(guide, shape, covering, 1.0F);

    const auto along_way = [&](const uint way, const Sample held) __attribute__((always_inline)) -> Sample {
        const float side = (float(way) - 0.5F * float(ways - 1U)) * crossing;
        const auto stated = rotation(closed ? 0.0F : orientation + side);
        const Repeating_lattice tile = guide.fitted(metal::float2x2(stated[0] * (repeat > 0.0F ? repeat : least_stride), stated[1] * pitch));
        const float run = metal::length(tile.cell[0]);
        const auto axes = closed ? stated : rotation(tile.cell[0] / run);
        const float2 step = closed ? float2(0.0F, pitch) : tile.cell[1] * axes;
        const int rows = tile.rows();
        const auto component = [&](const float2 axis) { return guide.along.without_unresolved_variance() * axis.x + guide.across.without_unresolved_variance() * axis.y; };
        const Dual<2> x = component(axes[0]);
        const Dual<2> y = component(axes[1]);
        const float first = metal::max(metal::ceil((y.value - reach) / step.y), metal::rint(y.value / step.y) - float(material_strand_lines / 2U));
        const auto met_on = [&](const uint index, const Sample sum) __attribute__((always_inline)) -> Sample {
            const float line = first + float(index);
            const int row = wrapped_index(int(line), rows);
            const float2 set = unit_draws(pcg(uint4(as_type<uint>(row), way, seed, 5U)).xy);
            const float offset = step.y * (line + wander * (set.x - 0.5F));
            const float circuit = closed ? math_tau * offset : repeat > 0.0F ? run : 0.0F;
            const float sites = circuit > 0.0F ? metal::max(metal::floor(circuit / least_stride), 1.0F) : 0.0F;
            const float stride = sites > 0.0F ? circuit / sites : run;
            const float position = (closed ? x.value * sites : (x.value - line * step.x) / stride) - set.y;
            const float site = metal::floor(position);
            const int2 place = sites > 0.0F ? int2(int(site - sites * metal::floor(site / sites)), row) : tile.wrapped(int2(int(site), int(line)));
            const uint4 words = pcg(uint4(as_type<uint2>(place), way, branch(seed, 1U)));
            const auto draws = paired_draws(words);
            const float fit = metal::min((stride - gap) / longest, 1.0F);
            const float half_length = 0.5F * fit * length * metal::exp2(length_spread * triangular_quantile(draws[0].z));
            const float shift = (position - site - 0.5F) * stride - (draws[0].x - 0.5F) * metal::max(stride - gap - 2.0F * half_length, 0.0F);
            const float2 lean = bearing((closed ? orientation + side : 0.0F) + orientation_spread * triangular_quantile(draws[1].y));
            const Dual<2> path = closed ? Dual<2>(shift / offset, math_tau * x.slope, math_tau * x.curvature) * y : Dual<2>(shift, x.slope, x.curvature);
            const Strand_chord own = chord(path, y - offset, lean, half_length, bend(draws), triangular_quantile(draws[0].w), words.x);
            const bool present = draws[1].x < share && fit > 0.0F && (!closed || offset > 0.0F) && metal::abs(own.travel.value) < 1.0F;
            return present ? met(own, shape, Strand_weight{.seen = seen, .order = draws[1].w * seen.value}, sum, finish) : sum;
        };
        return fold(Steps<material_strand_lines>(metal::floor((y.value + reach) / step.y) - first + 1.0F), held, met_on);
    };
    const Sample ground = strand_ground<Sample>(blurred, left, 1.0F - metal::min(covering, 1.0F) * left);
    return strand_total(seen.value > 0.0F ? fold(Steps<2U>(ways), ground, along_way) : ground, blurred.raised * left);
}

// --- [STREWN_STRANDS]

template <uint Visits, typename Sample, typename Finish>
[[gnu::always_inline]] inline auto material_strands::strewn(const Strand_guide guide, const Finish finish) const -> Sample {
    const bool circled = guide.closed;
    const bool looped = circled || repeat > 0.0F;
    const bool2 repeats = guide.repeats();
    const bool tiled = metal::any(repeats);
    const metal::float2x2 sides = tile_sides(guide.tile);
    const metal::float2x2 places = inverted(sides);
    const auto copy_of = [&](const float2 point) { return metal::select(float2(0.0F), metal::floor(places * point), repeats); };
    constexpr float finest = 0x1p-6F;
    constexpr float sparing = 0.8F;
    constexpr float bundle_span = 2.5F;
    constexpr uint most_families = Visits / 8U < uint(material_strand_directions) ? Visits / 8U : uint(material_strand_directions);
    const Strand_shape shape = Strand_shape::of(*this);
    const auto footprint = guide.footprint();
    const float pixel = footprint[0].value;

    const float longest = length * metal::exp2(length_spread);
    const float widest = width * metal::exp2(width_spread);
    const float ending = metal::max(taper * (1.0F - metal::abs(blunt)), FLT_EPSILON);
    const auto reaches = [&](const float apart, const float step, const float half_width, const float steep, const float bend, const float rate) {
        const float distance = apart - 0.5F * step * half_width * metal::abs(bend);
        const float margin = half_width * (1.0F + 0.5F * finest + 0.75F * rate) + 0.5F * step;
        return distance <= 0.0F || distance * distance <= margin * margin * (1.0F + steep * steep);
    };
    const float curvature_limit = metal::abs(curvature) + curvature_spread;
    const float steepest = 0.5F * curvature_limit * longest;
    const float slant_limit = metal::length(float2(1.0F, steepest));
    const float close = 0.5F * widest * slant_limit + 0.25F * steepest * longest;
    const auto reached_by = [&](const float deviation) { return close + 0.5F * longest * metal::sin(metal::min(deviation, M_PI_2_F)); };
    const float fan = orientation_spread + (looped ? metal::abs(orientation) + 0.5F * crossing : 0.0F);
    const float mean_width = bounded_moment(width_spread);
    const float crowded = density * metal::exp2(length_spread + density_spread) / (bounded_moment(length_spread) * width * mean_width * filling());
    const float richest = 1.0F / bounded_moment(density_spread);
    const uint ways = crossing > 0.0F ? 2U : 1U;
    const uint directions = looped ? 1U : metal::clamp(Steps<most_families>(metal::ceil(2.0F * metal::sqrt(crowded * (reached_by(fan) - close)))).count, 1U, most_families / ways);
    const uint families = ways * directions;

    const float cutting = shape.section.crossing();
    const float crossings = density * (1.0F - sparing * 2.0F * cutting * (1.0F - cutting));
    const float shown = metal::mix(1.0F, exprel(-crossings), effaced);
    const Strand_mean blurred = mean(guide, shape, density, shown);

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
    const float farthest = reached_by(looped ? fan : orientation_spread * metal::rsqrt(float(directions)));
    const float support = metal::max(longest, (density_spread > 0.0F ? bundle_span : 2.0F) * farthest);
    const Dual<2> visible = frequency_clamp(footprint[1] / support);
    const float resolution = metal::min(support, metal::max(widest, width * mean_width * filling() / density));
    const float requested = float(families) / crowded;
    const float capacity = float(Visits - families) / float(families) - 2.0F;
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
    const float2 here(guide.along.value, guide.across.value);
    const float around = 0.5F * longest + close + 0.5F * pixel;
    const float2 beside = tiled ? around * float2(metal::length(sides[1]), metal::length(sides[0])) / metal::abs(metal::determinant(sides)) : float2(0.0F);
    const float2 earliest = metal::select(float2(0.0F), metal::floor(places * here - beside), repeats);
    const uint2 seen = uint2(metal::select(float2(0.0F), metal::floor(places * here + beside), repeats) - earliest) + 1U;
    const uint copies = seen.x * seen.y;
    const auto spanned = [&](const float2 axis) {
        constexpr float unending = 0x1p20F;
        const float2 ends = axis * sides;
        const bool bounded = metal::all(repeats || metal::abs(ends) <= FLT_EPSILON * metal::length(sides[0]));
        const float2 low = metal::min(ends, 0.0F);
        const float2 high = metal::max(ends, 0.0F);
        return bounded ? float2(low.x + low.y, high.x + high.y) : float2(-unending, unending);
    };

    const auto family = [&](const uint group) __attribute__((always_inline)) -> Family {
        const uint own = group / copies;
        const uint copy = group % copies;
        const uint3 key = pcg(uint3(seed, own, as_type<uint>(1.0F)));
        const float side = (float(own & 1U) - 0.5F) * crossing;
        const float3 rank = (float(own >> (ways - 1U)) + float3(0.0F, 0.5F, 1.0F)) / float(directions);
        const float3 bin = orientation_spread * triangular_quantile(rank);
        const float2 arc = bearing(metal::min(M_PI_2_F, metal::max(bin.y - bin.x, bin.z - bin.y)));
        const float reach = looped ? farthest : close + 0.5F * longest * arc.y;
        const float beyond = reach + 0.5F * pixel;
        const auto axes = rotation(looped ? 0.0F : orientation + side + bin.y);
        const float2 lattice = (here - sides * (earliest + float2(copy % seen.x, copy / seen.x))) * axes;
        const float2 ahead = spanned(axes[0]);
        const float2 aside = spanned(axes[1]);
        const bool near = lattice.x + around > ahead.x && lattice.x - around < ahead.y;
        const float phase = metal::fmod(float(key.y >> 9U), 2.0F * stride);
        const float first = metal::ceil((metal::max(lattice.y - beyond, aside.x) / spacing - 1.0F - phase) / stride);
        const float lowest = phase + stride * first;
        const uint rows = near ? Steps<Visits>(metal::floor((metal::min(lattice.y + beyond, aside.y) / spacing - lowest) / stride) + 1.0F).count : 0U;
        const float position = circled ? lattice.x : lattice.x / (looped ? repeat : longest);
        return {
            rows,
            key.x,
            uint(first - 2.0F * metal::floor(0.5F * first)),
            looped ? orientation + side : -bin.y,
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
        const float circuit = circled ? math_tau * (line + 0.5F) * spacing : repeat;
        const float sites = looped ? metal::max(1.0F, metal::ceil(circuit / longest)) : 1.0F;
        const float position = among.position * sites;
        const float2 site = (looped ? metal::floor(position - 0.5F) : among.base) + float2(0.0F, 1.0F);
        const int2 columns = int2(looped ? site - sites * metal::floor(site / sites) : site);
        const int bundle = density_spread > 0.0F ? int(metal::floor((line + 0.5F) * among.bundle_step)) : 0;
        const auto bundled = [&] { return float2(richness(among.key, columns.x, bundle), richness(among.key, columns.y, bundle)); };
        const float2 odds = density_spread > 0.0F && (looped || row == 0U || bundle != laid.bundle) ? bundled() : laid.odds;
        const auto column_words = [&](const int column) { return pcg(uint4(as_type<uint2>(int2(column, int(line))), among.key, 0U)); };
        const uint4 left_column = column_words(columns.x);
        const uint4 right_column = column_words(columns.y);
        const uint2 along(left_column.x, right_column.x);
        const float2 chance = unit_draws(along & 0xFFFF0000U);
        const float2 within = unit_draws(along << 16U);
        const float2 ahead = position - site - within;
        const float2 round = looped ? sites * metal::round(ahead / sites) : float2(0.0F);
        const float2 shifts = ahead - round;
        const float unit = looped ? circuit / sites : longest;
        const float2 middles = (site + within + round) * unit;
        const float2 rows = line + unit_draws(uint2(left_column.y, right_column.y) << 16U);
        const float2 drops = among.across - rows * spacing;
        const auto kept = [&](const uint choice) { return metal::all(copy_of(among.axes * float2(middles[choice], rows[choice] * spacing)) == 0.0F); };
        const float2 dx = metal::abs(shifts * longest);
        const float2 dy = metal::abs(drops);
        const float2 lengthwise = dx * among.arc.x - dy * among.arc.y;
        const float2 sideways = dy * among.arc.x - dx * among.arc.y;
        const auto reachable = [&] {
            const float2 reach = metal::min(0.5F * longest, dx + dy * among.arc.y);
            const float2 bend = metal::max(curvature_spread + metal::sign(drops) * curvature, 0.0F);
            return lengthwise < 0.5F * longest && sideways - 0.5F * bend * reach * reach <= margin;
        };
        const bool wound = !circled || line >= 0.0F;
        const bool2 distinct = looped ? bool2(wound, wound && sites > 1.0F) : reachable();
        const bool2 homed = tiled ? bool2(kept(0U), kept(1U)) : bool2(true);
        const bool2 hit = distinct && homed && chance < odds && dy < among.beyond;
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
                const float turn = circled ? math_tau * shift / sites : 0.0F;
                const float distance = circled ? turn * guide.across.value : shift * unit;
                const float2 way(metal::fast::cos(lean), metal::fast::sin(lean));
                const float2 local = float2(distance, drop) * rotation(way);
                const bool wrapped = looped && 2.0F * metal::abs(shift) > metal::abs(local.x) / half_length;
                const float run = wrapped ? 2.0F * shift : local.x / half_length;
                const float size = triangular_quantile(first.w);
                const float half_width = 0.5F * width * (width_spread > 0.0F ? metal::fast::exp2(width_spread * size) : 1.0F);
                const auto nearby = [&] {
                    const float speed = pixel / half_length;
                    const float tilt = bent * local.x;
                    return speed > ending || reaches(metal::abs(local.y - 0.5F * tilt * local.x), pixel, half_width, tilt, bent, speed / ending);
                };
                const auto crossed = [&]() __attribute__((always_inline)) -> Sample {
                    const auto component = [&](const float2 axis) { return guide.along.without_unresolved_variance() * axis.x + guide.across.without_unresolved_variance() * axis.y; };
                    const Dual<2> linear = component(among.axes[0]);
                    const Dual<2> radial = with<&Dual<2>::value>(component(among.axes[1]), drop);
                    const Dual<2> angle(turn, math_tau * guide.along.slope, math_tau * guide.along.curvature);
                    const Dual<2> path = circled ? angle * guide.across.without_unresolved_variance() : Dual<2>(distance, linear.slope, linear.curvature);
                    const Strand_chord straight = chord(path, radial, way, half_length, bent, size, words.x);
                    const float turning = 2.0F * sites * (circled ? 1.0F : safe_div(1.0F, repeat));
                    const Dual<2> round(run, turning * linear.slope, turning * linear.curvature);
                    const bool alternate = ((among.parity + row) & 1U) != 0U;
                    const Strand_weight weight{alternate ? fading : retained, shown, second.w * (alternate ? priority : visible.value)};
                    return met(wrapped ? with<&Strand_chord::travel, &Strand_chord::breadth>(straight, round, thinned(round)) : straight, shape, weight, sum, finish);
                };
                return metal::abs(run) < 1.0F && (looped || nearby()) ? crossed() : sum;
            };
            const float full_length = longest * metal::fast::exp2(length_spread * (triangular_quantile(first.z) - 1.0F));
            const float half_length = 0.5F * full_length;
            const float bent = bend(draws);
            const auto passes = [&] {
                const float extent = metal::min(half_length, dx[choice] + dy[choice] * among.arc.y);
                const float steep = metal::abs(bent) * extent;
                const float sag = drop * bent > 0.0F ? 0.5F * steep * extent : 0.0F;
                return lengthwise[choice] < half_length && reaches(sideways[choice] - sag, pixel, 0.5F * widest, steep, bent, metal::max(1.0F, pixel / half_length));
            };
            const bool meets = looped ? chance[choice] * longest < odds[choice] * metal::max(full_length, circuit / sites) : passes();
            return meets ? strand(half_length, bent) : sum;
        };
        return {fold(Steps<2U>(uint(hit.x) + uint(hit.y)), laid.sum, candidate), bundle, odds};
    };
    const Sample ground = strand_ground<Sample>(blurred, left, exp(-density * left));
    const Laid laid = fold_groups(Steps<4U * Visits>(tiled ? 4U * Visits : Visits), retained.value > 0.0F ? families * copies : 0U, Laid{ground}, family, visited);
    return strand_total(laid.sum, blurred.raised * left);
}

// --- [SAMPLES]

template <uint Visits, typename Sample, typename Finish>
[[gnu::always_inline]] inline auto material_strands::gathered(const Strand_guide guide, const Finish finish) const -> Sample {
    const metal::float2x2 sides = tile_sides(guide.tile);
    const float2 widths = metal::select(float2(INFINITY), float2(metal::length(sides[0]), metal::length(sides[1])), guide.repeats());
    const auto cut = with<&material_strands::length>(*this, metal::min(length, metal::min(widths.x, widths.y) * metal::exp2(-length_spread)));
    const auto held = [&]() __attribute__((always_inline)) { return pitch > 0.0F ? paced<Sample>(guide, finish) : cut.template strewn<Visits, Sample>(guide, finish); };
    return active() ? held() : Sample{};
}

template <uint Visits>
[[gnu::always_inline]] inline auto material_strands::relief(const Strand_guide guide) const -> Dual<2> {
    return contact<Visits>(guide).height;
}

template <uint Visits>
[[gnu::always_inline]] inline auto material_strands::contact(const Strand_guide guide) const -> Strand_contact {
    return gathered<Visits, Strand_contact>(guide, Smooth_strand{});
}

template <uint Visits, typename Finish>
[[gnu::always_inline]] inline auto material_strands::sampled(const Strand_guide guide, const Finish finish) const -> Strand_sample {
    return gathered<Visits, Strand_sample>(guide, finish);
}

#endif
