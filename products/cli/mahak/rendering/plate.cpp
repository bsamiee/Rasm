#include <algorithm>

#include "graphics/materials/forming.h"
#include "graphics/materials/loss.h"
#include "graphics/shading/surfaces/substances.h"

// --- [VALUES] --------------------------------------------------------------------------

#undef INSTANTIATE
#define INSTANTIATE(...)

#include "presets.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Sample {
    material_texel texel;
    float4 appearance;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Event>
[[gnu::always_inline]] static inline auto worn_by(const Surface_state held, const Event event) -> Surface_state {
    const Dual<2> taken = event.lost(held).depth;
    return event(lowered(held, taken), taken);
}

template <typename Event>
    requires(Event::moves)
[[gnu::always_inline]] static inline auto worn_by(const Surface_state held, const Event event) -> Surface_state {
    return event(lowered(held, event.lost(held).depth), held);
}

#include "chain.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" [[gnu::visibility("default")]] const uint sample_lanes = sizeof(Sample) / sizeof(float);

extern "C" [[gnu::visibility("default")]] void texels_formed(const packed_float2* const points, const uint count, const float width, Sample* const samples) {
    std::transform(points, points + count, samples, [width](const packed_float2 point) -> Sample {
        const auto texel = texel_of(formed(unformed({float3(float2(point), 0.0F), float3(width, 0.0F, 0.0F), float3(0.0F, width, 0.0F)})), 1.0F);
        const auto row = [&](const uint index) { return reinterpret_cast<const float4*>(&texel)[index]; };
        return {texel, float4(property_value(row, material_property_color).rgb, property_value(row, material_property_joined_roughness).x)};
    });
}
