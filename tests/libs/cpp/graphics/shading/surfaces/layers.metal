#include <metal_stdlib>

#include "graphics/shading/light/sources.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/fiber.h"
#include "graphics/shading/surfaces/layers.h"
#include "graphics/shading/surfaces/lit_surface.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint paths_per_thread = 64U;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto seen(const metal_surface_properties surface, const float3 view) {
    return shading::viewed(shading::layered(surface, metal::float3x3(1.0F), metal::float3x3(1.0F)), {view});
}

static inline auto draws(const uint lane, const uint path) -> float3 { return unit_draws(lane, path, 1U).xyz; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void albedo_probe(device packed_float4* output [[buffer(0)]],
    const device metal_surface_properties* surfaces [[buffer(1)]],
    const device packed_float4* views [[buffer(2)]],
    constant uint2& runs [[buffer(3)]],
    const uint count [[threads_per_grid]],
    const uint index [[thread_position_in_grid]]) {
    const uint lanes = count / runs.y;
    const uint lane = index % lanes;
    const uint item = lane / runs.x;
    const bool brute_force = index >= lanes;
    const auto response = seen(surfaces[item], float4(views[item]).xyz);
    const auto evaluate = [&](const float3 light) __attribute__((noinline)) { return response.evaluate(light); };
    const auto traced = [&](const float3 random) {
        const shading::Sampled sampled = response.sample(random, evaluate);
        return float4(sampled.throughput, float(sampled.density > 0.0F));
    };
    const auto brute = [&](const float3 random) {
        const shading::Scattered scattered = evaluate(shading::cap_direction(bearing(math_tau * random.x), 2.0F * random.y));
        return float4(scattered.value, scattered.density);
    };
    const float4 sum = fold(Steps<paths_per_thread>(), float4(0.0F), [&](const uint path, const float4 held) {
        const float3 random = draws(lane, path);
        return held + (brute_force ? brute(random) : traced(random));
    });
    output[index] = packed_float4(sum * (metal::select(1.0F, 4.0F * M_PI_F, brute_force) / float(paths_per_thread)));
}

[[kernel]] void mirrored_probe(device float* output [[buffer(0)]],
    const device metal_surface_properties* surfaces [[buffer(1)]],
    constant packed_float4& view [[buffer(2)]],
    constant uint& repeats [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const auto response = seen(surfaces[index / repeats], float4(view).xyz);
    output[index] = fold(Steps<paths_per_thread>(), 0.0F, [&](const uint path, const float held) { return held + response.sample(draws(index, path)).mirrored.x; }) / float(paths_per_thread);
}

[[kernel]] void lamp_probe(device packed_float2* output [[buffer(0)]],
    const device metal_surface_properties* surfaces [[buffer(1)]],
    const device packed_float4* views [[buffer(2)]],
    const device metal_light* lamps [[buffer(3)]],
    constant uint& repeats [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    const uint item = index / repeats;
    const auto response = seen(surfaces[item], float4(views[item]).xyz);
    const shading::Surroundings around{shading::Studio{}, shading::Lamps<1U, const device metal_light*>{lamps + item, 1U}, float3(0.0F)};
    const float3 sampled = response.illuminated<paths_per_thread>(shading::Light{lamps[item]}, float3(0.0F), sample_sequence(uint2(index, 0U), 0U, 0U, paths_per_thread));
    output[index] = packed_float2(response.lit(around).radiance.x, sampled.x);
}

[[kernel]] void divided_probe(device packed_float2* output [[buffer(0)]],
    const device metal_surface_properties* surfaces [[buffer(1)]],
    const device packed_float4* views [[buffer(2)]],
    const device packed_float4* sides [[buffer(3)]],
    constant uint& repeats [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    struct Divided_room {
        float3 side;

        auto arriving(const shading::Mirror_lobe lobe) const -> float3 {
            const float3 across(metal::dot(side, lobe.from_cosine(float3(1.0F, 0.0F, 0.0F))), metal::dot(side, lobe.from_cosine(float3(0.0F, 1.0F, 0.0F))), metal::dot(side, lobe.axis));
            return float3(0.5F + 0.5F * safe_normalize(across).z);
        }
    };

    const uint item = index / repeats;
    const float3 side = float4(sides[item]).xyz;
    const auto response = seen(surfaces[item], float4(views[item]).xyz);
    const auto lit = [&](const float3 toward) { return response.lit(shading::Surroundings{Divided_room{toward}, shading::Lamps<1U>{nullptr, 0U}, float3(0.0F)}).radiance.x; };
    const float2 sampled = fold(Steps<paths_per_thread>(), float2(0.0F), [&](const uint path, const float2 held) {
        const shading::Sampled traced = response.sample(draws(index, path));
        return held + traced.throughput.x * float2(float(metal::dot(traced.direction, side) > 0.0F), 1.0F);
    });
    output[index] = packed_float2(0.5F * lit(side) / lit(float3(0.0F)), sampled.x / sampled.y);
}

[[kernel]] void window_probe(device packed_float2* output [[buffer(0)]],
    constant metal_surface_properties& surface [[buffer(1)]],
    constant packed_float4& view [[buffer(2)]],
    const device metal_light* windows [[buffer(3)]],
    constant uint& repeats [[buffer(4)]],
    const metal::texture2d<float> panes [[texture(0)]],
    const uint index [[thread_position_in_grid]]) {
    const metal_surface_properties held = surface;
    const auto response = seen(held, float4(view).xyz);
    const metal_light window = with<&metal_light::picture>(metal_light(windows[index / repeats]), panes);
    const shading::Surroundings around{shading::Studio{}, shading::Lamps<1U, const thread metal_light*>{&window, 1U}, float3(0.0F)};
    const float3 sampled = response.illuminated<paths_per_thread>(shading::Light{window}, float3(0.0F), sample_sequence(uint2(index, 0U), 0U, 0U, paths_per_thread));
    output[index] = packed_float2(response.lit(around).radiance.x, sampled.x);
}

[[kernel]] void sheet_probe(device float* output [[buffer(0)]],
    constant metal_surface_properties& surface [[buffer(1)]],
    const device packed_float4* views [[buffer(2)]],
    const device metal_light* lamps [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const shading::Tangent_plane plane{float3(1.0F, 0.0F, 0.0F), float3(0.0F, -1.0F, 0.0F), float3(0.0F, 0.0F, 1.0F)};
    const shading::Surface_relief relief{.base = {.mean = float2(0.2F, 0.1F)}, .coat = {.mean = float2(-0.1F, 0.05F)}};
    const shading::Surroundings around{shading::Studio{}, shading::Lamps<1U, const device metal_light*>{lamps + index, 1U}, float3(0.0F)};
    const metal_surface_properties held = surface;
    const float3 toward = float4(views[index]).xyz;
    output[index] = shading::Lit_surface::facing(held, relief, plane, toward).lit(around, toward, 1.0F, 1.0F).radiance.x;
}

[[kernel]] void wall_probe(device packed_float2* output [[buffer(0)]],
    constant metal_surface_properties& surface [[buffer(1)]],
    const device packed_float4* walls [[buffer(2)]],
    constant packed_float4& view [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const float4 wall(walls[index]);
    const metal_surface_properties held = surface;
    const float3 toward = float3(1.0F, 1.0F, wall.z) * float4(view).xyz;
    const shading::Tangent_plane plane{float3(1.0F, 0.0F, 0.0F), float3(0.0F, -1.0F, 0.0F), float3(0.0F, 0.0F, 1.0F)};
    const auto at = shading::Lit_surface::facing(held, {.wall = float4(-wall.x, 0.0F, 0.0F, 0.0F), .wall_depth = wall.y}, plane, toward, {}, wall.w > 0.0F);
    const auto seen_along = [&](const float3 leaving) {
        const metal_light lamp{.shape = metal_light_shape_distant, .center = packed_float3(leaving), .angular_radius = 0.04F, .radiance = packed_float3(1.0F)};
        const shading::Surroundings around{shading::Studio{}, shading::Lamps<1U, const thread metal_light*>{&lamp, 1U}, float3(0.0F)};
        return at.walks ? at.viewed_from(toward, 1.0F).evaluate(refracted(leaving, float3(0.0F, 0.0F, 1.0F), held.ior)).value.x : at.lit(around, toward, 1.0F, 1.0F).radiance.x;
    };
    output[index] = packed_float2(seen_along(-toward), seen_along(float3(1.0F, 1.0F, -1.0F) * toward));
}

[[kernel]] void glint_probe(device float* output [[buffer(0)]],
    const device packed_float4* footprints [[buffer(1)]],
    const device float* shares [[buffer(2)]],
    constant packed_float4& crowds [[buffer(3)]],
    constant uint& repeats [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    constexpr float3 facing(0.0F, 0.0F, 1.0F);
    const float4 steps(footprints[index / repeats]);
    const auto flakes = shading::Flakes::of(crowds.x, crowds.z).mixed(shading::Flakes::of(crowds.y, crowds.z), shares[index / repeats]);
    output[index] = shading::Glints{draws(index, 0U).xy, metal::float2x2(steps.xy, steps.zw), flakes}(shading::Microfacets::rough(crowds.w).distribution(facing), facing, 0.0F);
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
        const shading::Scattered scattered = response.evaluate(shading::cap_direction(bearing(math_tau * random.x), 2.0F * random.y));
        return held + float2(scattered.value.x, scattered.density);
    });
    output[index] = packed_float2(sum * (4.0F * M_PI_F / float(paths_per_thread)));
}

[[kernel]] void reciprocity_probe(device packed_float4* output [[buffer(0)]],
    const device metal_surface_properties* surfaces [[buffer(1)]],
    const device packed_float4* views [[buffer(2)]],
    const device packed_float4* lights [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const uint item = index / 2U;
    const float3 ends[] = {float4(views[item]).xyz, float4(lights[item]).xyz};
    const float3 light = ends[1U - index % 2U];
    output[index] = packed_float4(packed_float3(seen(surfaces[item], ends[index % 2U]).evaluate(light).value / light.z), 1.0F);
}

[[kernel]] void conductor_probe(
    device packed_float4* output [[buffer(0)]], const device packed_float4* indices [[buffer(1)]], const device float* cosines [[buffer(2)]], const uint index [[thread_position_in_grid]]) {
    const float4 optics(indices[index]);
    const auto constant_in = [&](const uint part) { return [=](const Wavelengths) { return float4(optics[part]); }; };
    const Conductor conductor = Conductor::measured(constant_in(0U), constant_in(1U));
    const Phasor recovered = conductor.refractive_index({float4(photopic_wavelength), 0.0F});
    output[index] = packed_float4(conductor(cosines[index]).x, recovered.real.x, recovered.imaginary.x, conductor.mean().x);
}
