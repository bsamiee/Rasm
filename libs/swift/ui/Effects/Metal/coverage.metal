#include <metal_stdlib>

#include "callable.h"
#include "coverage.h"
#include "graphics/effects/blur.h"
#include "graphics/effects/coverage.h"
#include "graphics/shading/fields/values.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Coverage_preview {
    shader_coverage record;

    auto operator()(const Site at) const -> float4 {
        return float4(covered(record, at, [&] { return at.center(); }));
    }
};

struct Field_shown {
    field_value held;

    auto operator()(const Site) const -> float4 { return float4(held.value); }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("coverage", Coverage_preview);
INSTANTIATE_NAMED_EFFECT("image_coverage", Coverage_preview);
INSTANTIATE_NAMED_VIEW("field_shown", Field_shown);
INSTANTIATE_NAMED_EFFECT("image_field_shown", Field_shown);

[[kernel]] void coverage_raster(
    const metal::texture2d<half, metal::access::write> output [[texture(0)]], const metal::texture2d<float> raster [[texture(1)]], constant shader_blur_raster& field [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(output));
    output.write(half4(half(blur_raster_coverage(raster, shading::sample_position(pixel) / extent, extent, field))), pixel);
}
