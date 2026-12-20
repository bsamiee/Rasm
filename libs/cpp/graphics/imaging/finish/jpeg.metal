#include "graphics/imaging/finish/jpeg.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/color.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint4 jpeg_widest = jpeg_layout(jpeg_color_code_ratio410);
constexpr constant uint jpeg_samples = jpeg_block_samples << (jpeg_widest.x + jpeg_widest.y);
constexpr constant uint jpeg_coded_samples = jpeg_samples + 2U * jpeg_block_samples;

// --- [MODELS] --------------------------------------------------------------------------

struct Resampling_footprint {
    float2 ratio;

    auto center(const uint2 index) const -> float2 { return metal::fma(float2(index) + 0.5F, ratio, float2(-0.5F)); }

    auto diameter() const -> float2 { return metal::max(ratio, 1.0F); }

    auto reach() const -> float2 { return 0.5F * (diameter() + 1.0F); }

    auto taps(const uint2 first, const uint2 last) const -> int4 {
        const float2 support = reach();
        return int4(int2(metal::floor(center(first) - support)) + 1, int2(metal::ceil(center(last) + support)) - 1);
    }

    auto weight(const float2 origin, const int2 tap) const -> float {
        const float2 area = metal::saturate(reach() - metal::abs(float2(tap) - origin));
        return area.x * area.y;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T, typename Step>
inline auto window_fold(const T initial, const int4 window, const Step& step) -> T {
    const uint2 span = uint2(metal::max(window.zw - window.xy + 1, 0));
    return fold_grid(span, initial, [&](const uint2 at, const T held) { return step(held, window.xy + int2(at)); });
}

static inline auto resized_texel(const metal::texture2d<float, metal::access::read> input, const Resampling_footprint footprint, const uint2 at) -> float4 {
    const float2 center = footprint.center(at);
    const float4 sum = window_fold(float4(0.0F), footprint.taps(at, at), [&](const float4 total, const int2 tap) {
        const float4 color = clamped(input, tap);
        const float coverage = metal::saturate(color.a);
        const float weight = footprint.weight(center, tap);
        return coverage > 0.0F ? total + weight * float4(color.rgb * (coverage / translucency(color.a)), coverage) : total;
    });
    const float2 area = footprint.diameter();
    return float4(unpremultiply(sum).rgb, sum.a / (area.x * area.y));
}

// --- [JPEG]

inline auto jpeg_held(const uint4 layout, const uint component, const uint2 pixel) -> uint {
    const uint2 at = pixel >> jpeg_shift(layout, component);
    const uint block = metal::min(component, 1U) * ((1U << (layout.x + layout.y)) + component - 1U) + ((at.y >> jpeg_order) << layout.x) + (at.x >> jpeg_order);
    return block * jpeg_block_samples + at.y % jpeg_side * jpeg_side + at.x % jpeg_side;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void jpeg(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Jpeg_parameters& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 pixels[jpeg_samples];
    threadgroup float planes[jpeg_coded_samples];
    threadgroup float spectra[jpeg_coded_samples];
    threadgroup metal::atomic_uint coverage_sum[4];
    const uint2 position = grid_position(origin);
    const uint2 group = position - local;
    const uint2 frame = texture_extent(output);
    const uint2 coded = metal::select(frame, uint2(parameters.width, parameters.height), bool2(parameters.has_coded));
    const uint generations = uint(metal::max(parameters.generations, 0));
    const uint2 input_size = texture_extent(input);
    const bool unchanged = generations == 0U && metal::all(coded == frame && input_size == frame);
    const uint4 layout = jpeg_layout(parameters.color);
    const uint2 order = jpeg_order + layout.xy;
    const uint luma_blocks = 1U << (layout.x + layout.y);
    const uint items = (luma_blocks + layout.z - 1U) * jpeg_block_samples;
    const int quality_scale = jpeg_quality_scale(parameters.quality);
    const Resampling_footprint narrow{float2(input_size) / float2(coded)};
    const Resampling_footprint widen{float2(coded) / float2(frame)};
    const float2 center = widen.center(position);
    const int4 taps = widen.taps(position, position);
    const int4 blocks = metal::clamp(widen.taps(group, metal::min(group + size, frame) - 1U), 0, int2(coded).xyxy - 1) >> int4(order.xyxy);
    const uint lanes = size.x * size.y;
    const uint lane = local.y * size.x + local.x;
    const auto component_at = [&](const uint item) { return metal::max(item / jpeg_block_samples + 1U, luma_blocks) - luma_blocks; };
    const auto pass = [&](const uint count, const auto& effect) {
        each(lane, count, lanes, effect);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    };
    constexpr metal::make_integer_sequence<uint, jpeg_side> taps_axis{};
    const auto plane = [&](const uint at) { return planes[at]; };
    const auto spectrum = [&](const uint at) { return spectra[at]; };
    const auto generation = [&](const uint2 inside, const uint index) {
        pass(items, [&](const uint item) {
            const uint component = component_at(item);
            const uint block = item / jpeg_block_samples * uint(component == 0U);
            const uint2 shift = jpeg_shift(layout, component);
            const uint2 corner = ((uint2(metal::extract_bits(block, 0U, layout.x), block >> layout.x) << jpeg_order) + uint2(item % jpeg_side, item / jpeg_side % jpeg_side)) << shift;
            const float sum = fold_grid(uint2(1U) << shift, 0.0F, [&](const uint2 tap, const float total) {
                const uint2 pixel = metal::min(corner + tap, inside - 1U);
                const uint at = pixel.y * inside.x + pixel.x;
                return total + (component == 3U ? spectra[at] : pixels[at][component]);
            });
            planes[item] = metal::ldexp(sum, -int(shift.x + shift.y)) - jpeg_level;
        });
        pass(items, [&](const uint item) { spectra[item] = jpeg_transform<1U, true>(item, plane, taps_axis); });
        pass(items, [&](const uint item) {
            const uint component = component_at(item);
            const uint table = layout.w & uint(component == 1U || component == 2U);
            const float step = jpeg_step(quality_scale, table, item % jpeg_block_samples);
            planes[item] = metal::rint(jpeg_transform<jpeg_side, true>(item, spectrum, taps_axis) / step) * step;
        });
        pass(items, [&](const uint item) { spectra[item] = jpeg_transform<jpeg_side, false>(item, plane, taps_axis); });
        pass(items, [&](const uint item) { planes[item] = metal::clamp(jpeg_transform<1U, false>(item, spectrum, taps_axis) + jpeg_level, 0.0F, jpeg_code); });
        pass(inside.x * inside.y, [&](const uint at) {
            const uint2 pixel(at % inside.x, at / inside.x);
            const auto held = [&](const uint component) { return planes[jpeg_held(layout, metal::min(component, layout.z - 1U), pixel)]; };
            const float3 decoded = jpeg_decoded(layout, float4(held(0U), held(1U), held(2U), held(3U))) / jpeg_code;
            const float4 next = index + 1U == generations ? float4(decoded, 0.0F) : jpeg_encoded(layout, decoded);
            pixels[at].xyz = next.xyz;
            spectra[at] = next.w;
        });
    };
    const float4 sum = window_fold(float4(0.0F), metal::select(blocks, int4(0, 0, -1, -1), bool4(unchanged)), [&](const float4 gathered, const int2 block) {
        const uint2 corner = uint2(block) << order;
        const uint2 inside = metal::min(uint2(1U) << order, coded - corner);
        const uint2 end = corner + inside;
        const uint count = inside.x * inside.y;
        const auto load = [&](const uint at) {
            const uint2 pixel = corner + uint2(at % inside.x, at / inside.x);
            return metal::all(input_size == coded) ? unpremultiply_translucent(input.read(pixel)) : resized_texel(input, narrow, pixel);
        };
        if (generations > 0U) {
            constexpr float units = float(~0U / jpeg_samples);
            pass(4U, [&](const uint channel) { metal::atomic_store_explicit(&coverage_sum[channel], 0U, metal::memory_order_relaxed); });
            const uint4 partial = fold(lane, count, lanes, uint4(0U), [&](const uint at, const uint4 total) {
                const float4 pixel = load(at);
                pixels[at] = pixel;
                return total + uint4(metal::rint(float4(metal::saturate(pixel.rgb), 1.0F) * (metal::saturate(pixel.a) * units)));
            });
            const uint4 subtotal = metal::simd_sum(partial);
            each(0U, metal::simd_is_first() ? 4U : 0U, 1U, [&](const uint channel) { metal::atomic_fetch_add_explicit(&coverage_sum[channel], subtotal[channel], metal::memory_order_relaxed); });
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
            const auto covered = [&](const auto... channel) { return float4(float(metal::atomic_load_explicit(&coverage_sum[channel], metal::memory_order_relaxed))...); };
            const float3 matte = unpremultiply(covered(0U, 1U, 2U, 3U)).rgb;
            pass(count, [&](const uint at) {
                const float4 color = pixels[at];
                const float4 encoded = jpeg_encoded(layout, color.a > 0.0F ? color.rgb : matte);
                pixels[at].xyz = encoded.xyz;
                spectra[at] = encoded.w;
            });
            each(0U, generations, 1U, [&](const uint index) { generation(inside, index); });
        } else {
            pass(count, [&](const uint at) { pixels[at] = load(at); });
        }
        const int2 first_tap = metal::select(metal::max(taps.xy, int2(corner)), taps.xy, corner == 0U);
        const int2 last_tap = metal::select(metal::min(taps.zw, int2(end) - 1), taps.zw, end == coded);
        const float4 next = window_fold(gathered, int4(first_tap, last_tap), [&](const float4 total, const int2 tap) {
            const uint2 at = uint2(metal::clamp(tap, 0, int2(coded) - 1)) - corner;
            const float4 texel = pixels[at.y * inside.x + at.x];
            const float share = widen.weight(center, tap) * metal::saturate(texel.a);
            return share > 0.0F ? total + share * float4(texel.rgb, 1.0F) : total;
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return next;
    });
    if (metal::all(position < frame)) {
        const auto resized = [&] { return premultiply_translucent(resized_texel(input, {float2(input_size) / float2(frame)}, position)); };
        const float4 source = metal::all(input_size == frame) ? input.read(position) : resized();
        output.write(unchanged || source.a <= 0.0F ? source : premultiply_translucent(float4(unpremultiply(sum).rgb, source.a)), position);
    }
}
