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
    float2 pitch;
    bool beneath;

    auto cells() const -> uint2 { return uint2(metal::max(metal::rint(bounds.zw / pitch), 1.0F)); }

    auto get_width(const uint level = 0U) const -> uint { return beneath ? cells().x : picture.get_width(level); }

    auto get_height(const uint level = 0U) const -> uint { return beneath ? cells().y : picture.get_height(level); }

    auto get_num_mip_levels() const -> uint { return beneath ? 1U : picture.get_num_mip_levels(); }

    auto read(const uint2 texel, const uint level = 0U) const -> float4 { return beneath ? content(bounds.xy + (float2(texel) + 0.5F) * pitch) : picture.read(texel, level); }
};

template <typename Content, typename Pictures>
struct Effect_fields {
    float4 bounds;
    float2 pitch;
    float time;
    float shutter;
    Field_textures textures;
    Content content;
    Pictures pictures;

    auto extent() const -> float2 { return bounds.zw; }

    [[gnu::always_inline]] auto picture(const uint slot) const {
        const auto bound = slot != 0U ? pictures(slot - 1U) : decltype(pictures(0U)){};
        return Effect_source<Content, decltype(pictures(0U))>{content, bound, bounds, pitch, slot == 0U};
    }

    [[gnu::always_inline]] auto placed(const Field_site at, const field_basis basis) const -> Field_site { return textures.placed(at, basis); }

    [[gnu::always_inline]] auto located(const float2 place) const -> Field_site {
        return Field_site(Surface_location{float3(place - bounds.xy, 0.0F), float3(pitch.x, 0.0F, 0.0F), float3(0.0F, pitch.y, 0.0F)}, time, shutter);
    }

    template <typename Record>
    [[gnu::always_inline]] auto driven(const device uchar* const chain, const float2 place, const thread Record& plain, const field_reach reach = field_reach_texel, const uint first = 0U) const
        -> Record {
        return fields_followed(chain, effect_field_types, located(place), *this, plain, reach, first);
    }

    template <uint Most>
    [[gnu::always_inline]] auto answered(const device uchar* const chain, const float2 place, const uint first, const uint size = ~0U) const -> Field_answers<Most> {
        return fields_answered<Most>(chain, effect_field_types, located(place), *this, first, size);
    }

    [[gnu::always_inline]] auto scattered(const device uchar* const chain, const float2 center, const metal::float2x2 axes, const uint first) const {
        return Scatter_fields{static_cast<const device void*>(chain), effect_field_types, *this, located(center), metal::float2x3(float3(axes[0], 0.0F), float3(axes[1], 0.0F)), first};
    }
};

template <typename Content, typename Pictures>
Effect_fields(float4, float2, float, float, Field_textures, Content, Pictures) -> Effect_fields<Content, Pictures>;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto scatter_followed(const device uchar* const chain, const float2 extent, const float time) {
    const float side = metal::min(extent.x, extent.y);
    const Field_site middle(Surface_location{float3(0.5F * extent, 0.0F), float3(0.0F), float3(0.0F)}, time);
    return Scatter_fields{
        static_cast<const device void*>(chain), shared_fields(), Field_textures::behind(chain, extent), middle, metal::float2x3(float3(side, 0.0F, 0.0F), float3(0.0F, side, 0.0F)), 0U
    };
}

#endif
