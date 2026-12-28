#include "sky_segmentation.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Heading : std::uint32_t { right, left, down, up };

// --- [OPERATIONS] ----------------------------------------------------------------------

auto swept(Plan& plan, Resource coarse, const scheduling_resource& cells, float retention) -> Resource {
    constexpr std::array round{Heading::down, Heading::right, Heading::left, Heading::up};
    constexpr std::array headings{round, round};
    return std::ranges::fold_left(headings | std::views::join, Resource::none, [&](Resource reached, Heading heading) {
        const auto across = heading == Heading::right || heading == Heading::left;
        const scheduling_pass pass{
            .function = "sky_sweep",
            .grid = {across ? 1U : cells.extent[0], across ? cells.extent[1] : 1U, 1U},
            .cut = scheduling_axis_flags_all,
            .weight = static_cast<float>(across ? cells.extent[0] : cells.extent[1])
        };
        return plan.run(pass, cells, {.resources = {coarse, reached}, .records = {Record{Sky_sweep{.axis = std::to_underlying(heading), .retention = retention}}}});
    });
}

auto planned(const imaging_sky& sky, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto analysis_side = 1080U;
    constexpr auto profile_texels = 4U;
    return within("band", sky.band, 0.001, 1.0).and_then([&] { return within("retention", sky.retention, 0.0, 1.0); }).transform([&] {
        Plan plan{request, imaging_sky_role_sky};
        const auto content = plane(scheduling_format_rgba16_float, request.width, request.height);
        const auto picture = plan.supplied(imaging_sky_role_picture, plane(scheduling_format_any, request.width, request.height));
        const auto matte = plan.supplied(imaging_sky_role_matte, plane(scheduling_format_any, 0U, 0U));
        const auto profile = plan.run({.function = "sky_profile", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups, .group = {sky_profile_threads, 1U, 1U}},
            as_role(imaging_sky_role_profile, plane(scheduling_format_rgba32_float, profile_texels, 1U)),
            {.resources = {picture, matte}, .records = {Record{Sky_profile{.band = sky.band}}}});
        const auto halvings = static_cast<std::uint32_t>(std::bit_width((std::max(std::min(request.width, request.height), 1U) - 1U) / analysis_side));
        const auto small = plane(content.format, pyramid_level_side(request.width, halvings), pyramid_level_side(request.height, halvings));
        const auto cells = plane(content.format, (small.extent[0] + sky_coarse_stride - 1U) / sky_coarse_stride, (small.extent[1] + sky_coarse_stride - 1U) / sky_coarse_stride);
        const auto source = reduced(plan, picture, content, halvings, {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture});
        const auto key = plan.run({.function = "sky_key"}, small, {.resources = {source, profile, matte}});
        const auto coarse = plan.run({.function = "sky_coarse"}, cells, {.resources = {key}});
        const auto edge = plan.run({.function = "sky_matte"}, small, {.resources = {source, key, swept(plan, coarse, cells, sky.retention)}});
        plan.output({.function = "sky_refine"}, as_role(imaging_sky_role_sky, plane(scheduling_format_r16_float, request.width, request.height)), {.resources = {picture, edge}});
        return plan;
    });
}

}

}

#pragma clang assume_nonnull end

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_sky_plan(const imaging_sky* sky, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*sky, *request); }, storage, size, refusal);
}
