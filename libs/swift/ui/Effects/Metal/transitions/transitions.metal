#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/image_pair.h"
#include "graphics/effects/transition_folds.h"
#include "graphics/effects/transition_motion.h"
#include "graphics/effects/transition_wipes.h"
#include "graphics/effects/transitions.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Vector_grid {
    const device float2* vectors;
    uint2 extent;

    auto get_width() const -> uint { return extent.x; }

    auto get_height() const -> uint { return extent.y; }

    auto read(const uint2 at) const -> float4 { return float4(vectors[at.y * extent.x + at.x], 0.0F, 1.0F); }
};

struct Layer_sources {
    Layer_site at;
    shader_transition_layer stage;
    Vector_grid grid;
    metal_pixel_encoding pixels;

    auto arrives() const -> bool { return stage.second == shader_transition_second_layer; }

    auto picture(const float2 uv) const -> half4 { return at.layer.sample(metal::fma(metal::saturate(uv), at.site.bounds.zw, at.site.bounds.xy)); }

    auto from(const float2 uv) const -> float4 { return arrives() ? float4(0.0F) : display_decoded(float4(picture(uv)), pixels); }

    auto coverage(const shader_coverage mask, const float2 uv) const -> float {
        return covered(mask, {at.site.bounds, metal::fma(uv, at.site.bounds.zw, at.site.bounds.xy), 1.0F, pixels.encoding, at.site.image}, [&] { return picture(uv); });
    }

    auto arriving(const float2 uv) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        switch (stage.second) {
        case shader_transition_second_cleared:
            return float4(0.0F);
        case shader_transition_second_image:
            return float4(at.site.image.sample(linear, uv));
        case shader_transition_second_layer:
            return float4(picture(uv));
        }
    }

    auto to(const float2 uv) const -> float4 { return display_decoded(arriving(uv), pixels); }

    auto field(const float2 uv) const -> float4 { return grid.extent.x != 0U ? bilinear(grid, uv * float2(grid.extent), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp) : float4(0.0F); }
};

template <typename Transition>
struct Paired_layer {
    shader_transition_layer stage;
    Transition transition;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 uv = at.site.uv();
        const Layer_sources sources{at, stage, {at.site.items<float2>(), uint2(stage.columns, stage.rows)}, {at.site.encoding, metal_pixel_alpha_premultiplied}};
        const bool arrives = sources.arrives();
        const auto applied = [&] {
            const float2 image = stage.second == shader_transition_second_image ? float2(at.site.image.get_width(), at.site.image.get_height()) : float2(0.0F);
            const Pair_location location{uv, at.site.extent(), arrives ? float2(0.0F) : at.site.bounds.zw, arrives ? at.site.bounds.zw : image};
            return display_encoded(paired(transition, location, stage.progress, sources), sources.pixels);
        };
        const auto endpoint = [&](const bool incoming) { return incoming == arrives ? float4(at.layer.sample(at.site.position)) : arrives ? float4(0.0F) : sources.arriving(uv); };
        return metal::all(uv == metal::saturate(uv)) ? half4(pair_transition(stage.progress, endpoint, applied)) : half4(0.0H);
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_IMAGE_EFFECT("transition_linear_crossfade", SwiftUI::Layer, Paired_layer<shader_linear_crossfade>);
INSTANTIATE_IMAGE_EFFECT("transition_map_wipe", SwiftUI::Layer, Paired_layer<shader_map_wipe>);
INSTANTIATE_IMAGE_EFFECT("transition_container_morph", SwiftUI::Layer, Paired_layer<shader_container_morph>);
INSTANTIATE_IMAGE_EFFECT("transition_displace_crossfade", SwiftUI::Layer, Paired_layer<shader_displace_crossfade>);
INSTANTIATE_IMAGE_EFFECT("transition_cross_zoom", SwiftUI::Layer, Paired_layer<shader_cross_zoom>);
INSTANTIATE_IMAGE_EFFECT("transition_whip_pan", SwiftUI::Layer, Paired_layer<shader_whip_pan>);
INSTANTIATE_IMAGE_EFFECT("transition_page_curl", SwiftUI::Layer, Paired_layer<shader_page_curl>);
INSTANTIATE_IMAGE_EFFECT("transition_tile_flip", SwiftUI::Layer, Paired_layer<shader_tile_flip>);
INSTANTIATE_IMAGE_EFFECT("transition_panel_fold", SwiftUI::Layer, Paired_layer<shader_panel_fold>);
INSTANTIATE_IMAGE_EFFECT("transition_liquid_wipe", SwiftUI::Layer, Paired_layer<shader_liquid_wipe>);
INSTANTIATE_IMAGE_EFFECT("transition_genie_warp", SwiftUI::Layer, Paired_layer<shader_genie_warp>);
INSTANTIATE_IMAGE_EFFECT("transition_crosswarp", SwiftUI::Layer, Paired_layer<shader_crosswarp>);
INSTANTIATE_IMAGE_EFFECT("transition_swirl", SwiftUI::Layer, Paired_layer<shader_swirl>);
INSTANTIATE_IMAGE_EFFECT("transition_pixelate", SwiftUI::Layer, Paired_layer<shader_pixelate>);
INSTANTIATE_IMAGE_EFFECT("transition_radial_sweep", SwiftUI::Layer, Paired_layer<shader_radial_sweep>);
INSTANTIATE_IMAGE_EFFECT("transition_wind_dissolve", SwiftUI::Layer, Paired_layer<shader_wind_dissolve>);
INSTANTIATE_IMAGE_EFFECT("transition_geometric_grid", SwiftUI::Layer, Paired_layer<shader_geometric_grid>);
INSTANTIATE_IMAGE_EFFECT("transition_fluid_dust", SwiftUI::Layer, Paired_layer<shader_fluid_dust>);
