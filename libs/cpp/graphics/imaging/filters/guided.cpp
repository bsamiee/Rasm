#include "guided.h"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::constant;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Averaging {
    bool down{};
    bool fitted{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_guided_filter& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto variance = settings.tolerance * settings.tolerance;
    return every(within("tolerance", settings.tolerance, 0x1p-63, 0x1p63),
        within("radius", settings.radius, 1.0, grid_longest_side),
        within("reduction", settings.reduction, 0.0, grid_longest_side),
        within("guide.color", double{settings.guide.color}, 0.0, greatest_finite),
        within("guide.black", double{settings.guide.black}, 0.0, greatest_finite))
        .transform([&] {
            Plan plan{request, imaging_guided_role_smoothed};
            const auto any = plan.picture(scheduling_format_any);
            const auto reduction = settings.reduction != 0U ? settings.reduction : settings.radius >= 16U ? 4U : settings.radius >= 8U ? 2U : 1U;
            const bool scalar = settings.scalar != 0U;
            const bool colored = settings.guide.color > 0.0F;
            const auto cells = static_cast<std::uint16_t>(1U + (settings.radius - 1U) / reduction);
            const auto cell = static_cast<std::uint16_t>(reduction);
            const Record record{Imaging_guided{.guide = settings.guide, .tolerance = variance, .radius = static_cast<float>(cells)}};
            const auto averages = [&](std::uint32_t layers) {
                auto content = plane(scheduling_format_rgba32_float, 1U + (request.width - 1U) / reduction, 1U + (request.height - 1U) / reduction);
                content.kind = scheduling_resource_kind_planes;
                content.extent[2] = layers;
                content.step = reduction;
                return content;
            };
            const auto pass = [&](const char* function, const scheduling_resource& output, const std::vector<Resource>& reads, Reach reach, Averaging averaging = {}) {
                return plan.run({.function = function},
                    output,
                    {.resources = reads,
                        .records = {record},
                        .constants =
                            {constant(imaging_guided_constant_scalar, scalar),
                                constant(imaging_guided_constant_colored, colored),
                                constant(imaging_guided_constant_column, averaging.down),
                                constant(imaging_guided_constant_fitted, averaging.fitted)},
                        .reach = std::vector(reads.size(), reach)});
            };
            const auto moments = averages(scalar ? (colored ? 4U : 2U) : (colored ? 7U : 3U));
            const auto lines = averages(scalar ? 1U : (colored ? 4U : 2U));
            const auto picture = plan.required(imaging_guided_role_picture, any);
            const auto guide = plan.holds(imaging_guided_role_guide) ? plan.required(imaging_guided_role_guide, any_size(any)) : picture;
            const auto measured = pass("imaging_guided_moments", moments, {picture, guide, plan.supplied(imaging_guided_role_weights, any_size(any))}, {.across = cell, .down = cell});
            const auto across = pass("imaging_guided_average", moments, {measured}, {.across = cells});
            const auto fitted = pass("imaging_guided_average", lines, {across}, {.down = cells}, {.down = true, .fitted = true});
            const auto smoothed = pass("imaging_guided_average", lines, {fitted}, {.across = cells});
            const auto finished = pass("imaging_guided_average", lines, {smoothed}, {.down = cells}, {.down = true});
            pass("imaging_guided", as_role(imaging_guided_role_smoothed, any), {guide, finished}, {.across = 1U, .down = 1U});
            return plan;
        });
}

}

extern "C" auto imaging_guided_filter_plan(const imaging_guided_filter* filter, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*filter, *request); }, storage, size, refusal);
}

}
