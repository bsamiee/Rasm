#include "graphics/materials/program.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Step {
    void (*form)(const void*, Surface_state*, std::size_t);
    const void* record;
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" [[gnu::visibility("default")]] void plate_row(
    const Step* const steps, const uint count, const float* const origin, const float texel, const uint side, const uint y, Surface_state* const states, float* const rows) {
    for (uint x = 0U; x < side; ++x) {
        states[x] = unformed({float3((float2(float(x), float(y)) + 0.5F) * texel, 0.0F) + float3(origin[0], origin[1], 0.0F), float3(texel, 0.0F, 0.0F), float3(0.0F, texel, 0.0F)});
    }
    for (uint step = 0U; step < count; ++step) {
        steps[step].form(steps[step].record, states, side);
    }
    for (uint x = 0U; x < side; ++x) {
        const material_texel held = texel_of(states[x], 1.0F);
        const float* const values = reinterpret_cast<const float*>(&held);
        for (uint lane = 0U; lane < sizeof(held) / sizeof(float); ++lane) {
            rows[(std::size_t(lane / 4U * side + y) * side + x) * 4U + lane % 4U] = values[lane];
        }
    }
}

extern "C" [[gnu::visibility("default")]] const uint plate_state_size = sizeof(Surface_state);

extern "C" [[gnu::visibility("default")]] const uint plate_texel_rows = sizeof(material_texel) / sizeof(float4);
