#include "guided.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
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
    constexpr auto smallest = double{std::numeric_limits<float>::min()};
    constexpr auto greatest = double{std::numeric_limits<float>::max()};
    const auto variance = settings.tolerance * settings.tolerance;
    return within("tolerance", double{variance}, smallest, greatest)
        .and_then([&] { return within("radius", settings.radius, 1.0, 16384.0); })
        .and_then([&] { return within("reduction", settings.reduction, 0.0, 16384.0); })
        .and_then([&] { return within("guide.color", double{settings.guide.color}, 0.0, greatest); })
        .and_then([&] { return within("guide.black", double{settings.guide.black}, 0.0, greatest); })
        .transform([&] {
            Plan plan{request, imaging_guided_role_smoothed};
            const auto any = plane(scheduling_format_any, request.width, request.height);
            const auto reduction = settings.reduction != 0U ? settings.reduction : imaging_guided_reduction(settings.radius);
            const bool scalar = settings.scalar != 0U;
            const bool colored = settings.guide.color > 0.0F;
            const Record record{Imaging_guided{.guide = settings.guide, .tolerance = variance, .radius = static_cast<float>(1U + (settings.radius - 1U) / reduction)}};
            const auto averages = [&](std::uint32_t layers) {
                auto content = plane(scheduling_format_rgba32_float, 1U + (request.width - 1U) / reduction, 1U + (request.height - 1U) / reduction);
                content.kind = scheduling_resource_kind_planes;
                content.extent[2] = layers;
                content.step = reduction;
                return content;
            };
            const auto pass = [&](const char* function, const scheduling_resource& output, std::vector<Resource> reads, Averaging averaging = {}) {
                const auto stated = [](imaging_guided_constant index, bool value) static {
                    return scheduling_constant{.index = index, .value = value ? 1U : 0U, .type = scheduling_constant_type_bool};
                };
                const std::array constants{
                    stated(imaging_guided_constant_scalar, scalar),
                    stated(imaging_guided_constant_colored, colored),
                    stated(imaging_guided_constant_column, averaging.down),
                    stated(imaging_guided_constant_fitted, averaging.fitted)
                };
                return plan.run({.function = function, .constants = constants.data(), .constant_count = constants.size()}, output, {.resources = std::move(reads), .records = {record}});
            };
            const auto moments = averages(scalar ? (colored ? 4U : 2U) : (colored ? 7U : 3U));
            const auto lines = averages(scalar ? 1U : (colored ? 4U : 2U));
            const auto picture = plan.required(imaging_guided_role_picture, any);
            const auto guide = plan.holds(imaging_guided_role_guide) ? plan.required(imaging_guided_role_guide, any_size(any)) : picture;
            const auto measured = pass("imaging_guided_moments", moments, {picture, guide, plan.supplied(imaging_guided_role_weights, any_size(any))});
            const auto across = pass("imaging_guided_average", moments, {measured});
            const auto fitted = pass("imaging_guided_average", lines, {across}, {.down = true, .fitted = true});
            const auto smoothed = pass("imaging_guided_average", lines, {fitted});
            const auto finished = pass("imaging_guided_average", lines, {smoothed}, {.down = true});
            pass("imaging_guided", as_role(imaging_guided_role_smoothed, any), {guide, finished});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_guided_filter_plan(const imaging_guided_filter* filter, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*filter, *request); }, storage, size, refusal);
}
