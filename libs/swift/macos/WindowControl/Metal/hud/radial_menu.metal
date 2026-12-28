#include "overlay_surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Radial_form {
    float scale;
    float round;
    bool open;

    static auto of(const overlay_radial_menu_uniforms& menu) -> Radial_form {
        const bool still = (menu.frame.flags & overlay_flags_reduce_motion) != 0U;
        return {
            still ? 1.0F : metal::mix(metal::saturate(menu.entry_scale), 1.0F, metal::saturate(menu.progress)),
            menu.outer_radius > 0.0F ? metal::smoothstep(0.5F * menu.outer_radius, menu.outer_radius, menu.corner_radius) : 1.0F,
            menu.inner_radius > 0.0F && (menu.frame.flags & overlay_flags_fill_ring) == 0U
        };
    }

    auto contour(const float2 offset, const float outer, const float inner, const float corner) const -> Shape_contour {
        const auto at = placed(offset).at;
        const auto edge = [&](const float radius) {
            const Dual<2> circle = length(at[0], at[1]) - radius;
            return round < 1.0F ? mix(Rounded_rectangle{float2(radius), float4(corner * safe_div(radius, outer)), 1.0F}(at[0], at[1]).distance, circle, round) : circle;
        };
        const Dual<2> ring = open ? max(edge(outer), -edge(inner)) : edge(outer);
        return {ring.value, ring.slope};
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto window_control_radial_menu_vertex(const uint vertex_id [[vertex_id]], const device overlay_radial_menu_uniforms& menu [[buffer(0)]]) -> Overlay_vertex_out {
    const Radial_form form = Radial_form::of(menu);
    const bool centered = (menu.frame.flags & overlay_flags_center_selected) != 0U || menu.deadzone_radius > 0.0F;
    const float reach = overlay_reach(menu.frame, 0.0F) + 2.0F * menu.frame.pixel + menu.border_width;
    const float corner = form.round < 1.0F ? M_SQRT2_F * (menu.outer_radius - overlay_corner_inset(menu.corner_radius, menu.outer_radius)) : 0.0F;
    const float middle = centered ? metal::max(menu.commit_radius, menu.deadzone_radius + 0.5F * menu.border_width) : 0.0F;
    const float outer = metal::max3(menu.outer_radius, corner, middle) * form.scale + reach;
    const float inner = form.open && !centered ? metal::max(menu.inner_radius * form.scale - reach, 0.0F) : 0.0F;
    const uint count = metal::max(menu.segment_count, static_cast<uint>(overlay_minimum_segments));
    const float turn = 2.0F * float((vertex_id >> 1U) % count) / float(count);
    const float radius = metal::select(outer / metal::cospi(1.0F / float(count)), inner, bool(vertex_id & 1U));
    return overlay_vertex(menu.frame, menu.center + float2(metal::sinpi(turn), -metal::cospi(turn)) * radius, 0U);
}

[[fragment]] auto window_control_radial_menu_fragment(const Overlay_vertex_out in [[stage_in]], const device overlay_radial_menu_uniforms& menu [[buffer(0)]]) -> half4 {
    const uint flags = menu.frame.flags;
    const bool opaque = (flags & overlay_flags_reduce_transparency) != 0U;
    const Radial_form form = Radial_form::of(menu);
    const float shrunk = safe_div(1.0F, form.scale);
    const float pixel = menu.frame.pixel * shrunk;
    const float2 offset = (in.point - menu.center) * shrunk;
    const float radius = metal::length(offset);
    const Shape_contour ring = form.contour(offset, menu.outer_radius, menu.inner_radius, menu.corner_radius);
    const float band = overlay_band(ring, pixel);
    const float coverage = shape_coverage(ring.distance, band);

    const auto selected = [&] {
        const float cosine = menu.sector_cosine;
        const auto sector = [&] {
            const float2 along(metal::dot(offset, menu.sector_axis), metal::abs(wedge(menu.sector_axis, offset)));
            const float sine = metal::sqrt(metal::max(1.0F - cosine * cosine, 0.0F));
            const float beside = metal::dot(along, float2(-sine, cosine));
            return shape_coverage(metal::dot(along, float2(cosine, sine)) >= 0.0F ? beside : metal::copysign(radius, beside), pixel);
        };
        const float chosen = (cosine > -1.0F ? sector() : 1.0F) * shape_coverage(menu.commit_radius - radius, pixel);
        const auto stepped = [&] {
            const float place = (radius - menu.ring_origin) / menu.ring_step_width;
            const bool visited = menu.max_visited_ring > 0U && place >= 0.5F && place <= float(menu.max_visited_ring) + 0.5F;
            const float line = metal::abs(place - metal::rint(place)) * menu.ring_step_width;
            const float tick = float(visited) * outline_coverage(line, metal::min(pixel, menu.ring_step_width), pixel);
            const float current = float(menu.max_visited_ring > 0U && metal::floor(place) == float(menu.ring_index));
            const auto ripple = [&] {
                const float crest = 1.0F - metal::smoothstep(0.0F, menu.ripple_width, metal::abs(metal::fract(place - menu.time) - 0.5F));
                return menu.ripple_amplitude * metal::mix(crest, menu.ripple_width, metal::saturate(pixel / menu.ring_step_width));
            };
            const float wave = (flags & overlay_flags_reduce_motion) == 0U && menu.ripple_width > 0.0F && menu.ripple_amplitude > 0.0F ? ripple() : 0.0F;
            return wave + tick * menu.tick_strength + current * menu.step_strength;
        };
        const float pointer = shape_coverage(metal::distance(offset, (menu.pointer - menu.center) * shrunk) - menu.pointer_radius, pixel) * float(menu.pointer_radius > 0.0F);
        return float2(chosen, metal::saturate((menu.ring_step_width > 0.0F ? stepped() : 0.0F) * chosen + pointer * menu.pointer_strength));
    };
    const float2 selection = (flags & overlay_flags_has_selection) != 0U ? selected() : float2(0.0F);

    const Illumination illumination{menu.frame.room, &menu.frame.key};
    const Lit_matter glass = overlay_glass(menu.frame, ring, 0.5F * (menu.outer_radius - metal::select(0.0F, menu.inner_radius, form.open)), pixel);
    const float toward = metal::saturate(0.5F + safe_div(0.5F * metal::dot(offset, float2(menu.frame.room.bearing)), menu.outer_radius));
    const float4 paint = metal::mix(menu.secondary_color, menu.primary_color, metal::mix(toward, 1.0F, selection.x));
    const float gain = 1.0F + menu.frame.headroom * selection.x;
    const float4 body = premultiply(float4(paint.rgb * gain, overlay_opacity(paint.a, opaque)));
    const float4 glow = premultiply(float4(menu.glow_color.rgb * gain, menu.glow_color.a), selection.y);
    const float4 rim = premultiply(menu.border_color, outline_coverage(ring.distance + 0.5F * menu.border_width, menu.border_width, band) * illumination.edge(ring.slope) * menu.rim_intensity);
    const float dot = (flags & overlay_flags_center_selected) != 0U ? shape_coverage(radius - menu.commit_radius, pixel) : 0.0F;
    const float hub = menu.deadzone_radius > 0.0F ? outline_coverage(radius - menu.deadzone_radius, menu.border_width, pixel) : 0.0F;
    const float4 center = premultiply(float4(menu.primary_color.rgb, overlay_opacity(menu.primary_color.a, opaque)), dot);
    return overlay_surface(menu.frame,
        {blend_normal_premul(blend_normal_premul(body, glow), glass.matter),
            coverage,
            overlay_shadow(menu.frame, ring.distance * form.scale),
            float4(0.0F),
            blend_normal_premul(blend_normal_premul(rim * coverage, center), premultiply(menu.border_color, hub)),
            glass.light},
        menu.progress,
        in.position.xy);
}
