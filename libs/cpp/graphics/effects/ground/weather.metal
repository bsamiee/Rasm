#include "graphics/effects/seen_scene.h"
#include "graphics/effects/storm.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/sheets.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/visibility.h"
#include "weather.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Weathered {
    float4 picture;
    float4 settled;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sparkled(const effect_ground_snow snow, const float3 point, const float3 halfway, const float footprint, const uint seed) -> float {
    constexpr float flashing = 0.002F;
    constexpr float facet = 0.003F;
    const float level = metal::ceil(metal::log2(metal::max(footprint, metal::rsqrt(snow.facets))));
    const float cell = metal::exp2(level);
    const float expected = snow.facets * cell * cell * flashing;
    const float4 draw = unit_draws(int4(int3(metal::floor(point / cell)), int(level)), seed);
    const float turned = metal::fract(draw.x + 12.0F * metal::dot(halfway, 2.0F * draw.yzw - 1.0F));
    return snow.sparkle * float(turned < expected) * metal::max(expected, 1.0F) * metal::min(facet / footprint, 1.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_ground_weather_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> settled [[texture(1)]],
    metal::texture2d<float> scene [[texture(2)]],
    metal::texture2d<float, metal::access::read> depth [[texture(3)]],
    metal::texture2d<float> normals [[texture(4)]],
    metal::texture2d<float> sky [[texture(5)]],
    metal::texture2d<float> sunlight [[texture(6)]],
    metal::texture2d<float, metal::access::read> shelter [[texture(7)]],
    metal::texture2d<float> cover [[texture(8)]],
    metal::texture2d<float> levels [[texture(9)]],
    metal::texture2d<float, metal::access::read> beyond [[texture(10)]],
    constant effect_ground_weather_frame& frame [[buffer(0)]],
    constant effect_ground_spell* const spells [[buffer(1)]]) {
    const constant effect_ground_weather_scene& stated = frame.scene;
    const uint2 position = grid_position();
    const float2 at = graphics::shading::sample_position(position);
    const Scene_picture picture{stated.view, stated.whole, stated.level, depth, levels, beyond};
    const float2 uv = at / extent_of(picture.view.camera.lens);
    const Ray sight = picture.ray(at);
    const float3 point = picture.met(at);
    const float4 base = metal::is_null_texture(scene) ? float4(0.0F) : scene.sample(scene_light, uv, metal::level(0.0F));
    const auto share_of = [&](const metal::texture2d<float> shares) { return metal::is_null_texture(shares) ? 1.0F : metal::saturate(shares.sample(scene_light, uv, metal::level(0.0F)).r); };

    const auto weathered = [&] {
        const effect_ground ground = stated.ground;
        const effect_ground_snow snow = ground.snow;
        const effect_ground_light light = stated.light;
        const float3 sunward(light.direction);
        const metal::texture2d<float> given = normals;
        const float3 normal = metal::is_null_texture(given) ? picture.normal(at, point, sight.direction) : safe_normalize(given.sample(scene_light, uv, metal::level(0.0F)).xyz);
        const float pixel = picture.pixel(at);
        const float footprint = metal::max(pixel * metal::distance(point, sight.origin), 1e-5F) / metal::max(-metal::dot(normal, sight.direction), 0.1F);
        const float seen_sky = share_of(sky);
        const float lit = share_of(sunlight);

        const auto sheltered = [&] {
            constexpr uint taps = 4U;
            constexpr float farthest = 20.0F;
            const graphics::shading::Depth_shade above{stated.shelter, shelter, 0.02F};
            const shading_camera_depth coding = stated.shelter.depth;
            const Projected below = camera_pixel(stated.shelter, float4(point, 1.0F));
            const float2 place = below.point / extent_of(stated.shelter.camera.lens);
            const float fallen = Scene_picture::holds(place) ? below.depth - coding(shelter.read(Scene_picture::stored(shelter, place)).r) : 0.0F;
            const float softness = 0.03F + metal::clamp(fallen, 0.0F, farthest) * frame.spread * metal::length(float2(frame.slant));
            const float turn = unit_draws(int4(int2(position), 0, 0), frame.fall.seed).x;
            return fold(Steps<taps>(), 0.0F, [&](const uint index, const float held) {
                const float2 aside = softness * fibonacci_point(index, taps, float2(turn, 0.5F)).disc();
                return held + above(point + float3(aside.x, 0.0F, aside.y)) / float(taps);
            });
        };
        const float open = metal::is_null_texture(shelter) ? 1.0F : sheltered();
        const float2 reached = open * float2(metal::smoothstep(0.0F, 0.3F, seen_sky), metal::smoothstep(0.0F, 0.6F, seen_sky)) * share_of(cover);
        const Settled found = Ground_weather{ground}({point, normal, footprint, seen_sky, lit * metal::max(metal::dot(normal, sunward), 0.0F), reached}, spells, stated.storm.count);

        const auto arriving = [&](const float3 facing) __attribute__((always_inline)) {
            return lit * metal::max(metal::dot(facing, sunward), 0.0F) * float3(light.sun) + seen_sky * (0.5F + 0.5F * facing.y) * float3(light.sky);
        };
        const auto wet = [&] {
            constexpr float brightest = 0.95F;
            constexpr float ringing = 3.0e-4F;
            const float3 white = metal::max(arriving(normal), 1e-4F);
            const float3 straight = base.a > 0.0F ? base.rgb / base.a : float3(0.0F);
            const float3 given_off = metal::max(straight - brightest * white, 0.0F);
            const float3 dry = metal::clamp((straight - given_off) / white, 0.005F, brightest);
            const shading_surface_properties plain = with<&shading_surface_properties::base>(shading_surface_properties(shading_surface_properties_dielectric), float4(dry, 1.0F));
            const float3 soaked = graphics::shading::wetted(plain, ground.soil.porosity, found.moisture, water_index).base.rgb;
            const float3 bed = white * metal::mix(0.7F * dry, soaked, metal::exp(-2.0F * ground.turbidity * found.puddle));
            const float shine = metal::max(found.flooded, metal::smoothstep(0.1F, 0.6F, safe_div(found.film, 0.1F * ground.soil.roughness, float(found.film > 0.0F))));
            const auto mirrored = [&] {
                const shading_weather_precipitation fall = frame.fall;
                const bool struck = fall.rate * (1.0F - fall.frozen) > 0.0F && reached.x > 0.0F && found.film + found.puddle > ringing;
                const auto rings = [&] { return Rain_rings::of(fall)(point.xz, frame.moment, footprint); };
                const Dual<2> rippled = struck ? rings() : Dual<2>();
                const float3 flat = metal::normalize(metal::mix(normal, float3(0.0F, 1.0F, 0.0F), found.flooded));
                const float2 leaning = flat.xz / metal::max(flat.y, 1e-3F) - rippled.slope;
                const float3 mirror = struck || found.flooded > 0.0F ? metal::normalize(float3(leaning.x, 1.0F, leaning.y)) : normal;
                const float3 turned = metal::reflect(sight.direction, mirror);
                const float3 heading = metal::normalize(float3(turned.x, metal::max(turned.y, 0.01F), turned.z));
                const float rough = metal::mix(0.02F, frame.waves, found.flooded) + rippled.slope_variance();
                const float strength = shine * dielectric_fresnel(metal::max(-metal::dot(mirror, sight.direction), 0.01F), water_index);
                return bed * (1.0F - strength) + strength * reflected(picture, stated.surroundings, point, heading, 2.0F * metal::sqrt(rough), pixel, footprint, stated.steps);
            };
            return (shine > 0.0F ? mirrored() : bed) + given_off;
        };
        const auto snowy = [&] {
            const uint seed = branch(ground.soil.seed, 6U);
            const float waved = snow.relief > 0.0F ? snow.relief * frequency_clamp(2.0F * footprint / snow.drift) : 0.0F;
            const float3 waves = waved > 0.0F ? waved * perlin_noise<float4>(point * (2.0F / snow.drift), seed).yzw : float3(0.0F);
            const float3 facing = metal::normalize(normal - waves + normal * metal::dot(waves, normal));
            const float sun = lit * metal::max(metal::dot(facing, sunward), 0.0F);
            const float flashed = snow.sparkle > 0.0F && snow.facets > 0.0F && sun > 0.0F ? sparkled(snow, point, safe_normalize(sunward - sight.direction), footprint, branch(seed, 1U)) : 0.0F;
            return float3(snow.color) * arriving(facing) + sun * flashed * float3(light.sun);
        };
        const bool watered = found.moisture + found.film + found.puddle > 0.0F;
        const float3 bare = watered ? wet() : base.a > 0.0F ? base.rgb / base.a : float3(0.0F);
        const float3 color = found.snowy > 0.0F ? metal::mix(bare, snowy(), found.snowy) : bare;
        return Weathered{float4(color * base.a, base.a), float4(found.moisture, 1000.0F * float3(found.film, found.puddle, found.snow))};
    };
    const Weathered drawn = present(point) ? weathered() : Weathered{base, float4(0.0F)};
    write_bound(output, display_encoded(metal::min(drawn.picture, float(HALF_MAX)), stated.encoding), position);
    write_bound(settled, drawn.settled, position);
}
