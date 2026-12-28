#include <metal_stdlib>

#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "layers.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool chains_stated [[function_constant(imaging_layer_constant_follow)]];
constant bool layers_follow = is_function_constant_defined(chains_stated) && chains_stated;

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer_corner {
    float4 position [[position]];
    uint layer [[flat]];
};

struct Layer_site {
    metal::float3x2 frame;
    float2 picture;
    float2 middle;
    float2 shown;
    float texel;
    bool placed;

    static auto of(const Layer_parameters layer) -> Layer_site {
        const float2 picture = float2(texture_extent(layer.picture));
        const auto by_frame = [&] {
            const metal::float3x2 frame = transform(layer.frame);
            const float texel = metal::length(float2(metal::length(frame[0]), metal::length(frame[1]))) * M_SQRT1_2_F;
            return Layer_site{frame, picture, float2(layer.crop_middle), float2(layer.crop_size) * picture, texel, true};
        };
        return layer.placed != 0U ? by_frame() : Layer_site{metal::float3x2(float2(1.0F, 0.0F), float2(0.0F, 1.0F), -0.5F * picture), picture, float2(0.5F), picture, 1.0F, false};
    }

    auto place(const float2 at) const -> float2 { return frame * float3(at, 1.0F); }

    auto covered(const float2 at, const float corner) const -> float { return placed ? shape_coverage(rounded_box(0.5F * shown, corner)(at.x, at.y).distance, texel) : 1.0F; }

    auto corner(const float2 side) const -> float2 {
        const metal::float2x2 turn(frame[0], frame[1]);
        const float2 reach = 0.5F * shown + texel;
        return metal::determinant(turn) != 0.0F ? inverted(turn) * ((2.0F * side - 1.0F) * reach - frame[2]) : float2(0.0F);
    }

    auto read(const metal::texture2d<float, metal::access::sample> image, const float2 at, const float4 beyond) const -> float4 {
        constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
        const uint2 extent = texture_extent(image);
        const auto sampled = [&] {
            const float2 pitch = picture / float2(extent);
            const float level = metal::clamp(metal::log2(texel / metal::min(pitch.x, pitch.y)), 0.0F, float(image.get_num_mip_levels() - 1U));
            const float2 inside = metal::max(0.5F * shown - 0.5F * metal::exp2(metal::ceil(level)) * pitch, 0.0F);
            return image.sample(smooth, middle + metal::clamp(at, -inside, inside) / picture, metal::level(level));
        };
        const uint2 pixel = uint2(at + 0.5F * shown);
        return placed ? sampled() : metal::all(pixel < extent) ? image.read(pixel) : beyond;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto imaging_layer_corners(const uint corner [[vertex_id]], const uint index [[instance_id]], const device Layer_parameters* layers [[buffer(0)]], constant uint2& extent [[buffer(1)]])
    -> Layer_corner {
    const Layer_parameters layer = layers[index];
    const float2 side = quad_corner(corner);
    const float2 across = layer.placed == 0U ? side : layer.opacity > 0.0F ? Layer_site::of(layer).corner(side) / float2(extent) : float2(0.0F);
    return {float4(metal::fma(across, float2(2.0F, -2.0F), float2(-1.0F, 1.0F)), 0.0F, 1.0F), index};
}

[[fragment]] auto imaging_layer(const Layer_corner from [[stage_in]],
    const float4 under [[color(0)]],
    const device Layer_parameters* layers [[buffer(0)]],
    constant uint2& extent [[buffer(1)]],
    constant imaging_canvas& canvas [[buffer(2), function_constant(layers_follow)]],
    const device uchar* chains [[buffer(3), function_constant(layers_follow)]]) -> float4 {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const Layer_parameters layer = layers[from.layer];
    const Layer_site site = Layer_site::of(layer);
    const float2 pixels = float2(extent);
    const float2 at = site.place(from.position.xy);
    const float covered = layer.opacity * site.covered(at, layer.corner);
    const auto followed = [&]() __attribute__((always_inline)) {
        const imaging_canvas laid = canvas;
        const float2 lengths = laid.lengths(pixels);
        const float2 pitch = pixels / lengths;
        const device uchar* const chain = chains + (layer.fields - 1U);
        const metal::float3x2 piece(site.frame[0] * pitch.x, site.frame[1] * pitch.y, site.frame[2]);
        return selected(chain, laid.site(from.position.xy, pixels), Selection_host{Field_textures{chain_pictures(chain), lengths}, under, piece});
    };
    const auto masked = [&]() __attribute__((always_inline)) {
        const float matte = metal::is_null_texture(layer.mask) ? 1.0F : metal::saturate(layer.mask.sample(smooth, from.position.xy / pixels).r);
        return layers_follow && layer.fields != 0U && matte > 0.0F ? matte * followed() : matte;
    };
    const auto laid = [&]() __attribute__((always_inline)) {
        const float4 light = site.read(layer.picture, at, float4(0.0F));
        const auto tinted = [&] {
            const float3 through = site.read(layer.transmission, at, float4(1.0F)).rgb;
            return Light_layer{light.rgb, float4(through, metal::dot(through, float3(layer.blending.luminance))), light.a};
        };
        const Light_layer matter = metal::is_null_texture(layer.transmission) ? packed_layer(light) : tinted();
        return composite(layer.blending, layer.alpha, under, matter, covered * masked(), [&] { return dissolve_threshold(uint2(from.position.xy), layer.seed); });
    };
    return site.placed && covered <= 0.0F ? under : laid();
}
