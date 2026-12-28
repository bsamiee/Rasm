#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/random/sequences.h"
#include "matter.hpp"
#include "scene.h"
#include "shade.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

template <typename Body, typename Shades, typename Cells>
struct Volume_lighting {
    Body volumes;
    constant Volume_frame& frame;
    constant effect_volume_lamp* lamps;
    const device light_mask* masks;
    const device Volume_emitter* emitters;
    const thread Shades& shades;
    const thread Cells& flames;
    const thread Cells& depths;
    Scene_shade scene;
    Ray sight;
    float2 random;

    // --- [SHADOWS]

    auto buried(const float3 point, const float3 toward, const float distance, const bool both) const -> shading::Optical_depths<> {
        const auto depth = [&](const float3 way, const float farthest) { return volumes.depth(point, way, farthest, frame.view.shadow_samples, frame.view.shadow_growth, random.y); };
        return shading::Optical_depths<>{depth(toward, distance), both ? depth(-toward, INFINITY) : float3(0.0F), 1.0F, 1.0F};
    }

    auto stored(const thread Volume_mixture& here, const float3 point, const float3 toward, const uint first) const -> shading::Optical_depths<> {
        constexpr float cells = 2.0F;
        const device Volume_matter& own = volumes.matter[here.densest];
        const metal::texture3d<float> kept = depths[here.densest];
        const float3 spacing = float3(own.size) / float3(kept.get_width(), kept.get_height(), kept.get_depth());
        const uint near = frame.view.near_samples;
        const float reach = near > 0U ? cells * metal::max3(spacing.x, spacing.y, spacing.z) : 0.0F;
        const float3 beyond = own.box.share(point + toward * reach);
        const auto read = [&](const float3 share) { return kept.sample(bounded, share, metal::level(0.0F)); };
        const float ahead = metal::all(beyond >= 0.0F && beyond <= 1.0F) ? read(beyond)[first] : 0.0F;
        const float3 extinction = here.medium.extinction();
        const float3 share = safe_div(extinction, float3(shading::channel_mean(extinction)));
        const float3 searched = near > 0U ? volumes.depth(point, toward, reach, near, 1.0F, random.y) : float3(0.0F);
        return shading::Optical_depths<>{searched + ahead * share, read(own.box.share(point))[first + 1U] * share, 1.0F, 1.0F};
    }

    auto lamp(const uint index) const -> shading::Light {
        const metal_light light = lamps[index].light;
        return {light.mask_count != 0U ? with<&metal_light::masks>(light, masks + (lamps[index].mask - 1U)) : light};
    }

    auto open(const uint index, const float3 point, const float3 toward, const float distance) const -> float {
        const constant effect_volume_lamp& held = lamps[index];
        const float shown = held.shade != 0U ? Depth_shade{metal_depth_view(held.view), shades[held.shade - 1U], held.bias}(point) : 1.0F;
        return shown > 0.0F ? shown * scene.passed(point, toward, distance) : 0.0F;
    }

    auto drawn(const uint index) const -> float2 { return float2(golden_sequence(index, random.x), golden_sequence(index, random.y)); }

    // --- [FLAMES]

    auto flaming(const thread Volume_mixture& here, const shading::Segment<> segment) const -> float3 {
        const auto lit = [&] {
            const float3 point = sight.origin + sight.direction * segment.place;
            const float3 kept = flames[here.densest].sample(bounded, volumes.matter[here.densest].box.share(point), metal::level(0.0F)).rgb;
            const float3 arriving = fold(Steps<effect_volume_most>(frame.volumes), float3(0.0F), [&](const uint index, const float3 held) {
                const Volume_emitter source = emitters[index];
                const float3 offset = float3(source.center) - sight.origin;
                const float nearest = metal::dot(offset, sight.direction);
                const float squared = metal::length_squared(offset - nearest * sight.direction) + metal::max(source.spread, FLT_EPSILON);
                const float reach = metal::sqrt(squared);
                const float before = segment.first - nearest;
                const float angle = metal::precise::atan2(reach * segment.width, metal::fma(before, before + segment.width, squared));
                const float cosine = metal::dot(sight.direction, safe_normalize(float3(source.center) - point));
                return held + float3(source.power) * (angle / (reach * segment.width) * here.phase(cosine));
            });
            return here.medium.scattering * kept * arriving * segment.attenuated();
        };
        return frame.burning != 0U && metal::any(here.medium.scattering > 0.0F) ? lit() : float3(0.0F);
    }

    // --- [ARRIVING]

    auto operator()(const thread Volume_mixture& here, const shading::Segment<> segment) const -> float3 {
        const uint octaves = frame.view.march.octaves;
        const bool kept = frame.view.stored != 0U;
        const auto above = [&](const float3 point, const float3 toward, const float distance) { return kept ? stored(here, point, toward, 2U) : buried(point, toward, distance, true); };
        const float3 sky = shading::dome_scattering(frame.view.sky, float3(frame.view.up), here.phase, sight.origin, sight.direction, above)(here.medium, segment);
        return flaming(here, segment) + fold(Steps<effect_volume_most_lamps>(frame.lamps), sky, [&](const uint index, const float3 held) {
            const auto shadow = [&](const float3 point, const float3 toward, const float distance) {
                const float shown = open(index, point, toward, distance);
                const auto searched = [&] { return kept && index + 1U == frame.distant ? stored(here, point, toward, 0U) : buried(point, toward, distance, octaves > 0U); };
                return with<&shading::Optical_depths<>::visible>(shown > 0.0F ? searched() : shading::Optical_depths<>{float3(0.0F)}, shown);
            };
            return held + shading::in_scattering(lamp(index), here.phase, octaves, sight, drawn(index), shadow)(here.medium, segment);
        });
    }

    auto fluence(const float3 point) const -> float4 {
        const auto passed = [&](const float3 toward, const float distance) { return metal::exp(-buried(point, toward, distance, false).toward); };
        const float3 up(frame.view.up);
        const float3 sky = M_PI_F * 2.0F * (float3(frame.view.sky.above) * passed(up, INFINITY) + float3(frame.view.sky.below) * passed(-up, INFINITY));
        const float3 burning = fold(Steps<effect_volume_most>(frame.burning != 0U ? frame.volumes : 0U), sky, [&](const uint index, const float3 held) {
            const Volume_emitter source = emitters[index];
            const float3 offset = float3(source.center) - point;
            const auto shone = [&] { return float3(source.power) * passed(safe_normalize(offset), metal::length(offset)) / (metal::length_squared(offset) + source.spread); };
            return metal::any(float3(source.power) > 0.0F) ? held + shone() : held;
        });
        return fold(Steps<effect_volume_most_lamps>(frame.lamps), float4(burning, 1.0F), [&](const uint index, const float4 held) {
            const shading::Light_sample found = lamp(index).sample(point, drawn(index));
            const float3 left = found.density > 0.0F ? open(index, point, found.direction, found.distance) * passed(found.direction, found.distance) : float3(0.0F);
            return float4(held.rgb + left * safe_div(found.radiance, float3(found.density)), index + 1U == frame.distant ? shading::channel_mean(left) : held.a);
        });
    }
};

template <typename Body, typename Shades, typename Cells>
Volume_lighting(Body,
    constant Volume_frame&,
    constant effect_volume_lamp*,
    const device light_mask*,
    const device Volume_emitter*,
    const thread Shades&,
    const thread Cells&,
    const thread Cells&,
    Scene_shade,
    Ray,
    float2) -> Volume_lighting<Body, Shades, Cells>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Grids>
static inline auto sampled(const thread Grids& grids) {
    return [&grids](const uint slot, const float3 share) { return grids[slot - 1U].sample(bounded, share, metal::level(0.0F)); };
}

template <typename Volume, typename... Level>
static inline auto volume_extent(const Volume volume, const Level... level) -> uint3 {
    return uint3(volume.get_width(level...), volume.get_height(level...), volume.get_depth(level...));
}

static inline auto pixel_footprint(const metal_camera_parameters camera, const Ray sight, const float2 pixel) -> float2 {
    const Ray beside = world_ray(camera, pixel + float2(1.0F, 0.0F));
    return float2(metal::length(beside.origin - sight.origin), metal::length(beside.direction - sight.direction));
}

template <typename Through>
[[gnu::always_inline]] static inline auto gathered_light(const metal::texture3d<float> emission, const device Volume_box& box, const float3 point, const Through through) -> float3 {
    constexpr float box_variance = 1.0F / 12.0F;
    constexpr uint coarsest_cells = volume_level_cells * volume_level_cells * volume_level_cells;
    const uint coarsest = emission.get_num_mip_levels() - 1U;
    const float3 share = box.share(point);
    const auto own = [&](const int3 cells) { return int3(metal::floor(share * float3(cells))); };
    return fold(Steps<volume_levels>(coarsest + 1U), float3(0.0F), [&](const uint step, const float3 held) {
        const uint level = coarsest - step;
        const int3 cells(volume_extent(emission, level));
        const int3 parents(volume_extent(emission, metal::min(level + 1U, coarsest)));
        const int3 ratio = cells / parents;
        const int3 first = step == 0U ? int3(0) : ratio * (own(parents) - 1);
        const uint3 extent(step == 0U ? cells : 3 * ratio);
        const float3 block(metal::length(box.edge(0U)) / float(cells.x), metal::length(box.edge(1U)) / float(cells.y), metal::length(box.edge(2U)) / float(cells.z));
        return fold(Steps<coarsest_cells>(extent.x * extent.y * extent.z), held, [&](const uint index, const float3 sum) {
            const int3 cell = first + cell_at(index, extent);
            const bool inside = metal::all(cell >= 0 && cell < cells);
            const bool nearer = level > 0U && metal::all(metal::abs(cell - own(cells)) <= 1);
            const float3 light = inside && !nearer ? emission.read(uint3(cell), level).rgb : float3(0.0F);
            const auto arriving = [&] {
                const float3 offset = box.point((float3(cell) + 0.5F) / float3(cells)) - point;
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

[[kernel]] void effect_volume_matter(device Volume_matter* output [[buffer(0)]], constant effect_volume* volumes [[buffer(1)]], constant effect_volume_view& view [[buffer(2)]]) {
    const uint index = grid_index().x;
    const effect_volume held = volumes[index];
    const shading::Medium<> medium = shading::medium_of(held.medium);
    output[index] = Volume_matter{
        .box = Volume_box::of(held.place, float3(held.size), held.form == effect_volume_form_flame ? flame_foot : float3(0.0F)),
        .density = Volume_grid::of(held.density),
        .temperature = Volume_grid::of(held.temperature),
        .burning = Volume_grid::of(held.burning),
        .color = Volume_grid::of(held.color),
        .size = held.size,
        .absorption = packed_float3(medium.absorption),
        .scattering = packed_float3(medium.scattering),
        .emission = packed_float3(medium.emission),
        .tint = held.tint,
        .up = view.up,
        .phase = shading::phase_of(held.medium),
        .form = held.form,
        .amount = held.amount,
        .feather = held.feather,
        .base = held.base,
        .falloff = held.falloff,
        .dyeing = held.dyeing,
        .air = held.air,
        .hottest = held.fire.hottest,
        .flame = held.flame
    };
}

[[kernel]] void effect_volume_noise(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal::array<metal::texture3d<float>, effect_volume_most_grids> grids [[texture(1)]],
    constant effect_volume& volume [[buffer(0)]],
    constant packed_float3& up [[buffer(1)]]) {
    const uint3 cell = grid_index();
    const float3 cells(volume_extent(output));
    const Volume_box box = Volume_box::of(volume.place, float3(volume.size));
    const Volume_grid density = Volume_grid::of(volume.density);
    const float3 point = box.point((float3(cell) + 0.5F) / cells);
    const float3 spacing = float3(volume.size) / cells;
    const float height = metal::max(metal::dot(point, float3(up)) - volume.base, 0.0F);
    const float3 carried = point - float3(volume.drift) - float3(volume.shear) * height;
    const float3 along(volume.along);
    const float3 laid = carried - along * (metal::dot(carried, along) * (1.0F - 1.0F / metal::max(volume.stretch, 1.0F)));
    const float level = noise_sample(volume.noise, float4(laid, volume.turnover), seeded(volume.seed), metal::max3(spacing.x, spacing.y, spacing.z)).value;
    const float variation = volume.variation * (volume.calm > 0.0F ? metal::smoothstep(0.0F, volume.calm, height) : 1.0F);
    const float stored = density.slot != 0U ? metal::max(density.value(point, sampled(grids)), 0.0F) : 1.0F;
    output.write(float4(stored * modulated(level, variation)), cell);
}

// --- [LIGHT_OF_FLAMES]

[[kernel]] void effect_volume_emission(metal::texture3d<float, metal::access::write> output [[texture(0)]],
    metal_table_texture glow [[texture(1)]],
    metal::array<metal::texture3d<float>, volume_stored_grids> grids [[texture(2)]],
    const device Volume_matter* matter [[buffer(0)]],
    constant Volume_cells& part [[buffer(1)]]) {
    constexpr uint across = 3U;
    const uint3 cell = grid_index();
    const float3 cells(volume_extent(output));
    const Volumes volumes{matter, part.volume + 1U, glow, float2(0.0F), sampled(grids)};
    const device Volume_box& box = matter[part.volume].box;
    const float3 way = box.edge(2U) / cells.z;
    const float width = metal::length(way) / float(across);
    const float3 mean = fold(Steps<across * across * across>(), float3(0.0F), [&](const uint tap, const float3 held) {
        const float3 place((float(tap % across) + 0.5F) / float(across), (float(tap / across % across) + 0.5F) / float(across), 0.0F);
        const Ray sight{box.point((float3(cell) + place) / cells), safe_normalize(way)};
        const float first = width * float(tap / (across * across));
        return held + volumes.between(part.volume, sight, first, width, first + 0.5F * width).emission;
    }) / float(across * across * across);
    output.write(float4(mean, 1.0F), cell);
}

[[kernel]] void effect_volume_emission_level(metal::texture3d<float, metal::access::write> output [[texture(0)]], metal::texture3d<float, metal::access::read> finer [[texture(1)]]) {
    const uint3 cell = grid_index();
    const uint3 ratio = volume_extent(finer) / volume_extent(output);
    const Steps<8U> taps(ratio.x * ratio.y * ratio.z);
    output.write(fold(taps, float4(0.0F), [&](const uint tap, const float4 held) { return held + finer.read(cell * ratio + uint3(cell_at(tap, ratio))); }) / float(taps.count), cell);
}

[[kernel]] void effect_volume_emitter(
    device Volume_emitter* output [[buffer(0)]], metal::array<metal::texture3d<float>, effect_volume_most> emissions [[texture(0)]], const device Volume_matter* matter [[buffer(1)]]) {
    struct Moments {
        float3 power;
        float3 place;
        float weight;
        float squared;
    };

    constexpr uint most = volume_level_cells * volume_level_cells * volume_level_cells;
    const uint index = grid_index().x;
    const metal::texture3d<float> emission = emissions[index];
    const auto measured = [&] {
        const device Volume_box& box = matter[index].box;
        const uint level = emission.get_num_mip_levels() - 1U;
        const uint3 cells = volume_extent(emission, level);
        const float3 middle = box.point(float3(0.5F));
        const float3 block(metal::length(box.edge(0U)) / float(cells.x), metal::length(box.edge(1U)) / float(cells.y), metal::length(box.edge(2U)) / float(cells.z));
        const Moments sum = fold(Steps<most>(cells.x * cells.y * cells.z), Moments{}, [&](const uint at, const Moments held) {
            const uint3 cell(cell_at(at, cells));
            const float3 light = emission.read(cell, level).rgb;
            const float weight = shading::channel_mean(light);
            const float3 place = box.point((float3(cell) + 0.5F) / float3(cells)) - middle;
            return Moments{held.power + light, held.place + weight * place, held.weight + weight, held.squared + weight * metal::length_squared(place)};
        });
        const float3 center = safe_div(sum.place, float3(sum.weight));
        const float spread = metal::max(safe_div(sum.squared, sum.weight) - metal::length_squared(center), 0.0F) + metal::length_squared(block) / 12.0F;
        return Volume_emitter{packed_float3(sum.power * (block.x * block.y * block.z)), spread, packed_float3(middle + center), 0.0F};
    };
    output[index] = metal::is_null_texture(emission) ? Volume_emitter{packed_float3(0.0F), 1.0F, packed_float3(0.0F), 0.0F} : measured();
}

[[kernel]] void effect_volume_illumination(metal::texture3d<float, metal::access::write> flames [[texture(0)]],
    metal::texture3d<float, metal::access::write> depths [[texture(1)]],
    metal_table_texture glow [[texture(2)]],
    metal::array<metal::texture3d<float>, volume_stored_grids> grids [[texture(3)]],
    metal::array<metal::texture3d<float>, effect_volume_most> emissions [[texture(3 + volume_stored_grids)]],
    const device Volume_matter* matter [[buffer(0)]],
    const device Volume_emitter* emitters [[buffer(1)]],
    constant Volume_frame& frame [[buffer(2)]],
    constant Volume_cells& part [[buffer(3)]]) {
    constexpr uint fewest = 8U;
    constexpr float middle = 0.5F;
    const uint3 cell = grid_index();
    const Volumes volumes{matter, frame.volumes, glow, float2(0.0F), sampled(grids)};
    const float3 point = matter[part.volume].box.point((float3(cell) + 0.5F) / float3(part.cells[0], part.cells[1], part.cells[2]));
    const auto depth = [&](const float3 toward) { return shading::channel_mean(volumes.depth(point, toward, INFINITY, frame.view.shadow_samples, frame.view.shadow_growth, middle)); };
    const float3 up(frame.view.up);
    const float3 sun(frame.sun);
    const float2 sky(depth(up), depth(-up));
    const auto lit = [&] {
        const Volume_mixture here = volumes.standing(point);
        const auto diffusion = shading::diffusion_of(here.medium, here.phase.asymmetry());
        const auto through = [&](const float3 toward, const float distance) {
            const float3 taken = volumes.depth(point, toward, distance, metal::min(frame.view.shadow_samples, fewest), 1.0F, middle);
            return metal::exp(-taken) + diffusion.redirected * shading::point_glow(diffusion, shading::Optical_depths<>{taken, float3(metal::min(sky.x, sky.y)), 1.0F, 1.0F});
        };
        const metal::float2x3 light = fold(Steps<effect_volume_most>(frame.volumes), metal::float2x3(0.0F), [&](const uint index, const metal::float2x3 held) {
            const Volume_emitter source = emitters[index];
            const auto added = [&] {
                const float3 open = float3(source.power) / (metal::distance_squared(float3(source.center), point) + source.spread);
                return held + metal::float2x3(gathered_light(emissions[index], matter[index].box, point, through), open);
            };
            return metal::is_null_texture(emissions[index]) ? held : added();
        });
        return safe_div(light[0], light[1]);
    };
    metal::is_null_texture(flames) ? void() : flames.write(float4(lit(), 1.0F), cell);
    metal::is_null_texture(depths) ? void() : depths.write(float4(depth(sun), depth(-sun), sky), cell);
}

// --- [PICTURES]

[[kernel]] void effect_volume_light(metal::texture2d<float, metal::access::write> light [[texture(0)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture2d<float, metal::access::read> surfaces [[texture(2)]],
    metal_table_texture glow [[texture(3)]],
    metal::array<metal::texture2d<float, metal::access::read>, effect_volume_most_shades> shades [[texture(4)]],
    metal::array<metal::texture3d<float>, volume_stored_grids> grids [[texture(4 + effect_volume_most_shades)]],
    metal::array<metal::texture3d<float>, effect_volume_most> flames [[texture(4 + effect_volume_most_shades + volume_stored_grids)]],
    metal::array<metal::texture3d<float>, effect_volume_most> depths [[texture(4 + effect_volume_most_shades + volume_stored_grids + effect_volume_most)]],
    const device Volume_matter* matter [[buffer(0)]],
    const device Volume_emitter* emitters [[buffer(1)]],
    constant Volume_frame& frame [[buffer(2)]],
    constant effect_volume_lamp* lamps [[buffer(3)]],
    const device light_mask* masks [[buffer(4)]]) {
    const uint2 position = grid_position();
    const metal_depth_view camera = frame.view.camera;
    const float2 pixel = shading::sample_position(position) - float2(camera.jitter);
    const Ray sight = world_ray(camera.camera, pixel);
    const auto sequence = sample_sequence(position, frame.view.frame, seeded(frame.view.seed));
    const float2 draws = sequence(0U).square;
    const Volumes volumes{matter, frame.volumes, glow, pixel_footprint(camera.camera, sight, pixel), sampled(grids)};
    const Volume_spans spans = volumes.spans(sight, metal::min(shading::surface_distance(camera, sight, surfaces, position), frame.froxels.reach));
    const Scene_shade scene{camera, frame.view.contact, frame.view.contact_reach, surfaces, {}, position, draws.y};
    const Volume_lighting source{volumes, frame, lamps, masks, emitters, shades, flames, depths, scene, sight, sequence(0U, 1U).square};
    const auto march = shading::reaching(metal_march_parameters(frame.view.march), float3(volumes.slowest()));
    const auto mixture = [&](const float first, const float width, const float place) { return volumes.mixed(spans, sight, first, width, place); };
    const shading::Transported<> seen = marched_through<metal_march_most_samples + 2 * effect_volume_most>(shading::Traversal<>{}, spans, march.samples, march, draws, mixture, source).light;
    light.write(float4(seen.radiance, seen.moments.x), position);
    transmission.write(float4(seen.transmission, seen.moments.y), position);
}

[[kernel]] void effect_volume_froxels(metal::texture3d<float, metal::access::write> light [[texture(0)]],
    metal::texture3d<float, metal::access::write> transmission [[texture(1)]],
    metal::texture3d<float, metal::access::write> fluence [[texture(2)]],
    metal_table_texture glow [[texture(3)]],
    metal::array<metal::texture2d<float, metal::access::read>, effect_volume_most_shades> shades [[texture(4)]],
    metal::array<metal::texture3d<float>, volume_stored_grids> grids [[texture(4 + effect_volume_most_shades)]],
    metal::array<metal::texture3d<float>, effect_volume_most> flames [[texture(4 + effect_volume_most_shades + volume_stored_grids)]],
    metal::array<metal::texture3d<float>, effect_volume_most> depths [[texture(4 + effect_volume_most_shades + volume_stored_grids + effect_volume_most)]],
    const device Volume_matter* matter [[buffer(0)]],
    const device Volume_emitter* emitters [[buffer(1)]],
    constant Volume_frame& frame [[buffer(2)]],
    constant effect_volume_lamp* lamps [[buffer(3)]],
    const device light_mask* masks [[buffer(4)]]) {
    const uint2 column = grid_position();
    const uint3 slices = volume_extent(light);
    const metal_depth_view camera = frame.view.camera;
    const float2 pixel = shading::sample_position(column) * extent_of(camera.camera.lens) / float2(slices.xy);
    const Ray sight = world_ray(camera.camera, pixel);
    const auto sequence = sample_sequence(column, frame.view.frame, seeded(frame.view.seed));
    const float2 draws = sequence(0U).square;
    const Volumes volumes{matter, frame.volumes, glow, pixel_footprint(camera.camera, sight, pixel), sampled(grids)};
    const Volume_spans spans = volumes.spans(sight, frame.froxels.reach);
    const Scene_shade scene{camera, frame.view.contact, 0.0F, {}, {}, column, draws.y};
    const Volume_lighting source{volumes, frame, lamps, masks, emitters, shades, flames, depths, scene, sight, sequence(0U, 1U).square};
    const metal_march_parameters march{metal::max(frame.view.march.samples / slices.z, 1U), frame.view.march.octaves, 1.0F, -1.0F};
    const auto mixture = [&](const float first, const float width, const float place) { return volumes.mixed(spans, sight, first, width, place); };
    const auto edge = [&](const uint slice) { return frame.froxels.reach * shading::step_edge(float(slice) / float(slices.z), frame.froxels.growth); };
    fold(Steps<effect_volume_most_slices>(slices.z), shading::Traversal<>{}, [&](const uint slice, const shading::Traversal<> held) {
        const uint3 at(column, slice);
        const float to = edge(slice + 1U);
        const auto passed = marched_through<metal_march_most_samples + 2 * effect_volume_most>(held, spans.within(edge(slice), to), march.samples, march, draws, mixture, source);
        light.write(float4(passed.light.radiance, passed.light.moments.x), at);
        transmission.write(float4(passed.light.transmission, passed.light.moments.y), at);
        metal::is_null_texture(fluence) ? void() : fluence.write(source.fluence(sight.origin + sight.direction * to), at);
        return passed;
    });
}

[[kernel]] void effect_volume_deflection(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> surfaces [[texture(1)]],
    metal::array<metal::texture3d<float>, volume_stored_grids> grids [[texture(2)]],
    const device Volume_matter* matter [[buffer(0)]],
    constant Volume_frame& frame [[buffer(1)]]) {
    const uint2 position = grid_position();
    const metal_depth_view camera = frame.view.camera;
    const Ray sight = world_ray(camera.camera, shading::sample_position(position) - float2(camera.jitter));
    const float farthest = metal::min(shading::surface_distance(camera, sight, surfaces, position), frame.froxels.reach);
    const auto read = sampled(grids);
    const float3 bent = fold(Steps<effect_volume_most>(frame.volumes), float3(0.0F), [&](const uint index, const float3 held) {
        const device Volume_matter& own = matter[index];
        const auto [first, last] = own.box.crossed(sight);
        const auto summed = [&] {
            const float3 cells(volume_extent(grids[own.temperature.slot - 1U]));
            const auto refracted = [&](const float3 point) { return frame.view.refractivity * own.air / metal::max(own.temperature.value(point, read), own.air); };
            const Steps<metal_march_most_samples> steps(frame.view.march.samples);
            return shading::marched(
                shading::Ray_path{{first, metal::min(last, farthest)}}, steps, 1.0F, 0.5F, held, [&](const uint, const float3 sum, const float, const float place, const float width) {
                    const float3 point = sight.origin + sight.direction * place;
                    return unrolled<0, 3>(sum, [&](const int axis, const float3 turned) {
                        const float3 step = own.temperature.box.edge(uint(axis)) / cells[axis];
                        return turned + width * (refracted(point + step) - refracted(point - step)) * step / (2.0F * metal::length_squared(step));
                    });
                });
        };
        return own.temperature.slot != 0U ? summed() : held;
    });
    const metal::float4x4 placed = transform(camera.camera.view_to_world);
    output.write(float4(metal::dot(bent, placed[0].xyz), metal::dot(bent, placed[1].xyz), 0.0F, 0.0F), position);
}

[[kernel]] void effect_volume_picture(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> behind [[texture(1)]],
    metal::texture2d<float, metal::access::read> light [[texture(2)]],
    metal::texture2d<float, metal::access::read> transmission [[texture(3)]],
    metal::texture2d<float, metal::access::read> deflection [[texture(4)]],
    constant Volume_frame& frame [[buffer(0)]]) {
    constexpr metal::sampler texels(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const float2 pixel = shading::sample_position(position);
    const metal_camera_parameters camera = frame.view.camera.camera;
    const auto bent = [&] {
        const metal::float4x4 placed = transform(camera.view_to_world);
        const float2 turn = deflection.read(position).xy;
        const float3 strayed = turn.x * placed[0].xyz + turn.y * placed[1].xyz;
        const Ray sight = world_ray(camera, pixel);
        const float2 found = camera.lens.kind == metal_projection_code_orthographic ? camera_pixel(camera, float4(sight.origin + sight.direction + frame.view.backdrop * strayed, 1.0F)).point
                                                                                    : distant(camera, sight.direction + strayed).point;
        return present(found) ? found : pixel;
    };
    const float4 seen = metal::is_null_texture(behind) ? float4(0.0F) : behind.sample(texels, metal::is_null_texture(deflection) ? pixel : bent(), metal::level(0.0F));
    const float3 passed = transmission.read(position).rgb;
    output.write(float4(metal::fma(seen.rgb, passed, light.read(position).rgb), metal::mix(1.0F, seen.a, shading::channel_mean(passed))), position);
}
