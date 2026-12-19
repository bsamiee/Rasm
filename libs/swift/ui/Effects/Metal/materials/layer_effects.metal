#include <metal_stdlib>

#include "graphics/effects/light.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant ushort edt_absent = 0x7FFFU;
constexpr constant ushort edt_inside = 0x8000U;
constexpr constant float edt_unbounded = float(HALF_MAX);

// --- [MODELS] --------------------------------------------------------------------------

struct Edt_line {
    const device packed_ushort2* offsets;
    device packed_ushort2* sites;
    shader_edt uniforms;
    uint column;
    bool polarity;

    auto site(const uint slot) const -> device packed_ushort2& { return sites[2U * (slot * uniforms.width + column) + uint(polarity)]; }

    auto offset(const uint row) const -> int {
        const ushort2 held = offsets[row * uniforms.width + column];
        const ushort2 steps = held & edt_absent;
        const bool own = ((held.x & edt_inside) != 0U) == polarity;
        return own ? 0 : metal::min(steps.x, steps.y) == edt_absent ? INT_MAX : steps.x <= steps.y ? int(steps.x) : -int(steps.y);
    }

    auto cost(const uint row) const -> int {
        const int dx = offset(row);
        return dx == INT_MAX ? INT_MAX : dx * dx;
    }

    auto pushed(const uint count, const ushort2 entry) const -> uint {
        site(count) = entry;
        return count + 1U;
    }

    auto envelope() const -> uint {
        const auto scan = [&](const auto& self, const uint row, const uint count) __attribute__((always_inline)) -> uint {
            const int height = row < uniforms.height ? cost(row) : INT_MAX;
            const bool present = height != INT_MAX;
            const ushort2 top = present && count != 0U ? ushort2(site(count - 1U)) : ushort2(0U);
            const auto crossing = [&]() {
                const int delta = int(row) - int(top.x);
                const int numerator = height - cost(uint(top.x)) + delta * (int(row) + int(top.x));
                return numerator < 0 ? 0U : uint(numerator / (2 * delta)) + 1U;
            };
            const uint start = present && count != 0U ? crossing() : 0U;
            const bool covered = present && count != 0U && start <= uint(top.y);
            const uint kept = present && !covered && start < uniforms.height ? pushed(count, ushort2(uint2(row, start))) : covered ? count - 1U : count;
            return row == uniforms.height ? count : self(self, covered ? row : row + 1U, kept);
        };
        return scan(scan, 0U, 0U);
    }

    template <typename Write>
    auto nearest(const Write write) const -> uint {
        const uint count = envelope();
        const auto emit = [&](const auto& self, const uint row, const uint slot) __attribute__((always_inline)) -> uint {
            const uint held = row < uniforms.height && slot + 1U < count && uint(site(slot + 1U).y) <= row ? slot + 1U : slot;
            const auto placed = [&]() {
                const uint from = uint(site(held).x);
                return int2(offset(from), int(row) - int(from));
            };
            const uint written = row < uniforms.height && offset(row) != 0 ? write(row, count == 0U ? int2(INT_MAX) : placed()) : row;
            return row < uniforms.height ? self(self, written + 1U, held) : row;
        };
        return emit(emit, 0U, 0U);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto shadow_coverage(const float distance, const float radius) -> float { return radius > 0.0F ? sdf_analytic_shadow(distance, radius / 3.0F) : metal::saturate(0.5F - distance); }

static inline auto glow_coverage(const float distance, const float radius) -> float {
    const float normalized = 3.0F * metal::max(distance, 0.0F) / metal::max(radius, FLT_MIN);
    return radius > 0.0F ? metal::fast::exp(-0.5F * normalized * normalized) : 0.0F;
}

static inline auto stroke_coverage(const float distance, const float width, const shader_stroke_position position) -> float {
    const float low = -metal::max(width, 0.0F) * (1.0F - 0.5F * float(position));
    const float high = low + metal::max(width, 0.0F);
    return metal::saturate(high + 0.5F - distance) - metal::saturate(low + 0.5F - distance);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [DISTANCE_TRANSFORM]

[[kernel]] void edt_row_pass(metal::texture2d<half, metal::access::read> source [[texture(0)]],
    constant shader_edt& uniforms [[buffer(0)]],
    device ushort* offsets [[buffer(1)]],
    const uint2 line [[thread_position_in_grid]]) {
    const auto column = [&](const uint step) { return line.y == 0U ? step : uniforms.width - 1U - step; };
    const auto inside = [&](const uint step) { return (float(source.read(uint2(column(step), line.x)).a) >= uniforms.alpha_threshold) != (uniforms.invert_mask != 0U); };
    const auto written = [&](const uint step, const ushort entry) {
        offsets[2U * (line.x * uniforms.width + column(step)) + line.y] = entry;
        return entry;
    };
    const auto walk = [&](const auto& self, const uint step, const ushort previous) -> ushort {
        const ushort polarity = step < uniforms.width && inside(step) ? edt_inside : ushort(0U);
        const ushort distance = (previous & edt_inside) == polarity ? metal::min(ushort((previous & edt_absent) + 1U), edt_absent) : ushort(1U);
        return step < uniforms.width ? self(self, step + 1U, written(step, polarity | distance)) : previous;
    };
    walk(walk, 0U, (inside(0U) ? edt_inside : ushort(0U)) | edt_absent);
}

[[kernel]] void edt_col_pass(metal::texture2d<float, metal::access::write> field [[texture(0)]],
    constant shader_edt& uniforms [[buffer(0)]],
    const device packed_ushort2* offsets [[buffer(1)]],
    device packed_ushort2* sites [[buffer(2)]],
    const uint2 line [[thread_position_in_grid]]) {
    const Edt_line held{offsets, sites, uniforms, line.x, line.y != 0U};
    held.nearest([&](const uint row, const int2 displacement) {
        const float2 reach = float2(displacement);
        const float side = held.polarity ? 1.0F : -1.0F;
        const float distance = metal::length(reach);
        field.write(displacement.y == INT_MAX ? float4(side * edt_unbounded, float3(0.0F)) : float4(side * (distance - 0.5F), side * reach / distance, 0.0F), uint2(line.x, row));
        return row;
    });
}

// --- [LAYER_STYLES]

[[kernel]] void image_layer_styles(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> field [[texture(2)]],
    constant shader_layer_styles& styles [[buffer(0)]],
    const device float4* const colors [[buffer(1)]],
    constant shader_light_join& formats [[buffer(2)]],
    const uint2 gid [[thread_position_in_grid]]) {
    constexpr metal::sampler linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
    const float4 base = display_decoded_premultiplied(source.read(gid), formats.source);
    const float3 sample = field.read(gid).xyz;
    const float distance = sample.x;
    const float inside = metal::saturate(0.5F - distance);
    const auto shifted = [&](const float2 offset) {
        const float2 position = float2(gid) - offset;
        const bool within = metal::all(position >= 0.0F) && metal::all(position <= float2(field.get_width() - 1U, field.get_height() - 1U));
        return within ? field.sample(linear, position + 0.5F).x : edt_unbounded;
    };
    const auto enabled = [&](const shader_layer_effect_flags flag) { return (styles.flags & flag) != 0U; };
    const auto layer = [&](const shader_layer_effect_flags flag, const float4 color, const auto coverage) { return enabled(flag) ? premultiply(color, coverage()) : float4(0.0F); };
    const float4 shadow = layer(shader_layer_effect_flags_drop_shadow, float4(colors[0]), [&] {
        return layer_coverage_falloff(shadow_coverage(shifted(styles.drop_shadow_offset), styles.drop_shadow_radius), styles.drop_shadow_falloff);
    });
    const float4 glow = layer(shader_layer_effect_flags_outer_glow, float4(colors[2]), [&] {
        return (1.0F - inside) * layer_coverage_falloff(glow_coverage(distance, styles.outer_glow_radius), styles.outer_glow_falloff);
    });
    const float4 backdrop = blend_normal_premul(shadow, glow);
    const float inner_shifted =
        enabled(shader_layer_effect_flags_inner_shadow) || enabled(shader_layer_effect_flags_satin) ? shadow_coverage(shifted(styles.inner_shadow_offset), styles.inner_shadow_radius) : 0.0F;
    const float4 inner_shadow = layer(shader_layer_effect_flags_inner_shadow, float4(colors[1]), [&] { return inside * layer_coverage_falloff(1.0F - inner_shifted, styles.inner_shadow_falloff); });
    const float4 inner_glow =
        layer(shader_layer_effect_flags_inner_glow, float4(colors[3]), [&] { return inside * layer_coverage_falloff(glow_coverage(-distance, styles.inner_glow_radius), styles.inner_glow_falloff); });
    const float4 satin = layer(shader_layer_effect_flags_satin, float4(colors[1]), [&] {
        const float contrast = metal::abs(inner_shifted - shadow_coverage(shifted(-styles.inner_shadow_offset), styles.inner_shadow_radius));
        return inside * layer_coverage_falloff(contrast, styles.inner_shadow_falloff);
    });
    const float lighting = metal::dot(sample.yz, styles.facing);
    const float4 bevel = layer(shader_layer_effect_flags_bevel, float4(colors[lighting >= 0.0F ? 5 : 6]), [&] {
        return inside * metal::abs(lighting) * layer_coverage_falloff(glow_coverage(-distance, styles.bevel_depth), styles.bevel_falloff);
    });
    const float4 interior = blend_normal_premul(blend_normal_premul(blend_normal_premul(inner_shadow, inner_glow), satin), bevel);
    const float3 tinted = blend_normal_premul(base, float4(interior.rgb * base.a, interior.a)).rgb;
    const float4 styled = blend_normal_premul(backdrop, float4(tinted, base.a));
    const float4 stroke = layer(shader_layer_effect_flags_stroke, float4(colors[4]), [&] { return stroke_coverage(distance, styles.stroke_width, styles.stroke_position); });
    output.write(display_encoded_premultiplied(blend_normal_premul(styled, stroke), formats.destination), gid);
}
