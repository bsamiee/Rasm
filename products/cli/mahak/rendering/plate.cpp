#include <algorithm>

#include "graphics/materials/program.h"

// --- [VALUES] --------------------------------------------------------------------------

#undef MATERIAL_STAGE
#undef MATERIAL_FIELD_STAGE
#undef MATERIAL_JOIN
#define MATERIAL_STAGE(stage)
#define MATERIAL_FIELD_STAGE(stage)
#define MATERIAL_JOIN(stage)

#include "presets.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Sample {
    material_texel texel;
    float4 appearance;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#include "chain.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" [[gnu::visibility("default")]] const uint sample_lanes = sizeof(Sample) / sizeof(float);

extern "C" [[gnu::visibility("default")]] void texels_formed(const packed_float2* const points, const uint count, const float width, Sample* const samples) {
    std::transform(points, points + count, samples, [width](const packed_float2 point) -> Sample {
        const auto texel = texel_of(formed(unformed({float3(float2(point), 0.0F), float3(width, 0.0F, 0.0F), float3(0.0F, width, 0.0F)})), 1.0F);
        const auto row = [&](const uint index) { return reinterpret_cast<const float4*>(&texel)[index]; };
        return {texel, float4(property_value(row, material_property_color).rgb, property_value(row, material_property_resolved_roughness).x)};
    });
}
