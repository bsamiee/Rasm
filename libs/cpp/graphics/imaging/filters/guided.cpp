#include "guided.hxx"

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <optional>
#include <span>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "guided.h"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::around;
using scheduling::as_role;
using scheduling::constant;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_guided_filter& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within_limits(settings, settings.tolerance, settings.radius, settings.reduction, settings.guide.color, settings.guide.black).transform([&] {
        Plan plan{request, imaging_guided_role_smoothed};
        const auto any = plan.picture(scheduling_format_any);
        const auto picture = plan.required(imaging_guided_role_picture, any);
        const auto guide = plan.holds(imaging_guided_role_guide) ? plan.required(imaging_guided_role_guide, any_size(any)) : picture;
        const Guided_pictures pictures{.picture = picture, .guide = guide, .weights = plan.supplied(imaging_guided_role_weights, any_size(any))};
        plan.deliver(imaging_guided_role_smoothed, guided(plan, settings, pictures, as_role(imaging_guided_role_smoothed, any)));
        return plan;
    });
}

}

auto guided(Plan& plan, const imaging_guided_filter& filter, const Guided_pictures& pictures, std::optional<scheduling_resource> output) -> Resource {
    const auto reduction = filter.reduction != 0U ? filter.reduction : std::clamp(std::bit_floor(filter.radius / 4U), 1U, 4U);
    const auto cells = [reduction](std::uint32_t length) { return 1U + (length - 1U) / reduction; };
    const auto radius = static_cast<std::uint16_t>(cells(filter.radius));
    const bool scalar = filter.scalar != 0U;
    const bool colored = filter.guide.color > 0.0F;
    const auto layers = [&](std::uint32_t count) {
        const auto whole = plan.picture(scheduling_format_rgba32_float);
        auto content = scheduling::planes(whole.format, cells(whole.extent[0]), cells(whole.extent[1]), count);
        content.step = reduction;
        return content;
    };
    const auto coefficients = scalar ? 1U : colored ? 4U : 2U;
    const auto sums = layers(coefficients + (colored ? 3U : 1U));
    const Record settings{imaging_guided{.guide = filter.guide, .tolerance = filter.tolerance * filter.tolerance, .radius = static_cast<float>(radius)}};
    const auto pass = [&](std::span<const char> function, const scheduling_resource& result, std::initializer_list<Resource> reads, Reach reach, bool fitted = false) {
        return plan.run({.function = function.data()},
            result,
            {.resources = reads,
                .records = {settings},
                .constants =
                    {constant(imaging_guided_constant_scalar, scalar),
                        constant(imaging_guided_constant_colored, colored),
                        constant(imaging_guided_constant_column, reach.across == 0U && reach.down > 0U),
                        constant(imaging_guided_constant_fitted, fitted)},
                .reach = std::vector(reads.size(), reach)});
    };
    const auto average = [&](Resource input, const scheduling_resource& source, const scheduling_resource& result) {
        const auto rows = pass("imaging_guided_average", source, {input}, {.across = radius});
        return pass("imaging_guided_average", result, {rows}, {.down = radius}, source.extent[2] != result.extent[2]);
    };
    const auto measured = pass("imaging_guided_moments", sums, {pictures.picture, pictures.guide, pictures.weights}, around(static_cast<std::uint16_t>(reduction)));
    const auto lines = layers(coefficients);
    const auto averaged = average(measured, sums, output ? lines : sums);
    return output ? pass("imaging_guided", *output, {pictures.guide, average(averaged, lines, lines)}, around(1U)) : averaged;
}

SCHEDULING_PLAN(imaging_guided_filter, imaging_guided_filter, filter)

}
