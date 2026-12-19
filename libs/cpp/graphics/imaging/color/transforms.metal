#include "graphics/imaging/color/aces.h"
#include "graphics/imaging/color/gamuts.h"
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/luts.h"
#include "graphics/imaging/color/tone.h"
#include "graphics/imaging/color/transfers.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/sampling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

constant bool cube3d_tetrahedral [[function_constant(0)]];
constant bool aces_inverted [[function_constant(1)]];

[[visible]] auto color_run(float4 color, uint2 position, uint2 extent, const device uchar* step) -> float4;

[[stitchable]] auto next_step(const device uchar* const step) -> const device uchar* { return next_record(step); }

template <typename... Parameters>
inline auto stepped(const float4 color, const device uchar* const step, float3 (&applied)(float3, Parameters...)) -> float4 {
    return float4(applied(color.rgb, parameters_of<Parameters>(step)...), color.a);
}

template <typename... Parameters>
inline auto stepped(const float4 color, const device uchar* const step, float4 (&applied)(float4, Parameters...)) -> float4 {
    return applied(color, parameters_of<Parameters>(step)...);
}

inline auto affine_applied(const float3 color, const Affine_parameters parameters) -> float3 { return (transform(parameters.matrix) * float4(color, 1.0F)).rgb; }

template <bool Inverted>
inline auto aces_applied(const float3 color, const Aces_parameters parameters) -> float3 {
    return aces_output<Inverted>(parameters.rendering, parameters.tables, color);
}

inline auto film_transformed(const float4 color, const Film_parameters parameters) -> float4 { return metal::all(color == 0.0F) ? color : float4(film_applied(color.rgb, parameters), color.a); }

template <bool Premultiply>
inline auto alpha_applied(const float4 color) -> float4 {
    return Premultiply ? premultiply_translucent(color) : unpremultiply_translucent(color);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <auto& Applied>
[[stitchable]] auto color_step(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return stepped(color, step, Applied);
}

#define INSTANTIATE_RGB(name) INSTANTIATE_STITCHABLE(#name, color_step, name##_applied)

INSTANTIATE_RGB(cube);
INSTANTIATE_RGB(cube3d);
INSTANTIATE_RGB(channel_curve);
INSTANTIATE_RGB(range);
INSTANTIATE_RGB(cdl);
INSTANTIATE_RGB(affine);
INSTANTIATE_RGB(log);
INSTANTIATE_RGB(exponent);
INSTANTIATE_RGB(transfer_gamma);
INSTANTIATE_RGB(transfer_pq);
INSTANTIATE_RGB(transfer_hlg);
INSTANTIATE_RGB(transfer_aces_cc);
INSTANTIATE_RGB(transfer_log);
INSTANTIATE_RGB(gamut_compression);
INSTANTIATE_RGB(gamut_check);
INSTANTIATE_RGB(primary);
INSTANTIATE_RGB(tone);
INSTANTIATE_RGB(rgb_curve);
INSTANTIATE_RGB(hue_curve);
INSTANTIATE_RGB(hue_range);
INSTANTIATE_RGB(hue_weight);
INSTANTIATE_RGB(wheels);
INSTANTIATE_RGB(ramp);
INSTANTIATE_RGB(tone_curve_sigmoid);
INSTANTIATE_RGB(tone_curve_segmented);
INSTANTIATE_RGB(tone_curve_drago);
INSTANTIATE_RGB(tone_curve_reinhard);
INSTANTIATE_RGB(tone_curve_reinhard_extended);
INSTANTIATE_RGB(tone_curve_hable);
INSTANTIATE_RGB(eetf);
INSTANTIATE_RGB(negative_desaturation);
INSTANTIATE_RGB(pbr_neutral);
INSTANTIATE_RGB(photoreceptor);
INSTANTIATE_RGB(aces_fitted);
INSTANTIATE_STITCHABLE("aces_forward", color_step, aces_applied<false>);
INSTANTIATE_STITCHABLE("aces_inverse", color_step, aces_applied<true>);
INSTANTIATE_STITCHABLE("film", color_step, film_transformed);
INSTANTIATE_STITCHABLE("unpremultiply", color_step, alpha_applied<false>);
INSTANTIATE_STITCHABLE("premultiply", color_step, alpha_applied<true>);

[[kernel]] void color_program(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* steps [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    output.write(color_run(input.read(position), position, texture_extent(output), steps), position);
}

[[kernel]] void color_program_table(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    const device uchar* steps [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    metal::visible_function_table<float4(float4, uint2, uint2, const device uchar*)> table [[buffer(2)]],
    constant uint& step_count [[buffer(3)]],
    constant uint* step_indices [[buffer(4)]]) {
    const uint2 position = grid_position(origin);
    const uint2 extent = texture_extent(output);

    struct Stage {
        float4 color;
        const device uchar* record;
    };

    const auto executed = fold(0U, step_count, 1U, Stage{input.read(position), steps}, [&](const uint index, const Stage prior) {
        const auto record = index == 0U ? steps : next_record(prior.record);
        return Stage{table[step_indices[index]](prior.color, position, extent, record), record};
    });
    output.write(executed.color, position);
}

static inline auto specialized(const float3 color, const Cube3d_parameters parameters) -> float3 {
    return is_function_constant_defined(cube3d_tetrahedral) ? (cube3d_tetrahedral ? cube3d_sampled<true>(color, parameters) : cube3d_sampled<false>(color, parameters))
                                                            : cube3d_applied(color, parameters);
}

static inline auto specialized(const float3 color, const Aces_parameters parameters) -> float3 {
    const bool inverted = is_function_constant_defined(aces_inverted) ? aces_inverted : parameters.inverted != 0U;
    return inverted ? aces_applied<true>(color, parameters) : aces_applied<false>(color, parameters);
}

template <typename Parameters>
[[kernel]] void color_transform(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float4 color = input.read(position);
    output.write(float4(specialized(color.rgb, parameters), color.a), position);
}

INSTANTIATE_KERNEL("color_cube3d", color_transform, Cube3d_parameters);
INSTANTIATE_KERNEL("color_aces", color_transform, Aces_parameters);

[[kernel]] void signal_color(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Signal_color& parameters [[buffer(0)]], constant metal_grid_origin& origin [[buffer(1)]]) {
    output.write(float4(parameters.color), grid_position(origin));
}

[[kernel]] void aces_rendering(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Aces_rendering& rendering [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(aces_table_entry(rendering, position), position);
}
