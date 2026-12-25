#pragma once

#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/coverage.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Sampled_layer {
    SwiftUI::Layer view;
    metal::texture2d<half> picture;
    float2 scale;
    bool stored;

    auto sample(const float2 position) const -> half4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return stored ? picture.sample(linear, position * scale) : view.sample(position);
    }
};

struct Layer_site {
    Site site;
    Sampled_layer layer;

    operator Site() const { return site; }

    auto sample(const float2 at) const -> half4 { return swiftui_contains(at, site.bounds) ? layer.sample(at) : half4(0.0H); }

    auto clamped(const float2 at) const -> half4 { return layer.sample(metal::clamp(at, site.bounds.xy, site.bounds.xy + site.bounds.zw)); }

    auto clamped_linear() const {
        const float2 inset = 0.5F * metal::min(float2(site.pixel), site.bounds.zw);
        const float4 limits(site.bounds.xy + inset, site.bounds.xy + site.bounds.zw - inset);
        return [limits, source = layer, encoding = site.encoding](
                   const float2 point) { return display_decoded_premultiplied(float4(source.sample(metal::clamp(point, limits.xy, limits.zw))), encoding); };
    }

    auto tap(const float2 offset) const -> half4 { return sample(site.position + offset); }

    auto center() const -> half4 { return sample(site.position); }
};

struct Limit_share {
    float amount;
    Blending_parameters blending;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIMITS]

static inline auto neutral(const shader_limit limit) -> bool {
    return limit.mix >= 1.0F && limit.coverage.kind == shader_coverage_kind_constant && limit.coverage.inverted == 0U && limit.coverage.shape.x >= 1.0F && replaces(limit.blending.mode);
}

static inline auto dissolve_at(const Site at, const uint seed) -> float { return dissolve_threshold(uint2(int2(metal::floor((at.position - at.bounds.xy) / at.pixel))), seed); }

static inline auto blended(const Site at, const half4 under, const half4 over, const Blending_parameters blending) -> half4 {
    return blended_as_stored(at.encoding, blending, under, over, [](const Blending_parameters stated, const float4 backdrop, const float4 source) {
        return float4(blended_emission(stated, backdrop, packed_layer(source)), source.a);
    });
}

template <typename At>
[[gnu::always_inline]] static inline auto joined(const At at, const half4 over, const Blending_parameters blending, const float share) -> half4 {
    const float taken = blending.mode == blending_mode_code_dissolve ? float(dissolve_at(at, 0U) < share) : share;
    const auto mixed = [&] {
        const half4 under = at.center();
        return half4(crossfaded(float4(under), float4(replaces(blending.mode) ? over : blended(at, under, over, blending)), taken));
    };
    return taken >= 1.0F && replaces(blending.mode) ? over : mixed();
}

template <typename Warp>
struct Warped {
    Warp field;

    auto moved(const Layer_site at, const float share) const -> half4 { return at.sample(metal::mix(at.site.position, field(at.site), share)); }

    auto operator()(const Layer_site at) const -> half4 { return moved(at, 1.0F); }
};

template <typename Effect, typename At>
[[gnu::always_inline]] static inline auto drawn(const Effect effect, const At at, const Blending_parameters blending, const float share) -> half4 {
    return joined(at, effect(at), blending, share);
}

template <typename Warp>
[[gnu::always_inline]] static inline auto drawn(const Warped<Warp> warp, const Layer_site at, const Blending_parameters blending, const float share) -> half4 {
    return joined(at, warp.moved(at, share), blending, 1.0F);
}

template <typename At>
[[gnu::always_inline]] static inline auto share_of(const At at, const shader_limit limit, const metal::texture2d<half> mask) -> Limit_share {
    return {varied(limit.mix, limit.least, covered(limit.coverage, with<&Site::image>(Site(at), mask), [&] { return at.center(); })), limit.blending};
}

template <typename Effect, typename At>
[[gnu::always_inline]] static inline auto limited(const Effect effect, const At at, const Limit_share share) -> half4 {
    const bool applies = share.amount > 0.0F;
    const auto in_quad = [&] {
        const half4 altered = drawn(effect, at, share.blending, share.amount);
        return applies ? altered : at.center();
    };
    return metal::quad_any(applies) ? in_quad() : at.center();
}

template <typename Effect, typename At>
[[gnu::always_inline]] static inline auto applied(const At at, const device void* const record, const int size, const metal::texture2d<half> mask, const device void* const limit, const int limit_size)
    -> half4 {
    const auto missing = [&] { return at.center(); };
    const auto held = [&](const Effect effect) {
        return load_record<shader_limit>(limit, limit_size, missing, [&](const shader_limit found) { return neutral(found) ? effect(at) : limited(effect, at, share_of(at, found, mask)); });
    };
    return load_record<Effect>(record, size, missing, held);
}

// --- [VIEWS]

[[gnu::always_inline]] static inline auto view_site(
    const float2 position, const half4 color, const float4 bounds, const device uchar* const payload, const device half4* const palette, const metal::texture2d<half> image) -> Site {
    return {bounds, position, swiftui_pixel_width(position), swiftui_display_encoding(palette[0], palette[1]), image, color, palette + 2, payload};
}

[[gnu::always_inline]] static inline auto view_site(
    const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device uchar* const payload, const device half4* const palette, const metal::texture2d<half> image) -> Layer_site {
    return {view_site(position, half4(0.0H), bounds, payload, palette, image), {layer, {}, float2(0.0F), false}};
}

// --- [TEXTURES]

static inline auto texture_layer_site(const uint2 pixel,
    const uint2 extent,
    const metal::texture2d<half> source,
    const metal::texture2d<half> image,
    const shader_effect_frame frame,
    const device half4* const colors,
    const device uchar* const payload) -> Layer_site {
    const float2 size = float2(extent) * frame.pixel;
    return {{float4(float2(0.0F), size), shading::sample_position(pixel) * frame.pixel, frame.pixel, frame.encoding, image, half4(0.0H), colors, payload}, {{}, source, 1.0F / size, true}};
}

template <typename Effect, typename = decltype(metal::declval<const Effect>()(metal::declval<Site>()))>
static inline auto image_site(const Layer_site at, int) -> Site {
    return with<&Site::color>(at.site, metal::is_null_texture(at.layer.picture) ? half4(1.0H) : at.layer.sample(at.site.position));
}

template <typename Effect>
static inline auto image_site(const Layer_site at, long) -> Layer_site {
    return at;
}

template <typename Effect>
[[gnu::always_inline]] static inline auto image_applied(
    const Layer_site layer, const metal::texture2d<half> mask, const device void* const record, const int size, const device shader_limit* const limit) -> half4 {
    return applied<Effect>(image_site<Effect>(layer, 0), record, size, mask, limit, int(sizeof(shader_limit)));
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Input, typename Effect>
[[stitchable]] half4 view_effect(const float2 position,
    const Input input,
    const float4 bounds,
    const device void* const record,
    const int size,
    const device half4* const palette,
    const int,
    const metal::texture2d<half> image,
    const device void* const limit,
    const int limit_size) {
    return applied<Effect>(view_site(position, input, bounds, step_after<Effect>(record), palette, image), record, size, image, limit, limit_size);
}

#define INSTANTIATE_EFFECT(name, input, ...) INSTANTIATE_STITCHABLE(name, view_effect, input, __VA_ARGS__)

template <typename Effect>
[[kernel]] void image_effect(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<half> mask [[texture(3)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Effect* const record [[buffer(1)]],
    const device half4* const colors [[buffer(2)]],
    const device shader_limit* const limit [[buffer(3)]],
    const uint2 pixel [[thread_position_in_grid]]) {
    const auto layer = texture_layer_site(pixel, uint2(output.get_width(), output.get_height()), source, image, frame, colors, step_after<Effect>(record));
    output.write(image_applied<Effect>(layer, mask, record, frame.size, limit), pixel);
}

#define INSTANTIATE_IMAGE_EFFECT(name, input, ...) \
    INSTANTIATE_EFFECT(name, input, __VA_ARGS__); \
    INSTANTIATE_KERNEL("image_" name, image_effect, __VA_ARGS__)
