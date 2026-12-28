#include "foreground.h"

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <vector>

#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_foreground& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto coarse_level = 5U;
    constexpr auto greatest = double{std::numeric_limits<float>::max()};
    return within("smoothness", double{settings.smoothness}, double{std::numeric_limits<float>::min()}, greatest)
        .and_then([&] { return within("edge_weight", double{settings.edge_weight}, 0.0, greatest); })
        .and_then([&] { return within("sweeps", settings.sweeps, 1.0, 64.0); })
        .transform([&] {
            Plan plan{request, imaging_foreground_role_cutout};
            const auto any = plane(scheduling_format_any, request.width, request.height);
            const auto light = plane(scheduling_format_rgba32_float, request.width, request.height);
            const auto picture = plan.required(imaging_foreground_role_picture, any);
            const auto matte = plan.required(imaging_foreground_role_matte, any);
            const auto sweeps = std::views::indices(static_cast<std::uint32_t>(std::bit_width(std::max(request.width, request.height))))
                                | std::views::reverse
                                | std::views::transform([&](std::uint32_t level) { return std::views::repeat(level, level > coarse_level ? 3U * settings.sweeps : settings.sweeps); })
                                | std::views::join
                                | std::ranges::to<std::vector>();
            const auto parted = std::ranges::fold_left(std::views::indices(sweeps.size()), std::vector{picture, picture}, [&](const std::vector<scheduling::Resource>& held, std::size_t turn) {
                const bool last = turn + 1U == sweeps.size();
                const auto extent = level_of(light, sweeps[turn]);
                const std::vector outputs{last ? as_role(imaging_foreground_role_subject, extent) : extent, last ? as_role(imaging_foreground_role_backdrop, extent) : extent};
                const Record record{Foreground_estimate{.smoothness = settings.smoothness, .edge_weight = settings.edge_weight, .refined = turn > 0U ? 1U : 0U}};
                return plan.run({.function = "imaging_foreground_estimate"}, outputs, {.resources = {picture, matte, held[0], held[1]}, .records = {record}});
            });
            plan.output({.function = "imaging_foreground_matted"}, as_role(imaging_foreground_role_cutout, any), {.resources = {parted[0], matte}});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_foreground_plan(const imaging_foreground* foreground, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*foreground, *request); }, storage, size, refusal);
}
