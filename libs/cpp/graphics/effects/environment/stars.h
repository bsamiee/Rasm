#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/stars.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/particles/populations.h"
#include "graphics/shading/numerics/bessel.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { star_instrument_edges = 16, star_instrument_vanes = 12, star_instrument_samples = 32, star_instrument_rings = 512 };

typedef struct star_instrument {
    packed_float3 wavelength PARAMETER("m", 0.0F, 1.0F, "Middle of the red, green and blue bands") USUAL(4e-7F, 7e-7F);
    float bandwidth PARAMETER("1", 0.0F, 1.0F, "Width of a band over its middle");
    float aperture PARAMETER("m", 0.0F, 100.0F, "Diameter of the pupil, from corner to corner when it has edges");
    float obstruction PARAMETER("1", 0.0F, 1.0F, "Diameter of the central obstruction over the pupil's");
    float edge_angle PARAMETER("rad", -3.1415927F, 3.1415927F, "Turn of its first corner");
    float vane_width PARAMETER("m", 0.0F, 10.0F, "Thickness of the vanes holding the obstruction");
    float vane_angle PARAMETER("rad", -3.1415927F, 3.1415927F, "Turn of the first vane");
    float field PARAMETER("rad", 0.0F, 1.0F, "Half width of the sky the spread covers");
    uint32_t edges PARAMETER("1", 0, star_instrument_edges, "Edges of the pupil, 0 for a round one");
    uint32_t vanes PARAMETER("1", 0, star_instrument_vanes, "Vanes from the obstruction to the rim, evenly turned. Each makes two spikes at a right angle to it");
    uint32_t samples PARAMETER("1", 1, star_instrument_samples, "Points averaged over each texel, along a side");
} star_instrument;

typedef struct Star_drawing {
    metal_star_parameters stars;
    metal_packed_float3x2 frame MEANING("Pixels to places of the field");
    packed_float2 extent MEANING("Pixels of the target along each axis");
} Star_drawing;

static_assert(sizeof(star_instrument) == 52U && alignof(star_instrument) == 4U);
static_assert(sizeof(Star_drawing) == 776U && alignof(Star_drawing) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sinc(const float3 turn) -> float3 { return metal::select(metal::sin(turn) / turn, float3(1.0F), metal::abs(turn) < metal::sqrt(FLT_EPSILON)); }

static inline auto disc_transform(const float3 turn) -> float3 {
    return metal::select(2.0F * float3(bessel<1U>(turn.x), bessel<1U>(turn.y), bessel<1U>(turn.z)) / turn, float3(1.0F), metal::abs(turn) < metal::sqrt(FLT_EPSILON));
}

struct Pupil {
    star_instrument shape;
    float inner;
    float radius;
    float rim;
    float half_side;
    float whole;

    struct Turned {
        metal::float2x3 sum;
        float2 axis;
    };

    static auto of(const star_instrument given) -> Pupil {
        const float radius = 0.5F * given.aperture;
        const float half_turn = M_PI_F / float(metal::max(given.edges, 1U));
        const bool polygon = given.edges > 2U;
        const float2 corner = bearing(half_turn);
        const float area = polygon ? float(given.edges) * radius * radius * corner.x * corner.y : M_PI_F * radius * radius;
        return {given, radius * given.obstruction, radius, polygon ? radius * corner.x : radius, radius * corner.y, area};
    }

    auto open() const -> float { return whole - M_PI_F * inner * inner - float(shape.vanes) * shape.vane_width * (rim - inner); }

    auto rimmed(const float2 direction, const float3 scale) const -> metal::float2x3 {
        const float turn = math_tau / float(shape.edges);
        const metal::float2x2 onward = rotation(bearing(turn));
        const metal::float2x3 sum = fold(Steps<star_instrument_edges>(shape.edges), Turned{metal::float2x3(0.0F), bearing(shape.edge_angle + 0.5F * turn)}, [&](const uint, const Turned held) {
            const float3 across = metal::dot(direction, held.axis) * scale;
            const float3 along = metal::dot(direction, float2(-held.axis.y, held.axis.x)) * half_side * scale;
            const float3 weight = across * 2.0F * half_side * sinc(along);
            return Turned{held.sum + metal::float2x3(weight * metal::sin(across * rim), weight * metal::cos(across * rim)), onward * held.axis};
        }).sum;
        const float3 squared = metal::length_squared(direction) * scale * scale;
        const auto told = squared * radius * radius > FLT_EPSILON;
        const float3 divisor = metal::select(float3(1.0F), squared, told);
        return metal::float2x3(metal::select(float3(whole), sum[0] / divisor, told), metal::select(float3(0.0F), sum[1] / divisor, told));
    }

    auto vaned(const float2 direction, const float3 scale) const -> metal::float2x3 {
        const float half_length = 0.5F * (rim - inner);
        const metal::float2x2 onward = rotation(bearing(math_tau / float(metal::max(shape.vanes, 1U))));
        return fold(Steps<star_instrument_vanes>(shape.vanes), Turned{metal::float2x3(0.0F), bearing(shape.vane_angle)}, [&](const uint, const Turned held) {
            const float3 phase = metal::dot(direction, held.axis) * scale;
            const float3 beside = metal::dot(direction, float2(-held.axis.y, held.axis.x)) * 0.5F * shape.vane_width * scale;
            const float3 blocked = 2.0F * half_length * shape.vane_width * sinc(phase * half_length) * sinc(beside);
            const float3 middle = phase * (inner + half_length);
            return Turned{held.sum + metal::float2x3(blocked * metal::cos(middle), -blocked * metal::sin(middle)), onward * held.axis};
        }).sum;
    }

    auto energy(const float2 direction, const float3 wavelengths) const -> float3 {
        const float3 scale = math_tau / wavelengths;
        const float3 length = metal::length(direction) * scale;
        const auto round = [&] { return metal::float2x3(whole * disc_transform(length * radius), float3(0.0F)); };
        const metal::float2x3 opened = shape.edges > 2U ? rimmed(direction, scale) : round();
        const metal::float2x3 passed = opened - vaned(direction, scale);
        const float3 real = passed[0] - M_PI_F * inner * inner * disc_transform(length * inner);
        return (real * real + passed[1] * passed[1]) / (open() * wavelengths * wavelengths);
    }
};

// --- [DRAWS]

[[gnu::always_inline]] static inline auto element_bounds(const Star_drawing drawing, const population_element element) -> float4 {
    const float2 smear = star_smear(drawing.stars, float2(element.site), element.depth, element.scale);
    const float reach = star_reach(drawing.stars, element.size, element.gain, pixel_length(drawing.frame));
    return float2(element.site).xyxy + float4(metal::min(-smear, 0.0F) - reach, metal::max(-smear, 0.0F) + reach);
}

#endif
