#include "copying.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <tuple>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "scanning.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const Imaging_copy_run& run, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr double most_copies = 64.0;
    constexpr double longest_side = 16384.0;
    constexpr auto smallest = double{std::numeric_limits<float>::min()};
    constexpr auto unbounded = std::numeric_limits<double>::max();
    const auto& [machine, copies, columns, rows] = run;
    return within("copies", copies, 1.0, most_copies)
        .and_then([&] { return within("columns", columns, 1.0, longest_side); })
        .and_then([&] { return within("rows", rows, 1.0, longest_side); })
        .and_then([&] { return within("machine.texel_size", double{machine.texel_size}, smallest, unbounded); })
        .and_then([&] { return within("machine.enlargement", double{machine.enlargement}, smallest, unbounded); })
        .and_then([&] { return within("machine.drum_length", double{machine.drum_length}, machine.scar_spacing > 0.0F ? smallest : 0.0, unbounded); })
        .transform([&] {
            Plan plan{request, imaging_copy_role_picture};
            const auto original = plan.supplied(imaging_copy_role_original, plane(scheduling_format_any, columns, rows));
            const auto charged = plane(scheduling_format_r16_float, request.width, request.height);
            const float widest = std::max({machine.blur, machine.starvation > 0.0F ? machine.starvation_reach : 0.0F, machine.stray_reach}) / machine.texel_size;
            const auto reduction = std::max(static_cast<float>(columns) / static_cast<float>(request.width), static_cast<float>(rows) / static_cast<float>(request.height)) / machine.enlargement;
            const auto glass = softenable(plan, original, plane(scheduling_format_rgba16_float, columns, rows), reduction > 1.0F ? reduction : 0.0F);
            std::ignore = std::ranges::fold_left(std::views::indices(run.copies), glass, [&](Resource held, std::uint32_t copy) {
                const bool last = copy + 1U == copies;
                auto turn = machine;
                turn.seed.draw += copy;
                const auto charge = plan.run({.function = "imaging_copy_exposure"}, last ? as_role(imaging_copy_role_charge, charged) : charged, {.resources = {held}, .records = {Record{turn}}});
                return plan.run({.function = "imaging_copy_toner"},
                    last ? as_role(imaging_copy_role_picture, plane(scheduling_format_any, request.width, request.height)) : plane(scheduling_format_rgba16_float, request.width, request.height),
                    {.resources = {softenable(plan, charge, charged, widest)}, .records = {Record{turn}}});
            });
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_copy_plan(const Imaging_copy_run* run, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*run, *request); }, storage, size, refusal);
}
