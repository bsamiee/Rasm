#include "data/parameters/parameter.h"
#include "graphics/imaging/print/processes.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "aces.h"
#include "channels.h"
#include "program.h"
#include "tone.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[visible]] auto imaging_color_steps(float4 color, uint2 position, uint4 part, const device uchar* step) -> float4;

static inline auto worked(const metal::texture2d<float, metal::access::read> input, const uint2 position, const imaging_color_part part, const device uchar* const steps) -> float4 {
    const uint2 whole(part.whole.x, part.whole.y);
    return imaging_color_steps(input.read(position), position, uint4(part.origin.x, part.origin.y, metal::select(texture_extent(input), whole, whole > 0U)), steps);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [STEPS]

[[stitchable]] auto imaging_next_step(const device uchar* const step) -> const device uchar* { return next_record(step); }

template <auto& Applied, shading_color_alpha Alpha>
[[stitchable]] auto color_step(const float4 color, const uint2 position, const uint4 part, const device uchar* const step) -> float4 {
    return color_worked<Applied, Alpha>(color, Step_site::of(position, part), step);
}

#define INSTANTIATE_COLOR_STEP(code, alpha, applied) INSTANTIATE(IMAGING_STEP_NAME(code), stitchable, color_step, applied, shading_color_alpha_##alpha);

IMAGING_COLOR_STEPS(INSTANTIATE_COLOR_STEP)
IMAGING_PICTURE_STEPS(INSTANTIATE_COLOR_STEP)

[[stitchable]] auto imaging_unpremultiplied(const float4 color, const uint2, const uint4, const device uchar* const) -> float4 { return unpremultiply(color); }

[[stitchable]] auto imaging_premultiplied(const float4 color, const uint2, const uint4, const device uchar* const) -> float4 { return associated(color); }

[[stitchable]] auto imaging_unchanged(const float4 color, const uint2, const uint4, const device uchar* const) -> float4 { return color; }

// --- [PROGRAMS]

[[kernel]] void imaging_color_program(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* steps [[buffer(0)]],
    constant imaging_color_part& part [[buffer(1)]]) {
    const uint2 position = grid_position();
    output.write(worked(input, position, part, steps), position);
}

[[vertex]] float4 imaging_color_corners(constant imaging_color_area& area [[buffer(0)]], const uint corner [[vertex_id]]) {
    const float2 place = float2(uint2(area.left, area.top) + uint2(corner & 1U, corner >> 1U) * uint2(area.width, area.height)) / float2(uint2(area.across, area.down));
    return float4(metal::fma(place, float2(2.0F, -2.0F), float2(-1.0F, 1.0F)), 0.0F, 1.0F);
}

[[fragment]] auto imaging_color_program_drawn(
    const float4 at [[position]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const device uchar* steps [[buffer(0)]], constant imaging_color_part& part [[buffer(1)]])
    -> float4 {
    return worked(input, uint2(at.xy), part, steps);
}

// --- [TABLES]

[[kernel]] void imaging_aces_table(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant imaging_aces_rendering& rendering [[buffer(0)]]) {
    const imaging_aces_rendering held = rendering;
    const uint2 position = grid_position();
    output.write(held.table_entry(position, output.get_width()), position);
}
