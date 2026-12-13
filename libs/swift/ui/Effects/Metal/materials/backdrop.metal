#include "materials/backdrop.h"

// --- [COMPOSITION] -----------------------------------------------------------------------

[[kernel]] void generate_backdrop(metal::texture2d<float, metal::access::write> target [[texture(0)]], const device float* const values [[buffer(0)]], const uint2 pixel [[thread_position_in_grid]]) {
    const Surface_words words{values};
    const float width = words[3].y;
    const float2 extent = float2(target.get_width(), target.get_height()) * width;
    const float4 color = backdrop_color(backdrop_at(words, (float2(pixel) + 0.5F) * width, extent, width));
    target.write(premultiply(float4(display_encoded(color.rgb, uint(words[3].x)), color.a)), pixel);
}
