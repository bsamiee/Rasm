#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/finishing.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Gain_channels : uint { rgb, luminance };

enum class Relief_map : uint { height, normal };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler finishing_uv(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GAIN_MAP]

template <Gain_channels Channels>
static inline auto gain_encoded(const float4 standard, const float4 alternate, const shader_gain_map map) -> float4 {
    const auto exposure = [](const float4 color, const float3 offset) {
        const float3 rgb = unpremultiply(color).rgb;
        return metal::log2(metal::max((Channels == Gain_channels::luminance ? float3(rec709_luma(rgb)) : rgb) + offset, FLT_MIN));
    };
    const float3 log_gain = exposure(alternate, map.alternate_offset) - exposure(standard, map.standard_offset);
    return float4(metal::powr(metal::saturate((log_gain - map.minimum) / metal::max(map.maximum - map.minimum, FLT_MIN)), map.gamma), 1.0F);
}

template <Gain_channels Channels>
struct Gain_applied {
    shader_gain_map record;

    auto operator()(const Site at, const metal::texture2d<half> image) const -> half4 {
        const auto boosted = [&] {
            const float3 sample = float3(image.sample(finishing_uv, at.uv()).rgb);
            const float3 gain = Channels == Gain_channels::luminance ? float3(sample.r) : sample;
            const float3 log_gain = metal::mix(record.minimum, record.maximum, metal::powr(metal::saturate(gain), 1.0F / record.gamma));
            const float4 standard = at.linear(at.color);
            const float3 offset = metal::mix(record.standard_offset, record.alternate_offset, record.weight);
            const float3 adjusted = (unpremultiply(standard).rgb + record.standard_offset) * metal::exp2(record.weight * log_gain) - offset;
            return at.shown(float4(adjusted * standard.a, standard.a));
        };
        return record.weight > 0.0F ? boosted() : at.color;
    }
};

// --- [LIGHT_LEAK]

struct Light_leak {
    shader_light_leak record;

    auto operator()(const Site at) const -> half4 {
        const float aspect = at.extent().x / at.extent().y;
        const float2 turn = bearing(record.angle);
        const float2 point = ((at.uv() - 0.5F) * float2(aspect, 1.0F)) * rotation(turn);
        const float2 support = metal::abs(turn) * float2(aspect, 1.0F) * 0.5F;
        const float from_edge = (point.x + support.x + support.y) / metal::max(2.0F * (support.x + support.y), FLT_MIN);
        const auto lobe = [&](const uint index) {
            const float3 style = unit_draws(pcg(uint3(record.seed, index, 0U)));
            const float drift = 0.2F * metal::fast::sin(record.time * metal::mix(0.2F, 0.6F, style.z) + style.x * math_tau);
            const float2 delta(from_edge * metal::mix(3.0F, 9.0F, style.y), (point.y - (style.x - 0.5F) - drift) * metal::mix(0.8F, 3.0F, style.z));
            return metal::fast::exp(-metal::length_squared(delta)) * metal::mix(0.25F, 0.75F, style.x);
        };
        const float exposure = metal::max(0.0F, lobe(0U) + lobe(1U) + lobe(2U)) * record.exposure;
        return half4(half3(float3(at.color.rgb) + float3(at.colors[0].rgb) * (exposure * float(at.color.a))), at.color.a);
    }
};

// --- [DEBAND]

struct Deband {
    shader_deband record;

    auto operator()(const Layer_site at) const -> half4 {
        const Site site = at;
        const float4 center = float4(at.clamped(site.position));
        const float3 base = unpremultiply(center).rgb;
        const int2 pixel = int2(metal::floor(site.position / site.pixel));
        const auto probe = [&](const uint index) {
            const float2 draw = unit_draws(int4(pixel, int(index), 0), 0U).xy;
            const float2 offset = metal::mix(0.5F, 1.0F, draw.y) * record.radius * bearing(0.5F * M_PI_F * (float(index) + draw.x));
            const float4 neighbor = float4(at.clamped(site.position + offset));
            const float3 light = unpremultiply(neighbor).rgb;
            const float3 difference = metal::abs(light - base);
            const bool compatible = metal::abs(neighbor.a - center.a) <= 1e-4F && metal::max3(difference.r, difference.g, difference.b) <= record.threshold;
            return float4(light, float(compatible));
        };
        const float4 sum = probe(0U) + probe(1U) + probe(2U) + probe(3U);
        const float3 averaged = record.radius > 0.0F && sum.w == 4.0F ? 0.25F * sum.rgb : base;
        const float grain = float(dither_8bit_offset(float2(pixel))) * record.dither;
        const float3 perturbed = metal::clamp(averaged + grain, metal::min(averaged, 0.0F), metal::max(averaged, 1.0F));
        return half4(float4(perturbed * center.a, center.a));
    }
};

// --- [EDGE_ANTIALIAS]

struct Edge_antialias {
    shader_edge_antialias record;

    template <typename Protection>
    [[gnu::always_inline]] auto smoothed(const Layer_site at, const Protection protection) const -> half4 {
        const Site site = at;
        const bool encoded = transferred(site.encoding);
        const auto tap = [&](const float2 point) { return float4(at.clamped(point)); };
        const auto signals = [&](const float4 color) {
            const float3 rgb = unpremultiply(color).rgb;
            return float2(rec709_luma(encoded ? rgb : srgb_encoded(rgb)) * color.a, color.a);
        };
        const float2 point = site.position;
        const float4 center = tap(point);
        const float2 middle = signals(center);
        const float2 x(site.pixel, 0.0F);
        const float2 y = x.yx;
        const float4 neighbors[4] = {tap(point - x), tap(point + x), tap(point - y), tap(point + y)};
        const metal::float2x4 around = metal::transpose(metal::float4x2(signals(neighbors[0]), signals(neighbors[1]), signals(neighbors[2]), signals(neighbors[3])));
        const float4 luminance = metal::abs(around[0] - middle.x);
        const float4 opacity = metal::abs(around[1] - middle.y);
        const auto peak = [](const float4 value) { return metal::max(metal::max(value.x, value.y), metal::max(value.z, value.w)); };
        const bool alpha = peak(opacity) > peak(luminance);
        const float4 contrast = alpha ? opacity : luminance;
        const float mid = alpha ? middle.y : middle.x;
        const auto level = [&](const float4 color) { return alpha ? color.a : signals(color).x; };
        const bool horizontal = metal::max(contrast.x, contrast.y) > metal::max(contrast.z, contrast.w);
        const float2 axis = horizontal ? x : y;
        const float2 pair = horizontal ? contrast.xy : contrast.zw;
        const bool before = pair.x > pair.y;
        const float2 across = before ? -axis : axis;
        const float2 along = axis.yx;
        const float normal_contrast = metal::max(pair.x, pair.y);
        const float exposed = normal_contrast > record.threshold ? 1.0F - metal::saturate(protection(point)) : 0.0F;
        const auto blend = [&] {
            const float4 neighbor = horizontal ? (before ? neighbors[0] : neighbors[1]) : (before ? neighbors[2] : neighbors[3]);
            const float other = level(neighbor);
            const float midpoint = 0.5F * (mid + other);
            const float polarity = metal::sign(mid - other);
            const auto trace = [&](const auto& self, const float2 direction, const uint step) -> float2 {
                const float2 sample = point + float(step) * direction;
                const float2 border(level(tap(sample)), level(tap(sample + across)));
                const bool end = (border.x - border.y) * polarity < 0.5F * normal_contrast;
                return end                     ? float2(float(step), float((border.x + border.y) * 0.5F - midpoint > 0.0F))
                       : step < record.search ? self(self, direction, step + 1U)
                                              : float2(float(step), -1.0F);
            };
            const float2 left = trace(trace, -along, 1U);
            const float2 right = trace(trace, along, 1U);
            const float2 nearest = left.x < right.x ? left : right;
            const float coverage = metal::saturate(0.5F - nearest.x / (left.x + right.x));
            const bool crosses = nearest.y >= 0.0F && (nearest.y > 0.0F) != (mid > midpoint);
            const float mask = metal::min(exposed, 1.0F - metal::saturate(protection(point + across)));
            return half4(metal::mix(center, neighbor, coverage * float(crosses) * mask));
        };
        return exposed > 0.0F ? blend() : half4(center);
    }

    auto operator()(const Layer_site at) const -> half4 {
        return smoothed(at, [](const float2) { return 0.0F; });
    }

    auto operator()(const Layer_site at, const metal::texture2d<half> image) const -> half4 {
        return smoothed(at, [&](const float2 point) { return float(image.sample(finishing_uv, (point - at.site.bounds.xy) / at.site.extent()).r); });
    }
};

// --- [LINE_ENGRAVING]

template <Relief_map Map = Relief_map::height>
struct Line_engraving {
    shader_engraving record;

    auto engraved(const Site at, const float2 relief) const -> half4 {
        const float shade = 1.0F - metal::saturate(straight_luma(float4(at.color)));
        const auto family = [&](const float angle, const float density) {
            const float phase = metal::dot(bearing(angle), at.position - at.bounds.xy + relief * record.bend) / record.spacing;
            const float distance = metal::abs(metal::fract(phase + 0.5F) - 0.5F) * record.spacing;
            const float coverage = field_stroke(distance, density * record.spacing, at.pixel);
            return metal::mix(coverage, density, metal::smoothstep(0.25F, 1.0F, at.pixel / record.spacing));
        };
        const float first = family(record.angles.x, metal::smoothstep(0.0F, 0.92F, shade) * 0.85F);
        const float second = family(record.angles.y, metal::smoothstep(0.4F, 1.0F, shade) * 0.75F);
        return half4(metal::mix(float4(at.colors[1]), float4(at.colors[0]), 1.0F - (1.0F - first) * (1.0F - second)) * float(at.color.a));
    }

    auto operator()(const Site at) const -> half4 { return engraved(at, float2(0.0F)); }

    auto operator()(const Site at, const metal::texture2d<half> image) const -> half4 {
        const auto sampled = [&](const float2 point) { return float2(image.sample(finishing_uv, (point - at.bounds.xy) / at.extent()).rg); };
        return engraved(at,
            Map == Relief_map::normal ? sampled(at.position) * 2.0F - 1.0F : 0.5F * central_difference([&](const float2 point) { return sampled(point).r; }, at.position, at.pixel));
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

template <Gain_channels Channels>
[[kernel]] void encode_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> standard [[texture(1)]],
    metal::texture2d<float, metal::access::read> alternate [[texture(2)]],
    constant shader_gain_map& map [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(gain_encoded<Channels>(standard.read(id), alternate.read(id), map), id);
}

template [[host_name("encode_gain_rgb")]] [[kernel]] decltype(encode_gain<Gain_channels::rgb>) encode_gain<Gain_channels::rgb>;
template [[host_name("encode_gain_luminance")]] [[kernel]] decltype(encode_gain<Gain_channels::luminance>) encode_gain<Gain_channels::luminance>;

// --- [VIEWS]

template [[host_name("gain_map_rgb")]] [[stitchable]] decltype(imaged_color_effect<Gain_applied<Gain_channels::rgb>>) imaged_color_effect<Gain_applied<Gain_channels::rgb>>;
template [[host_name("gain_map_luminance")]] [[stitchable]] decltype(imaged_color_effect<Gain_applied<Gain_channels::luminance>>) imaged_color_effect<Gain_applied<Gain_channels::luminance>>;
template [[host_name("light_leak")]] [[stitchable]] decltype(color_effect<Light_leak>) color_effect<Light_leak>;
template [[host_name("deband")]] [[stitchable]] decltype(layer_effect<Deband>) layer_effect<Deband>;
template [[host_name("edge_antialias")]] [[stitchable]] decltype(layer_effect<Edge_antialias>) layer_effect<Edge_antialias>;
template [[host_name("protected_edge_antialias")]] [[stitchable]] decltype(imaged_layer_effect<Edge_antialias>) imaged_layer_effect<Edge_antialias>;
template [[host_name("line_engraving")]] [[stitchable]] decltype(color_effect<Line_engraving<>>) color_effect<Line_engraving<>>;
template [[host_name("height_line_engraving")]] [[stitchable]] decltype(imaged_color_effect<Line_engraving<>>) imaged_color_effect<Line_engraving<>>;
template [[host_name("normal_line_engraving")]] [[stitchable]] decltype(imaged_color_effect<Line_engraving<Relief_map::normal>>) imaged_color_effect<Line_engraving<Relief_map::normal>>;

// --- [TEXTURES]

template [[host_name("image_gain_map_rgb")]] [[kernel]] decltype(imaged_effect<Gain_applied<Gain_channels::rgb>>) imaged_effect<Gain_applied<Gain_channels::rgb>>;
template [[host_name("image_gain_map_luminance")]] [[kernel]] decltype(imaged_effect<Gain_applied<Gain_channels::luminance>>) imaged_effect<Gain_applied<Gain_channels::luminance>>;
template [[host_name("image_light_leak")]] [[kernel]] decltype(image_effect<Light_leak>) image_effect<Light_leak>;
template [[host_name("image_deband")]] [[kernel]] decltype(image_effect<Deband>) image_effect<Deband>;
template [[host_name("image_edge_antialias")]] [[kernel]] decltype(image_effect<Edge_antialias>) image_effect<Edge_antialias>;
template [[host_name("image_protected_edge_antialias")]] [[kernel]] decltype(imaged_effect<Edge_antialias>) imaged_effect<Edge_antialias>;
template [[host_name("image_line_engraving")]] [[kernel]] decltype(image_effect<Line_engraving<>>) image_effect<Line_engraving<>>;
template [[host_name("image_height_line_engraving")]] [[kernel]] decltype(imaged_effect<Line_engraving<>>) imaged_effect<Line_engraving<>>;
template [[host_name("image_normal_line_engraving")]] [[kernel]] decltype(imaged_effect<Line_engraving<Relief_map::normal>>) imaged_effect<Line_engraving<Relief_map::normal>>;
