#include "aces.h"
#include "channels.h"
#include "grading.h"
#include "graphics/imaging/print/separations.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "luts.h"
#include "program.h"
#include "tone.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto next_step(const device uchar* const step) -> const device uchar* { return next_record(step); }

template <auto& Applied, metal_pixel_alpha Alpha>
[[stitchable]] auto color_step(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return color_worked<Applied, Alpha>(color, {shading::sample_position(position), float2(extent)}, step);
}

#define INSTANTIATE_COLOR_STEP(code, name, alpha, texture, view) INSTANTIATE(name, stitchable, color_step, texture, metal_pixel_alpha_##alpha);

IMAGING_COLOR_STEPS(INSTANTIATE_COLOR_STEP)
INSTANTIATE("hue_range", stitchable, color_step, hue_range_applied, metal_pixel_alpha_straight);
INSTANTIATE("hue_weight", stitchable, color_step, hue_weight_applied, metal_pixel_alpha_straight);
INSTANTIATE("photoreceptor", stitchable, color_step, photoreceptor_applied, metal_pixel_alpha_straight);
INSTANTIATE("aces", stitchable, color_step, aces_applied, metal_pixel_alpha_straight);
INSTANTIATE("halftone", stitchable, color_step, halftone_applied, metal_pixel_alpha_straight);
INSTANTIATE("opaque", stitchable, color_step, opaque_applied, metal_pixel_alpha_straight);
INSTANTIATE("reciprocal", stitchable, color_step, reciprocal_applied, metal_pixel_alpha_straight);
INSTANTIATE("matte", stitchable, color_step, matte_applied, metal_pixel_alpha_straight);
INSTANTIATE("world_position", stitchable, color_step, world_position_applied, metal_pixel_alpha_straight);
INSTANTIATE("difference", stitchable, color_step, difference_applied, metal_pixel_alpha_premultiplied);

[[stitchable]] auto unpremultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return unpremultiply(color); }

[[stitchable]] auto premultiply(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return associated(color); }

[[visible]] auto color_run(float4 color, uint2 position, uint2 extent, const device uchar* step) -> float4;

[[kernel]] void color_program(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const device uchar* steps [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(color_run(input.read(position), position, texture_extent(output), steps), position);
}

[[fragment]] auto color_program_fragment(
    const float4 at [[position]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const device uchar* steps [[buffer(0)]], constant uint2& extent [[buffer(1)]]) -> float4 {
    const uint2 position = uint2(at.xy);
    return color_run(input.read(position), position, extent, steps);
}

[[kernel]] void image_first_channel(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(float4(float3(input.read(position).r), 1.0F), position);
}

[[kernel]] void depth_meters(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> depth [[texture(1)]], constant shading_camera_depth& coding [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(float4(float3(shading_camera_depth(coding)(depth.read(position).r)), 1.0F), position);
}

[[kernel]] void unit_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sums [[texture(1)]]) {
    const uint2 position = grid_position();
    const float3 sum = sums.read(position).rgb;
    const float3 magnitude = metal::abs(sum);
    output.write(float4(safe_normalize(sum / metal::max3(magnitude.x, magnitude.y, magnitude.z)), 1.0F), position);
}

[[kernel]] void signal_color(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Signal_color& parameters [[buffer(0)]]) {
    output.write(float4(parameters.color), grid_position());
}

[[kernel]] void aces_rendering(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Aces_rendering& rendering [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(aces_table_entry(rendering, position, output.get_width()), position);
}
