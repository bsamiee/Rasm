#include <metal_stdlib>

#include "callable.h"
#include "graphics/effects/blur.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/filters/convolution.h"
#include "graphics/imaging/painting/kuwahara.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Layer>
struct Layer_picture {
    Layer_site<Layer> at;

    auto position() const -> float2 { return at.site.position; }

    auto bounds() const -> float4 { return at.site.bounds; }

    auto pixel() const -> float { return at.site.pixel; }

    auto step(const float2) const -> float { return at.site.pixel; }

    auto stride() const -> float { return at.site.encoding.transfer != shading_color_transfer_linear ? 1.0F : 2.0F; }

    auto gamut() const -> metal_working_gamut { return rec709_gamut; }

    auto original() const -> float4 { return at.site.linear(at.center()); }

    auto taps(const shader_blur_edge edge) const { return blur_taps(at.clamped_linear(), Blur_domain{bounds(), float2(pixel()), edge}); }

    auto soft(const float radius, const float sigma, const float taps_most, const shader_blur_edge edge) const -> float4 {
        return blur_disc(taps(edge), Blur_footprint{position(), radius, taps_most, sigma}, pixel());
    }

    auto measured(const shader_varying radius) const -> float {
        return varied(radius, at, [&] { return at.center(); });
    }

    auto tinted(const float4 color, const shader_backdrop_blur record) const -> float4 { return blur_tint(color, record, unpremultiply(display_decoded(float4(at.site.colors[0]), at.site.encoding))); }

    template <typename Color>
    auto resolved(const bool active, const Color color) const -> float4 {
        return active ? at.site.shown(color()) : at.center();
    }
};

template <typename Layer>
Layer_picture(Layer_site<Layer>) -> Layer_picture<Layer>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Layer>
[[gnu::always_inline]] static inline auto linear_taps(const Layer_site<Layer> at, const shader_blur_edge edge) {
    return Layer_picture{at}.taps(edge);
}

template <typename Record>
struct Layer_blur {
    Record record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        return blurred(record, Layer_picture{at});
    }
};

struct Backdrop_blur {
    shader_backdrop_blur record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float4 color = blurred(record, Layer_picture{at});
        const bool sdr = at.site.encoding.transfer != shading_color_transfer_linear && metal::all(color.rgb >= 0.0F) && metal::all(color.rgb <= color.a);
        const float3 lift = pixel_sequence(at.site.position, at.site.pixel).triple(0U) - 0.5F;
        return sdr ? quantized(color, float(UCHAR_MAX), lift, [](const float3 code) { return srgb_decoded(code); }) : color;
    }
};

// --- [FILTERS]

struct Kuwahara {
    shader_kuwahara record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float4 center = at.center();
        const float radius = metal::abs(varied(record.radius, at, [&] { return center; }));
        const auto painted = [&] {
            const auto tap = [&](const float2 offset) { return at.site.linear(at.clamped(at.site.position + offset)); };
            const auto tensor = [&](const float2 point) {
                const auto slope = [&](const float2 step) { return tap(point + step).rgb - tap(point - step).rgb; };
                const float2 step(at.site.pixel, 0.0F);
                return structure_tensor(slope(step), slope(step.yx));
            };
            const auto field = [&] {
                const float3 local = tensor(float2(0.0F));
                const float2 axis(metal::sqrt(3.0F) * record.uniformity, 0.0F);
                return record.uniformity > 0.0F ? 2.0F * local + tensor(axis) + tensor(-axis) + tensor(axis.yx) + tensor(-axis.yx) : local;
            };
            const Orientation flow = Orientation::of(record.eccentricity > 0.0F ? field() : float3(0.0F));
            const float stretch = 1.0F + record.eccentricity * flow.coherence;
            const metal::float2x2 reach(radius * stretch * flow.along, radius / stretch * float2(-flow.along.y, flow.along.x));
            return at.site.shown(brushed(Steps<shader_kuwahara_pairs>(), tap, at.site.linear(center), reach, record.sharpness));
        };
        return radius >= 0.75F * at.site.pixel && center.a > 0.0F ? painted() : center;
    }
};

struct Sharpen {
    Adaptive_sharpen_parameters record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float4 center = at.center();
        const float4 sharpened = adaptively_sharpened(at.site.linear(center), record, [&](const float2 offset) { return at.site.linear(at.clamped(at.site.position + offset)); });
        return at.site.shown(sharpened);
    }
};

// --- [OPTICS]

struct Starburst {
    shader_diffraction record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const auto sample = linear_taps(at, shader_blur_edge_transparent);
        const device float4* const profile = at.site.template items<float4>();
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

INSTANTIATE_NAMED_VIEW("kawase_blur", Layer_blur<shader_kawase_blur>);
INSTANTIATE_NAMED_VIEW("field_blur", Layer_blur<shader_field_blur>);
INSTANTIATE_NAMED_VIEW("backdrop_blur", Backdrop_blur);
INSTANTIATE_NAMED_VIEW("directional_blur", Layer_blur<shader_directional_blur>);
INSTANTIATE_NAMED_VIEW("bokeh_blur", Layer_blur<shader_bokeh_blur>);
INSTANTIATE_NAMED_VIEW("kuwahara", Kuwahara);
INSTANTIATE_NAMED_VIEW("sharpen", Sharpen);
INSTANTIATE_NAMED_VIEW("diffraction", Starburst);
