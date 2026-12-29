#include "sky_segmentation.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>

#include "foreground.h"
#include "foreground.hxx"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Heading : std::uint8_t { right, left, down, up };

// --- [OPERATIONS] ----------------------------------------------------------------------

auto swept(Plan& plan, Resource coarse, const scheduling_resource& cells, const imaging_sky& sky) -> Resource {
    constexpr std::array round{Heading::down, Heading::right, Heading::left, Heading::up};
    constexpr std::array headings{round, round};
    return std::ranges::fold_left(headings | std::views::join, Resource::none, [&](Resource reached, Heading heading) {
        const auto across = heading == Heading::right || heading == Heading::left;
        const scheduling_pass pass{
            .function = "imaging_sky_sweep",
            .grid = {across ? 1U : cells.extent[0], across ? cells.extent[1] : 1U, 1U},
            .cut = scheduling_axis_flags_all,
            .weight = static_cast<float>(across ? cells.extent[0] : cells.extent[1])
        };
        return plan.run(pass, cells, {.resources = {coarse, reached}, .records = {Record{sky}, Record{std::uint32_t{std::to_underlying(heading)}}}});
    });
}

auto planned(const imaging_sky& sky, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto analysis_side = 1080U;
    constexpr auto profile_texels = 4U;
    constexpr auto window_texels = 32.0F;
    return within_limits(sky, sky.band, sky.retention).transform([&] {
        Plan plan{request, imaging_sky_role_sky};
        const auto content = plan.picture(scheduling_format_rgba16_float);
        const auto picture = plan.supplied(imaging_sky_role_picture);
        const auto matte = plan.supplied(imaging_sky_role_matte, plane(scheduling_format_any, 0U, 0U));
        const auto profile = plan.run({.function = "imaging_sky_profile", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups, .group = {imaging_sky_profile_threads, 1U, 1U}},
            as_role(imaging_sky_role_profile, plane(scheduling_format_rgba32_float, profile_texels, 1U)),
            {.resources = {picture, matte}, .records = {Record{sky}}});
        const auto halvings = static_cast<std::uint32_t>(std::bit_width((std::max(std::min(request.width, request.height), 1U) - 1U) / analysis_side));
        const auto small = level_of(content, halvings);
        const auto cells =
            plane(content.format, (small.extent[0] + imaging_sky_coarse_stride - 1U) / imaging_sky_coarse_stride, (small.extent[1] + imaging_sky_coarse_stride - 1U) / imaging_sky_coarse_stride);
        const auto source = reduced(plan, picture, content, halvings, {.reduction = imaging_pyramid_reduction_mean, .reading = imaging_pyramid_reading_picture});
        const auto key = plan.run({.function = "imaging_sky_key"}, small, {.resources = {source, profile, matte}});
        const auto coarse = plan.run({.function = "imaging_sky_coarse"}, cells, {.resources = {key}});
        const auto rough = plan.run({.function = "imaging_sky_matte"}, plane(scheduling_format_r16_float, small.extent[0], small.extent[1]), {.resources = {key, swept(plan, coarse, cells, sky)}});
        const auto side = static_cast<float>(std::min(request.width, request.height));
        const imaging_foreground edge{.reach = static_cast<float>(1U << halvings) / side, .tolerance = 0.02F, .subject = 0.03F, .backdrop = 0.97F};
        fit_coverage(plan, edge, window_texels, {.picture = picture, .matte = rough}, plan.result(imaging_sky_role_sky, plan.picture(scheduling_format_r16_float)));
        return plan;
    });
}

}

#pragma clang assume_nonnull end

extern "C" auto imaging_sky_plan(const imaging_sky* sky, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*sky, *request); }, storage, size, refusal);
}

}
