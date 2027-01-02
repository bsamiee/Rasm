#include "kuwahara.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <expected>

#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/analysis/structure_tensor.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::imaging {

namespace {

using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_kuwahara& kuwahara, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return scheduling::every(scheduling::sized(request), scheduling::supplies(request, imaging_kuwahara_role_picture, "picture"), within_limits(kuwahara)).transform([&] {
        Plan plan{request, imaging_kuwahara_role_finished};
        const auto picture = plan.supplied(imaging_kuwahara_role_picture);
        const auto labels = plan.supplied(imaging_kuwahara_role_labels);
        const auto numbers = plan.supplied(imaging_kuwahara_role_numbers);
        const auto finished = plan.picture();
        const auto full = plan.picture(scheduling_format_rgba16_float);
        constexpr auto finest = 8.0F;
        const auto radius = kuwahara.radius * static_cast<float>(std::min(request.width, request.height));
        const auto steps = labels == Resource::none && numbers == Resource::none ? static_cast<std::uint32_t>(std::ilogb(std::max(radius / finest, 1.0F))) : 0U;
        const auto content = level_of(full, steps);
        const auto read = reduced(plan, picture, full, steps, {});
        const auto map = scheduling::plane(scheduling_format_any, 0U, 0U);
        const auto given = plan.supplied(imaging_kuwahara_role_form, map);
        const auto deviation = kuwahara.uniformity * static_cast<float>(std::min(content.extent[0], content.extent[1]));
        const auto along = kuwahara.eccentricity == 0.0F || given != Resource::none ? given : form(plan, read, content, deviation);
        const bool whole = steps == 0U && kuwahara.hold == 0.0F;
        const Record record{kuwahara};
        const auto flat = plan.run(
            {.function = "imaging_kuwahara_flatten"}, whole ? finished : content, {.resources = {read, along, plan.supplied(imaging_kuwahara_role_radii, map), labels, numbers}, .records = {record}});
        plan.deliver(imaging_kuwahara_role_finished, whole ? flat : plan.run({.function = "imaging_kuwahara_widen"}, finished, {.resources = {picture, flat}, .records = {record}}));
        return plan;
    });
}

}

SCHEDULING_PLAN(imaging_kuwahara, imaging_kuwahara, kuwahara)

}
