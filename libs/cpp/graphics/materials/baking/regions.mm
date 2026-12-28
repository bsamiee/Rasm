#include "regions.hpp"

#include <algorithm>
#include <cmath>
#include <vector>

#include "graphics/materials/layouts/unit_list.h"

using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Range;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto texels_per_region = 16UZ;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto label_regions(Recorder& recorder, id<MTLTexture> values, Region_rule rule) -> Region_labels {
    const auto raster = recorder.domain.raster;
    const auto texels = raster.width * raster.height;
    rule.step = rule.step > 0.0F ? rule.step : INFINITY;
    rule.capacity = 1U + static_cast<std::uint32_t>(std::min(texels, rule.capacity > 0U ? std::size_t{rule.capacity} : texels / texels_per_region + 1U));
    const auto lines = std::max(raster.width, raster.height);
    auto& storing = recorder.storing;
    const Region_labels made{
        .labels = storing.image({.format = MTLPixelFormatR32Uint, .extent = raster, .usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageShaderAtomic}),
        .pieces = storing.room<Region_piece>(rule.capacity),
        .regions = storing.room<Region>(rule.capacity)
    };
    const std::vector<Argument> arguments{
        {.slot = 0U, .value = bytes(rule)},
        {.slot = 2U, .value = Range{.buffer = storing.room<std::uint32_t>(raster.height + 1U)}},
        {.slot = 3U, .value = Range{.buffer = made.pieces}},
        {.slot = 4U, .value = Range{.buffer = storing.room<Region_link>(lines * region_seam_lines)}},
        {.slot = 5U, .value = Range{.buffer = made.regions}}
    };
    const auto rows = MTLSizeMake(raster.height, 1U, 1U);
    const auto entries = MTLSizeMake(rule.capacity, 1U, 1U);
    const auto run = [&](const char* kernel, MTLSize grid, double weight = 1.0) { recorder.dispatch(kernel, grid, {values, nil, made.labels}, arguments, weight); };
    const auto across = static_cast<double>(raster.width);
    run("region_runs", rows, across);
    run("region_joins", raster);
    run("region_roots", raster);
    run("region_offsets", MTLSizeMake(1U, 1U, 1U), static_cast<double>(raster.height));
    run("region_numbers", rows, across);
    run("region_seams", MTLSizeMake(lines, rule.diagonal != 0U ? std::size_t{region_seam_lines} : 2UZ, 1U));
    run("region_places", entries);
    run("region_measures", rows, across);
    run("region_shapes", entries);
    return made;
}

auto number_regions(Recorder& recorder, const Region_labels& groups, MTLPixelFormat format) -> id<MTLTexture> {
    const auto raster = recorder.domain.raster;
    const id<MTLTexture> numbers = recorder.image(format, raster);
    recorder.dispatch("imaging_region_texels", raster, {numbers, nil, groups.labels}, {{.slot = 3U, .value = Range{.buffer = groups.pieces}}});
    return numbers;
}

auto lay_regions(Recorder& recorder, const Region_labels& groups) -> id<MTLBuffer> {
    const auto capacity = groups.regions.length / sizeof(Region);
    const id<MTLBuffer> units = recorder.storing.room<material_set_unit>(capacity);
    recorder.dispatch("material_region_units", MTLSizeMake(capacity, 1U, 1U), {}, {{.slot = 0U, .value = Range{.buffer = groups.regions}}, {.slot = 3U, .value = Range{.buffer = units}}});
    return units;
}

auto region_bytes() -> double { return static_cast<double>(sizeof(Region_piece) + sizeof(Region)) / static_cast<double>(texels_per_region); }

}
