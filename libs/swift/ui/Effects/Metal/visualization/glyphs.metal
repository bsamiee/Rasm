#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/vector/bezier.h"
#include "visualization/pigment.h"
#include "visualization/visualization.h"

#pragma METAL fp math_mode(relaxed)

using namespace metal;

// --- [MODELS] --------------------------------------------------------------------------

struct Glyph_vertex {
    float4 position [[position]];
    float2 local;
    uint glyph [[flat]];
};

struct Glyph_curve {
    float3x2 points;
    uint channels;
};

struct Glyph_instance {
    float4 extent;
    float4x4 transform;
    float4 bitmap_bounds;
    uint4 bitmap;
};

struct Glyph_bitmap {
    const device uchar4* pixels;
    uint2 size;

    auto get_width() const -> uint { return size.x; }

    auto get_height() const -> uint { return size.y; }

    auto read(const uint2 at) const -> float4 { return float4(pixels[at.y * size.x + at.x]) / 255.0F; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glyph_curve(const device float4* const curves, const uint index) -> Glyph_curve {
    const float4 ends = curves[index * 2U];
    const float4 control = curves[index * 2U + 1U];
    return {float3x2(ends.xy, control.xy, ends.zw), as_type<uint>(control.z)};
}

static inline auto cubic_point(const float4x2 curve, const float t) -> float2 {
    const float2 a = mix(curve[0], curve[1], t);
    const float2 b = mix(curve[1], curve[2], t);
    const float2 c = mix(curve[2], curve[3], t);
    return t <= 0.0F ? curve[0] : t >= 1.0F ? curve[3] : mix(mix(a, b, t), mix(b, c, t), t);
}

static inline auto cubic_winding(const float4x2 curve, const float2 pixel) -> int {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float a = curve[3].y - 3.0F * curve[2].y + 3.0F * curve[1].y - curve[0].y;
    const float b = 2.0F * (curve[2].y - 2.0F * curve[1].y + curve[0].y);
    const float c = curve[1].y - curve[0].y;
    const float disc = b * b - 4.0F * a * c;
    const float q = -0.5F * (b + copysign(sqrt(max(disc, 0.0F)), b));
    const float2 cuts = a == 0.0F ? float2(b == 0.0F ? 0.0F : saturate(-c / b)) : disc >= 0.0F && q != 0.0F ? saturate(float2(q / a, c / q)) : float2(0.0F);
    const float2 ordered = float2(min(cuts.x, cuts.y), max(cuts.x, cuts.y));
    const auto part = [&](const float2 interval) {
        const bool above_start = cubic_point(curve, interval.x).y > pixel.y;
        const bool above_end = cubic_point(curve, interval.y).y > pixel.y;
        const auto intersection = [&]() {
            const auto refine = [&](const auto& self, const float2 span, const uint steps) -> float2 {
                const float t = (span.x + span.y) * 0.5F;
                const bool before = (cubic_point(curve, t).y > pixel.y) == above_start;
                return steps == 0U ? span : self(self, before ? float2(t, span.y) : float2(span.x, t), steps - 1U);
            };
            const float2 root = refine(refine, interval, 23U);
            const bool crossed = cubic_point(curve, (root.x + root.y) * 0.5F).x > pixel.x;
            return crossed ? int(above_end) - int(above_start) : 0;
        };
        return above_start != above_end ? intersection() : 0;
    };
    return part(float2(0.0F, ordered.x)) + part(ordered) + part(float2(ordered.y, 1.0F));
}

[[gnu::noinline]] static auto glyph_crossing(const device float4* const curve, const float2 at, const bool transpose) -> int {
    const float4 ends = curve[0];
    const float4 controls = curve[1];
    const auto axis = [=](const float2 point) { return transpose ? point.yx : point; };
    const float2 point = axis(at);
    const float2 start = axis(ends.xy);
    const float2 end = axis(ends.zw);
    const float2 control = axis(controls.xy);
    return isfinite(controls.z) ? cubic_winding(float4x2(start, control, axis(controls.zw), end), point) : -sq_bezier_winding(float3x2(start, control, end), point);
}

static inline auto glyph_winding(const device float4* const curves, const device uint* const indices, const uint2 span, const float2 at, const bool transpose, const int winding = 0) -> int {
    return span.x < span.y ? glyph_winding(curves, indices, uint2(span.x + 1U, span.y), at, transpose, winding + glyph_crossing(curves + 2U * indices[span.x], at, transpose)) : winding;
}

static inline auto glyph_signed_distances(const device float4* const curves, const uint2 span, const float2 at) -> float4 {
    const auto step = [&](const uint index, const float4 best, const int winding) __attribute__((always_inline)) {
        const auto [curve, channels] = glyph_curve(curves, index);
        const float exact = sq_bezier_distance_sq(curve, at);
        const float2 from = at - curve[0];
        const float2 to = at - curve[2];
        const float2 start = curve[1] - curve[0];
        const float2 end = curve[2] - curve[1];
        const float2 extents = float2(wedge(start, from), wedge(end, to));
        const float2 pseudo = extents * fast::rsqrt(float2(length_squared(start), length_squared(end)) + FLT_MIN);
        const bool2 past = bool2(dot(start, from) < 0.0F && length_squared(from) <= exact + 1e-6F, dot(end, to) > 0.0F && length_squared(to) <= exact + 1e-6F);
        const float2 distances = select(float2(exact), pseudo * pseudo, past);
        const float extended = min(distances.x, distances.y);
        const bool3 takes = bool3(channels & uint3(1U, 2U, 4U));
        return float2x4(min(best, float4(select(float3(INFINITY), float3(extended), takes), exact)), float4(as_type<float>(winding + sq_bezier_winding(curve, at))));
    };
    const auto traverse = [&](const auto& self, const uint index, const float4 best, const int winding) -> float4 {
        const float2x4 next = index < span.y ? step(index, best, winding) : float2x4(best, float4(0.0F));
        return index < span.y ? self(self, index + 1U, next[0], as_type<int>(next[1].x)) : fast::sqrt(select(best.wwww, best, isfinite(best))) * (winding == 0 ? 1.0F : -1.0F);
    };
    return traverse(traverse, span.x, float4(INFINITY), 0);
}

static inline auto glyph_field_sample(const texture2d<float> image, const float2 at, const float4 bounds) -> float {
    constexpr sampler lookup(coord::pixel, address::clamp_to_edge, filter::linear);
    const float2 edge = clamp(at, bounds.xy + 0.5F, bounds.xy + bounds.zw - 0.5F);
    const float4 values = image.sample(lookup, edge);
    const float median = max(min(values.x, values.y), min(max(values.x, values.y), values.z));
    const float border = length(at - edge);
    return border > 0.0F ? max(median, 0.0F) + border : median;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] auto glyph_atlas(const device float4* const curves [[buffer(0)]],
    const device uint2* const spans [[buffer(1)]],
    const constant float4* const mappings [[buffer(2)]],
    const constant uint4& layout [[buffer(3)]],
    const constant float& reach [[buffer(4)]],
    const texture2d<float, access::write> output [[texture(0)]],
    const uint3 gid [[thread_position_in_grid]]) -> void {
    const uint2 origin = uint2(gid.z % layout.x, gid.z / layout.x) * layout.yz;
    const uint2 span = spans[gid.z];
    const float4 map = mappings[gid.z];
    const float4 distance = span.x < span.y ? glyph_signed_distances(curves, span, (float2(gid.xy) + 0.5F - map.xy) / map.z) * map.z : float4(reach);
    output.write(clamp(distance, -reach, reach), origin + gid.xy);
}

[[vertex]] auto glyph_curves_vertex(const device Glyph_instance* const glyphs [[buffer(0)]],
    const device float4* const colors [[buffer(4)]],
    const constant float2& clip_step [[buffer(7)]],
    const uint vertex_index [[vertex_id]],
    const uint instance [[instance_id]]) -> Glyph_vertex {
    const device Glyph_instance& glyph = glyphs[instance];
    const float2 uv = float2(vertex_index & 1U, vertex_index >> 1U);
    const float2 at = glyph.extent.xy + uv * glyph.extent.zw;
    const float4 clip = glyph.transform * float4(at, 0.0F, 1.0F);
    const float2 rise = clip_step * (clip.w * colors[2U * instance + 1U].y);
    return {float4(clip.xy + rise, clip.zw), at, instance};
}

[[fragment]] auto glyph_curves_fragment(const Glyph_vertex input [[stage_in]],
    const device Glyph_instance* const glyphs [[buffer(0)]],
    const device float4* const curves [[buffer(1)]],
    const device uint2* const bands [[buffer(2)]],
    const device uint* const indices [[buffer(3)]],
    const device float4* const colors [[buffer(4)]],
    const constant uint2& config [[buffer(5)]],
    const constant float& embolden [[buffer(6)]],
    const constant float2& clip_step [[buffer(7)]],
    const device uchar4* const pixels [[buffer(8)]]) -> float4 {
    const float3 local = float3(input.local * input.position.w, input.position.w);
    const float3 dx = dfdx(local);
    const float3 dy = dfdy(local);
    const device Glyph_instance& glyph = glyphs[input.glyph];
    const float4 extent = glyph.extent;
    const uint3 bitmap = glyph.bitmap.xyz;
    const uint count = config.x;
    const auto coverage = [&](const float2 offset) {
        const float3 at = local + dx * offset.x + dy * offset.y;
        const float2 position = at.xy / at.z;
        const uint2 lane = min(uint2(saturate((position - extent.xy) / extent.zw) * float(count)), count - 1U);
        const uint base = input.glyph * 2U * count;
        const int horizontal = glyph_winding(curves, indices, bands[base + lane.y], position, false);
        const int vertical = glyph_winding(curves, indices, bands[base + count + lane.x], position, true);
        return 0.5F * float(int(horizontal != 0) + int(vertical != 0));
    };
    const float4 reveal = colors[2U * input.glyph + 1U];
    const float2 transverse = clip_step.x != 0.0F ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
    const float opacity = glyph_reveal_opacity(input.position.xy, reveal.x, reveal.w);
    const float4 tint = colors[2U * input.glyph];
    const auto raster = [&]() {
        const Glyph_bitmap tile{pixels + bitmap.x, bitmap.yz};
        const float4 bounds = glyph.bitmap_bounds;
        const auto sample = [&](const float2 offset) {
            const float3 point = local + dx * offset.x + dy * offset.y;
            const float2 uv = (point.xy / point.z - bounds.xy) / bounds.zw;
            const float2 at = float2(uv.x, 1.0F - uv.y) * float2(tile.size);
            return all(uv >= 0.0F) && all(uv <= 1.0F) ? bilinear(tile, at, rasm_metal_wrap_mode_code_black, rasm_metal_wrap_mode_code_black) : float4(0.0F);
        };
        const auto blurred = [&](const float shift) { return sample(transverse * shift); };
        const float4 base = glyph_reveal_sample<float>(blurred, reveal.z);
        const auto strengthened = [&]() {
            const auto grown = [&](const float shift) {
                const float2 at = transverse * shift;
                return 0.25F * (sample(at + float2(-embolden, 0.0F)) + sample(at + float2(embolden, 0.0F)) + sample(at + float2(0.0F, -embolden)) + sample(at + float2(0.0F, embolden)));
            };
            const float4 edge = glyph_reveal_sample<float>(grown, reveal.z);
            return edge.a > base.a ? edge : base;
        };
        return (embolden > 0.0F ? strengthened() : base) * (opacity * tint.a);
    };
    const auto tap = [&](const float shift) {
        const float2 at = transverse * shift;
        const float coarse =
            0.25F * (coverage(at + float2(-0.375F, -0.125F)) + coverage(at + float2(0.125F, -0.375F)) + coverage(at + float2(0.375F, 0.125F)) + coverage(at + float2(-0.125F, 0.375F)));
        const auto fine = [&]() {
            return 0.5F * coarse
                   + 0.125F * (coverage(at + float2(-0.125F, -0.375F)) + coverage(at + float2(0.375F, -0.125F)) + coverage(at + float2(0.125F, 0.375F)) + coverage(at + float2(-0.375F, 0.125F)));
        };
        const float growth =
            embolden > 0.0F ? 0.25F * (coverage(at + float2(-embolden, 0.0F)) + coverage(at + float2(embolden, 0.0F)) + coverage(at + float2(0.0F, -embolden)) + coverage(at + float2(0.0F, embolden)))
                            : 0.0F;
        return max(config.y > 4U ? fine() : coarse, growth);
    };
    return bitmap.y > 0U ? raster() : premultiply(tint, glyph_reveal_sample<float>(tap, reveal.z) * opacity);
}

[[kernel]] auto glyph_shade(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float> field [[texture(1)]],
    const constant float4* const uniforms [[buffer(0)]],
    const constant uint4& kind_seed [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    const float4 crop = uniforms[0];
    const float4 geometry = uniforms[1];
    const float4 optics = uniforms[2];
    const float4 light = uniforms[3];
    const float4 face = uniforms[4];
    const float4 edge = uniforms[5];
    const float4 glow = uniforms[6];
    const float4 shadow = uniforms[7];
    const float2 scale = crop.zw / float2(output.get_width(), output.get_height());
    const float2 at = crop.xy + (float2(gid) + 0.5F) * scale;
    const float px = max(scale.x, scale.y);
    const auto sample = [&](const float2 place) { return glyph_field_sample(field, place, crop) - geometry.x; };
    const auto normal = [&](const float2 place) { return central_difference(sample, place, px) / (2.0F * px); };
    const float distance = sample(at);
    const float base = sdf_aa_fill(distance, px);
    const auto decoration = [&]() {
        const float stroke = geometry.y > 0.0F ? sdf_aa_stroke(distance, geometry.y, px) : 0.0F;
        const float falloff = max(distance, 0.0F) / max(geometry.z, FLT_MIN);
        const float halo = geometry.z > 0.0F ? exp2(-3.0F * falloff) * (1.0F - smoothstep(0.8F, 1.0F, falloff)) : 0.0F;
        const float shade = geometry.w > 0.0F ? sdf_analytic_shadow(sample(at - optics.xy), geometry.w) : 0.0F;
        const float bevel = optics.z > 0.0F ? dot(normal(at), light.xy) * saturate(1.0F + distance / optics.z) * optics.w : 0.0F;
        const float4 top = premultiply(float4(face.rgb * (1.0F + bevel), face.a), base);
        return blend_normal_premul(blend_normal_premul(blend_normal_premul(premultiply(shadow, shade), premultiply(glow, halo)), top), premultiply(edge, stroke));
    };
    const auto extrusion = [&]() {
        const float depth = geometry.y;
        const auto walk = [&](const auto& self, const float travel, const uint step) -> float {
            const float gap = sample(at - optics.xy * travel);
            return gap <= 0.0F || travel >= depth || step == 0U ? travel : self(self, min(depth, travel + max(px * 0.25F, gap * 0.8F)), step - 1U);
        };
        const float travel = walk(walk, 0.0F, uint(max(geometry.z, 1.0F)));
        const float2 hit = at - optics.xy * travel;
        const float wall = sdf_aa_fill(sample(hit), px);
        const float2 gradient = normal(hit);
        const float directional = dot(gradient, light.xy) * optics.w;
        return blend_normal_premul(premultiply(float4(edge.rgb * max(0.0F, 1.0F + directional), edge.a), wall),
            premultiply(float4(face.rgb * (1.0F + directional * saturate(1.0F + distance / max(optics.z, px))), face.a), base));
    };
    const auto neon = [&]() {
        const float radius = geometry.y;
        const float wall_radius = geometry.z;
        const float flicker = mix(1.0F, 0.65F + 0.35F * unit_draws(int4(int(floor(light.w * 24.0F)), 0, 0, 0), kind_seed.y).x, optics.w);
        const float power = geometry.w * flicker;
        const float tube = abs(distance);
        const auto nearest_gap = [&](const auto& self, const uint index, const float nearest) -> float {
            const auto distance_to_break = [&]() {
                const float4 entry = uniforms[8U + index];
                return fast::length(at - (crop.xy + entry.xy * crop.zw)) - entry.z;
            };
            return index < kind_seed.z ? self(self, index + 1U, min(nearest, distance_to_break())) : nearest;
        };
        const float cut = nearest_gap(nearest_gap, 0U, INFINITY);
        const float open = sdf_aa_fill(-cut, px);
        const float core = field_stroke(tube, radius * 0.65F, px) * open;
        const float gas = exp2(-2.0F * tube * tube / max(radius * radius, FLT_MIN)) * open;
        const float bloom_reach = tube / max(optics.z, px);
        const float wall_reach = abs(sample(at - optics.xy)) / max(wall_radius, px);
        const float bloom = exp2(-2.0F * bloom_reach) * (1.0F - smoothstep(0.8F, 1.0F, bloom_reach)) * mix(0.55F, 1.0F, open);
        const float wall = exp2(-2.0F * wall_reach) * (1.0F - smoothstep(0.8F, 1.0F, wall_reach));
        const auto emission = [=](const float4 tint, const float amount) { return float4(tint.rgb * tint.a * amount * power, tint.a * saturate(amount * power)); };
        const float4 wall_light = emission(shadow, wall * 0.55F);
        const float4 halo = emission(glow, bloom * 0.4F);
        return blend_normal_premul(blend_normal_premul(blend_normal_premul(wall_light, halo), emission(edge, gas)), emission(face, core));
    };
    const auto ink = [&]() {
        const float2 p = at * optics.xy / geometry.z;
        const float fibers = 1.0F - abs(2.0F * gradient_noise(2, float4(p, 0.0F, 0.0F), kind_seed.y) - 1.0F);
        const float limited = min(geometry.y, max(geometry.w, px) * 0.45F);
        const float coverage = sdf_aa_fill(distance - limited * fibers, px);
        const float paper = gradient_noise(2, float4(at / geometry.z, 0.0F, 0.0F), kind_seed.y + 1U);
        const float center = saturate(-2.0F * distance / max(px, geometry.w));
        const float deposit = light.x * mix(1.0F, saturate(0.65F + 0.35F * paper - 0.2F * center), light.y);
        return premultiply(face, coverage * deposit);
    };
    output.write(kind_seed.x == 0U ? decoration() : kind_seed.x == 1U ? extrusion() : kind_seed.x == 2U ? neon() : ink(), gid);
}

[[kernel]] auto dry_media(const texture2d<float, access::write> output [[texture(0)]],
    const texture2d<float> stroke [[texture(1)]],
    const texture2d<float> substrate [[texture(2), function_constant(has_dry_substrate)]],
    const constant float4* const uniforms [[buffer(0)]],
    const constant uint& seed [[buffer(1)]],
    const constant float4& substrate_bounds [[buffer(2), function_constant(has_dry_substrate)]],
    const constant float2& substrate_height [[buffer(3), function_constant(has_dry_substrate)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    constexpr sampler lookup(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 position = float2(gid) + 0.5F;
    const float2 uv = position / float2(output.get_width(), output.get_height());
    const float4 input = stroke.sample(lookup, uv);
    const float2 page = position + uniforms[1].xy;
    const float tooth = has_dry_substrate ? dry_tooth(page, substrate, substrate_bounds, substrate_height) : 0.0F;
    const float threshold = dry_threshold(page, input.zw, uniforms[0], uniforms[1], seed, tooth);
    const float coverage = saturate(input.x) * dry_contact(input.y, threshold, uniforms[0], uniforms[1].w);
    output.write(premultiply(uniforms[2], coverage), gid);
}
