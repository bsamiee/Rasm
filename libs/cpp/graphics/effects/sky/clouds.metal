#include "clouds.h"
#include "graphics/reconstruction/accumulation.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/site.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "halos.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float cloud_least_transport = 0.12F;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

struct Cloud_view {
    metal_camera_parameters camera;
    float2 at;
    float2 pitch;

    static auto in(const effect_cloud_frame frame, const float2 position) -> Cloud_view {
        const float2 pitch(frame.pitch);
        return {frame.view.camera, metal::fma(position, pitch, float2(frame.corner)) - float2(frame.view.jitter), pitch};
    }

    auto ray(const float2 offset = float2(0.0F)) const -> Ray { return world_ray(camera, metal::fma(offset, pitch, at)); }

    auto footprint(const Ray sight) const -> float2 {
        const auto span = [&](const float2 offset) {
            const Ray adjacent = ray(offset);
            return float2(metal::length_squared(adjacent.origin - sight.origin), metal::length_squared(adjacent.direction - sight.direction));
        };
        return metal::sqrt(metal::max(span(float2(1.0F, 0.0F)), span(float2(0.0F, 1.0F))));
    }
};

auto surface_pixel(const uint2 pixel, const uint2 size, const metal::texture2d<float, metal::access::read> depth) -> uint2 {
    const uint2 extent = texture_extent(depth);
    return metal::min(uint2(shading::sample_position(pixel) * float2(extent) / float2(size)), metal::subsat(extent, uint2(1U)));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_cloud_placing(metal::texture2d<float, metal::access::write> answered [[texture(0)]],
    metal::texture2d<float, metal::access::write> refined [[texture(1)]],
    const device uchar* const chain [[buffer(0)]],
    constant effect_cloud_places& places [[buffer(1)]],
    constant float& time [[buffer(2)]],
    const device Texture_picture* const pictures [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const float2 size = float2(places.upper) - float2(places.lower);
    const float2 pitch = size / float2(texture_extent(answered));
    const float2 place = metal::fma(shading::sample_position(pixel), pitch, float2(places.lower));
    const Field_site at(Surface_location{float3(place, 0.0F), float3(pitch.x, 0.0F, 0.0F), float3(0.0F, pitch.y, 0.0F)}, time, 0.0F);
    const effect_cloud_site found = fields_followed(chain, shared_fields(), at, Field_textures{pictures, size}, effect_cloud_site(places.site));
    const float2 lifts(places.lifts);
    answered.write(float4(metal::saturate(found.cover), metal::clamp(found.growth, 0.0F, places.tallest), metal::clamp(found.lift, lifts.x, lifts.y), metal::max(found.water, 0.0F)), pixel);
    refined.write(float4(metal::max(found.refinement, 0.0F)), pixel);
}

[[kernel]] void effect_cloud_shading(
    metal::texture3d<float, metal::access::write> output [[texture(0)]], const device effect_cloud_deck* const deck [[buffer(0)]], constant effect_cloud_shade& shade [[buffer(1)]]) {
    const uint3 voxel = grid_index();
    const float3 size(output.get_width(), output.get_height(), output.get_depth());
    const float3 toward(shade.toward);
    const Cloud_decks clouds = Cloud_decks::around(deck, effect_cloud_march{.reach = shade.reach, .decks = 1U}, shade.ground, toward);
    const float3 point = Cloud_decks::round(Shade_grid::covering(*deck, shade.reach, size.x).point((float3(voxel) + 0.5F) / size), shade.ground);
    const auto depths = shading::shadowing(clouds, Steps<effect_cloud_most_shadow_steps>(shade.steps), shade.growth, 0.5F, true);
    const float3 up = safe_normalize(point + float3(0.0F, shade.ground, 0.0F));
    output.write(float4(depths(point, toward, shade.reach).means(), depths(point, up, shade.reach).means()), voxel);
}

[[kernel]] void effect_cloud_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> moments [[texture(1)]],
    metal::texture2d<float> depths [[texture(2)]],
    metal::texture2d<float> scattered [[texture(3)]],
    metal::texture2d<float, metal::access::read> surfaces [[texture(4)]],
    const metal::array<metal::texture3d<float>, effect_cloud_most_shades> stored [[texture(5)]],
    const metal::array<metal_table_texture, effect_cloud_most_decks> droplets [[texture(37)]],
    const metal::array<metal::texture2d<float>, effect_cloud_most_decks> crystals [[texture(45)]],
    const device effect_cloud_deck* const decks [[buffer(0)]],
    constant effect_cloud_march& settings [[buffer(1)]],
    constant effect_sky_medium& medium [[buffer(2)]],
    constant effect_sky_sight& sight [[buffer(3)]],
    constant effect_cloud_frame& frame [[buffer(4)]]) {
    const uint2 pixel = grid_position();
    const effect_cloud_march march = settings;
    const Cloud_view place = Cloud_view::in(frame, shading::sample_position(pixel));
    const Ray view = place.ray();
    const Cloud_decks clouds = Cloud_decks::around(decks, march, medium.radius, float3(sight.bodies[0].direction), view.direction, place.footprint(view));
    const Cloud_shades shades{clouds, [&](const uint deck, const uint body) { return stored[body * march.decks + deck]; }};
    const Atmosphere atmosphere{&medium, depths, scattered};
    const float2 draws = sample_sequence(pixel, march.frame, seeded(march.seed))(0U).square;
    const auto phase_of = [&](const uint deck, const float ice, const uint body, const float cosine) {
        const metal_table_texture drops = droplets[deck];
        const metal::texture2d<float> frozen = crystals[deck];
        const Cloud_phase plain = Cloud_phase::lobed(metal_phase_parameters(cloud_crystal_lobes), cosine);
        const auto tabulated = [&] {
            const shading::Tabulated_phase table{drops};
            return Cloud_phase{table(cosine), table.asymmetry()};
        };
        const auto traced = [&] { return Cloud_phase{crystal_phase(frozen, view.direction, float3(sight.bodies[0].direction)), plain.lean}; };
        const Cloud_phase wet = metal::is_null_texture(drops) ? Cloud_phase::lobed(shading::droplet_phase(decks[deck].matter.diameter), cosine) : tabulated();
        return wet.mixed(body > 0U || metal::is_null_texture(frozen) ? plain : traced(), ice);
    };
    const auto source = [&](const Cloud_decks::Strode here, const shading::Segment<> segment) {
        const float3 point = view.origin + view.direction * segment.place;
        const float3 level = Cloud_decks::flat(point, clouds.ground);
        const effect_cloud_edge edge = decks[here.deck].edge;
        const auto lit = [&](const uint body) {
            const float3 toward(sight.bodies[body].direction);
            const float cosine = metal::dot(view.direction, toward);
            const Cloud_phase phase = phase_of(here.deck, here.ice, body, cosine);
            const auto diffusion = shading::diffusion_of(cloud_medium(decks[here.deck].matter, here.ice), phase.asymmetry());
            const float3 daylight = sight.exposure * air_seen(atmosphere.direct(point, sight.bodies[body]));
            const float3 skylight = sight.exposure * air_seen(atmosphere.diffuse(point, sight.bodies[body]) + (body == 0U ? atmosphere.shone(point, sight) : float4(0.0F)));
            const float4 whole = shades.around(here.deck, body, point, toward);
            const auto direct = [&] {
                const metal::texture3d<float> volume = stored[body * march.decks + here.deck];
                const float beside = Shade_grid::covering(decks[here.deck], march.reach, float(volume.get_width())).spacing(level, float2(volume.get_width(), volume.get_height()));
                const auto near = [&](const float along, const float width) { return clouds(point + toward * along, metal::max(width, clouds.footprint(segment.place))); };
                const float3 beginning = shading::optical_depth({{0.0F, beside}}, Steps<effect_cloud_most_near_steps>(march.near_steps), march.shadow_growth, segment.draw, near);
                const shading::Optical_depths<> through{beginning + shades.around(here.deck, body, point + toward * beside, toward).x, float3(whole.y)};
                const auto beam = [&] {
                    constexpr float grazing = 0.2F;
                    const float mean_path = safe_div(1.0F, shading::channel_mean(diffusion.transport) * here.extinction, edge.turbulence);
                    const float turned = clouds.facing(here.deck, level, toward, metal::clamp(mean_path, edge.interface, metal::max(edge.turbulence, edge.interface)));
                    const float inclination = 0.5F * (turned + metal::sqrt(metal::fma(turned, turned, grazing * grazing)));
                    return shading::slab_of(diffusion, shading::Optical_depths<>{through.toward, through.beyond, inclination}).beam();
                };
                return daylight * shading::scattered_toward(phase, diffusion, through, cosine, march.march.octaves, beam, segment);
            };
            const auto open = shading::slab_of(diffusion, shading::Optical_depths<>{float3(whole.z), float3(whole.w)});
            const float3 walls = daylight * shading::isotropic_phase * open.above;
            const float3 around = diffusion.redirected * segment.attenuated(diffusion.transport) * (skylight * open.above + (skylight + walls) * open.below);
            return around + (metal::any(daylight > 0.0F) ? direct() : float3(0.0F));
        };
        const auto summed = [&] {
            return here.medium.scattering * fold(Steps<effect_sky_most_bodies>(sight.count), float3(0.0F), [&](const uint body, const float3 held) { return held + lit(body); });
        };
        return metal::any(here.medium.scattering > 0.0F) ? summed() : float3(0.0F);
    };
    const float farthest =
        metal::is_null_texture(surfaces) ? march.reach : metal::min(shading::surface_distance(frame.view, view, surfaces, surface_pixel(pixel, texture_extent(output), surfaces)), march.reach);
    const auto seen = shading::traced(clouds,
        view,
        clouds.path(view.origin, view.direction, farthest),
        Steps<effect_cloud_most_steps>(march.march.samples),
        shading::reaching(march.march, float3(cloud_least_transport)),
        draws,
        source);
    const bool covered = shading::channel_mean(seen.transmission) < 1.0F || metal::any(seen.radiance > 0.0F);
    const float2 distances = covered ? seen.distance() : float2(0.0F);
    const bool reached = metal::all(metal::isfinite(distances)) && distances.x > 0.0F;
    const uint nearest = reached ? clouds.foremost(view.origin + view.direction * distances.x, clouds.footprint(distances.x)) : 0U;
    const auto behind_air = [&] {
        const bool painted = clouds.paints(nearest);
        const float opacity = 1.0F - metal::powr(shading::channel_mean(seen.transmission), painted ? 1.0F : cloud_transport(decks[nearest]));
        const float share = painted ? decks[nearest].paint.air : 1.0F;
        const auto aired = [&] {
            const auto open = [&](const float3 point, const uint body) { return shades.passed(point, float3(sight.bodies[body].direction), body); };
            const shading::Transported<4> between = atmosphere.between(view.origin, view.direction, distances.x, sight, open);
            return metal::mix(seen.radiance, sight.exposure * air_seen(between.radiance) * opacity + air_passed(between.transmission) * seen.radiance, share);
        };
        return float4(share > 0.0F && reached ? aired() : seen.radiance, opacity);
    };
    output.write(covered ? behind_air() : float4(0.0F), pixel);
    const float spread = metal::sqrt(metal::max(metal::fma(-distances.x, distances.x, distances.y), 0.0F));
    write_bound(moments, reached ? float4(distances.x, spread, float(nearest), 0.0F) : float4(0.0F), pixel);
}

[[kernel]] void effect_cloud_history(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> current [[texture(1)]],
    metal::texture2d<float> history [[texture(2)]],
    metal::texture2d<float, metal::access::read> moments [[texture(3)]],
    metal::texture2d<float, metal::access::read> previous_moments [[texture(4)]],
    const device effect_cloud_frame& previous [[buffer(0)]],
    constant metal_accumulation& stated [[buffer(1)]],
    constant effect_cloud_frame& frame [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const float3 observed = moments.read(pixel).xyz;
    const effect_cloud_frame earlier = previous;
    const metal_accumulation settings = with<&metal_accumulation::interval>(metal_accumulation(stated), metal::abs(frame.time - earlier.time));
    const auto reprojected = [&] {
        const Ray eye = Cloud_view::in(frame, shading::sample_position(pixel)).ray();
        const float3 point = metal::fma(eye.direction, observed.x, eye.origin);
        const uint deck = metal::min(uint(observed.z), uint(effect_cloud_most_decks) - 1U);
        const float2 drift = float2(earlier.travel[deck]) - float2(frame.travel[deck]);
        const float3 old = metal::any(drift != 0.0F) ? Cloud_decks::round(Cloud_decks::flat(point, frame.ground) + float3(drift.x, 0.0F, drift.y), frame.ground) : point;
        const Projected projected = camera_pixel(earlier.view, float4(old, 1.0F));
        const auto prior = [&] {
            const float2 where = (projected.point - float2(earlier.corner)) / float2(earlier.pitch);
            const Cloud_view place = Cloud_view::in(earlier, where);
            const Ray before = place.ray();
            const float travelled = metal::dot(old - before.origin, before.direction);
            const float2 span = place.footprint(before);
            const float width = metal::fma(travelled, span.y, span.x);
            const auto agreement = [&](const uint2 texel) {
                const float2 stored = previous_moments.read(texel).xy;
                const float tolerance = metal::max3(observed.y + stored.y, width, FLT_MIN);
                return stored.x > 0.0F ? 1.0F - metal::smoothstep(0.5F, 1.0F, metal::abs(stored.x - travelled) / tolerance) : 0.0F;
            };
            return shading::accumulated(settings, current, history, metal::texture2d<float>{}, pixel, where, agreement).mean;
        };
        return projected.depth > 0.0F && present(projected.point) ? prior() : current.read(pixel);
    };
    output.write(observed.x > 0.0F && settings.half_life > 0.0F ? reprojected() : current.read(pixel), pixel);
}

[[kernel]] void effect_cloud_kept(device effect_cloud_frame& kept [[buffer(0)]], constant effect_cloud_frame& frame [[buffer(1)]]) { kept = frame; }

[[kernel]] void effect_cloud_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::sample> cloud [[texture(1)]]) {
    const uint2 pixel = grid_position();
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    output.write(metal::is_null_texture(cloud) ? float4(0.0F) : cloud.sample(smooth, shading::sample_position(pixel) / float2(output.get_width(), output.get_height())), pixel);
}
