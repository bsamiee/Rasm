#include <Blend.h>
#include <Dither.h>
#include <ShaderTypes.h>
#include <Tone.h>

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant uint jpeg_samples = 512U;

constant uchar jpeg_luminance[64] = {16, 11, 10, 16, 24, 40,  51,  61, 12, 12, 14, 19, 26, 58,  60,  55, 14, 13, 16, 24, 40,  57,  69,  56,  14, 17, 22, 29, 51,  87,  80,  62,
                                     18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113, 92, 49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99};

constant uchar jpeg_chrominance[64] = {17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99, 24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
                                       99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99};

// --- [MODELS] --------------------------------------------------------------------------

struct JpegLayout {
    uint Components;
    uint2 Mcu;
    uint2 Divisor;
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
            const float weight = metal::all(distance <= 0.5F) ? 1.0F : 0.0F;
            const float4 straight = unassociated(input.read(uint2(metal::clamp(int2(x, y), int2(0), int2(frame) - 1))));
            sum += weight * float4(straight.rgb * straight.a, straight.a);
            total += weight;
        }
    }
    return float4(sum.a != 0.0F ? sum.rgb / sum.a : float3(0.0F), total != 0.0F ? sum.a / total : 0.0F);
}

inline auto tent(const float distance) -> float { return metal::abs(distance) < 1.0F ? 1.0F - metal::abs(distance) : 0.0F; }

// --- [JPEG]

inline auto jpeg_layout(const JpegColorCode color) -> JpegLayout {
    switch (color) {
    case JpegColorCodeLuminance:
        return JpegLayout{1U, uint2(8U), uint2(1U), false};
    case JpegColorCodeRatio444:
        return JpegLayout{3U, uint2(8U), uint2(1U), true};
    case JpegColorCodeRatio422:
        return JpegLayout{3U, uint2(16U, 8U), uint2(2U, 1U), true};
    case JpegColorCodeRatio420:
        return JpegLayout{3U, uint2(16U), uint2(2U), true};
    case JpegColorCodeRatio411:
        return JpegLayout{3U, uint2(32U, 8U), uint2(4U, 1U), true};
    case JpegColorCodeRatio410:
        return JpegLayout{3U, uint2(32U, 16U), uint2(4U, 2U), true};
    case JpegColorCodeRgb:
        return JpegLayout{3U, uint2(8U), uint2(1U), false};
    case JpegColorCodeCmyk:
    case JpegColorCodeYcck:
        return JpegLayout{4U, uint2(8U), uint2(1U), false};
    }
}

inline auto jpeg_divisor(const JpegLayout layout, const uint component) -> uint2 { return component == 0U ? uint2(1U) : layout.Divisor; }

inline auto jpeg_blocks(const JpegLayout layout, const uint component) -> uint2 { return layout.Mcu / jpeg_divisor(layout, component) / 8U; }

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

inline auto jpeg_encoded(const JpegColorCode color, const float3 rgb) -> float4 {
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

inline auto jpeg_sample(const threadgroup float (&planes)[4][jpeg_samples], const JpegLayout layout, const uint component, const uint2 at) -> float {
    const uint2 divisor = jpeg_divisor(layout, component);
    float sum = 0.0F;
    for (uint y = 0U; y < divisor.y; ++y) {
        for (uint x = 0U; x < divisor.x; ++x) {
            sum += planes[component][(at.y * divisor.y + y) * layout.Mcu.x + at.x * divisor.x + x];
        }
    }
    return sum * (1.0F / float(divisor.x * divisor.y));
}

inline auto jpeg_held(const JpegLayout layout, const uint component, const uint2 at) -> uint {
    const uint2 blocks = jpeg_blocks(layout, component);
    return ((at.y / 8U) * blocks.x + at.x / 8U) * 64U + (at.y % 8U) * 8U + at.x % 8U;
}

inline void jpeg_generation(threadgroup float (&pixels)[4][jpeg_samples],
                            threadgroup float (&planes)[4][jpeg_samples],
                            threadgroup float (&spectra)[4][jpeg_samples],
                            const threadgroup float (&basis)[64],
                            const JpegColorCode color,
                            const JpegLayout layout,
                            const uint2 inside,
                            const int scale,
                            const uint lane,
                            const uint threads) {
    const uint count = layout.Mcu.x * layout.Mcu.y;
    const uint items = layout.Components * jpeg_samples;
    const auto block = [&](const uint item) -> uint3 { return uint3(item / jpeg_samples, item % jpeg_samples / 64U, item % 64U); };
    const auto held = [&](const uint3 at) -> bool { return at.y < jpeg_blocks(layout, at.x).x * jpeg_blocks(layout, at.x).y; };
    for (uint at = lane; at < count; at += threads) {
        const uint2 pixel = metal::min(uint2(at % layout.Mcu.x, at / layout.Mcu.x), inside - 1U);
        const uint source = pixel.y * layout.Mcu.x + pixel.x;
        const float4 samples = jpeg_encoded(color, metal::floor(metal::clamp(float3(pixels[0][source], pixels[1][source], pixels[2][source]), 0.0F, 1.0F) * 255.0F + 0.5F));
        for (uint component = 0U; component < layout.Components; ++component) {
            planes[component][at] = samples[component];
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    for (uint item = lane; item < items; item += threads) {
        const uint3 at = block(item);
        if (held(at)) {
            const uint2 corner = 8U * uint2(at.y % jpeg_blocks(layout, at.x).x, at.y / jpeg_blocks(layout, at.x).x);
            float sum = 0.0F;
            for (uint x = 0U; x < 8U; ++x) {
                sum += basis[(at.z % 8U) * 8U + x] * (jpeg_sample(planes, layout, at.x, corner + uint2(x, at.z / 8U)) - 128.0F);
            }
            spectra[at.x][at.y * 64U + at.z] = sum;
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    for (uint item = lane; item < items; item += threads) {
        const uint3 at = block(item);
        if (held(at)) {
            float sum = 0.0F;
            for (uint y = 0U; y < 8U; ++y) {
                sum += basis[(at.z / 8U) * 8U + y] * spectra[at.x][at.y * 64U + y * 8U + at.z % 8U];
            }
            const float step = jpeg_step(layout, at.x, at.z, scale);
            planes[at.x][at.y * 64U + at.z] = metal::rint(sum / step) * step;
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    for (uint item = lane; item < items; item += threads) {
        const uint3 at = block(item);
        if (held(at)) {
            float sum = 0.0F;
            for (uint v = 0U; v < 8U; ++v) {
                sum += basis[v * 8U + at.z / 8U] * planes[at.x][at.y * 64U + v * 8U + at.z % 8U];
            }
            spectra[at.x][at.y * 64U + at.z] = sum;
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    for (uint item = lane; item < items; item += threads) {
        const uint3 at = block(item);
        if (held(at)) {
            float sum = 0.0F;
            for (uint u = 0U; u < 8U; ++u) {
                sum += basis[u * 8U + at.z % 8U] * spectra[at.x][at.y * 64U + (at.z / 8U) * 8U + u];
            }
            planes[at.x][at.y * 64U + at.z] = metal::clamp(sum + 128.0F, 0.0F, 255.0F);
        }
    }
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    for (uint at = lane; at < count; at += threads) {
        const uint2 pixel = uint2(at % layout.Mcu.x, at / layout.Mcu.x);
        float4 samples = float4(0.0F);
        for (uint component = 0U; component < layout.Components; ++component) {
            samples[component] = planes[component][jpeg_held(layout, component, pixel / jpeg_divisor(layout, component))];
        }
        const float3 decoded = jpeg_decoded(color, samples) / 255.0F;
        pixels[0][at] = decoded.r;
        pixels[1][at] = decoded.g;
        pixels[2][at] = decoded.b;
        pixels[3][at] = 1.0F;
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
    return uniform_coded(color, parameters.MaxCode, parameters.Amount * triangular(white_draws(position).rgb, parameters.MaxCode * color.rgb, parameters.MaxCode));
}

[[stitchable]] auto uniform_blue_noise(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device UniformParameters& parameters = parameters_of<UniformParameters>(step);
    return uniform_coded(color, parameters.MaxCode, parameters.Amount * triangular(blue_draws(parameters.Dither.Thresholds, position).rgb, parameters.MaxCode * color.rgb, parameters.MaxCode));
}

[[stitchable]] auto posterized(const float4 color, const uint2 position, const uint2, const device uchar* const step) -> float4 {
    const device PosterizedParameters& parameters = parameters_of<PosterizedParameters>(step);
    const uint2 cell = uint2(metal::floor((float2(position) + 0.5F) * (1.0F / parameters.Cell)));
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
    palette_dither(output, input, entries, parameters, origin, within, [](const uint2 p) { return white_draws(p).rgb - 0.5F; });
}

[[kernel]] void palette_blue_noise(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                   metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                   metal::texture2d<float, metal::access::read> entries [[texture(2)]],
                                   const device PaletteParameters& parameters [[buffer(0)]],
                                   constant GridOrigin& origin [[buffer(1)]],
                                   const uint2 within [[thread_position_in_grid]]) {
    palette_dither(output, input, entries, parameters, origin, within, [&](const uint2 p) { return blue_draws(parameters.Dither.Thresholds, p).rgb - 0.5F; });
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
    threadgroup float basis[64];
    threadgroup float pixels[4][jpeg_samples];
    threadgroup float planes[4][jpeg_samples];
    threadgroup float spectra[4][jpeg_samples];
    const uint2 position = grid_position(within, origin);
    const uint2 frame = uint2(output.get_width(), output.get_height());
    const uint2 coded = parameters.HasCoded != 0U ? uint2(parameters.Width, parameters.Height) : frame;
    const uint2 group = position - local;
    const uint2 lanes = metal::min(size, frame - group);
    const uint threads = lanes.x * lanes.y;
    const uint lane = local.y * lanes.x + local.x;
    const JpegLayout layout = jpeg_layout(parameters.Color);
    const int scale = parameters.Quality < 50 ? 5000 / parameters.Quality : 200 - 2 * parameters.Quality;
    const float2 reach = float2(resize_scale(coded.x, frame.x), resize_scale(coded.y, frame.y));
    const auto center = [&](const uint2 at) { return float2(resize_center(at.x, coded.x, frame.x), resize_center(at.y, coded.y, frame.y)); };
    const int4 taps = resize_taps(center(position), reach);
    const int2 low = metal::clamp(resize_taps(center(group), reach).xy, int2(0), int2(coded) - 1);
    const int2 high = metal::clamp(resize_taps(center(group + lanes - 1U), reach).zw, int2(0), int2(coded) - 1);
    const uint2 first = uint2(low) / layout.Mcu;
    const uint2 last = uint2(high) / layout.Mcu;
    for (uint at = lane; at < 64U; at += threads) {
        basis[at] = (at < 8U ? M_SQRT1_2_F : 1.0F) * 0.5F * metal::cospi(float(2U * (at % 8U) + 1U) * float(at / 8U) / 16.0F);
    }
    float4 sum = float4(0.0F);
    for (uint row = first.y; row <= last.y; ++row) {
        for (uint column = first.x; column <= last.x; ++column) {
            const uint2 corner = uint2(column, row) * layout.Mcu;
            for (uint at = lane; at < layout.Mcu.x * layout.Mcu.y; at += threads) {
                const float4 texel = box_texel(input, frame, coded, metal::min(corner + uint2(at % layout.Mcu.x, at / layout.Mcu.x), coded - 1U));
                pixels[0][at] = texel.r;
                pixels[1][at] = texel.g;
                pixels[2][at] = texel.b;
                pixels[3][at] = texel.a;
            }
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
            for (int generation = 0; generation < parameters.Generations; ++generation) {
                jpeg_generation(pixels, planes, spectra, basis, parameters.Color, layout, metal::min(layout.Mcu, coded - corner), scale, lane, threads);
            }
            for (int y = taps.y; y <= taps.w; ++y) {
                for (int x = taps.x; x <= taps.z; ++x) {
                    const uint2 tap = uint2(metal::clamp(int2(x, y), int2(0), int2(coded) - 1));
                    if (metal::all(tap >= corner) && metal::all(tap < corner + layout.Mcu)) {
                        const uint at = (tap.y - corner.y) * layout.Mcu.x + tap.x - corner.x;
                        const float2 distance = (center(position) - float2(x, y)) / reach;
                        sum += tent(distance.x) * tent(distance.y) * pixels[3][at] * float4(pixels[0][at], pixels[1][at], pixels[2][at], 1.0F);
                    }
                }
            }
            metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        }
    }
    output.write(associated(float4(sum.a != 0.0F ? sum.rgb / sum.a : float3(0.0F), input.read(position).a)), position);
}
