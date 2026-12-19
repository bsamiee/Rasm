#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/image_pair.h"
#include "graphics/effects/transitions.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"
#include "surface.h"

// --- [MODELS] --------------------------------------------------------------------------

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

template <typename Image = Cleared_image>
struct Layer_sources {
    float4 bounds;
    SwiftUI::Layer layer;
    Value_grid grid;
    metal_pixel_encoding pixels;
    Image destination;

    auto raw_from(const float2 uv) const -> half4 { return layer.sample(metal::fma(metal::saturate(uv), bounds.zw, bounds.xy)); }

    auto from(const float2 uv) const -> float4 { return display_decoded(float4(raw_from(uv)), pixels); }

    auto coverage(const shader_coverage mask, const float2 uv) const -> float {
        return covered(mask, {bounds, metal::fma(uv, bounds.zw, bounds.xy), 1.0F, pixels.encoding, mask_of(destination)}, [&] { return raw_from(uv); });
    }

    auto arriving(const float2 uv) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return float4(destination.sample(linear, uv));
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
        const Pair_location location{uv, extent, bounds.zw, float2(sources.destination.get_width(), sources.destination.get_height())};
        return display_encoded(paired(transition, location, progress, sources), sources.pixels);
    };
    const auto endpoint = [&](const bool incoming) { return incoming ? sources.arriving(uv) : float4(sources.layer.sample(position)); };
    return metal::all(uv == metal::saturate(uv)) ? half4(pair_transition(progress, endpoint, applied)) : half4(0.0H);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <typename Transition, typename Target = Cleared_image, typename... Image>
[[stitchable]] half4 layer_transition(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const ptr,
    const int size,
    const float progress,
    const device float* const values,
    const int count,
    const float2 grid,
    const half4 gray,
    const half4 red,
    const Image... destination) {
    const metal_pixel_encoding pixels{swiftui_display_encoding(gray, red), metal_pixel_alpha_premultiplied};
    const Layer_sources<Target> sources{bounds, layer, {values, uint(count), uint2(grid)}, pixels, {destination...}};
    return load_record<Transition>(ptr, size, [&] { return layer.sample(position); }, [&](const Transition transition) { return paired_layer(position, transition, progress, sources); });
}

INSTANTIATE_STITCHABLE("transition_linear_crossfade_clear", layer_transition, shader_linear_crossfade);
INSTANTIATE_STITCHABLE("transition_map_wipe_clear", layer_transition, shader_map_wipe);
INSTANTIATE_STITCHABLE("transition_map_wipe_mask", layer_transition, shader_map_wipe, Cleared_image, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_container_morph_clear", layer_transition, shader_container_morph);
INSTANTIATE_STITCHABLE("transition_displace_crossfade_clear", layer_transition, shader_displace_crossfade);
INSTANTIATE_STITCHABLE("transition_cross_zoom_clear", layer_transition, shader_cross_zoom);
INSTANTIATE_STITCHABLE("transition_whip_pan_clear", layer_transition, shader_whip_pan);
INSTANTIATE_STITCHABLE("transition_page_curl_clear", layer_transition, shader_page_curl);
INSTANTIATE_STITCHABLE("transition_tile_flip_clear", layer_transition, shader_tile_flip);
INSTANTIATE_STITCHABLE("transition_tile_flip_mask", layer_transition, shader_tile_flip, Cleared_image, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_panel_fold_clear", layer_transition, shader_panel_fold);
INSTANTIATE_STITCHABLE("transition_linear_crossfade_image", layer_transition, shader_linear_crossfade, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_map_wipe_image", layer_transition, shader_map_wipe, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_container_morph_image", layer_transition, shader_container_morph, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_displace_crossfade_image", layer_transition, shader_displace_crossfade, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_cross_zoom_image", layer_transition, shader_cross_zoom, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_whip_pan_image", layer_transition, shader_whip_pan, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_page_curl_image", layer_transition, shader_page_curl, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_tile_flip_image", layer_transition, shader_tile_flip, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_panel_fold_image", layer_transition, shader_panel_fold, metal::texture2d<half>, metal::texture2d<half>);

INSTANTIATE_STITCHABLE("transition_liquid_wipe_clear", layer_transition, shader_liquid_wipe);
INSTANTIATE_STITCHABLE("transition_liquid_wipe_image", layer_transition, shader_liquid_wipe, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_genie_warp_clear", layer_transition, shader_genie_warp);
INSTANTIATE_STITCHABLE("transition_genie_warp_image", layer_transition, shader_genie_warp, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_crosswarp_clear", layer_transition, shader_crosswarp);
INSTANTIATE_STITCHABLE("transition_crosswarp_image", layer_transition, shader_crosswarp, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_swirl_clear", layer_transition, shader_swirl);
INSTANTIATE_STITCHABLE("transition_swirl_image", layer_transition, shader_swirl, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_pixelate_clear", layer_transition, shader_pixelate);
INSTANTIATE_STITCHABLE("transition_pixelate_image", layer_transition, shader_pixelate, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_radial_sweep_clear", layer_transition, shader_radial_sweep);
INSTANTIATE_STITCHABLE("transition_radial_sweep_image", layer_transition, shader_radial_sweep, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_wind_dissolve_clear", layer_transition, shader_wind_dissolve);
INSTANTIATE_STITCHABLE("transition_wind_dissolve_image", layer_transition, shader_wind_dissolve, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_geometric_grid_clear", layer_transition, shader_geometric_grid);
INSTANTIATE_STITCHABLE("transition_geometric_grid_mask", layer_transition, shader_geometric_grid, Cleared_image, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_geometric_grid_image", layer_transition, shader_geometric_grid, metal::texture2d<half>, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_fluid_dust_clear", layer_transition, shader_fluid_dust);
INSTANTIATE_STITCHABLE("transition_fluid_dust_image", layer_transition, shader_fluid_dust, metal::texture2d<half>, metal::texture2d<half>);
