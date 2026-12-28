#include "glitch.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/scatter.h"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::Handle;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const Glitch& glitch) -> std::expected<void, scheduling_refusal> {
    return within("aspect", glitch.aspect, 0.001F, 1000.0F)
        .and_then([&] { return within("blocks.levels", glitch.blocks.levels, 0U, metal_scatter_levels); })
        .and_then([&] { return within("stops", glitch.stops, 0.0F, 16.0F); })
        .and_then([&] { return within("smear", glitch.smear, 0.0F, 1.0F); });
}

auto planned(const Glitch& glitch, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(glitch).transform([&] {
        Plan plan{request, imaging_glitch_role_torn};
        const auto any = plane(scheduling_format_any, request.width, request.height);
        const auto texture = [](std::uint32_t slot, Resource resource, scheduling_access access) {
            return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(resource), .access = access};
        };
        const auto moves = plan.wants(imaging_glitch_role_moves) ? plan.result(imaging_glitch_role_moves, plane(scheduling_format_rgba32_float, request.width, request.height)) : Resource::none;
        const auto followed = [&](const std::pair<imaging_glitch_role, std::size_t>& control) {
            return Handle{.record = 0U, .offset = offsetof(Glitch, blocks) + control.second, .texture = plan.supplied(control.first, any_size(any))};
        };
        const auto handles =
            std::array{
                std::pair{imaging_glitch_role_density, offsetof(metal_scatter_parameters, density)},
                std::pair{imaging_glitch_role_size, offsetof(metal_scatter_parameters, size)},
                std::pair{imaging_glitch_role_gain, offsetof(metal_scatter_parameters, gain)},
                std::pair{imaging_glitch_role_attractor, offsetof(metal_scatter_parameters, attractor)}
            }
            | std::views::filter([&](const auto& control) { return plan.holds(control.first); })
            | std::views::transform(followed)
            | std::ranges::to<std::vector>();
        plan.add({.function = "imaging_glitch", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
            {texture(0U, plan.result(imaging_glitch_role_torn, any), scheduling_access_written),
                texture(1U, plan.required(imaging_glitch_role_picture, any), scheduling_access_read),
                texture(2U, plan.supplied(imaging_glitch_role_motion, any_size(any)), scheduling_access_read),
                texture(3U, moves, scheduling_access_written)},
            {.records = {Record{glitch}}, .handles = handles});
        return plan;
    });
}

}

}

// --- [PLANS]

extern "C" auto imaging_glitch_plan(const Glitch* glitch, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*glitch, *request); }, storage, size, refusal);
}
