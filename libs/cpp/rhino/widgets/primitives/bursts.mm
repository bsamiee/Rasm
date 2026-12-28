#include "bursts.hpp"

#import <Metal/Metal.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <optional>

#include "rhino/widgets/drawing/effects.hpp"
#include "rhino/widgets/drawing/shaders.hpp"
#include "rhino/widgets/drawing/views.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/readers.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/styles/styles.hpp"
#include "rhino/widgets/styles/transitions.hpp"

namespace rhino::widgets {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto draw_effect(Scene& state, const Reader& reader, const rhino_burst& burst, const ON_3dPoint& at, const Resolved_style& style, const View&, CRhinoDisplayPipeline& pipeline) -> bool {
    const auto& starts = reader.list().bursts;
    const auto start = starts.find({reader.part(), burst.seed});
    const auto& frame = reader.evaluation().frame;
    const auto progress =
        start != starts.end() && !reader.evaluation().complete && frame && burst.count > 0U ? std::optional{static_cast<float>(Clock::elapsed(start->second, frame->at) / burst.span)} : std::nullopt;
    const auto scatter = [&](float elapsed) {
        const ON_3dPoint world = pipeline.ModelTransform() * at;
        const simd_float4 color = rgba(with_opacity(style.stroke, style.opacity * (1.0 - double{elapsed})));
        return draw_in_pass(state, pipeline, [&](const Render_pass& pass) {
            const auto& port = pass.metadata.get().viewport_port;
            const auto encode = [&](const ON_3dPoint& center) {
                const double diameter = 2.0 * std::max(style.extent, style.width) * style.dpi;
                const Burst_uniforms uniforms{
                    .color = color,
                    .center = {static_cast<float>(center.x), static_cast<float>(center.y)},
                    .extent = {static_cast<float>(diameter / port.width), static_cast<float>(diameter / port.height)},
                    .seed = burst.seed,
                    .progress = elapsed,
                    .point_size = static_cast<float>(style.dpi),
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
