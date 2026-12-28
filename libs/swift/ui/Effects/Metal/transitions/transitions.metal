#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/effects/image_pair.h"
#include "graphics/effects/transitions.h"
#include "graphics/effects/transitions/motion.h"
#include "graphics/effects/transitions/orders.h"
#include "graphics/effects/transitions/planes.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "view.h"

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

    auto operator()(const float2 uv) const -> float4 { return count != 0U ? bilinear(*this, uv * float2(extent), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp) : float4(0.0F); }
};

struct Layer_picture {
    SwiftUI::Layer layer;
    float4 bounds;
    metal_pixel_encoding pixels;
    float pixel;

    auto stored(const float2 uv) const -> half4 {
        const float2 inset = 0.5F * metal::min(bounds.zw, float2(pixel));
        return layer.sample(bounds.xy + metal::clamp(uv * bounds.zw, inset, bounds.zw - inset));
    }
};

struct Image_picture {
    metal::texture2d<half> image;
    metal_pixel_encoding pixels;
    float4 surround;
    float2 scale;
    bool shown;
    float4 window = float4(0.0F, 0.0F, 1.0F, 1.0F);

    auto sample(const float2 uv, const float4 region) const -> half4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 texel = 0.5F / float2(texture_extent(image));
        return image.sample(linear, metal::clamp(metal::mix(region.xy, region.zw, uv), region.xy + texel, region.zw - texel));
    }

    auto stored(const float2 uv) const -> half4 {
        const float2 at = metal::fma(metal::saturate(uv) - 0.5F, scale, float2(0.5F));
        return !shown ? half4(0.0H) : metal::all(at == metal::saturate(at)) ? sample(at, window) : half4(display_encoded(surround, pixels));
    }
};

struct Layer_pair {
    struct Side {
        const Layer_picture& layer;
        const Image_picture& destination;
        bool local;
        float transmission = 1.0F;

        auto stored(const float2 uv) const -> half4 { return local ? layer.stored(uv) : destination.stored(uv); }

        auto sample(const float2 uv) const -> float4 { return display_decoded(float4(stored(uv)), layer.pixels); }

        auto operator()(const float2 uv, const metal::float2x2) const -> float4 { return sample(uv); }

        auto operator()(const float2 uv) const -> float4 { return transmission * sample(uv); }
    };

    Side first;
    Side second;
    Value_grid grid;
    bool packed_mask;

    auto map(const float2 uv) const -> float4 { return grid(uv); }

    auto coverage(const shader_coverage field, const float2 uv) const -> float {
        const auto& layer = first.layer;
        const Site site{float4(0.0F, 0.0F, layer.bounds.zw), uv * layer.bounds.zw, layer.pixel, layer.pixels.encoding, second.destination.image};
        const auto shared = [&] { return float(second.destination.sample(uv, float4(0.0F, 0.0F, 1.0F, 0.5F)).a); };
        return grid.count != 0U || packed_mask ? coverage_value(field, packed_mask ? shared() : map(uv).x) : covered(field, site, [&] { return layer.stored(uv); });
    }
};

struct Field_picture {
    Value_grid grid;
    Site site;

    auto coverage(const shader_coverage field, const float2 uv) const -> float {
        return grid.count != 0U ? coverage_value(field, grid(uv).x) : covered(field, with<&Site::position>(site, uv * site.bounds.zw), [] { return half4(0.0H); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto prism_sheet(const shader_prism_transition& settings, const bool shown) -> float2 {
    const float2 extent = metal::ceil(settings.extent);
    return shown ? float2(metal::max(settings.count.x, extent.x), settings.count.y + extent.y) : settings.count;
}

static inline auto flipped(const shader_prism_transition& settings, const Transition_location at, const Layer_pair pictures) -> float4 {
    constexpr uint samples = shader_prism_transition::least_taps;
    constexpr uint card_columns = uint(M_SQRT2_F) + 1U;
    const bool arriving = !pictures.first.local;
    const auto& second = pictures.second;
    const Layer_pair::Side back{second.layer, second.destination, second.local, arriving ? 1.0F - settings.ground.a : 1.0F};
    const Layer_pair faces{pictures.first, back, pictures.grid, pictures.packed_mask};
    const shader_prism_transition card = with<&shader_prism_transition::turn, &shader_prism_transition::ground>(settings, M_PI_F, arriving ? float4(0.0F) : settings.ground);
    const Prism_form form = Prism_form::of(card, at);
    const auto field = Order_field<Layer_pair>::of(settings.order, settings.frame.seed, at, pictures);
    const auto& sheet_image = pictures.second.destination;
    const float2 sheet = prism_sheet(settings, sheet_image.shown);
    const auto delay = [&](const float2 cell, const float2 home) {
        constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
        const float2 uv = (float2(form.indices(uint2(cell))) + 0.5F) / sheet;
        return settings.order.coverage.kind == shader_coverage_kind_light ? field(with<&Transition_location::uv>(at, at.frame_uv(home))) : float(sheet_image.image.sample(nearest, uv).a);
    };
    const auto shots = Exposures<shader_prism_transition>::of(settings.frame, at);
    const auto sample = [&](const uint index, const float4 sum) { return sum + prisms_drawn<card_columns>(card, form, shots(index), faces, delay); };
    return fold(Steps<samples>(), float4(0.0F), sample) / float(samples);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Transition>
[[stitchable]] half4 transition_field_view(
    const float2 position, const device void* const record, const int, const device float* const values, const int count, const float2 grid, const float3 frame, const metal::texture2d<half> image) {
    const device Transition& settings = *static_cast<const device Transition*>(record);
    const Field_picture picture{{values, uint(count), uint2(grid)}, {float4(0.0F, 0.0F, frame.xy), float2(0.0F), frame.z, metal_display_encoding_linear_srgb, image}};
    const auto value = [&] {
        if constexpr (metal::is_same_v<Transition, shader_prism_transition>) {
            return prism_delay(settings, Transition_location{float2(0.5F), frame.xy, float2(frame.z)}, uint2(position), picture);
        } else {
            const shader_coverage mask = settings.order.coverage;
            return picture.coverage(with<&shader_coverage::inverted>(mask, 0U), position / metal::ceil(frame.xy));
        }
    };
    return half4(0.0H, 0.0H, 0.0H, half(value()));
}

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
    const float2 layout) {
    const float pictured = layout.x;
    const float separation = layout.y;
    const float pixel = swiftui_pixel_width(position);
    const float2 extent = metal::max(bounds.zw - float2(0.0F, metal::abs(separation)), float2(pixel));
    const float2 uv = (position - bounds.xy) / extent;
    const auto shown = [&] {
        const device Transition& settings = *static_cast<const device Transition*>(record);
        const metal_pixel_encoding pixels{swiftui_display_encoding(gray, red), metal_pixel_alpha_premultiplied};
        const bool packed_mask = pictured > 1.0F;
        const auto destination = [&] {
            const Image_picture original{image, pixels, settings.frame.surround, fitted_scale(settings.frame.fit, extent, float2(texture_extent(image))), pictured > 0.0F};
            if constexpr (metal::is_same_v<Transition, shader_prism_transition>) {
                const float2 sheet = prism_sheet(settings, true);
                const float4 window(0.0F, settings.count.y / sheet.y, metal::ceil(settings.extent.x) / sheet.x, 1.0F);
                const bool prepared = settings.stagger > 0.0F && settings.order.coverage.kind != shader_coverage_kind_light && settings.frame.progress > 0.0F && settings.frame.progress < 1.0F;
                return prepared ? with<&Image_picture::window, &Image_picture::scale>(original, window, fitted_scale(settings.frame.fit, extent, settings.extent)) : original;
            } else {
                return packed_mask ? with<&Image_picture::window, &Image_picture::scale>(original, float4(0.0F, 0.5F, 1.0F, 1.0F), float2(1.0F)) : original;
            }
        };
        const auto page = [&](const float offset) { return Layer_picture{layer, float4(bounds.x, bounds.y + metal::max(offset, 0.0F), extent), pixels, pixel}; };
        const Layer_picture source = page(separation);
        const Layer_picture incoming = page(-separation);
        const Image_picture target = destination();
        const bool arriving = pictured < 0.0F;
        const Layer_pair pictures{{source, target, !arriving}, {incoming, target, arriving || separation != 0.0F}, {values, uint(count), uint2(grid)}, packed_mask};
        const Transition_location at{uv, extent, float2(pixel)};
        const auto endpoint = [&](const bool to) { return float4(to ? pictures.second.stored(uv) : pictures.first.stored(uv)); };
        const auto between = [&] {
            if constexpr (metal::is_same_v<Transition, shader_prism_transition>) {
                return flipped(settings, at, pictures);
            } else {
                return transitioned(settings.frame, settings, at, pictures);
            }
        };
        return half4(pair_transition(settings.frame.progress, endpoint, [&] { return display_encoded(between(), pixels); }));
    };
    const bool inside = metal::all(position >= bounds.xy && position < bounds.xy + extent);
    return record == nullptr || size < int(sizeof(Transition)) ? layer.sample(position) : inside ? shown() : half4(0.0H);
}

INSTANTIATE_STITCHABLE("transition_order_field_view", transition_field_view, shader_order_transition);
INSTANTIATE_STITCHABLE("transition_prism_field_view", transition_field_view, shader_prism_transition);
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
    constant uint& count [[buffer(3)]],
    const metal::texture2d<half> image [[texture(0)]]) {
    const uint index = grid_index().x;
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
