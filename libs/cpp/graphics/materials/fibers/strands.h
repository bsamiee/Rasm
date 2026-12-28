#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_strand_grades = 7, material_strand_visits = 640, material_strand_lines = 7 };

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Strand_heading {
    float angle = 0.0F;
    float2 change MEANING("Change in heading in radians per meter along and across the guide") = 0.0F;
    bool directed = false;

    auto at(const float2 offset) const -> float { return angle - metal::dot(change, offset); }

    auto bend(const float2 way, const float length) const -> float { return directed ? metal::clamp(metal::dot(change, way) * length, -1.0F, 1.0F) / length : 0.0F; }
};

#endif

typedef struct SUBJECT(pattern) material_strands {
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Median length of a strand") USUAL(0.001F, 0.3F) PER_PIECE;
    float length_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the lengths reach either side of the median") PER_PIECE;
    float width PARAMETER(parameter_unit_meter, 0.000001F, 1.0F, "Median width of a strand, shoulders included") USUAL(0.00001F, 0.001F) PER_PIECE;
    float width_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the widths reach either side of the median") PER_PIECE;
    float depth PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Median rise of a strand's middle line, negative where a tool cut it") USUAL(-0.00001F, 0.0001F);
    float depth_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the depths reach, a wide strand being the deep one");
    float curvature PARAMETER(parameter_unit_per_meter, -10000.0F, 10000.0F, "Mean curvature of a strand against its guide") PER_PIECE;
    float curvature_spread PARAMETER(parameter_unit_per_meter, 0.0F, 10000.0F, "Farthest a strand's curvature departs from the mean") USUAL(0.0F, 200.0F) PER_PIECE;
    float curl PARAMETER(parameter_unit_radian, 0.0F, 3.14159F, "Extra turn drawn independently at either end, each half curving through at most half a turn") PER_PIECE;
    float orientation PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Mean angle between a strand and its guide, spiraling about a round one") PER_PIECE;
    float orientation_spread PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Farthest a strand's angle departs from the mean, every direction being equal at half a turn") PER_PIECE;
    float crossing PARAMETER(parameter_unit_radian, 0.0F, 1.5708F, "Angle between the 2 directions strands alternate between, 0 keeping one") PER_PIECE;
    float density PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Mean number of strands over a point, 0 for none") USUAL(0.01F, 4.0F) PER_PIECE;
    float density_spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Halvings and doublings the density reaches between bundles") PER_PIECE;
    float pitch PARAMETER(
        parameter_unit_meter, 0.0F, 100.0F, "Distance between the lines strands follow one another along, the density then the share of places that hold one, 0 for strands strewn at random")
        USUAL(0.0F, 0.05F) PER_PIECE;
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a line lies from its place over the pitch") USUAL(0.0F, 0.4F) PER_PIECE;
    float gap PARAMETER(parameter_unit_meter,
        0.0F,
        100.0F,
        "Least distance along a line from the end of one strand to the start of the next. Places stand one longest strand apart, so lengths that vary leave longer ones") PER_PIECE;
    float repeat PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance along the guide after which the strands return, as marks of a roll do, 0 for ones that never do") USUAL(0.0F, 2.5F) PER_PIECE;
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

    template <uint Visits = material_strand_visits>
    auto relief(const Strand_guide& guide) const -> Dual<2> {
        return sampled<Visits>(guide).height;
    }

    template <uint Visits = material_strand_visits, typename Finish = struct Strand_texture>
    auto sampled(const Strand_guide guide, const Finish finish = {}, const Strand_heading course = {}) const -> struct Strand_sample;

    template <typename Finish = struct Strand_texture>
    auto placed(const Strand_guide middle, const uint key, const Dual<2> breadth = 1.0F, const Finish finish = {}) const -> struct Strand_sample;

private:
    struct Chord;
    struct Shape;
    struct Weight;
    struct Lanes;

    auto longest() const -> float { return length * metal::exp2(length_spread); }

    auto widest() const -> float { return width * metal::exp2(width_spread); }

    auto ways() const -> uint { return crossing > 0.0F ? 2U : 1U; }

    auto narrowed() const -> float { return taper * (1.0F - 0.5F * metal::abs(blunt)); }

    auto filling() const -> float { return (1.0F - 0.5F * narrowed()) * (1.0F - 0.5F * thinning); }

    MEANING("Mean length and width, a tapered end counted for the matter in it") auto extent() const -> float2;

    auto thinned(const Dual<2> travel) const -> Dual<2> { return 1.0F - (0.5F * thinning) * (1.0F + travel); }

    auto bend(const metal::float2x4 draws) const -> float { return curvature + curvature_spread * triangular_quantile(draws[1].z); }

    auto chord(const Dual<2> path, const Dual<2> beside, const float2 lean, const float half_length, const float bent, const float size, const uint key) const -> Chord;

    auto laid(const struct Strand_sample upper, const struct Strand_sample lower) const -> struct Strand_sample;

    template <typename Finish>
    auto met(const Chord chord, const Shape shape, const Weight weight, const struct Strand_sample sum, const Finish finish) const -> struct Strand_sample;

    MEANING("The strands a search does not draw, which draws the widest searched of them as far as they are seen") auto undrawn(
        const Strand_guide guide, const Shape shape, const float shown, const Dual<2> seen, const float searched, const float rooted, const float turn) const -> struct Strand_sample;

    template <typename Finish>
    auto paced(const Strand_guide guide, const Finish finish, const Strand_heading course) const -> struct Strand_sample;

    MEANING("Sets of nearly one direction a search takes them in, and how wide it looks in each") auto lanes(const bool looped, const uint most, const bool directed) const -> Lanes;

    template <uint Visits, typename Finish>
    auto strewn(const Strand_guide guide, const Finish finish, const Strand_heading course) const -> struct Strand_sample;

    template <uint Visits, typename Finish>
    auto found(const Strand_guide guide, const Shape shape, const Lanes lanes, const Weight weight, const float searched, const struct Strand_sample beneath, const Finish finish) const
        -> struct Strand_sample;
#endif
} material_strands;

#ifdef __METAL_VERSION__

struct Strand_texture {
    Differential rise;
    float3 spread = 0.0F;
    float tone = 0.0F;
    float drift = 0.0F;

    MEANING("One texture all over a strand, given its place across, along, its breadth and its key as any finish is") [[gnu::always_inline]] auto operator()(
        const Dual<2>, const Dual<2>, const Dual<2>, const uint) const -> Strand_texture {
        return *this;
    }

    auto over(const Strand_texture back, const Dual<2> clear) const -> Strand_texture {
        return {rise.field() + clear * back.rise.field(), spread + clear.value * back.spread, tone + clear.value * back.tone, drift + clear.value * back.drift};
    }
};

struct Strand_sample {
    Dual<2> height = 0.0F;
    float clear = 1.0F;
    Dual<2> run MEANING("From -1 at the near end of the strand in front to 1 at its far one") = 0.0F;
    Dual<2> offset MEANING("Meters from its middle line") = 0.0F;
    float order = 0.0F;
    uint element = 0U;
    float2 edge = 0.0F;
    float half_length = 0.0F;
    Dual<2> loft = 0.0F;
    Strand_texture texture;

    auto coverage() const -> float { return 1.0F - clear; }

    auto area() const -> Dual<2> { return {coverage(), edge}; }

    auto direction(const Surface_location& at) const -> float2 {
        const float2 across = metric_relief(at, offset).slope;
        const float2 axis = safe_normalize(float2(across.y, -across.x));
        return metal::copysign(1.0F, metal::dot(axis, metric_relief(at, run).slope)) * axis;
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

struct material_strands::Shape {
    Strand_section section;
    float2 whole;
    float2 start;
    float2 end;
    float reach MEANING("Mean square of its height over that of its slope, in half widths");

    static auto of(const material_strands strands) -> Shape {
        const Strand_section section = Strand_section::of(strands.displaced, strands.asymmetry, strands.flat);
        const float2 whole = section.whole();
        const float2 center = section.center();
        return {section, whole, center - 0.5F * whole, center + 0.5F * whole, section.height_power() / whole.y};
    }
};

struct material_strands::Chord {
    Dual<2> along MEANING("Meters from the middle of the strand, along the line between its ends");
    Dual<2> across;
    Dual<2> travel MEANING("From -1 at its near end to 1 at its far one");
    float half_length;
    Dual<2> offset;
    Dual<2> stretch;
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

struct material_strands::Weight {
    Dual<2> seen = 1.0F;
    float shown MEANING("Share of its depth that later strands leave") = 1.0F;
    float order MEANING("The highest lies in front") = 1.0F;
    Strand_heading course{};
};

struct material_strands::Lanes {
    uint count;
    float close MEANING("Meters a strand strays from its direction");
    float farthest MEANING("Meters it lies from the middle of its set");
    uint columns;
    float stride;
    float3 budget MEANING("Rows within reach, steps to open and round the columns, and extra rows per meter of pixel width");

    auto asked(const float pixel) const -> float3 { return budget + float3(pixel * budget.z, 0.0F, 0.0F); }
};

struct Crease_profile {
    float width;
    float repeat = 0.0F;

    static auto ends() -> float2 { return float2(-1.0F, 1.0F); }

    auto operator()(const float x) const -> float3 {
        const float left = 1.0F - x * x;
        return float3(left * left, -4.0F * x * left, 8.0F * x * x - 4.0F * left);
    }

    auto operator()(const Dual<2> across) const -> Dual<2> {
        const float radius = repeat > 0.0F ? metal::min(width, 0.5F * repeat) : width;
        const float period = safe_div(repeat, radius);
        return radius > 0.0F ? repeated(Sampled_section{*this}, period, -0.5F * period)(across / radius) : Dual<2>();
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

// --- [UNRESOLVED_SLOPES]

static inline auto unresolved_slopes(const float3 slopes) -> Dual<2> { return {0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, metal::float2x2(slopes.x, slopes.z, slopes.z, slopes.y)}; }

MEANING("Widens each highlight by the slopes in meters hidden under it, the coat by all of them and the body where it is bare") [[gnu::always_inline]] static inline auto widened(
    const shading_surface_properties surface, const metal::float2x2 slopes) -> shading_surface_properties {
    return by_reference([&]() __attribute__((always_inline)) -> shading_surface_properties {
        const float power = slopes[0].x + slopes[1].y;
        const float2 leaning(slopes[0].x - slopes[1].y, slopes[0].y + slopes[1].x);
        const auto resolved = [&](const float roughness, const float2 moment, const float met) {
            return material_highlight_resolved(material_highlight{roughness, packed_float2(moment)}, met * power, packed_float2(met * leaning));
        };
        const float bare = 1.0F - surface.coat.a;
        const material_highlight core = resolved(surface.roughness, surface.anisotropy, bare);
        const material_highlight broad = resolved(surface.haze_roughness, surface.haze_anisotropy, bare);
        const material_highlight coat = resolved(surface.coat_roughness, surface.coat_anisotropy, 1.0F);
        return with<&shading_surface_properties::roughness,
            &shading_surface_properties::anisotropy,
            &shading_surface_properties::haze_roughness,
            &shading_surface_properties::haze_anisotropy,
            &shading_surface_properties::coat_roughness,
            &shading_surface_properties::coat_anisotropy>(surface, core.roughness, float2(core.moment), broad.roughness, float2(broad.moment), coat.roughness, float2(coat.moment));
    });
}

// --- [ONE_STRAND]

static inline auto rested_on(const Dual<2> strand, const Dual<2> ground, const float clear, const float stiffness) -> Dual<2> {
    const Dual<2> shown = strand + ground * metal::mix(1.0F, clear, stiffness);
    return with<&Dual<2>::value>(shown, strand.value + ground.value);
}

[[gnu::always_inline]] inline auto material_strands::chord(
    const Dual<2> path, const Dual<2> beside, const float2 lean, const float half_length, const float bent, const float size, const uint key) const -> Chord {
    const Dual<2> along = path * lean.x + beside * lean.y;
    const Dual<2> across = beside * lean.x - path * lean.y;
    const auto curved = [&]() __attribute__((always_inline)) -> Chord {
        const float draw = unit_draws(key, 8U)[uint(along.value > 0.0F)];
        const float angle = metal::clamp(bent * half_length + curl * (2.0F * draw - 1.0F), -M_PI_F, M_PI_F);
        const float rate = safe_div(angle, half_length);
        const Dual<2> x = 1.0F - rate * across;
        const Dual<2> y = rate * along;
        const Dual<2> travel = metal::abs(angle) > FLT_EPSILON ? turn(x, y) * (math_tau / angle) : along / half_length;
        const Dual<2> offset = (2.0F * across - rate * (squared(along) + squared(across))) / (1.0F + sqrt(squared(x) + squared(y)));
        return {along, across, travel, half_length, offset, 1.0F, size, key, thinned(travel)};
    };
    const Dual<2> travel = along / half_length;
    return curl > 0.0F ? curved() : Chord{along, across, travel, half_length, across - 0.5F * bent * squared(along), sqrt(1.0F + squared(bent * along)), size, key, thinned(travel)};
}

inline auto material_strands::extent() const -> float2 { return float2(length * bounded_moment(length_spread) * filling(), width * bounded_moment(width_spread)); }

[[gnu::always_inline]] inline auto material_strands::laid(const Strand_sample upper, const Strand_sample lower) const -> Strand_sample {
    return with<&Strand_sample::height>(lower + upper, rested_on(upper.height, lower.height, upper.clear, stiffness));
}

MEANING("Whether a strand stands, asked by the way to its middle. A finish that roots its strands somewhere states its own") template <typename Finish>
static inline auto strand_rooted(const thread Finish&, const Dual<2>, const Dual<2>, const uint) -> bool {
    return true;
}

template <typename Finish>
static inline auto strand_share(const thread Finish&) -> float {
    return 1.0F;
}

template <typename Finish>
[[gnu::always_inline]] inline auto material_strands::met(const Chord chord, const Shape shape, const Weight weight, const Strand_sample sum, const Finish finish) const -> Strand_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Strand_sample {
        constexpr float finest = Strand_section::finest_side;
        const float width_scale = width_spread > 0.0F ? metal::fast::exp2(width_spread * chord.size) : 1.0F;
        const float half_width = 0.5F * width * width_scale;
        const float ending = metal::max(taper * (1.0F - metal::saturate(blunt * metal::sign(chord.travel.value))), FLT_EPSILON);
        const Dual<2> travel = chord.travel;
        const float speed = metal::length_squared(travel.slope);
        const Dual<2> closing = speed <= ending * ending ? Dual<2>(ending) : speed > 1.0F ? Dual<2>(1.0F) : sqrt(travel.slope_energy());
        const Dual<2> fullness = 1.0F - metal::abs(travel.value) >= closing.value ? Dual<2>(1.0F) : smoothstep(0.0F, 1.0F, (1.0F - abs(travel)) / closing);
        const Dual<2> beside = chord.offset;
        const Dual<2> stretch = chord.stretch;
        const Dual<2> breadth = half_width * chord.breadth * fullness;
        const Dual<2> radius = max(breadth, half_width * finest) * stretch;
        const float side = metal::copysign(1.0F, beside.value);
        const float outside = 2.0F * (metal::abs(beside.value) - radius.value);
        const bool touches = outside < finest * radius.value || outside * outside < metal::length_squared(beside.slope - side * radius.slope);

        const auto cut = [&]() __attribute__((always_inline)) -> Strand_sample {
            struct Section {
                Dual<2> height;
                Dual<2> width;
                float2 moments;
            };

            const Dual<2> at = outside < 0.0F ? beside / radius : Dual<2>(side);
            const auto grade = gradient(beside) - gradient(radius) * at;
            const Dual<2> span = max(sqrt(length_squared(grade)), finest * radius);
            const Dual<2> fraction = radius / span;
            const auto partial = [&]() -> Section {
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
            const Dual<2> height = rise * seen.height * share * weight.seen + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), lost * shape.reach * peak * peak, lost * Dual<2>::outer(tilt, tilt));
            const Dual<2> area = min(1.0F, weight.seen * min(1.0F, share * seen.width));
            const Dual<2> offset = beside / stretch;
            const Strand_texture texture = finish(offset, chord.half_length * travel, 2.0F * breadth, chord.key);
            const Dual<2> run = travel.without_unresolved_variance();
            const Dual<2> middle = offset.without_unresolved_variance();
            const Dual<2> loft = area * squared(1.0F - squared(travel));
            const Strand_sample own{height, 1.0F - area.value, run, middle, weight.order, chord.key, area.slope, chord.half_length, loft, Strand_texture{}.over(texture, area)};
            const Strand_sample piled = own.order > sum.order ? laid(own, sum) : laid(sum, own);
            const Dual<2> lesser = (metal::abs(sum.height.value) < metal::abs(own.height.value) ? sum.height : own.height).without_unresolved_variance();
            const bool alike = effaced > 0.0F && sum.height.value * own.height.value > 0.0F;
            return alike ? with<&Strand_sample::height>(piled, piled.height - lesser * effaced) : piled;
        };
        return fullness.value > 0.0F && touches && strand_rooted(finish, chord.along, chord.across, chord.key) ? cut() : sum;
    });
}

template <typename Finish>
[[gnu::always_inline]] inline auto material_strands::placed(const Strand_guide middle, const uint key, const Dual<2> breadth, const Finish finish) const -> Strand_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Strand_sample {
        const auto draws = paired_draws(pcg(uint4(key, seed, 0U, 3U)));
        const float half_length = 0.5F * length * metal::exp2(length_spread * triangular_quantile(draws[0].z));
        const float2 lean = bearing(orientation + orientation_spread * triangular_quantile(draws[1].y));
        const Chord whole = chord(middle.along, middle.across, lean, half_length, bend(draws), triangular_quantile(draws[0].w), key);
        const Chord broad = with<&Chord::breadth>(whole, breadth * whole.breadth);
        return active() && metal::abs(whole.travel.value) < 1.0F ? met(broad, Shape::of(*this), Weight{}, Strand_sample{}, finish) : Strand_sample{};
    });
}

[[gnu::always_inline]] static inline auto forked(const Strand_sample first, const Strand_sample second, const float parting) -> Strand_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Strand_sample {
        const bool raised = second.height.value > first.height.value;
        const Strand_sample front = raised ? second : first;
        const Strand_sample back = raised ? first : second;
        const Dual<2> apart = smoothstep(0.0F, metal::max(parting, FLT_MIN), abs(first.offset - second.offset));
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
    });
}

// --- [MANY_STRANDS]

[[gnu::always_inline]] inline auto material_strands::undrawn(
    const Strand_guide guide, const Shape shape, const float shown, const Dual<2> seen, const float searched, const float rooted, const float turn) const -> Strand_sample {
    return rooted > 0.0F ? by_reference([&]() __attribute__((always_inline)) -> Strand_sample {
        constexpr float squared_fullness = 13.0F / 35.0F;
        const auto varied = [](const float octaves) {
            const float reach = 0.5F * M_LN2_F * octaves;
            const float ratio = safe_div(reach, metal::precise::tanh(reach), 1.0F);
            return ratio * ratio;
        };
        const metal::float2x2 metric = guide.metric();
        const float2 sides = extent();
        const float places = pitch > 0.0F ? metal::min(density, 1.0F) * rooted : 0.0F;
        const float covering = places > 0.0F ? places * float(ways()) * sides.x * sides.y / (pitch * (longest() + gap)) : density * rooted;
        const float alignment = safe_div(metal::sin(orientation_spread), orientation_spread, 1.0F);
        const float spread = curl > 0.0F ? safe_div(metal::sin(curl), curl) : 1.0F;
        const float2 heading = bearing(2.0F * (orientation + turn)) * (alignment * alignment * metal::cos(crossing) * spread);
        const float astray = metal::length(float3(metal::sqrt(1.0F - alignment), metal::sin(metal::abs(orientation + turn) + 0.5F * crossing), 0.2F * curvature_spread * sides.x + 0.5F * curl));
        const float one = varied(length_spread) * varied(metal::max(width_spread, depth_spread)) - places;
        const float4 octaves = float4(width_spread, width_spread, -width_spread, width_spread) + depth_spread * float4(0.0F, 1.0F, 2.0F, 2.0F);
        const auto summed = [&](const float rank) { return metal::exp2(octaves * triangular_quantile(rank)); };
        const float rest = 1.0F - searched;
        const float4 narrow = rest * tail_mean(float2(0.0F, rest), summed) / tail_mean(float2(0.0F, 1.0F), summed);
        const Dual<2> left = 1.0F - seen * (1.0F - narrow.x);
        const float unseen = (1.0F - seen.value * seen.value * (1.0F - narrow.x)) * (1.0F - frequency_clamp(guide.footprint()[0].value / sides.y));
        const Shot_noise number = shot_noise(guide, sides, one / covering * safe_div(unseen, left.value * left.value), branch(seed, 2U), astray);
        const float2 strayed = heading + number.aside * metal::sqrt(0.5F * (1.0F - metal::length_squared(heading)));
        const float2 turned = strayed / metal::max(metal::length(strayed), 1.0F);
        const float fullness = (1.0F - (1.0F - squared_fullness) * narrowed()) * (1.0F - thinning * (1.0F - thinning / 3.0F)) / filling();
        const float crowd = covering * number.share * width / sides.y;
        const float steep = crowd * shown * metal::mix(1.0F, exprel(-covering), stiffness) * shape.whole.y;
        const float power = steep * bounded_moment(2.0F * depth_spread - width_spread) * (depth * depth / (width * width));
        const auto slopes = metric * metal::float2x2(float2(1.0F - turned.x, -turned.y), float2(-turned.y, 1.0F + turned.x)) * metal::transpose(metric) * power;
        const float variance = 0.5F * steep * shape.reach * bounded_moment(2.0F * depth_spread + width_spread) * fullness * (depth * depth);
        const float raised = crowd * metal::sqrt(shown) * depth * (0.5F * shape.whole.x) * bounded_moment(depth_spread + width_spread) * fullness;
        const Dual<2> crossed = left * (covering * number.share);
        const Dual<2> clear = places > 0.0F ? 1.0F - min(crossed, 1.0F) : exp(crossed * -(1.0F + 0.5F * covering * left.value * number.variance));
        const float4 kept = 1.0F - seen.value * (1.0F - narrow);
        const Dual<2> hiding(0.0F, 0.0F, metal::float2x2(0.0F), variance * kept.w, slopes * kept.z);
        return {.height = (1.0F - seen * (1.0F - narrow.y)) * raised + hiding, .clear = clear.value, .edge = -clear.slope, .loft = (8.0F / 15.0F) * (1.0F - clear)};
    })
                         : Strand_sample{};
}

// --- [STRANDS_AT_A_PITCH]

template <typename Finish>
[[gnu::always_inline]] inline auto material_strands::paced(const Strand_guide guide, const Finish finish, const Strand_heading course) const -> Strand_sample {
    constexpr float averaged = float(material_strand_lines) - 2.0F;
    const bool closed = guide.closed;
    const Shape shape = Shape::of(*this);
    const float longest = this->longest();
    const float least_stride = longest + gap;
    const float pixel = guide.footprint()[0].value;
    const float reach = lanes(closed, 1U, course.directed).farthest + 0.5F * (wander * pitch + pixel);
    const Dual<2> seen = frequency_clamp(guide.footprint()[0] / (averaged * pitch));

    const auto along_way = [&](const uint way, const Strand_sample held) __attribute__((always_inline)) -> Strand_sample {
        const float side = (float(way) - 0.5F * float(ways() - 1U)) * crossing;
        const auto stated = rotation(closed ? 0.0F : orientation + side);
        const Repeating_lattice tile = guide.fitted(metal::float2x2(stated[0] * (repeat > 0.0F ? repeat : least_stride), stated[1] * pitch));
        const float run = metal::length(tile.cell[0]);
        const auto axes = closed ? stated : rotation(tile.cell[0] / run);
        const float2 step = closed ? float2(0.0F, pitch) : tile.cell[1] * axes;
        const int rows = tile.rows();
        const auto component = [&](const float2 axis)
                                   __attribute__((always_inline)) { return guide.along.without_unresolved_variance() * axis.x + guide.across.without_unresolved_variance() * axis.y; };
        const Dual<2> x = component(axes[0]);
        const Dual<2> y = component(axes[1]);
        const float first = metal::max(metal::ceil((y.value - reach) / step.y), metal::rint(y.value / step.y) - float(material_strand_lines / 2U));
        const auto met_on = [&](const uint index, const Strand_sample sum) __attribute__((always_inline)) -> Strand_sample {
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
            const float2 lean = bearing((closed ? orientation + side : 0.0F) + orientation_spread * triangular_quantile(draws[1].y) + course.at(axes * float2(shift, y.value - offset)));
            const Dual<2> path = closed ? Dual<2>(shift / offset, math_tau * x.slope, math_tau * x.curvature) * y : Dual<2>(shift, x.slope, x.curvature);
            const Chord own = chord(path, y - offset, lean, half_length, bend(draws) + course.bend(axes * lean, longest), triangular_quantile(draws[0].w), words.x);
            const bool present = draws[1].x < density && fit > 0.0F && (!closed || offset > 0.0F) && metal::abs(own.travel.value) < 1.0F;
            return present ? met(own, shape, Weight{.seen = seen, .order = draws[1].w * seen.value}, sum, finish) : sum;
        };
        return fold(Steps<material_strand_lines>(metal::floor((y.value + reach) / step.y) - first + 1.0F), held, met_on);
    };
    return laid(fold(Steps<2U>(seen.value > 0.0F ? ways() : 0U), Strand_sample{}, along_way), undrawn(guide, shape, 1.0F, seen, 1.0F, strand_share(finish), course.angle));
}

// --- [STREWN_STRANDS]

inline auto material_strands::lanes(const bool looped, const uint most, const bool directed) const -> Lanes {
    const float steepest = 0.5F * ((metal::abs(curvature) + curvature_spread) * longest() + float(directed));
    const float close =
        curl > 0.0F ? 0.5F * (widest() + longest() * metal::min(1.0F, 0.5F * (steepest + curl))) : 0.5F * widest() * metal::length(float2(1.0F, steepest)) + 0.25F * steepest * longest();
    const auto beside = [&](const float deviation) { return 0.5F * longest() * metal::sin(metal::min(deviation, M_PI_2_F)); };
    const float2 one = extent();
    const float crowding = density * metal::exp2(density_spread) * longest() / (one.x * one.y);
    const auto layout = [&](const uint columns) -> Lanes {
        const float groups = float(columns + 1U);
        const float sets = metal::sqrt(crowding * beside(orientation_spread) / groups);
        const uint directions = directed || columns == 0U ? 1U : uint(metal::clamp(metal::ceil(sets), 1.0F, float(metal::max(most / (ways() * (columns + 1U)), 1U))));
        const uint count = ways() * directions;
        const float fan = directed ? M_PI_2_F : looped ? orientation_spread + metal::abs(orientation) + 0.5F * crossing : orientation_spread * metal::rsqrt(float(directions));
        const float farthest = close + beside(fan);
        const float span = columns > 0U ? longest() + 2.0F * close * metal::sin(metal::min(fan, M_PI_2_F)) : longest();
        const float stride = span / float(metal::max(columns, 1U));
        const float rate = crowding * stride / (longest() * (columns > 0U ? 4.0F : 1.0F));
        return {count, close, farthest, columns, stride, float3(rate * 2.0F * farthest * groups, 3.0F * float(count) * groups, rate * groups)};
    };
    const auto better = [&](const int power, const Lanes held) {
        const Lanes trial = layout(1U << power);
        const auto cost = [](const Lanes choice) { return choice.budget.x + choice.budget.y; };
        return trial.budget.y <= 3.0F * float(most) && cost(trial) < cost(held) ? trial : held;
    };
    return looped || pitch > 0.0F ? layout(0U) : unrolled<1, 4>(layout(1U), better);
}

template <uint Visits, typename Finish>
[[gnu::always_inline]] inline auto material_strands::strewn(const Strand_guide guide, const Finish finish, const Strand_heading course) const -> Strand_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Strand_sample {
        constexpr float sparing = 0.8F;
        constexpr float steady = 8.0F;
        const bool looped = guide.closed || repeat > 0.0F;
        const Shape shape = Shape::of(*this);
        const uint halves = metal::max(Steps<(material_strand_grades + 1U) / 2U>(metal::ceil(2.0F * length_spread)).count, 1U);
        const Steps<material_strand_grades> grades(2U * halves - 1U);
        const float step = 1.0F / float(halves);
        const auto graded = [&](const uint grade) -> material_strands {
            const float middle = float(grade + 1U) * step - 1.0F;
            const float scale = metal::exp2(length_spread * middle);
            const float share = (1.0F - metal::abs(middle)) * step * scale * bounded_moment(length_spread * step) / bounded_moment(length_spread);
            return with<&material_strands::length, &material_strands::length_spread, &material_strands::density, &material_strands::seed>(
                *this, length * scale, length_spread * step, density * share, pcg(uint3(seed, grade, as_type<uint>(1.0F))).x);
        };
        const float shortest = length * metal::exp2(length_spread * (2.0F * step - 1.0F));
        const float widest_pixel = metal::min(4.0F * metal::max(widest(), extent().y * filling() / density), shortest);
        const uint most = Visits / (8U * grades.count);
        const float3 asked = fold(grades, float3(0.0F), [&](const uint grade, const float3 held) { return held + graded(grade).lanes(looped, most, course.directed).asked(widest_pixel); });
        const float searched = metal::exp2(metal::floor(steady * metal::log2(metal::saturate((float(Visits) - asked.y) / asked.x))) / steady);
        const float slack = (float(Visits) - asked.y - asked.x * searched) / (asked.z * searched);
        const auto footprint = guide.footprint();
        const Dual<2> seen = frequency_clamp(max(footprint[1] / widest_pixel, footprint[0] / (widest_pixel + slack)));
        const float cutting = shape.section.crossing();
        const float shown = metal::mix(1.0F, exprel(density * (sparing * 2.0F * cutting * (1.0F - cutting) - 1.0F)), effaced);
        const Strand_sample drawn =
            fold(Steps<material_strand_grades>(seen.value > 0.0F ? grades.count : 0U), Strand_sample{}, [&](const uint grade, const Strand_sample sum) __attribute__((always_inline)) {
                const material_strands own = graded(grade);
                return own.template found<Visits>(guide, shape, own.lanes(looped, most, course.directed), Weight{.seen = seen, .shown = shown, .course = course}, searched, sum, finish);
            });
        return laid(drawn, undrawn(guide, shape, shown, seen, searched, strand_share(finish), course.angle));
    });
}

template <uint Visits, typename Finish>
[[gnu::always_inline]] inline auto material_strands::found(
    const Strand_guide guide, const Shape shape, const Lanes lanes, const Weight weight, const float searched, const Strand_sample beneath, const Finish finish) const -> Strand_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Strand_sample {
        constexpr float finest = Strand_section::finest_side;
        constexpr float bundle_span = 2.5F;
        const bool circled = guide.closed;
        const bool looped = circled || repeat > 0.0F;
        const bool2 repeats = guide.repeats();
        const bool tiled = metal::any(repeats);
        const metal::float2x2 sides = tile_sides(guide.tile);
        const metal::float2x2 places = inverted(sides);
        const auto copy_of = [&](const float2 point) { return metal::select(float2(0.0F), metal::floor(places * point), repeats); };
        const float pixel = guide.footprint()[0].value;
        const float longest = this->longest();
        const float richest = 1.0F / bounded_moment(density_spread);
        const uint directions = lanes.count / ways();
        const float columns = float(lanes.columns);
        const float spacing = float(lanes.count * (lanes.columns + 1U)) / (lanes.budget.z * searched);
        const float ending = metal::max(taper * (1.0F - metal::abs(blunt)), FLT_EPSILON);

        struct Family {
            uint count;
            uint key;
            float lean;
            float column;
            float lowest;
            float2 rank;
            float2 arc;
            float2 place;
            metal::float2x2 axes;
        };

        struct Laid {
            Strand_sample sum;
            int bundle = 0;
            float odds = 1.0F;
        };

        const Strand_heading course = weight.course;
        const float curvature_limit = metal::abs(curvature) + curvature_spread + float(course.directed) / longest;
        const float shortest = longest * metal::fast::exp2(-2.0F * length_spread);
        const float edge = 0.5F * widest() * (1.0F + 0.5F * finest + 0.75F * metal::max(1.0F, 2.0F * pixel / shortest)) + 0.5F * pixel;
        const float margin = edge * metal::length(float2(1.0F, 0.5F * curvature_limit * longest)) + 0.25F * pixel * widest() * curvature_limit;
        const float2 here(guide.along.value, guide.across.value);
        const float around = 0.5F * longest + lanes.close + 0.5F * pixel;
        const float2 beside = tiled ? around * float2(metal::length(sides[1]), metal::length(sides[0])) / metal::abs(metal::determinant(sides)) : float2(0.0F);
        const float2 earliest = metal::select(float2(0.0F), metal::floor(places * here - beside), repeats);
        const uint2 tiles = uint2(metal::select(float2(0.0F), metal::floor(places * here + beside), repeats) - earliest) + 1U;
        const uint copies = tiles.x * tiles.y;
        const auto spanned = [&](const float2 axis) {
            constexpr float unending = 0x1p20F;
            const float2 ends = axis * sides;
            const bool bounded = metal::all(repeats || metal::abs(ends) <= FLT_EPSILON * metal::length(sides[0]));
            const float2 low = metal::min(ends, 0.0F);
            const float2 high = metal::max(ends, 0.0F);
            return bounded ? float2(low.x + low.y, high.x + high.y) : float2(-unending, unending);
        };

        const auto family = [&](const uint group) -> Family {
            const uint own = group / copies / (lanes.columns + 1U);
            const uint copy = group % copies;
            const float side = (float(own & 1U) - 0.5F) * crossing;
            const float3 rank = (float(own >> (ways() - 1U)) + float3(0.0F, 0.5F, 1.0F)) / float(directions);
            const float3 bin = orientation_spread * triangular_quantile(rank);
            const float2 arc = course.directed ? float2(0.0F, 1.0F) : bearing(metal::min(M_PI_2_F, metal::max(bin.y - bin.x, bin.z - bin.y)));
            const auto axes = rotation(looped ? 0.0F : orientation + side + bin.y);
            const float2 lattice = (here - sides * (earliest + float2(copy % tiles.x, copy / tiles.x))) * axes;
            const float position = circled ? lattice.x : looped ? lattice.x / repeat : lattice.x / lanes.stride;
            const float column = metal::floor(position - 0.5F * columns) + float(group / copies % (lanes.columns + 1U));
            const float dx = (metal::abs(position - column - 0.5F) + 0.5F) * lanes.stride;
            const float reach = metal::min(0.5F * longest, dx + (lanes.farthest + 0.5F * pixel) * arc.y);
            const float slope = curvature_limit * reach;
            const float bowed = 0.5F * (widest() * metal::length(float2(1.0F, slope)) + slope * reach);
            const float beyond = (looped ? lanes.farthest : curl > 0.0F ? lanes.close + 0.5F * longest * arc.y : bowed + reach * arc.y) + 0.5F * pixel;
            const float2 ahead = spanned(axes[0]);
            const float2 aside = spanned(axes[1]);
            const bool near = lattice.x + around > ahead.x && lattice.x - around < ahead.y;
            const float lowest = metal::ceil(metal::max(lattice.y - beyond, aside.x) / spacing - 1.0F);
            const uint rows = near ? Steps<Visits>(metal::floor(metal::min(lattice.y + beyond, aside.y) / spacing - lowest) + 1.0F).count : 0U;
            return {rows, branch(seed, own), looped ? orientation + side : -bin.y, column, lowest, rank.xz, arc, float2(position, lattice.y), axes};
        };
        const auto richness = [&](const uint key, const int column, const int bundle) {
            const float draw = unit_draws(pcg(uint3(as_type<uint2>(int2(column, bundle)), ~key))).x;
            return metal::fast::exp2(density_spread * (triangular_quantile(draw) - 1.0F)) * richest;
        };
        const auto visited = [&](const Family among, const uint row, const Laid laid) __attribute__((always_inline)) -> Laid {
            const float line = among.lowest + float(row);
            const float circuit = circled ? math_tau * (line + 0.5F) * spacing : repeat;
            const float sites = looped ? metal::max(1.0F, metal::ceil(circuit / longest)) : 1.0F;
            const float position = among.place.x * sites;
            const float first = looped ? metal::floor(position - 0.5F) : among.column;
            const float4 site = first + (looped ? float4(0.0F, 1.0F, 0.0F, 0.0F) : float4(0.0F));
            const int4 cells = int4(looped ? site - sites * metal::floor(site / sites) : site);
            const float gathered = bundle_span * (spacing + longest * (0.5F * among.arc.y + 0.125F * curvature_limit * longest));
            const int bundle = density_spread > 0.0F ? int(metal::floor((line + 0.5F) * spacing / gathered)) : 0;
            const float odds = density_spread > 0.0F && !looped && (row == 0U || bundle != laid.bundle) ? richness(among.key, cells.x, bundle) : laid.odds;
            const auto column_words = [&](const int column, const uint lane) { return pcg(uint4(as_type<uint2>(int2(column, int(line))), among.key, lane)); };
            const uint4 left = column_words(cells.x, 0U);
            const uint4 right = looped ? column_words(cells.y, 0U) : uint4(0U);
            const float4 within = unit_draws((looped ? uint4(left.x, right.x, 0U, 0U) : left) << 16U);
            const float4 ahead = position - site - within;
            const float4 round = looped ? sites * metal::round(ahead / sites) : float4(0.0F);
            const float4 shifts = ahead - round;
            const float unit = looped ? circuit / sites : lanes.stride;
            const float4 middles = (site + within + round) * unit;
            const float4 rows = line + unit_draws(looped ? uint4(left.y, right.y, 0U, 0U) << 16U : left & 0xFFFF0000U);
            const float4 drops = among.place.y - rows * spacing;
            const float4 dx = metal::abs(shifts * unit);
            const float4 dy = metal::abs(drops);
            const float4 reach = metal::min(0.5F * longest, dx + dy * among.arc.y);
            const float4 bend_limit = metal::max(curvature_spread + metal::sign(drops) * curvature, 0.0F);
            const float4 sideways = dy * among.arc.x - dx * among.arc.y;
            const bool4 near = dx * among.arc.x - dy * among.arc.y < 0.5F * longest && sideways - 0.5F * bend_limit * reach * reach <= margin;
            const bool wound = !circled || line >= 0.0F;
            const bool4 distinct = looped ? bool4(wound, wound && sites > 1.0F, false, false) : bool4(curl > 0.0F || course.directed) || near;
            const bool4 hit = distinct && dy < lanes.farthest + 0.5F * pixel && (bool4(looped) || dx <= 0.5F * columns * unit);
            const uint mask = uint(hit.x) | (uint(hit.y) << 1U) | (uint(hit.z) << 2U) | (uint(hit.w) << 3U);
            struct Pending {
                Strand_sample sum;
                uint mask;
            };
            const auto candidate = [&](const uint, const Pending pending) __attribute__((always_inline)) -> Pending {
                const uint choice = metal::ctz(pending.mask);
                const uint4 words = looped ? (choice == 0U ? left : right) : column_words(cells.x, choice + 1U);
                const auto draws = paired_draws(words);
                const float drop = drops[choice];
                const float shift = shifts[choice];
                const float half_length = 0.5F * longest * metal::fast::exp2(length_spread * (triangular_quantile(draws[0].z) - 1.0F));
                const float stated = orientation_spread * triangular_quantile(metal::mix(among.rank.x, among.rank.y, draws[1].y)) + among.lean;
                const float turn = circled ? math_tau * shift / sites : 0.0F;
                const float distance = circled ? turn * guide.across.value : shift * unit;
                const float lean = stated + course.at(among.axes * float2(distance, drop));
                const float2 way(metal::fast::cos(lean), metal::fast::sin(lean));
                const float bent = bend(draws) + course.bend(among.axes * way, longest);
                const float2 local = float2(distance, drop) * rotation(way);
                const bool wrapped = looped && 2.0F * metal::abs(shift) > metal::abs(local.x) / half_length;
                const float run = wrapped ? 2.0F * shift : local.x / half_length;
                const float size = triangular_quantile(1.0F - searched * (1.0F - draws[0].w));
                const auto nearby = [&] {
                    const float half_width = 0.5F * width * (width_spread > 0.0F ? metal::fast::exp2(width_spread * size) : 1.0F);
                    const float speed = pixel / half_length;
                    const float tilt = bent * local.x;
                    const float apart = metal::max(metal::abs(local.y - 0.5F * tilt * local.x) - 0.5F * pixel * half_width * metal::abs(bent), 0.0F);
                    const float met = half_width * (1.0F + 0.5F * finest + 0.75F * speed / ending) + 0.5F * pixel;
                    return speed > ending || apart * apart <= met * met * (1.0F + tilt * tilt);
                };
                const auto crossed = [&]() __attribute__((always_inline)) -> Strand_sample {
                    const auto component = [&](const float2 axis)
                                               __attribute__((always_inline)) { return guide.along.without_unresolved_variance() * axis.x + guide.across.without_unresolved_variance() * axis.y; };
                    const Dual<2> linear = component(among.axes[0]);
                    const Dual<2> radial = with<&Dual<2>::value>(component(among.axes[1]), drop);
                    const Dual<2> angle(turn, math_tau * guide.along.slope, math_tau * guide.along.curvature);
                    const Dual<2> path = circled ? angle * guide.across.without_unresolved_variance() : Dual<2>(distance, linear.slope, linear.curvature);
                    const Chord straight = chord(path, radial, way, half_length, bent, size, words.x);
                    const float turning = 2.0F * sites * (circled ? 1.0F : safe_div(1.0F, repeat));
                    const Dual<2> travel(2.0F * shift, turning * linear.slope, turning * linear.curvature);
                    const Weight own = with<&Weight::order>(weight, draws[1].w * weight.seen.value);
                    const bool wrap = looped && metal::abs(travel.value) > metal::abs(straight.travel.value);
                    return met(wrap ? with<&Chord::travel, &Chord::breadth>(straight, travel, thinned(travel)) : straight, shape, own, pending.sum, finish);
                };
                const float rich = looped && density_spread > 0.0F ? richness(among.key, cells[choice], bundle) : odds;
                const bool kept = !tiled || metal::all(copy_of(among.axes * float2(middles[choice], rows[choice] * spacing)) == 0.0F);
                const bool meets = looped ? draws[1].x * longest < rich * metal::max(2.0F * half_length, unit) : curl > 0.0F || nearby();
                const bool accepted = kept && draws[1].x < rich && meets && (curl > 0.0F || metal::abs(run) < 1.0F);
                return {accepted ? crossed() : pending.sum, pending.mask & (pending.mask - 1U)};
            };
            return {fold(Steps<4U>(metal::popcount(mask)), Pending{laid.sum, mask}, candidate).sum, bundle, odds};
        };
        return fold_groups(Steps<4U * Visits>(tiled ? 4U * Visits : Visits), lanes.count * copies * (lanes.columns + 1U), Laid{beneath}, family, visited).sum;
    });
}

// --- [SAMPLES]

template <uint Visits, typename Finish>
[[gnu::always_inline]] inline auto material_strands::sampled(const Strand_guide guide, const Finish finish, const Strand_heading course) const -> Strand_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Strand_sample {
        const metal::float2x2 sides = tile_sides(guide.tile);
        const float2 widths = metal::select(float2(INFINITY), float2(metal::length(sides[0]), metal::length(sides[1])), guide.repeats());
        const auto cut = with<&material_strands::length>(*this, metal::min(length, metal::min(widths.x, widths.y) * metal::exp2(-length_spread)));
        const auto held = [&]() __attribute__((always_inline)) { return pitch > 0.0F ? paced(guide, finish, course) : cut.template strewn<Visits>(guide, finish, course); };
        return active() ? held() : Strand_sample{};
    });
}

#endif
