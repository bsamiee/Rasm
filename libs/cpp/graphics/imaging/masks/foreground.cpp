#include "foreground.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_foreground& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto coarse_level = 5U;
    return every(within("smoothness", double{settings.smoothness}, least_normal, greatest_finite),
        within("edge_weight", double{settings.edge_weight}, 0.0, greatest_finite),
        within("sweeps", settings.sweeps, 1.0, 64.0))
        .transform([&] {
            Plan plan{request, imaging_foreground_role_cutout};
            const auto any = plan.picture(scheduling_format_any);
            const auto light = plan.picture(scheduling_format_rgba32_float);
            const auto picture = plan.required(imaging_foreground_role_picture, any);
            const auto matte = plan.required(imaging_foreground_role_matte, any);
            const auto sweeps = std::views::indices(static_cast<std::uint32_t>(std::bit_width(std::max(request.width, request.height))))
                                | std::views::reverse
                                | std::views::transform([&](std::uint32_t level) { return std::views::repeat(level, level > coarse_level ? 3U * settings.sweeps : settings.sweeps); })
                                | std::views::join
                                | std::ranges::to<std::vector>();
            constexpr scheduling_pass estimate{.function = "imaging_foreground_estimate"};
            const auto reads = [&](const std::vector<Resource>& held) { return Reads{.resources = {picture, matte, held[0], held[1]}, .records = {Record{settings}}}; };
            const auto parted = std::ranges::fold_left(sweeps | std::views::take(sweeps.size() - 1U), std::vector(2UZ, Resource::none), [&](const std::vector<Resource>& held, std::uint32_t level) {
                const auto smaller = level_of(light, level);
                return plan.run(estimate, std::array{smaller, smaller, scheduling_resource{}}, reads(held));
            });
            const auto cutout = plan.wants(imaging_foreground_role_cutout) ? as_role(imaging_foreground_role_cutout, any) : scheduling_resource{};
            plan.output(estimate, std::array{as_role(imaging_foreground_role_subject, light), as_role(imaging_foreground_role_backdrop, light), cutout}, reads(parted));
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_foreground_plan(const imaging_foreground* foreground, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*foreground, *request); }, storage, size, refusal);
}
