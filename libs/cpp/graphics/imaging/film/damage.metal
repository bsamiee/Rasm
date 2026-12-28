#include <metal_stdlib>

#include "damage.h"
#include "emulsions.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void film_damage(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> dyes [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant Film_damage& parameters [[buffer(0)]]) {
    const uint2 at = grid_position();
    const constant Film_marks* const marks = reinterpret_cast<const constant Film_marks*>(&parameters + 1);
    output.write(damaged(dyes.read(at), at, parameters, marks, Film_table{table}.depths(parameters.format.stage)), at);
}

[[stitchable]] auto picture_damage(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    return damaged(color, position, parameters_of<Picture_damage>(step), reinterpret_cast<const device Film_marks*>(payload_after<Picture_damage>(step)));
}

[[kernel]] void flicker_stops(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Flicker_stops& parameters [[buffer(0)]]) {
    output.write(flicker_stops(parameters), grid_position());
}

[[stitchable]] auto flicker_gain(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(color.rgb * metal::exp2(parameters_of<Flicker_gain>(step).stops.read(uint2(0U)).x), color.a);
}

[[kernel]] void film_gate(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::sample> picture [[texture(1)]], constant Film_gate& gate [[buffer(0)]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
    constexpr uint most = 16U;
    const uint2 at = grid_position();
    const uint field = seeded(gate.seed);
    const auto wander = [&](const uint axis) { return 3.0F * gradient_noise(gate.phase, branch(field, axis)); };
    const float lifted = gate.breathing * wander(2U);
    const float pixel = gate.format.pixel;
    const float2 middle = 0.5F * float2(gate.frame);
    const float2 center = shading::sample_position(at + uint2(gate.origin.x, gate.origin.y)) * pixel - middle;
    const float2 shift = float2(gate.weave) * float2(wander(0U), wander(1U)) + float2(0.0F, gate.jump * normal_draws(int4(int(gate.index), 0, 0, 0), field).x);
    const float2 place = shading::sample_position(at) + (center * (lifted / gate.focal_length) - shift) / pixel;
    const float radius = 0.5F * metal::abs(lifted) * gate.defocus / pixel;
    const uint taps = radius > 0.0F ? most : 1U;
    const float4 seen = fold(Steps<most>(taps), float4(0.0F), [&](const uint tap, const float4 sum) {
        return sum + picture.sample(linear, place + radius * metal::sqrt((float(tap) + 0.5F) / float(taps)) * bearing(math_golden_angle * float(tap)));
    }) / float(taps);
    const float edge = shape_sample(rounded_box(middle * gate.opening, gate.corner), center).distance;
    output.write(float4(seen.rgb * shape_coverage(edge, metal::max(gate.edge, pixel)), seen.a), at);
}
