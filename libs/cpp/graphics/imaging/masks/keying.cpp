#include "keying.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::Record;
using scheduling::supplies;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_peak_key& key, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return scheduling::every(scheduling::sized(request), supplies(request, imaging_peak_key_role_picture, "picture"), within_limits(key)).transform([&] {
        Plan plan{request, imaging_peak_key_role_matte};
        const auto content = plan.picture(scheduling_format_rg16_float);
        const auto longest = std::max(content.extent[0], content.extent[1]);
        const auto widest = std::max(1U, static_cast<std::uint32_t>(std::min(std::ceil(key.size), static_cast<float>(longest))));
        const auto light = plan.run({.function = "imaging_peak_key"}, content, {.resources = {plan.supplied(imaging_peak_key_role_picture)}, .records = {Record{key}}});
        const auto levels = downsampled(plan, light, content, static_cast<std::uint32_t>(std::bit_width(widest)) + 1U);
        const auto brightest = reduced(plan, light, content, most_levels(content) - 1U, {.reduction = imaging_pyramid_reduction_greatest});
        plan.output(
            {.function = "imaging_peak_key"}, as_role(imaging_peak_key_role_matte, plan.picture(scheduling_format_r16_unorm)), {.resources = {light, levels, brightest}, .records = {Record{key}}});
        return plan;
    });
}

}

SCHEDULING_PLAN(imaging_peak_key, imaging_peak_key, key)

}
