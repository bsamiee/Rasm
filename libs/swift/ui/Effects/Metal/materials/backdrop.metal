#include "materials/backdrop.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constant uint backdrop_kind [[function_constant(0)]];

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void generate_backdrop(metal::texture2d<float, metal::access::write> target [[texture(0)]], const device float* const values [[buffer(0)]], const uint2 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const float width = words[3].y;
    const float2 extent = float2(target.get_width(), target.get_height()) * width;
    const Backdrop backdrop = backdrop_at(words, (float2(pixel) + 0.5F) * width, extent, width);
    const float4 color = backdrop_color(is_function_constant_defined(backdrop_kind) ? Backdrop_kind(backdrop_kind) : backdrop.kind(), backdrop);
    target.write(premultiply(float4(display_encoded(color.rgb, uint(words[3].x)), color.a)), pixel);
}
