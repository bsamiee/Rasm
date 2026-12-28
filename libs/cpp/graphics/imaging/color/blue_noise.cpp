#include "blue_noise.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>

#include "blue_noise.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pass_record(const imaging_noise_mask& mask, std::uint32_t first, std::uint32_t steps) -> Record {
    return Record{Noise_mask_parameters{.domain = mask.domain, .frames = mask.frames, .seed = mask.seed, .first = first, .steps = steps, .spread = mask.spread, .persistence = mask.persistence}};
}

auto planned(const imaging_noise_mask& mask, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within("width", request.width, 1.0, noise_mask_limit_texels),
        within("height", request.height, 1.0, noise_mask_limit_texels / request.width),
        within("frames", mask.frames, 1.0, request.height))
        .and_then([&] { return within("height", request.height, request.height / mask.frames * mask.frames, request.height / mask.frames * mask.frames); })
        .and_then([&] { return every(within("spread", mask.spread, least_normal, greatest_finite), within("persistence", mask.persistence, least_normal, greatest_finite)); })
        .transform([&] {
            Plan plan{request, imaging_noise_mask_role_mask};
            const auto content = plan.picture(scheduling_format_rgba32_float);
            const auto ranks = as_role(imaging_noise_mask_role_ranks, content);
            const auto order = plan.holds(imaging_noise_mask_role_ranks) ? plan.supplied(imaging_noise_mask_role_ranks, content) : ranked_noise(plan, mask, ranks);
            noise_values(plan, mask, order, as_role(imaging_noise_mask_role_mask, content));
            return plan;
        });
}

}

auto ranked_noise(Plan& plan, const imaging_noise_mask& mask, const scheduling_resource& ranks) -> Resource {
    const auto texels = ranks.extent[0] * ranks.extent[1];
    const auto steps = std::clamp<std::uint32_t>(noise_mask_limit_visits / texels - 1U, 1U, noise_mask_limit_steps);
    const auto order = ranks.source == scheduling_source_caller ? plan.result(ranks.role, ranks) : plan.scratch(ranks);
    std::ranges::for_each(std::views::indices(texels) | std::views::stride(steps), [&](std::uint32_t first) {
        plan.update({.function = "noise_mask_ranks", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_groups, .group = {noise_mask_limit_threads, 1U, 1U}},
            order,
            {.records = {pass_record(mask, first, std::min(steps, texels - first))}});
    });
    return order;
}

auto noise_values(Plan& plan, const imaging_noise_mask& mask, Resource ranks, const scheduling_resource& values) -> Resource {
    return plan.run({.function = "noise_mask_values"}, values, {.resources = {ranks}, .records = {pass_record(mask, 0U, 0U)}});
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_noise_mask_plan(const imaging_noise_mask* mask, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*mask, *request); }, storage, size, refusal);
}
