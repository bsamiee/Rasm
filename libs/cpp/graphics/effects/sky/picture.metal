#include "clouds.hxx"
#include "fog.h"
#include "graphics/effects/volumes/lit_scene.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/visibility.h"
#include "picture.h"
#include "stars.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Sky_shades {
    Cloud_shades clouds;
    const constant effect_sky_sight& sight;
    const constant effect_volume_shade& shade;
    metal::texture2d<float, metal::access::read> drawn;

    auto operator()(const float3 point, const uint body) const -> float {
        const float passed = clouds.passed(point, float3(sight.bodies[body].direction), body);
        const bool cast = !metal::is_null_texture(drawn) && sight.bodies[body].body == shade.lamp && passed > 0.0F;
        return cast ? passed * graphics::shading::Depth_shade{shading_camera_view(shade.view), drawn, shade.bias}(point) : passed;
    }
};

struct Fog_ray {
    const constant effect_sky_fog& fog;
    float altitude;
    float slope;

    static auto along(const constant effect_sky_fog& fog, const Ray sight) -> Fog_ray {
        constexpr float level = 1.0e-12F;
        return {fog, sight.origin.y, metal::abs(sight.direction.y) < level ? metal::copysign(level, sight.direction.y) : sight.direction.y};
    }

    auto at(const float distance) const -> float { return metal::fma(slope, distance, altitude); }

    auto between(const float lowest, const float highest, const graphics::shading::Ray_interval crossed) const -> graphics::shading::Ray_interval {
#pragma METAL fp math_mode(safe)
        const float2 reached = (float2(lowest, highest) - altitude) / slope;
        return {metal::max(crossed.first, metal::min(reached.x, reached.y)), metal::min(crossed.last, metal::max(reached.x, reached.y))};
    }

    auto density(const float start, const float end) const -> float { return effect_sky_density({.height = fog.height, .thickness = fog.thickness, .profile = fog.profile}, start, end); }

    auto depth(const graphics::shading::Ray_interval crossed) const -> float { return fog.extinction * crossed.length() * density(at(crossed.first), at(crossed.last)); }

    template <typename Share>
    auto uneven(const graphics::shading::Ray_interval crossed, const Share share) const -> float {
#pragma METAL fp math_mode(safe)
        constexpr float faint = 6.0F;
        constexpr float opaque = 8.0F;

        struct Reached {
            float depth;
            float edge;
        };

        const bool layered = fog.profile == effect_sky_profile_layer;
        const graphics::shading::Ray_interval dense = between(layered ? fog.height - fog.thickness : -INFINITY, fog.height + (layered ? fog.thickness : faint * fog.thickness), crossed);
        const float entered = at(dense.first);
        const float scale = metal::min(fog.thickness / metal::abs(slope) + 1.0F / fog.extinction, 1.0F / (fog.extinction * density(entered, entered)));
        const float near = metal::min(dense.length(), opaque * scale);
        const float opening = near < dense.length() ? 0.5F : 1.0F;
        const Steps<effect_sky_most_fog_samples> steps(fog.samples);
        const auto place = [&](const float part) {
            const float opened = scale * expm1(metal::min(part / opening, 1.0F) * log1p(near / scale));
            return dense.first + (part > opening ? near * metal::powr(dense.length() / near, (part - opening) / (1.0F - opening)) : opened);
        };
        return fold(steps, Reached{0.0F, crossed.first}, [&](const uint index, const Reached held) {
            const float last = index + 1U < steps.count ? place(float(index + 1U) / float(steps.count)) : crossed.last;
            const float taken = depth({held.edge, last});
            return Reached{taken > 0.0F ? metal::fma(taken, share(place((float(index) + 0.5F) / float(steps.count))), held.depth) : held.depth, last};
        }).depth;
    }
};

struct Fog_sight {
    Ray ray;
    Ray beside MEANING("The way through the next pixel");
    Ray below MEANING("The way through the one under it");

    auto at(const float distance) const -> float3 { return metal::fma(float3(distance), ray.direction, ray.origin); }

    auto step(const Ray next, const float distance) const -> float3 { return metal::fma(float3(distance), next.direction - ray.direction, next.origin - ray.origin); }

    auto location(const float distance, const float3 origin) const -> Surface_location { return {at(distance) - origin, step(beside, distance), step(below, distance)}; }
};

struct Fog_fields {
    Field_textures textures;
    float2 uv;

    auto extent() const -> float2 { return textures.extent(); }

    auto picture(const uint slot) const -> Texture_picture { return textures.picture(slot); }

    [[gnu::always_inline]] auto placed(const Field_site at, const field_basis basis) const -> Field_site {
        const Surface_location seen{float3(uv * extent(), 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)};
        return basis == field_basis_frame || basis == field_basis_side ? textures.placed(Field_site(seen, at.time, at.shutter), basis) : at;
    }
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto returned_light(const effect_sky_source body, const metal::texture2d<float> face, const float3 sight, const float radius) -> float4 {
    constexpr float least_phase = 1.0e-3F;
    constexpr float least_whole = 1.0e-5F;
    const float3 toward(body.direction);
    const float3 lit(body.lit);
    const metal::float3x3 frame = graphics::shading::basis(toward, float3(body.north));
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
            const float resolved = metal::smoothstep(0.0F, limb_pixels, pixels);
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

template <typename Standing>
[[gnu::always_inline]] static inline auto clouds_before(const metal::texture2d<float> clouds, const uint2 position, const uint2 size, const Standing standing) -> float4 {
    constexpr float same = 0.1F;

    struct Laid {
        float4 sum;
        float weight;
        float4 thinnest;
    };

    const uint2 extent = texture_extent(clouds);
    const float own = standing(position, size);
    const float2 at = graphics::shading::sample_position(position) * float2(extent) / float2(size) - 0.5F;
    const float2 first = metal::floor(at);
    const auto laid = [&] {
        const Laid found = fold(Steps<4U>(), Laid{float4(0.0F), 0.0F, float4(INFINITY)}, [&](const uint index, const Laid held) {
            const float2 corner(float(index & 1U), float(index >> 1U));
            const uint2 texel = uint2(metal::clamp(first + corner, float2(0.0F), float2(extent) - 1.0F));
            const float beside = standing(texel, extent);
            const float2 near = 1.0F - metal::abs(at - first - corner);
            const float weight = near.x * near.y * (own == beside ? 1.0F : 1.0F - metal::smoothstep(0.5F * same, same, metal::abs(own - beside) / metal::min(own, beside)));
            const float4 color = clouds.read(texel);
            return Laid{weight > 0.0F ? held.sum + weight * color : held.sum, held.weight + metal::max(weight, 0.0F), color.a < held.thinnest.a ? color : held.thinnest};
        });
        return found.weight > 0.01F ? found.sum / found.weight : metal::isfinite(own) ? found.thinnest : clouds.read(metal::min(uint2(at + 0.5F), extent - 1U));
    };
    return metal::all(extent == size) ? clouds.read(position) : laid();
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TABLES]

[[kernel]] void effect_air_depth(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant effect_sky_medium& medium [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(output);
    const Air_mapping::Start start = Air_mapping::covering(medium, extent.y).start(float2(pixel) / float2(extent - 1U));
    const float3 origin(0.0F, start.altitude, 0.0F);
    const float3 ray(metal::precise::sqrt(graphics::shading::difference_of_squares(1.0F, start.cosine)), start.cosine, 0.0F);
    const auto taken = [](const float4 held, const float3, const Air_sample& here, const float, const float width) { return held + width * here.extinction; };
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
    const auto crossed = [&](const Scattered held, const float3 point, const Air_sample& here, const float, const float width) {
        const float4 taken = here.extinction * width;
        const float4 left = metal::exp(-taken);
        const float4 sent = held.left * here.scattering * (width * exprel(-taken, left));
        return Scattered{held.once + graphics::shading::isotropic_phase * sent * atmosphere.passed(point, toward), held.again + sent, held.left * left};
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
    const float3 ray = sky_direction(graphics::shading::sample_position(pixel) / float2(texture_extent(output)), horizon_angle(sight.altitude, medium));
    const Atmosphere atmosphere{&medium, depths, scattered};
    const float4 light = atmosphere.between(float3(0.0F, sight.altitude, 0.0F), ray, INFINITY, sight, [](const float3, const uint) { return 1.0F; }).radiance;
    output.write(light / Air_phases::along(ray, medium, sight).aureole(medium, sight), pixel);
}

// --- [PICTURES]

[[kernel]] void effect_sky_radiance(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> sky [[texture(1)]]) {
    constexpr metal::sampler smooth(metal::filter::linear, metal::address::clamp_to_edge);
    const uint2 texel = grid_position();
    const auto light = [&](const float2 uv) { return sky.sample(smooth, uv, metal::level(0.0F)).rgb; };
    output.write(graphics::shading::integrate_environment_texel(texel, float2(texture_extent(output)), light), texel);
}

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
    const float2 at = graphics::shading::sample_position(position);
    const float3 ray = sky_ray(lens, at).direction;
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
    metal::texture2d<float> depths [[texture(3)]],
    metal::texture2d<float> scattered [[texture(4)]],
    metal::texture2d<float, metal::access::read> depth [[texture(5)]],
    const metal::array<metal::texture3d<float>, effect_cloud_most_decks> stored [[texture(6)]],
    metal::texture2d<float, metal::access::read> drawn [[texture(6 + effect_cloud_most_decks)]],
    constant effect_sky_medium& medium [[buffer(0)]],
    constant effect_sky_sight& sight [[buffer(1)]],
    constant effect_sky_lens& lens [[buffer(2)]],
    constant Cloud_march& march [[buffer(3)]],
    const device Cloud_row* const rows [[buffer(4)]],
    constant effect_volume_shade& shade [[buffer(5)]]) {
    const uint2 position = grid_position();
    const uint2 size = metal::max(metal::max(texture_extent(light), texture_extent(transmission)), texture_extent(distances));
    const Ray view = world_ray(lens.view, graphics::shading::sample_position(position));
    const float distance = scene_distance(lens, view, depth, position, size);
    const Atmosphere atmosphere{&medium, depths, scattered};
    const Sky_shades open{{rows, march.count, march.bodies, medium.radius, march.reach, stored}, sight, shade, drawn};
    const graphics::shading::Transported<4> seen = metal::isfinite(distance) ? atmosphere.between(view.origin, view.direction, distance, sight, open) : graphics::shading::Transported<4>::clear();
    const float2 along = seen.distance();
    write_bound(light, float4(metal::min(air_seen(seen.radiance) * sight.exposure, float(HALF_MAX)), 1.0F), position);
    write_bound(transmission, float4(air_passed(seen.transmission), 1.0F), position);
    write_bound(distances, float4(metal::select(along, float2(0.0F), metal::isinf(along)), 0.0F, 0.0F), position);
}

[[kernel]] void effect_sky_ground(metal::texture2d<float, metal::access::write> sunlight [[texture(0)]],
    metal::texture2d<float> depths [[texture(1)]],
    metal::texture2d<float> scattered [[texture(2)]],
    metal::texture2d<float, metal::access::read> depth [[texture(3)]],
    const metal::array<metal::texture3d<float>, effect_cloud_most_decks> stored [[texture(4)]],
    metal::texture2d<float, metal::access::read> drawn [[texture(4 + effect_cloud_most_decks)]],
    constant effect_sky_medium& medium [[buffer(0)]],
    constant effect_sky_sight& sight [[buffer(1)]],
    constant effect_sky_lens& lens [[buffer(2)]],
    constant Cloud_march& march [[buffer(3)]],
    const device Cloud_row* const rows [[buffer(4)]],
    constant effect_volume_shade& shade [[buffer(5)]]) {
    const uint2 position = grid_position();
    const Ray view = world_ray(lens.view, graphics::shading::sample_position(position));
    const float distance = scene_distance(lens, view, depth, position, texture_extent(sunlight));
    const float level = safe_div(lens.level - view.origin.y, view.direction.y);
    const float reached = level > 0.0F ? metal::min(distance, level) : distance;
    const auto met = [&] {
        const Atmosphere atmosphere{&medium, depths, scattered};
        const effect_sky_source body = sight.bodies[0];
        const float3 point = view.origin + view.direction * reached;
        const auto arriving = [&](const float3 place) { return air_passed(atmosphere.passed(place, float3(body.direction), body.angular_radius)); };
        const Sky_shades open{{rows, march.count, march.bodies, medium.radius, march.reach, stored}, sight, shade, drawn};
        const float3 lit = sight.count > 0U ? safe_div(arriving(point), arriving(float3(0.0F, sight.altitude, 0.0F))) * open(point, 0U) : float3(0.0F);
        return float4(lit, Cloud_decks::around(rows, march.count, medium.radius, march.reach, float3(0.0F, 1.0F, 0.0F)).raining(point));
    };
    sunlight.write(metal::isfinite(reached) ? met() : float4(0.0F), position);
}

[[kernel]] void effect_sky_lights(device shading_light* const dimmed [[buffer(0)]],
    const metal::array<metal::texture3d<float>, effect_cloud_most_decks> stored [[texture(0)]],
    constant shading_light* const lights [[buffer(1)]],
    constant effect_sky_medium& medium [[buffer(2)]],
    constant effect_sky_sight& sight [[buffer(3)]],
    constant Cloud_march& march [[buffer(4)]],
    const device Cloud_row* const rows [[buffer(5)]]) {
    const uint index = grid_index().x;
    const Cloud_shades shades{rows, march.count, march.bodies, medium.radius, march.reach, stored};
    const effect_sky_source body = sight.bodies[index];
    const shading_light light = lights[body.body];
    const float3 eye(0.0F, sight.altitude, 0.0F);
    dimmed[body.body] = with<&shading_light::radiance>(light, packed_float3(shades.passed(eye, float3(body.direction), index) * float3(light.radiance)));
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
    const float2 uv = graphics::shading::sample_position(position) / float2(size);
    const float4 stood = sampled_or(scene, uv, float4(0.0F));
    const float4 sky = sampled_or(behind, uv, float4(0.0F));
    const shading_camera_depth coding = lens.view.depth;
    const auto standing = [&](const uint2 texel, const uint2 extent) {
        const auto stored = [&] { return depth.read(texel_under(graphics::shading::sample_position(texel) / float2(extent), texture_extent(depth))).x; };
        return metal::is_null_texture(depth) ? INFINITY : coding(stored());
    };
    const float4 cloud = metal::is_null_texture(clouds) ? float4(0.0F) : clouds_before(clouds, position, size, standing);
    const auto within = [&] {
        const bool stands = metal::is_null_texture(behind) || metal::isfinite(scene_distance(lens, world_ray(lens.view, graphics::shading::sample_position(position)), depth, position, size));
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
    constexpr float farthest = 1.0e7F;
    const uint2 position = grid_position();
    const uint2 size = texture_extent(output);
    const float2 at = graphics::shading::sample_position(position);
    const float2 uv = at / float2(size);
    const Fog_sight sight{sky_ray(lens, at), sky_ray(lens, at + float2(1.0F, 0.0F)), sky_ray(lens, at + float2(0.0F, 1.0F))};
    const Fog_fields host{Field_textures::behind(fields, float2(size)), uv};
    const float4 color = sampled_or(behind, uv, float4(0.0F));
    const graphics::shading::Ray_interval crossed{fog.start, metal::min(scene_distance(lens, sight.ray, depth, position, size), fog.cutoff > 0.0F ? fog.cutoff : farthest)};
    const auto share = [&](const float place) {
        const Field_site here(sight.location(place, float3(fog.travel)), fog.time);
        const float extinction = fields_followed(fields, shared_fields(fields_form), here, host, float(fog.extinction), field_reach_texel, uint(__builtin_offsetof(effect_sky_fog, extinction)));
        return metal::max(extinction, 0.0F) / fog.extinction;
    };
    const auto fogged = [&] {
        const Fog_ray ray = Fog_ray::along(fog, sight.ray);
        const float coverage = -expm1(-(fields_form == uint(field_chain_form_none) ? ray.depth(crossed) : ray.uneven(crossed, share)));
        const float cosine = metal::clamp(metal::dot(sight.ray.direction, float3(fog.toward)), -1.0F, 1.0F);
        const imaging_density_transfer paint = fog.paint;
        return paint(Density_tone{.density = coverage, .cosine = cosine}, paint.colors, paint.glow, coverage).over(color, paint.absorbed);
    };
    output.write(finished(fog.extinction > 0.0F && crossed.length() > 0.0F ? fogged() : color, lens), position);
}
