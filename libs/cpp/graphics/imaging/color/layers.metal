#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "layers.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

struct Layer_site {
    uint2 pixel;
    float2 canvas;
    float2 place;
    float2 shown;
    float2 picture;
    float texel;
    bool placed;

    static auto of(const Layer_parameters layer, const float2 at, const float2 canvas, const float2 picture) -> Layer_site {
        const metal::float3x2 frame = transform(layer.frame);
        const float texel = metal::length(float2(metal::length(frame[0]), metal::length(frame[1]))) * M_SQRT1_2_F;
        return {uint2(at), at / canvas, frame * float3(at, 1.0F), float2(layer.crop_size) * picture, picture, texel, layer.placed != 0U};
    }

    auto covered(const float corner) const -> float { return placed ? shape_coverage(rounded_box(0.5F * shown, corner)(place.x, place.y).distance, texel) : 1.0F; }

    auto across() const -> float2 { return placed ? place / shown + 0.5F : canvas; }

    auto read(const metal::texture2d<float, metal::access::sample> image, const float2 middle, const float4 beyond) const -> float4 {
        constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
        const float2 extent = float2(texture_extent(image));
        const auto sampled = [&] {
            return image.sample(smooth, middle + place / picture, metal::level(metal::log2(metal::max(texel * metal::max(extent.x / picture.x, extent.y / picture.y), 1.0F))));
        };
        return placed ? sampled() : metal::all(pixel < texture_extent(image)) ? image.read(pixel) : beyond;
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[fragment]] auto imaging_layer(const float4 at [[position]],
    const float4 held [[color(0)]],
    metal::texture2d<float, metal::access::sample> picture [[texture(1)]],
    const device Layer_parameters& parameters [[buffer(0)]],
    constant uint2& extent [[buffer(1)]]) -> float4 {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const Layer_parameters layer = parameters;
    const Layer_site site = Layer_site::of(layer, at.xy, float2(extent), float2(texture_extent(picture)));
    const float4 under = metal::is_null_texture(layer.ground) ? held : layer.ground.read(site.pixel);
    const float covered = layer.opacity * site.covered(layer.corner);
    const auto laid = [&] {
        const float4 light = site.read(picture, float2(layer.crop_middle), float4(0.0F));
        const float share = covered * selected(step_after(parameters), layer.terms, [&](const Selection_term term) {
            const bool own = term.place == selection_place_layer;
            return !metal::is_null_texture(term.key.picture) ? term.key.picture.sample(smooth, own ? site.across() : site.canvas) : own ? light : under;
        });
        const auto tinted = [&] {
            const float3 through = site.read(layer.transmission, float2(layer.crop_middle), float4(1.0F)).rgb;
            return Light_layer{light.rgb, float4(through, metal::dot(through, float3(layer.blending.luminance))), light.a};
        };
        const Light_layer matter = metal::is_null_texture(layer.transmission) ? packed_layer(light) : tinted();
        return composite(layer.blending, layer.alpha, under, matter, share, [&] { return dissolve_threshold(site.pixel, layer.seed); });
    };
    return layer.placed != 0U && covered <= 0.0F ? under : laid();
}
