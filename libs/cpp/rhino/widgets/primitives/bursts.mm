#include "bursts.hpp"

#import <Metal/Metal.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <expected>
#include <optional>

#include "burst_uniforms.hpp"
#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/drawing/shaders.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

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
