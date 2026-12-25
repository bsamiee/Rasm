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

// --- [OPERATIONS] ----------------------------------------------------------------------

#include "chain.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" [[gnu::visibility("default")]] const uint texel_size = sizeof(material_texel);

extern "C" [[gnu::visibility("default")]] void texels_formed(const packed_float2* const points, const uint count, const float width, material_texel* const texels) {
    std::transform(points, points + count, texels, [=](const packed_float2 point) {
        return texel_of(formed(unformed({float3(float2(point), 0.0F), float3(width, 0.0F, 0.0F), float3(0.0F, width, 0.0F)})), 1.0F);
    });
}
