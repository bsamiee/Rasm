#include "graphics/effects/environment/sky.h"

#include "graphics/shading/aperture.h"
#include "graphics/shading/instantiation.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto hemisphere_direction(const float cosine, const float turn) -> float3 {
    const float horizontal = metal::fast::sqrt(metal::max(0.0F, 1.0F - cosine * cosine));
    return float3(horizontal * metal::fast::sinpi(turn), cosine, horizontal * metal::fast::cospi(turn));
}

static inline auto sky_direction(const float2 uv, const float horizon) -> float3 {
    const float relative = 2.0F * uv.y - 1.0F;
    const float span = M_PI_2_F - metal::sign(relative) * horizon;
    const float elevation = horizon + metal::copysign(relative * relative * span, relative);
    const float horizontal = metal::fast::cos(elevation);
    return float3(horizontal * metal::fast::sinpi(uv.x), metal::fast::sin(elevation), horizontal * metal::fast::cospi(uv.x));
}

template <typename Table>
static inline auto endpoints(const uint2 pixel, const Table table) -> float2 {
    return float2(pixel) / metal::max(float2(table.get_width(), table.get_height()) - 1.0F, 1.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void atmosphere_optical_depth(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant shader_sky_medium& medium [[buffer(0)]], const uint2 pixel [[thread_position_in_grid]]) {
    const float3 path = Transmittance_mapping::covering(medium).path(endpoints(pixel, output));
    const auto air = [&](const float place, const float) { return air_sample(altitude_along(path.x, path.y, place, medium.planet_radius), medium).medium(); };
    output.write(float4(shading::optical_depth(air_path(path.y, {0.0F, path.z}), 64U, 2.0F, 0.5F, air), 0.0F), pixel);
}

[[kernel]] void atmosphere_multiple_scattering(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depth [[texture(1)]],
    constant shader_sky_medium& medium [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr uint directions = 32U;
    const float2 uv = endpoints(pixel, output);
    const float turn = 2.0F * uv.x - 1.0F;
    const float3 sun = hemisphere_direction(metal::copysign(turn * turn, turn), 0.0F);
    const float3 origin(0.0F, medium.planet_radius + uv.y * uv.y * medium.atmosphere_height, 0.0F);
    const auto even = [](const float level) { return [=](const float3) { return float3(level); }; };
    const auto sunlight = [&](const float3 point) { return solar_transport(point, sun, medium, depth); };
    const auto average = fold(Steps<directions>(), metal::float2x3(0.0F), [&](const uint index, const metal::float2x3 held) {
        const float latitude = 2.0F * (float(index) + 0.5F) / float(directions) - 1.0F;
        const float3 ray = hemisphere_direction(latitude, 2.0F * metal::fract(float(index) * (math_golden_angle / math_tau)));
        const auto seen = [&](const auto direct, const float diffuse) { return sky_radiance(origin, ray, sun, medium, 16U, float2(shading::isotropic_phase), direct, even(diffuse)).radiance; };
        return held + metal::float2x3(seen(sunlight, 0.0F), seen(even(0.0F), 1.0F)) * (1.0F / float(directions));
    });
    output.write(float4(average[0] / metal::max(1.0F - average[1], 0.02F), 0.0F), pixel);
}

[[kernel]] void clear_sky_scattering(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depth [[texture(1)]],
    metal::texture2d<float> scattered [[texture(2)]],
    constant shader_sky_air& air [[buffer(0)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const float2 uv = shading::sample_position(pixel) / float2(output.get_width(), output.get_height());
    const float radius = air.medium.planet_radius + air.altitude;
    const float3 ray = sky_direction(uv, horizon_angle(radius, air.medium.planet_radius));
    const float3 sun = hemisphere_direction(air.sun.y, 0.0F);
    const Atmosphere atmosphere{air, depth, scattered};
    const float cosine = metal::dot(ray, sun);
    const float2 phases(shading::draine(cosine, {0.0F, 1.0F}), shading::draine(cosine, {air.medium.aerosol_asymmetry, 0.0F}));
    const auto direct = [&](const float3 point) { return atmosphere.direct(point, sun); };
    const auto diffuse = [&](const float3 point) { return atmosphere.diffuse(point, sun); };
    output.write(float4(sky_radiance(float3(0.0F, radius, 0.0F), ray, sun, air.medium, air.samples, phases, direct, diffuse).radiance * air.irradiance, 1.0F), pixel);
}

template <bool Mask>
[[kernel]] void clear_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> lookup [[texture(1)]],
    metal::texture2d<float> mask [[texture(2)]],
    metal::texture2d<float> depth [[texture(3)]],
    constant shader_clear_sky& sky [[buffer(0)]],
    constant shader_sky_medium& medium [[buffer(1)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    constexpr metal::sampler interpolate(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent(output.get_width(), output.get_height());
    const float2 uv = shading::sample_position(pixel) / extent;
    const auto direction = [&](const float2 offset) { return view_ray(uv + offset / extent, extent.x / extent.y, float4(sky.camera.direction, sky.camera.spread)); };
    const float3 ray = direction(float2(0.0F));
    const float horizon = horizon_angle(sky.observer_radius, medium.planet_radius);
    const float3 scattered = lookup.sample(interpolate, sky_coordinate(ray, sky.sun, horizon)).rgb;
    const float width_limit = sky.camera.spread * M_SQRT2_F / extent.y;
    const float chord = metal::precise::length(ray - sky.sun);
    const float radius = 2.0F * metal::fast::sin(0.5F * sky.solar_radius);
    const auto disc = [&] {
        const float3 origin(0.0F, sky.observer_radius, 0.0F);
        const float3 horizontal = direction(float2(0.5F, 0.0F)) - direction(float2(-0.5F, 0.0F));
        const float3 vertical = direction(float2(0.0F, 0.5F)) - direction(float2(0.0F, -0.5F));
        const float3 across = safe_normalize(horizontal);
        const float3 down = safe_normalize(vertical - across * metal::dot(vertical, across));
        const float2 half_extent(0.5F * metal::precise::length(horizontal), 0.5F * metal::dot(vertical, down));
        const float3 shift = sky.sun - ray;
        const float2 center(metal::dot(shift, across), metal::dot(shift, down));
        const float horizon_y = metal::fast::sin(horizon) - ray.y - metal::clamp(center.x, -half_extent.x, half_extent.x) * across.y;
        const float boundary = horizon_y / metal::copysign(metal::max(metal::abs(down.y), FLT_EPSILON), down.y);
        const float clipped = metal::clamp(boundary, -half_extent.y, half_extent.y);
        const float2 rows = down.y > 0.0F ? float2(clipped, half_extent.y) : float2(-half_extent.y, clipped);
        const float area = metal::max(4.0F * half_extent.x * half_extent.y, FLT_MIN);
        const float covered = metal::saturate(iris_disc_mass(radius, float4(-half_extent.x, rows.x, half_extent.x, rows.y) - center.xyxy) / area);
        const float resolved = metal::saturate(M_PI_F * radius * radius / area);
        const float3 sample = safe_normalize(ray + down * metal::select(0.5F * (rows.x + rows.y), 0.0F, ray.y > metal::fast::sin(horizon)));
        const float projected = metal::fast::sin(sky.solar_radius);
        const float sine = metal::precise::length(metal::cross(sample, sky.sun));
        const float limb = metal::fast::sqrt(metal::saturate(1.0F - (sine * sine) / (projected * projected)));
        const float profile = metal::mix(1.0F, metal::mix(2.0F / 3.0F, limb, resolved), sky.limb_darkening);
        return covered > 0.0F ? sky.solar_radiance * (covered * profile) * solar_transport(origin, sample, medium, depth) : float3(0.0F);
    };
    const float coverage = Mask ? metal::saturate(mask.sample(interpolate, uv).x) : 1.0F;
    const float3 solar = radius > 0.0F && chord < radius + 2.0F * width_limit ? disc() : float3(0.0F);
    const float3 color = metal::min(sky.output_limit, (scattered + solar) * sky.exposure);
    output.write(premultiply(float4(display_encoded(color, sky.encoding), coverage)), pixel);
}

INSTANTIATE_KERNEL("clear_sky", clear_sky, false);
INSTANTIATE_KERNEL("clear_sky_masked", clear_sky, true);
