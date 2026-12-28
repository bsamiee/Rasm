#include "graphics/effects/seen_scene.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/textures.h"
#include "surface.h"

using shading::backed;
using shading::Environment;
using shading::Lamps;
using shading::Light;
using shading::Lit_surface;
using shading::Medium;
using shading::Mirror_lobe;
using shading::Ray_path;
using shading::sample_position;
using shading::Segment;
using shading::Slope_moments;
using shading::Studio;
using shading::Surroundings;
using shading::Tangent_plane;
using shading::Transported;
using shading::transported;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float3 upward(0.0F, 1.0F, 0.0F);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIGHT]

struct Water_room {
    Scene_picture picture;
    constant effect_water_scene* water;
    float3 point;
    float pixel;
    float footprint;

    auto radiance(const float3 heading, const float slope) const -> float3 {
        const metal_environment around = water->surroundings;
        const float seen = M_PI_F * slope * slope;
        return metal::is_null_texture(around.radiance) ? Studio{metal_studio_photographic}.radiance(heading.xzy, seen) : Environment{around}.radiance(heading, seen);
    }

    auto arriving(const Mirror_lobe lobe) const -> float3 {
        const float3 heading = metal::normalize(float3(lobe.axis.x, metal::max(lobe.axis.y, 0.0F), lobe.axis.z));
        const bool pictured = !metal::is_null_texture(picture.light) && !lobe.diffuse;
        return pictured ? reflected(picture, water->surroundings, point, heading, 2.0F * lobe.slope(), pixel, footprint, water->steps) : radiance(heading, lobe.diffuse ? 1.0F : lobe.slope());
    }
};

struct Dimmed_lamps {
    constant metal_light* rows;
    float share;

    operator constant metal_light*() const { return rows; }

    auto operator[](const uint index) const -> metal_light { return with<&metal_light::radiance>(metal_light(rows[index]), packed_float3(share * float3(rows[index].radiance))); }
};

// --- [DEPTHS]

struct Water_depths {
    struct Sunken {
        float3 toward;
        float3 light;
    };

    constant effect_water_scene* water;
    Water_surface surface;
    metal::array<Sunken, effect_water_most_lamps> sunken;
    float3 skylight;

    [[gnu::always_inline]] static auto under(
        constant effect_water_scene& water, const Water_surface surface, const Lamps<effect_water_most_lamps, Dimmed_lamps> lamps, const float3 point, const float3 sky) -> Water_depths {
        const float ior = water.look.ior;
        const auto entered = [&](const float cosine) { return 1.0F - dielectric_fresnel(cosine, ior); };
        const auto bent = [&](const uint index) {
            const auto shining = [&] {
                const metal_light lamp = lamps.held[index];
                const float3 toward = safe_normalize(float3(lamp.center) - float(lamp.shape != metal_light_shape_distant) * point);
                const float3 inside = metal::refract(-toward, upward, 1.0F / ior);
                return Sunken{metal::any(inside != 0.0F) ? -inside : upward, toward.y > 0.0F ? entered(toward.y) * Light{lamp}.irradiance(point, upward) : float3(0.0F)};
            };
            return index < lamps.count ? shining() : Sunken{upward, float3(0.0F)};
        };
        return {&water, surface, collected<uint(effect_water_most_lamps)>(bent), entered(1.0F) * sky};
    }

    auto lost(const float3 light, const float length) const -> float3 { return light * metal::exp(-float3(water->look.absorption) * metal::max(length, 0.0F)); }

    auto arriving(const float under, const float3 heading) const -> float3 {
        constexpr float grazing = 0.1F;
        return fold(Steps<effect_water_most_lamps>(water->lamp_count), lost(skylight, under), [&](const uint index, const float3 held) {
            const Sunken lamp = sunken[index];
            const float lean = 4.0F * M_PI_F * metal_phase_lobe{water->look.asymmetry, 0.0F}(metal::dot(heading, lamp.toward));
            return held + lean * lost(lamp.light, under / metal::max(lamp.toward.y, grazing));
        });
    }

    auto along(const float3 start, const float3 heading, const float length, const float2 aside) const -> Transported<> {
        constexpr float opaque = 6.0F;
        constexpr float farthest = 1e4F;
        const Medium<> body{float3(water->look.absorption), float3(0.0F)};
        const float reach = metal::min3(length, safe_div(opaque, metal::min3(body.absorption.x, body.absorption.y, body.absorption.z), farthest), farthest);
        const auto scattered = [&](const Medium<>, const Segment<> segment) {
            const float3 point = start + heading * segment.place;
            const float under = metal::max(water->level + surface.raised(point.xz - aside, segment.width).y - point.y, 0.0F);
            return body.absorption * (M_2_PI_F * float3(water->look.color)) * arriving(under, heading) * segment.attenuated();
        };
        return transported(Ray_path{{0.0F, reach}}, metal_march_parameters{water->samples, 0U, 2.0F, 0.0F}, float2(0.5F), [&](const float, const float) { return body; }, scattered);
    }

    auto floored(const float under) const -> float3 {
        const float3 lit = fold(Steps<effect_water_most_lamps>(water->lamp_count), skylight, [&](const uint index, const float3 held) { return held + sunken[index].light; });
        return lost(M_1_PI_F * float3(water->look.bed) * lit, under);
    }
};

// --- [RELIEF]

struct Water_step {
    float before = 0.0F;
    float at = 0.0F;
    float gap = 0.0F;
    float2 aside = float2(0.0F);
    bool met = false;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto water_met(const thread Water_surface& surface, const constant effect_water_scene& water, const Ray sight, const float2 spread, const float farthest) -> Water_step {
    constexpr float level_sight = 1e-5F;
    constexpr float least_stride = 1e-4F;
    constexpr float steepest = 4.0F;
    const float tallest = surface.tallest();
    const float rise = metal::copysign(metal::max(metal::abs(sight.direction.y), level_sight), sight.direction.y);
    const float fall = water.level - sight.origin.y;
    const float2 ends = (fall + float2(tallest, -tallest)) / rise;
    const float first = metal::max(metal::min(ends.x, ends.y), 0.0F);
    const float last = metal::min3(metal::max(ends.x, ends.y), farthest, metal::max(safe_div(tallest, spread.y, INFINITY), first));
    const auto walked = [&](const Water_step held, const float distance) {
        const float3 point = sight.origin + distance * sight.direction;
        const float3 raised = surface.raised(point.xz - held.aside, metal::fma(spread.y, distance, spread.x));
        return Water_step{held.at, distance, point.y - water.level - raised.y, raised.xz, false};
    };
    const Water_step start = walked({}, first);
    const auto reached = [&](const Water_step held, const float distance) {
        const Water_step found = walked(held, distance);
        return with<&Water_step::met>(found, found.gap * start.gap <= 0.0F);
    };
    const auto step = [&](const uint index, const Water_step held) {
        const float open = metal::abs(held.gap) / metal::fma(steepest, surface.steepness(), metal::abs(rise));
        const float near = held.at + metal::max3(open, metal::fma(spread.y, held.at, spread.x), least_stride);
        return reached(held, metal::min(metal::max(near, near * metal::powr(last / near, 1.0F / float(water.steps - index))), last));
    };
    const Water_step crossed = last > first ? fold(Steps<128U>(water.steps), start, step, [&](const Water_step held) { return !held.met && held.at < last; }) : start;
    const auto halved = [&](const uint, const Water_step held) {
        const Water_step middle = reached(held, 0.5F * (held.before + held.at));
        return middle.met ? with<&Water_step::before>(middle, held.before) : Water_step{middle.at, held.at, held.gap, middle.aside, true};
    };
    return crossed.met ? fold(Steps<6U>(), crossed, halved) : Water_step{0.0F, fall / rise, 0.0F, float2(0.0F), fall / rise > last && fall / rise < farthest};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_water_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float> light [[texture(3)]],
    metal::texture2d<float, metal::access::read> beyond [[texture(4)]],
    metal::texture2d_array<float> waves [[texture(5)]],
    metal::texture2d_array<uint, metal::access::read> foam [[texture(6)]],
    metal::texture3d<float> ripples [[texture(7)]],
    metal::texture2d<float> sunlight [[texture(8)]],
    constant effect_water_scene& water [[buffer(0)]],
    constant metal_light* const lamps [[buffer(1)]]) {
    constexpr float grazing = 0.01F;
    const uint2 position = grid_position();
    const float2 at = sample_position(position);
    const float2 share = at / float2(texture_extent(output));
    const effect_water_look look = water.look;
    const bool stands = !metal::is_null_texture(depth);
    const Scene_picture picture{water.view, water.whole, water.level - look.depth, depth, light, beyond};
    const Ray sight = picture.ray(at);
    const float2 spread = pixel_footprint(water.view.camera, sight, at - float2(water.view.jitter));
    const float standing = picture.distance(sight, at);
    const Water_surface surface{waves, water.bands, ripples, water.ripples};
    const Water_step meeting = water_met(surface, water, sight, spread, stands ? standing : INFINITY);
    const float distance = meeting.met ? meeting.at : 0.0F;
    const float3 point = sight.origin + distance * sight.direction;
    const float footprint = metal::fma(spread.y, distance, spread.x) * metal::rsqrt(metal::max3(metal::abs(sight.direction.y), surface.steepness(), grazing));
    const float2 origin = point.xz - meeting.aside;
    const Water_room room{picture, &water, point, spread.y, footprint};
    const float4 own = sampled_or(scene, share, float4(0.0F));
    const auto behind = [&] { return own.rgb + (1.0F - own.a) * room.radiance(sight.direction, 0.0F); };
    const float above = sight.origin.y - water.level;
    const bool sunken = above < (metal::abs(above) < surface.tallest() ? surface.raised(surface.origin(sight.origin.xz, 0.0F), 0.0F).y : 0.0F);

    const auto watered = [&] {
        const Lamps<effect_water_most_lamps, Dimmed_lamps> shining{{lamps, sampled_or(sunlight, share, float4(1.0F)).r}, water.lamp_count};
        const float3 sky = M_PI_F * room.radiance(upward, 1.0F);
        const Water_depths depths = Water_depths::under(water, surface, shining, point, sky);
        const float bed = metal::isfinite(standing) ? water.level - sight.origin.y - standing * sight.direction.y : look.depth;

        const auto below = [&](const float3 heading) {
            const bool falls = heading.y < 0.0F;
            const float length = falls ? metal::max(point.y - water.level + bed, 0.0F) / metal::max(-heading.y, grazing) : INFINITY;
            const auto shown = [&] {
                const float2 found = picture.place(camera_pixel(picture.seen, float4(point + length * heading, 1.0F)));
                const bool sunk = Scene_picture::holds(found) && picture.standing(found) >= camera_pixel(picture.seen, float4(point, 1.0F)).depth;
                return depths.lost(sunk ? picture.shown(found, 0.0F, spread.y).rgb : own.rgb, bed);
            };
            return depths.along(point, heading, length, meeting.aside).over(!falls ? float3(0.0F) : stands && own.a > 0.0F ? shown() : depths.floored(bed));
        };
        const auto surfaced = [&] {
            const Water_relief relief = surface.relief(origin, footprint);
            const float3 hidden = surface.hidden(footprint);
            const float3 normal = relief.normal();
            const Slope_moments moments{-normal.xz / metal::max(normal.y, grazing), hidden.x + hidden.y, float2(hidden.x - hidden.y, 2.0F * hidden.z)};
            const auto clear = with<&metal_surface_properties::transmission, &metal_surface_properties::ior, &metal_surface_properties::roughness>(
                metal_surface_properties(metal_surface_properties_dielectric), float4(1.0F), look.ior, look.roughness);
            const auto facing = Lit_surface::facing(clear, {.base = moments, .coat = moments}, Tangent_plane{float3(1.0F, 0.0F, 0.0F), float3(0.0F, 0.0F, 1.0F), upward}, -sight.direction);
            const auto around = backed(Surroundings{room, shining, point}, upward, [&](const Mirror_lobe lobe) { return below(lobe.axis); });
            const float3 bare = facing.lit(around, -sight.direction, 1.0F, 1.0F).radiance;

            const float tile = water.bands.tile;
            const float cap = metal::smoothstep(look.breaking.x, look.breaking.y, relief.squeeze());
            const float fresh = look.foam_coverage * metal::max(cap, Water_window{water.window, tile}.foam(foam, origin));
            const auto whitened = [&] {
                constexpr float unlike = 0.8F;
                const auto place = placed(origin, footprint);
                const Cells<Euclidean_norm, 1U> holes{{}, 1.0F, unlike};
                const Cell_walls walls = Cell_walls{0.0F, 0.4F, 0.26F}.covering(fresh, unlike);
                const auto lace = tile > 0.0F ? walled(holes, walls, place.repeating(float2(tile), float2(look.foam_scale))) : walled(holes, walls, place.scaled(float2(1.0F / look.foam_scale)));
                const float2 rising = lace.covered.value * fresh * look.foam_relief * lace.face.slope.xy;
                const float3 raised = safe_normalize(normal + float3(rising.x, 0.0F, rising.y));
                const float3 lit = sight.direction.y > 0.0F ? sky * (1.0F - fresh) : shining.irradiance(point, raised) + sky * (0.5F + 0.5F * raised.y);
                return metal::mix(bare, M_1_PI_F * float3(look.foam) * lit, lace.covered.value);
            };
            return fresh > 0.0F ? whitened() : bare;
        };
        const auto over = [&] {
            const float fade = metal::smoothstep(0.0F, metal::max(look.horizon, 0.5F * spread.y), (above + surface.tallest()) / distance);
            return fade < 1.0F ? metal::mix(behind(), surfaced(), fade) : surfaced();
        };
        const auto within = [&] {
            const float length = metal::min(meeting.met ? meeting.at : INFINITY, standing);
            return depths.along(sight.origin, sight.direction, length, float2(0.0F)).over(meeting.met ? surfaced() : own.a > 0.0F ? depths.lost(own.rgb, bed) : depths.floored(bed));
        };
        return sunken ? within() : over();
    };
    output.write(display_encoded(float4(metal::min(meeting.met || sunken ? watered() : behind(), float(HALF_MAX)), 1.0F), water.encoding), position);
}
