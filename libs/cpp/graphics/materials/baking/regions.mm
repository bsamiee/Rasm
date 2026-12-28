#include "regions.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>

#include "graphics/imaging/relief/measurement.h"
#include "graphics/materials/layouts/unit_list.h"
#include "graphics/scheduling/operations.hpp"
#include "graphics/scheduling/plan.hpp"

using graphics::scheduling::Bound;
using graphics::scheduling::planner_of;
using graphics::scheduling::Range;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto texels_per_region = 16UZ;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto label_regions(Recorder& recorder, id<MTLTexture> values, Region_rule rule) -> Region_labels {
    const auto width = static_cast<std::uint32_t>(recorder.domain.raster.width);
    const auto height = static_cast<std::uint32_t>(recorder.domain.raster.height);
    const auto bit = [](imaging_region_role role) static { return std::uint64_t{1U} << role; };
    rule.step = rule.step > 0.0F ? rule.step : INFINITY;
    rule.capacity = rule.capacity > 0U ? std::min(rule.capacity, width * height) + 1U : 0U;
    const imaging_region_search search{.domain = recorder.domain.relief, .rule = rule, .stock = {}};
    std::array<Bound, imaging_region_role_regions + 1U> bound{};
    bound[imaging_region_role_values].resource = values;
    recorder.run(
        {.planner = planner_of(imaging_regions_plan),
            .record = &search,
            .request = {.width = width, .height = height, .wanted = bit(imaging_region_role_labels) | bit(imaging_region_role_pieces) | bit(imaging_region_role_regions)},
            .resources = bound});
    return {
        .labels = static_cast<id<MTLTexture>>(bound[imaging_region_role_labels].resource),
        .pieces = static_cast<id<MTLBuffer>>(bound[imaging_region_role_pieces].resource),
        .regions = static_cast<id<MTLBuffer>>(bound[imaging_region_role_regions].resource)
    };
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
