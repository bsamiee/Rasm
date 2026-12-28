#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/kernel.h"
#include "picture.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Depth>
static inline auto scene_distance(const constant effect_sky_lens& lens, const Ray sight, const Depth depth, const uint2 position, const uint2 size) -> float {
    const uint2 extent = texture_extent(depth);
    const uint2 texel = metal::min(uint2(shading::sample_position(position) * float2(extent) / float2(size)), metal::subsat(extent, uint2(1U)));
    return shading::surface_distance(lens.view, sight, depth, texel);
}

[[gnu::always_inline]] static inline auto body_light(
    const Sky_place place, const float3 ray, const effect_sky_source body, const float altitude, const constant effect_sky_medium& medium, const metal::texture2d<float> depths) -> float4 {
    constexpr float widest_pixel = 0.5F;
    const float3 toward(body.direction);
    const float radius = 2.0F * metal::fast::sin(0.5F * body.angular_radius);
    const float level = metal::fast::sin(horizon_angle(altitude, medium));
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
            return float4(body.irradiance) * air_transport(float3(0.0F, altitude, 0.0F), sample, medium, depths) * (covered * profile / spread);
        };
        return covered > 0.0F ? lit() : float4(0.0F);
    };
    return radius > 0.0F && metal::length_squared(toward - ray) < widest_pixel * widest_pixel ? disc() : float4(0.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depths [[texture(1)]],
    metal::texture2d<float> cover [[texture(2)]],
    metal::array<metal::texture2d<float>, effect_sky_most_bodies> lights [[texture(3)]],
    constant effect_sky_medium& medium [[buffer(0)]],
    constant effect_sky_sight& sight [[buffer(1)]],
    constant effect_sky_lens& lens [[buffer(2)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const Sky_place place = Sky_place::in(lens, position);
    const float3 ray = place.ray().direction;
    const float horizon = horizon_angle(sight.altitude, medium);
    const float4 light = fold(Steps<effect_sky_most_bodies>(metal::max(sight.count, 1U)), float4(0.0F), [&](const uint index, const float4 held) {
        const effect_sky_source body = sight.bodies[index];
        return held + lights[index].sample(smooth, sky_coordinate(ray, float3(body.direction), horizon)) + body_light(place, ray, body, sight.altitude, medium, depths);
    });
    const float2 uv = shading::sample_position(position) / float2(texture_extent(output));
    const float shown = metal::is_null_texture(cover) ? 1.0F : metal::saturate(cover.sample(smooth, uv).x);
    const float3 color = metal::min(shading::air_seen(light) * sight.exposure, lens.most);
    output.write(present(ray) ? premultiply(float4(display_encoded(color, lens.encoding), shown)) : float4(0.0F), position);
}

[[kernel]] void effect_air(metal::texture2d<float, metal::access::write> light [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture2d<float, metal::access::write> sunlight [[texture(2)]],
    metal::texture2d<float, metal::access::read> depth [[texture(3)]],
    metal::texture2d<float> depths [[texture(4)]],
    metal::texture2d<float> scattered [[texture(5)]],
    constant effect_sky_medium& medium [[buffer(0)]],
    constant effect_sky_sight& sight [[buffer(1)]],
    constant effect_sky_lens& lens [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint2 size = metal::max(metal::max(texture_extent(light), texture_extent(transmission)), texture_extent(sunlight));
    const Ray view = Sky_place::in(lens, position).ray();
    const float distance = metal::is_null_texture(depth) ? INFINITY : scene_distance(lens, view, depth, position, size);
    const Atmosphere atmosphere{&medium, depths, scattered};
    const auto open = [](const float3, const uint) { return 1.0F; };
    const auto lit = [&] {
        const effect_sky_source body = sight.bodies[0];
        const float3 point = view.origin + view.direction * distance;
        return shading::air_passed(air_transport(point, float3(body.direction), medium, depths, body.angular_radius)) * open(point, 0U);
    };
    const auto seen = atmosphere.between(view.origin, view.direction, distance, sight, open);
    const float2 distances = seen.distance();
    const float2 stated = metal::select(distances, float2(0.0F), metal::isinf(distances));
    write_bound(light, float4(shading::air_seen(seen.radiance) * sight.exposure, stated.x), position);
    write_bound(transmission, float4(shading::air_passed(seen.transmission), stated.y), position);
    write_bound(sunlight, float4(!metal::is_null_texture(sunlight) && metal::isfinite(distance) ? lit() : float3(0.0F), 1.0F), position);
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
    const float4 stood = scene.sample(smooth, uv);
    const bool solid = metal::is_null_texture(depth) || metal::isfinite(scene_distance(lens, Sky_place::in(lens, position).ray(), depth, position, size));
    const float share = solid ? stood.a : 0.0F;
    const float3 sky = behind.sample(smooth, uv).rgb;
    const float3 seen = stood.rgb * transmission.sample(smooth, uv).rgb + share * light.sample(smooth, uv).rgb;
    const float3 color = share > 0.0F ? seen + (1.0F - share) * sky : sky;
    output.write(float4(display_encoded(metal::min(color, lens.most), lens.encoding), 1.0F), position);
}
