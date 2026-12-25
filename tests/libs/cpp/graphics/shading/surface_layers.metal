#include <metal_stdlib>

#include "graphics/shading/fiber.h"
#include "graphics/shading/surface_layers.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint paths_per_thread = 64U;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto seen(const metal_surface_properties surface, const float3 view) { return shading::viewed(shading::layered(surface, metal::float3x3(1.0F), metal::float3x3(1.0F)), {view}); }

static inline auto draws(const uint lane, const uint path) -> float3 { return unit_draws(pcg(uint3(lane, path, 1U))); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void sampled_albedo_probe(device packed_float4* output [[buffer(0)]],
    const device metal_surface_properties* surfaces [[buffer(1)]],
    const device packed_float4* views [[buffer(2)]],
    constant uint& repeats [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const uint item = index / repeats;
    const auto response = seen(surfaces[item], float4(views[item]).xyz);
    const float4 sum = fold(Steps<paths_per_thread>(), float4(0.0F), [&](const uint path, const float4 held) {
        const shading::Sampled sampled = response.sample(draws(index, path));
        return held + float4(sampled.throughput, float(sampled.density > 0.0F));
    });
    output[index] = packed_float4(sum / float(paths_per_thread));
}

[[kernel]] void uniform_albedo_probe(device packed_float4* output [[buffer(0)]],
    const device metal_surface_properties* surfaces [[buffer(1)]],
    const device packed_float4* views [[buffer(2)]],
    constant uint& repeats [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const uint item = index / repeats;
    const auto response = seen(surfaces[item], float4(views[item]).xyz);
    const float4 sum = fold(Steps<paths_per_thread>(), float4(0.0F), [&](const uint path, const float4 held) {
        const float2 random = draws(index, path).xy;
        const shading::Scattered scattered = response.evaluate(shading::cone_offset(metal::float3x3(1.0F), 2.0F * random.y, random.x));
        return held + float4(scattered.value, scattered.density);
    });
    output[index] = packed_float4(sum * (4.0F * M_PI_F / float(paths_per_thread)));
}

[[kernel]] void fiber_probe(device packed_float2* output [[buffer(0)]],
    const device metal_fiber* fibers [[buffer(1)]],
    const device packed_float2* strikes [[buffer(2)]],
    constant uint& repeats [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const uint item = index / repeats;
    const float along = strikes[item].x;
    const float offset = strikes[item].y;
    const float3 axis(1.0F, 0.0F, 0.0F);
    const float3 forward(0.0F, 0.0F, 1.0F);
    const float3 normal = offset * metal::cross(forward, axis) + metal::sqrt(1.0F - offset * offset) * forward;
    const auto response = shading::Fiber{fibers[item], float3(0.0F), axis, normal}({.view = along * axis + metal::sqrt(1.0F - along * along) * forward});
    const float2 sum = fold(Steps<paths_per_thread>(), float2(0.0F), [&](const uint path, const float2 held) {
        const float2 random = draws(index, path).xy;
        const shading::Scattered scattered = response.evaluate(shading::cone_offset(metal::float3x3(1.0F), 2.0F * random.y, random.x));
        return held + float2(scattered.value.x, scattered.density);
    });
    output[index] = packed_float2(sum * (4.0F * M_PI_F / float(paths_per_thread)));
}

[[kernel]] void reciprocity_probe(device packed_float4* output [[buffer(0)]],
    const device metal_surface_properties* surfaces [[buffer(1)]],
    const device packed_float4* views [[buffer(2)]],
    const device packed_float4* lights [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const float3 view = float4(views[index]).xyz;
    const float3 light = float4(lights[index]).xyz;
    const float3 forward = seen(surfaces[index], view).evaluate(light).value / light.z;
    const float3 backward = seen(surfaces[index], light).evaluate(view).value / view.z;
    output[index] = packed_float4(forward.r, backward.r, forward.b, backward.b);
}

[[kernel]] void conductor_probe(device packed_float4* output [[buffer(0)]],
    const device packed_float4* indices [[buffer(1)]],
    const device float* cosines [[buffer(2)]],
    const uint index [[thread_position_in_grid]]) {
    const float4 optics(indices[index]);
    const auto constant_in = [&](const uint part) { return [=](const Wavelengths) { return float4(optics[part]); }; };
    const Conductor conductor = Conductor::measured(constant_in(0U), constant_in(1U));
    const Phasor recovered = conductor.refractive_index({float4(photopic_wavelength), 0.0F});
    output[index] = packed_float4(conductor(cosines[index]).x, recovered.real.x, recovered.imaginary.x, conductor.mean().x);
}
