#include <metal_stdlib>

#include "graphics/reconstruction/accumulation.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

#include "air.h"
#include "clouds.h"
#include "clouds.hxx"
#include "halos.h"
#include "picture.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PREPARATION]

[[kernel]] void effect_cloud_placing(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> world [[texture(1)]],
    const device uchar* const chain [[buffer(0)]],
    const device Cloud_row& row [[buffer(1)]],
    constant uint& geographic [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const float cells = float(output.get_height());
    const Cloud_grid grid = Cloud_grid::of(row);
    const float2 beside = grid.place(graphics::shading::sample_position(pixel) / cells);
    const float2 pitch = metal::max(grid.pitch(beside, cells), 0.5F * row.spacing);
    const float2 point = beside + float2(row.placed);
    const float2 uv = row.radius > 0.0F ? cloud_map(row, point) : float2(0.0F);
    const auto globe = [&] {
        const auto step = [&](const float2 along) {
            const float2 moved = cloud_map(row, point + along) - uv;
            return float3(moved.x - metal::round(moved.x), moved.y, 0.0F);
        };
        return Surface_location{float3(uv, 0.0F), step(float2(pitch.x, 0.0F)), step(float2(0.0F, pitch.y))};
    };
    const Field_site at(geographic != 0U ? globe() : Surface_location{float3(point, 0.0F), float3(pitch.x, 0.0F, 0.0F), float3(0.0F, pitch.y, 0.0F)}, row.time, 0.0F);
    const float2 extent = geographic != 0U ? float2(1.0F) : 2.0F * grid.place(float2(1.0F));
    const float share = metal::is_null_texture(world) ? 1.0F : world.sample(panorama_linear, uv, metal::level(0.0F)).r;
    const effect_cloud_deck stated = row.deck;
    const effect_cloud_deck found = fields_followed(chain, shared_fields(), at, Field_textures::behind(chain, extent), stated);
    output.write(float4(metal::saturate(found.coverage * share), metal::max(found.base_height, 0.0F), metal::max(found.depth, 1.0F), metal::max(found.matter.water, 0.0F)), pixel);
    output.write(float4(metal::max(found.edge.refinement, 0.0F)), pixel + uint2(output.get_height(), 0U));
}

[[kernel]] void effect_cloud_shading(metal::texture3d<float, metal::access::write> output [[texture(0)]], const device Cloud_row* const row [[buffer(0)]], constant Cloud_shade& shade [[buffer(1)]]) {
    constexpr float growth = 2.0F;
    const uint3 voxel = grid_index();
    const uint slices = output.get_height() / shade.bodies;
    const uint body = voxel.y / slices;
    const float3 share = (float3(voxel.x, voxel.y % slices, voxel.z) + 0.5F) / float3(output.get_width(), slices, output.get_depth());
    const float2 across = Cloud_grid::of(*row).place(share.xz);
    const float3 point = cloud_point(float3(across.x, metal::mix(row->heights[0], row->heights[1], share.y), across.y), shade.ground);
    const Cloud_decks clouds = Cloud_decks::around(row, 1U, shade.ground, shade.reach, float3(shade.toward[body]));
    const auto depths = graphics::shading::shadowing(clouds, Steps<effect_cloud_most_shadow_steps>(shade.steps), growth, 0.5F, true);
    const auto upright = [&] { return depths(point, safe_normalize(point + float3(0.0F, shade.ground, 0.0F)), shade.reach).means(); };
    output.write(float4(depths(point, float3(shade.toward[body]), shade.reach).means(), body == 0U ? upright() : float2(0.0F)), voxel);
}

// --- [DRAWING]

[[kernel]] void effect_cloud_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> moments [[texture(1)]],
    metal::texture2d<float> depths [[texture(2)]],
    metal::texture2d<float> scattered [[texture(3)]],
    metal::texture2d<float, metal::access::read> surfaces [[texture(4)]],
    const metal::array<metal::texture3d<float>, effect_cloud_most_decks> stored [[texture(5)]],
    const metal::array<shading_texture_table, effect_cloud_most_decks> droplets [[texture(5 + effect_cloud_most_decks)]],
    const metal::array<metal::texture2d<float>, effect_cloud_most_decks> crystals [[texture(5 + 2 * effect_cloud_most_decks)]],
    shading_texture_table rainbow [[texture(5 + 3 * effect_cloud_most_decks)]],
    const device Cloud_row* const rows [[buffer(0)]],
    constant Cloud_march& march [[buffer(1)]],
    constant effect_sky_medium& medium [[buffer(2)]],
    constant effect_sky_sight& sight [[buffer(3)]],
    constant Cloud_frame& frame [[buffer(4)]],
    constant shading_light* lamps [[buffer(5)]]) {
    constexpr float growth = 2.0F;
    constexpr float faintest = 0.005F;
    constexpr float least_transport = 0.11F;
    const uint2 pixel = grid_position();
    const shading_camera_view camera = frame.lens.view;
    const float2 at = graphics::shading::sample_position(pixel);
    const Ray view = sky_ray(frame.lens, at);
    const auto span = [&](const float2 offset) { return metal::distance(view.direction, sky_ray(frame.lens, at + offset).direction); };
    const float2 footprint = frame.lens.octahedral != 0U ? float2(0.0F, metal::max(span(float2(1, 0)), span(float2(0, 1)))) : pixel_footprint(camera, view, at);
    const float3 sun(sight.bodies[0].direction);
    const Cloud_decks clouds = Cloud_decks::around(rows, march.count, medium.radius, march.reach, sun, view.direction, footprint);
    const Cloud_shades shades{rows, march.count, march.bodies, medium.radius, march.reach, stored};
    const Atmosphere atmosphere{&medium, depths, scattered};
    const float2 draws = sample_sequence(pixel, march.frame, 0U)(0U).square;

    const auto phase_of = [&](const Cloud_decks::Strode here, const uint body) {
        const metal::texture2d<float> traced = crystals[here.deck];
        const float2 beside = metal::saturate(safe_div(here.beside, float2(graphics::shading::channel_mean(here.medium.scattering))));
        const float3 halo = body == 0U && !metal::is_null_texture(traced) ? crystal_phase(traced, view.direction, sun) : float3(-1.0F);
        return Cloud_phase{droplets[here.deck], rainbow, rows[here.deck].deck.matter.diameter, float3(here.ice, beside), halo};
    };
    const auto source = [&](const Cloud_decks::Strode& here, const graphics::shading::Segment<> segment) {
        const float3 point = view.origin + view.direction * segment.place;
        const float3 level = over_ground(point, clouds.ground);
        const auto lit = [&] {
            const effect_cloud_edge edge = rows[here.deck].deck.edge;
            const graphics::shading::Medium<> matter = cloud_medium(rows[here.deck].deck.matter, here.ice);
            const float2 upright = shades.upright(here.deck, level);
            const float beside = shades.pitch(here.deck, level);
            const auto taken = [&](const float3 from, const float3 toward, const graphics::shading::Ray_path path) {
                const auto between = [&](const float along, const float width) { return clouds(from + toward * along, metal::max(width, clouds.footprint(segment.place))); };
                return graphics::shading::optical_depth(path, Steps<effect_cloud_most_near_steps>(march.near_steps), growth, segment.draw, between);
            };
            const auto shone = [&](const uint body) {
                const float3 toward(sight.bodies[body].direction);
                const Cloud_phase phase = phase_of(here, body);
                const auto diffusion = graphics::shading::diffusion_of(matter, phase.asymmetry());
                const float3 arriving = sight.exposure * air_seen(atmosphere.direct(point, sight.bodies[body]));
                const metal::float2x4 halves = 2.0F * atmosphere.from_above_and_below(point, sight.bodies[body]);
                const float4 towns = body == 0U ? 2.0F * atmosphere.shone(point, sight) : float4(0.0F);
                const auto direct = [&] {
                    const float3 through = taken(point, toward, {{0.0F, beside}}) + shades.before(here.deck, body, point + toward * beside, toward);
                    const float3 beyond(shades.stored(here.deck, body, level).y);
                    const auto beam = [&] {
                        constexpr float grazing = 0.2F;
                        const float path = safe_div(1.0F, graphics::shading::channel_mean(diffusion.transport) * here.extinction, edge.billows.turbulence);
                        const float turned = clouds.facing(here.deck, level, toward, metal::clamp(path, edge.billows.interface, metal::max(edge.billows.turbulence, edge.billows.interface)));
                        const float inclination = 0.5F * (turned + metal::sqrt(metal::fma(turned, turned, grazing * grazing)));
                        return graphics::shading::slab_of(diffusion, graphics::shading::Optical_depths<>{through, beyond, inclination}).beam();
                    };
                    return arriving
                           * graphics::shading::scattered_toward(
                               phase, diffusion, graphics::shading::Optical_depths<>{through, beyond}, metal::dot(view.direction, toward), march.octaves, beam, segment);
                };
                const auto open = graphics::shading::slab_of(diffusion, graphics::shading::Optical_depths<>{float3(upright.x), float3(upright.y)});
                const float3 walls = arriving * graphics::shading::isotropic_phase * open.above;
                const float3 above = sight.exposure * air_seen(halves[0]) * open.above;
                const float3 below = (sight.exposure * air_seen(halves[1] + towns) + walls) * open.below;
                const float3 around = diffusion.redirected * segment.attenuated(diffusion.transport) * (above + below);
                return around + (metal::any(arriving > 0.0F) ? direct() : float3(0.0F));
            };
            const auto struck = [&](const uint index) {
                const auto buried = [&](const float3 from, const float3 toward, const float distance) {
                    return graphics::shading::Optical_depths<>{taken(from, toward, clouds.path(from, toward, distance)), float3(metal::min(upright.x, upright.y))};
                };
                const float2 drawn(golden_sequence(index, draws.x), golden_sequence(index, draws.y));
                return graphics::shading::in_scattering(graphics::shading::Light{shading_light(lamps[index])}, phase_of(here, 1U), march.octaves, view, drawn, buried)(here.medium, segment);
            };
            const float3 lamplight = fold(Steps<effect_cloud_most_lamps>(march.lamps), float3(0.0F), [&](const uint index, const float3 held) { return held + struck(index); });
            return lamplight + here.medium.scattering * fold(Steps<effect_sky_most_bodies>(sight.count), float3(0.0F), [&](const uint body, const float3 held) { return held + shone(body); });
        };
        return metal::any(here.medium.scattering > 0.0F) ? lit() : float3(0.0F);
    };

    const float farthest = metal::is_null_texture(surfaces) ? march.reach : metal::min(scene_distance(frame.lens, view, surfaces, pixel, texture_extent(output)), march.reach);
    const auto seen = graphics::shading::traced(clouds,
        view,
        clouds.path(view.origin, view.direction, farthest),
        Steps<effect_cloud_most_steps>(march.samples),
        graphics::shading::reaching(shading_medium_march{.samples = march.samples, .octaves = march.octaves, .growth = growth, .cutoff = faintest}, float3(least_transport)),
        draws,
        source);
    const bool covered = graphics::shading::channel_mean(seen.transmission) < 1.0F || metal::any(seen.radiance > 0.0F);
    const float2 distances = covered ? seen.distance() : float2(0.0F);
    const bool reached = metal::all(metal::isfinite(distances)) && distances.x > 0.0F;
    const uint nearest = reached ? clouds.foremost(view.origin + view.direction * distances.x, clouds.footprint(distances.x)) : 0U;
    const auto behind_air = [&] {
        const bool painted = rows[nearest].deck.paint.inks.count > 0U;
        const float opacity = 1.0F - metal::powr(graphics::shading::channel_mean(seen.transmission), painted ? 1.0F : rows[nearest].transport);
        const float share = painted ? rows[nearest].deck.paint.air : 1.0F;
        const auto aired = [&] {
            const auto open = [&](const float3 along, const uint body) { return shades.passed(along, float3(sight.bodies[body].direction), body); };
            const graphics::shading::Transported<4> between = atmosphere.between(view.origin, view.direction, distances.x, sight, open);
            return metal::mix(seen.radiance, sight.exposure * air_seen(between.radiance) * opacity + air_passed(between.transmission) * seen.radiance, share);
        };
        return float4(share > 0.0F && reached ? aired() : seen.radiance, opacity);
    };
    output.write(covered ? behind_air() : float4(0.0F), pixel);
    const float spread = metal::sqrt(metal::max(metal::fma(-distances.x, distances.x, distances.y), 0.0F));
    write_bound(moments, reached ? float4(distances.x, spread, float(nearest), 0.0F) : float4(0.0F), pixel);
}

// --- [HISTORY]

[[kernel]] void effect_cloud_mean(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> before [[texture(1)]],
    metal::texture2d<float, metal::access::read> last [[texture(2)]],
    constant uint& drawn [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(metal::mix(before.read(position), last.read(position), 1.0F / float(drawn)), position);
}

[[kernel]] void effect_cloud_history(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> current [[texture(1)]],
    metal::texture2d<float> history [[texture(2)]],
    metal::texture2d<float, metal::access::read> moments [[texture(3)]],
    metal::texture2d<float, metal::access::read> previous_moments [[texture(4)]],
    const device Cloud_frame& previous [[buffer(0)]],
    constant reconstruction_accumulation& settings [[buffer(1)]],
    constant Cloud_frame& frame [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const float3 observed = moments.read(pixel).xyz;
    const Cloud_frame earlier = previous;
    const auto reprojected = [&] {
        const Ray eye = world_ray(frame.lens.view, graphics::shading::sample_position(pixel));
        const float3 point = metal::fma(eye.direction, observed.x, eye.origin);
        const uint deck = metal::min(uint(observed.z), uint(effect_cloud_most_decks) - 1U);
        const float3 drift = float3(earlier.travel[deck]) - float3(frame.travel[deck]);
        const float3 old = metal::any(drift != 0.0F) ? cloud_point(over_ground(point, frame.ground) + drift, frame.ground) : point;
        const shading_camera_view camera = earlier.lens.view;
        const Projected projected = camera_pixel(camera, float4(old, 1.0F));
        const auto prior = [&] {
            const Ray before = world_ray(camera, projected.point);
            const float travelled = metal::dot(old - before.origin, before.direction);
            const float2 span = pixel_footprint(camera, before, projected.point);
            const float width = metal::fma(travelled, span.y, span.x);
            const auto agreement = [&](const uint2 texel) {
                const float2 held = previous_moments.read(texel).xy;
                const float tolerance = metal::max3(observed.y + held.y, width, FLT_MIN);
                return held.x > 0.0F ? 1.0F - metal::smoothstep(0.5F, 1.0F, metal::abs(held.x - travelled) / tolerance) : 0.0F;
            };
            return graphics::shading::accumulated(settings, current, history, metal::texture2d<float>{}, pixel, projected.point, agreement).mean;
        };
        return projected.depth > 0.0F && present(projected.point) ? prior() : current.read(pixel);
    };
    output.write(observed.x > 0.0F ? reprojected() : current.read(pixel), pixel);
}

[[kernel]] void effect_cloud_kept(device Cloud_frame& kept [[buffer(0)]], constant Cloud_frame& frame [[buffer(1)]]) { kept = frame; }
