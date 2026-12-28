#import <Metal/Metal.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <expected>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "primitives.hpp"
#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"
#include "rhino/geometry.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/drawing/shaders.hpp"
#include "rhino/widgets/drawing/uniforms.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/motion/scalars.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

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

auto draw_effect(Scene& state, const Reader& reader, const rhino_field& field, const Resolved_style& style, viewport::Depth_test::Shown shown, const View& view, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error> {
    const ON_Plane plane = *values::plane_of(field.plane);
    const ON_Xform model = pipeline.ModelTransform();
    const std::array outline{ON_2dPoint{field.left, field.bottom}, ON_2dPoint{field.right, field.bottom}, ON_2dPoint{field.right, field.top}, ON_2dPoint{field.left, field.top}};
    const auto clipping = clip_planes(pipeline);
    const auto footprint = clipped_field(outline, model, plane, std::span{clipping});
    const auto shade = [&](Shaders& shaders, const viewport::Pass& pass) {
        const auto encode = [&](const ON_Xform& projection) {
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
            const simd_float4 tint = rgba(with_opacity(style.fill, style.opacity));
            const auto corner = [&](const ON_2dPoint& at) {
                const ON_3dPoint world = model * plane.PointAt(at.x, at.y);
                return rhino_widget_surface_vertex{.clip = clipped(projection * ON_4dPoint{world}), .world = packed(world), .plane = {static_cast<float>(at.x), static_cast<float>(at.y)}};
            };
            const auto fan = [first = corner(footprint.front()), &corner](const ON_2dPoint& from, const ON_2dPoint& to) { return std::array{first, corner(from), corner(to)}; };
            const auto vertices = footprint | std::views::drop(1U) | std::views::pairwise_transform(fan) | std::views::join | std::ranges::to<std::vector>();
            return shaders.pipelines()
                .bind(pass, shaders.surface((__bridge id<MTLFunction>)field.program), {.shown = shown})
                .and_then([&] { return scalars.empty() ? values::all() : viewport::bind_bytes(pass.encoder, std::as_bytes(std::span{scalars}), MTLRenderStageFragment, 1U); })
                .and_then([&] {
                    [pass.encoder setFragmentBytes:&pointer length:sizeof(pointer) atIndex:0U];
                    [pass.encoder setFragmentBytes:&tint length:sizeof(tint) atIndex:2U];
                    return draw_surface(pass.encoder, MTLPrimitiveTypeTriangle, vertices);
                });
        };
        return values::present(pass.projection(), values::Rhino_error::invalid).and_then(encode);
    };
    return footprint.size() < 3U ? values::all() : draw_shaded(state, pipeline, shade);
}

auto draw_effect(Scene& state, const Reader& reader, const rhino_burst& burst, const ON_3dPoint& at, const Resolved_style& style, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error> {
    const auto& starts = reader.list().bursts;
    const auto start = starts.find({reader.part(), burst.seed});
    const auto& frame = reader.evaluation().frame;
    const auto progress =
        start != starts.end() && !reader.evaluation().complete && frame && burst.count > 0U ? std::optional{static_cast<float>(Clock::elapsed(start->second, frame->at) / burst.span)} : std::nullopt;
    const auto scatter = [&](float elapsed) {
        const ON_3dPoint world = pipeline.ModelTransform() * at;
        const simd_float4 color = rgba(with_opacity(style.stroke, style.opacity * (1.0 - double{elapsed})));
        const double diameter = 2.0 * std::max(style.extent, style.width) * style.dpi;
        return draw_shaded(state, pipeline, [&](Shaders& shaders, const viewport::Pass& pass) {
            const auto& port = pass.metadata.get().viewport_port;
            const auto encode = [&](const ON_3dPoint& center) {
                return shaders.pipelines().bind(pass, shaders.burst()).transform([&] {
                    const rhino_widget_burst_uniforms uniforms{
                        .color = color,
                        .center = {static_cast<float>(center.x), static_cast<float>(center.y)},
                        .extent = {static_cast<float>(diameter / port.width), static_cast<float>(diameter / port.height)},
                        .seed = burst.seed,
                        .progress = elapsed,
                        .point_size = static_cast<float>(style.dpi),
                        .swelling = 3.0F,
                        .solid = 0.3F
                    };
                    [pass.encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                    [pass.encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0U];
                    [pass.encoder drawPrimitives:MTLPrimitiveTypePoint vertexStart:0U vertexCount:burst.count];
                });
            };
            return values::present(port.width > 0 && port.height > 0 ? pass.projection() : std::nullopt, values::Rhino_error::invalid).and_then([&](const ON_Xform& projection) {
                return projected(projection, world).transform(encode).value_or(values::all());
            });
        });
    };
    return progress.and_then([](float elapsed) static { return elapsed >= 0.0F && elapsed < 1.0F ? std::optional{elapsed} : std::nullopt; }).transform(scatter).value_or(values::all());
}

}
