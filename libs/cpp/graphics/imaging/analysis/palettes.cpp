#include "palettes.hpp"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "palettes.h"
#include "ranks.h"
#include "ranks.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Samples {
    scheduling_resource content;
    Resource picture;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto rows(const imaging_palette& palette, std::uint32_t count) -> scheduling_resource { return plane(scheduling_format_rgba32_float, palette.count, count); }

auto sampled(Plan& plan, Resource quantities, const scheduling_resource& content, std::uint32_t most) -> Samples {
    const auto [width, height, _] = content.extent;
    const auto thinned = [&] {
        const auto across = std::clamp(static_cast<std::uint32_t>(std::lround(std::sqrt(static_cast<double>(most) * width / height))), 1U, std::min(width, most));
        const auto image = plane(scheduling_format_rgba32_float, across, std::clamp(most / across, 1U, height));
        return Samples{.content = image, .picture = plan.run({.function = "imaging_palette_samples"}, image, {.resources = {quantities}})};
    };
    return most == 0U || std::uint64_t{width} * height <= most ? Samples{.content = content, .picture = quantities} : thinned();
}

auto fitted(Plan& plan, const Samples& samples, const imaging_palette& palette, const scheduling_resource& table) -> Resource {
    const auto shares = std::views::indices(palette.count)
                        | std::views::transform([&](std::uint32_t at) { return (static_cast<float>(at) + 0.5F) / static_cast<float>(palette.count); })
                        | std::ranges::to<std::vector>();
    const auto seeds = ranked(plan, samples.picture, samples.content, {.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_greatest, .colors = 1U});
    return std::ranges::fold_left(std::views::indices(palette.turns), seeds, [&](Resource held, std::uint32_t turn) {
        const auto sums = plan.scratch(scheduling::buffer(std::uint64_t{palette.count} * sizeof(imaging_palette_sums), true));
        plan.update(
            {.function = "imaging_palette_gather", .grid = {samples.content.extent[0], samples.content.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(palette.count)},
            sums,
            {.resources = {samples.picture, held}, .records = {Record{palette}}});
        return plan.run({.function = "imaging_palette_means"}, turn + 1U == palette.turns ? table : rows(palette, 2U), {.resources = {held, sums}, .records = {Record{palette}}});
    });
}

auto planned(const imaging_palette& palette, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("count", palette.count, 1.0, imaging_palette_limit).and_then([&] { return within("turns", palette.turns, 1.0, imaging_palette_turn_limit); }).transform([&] {
        Plan plan{request, imaging_palette_role_palette};
        const auto content = plane(scheduling_format_any, request.width, request.height);
        const auto quantities = plan.supplied(imaging_palette_role_quantities, content);
        const auto table = fitted(plan, sampled(plan, quantities, content, palette.samples), palette, as_role(imaging_palette_role_palette, rows(palette, 2U)));
        plan.output({.function = "imaging_palette_entries"}, as_role(imaging_palette_role_entries, rows(palette, 1U)), {.resources = {table}, .records = {Record{palette}}});
        plan.output({.function = "imaging_palette_labels", .weight = static_cast<float>(palette.count)},
            as_role(imaging_palette_role_labels, plane(scheduling_format_rgba32_float, request.width, request.height)),
            {.resources = {quantities, table}, .records = {Record{palette}}});
        return plan;
    });
}

}

auto clustered(Plan& plan, Resource quantities, const scheduling_resource& content, const imaging_palette& palette) -> Resource {
    return fitted(plan, sampled(plan, quantities, content, palette.samples), palette, rows(palette, 2U));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_palette_plan(const imaging_palette* palette, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*palette, *request); }, storage, size, refusal);
}
