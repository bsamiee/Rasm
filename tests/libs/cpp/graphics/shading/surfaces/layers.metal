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

[[gnu::always_inline]] static inline auto seen(const shading_surface_properties surface, const float3 view) {
    return graphics::shading::bsdf(graphics::shading::layered(surface, metal::float3x3(1.0F), metal::float3x3(1.0F)), {view});
}

static inline auto draws(const uint lane, const uint path) -> float3 { return unit_draws(lane, path, 1U).xyz; }

template <typename Response>
[[gnu::always_inline]] static inline auto sampled_light(const Response response, const graphics::shading::Light lamp, const uint key) -> float3 {
    const auto evaluate = [&](const float3 light) { return response.evaluate(light); };
    return fold(Steps<paths_per_thread>(), float3(0.0F), [&](const uint path, const float3 sum) {
        const float3 random = sample_sequence(uint2(key, 0U), 0U, 0U, paths_per_thread).triple(path);
        const auto placed = lamp.sample(float3(0.0F), random.yz);
        const graphics::shading::Bsdf_value seen = evaluate(placed.direction);
        const graphics::shading::Bsdf_sample traced = response.sample(random, evaluate);
        const auto found = lamp.found(float3(0.0F), traced.direction);
        return sum + seen.value * placed.radiance * safe_div(1.0F, placed.density + seen.density) + traced.throughput * found.radiance * safe_div(traced.density, traced.density + found.density);
    }) / float(paths_per_thread);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void albedo_probe(device packed_float4* output [[buffer(0)]],
    const device shading_surface_properties* surfaces [[buffer(1)]],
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
        const graphics::shading::Bsdf_sample sampled = response.sample(random, evaluate);
        return float4(sampled.throughput, float(sampled.density > 0.0F));
    };
    const auto brute = [&](const float3 random) {
        const graphics::shading::Bsdf_value scattered = evaluate(graphics::shading::cap_direction(bearing(math_tau * random.x), 2.0F * random.y));
        return float4(scattered.value, scattered.density);
    };
    const float4 sum = fold(Steps<paths_per_thread>(), float4(0.0F), [&](const uint path, const float4 held) {
        const float3 random = draws(lane, path);
        return held + (brute_force ? brute(random) : traced(random));
    });
    output[index] = packed_float4(sum * (metal::select(1.0F, 4.0F * M_PI_F, brute_force) / float(paths_per_thread)));
}

[[kernel]] void lamp_probe(device packed_float2* output [[buffer(0)]],
    const device shading_surface_properties* surfaces [[buffer(1)]],
    const device packed_float4* views [[buffer(2)]],
    const device shading_light* lamps [[buffer(3)]],
    constant uint& repeats [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    const uint item = index / repeats;
    const auto response = seen(surfaces[item], float4(views[item]).xyz);
    const graphics::shading::Surroundings around{graphics::shading::Studio{}, graphics::shading::Lamps<1U, const device shading_light*>{lamps + item, 1U}, float3(0.0F)};
    const float3 sampled = sampled_light(response, graphics::shading::Light{lamps[item]}, index);
    output[index] = packed_float2(response.lobes.lit(around).radiance.x, sampled.x);
}

[[kernel]] void divided_probe(device packed_float2* output [[buffer(0)]],
    const device shading_surface_properties* surfaces [[buffer(1)]],
    const device packed_float4* views [[buffer(2)]],
    const device packed_float4* sides [[buffer(3)]],
    constant uint& repeats [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    struct Divided_room {
        float3 side;

        auto arriving(const graphics::shading::Mirror_lobe lobe) const -> float3 {
            const float3 across(metal::dot(side, lobe.from_cosine(float3(1.0F, 0.0F, 0.0F))), metal::dot(side, lobe.from_cosine(float3(0.0F, 1.0F, 0.0F))), metal::dot(side, lobe.axis));
            return float3(0.5F + 0.5F * safe_normalize(across).z);
        }
    };

    const uint item = index / repeats;
    const float3 side = float4(sides[item]).xyz;
    const auto response = seen(surfaces[item], float4(views[item]).xyz);
    const auto lit = [&](const float3 toward) __attribute__((noinline)) {
        return response.lobes.lit(graphics::shading::Surroundings{Divided_room{toward}, graphics::shading::Lamps<1U>{nullptr, 0U}, float3(0.0F)}).radiance.x;
    };
    const float2 sampled = fold(Steps<paths_per_thread>(), float2(0.0F), [&](const uint path, const float2 held) {
        const graphics::shading::Bsdf_sample traced = response.sample(draws(index, path), [&](const float3 light) { return response.evaluate(light); });
        return held + traced.throughput.x * float2(float(metal::dot(traced.direction, side) > 0.0F), 1.0F);
    });
    output[index] = packed_float2(0.5F * lit(side) / lit(float3(0.0F)), sampled.x / sampled.y);
}

[[kernel]] void window_probe(device packed_float2* output [[buffer(0)]],
    constant shading_surface_properties& surface [[buffer(1)]],
    constant packed_float4& view [[buffer(2)]],
    const device shading_light* windows [[buffer(3)]],
    constant uint& repeats [[buffer(4)]],
    const metal::texture2d<float> panes [[texture(0)]],
    const uint index [[thread_position_in_grid]]) {
    const shading_surface_properties held = surface;
    const auto response = seen(held, float4(view).xyz);
    const shading_light window = with<&shading_light::picture>(shading_light(windows[index / repeats]), panes);
    const graphics::shading::Surroundings around{graphics::shading::Studio{}, graphics::shading::Lamps<1U, const thread shading_light*>{&window, 1U}, float3(0.0F)};
    const float3 sampled = sampled_light(response, graphics::shading::Light{window}, index);
    output[index] = packed_float2(response.lobes.lit(around).radiance.x, sampled.x);
}

[[kernel]] void wall_probe(device packed_float2* output [[buffer(0)]],
    constant shading_surface_properties& surface [[buffer(1)]],
    const device packed_float4* walls [[buffer(2)]],
    constant packed_float4& view [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const float4 wall(walls[index]);
    const shading_surface_properties held = surface;
    const float3 toward = float3(1.0F, 1.0F, wall.z) * float4(view).xyz;
    const graphics::shading::Tangent_plane plane{float3(1.0F, 0.0F, 0.0F), float3(0.0F, -1.0F, 0.0F), float3(0.0F, 0.0F, 1.0F)};
    const auto at = graphics::shading::Lit_surface::facing(held, {.wall = float4(-wall.x, 0.0F, 0.0F, 0.0F), .wall_depth = wall.y}, plane, toward, {}, wall.w > 0.0F);
    const auto seen_along = [&](const float3 leaving) __attribute__((noinline)) {
        const shading_light lamp{.shape = shading_light_shape_distant, .center = packed_float3(leaving), .angular_radius = 0.04F, .radiance = packed_float3(1.0F)};
        const graphics::shading::Surroundings around{graphics::shading::Studio{}, graphics::shading::Lamps<1U, const thread shading_light*>{&lamp, 1U}, float3(0.0F)};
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
    const auto flakes = graphics::shading::Flakes::of(crowds.x, crowds.z).mixed(graphics::shading::Flakes::of(crowds.y, crowds.z), shares[index / repeats]);
    output[index] = graphics::shading::Glints{draws(index, 0U).xy, metal::float2x2(steps.xy, steps.zw), flakes}(graphics::shading::Microfacets::rough(crowds.w).distribution(facing), facing, 0.0F);
}

[[kernel]] void fiber_probe(device packed_float2* output [[buffer(0)]],
    const device shading_surface_fiber* fibers [[buffer(1)]],
    const device packed_float2* strikes [[buffer(2)]],
    constant uint& repeats [[buffer(3)]],
    const uint index [[thread_position_in_grid]]) {
    const uint item = index / repeats;
    const float along = strikes[item].x;
    const float offset = strikes[item].y;
    const float3 axis(1.0F, 0.0F, 0.0F);
    const float3 forward(0.0F, 0.0F, 1.0F);
    const float3 normal = offset * metal::cross(forward, axis) + metal::sqrt(1.0F - offset * offset) * forward;
    const auto response = graphics::shading::Fiber{fibers[item], float3(0.0F), axis, normal}({.view = along * axis + metal::sqrt(1.0F - along * along) * forward});
    const float2 sum = fold(Steps<paths_per_thread>(), float2(0.0F), [&](const uint path, const float2 held) {
        const float2 random = draws(index, path).xy;
        const graphics::shading::Bsdf_value scattered = response.evaluate(graphics::shading::cap_direction(bearing(math_tau * random.x), 2.0F * random.y));
        return held + float2(scattered.value.x, scattered.density);
    });
    output[index] = packed_float2(sum * (4.0F * M_PI_F / float(paths_per_thread)));
}

[[kernel]] void reciprocity_probe(device packed_float4* output [[buffer(0)]],
    const device shading_surface_properties* surfaces [[buffer(1)]],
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
