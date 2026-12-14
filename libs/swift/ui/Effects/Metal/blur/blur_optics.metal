#include <metal_stdlib>

#include "blur/blur.h"
#include "effect.h"
#include "graphics/effects/blur.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto weighed(const half4 color, const float weight) -> metal::float2x4 { return weight * metal::float2x4(float4(color), float4(1.0F)); }

static inline auto averaged(const metal::float2x4 sum) -> half4 { return half4(sum[0] / sum[1]); }

// --- [LAYERS]

static inline auto linear_taps(const Layer_site at, const shader_blur_edge edge) {
    const float2 texel(at.site.pixel);
    const float2 inset = 0.5F * metal::min(texel, at.site.bounds.zw);
    const float4 limits(at.site.bounds.xy + inset, at.site.bounds.xy + at.site.bounds.zw - inset);
    const auto sample = [limits, layer = at.layer, encoding = at.site.encoding](const float2 point) __attribute__((always_inline)) {
        return display_decoded_premultiplied(float4(layer.sample(metal::clamp(point, limits.xy, limits.zw))), encoding);
    };
    return blur_taps(sample, Blur_domain{at.site.bounds, texel, edge});
}

static inline auto linear_colors(const Layer_site at) {
    return [tap = linear_taps(at, shader_blur_edge_transparent)](const float2 point) __attribute__((always_inline)) { return tap(point, 1.0F)[0]; };
}

static inline auto displayed(const Layer_site at, const float4 color) -> half4 { return half4(display_encoded_premultiplied(color, at.site.encoding)); }

static inline auto dithered_sdr(const Layer_site at, const half4 color) -> half4 {
    const bool sdr = transferred(at.site.encoding) && metal::all(color.rgb >= 0.0H) && metal::all(color.rgb <= color.a);
    return sdr ? dithered(color, at.site.position) : color;
}

static inline auto spiralled(const Layer_site at, const float radius, const float taps, const shader_blur_edge edge) -> half4 {
    const auto filtered = [&] { return displayed(at, blur_spiral(linear_taps(at, edge), Blur_footprint{at.site.position, radius, metal::max(taps, 1.0F), 0.5F, 1.0F})); };
    return radius >= 0.25F ? filtered() : at.center();
}

// --- [BLURS]

struct Gaussian_blur {
    shader_gaussian_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        const float limit = metal::clamp(record.taps, 1.0F, 24.0F);
        const auto filtered = [&] {
            const auto tap = linear_taps(at, record.edge);
            const Blur_axis axis{record.direction, at.site.pixel, transferred(at.site.encoding) ? 1.0F : 2.0F};
            return metal::all(axis.direction == 0.0F) ? blur_spiral(tap, Blur_footprint{at.site.position, record.radius, limit, record.sigma / record.radius, 1.0F})
                                                      : blur_gaussian(tap, Blur_footprint{at.site.position, record.radius, limit, record.sigma, 1.0F}, axis);
        };
        return record.radius >= 0.25F ? displayed(at, filtered()) : at.center();
    }
};

struct Kawase_blur {
    shader_kawase_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto filtered = [&] {
            const auto tap = linear_taps(at, record.edge);
            const auto shared = [&](const float2 offset, const float share) __attribute__((always_inline)) {
                const auto sample = tap(at.site.position + offset, share);
                return sample * (record.karis == 0U ? 1.0F : karis_weight(blur_average(sample)));
            };
            const auto ring = [&](const float2 corner) __attribute__((always_inline)) { return shared(corner, 2.0F) + shared(corner + float2(-corner.y, corner.x), 1.0F); };
            const auto octant = [&](const float d, const auto... corner) __attribute__((always_inline)) { return (... + ring(float2(corner) * d)); };
            const auto pyramid = [&](const auto& self, const float stage, const metal::float2x4 sum) -> float4 {
                const float d = 0.45F * record.radius * metal::exp2(1.0F - stage);
                return stage <= record.stages ? self(self, stage + 1.0F, sum + octant(d, int2(1, 1), int2(-1, 1), int2(-1, -1), int2(1, -1))) : blur_average(sum);
            };
            return pyramid(pyramid, 1.0F, shared(float2(0.0F), 4.0F));
        };
        return record.radius >= 0.25F ? displayed(at, filtered()) : at.center();
    }
};

struct Mask_blur {
    shader_mask_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        const float radius = record.radius * blur_mask_coverage(record, at.site.position, at.site.bounds);
        const half4 color = spiralled(at, radius, record.taps, shader_blur_edge_transparent);
        return radius >= 0.25F ? dithered_sdr(at, color) : color;
    }
};

struct Field_blur {
    shader_field_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        return spiralled(at, record.radius * analytic_coverage(record.coverage, at.site.position, at.site.bounds), record.taps, record.edge);
    }

    auto operator()(const Layer_site at, const metal::texture2d<half> image) const -> half4 {
        return spiralled(at, record.radius * image_coverage(record.coverage, at.site.uv(), at.site.extent(), image), record.taps, record.edge);
    }
};

struct Backdrop_blur {
    shader_backdrop_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        const float4 tint = unpremultiply(display_decoded_premultiplied(float4(at.site.colors[0]), at.site.encoding));
        const auto filtered = [&] { return blur_spiral(linear_taps(at, shader_blur_edge_transparent), Blur_footprint{at.site.position, record.radius, record.taps, 0.55F, 1.2F}); };
        const float4 sampled = record.radius >= 0.25F ? filtered() : display_decoded_premultiplied(float4(at.center()), at.site.encoding);
        return dithered_sdr(at, displayed(at, blur_tint(sampled, record.saturation, tint)));
    }
};

struct Directional_blur {
    shader_directional_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        return record.radius >= 0.25F ? displayed(at, blur_directional(linear_colors(at), record, at.site.position, at.site.bounds)) : at.center();
    }
};

struct Spectral_blur {
    shader_spectral_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        return metal::length_squared(record.axis) >= 0.01F ? displayed(at, blur_spectral(linear_colors(at), at.site.position, record.axis)) : at.center();
    }
};

// --- [OPTICS]

struct Bokeh_blur {
    shader_bokeh_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto blurred = [&] {
            const auto outline = iris_outline(record.iris);
            const auto aperture = iris_tap(record.iris, record.fringe);
            const metal::float2x4 sum =
                radial_sum(metal::float2x4(0.0F), dithered_bearing(at.site.position), math_golden_angle, record.taps, [&](const float2 heading, const float index) {
                    const float2 point = heading * metal::sqrt((index + 0.5F) / record.taps);
                    const float4 color = float4(at.tap(point * record.radius));
                    const float luma = metal::max(rec709_luma(color.rgb), 0.0F);
                    const float4 weights = aperture(outline(point), 1.0F) * float4(float3(1.0F + record.highlights * luma * luma * luma), 1.0F);
                    return metal::float2x4(color * weights, weights);
                });
            const float4 light = safe_div(sum[0], sum[1], float4(center));
            return half4(float4(light.rgb, metal::saturate(light.a)));
        };
        return record.radius >= 0.25F ? blurred() : center;
    }
};

struct Motion_blur {
    shader_motion_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        const float jitter = ign_dither(at.site.position) - 0.5F;
        const half4 center = at.center();
        const auto exposed = [&](const float time) { return weighed(at.tap(record.velocity * (record.shutter * 0.5F * time)), 1.0F - 0.45F * metal::abs(time)); };
        const auto smeared = [&](const auto... step) { return averaged((weighed(center, 1.0F) + ... + exposed((float(step) + jitter) / 5.5F))); };
        return metal::length(record.velocity) >= 0.25F ? smeared(-5, -4, -3, -2, -1, 0, 1, 2, 3, 4, 5) : center;
    }
};

struct Kuwahara {
    shader_kuwahara record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto filtered = [&] {
            const auto slope = [&](const float2 side) { return float3(at.tap(side).rgb) - float3(at.tap(-side).rgb); };
            const float3 across = slope(float2(1.0F, 0.0F));
            const float3 down = slope(float2(0.0F, 1.0F));
            const float2 tensor = float2(metal::length_squared(across) - metal::length_squared(down), 2.0F * metal::dot(across, down));
            const float2 turn = metal::sqrt(metal::saturate(0.5F + float2(0.5F, -0.5F) * safe_div(tensor.x, metal::length(tensor), 1.0F)));
            const metal::float2x2 sector = metal::max(record.radius * 0.5F, 0.75F) * metal::float2x2(bearing(-0.11F), 2.0F * bearing(0.11F));
            const metal::float2x2 first = rotation(float2(turn.x, metal::copysign(turn.y, tensor.y))) * sector;
            const metal::float2x4 sum = radial_sum(metal::float2x4(0.0F), first, M_PI_4_F, 8.0F, [&](const metal::float2x2 spokes, const float) {
                const half4 inner = at.tap(spokes[0]);
                const half4 outer = at.tap(spokes[1]);
                const float contrast = metal::powr(5.0F * metal::distance(float3(inner.rgb), float3(outer.rgb)), record.sharpness);
                return weighed((inner + outer) * 0.5H, 1.0F / (1.0F + contrast));
            });
            return half4(safe_div(sum[0], sum[1], float4(center)));
        };
        return record.radius >= 0.75F && center.a >= 1e-4H ? filtered() : center;
    }
};

struct Sharpen {
    shader_sharpen record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 reach(record.radius, 0.0F);
        const half4 center = at.center();
        const auto sharpened = [&](const half3 north, const half3 south, const half3 west, const half3 east) {
            const half3 low = metal::min3(center.rgb, metal::min(north, south), metal::min(west, east));
            const half3 high = metal::max3(center.rgb, metal::max(north, south), metal::max(west, east));
            const half3 range = high - low;
            const half gain = half(record.gain) * (1.0H - metal::smoothstep(0.2H, 0.85H, metal::max3(range.r, range.g, range.b)));
            const half3 detail = center.rgb - 0.25H * (north + south + west + east);
            const half3 least = low - 0.05H * metal::abs(low);
            const half3 most = high + 0.05H * metal::abs(high);
            return half4(metal::clamp(center.rgb + detail * gain, least, most), center.a);
        };
        return center.a >= 1e-4H ? sharpened(at.tap(-reach.yx).rgb, at.tap(reach.yx).rgb, at.tap(-reach).rgb, at.tap(reach).rgb) : center;
    }
};

struct Denoise {
    shader_denoise record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto similar = [&](const int index) {
            const float2 cell = float2(int2(index % 3, index / 3) - 1);
            const half4 color = at.tap(cell * record.step);
            const float difference = metal::distance_squared(float3(color.rgb), float3(center.rgb));
            return weighed(color, gaussian_weight(difference + 0.2F * record.sigma * record.sigma * metal::length_squared(cell), record.sigma));
        };
        const auto denoised = [&](const auto... index) { return averaged((weighed(center, 1.0F) + ... + similar(index))); };
        return center.a >= 1e-4H ? denoised(0, 1, 2, 3, 5, 6, 7, 8) : center;
    }
};

struct Diffraction {
    shader_diffraction record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto glare = [&](const float2 offset) __attribute__((always_inline)) {
            const float3 color = float3(at.tap(offset).rgb);
            return color * metal::max(rec709_luma(color) - record.threshold, 0.0F);
        };
        const auto starred = [&] {
            const float3 sum = radial_sum(float3(0.0F), record.radius * bearing(record.rotation), M_PI_F / record.blades, 2.0F * record.blades, [&](const float2 spoke, const float) {
                return glare(0.5F * spoke) / 2.0F + glare(spoke) / 3.0F;
            });
            return screen_surface(center, half3(sum * (record.intensity / (4.0F * record.blades))));
        };
        return record.radius >= 0.5F ? starred() : center;
    }
};

struct Chromatic_fringe {
    shader_chromatic_fringe record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 shift = record.separation * (record.radial != 0U ? at.site.uv() * 2.0F - 1.0F : record.axis);
        const half4 center = at.center();
        const auto fringed = [&](const half4 red, const half4 blue) { return half4(red.r, center.g, blue.b, metal::max3(center.a, red.a, blue.a)); };
        return metal::abs(record.separation) >= 0.05F ? fringed(at.tap(shift), at.tap(-shift)) : center;
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

template [[host_name("gaussian_blur")]] [[stitchable]] decltype(layer_effect<Gaussian_blur>) layer_effect<Gaussian_blur>;
template [[host_name("kawase_blur")]] [[stitchable]] decltype(layer_effect<Kawase_blur>) layer_effect<Kawase_blur>;
template [[host_name("mask_blur")]] [[stitchable]] decltype(layer_effect<Mask_blur>) layer_effect<Mask_blur>;
template [[host_name("field_blur")]] [[stitchable]] decltype(layer_effect<Field_blur>) layer_effect<Field_blur>;
template [[host_name("masked_field_blur")]] [[stitchable]] decltype(imaged_layer_effect<Field_blur>) imaged_layer_effect<Field_blur>;
template [[host_name("backdrop_blur")]] [[stitchable]] decltype(layer_effect<Backdrop_blur>) layer_effect<Backdrop_blur>;
template [[host_name("directional_blur")]] [[stitchable]] decltype(layer_effect<Directional_blur>) layer_effect<Directional_blur>;
template [[host_name("spectral_blur")]] [[stitchable]] decltype(layer_effect<Spectral_blur>) layer_effect<Spectral_blur>;
template [[host_name("bokeh_blur")]] [[stitchable]] decltype(layer_effect<Bokeh_blur>) layer_effect<Bokeh_blur>;
template [[host_name("motion_blur")]] [[stitchable]] decltype(layer_effect<Motion_blur>) layer_effect<Motion_blur>;
template [[host_name("kuwahara")]] [[stitchable]] decltype(layer_effect<Kuwahara>) layer_effect<Kuwahara>;
template [[host_name("sharpen")]] [[stitchable]] decltype(layer_effect<Sharpen>) layer_effect<Sharpen>;
template [[host_name("denoise")]] [[stitchable]] decltype(layer_effect<Denoise>) layer_effect<Denoise>;
template [[host_name("diffraction")]] [[stitchable]] decltype(layer_effect<Diffraction>) layer_effect<Diffraction>;
template [[host_name("chromatic_fringe")]] [[stitchable]] decltype(layer_effect<Chromatic_fringe>) layer_effect<Chromatic_fringe>;

// --- [TEXTURES]

template [[host_name("image_bokeh_blur")]] [[kernel]] decltype(image_effect<Bokeh_blur>) image_effect<Bokeh_blur>;
template [[host_name("image_motion_blur")]] [[kernel]] decltype(image_effect<Motion_blur>) image_effect<Motion_blur>;
template [[host_name("image_kuwahara")]] [[kernel]] decltype(image_effect<Kuwahara>) image_effect<Kuwahara>;
template [[host_name("image_sharpen")]] [[kernel]] decltype(image_effect<Sharpen>) image_effect<Sharpen>;
template [[host_name("image_denoise")]] [[kernel]] decltype(image_effect<Denoise>) image_effect<Denoise>;
template [[host_name("image_diffraction")]] [[kernel]] decltype(image_effect<Diffraction>) image_effect<Diffraction>;
template [[host_name("image_chromatic_fringe")]] [[kernel]] decltype(image_effect<Chromatic_fringe>) image_effect<Chromatic_fringe>;
