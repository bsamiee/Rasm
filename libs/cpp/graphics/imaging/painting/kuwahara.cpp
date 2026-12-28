#include "kuwahara.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>

#include "graphics/imaging/analysis/structure_tensor.hpp"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "region_mask.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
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
    constexpr auto unbounded = double{std::numeric_limits<float>::max()};
    constexpr auto flattest = -0.99;
    return within("radius", kuwahara.radius, 0.0, 1.0).and_then([&] { return within("eccentricity", kuwahara.eccentricity, flattest, unbounded); }).and_then([&] {
        return within("sharpness", kuwahara.sharpness, 0.0, unbounded);
    });
}

auto planned(const imaging_kuwahara& kuwahara, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_kuwahara_role_finished};
    return carried(kuwahara).transform([&] {
        const auto supplied = [&](std::uint32_t role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
        const auto picture = supplied(imaging_kuwahara_role_picture);
        const auto regions = supplied(imaging_kuwahara_role_regions);
        const auto finished = as_role(imaging_kuwahara_role_finished, plane(scheduling_format_any, request.width, request.height));
        const auto full = plane(scheduling_format_rgba16_float, request.width, request.height);
        const auto steps = regions == Resource::none ? halvings(kuwahara, request) : 0U;
        const auto content = level_of(full, steps);
        const auto read = std::ranges::fold_left(std::views::indices(steps), picture, [&](Resource finer, std::uint32_t step) {
            return plan.run({.function = "imaging_downsample"}, level_of(full, step + 1U), {.resources = {finer}, .records = {Record{Imaging_downsample{.restraint = 0.0F}}}});
        });
        const auto measured = [&] { return form(plan, {{.picture = read}}, content, kuwahara.uniformity * static_cast<float>(std::min(content.extent[0], content.extent[1]))); };
        const auto along = kuwahara.eccentricity == 0.0F ? Resource::none : plan.holds(imaging_kuwahara_role_form) ? supplied(imaging_kuwahara_role_form) : measured();
        const auto kind = [&](std::uint32_t index, bool holds) {
            return scheduling_constant{.index = index, .value = regions != Resource::none && holds ? 1U : 0U, .type = scheduling_constant_type_uint};
        };
        const std::array constants{kind(region_constant_numbers, kuwahara.labeled == 0U), kind(region_constant_labels, kuwahara.labeled != 0U)};
        const bool whole = steps == 0U && kuwahara.hold == 0.0F;
        const auto flat = plan.run({.function = "imaging_kuwahara_flatten", .constants = constants.data(), .constant_count = constants.size()},
            whole ? finished : content,
            {.resources = {read, along, supplied(imaging_kuwahara_role_radii), regions}, .records = {Record{kuwahara}}});
        plan.run({.function = "imaging_kuwahara_widen"}, whole ? full : finished, {.resources = {picture, flat}, .records = {Record{kuwahara}}});
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_kuwahara_plan(const imaging_kuwahara* kuwahara, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*kuwahara, *request); }, storage, size, refusal);
}
