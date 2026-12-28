#include "kuwahara.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <utility>

#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/imaging/analysis/structure_tensor.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto halvings(const imaging_kuwahara& kuwahara, const scheduling_request& request) -> std::uint32_t {
    constexpr auto finest = 8.0F;
    const auto side = static_cast<float>(std::min(request.width, request.height));
    const auto most = std::log2(std::max(side, 1.0F));
    return static_cast<std::uint32_t>(std::clamp(std::floor(std::log2(std::max(kuwahara.radius * side / finest, 1.0F))), 0.0F, most));
}

auto carried(const imaging_kuwahara& kuwahara) -> std::expected<void, scheduling_refusal> {
    constexpr auto flattest = -0.99;
    return every(within("radius", kuwahara.radius, 0.0, 1.0), within("eccentricity", kuwahara.eccentricity, flattest, greatest_finite)).and_then([&] {
        return within("sharpness", kuwahara.sharpness, 0.0, greatest_finite);
    });
}

auto planned(const imaging_kuwahara& kuwahara, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_kuwahara_role_finished};
    return carried(kuwahara).transform([&] {
        const auto picture = plan.supplied(imaging_kuwahara_role_picture);
        const auto labels = plan.supplied(imaging_kuwahara_role_labels);
        const auto numbers = plan.supplied(imaging_kuwahara_role_numbers);
        const auto finished = as_role(imaging_kuwahara_role_finished, plan.picture(scheduling_format_any));
        const auto full = plan.picture(scheduling_format_rgba16_float);
        const auto steps = labels == Resource::none && numbers == Resource::none ? halvings(kuwahara, request) : 0U;
        const auto content = plane(scheduling_format_rgba16_float, pyramid_level_side(request.width, steps), pyramid_level_side(request.height, steps));
        const auto read = reduced(plan, picture, full, steps, {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture, .restraint = 0.0F});
        const auto given = plan.supplied(imaging_kuwahara_role_form);
        const auto deviation = kuwahara.uniformity * static_cast<float>(std::min(content.extent[0], content.extent[1]));
        const auto along = kuwahara.eccentricity == 0.0F || given != Resource::none ? given : form(plan, {{.picture = read}}, content, deviation);
        const bool whole = steps == 0U && kuwahara.hold == 0.0F;
        const auto flat = plan.run({.function = "imaging_kuwahara_flatten"},
            whole ? finished : content,
            {.resources = {read, along, plan.supplied(imaging_kuwahara_role_radii), labels, numbers}, .records = {Record{kuwahara}}});
        plan.output({.function = "imaging_kuwahara_widen"}, whole ? full : finished, {.resources = {picture, flat}, .records = {Record{kuwahara}}});
        return std::move(plan);
    });
}

}

extern "C" auto imaging_kuwahara_plan(const imaging_kuwahara* kuwahara, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*kuwahara, *request); }, storage, size, refusal);
}

}
