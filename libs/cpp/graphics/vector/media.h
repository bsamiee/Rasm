#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/paper.h"
#include "graphics/shading/primitives.h"

#include "outlines.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#else
#include <stddef.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Page_place {
    float2 at;
    metal::float2x2 step;

    auto onto(const Page_place other, const float2 way) const -> float2 { return other.step * safe_div(float2(wedge(way, step[1]), wedge(step[0], way)), float2(wedge(step[0], step[1]))); }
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

#endif

// --- [PAGE]

typedef enum __attribute__((enum_extensibility(closed))) vector_page_space : uint32_t {
    vector_page_space_drawing MEANING("Under the drawing, in its units, and moved with it"),
    vector_page_space_view MEANING("On the screen, in pixels, while a model turns under it"),
    vector_page_space_stroke MEANING("Along each stroke and across it, in units of the drawing")
} vector_page_space;

typedef struct SUBJECT(relief) vector_page {
    packed_float3 origin PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Point of its space at the corner of the page");
    packed_float3 across PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Distance to the right on the page for a unit along each axis of that space");
    packed_float3 down PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Distance down the page for a unit along each axis of that space");
    float unit PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Length on the page of a unit of the drawing, which places along a stroke are measured in");
    vector_page_space space MEANING("Where the page lies");
    shading_paper_tooth tooth MEANING("Height of its face, laid along the first of those ways");
#ifdef __METAL_VERSION__
    auto at(const float3 point, const float3 right, const float3 below) const -> Page_place {
        const auto measured = [&](const float3 way) { return float2(metal::dot(float3(across), way), metal::dot(float3(down), way)); };
        return {measured(point - float3(origin)), metal::float2x2(measured(right), measured(below))};
    }

    auto under(const Page_place stroke, const Page_place flat) const -> Page_place {
        const auto wrapped = [&] { return at(float3(stroke.at / unit, 0.0F), float3(stroke.step[0] / unit, 0.0F), float3(stroke.step[1] / unit, 0.0F)); };
        return space == vector_page_space_stroke ? wrapped() : flat;
    }
#endif
} vector_page;

static_assert(sizeof(vector_page) == 44U + sizeof(shading_paper_tooth) && alignof(vector_page) == 4U && __builtin_offsetof(vector_page, unit) == 36U && __builtin_offsetof(vector_page, tooth) == 44U);

// --- [MEDIUM]

typedef struct SUBJECT(form) vector_medium {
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
    float sides PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pressure lost at the sides of a mark, as a round brush presses hardest in its middle, so a dry stroke opens from there");
    uint32_t seed SEED("Draw of the point's face");
    float bite PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Full width added by one immersion in acid, zero for a continuous width") USUAL(0.0F, 0.0002F);
    float burr PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the soft ink fringe held by the raised edge of a drypoint groove") USUAL(0.0F, 0.0002F);
#ifdef __METAL_VERSION__
    auto face(const Page_place place, const uint stroke) const -> Paper_relief {
        constexpr float persistence = 0.5F;
        constexpr float lacunarity = 2.03F;
        const auto grained = [&] {
            return grained_relief(branch(seed, stroke), Dual<2>::diagonal(1.0F / float2(grain_size)), {grain_detail, persistence, lacunarity, 0.0F, 0.0F, 0.0F}, place.at, place.step, grain);
        };
        return grain > 0.0F ? grained() : Paper_relief{};
    }

    auto deposit(const Pen_place pen, const Paper_relief& relief) const -> Deposit {
        constexpr float rarest = 0x1p-24F;
        constexpr float meters = 1.0e-6F;
        const auto printed = [&] {
            const float pixel = 0.5F * (metal::length(pen.drawing.step[0]) + metal::length(pen.drawing.step[1]));
            const float bitten = bite > 0.0F ? 0.5F * bite * metal::floor(2.0F * pen.half_width / bite) : pen.half_width;
            const float inset = metal::max(pen.half_width - bitten, 0.0F);
            const float inside = pen.inside() - inset;
            const float cut = inset > 0.0F ? metal::saturate(0.5F + safe_div(inside, pixel)) : 1.0F;
            return bitten > 0.0F ? cut * (burr > 0.0F ? metal::smoothstep(0.0F, burr, inside + 0.5F * pixel) : 1.0F) : 0.0F;
        };
        const float coverage = (bite > 0.0F || burr > 0.0F) && metal::isfinite(pen.half_width) ? printed() : 1.0F;
        const float outward = 1.0F - metal::saturate(safe_div(pen.inside(), pen.half_width));
        const float force = metal::powr(metal::saturate(pen.pressure), response) * (1.0F - tilt_loss * metal::saturate(metal::length(pen.lean))) * (1.0F - sides * outward * outward);
        const float load = spending > 0.0F ? metal::exp(-metal::max(pen.along, 0.0F) / spending) : 1.0F;
        const float dwelling = speed > 0.0F ? 2.0F * speed / (speed + metal::max(pen.speed, 0.0F)) : 1.0F;
        const auto pooled = [&] { return metal::dot(float2(pooling), metal::exp(-metal::max(float2(pen.along, pen.remaining), 0.0F) / pool_reach)); };
        const float film = load * dwelling * (1.0F + (pool_reach > 0.0F ? pooled() : 0.0F));
        const float blunted = softness * softness;
        const float spread = relief.whole.variance + blunted;
        const auto touching = [&] {
            const float grip = compliance * force * metal::rsqrt(metal::max(relief.whole.slope_variance(), FLT_MIN));
            const float share = metal::clamp(1.0F - 2.0F * normal_survival(2.0F * grip), rarest, 1.0F - rarest);
            const float level = -metal::sqrt(spread) * normal_quantile(share) - meters * water * film;
            return normal_survival((level - relief.seen.value) * metal::rsqrt(metal::max(relief.seen.variance + blunted, FLT_MIN)));
        };
        const float touched = force <= 0.0F ? 0.0F : coverage * (spread > 0.0F ? touching() : 1.0F);
        const auto carried = [&] {
            const float reach = 0.25F * (metal::length(pen.drawing.step[0]) + metal::length(pen.drawing.step[1]));
            const float near = metal::max(pen.inside() - reach, 0.0F);
            const float far = metal::max(pen.inside() + reach, near);
            const float seen = metal::exp(-near / rim_reach) * exprel(-(far - near) / rim_reach);
            return metal::mix(1.0F, seen / exprel(-pen.half_width / rim_reach), rim);
        };
        return {pigment * film * touched * (rim > 0.0F ? carried() : 1.0F), water * film * touched, load, touched};
    }

    auto laid(const vector_page page, const Pen_place& pen, const Page_place& flat, const uint stroke, const metal::texture2d<float> heights) const -> Deposit;

    auto hidden(const Deposit laid) const -> float {
        const auto covered = [&] { return laid.touched * -expm1(-laid.pigment / (laid.touched * hiding)); };
        return laid.touched <= 0.0F || laid.pigment <= 0.0F ? 0.0F : hiding > 0.0F ? covered() : laid.touched;
    }
#endif
} vector_medium;

static_assert(sizeof(vector_medium) == 92U && alignof(vector_medium) == 4U);
static_assert(__builtin_offsetof(vector_medium, grain_size) == 24U && __builtin_offsetof(vector_medium, pooling) == 56U && __builtin_offsetof(vector_medium, seed) == 80U);

// --- [DEPOSIT]

typedef struct vector_deposit_request {
    packed_float3x2 frame MEANING("Pixels to units of the drawing");
    packed_float4 color MEANING("Straight color of the pigment. Its opacity multiplies what the medium hides");
    float length PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Length of the stroke, whose end the pen lifts at");
    uint32_t stroke MEANING("Number of the stroke, which sets its grain apart from that of others");
    uint32_t sample_count
        MEANING("Rows of vector_pen_sample along the stroke, whose pressure, lean and speed the pen has at each place. Below 2 it keeps the pressure and lean of the coverage picture");
} vector_deposit_request;

static_assert(sizeof(vector_deposit_request) == 52U && alignof(vector_deposit_request) == 4U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) vector_deposit_role : uint32_t {
    vector_deposit_role_picture,
    vector_deposit_role_deposits,
    vector_deposit_role_contacts,
    vector_deposit_role_strokes,
    vector_deposit_role_places,
    vector_deposit_role_earlier,
    vector_deposit_role_heights
} vector_deposit_role;

typedef struct vector_deposit {
    vector_medium medium;
    vector_page page;
    vector_deposit_request request;
    const vector_pen_sample* _Nullable samples;
} vector_deposit;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Draws from coverage, pressure and lean, and optional stroke places, in the stated medium. Deposits and contacts feed a step of a painting") size_t vector_deposit_plan(
    const vector_deposit* _Nonnull deposit, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto leaned(const Paper_relief relief, const float2 lead) -> Paper_relief {
    const auto met = [&](const Dual<2> level) {
        return with<&Dual<2>::value, &Dual<2>::variance>(level, level.value + metal::dot(lead, level.slope), level.variance + metal::dot(lead, level.slope_covariance * lead));
    };
    return {met(relief.seen), met(relief.whole)};
}

inline auto vector_medium::laid(const vector_page page, const Pen_place& pen, const Page_place& flat, const uint stroke, const metal::texture2d<float> heights) const -> Deposit {
    const Page_place followed = pen.stroke();
    const Page_place under = page.under(followed, flat);
    return deposit(pen, leaned(page.tooth(under.at, under.step, heights), tilt_reach * pen.drawing.onto(under, pen.lean)) + face(followed, stroke));
}

#endif
