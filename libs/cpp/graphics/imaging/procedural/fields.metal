#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void distance(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device metal_field_program_parameters& program [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto field = shape_sample(Shape_program{step_after(program), program}, shading::sample_position(position));
    output.write(float4(field.distance, field.width, 0.0F, 1.0F), position);
}

[[kernel]] void focus(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device metal_focus_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto defocus = [&] {
        return parameters.cap
               * defocus_fraction(shape_sample(Shape_program{step_after(parameters), parameters.program}, shading::sample_position(position)).distance, parameters.feather, float(parameters.power));
    };
    output.write(float4(float3(parameters.cap > 0.0F ? defocus() : 0.0F), 1.0F), position);
}

[[kernel]] void scatter_coverage(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_scatter_coverage_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    constexpr float resolved_radius = 0.5F;
    const auto band = [=, softness = parameters.softness](const float radius) { return metal::max(pixel, softness * radius); };
    const auto reach = [=](const float radius, const float, const Scatter_lattice) { return radius + metal::max(band(radius) * 0.5F, M_SQRT1_2_F * pixel); };
    const auto paint = [=](const float held, const Scattered site, const float2 offset, const Scatter_lattice) {
        const float ratio = site.size / pixel;
        const float resolved = shape_coverage(metal::length(offset) - site.size, band(site.size));
        const auto integrated = [&] { return iris_disc_mass(ratio, float4(offset / pixel - 0.5F, offset / pixel + 0.5F)); };
        const float coverage = ratio < resolved_radius ? metal::mix(integrated(), resolved, metal::smoothstep(0.5F * resolved_radius, resolved_radius, ratio)) : resolved;
        return metal::fma(1.0F - held, metal::saturate(coverage * site.gain * site.share), held);
    };
    const float alpha = scatter_fold(parameters.scatter, pixel_offset(position, extent) * pixel, reach, 0.0F, Scatter_frame::across(extent), 0.0F, paint);
    output.write(float4(float3(alpha), 1.0F), position);
}
