#include "aces.h"
#include "channels.h"
#include "graphics/imaging/print/processes.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "program.h"
#include "tone.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [STEPS]

[[stitchable]] auto imaging_next_step(const device uchar* const step) -> const device uchar* { return next_record(step); }

template <auto& Applied, metal_pixel_alpha Alpha>
[[stitchable]] auto color_step(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return color_worked<Applied, Alpha>(color, {shading::sample_position(position), float2(extent)}, step);
}

#define INSTANTIATE_COLOR_STEP(code, alpha, applied) INSTANTIATE(IMAGING_STEP_NAME(code), stitchable, color_step, applied, metal_pixel_alpha_##alpha);

IMAGING_COLOR_STEPS(INSTANTIATE_COLOR_STEP)
IMAGING_PICTURE_STEPS(INSTANTIATE_COLOR_STEP)

[[stitchable]] auto imaging_unpremultiplied(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return unpremultiply(color); }

[[stitchable]] auto imaging_premultiplied(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return associated(color); }

// --- [PROGRAMS]

[[visible]] auto imaging_color_steps(float4 color, uint2 position, uint2 extent, const device uchar* step) -> float4;

[[kernel]] void imaging_color_program(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const device uchar* steps [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(imaging_color_steps(input.read(position), position, texture_extent(output), steps), position);
}

[[fragment]] auto imaging_color_program_drawn(
    const float4 at [[position]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const device uchar* steps [[buffer(0)]], constant uint2& extent [[buffer(1)]]) -> float4 {
    const uint2 position = uint2(at.xy);
    return imaging_color_steps(input.read(position), position, extent, steps);
}

// --- [TABLES]

[[kernel]] void imaging_aces_table(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Aces_rendering& rendering [[buffer(0)]]) {
    const Aces_rendering held = rendering;
    const uint2 position = grid_position();
    output.write(held.table_entry(position, output.get_width()), position);
}
