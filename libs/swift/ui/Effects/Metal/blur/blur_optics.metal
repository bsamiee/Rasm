#include <metal_stdlib>

#include "callable.h"
#include "graphics/effects/blur.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/filters/sharpening.h"
#include "graphics/imaging/painting/kuwahara.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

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
        const float4 sharpened = sharpened_detail(at.site.linear(center), record, [&](const float2 offset) { return at.site.linear(at.clamped(at.site.position + offset)); });
        return at.site.shown(sharpened);
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("kuwahara", Kuwahara);
INSTANTIATE_NAMED_VIEW("sharpen", Sharpen);
