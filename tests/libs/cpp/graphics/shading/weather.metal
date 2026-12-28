#include <metal_stdlib>

#include "graphics/shading/random/hash.h"
#include "graphics/shading/weather.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto scattered_draw(const uint index) -> float4 { return unit_draws(int4(int(index), 0, 0, 0), 3U); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void rain_rings_probe(
    device packed_float4* output [[buffer(0)]], constant shading_weather_precipitation& fall [[buffer(1)]], constant float& footprint [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const float4 draw = scattered_draw(index);
    const Dual<2> surface = Rain_rings::of(fall)(20.0F * draw.xy, 400.0F * draw.z, footprint);
    output[index] = packed_float4(surface.value * surface.value, metal::length_squared(surface.slope), surface.variance, surface.slope_variance());
}

[[kernel]] void gust_probe(
    device packed_float4* output [[buffer(0)]], constant shading_weather_wind& wind [[buffer(1)]], constant float& elapsed [[buffer(2)]], uint index [[thread_position_in_grid]]) {
    const float4 draw = scattered_draw(index);
    const shading_weather_wind held = wind;
    const float3 point(4000.0F * draw.x, 10.0F, 4000.0F * draw.y);
    const float3 now = held(point, 0.0F);
    output[index] = packed_float4(packed_float3(now), metal::distance(now, held(point + elapsed * float3(held.velocity), elapsed)));
}
