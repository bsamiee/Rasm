#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/image_pair.h"
#include "graphics/effects/transition_folds.h"
#include "graphics/effects/transition_motion.h"
#include "graphics/effects/transition_wipes.h"
#include "graphics/effects/transitions.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Value_grid {
    const device float* values;
    uint count;
    uint2 extent;

    auto get_width() const -> uint { return extent.x; }

    auto get_height() const -> uint { return extent.y; }

    auto read(const uint2 at) const -> float4 {
        const uint index = (at.y * extent.x + at.x) * 2U;
        return index + 1U < count ? float4(values[index], values[index + 1U], 0.0F, 1.0F) : float4(0.0F);
    }
};

struct Cleared_image {
    metal::texture2d<half> mask;

    auto get_width() const -> uint { return 0U; }

    auto get_height() const -> uint { return 0U; }

    auto sample(const metal::sampler, const float2) const -> half4 { return half4(0.0H); }
};

static inline auto mask_of(const Cleared_image image) -> metal::texture2d<half> { return image.mask; }

template <typename Image>
static inline auto mask_of(const Image) -> metal::texture2d<half> {
    return {};
}

template <typename Image = Cleared_image>
struct Layer_sources {
    float4 bounds;
    SwiftUI::Layer layer;
    Value_grid grid;
    metal_pixel_encoding pixels;
    bool arrives;
    Image destination;

    auto picture(const float2 uv) const -> half4 { return layer.sample(metal::fma(metal::saturate(uv), bounds.zw, bounds.xy)); }

    auto from(const float2 uv) const -> float4 { return arrives ? float4(0.0F) : display_decoded(float4(picture(uv)), pixels); }

    auto coverage(const shader_coverage mask, const float2 uv) const -> float {
        return covered(mask, {bounds, metal::fma(uv, bounds.zw, bounds.xy), 1.0F, pixels.encoding, mask_of(destination)}, [&] { return picture(uv); });
    }

    auto arriving(const float2 uv) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return arrives ? float4(picture(uv)) : float4(destination.sample(linear, uv));
    }

    auto to(const float2 uv) const -> float4 { return display_decoded(arriving(uv), pixels); }

    auto field(const float2 uv) const -> float4 { return grid.count != 0U ? bilinear(grid, uv * float2(grid.extent), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp) : float4(0.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Transition, typename Image>
static inline auto paired_layer(const float2 position, const Transition transition, const float progress, const Layer_sources<Image> sources) -> half4 {
    const float4 bounds = sources.bounds;
    const float2 extent = metal::max(bounds.zw, 1e-4F);
    const float2 uv = (position - bounds.xy) / extent;
    const auto applied = [&]() {
        const float2 second = float2(sources.destination.get_width(), sources.destination.get_height());
        const Pair_location location{uv, extent, sources.arrives ? float2(0.0F) : bounds.zw, sources.arrives ? bounds.zw : second};
        return display_encoded(paired(transition, location, progress, sources), sources.pixels);
    };
    const auto endpoint = [&](const bool incoming) {
        return incoming == sources.arrives ? float4(sources.layer.sample(position)) : sources.arrives ? float4(0.0F) : sources.arriving(uv);
    };
    return metal::all(uv == metal::saturate(uv)) ? half4(pair_transition(progress, endpoint, applied)) : half4(0.0H);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Transition, typename Target = Cleared_image, typename... Image>
[[stitchable]] half4 layer_transition(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const ptr,
    const int size,
    const float progress,
    const float arrives,
    const device float* const values,
    const int count,
    const float2 grid,
    const half4 gray,
    const half4 red,
    const Image... destination) {
    const metal_pixel_encoding pixels{swiftui_display_encoding(gray, red), metal_pixel_alpha_premultiplied};
    const Layer_sources<Target> sources{bounds, layer, {values, uint(count), uint2(grid)}, pixels, arrives > 0.5F, {destination...}};
    return load_record<Transition>(ptr, size, [&] { return layer.sample(position); }, [&](const Transition transition) { return paired_layer(position, transition, progress, sources); });
}

#define INSTANTIATE_TRANSITION(name) \
    INSTANTIATE_STITCHABLE("transition_" #name "_clear", layer_transition, shader_##name); \
    INSTANTIATE_STITCHABLE("transition_" #name "_image", layer_transition, shader_##name, metal::texture2d<half>, metal::texture2d<half>)

INSTANTIATE_TRANSITION(linear_crossfade);
INSTANTIATE_TRANSITION(map_wipe);
INSTANTIATE_TRANSITION(container_morph);
INSTANTIATE_TRANSITION(displace_crossfade);
INSTANTIATE_TRANSITION(cross_zoom);
INSTANTIATE_TRANSITION(whip_pan);
INSTANTIATE_TRANSITION(page_curl);
INSTANTIATE_TRANSITION(tile_flip);
INSTANTIATE_TRANSITION(panel_fold);
INSTANTIATE_TRANSITION(liquid_wipe);
INSTANTIATE_TRANSITION(genie_warp);
INSTANTIATE_TRANSITION(crosswarp);
INSTANTIATE_TRANSITION(swirl);
INSTANTIATE_TRANSITION(pixelate);
INSTANTIATE_TRANSITION(radial_sweep);
INSTANTIATE_TRANSITION(wind_dissolve);
INSTANTIATE_TRANSITION(geometric_grid);
INSTANTIATE_TRANSITION(fluid_dust);

INSTANTIATE_STITCHABLE("transition_map_wipe_mask", layer_transition, shader_map_wipe, Cleared_image, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_tile_flip_mask", layer_transition, shader_tile_flip, Cleared_image, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_geometric_grid_mask", layer_transition, shader_geometric_grid, Cleared_image, metal::texture2d<half>);

#undef INSTANTIATE_TRANSITION
