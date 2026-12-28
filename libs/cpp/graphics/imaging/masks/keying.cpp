#include "keying.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/limits.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::Record;
using scheduling::supplies;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_peak_key& key, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return supplies(request, imaging_peak_key_role_picture, "picture").and_then([&] { return within_limits(key); }).transform([&] {
        Plan plan{request, imaging_peak_key_role_matte};
        const auto content = plan.picture(scheduling_format_rg16_float);
        const auto longest = std::max(content.extent[0], content.extent[1]);
        const auto widest = std::clamp<std::uint32_t>(static_cast<std::uint32_t>(std::min(std::ceil(key.size), static_cast<float>(longest))), 1U, longest);
        Imaging_pyramid greatest{};
        greatest.reduction = pyramid_reduction_greatest;
        const auto light = plan.run({.function = "imaging_peak_key"}, content, {.resources = {plan.supplied(imaging_peak_key_role_picture)}, .records = {Record{key}}});
        const auto levels = downsampled(plan, light, content, static_cast<std::uint32_t>(std::bit_width(widest)) + 1U);
        const auto brightest = reduced(plan, light, content, most_levels(content) - 1U, greatest);
        plan.output({.function = "imaging_peak_key"},
            as_role(imaging_peak_key_role_matte, plan.picture(scheduling_format_r16_unorm)),
            {.resources = {light, levels, brightest}, .records = {Record{key}}});
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_peak_key_plan(const imaging_peak_key* key, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*key, *request); }, storage, size, refusal);
}

}
