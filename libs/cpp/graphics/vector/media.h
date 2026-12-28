#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PAGE]

typedef enum __attribute__((enum_extensibility(closed))) vector_page_space : uint32_t {
    vector_page_space_drawing MEANING("Under the drawing, in its units, and moved with it"),
    vector_page_space_view MEANING("On the screen, in pixels, while a model turns under it"),
    vector_page_space_stroke MEANING("Along each stroke and across it, in units of the drawing")
} vector_page_space;

typedef struct vector_page {
    packed_float3 origin MEANING("Point of its space at the corner of the page");
    packed_float3 across MEANING("Meters to the right on the page for a unit along each axis of that space");
    packed_float3 down MEANING("Meters down the page for a unit along each axis of that space");
    float unit PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Length on the page of a unit of the drawing, which places along a stroke are measured in");
    vector_page_space space MEANING("Where the page lies");
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Standard deviation of the height the felt or the mold leaves, 0 for a flat page") USUAL(0.0F, 0.0001F);
    packed_float2 felt PARAMETER(parameter_unit_meter, 1.0e-6F, 0.05F, "Longest distance between the hollows across the page and down it, unlike where the sheet has a direction")
        USUAL(0.0002F, 0.003F);
    float detail PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Halvings of that distance down to the finest fibers") USUAL(2.0F, 6.0F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height each halving keeps of the one before. 0.71 is the measured slope of paper") USUAL(0.4F, 0.8F);
    float laid PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance between the laid lines, which run across the page, 0 for a wove sheet") USUAL(0.0F, 0.0015F);
    float chain PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the chain lines, which run down it, 0 for none") USUAL(0.0F, 0.03F);
    float mark PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth of the valley a wire of the mold leaves") USUAL(0.0F, 0.00005F);
    packed_float2 picture PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width and height of one repeat of a picture of the tooth, which stands in for the felt. 0 for none");
    uint32_t seed SEED("Draw of the sheet");
#ifdef __METAL_VERSION__
    auto at(const float3 point, const float3 right, const float3 below) const -> struct Page_place;

    auto under(const struct Page_place stroke, const struct Page_place flat) const -> struct Page_place;

    [[gnu::always_inline]] auto relief(const struct Page_place place, const float2 lead, const metal::texture2d<float> heights) const -> struct Contact_relief;
#endif
} vector_page;

// --- [MEDIUM]

typedef struct vector_medium {
    float compliance PARAMETER(parameter_unit_one,
        0.0F,
        1000.0F,
        "Mean slope of the tooth the point follows at full pressure. Charcoal reaches the hollows, a hard pencil rides on the crests. For graphite, 0.84 of the load over its hardness and the area of "
        "the tip") USUAL(0.005F, 0.5F);
    float response PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Exponent of the pressure. Above 1 a light hand stays light for longer") USUAL(0.5F, 3.0F);
    float softness PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Difference in height over which the edge of a touched place fades") USUAL(0.0F, 2.0e-5F);
    float tilt_loss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pressure lost where the pen lies flat and spreads it over a wider mark");
    float tilt_reach PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance over which a tilted point takes more on the slopes that face it") USUAL(0.0F, 5.0e-4F);
    float grain PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of the height of the point's own face, as crumbs of chalk or hairs of a brush") USUAL(0.0F, 1.0e-4F);
    packed_float2 grain_size PARAMETER(parameter_unit_meter, 1.0e-6F, 10.0F, "Length of that grain along the stroke and across it. A long first one draws streaks") USUAL(1.0e-4F, 0.1F);
    float grain_detail PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Halvings of that grain down to the finest") USUAL(0.0F, 3.0F);
    float pigment PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Solid pigment left where the point touches in one pass") USUAL(0.1F, 40.0F);
    float hiding PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Pigment that hides 63 percent of what lies under it, 0 for one that hides all") USUAL(0.1F, 20.0F);
    float water PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Depth of water left with it, which levels into the hollows of the page. 0 for a dry medium") USUAL(0.0F, 200.0F);
    float spending PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Length of stroke over which the pen gives up 63 percent of its load, 0 for one that never runs dry") USUAL(0.02F, 1.0F);
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, 10.0F, "Speed that leaves the stated film. A pen at rest leaves twice as much and a fast one little. 0 for no difference")
        USUAL(0.0F, 0.5F);
    packed_float2 pooling PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Further film where the pen first touches and where it lifts, over what lies between") USUAL(0.0F, 2.0F);
    float pool_reach PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which a pool fades into the stroke") USUAL(5.0e-4F, 0.01F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pigment that drying water carries out to the edge of the stroke");
    float rim_reach PARAMETER(parameter_unit_meter, 1.0e-6F, 1.0F, "Width of the dark edge it leaves") USUAL(5.0e-5F, 1.0e-3F);
    uint32_t seed SEED("Draw of the point's face");
#ifdef __METAL_VERSION__
    [[gnu::always_inline]] auto face(const struct Page_place place, const uint stroke) const -> struct Contact_relief;

    [[gnu::always_inline]] auto deposit(const struct Pen_place pen, const struct Contact_relief relief) const -> struct Deposit;

    [[gnu::always_inline]] auto laid(const vector_page page, const struct Pen_place pen, const struct Page_place flat, const uint stroke, const metal::texture2d<float> heights) const
        -> struct Deposit;

    auto hidden(const struct Deposit laid) const -> float;
#endif
} vector_medium;

typedef struct vector_deposit_request {
    metal_packed_float3x2 frame MEANING("Pixels to units of the drawing");
    packed_float4 color MEANING("Straight color of the pigment. Its opacity multiplies what the medium hides");
    float length PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Length of the stroke, whose end the pen lifts at");
    uint32_t stroke MEANING("Number of the stroke, which sets its grain apart from that of others");
} vector_deposit_request;

static_assert(sizeof(vector_page) == 88U && alignof(vector_page) == 4U);
static_assert(__builtin_offsetof(vector_page, unit) == 36U && __builtin_offsetof(vector_page, laid) == 64U && __builtin_offsetof(vector_page, seed) == 84U);
static_assert(sizeof(vector_medium) == 80U && alignof(vector_medium) == 4U);
static_assert(__builtin_offsetof(vector_medium, grain_size) == 24U && __builtin_offsetof(vector_medium, pooling) == 56U && __builtin_offsetof(vector_medium, seed) == 76U);
static_assert(sizeof(vector_deposit_request) == 48U && alignof(vector_deposit_request) == 4U);

#ifdef __METAL_VERSION__

struct Page_place {
    float2 at;
    metal::float2x2 step;

    auto onto(const Page_place other, const float2 way) const -> float2 { return other.step * safe_div(float2(wedge(way, step[1]), wedge(step[0], way)), float2(wedge(step[0], step[1]))); }
};

struct Contact_relief {
    float height = 0.0F;
    float hidden = 0.0F;
    float variance = 0.0F;
    float steepness = 0.0F;

    static auto of(const Dual<2> seen, const Dual<2> whole, const float gain, const float2 lead) -> Contact_relief {
        const auto led = [&](const Dual<2> level) { return level.variance + metal::dot(lead, level.slope_covariance * lead); };
        return {gain * (seen.value + metal::dot(lead, seen.slope)), gain * gain * led(seen), gain * gain * led(whole), gain * gain * whole.slope_variance()};
    }

    friend auto operator+(const Contact_relief a, const Contact_relief b) -> Contact_relief { return {a.height + b.height, a.hidden + b.hidden, a.variance + b.variance, a.steepness + b.steepness}; }
};

struct Pen_place {
    Page_place drawing;
    float along;
    float remaining;
    float aside;
    float half_width;
    float heading;
    float pressure;
    float2 lean;
    float speed;

    auto inside() const -> float { return half_width - metal::abs(aside); }

    auto stroke() const -> Page_place { return {float2(along, aside), metal::transpose(rotation(heading)) * drawing.step}; }
};

struct Deposit {
    float pigment;
    float water;
    float load;
    float touched;

    static auto of(const float4 stored) -> Deposit { return {stored.x, stored.y, stored.z, stored.w}; }

    auto stored() const -> float4 { return float4(pigment, water, load, touched); }

    auto covering(const float share) const -> Deposit { return {share * pigment, share * water, load, share * touched}; }

    auto over(const Deposit earlier) const -> Deposit { return {pigment + earlier.pigment, water + earlier.water, touched > 0.0F ? load : earlier.load, metal::max(touched, earlier.touched)}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RELIEF]

[[gnu::always_inline]] static inline auto grained_relief(const uint seed, const float2 size, const metal_octaves_parameters spectrum, const Page_place place, const float deviation, const float2 lead)
    -> Contact_relief {
    constexpr float everything = 0x1p20F;
    const auto noise = fbm(seed, spectrum).scaled(1.0F / size);
    const Dual<2> whole = noise(placed(float2(0.0F), metal::float2x2(everything)));
    return Contact_relief::of(noise(placed(place.at, place.step)), whole, deviation * metal::rsqrt(whole.variance), lead);
}

template <typename Section>
[[gnu::always_inline]] static inline auto ruled_relief(const Section valley, const float2 rate, const Page_place place, const float depth, const float2 lead) -> Contact_relief {
    const Response<float> cycle = valley.whole();
    const Dual<2> seen = placed(place.at, place.step).averaged(valley, Dual<2>(metal::dot(rate, place.at), rate));
    const Dual<2> whole(0.0F, float2(0.0F), metal::float2x2(0.0F), cycle.variance, Dual<2>::outer(rate, rate * cycle.slope_variance));
    return Contact_relief::of(cycle.level - seen, whole, depth, lead);
}

[[gnu::always_inline]] static inline auto pictured_relief(const metal::texture2d<float> heights, const float2 size, const Page_place place, const float deviation, const float2 lead)
    -> Contact_relief {
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
    const metal::gradient2d footprint(place.step[0] / size, place.step[1] / size);
    const auto read = [&](const float2 at) { return heights.sample(tiled, at / size, footprint); };
    const float4 seen = read(place.at);
    const float4 whole = heights.sample(tiled, float2(0.5F), metal::level(float(heights.get_num_mip_levels() - 1U)));
    const float2 texels = float2(texture_extent(heights)) / size;
    const float variance = metal::max(whole.y - whole.x * whole.x, FLT_MIN);
    const float steepness = metal::dot(whole.zw, texels * texels);
    const float led = 1.0F + 0.5F * metal::length_squared(lead) * steepness / variance;
    const float gain = deviation * metal::rsqrt(variance);
    const auto rise = [&] {
        const float reach = metal::max(0.5F * metal::max(metal::length(place.step[0]), metal::length(place.step[1])), 1.0F / metal::max(texels.x, texels.y));
        const float2 ahead = reach * metal::normalize(lead);
        return 0.5F * metal::length(lead) / reach * (read(place.at + ahead).x - read(place.at - ahead).x);
    };
    return {
        gain * (seen.x - whole.x + (metal::any(lead != 0.0F) ? rise() : 0.0F)), gain * gain * led * metal::max(seen.y - seen.x * seen.x, 0.0F), gain * gain * led * variance, gain * gain * steepness
    };
}

// --- [PAGE]

inline auto vector_page::at(const float3 point, const float3 right, const float3 below) const -> Page_place {
    const auto measured = [&](const float3 way) { return float2(metal::dot(float3(across), way), metal::dot(float3(down), way)); };
    return {measured(point - float3(origin)), metal::float2x2(measured(right), measured(below))};
}

inline auto vector_page::under(const Page_place stroke, const Page_place flat) const -> Page_place {
    const auto wrapped = [&] { return at(float3(stroke.at / unit, 0.0F), float3(stroke.step[0] / unit, 0.0F), float3(stroke.step[1] / unit, 0.0F)); };
    return space == vector_page_space_stroke ? wrapped() : flat;
}

inline auto vector_page::relief(const Page_place place, const float2 lead, const metal::texture2d<float> heights) const -> Contact_relief {
    constexpr float lacunarity = 2.03F;
    constexpr float octave_turn = 0.6F;
    const float2 repeat = float2(picture);
    const bool pictured = metal::all(repeat > 0.0F) && !metal::is_null_texture(heights);
    const auto felted = [&] {
        return pictured ? pictured_relief(heights, repeat, place, tooth, lead) : grained_relief(seed, float2(felt), {detail, roughness, lacunarity, 0.0F, 0.0F, octave_turn}, place, tooth, lead);
    };
    const auto ribbed = [&] { return ruled_relief(Repeated<Profile<Sine_shape>>{}, float2(0.0F, 1.0F / laid), place, mark, lead); };
    const auto chained = [&] {
        const float slope = metal::clamp(laid / chain, 0x1p-5F, 0.5F);
        return ruled_relief(wave_form(slope, 0.0F, slope), float2(1.0F / chain, 0.0F), place, mark, lead);
    };
    const bool molded = mark > 0.0F;
    return (tooth > 0.0F ? felted() : Contact_relief{}) + (molded && laid > 0.0F ? ribbed() : Contact_relief{}) + (molded && chain > 0.0F ? chained() : Contact_relief{});
}

// --- [MEDIUM]

inline auto vector_medium::face(const Page_place place, const uint stroke) const -> Contact_relief {
    constexpr float persistence = 0.5F;
    constexpr float lacunarity = 2.03F;
    const auto grained = [&] { return grained_relief(branch(seed, stroke), float2(grain_size), {grain_detail, persistence, lacunarity, 0.0F, 0.0F, 0.0F}, place, grain, float2(0.0F)); };
    return grain > 0.0F ? grained() : Contact_relief{};
}

inline auto vector_medium::deposit(const Pen_place pen, const Contact_relief relief) const -> Deposit {
    constexpr float rarest = 0x1p-24F;
    constexpr float meters = 1.0e-6F;
    const float force = metal::powr(metal::saturate(pen.pressure), response) * (1.0F - tilt_loss * metal::saturate(metal::length(pen.lean)));
    const float load = spending > 0.0F ? metal::exp(-metal::max(pen.along, 0.0F) / spending) : 1.0F;
    const float dwelling = speed > 0.0F ? 2.0F * speed / (speed + metal::max(pen.speed, 0.0F)) : 1.0F;
    const auto pooled = [&] { return metal::dot(float2(pooling), metal::exp(-metal::max(float2(pen.along, pen.remaining), 0.0F) / pool_reach)); };
    const float film = load * dwelling * (1.0F + (pool_reach > 0.0F ? pooled() : 0.0F));
    const float blunted = softness * softness;
    const float spread = relief.variance + blunted;
    const auto touching = [&] {
        const float grip = compliance * force * metal::rsqrt(metal::max(relief.steepness, FLT_MIN));
        const float share = metal::clamp(1.0F - 2.0F * normal_survival(2.0F * grip), rarest, 1.0F - rarest);
        const float level = -metal::sqrt(spread) * normal_quantile(share) - meters * water * film;
        return normal_survival((level - relief.height) * metal::rsqrt(metal::max(relief.hidden + blunted, FLT_MIN)));
    };
    const float touched = force <= 0.0F ? 0.0F : spread > 0.0F ? touching() : 1.0F;
    const auto carried = [&] {
        const float reach = 0.25F * (metal::length(pen.drawing.step[0]) + metal::length(pen.drawing.step[1]));
        const float near = metal::max(pen.inside() - reach, 0.0F);
        const float far = metal::max(pen.inside() + reach, near);
        const float seen = metal::exp(-near / rim_reach) * exprel(-(far - near) / rim_reach);
        return metal::mix(1.0F, seen / exprel(-pen.half_width / rim_reach), rim);
    };
    return {pigment * film * touched * (rim > 0.0F ? carried() : 1.0F), water * film * touched, load, touched};
}

inline auto vector_medium::laid(const vector_page page, const Pen_place pen, const Page_place flat, const uint stroke, const metal::texture2d<float> heights) const -> Deposit {
    const Page_place followed = pen.stroke();
    const Page_place under = page.under(followed, flat);
    return deposit(pen, page.relief(under, tilt_reach * pen.drawing.onto(under, pen.lean), heights) + face(followed, stroke));
}

inline auto vector_medium::hidden(const Deposit laid) const -> float {
    const auto covered = [&] { return laid.touched * (1.0F - metal::exp(-laid.pigment / (laid.touched * hiding))); };
    return laid.touched <= 0.0F || laid.pigment <= 0.0F ? 0.0F : hiding > 0.0F ? covered() : laid.touched;
}

#endif
