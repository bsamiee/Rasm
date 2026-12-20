#include "graphics/imaging/grid.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/scatter.h"
#include "graphics/shading/varying.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void distance(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device metal_field_program_parameters& program [[buffer(0)]], constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const auto field = field_sample(step_after(program), program, float2(position));
    output.write(float4(field.distance, field.width, 0.0F, 1.0F), position);
}

[[kernel]] void focus(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device metal_focus_parameters& parameters [[buffer(0)]], constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const auto defocus = [&] {
        const auto field = field_sample(step_after(parameters), parameters.program, float2(position));
        return parameters.cap * defocus_fraction(field.distance, parameters.feather, float(parameters.power));
    };
    output.write(float4(float3(parameters.cap > 0.0F ? defocus() : 0.0F), 1.0F), position);
}

[[kernel]] void scatter_coverage(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_scatter_coverage_parameters& parameters [[buffer(0)]], constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float2 extent = float2(texture_extent(output));
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    const float softness = parameters.softness;
    const auto band = [=](const float radius) { return metal::max(pixel, softness * radius); };
    const auto reach = [=](const float radius, const float, const Scatter_lattice) { return metal::max(radius + band(radius) * 0.5F, M_SQRT2_F * pixel); };
    const auto paint = [=](const float held, const Scattered site, const float2 offset, const Scatter_lattice) {
        const float radius = metal::max(site.size, 0.0F);
        const float resolved = field_coverage(metal::length(offset) - radius, band(radius));
        const float2 tent = metal::saturate(1.0F - metal::abs(offset) / pixel);
        const float ratio = metal::min(radius / pixel, 0.5F);
        const float unresolved = M_PI_F * ratio * ratio * tent.x * tent.y;
        const float coverage = metal::mix(unresolved, resolved, metal::smoothstep(0.25F, 0.5F, ratio));
        return metal::fma(1.0F - held, metal::saturate(coverage * site.gain * site.share), held);
    };
    const float alpha = scatter_fold(parameters.scatter, pixel_offset(position, extent) * pixel, reach, pixel, varied_across(extent), 0.0F, paint);
    output.write(float4(float3(alpha), 1.0F), position);
}
