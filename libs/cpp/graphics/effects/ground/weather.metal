#include "graphics/shading/kernel.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "weather.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::sampler smooth_clamped(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);

// --- [TYPES] ---------------------------------------------------------------------------

struct Ground_picture {
    metal_depth_view view;
    float2 corner;
    float2 pitch;
    float2 size;
    float level;
    metal::texture2d<float, metal::access::read> depth;

    auto ray(const float2 position) const -> Ray { return world_ray(view.camera, metal::fma(position, pitch, corner) - float2(view.jitter)); }

    auto place(const Projected seen) const -> float2 { return (seen.point - corner) / (pitch * size); }

    auto stored(const float2 uv) const -> uint2 {
        const uint2 extent = texture_extent(depth);
        return metal::min(uint2(metal::saturate(uv) * float2(extent)), extent - 1U);
    }

    auto met(const float2 position) const -> float3 {
        const Ray sight = ray(position);
        const float fallen = level - sight.origin.y;
        const float distance =
            metal::is_null_texture(depth) ? (fallen * sight.direction.y > 0.0F ? fallen / sight.direction.y : INFINITY) : shading::surface_distance(view, sight, depth, stored(position / size));
        return sight.origin + sight.direction * distance;
    }

    auto normal(const float2 position, const float3 point, const float3 toward) const -> float3 {
        const auto edge = [&](const float2 step) {
            const float3 after = met(position + step) - point;
            const float3 before = point - met(position - step);
            const float ahead = present(after) ? metal::length_squared(after) : INFINITY;
            const float behind = present(before) ? metal::length_squared(before) : INFINITY;
            return metal::isfinite(metal::min(ahead, behind)) ? (ahead <= behind ? after : before) : float3(0.0F);
        };
        const float3 found = safe_normalize(metal::cross(edge(float2(0.0F, 1.0F)), edge(float2(1.0F, 0.0F))));
        return metal::all(found == 0.0F) ? float3(0.0F, 1.0F, 0.0F) : metal::faceforward(found, toward, found);
    }
};

struct Reflected_walk {
    float before;
    float at;
    bool met;
    bool left;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto reflected_light(const thread Ground_picture& picture,
    const metal::texture2d<float> levels,
    const constant metal_environment& around,
    const float3 point,
    const float3 heading,
    const float cone,
    const float pixel,
    const float footprint,
    const uint steps) -> float3 {
    constexpr uint most_steps = 128U;
    constexpr uint halvings = 5U;
    constexpr float reach = 200.0F;
    const metal_depth_coding coding = picture.view.depth;
    const auto placed = [&](const float travelled) { return camera_pixel(picture.view, float4(point + heading * travelled, 1.0F)); };
    const auto inside = [](const float2 uv) { return present(uv) && metal::all(uv > 0.0F && uv < 1.0F); };
    const auto surface = [&](const float2 uv) { return coding(picture.depth.read(picture.stored(uv)).x); };
    const float first = metal::max(2.0F * footprint, 0.01F);
    const float growth = metal::powr(reach / first, 1.0F / float(steps));
    const auto step = [&](const uint index, const Reflected_walk held) {
        const float travelled = first * metal::powr(growth, float(index));
        const Projected seen = placed(travelled);
        const float2 uv = picture.place(seen);
        const bool visible = inside(uv);
        const float gap = visible ? seen.depth - surface(uv) : -INFINITY;
        const bool met = gap > 0.0F && gap < metal::max(1.5F * (travelled - held.at), 0.05F);
        return Reflected_walk{met ? held.at : travelled, travelled, met, !visible};
    };
    const auto walked = [&] { return fold(Steps<most_steps>(steps), Reflected_walk{0.0F, 0.0F, false, false}, step, [](const Reflected_walk held) { return !held.met && !held.left; }); };
    const Reflected_walk walk = metal::is_null_texture(picture.depth) ? Reflected_walk{0.0F, 0.0F, false, true} : walked();
    const auto struck = [&] {
        const float2 span = fold(Steps<halvings>(), float2(walk.before, walk.at), [&](const uint, const float2 held) {
            const float middle = 0.5F * (held.x + held.y);
            const Projected seen = placed(middle);
            return seen.depth > surface(picture.place(seen)) ? float2(held.x, middle) : float2(middle, held.y);
        });
        const Projected seen = placed(span.y);
        const float blurred = cone * span.y / metal::max(pixel * seen.depth, FLT_MIN);
        return levels.sample(smooth_clamped, picture.place(seen), metal::level(metal::log2(metal::max(blurred, 1.0F)))).rgb;
    };
    const auto missed = [&] {
        const float2 uv = picture.place(camera_pixel(picture.view, float4(heading, 0.0F)));
        const bool open = inside(uv) && (metal::is_null_texture(picture.depth) || !metal::isfinite(surface(uv)));
        const float blurred = metal::max(cone / metal::max(pixel, FLT_MIN), 1.0F);
        const auto beyond = [&] {
            constexpr float unknown = 32.0F;
            const float2 nearest = present(uv) ? uv : float2(0.5F, 0.0F);
            return metal::is_null_texture(around.radiance) ? levels.sample(smooth_clamped, nearest, metal::level(metal::log2(metal::max(blurred, unknown)))).rgb
                                                           : shading::Environment{around}.radiance(heading, M_PI_F * cone * cone);
        };
        return open ? levels.sample(smooth_clamped, uv, metal::level(metal::log2(blurred))).rgb : beyond();
    };
    return walk.met ? struck() : missed();
}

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
    constant effect_ground_weather_frame& frame [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 size = float2(metal::max(texture_extent(output), texture_extent(settled)));
    const float2 at = shading::sample_position(position);
    const float2 uv = at / size;
    const Ground_picture picture{frame.view, float2(frame.corner), float2(frame.pitch), size, frame.level, depth};
    const Ray sight = picture.ray(at);
    const float3 point = picture.met(at);
    const float4 base = metal::is_null_texture(scene) ? float4(0.0F) : scene.sample(smooth_clamped, uv, metal::level(0.0F));
    const auto share_of = [&](const metal::texture2d<float> shares) { return metal::is_null_texture(shares) ? 1.0F : metal::saturate(shares.sample(smooth_clamped, uv, metal::level(0.0F)).r); };

    struct Drawn {
        float4 picture;
        float4 settled;
    };

    const auto weathered = [&] {
        const effect_ground_storm storm = frame.storm;
        const effect_ground_weather weather = storm.weather;
        const effect_ground_snow snow = weather.snow;
        const metal::texture2d<float> given = normals;
        const float3 normal = metal::is_null_texture(given) ? picture.normal(at, point, sight.direction) : safe_normalize(given.sample(smooth_clamped, uv, metal::level(0.0F)).xyz);
        const float distance = metal::distance(point, sight.origin);
        const float pixel =
            metal::max(metal::distance(picture.ray(at + float2(1.0F, 0.0F)).direction, sight.direction), metal::distance(picture.ray(at + float2(0.0F, 1.0F)).direction, sight.direction));
        const float footprint = metal::max(pixel * distance, 1e-5F) / metal::max(-metal::dot(normal, sight.direction), 0.1F);
        const float seen_sky = share_of(sky);
        const float lit = share_of(sunlight);

        const auto sheltered = [&] {
            constexpr uint taps = 8U;
            const metal_depth_coding coding = frame.shelter.depth;
            const float2 slant = metal::mix(float2(storm.rain_slant), float2(storm.snow_slant), weather.fall.frozen);
            const auto open_at = [&](const float2 aside, const float raised) {
                const Projected above = camera_pixel(frame.shelter, float4(point + float3(aside.x, raised, aside.y), 1.0F));
                const float2 place = above.point / float2(frame.shelter.camera.lens.width, frame.shelter.camera.lens.height);
                const bool inside = present(place) && metal::all(place >= 0.0F && place < 1.0F);
                return inside ? above.depth - coding(shelter.read(uint2(place * float2(texture_extent(shelter)))).r) : -INFINITY;
            };
            const float gap = open_at(float2(0.0F), 0.02F);
            const float softness = 0.03F + metal::max(metal::min(gap, 20.0F), 0.0F) * storm.spread * metal::length(slant);
            const float turn = unit_draws(int4(int2(position), 0, 0), weather.fall.seed).x;
            return fold(Steps<taps>(), 0.0F, [&](const uint index, const float held) {
                const float2 aside = softness * fibonacci_point(index, taps, float2(turn, 0.5F)).disc();
                return held + float(open_at(aside, 0.02F) <= 0.0F) / float(taps);
            });
        };
        const float open = metal::is_null_texture(shelter) ? 1.0F : sheltered();
        const float2 reached = open * float2(metal::smoothstep(0.0F, 0.3F, seen_sky), metal::smoothstep(0.0F, 0.6F, seen_sky)) * share_of(cover);
        const Settled found = Ground_storm{storm}(Ground_place{point, normal, footprint, seen_sky, reached}, frame.moment);

        const effect_ground_light light = frame.light;
        const auto arriving = [&](const float3 facing) {
            return lit * metal::max(metal::dot(facing, float3(light.direction)), 0.0F) * float3(light.sun) + seen_sky * (0.5F + 0.5F * facing.y) * float3(light.sky);
        };
        const auto wet = [&] {
            constexpr float water = 1.333F;
            constexpr float brightest = 0.95F;
            const float3 white = metal::max(arriving(normal), 1e-4F);
            const float3 straight = base.a > 0.0F ? base.rgb / base.a : float3(0.0F);
            const float3 given_off = metal::max(straight - brightest * white, 0.0F);
            const float3 dry = metal::clamp((straight - given_off) / white, 0.005F, brightest);
            const metal_surface_properties plain = with<&metal_surface_properties::base>(metal_surface_properties(metal_surface_properties_dielectric), float4(dry, 1.0F));
            const metal_surface_properties soaked = found.wet(plain, weather.soil);
            const float clear = metal::exp(-2.0F * weather.turbidity * found.puddle);
            const float3 bed = white * metal::mix(0.7F * dry, soaked.base.rgb, clear);
            const float shine = found.shining(weather.soil.roughness);
            const auto mirrored = [&] {
                const float3 mirror = found.water_normal;
                const float cosine = metal::max(-metal::dot(mirror, sight.direction), 0.01F);
                const float3 turned = metal::reflect(sight.direction, mirror);
                const float3 heading = metal::normalize(float3(turned.x, metal::max(turned.y, 0.01F), turned.z));
                const float rough = metal::mix(0.02F, 0.0F, found.flooded);
                const float cone = 2.0F * metal::sqrt(found.water_variance + rough);
                const float strength = shine * dielectric_fresnel(cosine, water);
                const float3 reflection = reflected_light(picture, levels, frame.surroundings, point, heading, cone, pixel, footprint, frame.steps);
                return bed * (1.0F - strength) + strength * reflection;
            };
            return (shine > 0.0F ? mirrored() : bed) + given_off;
        };
        const auto snowy = [&] {
            const float3 halfway = safe_normalize(float3(light.direction) - sight.direction);
            const float sun = lit * metal::max(metal::dot(found.snow_normal, float3(light.direction)), 0.0F);
            const float flashed = snow.sparkle > 0.0F && snow.facets > 0.0F && sun > 0.0F ? sparkled(snow, point, halfway, footprint, branch(weather.fall.seed, 8U)) : 0.0F;
            return float3(snow.color) * arriving(found.snow_normal) + sun * flashed * float3(light.sun);
        };
        const bool watered = found.moisture + found.film + found.puddle > 0.0F;
        const float3 ground = watered ? wet() : base.a > 0.0F ? base.rgb / base.a : float3(0.0F);
        const float3 color = found.snowy > 0.0F ? metal::mix(ground, snowy(), found.snowy) : ground;
        return Drawn{float4(color * base.a, base.a), float4(found.moisture, 1000.0F * float3(found.film, found.puddle, found.snow))};
    };
    const Drawn drawn = present(point) ? weathered() : Drawn{base, float4(0.0F)};
    write_bound(output, display_encoded_premultiplied(metal::min(drawn.picture, float(HALF_MAX)), frame.encoding), position);
    write_bound(settled, drawn.settled, position);
}
