#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "motion_layers.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_motion_layers(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::array<metal::texture2d<float>, imaging_motion_layer_limit> pictures [[texture(1)]],
    constant imaging_motion_layer* const layers [[buffer(0)]],
    constant uint& count [[buffer(1)]],
    constant float& seconds [[buffer(2)]]) {
    struct Joined {
        float3 way;
        float confidence;
        bool cut;
    };

    const uint2 position = grid_position();
    const float2 frame = float2(texture_extent(output));
    const Joined joined = fold(Steps<imaging_motion_layer_limit>(count), Joined{float3(0.0F), 0.0F, false}, [&](const uint index, const Joined held) {
        const imaging_motion_layer layer = layers[index];
        const float2 at = shading::sample_position(position) - frame * float2(layer.corner);
        const auto reader = shading::Motion_reader::over(pictures[index], layer.field, frame * float2(layer.extent));
        const shading::Motion found = reader(at, layer.share * seconds);
        const float3 own = found.confidence * float3(found.offset, found.recession);
        const float below = (1.0F - found.confidence) * held.confidence;
        const float known = found.confidence + below;
        const float3 way = layer.join == imaging_motion_join_added ? held.way + own : safe_div(own + below * held.way, float3(known));
        return Joined{way, known, held.cut || reader.cut(at, seconds)};
    });
    output.write(float4(joined.way.xy, joined.confidence > 0.0F ? joined.confidence : -float(joined.cut), joined.way.z), position);
}
