#include "air.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/sequences.h"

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

static inline auto endpoints(const uint2 pixel, const uint2 extent) -> float2 { return float2(pixel) / metal::max(float2(extent) - 1.0F, 1.0F); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_air_depth(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant effect_sky_medium& medium [[buffer(0)]]) {
    constexpr uint samples = 64U;
    const uint2 pixel = grid_position();
    const auto [altitude, cosine, distance] = Air_mapping::covering(medium).start(endpoints(pixel, texture_extent(output)));
    const float3 origin(0.0F, altitude, 0.0F);
    const float3 ray(metal::precise::sqrt(shading::difference_of_squares(1.0F, cosine)), cosine, 0.0F);
    const Air_phases even{};
    const auto taken = [&](const uint, const float4 held, const float, const float place, const float width) {
        return held + width * air_sample(Air_level::of(origin + ray * place, ray, medium.radius).altitude, medium, even).extinction;
    };
    const auto path = air_path(Air_level::of(origin, ray, medium.radius).projection, {0.0F, distance});
    output.write(shading::marched(path, Steps<samples>(), air_growth(medium, distance, samples), 0.5F, float4(0.0F), taken), pixel);
}

[[kernel]] void effect_air_scattering(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> depths [[texture(1)]], constant effect_sky_medium& medium [[buffer(0)]]) {
    constexpr uint directions = 32U;
    const Steps<effect_sky_most_samples> steps(20U);
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(output);
    const float2 uv = endpoints(pixel, extent);
    const float turn = 2.0F * uv.x - 1.0F;
    const float3 toward = hemisphere_direction(metal::copysign(turn * turn, turn), 0.0F);
    const float3 origin(0.0F, metal::powr(uv.y, scattering_power(medium, float(extent.y))) * medium.top, 0.0F);
    const Air_phases even = fold(Steps<effect_sky_most_matter>(), Air_phases{}, [](const uint index, Air_phases held) {
        held.share[index] = shading::isotropic_phase;
        return held;
    });
    const auto level = [](const float4 light) { return [=](const float3) { return light; }; };
    const auto sunlight = [&](const float3 point) { return air_transport(point, toward, medium, depths); };

    struct Averaged {
        float4 once;
        float4 again;
    };

    const Averaged average = fold(Steps<directions>(), Averaged{}, [&](const uint index, const Averaged held) {
        const float latitude = 2.0F * (float(index) + 0.5F) / float(directions) - 1.0F;
        const float3 ray = hemisphere_direction(latitude, 2.0F * golden_sequence(index));
        const auto once = air_light(origin, ray, INFINITY, toward, float4(0.0F), medium, steps, even, sunlight, level(float4(0.0F)));
        const auto again = air_light(origin, ray, INFINITY, toward, float4(0.0F), medium, steps, even, level(float4(0.0F)), level(float4(1.0F)));
        return Averaged{held.once + once.radiance / float(directions), held.again + again.radiance / float(directions)};
    });
    output.write(average.once / metal::max(1.0F - average.again, 0.02F), pixel);
}

[[kernel]] void effect_sky_light(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depths [[texture(1)]],
    metal::texture2d<float> scattered [[texture(2)]],
    constant effect_sky_medium& medium [[buffer(0)]],
    constant effect_sky_sight& sight [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float3 ray = sky_direction(shading::sample_position(pixel) / float2(texture_extent(output)), horizon_angle(sight.altitude, medium));
    const Atmosphere atmosphere{&medium, depths, scattered};
    output.write(atmosphere.between(float3(0.0F, sight.altitude, 0.0F), ray, INFINITY, sight, [](const float3, const uint) { return 1.0F; }).radiance, pixel);
}
