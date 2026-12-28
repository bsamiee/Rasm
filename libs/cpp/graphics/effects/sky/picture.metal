#include "clouds.hpp"
#include "fog.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "picture.h"
#include "stars.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto returned_light(const effect_sky_source body, const metal::texture2d<float> face, const float3 sight, const float radius) -> float4 {
    constexpr float least_phase = 1.0e-3F;
    constexpr float least_whole = 1.0e-5F;
    const float3 toward(body.direction);
    const float3 lit(body.lit);
    const metal::float3x3 frame = shading::basis(toward, float3(body.north));
    const float2 across = (sight - toward) * metal::float2x3(frame[1], frame[0]) / radius;
    const float facing = metal::sqrt(metal::saturate(1.0F - metal::length_squared(across)));
    const float arriving = metal::max(metal::dot(frame[1] * across.x + frame[0] * across.y - toward * facing, lit), 0.0F);
    const float phase = metal::max(metal::acos(metal::clamp(-metal::dot(lit, toward), -1.0F, 1.0F)), least_phase);
    const float whole = metal::max(1.0F + metal::sin(0.5F * phase) * metal::tan(0.5F * phase) * metal::log(metal::tan(0.25F * phase)), least_whole);
    const auto pictured = [&] { return float4(shading_air_shares(packed_float3(bilinear(face, (0.5F + 0.5F * float2(across.x, -across.y)) * float2(texture_extent(face))).rgb))); };
    const float4 drawn = metal::is_null_texture(face) ? float4(1.0F) : pictured();
    return drawn * safe_div(2.0F * arriving, (arriving + facing) * whole);
}

[[gnu::always_inline]] static inline auto body_light(
    const shading_camera_view view, const float2 at, const float3 ray, const effect_sky_source body, const metal::texture2d<float> face, const float altitude, const Atmosphere atmosphere) -> float4 {
    constexpr float widest_pixel = 0.5F;
    constexpr float limb_pixels = 8.0F;
    const float3 toward(body.direction);
    const float radius = metal::fast::sin(body.angular_radius);
    const float reach = radius + widest_pixel;
    const float level = metal::fast::sin(horizon_angle(altitude, *atmosphere.medium));
    const auto disc = [&] {
        const auto beside = [&](const float2 offset) { return world_ray(view, at + offset).direction; };
        const float3 horizontal = beside(float2(0.5F, 0.0F)) - beside(float2(-0.5F, 0.0F));
        const float3 vertical = beside(float2(0.0F, 0.5F)) - beside(float2(0.0F, -0.5F));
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
            const float sine = metal::precise::length(metal::cross(sample, toward));
            const float rim = metal::fast::sqrt(metal::saturate(1.0F - (sine * sine) / (radius * radius)));
            const float pixels = M_PI_F * radius * radius / area;
            const float resolved = pixels / (pixels + limb_pixels);
            const auto shining = [&] { return float4(metal::mix(1.0F, metal::mix(2.0F / 3.0F, rim, resolved), body.limb)); };
            const auto returning = [&] { return metal::mix(float4(1.0F), returned_light(body, face, sample, radius), resolved); };
            const float4 profile = metal::any(float3(body.lit) != 0.0F) ? returning() : shining();
            const float spread = M_PI_F * radius * radius * (1.0F - body.limb / 3.0F);
            return float4(body.irradiance) * atmosphere.passed(float3(0.0F, altitude, 0.0F), sample) * profile * (covered / spread);
        };
        return covered > 0.0F ? lit() : float4(0.0F);
    };
    return radius > 0.0F && metal::length_squared(toward - ray) < reach * reach ? disc() : float4(0.0F);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TABLES]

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

// --- [PICTURES]

[[kernel]] void effect_sky(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depths [[texture(1)]],
    metal::texture2d<float> cover [[texture(2)]],
    metal::texture2d<float> clear [[texture(3)]],
    metal::texture2d<float> aurora [[texture(4)]],
    metal::texture2d<float> galaxy [[texture(5)]],
    const metal::array<metal::texture2d<float>, effect_sky_most_bodies> faces [[texture(6)]],
    constant effect_sky_medium& medium [[buffer(0)]],
    constant effect_sky_sight& sight [[buffer(1)]],
    constant effect_sky_night& night [[buffer(2)]],
    constant effect_sky_lens& lens [[buffer(3)]]) {
    const uint2 position = grid_position();
    const float2 at = shading::sample_position(position);
    const float3 ray = world_ray(lens.view, at).direction;
    const Atmosphere atmosphere{&medium, depths, metal::texture2d<float>{}};
    const float4 lit = fold(Steps<effect_sky_most_bodies>(lens.discs != 0U ? sight.count : 0U), sky_light(clear, ray, medium, sight), [&](const uint index, const float4 held) {
        return held + body_light(lens.view, at, ray, sight.bodies[index], faces[sight.bodies[index].body], sight.altitude, atmosphere);
    });
    const float2 uv = at / float2(texture_extent(output));
    const bool dark = night.airglow + night.zodiacal + night.starlight > 0.0F;
    const auto above = [&] {
        const float4 glowing = dark ? sight.exposure * night_light(ray, brightest_body(sight), night, galaxy) : float4(0.0F);
        const float4 curtains = sampled_or(aurora, uv, float4(0.0F));
        return atmosphere.passed(float3(0.0F, sight.altitude, 0.0F), ray) * (glowing + curtains);
    };
    const float4 light = dark || !metal::is_null_texture(aurora) ? sight.exposure * lit + above() : sight.exposure * lit;
    const float shown = metal::saturate(sampled_or(cover, uv, float4(1.0F)).x);
    output.write(present(ray) ? finished(premultiply(float4(air_seen(light), shown)), lens) : float4(0.0F), position);
}

[[kernel]] void effect_air(metal::texture2d<float, metal::access::write> light [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture2d<float, metal::access::write> distances [[texture(2)]],
    metal::texture2d<float, metal::access::write> sunlight [[texture(3)]],
    metal::texture2d<float> depths [[texture(4)]],
    metal::texture2d<float> scattered [[texture(5)]],
    metal::texture2d<float, metal::access::read> depth [[texture(6)]],
    const metal::array<metal::texture3d<float>, effect_cloud_most_decks> stored [[texture(7)]],
    constant effect_sky_medium& medium [[buffer(0)]],
    constant effect_sky_sight& sight [[buffer(1)]],
    constant effect_sky_lens& lens [[buffer(2)]],
    constant Cloud_march& march [[buffer(3)]],
    const device Cloud_row* const rows [[buffer(4)]]) {
    const uint2 position = grid_position();
    const uint2 size = metal::max(metal::max(texture_extent(light), texture_extent(transmission)), metal::max(texture_extent(distances), texture_extent(sunlight)));
    const Ray view = world_ray(lens.view, shading::sample_position(position));
    const float distance = scene_distance(lens, view, depth, position, size);
    const bool stands = metal::isfinite(distance);
    const bool marched = stands && !(metal::is_null_texture(light) && metal::is_null_texture(transmission) && metal::is_null_texture(distances));
    const Atmosphere atmosphere{&medium, depths, scattered};
    const Cloud_shades shades{rows, march.count, march.bodies, medium.radius, march.reach, stored};
    const auto open = [&](const float3 point, const uint body) { return shades.passed(point, float3(sight.bodies[body].direction), body); };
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
    metal::texture2d<float> clouds [[texture(6)]],
    constant effect_sky_lens& lens [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 size = texture_extent(output);
    const float2 uv = shading::sample_position(position) / float2(size);
    const float4 stood = sampled_or(scene, uv, float4(0.0F));
    const float4 sky = sampled_or(behind, uv, float4(0.0F));
    const shading_camera_depth coding = lens.view.depth;
    const auto standing = [&](const uint2 texel) { return metal::is_null_texture(depth) ? INFINITY : coding(depth.read(texel).x); };
    const auto laid = [&] { return clouds_before(clouds, position, size, metal::is_null_texture(depth) ? size : texture_extent(depth), standing); };
    const float4 cloud = metal::is_null_texture(clouds) ? float4(0.0F) : laid();
    const auto within = [&] {
        const bool stands = metal::is_null_texture(behind) || metal::isfinite(scene_distance(lens, world_ray(lens.view, shading::sample_position(position)), depth, position, size));
        const float4 seen(stood.rgb * sampled_or(transmission, uv, float4(1.0F)).rgb + stood.a * sampled_or(light, uv, float4(0.0F)).rgb, stood.a);
        return source_over(stands ? source_over(sky, seen) : sky, cloud);
    };
    output.write(finished(metal::is_null_texture(depth) ? source_over(source_over(sky, cloud), stood) : within(), lens), position);
}

[[kernel]] void effect_fog(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> behind [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant effect_sky_fog& fog [[buffer(0)]],
    const device uchar* const fields [[buffer(1)]],
    constant effect_sky_lens& lens [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint2 size = texture_extent(output);
    const float2 at = shading::sample_position(position);
    const Fog_sight sight{world_ray(lens.view, at), world_ray(lens.view, at + float2(1.0F, 0.0F)), world_ray(lens.view, at + float2(0.0F, 1.0F))};
    const float2 uv = at / float2(size);
    const float4 color = sampled_or(behind, uv, float4(0.0F));
    const float distance = scene_distance(lens, sight.ray, depth, position, size);
    output.write(finished(fog_over(color, sight, distance, Fog_fields{Field_textures::behind(fields, float2(size)), uv}, fields, fog), lens), position);
}
