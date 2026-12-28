#include <metal_stdlib>

#include "burn.h"
#include "emulsions.h"
#include "graphics/shading/kernel.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto dyes_of(const Imaging_film_burn_pass pass, const metal::texture2d<float, metal::access::sample> film) {
    return [=](const float2 texel) {
        constexpr metal::sampler linear(metal::coord::pixel, metal::filter::linear, metal::address::clamp_to_edge);
        constexpr float darkest = 1e-4F;
        const float4 held = film.sample(linear, texel);
        return pass.pictured != 0U ? float4(-metal::log10(metal::max(held.rgb + 1.0F - metal::saturate(held.a), darkest)), 0.0F) : held;
    };
}

static inline auto shown_by(const metal::texture2d<float, metal::access::read> table, const film_stage_code stage) {
    return [=](const float4 dye) { return metal::is_null_texture(table) ? metal::exp10(-dye.xyz - dye.w) : Film_table{table}.transmitted(stage, dye); };
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_film_burn_heat(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> before [[texture(1)]],
    metal::texture2d<float, metal::access::sample> dyes [[texture(2)]],
    metal::texture2d<float, metal::access::read> table [[texture(3)]],
    constant Imaging_film_burn_pass& settings [[buffer(0)]]) {
    const uint2 at = grid_position();
    const uint2 cell(at.x, at.y % uint(imaging_film_burn_cells));
    const bool holds_dyes = at.y >= uint(imaging_film_burn_cells);
    const Imaging_film_burn_pass pass = settings;
    const auto started = [&] { return holds_dyes ? averaged_dyes(pass, cell, dyes_of(pass, dyes)) : float4(0.0F, 0.0F, 0.0F, burn_unopened); };
    const auto advanced = [&] {
        const Burn_state state{before};
        return !holds_dyes && pass.duration > 0.0F ? heated(pass, cell, state, shown_by(table, pass.frame.stage)).stored() : state(shading::sample_position(cell), uint(holds_dyes));
    };
    output.write(metal::is_null_texture(before) ? started() : advanced(), at);
}

[[kernel]] void imaging_film_burn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> dyes [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    metal::texture2d<float, metal::access::sample> state [[texture(3)]],
    constant Imaging_film_burn_pass& settings [[buffer(0)]]) {
    const uint2 at = grid_position();
    const Imaging_film_burn_pass pass = settings;
    const auto held = dyes_of(pass, dyes);
    const auto crept = [&](const float2 place) {
        constexpr float frame_line = 4.0F;
        const Film_picture found = pass.frame.picture(rotation(pass.frame.gauge.travel) * pass.frame.point(place) + float2(0.0F, pass.crawled));
        return metal::mix(float4(float3(0.0F), frame_line), held(found.texel), found.share);
    };
    const auto under = [&](const float2 place) { return pass.creeps != 0U ? crept(place) : held(place); };
    output.write(burned(pass, shading::sample_position(at), under, Burn_state{state}, shown_by(table, pass.frame.stage)), at);
}
