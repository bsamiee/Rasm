#include <metal_stdlib>

#include "graphics/imaging/color/dither.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "palettes.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint capacity = imaging_palette_limit;
constexpr constant float steps = 0x1p19F;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto counted(const float4 pixel) -> bool { return pixel.a > 0.0F && present(pixel); }

inline auto seen(const imaging_palette palette, const float4 color) -> float4 { return palette.perceived != 0U ? float4(rgb_to_oklab(color.rgb, palette.gamut), color.a) : color; }

inline auto stepped(const float amount) -> long { return long(metal::rint(metal::clamp(amount, -HALF_MAX, HALF_MAX) * steps)); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_palette_samples(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> quantities [[texture(1)]]) {
    const uint2 position = grid_position();
    const float2 scale = float2(texture_extent(quantities)) / float2(texture_extent(output));
    output.write(quantities.read(metal::min(uint2(shading::sample_position(position) * scale), texture_extent(quantities) - 1U)), position);
}

[[kernel]] void imaging_palette_gather(device imaging_palette_sums* const sums [[buffer(0)]],
    metal::texture2d<float, metal::access::read> samples [[texture(0)]],
    metal::texture2d<float, metal::access::read> palette [[texture(1)]],
    constant imaging_palette& record [[buffer(1)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 held[capacity];
    const imaging_palette settings = record;
    const auto entry = cached_table(held, palette, {index, size.x * size.y}, [=](const float4 color) { return seen(settings, color); });
    const uint2 position = grid_position();
    const float4 pixel = samples.read(position);
    const float3 color = seen(settings, pixel).rgb;
    const uint nearest = nearest_entry<capacity>(settings.count, [&](const uint at) { return metal::distance_squared(color, entry(at).rgb); });
    const float2 place = shading::sample_position(position) / float2(texture_extent(samples));
    const metal::array<float, uint(imaging_palette_lanes)> amounts{{pixel.r, pixel.g, pixel.b, place.x, place.y, 1.0F}};
    each(Steps<uint(imaging_palette_lanes)>(counted(pixel) ? uint(imaging_palette_lanes) : 0U), [&](const uint lane) { add_wide(sums[nearest].words[lane], stepped(pixel.a * amounts[lane])); });
}

[[kernel]] void imaging_palette_means(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> palette [[texture(1)]],
    const device imaging_palette_sums* const sums [[buffer(0)]],
    constant imaging_palette& record [[buffer(1)]]) {
    const uint2 position = grid_position();
    const device auto& own = sums[position.x].words;
    const auto amount = [&](const uint lane) { return float(wide_sum(own[lane])); };
    const float weight = amount(5U);
    const auto mean = [&](const uint lane) { return amount(lane) / weight; };
    const auto color = [&] {
        const long total = fold(Steps<capacity>(record.count), 0L, [&](const uint at, const long held) { return held + wide_sum(sums[at].words[5]); });
        return weight > 0.0F ? float4(mean(0U), mean(1U), mean(2U), weight / float(total)) : float4(palette.read(uint2(position.x, 0U)).rgb, 0.0F);
    };
    output.write(position.y == 0U ? color() : weight > 0.0F ? float4(mean(3U), mean(4U), 0.0F, weight / steps) : float4(0.0F), position);
}

[[kernel]] void imaging_palette_entries(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> palette [[texture(1)]], constant imaging_palette& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 own = palette.read(uint2(position.x, 0U));
    const uint largest = nearest_entry<capacity>(record.count, [&](const uint at) { return -palette.read(uint2(at, 0U)).a; });
    output.write(float4(own.a > 0.0F ? own.rgb : palette.read(uint2(largest, 0U)).rgb, 1.0F), position);
}

[[kernel]] void imaging_palette_labels(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> quantities [[texture(1)]],
    metal::texture2d<float, metal::access::read> palette [[texture(2)]],
    constant imaging_palette& record [[buffer(0)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 held[capacity];
    const imaging_palette settings = record;
    const auto entry = cached_table(held, palette, {index, size.x * size.y}, [=](const float4 color) { return seen(settings, color); });
    const uint2 position = grid_position();
    const float4 pixel = quantities.read(position);
    const float3 color = seen(settings, pixel).rgb;
    const auto distance = [&](const uint at) {
        const float4 center = entry(at);
        return center.a > 0.0F ? metal::distance_squared(color, center.rgb) : INFINITY;
    };
    const uint nearest = nearest_entry<capacity>(settings.count, distance);
    const bool found = counted(pixel) && metal::isfinite(distance(nearest));
    output.write(found ? float4(float(nearest), shading::sample_position(position) / float2(texture_extent(output)), 1.0F) : float4(-1.0F, 0.0F, 0.0F, 0.0F), position);
}
