#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "selection.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_selection(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], const device Selection& selection [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const float2 place = shading::sample_position(position) / float2(texture_extent(output));
    const float4 own = picture.read(position);
    const float level =
        selected(step_after(selection), selection.terms, [&](const Selection_term term) { return metal::is_null_texture(term.key.picture) ? own : term.key.picture.sample(smooth, place); });
    output.write(float4(float3(level), 1.0F), position);
}
