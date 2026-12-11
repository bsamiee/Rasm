#include <metal_stdlib>

#include "effects.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint edt_local_sites = 2048U;

// --- [MODELS] --------------------------------------------------------------------------

struct Lower_envelope {
    threadgroup ushort2* local;
    device ushort2* overflow;
    uint length;
    uint local_count;

    auto at(const uint slot) const -> ushort2 { return slot < local_count ? local[slot] : overflow[slot - local_count]; }

    auto insert(const uint slot, const uint site, const uint start) const -> uint {
        const ushort2 entry = ushort2(ushort(site), ushort(start));
        if (slot < local_count) {
            local[slot] = entry;
        } else {
            overflow[slot - local_count] = entry;
        }
        return slot + 1U;
    }

    template <typename Sample>
    auto build(const Sample sample) const -> uint {
        const auto intersection = [&](const uint site, const int cost, const uint previous) __attribute__((always_inline)) -> uint {
            const int delta = int(site) - int(previous);
            const int numerator = cost - sample(previous).x + delta * (int(site) + int(previous));
            return numerator < 0 ? 0U : uint(numerator / (2 * delta)) + 1U;
        };
        const auto add = [&](const auto& self, const uint count, const uint site, const int cost) __attribute__((always_inline)) -> uint {
            const ushort2 previous = count == 0U ? ushort2(0U) : at(count - 1U);
            const uint start = count == 0U ? 0U : intersection(site, cost, uint(previous.x));
            return count != 0U && start <= uint(previous.y) ? self(self, count - 1U, site, cost) : start < length ? insert(count, site, start) : count;
        };
        const auto scan = [&](const auto& self, const uint site, const uint count) __attribute__((always_inline)) -> uint {
            const int cost = site < length ? sample(site).x : INT_MAX;
            return site == length ? count : self(self, site + 1U, cost == INT_MAX ? count : add(add, count, site, cost));
        };
        return scan(scan, 0U, 0U);
    }

    auto locate(const uint pixel, const uint count) const -> uint {
        const auto search = [&](const auto& self, const uint first, const uint end) __attribute__((always_inline)) -> uint {
            const uint middle = first + (end - first) / 2U;
            const bool searching = end - first > 1U;
            const bool right = searching && uint(at(middle).y) <= pixel;
            return searching ? self(self, right ? middle : first, right ? end : middle) : first;
        };
        return search(search, 0U, count);
    }

    auto advance(const uint slot, const uint count, const uint pixel) const -> uint { return slot + uint(slot + 1U < count && uint(at(slot + 1U).y) <= pixel); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DISTANCE_TRANSFORM]

template <typename Read, typename Write>
static inline auto
edt_line(const uint length, const uint line, const uint lane, const uint lanes, threadgroup ushort2* local, device ushort2* overflow, threadgroup uint* counts, const Read read, const Write write)
    -> void {
    const uint local_count = metal::min(length, edt_local_sites);
    const auto envelope = [&](const uint polarity) { return Lower_envelope{local + polarity * local_count, overflow + (size_t(line) * 2U + polarity) * (length - local_count), length, local_count}; };
    const auto outside = envelope(0U);
    const auto inside = envelope(1U);
    if (lane == 0U) {
        counts[0] = outside.build([&](const uint site) { return read(site, 0U); });
    }
    if (lane == metal::min(1U, lanes - 1U)) {
        counts[1] = inside.build([&](const uint site) { return read(site, 1U); });
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup | metal::mem_flags::mem_device);

    const uint2 count = uint2(counts[0], counts[1]);
    const uint chunk = (length + lanes - 1U) / lanes;
    const uint first = lane * chunk;
    const uint end = metal::min(first + chunk, length);
    const auto nearest = [&](const Lower_envelope held, const uint slot, const uint n, const uint pixel, const uint polarity) -> int2 {
        const auto delta = [&] {
            const uint site = uint(held.at(slot).x);
            return int2(int(pixel) - int(site), read(site, polarity).y);
        };
        return n == 0U ? int2(INT_MAX, 0) : delta();
    };
    const auto advance = [&](const uint pixel, const uint2 slots) __attribute__((always_inline)) -> uint2 {
        write(pixel, nearest(outside, slots.x, count.x, pixel, 0U), nearest(inside, slots.y, count.y, pixel, 1U));
        return uint2(outside.advance(slots.x, count.x, pixel + 1U), inside.advance(slots.y, count.y, pixel + 1U));
    };
    const auto emit = [&](const auto& self, const uint pixel, const uint2 slots) __attribute__((always_inline)) -> void { pixel < end ? self(self, pixel + 1U, advance(pixel, slots)) : void(); };
    emit(emit, first, uint2(outside.locate(first, count.x), inside.locate(first, count.y)));
}

static inline auto squared_distance(const int2 displacement) -> float { return displacement.x == INT_MAX ? FLT_MAX : float(displacement.x * displacement.x + displacement.y * displacement.y); }

// --- [LAYER_STYLES]

static inline auto boundary_distance(const float distance) -> float { return metal::copysign(metal::max(metal::abs(distance) - 0.5F, 0.0F), distance); }

static inline auto shadow_coverage(const float distance, const float radius) -> float {
    const float reach = metal::max(radius, 0.0F) + 0.5F;
    return 1.0F - metal::smoothstep(-reach, reach, distance);
}

static inline auto glow_coverage(const float distance, const float radius) -> float { return radius > 0.0F ? 1.0F - metal::smoothstep(0.0F, radius, metal::max(distance, 0.0F)) : 0.0F; }

static inline auto stroke_coverage(const float distance, const float width, const rasm_stroke_position position) -> float {
    const float low = -metal::max(width, 0.0F) * (1.0F - 0.5F * float(position));
    const float high = low + metal::max(width, 0.0F);
    return metal::saturate(high + 0.5F - distance) - metal::saturate(low + 0.5F - distance);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [DISTANCE_TRANSFORM]

[[kernel]] void edt_init_alpha(metal::texture2d<float, metal::access::write> seeds [[texture(0)]],
                               metal::texture2d<float, metal::access::read> source [[texture(1)]],
                               constant rasm_edt_uniforms& uniforms [[buffer(0)]],
                               const uint2 gid [[thread_position_in_grid]]) {
    const bool inside = (source.read(gid).a >= uniforms.alpha_threshold) != (uniforms.invert_mask != 0U);
    seeds.write(float4(metal::select(float2(FLT_MAX, 0.0F), float2(0.0F, FLT_MAX), inside), 0.0F, 0.0F), gid);
}

[[kernel]] void edt_row_pass(metal::texture2d<float, metal::access::write> horizontal [[texture(0)]],
                             metal::texture2d<float, metal::access::read> seeds [[texture(1)]],
                             constant rasm_edt_uniforms& uniforms [[buffer(0)]],
                             device ushort2* overflow [[buffer(1)]],
                             threadgroup ushort2* local [[threadgroup(0)]],
                             const uint row [[threadgroup_position_in_grid]],
                             const uint lane [[thread_index_in_threadgroup]],
                             const uint lanes [[threads_per_threadgroup]]) {
    threadgroup uint counts[2];
    const auto read = [&](const uint site, const uint polarity) -> int2 { return int2(seeds.read(uint2(site, row))[polarity] == 0.0F ? 0 : INT_MAX, 0); };
    const auto write = [&](const uint pixel, const int2 outside, const int2 inside) {
        const float2 offsets = float2(outside.x == INT_MAX ? FLT_MAX : float(outside.x), inside.x == INT_MAX ? FLT_MAX : float(inside.x));
        horizontal.write(float4(offsets, 0.0F, 0.0F), uint2(pixel, row));
    };
    edt_line(uniforms.width, row, lane, lanes, local, overflow, counts, read, write);
}

[[kernel]] void edt_col_pass(metal::texture2d<float, metal::access::write> field [[texture(0)]],
                             metal::texture2d<float, metal::access::read> horizontal [[texture(1)]],
                             constant rasm_edt_uniforms& uniforms [[buffer(0)]],
                             device ushort2* overflow [[buffer(1)]],
                             threadgroup ushort2* local [[threadgroup(0)]],
                             const uint column [[threadgroup_position_in_grid]],
                             const uint lane [[thread_index_in_threadgroup]],
                             const uint lanes [[threads_per_threadgroup]]) {
    threadgroup uint counts[2];
    const auto read = [&](const uint site, const uint polarity) -> int2 {
        const float offset = horizontal.read(uint2(column, site))[polarity];
        const bool present = offset != FLT_MAX;
        const int dx = present ? int(offset) : 0;
        return int2(present ? dx * dx : INT_MAX, dx);
    };
    const auto write = [&](const uint pixel, const int2 outside, const int2 inside) {
        const float2 distances = metal::sqrt(float2(squared_distance(outside), squared_distance(inside)));
        const bool exterior = distances.x > distances.y;
        const int2 nearest = exterior ? outside : inside;
        const float gradient_sign = exterior ? 1.0F : -1.0F;
        const float2 gradient = nearest.x == INT_MAX ? float2(0.0F) : gradient_sign * float2(nearest.yx) / metal::max(distances.x, distances.y);
        field.write(float4(distances.x - distances.y, gradient, 0.0F), uint2(column, pixel));
    };
    edt_line(uniforms.height, column, lane, lanes, local, overflow, counts, read, write);
}

// --- [LAYER_STYLES]

[[kernel]] void layer_effects_composite(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                        metal::texture2d<float, metal::access::read> source [[texture(1)]],
                                        metal::texture2d<float, metal::access::read> field [[texture(2)]],
                                        constant rasm_layer_effect_uniforms& uniforms [[buffer(0)]],
                                        const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(fast)
    const float4 base = source.read(gid);
    const float3 sample = field.read(gid).xyz;
    const float distance = boundary_distance(sample.x);
    const float inside = metal::saturate(0.5F - distance);
    const auto shifted = [&](const float2 offset) __attribute__((always_inline)) -> float {
        const float2 position = float2(gid) - offset;
        const float2 last = float2(field.get_width() - 1U, field.get_height() - 1U);
        const auto sampled = [&]() __attribute__((always_inline)) {
            const float2 low = metal::floor(position);
            const uint2 a = uint2(low);
            const uint2 b = metal::min(a + 1U, uint2(last));
            const float2 fraction = position - low;
            const auto read = [&](const uint2 pixel) { return boundary_distance(field.read(pixel).x); };
            return metal::mix(metal::mix(read(a), read(uint2(b.x, a.y)), fraction.x), metal::mix(read(uint2(a.x, b.y)), read(b), fraction.x), fraction.y);
        };
        return metal::all(position >= 0.0F) && metal::all(position <= last) ? sampled() : metal::sqrt(FLT_MAX);
    };
    const auto enabled = [&](const rasm_layer_effect_flags flag) { return (uniforms.flags & flag) != 0U; };
    const auto layer = [&](const rasm_layer_effect_flags flag, const float4 color, const auto coverage) { return enabled(flag) ? premultiply(color, coverage()) : float4(0.0F); };
    const float4 shadow = layer(rasm_layer_effect_flags_drop_shadow, uniforms.drop_shadow_color, [&] { return shadow_coverage(shifted(uniforms.drop_shadow_offset), uniforms.drop_shadow_radius); });
    const float4 glow = layer(rasm_layer_effect_flags_outer_glow, uniforms.outer_glow_color, [&] { return (1.0F - inside) * glow_coverage(distance, uniforms.outer_glow_radius); });
    const float4 backdrop = blend_normal_premul(shadow, glow);
    const float inner_shifted =
        enabled(rasm_layer_effect_flags_inner_shadow) || enabled(rasm_layer_effect_flags_satin) ? shadow_coverage(shifted(uniforms.inner_shadow_offset), uniforms.inner_shadow_radius) : 0.0F;
    const float4 inner_shadow = layer(rasm_layer_effect_flags_inner_shadow, uniforms.inner_shadow_color, [&] { return inside * (1.0F - inner_shifted); });
    const float4 inner_glow = layer(rasm_layer_effect_flags_inner_glow, uniforms.inner_glow_color, [&] { return inside * glow_coverage(-distance, uniforms.inner_glow_radius); });
    const float4 satin = layer(rasm_layer_effect_flags_satin, uniforms.inner_shadow_color, [&] {
        return inside * metal::abs(inner_shifted - shadow_coverage(shifted(-uniforms.inner_shadow_offset), uniforms.inner_shadow_radius));
    });
    const float lighting = metal::dot(sample.yz, float2(-metal::rsqrt(2.0F)));
    const float4 bevel = layer(rasm_layer_effect_flags_bevel, lighting >= 0.0F ? uniforms.bevel_highlight_color : uniforms.bevel_shadow_color, [&] {
        return inside * metal::abs(lighting) * glow_coverage(-distance, uniforms.bevel_depth);
    });
    const float4 interior = blend_normal_premul(blend_normal_premul(blend_normal_premul(inner_shadow, inner_glow), satin), bevel);
    const float3 tinted = blend_normal_premul(base, float4(interior.rgb * base.a, interior.a)).rgb;
    const float4 styled = blend_normal_premul(backdrop, float4(tinted, base.a));
    const float4 stroke = layer(rasm_layer_effect_flags_stroke, uniforms.stroke_color, [&] { return stroke_coverage(distance, uniforms.stroke_width, uniforms.stroke_position); });
    output.write(blend_normal_premul(styled, stroke), gid);
}
