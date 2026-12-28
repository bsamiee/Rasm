#include "graphics/imaging/camera/aperture.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void iris_points(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_iris_parameters& iris [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    output.write(float4(iris_point(iris, (float2(position) + 0.5F) / float2(output.get_width(), output.get_height())), 0.0F, 1.0F), position);
}
