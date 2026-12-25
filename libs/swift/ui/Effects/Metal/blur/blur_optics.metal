#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/blur.h"
#include "graphics/imaging/filters/convolution.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer_picture {
    Layer_site at;

    auto position() const -> float2 { return at.site.position; }

    auto bounds() const -> float4 { return at.site.bounds; }

    auto pixel() const -> float { return at.site.pixel; }

    auto step(const float2) const -> float { return at.site.pixel; }

    auto stride() const -> float { return transferred(at.site.encoding) ? 1.0F : 2.0F; }

    auto gamut() const -> metal_working_gamut { return wide_gamut(at.site.encoding) ? display_p3_gamut : rec709_gamut; }

    auto original() const -> float4 { return at.site.linear(at.center()); }

    auto taps(const shader_blur_edge edge) const { return blur_taps(at.clamped_linear(), Blur_domain{bounds(), float2(pixel()), edge}); }

    auto soft(const float radius, const float sigma, const float taps_most, const shader_blur_edge edge) const -> float4 {
        return blur_disc(taps(edge), Blur_footprint{position(), radius, taps_most, sigma}, pixel());
    }

    auto measured(const shader_varying radius) const -> float {
        return varied(radius, at.place(), [&] { return at.center(); });
    }

    auto tinted(const float4 color, const shader_backdrop_blur record) const -> float4 {
        return blur_tint(color, record, unpremultiply(display_decoded_premultiplied(float4(at.site.colors[0]), at.site.encoding)));
    }

    template <typename Color>
    auto resolved(const bool active, const Color color) const -> half4 {
        return active ? at.site.shown(color()) : at.center();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto linear_taps(const Layer_site at, const shader_blur_edge edge) { return Layer_picture{at}.taps(edge); }

template <typename Record>
struct Layer_blur {
    Record record;

    auto operator()(const Layer_site at) const -> half4 { return blurred(record, Layer_picture{at}); }
};

struct Backdrop_blur {
    shader_backdrop_blur record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 color = blurred(record, Layer_picture{at});
        const bool sdr = transferred(at.site.encoding) && metal::all(color.rgb >= 0.0H) && metal::all(color.rgb <= color.a);
        const float3 lift = pixel_sequence(at.site.position, at.site.pixel).triple(0U) - 0.5F;
        return sdr ? half4(quantized_associated(float4(color), float(UCHAR_MAX), lift, [](const float3 code) { return srgb_decoded(code); })) : color;
    }
};

// --- [FILTERS]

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
            const metal::float2x4 sum = radial_sum(Steps<8U>(), metal::float2x4(0.0F), first, M_PI_4_F, [&](const metal::float2x2 spokes, const float) {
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

// --- [OPTICS]

struct Starburst {
    shader_diffraction record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto sample = linear_taps(at, shader_blur_edge_transparent);
        const device float4* const profile = at.site.items<float4>();
        const float4 center = sample(at.site.position, 1.0F)[0];
        const auto exposed = [&](const float4 light) { return bright_light(light.rgb, record.threshold * light.a, 0.0F); };
        const float3 direct = exposed(center);
        const auto starred = [&] {
            const float3 halo = fold(Steps<shader_diffraction_most_rays>(record.rays), float3(0.0F), [&](const uint ray, const float3 total) {
                const float2 axis = profile[record.taps + ray].xy;
                return fold(Steps<shader_blur_most_taps>(record.taps), total, [&](const uint tap, const float3 sum) {
                    const float4 energy = profile[tap];
                    return metal::fma(exposed(sample(at.site.position + energy.w * axis, 1.0F)[0]) - direct, energy.rgb, sum);
                });
            });
            return at.site.shown(float4(center.a > 0.0F ? center.rgb + halo : float3(0.0F), center.a));
        };
        return record.taps > 0U && record.rays > 0U ? starred() : at.center();
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_EFFECT("gaussian_blur", SwiftUI::Layer, Layer_blur<shader_gaussian_blur>);
INSTANTIATE_EFFECT("kawase_blur", SwiftUI::Layer, Layer_blur<shader_kawase_blur>);
INSTANTIATE_EFFECT("field_blur", SwiftUI::Layer, Layer_blur<shader_field_blur>);
INSTANTIATE_EFFECT("backdrop_blur", SwiftUI::Layer, Backdrop_blur);
INSTANTIATE_EFFECT("directional_blur", SwiftUI::Layer, Layer_blur<shader_directional_blur>);
INSTANTIATE_EFFECT("spectral_blur", SwiftUI::Layer, Layer_blur<shader_spectral_blur>);
INSTANTIATE_IMAGE_EFFECT("bokeh_blur", SwiftUI::Layer, Layer_blur<shader_bokeh_blur>);
INSTANTIATE_IMAGE_EFFECT("motion_blur", SwiftUI::Layer, Layer_blur<shader_motion_blur>);
INSTANTIATE_IMAGE_EFFECT("kuwahara", SwiftUI::Layer, Kuwahara);
INSTANTIATE_IMAGE_EFFECT("sharpen", SwiftUI::Layer, Sharpen);
INSTANTIATE_IMAGE_EFFECT("bilateral", SwiftUI::Layer, Bilateral);
INSTANTIATE_IMAGE_EFFECT("diffraction", SwiftUI::Layer, Starburst);
INSTANTIATE_IMAGE_EFFECT("chromatic_fringe", SwiftUI::Layer, Layer_blur<shader_chromatic_fringe>);
