#include <metal_stdlib>

#include "comparison.h"
#include "graphics/effects/visualization.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "visualization.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto output_place(const uint2 pixel, const float2 extent) -> float2 { return shading::sample_position(pixel) / extent; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void image_oklab(
    const metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::read> source [[texture(1)]], const uint2 gid [[thread_position_in_grid]]) {
    output.write(oklab_premultiplied(source.read(gid), shading_color_encoding{}), gid);
}

[[kernel]] void image_compare(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> first [[texture(1)]],
    const metal::texture2d<float> second [[texture(2)]],
    constant shader_image_comparison& record [[buffer(0)]],
    constant float4* const colors [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    const Comparison comparison{record};
    const float2 extent = float2(texture_extent(output));
    const float2 at = output_place(gid, extent);
    const float2 other = comparison.aligned(at);
    const auto tapped = [&](const metal::texture2d<float> picture, const float2 center) {
        return [=, texel = 1.0F / float2(texture_extent(picture))](const float2 shift) { return picture.sample(lookup, center + shift * texel); };
    };
    const auto divided = [&] { return metal::mix(first.sample(lookup, at), second.sample(lookup, other), comparison.behind(at, 1.0F / extent)); };
    const auto compared = [&] { return premultiply(ramp_sample(colors, 0U, record.colors, 0.0F, comparison.level(tapped(first, at), tapped(second, other)))); };
    output.write(record.mode == shader_comparison_mode_split ? divided() : compared(), gid);
}
