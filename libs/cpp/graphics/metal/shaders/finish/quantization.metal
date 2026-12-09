#include "metal/shaders/color/tone.h"
#include "metal/shaders/finish/dither.h"
#include "metal/shaders/shared/shader_types.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint jpeg_side = 8U;
constexpr constant uint jpeg_block_samples = jpeg_side * jpeg_side;
constexpr constant uint jpeg_samples = 4U * 2U * jpeg_block_samples;
constexpr constant uint jpeg_coded_samples = jpeg_samples + 2U * jpeg_block_samples;

constant uchar jpeg_luminance[jpeg_block_samples] = {16, 11, 10, 16, 24, 40,  51,  61, 12, 12, 14, 19, 26, 58,  60,  55, 14, 13, 16, 24, 40,  57,  69,  56,  14, 17, 22, 29, 51,  87,  80,  62,
                                                     18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92, 49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99};

constant uchar jpeg_chrominance[jpeg_block_samples] = {17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99, 24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
                                                       99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99};

// --- [MODELS] --------------------------------------------------------------------------

struct JpegLayout {
    uchar2 Sampling;
    uchar Components;
    bool Chroma;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DIFFUSION]

template <typename Quantize>
inline void diffused(metal::texture2d<float, metal::access::read_write> output,
                     const metal::texture2d<float, metal::access::read> input,
                     const device DitherParameters& dither,
                     const float strength,
                     const Quantize quantize,
                     constant StepWindow& window,
                     const uint2 local,
                     const uint2 size) {
    const uint2 extent = uint2(output.get_width(), output.get_height());
    const uint2 lanes = metal::min(size, extent);
    const uint threads = lanes.x * lanes.y;
    const uint lane = local.y * lanes.x + local.x;
    const TableTexture weights = dither.Weights;
    const int2 reach = int2(uint2(weights.get_width(), weights.get_height()));
    const uint lag = uint(reach.x);
    if (window.Start == 0U) {
        for (uint texel = lane; texel < extent.x * extent.y; texel += threads) {
            const uint2 at = uint2(texel % extent.x, texel / extent.x);
            output.write(unassociated(input.read(at)), at);
        }
        output.fence();
        metal::threadgroup_barrier(metal::mem_flags::mem_texture);
    }
    for (uint step = window.Start; step < window.End; ++step) {
        const uint first = step < extent.x ? 0U : (step - extent.x) / lag + 1U;
        for (uint row = first + lane; row < extent.y && lag * row <= step; row += threads) {
            const uint2 at = uint2(step - lag * row, row);
            const float4 value = output.read(at);
            if (value.a == 0.0F) {
                continue;
            }
            const float3 entry = quantize(value.rgb);
            const float3 error = (value.rgb - entry) * strength;
            output.write(associated(float4(entry, value.a)), at);
            for (int line = 0; line < reach.y; ++line) {
                for (int across = 0; across < reach.x; ++across) {
                    const float weight = weights.read(uint2(int2(across, line))).x;
                    const int2 target = int2(at) + int2(across - dither.Offset, line);
                    if (weight != 0.0F && metal::all(target >= 0) && metal::all(target < int2(extent))) {
                        const float4 held = output.read(uint2(target));
                        if (held.a > 0.0F) {
                            output.write(float4(metal::clamp(held.rgb + error * weight, 0.0F, 1.0F), held.a), uint2(target));
                        }
                    }
                }
            }
        }
        output.fence();
        metal::threadgroup_barrier(metal::mem_flags::mem_texture);
    }
}

// --- [RESAMPLING]

inline auto resize_center(const uint index, const uint source, const uint destination) -> float { return (float(index) + 0.5F) * (float(source) / float(destination)) - 0.5F; }

inline auto resize_scale(const uint source, const uint destination) -> float { return destination < source ? float(source) / float(destination) : 1.0F; }

inline auto resize_taps(const float2 center, const float2 reach) -> int4 {
    const int2 first = int2(metal::ceil(center - reach));
    return int4(first, metal::max(first, int2(metal::floor(center + reach))));
}

inline auto box_texel(const metal::texture2d<float, metal::access::read> input, const uint2 frame, const uint2 coded, const uint2 at) -> float4 {
    const float2 scale = float2(resize_scale(frame.x, coded.x), resize_scale(frame.y, coded.y));
    const float2 center = float2(resize_center(at.x, frame.x, coded.x), resize_center(at.y, frame.y, coded.y));
    const int4 taps = resize_taps(center, 0.5F * scale);
    float4 sum = float4(0.0F);
    float total = 0.0F;
    for (int y = taps.y; y <= taps.w; ++y) {
        for (int x = taps.x; x <= taps.z; ++x) {
            const float2 distance = metal::abs(center - float2(x, y)) / scale;
            if (metal::all(distance <= 0.5F)) {
                const float4 stored = input.read(uint2(metal::clamp(int2(x, y), int2(0), int2(frame) - 1)));
                const float coverage = stored.a > 0.0F && stored.a < 1.0F ? 1.0F : stored.a;
                sum += float4(coverage != 0.0F ? stored.rgb * coverage : float3(0.0F), stored.a);
                total += 1.0F;
            }
        }
    }
    return float4(sum.a != 0.0F ? sum.rgb / sum.a : float3(0.0F), total != 0.0F ? sum.a / total : 0.0F);
}

// --- [JPEG]

inline auto jpeg_layout(const JpegColorCode color) -> JpegLayout {
    switch (color) {
    case JpegColorCodeLuminance:
        return JpegLayout{uchar2(1U), 1U, false};
    case JpegColorCodeRatio444:
        return JpegLayout{uchar2(1U), 3U, true};
    case JpegColorCodeRatio422:
        return JpegLayout{uchar2(2U, 1U), 3U, true};
    case JpegColorCodeRatio420:
        return JpegLayout{uchar2(2U), 3U, true};
    case JpegColorCodeRatio411:
        return JpegLayout{uchar2(4U, 1U), 3U, true};
    case JpegColorCodeRatio410:
        return JpegLayout{uchar2(4U, 2U), 3U, true};
    case JpegColorCodeRgb:
        return JpegLayout{uchar2(1U), 3U, false};
    case JpegColorCodeCmyk:
    case JpegColorCodeYcck:
        return JpegLayout{uchar2(1U), 4U, false};
    }
}

inline auto jpeg_divisor(const JpegLayout layout, const uint component) -> uint2 { return component == 0U ? uint2(1U) : uint2(layout.Sampling); }

inline auto jpeg_step(const JpegLayout layout, const uint component, const uint index, const int scale) -> float {
    const uchar base = layout.Chroma && component > 0U && component < 3U ? jpeg_chrominance[index] : jpeg_luminance[index];
    return float(metal::clamp((int(base) * scale + 50) / 100, 1, 255));
}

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
    const float3 ink = key >= 255.0F ? float3(0.0F) : (inverse - key) * (1.0F / (255.0F - key));
    return float4(255.0F - ink * 255.0F, 255.0F - key);
}

inline auto jpeg_encoded(const JpegColorCode color, const float3 straight) -> float4 {
    const float3 rgb = metal::floor(metal::clamp(straight, 0.0F, 1.0F) * 255.0F + 0.5F);
    switch (color) {
    case JpegColorCodeLuminance:
        return float4(0.299F * rgb.r + 0.587F * rgb.g + 0.114F * rgb.b, 0.0F, 0.0F, 0.0F);
    case JpegColorCodeRatio444:
    case JpegColorCodeRatio422:
    case JpegColorCodeRatio420:
    case JpegColorCodeRatio411:
    case JpegColorCodeRatio410:
        return float4(jpeg_ycbcr(rgb), 0.0F);
    case JpegColorCodeRgb:
        return float4(rgb, 0.0F);
    case JpegColorCodeCmyk:
        return jpeg_cmyk(rgb);
    case JpegColorCodeYcck: {
        const float4 cmyk = jpeg_cmyk(rgb);
        return float4(jpeg_ycbcr(255.0F - cmyk.rgb), cmyk.a);
    }
    }
}

inline auto jpeg_decoded(const JpegColorCode color, const float4 samples) -> float3 {
    switch (color) {
    case JpegColorCodeLuminance:
        return float3(metal::round(samples.x));
    case JpegColorCodeRatio444:
    case JpegColorCodeRatio422:
    case JpegColorCodeRatio420:
    case JpegColorCodeRatio411:
    case JpegColorCodeRatio410:
        return metal::clamp(jpeg_rgb(samples.xyz), 0.0F, 255.0F);
    case JpegColorCodeRgb:
        return metal::round(samples.rgb);
    case JpegColorCodeCmyk:
        return metal::clamp(metal::round(samples.rgb * samples.a / 255.0F), 0.0F, 255.0F);
    case JpegColorCodeYcck:
        return metal::clamp(metal::round((255.0F - jpeg_rgb(samples.xyz)) * samples.a / 255.0F), 0.0F, 255.0F);
    }
}

inline auto jpeg_sample(const threadgroup float* samples, const uint width, const uint2 inside, const uint2 divisor, const uint2 at) -> float {
    float sum = 0.0F;
    for (uint y = 0U; y < divisor.y; ++y) {
        for (uint x = 0U; x < divisor.x; ++x) {
            const uint2 pixel = metal::min(at * divisor + uint2(x, y), inside - 1U);
            sum += samples[pixel.y * width + pixel.x];
        }
    }
    return sum * (1.0F / float(divisor.x * divisor.y));
}

inline auto jpeg_held(const JpegLayout layout, const uint component, const uint2 at) -> uint {
    const uint blocks_across = component == 0U ? uint(layout.Sampling.x) : 1U;
    return ((at.y / jpeg_side) * blocks_across + at.x / jpeg_side) * jpeg_block_samples + (at.y % jpeg_side) * jpeg_side + at.x % jpeg_side;
}

inline void jpeg_generation(threadgroup float (&pixels)[4][jpeg_samples],
                            threadgroup float (&planes)[jpeg_coded_samples],
                            threadgroup float (&spectra)[jpeg_coded_samples],
                            const threadgroup float (&basis)[jpeg_block_samples],
                            const JpegColorCode color,
                            const JpegLayout layout,
                            const uint2 inside,
                            const bool more_generations,
                            const int scale,
                            const uint lane,
                            const uint threads) {
    const uint2 mcu = jpeg_side * uint2(layout.Sampling);
    const uint count = mcu.x * mcu.y;
    const uint items = count + (uint(layout.Components) - 1U) * jpeg_block_samples;
    const auto component_at = [&](const uint item) -> uint { return item < count ? 0U : 1U + (item - count) / jpeg_block_samples; };
    for (uint item = lane; item < items; item += threads) {
        const uint component = component_at(item);
        const uint index = component == 0U ? item : (item - count) % jpeg_block_samples;
        const uint block = index / jpeg_block_samples;
        const uint blocks_across = component == 0U ? uint(layout.Sampling.x) : 1U;
        const uint2 at = jpeg_side * uint2(block % blocks_across, block / blocks_across) + uint2(index % jpeg_side, index % jpeg_block_samples / jpeg_side);
        const threadgroup float* samples = component < 3U ? pixels[component] : spectra;
        planes[item] = jpeg_sample(samples, mcu.x, inside, jpeg_divisor(layout, component), at) - 128.0F;
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    for (uint item = lane; item < items; item += threads) {
        const uint row = item / jpeg_side * jpeg_side;
        float sum = 0.0F;
        for (uint x = 0U; x < jpeg_side; ++x) {
            sum += basis[(item % jpeg_side) * jpeg_side + x] * planes[row + x];
        }
        spectra[item] = sum;
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    for (uint item = lane; item < items; item += threads) {
        const uint column = item / jpeg_block_samples * jpeg_block_samples + item % jpeg_side;
        float sum = 0.0F;
        for (uint y = 0U; y < jpeg_side; ++y) {
            sum += basis[(item % jpeg_block_samples / jpeg_side) * jpeg_side + y] * spectra[column + y * jpeg_side];
        }
        const float step = jpeg_step(layout, component_at(item), item % jpeg_block_samples, scale);
        planes[item] = metal::rint(sum / step) * step;
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    for (uint item = lane; item < items; item += threads) {
        const uint column = item / jpeg_block_samples * jpeg_block_samples + item % jpeg_side;
        float sum = 0.0F;
        for (uint v = 0U; v < jpeg_side; ++v) {
            sum += basis[v * jpeg_side + item % jpeg_block_samples / jpeg_side] * planes[column + v * jpeg_side];
        }
        spectra[item] = sum;
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    for (uint item = lane; item < items; item += threads) {
        const uint row = item / jpeg_side * jpeg_side;
        float sum = 0.0F;
        for (uint u = 0U; u < jpeg_side; ++u) {
            sum += basis[u * jpeg_side + item % jpeg_side] * spectra[row + u];
        }
        planes[item] = metal::clamp(sum + 128.0F, 0.0F, 255.0F);
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    for (uint at = lane; at < inside.x * inside.y; at += threads) {
        const uint2 pixel = uint2(at % inside.x, at / inside.x);
        float4 samples = float4(0.0F);
        for (uint component = 0U; component < uint(layout.Components); ++component) {
            const uint prefix = component == 0U ? 0U : count + (component - 1U) * jpeg_block_samples;
            samples[component] = planes[prefix + jpeg_held(layout, component, pixel / jpeg_divisor(layout, component))];
        }
        const float3 decoded = jpeg_decoded(color, samples) / 255.0F;
        const float4 next = more_generations ? jpeg_encoded(color, decoded) : float4(decoded, 0.0F);
        const uint index = pixel.y * mcu.x + pixel.x;
        pixels[0][index] = next.x;
        pixels[1][index] = next.y;
        pixels[2][index] = next.z;
        if (more_generations && layout.Components == 4U) {
            spectra[index] = next.w;
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
}

// --- [THRESHOLDS]

[[stitchable]] auto uniform_rounding(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    return uniform_coded(color, parameters_of<UniformParameters>(step).MaxCode, float3(0.0F));
}

[[stitchable]] auto uniform_ordered(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device UniformParameters& parameters = parameters_of<UniformParameters>(step);
    return uniform_coded(color, parameters.MaxCode, float3(parameters.Amount * ordered_threshold(parameters.Dither.Thresholds, position)));
}

[[stitchable]] auto uniform_white_noise(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device UniformParameters& parameters = parameters_of<UniformParameters>(step);
    return uniform_coded(color, parameters.MaxCode, parameters.Amount * triangular(white_draws(position), parameters.MaxCode * color.rgb, parameters.MaxCode));
}

[[stitchable]] auto uniform_blue_noise(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device UniformParameters& parameters = parameters_of<UniformParameters>(step);
    return uniform_coded(color, parameters.MaxCode, parameters.Amount * triangular(blue_draws(parameters.Dither.Thresholds, position), parameters.MaxCode * color.rgb, parameters.MaxCode));
}

[[stitchable]] auto posterized(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device PosterizedParameters& parameters = parameters_of<PosterizedParameters>(step);
    const uint2 cell = uint2(metal::floor((float2(position) + 0.5F) / metal::max(parameters.Cell, 1.0F)));
    const float4 coded = uniform_coded(color, parameters.MaxCode, float3(parameters.Amount * ordered_threshold(parameters.Thresholds, cell)));
    return parameters.PreserveHue > 0.0F ? float4(preserve_hue(color.rgb, coded.rgb, parameters.PreserveHue), color.a) : coded;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [DIFFUSION]

[[kernel]] void uniform_diffusion_kernel(metal::texture2d<float, metal::access::read_write> output [[texture(0)]],
                                         metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                         const device UniformParameters& parameters [[buffer(0)]],
                                         constant StepWindow& window [[buffer(1)]],
                                         const uint2 local [[thread_position_in_threadgroup]],
                                         const uint2 size [[threads_per_threadgroup]]) {
    const float max_code = parameters.MaxCode;
    diffused(output, input, parameters.Dither, parameters.Amount, [=](const float3 value) { return dither_round(max_code * value, max_code) / max_code; }, window, local, size);
}

// --- [PALETTES]

template <typename Offset>
inline void palette_dither(metal::texture2d<float, metal::access::write> output,
                           metal::texture2d<float, metal::access::read> input,
                           metal::texture2d<float, metal::access::read> entries,
                           const device PaletteParameters& parameters,
                           constant GridOrigin& origin,
                           const uint2 within,
                           const Offset offset) {
    const uint2 position = grid_position(within, origin);
    const float4 color = unassociated(input.read(position));
    const float3 lift = color.a > 0.0F ? palette_spread(entries) * parameters.Strength * offset(position) : float3(0.0F);
    output.write(associated(float4(nearest_entry(entries, color.rgb + lift), color.a)), position);
}

[[kernel]] void palette_ordered(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                metal::texture2d<float, metal::access::read> entries [[texture(2)]],
                                const device PaletteParameters& parameters [[buffer(0)]],
                                constant GridOrigin& origin [[buffer(1)]],
                                const uint2 within [[thread_position_in_grid]]) {
    palette_dither(output, input, entries, parameters, origin, within, [&](const uint2 p) { return float3(ordered_threshold(parameters.Dither.Thresholds, p)); });
}

[[kernel]] void palette_white_noise(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                    metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                    metal::texture2d<float, metal::access::read> entries [[texture(2)]],
                                    const device PaletteParameters& parameters [[buffer(0)]],
                                    constant GridOrigin& origin [[buffer(1)]],
                                    const uint2 within [[thread_position_in_grid]]) {
    palette_dither(output, input, entries, parameters, origin, within, [](const uint2 p) { return white_draws(p) - 0.5F; });
}

[[kernel]] void palette_blue_noise(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                   metal::texture2d<float, metal::access::read> entries [[texture(2)]],
                                   const device PaletteParameters& parameters [[buffer(0)]],
                                   constant GridOrigin& origin [[buffer(1)]],
                                   const uint2 within [[thread_position_in_grid]]) {
    palette_dither(output, input, entries, parameters, origin, within, [&](const uint2 p) { return blue_draws(parameters.Dither.Thresholds, p) - 0.5F; });
}

[[kernel]] void palette_diffusion_kernel(metal::texture2d<float, metal::access::read_write> output [[texture(0)]],
                                         metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                         metal::texture2d<float, metal::access::read> entries [[texture(2)]],
                                         const device PaletteParameters& parameters [[buffer(0)]],
                                         constant StepWindow& window [[buffer(1)]],
                                         const uint2 local [[thread_position_in_threadgroup]],
                                         const uint2 size [[threads_per_threadgroup]]) {
    diffused(output, input, parameters.Dither, parameters.Strength, [=](const float3 value) { return nearest_entry(entries, value); }, window, local, size);
}

// --- [CODECS]

[[kernel]] void jpeg(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                     metal::texture2d<float, metal::access::read> input [[texture(1)]],
                     const device JpegParameters& parameters [[buffer(0)]],
                     constant GridOrigin& origin [[buffer(1)]],
                     const uint2 within [[thread_position_in_grid]],
                     const uint2 local [[thread_position_in_threadgroup]],
                     const uint2 size [[threads_per_threadgroup]]) {
    threadgroup float basis[jpeg_block_samples];
    threadgroup float pixels[4][jpeg_samples];
    threadgroup float planes[jpeg_coded_samples];
    threadgroup float spectra[jpeg_coded_samples];
    const uint2 position = grid_position(within, origin);
    const uint2 frame = uint2(output.get_width(), output.get_height());
    const uint2 coded = parameters.HasCoded != 0U ? uint2(parameters.Width, parameters.Height) : frame;
    const int generations = parameters.Generations;
    if (generations <= 0 && metal::all(coded == frame)) {
        output.write(input.read(position), position);
        return;
    }
    const uint2 group = position - local;
    const uint2 lanes = metal::min(size, frame - group);
    const uint threads = lanes.x * lanes.y;
    const uint lane = local.y * lanes.x + local.x;
    const JpegLayout layout = jpeg_layout(parameters.Color);
    const uint2 mcu = jpeg_side * uint2(layout.Sampling);
    const int scale = parameters.Quality < 50 ? 5000 / parameters.Quality : 200 - 2 * parameters.Quality;
    const float2 reach = float2(resize_scale(coded.x, frame.x), resize_scale(coded.y, frame.y));
    const float2 support = metal::select(reach, float2(0.0F), coded == frame);
    const auto center = [&](const uint2 at) { return float2(resize_center(at.x, coded.x, frame.x), resize_center(at.y, coded.y, frame.y)); };
    const float2 sample_center = center(position);
    const int4 taps = resize_taps(sample_center, support);
    const int2 low = metal::clamp(resize_taps(center(group), support).xy, int2(0), int2(coded) - 1);
    const int2 high = metal::clamp(resize_taps(center(group + lanes - 1U), support).zw, int2(0), int2(coded) - 1);
    const uint2 first = uint2(low) / mcu;
    const uint2 last = uint2(high) / mcu;
    if (generations > 0) {
        for (uint at = lane; at < jpeg_block_samples; at += threads) {
            basis[at] = (at < jpeg_side ? M_SQRT1_2_F : 1.0F) * 0.5F * metal::cospi(float(2U * (at % jpeg_side) + 1U) * float(at / jpeg_side) / float(2U * jpeg_side));
        }
    }
    float4 sum = float4(0.0F);
    for (uint row = first.y; row <= last.y; ++row) {
        for (uint column = first.x; column <= last.x; ++column) {
            const uint2 corner = uint2(column, row) * mcu;
            const uint2 inside = metal::min(mcu, coded - corner);
            for (uint at = lane; at < inside.x * inside.y; at += threads) {
                const uint2 pixel = uint2(at % inside.x, at / inside.x);
                const uint index = pixel.y * mcu.x + pixel.x;
                const float4 texel = box_texel(input, frame, coded, corner + pixel);
                const float4 first_sample = generations > 0 ? jpeg_encoded(parameters.Color, texel.rgb) : texel;
                pixels[0][index] = first_sample.x;
                pixels[1][index] = first_sample.y;
                pixels[2][index] = first_sample.z;
                pixels[3][index] = texel.a;
                if (generations > 0 && layout.Components == 4U) {
                    spectra[index] = first_sample.w;
                }
            }
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
            for (int generation = 0; generation < generations; ++generation) {
                jpeg_generation(pixels, planes, spectra, basis, parameters.Color, layout, inside, generation + 1 < generations, scale, lane, threads);
            }
            const uint2 end = corner + inside;
            const int2 first_tap = metal::max(taps.xy, metal::select(int2(corner), taps.xy, corner == uint2(0U)));
            const int2 last_tap = metal::min(taps.zw, metal::select(int2(end) - 1, taps.zw, end == coded));
            for (int y = first_tap.y; y <= last_tap.y; ++y) {
                for (int x = first_tap.x; x <= last_tap.x; ++x) {
                    const uint2 tap = uint2(metal::clamp(int2(x, y), int2(0), int2(coded) - 1));
                    const uint at = (tap.y - corner.y) * mcu.x + tap.x - corner.x;
                    const float2 weights = metal::max(1.0F - metal::abs((sample_center - float2(x, y)) / reach), 0.0F);
                    const float weight = weights.x * weights.y;
                    const float coverage = pixels[3][at];
                    if (weight > 0.0F && coverage != 0.0F) {
                        sum += weight * coverage * float4(pixels[0][at], pixels[1][at], pixels[2][at], 1.0F);
                    }
                }
            }
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        }
    }
    const float4 source = input.read(position);
    const float3 color = sum.a != 0.0F ? sum.rgb / sum.a : float3(0.0F);
    output.write(source.a == 0.0F ? source : associated(float4(color, source.a)), position);
}
