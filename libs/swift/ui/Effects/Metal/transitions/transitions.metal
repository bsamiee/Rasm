#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/image_pair.h"
#include "graphics/effects/transitions.h"
#include "graphics/effects/transitions/motion.h"
#include "graphics/effects/transitions/orders.h"
#include "graphics/effects/transitions/planes.h"
#include "graphics/shading/instantiation.h"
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
    bool shown;

    auto stored(const float2 uv) const -> half4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 at = metal::fma(metal::saturate(uv) - 0.5F, scale, float2(0.5F));
        return !shown ? half4(0.0H) : metal::all(at == metal::saturate(at)) ? image.sample(linear, at) : half4(display_encoded(surround, pixels));
    }

    auto operator()(const float2 uv, const metal::float2x2 = metal::float2x2(0.0F)) const -> float4 { return display_decoded(float4(stored(uv)), pixels); }
};

struct Layer_pair {
    Layer_picture first;
    Image_picture second;
    Value_grid grid;
    float pixel;

    auto map(const float2 uv) const -> float4 { return grid.count != 0U ? bilinear(grid, uv * float2(grid.extent), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp) : float4(0.0F); }

    auto coverage(const shader_coverage field, const float2 uv) const -> float {
        return grid.count != 0U ? coverage_value(field, map(uv).x)
                                : covered(field, {first.bounds, metal::fma(uv, first.bounds.zw, first.bounds.xy), pixel, first.pixels.encoding, second.image}, [&] { return first.stored(uv); });
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Transition>
[[stitchable]] half4 transition_view(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device float* const values,
    const int count,
    const float2 grid,
    const half4 gray,
    const half4 red,
    const metal::texture2d<half> image,
    const float pictured) {
    const float pixel = swiftui_pixel_width(position);
    const float2 extent = metal::max(bounds.zw, float2(pixel));
    const float2 uv = (position - bounds.xy) / extent;
    const auto shown = [&] {
        const device Transition& settings = *static_cast<const device Transition*>(record);
        const metal_pixel_encoding pixels{swiftui_display_encoding(gray, red), metal_pixel_alpha_premultiplied};
        const Layer_pair pictures{
            {layer, bounds, pixels},
            {image, pixels, settings.frame.surround, fitted_scale(settings.frame.fit, extent, float2(texture_extent(image))), pictured > 0.0F},
            {values, uint(count), uint2(grid)},
            pixel
        };
        const auto endpoint = [&](const bool incoming) { return float4(incoming ? pictures.second.stored(uv) : layer.sample(position)); };
        const auto between = [&] { return display_encoded(transitioned(settings.frame, settings, Transition_location{uv, extent, float2(pixel)}, pictures), pixels); };
        return half4(pair_transition(settings.frame.progress, endpoint, between));
    };
    return record == nullptr || size < int(sizeof(Transition)) ? layer.sample(position) : metal::all(uv == metal::saturate(uv)) ? shown() : half4(0.0H);
}

INSTANTIATE_STITCHABLE("transition_order_view", transition_view, shader_order_transition);
INSTANTIATE_STITCHABLE("transition_camera_view", transition_view, shader_camera_transition);
INSTANTIATE_STITCHABLE("transition_container_view", transition_view, shader_container_transition);
INSTANTIATE_STITCHABLE("transition_genie_view", transition_view, shader_genie_transition);
INSTANTIATE_STITCHABLE("transition_prism_view", transition_view, shader_prism_transition);
INSTANTIATE_STITCHABLE("transition_panel_view", transition_view, shader_panel_transition);
INSTANTIATE_STITCHABLE("transition_page_view", transition_view, shader_page_transition);

[[kernel]] void shard_sites(device float4* const sites [[buffer(0)]],
    constant shader_scatter& placement [[buffer(1)]],
    constant metal_display_encoding& encoding [[buffer(2)]],
    const metal::texture2d<half> image [[texture(0)]],
    const uint index [[thread_position_in_grid]],
    const uint count [[threads_per_grid]]) {
    const metal_scatter_parameters scatter = placement.elements;
    const float spacing = scatter.spacing;
    const uint side = metal::max(1U, uint(metal::rint(1.0F / spacing)));
    const uint capacity = side * side;
    const uint selected = (2U * index + 1U) * capacity / (2U * metal::max(1U, count));
    const uint row = selected / side;
    const uint column = selected % side;
    const int2 cell = int2(uint2(count < capacity && (row & 1U) != 0U ? side - column - 1U : column, row));
    const Scatter_lattice lattice{float2(-0.5F), int2(0), spacing, 0.0F, 1.0F, 0};
    const auto read = scatter_reader(placement, {float4(0.0F, 0.0F, 1.0F, 1.0F), float2(0.0F), 0.0F, encoding, image}, [&](const float2 point) {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return image.sample(linear, point);
    });
    const Scattered element = scatter_element(scatter, lattice, cell, 0.0F, read);
    sites[index] = element.share > 0.0F ? float4(element.site + 0.5F, element.draw.xy) : float4(-1.0F);
}
