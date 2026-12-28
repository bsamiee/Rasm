#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/kernel.h"
#include "picture.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto body_light(const Sky_place place, const float3 ray, const effect_sky_source body, const float altitude, const Atmosphere atmosphere) -> float4 {
    constexpr float widest_pixel = 0.5F;
    const float3 toward(body.direction);
    const float radius = 2.0F * metal::fast::sin(0.5F * body.angular_radius);
    const float reach = radius + widest_pixel;
    const float level = metal::fast::sin(horizon_angle(altitude, *atmosphere.medium));
    const auto disc = [&] {
        const float3 horizontal = place.ray(float2(0.5F, 0.0F)).direction - place.ray(float2(-0.5F, 0.0F)).direction;
        const float3 vertical = place.ray(float2(0.0F, 0.5F)).direction - place.ray(float2(0.0F, -0.5F)).direction;
        const float3 across = safe_normalize(horizontal);
        const float3 down = safe_normalize(vertical - across * metal::dot(vertical, across));
        const float2 half_extent(0.5F * metal::precise::length(horizontal), 0.5F * metal::dot(vertical, down));
        const float2 center = (toward - ray) * metal::float2x3(across, down);
        const float rise = level - ray.y - metal::clamp(center.x, -half_extent.x, half_extent.x) * across.y;
        const float clipped = metal::clamp(rise / metal::copysign(metal::max(metal::abs(down.y), FLT_EPSILON), down.y), -half_extent.y, half_extent.y);
        const float2 rows = down.y > 0.0F ? float2(clipped, half_extent.y) : float2(-half_extent.y, clipped);
        const float area = metal::max(4.0F * half_extent.x * half_extent.y, FLT_MIN);
        const float covered = metal::saturate(iris_disc_mass(radius, float4(-half_extent.x, rows.x, half_extent.x, rows.y) - center.xyxy) / area);
        const auto lit = [&] {
            const float3 sample = safe_normalize(ray + down * metal::select(0.5F * (rows.x + rows.y), 0.0F, ray.y > level));
            const float projected = metal::fast::sin(body.angular_radius);
            const float sine = metal::precise::length(metal::cross(sample, toward));
            const float rim = metal::fast::sqrt(metal::saturate(1.0F - (sine * sine) / (projected * projected)));
            const float resolved = metal::saturate(M_PI_F * radius * radius / area);
            const float profile = metal::mix(1.0F, metal::mix(2.0F / 3.0F, rim, resolved), body.limb);
            const float spread = M_PI_F * projected * projected * (1.0F - body.limb / 3.0F);
            return float4(body.irradiance) * atmosphere.passed(float3(0.0F, altitude, 0.0F), sample) * (covered * profile / spread);
        };
        return covered > 0.0F ? lit() : float4(0.0F);
    };
    return radius > 0.0F && metal::length_squared(toward - ray) < reach * reach ? disc() : float4(0.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depths [[texture(1)]],
    metal::texture2d<float> cover [[texture(2)]],
    metal::texture2d<float> clear [[texture(3)]],
    constant effect_sky_medium& medium [[buffer(0)]],
    constant effect_sky_sight& sight [[buffer(1)]],
    constant effect_sky_lens& lens [[buffer(2)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const Sky_place place = Sky_place::in(lens, position);
    const float3 ray = place.ray().direction;
    const Atmosphere atmosphere{&medium, depths, metal::texture2d<float>{}};
    const float4 light = fold(Steps<effect_sky_most_bodies>(lens.discs != 0U ? sight.count : 0U), sky_light(clear, ray, medium, sight), [&](const uint index, const float4 held) {
        return held + body_light(place, ray, sight.bodies[index], sight.altitude, atmosphere);
    });
    const float shown = metal::is_null_texture(cover) ? 1.0F : metal::saturate(cover.sample(smooth, shading::sample_position(position) / float2(texture_extent(output))).x);
    output.write(present(ray) ? premultiply(float4(finished(air_seen(light) * sight.exposure, lens), shown)) : float4(0.0F), position);
}

[[kernel]] void effect_air(metal::texture2d<float, metal::access::write> light [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture2d<float, metal::access::write> distances [[texture(2)]],
    metal::texture2d<float, metal::access::write> sunlight [[texture(3)]],
    metal::texture2d<float, metal::access::read> depth [[texture(4)]],
    metal::texture2d<float> depths [[texture(5)]],
    metal::texture2d<float> scattered [[texture(6)]],
    constant effect_sky_medium& medium [[buffer(0)]],
    constant effect_sky_sight& sight [[buffer(1)]],
    constant effect_sky_lens& lens [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint2 size = metal::max(metal::max(texture_extent(light), texture_extent(transmission)), metal::max(texture_extent(distances), texture_extent(sunlight)));
    const Ray view = Sky_place::in(lens, position).ray();
    const float distance = metal::is_null_texture(depth) ? INFINITY : scene_distance(lens, view, depth, position, size);
    const bool stands = metal::isfinite(distance);
    const bool marched = stands && !(metal::is_null_texture(light) && metal::is_null_texture(transmission) && metal::is_null_texture(distances));
    const Atmosphere atmosphere{&medium, depths, scattered};
    const auto open = [](const float3, const uint) { return 1.0F; };
    const auto lit = [&] {
        const effect_sky_source body = sight.bodies[0];
        const float3 point = view.origin + view.direction * distance;
        return air_passed(atmosphere.passed(point, float3(body.direction), body.angular_radius)) * open(point, 0U);
    };
    const shading::Transported<4> seen = marched ? atmosphere.between(view.origin, view.direction, distance, sight, open) : shading::Transported<4>::clear();
    const float2 along = seen.distance();
    write_bound(light, float4(metal::min(air_seen(seen.radiance) * sight.exposure, float(HALF_MAX)), 1.0F), position);
    write_bound(transmission, float4(air_passed(seen.transmission), 1.0F), position);
    write_bound(distances, float4(metal::select(along, float2(0.0F), metal::isinf(along)), 0.0F, 0.0F), position);
    write_bound(sunlight, float4(!metal::is_null_texture(sunlight) && stands && sight.count > 0U ? lit() : float3(0.0F), 1.0F), position);
}

[[kernel]] void effect_sky_joined(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float> behind [[texture(3)]],
    metal::texture2d<float> light [[texture(4)]],
    metal::texture2d<float> transmission [[texture(5)]],
    constant effect_sky_lens& lens [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const uint2 size = texture_extent(output);
    const float2 uv = shading::sample_position(position) / float2(size);
    const auto layer = [&](const metal::texture2d<float> held, const float absent) { return metal::is_null_texture(held) ? float3(absent) : held.sample(smooth, uv).rgb; };
    const float4 stood = scene.sample(smooth, uv);
    const float3 sky = layer(behind, 0.0F);
    const bool solid = metal::is_null_texture(depth) || metal::isfinite(scene_distance(lens, Sky_place::in(lens, position).ray(), depth, position, size));
    const float3 seen = stood.rgb * layer(transmission, 1.0F) + stood.a * layer(light, 0.0F) + (1.0F - stood.a) * sky;
    output.write(float4(finished(solid ? seen : sky, lens), 1.0F), position);
}
