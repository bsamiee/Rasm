#include "optical_flow.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <utility>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#include "pyramids.h"
#include "pyramids.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Clip {
    scheduling_resource content;
    Resource first;
    Resource second;
    std::uint32_t levels;
};

struct Directions {
    Resource forward;
    Resource backward;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto levels_within(const Imaging_flow& flow, const scheduling_request& request) -> std::uint32_t {
    constexpr std::uint32_t least_side_bits = 3U;
    const auto side_bits = static_cast<std::uint32_t>(std::bit_width(std::min(request.width, request.height)));
    const auto wanted = static_cast<std::uint32_t>(std::ceil(std::log2(std::max(flow.reach, 2.0F))));
    return std::min({wanted, side_bits > least_side_bits ? side_bits - least_side_bits : 1U, std::uint32_t{pyramid_level_slots} - 1U}) + 1U;
}

// --- [FLOW]

auto matched(Plan& plan, const Imaging_flow& flow, const Clip& clip, std::array<Resource, 2> pictures, std::uint32_t level, Resource coarse) -> Resource {
    const auto content = plane(scheduling_format_rgba32_float, pyramid_level_side(clip.content.extent[0], level), pyramid_level_side(clip.content.extent[1], level));
    const auto output = plan.scratch(content);
    const auto read = [level](std::uint32_t slot, Resource picture) {
        return scheduling_argument{
            .kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(picture), .access = scheduling_access_read, .level = slot < 3U ? level + 1U : 0U
        };
    };
    plan.add({.function = "imaging_flow_match", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = 166.0F + 25.0F * static_cast<float>(flow.steps)},
        {{.kind = scheduling_argument_kind_texture, .resource = std::to_underlying(output), .access = scheduling_access_written}, read(1U, pictures[0]), read(2U, pictures[1]), read(3U, coarse)},
        {.records = {Record{flow}}});
    return output;
}

auto descended(Plan& plan, const Imaging_flow& flow, const Clip& clip, std::array<Resource, 2> pictures) -> Resource {
    const auto sweeps = std::views::indices(2U * clip.levels - 1U) | std::views::transform([&](std::uint32_t sweep) { return clip.levels - 1U - (sweep / 2U); });
    return std::ranges::fold_left(sweeps, Resource::none, [&](Resource coarse, std::uint32_t level) { return matched(plan, flow, clip, pictures, level, coarse); });
}

auto agreed(Plan& plan, const Imaging_flow& flow, const Clip& clip) -> Directions {
    const auto raw = Directions{.forward = descended(plan, flow, clip, {clip.first, clip.second}), .backward = descended(plan, flow, clip, {clip.second, clip.first})};
    const auto cut = flow.cut > 0.0F ? plan.run({.function = "imaging_flow_cut", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_simdgroups},
                                           plane(scheduling_format_r32_float, 1U, 1U),
                                           {.resources = {raw.forward, raw.backward, clip.first}, .records = {Record{flow}}})
                                     : Resource::none;
    const auto direction = [&](Imaging_flow_role role, Resource there, Resource back) {
        return plan.run({.function = "imaging_flow_agreement"},
            as_role(role, plane(scheduling_format_rgba32_float, clip.content.extent[0], clip.content.extent[1])),
            {.resources = {there, back, cut}, .records = {Record{flow}}});
    };
    return {.forward = direction(imaging_flow_role_forward, raw.forward, raw.backward), .backward = direction(imaging_flow_role_backward, raw.backward, raw.forward)};
}

// --- [FRAMES]

auto frame_between(Plan& plan, const Imaging_flow& flow, Imaging_frame_between between, std::array<Resource, 2> pictures, const Directions& motion, const scheduling_request& request) -> void {
    between.tile = std::min(between.tile, std::max(request.width, request.height));
    const auto tiles = [tile = between.tile](std::uint32_t side) { return (side + tile - 1U) / tile; };
    const auto fastest = [&](Resource direction) {
        return plan.run({.function = "imaging_fastest_motion",
                            .grid = {tiles(request.width), tiles(request.height), 1U},
                            .unit = scheduling_unit_simdgroups,
                            .weight = static_cast<float>(between.tile * between.tile)},
            plane(scheduling_format_rgba32_float, tiles(request.width), tiles(request.height)),
            {.resources = {direction}, .records = {Record{between.tile}}});
    };
    plan.run({.function = "imaging_frame_between"},
        as_role(imaging_flow_role_picture, plane(scheduling_format_any, request.width, request.height)),
        {.resources = {pictures[0], pictures[1], motion.forward, motion.backward, fastest(motion.forward), fastest(motion.backward)}, .records = {Record{between}, Record{flow}}});
}

auto planned(const Imaging_flow& flow, const Imaging_frame_between* between, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, between != nullptr ? imaging_flow_role_picture : imaging_flow_role_forward};
    return within("steps", flow.steps, 1.0, imaging_flow_most_steps)
        .and_then([&] { return within("reach", flow.reach, 0.0, grid_longest_side); })
        .and_then([&] { return between != nullptr ? within("tile", between->tile, 1.0, imaging_flow_most_tile) : std::expected<void, scheduling_refusal>{}; })
        .transform([&] {
            const auto any = plane(scheduling_format_any, request.width, request.height);
            const std::array pictures{plan.supplied(imaging_flow_role_first, any), plan.supplied(imaging_flow_role_second, any)};
            const auto levels = levels_within(flow, request);
            const auto content = plane(scheduling_format_rgba16_float, request.width, request.height);
            const auto leveled_picture = [&](Resource picture) {
                return leveled(plan, picture, content, levels, {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture, .restraint = 0.0F});
            };
            const auto motion = agreed(plan, flow, {.content = content, .first = leveled_picture(pictures[0]), .second = leveled_picture(pictures[1]), .levels = levels});
            std::ranges::for_each(scheduling::listed(between, 1UZ), [&](const Imaging_frame_between& frame) { frame_between(plan, flow, frame, pictures, motion, request); });
            return std::move(plan);
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_flow_plan(
    const Imaging_flow* flow, const Imaging_frame_between* between, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*flow, between, *request); }, storage, size, refusal);
}
