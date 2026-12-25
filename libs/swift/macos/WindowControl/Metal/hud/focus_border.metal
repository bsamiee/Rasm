#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"
#include "overlay_surface.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float squircle_quarter = 1.70716545F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Border_ramp {
    const device float4* colors;

    auto read(const uint2 at) const -> float4 { return colors[at.x]; }
};

struct Border_track {
    float length;
    float3 place;

    static auto of(const float2 local, const float2 half_size, const float4 radii) -> Border_track {
        const float4 corners = metal::clamp(radii * squircle_extent, 0.0F, metal::min(half_size.x, half_size.y));
        const float4 quarters = half_size.x + half_size.y - corners * (2.0F - squircle_quarter);
        const float corner = corner_radius(corners, local);
        const float2 at = metal::abs(local);
        const float2 arm = at - half_size + corner;
        const float rate = squircle_quarter * M_2_PI_F * corner;
        const bool level = arm.y > arm.x;
        const float3 straight = level ? float3(at.x, 1.0F, 0.0F) : float3(corner_radius(quarters, local) - at.y, 0.0F, -1.0F);
        const auto curved = [&] { return float3(half_size.x - corner + rate * metal::fast::atan2(arm.x, arm.y), rate * float2(arm.y, -arm.x) / metal::length_squared(arm)); };
        const float3 reach = metal::min(arm.x, arm.y) > 0.0F ? curved() : straight;
        const bool2 beyond = local > 0.0F;
        const float right = quarters.y + quarters.w;
        const float length = right + quarters.x + quarters.z;
        const float start = beyond.y ? right : beyond.x ? 0.0F : length;
        const float sense = beyond.x == beyond.y ? -1.0F : 1.0F;
        return {length, float3(start + sense * reach.x, sense * metal::copysign(reach.yz, local * reach.yz)) / length};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto border_wave(const overlay_border_look look, const float3 phase, const float footprint) -> float3 {
    constexpr float least = 0x1p-12F;
    const auto grown = [](const float3 share) { return share * share * share * (1.0F - 0.5F * share); };
    const auto passed = [&](const float3 at) {
        const float3 share = metal::fract(at);
        const float3 rising = metal::saturate(share / metal::max(look.rise, FLT_MIN));
        const float3 falling = metal::saturate((share - look.rise - look.hold) / metal::max(look.fall, FLT_MIN));
        return metal::floor(at) * (look.hold + 0.5F * (look.rise + look.fall)) + look.rise * grown(rising) + metal::clamp(share - look.rise, 0.0F, look.hold) + look.fall * (falling - grown(falling));
    };
    const float3 start = phase + look.rise + 0.5F * look.hold;
    const float width = metal::max(footprint, least);
    return metal::saturate((passed(start + 0.5F * width) - passed(start - 0.5F * width)) / width);
}

static inline auto border_level(
    const overlay_border_look look, const Overlay_box box, const float2 local, const Field_contour stroke, const float4 radii, const float thickness, const float phase, const float pixel) -> float3 {
    const float side = 2.0F * metal::max(metal::min(box.half_size.x, box.half_size.y), pixel);
    const float2 inverse = 0.5F / metal::max(box.half_size, pixel);
    const Border_track track = Border_track::of(local, box.half_size, radii);
    const float count = look.period > 0.0F ? metal::max(metal::rint(track.length / metal::max(look.period * thickness, pixel)), 1.0F) : 1.0F;
    const float3 turn(metal::precise::atan2(local.y, local.x), float2(-local.y, local.x) / metal::max(metal::length_squared(local), FLT_MIN));
    const float3 sweep(metal::dot(local * inverse, float2(look.heading)), float2(look.heading) * inverse);
    const metal::float4x3 places(turn / math_tau, track.place, sweep, float3(stroke.distance, stroke.slope) / thickness);
    const auto bent = [&] {
        const float rate = look.grain / side;
        const float4 noise = gradient_noise_slope(local * rate + bearing(math_tau * phase), 0U);
        return look.bend * float3(noise.w, noise.xy * rate);
    };
    const float3 wave = places * float4(look.waves.x, look.period > 0.0F ? count : look.waves.y, look.waves.zw) + (look.bend != 0.0F ? bent() : float3(0.0F));
    const float3 split = look.split * float3(-1.0F, 0.0F, 1.0F);
    const float3 level = metal::mix(look.trough, 1.0F, border_wave(look, wave.x + count * look.drift * phase - look.offset + split, pixel * (metal::abs(wave.y) + metal::abs(wave.z))));
    const float2 reach = metal::min(box.half_size, metal::max(box.half_size * look.corner, corner_radius(radii, local) + look.arm * thickness));
    const float2 beyond = box.half_size - metal::abs(local) - reach;
    return look.corner > 0.0F ? level * field_coverage(metal::max(beyond.x, beyond.y), pixel) : level;
}

static inline auto tube_light(const float distance, const float width, const float pixel) -> float {
    const auto depth = [](const float2 across) {
        const float2 at = metal::clamp(across, -1.0F, 1.0F);
        return 2.0F * M_1_PI_F * (at * metal::sqrt(1.0F - at * at) + metal::asin(at));
    };
    const float2 ends = depth((2.0F * distance + pixel * float2(1.0F, -1.0F)) / width);
    return 0.5F * (ends.x - ends.y) * width / pixel;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto window_control_focus_border_vertex(const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]],
    const device overlay_focus_border_uniforms& uniforms [[buffer(0)]],
    const device overlay_focus_border_instance* const instances [[buffer(1)]]) -> Overlay_vertex_out {
    const overlay_focus_border_instance border = instances[instance_id];
    const Overlay_box box = Overlay_box::of(border.bounds);
    const float outset = 0.5F * border.thickness * float(border.alignment);
    const float reach = overlay_reach(uniforms.frame, border.glow_radius) + 2.0F * uniforms.frame.pixel;
    const float corner = metal::max(metal::max3(border.corner_radii.x, border.corner_radii.y, border.corner_radii.z), border.corner_radii.w);
    const bool railed = ((border.flags | uniforms.frame.flags) & (overlay_flags_tabbed_rail | overlay_flags_stacked_rail)) != 0U && border.rail_span > 0.0F;
    const float inset = metal::max(border.thickness, metal::select(0.0F, uniforms.rail_width + 0.5F * border.thickness, railed)) - outset;
    const float2 outer = box.half_size + outset + reach;
    const float2 inner = metal::max(box.half_size - inset - overlay_corner_inset(corner, metal::min(box.half_size.x, box.half_size.y)) - reach, 0.0F);
    const uint2 side = uint2((vertex_id >> 1U) ^ (vertex_id >> 2U), vertex_id >> 2U) & 1U;
    const float2 extent = metal::select(outer, inner, bool2(vertex_id & 1U));
    return overlay_vertex(uniforms.frame, box.center + metal::select(-extent, extent, bool2(side)), instance_id);
}

[[fragment]] auto window_control_focus_border_fragment(const Overlay_vertex_out in [[stage_in]],
    const device overlay_focus_border_uniforms& uniforms [[buffer(0)]],
    const device overlay_focus_border_instance* const instances [[buffer(1)]],
    const device float4* const colors [[buffer(2)]]) -> half4 {
    const overlay_focus_border_instance border = instances[in.instance_index];
    const overlay_border_look look = uniforms.look;
    const uint flags = border.flags | uniforms.frame.flags;
    const bool opaque = (flags & overlay_flags_reduce_transparency) != 0U;
    const float pixel = uniforms.frame.pixel;
    const float thickness = metal::max(border.thickness, FLT_EPSILON);
    const Overlay_box box = Overlay_box::of(border.bounds);
    const float2 local = in.point - box.center;
    const Field_contour edge = box.contour(local, border.corner_radii, true);
    const Field_contour middle{edge.distance + 0.5F * thickness * (1.0F - float(border.alignment)), edge.slope};
    const Field_contour outline{metal::abs(middle.distance) - 0.5F * thickness, metal::copysign(1.0F, middle.distance) * middle.slope};
    const float band = overlay_band(middle, pixel);
    const float stroke = field_stroke(middle.distance, border.thickness, band);

    const float phase = metal::fract(uniforms.phase + metal::select(uniforms.time * border.animation_speed, 0.0F, (flags & overlay_flags_reduce_motion) != 0U));
    const float3 level = border_level(look, box, local, middle, border.corner_radii, thickness, phase, pixel);
    const metal::float4x3 palette(border.primary_color.rgb, border.secondary_color.rgb, border.glow_color.rgb, float3(1.0F));
    const auto authored = [&] {
        const float4 color = unpremultiply(ramp_sample(Border_ramp{colors}, 0U, uniforms.ramp_count, 0.0F, level.y));
        return float4(color.rgb, overlay_opacity(color.a, opaque));
    };
    const float4 paint = uniforms.ramp_count > 0U ? authored() : float4(metal::mix(palette * float4(look.low), palette * float4(look.high), level), 1.0F);
    const float opacity = paint.a * metal::mix(overlay_opacity(look.rest, opaque), 1.0F, level.y);
    const float emitted = metal::mix(1.0F, safe_div(tube_light(middle.distance, thickness, band), stroke), look.gas) * (1.0F + look.gain * level.y);

    const auto railed = [&] {
        const float2 along = in.point - border.bounds.xy;
        const float2 inside = box.half_size - metal::abs(local);
        const bool2 near = (local.yx < 0.0F) && (inside.yx <= inside);
        const bool2 rails = (uint2(flags) & uint2(overlay_flags_tabbed_rail, overlay_flags_stacked_rail)) != 0U;
        const float2 ends = metal::max(border.rail_offset * border.bounds.zw - along, along - (border.rail_offset + border.rail_span) * border.bounds.zw);
        const float2 kept = metal::select(float2(pixel), ends, rails && near);
        return field_coverage(metal::min(kept.x, kept.y), pixel) * field_stroke(middle.distance + 0.5F * uniforms.rail_width, uniforms.rail_width, band);
    };
    const float rail = border.rail_span > 0.0F ? railed() : 0.0F;
    const float gain = 1.0F + uniforms.frame.headroom;
    const Lit_matter glass = overlay_glass(uniforms.frame, outline, 0.5F * thickness, pixel);
    const float4 ink(metal::mix(paint.rgb * emitted, border.secondary_color.rgb, rail) * gain, overlay_opacity(border.primary_color.a, opaque));
    const float glow = overlay_glow(uniforms.frame, outline.distance, border.glow_radius) * opacity;
    return overlay_surface(uniforms.frame,
        {blend_normal_premul(premultiply(ink), glass.matter),
            metal::saturate(stroke * opacity + rail),
            overlay_shadow(uniforms.frame, outline.distance) * opacity,
            premultiply(float4(border.glow_color.rgb * gain, border.glow_color.a), glow),
            float4(0.0F),
            glass.light},
        border.progress,
        in.position.xy);
}
