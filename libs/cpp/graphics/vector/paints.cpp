#include "paints.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <numeric>
#include <ranges>
#include <span>

#include "data/outcomes/borrowed.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"

namespace graphics::vector {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Hue {
    packed_float2 way;
    float chroma;
    bool seen;

    static auto of(const packed_float4& color) -> Hue {
        constexpr auto achromatic = 0x1p-16F;
        const auto chroma = std::hypot(color.y, color.z);
        const bool seen = chroma > achromatic * color.x;
        return {.way = seen ? packed_float2{color.y / chroma, color.z / chroma} : packed_float2{1.0F, 0.0F}, .chroma = chroma, .seen = seen};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto premultiplied(const packed_float3& color, float opacity) -> packed_float4 { return {color.x * opacity, color.y * opacity, color.z * opacity, opacity}; }

auto straight(const packed_float4& color) -> packed_float4 { return color.w > 0.0F ? packed_float4{color.x / color.w, color.y / color.w, color.z / color.w, color.w} : packed_float4{}; }

auto mixed(const packed_float4& from, const packed_float4& to, float share) -> packed_float4 { return from + (share * (to - from)); }

auto each_channel(const packed_float3& color, auto curve) -> packed_float3 {
    const auto carried = [&](float value) { return std::copysign(std::invoke(curve, std::abs(value)), value); };
    return {.x = carried(color.x), .y = carried(color.y), .z = carried(color.z)};
}

auto decoded(const packed_float3& color, const shading_color_encoding& encoding) -> packed_float3 {
    return encoding.transfer == shading_color_transfer_srgb ? each_channel(color, shading_srgb_decoded) : color;
}

auto entered(const packed_float4& color, const shading_color_encoding& encoding, shading_color_mixing mixing) -> packed_float4 {
    const packed_float3 stored{.x = color.x, .y = color.y, .z = color.z};
    const auto light = [&] { return shading_transformed(shading_color_gamut_rec709.from_xyz, shading_transformed(shading_encoding_gamut(encoding).to_xyz, decoded(stored, encoding))); };
    switch (mixing) {
    case shading_color_mixing_oklab:
    case shading_color_mixing_oklch:
        return premultiplied(shading_rgb_to_oklab(encoding.primaries == shading_color_primaries_rec709 ? decoded(stored, encoding) : light()), color.w);
    case shading_color_mixing_linear:
        return premultiplied(decoded(stored, encoding), color.w);
    case shading_color_mixing_encoded:
        return premultiplied(encoding.transfer == shading_color_transfer_srgb ? stored : each_channel(stored, shading_srgb_encoded), color.w);
    }
}

auto turned(const packed_float4& from, const packed_float4& to, float low, float high) -> packed_float4 {
    constexpr auto small = 0.01F;
    const auto middle = std::midpoint(low, high);
    const auto first = straight(from);
    const auto last = straight(to);
    const auto one = Hue::of(first);
    const auto other = Hue::of(last);
    const auto& start = one.seen ? one.way : other.way;
    const auto& end = other.seen ? other.way : start;
    const auto sweep = std::atan2((start.x * end.y) - (start.y * end.x), (start.x * end.x) + (start.y * end.y));
    const auto half_span = 0.5F * (high - low);
    const auto angle = sweep * half_span;
    const bool wide = std::abs(angle) > small;
    const auto sine = std::sin(angle);
    const auto sinc = wide ? sine / angle : 1.0F - (angle * angle / 6.0F);
    const auto slope = wide ? (sine - (angle * std::cos(angle))) / (angle * angle) : angle / 3.0F;
    const packed_float2 hue{(std::cos(middle * sweep) * start.x) - (std::sin(middle * sweep) * start.y), (std::sin(middle * sweep) * start.x) + (std::cos(middle * sweep) * start.y)};
    const auto along = std::lerp(one.chroma * from.w, other.chroma * to.w, middle) * sinc;
    const auto beside = half_span * ((other.chroma * to.w) - (one.chroma * from.w)) * slope;
    return {std::lerp(first.x * from.w, last.x * to.w, middle), (along * hue.x) - (beside * hue.y), (along * hue.y) + (beside * hue.x), std::lerp(from.w, to.w, middle)};
}

auto shown(const vector_ramp_stop& from, const vector_ramp_stop& to, shading_color_mixing mixing, float smoothness, float share) -> packed_float4 {
    const auto way = std::pow(share, from.power);
    const auto smooth = [&] {
        const auto span = to.position - from.position;
        const packed_float4 even = to.color - from.color;
        const auto leaving = mixed(even, span * from.slope, smoothness);
        const auto arriving = mixed(even, span * to.slope, smoothness);
        const auto left = 1.0F - way;
        return from.color + (way * way * (3.0F - (2.0F * way)) * even) + (way * left * ((left * leaving) - (way * arriving)));
    };
    return smoothness > 0.0F ? smooth() : mixing == shading_color_mixing_oklch ? turned(from.color, to.color, way, way) : mixed(from.color, to.color, way);
}

auto mean_of(const vector_ramp_stop& from, const vector_ramp_stop& to, shading_color_mixing mixing, float smoothness) -> packed_float4 {
    constexpr std::array nodes{0.069431844F, 0.330009478F, 0.669990522F, 0.930568156F};
    constexpr std::array weights{0.173927423F, 0.326072577F, 0.326072577F, 0.173927423F};
    const auto sampled = [&] {
        return std::ranges::fold_left(
            std::views::zip_transform([&](float node, float weight) { return packed_float4{weight * shown(from, to, mixing, smoothness, node)}; }, nodes, weights), packed_float4{}, std::plus{});
    };
    const bool plain = from.power == 1.0F && smoothness <= 0.0F;
    return !plain ? sampled() : mixing == shading_color_mixing_oklch ? turned(from.color, to.color, 0.0F, 1.0F) : mixed(from.color, to.color, 0.5F);
}

auto slope_at(std::span<const vector_ramp_stop> ramp, std::size_t index) -> packed_float4 {
    const auto rise = [&](std::size_t low) {
        const auto span = ramp[low + 1U].position - ramp[low].position;
        return span > 0.0F ? packed_float4{(ramp[low + 1U].color - ramp[low].color) / span} : packed_float4{};
    };
    const auto before_span = index > 0U ? ramp[index].position - ramp[index - 1U].position : 0.0F;
    const auto after_span = index + 1U < ramp.size() ? ramp[index + 1U].position - ramp[index].position : 0.0F;
    const auto before = before_span > 0.0F ? rise(index - 1U) : packed_float4{};
    const auto after = after_span > 0.0F ? rise(index) : packed_float4{};
    const auto whole = 3.0F * (before_span + after_span);
    const auto joined = [&](float one, float other) {
        return one * other > 0.0F ? one * other * whole / (((before_span + (2.0F * after_span)) * other) + (((2.0F * before_span) + after_span) * one)) : 0.0F;
    };
    return before_span > 0.0F && after_span > 0.0F ? packed_float4{joined(before.x, after.x), joined(before.y, after.y), joined(before.z, after.z), joined(before.w, after.w)}
                                                   : packed_float4{before + after};
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto vector_ramp_write(const vector_stop* stops, std::size_t count, shading_color_encoding encoding, shading_color_mixing mixing, float smoothness, vector_ramp_stop* ramp) noexcept
    -> void {
    const auto rows = data::outcomes::borrowed(ramp, count);
    std::ranges::transform(data::outcomes::borrowed(stops, count), rows.begin(), [&](const vector_stop& stop) {
        return vector_ramp_stop{
            .color = entered(stop.color, encoding, mixing), .before = {}, .slope = {}, .position = stop.position, .power = stop.midpoint > 0.0F ? -1.0F / std::log2(stop.midpoint) : 1.0F
        };
    });
    std::ranges::for_each(std::views::indices(smoothness > 0.0F ? count : 0UZ), [&](std::size_t index) { rows[index].slope = slope_at(rows, index); });
    std::ranges::for_each(std::views::indices(count) | std::views::drop(1), [&](std::size_t index) {
        const auto& prior = rows[index - 1U];
        rows[index].before = prior.before + ((rows[index].position - prior.position) * mean_of(prior, rows[index], mixing, smoothness));
    });
}

}
