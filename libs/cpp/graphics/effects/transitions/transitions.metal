#include "graphics/effects/image_pair.h"
#include "graphics/effects/transitions.h"
#include "graphics/effects/transitions/cloth.h"
#include "graphics/effects/transitions/fracture.h"
#include "graphics/effects/transitions/melt.h"
#include "graphics/effects/transitions/motion.h"
#include "graphics/effects/transitions/orders.h"
#include "graphics/effects/transitions/planes.h"
#include "graphics/effects/transitions/sand.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/numerics/reduction.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool filtering [[function_constant(0)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Prism_exposure {
    enum Sampling : uint { least_taps = shader_prism_transition::least_taps, visits = shader_prism_transition::visits, slabs = shader_prism_transition::slabs };

    const shader_prism_transition& settings;
    Worker worker;

    template <typename Shots>
    [[gnu::always_inline]] auto exposed(const Shots shots, const Picture_pair pictures) const -> metal::float2x4 {
        constexpr uint lanes = shader_transition_lanes;
        constexpr uint full = (Shots::most_samples + lanes - 1U) / lanes;
        constexpr uint rounds = full > uint(Shots::most_channels) ? full : uint(Shots::most_channels);
        const Prism_form form = Prism_form::of(settings, shots.at);
        const auto delay = [&](const float2 cell, const float2) { return pictures.field.image.read(form.indices(uint2(cell))).x; };
        const auto exposed_sample = [&](const uint index, const metal::float2x4 prior)
                                        __attribute__((always_inline)) { return prior + shots.weighed(index, prisms_drawn(settings, form, shots(index), pictures, delay)); };
        const metal::float2x4 sum = fold_share<rounds>(shots.count(), worker, metal::float2x4(0.0F), exposed_sample);
        const auto reduced = [&](const float4 value) {
            const auto paired = [](const uint shift, const float4 held) { return held + metal::simd_shuffle_xor(held, ushort(1U << shift)); };
            return worker.lanes == lanes ? metal::simd_sum(value) : fold(Steps<metal::numeric_limits<uint>::digits>(sequence_depth(worker.lanes)), value, paired);
        };
        return metal::float2x4(reduced(sum[0]), reduced(sum[1]));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto software() -> bool { return is_function_constant_defined(filtering) && filtering; }

template <typename Transition>
static inline auto written(const Transition_textures textures, const shader_transition_frame& frame, const Transition& transition) -> void {
    const uint2 pixel = grid_position();
    textures.output.write(textures.sampled(pixel, frame, transition, textures.pictures(frame, software())), pixel);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Transition>
[[kernel]] void transition(const Transition_textures textures, const device Transition& settings [[buffer(0)]]) {
    written(textures, settings.frame, settings);
}

[[kernel]] void transition_prism_delays(const Transition_textures textures, const device shader_prism_transition& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Transition_location at{float2(0.5F), settings.extent};
    const Picture_pair pictures = textures.pictures(settings.frame, software(), at.extent);
    textures.output.write(float4(prism_delay(settings, at, pixel, pictures)), pixel);
}

[[kernel, required_threads_per_threadgroup(shader_transition_lanes, 1U, 1U)]] void transition_prism(const Transition_textures textures,
    const device shader_prism_transition& settings [[buffer(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint width = 1U << sequence_depth(metal::min(metal::max(settings.frame.taps, uint(shader_prism_samples)), uint(shader_transition_lanes)));
    const uint2 first = grid_group(group, uint2(shader_transition_lanes, 1U)) * uint2(uint(shader_transition_lanes) / width, 1U);
    const uint2 pixel = first + uint2(lane / width, 0U);
    const auto draw = [&] {
        const Prism_exposure prism{settings, {lane % width, width}};
        const float4 color = textures.sampled(pixel, settings.frame, prism, textures.pictures(settings.frame, software()));
        return prism.worker.lane == 0U ? textures.output.write(color, pixel) : void();
    };
    pixel.x < textures.output.get_width() ? draw() : void();
}

[[kernel, required_threads_per_threadgroup(Shard_tile_masks::bits, 1U, 1U)]] void transition_shatter(const Transition_textures textures,
    const device shader_shatter_transition& settings [[buffer(0)]],
    const device shader_shard* const shards [[buffer(1)]],
    const device shader_shard_pose* const poses [[buffer(2)]],
    const device uint* const tiles [[buffer(3)]],
    const device shader_shard_geometry* const geometry [[buffer(4)]],
    threadgroup shader_shard_layer* const layers [[threadgroup(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]]) {
    const uint2 pixel = grid_group(group, uint2(Shard_tile_masks::bits, 1U));
    const Shatter_transition pane{settings, shards, poses, tiles, geometry, layers, lane};
    const float4 color = textures.sampled(pixel, settings.frame, pane, textures.pictures(settings.frame, software()));
    metal::simd_is_first() ? textures.output.write(color, pixel) : void();
}

[[kernel]] void transition_sand(const Transition_textures textures, const device shader_sand_transition& settings [[buffer(0)]], const device uint* const grains [[buffer(1)]]) {
    written(textures, settings.frame, Sand_transition{settings, grains});
}

[[kernel]] void sand_clear(device uint* const grains [[buffer(1)]], const uint index [[thread_position_in_grid]]) { grains[index] = UINT_MAX; }

[[kernel]] void sand_scatter(const Transition_textures textures,
    const device shader_sand_transition& settings [[buffer(0)]],
    device metal::atomic_uint* const grains [[buffer(1)]],
    const uint2 cell [[thread_position_in_grid]]) {
    constexpr uint widest = 64U;
    const float2 extent = textures.extent();
    const Picture_pair pictures = textures.pictures(settings.frame, software());
    const auto field = Sand_emission<Picture_pair>::of(settings, extent, pictures);
    const Grain grain = field.grain(cell);
    const int2 first = int2(metal::ceil(grain.place - 0.5F * settings.grain - 0.5F));
    const uint span = Steps<widest>(metal::ceil(settings.grain)).count;
    each(Steps<widest * widest>(grain.flying ? span * span : 0U), [&](const uint index) {
        const int2 pixel = first + int2(uint2(index % span, index / span));
        const bool covered = span < 3U || metal::distance_squared(float2(pixel) + 0.5F, grain.place) <= 0.25F * settings.grain * settings.grain;
        const bool inside = metal::all(pixel >= 0) && metal::all(pixel < int2(extent));
        const auto claimed = [&] { metal::atomic_fetch_min_explicit(&grains[uint(pixel.y) * uint(extent.x) + uint(pixel.x)], field.key(cell, grain.draw.w), metal::memory_order_relaxed); };
        return covered && inside ? claimed() : void();
    });
}

INSTANTIATE_KERNEL("transition_order", transition, shader_order_transition);
INSTANTIATE_KERNEL("transition_camera", transition, shader_camera_transition);
INSTANTIATE_KERNEL("transition_container", transition, shader_container_transition);
INSTANTIATE_KERNEL("transition_genie", transition, shader_genie_transition);
INSTANTIATE_KERNEL("transition_morph", transition, shader_morph_transition);
INSTANTIATE_KERNEL("transition_parallax", transition, shader_parallax_transition);
INSTANTIATE_KERNEL("transition_panel", transition, shader_panel_transition);
INSTANTIATE_KERNEL("transition_page", transition, shader_page_transition);
INSTANTIATE_KERNEL("transition_cloth", transition, shader_cloth_transition);
INSTANTIATE_KERNEL("transition_melt", transition, shader_melt_transition);
