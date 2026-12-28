#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { convolution_tap_limit = 1U << 14U, convolution_tile_bytes = 1U << 14U };

enum { convolution_direct_taps = 1U << 6U, convolution_block_limit = 1U << 12U, convolution_line_samples = 1U << 9U, convolution_lane_samples = 1U << 4U };

enum {
    convolution_constant_side MEANING("Samples along a line of a tile, 256 or 512"),
    convolution_constant_joining,
    residual_constant_denoised MEANING("1 to weigh the detail against its neighbors before it is put back")
};

enum : uint32_t { imaging_deconvolution_most_taps = 255U, imaging_deconvolution_most_rounds = 16U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_convolution_role : uint32_t {
    imaging_convolution_role_scene MEANING("Picture whose light spreads, linear and premultiplied"),
    imaging_convolution_role_spread MEANING("Where the light of one pixel lands, in red, green and blue. Each lane counts by its share of its own sum"),
    imaging_convolution_role_spectrum MEANING("Transform of the spread, for every picture it is laid on"),
    imaging_convolution_role_picture
} imaging_convolution_role;

typedef enum convolution_lanes : uint32_t {
    convolution_lanes_light MEANING("Light alone, never below 0. Coverage stays that of the picture"),
    convolution_lanes_all MEANING("All four, of either sign. Coverage spreads by the mean of the three lanes of the spread")
} convolution_lanes;

typedef struct SUBJECT(quality) imaging_convolution {
    uint32_t width MEANING("Columns of the spread. The pixel itself stands on column width / 2");
    uint32_t height;
    metal_wrap_mode_code across MEANING("What lies beyond the sides of the picture");
    metal_wrap_mode_code down;
    float threshold MEANING("Light at which a highlight starts to spread, 0 for all of it. Counts for light alone");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that light that leaves its pixel");
    convolution_lanes lanes;
} imaging_convolution;

typedef enum __attribute__((enum_extensibility(closed))) imaging_deconvolution_role : uint32_t {
    imaging_deconvolution_role_picture MEANING("The blurred picture in linear light, premultiplied"),
    imaging_deconvolution_role_spread
    MEANING("Where the light of one pixel landed, in red, green and blue: the blur of a lens at that focus, or the path of a shake. Each lane counts by its share of its own sum"),
    imaging_deconvolution_role_filter MEANING("Transform of the filter that restores, for every picture of one size with this spread"),
    imaging_deconvolution_role_spectrum MEANING("Transform of the spread, read where light was clipped"),
    imaging_deconvolution_role_restored
} imaging_deconvolution_role;

typedef struct SUBJECT(quality) imaging_restoring_filter {
    uint32_t width PARAMETER(parameter_unit_pixel, 1, imaging_deconvolution_most_taps, "Columns of the spread. The pixel itself stands on column width / 2");
    uint32_t height PARAMETER(parameter_unit_pixel, 1, imaging_deconvolution_most_taps, "Rows of the spread. The pixel itself stands on row height / 2");
    float noise PARAMETER(parameter_unit_one, 0.000001F, 1.0F, "Power of the noise against that of the picture. Detail the spread passed more weakly than this stays blurred") USUAL(0.001F, 0.01F);
    float smoothness PARAMETER(
        parameter_unit_one, 0.0F, 1000.0F, "Times the noise counts more at one cycle for each pixel, by the square of the frequency, as pictures hold less fine detail than coarse") USUAL(0.0F, 60.0F);
} imaging_restoring_filter;

typedef struct SUBJECT(quality) imaging_deconvolution {
    imaging_restoring_filter filter;
    float overshoot PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Times the range of light within the spread by which a restored pixel may pass it. 0 leaves no ringing and keeps points of light dim")
        USUAL(0.1F, 1.0F);
    float clipping MEANING("Light at which a channel stopped recording, infinite where none did. From there up a pixel states only the least it may have been");
    uint32_t rounds PARAMETER(parameter_unit_one, 1, imaging_deconvolution_most_rounds, "Rounds in which clipped light is estimated from what it spread over its surroundings. 1 takes it as recorded")
        USUAL(3, 5);
    metal_wrap_mode_code across MEANING("What lies beyond the sides of the picture");
    metal_wrap_mode_code down;
} imaging_deconvolution;

typedef struct imaging_convolution_tiles {
    uint32_t hop_across MEANING("Pixels one tile adds to the picture. The rest of its samples overlap the tile before");
    uint32_t hop_down;
    uint32_t blocks_across MEANING("Blocks the spread is cut into, each as wide as a hop. One block holds all of it");
    uint32_t blocks_down;
    uint32_t partner MEANING("Tiles between the two that share one transform, as its real and its imaginary part");
    uint32_t pairs MEANING("Transforms kept for a row of tiles, which starts as many tiles before the picture as the spread reaches");
    uint32_t rows_held MEANING("Rows of tiles kept at a time, each in the place of the one that many rows before it");
    uint32_t first_row MEANING("First row of tiles this pass makes, from the first one the spread reaches");
} imaging_convolution_tiles;

typedef struct imaging_fourier_lines {
    uint32_t first MEANING("First line of the buffer, counted in lines");
    float sense MEANING("1 into frequencies, -1 back, without a scale");
} imaging_fourier_lines;

typedef enum __attribute__((enum_extensibility(closed))) imaging_correlation_joining : uint32_t {
    imaging_correlation_joining_sum MEANING("Sum of all filters in all four lanes, of either sign"),
    imaging_correlation_joining_strongest MEANING("Greatest size that any filter finds in red, green and blue. Coverage is 1"),
    imaging_correlation_joining_norm MEANING("Root of the sum of the squares of what they find, the same way")
} imaging_correlation_joining;

typedef struct imaging_correlation_filter {
    uint32_t width;
    uint32_t height;
    int32_t left MEANING("Column of the first tap from the pixel it answers for");
    int32_t top MEANING("Row of the first tap from the pixel it answers for");
} imaging_correlation_filter;

typedef struct imaging_correlation_window {
    imaging_correlation_filter filter MEANING("Window all the filters share. A smaller one lies in it with taps of 0 around its own");
    uint32_t count;
    float gain;
    metal_wrap_mode_code across;
    metal_wrap_mode_code down;
} imaging_correlation_window;

static_assert(sizeof(imaging_correlation_filter) == 16U && sizeof(imaging_correlation_window) == 32U && alignof(imaging_correlation_window) == 4U);
static_assert(sizeof(imaging_convolution) == 28U && alignof(imaging_convolution) == 4U);
static_assert(sizeof(imaging_convolution_tiles) == 32U && alignof(imaging_convolution_tiles) == 4U);
static_assert(sizeof(imaging_fourier_lines) == 8U && alignof(imaging_fourier_lines) == 4U);
static_assert(sizeof(imaging_restoring_filter) == 16U && alignof(imaging_restoring_filter) == 4U);
static_assert(sizeof(imaging_deconvolution) == 36U && alignof(imaging_deconvolution) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] size_t imaging_convolution_plan(
    const imaging_convolution* _Nonnull convolution, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] size_t imaging_deconvolution_plan(
    const imaging_deconvolution* _Nonnull deconvolution, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

typedef enum __attribute__((enum_extensibility(closed))) imaging_correlation_role : uint32_t { imaging_correlation_role_picture, imaging_correlation_role_answer } imaging_correlation_role;

typedef struct imaging_correlation {
    const imaging_correlation_filter* _Nonnull filters;
    size_t filter_count;
    const float* _Nonnull weights MEANING("Taps row by row, filter after filter");
    size_t weight_count;
    imaging_correlation_joining joining;
    float gain MEANING("Factor on the answer");
    metal_wrap_mode_code across MEANING("What lies beyond the sides of the picture");
    metal_wrap_mode_code down;
} imaging_correlation;

[[gnu::nothrow]] MEANING("Passes that weigh the neighbors of each pixel by the taps of filters. A lone filter whose rows are multiples of one row runs along rows, then along columns") size_t
imaging_correlation_plan(const imaging_correlation* _Nonnull correlation, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else
namespace convolution {

static inline auto weighed(const float3 weight) -> float4 { return float4(weight, (weight.r + weight.g + weight.b) / 3.0F); }

// --- [TYPES] ---------------------------------------------------------------------------

struct Laid {
    imaging_convolution record;

    auto middle() const -> int2 { return int2(uint2(record.width, record.height) / 2U); }

    auto spreading(const float4 color) const -> float4 {
        const float4 held = present(color) ? color : float4(0.0F);
        return record.lanes == convolution_lanes_all ? held : float4(bright_light(held.rgb, record.threshold * held.a, 0.0F), held.a);
    }

    template <typename Picture>
    auto light(const Picture picture, const int2 at) const -> float4 {
        return spreading(texel(picture, at, record.across, record.down));
    }

    auto joined(const float4 center, const float4 spread) const -> float4 {
        const bool light = record.lanes == convolution_lanes_light;
        const float4 landed = light ? metal::max(spread, 0.0F) : spread;
        const float4 color = metal::fma(record.share, landed, center - record.share * spreading(center));
        return light ? float4(center.a > 0.0F ? color.rgb : float3(0.0F), center.a) : color;
    }
};

struct Line {
    uint side;
    uint2 local;
    Fourier_waves waves;

    static auto of(threadgroup float4* const scratch, const uint side, const uint2 local) -> Line { return {side, local, Fourier_line::storage(scratch, side, local.y)}; }

    template <typename Load>
    auto transformed(const float sense, const Load load) const -> Line {
        return {side, local, Fourier_line{side, Worker{local.x, side / uint(convolution_lane_samples)}}(waves, sense, load)};
    }

    template <typename Store>
    auto stored(const Store store) const -> void {
        each_share<uint(convolution_line_samples)>(side, Worker{local.x, side / uint(convolution_lane_samples)}, [&](const uint at) { store(at, waves(at)); });
    }
};

struct Tiles {
    imaging_convolution_tiles record;
    uint side;

    auto hop() const -> uint2 { return uint2(record.hop_across, record.hop_down); }

    auto blocks() const -> uint2 { return uint2(record.blocks_across, record.blocks_down); }

    auto lead() const -> uint2 { return side - hop(); }

    auto line(const uint place, const uint plane, const uint column) const -> uint { return ((2U * place + plane) * side + column) * side; }

    auto place(const uint2 tile) const -> uint { return tile.y % record.rows_held * record.pairs + tile.x; }

    auto spread_total() const -> uint { return line(record.blocks_across * record.blocks_down, 0U, 0U); }

    auto spread_tap(const uint2 block, const uint2 sample, const uint2 extent) const -> uint3 {
        const uint2 tap = block * hop() + sample;
        const bool2 owned = blocks() == 1U || sample < hop();
        return uint3(tap, uint(metal::all(owned && tap < extent)));
    }

    auto frequency(const uint2 sample) const -> float2 { return float2(int2(sample) - int2(side) * int2(2U * sample > side)) / float(side); }

    template <typename Product>
    [[gnu::always_inline]] auto gathered(const device float4* const spectrum, const device float4* const taps, const uint2 tile, const uint plane, const uint2 sample, const Product product) const
        -> float4 {
        const uint2 reach = blocks() - 1U;
        const float4 total = taps[spread_total()];
        const float4 gain = safe_div(float4(1.0F), plane == 0U ? total.xxyy : total.zzww);
        const float2 cycles = frequency(sample);
        const float4 joined = fold(Steps<uint(convolution_block_limit)>(record.blocks_across * record.blocks_down), float4(0.0F), [&](const uint index, const float4 sum) {
            const uint2 block(index % record.blocks_across, index / record.blocks_across);
            const float4 light = spectrum[line(place(tile + reach - block), plane, sample.x) + sample.y];
            return sum + product(light, gain * taps[line(index, plane, sample.x) + sample.y], cycles);
        });
        return joined / float(side * side);
    }

    template <typename Product>
    [[gnu::always_inline]] auto landed(
        threadgroup float4* const scratch, const device float4* const spectrum, const device float4* const taps, device float4* const output, const uint2 at, const uint2 local, const Product product)
        const -> void {
        const uint pair = at.y / 2U;
        const uint plane = at.y % 2U;
        const uint2 tile(pair % record.partner, record.first_row + pair / record.partner);
        const uint first = lead().y;
        Line::of(scratch, side, local)
            .transformed(-1.0F, [&](const uint row) { return gathered(spectrum, taps, tile, plane, uint2(at.x, row), product); })
            .stored([&](const uint row, const float4 wave) {
                const auto kept = [&] { output[ulong((2U * pair + plane) * record.hop_down + row - first) * side + at.x] = wave; };
                row >= first ? kept() : static_cast<void>(0);
            });
    }

    auto spread(const device float4* const landed, const uint2 position) const -> float4 {
        const uint2 tile = position / hop();
        const uint2 within = position % hop();
        const uint pair = (tile.y - record.first_row) * record.partner + tile.x % record.partner;
        const auto lanes = [&](const uint plane) {
            const float4 wave = landed[ulong((2U * pair + plane) * record.hop_down + within.y) * side + lead().x + within.x];
            return tile.x >= record.partner ? wave.yw : wave.xz;
        };
        return float4(lanes(0U), lanes(1U));
    }
};

}
#endif
