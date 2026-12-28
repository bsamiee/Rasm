#include "overlay_surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Zone_sample {
    Overlay_box box;
    metal::float4x4 look;
    Field_contour contour;
    float shadow;
    float corner;
    float activity;
    float progress;
    bool opaque;
};

struct Guide_marks {
    float line;
    float region;
    float grip;
    bool outlined;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ZONES]

static inline auto zone_active(const overlay_flags flags) -> bool { return (flags & (overlay_flags_hovered | overlay_flags_active | overlay_flags_highlighted)) != 0U; }

static inline auto zone_bounds(const overlay_zone_instance& zone, const overlay_frame& frame) -> float4 {
    const float lit = zone_active(zone.flags) ? metal::max(0.5F * (zone.sensitivity_halo + zone.halo_width), zone.glow_radius * frame.glow_extent) : 0.0F;
    const float shadow = overlay_shadow_extent(frame);
    const float2 shift = metal::select(float2(0.0F), float2(zone.shadow_offset), shadow > 0.0F);
    return float4(zone.bounds.xy + metal::min(shift - shadow, -lit), zone.bounds.xy + zone.bounds.zw + metal::max(shift + shadow, lit));
}

static inline auto zone_reach(const overlay_zone_instance& zone, const float morph) -> float { return metal::select(0.0F, morph, (zone.flags & overlay_flags_spanned) != 0U); }

template <typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_zones(const uint count, const State start, const Step step) -> State {
    constexpr uint width = 128U;
    const uint batches = count / width + uint(count % width != 0U);
    return fold(Steps<UINT_MAX / width + 1U>(batches), start, [&](const uint batch, const State held) {
        const uint first = batch * width;
        const Steps<width> remaining(metal::min(width, metal::subsat(count, first)));
        return fold(remaining, held, [&](const uint index, const State prior) { return step(first + index, prior); });
    });
}

static inline auto zone_sample(const overlay_zone_instance zone, const float2 point, const overlay_frame& frame) -> Zone_sample {
    const Overlay_box box = Overlay_box::of(zone.bounds);
    const float2 local = point - box.center;
    const bool continuous = ((zone.flags | frame.flags) & overlay_flags_continuous_corners) != 0U;
    const Field_contour contour = box.contour(local, zone.corner_radii, continuous);
    return {
        box,
        metal::float4x4(zone.fill_color, zone.accent_color, zone.border_color, float4(zone.border_width, zone.glow_radius, zone.sensitivity_halo, zone.halo_width)),
        contour,
        frame.shadow_color.a > 0.0F && metal::any(zone.shadow_offset != 0.0F) ? box.contour(local - zone.shadow_offset, zone.corner_radii, continuous).distance : contour.distance,
        metal::max(corner_radius(zone.corner_radii, local), 0.25F * metal::min(box.half_size.x, box.half_size.y)),
        float(zone_active(zone.flags)),
        zone.progress,
        ((zone.flags | frame.flags) & overlay_flags_reduce_transparency) != 0U
    };
}

[[gnu::always_inline]] static inline auto zone_surface(const thread Zone_sample& zone, const Overlay_vertex_out in, const device overlay_zone_pass_uniforms& uniforms) -> half4 {
    const device overlay_frame& frame = uniforms.frame;
    const Illumination illumination{frame.room, &frame.key};
    const auto [distance, slope] = zone.contour;
    const float band = overlay_band(zone.contour, frame.pixel);
    const float border_width = zone.look[3].x;
    const float glow_radius = zone.look[3].y;
    const float halo = zone.look[3].z;
    const Lit_matter glass = overlay_glass(frame, zone.contour, zone.corner, frame.pixel);
    const float2 toward(frame.room.bearing);
    const float along = metal::dot((in.point - zone.box.center) / metal::max(zone.box.half_size, 1.0F), toward);
    const float diagonal = metal::saturate(0.5F + safe_div(0.5F * along, metal::abs(toward.x) + metal::abs(toward.y)));
    const float4 paint = metal::mix(zone.look[0], zone.look[1], diagonal * metal::max(zone.activity, uniforms.accent));
    const float gain = 1.0F + frame.headroom * zone.activity;
    const float hairline = outline_coverage(distance + 0.5F * border_width, border_width, band) * (frame.thickness > 0.0F ? illumination.edge(slope) : 1.0F);
    const float ring = halo > 0.0F ? outline_coverage(distance - 0.5F * halo, zone.look[3].w, band) * zone.activity * uniforms.halo_strength : 0.0F;
    return overlay_surface(frame,
        {blend_normal_premul(premultiply(float4(paint.rgb * gain, overlay_opacity(paint.a, zone.opaque))), glass.matter),
            shape_coverage(distance, band),
            overlay_shadow(frame, zone.shadow),
            premultiply(float4(uniforms.glow_color.rgb * gain, uniforms.glow_color.a), overlay_glow(frame, distance, glow_radius) * zone.activity),
            premultiply(zone.look[2], metal::saturate(hairline + ring)),
            glass.light},
        zone.progress,
        in.position.xy);
}

[[gnu::always_inline]] static inline auto zone_merged(const thread Zone_sample& held, const thread Zone_sample& own, const float reach) -> Zone_sample {
    const auto [distance, share] = sdf_smin_cubic_blend(held.contour.distance, own.contour.distance, reach);
    const auto mixed = [share = share](const auto first, const auto second) { return first * (1.0F - share) + second * share; };
    return {
        {mixed(held.box.center, own.box.center), mixed(held.box.half_size, own.box.half_size)},
        mixed(held.look, own.look),
        {distance, mixed(held.contour.slope, own.contour.slope)},
        sdf_smin_cubic_blend(held.shadow, own.shadow, reach).x,
        mixed(held.corner, own.corner),
        mixed(held.activity, own.activity),
        mixed(held.progress, own.progress),
        share < 0.5F ? held.opaque : own.opaque
    };
}

// --- [GUIDES]

static inline auto guide_marks(const overlay_tiling_guide_instance guide, const float2 local, const float2 half_size, const float2 pointer) -> Guide_marks {
    const float share = metal::clamp(guide.center_ratio, 0.0F, 0.5F);
    const bool across = guide.active_sector != 0U;
    switch (guide.kind) {
    case overlay_guide_kind_drop_zone: {
        const float middle = rounded_rectangle(local.x, local.y, half_size * (2.0F * share), 0.0F, false);
        const float2 inverse = 1.0F / metal::max(half_size, 1.0F);
        const float2 rays = float2(metal::dot(local, inverse * float2(1.0F, -1.0F)), metal::dot(local, inverse)) * metal::rsqrt(metal::length_squared(inverse));
        const float4 wedges = metal::max(float4(-rays.x, -rays.x, rays.x, rays.x), float4(rays.y, -rays.y, -rays.y, rays.y));
        const float chosen = guide.active_sector == 0U ? middle : guide.active_sector <= 4U ? metal::max(-middle, wedges[guide.active_sector - 1U]) : INFINITY;
        return {metal::min(metal::abs(middle), metal::max(metal::min(metal::abs(rays.x), metal::abs(rays.y)), -middle)), chosen, INFINITY, true};
    }
    case overlay_guide_kind_dwindle_split: {
        const float2 axis = across ? float2(local.x, half_size.x) : float2(local.y, half_size.y);
        return {metal::abs(axis.x - (2.0F * metal::saturate(guide.center_ratio) - 1.0F) * axis.y), INFINITY, INFINITY, false};
    }
    case overlay_guide_kind_snap_strip: {
        const bool4 armed = bool4((uint4(guide.active_sector) >> uint4(0U, 1U, 2U, 3U)) & 1U);
        const float width = share * metal::min(half_size.x, half_size.y);
        const float4 strips = metal::select(float4(INFINITY), half_size.xxyy + float4(local.x, -local.x, local.y, -local.y) - width, armed);
        return {INFINITY, width > 0.0F ? metal::min(metal::min3(strips.x, strips.y, strips.z), strips.w) : INFINITY, INFINITY, true};
    }
    case overlay_guide_kind_resize_seam:
        return {metal::abs(across ? local.y : local.x), INFINITY, rounded_rectangle(pointer.x, pointer.y, float2(guide.grip), guide.grip, true), false};
    case overlay_guide_kind_zone_divider:
        return {metal::min(metal::abs(local.x), metal::abs(local.y)), INFINITY, INFINITY, false};
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto window_control_zone_quad_vertex(const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]],
    const device overlay_zone_pass_uniforms& uniforms [[buffer(0)]],
    const device overlay_zone_instance* const instances [[buffer(1)]]) -> Overlay_vertex_out {
    const uint index = uniforms.zone_offset + instance_id;
    const float4 box = zone_bounds(instances[index], uniforms.frame);
    return overlay_vertex(uniforms.frame, vertex_id, box.xy, box.zw, index);
}

[[fragment]] auto window_control_zone_overlay_fragment(
    const Overlay_vertex_out in [[stage_in]], const device overlay_zone_pass_uniforms& uniforms [[buffer(0)]], const device overlay_zone_instance* const instances [[buffer(1)]]) -> half4 {
    return zone_surface(zone_sample(instances[in.instance_index], in.point, uniforms.frame), in, uniforms);
}

[[vertex]] auto window_control_zone_field_vertex(
    const uint vertex_id [[vertex_id]], const device overlay_zone_pass_uniforms& uniforms [[buffer(0)]], const device overlay_zone_instance* const instances [[buffer(1)]]) -> Overlay_vertex_out {
    const device overlay_zone_instance* const zones = instances + uniforms.zone_offset;
    const float4 box = fold_zones(uniforms.zone_count, float4(float2(FLT_MAX), float2(-FLT_MAX)), [&](const uint index, const float4 held) {
        const float4 bounds = zone_bounds(zones[index], uniforms.frame);
        const float reach = zone_reach(zones[index], uniforms.morph_k);
        return float4(metal::min(held.xy, bounds.xy - reach), metal::max(held.zw, bounds.zw + reach));
    });
    return overlay_vertex(uniforms.frame, vertex_id, box.xy, box.zw, uniforms.zone_offset);
}

[[fragment]] auto window_control_zone_field_fragment(
    const Overlay_vertex_out in [[stage_in]], const device overlay_zone_pass_uniforms& uniforms [[buffer(0)]], const device overlay_zone_instance* const instances [[buffer(1)]]) -> half4 {
    const device overlay_zone_instance* const zones = instances + in.instance_index;
    const auto joined = [&](const uint index, const Zone_sample held) {
        const device overlay_zone_instance& zone = zones[index + 1U];
        const Overlay_box box = Overlay_box::of(zone.bounds);
        const float reach = zone_reach(zone, uniforms.morph_k);
        const auto apart = [&](const float2 shift) {
            const float2 beyond = metal::abs(in.point - box.center - shift) - box.half_size;
            return metal::max(beyond.x, beyond.y);
        };
        const bool near =
            apart(float2(0.0F)) <= metal::max(held.contour.distance + reach, 0.0F) || (uniforms.frame.shadow_color.a > 0.0F && apart(zone.shadow_offset) <= metal::max(held.shadow + reach, 0.0F));
        return near ? zone_merged(held, zone_sample(zone, in.point, uniforms.frame), reach) : held;
    };
    const Zone_sample merged = fold_zones(metal::subsat(uniforms.zone_count, 1U), zone_sample(zones[0], in.point, uniforms.frame), joined);
    return zone_surface(merged, in, uniforms);
}

[[vertex]] auto window_control_tiling_guide_vertex(
    const uint vertex_id [[vertex_id]], const uint instance_id [[instance_id]], const device overlay_frame& frame [[buffer(0)]], const device overlay_tiling_guide_instance* const guides [[buffer(1)]])
    -> Overlay_vertex_out {
    const float4 bounds = guides[instance_id].bounds;
    return overlay_vertex(frame, vertex_id, bounds.xy, bounds.xy + bounds.zw, instance_id);
}

[[fragment]] auto window_control_tiling_guide_fragment(
    const Overlay_vertex_out in [[stage_in]], const device overlay_frame& frame [[buffer(0)]], const device overlay_tiling_guide_instance* const guides [[buffer(1)]]) -> half4 {
    const overlay_tiling_guide_instance guide = guides[in.instance_index];
    const Overlay_box box = Overlay_box::of(guide.bounds);
    const float2 local = in.point - box.center;
    const Field_contour edge = box.contour(local, float4(guide.corner_radius), true);
    const float band = overlay_band(edge, frame.pixel);
    const float inside = shape_coverage(edge.distance, band);
    const Guide_marks marks = guide_marks(guide, local, box.half_size, in.point - guide.pointer);
    const float outline = marks.outlined ? outline_coverage(edge.distance + 0.5F * guide.line_width, guide.line_width, band) : 0.0F;
    const float ink = metal::max3(outline, outline_coverage(marks.line, guide.line_width, frame.pixel), shape_coverage(marks.grip, frame.pixel));
    return overlay_surface(frame,
        {premultiply(guide.secondary_color), inside * shape_coverage(marks.region, frame.pixel), 0.0F, float4(0.0F), premultiply(guide.primary_color, ink * inside)},
        guide.progress,
        in.position.xy);
}
