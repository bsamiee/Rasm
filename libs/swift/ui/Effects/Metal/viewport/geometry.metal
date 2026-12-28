#include "graphics/effects/marks.h"
#include "graphics/effects/viewport.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/lines.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/viewport/view.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool line_occlusion [[function_constant(0)]];
constant bool pencil_line [[function_constant(1)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Draft_varying {
    float4 position [[position]];
    float2 start [[flat]];
    float2 end [[flat]];
    float2 depths [[flat]];
    float2 reciprocals [[flat]];
    float2 kept [[flat]];
    float2 variation [[flat]];
    float length [[flat]];
    float arc_start [[flat]];
    float arc_length [[flat]];
    float projected [[flat]];
    uint edge [[flat]];
};

struct Triangle_varying {
    float4 position [[position]];
    float3 world;
};

struct Xray_vertex {
    float4 position [[position]];
    float3 normal [[user(normal)]];
    float4 color [[user(color)]];
    uint object [[flat, user(object)]];
    float planes [[clip_distance]][2];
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
    const uint vertex_number [[vertex_id]], const uint instance [[instance_id]], const constant shader_draft_lines& settings [[buffer(0)]], const device shader_line_segment* segments [[buffer(1)]]) {
    const viewport::View view = viewport::View::from(settings.camera);
    const float2 extent = extent_of(settings.camera.camera.lens);
    const shader_line_segment segment = segments[instance / settings.passes];
    const float4 a = view.projection * float4(float3(segment.start), 1.0F);
    const float4 b = view.projection * float4(float3(segment.end), 1.0F);
    const auto planes = [](const float4 clip) { return float3(clip.z, clip.w - clip.z, clip.w - 1e-6F); };
    const float3 heads = planes(a);
    const float3 tails = planes(b);
    const float3 crossings = heads / (heads - tails);
    const float3 enters = metal::select(float3(0.0F), crossings, heads < 0.0F);
    const float3 leaves = metal::select(float3(1.0F), crossings, tails < 0.0F);
    const float2 clipped(metal::max3(enters.x, enters.y, enters.z), metal::min3(leaves.x, leaves.y, leaves.z));
    const bool seen = metal::all(metal::max(heads, tails) >= 0.0F) && clipped.x <= clipped.y;
    const float4 first = metal::mix(a, b, clipped.x);
    const float4 second = metal::mix(a, b, clipped.y);
    const float2 reciprocal = 1.0F / metal::max(float2(first.w, second.w), 1e-6F);
    const float2 start_pixel = shading::ndc_to_pixel(first.xy * reciprocal.x, extent);
    const float2 end_pixel = shading::ndc_to_pixel(second.xy * reciprocal.y, extent);
    const float segment_pixels = metal::fast::length(end_pixel - start_pixel);
    const float2 tangent = segment_pixels > 0.0F ? (end_pixel - start_pixel) / segment_pixels : float2(1.0F, 0.0F);
    const float2 normal = float2(-tangent.y, tangent.x);
    const float width = line_occlusion ? metal::max(settings.visible.width, settings.hidden.width) : settings.visible.width;
    const float padding = width * 0.5F + 1.0F + settings.overshoot + 2.0F * settings.wobble;
    const float2 corner = 2.0F * quad_corner(vertex_number) - 1.0F;
    const float4 clip = corner.x < 0.0F ? first : second;
    const float2 offset = padding * (normal * corner.y + tangent * corner.x) * float2(2.0F, -2.0F) / extent;
    const float4 position = float4(clip.xy + offset * clip.w, clip.zw);
    const bool projected = segment.projected != 0U;
    const float arc_length = metal::select((segment.end_arc - segment.start_arc) * (clipped.y - clipped.x), segment_pixels, projected);
    return {
        metal::select(float4(2.0F, 2.0F, 2.0F, 1.0F), position, seen),
        start_pixel,
        end_pixel,
        float2(first.z, second.z) * reciprocal,
        reciprocal,
        clipped,
        pencil_line ? unit_draws(int4(int(segment.edge), int(instance % settings.passes), 0, 0), settings.seed).xy : float2(0.0F),
        segment.length,
        metal::mix(segment.start_arc, segment.end_arc, metal::select(clipped.x, 0.0F, projected)),
        arc_length,
        float(projected),
        segment.edge
    };
}

[[fragment]] float4 viewport_draft_fragment(const Draft_varying in [[stage_in]],
    const constant shader_draft_lines& settings [[buffer(0)]],
    const metal::depth2d<float, metal::access::read> scene [[texture(0), function_constant(line_occlusion)]]) {
    const float2 pixel = in.position.xy;
    const float2 a = in.start;
    const float2 b = in.end;
    const float2 ab = b - a;
    const float distance = metal::fast::length(ab);
    const float2 tangent = distance > 0.0F ? ab / distance : float2(1.0F, 0.0F);
    const float2 normal = float2(-tangent.y, tangent.x);
    const float coordinate = metal::dot(pixel - a, tangent);
    const float progress = metal::saturate(coordinate / metal::max(distance, FLT_MIN));
    const float ndc_depth = metal::mix(in.depths.x, in.depths.y, progress);
    const float reciprocal = metal::mix(in.reciprocals.x, in.reciprocals.y, progress);
    const float perspective = progress * in.reciprocals.y / reciprocal;
    const float world_distance = metal::mix(in.kept.x, in.kept.y, perspective) * in.length;
    const float arc = metal::mix(perspective, progress, in.projected) * in.arc_length;
    const float arc_aa = metal::max(metal::fwidth(arc), 1e-6F);
    const float depth_delta = line_occlusion ? viewport::depth_delta(settings.camera.depth, ndc_depth - scene.read(uint2(pixel))) - settings.bias : -INFINITY;
    const bool hidden = depth_delta > 0.0F;
    const shader_draft_stroke pen = hidden ? settings.hidden : settings.visible;
    const float wobble = pencil_line ? settings.wobble * gradient_noise(float2(world_distance * settings.frequency, in.variation.x), branch(settings.seed, in.edge)) : 0.0F;
    const float extension = settings.overshoot * in.variation.x;
    const float2 shift = normal * (wobble + (in.variation.y - 0.5F) * settings.wobble);
    const float pressure =
        pencil_line ? metal::mix(1.0F, metal::mix(settings.end_pressure, 1.0F, metal::fast::powr(metal::saturate(metal::sinpi(progress)), settings.pressure_exponent)), settings.pressure) : 1.0F;
    const float width = pen.width * pressure;
    const float radius = 0.5F * metal::max(1.0F, width);
    const float2 local = pixel - 0.5F * (a + b) - shift;
    const float2 half_size(0.5F * distance + extension + pen.reach * radius, radius);
    const float edge = rounded_rectangle(metal::dot(local, tangent), metal::dot(local, normal), half_size, pen.rounding * radius, false);
    const float coverage = metal::saturate(0.5F - edge) * metal::saturate(width);
    const float dash = dash_coverage(float2(in.arc_start, arc), pen.phase, arc_aa, pen.first, pen.second);
    const float grain = pencil_line ? metal::mix(1.0F, sample_sequence(uint2(pixel), 0U, branch(settings.seed, 1U))(0U).scalar(), settings.grain) : 1.0F;
    const float fade = hidden ? 1.0F - settings.fade * metal::smoothstep(0.0F, settings.fade_depth, depth_delta) : 1.0F;
    return shading::with_coverage(pen.color, coverage * dash * grain * fade);
}

[[vertex]] Triangle_varying viewport_mesh_vertex(
    const uint vertex_number [[vertex_id]], const constant shader_section_cut& settings [[buffer(0)]], const device shader_mesh_vertex* geometry [[buffer(1)]]) {
    const float3 point(geometry[vertex_number].position);
    return {viewport::View::from(settings.camera).projection * float4(point, 1.0F), point};
}

[[fragment]] float4 viewport_section_winding(const Triangle_varying in [[stage_in]], const bool front [[front_facing]], const constant shader_section_cut& settings [[buffer(0)]]) {
    const viewport::View view = viewport::View::from(settings.camera);
    const viewport_plane cut = settings.plane;
    const shading::Ray_segment ray = view.ray(in.position.xy);
    const float cap = cut.hit(ray);
    const float depth = metal::dot(in.world - ray.origin, ray.direction);
    const bool filled = metal::isfinite(cap) && cap > 0.0F && depth > cap + settings.bias;
    return float4(float(filled) * metal::select(-1.0F, 1.0F, front), 0.0F, 0.0F, 0.0F);
}

[[vertex]] float4 viewport_fullscreen_vertex(const uint vertex_number [[vertex_id]]) {
    const float2 corner = float2(float((vertex_number << 1U) & 2U), float(vertex_number & 2U));
    return float4(corner * 2.0F - 1.0F, 0.0F, 1.0F);
}

[[fragment]] Scene_depth viewport_scene_depth(
    const float4 pixel [[position]], const constant metal_depth_view& camera [[buffer(0)]], const metal::texture2d<float, metal::access::read> positions [[texture(0)]]) {
    const float4 stored = positions.read(uint2(pixel.xy));
    const float4 clip = viewport::View::from(camera).projection * float4(stored.xyz, 1.0F);
    const float depth = clip.z / clip.w;
    return {metal::select(camera.depth.empty, metal::saturate(depth), stored.w > 0.0F && clip.w > 0.0F && metal::isfinite(depth))};
}

[[fragment]] float4 viewport_section_cap(const float4 pixel [[position]],
    const constant shader_section_cut& settings [[buffer(0)]],
    const metal::texture2d<float, metal::access::read> winding [[texture(0)]],
    const metal::texture2d<float, metal::access::read> scene [[texture(1)]]) {
    const viewport::View view = viewport::View::from(settings.camera);
    const viewport_plane cut = settings.plane;
    const uint2 p = uint2(pixel.xy);
    const float4 position = scene.read(p);
    const shading::Ray_segment ray = view.ray(pixel.xy);
    const float depth = cut.hit(ray);
    const bool intersects = metal::isfinite(depth) && depth > 0.0F;
    const float3 point = intersects ? ray.origin + ray.direction * depth : float3(cut.origin);
    const bool filled = intersects && metal::abs(winding.read(p).r) >= 0.5F && view.distance(point) < view.distance(position) + settings.bias;
    const auto mark = [&]() {
        const float2 uv = rotation(settings.angle) * cut.place(point);
        const float slope = metal::length(float2(metal::dfdx(uv.y), metal::dfdy(uv.y)));
        const float hatch = settings.spacing > 0.0F ? shading::line_coverage(shading::periodic_distance(uv.y / settings.spacing) * settings.spacing, slope, settings.hatch_width) : 0.0F;
        const auto inside_cut = [&](const int2 offset) { return metal::step(0.5F, metal::abs(clamped(winding, int2(p) + offset * int(settings.border)).r)); };
        const float border = settings.border > 0U ? 1.0F - metal::min(metal::min(inside_cut(int2(1, 0)), inside_cut(int2(-1, 0))), metal::min(inside_cut(int2(0, 1)), inside_cut(int2(0, -1)))) : 0.0F;
        return blend_normal_premul(premultiply(settings.color), shading::with_coverage(settings.ink, metal::max(hatch, border)));
    };
    const float4 color = mark();
    return filled ? color : float4(0.0F);
}

[[vertex]] Xray_vertex viewport_xray_vertex(const uint vertex_number [[vertex_id]], const constant shader_xray& settings [[buffer(0)]], const device shader_mesh_vertex* geometry [[buffer(1)]]) {
    const shader_mesh_vertex corner = geometry[vertex_number];
    const float4 clip = viewport::View::from(settings.camera).projection * float4(float3(corner.position), 1.0F);
    return {viewport::brought_forward(clip, settings.camera.depth, settings.bias), metal::unpack_snorm10a2_to_float(corner.normal).xyz, float4(corner.color), corner.object, {clip.z, clip.w - clip.z}};
}

[[fragment]] Xray_density viewport_xray_accumulate(const Xray_varying in [[stage_in]], const constant shader_xray& settings [[buffer(0)]]) {
    const float3 incoming = -viewport::View::from(settings.camera).ray(in.position.xy).direction;
    const float cosine = metal::saturate(metal::abs(metal::dot(safe_normalize(in.normal), incoming)));
    const float rim = metal::mix(settings.facing, 1.0F, metal::fast::powr(1.0F - cosine, settings.rim_exponent));
    const float density = rim * metal::max(0.0F, in.color.a) * settings.density * metal::select(settings.others, 1.0F, in.object == settings.focus);
    return {float4(in.color.rgb * density, density)};
}

[[fragment]] float4 viewport_xray_resolve(const Xray_density accumulated) {
    const float alpha = -expm1(-accumulated.value.a);
    return float4(accumulated.value.rgb * alpha / metal::max(accumulated.value.a, FLT_MIN), alpha);
}
