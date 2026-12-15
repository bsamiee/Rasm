#include "graphics/effects/pair.h"
#include "graphics/shading/aperture.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

struct Pair_textures {
    metal::texture2d<float> origin;
    metal::texture2d<float> destination;
    metal::texture2d<float> first;
    metal::texture2d<float> second;
    metal::texture2d<float> confidence;
    shader_transition_frame frame;

    auto from(const float2 uv) const -> float4 { return pair_texture_sample(origin, uv, frame.source); }

    auto to(const float2 uv) const -> float4 { return pair_texture_sample(destination, uv, frame.destination); }

    auto field(const float2 uv) const -> float4 { return float4(pair_texture_sample(first, uv).xy, pair_texture_sample(second, uv).xy); }

    auto depths(const float2 uv) const -> float2 {
        constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
        return float2(first.sample(nearest, uv).x, second.sample(nearest, uv).x);
    }

    auto reliable(const float2 uv) const -> float { return metal::is_null_texture(confidence) ? 1.0F : pair_texture_sample(confidence, uv).r; }

    auto blend(const float2 uv, const float level, const float weight) const -> float4 {
        constexpr metal::sampler pyramid(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
        const auto filtered = [&](const metal::texture2d<float> image, const rasm_metal_pixel_encoding stored) {
            return metal::is_null_texture(image) ? float4(0.0F) : display_decoded(image.sample(pyramid, uv, metal::level(level)), stored);
        };
        return metal::mix(filtered(origin, frame.source), filtered(destination, frame.destination), weight);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto paired(const shader_bokeh_dissolve bokeh, const Pair_location location, const float progress, const Pair_textures sources) -> float4 {
    const rasm_metal_iris_parameters iris = bokeh.iris;
    const float radius = bokeh.radius * metal::sinpi(progress);
    const float level = metal::log2(metal::max(radius / (5.0F * metal::min(1.0F, iris.squeeze)), 1.0F));
    const float sector = math_tau / float(iris.blades);
    const auto boundary = iris_boundary(iris);
    const float2 reach = float2(1.0F / iris.squeeze, 1.0F) * radius / location.extent;
    const float start = math_tau * pair_sample_phase(location, bokeh.seed);
    constexpr uint taps = 24U;
    const auto tap = [&](const uint index) __attribute__((always_inline)) {
        const float angle = math_golden_angle * float(index) + start;
        const float turned = -angle - iris.rotation - 0.5F * sector;
        const float edge = boundary(turned - sector * metal::rint(turned / sector))(float2(1.0F, 0.0F));
        const float w = metal::fast::sqrt(metal::mix(iris.obstruction * iris.obstruction, 1.0F, (float(index) + 0.5F) / float(taps)));
        const float4 color = sources.blend(location.uv + bearing(angle) * reach * (w * edge), level, progress);
        const float gain = 1.0F + bokeh.highlight_gain * metal::max(straight_luma(color), 0.0F);
        return metal::float2x4(color * gain, float4(gain));
    };
    const auto gather = [&](const auto& self, const uint index, const metal::float2x4 sum)
                            __attribute__((always_inline)) -> metal::float2x4 { return index < taps ? self(self, index + 1U, sum + tap(index)) : sum; };
    const metal::float2x4 total = gather(gather, 0U, metal::float2x4(0.0F));
    const float4 filtered = total[0] / metal::max(total[1].x, 1e-5F);
    return float4(filtered.rgb, metal::saturate(filtered.a));
}

static inline auto paired(const shader_flow_morph flow, const Pair_location location, const float progress, const Pair_textures sources) -> float4 {
    const float2 uv = location.uv;
    const float4 field = sources.field(uv);
    const float2 forward = field.xy;
    const float2 backward = field.zw;
    const float change = metal::max(metal::fast::length(forward), metal::fast::length(backward));
    const float inside = pair_edge_envelope(uv, metal::max(metal::abs(forward), metal::abs(backward))) * (1.0F - metal::smoothstep(0.5F * flow.maximum_travel, flow.maximum_travel, change));
    const auto confidence = [&]() {
        const float error = metal::fast::length(forward + sources.field(uv + forward).zw) + metal::fast::length(backward + sources.field(uv + backward).xy);
        return metal::saturate(flow.strength * sources.reliable(uv)) * inside * (1.0F - metal::smoothstep(flow.consistency, 2.0F * flow.consistency, error));
    };
    const float trust = inside > 0.0F ? confidence() : 0.0F;
    const float4 still = trust < 1.0F ? metal::mix(sources.from(uv), sources.to(uv), progress) : float4(0.0F);
    const float4 warped = trust > 0.0F ? metal::mix(sources.from(uv - forward * progress), sources.to(uv - backward * (1.0F - progress)), progress) : float4(0.0F);
    return metal::mix(still, warped, trust);
}

static inline auto paired(const shader_depth_push push, const Pair_location location, const float progress, const Pair_textures sources) -> float4 {
    const float2 movement = bearing(push.angle) * push.distance / location.extent;
    const auto visible = [&](const float shift, const uint channel) {
        const auto march = [&](const auto& self, const uint i) __attribute__((always_inline)) -> float3 {
            const float depth = float(i) / float(push.steps);
            const float2 at = location.uv + movement * shift * (1.0F - depth);
            const float sampled = sources.depths(at)[channel];
            const bool hit = metal::all(at == metal::saturate(at)) && sampled <= depth && metal::abs(sampled - depth) <= 2.0F / float(push.steps);
            return hit ? float3(at, 1.0F) : i < push.steps ? self(self, i + 1U) : float3(location.uv, 0.0F);
        };
        return march(march, 0U);
    };
    const float3 from = visible(progress, 0U);
    const float3 to = visible(progress - 1.0F, 1U);
    const float4 old = sources.from(from.xy);
    const float4 incoming = sources.to(to.xy);
    return metal::mix(from.z > 0.0F || to.z == 0.0F ? old : incoming, to.z > 0.0F || from.z == 0.0F ? incoming : old, progress);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <typename Transition, bool Bounded = true>
[[kernel]] void pair_compute(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> from [[texture(1)]],
    const metal::texture2d<float> to [[texture(2)]],
    const metal::texture2d<float> field [[texture(3)]],
    const metal::texture2d<float> auxiliary [[texture(4)]],
    const metal::texture2d<float> confidence [[texture(5)]],
    constant shader_transition_frame& frame [[buffer(0)]],
    constant Transition& transition [[buffer(1)]],
    const uint2 at [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const auto applied = [&]() {
        const Pair_location location{(float2(at) + 0.5F) / extent, extent, pair_texture_extent(from), pair_texture_extent(to)};
        return display_encoded(paired(transition, location, frame.progress, Pair_textures{from, to, field, auxiliary, confidence, frame}), frame.output);
    };
    const auto endpoint = [&](const bool incoming) { return pair_texture_endpoint(incoming ? to : from, extent, at, incoming ? frame.destination : frame.source, frame.output); };
    output.write(Bounded ? pair_transition(frame.progress, endpoint, applied) : applied(), at);
}

template [[host_name("pair_linear_crossfade_kernel")]] [[kernel]] decltype(pair_compute<shader_linear_crossfade>) pair_compute<shader_linear_crossfade>;
template [[host_name("pair_map_wipe_kernel")]] [[kernel]] decltype(pair_compute<shader_map_wipe>) pair_compute<shader_map_wipe>;
template [[host_name("pair_container_morph_kernel")]] [[kernel]] decltype(pair_compute<shader_container_morph, false>) pair_compute<shader_container_morph, false>;
template [[host_name("pair_displace_crossfade_kernel")]] [[kernel]] decltype(pair_compute<shader_displace_crossfade>) pair_compute<shader_displace_crossfade>;
template [[host_name("pair_cross_zoom_kernel")]] [[kernel]] decltype(pair_compute<shader_cross_zoom>) pair_compute<shader_cross_zoom>;
template [[host_name("pair_whip_pan_kernel")]] [[kernel]] decltype(pair_compute<shader_whip_pan>) pair_compute<shader_whip_pan>;
template [[host_name("pair_page_curl_kernel")]] [[kernel]] decltype(pair_compute<shader_page_curl>) pair_compute<shader_page_curl>;
template [[host_name("pair_tile_flip_kernel")]] [[kernel]] decltype(pair_compute<shader_tile_flip>) pair_compute<shader_tile_flip>;
template [[host_name("pair_panel_fold_kernel")]] [[kernel]] decltype(pair_compute<shader_panel_fold>) pair_compute<shader_panel_fold>;
template [[host_name("pair_depth_push_kernel")]] [[kernel]] decltype(pair_compute<shader_depth_push>) pair_compute<shader_depth_push>;
template [[host_name("pair_bokeh_dissolve_kernel")]] [[kernel]] decltype(pair_compute<shader_bokeh_dissolve>) pair_compute<shader_bokeh_dissolve>;
template [[host_name("pair_flow_morph_kernel")]] [[kernel]] decltype(pair_compute<shader_flow_morph>) pair_compute<shader_flow_morph>;
