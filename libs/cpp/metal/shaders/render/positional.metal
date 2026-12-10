#include "metal/shaders/compute/finish/television.h"
#include "metal/shaders/render/positional.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [PULL]

auto pulled(const float4 color, const rasm_metal_table_texture tint_table, const float alpha, const float coverage) -> float4 {
    const float amount = alpha * (1.0F - coverage);
    if (amount == 0.0F) {
        return color;
    }
    const float3 tint = color.a == 0.0F ? float3(0.0F) : tint_table.read(uint2(0)).rgb * color.a;
    return float4(amount == 1.0F ? tint : metal::mix(color.rgb, tint, float3(amount)), color.a);
}

// --- [NOISE]

auto grain_weight(const Grain_parameters parameters, const float luma) -> float {
    const float scale = parameters.width > 0.0F ? parameters.width : metal::max(parameters.edge, parameters.span);
    const float stops = metal::log2(metal::max(luma, 0.0F)) + parameters.exposure;
    const float dark = parameters.edge == 0.0F ? (luma > 0.0F ? 0.0F : 1.0F) : 1.0F - metal::smoothstep(0.0F, 1.0F, metal::exp2(stops - metal::log2(parameters.edge)));
    const float distance = scale == 0.0F ? luma : metal::exp2(stops - metal::log2(scale)) - parameters.edge / scale - parameters.span / scale;
    const float bright = parameters.width == 0.0F ? (distance > 0.0F ? 1.0F : 0.0F) : metal::smoothstep(0.0F, 1.0F, distance);
    return parameters.shadows * dark + parameters.midtones * (1.0F - dark - bright) + parameters.highlights * bright;
}

// --- [TELEVISION]

auto phosphor_primitive(const float3 point, const float cycle, const float3 offset, const float open) -> float3 {
    const float3 cell = metal::floor(point / cycle);
    return cell * open + metal::clamp(point - cell * cycle - offset, float3(0.0F), float3(open));
}

auto phosphor_area(const float3 start, const float span, const float cycle, const float3 offset, const float open) -> float3 {
    const float3 at = metal::fmod(start, float3(cycle));
    return phosphor_primitive(at + span, cycle, offset, open) - phosphor_primitive(at, cycle, offset, open);
}

auto phosphor_triads(const Phosphor_mask_parameters mask, const float2 at, const float span) -> float3 {
    return phosphor_area(float3(at.x), span, mask.period.x, float3(0.0F, 1.0F, 2.0F) / 3.0F, 1.0F / 3.0F) * phosphor_area(float3(at.y), span, mask.period.y, float3(0.0F), 1.0F - mask.gap);
}

auto phosphor_coverage(const Phosphor_mask_parameters mask, const uint2 position, const float pitch) -> float3 {
    const float span = 1.0F / pitch;
    const float2 at = float2(position) * span;
    return (phosphor_triads(mask, at, span) + phosphor_triads(mask, at + float2(mask.period) / 2.0F, span)) * 3.0F / (span * span * (1.0F - mask.gap));
}

// --- [CHANNELS]

auto channel_of(const uint index, const float4 input, const float4 source) -> float {
    return index < uint(channel_source_code_source_red) ? input[index] : source[index - uint(channel_source_code_source_red)];
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [PULL]

[[stitchable]] auto pull_illumination(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Pull_illumination_parameters parameters = parameters_of<Pull_illumination_parameters>(step);
    if (parameters.alpha == 0.0F) {
        return color;
    }
    const Optional<float> lit = illumination(parameters.lens, float2(position) + 0.5F);
    return lit.has_value ? pulled(color, parameters.color, parameters.alpha, lit.value) : color;
}

[[stitchable]] auto pull_coverage(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Pull_coverage_parameters parameters = parameters_of<Pull_coverage_parameters>(step);
    if (parameters.alpha == 0.0F) {
        return color;
    }
    const Field_sample field = field_sample(payload_after<Pull_coverage_parameters>(step), parameters.program, float2(position) + 0.5F);
    return pulled(color, parameters.color, parameters.alpha, field_coverage(field.distance, parameters.band));
}

// --- [SAVES]

[[stitchable]] auto matte(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const Matte_parameters parameters = parameters_of<Matte_parameters>(step);
    const uint count = table_size(parameters.table);
    const float id = color.r;
    return id >= 0.0F && id <= float(count) && metal::fract(id) == 0.0F && uint(id) < count ? table_entry(parameters.table, uint(id)) : float4(0.0F);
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
    const float4 draws = float4(parameters.mix) * normal_draws(int4(int2(position), 0, 0), seeded(parameters.seed));
    const float shared = draws.w * metal::sqrt(parameters.shot * metal::max(metal::dot(float3(parameters.luminance), straight.rgb), 0.0F) + parameters.read);
    const float3 noisy = straight.rgb + draws.xyz * metal::sqrt(parameters.shot * metal::max(straight.rgb, float3(0.0F)) + parameters.read) + shared;
    return associated(float4(noisy, straight.a));
}

[[stitchable]] auto grain(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Grain_parameters parameters = parameters_of<Grain_parameters>(step);
    const float weight = grain_weight(parameters, metal::dot(float3(parameters.luminance), unassociated(color).rgb));
    if (weight == 0.0F) {
        return color;
    }
    const float4 exponents = float4(parameters.mix) * parameters.draws.read(position);
    const float3 gain = metal::mix(float3(1.0F), metal::exp(exponents.xyz + (exponents.w - parameters.bias)), float3(weight));
    return float4(color.rgb * gain, color.a);
}

// --- [DETAIL]

[[stitchable]] auto sharpen(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Sharpen_parameters parameters = parameters_of<Sharpen_parameters>(step);
    if (!(color.a > 0.0F) || parameters.amount == 0.0F) {
        return color;
    }
    float strength = 1.0F;
    if (parameters.scale != 0.0F) {
        const float2 rise = parameters.rise.read(position).xy;
        strength = metal::max(1.0F - parameters.scale * metal::max(rise.x, rise.y), 0.0F);
    }
    if (strength == 0.0F) {
        return color;
    }
    const float3 delta = parameters.laplacian.read(position).rgb;
    return float4(color.rgb - delta * strength * parameters.amount / 6.0F, color.a);
}

[[stitchable]] auto bright_pass(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const Bright_pass_parameters parameters = parameters_of<Bright_pass_parameters>(step);
    const float3 light = color.rgb;
    const float peak = metal::max3(light.r, light.g, light.b);
    if (!(peak > 0.0F)) {
        return float4(0.0F);
    }
    const float threshold = parameters.threshold;
    if (metal::isinf(peak) && metal::isfinite(threshold)) {
        return float4(light, 0.0F);
    }
    const float soft = metal::min(parameters.knee, threshold);
    const float rise = metal::max(soft - metal::abs(peak - threshold), 0.0F);
    const float knee_contribution = soft > 0.0F ? rise * (0.25F * (rise / soft)) : 0.0F;
    const float passed = metal::max(peak, threshold) - threshold + knee_contribution;
    return passed == 0.0F ? float4(0.0F) : float4(light * (passed / peak), 0.0F);
}

// --- [TELEVISION]

[[stitchable]] auto raster(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Raster_parameters parameters = parameters_of<Raster_parameters>(step);
    const float middle = float(extent.y) / 2.0F;
    const float field = float(extent.y) * (parameters.interlaced != 0U ? 2.0F : 1.0F);
    const float span = float(parameters.lines) / (field * parameters.beam.y);
    const float phase = middle * float(parameters.lines) / field + (parameters.interlaced != 0U ? float(parameters.count & 1) / 2.0F : 0.0F);
    const float whole = metal::floor(span);
    const float fraction = span - whole;
    const float sinc = ((int(whole) & 1) == 0 ? 1.0F : -1.0F) * metal::sinpi(metal::min(fraction, 1.0F - fraction)) / (2.0F * M_PI_F * span);
    const float lit = (1.0F - parameters.depth * (0.5F + metal::cospi(2.0F * ((float(position.y) + 0.5F - middle) * span + phase)) * sinc))
                      / (parameters.beam.x * parameters.beam.y * (1.0F - parameters.depth / 2.0F));
    return float4(color.rgb * (parameters.strength == 0.0F ? float3(lit) : lit * metal::mix(float3(1.0F), phosphor_coverage(parameters.mask, position, parameters.pitch), float3(parameters.strength))),
                  color.a);
}

[[stitchable]] auto snow(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Snow_parameters parameters = parameters_of<Snow_parameters>(step);
    const float along = (float(position.x) + 0.5F) / parameters.length;
    const float cell = metal::floor(along);
    const float streak =
        uniforms(int4(int(cell), int(scanline(position.y, parameters.lines, extent.y)), 0, 0), seeded(parameters.seed)).x < parameters.density ? parameters.amount * (1.0F - (along - cell)) : 0.0F;
    const float hum = 1.0F - parameters.hum * (1.0F + metal::cospi(2.0F * ((float(position.y) + 0.5F) / float(extent.y) + parameters.hum_phase))) / 2.0F;
    const float3 lit = metal::mix(color.rgb, float3(color.a), float3(streak));
    return float4(lit + (hum - 1.0F) * metal::dot(float3(parameters.luma), lit), color.a);
}

[[stitchable]] auto cross_color(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Cross_color_parameters parameters = parameters_of<Cross_color_parameters>(step);
    const uint line = scanline(position.y, parameters.lines, extent.y);
    const float turn = metal::fract(parameters.subcarrier / float(extent.x) * float(position.x)) + metal::fract(parameters.phase + parameters.advance * float(line));
    const float leak = parameters.amount * (color.x - parameters.lowpass.read(position).x);
    const bool inverted = parameters.alternates != 0U && (parameters.odd ^ (line & 1U)) != 0U;
    return float4(color.x, color.y + leak * metal::cospi(2.0F * turn), color.z + (inverted ? -leak : leak) * metal::sinpi(2.0F * turn), color.w);
}

// --- [CHANNELS]

[[stitchable]] auto channels(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const Channels_parameters parameters = parameters_of<Channels_parameters>(step);
    const uint4 indices = uint4(uint(parameters.red), uint(parameters.green), uint(parameters.blue), uint(parameters.alpha));
    const float4 source = metal::any(indices >= uint(channel_source_code_source_red)) ? parameters.source.read(position) : float4(0.0F);
    return float4(channel_of(indices.x, color, source), channel_of(indices.y, color, source), channel_of(indices.z, color, source), channel_of(indices.w, color, source));
}

[[stitchable]] auto opaque(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 { return float4(color.rgb, 1.0F); }

// --- [EDGE_SOURCES]

[[stitchable]] auto edge_source_hue(const float4 color, const uint2, const uint2, const device uchar* const) -> float4 {
    const float value = metal::max3(color.r, color.g, color.b);
    const float scale = 60.0F / (value - metal::min3(color.r, color.g, color.b) + FLT_EPSILON);
    const float hue = color.r >= value ? (color.g - color.b) * scale : color.g >= value ? (color.b - color.r) * scale + 120.0F : (color.r - color.g) * scale + 240.0F;
    const float phase = (hue < 0.0F ? hue + 360.0F : hue) / 180.0F;
    return float4(metal::cospi(phase) / (2.0F * M_PI_F), metal::sinpi(phase) / (2.0F * M_PI_F), 0.0F, color.a);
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
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const Bokeh_depth_parameters parameters = parameters_of<Bokeh_depth_parameters>(step);
    const float relative_depth = metal::isinf(color.r) ? 1.0F : ((color.r - parameters.focus_distance) - parameters.focus_distance_residual) / color.r;
    return float4(float3(metal::clamp(parameters.radius_scale * relative_depth, -parameters.cap, parameters.cap)), 1.0F);
}
