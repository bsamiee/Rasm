#include <metal_stdlib>

#include "graphics/effects/visualization.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/noise.h"
#include "graphics/vector/bezier.h"
#include "visualization/pigment.h"
#include "visualization/visualization.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Glyph_vertex {
    float4 position [[position]];
    float2 local;
    uint glyph [[flat]];
};

struct Glyph_curve {
    metal::float3x2 points;
    uint channels;
};

struct Glyph_instance {
    float4 extent;
    metal::float4x4 transform;
    float4 bitmap_bounds;
    uint4 bitmap;
};

struct Glyph_nearest {
    float3 exact;
    float3 extended;
    int winding;
};

struct Glyph_bitmap {
    const device uchar4* pixels;
    uint2 size;

    auto get_width() const -> uint { return size.x; }

    auto get_height() const -> uint { return size.y; }

    auto read(const uint2 at) const -> float4 { return float4(pixels[at.y * size.x + at.x]) / 255.0F; }
};

struct Glyph_field {
    float4 crop;
    metal::texture2d<float> image;
    float weight;

    auto sample(const float2 place) const -> float {
        constexpr metal::sampler lookup(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 edge = metal::clamp(place, crop.xy + 0.5F, crop.xy + crop.zw - 0.5F);
        const float4 values = image.sample(lookup, edge);
        const float median = metal::max(metal::min(values.x, values.y), metal::min(metal::max(values.x, values.y), values.z));
        const float border = metal::fast::length(place - edge);
        return (border > 0.0F ? metal::max(median, 0.0F) + border : median) - weight;
    }
};

struct Glyph_surface {
    Glyph_field field;
    const constant shader_glyph_style& style;
    const device float4* cuts;
    float2 at;
    float pixel;
    float distance;
    uint seed;
    uint breaks;

    auto slope(const float2 place) const -> float2 {
        return central_difference([this](const float2 near) { return field.sample(near); }, place, pixel) / (2.0F * pixel);
    }

    auto fill() const -> float { return sdf_aa_fill(distance, pixel); }
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float2 glyph_grid[] = {
    float2(-0.375F, -0.125F),
    float2(0.125F, -0.375F),
    float2(0.375F, 0.125F),
    float2(-0.125F, 0.375F),
    float2(-0.125F, -0.375F),
    float2(0.375F, -0.125F),
    float2(0.125F, 0.375F),
    float2(-0.375F, 0.125F)
};

constexpr constant float2 glyph_cross[] = {float2(-1.0F, 0.0F), float2(1.0F, 0.0F), float2(0.0F, -1.0F), float2(0.0F, 1.0F)};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto glyph_curve(const device float4* const curves, const uint index) -> Glyph_curve {
    const float4 ends = curves[index * 2U];
    const float4 control = curves[index * 2U + 1U];
    return {metal::float3x2(ends.xy, control.xy, ends.zw), as_type<uint>(control.z)};
}

static inline auto cubic_point(const metal::float4x2 curve, const float t) -> float2 {
    const float2 a = metal::mix(curve[0], curve[1], t);
    const float2 b = metal::mix(curve[1], curve[2], t);
    const float2 c = metal::mix(curve[2], curve[3], t);
    return t <= 0.0F ? curve[0] : t >= 1.0F ? curve[3] : metal::mix(metal::mix(a, b, t), metal::mix(b, c, t), t);
}

static inline auto cubic_winding(const metal::float4x2 curve, const float2 pixel) -> int {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float a = curve[3].y - 3.0F * curve[2].y + 3.0F * curve[1].y - curve[0].y;
    const float b = 2.0F * (curve[2].y - 2.0F * curve[1].y + curve[0].y);
    const float c = curve[1].y - curve[0].y;
    const float disc = b * b - 4.0F * a * c;
    const float q = -0.5F * (b + metal::copysign(metal::sqrt(metal::max(disc, 0.0F)), b));
    const float2 cuts = a == 0.0F ? float2(b == 0.0F ? 0.0F : metal::saturate(-c / b)) : disc >= 0.0F && q != 0.0F ? metal::saturate(float2(q / a, c / q)) : float2(0.0F);
    const float2 ordered = float2(metal::min(cuts.x, cuts.y), metal::max(cuts.x, cuts.y));
    const float2 cube = curve[3] - curve[0] + 3.0F * (curve[1] - curve[2]);
    const float2 square = 3.0F * (curve[2] - 2.0F * curve[1] + curve[0]);
    const float2 linear = 3.0F * (curve[1] - curve[0]);
    const float2 origin = curve[0] - pixel;
    const auto part = [&](const float2 interval) {
        const float first = cubic_point(curve, interval.x).y;
        const float last = cubic_point(curve, interval.y).y;
        const bool above = first > pixel.y;
        const auto intersection = [&]() {
            const auto refine = [&](const auto& self, const float t, const float2 span, const uint steps) -> float {
                const float value = ((cube.y * t + square.y) * t + linear.y) * t + origin.y;
                const float slope = (3.0F * cube.y * t + 2.0F * square.y) * t + linear.y;
                const float bend = 3.0F * cube.y * t + square.y;
                const float2 kept = (value > 0.0F) == above ? float2(t, span.y) : float2(span.x, t);
                const float next = t - 2.0F * value / (slope + metal::copysign(metal::sqrt(metal::max(slope * slope - 4.0F * value * bend, 0.0F)), slope));
                return steps == 0U ? t : self(self, next > kept.x && next < kept.y ? next : 0.5F * (kept.x + kept.y), kept, steps - 1U);
            };
            const float root = refine(refine, metal::mix(interval.x, interval.y, (first - pixel.y) / (first - last)), interval, 4U);
            return ((cube.x * root + square.x) * root + linear.x) * root + origin.x > 0.0F ? (above ? -1 : 1) : 0;
        };
        return above != (last > pixel.y) ? intersection() : 0;
    };
    return part(float2(0.0F, ordered.x)) + part(ordered) + part(float2(ordered.y, 1.0F));
}

template <typename Axis>
static inline auto glyph_winding(const device float4* const curves, const device uint* const indices, const uint2 span, const float2 at, const Axis axis) -> int {
#pragma METAL fp math_mode(safe)
    const float2 point = axis(at);
    const auto walk = [&](const auto& self, const uint index, const int winding) -> int {
        const auto crossed = [&]() __attribute__((always_inline)) {
            const device float4* const curve = curves + 2U * indices[index];
            const float4 ends = curve[0];
            const float4 controls = curve[1];
            const float2 start = axis(ends.xy);
            const float2 end = axis(ends.zw);
            const float2 control = axis(controls.xy);
            const bool cubic = metal::isfinite(controls.z);
            const float2 second = cubic ? axis(controls.zw) : control;
            const auto solved = [&]() { return cubic ? cubic_winding(metal::float4x2(start, control, second, end), point) : -sq_bezier_winding(metal::float3x2(start, control, end), point); };
            const float2 lower = metal::min(metal::min(start, end), metal::min(control, second));
            const float2 upper = metal::max(metal::max(start, end), metal::max(control, second));
            const int side = int(end.y > point.y) - int(start.y > point.y);
            return upper.x > point.x ? self(self, index + 1U, winding + (lower.x > point.x ? side : lower.y <= point.y && upper.y > point.y ? solved() : 0)) : winding;
        };
        return index < span.y ? crossed() : winding;
    };
    return walk(walk, span.x, 0);
}

static inline auto glyph_signed_distances(const device float4* const curves, const uint2 span, const float2 at) -> float4 {
    const auto nearer = [&](const Glyph_curve entry, const Glyph_nearest held) {
        const auto [curve, channels] = entry;
        const float exact = sq_bezier_distance_sq(curve, at);
        const float2 from = at - curve[0];
        const float2 to = at - curve[2];
        const float2 start = curve[1] - curve[0];
        const float2 end = curve[2] - curve[1];
        const float2 sides = float2(wedge(start, from), wedge(end, to));
        const float2 lines = sides * sides / (float2(metal::length_squared(start), metal::length_squared(end)) + FLT_MIN);
        const bool2 past = bool2(metal::dot(start, from) < 0.0F && metal::length_squared(from) <= exact + 1e-6F, metal::dot(end, to) > 0.0F && metal::length_squared(to) <= exact + 1e-6F);
        const float2 distances = metal::select(float2(exact), lines, past);
        const float extended = metal::min(distances.x, distances.y);
        const bool3 taken = bool3(channels & uint3(1U, 2U, 4U)) && (exact < held.exact * (1.0F - 1e-5F) || (exact <= held.exact * (1.0F + 1e-5F) && extended > held.extended));
        return Glyph_nearest{metal::select(held.exact, float3(exact), taken), metal::select(held.extended, float3(extended), taken), held.winding};
    };
    const auto finish = [](const Glyph_nearest nearest) {
        const float overall = metal::min3(nearest.exact.x, nearest.exact.y, nearest.exact.z);
        return metal::fast::sqrt(float4(metal::select(float3(overall), nearest.extended, nearest.extended >= 0.0F), overall)) * (nearest.winding == 0 ? 1.0F : -1.0F);
    };
    const auto traverse = [&](const auto& self, const uint index, const Glyph_nearest held) -> float4 {
        const auto step = [&]() __attribute__((always_inline)) {
            const Glyph_curve entry = glyph_curve(curves, index);
            const float2 lower = metal::min3(entry.points[0], entry.points[1], entry.points[2]);
            const float2 upper = metal::max3(entry.points[0], entry.points[1], entry.points[2]);
            const float gap = metal::length_squared(metal::max(metal::max(lower - at, at - upper), 0.0F));
            const Glyph_nearest wound{held.exact, held.extended, held.winding + sq_bezier_winding(entry.points, at)};
            return self(self, index + 1U, gap > metal::max3(held.exact.x, held.exact.y, held.exact.z) * (1.0F + 1e-5F) ? wound : nearer(entry, wound));
        };
        return index < span.y ? step() : finish(held);
    };
    return traverse(traverse, span.x, {float3(INFINITY), float3(-1.0F), 0});
}

// --- [STYLES]

inline auto glyph_finish(const Glyph_surface surface) -> float4 {
    const float4 geometry = surface.style.geometry;
    const float4 optics = surface.style.optics;
    const float distance = surface.distance;
    const float4 face = surface.style.face;
    const float stroke = geometry.y > 0.0F ? sdf_aa_stroke(distance, geometry.y, surface.pixel) : 0.0F;
    const float falloff = metal::max(distance, 0.0F) / metal::max(geometry.z, FLT_MIN);
    const float halo = geometry.z > 0.0F ? metal::fast::exp2(-3.0F * falloff) * (1.0F - metal::smoothstep(0.8F, 1.0F, falloff)) : 0.0F;
    const float shade = geometry.w > 0.0F ? sdf_analytic_shadow(surface.field.sample(surface.at - optics.xy), geometry.w) : 0.0F;
    const float bevel = optics.z > 0.0F ? metal::dot(surface.slope(surface.at), surface.style.light.xy) * metal::saturate(1.0F + distance / optics.z) * optics.w : 0.0F;
    const float4 behind = blend_normal_premul(premultiply(surface.style.shadow, shade), premultiply(surface.style.glow, halo));
    return blend_normal_premul(blend_normal_premul(behind, premultiply(float4(face.rgb * (1.0F + bevel), face.a), surface.fill())), premultiply(surface.style.outline, stroke));
}

inline auto glyph_extrude(const Glyph_surface surface) -> float4 {
    const float4 optics = surface.style.optics;
    const float depth = surface.style.geometry.y;
    const float pixel = surface.pixel;
    const auto solid = [&]() {
        const auto walk = [&](const auto& self, const float travel, const uint step) -> float {
            const float gap = surface.field.sample(surface.at - optics.xy * travel);
            return gap <= 0.0F || travel >= depth || step == 0U ? travel : self(self, metal::min(depth, travel + metal::max(pixel * 0.25F, gap * 0.8F)), step - 1U);
        };
        const float travel = walk(walk, 0.0F, uint(metal::max(surface.style.geometry.z, 1.0F)));
        const float2 hit = surface.at - optics.xy * travel;
        const float directional = metal::dot(surface.slope(hit), surface.style.light.xy) * optics.w;
        const float4 face = surface.style.face;
        const float4 wall = surface.style.outline;
        const float ao = metal::mix(0.62F, 1.0F, 1.0F - metal::saturate(travel / metal::max(depth, pixel)));
        const float bevel = metal::saturate(1.0F + surface.distance / metal::max(optics.z, pixel));
        const float lift = 1.0F + directional * bevel;
        const float spec = metal::fast::powr(metal::saturate(directional), 3.0F) * bevel * 0.25F;
        return blend_normal_premul(premultiply(float4(wall.rgb * metal::max(0.0F, 1.0F + directional) * ao, wall.a), sdf_aa_fill(surface.field.sample(hit), pixel)),
            premultiply(float4(face.rgb * lift + float3(spec), face.a), surface.fill()));
    };
    return surface.distance > depth + pixel ? float4(0.0F) : solid();
}

inline auto glyph_neon(const Glyph_surface surface) -> float4 {
    const float4 geometry = surface.style.geometry;
    const float4 optics = surface.style.optics;
    const float pixel = surface.pixel;
    const float radius = geometry.y;
    const float4 light = surface.style.light;
    const shader_glyph_neon_response response = surface.style.neon;
    const auto flickered = [&] {
        const int tick = int(metal::floor(light.w));
        const auto draw = [&](const int index) { return unit_draws(int4(int(ushort(index)), 0, 0, 0), surface.seed).x; };
        const float flicker = metal::mix(draw(tick), draw(tick + 1), metal::smoothstep(0.0F, 1.0F, metal::fract(light.w)));
        return metal::mix(1.0F, flicker, optics.w);
    };
    const float power = geometry.w * (optics.w > 0.0F ? flickered() : 1.0F);
    const float tube = metal::abs(surface.distance);
    const auto nearest_gap = [&](const auto& self, const uint index, const float nearest) -> float {
        const auto closer = [&]() __attribute__((always_inline)) {
            const float4 entry = surface.cuts[index];
            return self(self, index + 1U, metal::min(nearest, metal::fast::length(surface.at - (surface.field.crop.xy + entry.xy * surface.field.crop.zw)) - entry.z));
        };
        return index < surface.breaks ? closer() : nearest;
    };
    const float open = sdf_aa_fill(-nearest_gap(nearest_gap, 0U, INFINITY), pixel);
    const float core = field_stroke(tube, radius * light.x, pixel) * open;
    const float gas = metal::fast::exp2(-response.gas_falloff * tube * tube / metal::max(radius * radius, FLT_MIN)) * open;
    const float2 radii(optics.z, geometry.z);
    const float2 reach = float2(tube, geometry.z > 0.0F ? metal::abs(surface.field.sample(surface.at - optics.xy)) : 0.0F) / metal::max(radii, pixel);
    const float2 shoulder = response.halo_shoulder < 1.0F ? metal::smoothstep(response.halo_shoulder, 1.0F, reach) : metal::step(float2(1.0F), reach);
    const float2 glows = metal::select(float2(0.0F), metal::fast::exp2(-light.y * reach) * (1.0F - shoulder), radii > 0.0F);
    const auto emit = [=](const float4 tint, const float amount) { return tint.rgb * (tint.a * amount * power); };
    const float3 wall_rgb = emit(surface.style.shadow, glows.y * light.z);
    const float3 halo_rgb = emit(surface.style.glow, glows.x * metal::mix(response.bloom_at_break, 1.0F, open) * response.bloom_gain);
    const float3 gas_rgb = emit(surface.style.outline, gas * response.gas_gain);
    const float3 core_rgb = emit(surface.style.face, core * response.core_gain);
    const float3 total_rgb = wall_rgb + halo_rgb + gas_rgb + core_rgb;
    const float peak = metal::max3(total_rgb.r, total_rgb.g, total_rgb.b);
    const float tube_opacity = metal::saturate((core * surface.style.face.a + gas * surface.style.outline.a * response.gas_opacity) * metal::saturate(power));
    const float opacity = metal::max(tube_opacity, metal::saturate(1.0F - metal::fast::exp(-peak * response.luminous_opacity)));
    return float4(total_rgb, opacity);
}

inline auto glyph_ink(const Glyph_surface surface) -> float4 {
    const float4 geometry = surface.style.geometry;
    const float pixel = surface.pixel;
    const float2 at = surface.at / geometry.z;
    const shader_glyph_ink_response response = surface.style.ink;
    const float limited = metal::min(geometry.y, metal::max(geometry.w, pixel) * response.bleed_share);
    const auto soaked = [&]() {
        const float fibers = 1.0F - metal::abs(2.0F * gradient_noise(at * surface.style.optics.xy, surface.seed) - 1.0F);
        const float coverage = sdf_aa_fill(surface.distance - limited * fibers, pixel);
        const float paper = gradient_noise(at, surface.seed + 1U);
        const float center = metal::saturate(-2.0F * surface.distance / metal::max(pixel, geometry.w));
        const float paper_response = metal::saturate(response.settled_deposit + response.paper_grain * paper - response.center_depletion * center);
        const float deposit = surface.style.light.x * metal::mix(1.0F, paper_response, surface.style.light.y);
        return premultiply(surface.style.face, coverage * deposit);
    };
    return surface.distance > limited + pixel ? float4(0.0F) : soaked();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] auto glyph_atlas(const device float4* const curves [[buffer(0)]],
    const device uint2* const spans [[buffer(1)]],
    const constant float4* const mappings [[buffer(2)]],
    const constant uint4& layout [[buffer(3)]],
    const constant float& reach [[buffer(4)]],
    const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const uint3 gid [[thread_position_in_grid]]) -> void {
    const uint2 origin = uint2(gid.z % layout.x, gid.z / layout.x) * layout.yz;
    const uint2 span = spans[gid.z];
    const float4 map = mappings[gid.z];
    const float2 point = (float2(gid.x, layout.z - 1U - gid.y) + 0.5F - map.xy) / map.z;
    const float4 distance = span.x < span.y ? glyph_signed_distances(curves, span, point) * map.z : float4(reach);
    output.write(metal::clamp(distance, -reach, reach), origin + gid.xy);
}

[[vertex]] auto glyph_curves_vertex(const device Glyph_instance* const glyphs [[buffer(0)]],
    const device float4* const colors [[buffer(4)]],
    const constant float2& clip_step [[buffer(7)]],
    const uint vertex_index [[vertex_id]],
    const uint instance [[instance_id]]) -> Glyph_vertex {
    const device Glyph_instance& glyph = glyphs[instance];
    const float2 uv = strip_corner(vertex_index);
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
    const constant float2& styling [[buffer(6)]],
    const constant float2& clip_step [[buffer(7)]],
    const device uchar4* const pixels [[buffer(8)]]) -> float4 {
#pragma METAL fp math_mode(safe)
    const float3 local = float3(input.local * input.position.w, input.position.w);
    const float3 dx = metal::dfdx(local);
    const float3 dy = metal::dfdy(local);
    const device Glyph_instance& glyph = glyphs[input.glyph];
    const float4 extent = glyph.extent;
    const uint3 bitmap = glyph.bitmap.xyz;
    const uint count = config.x;
    const auto projected = [&](const float2 offset) {
        const float3 at = local + dx * offset.x + dy * offset.y;
        return at.xy / at.z;
    };
    const auto winding = [&](const float2 position) {
        const uint2 lane = metal::min(uint2(metal::saturate((position - extent.xy) / extent.zw) * float(count)), count - 1U);
        const uint base = input.glyph * 2U * count;
        const int horizontal = glyph_winding(curves, indices, bands[base + lane.y], position, [](const float2 point) { return point; });
        const int vertical = glyph_winding(curves, indices, bands[base + count + lane.x], position, [](const float2 point) { return point.yx; });
        return 0.5F * float(int(horizontal != 0) + int(vertical != 0));
    };
    const auto coverage = [&](const float2 offset) {
        const float2 position = projected(offset);
        return metal::all(metal::isfinite(position)) ? winding(position) : 0.0F;
    };
    const float4 reveal = colors[2U * input.glyph + 1U];
    const float2 transverse = clip_step.x != 0.0F ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
    const float opacity = glyph_reveal_opacity(input.position.xy, reveal.x, float2(reveal.w, styling.y));
    const float embolden = styling.x;
    const float4 tint = colors[2U * input.glyph];
    const auto raster = [&]() {
        const Glyph_bitmap tile{pixels + bitmap.x, bitmap.yz};
        const float4 bounds = glyph.bitmap_bounds;
        const auto sample = [&](const float2 offset) {
            const float2 uv = (projected(offset) - bounds.xy) / bounds.zw;
            const float2 at = float2(uv.x, 1.0F - uv.y) * float2(tile.size);
            return metal::all(uv >= 0.0F) && metal::all(uv <= 1.0F) ? bilinear(tile, at, metal_wrap_mode_code_black, metal_wrap_mode_code_black) : float4(0.0F);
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
    const auto mean = [&](const constant float2* const offsets, const uint samples, const float2 at, const float scale) {
        const auto gather = [&](const auto& self, const uint index, const float sum) -> float { return index < samples ? self(self, index + 1U, sum + coverage(at + offsets[index] * scale)) : sum; };
        return gather(gather, 0U, 0.0F) / float(samples);
    };
    const auto tap = [&](const float shift) {
        const float2 at = transverse * shift;
        return metal::max(mean(glyph_grid, config.y, at, 1.0F), embolden > 0.0F ? mean(glyph_cross, 4U, at, embolden) : 0.0F);
    };
    return bitmap.y > 0U ? raster() : premultiply(tint, glyph_reveal_sample<float>(tap, reveal.z) * opacity);
}

template <auto& Style>
[[kernel]] auto glyph_shade(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> field [[texture(1)]],
    const constant shader_glyph_style& uniforms [[buffer(0)]],
    const constant uint2& traits [[buffer(1)]],
    const device float4* const cuts [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    const float4 crop = uniforms.crop;
    const float2 scale = crop.zw / float2(texture_extent(output));
    const float2 at = crop.xy + (float2(gid) + 0.5F) * scale;
    const Glyph_field source{crop, field, uniforms.geometry.x};
    output.write(Style(Glyph_surface{source, uniforms, cuts, at, metal::max(scale.x, scale.y), source.sample(at), traits.x, traits.y}), gid);
}

INSTANTIATE_KERNEL("glyph_shade_finish", glyph_shade, glyph_finish);
INSTANTIATE_KERNEL("glyph_shade_extrude", glyph_shade, glyph_extrude);
INSTANTIATE_KERNEL("glyph_shade_neon", glyph_shade, glyph_neon);
INSTANTIATE_KERNEL("glyph_shade_ink", glyph_shade, glyph_ink);

[[kernel]] auto dry_media(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> stroke [[texture(1)]],
    const metal::texture2d<float> substrate [[texture(2), function_constant(has_dry_substrate)]],
    const constant shader_dry_media& uniforms [[buffer(0)]],
    const constant uint& seed [[buffer(1)]],
    const constant float4& substrate_bounds [[buffer(2), function_constant(has_dry_substrate)]],
    const constant float2& substrate_height [[buffer(3), function_constant(has_dry_substrate)]],
    const uint2 gid [[thread_position_in_grid]]) -> void {
    constexpr metal::sampler lookup(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 position = float2(gid) + 0.5F;
    const float2 uv = position / float2(texture_extent(output));
    const float4 input = stroke.sample(lookup, uv);
    const float coverage = metal::saturate(input.x);
    const auto deposited = [&] {
        const float2 page = position + uniforms.paper.xy;
        const float tooth = has_dry_substrate ? dry_tooth(page, substrate, substrate_bounds, substrate_height) : 0.0F;
        const float threshold = dry_threshold(page, input.zw, uniforms.grain, uniforms.paper, seed, tooth);
        return premultiply(uniforms.color, coverage * dry_contact(input.y, threshold, uniforms.grain, uniforms.paper.w));
    };
    output.write(coverage > 0.0F ? deposited() : float4(0.0F), gid);
}
