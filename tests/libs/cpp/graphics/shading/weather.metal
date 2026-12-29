#include <metal_stdlib>

#include "graphics/shading/random/hash.h"
#include "graphics/shading/weather.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void rain_rings_probe(
    device packed_float4* output [[buffer(0)]], constant shading_weather_precipitation& fall [[buffer(1)]], constant float& footprint [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const float4 draw = unit_draws(int4(int(index), 0, 0, 0), 3U);
    const Dual<2> surface = shading_weather_rings::of(fall)(20.0F * draw.xy, 400.0F * draw.z, footprint);
    output[index] = packed_float4(surface.value * surface.value, metal::length_squared(surface.slope), surface.variance, surface.slope_variance());
}
