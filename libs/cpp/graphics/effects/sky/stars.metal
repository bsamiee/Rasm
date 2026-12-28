#include "air.h"
#include "graphics/effects/particles/sprites.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "picture.h"
#include "stars.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_star_list(device effect_sky_star* const output [[buffer(0)]], constant effect_sky_night& night [[buffer(1)]]) {
    const uint index = grid_index().x;
    output[index] = star_drawn(night, index);
}

[[kernel]] void effect_star_sprites(device effect_sprite* const output [[buffer(0)]],
    const device effect_sky_star* const stars [[buffer(1)]],
    metal::texture2d<float> depths [[texture(0)]],
    metal::texture2d<float> cover [[texture(1)]],
    constant effect_sky_night& night [[buffer(2)]],
    constant effect_sky_medium& medium [[buffer(3)]],
    constant effect_sky_sight& sight [[buffer(4)]],
    constant effect_sky_lens& lens [[buffer(5)]]) {
    constexpr float reach = 3.0F;
    constexpr float farthest = 1.0e9F;
    constexpr float earth_rate = 7.292115e-5F;
    const uint index = grid_index().x;
    const effect_sky_star star = stars[index];
    const metal::float3x3 turn = transform(night.turn);
    const metal::float3x3 frame = shading::basis(turn * float3(star.direction));
    const float3 heading = frame[2];
    const auto pixel = [&](const float3 toward) { return (distant(lens.view.camera, toward).point + float2(lens.view.jitter) - float2(lens.corner)) / float2(lens.pitch); };
    const float2 place = pixel(heading);
    const auto axis = [&](const float3 across) {
        const float2 ahead = pixel(metal::normalize(heading + reach * night.spread * across)) - place;
        const float2 behind = place - pixel(metal::normalize(heading - reach * night.spread * across));
        return metal::length_squared(ahead) < metal::length_squared(behind) ? ahead : behind;
    };
    const float4 axes(axis(frame[0]), axis(frame[1]));
    const float angle = earth_rate * night.shutter;
    const float2 earlier = pixel(turn * float3(rotation(angle) * star.direction.xy, star.direction.z));
    const float3 eye(0.0F, sight.altitude, 0.0F);
    const bool hidden = fold(Steps<effect_sky_most_bodies>(sight.count), false, [&](const uint body, const bool held) {
        return held || metal::length(heading - float3(sight.bodies[body].direction)) < sight.bodies[body].angular_radius;
    });
    const float4 passed = Atmosphere{&medium, depths, metal::texture2d<float>{}}.passed(eye, heading);
    const auto shone = [&] {
        constexpr metal::sampler smooth(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        const float shown = metal::is_null_texture(cover) ? 1.0F : metal::saturate(cover.sample(smooth, place).x);
        const float3 swung = night.twinkle > 0.0F ? star_twinkle(night, night.time, branch(seeded(night.seed), index), air_mass(metal::acos(metal::saturate(heading.y)))) : float3(1.0F);
        const float peak = sight.exposure * metal::exp2(night.gain) / (math_tau * night.spread * night.spread);
        return shown * peak * swung * air_seen(star_light(star, night.color) * passed);
    };
    const bool seen = !hidden && metal::any(passed > 0.0F) && present(place) && present(axes);
    output[index] = {
        .place = packed_float2(seen ? place : float2(-1.0F)),
        .depth = farthest,
        .number = index,
        .axes = packed_float4(seen ? axes : float4(0.0F)),
        .slope = packed_float2(0.0F),
        .travel = packed_float3(float3(seen && present(earlier) ? place - earlier : float2(0.0F), 0.0F)),
        .shape = effect_sprite_shape_gaussian,
        .light = packed_float3(seen ? shone() : float3(0.0F)),
        .opacity = 0.0F
    };
}
