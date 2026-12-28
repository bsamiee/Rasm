#include "container.h"
#include "curtain.h"
#include "exposure.h"
#include "flat.h"
#include "fronts.h"
#include "genie.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "melt.h"
#include "morph.h"
#include "page.h"
#include "panels.h"
#include "pictures.h"
#include "prisms.h"
#include "sand.h"
#include "scene.h"
#include "shatter.h"
#include "wipe.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool filtering [[function_constant(0)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Prism_exposure {
    enum Sampling : uint { least_taps = effect_transition_prisms::least_taps, visits = effect_transition_prisms::visits, slabs = effect_transition_prisms::slabs };

    const effect_transition_scene& scene;
    const effect_transition_prisms& settings;
    metal::texture2d<float> delays;
    Worker worker;

    [[gnu::always_inline]] auto gathered(const Exposures<Prism_exposure> shots, const Picture_pair pictures) const -> metal::float2x4 {
        constexpr uint lanes = effect_transition_limit_lanes;
        constexpr uint full = (Exposures<Prism_exposure>::most_samples + lanes - 1U) / lanes;
        constexpr uint rounds = full > uint(Exposures<Prism_exposure>::most_channels) ? full : uint(Exposures<Prism_exposure>::most_channels);
        const Prism_form form = Prism_form::of(scene, settings, shots.at);
        const auto delay = [&](const float2 cell, const float2) { return delays.read(form.indices(uint2(cell))).x; };
        const auto exposed_sample = [&](const uint index, const metal::float2x4 prior)
                                        __attribute__((always_inline)) { return prior + shots.weighed(index, prisms_drawn(scene, settings, form, shots(index), pictures, delay)); };
        const metal::float2x4 sum = fold_share<rounds>(shots.count(), worker, metal::float2x4(0.0F), exposed_sample);
        const auto reduced = [&](const float4 value) {
            const auto paired = [](const uint shift, const float4 held) { return held + metal::simd_shuffle_xor(held, ushort(1U << shift)); };
            return worker.lanes == lanes ? metal::simd_sum(value) : fold(Steps<metal::numeric_limits<uint>::digits>(sequence_depth(worker.lanes)), value, paired);
        };
        return metal::float2x4(reduced(sum[0]), reduced(sum[1]));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto exposed(const effect_transition_scene&, const Prism_exposure& prisms, const Exposures<Prism_exposure> shots, const Picture_pair pictures) -> metal::float2x4 {
    return prisms.gathered(shots, pictures);
}

static inline auto software() -> bool { return is_function_constant_defined(filtering) && filtering; }

template <typename Geometry>
static inline auto written(const Transition_textures textures, const effect_transition_scene& scene, const Geometry& geometry) -> void {
    const uint2 pixel = grid_position();
    textures.output.write(textures.sampled(pixel, scene, geometry, textures.pictures(scene, software())), pixel);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_transition_flat(const Transition_textures textures, const device effect_transition_scene& scene [[buffer(0)]]) { written(textures, scene, scene); }

[[kernel]] void effect_transition_arrival(const Transition_textures textures, const device effect_transition_scene& scene [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Transition_location at = textures.location(pixel, scene);
    const Picture_pair pictures = textures.pictures(scene, software());
    const Fronts fronts = fronts_at(scene, at, pictures);
    const float2 share = scene.front_count > 0U ? float2(fronts.start, fronts.hold) / metal::max(fronts.whole, 1.0F) : float2(0.0F, scene.timing.stagger);
    const float piece = Wipe_field<Picture_pair>::of(scene.wipe, scene.frame.seed, at, pictures).named(at);
    textures.output.write(float4(share.x + share.y * metal::dot(fronts.arrivals, float4(1.0F / 4.0F)), fronts.slope * share.y / at.step().y, piece), pixel);
}

template <typename Geometry>
[[kernel]] void effect_transition_sheet(const Transition_textures textures, const device effect_transition_scene& scene [[buffer(0)]], const device Geometry& geometry [[buffer(1)]]) {
    written(textures, scene, geometry);
}

[[kernel]] void effect_prism_delays(const Transition_textures textures, const device effect_transition_scene& scene [[buffer(0)]], const device effect_transition_prisms& settings [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const Transition_location at = located(scene, {float2(0.5F), settings.extent});
    const Picture_pair pictures = textures.pictures(scene, software(), at.extent);
    textures.output.write(float4(prism_delay(scene, settings, at, pixel, pictures)), pixel);
}

[[kernel, required_threads_per_threadgroup(effect_transition_limit_lanes, 1U, 1U)]] void effect_prism_picture(const Transition_textures textures,
    const device effect_transition_scene& scene [[buffer(0)]],
    const device effect_transition_prisms& settings [[buffer(1)]],
    const metal::texture2d<float> delays [[texture(9)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint width = 1U << sequence_depth(metal::min(metal::max(scene.frame.taps, uint(effect_transition_prisms::least_taps)), uint(effect_transition_limit_lanes)));
    const uint2 first = grid_group(group, uint2(effect_transition_limit_lanes, 1U)) * uint2(uint(effect_transition_limit_lanes) / width, 1U);
    const uint2 pixel = first + uint2(lane / width, 0U);
    const auto draw = [&] {
        const Prism_exposure prism{scene, settings, delays, {lane % width, width}};
        const float4 color = textures.sampled(pixel, scene, prism, textures.pictures(scene, software()));
        return prism.worker.lane == 0U ? textures.output.write(color, pixel) : void();
    };
    pixel.x < textures.output.get_width() ? draw() : void();
}

[[kernel, required_threads_per_threadgroup(Shard_tile_masks::bits, 1U, 1U)]] void effect_shatter_picture(const Transition_textures textures,
    const device effect_transition_shard* const shards [[buffer(0)]],
    const device effect_transition_shard_pose* const poses [[buffer(1)]],
    const device uint* const tiles [[buffer(2)]],
    const device effect_transition_shard_geometry* const geometry [[buffer(3)]],
    const device effect_transition_scene& scene [[buffer(4)]],
    const device effect_transition_shatter& settings [[buffer(5)]],
    threadgroup effect_transition_shard_layer* const layers [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint2 pixel = grid_group(group, uint2(Shard_tile_masks::bits, 1U));
    const Shatter_transition pane{scene, settings, shards, poses, tiles, geometry, layers, lane};
    const float4 color = textures.sampled(pixel, scene, pane, textures.pictures(scene, software()));
    metal::simd_is_first() ? textures.output.write(color, pixel) : void();
}

[[kernel]] void effect_sand_picture(const Transition_textures textures,
    const device uint* const grains [[buffer(0)]],
    const device effect_transition_scene& scene [[buffer(1)]],
    const device effect_transition_sand& settings [[buffer(2)]]) {
    written(textures, scene, Sand_transition{scene, settings, grains});
}

[[kernel]] void effect_sand_clear(device uint* const grains [[buffer(0)]], const uint index [[thread_position_in_grid]]) { grains[index] = UINT_MAX; }

[[kernel]] void effect_sand_scatter(const Transition_textures textures,
    device metal::atomic_uint* const grains [[buffer(0)]],
    const device effect_transition_scene& scene [[buffer(1)]],
    const device effect_transition_sand& settings [[buffer(2)]],
    const uint2 cell [[thread_position_in_grid]]) {
    constexpr uint widest = effect_transition_limit_grain;
    const float2 extent = textures.extent();
    const Picture_pair pictures = textures.pictures(scene, software());
    const auto field = Sand_emission<Picture_pair>::of(scene, settings, extent, pictures);
    const Grain grain = field.grain(cell);
    const int2 first = int2(metal::ceil(grain.place - 0.5F * field.width - 0.5F));
    const uint span = Steps<widest>(metal::ceil(field.width)).count;
    each(Steps<widest * widest>(grain.flying ? span * span : 0U), [&](const uint index) {
        const int2 pixel = first + int2(uint2(index % span, index / span));
        const bool covered = span < 3U || metal::distance_squared(float2(pixel) + 0.5F, grain.place) <= 0.25F * field.width * field.width;
        const bool inside = metal::all(pixel >= 0) && metal::all(pixel < int2(extent));
        const auto claimed = [&] { metal::atomic_fetch_min_explicit(&grains[uint(pixel.y) * uint(extent.x) + uint(pixel.x)], field.key(cell, grain.draw.w), metal::memory_order_relaxed); };
        return covered && inside ? claimed() : void();
    });
}

INSTANTIATE("effect_transition_panels", kernel, effect_transition_sheet, effect_transition_panels);
INSTANTIATE("effect_transition_page", kernel, effect_transition_sheet, effect_transition_page);
INSTANTIATE("effect_transition_curtain", kernel, effect_transition_sheet, effect_transition_curtain);
INSTANTIATE("effect_transition_melt", kernel, effect_transition_sheet, effect_transition_melt);
INSTANTIATE("effect_transition_genie", kernel, effect_transition_sheet, effect_transition_genie);
INSTANTIATE("effect_transition_container", kernel, effect_transition_sheet, effect_transition_container);
INSTANTIATE("effect_transition_morph", kernel, effect_transition_sheet, effect_transition_morph);
