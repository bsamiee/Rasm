#include <metal_stdlib>

#include "blur/blur.h"
#include "effect.h"
#include "graphics/effects/blur.h"
#include "graphics/imaging/optics/convolution.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LAYERS]

static inline auto linear_taps(const Layer_site at, const shader_blur_edge edge) { return blur_taps(at.clamped_linear(), Blur_domain{at.site.bounds, float2(at.site.pixel), edge}); }

static inline auto dithered_sdr(const Layer_site at, const half4 color) -> half4 {
    const bool sdr = transferred(at.site.encoding) && metal::all(color.rgb >= 0.0H) && metal::all(color.rgb <= color.a);
    return sdr ? dithered(color, at.site.position) : color;
}

static inline auto spiralled(const Layer_site at, const float radius, const float taps, const shader_blur_edge edge) -> half4 {
    const auto filtered = [&] { return at.site.shown(blur_spiral(linear_taps(at, edge), Blur_footprint{at.site.position, radius, metal::max(taps, 1.0F), 0.5F})); };
    return radius >= 0.25F ? filtered() : at.center();
}

// --- [BLURS]

struct Gaussian_blur {
    shader_gaussian_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        const float limit = metal::clamp(record.taps, 1.0F, float(shader_blur_tap_limit));
        const auto filtered = [&] {
            const auto tap = linear_taps(at, record.edge);
            const Blur_axis axis{record.direction, at.site.pixel, transferred(at.site.encoding) ? 1.0F : 2.0F};
            return metal::all(axis.direction == 0.0F) ? blur_spiral(tap, Blur_footprint{at.site.position, record.radius, limit, record.sigma / record.radius})
                                                      : blur_gaussian(tap, Blur_footprint{at.site.position, record.radius, limit, record.sigma}, axis);
        };
        return record.radius >= 0.25F ? at.site.shown(filtered()) : at.center();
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
            const auto pyramid = fold(0U, uint(record.stages), 1U, shared(float2(0.0F), 4.0F), [&](const uint stage, const metal::float2x4 sum) {
                const float radius = 0.45F * record.radius * metal::fast::exp2(-float(stage));
                return sum + octant(radius, int2(1, 1), int2(-1, 1), int2(-1, -1), int2(1, -1));
            });
            return blur_average(pyramid);
        };
        return record.radius >= 0.25F ? at.site.shown(filtered()) : at.center();
    }
};

struct Field_blur {
    shader_field_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        return spiralled(at, metal::abs(varied(record.radius, at.place(), [&] { return at.center(); })), record.taps, record.edge);
    }
};

struct Backdrop_blur {
    shader_backdrop_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        const float4 tint = unpremultiply(display_decoded_premultiplied(float4(at.site.colors[0]), at.site.encoding));
        const auto filtered = [&] { return blur_spiral(linear_taps(at, shader_blur_edge_normalize), Blur_footprint{at.site.position, record.radius, record.taps, record.falloff}); };
        const float4 sampled = record.radius >= 0.25F ? filtered() : display_decoded_premultiplied(float4(at.center()), at.site.encoding);
        return dithered_sdr(at, at.site.shown(blur_tint(sampled, record, tint)));
    }
};

struct Directional_blur {
    shader_directional_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        return record.radius >= 0.25F
                   ? at.site.shown(blur_streak(linear_taps(at, record.edge), at.site.position, blur_direction(record, at.site.position, at.site.bounds), at.site.pixel, record.taper, record.taps))
                   : at.center();
    }
};

struct Spectral_blur {
    shader_spectral_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        return metal::length_squared(record.axis) >= 0.01F ? at.site.shown(blur_spectral(linear_taps(at, record.edge), at.site.position, record.axis, at.site.pixel, record.taps)) : at.center();
    }
};

// --- [OPTICS]

struct Bokeh_blur {
    shader_bokeh_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        const float radius = metal::abs(varied(record.radius, at.place(), [&] { return at.center(); }));
        const auto blurred = [&] {
            const float inv_pixel = 1.0F / at.site.pixel;
            const float radius_pixels = radius * inv_pixel;
            const float inv_taps = 1.0F / record.taps;
            const auto outline = iris_outline(record.iris);
            const auto aperture = iris_tap(record.iris, record.fringe);
            const float2 radial = 2.0F * (at.site.uv() - 0.5F);
            const auto vignetted = iris_cat_eye(record.iris, radial * record.cat_eye);
            const float2 axes(1.0F / record.iris.squeeze, 1.0F);
            const float2 first = bearing(record.swirl * metal::fast::length(radial));
            const auto tap = linear_taps(at, shader_blur_edge_clamp);
            const auto total = radial_sum(metal::float2x4(0.0F), first, math_golden_angle, record.taps, [&](const float2 heading, const float index) {
                const float2 offset = axes * heading * (radius * metal::fast::sqrt((index + 0.5F) * inv_taps));
                const float2 offset_pixels = offset * inv_pixel;
                const float4 color = tap(at.site.position + offset, 1.0F)[0];
                const float luma = metal::max(straight_luma(color), 0.0F);
                const float gain = 1.0F + record.highlights * luma;
                const float4 clipped = record.cat_eye > 0.0F ? vignetted(offset_pixels, float4(radius_pixels)) : float4(1.0F);
                const float4 weights = aperture(outline(offset_pixels), radius_pixels) * clipped * float4(float3(gain), 1.0F);
                return metal::float2x4(color * weights, weights);
            });
            const float4 light = safe_div(total[0], total[1], at.site.linear(at.center()));
            return at.site.shown(float4(light.rgb, metal::saturate(light.a)));
        };
        return radius >= 0.25F ? blurred() : at.center();
    }
};

struct Motion_blur {
    shader_motion_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 travel = record.velocity * (record.shutter * 0.5F);
        const auto exposed = [&] { return at.site.shown(blur_streak(linear_taps(at, shader_blur_edge_clamp), at.site.position, travel, at.site.pixel, record.taper, record.taps)); };
        return metal::length_squared(travel) >= 0.0625F ? exposed() : at.center();
    }
};

struct Kuwahara {
    shader_kuwahara record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const float radius = metal::abs(varied(record.radius, at.place(), [&] { return center; }));
        const auto filtered = [&] {
            const auto tap = linear_taps(at, shader_blur_edge_clamp);
            const auto sample = [&](const float2 offset) { return tap(at.site.position + offset, 1.0F)[0]; };
            const auto slope = [&](const float2 side) { return sample(side).rgb - sample(-side).rgb; };
            const float3 across = slope(float2(1.0F, 0.0F));
            const float3 down = slope(float2(0.0F, 1.0F));
            const float2 tensor = float2(metal::length_squared(across) - metal::length_squared(down), 2.0F * metal::dot(across, down));
            const float tensor_length = metal::fast::length(tensor);
            const float2 turn = metal::fast::sqrt(metal::saturate(0.5F + float2(0.5F, -0.5F) * safe_div(tensor.x, tensor_length, 1.0F)));
            const float anisotropy = metal::saturate(tensor_length);
            const float stretch = 1.0F + record.eccentricity * anisotropy;
            const metal::float2x2 sector = metal::max(radius * 0.5F, 0.75F) * metal::float2x2(bearing(-0.11F), 2.0F * bearing(0.11F));
            const metal::float2x2 ellipse(float2(1.0F / stretch, 0.0F), float2(0.0F, stretch));
            const metal::float2x2 first = rotation(float2(turn.x, metal::copysign(turn.y, tensor.y))) * ellipse * sector;
            const metal::float2x4 sum = radial_sum(metal::float2x4(0.0F), first, M_PI_4_F, 8.0F, [&](const metal::float2x2 spokes, const float) {
                const float4 inner = sample(spokes[0]);
                const float4 outer = sample(spokes[1]);
                const float contrast = metal::fast::powr(5.0F * metal::fast::distance(inner.rgb, outer.rgb), record.sharpness);
                const float weight = 1.0F / (1.0F + contrast);
                return metal::float2x4(0.5F * weight * (inner + outer), float4(weight));
            });
            return at.site.shown(safe_div(sum[0], sum[1], at.site.linear(center)));
        };
        return radius >= 0.75F && center.a >= 1e-4H ? filtered() : center;
    }
};

struct Sharpen {
    Adaptive_sharpen_parameters record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const float4 sharpened = adaptively_sharpened(at.site.linear(center), record, [&](const float2 offset) { return at.site.linear(at.clamped(at.site.position + offset)); });
        return at.site.shown(sharpened);
    }
};

struct Bilateral {
    shader_bilateral record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto filtered = [&] {
            const float4 central = at.site.linear(center);
            const float4 guide = unpremultiply(central);
            const auto similar = [&](const int index) {
                const float2 cell = float2(int2(index % 3, index / 3) - 1);
                const float4 color = at.site.linear(at.clamped(at.site.position + cell * record.step));
                const float4 delta = unpremultiply(color) - guide;
                const float contrast = metal::length_squared(delta.rgb) * metal::min(color.a, guide.a) + delta.a * delta.a;
                const float weight = gaussian_weight(contrast + 0.2F * record.sigma * record.sigma * metal::length_squared(cell), record.sigma);
                return weight * metal::float2x4(color, float4(1.0F));
            };
            const auto denoised = [&](const auto... index) { return (metal::float2x4(central, float4(1.0F)) + ... + similar(index)); };
            return at.site.shown(blur_average(denoised(0, 1, 2, 3, 5, 6, 7, 8)));
        };
        return center.a > 0.0H && record.step > 0.0F ? filtered() : center;
    }
};

struct Diffraction {
    shader_diffraction record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto sample = linear_taps(at, shader_blur_edge_transparent);
        const device float4* const profile = at.site.items<float4>();
        const float4 center = sample(at.site.position, 1.0F)[0];
        const float3 direct = bright_light(center.rgb, record.threshold * center.a, 0.0F);
        const auto starred = [&] {
            const float3 halo = fold(0U, record.rays, 1U, float3(0.0F), [&](const uint ray, const float3 total) {
                const float2 axis = profile[record.taps + ray].xy;
                return fold(0U, record.taps, 1U, total, [&](const uint tap, const float3 sum) {
                    const float4 energy = profile[tap];
                    const float4 light = sample(at.site.position + energy.w * axis, 1.0F)[0];
                    const float3 exposed = bright_light(light.rgb, record.threshold * light.a, 0.0F);
                    return metal::fma(exposed - direct, energy.rgb, sum);
                });
            });
            return at.site.shown(float4(center.a > 0.0F ? center.rgb + halo : float3(0.0F), center.a));
        };
        return record.taps > 0U && record.rays > 0U ? starred() : at.center();
    }
};

struct Chromatic_fringe {
    shader_chromatic_fringe record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 radial = at.site.uv() * 2.0F - 1.0F;
        const float radius = metal::fast::length(radial);
        const float2 axis = metal::any(record.axis != 0.0F) ? record.axis : radius > 0.0F ? radial * (metal::fast::powr(radius * M_SQRT1_2_F, record.order) / radius) : float2(0.0F);
        const float2 shift = record.separation * axis;
        return metal::length_squared(shift) >= 0.01F ? at.site.shown(blur_spectral(linear_taps(at, shader_blur_edge_clamp), at.site.position, shift, at.site.pixel, record.taps)) : at.center();
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

INSTANTIATE_EFFECT("gaussian_blur", SwiftUI::Layer, Gaussian_blur);
INSTANTIATE_EFFECT("kawase_blur", SwiftUI::Layer, Kawase_blur);
INSTANTIATE_EFFECT("field_blur", SwiftUI::Layer, Field_blur);
INSTANTIATE_EFFECT("backdrop_blur", SwiftUI::Layer, Backdrop_blur);
INSTANTIATE_EFFECT("directional_blur", SwiftUI::Layer, Directional_blur);
INSTANTIATE_EFFECT("spectral_blur", SwiftUI::Layer, Spectral_blur);
INSTANTIATE_IMAGE_EFFECT("bokeh_blur", SwiftUI::Layer, Bokeh_blur);
INSTANTIATE_IMAGE_EFFECT("motion_blur", SwiftUI::Layer, Motion_blur);
INSTANTIATE_IMAGE_EFFECT("kuwahara", SwiftUI::Layer, Kuwahara);
INSTANTIATE_IMAGE_EFFECT("sharpen", SwiftUI::Layer, Sharpen);
INSTANTIATE_IMAGE_EFFECT("bilateral", SwiftUI::Layer, Bilateral);
INSTANTIATE_IMAGE_EFFECT("diffraction", SwiftUI::Layer, Diffraction);
INSTANTIATE_IMAGE_EFFECT("chromatic_fringe", SwiftUI::Layer, Chromatic_fringe);
