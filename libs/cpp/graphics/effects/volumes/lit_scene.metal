#include "graphics/effects/particles/sprites.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/climate.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/visibility.h"
#include "lit_scene.h"
#include "matter.hxx"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Steam_mixing {
    static constexpr constant float freezing = 273.15F;
    static constexpr constant float pressure = 101325.0F;
    static constexpr constant float lightness = 0.622F;

    float3 gas MEANING("Degrees over freezing, share of water and heat in J/kg");
    float3 air;

    static auto vapor(const float over, const float water) -> float {
        const float saturated = shading_climate_vapor_pressure(over + freezing);
        const float room = pressure - saturated;
        return room > 0.0F ? metal::min(water, (1.0F - water) * lightness * saturated / room) : water;
    }

    static auto heat(const float over, const float water) -> float {
        const float clear = vapor(over, water);
        return (1.0F - water) * 1006.0F * over + clear * (1860.0F * over + 2.501e6F) + (water - clear) * 4186.0F * over;
    }

    static auto of(const effect_steam steam, const float air) -> Steam_mixing {
        const float held = steam.humidity * shading_climate_vapor_pressure(air);
        const float damp = lightness * held / (pressure - (1.0F - lightness) * held);
        const float2 over = float2(steam.temperature, air) - freezing;
        return {float3(over.x, steam.water, heat(over.x, steam.water)), float3(over.y, damp, heat(over.y, damp))};
    }

    auto drops(const float share) const -> float {
        constexpr uint halvings = 20U;
        const float3 mixed = metal::mix(air, gas, share);
        const Bisection<float> span{metal::min(air.x, gas.x), metal::max(air.x, gas.x)};
        const float over = bisected<halvings>(span, [&](const float at) { return heat(at, mixed.y) < mixed.z; }).after;
        const float clear = vapor(over, mixed.y);
        const float white = mixed.y - clear;
        const float lighter = metal::max(1.0F + (1.0F / lightness - 1.0F) * clear - white, 1e-3F);
        return white * pressure / (287.05F * (over + freezing) * lighter);
    }
};

struct Volume_lighting {
    Volumes volumes;
    constant Volume_frame& frame;
    constant shading_light* lamps;
    constant effect_volume_shade* shades;
    const device shading_light_mask* masks;
    const device Volume_emitter* emitters;
    const thread metal::array<metal::texture2d<float, metal::access::read>, effect_volume_most_shades>& drawn_depths;
    const thread metal::array<metal::texture3d<float>, effect_volume_most_filled>& flames;
    const thread metal::array<metal::texture3d<float>, effect_volume_most_filled>& depths;
    metal::texture2d<float, metal::access::read> beyond;
    Ray sight;
    float2 random;

    // --- [SHADOWS]

    auto buried(const float3 point, const float3 toward, const float distance, const bool both) const -> graphics::shading::Optical_depths<> {
        const auto depth = [&](const float3 way, const float farthest) { return volumes.depth(point, way, farthest, frame.view.shadow_samples, frame.view.shadow_growth, random.y); };
        return graphics::shading::Optical_depths<>{depth(toward, distance), both ? depth(-toward, INFINITY) : float3(0.0F), 1.0F, 1.0F};
    }

    auto stored(const thread Volume_mixture& here, const float3 point, const float3 toward, const uint first) const -> graphics::shading::Optical_depths<> {
        constexpr float cells = 2.0F;
        const device Volume_matter& own = volumes.matter[here.densest - 1U];
        const metal::texture3d<float> kept = depths[own.places.cells - 1U];
        const float3 spacing = float3(own.stated.size) / float3(volume_extent(kept));
        const uint near = frame.view.near_samples;
        const float reach = near > 0U ? cells * metal::max3(spacing.x, spacing.y, spacing.z) : 0.0F;
        const float3 boundary = own.box.share(point + toward * reach);
        const auto read = [&](const float3 share) { return kept.sample(bounded, share, metal::level(0.0F)); };
        const float ahead = metal::all(boundary >= 0.0F && boundary <= 1.0F) ? read(boundary)[first] : 0.0F;
        const float3 extinction = here.medium.extinction();
        const float3 share = safe_div(extinction, float3(graphics::shading::channel_mean(extinction)));
        const float3 searched = near > 0U ? volumes.depth(point, toward, reach, near, 1.0F, random.y) : float3(0.0F);
        return graphics::shading::Optical_depths<>{searched + ahead * share, read(own.box.share(point))[first + 1U] * share, 1.0F, 1.0F};
    }

    auto open(const uint index, const float3 point, const float3 toward, const float distance) const -> float {
        constexpr uint most_steps = 128U;
        const float shown = fold(Steps<effect_volume_most_shades>(frame.shades), 1.0F, [&](const uint at, const float held) {
            const auto cast = [&] { return graphics::shading::Depth_shade{shading_camera_view(shades[at].view), drawn_depths[at], shades[at].bias}(point); };
            return shades[at].lamp == index && held > 0.0F ? held * cast() : held;
        });
        const shading_visibility_contact contact = frame.view.contact;
        const float reach = metal::min(distance, frame.view.contact_reach);
        const auto passed = [&] {
            const shading_camera_view camera = frame.seen;
            const uint2 pixels(camera.camera.lens.width, camera.camera.lens.height);
            const float2 position = camera_pixel(camera, float4(point, 1.0F)).point;
            const auto read = [&](const uint2 at) { return graphics::shading::Blocker{camera.depth(beyond.read(texel_under((float2(at) + 0.5F) / float2(pixels), texture_extent(beyond))).r), 1.0F}; };
            return graphics::shading::inside_extent(position, pixels)
                       ? 1.0F - graphics::shading::contact_occlusion<most_steps>(camera, pixels, uint2(position), contact, random.y, point, toward * reach, read)
                       : 1.0F;
        };
        return shown > 0.0F && reach > 0.0F && contact.thickness > contact.bias && contact.steps > 0U && !metal::is_null_texture(beyond) ? shown * passed() : shown;
    }

    auto lamp(const uint index) const -> graphics::shading::Light { return {with<&shading_light::masks, &shading_light::mask_count>(shading_light(lamps[index]), masks, frame.masks)}; }

    auto drawn(const uint index) const -> float2 { return float2(golden_sequence(index, random.x), golden_sequence(index, random.y)); }

    // --- [FLAMES]

    template <typename Lit>
    auto over_flames(const float3 start, const Lit lit) const -> float3 {
        return fold(Steps<effect_volume_most>(frame.burning != 0U ? frame.volumes : 0U), start, [&](const uint index, const float3 held) {
            const Volume_emitter source = emitters[index];
            return metal::any(float3(source.power) > 0.0F) ? held + float3(source.power) * lit(index, source) : held;
        });
    }

    auto flaming(const thread Volume_mixture& here, const graphics::shading::Segment<> segment) const -> float3 {
        const auto lit = [&] {
            const float3 point = sight.origin + sight.direction * segment.place;
            const auto reaching = [&] {
                const device Volume_matter& own = volumes.matter[here.densest - 1U];
                return flames[own.places.cells - 1U].sample(bounded, own.box.share(point), metal::level(0.0F)).rgb;
            };
            const float3 arriving = over_flames(float3(0.0F), [&](const uint, const Volume_emitter source) {
                const graphics::shading::Closest_approach met = graphics::shading::Closest_approach::of(float3(source.center), source.spread, sight, segment);
                return met.angle / (metal::sqrt(met.squared) * segment.width) * here.phase(metal::dot(sight.direction, safe_normalize(float3(source.center) - point)));
            });
            return here.medium.scattering * (here.densest != 0U ? reaching() : float3(1.0F)) * arriving * segment.attenuated();
        };
        return frame.burning != 0U && metal::any(here.medium.scattering > 0.0F) ? lit() : float3(0.0F);
    }

    auto specks(const graphics::shading::Ray_interval seen) const -> float3 {
        return over_flames(float3(0.0F), [&](const uint index, const Volume_emitter source) {
            const float3 offset = float3(source.center) - sight.origin;
            const float place = metal::dot(offset, sight.direction);
            const float share = place > seen.first && place <= seen.last ? volumes.speck(index, place) : 0.0F;
            const auto shown = [&] {
                const float pixel = 0.5F * volumes.pixel(place);
                const float3 up = safe_normalize(volumes.matter[index].box.edge(1U));
                const float3 beside = offset - place * sight.direction;
                const float3 raised = up - metal::dot(up, sight.direction) * sight.direction;
                const float level = metal::dot(beside, safe_normalize(raised));
                const float across = metal::max(0.5F * (source.spread - source.rise), 0.0F);
                const float2 variance = metal::fma(pixel, pixel, float2(across, metal::mix(across, source.rise, metal::saturate(metal::length_squared(raised)))));
                const float2 squared(metal::max(metal::length_squared(beside) - level * level, 0.0F), level * level);
                const float3 taken = volumes.depth(sight.origin, sight.direction, place, frame.view.shadow_samples, 1.0F, random.y);
                return share * metal::exp(-taken - 0.5F * (squared.x / variance.x + squared.y / variance.y)) / (math_tau * metal::sqrt(variance.x * variance.y));
            };
            return share > 0.0F ? shown() : float3(0.0F);
        });
    }

    // --- [ARRIVING]

    auto operator()(const thread Volume_mixture& here, const graphics::shading::Segment<> segment) const -> float3 {
        const uint octaves = frame.view.march.octaves;
        const bool kept = frame.view.stored != 0U && here.densest != 0U;
        const auto above = [&](const float3 point, const float3 toward, const float distance) { return kept ? stored(here, point, toward, 2U) : buried(point, toward, distance, true); };
        const float3 sky = graphics::shading::dome_scattering(frame.view.sky, float3(frame.view.up), here.phase, sight.origin, sight.direction, above)(here.medium, segment);
        return flaming(here, segment) + fold(Steps<effect_volume_most_lamps>(frame.lamps), sky, [&](const uint index, const float3 held) {
            const auto shadow = [&](const float3 point, const float3 toward, const float distance) {
                const float shown = open(index, point, toward, distance);
                const auto searched = [&] { return kept && index + 1U == frame.distant ? stored(here, point, toward, 0U) : buried(point, toward, distance, octaves > 0U); };
                return with<&graphics::shading::Optical_depths<>::visible>(shown > 0.0F ? searched() : graphics::shading::Optical_depths<>{float3(0.0F)}, shown);
            };
            return held + graphics::shading::in_scattering(lamp(index), here.phase, octaves, sight, drawn(index), shadow)(here.medium, segment);
        });
    }

    auto fluence(const float3 point) const -> float4 {
        const auto passed = [&](const float3 toward, const float distance) __attribute__((always_inline)) { return metal::exp(-buried(point, toward, distance, false).toward); };
        const float3 up(frame.view.up);
        const float3 sky = M_PI_F * 2.0F * (float3(frame.view.sky.above) * passed(up, INFINITY) + float3(frame.view.sky.below) * passed(-up, INFINITY));
        const float3 burning = over_flames(sky, [&](const uint, const Volume_emitter source) {
            const float3 offset = float3(source.center) - point;
            return passed(safe_normalize(offset), metal::length(offset)) / (metal::length_squared(offset) + source.spread);
        });
        return fold(Steps<effect_volume_most_lamps>(frame.lamps), float4(burning, 1.0F), [&](const uint index, const float4 held) {
            const graphics::shading::Light_sample found = lamp(index).sample(point, drawn(index));
            const float3 left = found.density > 0.0F ? open(index, point, found.direction, found.distance) * passed(found.direction, found.distance) : float3(0.0F);
            return float4(held.rgb + left * safe_div(found.radiance, float3(found.density)), index + 1U == frame.distant ? graphics::shading::channel_mean(left) : held.a);
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Through>
[[gnu::always_inline]] static inline auto gathered_light(const metal::texture3d<float> emission, const device Volume_box& box, const float3 point, const Through through) -> float3 {
    constexpr float box_variance = 1.0F / 12.0F;
    constexpr uint coarsest_cells = volume_level_cells * volume_level_cells * volume_level_cells;
    const uint coarsest = emission.get_num_mip_levels() - 1U;
    const float3 share = box.share(point);
    const auto own = [&](const int3 cells) { return int3(metal::floor(share * float3(cells))); };
    return fold(Steps<volume_levels>(coarsest + 1U), float3(0.0F), [&](const uint step, const float3 held) {
        const uint level = coarsest - step;
        const int3 cells = int3(volume_extent(emission, level));
        const int3 parents = int3(volume_extent(emission, metal::min(level + 1U, coarsest)));
        const int3 ratio = cells / parents;
        const int3 first = step == 0U ? int3(0) : ratio * (own(parents) - 1);
        const uint3 extent = uint3(step == 0U ? cells : 3 * ratio);
        const float3 block = box.block(float3(cells));
        return fold(Steps<coarsest_cells>(extent.x * extent.y * extent.z), held, [&](const uint index, const float3 sum) {
            const int3 cell = first + cell_at(index, extent);
            const bool inside = metal::all(cell >= 0 && cell < cells);
            const bool nearer = level > 0U && metal::all(metal::abs(cell - own(cells)) <= 1);
            const float3 light = inside && !nearer ? emission.read(uint3(cell), level).rgb : float3(0.0F);
            const auto arriving = [&] {
                const float3 offset = box.middle(float3(cell), float3(cells)) - point;
                const float squared = metal::length_squared(offset);
                return light * through(safe_normalize(offset), metal::sqrt(squared)) * (block.x * block.y * block.z / (squared + box_variance * metal::length_squared(block)));
            };
            return metal::any(light > 0.0F) ? sum + arriving() : sum;
        });
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MATTER]

[[kernel]] void effect_volume_matter(device Volume_matter* output [[buffer(0)]], constant effect_volume* volumes [[buffer(1)]], constant Volume_places* places [[buffer(2)]]) {
    const uint index = grid_index().x;
    const effect_volume held = volumes[index];
    const graphics::shading::Medium<> medium = graphics::shading::medium_of(held.medium);
    const Steam_mixing mixing = Steam_mixing::of(held.vapor, held.air);
    output[index] = Volume_matter{
        .box = Volume_box::of(held.place, float3(held.size), held.form == effect_volume_form_flame ? flame_foot : float3(0.0F)),
        .density = Volume_box::of(held.density),
        .temperature = Volume_box::of(held.temperature),
        .burning = Volume_box::of(held.burning),
        .color = Volume_box::of(held.color),
        .origin = Volume_box::of(held.origin),
        .alternate = Volume_box::of(held.alternate),
        .absorption = packed_float3(medium.absorption),
        .scattering = packed_float3(medium.scattering),
        .emission = packed_float3(medium.emission),
        .phase = graphics::shading::phase_of(held.medium),
        .places = places[index],
        .condensed = {},
        .stated = held
    };
    each(Steps<volume_steam_steps + 1U>(held.vapor.temperature > 0.0F ? volume_steam_steps + 1U : 0U), [&](const uint step) {
        const float root = float(step) / float(volume_steam_steps);
        output[index].condensed[step] = mixing.drops(root * root);
    });
}

[[kernel]] void effect_volume_noise(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::array<metal::texture3d<float>, volume_stored_grids> grids [[texture(1)]],
    const device Volume_matter* matter [[buffer(0)]],
    constant uint& index [[buffer(1)]],
    constant packed_float3& up [[buffer(2)]]) {
    const device Volume_matter& held = matter[index];
    const device effect_volume& volume = held.stated;
    const Volumes volumes{matter, index + 1U, shading_texture_table{}, float2(0.0F), float3(up), Grid_reads{grids}};
    const uint3 cell = grid_index();
    const float3 cells = float3(volume_extent(output));
    const float3 point = held.box.middle(float3(cell), cells);
    const float3 spacing = float3(volume.size) / cells;
    const float height = metal::max(metal::dot(point, float3(up)) - volume.level, 0.0F);
    const float3 carried = point - float3(volume.drift) - float3(volume.shear) * height;
    const float3 along(volume.along);
    const float width = metal::max3(spacing.x, spacing.y, spacing.z);
    const field_noise noise = volume.noise;
    const auto sample = [&](const float3 way) {
        const float3 moved = carried - way;
        const float3 laid = moved - along * (metal::dot(moved, along) * (1.0F - 1.0F / metal::max(volume.stretch, 1.0F)));
        return noise.share(Field_site(Surface_location{laid, float3(width, 0.0F, 0.0F), float3(0.0F, width, 0.0F)}, volume.turnover)).value;
    };
    output.write(float4(volumes.drifting(held, point, sample)), cell);
}

MEANING("Distance to where density falls to half of what stands around it, below 0 inside, and that density. It is found over the largest billow, so a thin wisp has a surface of its own")
[[kernel]] void
effect_volume_surface(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::array<metal::texture3d<float>, volume_stored_grids> grids [[texture(1)]],
    const device Volume_matter* matter [[buffer(0)]],
    constant uint& volume [[buffer(1)]]) {
    constexpr uint across = 3U;
    const uint3 cell = grid_index();
    const float3 cells = float3(volume_extent(output));
    const device Volume_matter& held = matter[volume];
    const Volumes volumes{matter, volume + 1U, shading_texture_table{}, float2(0.0F), float3(0.0F, 1.0F, 0.0F), Grid_reads{grids}};
    const float3 size(held.stated.size);
    const float reach = held.stated.billows.turbulence;
    const float3 share = (float3(cell) + 0.5F) / cells;
    const auto level = [&](const float3 at) { return metal::all(at >= 0.0F && at <= 1.0F) ? volumes.given(held, held.box.point(at)) : 0.0F; };
    const float3 rise = unrolled<0, 3>(float3(0.0F), [&](const int axis, float3 before) {
        const float3 step = metal::select(float3(0.0F), 1.0F / cells, int3(0, 1, 2) == axis);
        before[axis] = (level(share + step) - level(share - step)) * cells[axis] / (2.0F * size[axis]);
        return before;
    });
    const float2 around = fold(Steps<across * across * across>(), float2(0.0F), [&](const uint tap, const float2 sum) {
        const float found = level(share + 0.5F * reach * float3(cell_at(tap, uint3(across)) - 1) / size);
        return sum + found * float2(found, 1.0F);
    });
    const float inside = safe_div(around.x, around.y);
    const float distance = inside > 0.0F ? metal::clamp((0.5F * inside - level(share)) / metal::max(metal::length(rise), 0.5F * inside / reach), -reach, reach) : reach;
    output.write(float4(distance, inside, 0.0F, 0.0F), cell);
}

// --- [LIGHT_OF_FLAMES]

[[kernel]] void effect_fire_glow(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Volume_fire* fires [[buffer(0)]]) {
    constexpr shading_spectrum_samples visible{.shortest = 0.38F, .longest = 0.78F, .count = 200U, .offset = 0.5F, .averaging = 0.0F};
    constexpr float finest = (visible.longest - visible.shortest) / float(visible.count);
    constexpr float opaque = 100.0F;
    const uint2 index = grid_position();
    const Volume_fire held = fires[index.y / effect_fire_rows];
    const float step = held.fire.hottest / float(effect_fire_temperatures - 1);
    const auto absorbed = [&](const Wavelengths at) -> float4 {
        const shading_medium_smoke smoke = held.medium.smoke;
        const float taken = 1.0F - graphics::shading::channel_mean(float3(smoke.albedo));
        return held.medium.code == shading_medium_form_smoke ? taken * smoke.extinction * metal::powr(photopic_wavelength / at.length, float4(smoke.exponent))
                                                             : float4(graphics::shading::channel_mean(graphics::shading::medium_of(held.medium).absorption));
    };
    const auto reacting = [&](const Wavelengths at) {
        return graphics::shading::isotropic_phase * unrolled<0, int(effect_fire_most_bands)>(float4(0.0F), [&](const int band, const float4 sum) {
            const effect_fire_band own = held.fire.bands[band];
            const float width = metal::max(own.spread, finest);
            return sum + own.energy / width * normal_density((at.length - own.center) / width);
        });
    };
    const auto radiating = [&](const uint at) { return shading_spectrum_thermal{.temperature = step * float(at), .optical_depth = opaque, .absorption_exponent = 0.0F}; };
    const auto sooty = [&](const uint at) { return observed(visible, radiating(at), absorbed).light(); };
    const auto lit = [&]() -> float3 {
        switch (effect_fire_row(index.y % effect_fire_rows)) {
        case effect_fire_row_soot:
            return held.fire.brightness * sooty(index.x);
        case effect_fire_row_gathered:
            return held.fire.brightness * step
                   * fold(Steps<effect_fire_temperatures>(index.x), float3(0.0F), [&](const uint below, const float3 sum) { return sum + (below + 1U == index.x ? 0.5F : 1.0F) * sooty(below + 1U); });
        case effect_fire_row_blackbody:
            return observed(visible, radiating(index.x)).light();
        case effect_fire_row_reaction:
        case effect_fire_rows:
            return held.fire.brightness * observed(visible, reacting).light();
        }
    };
    output.write(float4(lit(), 1.0F), index);
}

[[kernel]] void effect_volume_emission(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    shading_texture_table glow [[texture(1)]],
    metal::array<metal::texture3d<float>, volume_stored_grids> grids [[texture(2)]],
    const device Volume_matter* matter [[buffer(0)]],
    constant Volume_frame& frame [[buffer(1)]],
    constant uint& volume [[buffer(2)]]) {
    constexpr uint across = 3U;
    const uint3 cell = grid_index();
    const float3 cells = float3(volume_extent(output));
    const Volumes volumes{matter, volume + 1U, glow, float2(0.0F), float3(frame.view.up), Grid_reads{grids}};
    const device Volume_box& box = matter[volume].box;
    const float3 way = box.edge(2U) / cells.z;
    const float width = metal::length(way) / float(across);
    const float3 mean = fold(Steps<across * across * across>(), float3(0.0F), [&](const uint tap, const float3 held) {
        const float3 place((float(tap % across) + 0.5F) / float(across), (float(tap / across % across) + 0.5F) / float(across), 0.0F);
        const Ray sight{box.point((float3(cell) + place) / cells), safe_normalize(way)};
        const float first = width * float(tap / (across * across));
        return held + volumes.between(volume, sight, first, width, first + 0.5F * width).emission;
    }) / float(across * across * across);
    output.write(float4(mean, 1.0F), cell);
}

MEANING("Light of each sprite toward one side, shared out among the eight cells around its middle") [[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void
effect_volume_sprites(device metal::atomic<float>* const light [[buffer(0)]],
    const device effect_sprite* const sprites [[buffer(1)]],
    const device Volume_matter* const matter [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    constant Volume_frame& frame [[buffer(4)]],
    constant uint& volume [[buffer(5)]],
    constant packed_uint3& extent [[buffer(6)]],
    const uint index [[thread_position_in_grid]]) {
    const auto shared = [&] {
        const effect_sprite sprite = sprites[index];
        const shading_camera_view camera = frame.view.camera;
        const float2 pixel(sprite.place);
        const Ray sight = world_ray(camera, pixel);
        const float3 point = world_point(camera, pixel, sprite.depth);
        const float2 footprint = pixel_footprint(camera, sight, pixel);
        const float width = metal::fma(footprint.y, metal::distance(sight.origin, point), footprint.x);
        const float3 sent = float3(sprite.light) * (effect_sprite_area(sprite) * width * width);
        const uint3 cells(extent);
        const float3 share = matter[volume].box.share(point);
        const float3 at = share * float3(cells) - 0.5F;
        const float3 low = metal::floor(at);
        const float3 beyond = at - low;
        const bool held = sprite.depth > 0.0F && metal::all(share >= 0.0F && share <= 1.0F) && present(sent) && metal::any(sent > 0.0F);
        each(Steps<8U>(held ? 8U : 0U), [&](const uint corner) {
            const uint3 step(corner & 1U, (corner >> 1U) & 1U, corner >> 2U);
            const uint3 cell = uint3(metal::clamp(int3(low) + int3(step), 0, int3(cells) - 1));
            const float3 part = metal::select(1.0F - beyond, beyond, step == 1U);
            const uint first = 3U * ((cell.z * cells.y + cell.y) * cells.x + cell.x);
            each(Steps<3U>(), [&](const uint band) { metal::atomic_fetch_add_explicit(&light[first + band], sent[band] * part.x * part.y * part.z, metal::memory_order_relaxed); });
        });
    };
    index < count ? shared() : void();
}

[[kernel]] void effect_volume_sprites_emission(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    const device packed_float3* const light [[buffer(0)]],
    const device Volume_matter* const matter [[buffer(1)]],
    constant uint& volume [[buffer(2)]]) {
    const uint3 cell = grid_index();
    const uint3 cells = volume_extent(output);
    const float3 block = matter[volume].box.block(float3(cells));
    output.write(float4(float3(light[(cell.z * cells.y + cell.y) * cells.x + cell.x]) / (block.x * block.y * block.z), 1.0F), cell);
}

[[kernel]] void effect_volume_emission_level(metal::texture3d<float, metal::access::write> output [[texture(0)]], metal::texture3d<float, metal::access::read> finer [[texture(1)]]) {
    const uint3 cell = grid_index();
    const uint3 ratio = volume_extent(finer) / volume_extent(output);
    const Steps<8U> taps(ratio.x * ratio.y * ratio.z);
    output.write(fold(taps, float4(0.0F), [&](const uint tap, const float4 held) { return held + finer.read(cell * ratio + uint3(cell_at(tap, ratio))); }) / float(taps.count), cell);
}

[[kernel]] void effect_volume_emitter(
    device Volume_emitter* output [[buffer(0)]], metal::array<metal::texture3d<float>, effect_volume_most_fires> emissions [[texture(0)]], const device Volume_matter* matter [[buffer(1)]]) {
    struct Moments {
        float3 power;
        float3 place;
        float weight;
        float squared;
        float risen;
    };

    constexpr uint most = volume_level_cells * volume_level_cells * volume_level_cells;
    const uint index = grid_index().x;
    const uint fire = matter[index].places.fire;
    const auto measured = [&] {
        const device Volume_box& box = matter[index].box;
        const metal::texture3d<float> emission = emissions[fire - 1U];
        const uint level = emission.get_num_mip_levels() - 1U;
        const uint3 cells = volume_extent(emission, level);
        const float3 middle = box.point(float3(0.5F));
        const float3 up = safe_normalize(box.edge(1U));
        const float3 block = box.block(float3(cells));
        const Moments sum = fold(Steps<most>(cells.x * cells.y * cells.z), Moments{}, [&](const uint at, const Moments held) {
            const uint3 cell = uint3(cell_at(at, cells));
            const float3 light = emission.read(cell, level).rgb;
            const float weight = graphics::shading::channel_mean(light);
            const float3 place = box.middle(float3(cell), float3(cells)) - middle;
            const float risen = metal::dot(place, up);
            return Moments{held.power + light, held.place + weight * place, held.weight + weight, held.squared + weight * metal::length_squared(place), held.risen + weight * risen * risen};
        });
        const float3 center = safe_div(sum.place, float3(sum.weight));
        const float raised = metal::dot(center, up);
        const float spread = metal::max(safe_div(sum.squared, sum.weight) - metal::length_squared(center), 0.0F) + metal::length_squared(block) / 12.0F;
        const float rise = metal::max(safe_div(sum.risen, sum.weight) - raised * raised, 0.0F) + block.y * block.y / 12.0F;
        return Volume_emitter{packed_float3(sum.power * (block.x * block.y * block.z)), spread, packed_float3(middle + center), rise};
    };
    output[index] = fire == 0U ? Volume_emitter{packed_float3(0.0F), 1.0F, packed_float3(0.0F), 1.0F} : measured();
}

[[kernel]] void effect_volume_illumination(metal::texture3d<float, metal::access::write> flames [[texture(0)]],
    metal::texture3d<float, metal::access::write> depths [[texture(1)]],
    shading_texture_table glow [[texture(2)]],
    metal::array<metal::texture3d<float>, volume_stored_grids> grids [[texture(3)]],
    metal::array<metal::texture3d<float>, effect_volume_most_fires> emissions [[texture(3 + volume_stored_grids)]],
    const device Volume_matter* matter [[buffer(0)]],
    const device Volume_emitter* emitters [[buffer(1)]],
    constant Volume_frame& frame [[buffer(2)]],
    constant uint& volume [[buffer(3)]]) {
    constexpr uint fewest = 8U;
    constexpr float middle = 0.5F;
    constexpr float distant = 16.0F;
    const uint3 cell = grid_index();
    const Volumes volumes{matter, frame.volumes, glow, float2(0.0F), float3(frame.view.up), Grid_reads{grids}};
    const float3 point = matter[volume].box.middle(float3(cell), float3(metal::is_null_texture(flames) ? volume_extent(depths) : volume_extent(flames)));
    const auto depth = [&](const float3 toward) { return graphics::shading::channel_mean(volumes.depth(point, toward, INFINITY, frame.view.shadow_samples, frame.view.shadow_growth, middle)); };
    const float3 up(frame.view.up);
    const float3 sun(frame.sun);
    const float2 sky(depth(up), depth(-up));
    const auto lit = [&] {
        const Volume_mixture here = volumes.standing(point);
        const auto diffusion = graphics::shading::diffusion_of(here.medium, here.phase.asymmetry());
        const auto through = [&](const float3 toward, const float distance) __attribute__((always_inline)) {
            const float3 taken = volumes.depth(point, toward, distance, metal::min(frame.view.shadow_samples, fewest), 1.0F, middle);
            return metal::exp(-taken) + diffusion.redirected * graphics::shading::point_glow(diffusion, graphics::shading::Optical_depths<>{taken, float3(metal::min(sky.x, sky.y)), 1.0F, 1.0F});
        };
        const metal::float2x3 light = fold(Steps<effect_volume_most>(frame.volumes), metal::float2x3(0.0F), [&](const uint index, const metal::float2x3 held) {
            const Volume_emitter source = emitters[index];
            const auto added = [&] {
                const float3 offset = float3(source.center) - point;
                const float squared = metal::length_squared(offset);
                const float3 open = float3(source.power) / (squared + source.spread);
                const auto gathered = [&] { return gathered_light(emissions[matter[index].places.fire - 1U], matter[index].box, point, through); };
                return held + metal::float2x3(squared > distant * source.spread ? open * through(safe_normalize(offset), metal::sqrt(squared)) : gathered(), open);
            };
            return metal::any(float3(source.power) > 0.0F) ? added() : held;
        });
        return safe_div(light[0], light[1]);
    };
    metal::is_null_texture(flames) ? void() : flames.write(float4(lit(), 1.0F), cell);
    metal::is_null_texture(depths) ? void() : depths.write(float4(depth(sun), depth(-sun), sky), cell);
}

// --- [PICTURES]

[[kernel]] void effect_volume_light(metal::texture2d<float, metal::access::write> light [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture3d<float, metal::access::write> sliced_light [[texture(2)]],
    metal::texture3d<float, metal::access::write> sliced_transmission [[texture(3)]],
    metal::texture3d<float, metal::access::write> fluence [[texture(4)]],
    metal::texture2d<float, metal::access::read> surfaces [[texture(5)]],
    metal::texture2d<float, metal::access::read> beyond [[texture(6)]],
    shading_texture_table glow [[texture(7)]],
    metal::array<metal::texture2d<float, metal::access::read>, effect_volume_most_shades> drawn_depths [[texture(8)]],
    metal::array<metal::texture3d<float>, volume_stored_grids> grids [[texture(8 + effect_volume_most_shades)]],
    metal::array<metal::texture3d<float>, effect_volume_most_filled> flames [[texture(8 + effect_volume_most_shades + volume_stored_grids)]],
    metal::array<metal::texture3d<float>, effect_volume_most_filled> depths [[texture(8 + effect_volume_most_shades + volume_stored_grids + effect_volume_most_filled)]],
    const device Volume_matter* matter [[buffer(0)]],
    const device Volume_emitter* emitters [[buffer(1)]],
    constant Volume_frame& frame [[buffer(2)]],
    constant shading_light* lamps [[buffer(3)]],
    constant effect_volume_shade* shades [[buffer(4)]],
    const device shading_light_mask* masks [[buffer(5)]]) {
    const uint2 position = grid_position();
    const bool sliced = !metal::is_null_texture(sliced_light);
    const uint3 extent = sliced ? volume_extent(sliced_light) : uint3(texture_extent(light), 1U);
    const shading_camera_view camera = frame.view.camera;
    const float2 step = extent_of(camera.camera.lens) / float2(extent.xy);
    const float2 pixel = graphics::shading::sample_position(position) * step - (sliced ? float2(0.0F) : float2(camera.jitter));
    const Ray sight = world_ray(camera.camera, pixel);
    const auto sequence = sample_sequence(position, frame.view.frame, seeded(frame.view.seed));
    const float2 draws = sequence(0U).square;
    const Volumes volumes{matter, frame.volumes, glow, metal::max(step.x, step.y) * pixel_footprint(camera.camera, sight, pixel), float3(frame.view.up), Grid_reads{grids}};
    const effect_froxels froxels = frame.view.froxels;
    const float farthest = metal::min(graphics::shading::surface_distance(camera, sight, surfaces, position), froxels.reach);
    const Volume_spans spans = volumes.spans(sight, farthest);
    const Volume_lighting source{volumes, frame, lamps, shades, masks, emitters, drawn_depths, flames, depths, beyond, sight, sequence(0U, 1U).square};
    const shading_medium_march stated = frame.view.march;
    const shading_medium_march march =
        sliced ? shading_medium_march{metal::max(stated.samples / extent.z, 1U), stated.octaves, 1.0F, -1.0F} : graphics::shading::reaching(stated, float3(volumes.slowest()));
    const auto edge = [&](const uint slice) { return froxels.edge(float(slice) / float(extent.z)); };
    fold(Steps<effect_volume_most_slices>(extent.z), graphics::shading::Traversal<>{}, [&](const uint slice, const graphics::shading::Traversal<> held) {
        const uint3 at(position, slice);
        const graphics::shading::Ray_interval part{edge(slice), metal::min(edge(slice + 1U), farthest)};
        const Volume_spans crossed = sliced ? spans.within(part.first, part.last) : spans;
        const auto stepped = [&](const uint index, const graphics::shading::Traversal<> before, const float first, const float place, const float share) {
            const float width = crossed.at(crossed.reached(first) + share) - first;
            const auto lit = [&](const thread Volume_mixture& here) {
                return before.through(here.medium, first, place, width, golden_sequence(index, draws.y), [&](const auto, const auto segment) { return source(here, segment); });
            };
            return width > 0.0F ? lit(volumes.mixed(crossed, sight, first, width, draws.x)) : before;
        };
        graphics::shading::Traversal<> passed =
            graphics::shading::marched(crossed, Steps<shading_march_most_samples>(march.samples), march.growth, draws.x, held, stepped, graphics::shading::unfinished(march.cutoff));
        passed.light.radiance += source.specks(part);
        const float4 seen(passed.light.radiance, passed.light.moments.x);
        const float4 left(passed.light.transmission, passed.light.moments.y);
        write_bound(light, seen, position);
        write_bound(transmission, left, position);
        write_bound(sliced_light, seen, at);
        write_bound(sliced_transmission, left, at);
        metal::is_null_texture(fluence) ? void() : fluence.write(source.fluence(sight.origin + sight.direction * edge(slice + 1U)), at);
        return passed;
    });
}

[[kernel]] void effect_volume_deflection(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> surfaces [[texture(1)]],
    metal::array<metal::texture3d<float>, volume_stored_grids> grids [[texture(2)]],
    const device Volume_matter* matter [[buffer(0)]],
    constant Volume_frame& frame [[buffer(1)]]) {
    const uint2 position = grid_position();
    const shading_camera_view camera = frame.view.camera;
    const Ray sight = world_ray(camera, graphics::shading::sample_position(position));
    const float farthest = metal::min(graphics::shading::surface_distance(camera, sight, surfaces, position), frame.view.froxels.reach);
    const Volumes volumes{matter, frame.volumes, shading_texture_table{}, float2(0.0F), float3(frame.view.up), Grid_reads{grids}};
    const float3 bent = fold(Steps<effect_volume_most>(frame.volumes), float3(0.0F), [&](const uint index, const float3 held) {
        const device Volume_matter& own = matter[index];
        const device field_picture& heat = own.stated.temperature;
        const float air = own.stated.air;
        const auto summed = [&] {
            const auto [first, last] = own.box.crossed(sight);
            const float3 cells = volumes.read.cells(heat.picture.slot);
            const auto refracted = [&](const float3 point) { return frame.view.refractivity * air / metal::max(volumes.value(own.temperature, heat, point), air); };
            const Steps<shading_march_most_samples> steps(frame.view.march.samples);
            return graphics::shading::marched(
                graphics::shading::Ray_path{{first, metal::min(last, farthest)}}, steps, 1.0F, 0.5F, held, [&](const uint, const float3 sum, const float, const float place, const float width) {
                    const float3 point = sight.origin + sight.direction * place;
                    return unrolled<0, 3>(sum, [&](const int axis, const float3 turned) {
                        const float3 step = own.temperature.edge(uint(axis)) / cells[axis];
                        return turned + width * (refracted(point + step) - refracted(point - step)) * step / (2.0F * metal::length_squared(step));
                    });
                });
        };
        return heat.picture.slot != 0U ? summed() : held;
    });
    const metal::float4x4 placed = transform(camera.camera.view_to_world);
    const float2 turn(metal::dot(bent, placed[0].xyz), metal::dot(bent, placed[1].xyz));
    output.write(float4(turn * metal::rsqrt(1.0F + metal::length_squared(turn / effect_volume_bend_limit(frame.view.refractivity))), 0.0F, 0.0F), position);
}

[[kernel]] void effect_volume_picture(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> behind [[texture(1)]],
    metal::texture2d<float, metal::access::read> light [[texture(2)]],
    metal::texture2d<float, metal::access::read> transmission [[texture(3)]],
    metal::texture2d<float, metal::access::read> deflection [[texture(4)]],
    constant Volume_frame& frame [[buffer(0)]]) {
    constexpr metal::sampler texels(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const float2 pixel = graphics::shading::sample_position(position);
    const auto bent = [&] {
        const float2 found(effect_volume_bent(frame.view.camera.camera.lens, frame.view.backdrop, packed_float2(pixel), packed_float2(deflection.read(position).xy)));
        return present(found) ? found : pixel;
    };
    const float4 seen = metal::is_null_texture(behind) ? float4(0.0F) : behind.sample(texels, metal::is_null_texture(deflection) ? pixel : bent(), metal::level(0.0F));
    const float3 passed = read_or(transmission, position, float4(1.0F)).rgb;
    output.write(float4(metal::fma(seen.rgb, passed, read_or(light, position, float4(0.0F)).rgb), metal::mix(1.0F, seen.a, graphics::shading::channel_mean(passed))), position);
}

[[kernel]] void effect_flame_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant effect_flame_picture& picture [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(flame_drawn(float4(0.0F), graphics::shading::sample_position(position), picture, picture.glow), position);
}
