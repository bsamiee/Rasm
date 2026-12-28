#include "graphics/effects/transitions/flat.h"
#include "graphics/effects/transitions/sheets.h"
#include "graphics/shading/textures.h"
#include "overlay_surface.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint window_proxy_mode [[function_constant(overlay_proxy_mode_index)]];
constant bool window_proxy_uses_texture [[function_constant(overlay_proxy_texture_index)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Edge_axes {
    bool horizontal;
    bool mirrored;

    static auto of(const overlay_edge_direction edge) -> Edge_axes {
        return {edge == overlay_edge_direction_left || edge == overlay_edge_direction_right, edge == overlay_edge_direction_top || edge == overlay_edge_direction_left};
    }

    auto turned(const float2 at) const -> float2 { return metal::select(at, at.yx, horizontal); }

    auto flipped(const float2 at) const -> float2 { return float2(at.x, metal::select(at.y, 1.0F - at.y, mirrored)); }

    auto toward(const float2 uv) const -> float2 { return flipped(turned(uv)); }

    auto back(const float2 along) const -> float2 { return turned(flipped(along)); }
};

template <typename Capture>
struct Window_picture {
    Capture capture;
    const device overlay_window_proxy_uniforms& uniforms;
    const device overlay_window_proxy_instance& window;

    auto contour(const float2 local) const -> Shape_contour {
        return Overlay_box::of(window.bounds).contour(local, window.corner_radii, ((window.flags | uniforms.frame.flags) & overlay_flags_continuous_corners) != 0U);
    }

    auto operator()(const float2 uv, const metal::float2x2 steps = metal::float2x2(0.0F), const float magnified = 1.0F) const -> float4 {
        const float2 size = window.bounds.zw;
        const float2 local = (uv - 0.5F) * size;
        const float band = metal::max3(metal::length(steps[0] * size), metal::length(steps[1] * size), uniforms.frame.pixel);
        const float distance = contour(local).distance;
        const float covered = shape_coverage(distance, band);
        const float rim = magnified * uniforms.rim_width * float((window.flags & (overlay_flags_hovered | overlay_flags_selected)) != 0U);
        const float shadow = covered < 1.0F && uniforms.frame.shadow_color.a > 0.0F ? overlay_shadow(uniforms.frame, contour(local - uniforms.shadow_offset * magnified).distance / magnified) : 0.0F;
        const float4 beneath = premultiply(float4(uniforms.frame.shadow_color), shadow * (1.0F - covered));
        return source_over(
            source_over(beneath, covered > 0.0F ? capture(uv, steps) * covered : float4(0.0F)), premultiply(float4(uniforms.rim_color), outline_coverage(distance + 0.5F * rim, rim, band)));
    }
};

template <typename Capture>
Window_picture(Capture, const device overlay_window_proxy_uniforms&, const device overlay_window_proxy_instance&) -> Window_picture<Capture>;

template <typename Picture>
struct Placed_picture {
    Picture picture;
    float2 origin;
    float2 scale;

    auto operator()(const float2 uv, const metal::float2x2 steps = metal::float2x2(0.0F)) const -> float4 { return picture(origin + uv * scale, {steps[0] * scale, steps[1] * scale}); }
};

template <typename Picture>
Placed_picture(Picture, float2, float2) -> Placed_picture<Picture>;

struct Clear_picture {
    auto operator()(const float2, const metal::float2x2 = metal::float2x2(0.0F)) const -> float4 { return float4(0.0F); }
};

template <typename Leaving>
struct Leaving_picture {
    Leaving first;
    Clear_picture second = {};

    auto motion(const float2, const bool = false, const float = 0.0F) const -> float3 { return float3(0.0F); }

    auto depth(const float2, const bool) const -> float { return 1.0F; }

    auto guided(const float2, const float2) const -> float { return 0.0F; }
};

template <typename Leaving>
Leaving_picture(Leaving) -> Leaving_picture<Leaving>;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto proxy_margins(const overlay_window_proxy_uniforms& uniforms, const float pad) -> float4 {
    const float shadow = overlay_shadow_extent(uniforms.frame);
    const float2 shift = metal::select(float2(0.0F), float2(uniforms.shadow_offset), shadow > 0.0F);
    return metal::max(float4(shadow - shift, shadow + shift), pad);
}

static inline auto proxy_phase(const float progress, const float2 interval) -> float {
    return interval.x < interval.y ? metal::smoothstep(interval.x, interval.y, progress) : metal::step(interval.x, progress);
}

static inline auto proxy_funnel(const overlay_window_proxy_uniforms& uniforms, const overlay_window_proxy_instance& window, const float2 uv, const float progress) -> float2 {
    const Edge_axes axes = Edge_axes::of(window.edge);
    const float2 inverse = 1.0F / window.bounds.zw;
    const float2 low = axes.toward((window.target_bounds.xy - window.bounds.xy) * inverse);
    const float2 high = axes.toward((window.target_bounds.xy + window.target_bounds.zw - window.bounds.xy) * inverse);
    const float2 phases(proxy_phase(progress, uniforms.genie_near), proxy_phase(progress, uniforms.genie_far));
    const float2 ends = metal::mix(float2(0.0F, 1.0F), float2(metal::max(low.y, high.y)), phases.yx);
    const Funnel_sample source = funnel_source(axes.toward(uv), ends, 0.5F, [&](const float along) -> Funnel_section {
        const float share = phases.x * (0.5F - 0.5F * metal::cospi(metal::saturate(along)));
        return {metal::mix(0.5F, 0.5F * (low.x + high.x), share), metal::mix(1.0F, high.x - low.x, share)};
    });
    return axes.back(source.point);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] auto window_control_window_proxy_vertex(const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]],
    const device overlay_window_proxy_uniforms& uniforms [[buffer(0)]],
    const device overlay_window_proxy_instance* const instances [[buffer(1)]]) -> Overlay_vertex_out {
    const device overlay_window_proxy_instance& window = instances[instance_id];
    const float4 bounds(window.bounds.xy, window.bounds.xy + window.bounds.zw);
    const float4 target = window_proxy_mode == overlay_window_proxy_mode_genie ? float4(window.target_bounds.xy, window.target_bounds.xy + window.target_bounds.zw) : bounds;
    const float4 margins = proxy_margins(uniforms, window.shadow_pad);
    return overlay_vertex(uniforms.frame, vertex_id, metal::min(bounds.xy, target.xy) - margins.xy, metal::max(bounds.zw, target.zw) + margins.zw, instance_id);
}

[[fragment]] auto window_control_window_proxy_fragment(const Overlay_vertex_out in [[stage_in]],
    const metal::texture2d<half> proxy_texture [[texture(0), function_constant(window_proxy_uses_texture)]],
    const device overlay_window_proxy_uniforms& uniforms [[buffer(0)]],
    const device overlay_window_proxy_instance* const instances [[buffer(1)]]) -> half4 {
    const device overlay_window_proxy_instance& window = instances[in.instance_index];
    const uint flags = window.flags | uniforms.frame.flags;
    const float progress = metal::saturate(window.progress);
    const float pixel = uniforms.frame.pixel;
    const float2 size = window.bounds.zw;
    const float2 uv = (in.point - window.bounds.xy) / size;
    const auto captured = [&](const float2 at, const metal::float2x2 steps) {
        constexpr metal::sampler linear(metal::filter::linear, metal::address::clamp_to_edge);
        const float2 extent = float2(texture_extent(proxy_texture));
        const float2 span = window.uv_bounds.zw;
        const float2 inset = metal::min(0.5F / extent, 0.5F * span);
        const float2 texels = span * extent;
        const float side = metal::sqrt(float(overlay_most_taps));
        const float2 taps = metal::clamp(metal::ceil(0.5F * float2(metal::length(steps[0] * texels), metal::length(steps[1] * texels))), 1.0F, side);
        const float4 sum = fold(Steps<overlay_most_taps>(taps.x * taps.y), float4(0.0F), [&](const uint tap, const float4 held) {
            const float2 place = (float2(uint2(tap % uint(taps.x), tap / uint(taps.x))) + 0.5F) / taps - 0.5F;
            return held + float4(proxy_texture.sample(linear, window.uv_bounds.xy + metal::clamp((at + steps * place) * span, inset, span - inset), metal::level(0.0F)));
        });
        return sum / (taps.x * taps.y);
    };
    const auto capture = [&](const float2 at, const metal::float2x2 steps) { return window_proxy_uses_texture ? captured(at, steps) : float4(0.0F); };
    const Window_picture picture{capture, uniforms, window};

    const auto ordered = [&] {
        const Leaving_picture pictures{picture};
        return transition_between(
            progress,
            [&](const bool gone) { return gone ? float4(0.0F) : picture(uv); },
            [&] { return drawn(window.change, window.change, located(window.change, {.uv = uv, .extent = size, .pixel = float2(pixel), .progress = progress}), pictures); });
    };
    const auto filmed = [&] {
        const float4 margins = proxy_margins(uniforms, window.shadow_pad) + 2.0F * pixel;
        const float2 extent = size + margins.xy + margins.zw;
        const Leaving_picture pictures{Placed_picture{picture, -margins.xy / size, extent / size}};
        const float side = short_side(window.change) * metal::min(extent.x, extent.y) / metal::min(size.x, size.y);
        const Transition_location at{.uv = (in.point - window.bounds.xy + margins.xy) / extent, .extent = extent, .side = side, .pixel = float2(pixel), .progress = 0.5F * progress};
        return progress > 0.0F ? (1.0F - progress) * drawn(window.change, window.change, at, pictures) : picture(uv);
    };
    const auto funneled = [&] {
        const float2 warped = proxy_funnel(uniforms, window, uv, progress);
        const metal::float2x2 steps(metal::dfdx(warped), metal::dfdy(warped));
        const float magnified = metal::max(metal::max(metal::length(steps[0] * size), metal::length(steps[1] * size)) / pixel, FLT_EPSILON);
        return (1.0F - proxy_phase(progress, float2(uniforms.genie_fade_start, 1.0F))) * (progress > 0.0F ? picture(warped, steps, magnified) : picture(uv));
    };
    const auto peeked = [&] {
        const Edge_axes axes = Edge_axes::of(window.edge);
        const float2 span = axes.turned(size);
        const float2 along = axes.toward(uv);
        const float open = metal::smoothstep(0.0F, metal::max(window.edge_peek_extent, pixel), (1.0F - metal::saturate(along.y)) * span.y);
        const float veil = (flags & overlay_flags_reduce_motion) != 0U ? 1.0F : metal::mix(1.0F, open, uniforms.peek_veil);
        const float handle =
            shape_coverage(metal::abs(along.x - 0.5F) * span.x - metal::min(uniforms.peek_length, 0.5F * span.x), pixel) * shape_coverage(picture.contour((uv - 0.5F) * size).distance, pixel);
        return (1.0F - progress) * source_over(picture(uv) * veil, premultiply(float4(uniforms.peek_color), handle * (1.0F - open)));
    };
    const float opacity = overlay_opacity(metal::saturate(window.opacity), (flags & overlay_flags_reduce_transparency) != 0U);
    const auto left = [&] {
        switch (overlay_window_proxy_mode(window_proxy_mode)) {
        case overlay_window_proxy_mode_order:
            return ordered();
        case overlay_window_proxy_mode_camera:
            return filmed();
        case overlay_window_proxy_mode_genie:
            return funneled();
        case overlay_window_proxy_mode_edge_peek:
            return peeked();
        }
    };
    return half4(opacity * left());
}
