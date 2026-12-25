#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/image_pair.h"
#include "graphics/effects/transitions.h"
#include "graphics/effects/transitions/motion.h"
#include "graphics/effects/transitions/orders.h"
#include "graphics/effects/transitions/planes.h"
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

struct Layer_picture {
    SwiftUI::Layer layer;
    float4 bounds;
    metal_pixel_encoding pixels;

    auto stored(const float2 uv) const -> half4 { return layer.sample(metal::fma(metal::saturate(uv), bounds.zw, bounds.xy)); }

    auto operator()(const float2 uv, const metal::float2x2 = metal::float2x2(0.0F)) const -> float4 { return display_decoded(float4(stored(uv)), pixels); }
};

struct Image_picture {
    metal::texture2d<half> image;
    metal_pixel_encoding pixels;
    float4 surround;
    float2 scale;

    auto stored(const float2 uv) const -> half4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 at = metal::fma(metal::saturate(uv) - 0.5F, scale, float2(0.5F));
        return metal::is_null_texture(image) ? half4(0.0H) : metal::all(at == metal::saturate(at)) ? image.sample(linear, at) : half4(display_encoded(surround, pixels));
    }

    auto operator()(const float2 uv, const metal::float2x2 = metal::float2x2(0.0F)) const -> float4 { return display_decoded(float4(stored(uv)), pixels); }
};

struct Layer_pair {
    Layer_picture first;
    Image_picture second;
    Value_grid grid;
    metal::texture2d<half> mask;
    float pixel;

    auto map(const float2 uv) const -> float4 { return grid.count != 0U ? bilinear(grid, uv * float2(grid.extent), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp) : float4(0.0F); }

    auto coverage(const shader_coverage field, const float2 uv) const -> float {
        return grid.count != 0U ? coverage_value(field, map(uv).x) : covered(field, {first.bounds, metal::fma(uv, first.bounds.zw, first.bounds.xy), pixel, first.pixels.encoding, mask}, [&] { return first.stored(uv); });
    }
};

enum struct Layer_image : uint { none, second, mask };

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Transition, Layer_image Kind, typename... Image>
[[stitchable]] half4 layer_transition(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device float* const values,
    const int count,
    const float2 grid,
    const half4 gray,
    const half4 red,
    const Image... images) {
    const float pixel = swiftui_pixel_width(position);
    const float2 extent = metal::max(bounds.zw, float2(pixel));
    const float2 uv = (position - bounds.xy) / extent;
    const auto shown = [&] {
        const device Transition& settings = *static_cast<const device Transition*>(record);
        const metal::array<metal::texture2d<half>, 2> image{{metal::texture2d<half>(), images...}};
        const auto given = [&](const Layer_image wanted) { return image[Kind == wanted ? 1U : 0U]; };
        const metal_pixel_encoding pixels{swiftui_display_encoding(gray, red), metal_pixel_alpha_premultiplied};
        const metal::texture2d<half> second = given(Layer_image::second);
        const Layer_pair pictures{{layer, bounds, pixels},
            {second, pixels, settings.frame.surround, fitted_scale(settings.frame.fit, extent, float2(texture_extent(second)))},
            {values, uint(count), uint2(grid)},
            given(Layer_image::mask),
            pixel};
        const auto endpoint = [&](const bool incoming) { return float4(incoming ? pictures.second.stored(uv) : layer.sample(position)); };
        const auto between = [&] { return display_encoded(transitioned(settings.frame, settings, Transition_location{uv, extent, float2(pixel)}, pictures), pixels); };
        return half4(pair_transition(settings.frame.progress, endpoint, between));
    };
    return record == nullptr || size < int(sizeof(Transition)) ? layer.sample(position) : metal::all(uv == metal::saturate(uv)) ? shown() : half4(0.0H);
}

#define INSTANTIATE_TRANSITION(name) \
    INSTANTIATE_STITCHABLE("transition_" #name "_clear", layer_transition, shader_##name##_transition, Layer_image::none); \
    INSTANTIATE_STITCHABLE("transition_" #name "_image", layer_transition, shader_##name##_transition, Layer_image::second, metal::texture2d<half>)

INSTANTIATE_TRANSITION(order);
INSTANTIATE_TRANSITION(camera);
INSTANTIATE_TRANSITION(container);
INSTANTIATE_TRANSITION(genie);
INSTANTIATE_TRANSITION(prism);
INSTANTIATE_TRANSITION(panel);
INSTANTIATE_TRANSITION(page);

INSTANTIATE_STITCHABLE("transition_order_mask", layer_transition, shader_order_transition, Layer_image::mask, metal::texture2d<half>);
INSTANTIATE_STITCHABLE("transition_prism_mask", layer_transition, shader_prism_transition, Layer_image::mask, metal::texture2d<half>);

#undef INSTANTIATE_TRANSITION
