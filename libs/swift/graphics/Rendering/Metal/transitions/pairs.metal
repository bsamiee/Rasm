#include <metal_stdlib>

#include "graphics/shading/aperture.h"
#include <pair.h>

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Aperture_sample {
    float4 color;
    float weight;
};

static inline auto texture_extent(const metal::texture2d<float> texture) -> float2 {
    return metal::is_null_texture(texture) ? float2(0.0F) : float2(texture.get_width(), texture.get_height());
}

static inline auto texture_sample(const metal::texture2d<float> texture, const float2 uv) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    return metal::is_null_texture(texture) ? float4(0.0F) : texture.sample(linear, uv);
}

template <typename Sources>
static inline auto pair_bokeh_dissolve(const Pair_location location, const PairedTransitionUniforms uniforms, const Sources sources) -> float4 {
    const float p = uniforms.progress;
    const float radius = uniforms.parameters.x * metal::sinpi(p);
    const float highlight_gain = uniforms.parameters.y;
    const rasm_metal_iris_parameters iris = {
        int(uniforms.taps), uniforms.timing.x, uniforms.parameters.z, uniforms.timing.w, uniforms.parameters.w, 1.0F,
    };
    const auto outline = iris_outline(iris);
    constexpr uint taps = 24U;
    const float shift = pair_sample_phase(location, uniforms.seed);
    const auto gather = [&](const auto& self, const uint i, const float4 sum, const float weights) __attribute__((always_inline)) -> float4 {
        const auto step = [&] {
            const float angle = math_golden_angle * float(i) + math_tau * shift;
            const float2 direction = bearing(angle);
            const float w = metal::fast::sqrt(metal::mix(iris.obstruction * iris.obstruction, 1.0F, (float(i) + 0.5F) / float(taps)));
            const float extent = outline(direction).y;
            const float2 at = location.uv + direction * float2(1.0F / iris.squeeze, 1.0F) * (w * extent * radius) / location.extent;
            const float4 color = metal::mix(sources.from(at), sources.to(at), p);
            const float gain = 1.0F + highlight_gain * metal::max(rec709_luma(unpremultiply(color).rgb), 0.0F);
            return Aperture_sample{color * gain, gain};
        };
        const auto [color, gain] = i < taps ? step() : Aperture_sample{float4(0.0F), 0.0F};
        return i < taps ? self(self, i + 1U, sum + color, weights + gain) : sum / metal::max(weights, 1e-5F);
    };
    const float4 filtered = gather(gather, 0U, float4(0.0F), 0.0F);
    return float4(filtered.rgb, metal::saturate(filtered.a));
}

template <typename Sources, typename Reliable>
static inline auto pair_flow_morph(const Pair_location location, const PairedTransitionUniforms uniforms, const Sources sources, const Reliable reliable) -> float4 {
    const float2 uv = location.uv;
    const float4 field = sources.field(uv);
    const float2 forward = field.xy;
    const float2 backward = field.zw;
    const float p = uniforms.progress;
    const float threshold = metal::max(uniforms.parameters.x, 1e-5F);
    const float error = metal::length(forward + sources.field(uv + forward).zw) + metal::length(backward + sources.field(uv + backward).xy);
    const float change = metal::max(metal::length(forward), metal::length(backward));
    const float confidence = metal::saturate(uniforms.parameters.y * reliable(uv)) * (1.0F - metal::smoothstep(threshold, 2.0F * threshold, error))
                             * (1.0F - metal::smoothstep(0.5F * uniforms.parameters.z, uniforms.parameters.z, change));
    const float2 from_uv = uv - forward * p;
    const float2 to_uv = uv - backward * (1.0F - p);
    const float inside = pair_edge_envelope(uv, metal::max(metal::abs(forward), metal::abs(backward)));
    const float4 warped = metal::mix(sources.from(from_uv), sources.to(to_uv), p);
    return metal::mix(metal::mix(sources.from(uv), sources.to(uv), p), warped, confidence * inside);
}

template <typename Sources>
static inline auto pair_depth_push(const Pair_location location, const PairedTransitionUniforms uniforms, const Sources sources) -> float4 {
    const float p = uniforms.progress;
    const float2 movement = bearing(uniforms.parameters.y) * uniforms.parameters.x / location.extent;
    const uint steps = uniforms.taps;
    const auto visible = [&](const float shift, const uint channel) {
        const auto march = [&](const auto& self, const uint i) __attribute__((always_inline)) -> float3 {
            const float depth = float(i) / float(steps);
            const float2 at = location.uv + movement * shift * (1.0F - depth);
            const float sampled = sources.field(at)[channel];
            const bool inside = metal::all(at == metal::saturate(at));
            const bool hit = inside && sampled <= depth && metal::abs(sampled - depth) <= 2.0F / float(steps);
            return hit ? float3(at, 1.0F) : i < steps ? self(self, i + 1U) : float3(location.uv, 0.0F);
        };
        return march(march, 0U);
    };
    const float3 from = visible(p, 0U);
    const float3 to = visible(p - 1.0F, 1U);
    const float4 old = sources.from(from.xy);
    const float4 incoming = sources.to(to.xy);
    return metal::mix(from.z > 0.0F || to.z == 0.0F ? old : incoming, to.z > 0.0F || from.z == 0.0F ? incoming : old, p);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

#define PAIRED_COMPUTE(Name, Apply)                                                                                                                           \
    [[kernel]] void pair_##Name##_kernel(metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float> from [[texture(1)]],  \
                                        const metal::texture2d<float> to [[texture(2)]], const metal::texture2d<float> field [[texture(3)]],                    \
                                        const metal::texture2d<float> auxiliary [[texture(4)]], constant PairedTransitionUniforms& uniforms [[buffer(0)]],     \
                                        const uint2 at [[thread_position_in_grid]]) {                                                                        \
        const float2 extent = float2(output.get_width(), output.get_height());                                                                                \
        const Pair_location location{(float2(at) + 0.5F) / extent, extent, texture_extent(from), texture_extent(to)};                                          \
        const auto sample_from = [&](const float2 uv) { return texture_sample(from, uv); };                                                                     \
        const auto sample_to = [&](const float2 uv) { return texture_sample(to, uv); };                                                                         \
        const auto sample_field = [&](const float2 uv) {                                                                                                       \
            constexpr metal::sampler depth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest); \
            const float4 first = uniforms.fieldPacking == 1U ? field.sample(depth, uv) : texture_sample(field, uv);                                                                                                    \
            const float4 next = uniforms.fieldPacking == 1U ? auxiliary.sample(depth, uv) : float4(0.0F);                                                                                                 \
            return uniforms.field == paired_transition_field_texture && uniforms.fieldPacking == 1U ? float4(first.x, next.x, 0.0F, 0.0F)                             \
                                                                                                  : first;                                                    \
        };                                                                                                                                                   \
        const Pair_sources src{sample_from, sample_to, sample_field};                      \
        output.write(Apply(location, uniforms, src), at);                                                                                                     \
    }

#define PAIR_BOUNDED_COMPUTE(Name) PAIRED_COMPUTE(Name, [](const Pair_location point, const PairedTransitionUniforms state, const auto pair) {   \
    return pair_transition(point, state, pair, [](const Pair_location pixel, const PairedTransitionUniforms config, const auto inputs) {               \
        return pair_##Name(pixel, config, inputs);                                                                                                             \
    });                                                                                                                                                \
})

PAIR_BOUNDED_COMPUTE(linear_crossfade)
PAIR_BOUNDED_COMPUTE(map_wipe)
PAIRED_COMPUTE(container_morph, pair_container_morph)
PAIR_BOUNDED_COMPUTE(displace_crossfade)
PAIR_BOUNDED_COMPUTE(cross_zoom)
PAIR_BOUNDED_COMPUTE(whip_pan)
PAIR_BOUNDED_COMPUTE(page_curl)
PAIR_BOUNDED_COMPUTE(tile_flip)
PAIR_BOUNDED_COMPUTE(panel_fold)
PAIR_BOUNDED_COMPUTE(depth_push)

#undef PAIR_BOUNDED_COMPUTE
#undef PAIRED_COMPUTE

[[kernel]] void pair_bokeh_dissolve_kernel(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float> from [[texture(1)]], const metal::texture2d<float> to [[texture(2)]],
    constant PairedTransitionUniforms& uniforms [[buffer(0)]], const uint2 at [[thread_position_in_grid]]) {
    constexpr metal::sampler pyramid(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
    const float2 extent = float2(output.get_width(), output.get_height());
    const Pair_location location{(float2(at) + 0.5F) / extent, extent, texture_extent(from), texture_extent(to)};
    const float radius = uniforms.parameters.x * metal::sinpi(uniforms.progress);
    const float level = metal::log2(metal::max(radius / (5.0F * metal::min(1.0F, uniforms.parameters.w)), 1.0F));
    const auto blurred = [&](const metal::texture2d<float> source, const float2 uv) {
        return metal::is_null_texture(source) ? float4(0.0F) : source.sample(pyramid, uv, metal::level(level));
    };
    const auto old = [&](const float2 uv) { return blurred(from, uv); };
    const auto incoming = [&](const float2 uv) { return blurred(to, uv); };
    const auto unused = [](const float2) { return float4(0.0F); };
    const Pair_sources images{old, incoming, unused};
    output.write(pair_transition(location, uniforms, images, [](const Pair_location point, const PairedTransitionUniforms config, const auto src) {
        return pair_bokeh_dissolve(point, config, src);
    }), at);
}

[[kernel]] void pair_flow_morph_kernel(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float> from [[texture(1)]], const metal::texture2d<float> to [[texture(2)]],
    const metal::texture2d<float> forward [[texture(3)]], const metal::texture2d<float> backward [[texture(4)]], const metal::texture2d<float> confidence [[texture(5)]],
    constant PairedTransitionUniforms& uniforms [[buffer(0)]], const uint2 at [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const Pair_location location{(float2(at) + 0.5F) / extent, extent, texture_extent(from), texture_extent(to)};
    const auto old = [&](const float2 uv) { return texture_sample(from, uv); };
    const auto incoming = [&](const float2 uv) { return texture_sample(to, uv); };
    const auto field = [&](const float2 uv) { return float4(texture_sample(forward, uv).xy, texture_sample(backward, uv).xy); };
    const auto reliable = [&](const float2 uv) { return metal::is_null_texture(confidence) ? 1.0F : texture_sample(confidence, uv).r; };
    const Pair_sources images{old, incoming, field};
    output.write(pair_transition(location, uniforms, images, [&](const Pair_location point, const PairedTransitionUniforms config, const auto src) {
        return pair_flow_morph(point, config, src, reliable);
    }), at);
}
