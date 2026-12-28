#include "air.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/sequences.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_air_depth(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant effect_sky_medium& medium [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(output);
    const Air_mapping::Start start = Air_mapping::covering(medium, extent.y).start(float2(pixel) / float2(extent - 1U));
    const float3 origin(0.0F, start.altitude, 0.0F);
    const float3 ray(metal::precise::sqrt(shading::difference_of_squares(1.0F, start.cosine)), start.cosine, 0.0F);
    const auto taken = [](const float4 held, const float3, const Air_sample here, const float, const float width) { return held + width * here.extinction; };
    output.write(air_marched(origin, ray, {0.0F, start.distance}, medium, Air_phases{}, Steps<64U>(), float4(0.0F), taken), pixel);
}

[[kernel]] void effect_air_scattering(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> depths [[texture(1)]], constant effect_sky_medium& medium [[buffer(0)]]) {
    constexpr uint directions = 32U;
    constexpr float least_escaping = 0.02F;

    struct Scattered {
        float4 once;
        float4 again;
        float4 left;
    };

    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(output) / uint2(1U, 2U);
    const bool from_below = pixel.y >= extent.y;
    const float2 uv = float2(pixel % extent) / float2(extent - 1U);
    const float turn = 2.0F * uv.x - 1.0F;
    const auto heading = [](const float cosine, const float around) {
        const float horizontal = metal::fast::sqrt(metal::max(0.0F, 1.0F - cosine * cosine));
        return float3(horizontal * metal::fast::sinpi(around), cosine, horizontal * metal::fast::cospi(around));
    };
    const float3 toward = heading(metal::copysign(turn * turn, turn), 0.0F);
    const float3 origin(0.0F, Air_rows::of(medium, extent.y).altitude(uv.y), 0.0F);
    const Atmosphere atmosphere{&medium, depths, metal::texture2d<float>{}};
    const auto crossed = [&](const Scattered held, const float3 point, const Air_sample here, const float, const float width) {
        const float4 taken = here.extinction * width;
        const float4 left = metal::exp(-taken);
        const float4 sent = held.left * here.scattering * (width * exprel(-taken, left));
        return Scattered{held.once + shading::isotropic_phase * sent * atmosphere.passed(point, toward), held.again + sent, held.left * left};
    };
    const Scattered gathered = fold(Steps<directions>(), Scattered{}, [&](const uint index, const Scattered held) {
        const float latitude = 2.0F * (float(index) + 0.5F) / float(directions) - 1.0F;
        const float3 ray = heading(latitude, 2.0F * golden_sequence(index));
        const Air_crossing path = Air_crossing::of(Air_level::of(origin, ray, medium.radius), medium, INFINITY);
        const Scattered seen = air_marched(origin, ray, path.inside, medium, Air_phases{}, Steps<20U>(), Scattered{float4(0.0F), float4(0.0F), float4(1.0F)}, crossed);
        const auto reflected = [&] {
            const float3 point = origin + ray * path.ground;
            const float4 sent = seen.left * float4(medium.ground);
            const float facing = M_1_PI_F * metal::saturate(metal::dot(atmosphere.normal(point), toward));
            return Scattered{seen.once + facing * sent * atmosphere.passed(point, toward), seen.again + sent, float4(0.0F)};
        };
        const Scattered found = metal::isfinite(path.ground) ? reflected() : seen;
        const float counted = float((latitude < 0.0F) == from_below) / float(directions);
        return Scattered{held.once + counted * found.once, held.again + found.again / float(directions), float4(0.0F)};
    });
    output.write(gathered.once / metal::max(1.0F - gathered.again, least_escaping), pixel);
}

[[kernel]] void effect_sky_light(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depths [[texture(1)]],
    metal::texture2d<float> scattered [[texture(2)]],
    constant effect_sky_medium& medium [[buffer(0)]],
    constant effect_sky_sight& sight [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float3 ray = sky_direction(shading::sample_position(pixel) / float2(texture_extent(output)), horizon_angle(sight.altitude, medium));
    const Atmosphere atmosphere{&medium, depths, scattered};
    const float4 light = atmosphere.between(float3(0.0F, sight.altitude, 0.0F), ray, INFINITY, sight, [](const float3, const uint) { return 1.0F; }).radiance;
    output.write(light / Air_phases::along(ray, medium, sight).aureole(medium, sight), pixel);
}
