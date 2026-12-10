#include "metal/shaders/compute/finish/television.h"
#include "metal/shaders/render/positional.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [PULL]

auto pulled(const float4 color, const rasm_metal_table_texture tint_table, const float amount) -> float4 {
    const float3 tint = metal::select(tint_table.read(uint2(0)).rgb * color.a, float3(0.0F), bool3(color.a == 0.0F));
    const float3 mixed = metal::select(metal::mix(color.rgb, tint, amount), tint, bool3(amount == 1.0F));
    return float4(metal::select(mixed, color.rgb, bool3(amount == 0.0F)), color.a);
}

// --- [NOISE]

auto grain_weight(const Grain_parameters parameters, const float luma) -> float {
    const float level = metal::max(luma, 0.0F) * metal::exp2(parameters.exposure);
    const float2 rise = float2(level, level - parameters.edge - parameters.span) / float2(parameters.edge, parameters.width);
    const float2 passed = metal::smoothstep(0.0F, 1.0F, metal::saturate(rise));
    return parameters.shadows * (1.0F - passed.x) + parameters.midtones * (passed.x - passed.y) + parameters.highlights * passed.y;
}

// --- [TELEVISION]

auto phosphor_coverage(const Phosphor_mask_parameters mask, const uint2 position, const float pitch) -> float3 {
    const float span = 1.0F / pitch;
    const float4 cycle = float2(mask.period).xxxy;
    const float4 offset = float4(0.0F, 1.0F, 2.0F, 0.0F) / 3.0F;
    const float4 open = float4(float3(1.0F / 3.0F), 1.0F - mask.gap);
    const auto opened = [=](const float4 point) {
        const float4 cell = metal::floor(point / cycle);
        return cell * open + metal::clamp(point - cell * cycle - offset, float4(0.0F), open);
    };
    const auto triads = [=](const float2 shift) {
        const float4 at = metal::fmod((float2(position) * span + shift).xxxy, cycle);
        const float4 area = opened(at + span) - opened(at);
        return area.xyz * area.w;
    };
    return (triads(float2(0.0F)) + triads(float2(mask.period) / 2.0F)) * 3.0F / (span * span * open.w);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [PULL]

[[stitchable]] auto pull_illumination(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Pull_illumination_parameters parameters = parameters_of<Pull_illumination_parameters>(step);
    const Optional<float> lit = illumination(parameters.lens, float2(position) + 0.5F);
    return pulled(color, parameters.color, parameters.alpha * metal::select(0.0F, 1.0F - lit.value, lit.has_value));
}

[[stitchable]] auto pull_coverage(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Pull_coverage_parameters parameters = parameters_of<Pull_coverage_parameters>(step);
    const auto uncovered = [=] { return 1.0F - field_coverage(field_sample(payload_after<Pull_coverage_parameters>(step), parameters.program, float2(position) + 0.5F).distance, parameters.band); };
    return pulled(color, parameters.color, parameters.alpha == 0.0F ? 0.0F : parameters.alpha * uncovered());
}

// --- [SAVES]

[[stitchable]] auto matte(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const Matte_parameters parameters = parameters_of<Matte_parameters>(step);
    const uint entry = uint(metal::clamp(color.r, 0.0F, float(table_size(parameters.table) - 1U)));
    return metal::select(float4(0.0F), table_entry(parameters.table, entry), bool4(float(entry) == color.r));
}

[[stitchable]] auto world_position(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const World_position_parameters parameters = parameters_of<World_position_parameters>(step);
    const float3 point = world_point(parameters.camera, float2(position) + 0.5F, color.r);
    return float4((transform(parameters.axes) * float4(point, 1.0F)).xyz, 1.0F);
}

[[stitchable]] auto reciprocal(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(1.0F / color.r), 1.0F); }

// --- [NOISE]

[[stitchable]] auto photon_noise(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Photon_noise_parameters parameters = parameters_of<Photon_noise_parameters>(step);
    const float4 straight = unassociated(color);
    const float4 levels = float4(straight.rgb, metal::dot(float3(parameters.luminance), straight.rgb));
    const float4 draws = float4(parameters.mix) * normal_draws(int4(int2(position), 0, 0), seeded(parameters.seed));
    const float4 noise = draws * metal::sqrt(parameters.shot * metal::max(levels, 0.0F) + parameters.read);
    return associated(float4(straight.rgb + noise.xyz + noise.w, straight.a));
}

[[stitchable]] auto grain(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Grain_parameters parameters = parameters_of<Grain_parameters>(step);
    const float weight = grain_weight(parameters, metal::dot(float3(parameters.luminance), unassociated(color).rgb));
    const float4 exponents = float4(parameters.mix) * parameters.draws.read(position);
    const float3 gain = metal::mix(float3(1.0F), metal::exp(exponents.xyz + (exponents.w - parameters.bias)), weight);
    return float4(color.rgb * gain, color.a);
}

// --- [DETAIL]

[[stitchable]] auto sharpen(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Sharpen_parameters parameters = parameters_of<Sharpen_parameters>(step);
    const float2 rise = parameters.rise.read(position).xy;
    const float strength = metal::max(1.0F - parameters.scale * metal::max(rise.x, rise.y), 0.0F);
    const float3 sharpened = color.rgb - parameters.laplacian.read(position).rgb * strength * parameters.amount / 6.0F;
    return float4(metal::select(color.rgb, sharpened, bool3(color.a > 0.0F && parameters.amount != 0.0F && strength != 0.0F)), color.a);
}

[[stitchable]] auto bright_pass(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const Bright_pass_parameters parameters = parameters_of<Bright_pass_parameters>(step);
    const float peak = metal::max3(color.r, color.g, color.b);
    const float soft = metal::min(parameters.knee, parameters.threshold);
    const float rise = metal::max(soft - metal::abs(peak - parameters.threshold), 0.0F);
    const float knee = metal::select(0.0F, rise * (0.25F * (rise / soft)), soft > 0.0F);
    const float passed = metal::max(peak, parameters.threshold) - parameters.threshold + knee;
    const float share = metal::select(passed / peak, 1.0F, metal::isinf(peak));
    return metal::select(float4(0.0F), float4(color.rgb * share, 0.0F), bool4(peak > 0.0F && passed > 0.0F));
}

// --- [TELEVISION]

[[stitchable]] auto raster(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Raster_parameters parameters = parameters_of<Raster_parameters>(step);
    const float middle = float(extent.y) / 2.0F;
    const float field = float(extent.y) * float(1U + parameters.interlaced);
    const float span = float(parameters.lines) / (field * parameters.beam.y);
    const float phase = middle * float(parameters.lines) / field + float(uint(parameters.count) & parameters.interlaced) / 2.0F;
    const float sinc = metal::sinpi(span) / (2.0F * M_PI_F * span);
    const float lit = (1.0F - parameters.depth * (0.5F + metal::cospi(2.0F * ((float(position.y) + 0.5F - middle) * span + phase)) * sinc))
                      / (parameters.beam.x * parameters.beam.y * (1.0F - parameters.depth / 2.0F));
    const float3 mask = parameters.strength == 0.0F ? float3(1.0F) : metal::mix(float3(1.0F), phosphor_coverage(parameters.mask, position, parameters.pitch), parameters.strength);
    return float4(color.rgb * (lit * mask), color.a);
}

[[stitchable]] auto snow(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Snow_parameters parameters = parameters_of<Snow_parameters>(step);
    const float along = (float(position.x) + 0.5F) / parameters.length;
    const float draw = uniforms(int4(int(along), int(scanline(position.y, parameters.lines, extent.y)), 0, 0), seeded(parameters.seed)).x;
    const float streak = metal::select(0.0F, parameters.amount * (1.0F - metal::fract(along)), draw < parameters.density);
    const float dimming = parameters.hum * (1.0F + metal::cospi(2.0F * ((float(position.y) + 0.5F) / float(extent.y) + parameters.hum_phase))) / 2.0F;
    const float3 lit = metal::mix(color.rgb, float3(color.a), streak);
    return float4(lit - dimming * metal::dot(float3(parameters.luma), lit), color.a);
}

[[stitchable]] auto cross_color(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Cross_color_parameters parameters = parameters_of<Cross_color_parameters>(step);
    const uint line = scanline(position.y, parameters.lines, extent.y);
    const float turn = metal::fract(parameters.subcarrier / float(extent.x) * float(position.x)) + metal::fract(parameters.phase + parameters.advance * float(line));
    const float leak = parameters.amount * (color.x - parameters.lowpass.read(position).x);
    const float swing = 1.0F - 2.0F * float(parameters.alternates & (parameters.odd ^ line));
    return float4(color.x, color.yz + leak * float2(metal::cospi(2.0F * turn), swing * metal::sinpi(2.0F * turn)), color.w);
}

// --- [CHANNELS]

[[stitchable]] auto channels(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Channels_parameters parameters = parameters_of<Channels_parameters>(step);
    const float4 source = parameters.source.read(position);
    const auto picked = [=](const Channel_source_code code) { return metal::select(color, source, bool4(code >= channel_source_code_source_red))[code % channel_source_code_source_red]; };
    return float4(picked(parameters.red), picked(parameters.green), picked(parameters.blue), picked(parameters.alpha));
}

[[stitchable]] auto opaque(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(color.rgb, 1.0F); }

// --- [EDGE_SOURCES]

[[stitchable]] auto edge_source_hue(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float range = value - metal::min3(color.r, color.g, color.b) + FLT_EPSILON;
    const float3 phases = ((color.gbr - color.brg) / range + float3(0.0F, 2.0F, 4.0F)) / 3.0F;
    const float phase = metal::select(metal::select(phases.z, phases.y, color.g >= value), phases.x, color.r >= value);
    return float4(float2(metal::cospi(phase), metal::sinpi(phase)) / (2.0F * M_PI_F), 0.0F, color.a);
}

[[stitchable]] auto edge_source_saturation(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float saturation = (value - metal::min3(color.r, color.g, color.b)) / (metal::abs(value) + FLT_EPSILON);
    return float4(float3(saturation), color.a);
}

[[stitchable]] auto edge_source_value(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(metal::max3(color.r, color.g, color.b)), color.a); }

[[stitchable]] auto edge_source_alpha(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(float3(color.a), color.a); }

[[stitchable]] auto edge_source_luma(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return float4(float3(metal::dot(float3(parameters_of<Edge_source_luma_parameters>(step).luminance), color.rgb)), color.a);
}

// --- [BOKEH]

[[stitchable]] auto bokeh_depth(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const Bokeh_depth_parameters parameters = parameters_of<Bokeh_depth_parameters>(step);
    const float relative_depth = metal::select(((color.r - parameters.focus_distance) - parameters.focus_distance_residual) / color.r, 1.0F, metal::isinf(color.r));
    return float4(float3(metal::clamp(parameters.radius_scale * relative_depth, -parameters.cap, parameters.cap)), 1.0F);
}
