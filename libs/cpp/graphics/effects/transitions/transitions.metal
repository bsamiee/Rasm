#include "graphics/effects/image_pair.h"
#include "graphics/effects/transitions.h"
#include "graphics/effects/transitions/cloth.h"
#include "graphics/effects/transitions/matter.h"
#include "graphics/effects/transitions/motion.h"
#include "graphics/effects/transitions/orders.h"
#include "graphics/effects/transitions/planes.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool filtering [[function_constant(0)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto software() -> bool { return is_function_constant_defined(filtering) && filtering; }

template <typename Transition>
static inline auto written(const Transition_textures textures, const shader_transition_frame& frame, const Transition& transition) -> void {
    textures.written(grid_position(), frame, transition, textures.pictures(frame, software()));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Transition>
[[kernel]] void transition(const Transition_textures textures, const device Transition& settings [[buffer(0)]]) {
    written(textures, settings.frame, settings);
}

[[kernel]] void transition_shatter(const Transition_textures textures,
    const device shader_shatter_transition& settings [[buffer(0)]],
    const device shader_shard* const shards [[buffer(1)]],
    const device shader_shard_pose* const poses [[buffer(2)]],
    const device uint* const tiles [[buffer(3)]]) {
    written(textures, settings.frame, Shattered{settings, shards, poses, tiles});
}

[[kernel]] void transition_sand(const Transition_textures textures, const device shader_sand_transition& settings [[buffer(0)]], const device uint* const grains [[buffer(1)]]) {
    written(textures, settings.frame, Sanded{settings, grains});
}

[[kernel]] void sand_clear(device uint* const grains [[buffer(1)]], const uint index [[thread_position_in_grid]]) { grains[index] = UINT_MAX; }

[[kernel]] void sand_scatter(const Transition_textures textures,
    const device shader_sand_transition& settings [[buffer(0)]],
    device metal::atomic_uint* const grains [[buffer(1)]],
    const uint2 cell [[thread_position_in_grid]]) {
    constexpr uint widest = 64U;
    const float2 extent = textures.extent();
    const Picture_pair pictures = textures.pictures(settings.frame, software());
    const auto field = Grain_field<Picture_pair>::of(settings, extent, pictures);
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
INSTANTIATE_KERNEL("transition_prism", transition, shader_prism_transition);
INSTANTIATE_KERNEL("transition_panel", transition, shader_panel_transition);
INSTANTIATE_KERNEL("transition_page", transition, shader_page_transition);
INSTANTIATE_KERNEL("transition_cloth", transition, shader_cloth_transition);
INSTANTIATE_KERNEL("transition_melt", transition, shader_melt_transition);
