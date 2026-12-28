#include "overlay_surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Zone_look {
    metal::float4x4 paint;
    float4 box;
    float4 state;

    [[gnu::always_inline]] friend auto operator+(const Zone_look& a, const Zone_look& b) -> Zone_look { return {a.paint + b.paint, a.box + b.box, a.state + b.state}; }

    [[gnu::always_inline]] friend auto operator*(const float share, const Zone_look& a) -> Zone_look { return {share * a.paint, share * a.box, share * a.state}; }
};

struct Zone_sample {
    Shape_contour contour;
    Shape_contour shadow;
    Zone_look look;
};

struct Zone_group {
    Shape_join<Zone_look> body;
    Shape_join<float> shadow;

    [[gnu::always_inline]] static auto of(const float reach) -> Zone_group { return {{reach, {metal::float4x4(0.0F), float4(0.0F), float4(0.0F)}}, {reach, 0.0F}}; }

    [[gnu::always_inline]] auto with(const thread Zone_sample& zone) const -> Zone_group { return {body.joined(zone.contour, zone.look), shadow.joined(zone.shadow, 0.0F)}; }

    [[gnu::always_inline]] auto sample() const -> Zone_sample { return {body.contour(), shadow.contour(), body.mixed()}; }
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

[[gnu::always_inline]] static inline auto zone_sample(const overlay_zone_instance zone, const float2 point, const overlay_frame& frame) -> Zone_sample {
    const Overlay_box box = Overlay_box::of(zone.bounds);
    const float2 local = point - box.center;
    const bool continuous = ((zone.flags | frame.flags) & overlay_flags_continuous_corners) != 0U;
    const Shape_contour contour = box.contour(local, zone.corner_radii, continuous);
    return {
        contour,
        frame.shadow_color.a > 0.0F && metal::any(zone.shadow_offset != 0.0F) ? box.contour(local - zone.shadow_offset, zone.corner_radii, continuous) : contour,
        {metal::float4x4(zone.fill_color, zone.accent_color, zone.border_color, float4(zone.border_width, zone.glow_radius, zone.sensitivity_halo, zone.halo_width)),
            float4(box.center, box.half_size),
            float4(metal::max(corner_radius(zone.corner_radii, local), 0.25F * metal::min(box.half_size.x, box.half_size.y)),
                float(zone_active(zone.flags)),
                zone.progress,
                float(((zone.flags | frame.flags) & overlay_flags_reduce_transparency) != 0U))}
    };
}

[[gnu::always_inline]] static inline auto zone_surface(const thread Zone_sample& zone, const Overlay_vertex_out in, const device overlay_zone_pass_uniforms& uniforms) -> half4 {
    const device overlay_frame& frame = uniforms.frame;
    const Illumination illumination{frame.room, &frame.key};
    const float distance = zone.contour.distance;
    const float2 slope = zone.contour.slope;
    const float band = overlay_band(zone.contour, frame.pixel);
    const metal::float4x4 paints = zone.look.paint;
    const float border_width = paints[3].x;
    const float glow_radius = paints[3].y;
    const float halo = paints[3].z;
    const float activity = zone.look.state.y;
    const bool opaque = zone.look.state.w > 0.5F;
    const Lit_matter glass = overlay_glass(frame, zone.contour, zone.look.state.x, frame.pixel);
    const float2 toward(frame.room.bearing);
    const float along = metal::dot((in.point - zone.look.box.xy) / metal::max(zone.look.box.zw, 1.0F), toward);
    const float diagonal = metal::saturate(0.5F + safe_div(0.5F * along, metal::abs(toward.x) + metal::abs(toward.y)));
    const float4 paint = metal::mix(paints[0], paints[1], diagonal * metal::max(activity, uniforms.accent));
    const float gain = 1.0F + frame.headroom * activity;
    const float hairline = outline_coverage(distance + 0.5F * border_width, border_width, band) * (frame.thickness > 0.0F ? illumination.edge(slope) : 1.0F);
    const float ring = halo > 0.0F ? outline_coverage(distance - 0.5F * halo, paints[3].w, band) * activity * uniforms.halo_strength : 0.0F;
    return overlay_surface(frame,
        {source_over(premultiply(float4(paint.rgb * gain, overlay_opacity(paint.a, opaque))), glass.matter),
            shape_coverage(distance, band),
            overlay_shadow(frame, zone.shadow.distance),
            premultiply(float4(uniforms.glow_color.rgb * gain, uniforms.glow_color.a), overlay_glow(frame, distance, glow_radius) * activity),
            premultiply(paints[2], metal::saturate(hairline + ring)),
            glass.light},
        zone.look.state.z,
        in.position.xy);
}

// --- [GUIDES]

static inline auto guide_marks(const overlay_tiling_guide_instance guide, const float2 local, const float2 half_size, const float2 pointer) -> Guide_marks {
    const float share = metal::clamp(guide.center_ratio, 0.0F, 0.5F);
    const bool across = guide.active_sector != 0U;
    switch (guide.kind) {
    case overlay_guide_kind_drop_zone: {
        const float middle = Rounded_rectangle{half_size * (2.0F * share), float4(0.0F), 0.0F}(local.x, local.y).distance;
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
        return {metal::abs(across ? local.y : local.x), INFINITY, metal::length(pointer) - guide.grip, false};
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

    struct Zone_groups {
        Zone_group flowing;
        Zone_group apart;
    };

    const auto joined = [&](const uint index, const Zone_groups held) __attribute__((always_inline)) -> Zone_groups {
        const device overlay_zone_instance& zone = zones[index];
        const Overlay_box box = Overlay_box::of(zone.bounds);
        const float reach = zone_reach(zone, uniforms.morph_k);
        const auto apart = [&](const float2 shift) {
            const float2 beyond = metal::abs(in.point - box.center - shift) - box.half_size;
            return metal::max(beyond.x, beyond.y);
        };
        const thread Zone_group& group = reach > 0.0F ? held.flowing : held.apart;
        const bool near = group.body.counts(apart(float2(0.0F))) || (uniforms.frame.shadow_color.a > 0.0F && group.shadow.counts(apart(zone.shadow_offset)));
        const auto drawn = [&]() __attribute__((always_inline)) -> Zone_groups {
            const Zone_sample own = zone_sample(zone, in.point, uniforms.frame);
            return reach > 0.0F ? Zone_groups{held.flowing.with(own), held.apart} : Zone_groups{held.flowing, held.apart.with(own)};
        };
        return near ? drawn() : held;
    };
    const Zone_groups groups = fold_zones(uniforms.zone_count, Zone_groups{Zone_group::of(uniforms.morph_k), Zone_group::of(0.0F)}, joined);
    return zone_surface(groups.apart.with(groups.flowing.sample()).sample(), in, uniforms);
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
    const Shape_contour edge = box.contour(local, float4(guide.corner_radius), true);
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
