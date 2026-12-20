#include "rhino/interactive/scene/effects.hpp"

#import <Metal/Metal.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/projections.hpp"
#include "rhino/interactive/scene/shaders.hpp"
#include "rhino/values/geometry.hpp"

namespace rhino::interactive::scene {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_effect(Scene& state, const Reader& reader, const rhino_field& field, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    const ON_Plane plane = *values::plane_of(field.plane);
    const ON_Xform model = pipeline.ModelTransform();
    const auto scalars =
        slice(reader.rows().scalars, field.scalars) | std::views::transform([&](const rhino_scalar& scalar) { return static_cast<float>(evaluate(reader, scalar)); }) | std::ranges::to<std::vector>();
    const auto hand = reader.pointer().and_then([&](const ON_2dPoint& at) {
        ON_Line ray;
        ON_Plane surface = plane;
        double parameter{};
        const bool hit = view.viewport && surface.Transform(model) && view.viewport->GetFrustumLine(at.x, at.y, ray) && ON_Intersect(ray, surface, &parameter);
        return hit ? std::optional{ray.PointAt(parameter)} : std::nullopt;
    });
    const simd_float4 pointer =
        hand.transform([](const ON_3dPoint& point) static { return simd_float4{static_cast<float>(point.x), static_cast<float>(point.y), static_cast<float>(point.z), 1.0F}; }).value_or(simd_float4{});
    const simd_float4 tint = rgba(with_opacity(look.fill, look.opacity));
    const auto fill = [&](const ON_Xform& clip, id<MTLRenderCommandEncoder> encoder) {
        const auto corner = [&](double across, double up) {
            const ON_3dPoint world = model * plane.PointAt(across, up);
            return Surface_vertex{.clip = clipped(clip * ON_4dPoint{world}), .world = packed(world), .plane = {static_cast<float>(across), static_cast<float>(up)}};
        };
        [encoder setFragmentBytes:&pointer length:sizeof(pointer) atIndex:0U];
        [encoder setFragmentBytes:&tint length:sizeof(tint) atIndex:2U];
        draw_surface(encoder, {corner(field.left, field.bottom), corner(field.right, field.bottom), corner(field.left, field.top), corner(field.right, field.top)});
    };
    std::ranges::for_each(view.projection.clip, [&](const ON_Xform& clip) {
        const auto ready = render_pass_of(state, pipeline)
                               .and_then([&](const Render_pass& pass) { return pass.bound((__bridge id<MTLFunction>)field.program, occlusion); })
                               .and_then([&](id<MTLRenderCommandEncoder> encoder) { return bind_rows(encoder, std::as_bytes(std::span{scalars}), 1U); });
        std::ranges::for_each(ready, [&](id<MTLRenderCommandEncoder> encoder) { fill(clip, encoder); });
    });
}

auto draw_effect(Scene& state, const Reader& reader, const rhino_burst& burst, const ON_3dPoint& at, const Look& look, const View& view, CRhinoDisplayPipeline& pipeline) -> void {
    const auto& starts = reader.list().bursts;
    const auto start = starts.find({reader.part(), burst.seed});
    const auto& frame = reader.evaluation().frame;
    const auto progress =
        start != starts.end() && !reader.evaluation().complete && frame && burst.count > 0U ? std::optional{static_cast<float>(Clock::elapsed(start->second, frame->at) / burst.span)} : std::nullopt;
    const auto scatter = [&](const ON_2dPoint& origin, float elapsed) {
        const simd_float2 center = clipped(view, origin);
        const double radius = std::max(look.extent, look.width) * look.dpi;
        const Burst_uniforms uniforms{
            .center = center, .extent = clipped(view, origin + ON_2dVector{radius, -radius}) - center, .seed = burst.seed, .progress = elapsed, .weight = static_cast<float>(look.dpi)
        };
        const simd_float4 color = rgba(with_opacity(look.stroke, look.opacity * (1.0 - double{elapsed})));
        std::ranges::for_each(render_pass_of(state, pipeline).and_then([](const Render_pass& pass) static { return pass.bound(Fragment::dust); }), [&](id<MTLRenderCommandEncoder> encoder) {
            [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
            [encoder setFragmentBytes:&color length:sizeof(color) atIndex:0U];
            [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0U vertexCount:burst.count];
        });
    };
    std::ranges::for_each(progress.and_then([](float elapsed) static { return elapsed < 1.0F ? std::optional{elapsed} : std::nullopt; }),
        [&](float elapsed) { std::ranges::for_each(screen_point(view.device, pipeline.ModelTransform() * at), [&](const ON_2dPoint& origin) { scatter(origin, elapsed); }); });
}

}
