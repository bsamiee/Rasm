#include "graphics/shading/blend.h"
#include "graphics/shading/noise.h"
#include "viewport/marks.h"
#include "viewport/viewport.h"

using namespace viewport;

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool line_occlusion [[function_constant(0)]];
constant bool pencil_line [[function_constant(1)]];

// --- [MODELS] --------------------------------------------------------------------------

struct Draft_varying {
    float4 position [[position]];
    float4 endpoints [[flat]];
    float4 arc [[flat]];
    float4 segment [[flat]];
    float2 reciprocal_depth [[flat]];
    uint edge [[flat]];
    uint pass [[flat]];
};

struct Triangle_varying {
    float4 position [[position]];
    float3 world;
    float3 normal;
    float4 color;
};

struct Xray_varying {
    float4 position [[position]];
    float3 world;
    float3 normal;
    float4 color;
    uint object [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto quad_corner(const uint vertex_number) -> float2 { return float2(float(vertex_number & 1U), float((vertex_number >> 1U) & 1U)) * 2.0F - 1.0F; }

static inline auto scale_coverage(const float width) -> float { return min(width, 1.0F); }

static inline auto dash_coverage(const float arc, const float phase, const float footprint, const float4 first, const float4 second) -> float {
    const float4 a = float4(first.x, first.x + first.y, first.x + first.y + first.z, dot(first, 1.0F));
    const float4 b = a.w + float4(second.x, second.x + second.y, second.x + second.y + second.z, dot(second, 1.0F));
    const float total = b.w;
    const float at = fract((arc + phase) / max(total, FLT_MIN)) * total;
    const float signed_distance = min(min(max(-at, at - a.x), max(a.y - at, at - a.z)), min(max(a.w - at, at - b.x), max(b.y - at, at - b.z)));
    return total > 0.0F ? mix(saturate(0.5F - signed_distance / footprint), dot(first.xz + second.xz, 1.0F) / total, smoothstep(0.4F * total, total, footprint)) : 1.0F;
}

static inline auto line_offset(const float4 clip, const float2 offset, const float2 size) -> float4 { return float4(clip.xy + offset * float2(2.0F, -2.0F) * clip.w / size, clip.zw); }

static inline auto scene_depth(const float4 scene, const float4x4 projection) -> float {
    const float4 projected = projection * float4(scene.xyz, 1.0F);
    return scene.w > 0.0F && projected.w > 0.0F && isfinite(projected.z) ? projected.z / projected.w : INFINITY;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] Draft_varying viewport_draft_vertex(
    const uint vertex_number [[vertex_id]], const uint instance [[instance_id]], const constant float4* settings [[buffer(0)]], const device float4* segments [[buffer(1)]]) {
    const Camera view = camera(settings);
    const float4 options = settings[10];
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
    const float2 eye = interval(a.w - 1e-6F, b.w - 1e-6F);
    const float2 clipped = float2(max(near.x, eye.x), min(near.y, eye.y));
    const float4 first = mix(a, b, clipped.x);
    const float4 second = mix(a, b, clipped.y);
    const float2 start_pixel = ndc_to_pixel(first.xy / max(first.w, 1e-6F), options.xy);
    const float2 end_pixel = ndc_to_pixel(second.xy / max(second.w, 1e-6F), options.xy);
    const float segment_pixels = fast::length(end_pixel - start_pixel);
    const float2 tangent = segment_pixels > 0.0F ? (end_pixel - start_pixel) / segment_pixels : float2(1.0F, 0.0F);
    const float2 normal = float2(-tangent.y, tangent.x);
    const float4 visible_style = settings[11];
    const float4 hidden_style = line_occlusion ? settings[15] : visible_style;
    const float padding = max(visible_style.x, hidden_style.x) * 0.5F + 1.0F + (pencil_line ? settings[19].x + 2.0F * settings[19].y : 0.0F);
    const float2 corner = quad_corner(vertex_number);
    const float4 clip = corner.x < 0.0F ? first : second;
    const float4 position = line_offset(clip, padding * (normal * corner.y + tangent * corner.x), options.xy);
    const float2 arc_range = mix(float2(start.w), float2(end.w), clipped);
    const bool projected_arc = attributes.y > 0.0F;
    const float arc_length = projected_arc ? segment_pixels : arc_range.y - arc_range.x;
    const float2 depths = float2(first.z / max(first.w, 1e-6F), second.z / max(second.w, 1e-6F));
    return {clipped.x > clipped.y ? float4(2.0F, 2.0F, 2.0F, 1.0F) : position,
        float4(start_pixel, end_pixel),
        float4(projected_arc ? start.w : arc_range.x, arc_length, depths),
        float4(clipped, attributes.z, attributes.y),
        1.0F / max(float2(first.w, second.w), 1e-6F),
        as_type<uint>(attributes.x),
        pass};
}

[[fragment]] float4 viewport_draft_fragment(
    const Draft_varying in [[stage_in]], const constant float4* settings [[buffer(0)]], const texture2d<float, access::read> scene [[texture(0), function_constant(line_occlusion)]]) {
    const float2 pixel = in.position.xy;
    const float2 a = in.endpoints.xy;
    const float2 b = in.endpoints.zw;
    const float2 ab = b - a;
    const float distance = fast::length(ab);
    const float2 tangent = distance > 0.0F ? ab / distance : float2(1.0F, 0.0F);
    const float2 normal = float2(-tangent.y, tangent.x);
    const float coordinate = dot(pixel - a, tangent);
    const float progress = saturate(coordinate / max(distance, FLT_MIN));
    const float ndc_depth = mix(in.arc.z, in.arc.w, progress);
    const float reciprocal = mix(in.reciprocal_depth.x, in.reciprocal_depth.y, progress);
    const float perspective = progress * in.reciprocal_depth.y / reciprocal;
    const float world_distance = mix(in.segment.x, in.segment.y, perspective) * in.segment.z;
    const float arc = in.arc.x + (in.segment.w > 0.0F ? progress : perspective) * in.arc.y;
    const float arc_aa = max(fwidth(arc), 1e-6F);
    const float4 visibility = settings[20];
    const float depth_delta = line_occlusion ? ndc_depth - scene_depth(scene.read(uint2(pixel)), load_matrix(settings)) - visibility.x : -INFINITY;
    const bool hidden = depth_delta > 0.0F;
    const uint base = hidden ? 15U : 11U;
    const float4 style = settings[base];
    const float4 stroke = settings[base + 1U];
    const float4 pencil = settings[19];
    const float2 pressure_seed = unit_draws(int4(int(in.edge), int(in.pass), 0, 0), 83U).xy;
    const float wobble = pencil_line ? pencil.y * gradient_noise(2, float4(world_distance, pressure_seed.x * 61.0F, 0.0F, 0.0F), in.edge) : 0.0F;
    const float shift = pencil_line ? (pressure_seed.y - 0.5F) * pencil.y : 0.0F;
    const float extension = pencil_line ? pencil.x * pressure_seed.x : 0.0F;
    const float2 start = a - tangent * extension + normal * (wobble + shift);
    const float2 end = b + tangent * extension + normal * (wobble + shift);
    const float pressure = pencil_line ? mix(1.0F, 0.5F + 0.5F * fast::sinpi(progress), pencil.z) : 1.0F;
    const float width = style.x * pressure;
    const float radius = 0.5F * max(1.0F, width);
    const auto rectangular = [&]() {
        const float2 midpoint = (start + end) * 0.5F;
        const float2 local = float2(dot(pixel - midpoint, tangent), dot(pixel - midpoint, normal));
        const float cap = style.z == 2.0F ? radius : 0.0F;
        return sdf_rounded_box(local, float2(0.5F * fast::length(end - start) + cap, radius), 0.0F);
    };
    const float edge = style.z > 0.0F ? rectangular() : fast::length(segment_offset(pixel, start, end)) - radius;
    const float coverage = saturate(0.5F - edge) * scale_coverage(width);
    const float dash = dash_coverage(arc, style.y, arc_aa, settings[base + 2U], settings[base + 3U]);
    const float grain = pencil_line ? mix(1.0F, random_pixel(uint2(pixel), 191U).x, pencil.w) : 1.0F;
    const float fade = hidden ? 1.0F - visibility.y * smoothstep(0.0F, visibility.z, depth_delta) : 1.0F;
    return with_coverage(stroke, coverage * dash * grain * fade);
}

[[vertex]] float4 viewport_fullscreen_vertex(const uint vertex_number [[vertex_id]]) {
    const float2 corner = float2(float((vertex_number << 1U) & 2U), float(vertex_number & 2U));
    return float4(corner * 2.0F - 1.0F, 0.0F, 1.0F);
}

[[vertex]] Triangle_varying viewport_mesh_vertex(const uint vertex_number [[vertex_id]], const constant float4* settings [[buffer(0)]], const device float4* geometry [[buffer(1)]]) {
    const uint index = vertex_number * 3U;
    const float3 point = geometry[index].xyz;
    return {load_matrix(settings) * float4(point, 1.0F), point, geometry[index + 1U].xyz, geometry[index + 2U]};
}

[[fragment]] float4 viewport_section_winding(const Triangle_varying in [[stage_in]], const bool front [[front_facing]], const constant float4* settings [[buffer(0)]]) {
    const Camera view = camera(settings);
    const Plane cut = plane(settings + 10);
    const float4 viewport_size = settings[13];
    const Ray ray = view_ray(view, uint2(viewport_size.xy), in.position.xy);
    const float cap = plane_hit(cut, ray);
    const float depth = dot(in.world - ray.origin, ray.direction);
    const bool filled = isfinite(cap) && cap > 0.0F && depth > cap + viewport_size.z;
    return float4(filled ? (front ? 1.0F : -1.0F) : 0.0F, 0.0F, 0.0F, 0.0F);
}

[[fragment]] float4 viewport_section_cap(const float4 pixel [[position]],
    const constant float4* settings [[buffer(0)]],
    const texture2d<float, access::read> winding [[texture(0)]],
    const texture2d<float, access::read> scene [[texture(1)]]) {
    const Camera view = camera(settings);
    const Plane cut = plane(settings + 10);
    const uint2 size = texture_extent(winding);
    const uint2 p = uint2(pixel.xy);
    const float4 position = scene.read(p);
    const Ray ray = view_ray(view, size, pixel.xy);
    const float depth = plane_hit(cut, ray);
    const float3 point = ray.origin + ray.direction * depth;
    const bool filled = abs(winding.read(p).r) >= 0.5F && isfinite(depth) && depth > 0.0F && view_depth(view, point) < positive_depth(view, position) + settings[13].z;
    const auto mark = [&]() {
        const float4 style = settings[14];
        const float2 uv = rotation(style.y) * plane_uv(cut, point);
        const float slope = length(float2(dfdx(uv.y), dfdy(uv.y)));
        const float hatch = style.x > 0.0F ? line_coverage(periodic_distance(uv.y / style.x) * style.x, slope, style.z) : 0.0F;
        const auto inside_cut = [&](const int2 offset) { return step(0.5F, abs(clamped(winding, int2(p) + offset * int(style.w)).r)); };
        const float border = style.w > 0.0F ? 1.0F - min(min(inside_cut(int2(1, 0)), inside_cut(int2(-1, 0))), min(inside_cut(int2(0, 1)), inside_cut(int2(0, -1)))) : 0.0F;
        return blend_normal_premul(premultiply(settings[15]), with_coverage(settings[16], max(hatch, border)));
    };
    const float4 color = mark();
    return filled ? color : float4(0.0F);
}

[[vertex]] Xray_varying viewport_xray_vertex(const uint vertex_number [[vertex_id]], const constant float4* settings [[buffer(0)]], const device float4* geometry [[buffer(1)]]) {
    const uint index = vertex_number * 3U;
    const float3 point = geometry[index].xyz;
    return {load_matrix(settings) * float4(point, 1.0F), point, geometry[index + 1U].xyz, geometry[index + 2U], as_type<uint>(geometry[index].w)};
}

[[fragment]] float4 viewport_xray_accumulate(const Xray_varying in [[stage_in]], const constant float4* settings [[buffer(0)]], const texture2d<float, access::read> scene [[texture(0)]]) {
    const Camera view = camera(settings);
    const float4 style = settings[10];
    const float4 selection = settings[11];
    const float3 incoming = -view_ray(view, texture_extent(scene), in.position.xy).direction;
    const float cosine = saturate(abs(dot(unit(in.normal), incoming)));
    const float rim = mix(style.z, 1.0F, fast::powr(1.0F - cosine, style.y));
    const bool focus = in.object == as_type<uint>(selection.x);
    const float density = rim * max(0.0F, in.color.a) * style.x * (focus ? 1.0F : style.w);
    const bool visible = !(in.position.z - scene_depth(scene.read(uint2(in.position.xy)), view.projection) > selection.y);
    return visible ? float4(in.color.rgb * density, density) : float4(0.0F);
}

[[fragment]] float4 viewport_xray_resolve(const float4 position [[position]], const texture2d<float, access::read> accumulated [[texture(0)]]) {
    const float4 sample = accumulated.read(uint2(position.xy));
    const float alpha = 1.0F - fast::exp(-sample.a);
    return float4(sample.rgb * alpha / max(sample.a, FLT_MIN), alpha);
}
