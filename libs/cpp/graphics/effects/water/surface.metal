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

using graphics::shading::backed;
using graphics::shading::Environment;
using graphics::shading::Lamps;
using graphics::shading::Light;
using graphics::shading::Lit_surface;
using graphics::shading::Medium;
using graphics::shading::Mirror_lobe;
using graphics::shading::Ray_path;
using graphics::shading::sample_position;
using graphics::shading::Segment;
using graphics::shading::Slope_moments;
using graphics::shading::Studio;
using graphics::shading::Surroundings;
using graphics::shading::Tangent_plane;
using graphics::shading::Transported;
using graphics::shading::transported;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float3 upward(0.0F, 1.0F, 0.0F);
constexpr constant float gathered_steps = 0x1p16F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIGHT]

struct Water_room {
    Scene_picture picture;
    constant effect_water_scene* water;
    constant shading_light_studio* backdrop;
    float3 point;
    float2 spread;
    float footprint;

    auto radiance(const float3 heading, const float slope) const -> float3 {
        const shading_light_environment around = water->surroundings;
        const float seen = M_PI_F * slope * slope;
        return metal::is_null_texture(around.radiance) ? Studio{*backdrop}.radiance(heading.xzy, seen) : Environment{around}.radiance(heading, seen);
    }

    [[gnu::noinline]] auto arriving(const Mirror_lobe lobe) const -> float3 {
        const float3 heading = metal::normalize(float3(lobe.axis.x, metal::max(lobe.axis.y, 0.0F), lobe.axis.z));
        const bool pictured = !metal::is_null_texture(picture.light) && !lobe.diffuse;
        return pictured ? reflected(picture, water->surroundings, point, heading, 2.0F * lobe.slope(), spread, footprint, water->steps) : radiance(heading, lobe.diffuse ? 1.0F : lobe.slope());
    }
};

struct Dimmed_lamps {
    constant shading_light* rows;
    float share;

    operator constant shading_light*() const { return rows; }

    auto operator[](const uint index) const -> shading_light {
        const shading_light lamp = rows[index];
        return lamp.shape == shading_light_shape_distant ? with<&shading_light::radiance>(lamp, packed_float3(share * float3(lamp.radiance))) : lamp;
    }
};

// --- [DEPTHS]

struct Water_depths {
    struct Sunken {
        float3 toward;
        float3 light;
    };

    constant effect_water_scene* water;
    Water_surface surface;
    metal::texture2d_array<float> planes;
    uint lamp MEANING("Lamp whose light the waves gather, counted from 1, 0 for none");
    metal::array<Sunken, effect_water_most_lamps> sunken;
    float3 skylight;

    [[gnu::always_inline]] static auto under(constant effect_water_scene& water,
        const Water_surface surface,
        const metal::texture2d_array<float> planes,
        const uint thrown,
        const Lamps<effect_water_most_lamps, Dimmed_lamps> lamps,
        const float3 point,
        const float3 sky) -> Water_depths {
        const float ior = water.look.ior;
        const auto entered = [&](const float cosine) { return 1.0F - dielectric_fresnel(cosine, ior); };
        const auto bent = [&](const uint index) {
            const auto shining = [&] {
                const shading_light source = lamps.held[index];
                const float3 toward = safe_normalize(float3(source.center) - float(source.shape != shading_light_shape_distant) * point);
                const float3 inside = metal::refract(-toward, upward, 1.0F / ior);
                return Sunken{metal::any(inside != 0.0F) ? -inside : upward, toward.y > 0.0F ? entered(toward.y) * Light{source}.irradiance(point, upward) : float3(0.0F)};
            };
            return index < lamps.count ? shining() : Sunken{upward, float3(0.0F)};
        };
        return {&water, surface, planes, metal::is_null_texture(planes) ? 0U : thrown, collected<uint(effect_water_most_lamps)>(bent), entered(1.0F) * sky};
    }

    auto lost(const float3 light, const float length) const -> float3 { return light * metal::exp(-float3(water->look.absorption) * metal::max(length, 0.0F)); }

    auto gathered(const uint index, const float3 point, const float width) const -> float3 {
        return index + 1U == lamp ? Water_net::of(*water).light(planes, point, sunken[index].toward, width) : float3(1.0F);
    }

    auto arriving(const float3 point, const float under, const float3 heading, const float width) const -> float3 {
        constexpr float grazing = 0.1F;
        return fold(Steps<effect_water_most_lamps>(water->lamp_count), lost(skylight, under), [&](const uint index, const float3 held) {
            const Sunken shining = sunken[index];
            const float lean = 4.0F * M_PI_F * shading_medium_phase_lobe{water->look.asymmetry, 0.0F}(metal::dot(heading, shining.toward));
            return held + lean * gathered(index, point, width) * lost(shining.light, under / metal::max(shining.toward.y, grazing));
        });
    }

    auto along(const float3 start, const float3 heading, const float length, const float2 aside, const float2 spread) const -> Transported<> {
        constexpr float opaque = 6.0F;
        constexpr float farthest = 1e4F;
        const Medium<> body{float3(water->look.absorption), float3(0.0F)};
        const float reach = metal::min3(length, safe_div(opaque, metal::min3(body.absorption.x, body.absorption.y, body.absorption.z), farthest), farthest);
        const auto scattered = [&](const Medium<>, const Segment<> segment) {
            const float3 point = start + heading * segment.place;
            const float under = metal::max(water->level + surface.raised(point.xz - aside, segment.width).y - point.y, 0.0F);
            const float width = metal::fma(spread.y, segment.place, spread.x);
            return body.absorption * (M_2_PI_F * float3(water->look.color)) * arriving(point, under, heading, width) * segment.integral;
        };
        return transported(Ray_path{{0.0F, reach}}, shading_medium_march{water->samples, 0U, 2.0F, 0.0F}, float2(0.5F), [&](const float, const float) { return body; }, scattered);
    }

    auto falling(const float3 point, const float width) const -> metal::float2x3 {
        return fold(Steps<effect_water_most_lamps>(water->lamp_count), metal::float2x3(skylight, skylight), [&](const uint index, const metal::float2x3 held) {
            const float3 light = sunken[index].light;
            return held + metal::float2x3(light * gathered(index, point, width), light);
        });
    }

    auto floored(const float3 point, const float under, const float width) const -> float3 { return lost(M_1_PI_F * float3(water->look.bed) * falling(point, width)[0], under); }

    MEANING("What stands under the water as the caller lit it, in the light the waves leave there") auto standing(const float3 seen, const float3 point, const float under, const float width) const
        -> float3 {
        const auto netted = [&] {
            const metal::float2x3 light = falling(point, width);
            return seen * safe_div(light[0], light[1], float3(1.0F));
        };
        return lost(lamp != 0U ? netted() : seen, under);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto water_met(
    const thread Water_surface& surface, const constant effect_water_scene& water, const constant effect_water_beam& beam, const Ray sight, const float2 spread, const float farthest)
    -> Crossing<float3> {
    constexpr float level_sight = 1e-5F;
    constexpr float least_stride = 1e-4F;
    constexpr float steepest = 4.0F;
    const float tallest = beam.tallest;
    const float rise = metal::copysign(metal::max(metal::abs(sight.direction.y), level_sight), sight.direction.y);
    const float fall = water.level - sight.origin.y;
    const float2 ends = (fall + float2(tallest, -tallest)) / rise;
    const float first = metal::max(metal::min(ends.x, ends.y), 0.0F);
    const float last = metal::min3(metal::max(ends.x, ends.y), farthest, metal::max(safe_div(tallest, spread.y, INFINITY), first));
    const auto above = [&](const float distance, const float3 held) {
        const float3 point = sight.origin + distance * sight.direction;
        const float3 raised = surface.raised(point.xz - held.yz, metal::fma(spread.y, distance, spread.x));
        return float3(point.y - water.level - raised.y, raised.xz);
    };
    const float3 begun = above(first, float3(0.0F));
    const float3 side(metal::copysign(1.0F, begun.x), 1.0F, 1.0F);
    const auto next = [&](const uint index, const Crossing<float3> held) {
        const float open = held.read.x / metal::fma(steepest, beam.steepness, metal::abs(rise));
        const float near = held.at + metal::max3(open, metal::fma(spread.y, held.at, spread.x), least_stride);
        return metal::min(metal::max(near, near * metal::powr(last / near, 1.0F / float(water.steps - index))), last);
    };
    const Crossing<float3> met = first_crossing<6U>(
        Steps<128U>(last > first ? water.steps : 0U),
        Crossing<float3>{first, first, side * begun},
        next,
        [&](const float distance, const float3 held) { return side * above(distance, held); },
        [&](const Crossing<float3> held) { return held.at < last; });
    const float flat = fall / rise;
    return met.met ? met : Crossing<float3>{0.0F, flat, float3(0.0F), flat > last && flat < farthest};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [GATHERED_LIGHT]

MEANING("Follows light through each point of the surface down to every plane, where it is shared out among the four cells around it. Nothing is lost where rays cross") [[kernel]] void
effect_water_gather(device metal::atomic_uint* const light [[buffer(0)]],
    metal::texture2d_array<float> waves [[texture(0)]],
    metal::texture3d<float> ripples [[texture(1)]],
    constant effect_water_scene& water [[buffer(1)]],
    constant shading_light* const lamps [[buffer(2)]],
    constant effect_water_beam& beam [[buffer(3)]]) {
    const Water_net net = Water_net::of(water);
    const effect_water_gathering held = water.gathering;
    const float ior = water.look.ior;
    const float texel = net.texel();
    const float spacing = texel / float(effect_water_gathered_points);
    const float2 origin = net.corner + (float2(grid_position()) + 0.5F) * spacing;
    const Water_relief relief = Water_surface{waves, water.bands, ripples, water.ripples}.relief(origin, spacing);
    const float3 raised = relief.displacement();
    const float3 facing = relief.facing();
    const float3 normal = safe_normalize(facing);
    const float3 toward = safe_normalize(float3(lamps[beam.lamp - 1U].center));
    const auto entered = [&](const float cosine) { return cosine > 0.0F ? 1.0F - dielectric_fresnel(cosine, ior) : 0.0F; };
    const auto slope = [&](const float3 upright) {
        const float3 heading = metal::refract(-toward, upright, 1.0F / ior);
        return heading.xz / metal::min(heading.y, -FLT_EPSILON) * -1.0F;
    };
    constexpr float grazing = 1e-3F;
    const float2 still = slope(upward);
    const float2 bent = slope(normal);
    const float2 surfaced = origin - net.corner + raised.xz + raised.y * bent;
    const float sent = metal::max(metal::dot(facing, toward), 0.0F) * entered(metal::dot(normal, toward)) / metal::max(toward.y * entered(toward.y), grazing)
                       / float(effect_water_gathered_points * effect_water_gathered_points);
    const uint colors = beam.colors;
    each(Steps<3U * uint(effect_water_most_depths)>(sent > 0.0F ? colors * held.depths : 0U), [&](const uint row) {
        const float farther = 1.0F + held.dispersion * (float(row % colors) - 1.0F);
        const float2 place = (surfaced + (bent - still) * (net.depth(row / colors) * farther)) / texel - 0.5F;
        const float2 low = metal::floor(place);
        const float2 beyond = place - low;
        each(Steps<4U>(), [&](const uint corner) {
            const uint2 step(corner & 1U, corner >> 1U);
            const int2 cell = net.cell(int2(low) + int2(step));
            const float2 part = metal::select(1.0F - beyond, beyond, step == 1U);
            const uint first = (row * held.cells + uint(cell.y)) * held.cells + uint(cell.x);
            net.holds(cell) ? void(metal::atomic_fetch_add_explicit(&light[first], uint(metal::rint(sent * part.x * part.y * gathered_steps)), metal::memory_order_relaxed)) : void();
        });
    });
}

MEANING("Spreads each plane by the width of the lamp and by the slopes of ripples no cell holds, along one axis") [[kernel]] void effect_water_soften(
    metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> across [[texture(1)]],
    metal::texture2d_array<float> waves [[texture(2)]],
    const device uint* const light [[buffer(0)]],
    constant effect_water_scene& water [[buffer(1)]],
    constant shading_light* const lamps [[buffer(2)]],
    constant effect_water_beam& beam [[buffer(3)]]) {
    constexpr uint most_taps = 65U;
    constexpr float farthest = 3.0F;
    const uint3 position = grid_index();
    const Water_net net = Water_net::of(water);
    const effect_water_gathering held = water.gathering;
    const uint colors = beam.colors;
    const bool first = metal::is_null_texture(across);
    const int2 axis(first, !first);
    const auto read = [&](const int2 at) {
        const int2 cell = net.cell(at);
        const auto counted = [&](const uint color) { return float(light[((position.z * colors + color) * held.cells + uint(cell.y)) * held.cells + uint(cell.x)]) / gathered_steps; };
        const auto found = [&] { return first ? float3(counted(0U), counted(colors / 2U), counted(colors - 1U)) : across.read(uint2(cell), position.z).rgb; };
        return net.holds(cell) ? found() : float3(1.0F);
    };
    const float ior = water.look.ior;
    const float3 hidden = Water_surface{waves, water.bands}.hidden(net.texel() / float(effect_water_gathered_points));
    const float bending = 1.0F - 1.0F / ior;
    const float seen = 0.5F * lamps[beam.lamp - 1U].angular_radius / ior;
    const float deviation = net.depth(position.z) / net.texel() * metal::sqrt(metal::fma(seen, seen, bending * bending * hidden[axis.y]));
    const float half_taps = metal::min(metal::ceil(farthest * deviation), float(most_taps / 2U));
    const float stride = metal::max(farthest * deviation / metal::max(half_taps, 1.0F), 1.0F);
    const float4 sum = fold(Steps<most_taps>(2U * uint(half_taps) + 1U), float4(0.0F), [&](const uint tap, const float4 total) {
        const float along = metal::rint((float(tap) - half_taps) * stride);
        const float share = metal::exp(-0.5F * along * along / metal::max(deviation * deviation, FLT_MIN));
        return total + share * float4(read(int2(position.xy) + axis * int(along)), 1.0F);
    });
    output.write(float4(sum.rgb / sum.a, 1.0F), position.xy, position.z);
}

// --- [PICTURE]

[[kernel]] void effect_water_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float> light [[texture(3)]],
    metal::texture2d<float, metal::access::read> beyond [[texture(4)]],
    metal::texture2d_array<float> waves [[texture(5)]],
    metal::texture2d_array<uint, metal::access::read> foam [[texture(6)]],
    metal::texture3d<float> ripples [[texture(7)]],
    metal::texture2d<float> sunlight [[texture(8)]],
    metal::texture2d_array<float> gathered [[texture(9)]],
    constant effect_water_scene& water [[buffer(0)]],
    constant shading_light* const lamps [[buffer(1)]],
    constant effect_water_beam& beam [[buffer(2)]],
    constant shading_light_studio& backdrop [[buffer(3)]]) {
    constexpr float grazing = 0.01F;
    const uint2 position = grid_position();
    const float2 at = sample_position(position);
    const float2 share = at / float2(texture_extent(output));
    const effect_water_look look = water.look;
    const bool stands = !metal::is_null_texture(depth);
    const Scene_picture picture{water.view, water.whole, water.level - look.depth, depth, light, beyond};
    const Ray sight = picture.ray(at);
    const float2 spread = pixel_footprint(picture.view, sight, at);
    const float standing = picture.distance(sight, at);
    const Water_surface surface{waves, water.bands, ripples, water.ripples};
    const Crossing<float3> meeting = water_met(surface, water, beam, sight, spread, stands ? standing : INFINITY);
    const float2 aside = meeting.read.yz;
    const float distance = meeting.met ? meeting.at : 0.0F;
    const float3 point = sight.origin + distance * sight.direction;
    const float footprint = metal::fma(spread.y, distance, spread.x) * metal::rsqrt(metal::max3(metal::abs(sight.direction.y), beam.steepness, grazing));
    const float2 origin = point.xz - aside;
    const Water_room room{picture, &water, &backdrop, point, spread, footprint};
    const float4 own = sampled_or(scene, share, float4(0.0F));
    const auto behind = [&] { return own.rgb + (1.0F - own.a) * room.radiance(sight.direction, 0.0F); };
    const float above = sight.origin.y - water.level;
    const bool sunken = above < (metal::abs(above) < beam.tallest ? surface.raised(surface.origin(sight.origin.xz, 0.0F), 0.0F).y : 0.0F);

    const auto watered = [&] {
        const Lamps<effect_water_most_lamps, Dimmed_lamps> shining{{lamps, sampled_or(sunlight, share, float4(1.0F)).r}, water.lamp_count};
        const float3 sky = M_PI_F * room.radiance(upward, 1.0F);
        const Water_depths depths = Water_depths::under(water, surface, gathered, beam.lamp, shining, point, sky);
        const float bed = metal::isfinite(standing) ? water.level - sight.origin.y - standing * sight.direction.y : look.depth;

        const auto below = [&](const float3 heading) __attribute__((noinline)) {
            const bool falls = heading.y < 0.0F;
            const float length = falls ? metal::max(point.y - water.level + bed, 0.0F) / metal::max(-heading.y, grazing) : INFINITY;
            const float width = metal::fma(spread.y, length, footprint);
            const auto shown = [&] {
                const float2 found = picture.place(camera_pixel(picture.seen, float4(point + length * heading, 1.0F)));
                const bool sunk = Scene_picture::holds(found) && picture.standing(found) >= camera_pixel(picture.seen, float4(point, 1.0F)).depth;
                return depths.standing(sunk ? picture.shown(found, 0.0F, spread.y).rgb : own.rgb, point + length * heading, bed, width);
            };
            return depths.along(point, heading, length, aside, float2(footprint, spread.y))
                .over(!falls                   ? float3(0.0F)
                      : stands && own.a > 0.0F ? shown()
                                               : depths.floored(point + length * heading, bed, width));
        };
        const auto surfaced = [&] {
            const Water_relief relief = surface.relief(origin, footprint);
            const float3 hidden = surface.hidden(footprint);
            const float3 normal = relief.normal();
            const Slope_moments moments{-normal.xz / metal::max(normal.y, grazing), hidden.x + hidden.y, float2(hidden.x - hidden.y, 2.0F * hidden.z)};
            const auto clear = with<&shading_surface_properties::transmission, &shading_surface_properties::ior, &shading_surface_properties::roughness>(
                shading_surface_properties(shading_surface_properties_dielectric), float4(1.0F), look.ior, look.roughness);
            const auto facing = Lit_surface::facing(clear, {.base = moments, .coat = moments}, Tangent_plane{float3(1.0F, 0.0F, 0.0F), float3(0.0F, 0.0F, 1.0F), upward}, -sight.direction);
            const auto around = backed(Surroundings{room, shining, point}, upward, [&](const Mirror_lobe lobe) { return below(lobe.axis); });
            const float3 bare = facing.lit(around, -sight.direction, 1.0F, 1.0F).radiance;

            const float tile = water.bands.tile;
            const float cap = metal::smoothstep(look.breaking.x, look.breaking.y, relief.squeeze());
            const Water_window window{water.window, tile};
            const float old = metal::is_null_texture(foam) ? 0.0F : window.ring(window.folded(origin)) < water.window.rings ? window.foam(foam, origin) : water.bands.whitecaps;
            const float fresh = look.foam_coverage * metal::max(cap, old);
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
        const auto bottom = [&] {
            const float3 ground = sight.origin + standing * sight.direction;
            const float width = metal::fma(spread.y, standing, spread.x);
            return own.a > 0.0F ? depths.standing(own.rgb, ground, bed, width) : depths.floored(ground, bed, width);
        };
        const float3 seen = meeting.met ? surfaced() : bottom();
        const auto over = [&] {
            const float fade = metal::smoothstep(0.0F, metal::max(look.horizon, 0.5F * spread.y), (above + beam.tallest) / distance);
            return fade < 1.0F ? metal::mix(behind(), seen, fade) : seen;
        };
        const auto within = [&] {
            const float length = metal::min(meeting.met ? meeting.at : INFINITY, standing);
            return depths.along(sight.origin, sight.direction, length, float2(0.0F), spread).over(seen);
        };
        return sunken ? within() : over();
    };
    output.write(display_encoded(float4(metal::min(meeting.met || sunken ? watered() : behind(), float(HALF_MAX)), 1.0F), water.encoding), position);
}
