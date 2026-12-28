#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/painting/glyphs.h"
#include "graphics/imaging/painting/mosaics.h"
}

namespace bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr float piece_side = 24.0F;
constexpr float texels_per_row = 4.0F;

// --- [FIXTURES] ------------------------------------------------------------------------

auto fitted(std::uint32_t pixels, float pitch) -> std::uint32_t { return std::max(static_cast<std::uint32_t>(std::nearbyint(static_cast<float>(pixels) / pitch)), 1U); }

constexpr auto lamplit_setting() -> imaging_mosaic_setting {
    return {
        .grout = {0.3F, 0.28F, 0.25F, 1.0F},
        .joint = 2.0F,
        .crown = -0.3F,
        .bevel = 2.0F,
        .incline = 0.6F,
        .lean = {},
        .tilt = 0.12F,
        .variation = 0.1F,
        .roughness = 0.3F,
        .joint_roughness = 0.9F,
        .metal = 0.0F,
        .joint_metal = 0.0F,
        .seed = 7U,
        .lamp = {.toward = {.x = -0.6F, .y = -0.6F, .z = 0.6F}, .ambient = 0.4F, .spread = 0.05F, .polarized = 0.0F, .behind = 0.0F}
    };
}

auto solved_rows(const Compute_harness& harness, Extent grid) -> std::array<std::expected<id<MTLTexture>, Compute_error>, 2> {
    constexpr float bend = 0.004F;
    const auto along = [](std::uint32_t index, std::uint32_t width, float bent) static {
        const std::array at{static_cast<float>(index % width), static_cast<float>(index / width)};
        const std::array across{bent * at[0] / texels_per_row, 1.0F / texels_per_row};
        return std::array{at, across};
    };
    const auto drawn = [&](auto texel) {
        const auto values =
            std::views::indices(grid.width * grid.height) | std::views::transform([&](std::uint32_t index) { return texel(along(index, grid.width, bend)); }) | std::ranges::to<std::vector>();
        return texels_of(harness, grid.size(), values);
    };
    return {
        drawn([](const auto& held) static {
            const auto& [at, across] = held;
            return std::array{(at[1] / texels_per_row) + (0.5F * bend * at[0] * at[0] / texels_per_row), at[0] / texels_per_row, 0.0F, 0.0F};
        }),
        drawn([](const auto& held) static { return std::array{held[1][0], held[1][1], 1.0F / texels_per_row, 1.0F}; })
    };
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto mosaic_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const imaging_mosaic_grid lattice{
        .columns = fitted(extent.width, piece_side), .rows = fitted(extent.height, piece_side), .cuts = {.scatter = 1.0F, .exponent = 2.0F, .wander = 0.0F, .seed = default_seed(0U)}
    };
    const Extent table{.width = lattice.columns + (2U * imaging_mosaic_margin), .height = lattice.rows + (2U * imaging_mosaic_margin)};
    const Extent strips{.width = (extent.width + imaging_mosaic_strip - 1U) / imaging_mosaic_strip, .height = extent.height};
    return lift(
        [&](id<MTLBuffer> laying, id<MTLBuffer> setting, id<MTLBuffer> sums, id<MTLTexture> pieces, id<MTLTexture> edges, id<MTLTexture> colors, id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                return {
                    kernel({.entry = "imaging_mosaic_lattice"}, extent, pieces, {edges}, {laying}),
                    test::metal::Fill{.buffer = sums},
                    kernel({.entry = "imaging_mosaic_sums"}, strips, source, {pieces}, {sums}),
                    kernel({.entry = "imaging_mosaic_colors"}, table, colors, {}, {sums}),
                    kernel({.entry = "imaging_mosaic"}, extent, output, {source, pieces, edges, colors}, {setting})
                };
            };
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(lattice)),
        harness.upload(std::views::single(lamplit_setting())),
        harness.buffer(std::size_t{table.width} * table.height * sizeof(imaging_mosaic_sum)),
        plane_of(harness, extent, MTLPixelFormatR32Uint),
        plane_of(harness, extent, MTLPixelFormatRGBA16Float),
        plane_of(harness, table, MTLPixelFormatRGBA16Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto tesserae_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    const auto scaled = [](std::uint32_t pixels) static { return static_cast<std::uint32_t>(std::ceil(texels_per_row * static_cast<float>(pixels) / piece_side)); };
    const Extent grid{.width = scaled(extent.width), .height = scaled(extent.height)};
    const imaging_mosaic_laying laying{
        .extent = {.x = static_cast<float>(extent.width), .y = static_cast<float>(extent.height)},
        .half_extent = {},
        .columns = grid.width,
        .rows = grid.height,
        .stagger = 0.0F,
        .reach = 0.75F * std::hypot(piece_side, piece_side),
        .fitting = {.settled = 1.0F, .fitted = 0.5F, .slack = 0.15F}
    };
    const auto [phases, waves] = solved_rows(harness, grid);
    return lift(
        [&](id<MTLBuffer> record, id<MTLTexture> solved, id<MTLTexture> wave, id<MTLTexture> sites, id<MTLTexture> settled, id<MTLTexture> owners, id<MTLTexture> pieces, id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> contours) -> std::vector<Step> {
                return {
                    kernel({.entry = "imaging_mosaic_rows"}, grid, sites, {solved, wave}, {record}),
                    kernel({.entry = "imaging_mosaic_owners"}, grid, owners, {sites}, {record}),
                    kernel({.entry = "imaging_mosaic_settled"}, grid, settled, {sites, owners, contours, contours}, {record}),
                    kernel({.entry = "imaging_mosaic_owners"}, grid, owners, {settled}, {record}),
                    kernel({.entry = "imaging_mosaic_tesserae"}, extent, pieces, {output, settled, owners}, {record})
                };
            };
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(laying)),
        phases,
        waves,
        plane_of(harness, grid, MTLPixelFormatRGBA32Uint),
        plane_of(harness, grid, MTLPixelFormatRGBA32Uint),
        plane_of(harness, grid, MTLPixelFormatR32Uint),
        plane_of(harness, extent, MTLPixelFormatR32Uint),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

auto glyph_page_workload(const Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, Compute_error> {
    const Extent extent = extent_of(state);
    constexpr std::uint32_t side = 16U;
    constexpr Extent characters{.width = 12U, .height = 8U};
    constexpr Extent sheet{.width = characters.width * side, .height = characters.height * side};
    const imaging_glyph_page page{
        .text = {1.0F, 1.0F, 1.0F, 1.0F},
        .paper = {0.0F, 0.0F, 0.0F, 0.65F},
        .luminance = rec709_luminance,
        .coloring = glyph_coloring_code_input,
        .saturation = 0.0F,
        .jitter = 0.1F,
        .shaping = 1.0F,
        .evenness = 0.5F,
        .follow = 0.0F,
        .cell = {.x = static_cast<float>(side), .y = static_cast<float>(side)},
        .side = side,
        .count = characters.width * characters.height,
        .areas = imaging_glyph_areas,
        .seed = default_seed(0U)
    };
    const Extent cells{.width = std::max(1U, extent.width / side), .height = std::max(1U, extent.height / side)};
    const Extent parts{.width = cells.width * page.areas, .height = cells.height * page.areas};
    const Extent strip{.width = parts.width, .height = extent.height};
    const Extent shapes{.width = page.count, .height = ((page.areas * page.areas) + 3U) / 4U};
    const Extent row{.width = page.count, .height = 1U};
    return lift(
        [&](id<MTLBuffer> record,
            id<MTLTexture> atlas,
            id<MTLTexture> rows,
            id<MTLTexture> means,
            id<MTLTexture> shape,
            id<MTLTexture> tones,
            id<MTLTexture> choices,
            id<MTLTexture> inks,
            id<MTLTexture> output) {
            const auto frame = [&](id<MTLTexture> source) -> std::vector<Step> {
                return {
                    kernel({.entry = "imaging_area_mean"}, strip, rows, {source}),
                    kernel({.entry = "imaging_area_mean"}, parts, means, {rows}),
                    kernel({.entry = "imaging_glyph_shapes"}, shapes, shape, {atlas}, {record}),
                    kernel({.entry = "imaging_glyph_ranks"}, row, tones, {shape}, {record}),
                    kernel({.entry = "imaging_glyph_choices"}, cells, choices, {inks, means, shape, tones}, {record}),
                    kernel({.entry = "imaging_glyph_tiles"}, extent, output, {source, atlas, choices, inks}, {record})
                };
            };
            return sampled_workload(harness, extent, output, {.alpha = metal_pixel_alpha_premultiplied}, frame);
        },
        harness.upload(std::views::single(page)),
        image_of(harness, sheet, 2U),
        plane_of(harness, strip, MTLPixelFormatRGBA16Float),
        plane_of(harness, parts, MTLPixelFormatRGBA16Float),
        plane_of(harness, shapes, MTLPixelFormatRGBA16Float),
        plane_of(harness, Extent{.width = page.count, .height = 2U}, MTLPixelFormatRGBA32Float),
        plane_of(harness, cells, MTLPixelFormatRGBA32Float),
        plane_of(harness, cells, MTLPixelFormatRGBA16Float),
        plane_of(harness, extent, MTLPixelFormatRGBA32Float));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_painting(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    register_workload(context, "imaging/painting/mosaic", mosaic_workload);
    register_workload(context, "imaging/painting/tesserae", tesserae_workload);
    register_workload(context, "imaging/painting/glyph_page", glyph_page_workload);
}

}
