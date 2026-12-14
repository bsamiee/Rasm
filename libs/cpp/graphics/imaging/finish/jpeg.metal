#include "graphics/imaging/finish/dither.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint jpeg_order = 3U;
constexpr constant uint jpeg_side = 1U << jpeg_order;
constexpr constant uint jpeg_block_samples = jpeg_side * jpeg_side;
constexpr constant uint jpeg_samples = 4U * 2U * jpeg_block_samples;
constexpr constant uint jpeg_coded_samples = jpeg_samples + 2U * jpeg_block_samples;

constant uchar jpeg_quantization[2][jpeg_side][jpeg_side] = {
    {
        {16, 11, 10, 16, 24, 40, 51, 61},
        {12, 12, 14, 19, 26, 58, 60, 55},
        {14, 13, 16, 24, 40, 57, 69, 56},
        {14, 17, 22, 29, 51, 87, 80, 62},
        {18, 22, 37, 56, 68, 109, 103, 77},
        {24, 35, 55, 64, 81, 104, 113, 92},
        {49, 64, 78, 87, 103, 121, 120, 101},
        {72, 92, 95, 98, 112, 100, 103, 99},
    },
    {
        {17, 18, 24, 47, 99, 99, 99, 99},
        {18, 21, 26, 66, 99, 99, 99, 99},
        {24, 26, 56, 99, 99, 99, 99, 99},
        {47, 66, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99},
        {99, 99, 99, 99, 99, 99, 99, 99},
    },
};

constant float jpeg_basis[jpeg_side][jpeg_side] = {
    {0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F, 0.353553385F},
    {0.490392625F, 0.415734798F, 0.277785122F, 0.0975451618F, -0.0975451618F, -0.277785122F, -0.415734798F, -0.490392625F},
    {0.461939752F, 0.191341713F, -0.191341713F, -0.461939752F, -0.461939752F, -0.191341713F, 0.191341713F, 0.461939752F},
    {0.415734798F, -0.0975451618F, -0.490392625F, -0.277785122F, 0.277785122F, 0.490392625F, 0.0975451618F, -0.415734798F},
    {0.353553385F, -0.353553385F, -0.353553385F, 0.353553385F, 0.353553385F, -0.353553385F, -0.353553385F, 0.353553385F},
    {0.277785122F, -0.490392625F, 0.0975451618F, 0.415734798F, -0.415734798F, -0.0975451618F, 0.490392625F, -0.277785122F},
    {0.191341713F, -0.461939752F, 0.461939752F, -0.191341713F, -0.191341713F, 0.461939752F, -0.461939752F, 0.191341713F},
    {0.0975451618F, -0.277785122F, 0.415734798F, -0.490392625F, 0.490392625F, -0.415734798F, 0.277785122F, -0.0975451618F},
};

constant uint4 jpeg_layouts[jpeg_color_code_ycck + 1] = {
    uint4(0U, 0U, 1U, 1U),
    uint4(0U, 0U, 3U, 1U),
    uint4(1U, 0U, 3U, 1U),
    uint4(1U, 1U, 3U, 1U),
    uint4(2U, 0U, 3U, 1U),
    uint4(2U, 1U, 3U, 1U),
    uint4(0U, 0U, 3U, 0U),
    uint4(0U, 0U, 4U, 0U),
    uint4(0U, 0U, 4U, 1U),
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RESAMPLING]

inline auto resize_center(const uint2 index, const float2 ratio) -> float2 { return (float2(index) + 0.5F) * ratio - 0.5F; }

inline auto resize_taps(const float2 center, const float2 reach) -> int4 {
    const int2 first = int2(metal::ceil(center - reach));
    return int4(first, metal::max(first, int2(metal::floor(center + reach))));
}

template <typename T, typename Step>
inline auto window_fold(const T initial, const int4 window, const Step& step) -> T {
    const auto fold = [&](const auto& self, const T state, const int2 at) -> T {
        const int2 next = metal::select(at + int2(1, 0), int2(window.x, at.y + 1), bool2(at.x == window.z));
        return metal::all(at <= window.zw) ? self(self, step(state, at), next) : state;
    };
    return fold(fold, initial, window.xy);
}

[[gnu::always_inline]] inline auto box_texel(const metal::texture2d<float, metal::access::read> input, const float2 ratio, const uint2 at) -> float4 {
    const float2 scale = metal::max(ratio, 1.0F);
    const float2 center = resize_center(at, ratio);
    const int4 taps = resize_taps(center, 0.5F * scale);
    const int4 window = taps + int4(metal::abs(center.xyxy - float4(taps)) / scale.xyxy > 0.5F) * int4(1, 1, -1, -1);
    const int2 span = metal::max(window.zw - window.xy + 1, 0);
    const float4 sum = window_fold(float4(0.0F), window, [&](const float4 total, const int2 tap) {
        const float4 stored = clamped(input, tap);
        const float coverage = metal::select(stored.a, 1.0F, stored.a > 0.0F && stored.a < 1.0F);
        return total + float4(metal::select(float3(0.0F), stored.rgb * coverage, bool3(coverage != 0.0F)), stored.a);
    });
    return float4(metal::select(float3(0.0F), sum.rgb / sum.a, bool3(sum.a != 0.0F)), sum.a / float(metal::max(span.x * span.y, 1)));
}

// --- [JPEG]

inline auto jpeg_shift(const uint4 layout, const uint component) -> uint2 { return metal::select(layout.xy, uint2(0U), bool2(component == 0U)); }

inline auto jpeg_ycbcr(const float3 rgb) -> float3 {
    return float3(0.299F * rgb.r + 0.587F * rgb.g + 0.114F * rgb.b, 128.0F - 0.168736F * rgb.r - 0.331264F * rgb.g + 0.5F * rgb.b, 128.0F + 0.5F * rgb.r - 0.418688F * rgb.g - 0.081312F * rgb.b);
}

inline auto jpeg_rgb(const float3 ycbcr) -> float3 {
    const float2 chroma = ycbcr.yz - 128.0F;
    return metal::rint(float3(ycbcr.x + 1.402F * chroma.y, ycbcr.x - 0.3441363F * chroma.x - 0.7141363F * chroma.y, ycbcr.x + 1.772F * chroma.x));
}

inline auto jpeg_cmyk(const float3 rgb) -> float4 {
    const float3 inverse = 255.0F - rgb;
    const float key = metal::min3(inverse.r, inverse.g, inverse.b);
    const float3 ink = metal::select((inverse - key) * (1.0F / (255.0F - key)), float3(0.0F), bool3(key >= 255.0F));
    return float4(255.0F - ink * 255.0F, 255.0F - key);
}

inline auto jpeg_encoded(const uint4 layout, const float3 straight) -> float4 {
    const float3 rgb = metal::floor(metal::clamp(straight, 0.0F, 1.0F) * 255.0F + 0.5F);
    const float4 ink = layout.z == 4U ? jpeg_cmyk(rgb) : float4(rgb, 0.0F);
    const float3 light = metal::select(rgb, 255.0F - ink.rgb, bool3(layout.z == 4U));
    return float4(layout.w != 0U ? jpeg_ycbcr(light) : ink.rgb, ink.a);
}

inline auto jpeg_decoded(const uint4 layout, const float4 samples) -> float3 {
    const float3 light = layout.w == 1U && layout.z > 1U ? jpeg_rgb(samples.xyz) : samples.rgb;
    const float3 shown = layout.z == 4U ? metal::select(light, 255.0F - light, bool3(layout.w)) * samples.a / 255.0F : light;
    return metal::clamp(metal::round(shown), 0.0F, 255.0F);
}

inline auto jpeg_held(const uint4 layout, const uint component, const uint2 pixel) -> uint {
    const uint2 at = pixel >> jpeg_shift(layout, component);
    const uint block = metal::min(component, 1U) * ((1U << (layout.x + layout.y)) + component - 1U) + ((at.y >> jpeg_order) << layout.x) + (at.x >> jpeg_order);
    return block * jpeg_block_samples + at.y % jpeg_side * jpeg_side + at.x % jpeg_side;
}

template <uint Axis, bool Forward>
inline auto jpeg_transform(const threadgroup float (&source)[jpeg_coded_samples], const uint item) -> float {
    const uint coord = item / Axis % jpeg_side;
    const uint first = item - coord * Axis;
    return [&](const auto... tap) { return (... + ((Forward ? jpeg_basis[coord][tap] : jpeg_basis[tap][coord]) * source[first + tap * Axis])); }(0U, 1U, 2U, 3U, 4U, 5U, 6U, 7U);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void jpeg(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant Jpeg_parameters& parameters [[buffer(0)]],
    constant rasm_metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float4 pixels[jpeg_samples];
    threadgroup float planes[jpeg_coded_samples];
    threadgroup float spectra[jpeg_coded_samples];
    const uint2 position = grid_position(within, origin);
    const uint2 group = position - local;
    const uint2 frame = uint2(output.get_width(), output.get_height());
    const uint2 coded = metal::select(frame, uint2(parameters.width, parameters.height), bool2(parameters.has_coded));
    const uint generations = uint(metal::max(parameters.generations, 0));
    const bool unchanged = generations == 0U && metal::all(coded == frame);
    const uint4 layout = jpeg_layouts[parameters.color];
    const uint2 order = jpeg_order + layout.xy;
    const uint luma_blocks = 1U << (layout.x + layout.y);
    const uint items = (luma_blocks + layout.z - 1U) * jpeg_block_samples;
    const int scale = metal::select(200 - 2 * parameters.quality, 5000 / metal::max(parameters.quality, 1), parameters.quality < 50);
    const float2 narrow = float2(uint2(input.get_width(), input.get_height())) / float2(coded);
    const float2 widen = float2(coded) / float2(frame);
    const float2 reach = metal::max(widen, 1.0F);
    const float2 support = metal::select(reach, float2(0.0F), coded == frame);
    const float2 center = resize_center(position, widen);
    const int4 taps = resize_taps(center, support);
    const int2 low = resize_taps(resize_center(group, widen), support).xy;
    const int2 high = resize_taps(resize_center(group + size - 1U, widen), support).zw;
    const int4 blocks = metal::clamp(int4(low, high), 0, int2(coded).xyxy - 1) >> int4(order.xyxy);
    const uint lanes = size.x * size.y;
    const uint lane = local.y * size.x + local.x;
    const auto component_at = [&](const uint item) { return metal::max(item / jpeg_block_samples + 1U, luma_blocks) - luma_blocks; };
    const auto pixel_at = [&](const uint at) { return uint2(metal::extract_bits(at, 0U, order.x), at >> order.x); };
    const auto pass = [&](const uint count, const auto& effect) {
        each(lane, count, lanes, effect);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    };
    const auto generation = [&](const uint2 inside, const uint index) {
        pass(items, [&](const uint item) {
            const uint component = component_at(item);
            const uint block = item / jpeg_block_samples * uint(component == 0U);
            const uint2 shift = jpeg_shift(layout, component);
            const uint2 corner = ((uint2(metal::extract_bits(block, 0U, layout.x), block >> layout.x) << jpeg_order) + uint2(item % jpeg_side, item / jpeg_side % jpeg_side)) << shift;
            const float sum = window_fold(0.0F, int4(int2(0), (int2(1) << int2(shift)) - 1), [&](const float total, const int2 tap) {
                const uint2 pixel = metal::min(corner + uint2(tap), inside - 1U);
                const uint at = (pixel.y << order.x) + pixel.x;
                return total + (component == 3U ? spectra[at] : pixels[at][component]);
            });
            planes[item] = metal::ldexp(sum, -int(shift.x + shift.y)) - 128.0F;
        });
        pass(items, [&](const uint item) { spectra[item] = jpeg_transform<1U, true>(planes, item); });
        pass(items, [&](const uint item) {
            const uint table = layout.w & uint(layout.z == 3U && component_at(item) > 0U);
            const int coefficient = jpeg_quantization[table][item / jpeg_side % jpeg_side][item % jpeg_side];
            const float step = float(metal::clamp((coefficient * scale + 50) / 100, 1, 255));
            planes[item] = metal::rint(jpeg_transform<jpeg_side, true>(spectra, item) / step) * step;
        });
        pass(items, [&](const uint item) { spectra[item] = jpeg_transform<jpeg_side, false>(planes, item); });
        pass(items, [&](const uint item) { planes[item] = metal::clamp(jpeg_transform<1U, false>(spectra, item) + 128.0F, 0.0F, 255.0F); });
        pass(inside.y << order.x, [&](const uint at) {
            const uint2 pixel = pixel_at(at);
            const auto held = [&](const uint component) { return planes[jpeg_held(layout, metal::min(component, layout.z - 1U), pixel)]; };
            const float3 decoded = jpeg_decoded(layout, float4(held(0U), held(1U), held(2U), held(3U))) / 255.0F;
            const float4 next = index + 1U == generations ? float4(decoded, 0.0F) : jpeg_encoded(layout, decoded);
            pixels[at].xyz = next.xyz;
            spectra[at] = next.w;
        });
    };
    const float4 sum = window_fold(float4(0.0F), metal::select(blocks, int4(0, 0, -1, -1), bool4(unchanged)), [&](const float4 gathered, const int2 block) {
        const uint2 corner = uint2(block) << order;
        const uint2 inside = metal::min(uint2(1U) << order, coded - corner);
        const uint2 end = corner + inside;
        pass(inside.y << order.x, [&](const uint at) {
            const float4 texel = box_texel(input, narrow, corner + pixel_at(at));
            const float4 first = generations > 0U ? jpeg_encoded(layout, texel.rgb) : texel;
            pixels[at] = float4(first.xyz, texel.a);
            spectra[at] = first.w;
        });
        each(0U, generations, 1U, [&](const uint index) { generation(inside, index); });
        const int2 first_tap = metal::select(metal::max(taps.xy, int2(corner)), taps.xy, corner == 0U);
        const int2 last_tap = metal::select(metal::min(taps.zw, int2(end) - 1), taps.zw, end == coded);
        const float4 next = window_fold(gathered, int4(first_tap, last_tap), [&](const float4 total, const int2 tap) {
            const uint2 at = uint2(metal::clamp(tap, 0, int2(coded) - 1)) - corner;
            const float4 texel = pixels[(at.y << order.x) + at.x];
            const float2 weights = metal::max(1.0F - metal::abs((center - float2(tap)) / reach), 0.0F);
            const float weight = weights.x * weights.y;
            return total + metal::select(float4(0.0F), weight * texel.a * float4(texel.rgb, 1.0F), bool4(weight > 0.0F && texel.a != 0.0F));
        });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        return next;
    });
    const float4 source = input.read(position);
    const float3 color = metal::select(float3(0.0F), sum.rgb / sum.a, bool3(sum.a != 0.0F));
    output.write(metal::select(premultiply_translucent(float4(color, source.a)), source, bool4(unchanged || source.a == 0.0F)), position);
}
