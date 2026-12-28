#include "graphics/effects/scene.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "surface.h"

using shading::backed;
using shading::draine;
using shading::Environment;
using shading::Lamps;
using shading::Light;
using shading::Lit_surface;
using shading::marched;
using shading::Mirror_lobe;
using shading::Ray_path;
using shading::Received;
using shading::sample_position;
using shading::Slope_moments;
using shading::Studio;
using shading::Surroundings;
using shading::Tangent_plane;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float3 upward(0.0F, 1.0F, 0.0F);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIGHT]

struct Water_room {
    Scene_picture picture;
    constant effect_water_frame* frame;
    float3 point;
    float pixel;
    float footprint;

    auto radiance(const float3 heading, const float slope) const -> float3 {
        const metal_environment around = frame->surroundings;
        const float seen = M_PI_F * slope * slope;
        return metal::is_null_texture(around.radiance) ? Studio{metal_studio_photographic}.radiance(heading.xzy, seen) : Environment{around}.radiance(heading, seen);
    }

    auto irradiance() const -> float3 { return M_PI_F * radiance(upward, 1.0F); }

    auto arriving(const Mirror_lobe lobe) const -> float3 {
        const float3 heading = metal::normalize(float3(lobe.axis.x, metal::max(lobe.axis.y, 0.0F), lobe.axis.z));
        const bool pictured = !metal::is_null_texture(picture.light) && !lobe.diffuse;
        return pictured ? reflected(picture, frame->surroundings, point, heading, 2.0F * lobe.slope(), pixel, footprint, frame->steps) : radiance(heading, lobe.diffuse ? 1.0F : lobe.slope());
    }
};

struct Reaching_lamps {
    Lamps<effect_water_most_lamps> held;
    float share;

    template <typename Response>
    auto received(const float3 point, const Mirror_lobe lobe, const Response response, const fluorescence body = {}) const -> Received {
        const Received lit = held.received(point, lobe, response, body);
        return {share * lit.radiance, share * lit.glow};
    }

    auto irradiance(const float3 point, const float3 normal) const -> float3 { return share * held.irradiance(point, normal); }
};

// --- [DEPTHS]

struct Water_depths {
    struct Sunken {
        float3 toward;
        float3 light;
    };

    struct Seen {
        float3 light;
        float3 kept;
    };

    effect_water_look look;
    Water_surface surface;
    float level;
    uint samples;
    uint lamps;
    metal::array<Sunken, effect_water_most_lamps> sunken;
    float3 skylight;

    [[gnu::always_inline]] static auto under(
        const effect_water_look look, const Water_surface surface, const float level, const uint samples, const Reaching_lamps lamps, const float3 point, const float3 sky) -> Water_depths {
        const auto entered = [&](const float cosine) { return 1.0F - dielectric_fresnel(cosine, look.ior); };
        const auto bent = [&](const uint index) {
            const auto shining = [&] {
                const metal_light lamp = lamps.held.held[index];
                const float3 toward = safe_normalize(float3(lamp.center) - float(lamp.shape != metal_light_shape_distant) * point);
                const float3 inside = metal::refract(-toward, upward, 1.0F / look.ior);
                const float3 light = toward.y > 0.0F ? lamps.share * entered(toward.y) * Light{lamp}.irradiance(point, upward) : float3(0.0F);
                return Sunken{metal::any(inside != 0.0F) ? -inside : upward, light};
            };
            return index < lamps.held.count ? shining() : Sunken{upward, float3(0.0F)};
        };
        return {look, surface, level, samples, lamps.held.count, collected<uint(effect_water_most_lamps)>(bent), entered(1.0F) * sky};
    }

    auto arriving(const float under, const float3 heading) const -> float3 {
        constexpr float grazing = 0.1F;
        const float3 loss(look.absorption);
        return fold(Steps<effect_water_most_lamps>(lamps), skylight * metal::exp(-loss * under), [&](const uint index, const float3 held) {
            const Sunken lamp = sunken[index];
            const float lean = 4.0F * M_PI_F * draine(metal::dot(heading, lamp.toward), metal_phase_lobe{look.asymmetry, 0.0F});
            return held + lean * lamp.light * metal::exp(-loss * (under / metal::max(lamp.toward.y, grazing)));
        });
    }

    auto along(const float3 start, const float3 heading, const float length, const float2 aside) const -> Seen {
        constexpr float opaque = 6.0F;
        constexpr float farthest = 1e4F;
        constexpr float growth = 2.0F;
        const float3 loss(look.absorption);
        const float clearest = metal::min3(loss.x, loss.y, loss.z);
        const float reach = metal::any(loss > 0.0F) ? metal::min3(length, safe_div(opaque, clearest, farthest), farthest) : 0.0F;
        const auto gathered = [&](const uint, const Seen held, const float, const float place, const float width) {
            const float3 point = start + heading * place;
            const float under = metal::max(level + surface.raised(point.xz - aside, width).y - point.y, 0.0F);
            const float3 passed = metal::exp(-loss * width);
            return Seen{held.light - held.kept * expm1(-loss * width, passed) * (M_2_PI_F * float3(look.color)) * arriving(under, heading), held.kept * passed};
        };
        return marched(Ray_path{{0.0F, reach}}, Steps<32U>(samples), growth, 0.5F, Seen{float3(0.0F), float3(1.0F)}, gathered);
    }

    auto floored(const float under) const -> float3 {
        const float3 lit = fold(Steps<effect_water_most_lamps>(lamps), skylight, [&](const uint index, const float3 held) { return held + sunken[index].light; });
        return M_1_PI_F * float3(look.bed) * lit * metal::exp(-float3(look.absorption) * under);
    }
};

// --- [RELIEF]

struct Water_meeting {
    float before;
    float at;
    float2 aside;
    bool met;
};

struct Foam_cover {
    float share;
    float2 slope;

    [[gnu::always_inline]] static auto of(const effect_water_look look, const float fresh, const float2 origin, const float footprint) -> Foam_cover {
        constexpr float widest_wall = 0.75F;
        constexpr float softness = 0.2F;
        const auto bubbled = [&] {
            const auto border = Cells<>{{}, 1.0F, 0.0F}(placed(origin / look.foam_scale, metal::float2x2(footprint / look.foam_scale))).border();
            const float wall = (widest_wall + softness) * fresh;
            const float covered = metal::smoothstep(0.0F, softness, wall - border.value);
            return Foam_cover{covered, -covered * fresh * look.foam_relief / look.foam_scale * border.slope.xy};
        };
        return fresh > 0.0F ? bubbled() : Foam_cover{0.0F, float2(0.0F)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto water_met(const thread Water_surface& surface, const Ray sight, const float level, const float tallest, const float pixel, const float farthest, const uint steps) -> Water_meeting {
    constexpr float level_sight = 1e-5F;
    const float rise = metal::copysign(metal::max(metal::abs(sight.direction.y), level_sight), sight.direction.y);
    const float2 ends = (level + float2(tallest, -tallest) - sight.origin.y) / rise;
    const float first = metal::max(metal::min(ends.x, ends.y), 0.0F);
    const float last = metal::min(metal::max(ends.x, ends.y), farthest);
    const auto lifted = [&](const float distance, const float2 aside) {
        const float3 point = sight.origin + distance * sight.direction;
        const float3 raised = surface.raised(point.xz - aside, pixel * distance);
        return float3(raised.xz, point.y - level - raised.y);
    };
    const auto walked = [&] {
        const float3 start = lifted(first, float2(0.0F));
        const float even = safe_div(first, last);
        const auto step = [&](const uint index, const Water_meeting held) {
            const float share = float(index + 1U) / float(steps);
            const float distance = metal::mix(first, last, share * metal::mix(share, 1.0F, even));
            const float3 found = lifted(distance, held.aside);
            return Water_meeting{held.at, distance, found.xy, found.z * start.z <= 0.0F};
        };
        const Water_meeting crossed = fold(Steps<128U>(steps), Water_meeting{first, first, start.xy, false}, step, [](const Water_meeting held) { return !held.met; });
        const auto halved = [&](const uint, const Water_meeting held) {
            const float middle = 0.5F * (held.before + held.at);
            const float3 found = lifted(middle, held.aside);
            return found.z * start.z <= 0.0F ? Water_meeting{held.before, middle, found.xy, true} : Water_meeting{middle, held.at, found.xy, true};
        };
        return crossed.met ? fold(Steps<6U>(), crossed, halved) : crossed;
    };
    return last > first ? walked() : Water_meeting{0.0F, INFINITY, float2(0.0F), false};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_water_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float> light [[texture(3)]],
    metal::texture2d<float, metal::access::read> beyond [[texture(4)]],
    metal::texture2d_array<float> waves [[texture(5)]],
    metal::texture2d_array<float> foam [[texture(6)]],
    metal::texture2d<float> sunlight [[texture(7)]],
    constant effect_water_frame& frame [[buffer(0)]],
    constant metal_light* const lamps [[buffer(1)]]) {
    constexpr float grazing = 0.01F;
    const uint2 position = grid_position();
    const float2 at = sample_position(position);
    const float2 share = at / float2(texture_extent(output));
    const effect_water_look look = frame.look;
    const bool stands = !metal::is_null_texture(depth);
    const Scene_picture picture{frame.view, frame.seen, frame.level - look.depth, depth, light, beyond};
    const Ray sight = picture.ray(at);
    const float pixel = picture.pixel(at);
    const float standing = picture.distance(sight, at);
    const Water_surface surface{waves, frame.bands};
    const Water_meeting meeting = water_met(surface, sight, frame.level, frame.tallest, pixel, stands ? standing : INFINITY, frame.steps);
    const float3 point = sight.origin + (meeting.met ? meeting.at : 0.0F) * sight.direction;
    const float footprint = (meeting.met ? pixel * meeting.at : 0.0F) * metal::rsqrt(metal::max(metal::abs(sight.direction.y), grazing));
    const float2 origin = point.xz - meeting.aside;
    const Water_room room{picture, &frame, point, pixel, footprint};
    const Reaching_lamps shining{{lamps, frame.lamps}, metal::is_null_texture(sunlight) ? 1.0F : sunlight.sample(scene_light, share, metal::level(0.0F)).r};
    const float3 sky = room.irradiance();
    const Water_depths depths = Water_depths::under(look, surface, frame.level, frame.samples, shining, point, sky);
    const float4 own = metal::is_null_texture(scene) ? float4(0.0F) : scene.sample(scene_light, share, metal::level(0.0F));

    const auto below = [&](const float3 heading) {
        const float bed = metal::isfinite(standing) ? sight.origin.y + standing * sight.direction.y : frame.level - look.depth;
        const float length = heading.y < 0.0F ? metal::max(point.y - bed, 0.0F) / metal::max(-heading.y, grazing) : INFINITY;
        const auto shown = [&] {
            const Projected seen = camera_pixel(picture.seen, float4(point + length * heading, 1.0F));
            const float2 found = picture.place(seen);
            const float near = camera_pixel(picture.seen, float4(point, 1.0F)).depth;
            const bool sunk = Scene_picture::holds(found) && picture.seen.depth(beyond.read(Scene_picture::stored(beyond, found)).x) >= near;
            return (sunk ? picture.shown(found, 0.0F, pixel).rgb : own.rgb) * metal::exp(-float3(look.absorption) * metal::max(frame.level - bed, 0.0F));
        };
        const Water_depths::Seen seen = depths.along(point, heading, length, meeting.aside);
        const auto floor = [&] { return stands && own.a > 0.0F ? shown() : depths.floored(frame.level - bed); };
        return seen.light + (heading.y < 0.0F ? seen.kept * floor() : float3(0.0F));
    };
    const auto surfaced = [&] {
        const Water_relief relief = surface.relief(origin, footprint);
        const float3 hidden = surface.hidden(footprint);
        const float3 normal = relief.normal();
        const Slope_moments moments{-normal.xz / metal::max(normal.y, grazing), 0.5F * (hidden.x + hidden.y), float2(0.5F * (hidden.x - hidden.y), hidden.z)};
        const auto clear = with<&metal_surface_properties::transmission, &metal_surface_properties::ior, &metal_surface_properties::roughness>(
            metal_surface_properties(metal_surface_properties_dielectric), float4(1.0F), look.ior, look.roughness);
        const auto facing = Lit_surface::facing(clear, {.base = moments, .coat = moments}, Tangent_plane{float3(1.0F, 0.0F, 0.0F), float3(0.0F, 0.0F, 1.0F), upward}, -sight.direction);
        const auto around = backed(Surroundings{room, shining, point}, upward, [&](const Mirror_lobe lobe) { return below(lobe.axis); });
        const float3 water = facing.lit(around, -sight.direction, 1.0F, 1.0F).radiance;

        const float cap = metal::smoothstep(look.breaking.x, look.breaking.y, relief.squeeze());
        const float fresh = look.foam_coverage * metal::max(cap, Water_window{frame.window}.read(foam, origin).r);
        const Foam_cover cover = Foam_cover::of(look, fresh, origin, footprint);
        const float3 raised = safe_normalize(normal - float3(cover.slope.x, 0.0F, cover.slope.y));
        const float3 lit = sight.direction.y > 0.0F ? sky * (1.0F - fresh) : shining.irradiance(point, raised) + sky * (0.5F + 0.5F * raised.y);
        return metal::mix(water, M_1_PI_F * float3(look.foam) * lit, cover.share);
    };
    const auto behind = [&] { return own.rgb + (1.0F - own.a) * room.radiance(sight.direction, 0.0F); };
    const auto over = [&] {
        const float fade = meeting.met ? metal::smoothstep(0.0F, metal::max(look.horizon, 0.5F * pixel), -sight.direction.y) : 0.0F;
        return fade >= 1.0F ? surfaced() : fade > 0.0F ? metal::mix(behind(), surfaced(), fade) : behind();
    };
    const auto within = [&] {
        const Water_depths::Seen seen = depths.along(sight.origin, sight.direction, metal::min(meeting.met ? meeting.at : INFINITY, standing), float2(0.0F));
        return seen.light + seen.kept * (meeting.met ? surfaced() : own.a > 0.0F ? own.rgb : depths.floored(look.depth));
    };
    const bool sunken = sight.origin.y < frame.level + surface.raised(surface.origin(sight.origin.xz, 0.0F), 0.0F).y;
    output.write(display_encoded(float4(metal::min(sunken ? within() : over(), float(HALF_MAX)), 1.0F), frame.encoding), position);
}
