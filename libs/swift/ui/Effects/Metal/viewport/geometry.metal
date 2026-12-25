#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/lines.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/random/sequences.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool line_occlusion [[function_constant(0)]];
constant bool pencil_line [[function_constant(1)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Draft_varying {
    float4 position [[position]];
    float4 endpoints [[flat]];
    float4 arc [[flat]];
    float4 segment [[flat]];
    float2 reciprocal_depth [[flat]];
    float2 variation [[flat]];
    uint edge [[flat]];
};

struct Triangle_varying {
    float4 position [[position]];
    float3 world;
};

struct Xray_vertex {
    float4 position [[position]];
    float planes [[clip_distance]][2];
    float3 normal [[user(normal)]];
    float4 color [[user(color)]];
    uint object [[flat, user(object)]];
};

struct Xray_varying {
    float4 position [[position]];
    float3 normal [[user(normal)]];
    float4 color [[user(color)]];
    uint object [[flat, user(object)]];
};

struct Scene_depth {
    float value [[depth(any)]];
};

struct Xray_density {
    float4 value [[color(1)]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto quad_corner(const uint vertex_number) -> float2 { return float2(float(vertex_number & 1U), float((vertex_number >> 1U) & 1U)) * 2.0F - 1.0F; }

static inline auto dash_coverage(const float2 arc, const float phase, const float footprint, const float4 first, const float4 second) -> float {
    const float first_period = metal::dot(first, 1.0F);
    const float total = first_period + metal::dot(second, 1.0F);
    const float lit = metal::dot(first.xz + second.xz, 1.0F);
    const auto sampled = [&] {
        const float4 start(0.0F, first.x + first.y, first_period, first_period + second.x + second.y);
        const float4 widths = float4(first.xz, second.xz);
        const float cycles = footprint / total;
        const float period = metal::dot(metal::precise::fmod(float3(arc, phase), float3(total)), 1.0F) / total;
        const float at = metal::fract(period - metal::fract(0.5F * cycles)) * total;
        const float span = metal::fract(cycles) * total;
        const auto area = [&](const float4 relative) { return metal::max(0.0F, metal::min(span, widths - relative) - metal::max(0.0F, -relative)); };
        return metal::saturate(metal::fma(footprint - span, lit / total, metal::dot(area(at - start) + area(at - total - start), 1.0F)) / footprint);
    };
    return total <= 0.0F || lit >= total ? 1.0F : lit > 0.0F ? sampled() : 0.0F;
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[vertex]] Draft_varying viewport_draft_vertex(
    const uint vertex_number [[vertex_id]], const uint instance [[instance_id]], const constant shader_draft_lines& settings [[buffer(0)]], const device float4* segments [[buffer(1)]]) {
    const shader_view_camera view = settings.camera;
    const float4 options = settings.options;
    const uint passes = pencil_line ? uint(options.z) : 1U;
    const uint index = instance / passes;
    const uint pass = instance % passes;
    const float4 start = segments[index * 3U];
    const float4 end = segments[index * 3U + 1U];
    const float4 attributes = segments[index * 3U + 2U];
    const float4 a = view.projection * float4(start.xyz, 1.0F);
    const float4 b = view.projection * float4(end.xyz, 1.0F);
    const auto interval = [](const float head, const float tail) {
        return head < 0.0F ? (tail < 0.0F ? float2(1.0F, 0.0F) : float2(head / (head - tail), 1.0F)) : (tail < 0.0F ? float2(0.0F, head / (head - tail)) : float2(0.0F, 1.0F));
    };
    const float2 near = interval(a.z, b.z);
    const float2 far = interval(a.w - a.z, b.w - b.z);
    const float2 eye = interval(a.w - 1e-6F, b.w - 1e-6F);
    const float2 clipped(metal::max3(near.x, far.x, eye.x), metal::min3(near.y, far.y, eye.y));
    const float4 first = metal::mix(a, b, clipped.x);
    const float4 second = metal::mix(a, b, clipped.y);
    const float2 start_pixel = shading::ndc_to_pixel(first.xy / metal::max(first.w, 1e-6F), options.xy);
    const float2 end_pixel = shading::ndc_to_pixel(second.xy / metal::max(second.w, 1e-6F), options.xy);
    const float segment_pixels = metal::fast::length(end_pixel - start_pixel);
    const float2 tangent = segment_pixels > 0.0F ? (end_pixel - start_pixel) / segment_pixels : float2(1.0F, 0.0F);
    const float2 normal = float2(-tangent.y, tangent.x);
    const float width = line_occlusion ? metal::max(settings.visible.width, settings.hidden.width) : settings.visible.width;
    const float padding = width * 0.5F + 1.0F + (pencil_line ? settings.pencil.x + 2.0F * settings.pencil.y : 0.0F);
    const float2 corner = quad_corner(vertex_number);
    const float4 clip = corner.x < 0.0F ? first : second;
    const float2 offset = padding * (normal * corner.y + tangent * corner.x) * float2(2.0F, -2.0F) / options.xy;
    const float4 position = float4(clip.xy + offset * clip.w, clip.zw);
    const bool projected_arc = attributes.y > 0.0F;
    const float arc_length = projected_arc ? segment_pixels : (end.w - start.w) * (clipped.y - clipped.x);
    const float2 depths = float2(first.z / metal::max(first.w, 1e-6F), second.z / metal::max(second.w, 1e-6F));
    return {
        clipped.x > clipped.y ? float4(2.0F, 2.0F, 2.0F, 1.0F) : position,
        float4(start_pixel, end_pixel),
        float4(projected_arc ? start.w : metal::mix(start.w, end.w, clipped.x), arc_length, depths),
        float4(clipped, attributes.z, attributes.y),
        1.0F / metal::max(float2(first.w, second.w), 1e-6F),
        pencil_line ? unit_draws(int4(as_type<int>(attributes.x), int(pass), 0, 0), as_type<uint>(settings.graphite.w)).xy : float2(0.0F),
        as_type<uint>(attributes.x)
    };
}

[[fragment]] float4 viewport_draft_fragment(const Draft_varying in [[stage_in]],
    const constant shader_draft_lines& settings [[buffer(0)]],
    const metal::depth2d<float, metal::access::read> scene [[texture(0), function_constant(line_occlusion)]]) {
    const float2 pixel = in.position.xy;
    const float2 a = in.endpoints.xy;
    const float2 b = in.endpoints.zw;
    const float2 ab = b - a;
    const float distance = metal::fast::length(ab);
    const float2 tangent = distance > 0.0F ? ab / distance : float2(1.0F, 0.0F);
    const float2 normal = float2(-tangent.y, tangent.x);
    const float coordinate = metal::dot(pixel - a, tangent);
    const float progress = metal::saturate(coordinate / metal::max(distance, FLT_MIN));
    const float ndc_depth = metal::mix(in.arc.z, in.arc.w, progress);
    const float reciprocal = metal::mix(in.reciprocal_depth.x, in.reciprocal_depth.y, progress);
    const float perspective = progress * in.reciprocal_depth.y / reciprocal;
    const float world_distance = metal::mix(in.segment.x, in.segment.y, perspective) * in.segment.z;
    const float arc = (in.segment.w > 0.0F ? progress : perspective) * in.arc.y;
    const float arc_aa = metal::max(metal::fwidth(arc), 1e-6F);
    const float4 visibility = settings.visibility;
    const float depth_delta = line_occlusion ? ndc_depth - scene.read(uint2(pixel)) - visibility.x : -INFINITY;
    const bool hidden = depth_delta > 0.0F;
    const shader_draft_stroke pen = hidden ? settings.hidden : settings.visible;
    const float4 stroke = pen.color;
    const float4 pencil = settings.pencil;
    const float4 graphite = settings.graphite;
    const uint seed = as_type<uint>(graphite.w);
    const float wobble = pencil_line ? pencil.y * gradient_noise(float2(world_distance * graphite.x, in.variation.x), branch(seed, in.edge)) : 0.0F;
    const float shift = pencil_line ? (in.variation.y - 0.5F) * pencil.y : 0.0F;
    const float extension = pencil_line ? pencil.x * in.variation.x : 0.0F;
    const float2 start = a - tangent * extension + normal * (wobble + shift);
    const float2 end = b + tangent * extension + normal * (wobble + shift);
    const float pressure = pencil_line ? metal::mix(1.0F, metal::mix(graphite.y, 1.0F, metal::fast::powr(metal::saturate(metal::sinpi(progress)), graphite.z)), pencil.z) : 1.0F;
    const float width = pen.width * pressure;
    const float radius = 0.5F * metal::max(1.0F, width);
    const auto rectangular = [&]() {
        const float2 midpoint = (start + end) * 0.5F;
        const float2 local = float2(metal::dot(pixel - midpoint, tangent), metal::dot(pixel - midpoint, normal));
        const float cap = pen.cap == shader_draft_cap_square ? radius : 0.0F;
        return sdf_rounded_box(local, float2(0.5F * metal::fast::length(end - start) + cap, radius), 0.0F);
    };
    const float edge = pen.cap == shader_draft_cap_round ? metal::fast::length(segment_offset(pixel, start, end)) - radius : rectangular();
    const float coverage = metal::saturate(0.5F - edge) * metal::saturate(width);
    const float dash = dash_coverage(float2(in.arc.x, arc), pen.phase, arc_aa, pen.first, pen.second);
    const float grain = pencil_line ? metal::mix(1.0F, sample_sequence(uint2(pixel), 0U, branch(seed, 1U))(0U).scalar(), pencil.w) : 1.0F;
    const float fade = hidden ? 1.0F - visibility.y * metal::smoothstep(0.0F, visibility.z, depth_delta) : 1.0F;
    return shading::with_coverage(stroke, coverage * dash * grain * fade);
}

[[vertex]] Triangle_varying viewport_mesh_vertex(const uint vertex_number [[vertex_id]], const constant shader_section_cut& settings [[buffer(0)]], const device float4* geometry [[buffer(1)]]) {
    const uint index = vertex_number * 3U;
    const float3 point = geometry[index].xyz;
    return {settings.camera.projection * float4(point, 1.0F), point};
}

[[fragment]] float4 viewport_section_winding(const Triangle_varying in [[stage_in]], const bool front [[front_facing]], const constant shader_section_cut& settings [[buffer(0)]]) {
    const shader_view_camera view = settings.camera;
    const shader_view_plane cut = settings.plane;
    const float4 viewport_size = settings.bounds;
    const shading::Ray_segment ray = viewport::view_ray(view, uint2(viewport_size.xy), in.position.xy);
    const float cap = viewport::plane_hit(cut, ray);
    const float depth = metal::dot(in.world - ray.origin, ray.direction);
    const bool filled = metal::isfinite(cap) && cap > 0.0F && depth > cap + viewport_size.z;
    return float4(filled ? (front ? 1.0F : -1.0F) : 0.0F, 0.0F, 0.0F, 0.0F);
}

[[vertex]] float4 viewport_fullscreen_vertex(const uint vertex_number [[vertex_id]]) {
    const float2 corner = float2(float((vertex_number << 1U) & 2U), float(vertex_number & 2U));
    return float4(corner * 2.0F - 1.0F, 0.0F, 1.0F);
}

[[fragment]] Scene_depth viewport_scene_depth(
    const float4 pixel [[position]], const constant shader_view_camera& camera [[buffer(0)]], const metal::texture2d<float, metal::access::read> positions [[texture(0)]]) {
    return {metal::saturate(shading::scene_depth(camera.projection, positions.read(uint2(pixel.xy))))};
}

[[fragment]] float4 viewport_section_cap(const float4 pixel [[position]],
    const constant shader_section_cut& settings [[buffer(0)]],
    const metal::texture2d<float, metal::access::read> winding [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(1)]]) {
    const shader_view_camera view = settings.camera;
    const shader_view_plane cut = settings.plane;
    const uint2 size = texture_extent(winding);
    const uint2 p = uint2(pixel.xy);
    const float4 position = scene.read(p);
    const shading::Ray_segment ray = viewport::view_ray(view, size, pixel.xy);
    const float depth = viewport::plane_hit(cut, ray);
    const bool intersects = metal::isfinite(depth) && depth > 0.0F;
    const float3 point = intersects ? ray.origin + ray.direction * depth : cut.origin;
    const bool filled = intersects && metal::abs(winding.read(p).r) >= 0.5F && viewport::view_depth(view, point) < viewport::positive_depth(view, position) + settings.bounds.z;
    const auto mark = [&]() {
        const float4 style = settings.pattern;
        const float2 uv = rotation(style.y) * viewport::plane_uv(cut, point);
        const float slope = metal::length(float2(metal::dfdx(uv.y), metal::dfdy(uv.y)));
        const float hatch = style.x > 0.0F ? shading::line_coverage(shading::periodic_distance(uv.y / style.x) * style.x, slope, style.z) : 0.0F;
        const auto inside_cut = [&](const int2 offset) { return metal::step(0.5F, metal::abs(clamped(winding, int2(p) + offset * int(style.w)).r)); };
        const float border = style.w > 0.0F ? 1.0F - metal::min(metal::min(inside_cut(int2(1, 0)), inside_cut(int2(-1, 0))), metal::min(inside_cut(int2(0, 1)), inside_cut(int2(0, -1)))) : 0.0F;
        return blend_normal_premul(premultiply(settings.color), shading::with_coverage(settings.ink, metal::max(hatch, border)));
    };
    const float4 color = mark();
    return filled ? color : float4(0.0F);
}

[[vertex]] Xray_vertex viewport_xray_vertex(const uint vertex_number [[vertex_id]], const constant shader_xray& settings [[buffer(0)]], const device float4* geometry [[buffer(1)]]) {
    const uint index = vertex_number * 3U;
    const float4 clip = settings.camera.projection * float4(geometry[index].xyz, 1.0F);
    return {viewport::brought_forward(clip, settings.selection.y), {clip.z, clip.w - clip.z}, geometry[index + 1U].xyz, geometry[index + 2U], as_type<uint>(geometry[index].w)};
}

[[fragment]] Xray_density viewport_xray_accumulate(const Xray_varying in [[stage_in]], const constant shader_xray& settings [[buffer(0)]]) {
    const float4 style = settings.style;
    const float4 selection = settings.selection;
    const float3 incoming = -viewport::view_ray(settings.camera, uint2(selection.zw), in.position.xy).direction;
    const float cosine = metal::saturate(metal::abs(metal::dot(safe_normalize(in.normal), incoming)));
    const float rim = metal::mix(style.z, 1.0F, metal::fast::powr(1.0F - cosine, style.y));
    const bool focus = in.object == as_type<uint>(selection.x);
    const float density = rim * metal::max(0.0F, in.color.a) * style.x * (focus ? 1.0F : style.w);
    return {float4(in.color.rgb * density, density)};
}

[[fragment]] float4 viewport_xray_resolve(const Xray_density accumulated) {
    const float alpha = optical_coverage(accumulated.value.a);
    return float4(accumulated.value.rgb * alpha / metal::max(accumulated.value.a, FLT_MIN), alpha);
}
