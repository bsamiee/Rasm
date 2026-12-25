#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"
#include "../../shading/stars.h"
#include "../particles/populations.h"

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

static inline auto sinc(const float turn) -> float { return metal::abs(turn) < metal::sqrt(FLT_EPSILON) ? 1.0F : metal::sin(turn) / turn; }

static inline auto disc_transform(const float turn) -> float {
    const float at = metal::abs(turn);
    const auto near = [&] {
        const float y = at * at;
        const float above = 72362614232.0F + y * (-7895059235.0F + y * (242396853.1F + y * (-2972611.439F + y * (15704.48260F - y * 30.16036606F))));
        const float below = 144725228442.0F + y * (2300535178.0F + y * (18583304.74F + y * (99447.43394F + y * (376.9991397F + y))));
        return above / below;
    };
    const auto far = [&] {
        const float z = 8.0F / at;
        const float y = z * z;
        const float2 waves(1.0F + y * (0.00183105F + y * -0.00003516396496F), 0.04687499995F + y * (-0.0002002690873F + y * 0.000008449199096F));
        const float phase = at - 0.75F * M_PI_F;
        return metal::sqrt(M_2_PI_F / at) * (metal::cos(phase) * waves.x - z * metal::sin(phase) * waves.y) / at;
    };
    return 2.0F * (at < 8.0F ? near() : far());
}

struct Pupil {
    star_instrument shape;
    float radius;
    float inner;

    Pupil(const star_instrument given)
        : shape(given), radius(0.5F * given.aperture), inner(0.5F * given.aperture * given.obstruction) {}

    auto rim() const -> float { return shape.edges > 2U ? radius * metal::cos(M_PI_F / float(shape.edges)) : radius; }

    auto open() const -> float {
        const float sides = float(shape.edges);
        const float whole = shape.edges > 2U ? 0.5F * sides * radius * radius * metal::sin(math_tau / sides) : M_PI_F * radius * radius;
        return whole - M_PI_F * inner * inner;
    }

    auto area() const -> float { return open() - float(shape.vanes) * shape.vane_width * (rim() - inner); }

    auto rimmed(const float2 wave) const -> float2 {
        const float squared = metal::length_squared(wave);
        const float turn = math_tau / float(shape.edges);
        const float half_side = radius * metal::sin(0.5F * turn);
        const float2 sum = fold(Steps<star_instrument_edges>(shape.edges), float2(0.0F), [&](const uint index, const float2 held) {
            const float2 out = bearing(shape.edge_angle + (float(index) + 0.5F) * turn);
            const float across = metal::dot(wave, out);
            const float phase = across * rim();
            return held + float2(metal::sin(phase), metal::cos(phase)) * (across * 2.0F * half_side * sinc(metal::dot(wave, float2(-out.y, out.x)) * half_side));
        });
        return squared * radius * radius > FLT_EPSILON ? sum / squared : float2(open() + M_PI_F * inner * inner, 0.0F);
    }

    auto vaned(const float2 wave) const -> float2 {
        const float half_length = 0.5F * (rim() - inner);
        return fold(Steps<star_instrument_vanes>(shape.vanes), float2(0.0F), [&](const uint index, const float2 held) {
            const float2 along = bearing(shape.vane_angle + float(index) * math_tau / float(shape.vanes));
            const float phase = metal::dot(wave, along);
            const float blocked = 2.0F * half_length * shape.vane_width * sinc(phase * half_length) * sinc(metal::dot(wave, float2(-along.y, along.x)) * 0.5F * shape.vane_width);
            return held + blocked * bearing(phase * (inner + half_length));
        });
    }

    auto energy(const float2 direction, const float wavelength) const -> float {
        const float2 wave = direction * (math_tau / wavelength);
        const float length = metal::length(wave);
        const float2 whole = shape.edges > 2U ? rimmed(wave) : float2(M_PI_F * radius * radius * disc_transform(length * radius), 0.0F);
        const float2 passed = whole - float2(M_PI_F * inner * inner * disc_transform(length * inner), 0.0F) - vaned(wave);
        return metal::length_squared(passed) / (area() * wavelength * wavelength);
    }
};

// --- [DRAWS]

static inline auto element_bounds(const Star_drawing drawing, const population_element element) -> float4 {
    const float2 smear = star_smear(drawing.stars, float2(element.site), element.depth, element.scale);
    const float reach = star_reach(drawing.stars, element.size, element.gain, pixel_length(drawing.frame));
    return float2(element.site).xyxy + float4(metal::min(-smear, 0.0F) - reach, metal::max(-smear, 0.0F) + reach);
}

#endif
