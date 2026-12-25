#include "rhino/interactive/scene/effects.hpp"

#import <Metal/Metal.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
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

namespace {

auto clipped_field(std::span<const ON_2dPoint> outline, const ON_Xform& model, const ON_Plane& plane, std::span<const ON_PlaneEquation> planes) -> std::vector<ON_2dPoint> {
    const auto clip = [&](const std::vector<ON_2dPoint>& polygon, const ON_PlaneEquation& boundary) {
        const auto distance = [&](const ON_2dPoint& at) { return boundary.ValueAt(model * plane.PointAt(at.x, at.y)); };
        const auto cut = [&](const ON_2dPoint& from, const ON_2dPoint& to) {
            const double start = distance(from);
            const double finish = distance(to);
            const auto crossing = [&] { return from + (start / (start - finish)) * (to - from); };
            const bool enters = start > 0.0 && finish < 0.0;
            const bool exits = start < 0.0 && finish > 0.0;
            return std::array{enters || exits ? std::optional{crossing()} : std::nullopt, finish <= 0.0 ? std::optional{to} : std::nullopt};
        };
        const auto edges = [&] {
            return std::views::concat(std::views::single(polygon.back()), polygon) | std::views::pairwise_transform(cut) | std::views::join | std::views::join | std::ranges::to<std::vector>();
        };
        return polygon.empty() ? polygon : edges();
    };
    return std::ranges::fold_left(planes, std::vector<ON_2dPoint>{std::from_range, outline}, clip);
}

}

auto draw_effect(Scene& state, const Reader& reader, const rhino_field& field, const Look& look, Occlusion occlusion, const View& view, CRhinoDisplayPipeline& pipeline) -> bool {
    const ON_Plane plane = *values::plane_of(field.plane);
    const ON_Xform model = pipeline.ModelTransform();
    const std::array outline{ON_2dPoint{field.left, field.bottom}, ON_2dPoint{field.right, field.bottom}, ON_2dPoint{field.right, field.top}, ON_2dPoint{field.left, field.top}};
    const auto clipping = clip_planes(pipeline);
    const auto cut = clipping.Count() > 0 ? std::optional{clipped_field(outline, model, plane, std::span{clipping})} : std::nullopt;
    const auto footprint = cut ? std::span<const ON_2dPoint>{*cut} : std::span<const ON_2dPoint>{outline};
    const auto draw = [&] {
        const auto scalars = slice(reader.rows().scalars, field.scalars)
                             | std::views::transform([&](const rhino_scalar& scalar) { return static_cast<float>(evaluate(reader, scalar)); })
                             | std::ranges::to<std::vector>();
        const auto hand = reader.pointer().and_then([&](const ON_2dPoint& at) {
            ON_Line ray;
            ON_Plane surface = plane;
            double parameter{};
            const bool hit = view.viewport && surface.Transform(model) && view.viewport->GetFrustumLine(at.x, at.y, ray) && ON_Intersect(ray, surface, &parameter);
            return hit ? std::optional{ray.PointAt(parameter)} : std::nullopt;
        });
        const simd_float4 pointer =
            hand.transform([](const ON_3dPoint& point) static { return simd_float4{static_cast<float>(point.x), static_cast<float>(point.y), static_cast<float>(point.z), 1.0F}; })
                .value_or(simd_float4{});
        const simd_float4 tint = rgba(with_opacity(look.fill, look.opacity));
        const auto encode = [&](id<MTLRenderCommandEncoder> encoder, const ON_Xform& projection) {
            const auto corner = [&](const ON_2dPoint& at) {
                const ON_3dPoint world = model * plane.PointAt(at.x, at.y);
                return Surface_vertex{.clip = clipped(projection * ON_4dPoint{world}), .world = packed(world), .plane = {static_cast<float>(at.x), static_cast<float>(at.y)}};
            };
            const auto quad = [&] {
                draw_surface(encoder, {corner(outline[0]), corner(outline[1]), corner(outline[3]), corner(outline[2])});
                return true;
            };
            const auto triangles = [&] {
                const Surface_vertex first = corner(footprint.front());
                const auto fan = [&](const ON_2dPoint& from, const ON_2dPoint& to) { return std::array{first, corner(from), corner(to)}; };
                const auto vertices = footprint | std::views::drop(1U) | std::views::pairwise_transform(fan) | std::views::join | std::ranges::to<std::vector>();
                return draw_surface(encoder, std::span<const Surface_vertex>{vertices});
            };
            [encoder setFragmentBytes:&pointer length:sizeof(pointer) atIndex:0U];
            [encoder setFragmentBytes:&tint length:sizeof(tint) atIndex:2U];
            return cut ? triangles() : quad();
        };
        return draw_in_pass(state, pipeline, [&](const Render_pass& pass) {
            return pass.projection()
                .and_then([&](const ON_Xform& projection) {
                    return pass.bound((__bridge id<MTLFunction>)field.program, occlusion)
                        .and_then([&](id<MTLRenderCommandEncoder> encoder) { return bind_rows(encoder, std::as_bytes(std::span{scalars}), 1U); })
                        .transform([&](id<MTLRenderCommandEncoder> encoder) { return encode(encoder, projection); });
                })
                .value_or(false);
        });
    };
    return footprint.size() < 3U || draw();
}

auto draw_effect(Scene& state, const Reader& reader, const rhino_burst& burst, const ON_3dPoint& at, const Look& look, const View&, CRhinoDisplayPipeline& pipeline) -> bool {
    const auto& starts = reader.list().bursts;
    const auto start = starts.find({reader.part(), burst.seed});
    const auto& frame = reader.evaluation().frame;
    const auto progress =
        start != starts.end() && !reader.evaluation().complete && frame && burst.count > 0U ? std::optional{static_cast<float>(Clock::elapsed(start->second, frame->at) / burst.span)} : std::nullopt;
    const auto scatter = [&](float elapsed) {
        const ON_3dPoint world = pipeline.ModelTransform() * at;
        const simd_float4 color = rgba(with_opacity(look.stroke, look.opacity * (1.0 - double{elapsed})));
        return draw_in_pass(state, pipeline, [&](const Render_pass& pass) {
            const auto& port = pass.metadata.get().viewport_port;
            const auto encode = [&](const ON_3dPoint& center) {
                const double diameter = 2.0 * std::max(look.extent, look.width) * look.dpi;
                const Burst_uniforms uniforms{
                    .color = color,
                    .center = {static_cast<float>(center.x), static_cast<float>(center.y)},
                    .extent = {static_cast<float>(diameter / port.width), static_cast<float>(diameter / port.height)},
                    .seed = burst.seed,
                    .progress = elapsed,
                    .point_size = static_cast<float>(look.dpi),
                    .swelling = 3.0F,
                    .solid = 0.3F
                };
                return pass.bound(Fragment::burst_fragment).transform([&](id<MTLRenderCommandEncoder> encoder) {
                    [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                    [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                    [encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0U vertexCount:burst.count];
                    return true;
                });
            };
            const auto submit = [&](const ON_Xform& projection) {
                return projected(projection, world).transform([&](const ON_3dPoint& center) { return encode(center).value_or(false); }).value_or(true);
            };
            return port.width > 0 && port.height > 0 && pass.projection().transform(submit).value_or(false);
        });
    };
    return progress.transform([&](float elapsed) { return elapsed < 0.0F || elapsed >= 1.0F || scatter(elapsed); }).value_or(true);
}

}
