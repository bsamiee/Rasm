#pragma once

#ifdef __METAL_VERSION__

#include <metal_stdlib>

#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/surfaces/location.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant Field_types<void FIELD_KINDS(FIELD_TYPE_AFTER), imaging_key> effect_field_types{};

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Placement, typename Effect>
struct Placed_effect {
    Placement placement;
    Effect effect;
};

template <typename Content, typename Picture>
struct Effect_source {
    Content content;
    Picture picture;
    float4 bounds;
    float pixel;
    bool beneath;

    auto cells() const -> uint2 { return uint2(metal::max(metal::rint(bounds.zw / pixel), 1.0F)); }

    auto get_width(const uint level = 0U) const -> uint { return beneath ? cells().x : picture.get_width(level); }

    auto get_height(const uint level = 0U) const -> uint { return beneath ? cells().y : picture.get_height(level); }

    auto get_num_mip_levels() const -> uint { return beneath ? 1U : picture.get_num_mip_levels(); }

    auto read(const uint2 texel, const uint level = 0U) const -> float4 { return beneath ? content(bounds.xy + (float2(texel) + 0.5F) * pixel) : picture.read(texel, level); }
};

template <typename Content, typename Pictures>
struct Effect_fields {
    float4 bounds;
    float pixel;
    float time;
    float shutter;
    Field_textures textures;
    Content content;
    Pictures pictures;

    auto extent() const -> float2 { return bounds.zw; }

    [[gnu::always_inline]] auto picture(const uint slot) const {
        const auto bound = slot != 0U ? pictures(slot - 1U) : decltype(pictures(0U)){};
        return Effect_source<Content, decltype(pictures(0U))>{content, bound, bounds, pixel, slot == 0U};
    }

    auto placed(const Field_site at, const field_basis basis) const -> Field_site { return textures.placed(at, basis); }

    auto located(const float2 place) const -> Field_site { return Field_site(Surface_location{float3(place - bounds.xy, 0.0F), float3(pixel, 0.0F, 0.0F), float3(0.0F, pixel, 0.0F)}, time, shutter); }

    template <typename Record>
    [[gnu::always_inline]] auto driven(const device uchar* const chain, const float2 place, const thread Record& plain, const field_reach reach = field_reach_texel) const -> Record {
        return fields_followed(chain, effect_field_types, located(place), *this, plain, reach);
    }

    template <uint Most>
    [[gnu::always_inline]] auto answered(const device uchar* const chain, const float2 place, const uint first, const uint size = ~0U) const -> Field_answers<Most> {
        return fields_answered<Most>(chain, effect_field_types, located(place), *this, first, size);
    }
};

template <typename Content, typename Pictures>
Effect_fields(float4, float, float, float, Field_textures, Content, Pictures) -> Effect_fields<Content, Pictures>;

template <auto Scatter, typename Elements>
struct Element_scatter {
    Elements elements;
    float2 center;
    float2 scale;

    [[gnu::always_inline]] auto operator()(const thread metal_scatter_parameters&, const float2 site) const -> Scatter_numbers {
        return Scatter_plain{}(elements(metal::fma(site, scale, center)).*Scatter, site);
    }

    auto operator()(const metal_table_texture, const float2) const -> float2 { return float2(0.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <auto Scatter, typename Elements>
[[gnu::always_inline]] static inline auto element_scatter(const Elements elements, const float2 center, const float2 scale) -> Element_scatter<Scatter, Elements> {
    return {elements, center, scale};
}

#endif
