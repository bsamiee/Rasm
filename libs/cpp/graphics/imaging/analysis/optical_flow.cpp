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
#include <vector>

#include "graphics/imaging/camera/motion_blur.h"
#include "graphics/imaging/camera/motion_blur.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"
#include "pyramids.h"
#include "pyramids.hpp"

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

struct Levels {
    std::uint32_t finest;
    std::uint32_t coarsest;
};

struct Leveled {
    Resource whole;
    Resource smaller;
    std::uint32_t first;
};

struct Directions {
    Resource forward;
    Resource backward;
};

struct Moving {
    Resource motion;
    motion_field field;

    auto read_after(float seconds) const -> Moving {
        auto later = *this;
        later.field.moment -= seconds;
        return later;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const Imaging_flow& flow) -> std::expected<void, scheduling_refusal> {
    return within("steps", flow.steps, 1U, imaging_flow_most_steps).and_then([&] { return within("reach", flow.reach, 0.0F, 16.0F); }).and_then([&] {
        return within("halvings", flow.halvings, 0U, imaging_flow_most_halvings);
    });
}

auto texture(std::uint32_t slot, Resource resource, scheduling_access access = scheduling_access_read, std::uint32_t level = 0U) -> scheduling_argument {
    return {.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(resource), .access = access, .level = level};
}

// --- [LEVELS]

auto levels_of(const Imaging_flow& flow, const scheduling_request& request) -> Levels {
    constexpr std::uint32_t least_side_bits = 3U;
    const auto side = std::min(request.width, request.height);
    const auto side_bits = static_cast<std::uint32_t>(std::bit_width(side));
    const auto most = std::min(side_bits > least_side_bits ? side_bits - least_side_bits : 1U, std::uint32_t{pyramid_level_slots} - 1U);
    const auto finest = std::min(flow.halvings, most);
    const auto wanted = static_cast<std::uint32_t>(std::ceil(std::log2(std::max(flow.reach * static_cast<float>(side), 2.0F))));
    return {.finest = finest, .coarsest = std::clamp(wanted, finest, most)};
}

auto level_plane(scheduling_format format, const scheduling_request& request, std::uint32_t halvings) -> scheduling_resource {
    auto content = plane(format, pyramid_level_side(request.width, halvings), pyramid_level_side(request.height, halvings));
    content.step = 1U << halvings;
    return content;
}

auto pyramid_of(Plan& plan, Resource picture, Levels levels, const scheduling_request& request) -> Leveled {
    const auto first = std::max(levels.finest, 1U);
    auto content = level_plane(scheduling_format_rgba16_float, request, first);
    content.levels = levels.coarsest - first + 1U;
    const auto smaller = plan.scratch(content);
    const auto targets =
        std::views::iota(first, levels.coarsest + 1U) | std::views::transform([&](std::uint32_t halvings) { return Pyramid_level{.halvings = halvings, .target = smaller, .mip = halvings - first}; });
    fill_levels(plan,
        picture,
        plane(scheduling_format_rgba16_float, request.width, request.height),
        {std::from_range, targets},
        {.reduction = pyramid_reduction_mean, .reading = pyramid_reading_picture, .restraint = 0.0F});
    return {.whole = picture, .smaller = smaller, .first = first};
}

auto level_read(std::uint32_t slot, const Leveled& picture, std::uint32_t halvings) -> scheduling_argument {
    return halvings < picture.first ? texture(slot, picture.whole) : texture(slot, picture.smaller, scheduling_access_read, halvings - picture.first + 1U);
}

// --- [FLOW]

auto descended(Plan& plan, const Imaging_flow& flow, Levels levels, const Leveled& reference, const Leveled& target, const scheduling_request& request) -> Resource {
    const auto matched = [&](Resource coarse, std::uint32_t sweep) {
        const auto halvings = levels.coarsest - (sweep / 2U);
        const auto content = level_plane(scheduling_format_rgba32_float, request, halvings);
        const auto output = plan.scratch(content);
        plan.add({.function = "imaging_flow_match", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = 166.0F + (25.0F * static_cast<float>(flow.steps))},
            {texture(0U, output, scheduling_access_written), level_read(1U, reference, halvings), level_read(2U, target, halvings), texture(3U, coarse)},
            {.records = {Record{flow}}});
        return output;
    };
    return std::ranges::fold_left(std::views::indices((2U * (levels.coarsest - levels.finest)) + 1U), Resource::none, matched);
}

auto found(Plan& plan, const Imaging_flow& flow, const std::array<Resource, 2>& pictures, const scheduling_request& request) -> Directions {
    const auto levels = levels_of(flow, request);
    const auto first = pyramid_of(plan, pictures[0], levels, request);
    const auto second = pyramid_of(plan, pictures[1], levels, request);
    const auto raw = Directions{.forward = descended(plan, flow, levels, first, second, request), .backward = descended(plan, flow, levels, second, first, request)};
    const auto compared = [&] {
        const auto shots = plan.scratch(plane(scheduling_format_r32_float, 1U, 1U));
        plan.add({.function = "imaging_flow_cut", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_simdgroups},
            {texture(0U, shots, scheduling_access_written), texture(1U, raw.forward), texture(2U, raw.backward), level_read(3U, first, levels.finest)},
            {.records = {Record{flow}}});
        return shots;
    };
    const auto cut = flow.cut > 0.0F ? compared() : Resource::none;
    const auto agreed = [&](imaging_flow_role role, Resource there, Resource back) {
        return plan.run(
            {.function = "imaging_flow_agreement"}, as_role(role, level_plane(scheduling_format_rgba32_float, request, levels.finest)), {.resources = {there, back, cut}, .records = {Record{flow}}});
    };
    return {.forward = agreed(imaging_flow_role_forward, raw.forward, raw.backward), .backward = agreed(imaging_flow_role_backward, raw.backward, raw.forward)};
}

auto planned(const Imaging_flow& flow, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(flow).transform([&] {
        Plan plan{request, imaging_flow_role_forward};
        const auto any = plane(scheduling_format_any, request.width, request.height);
        found(plan, flow, {plan.required(imaging_flow_role_first, any), plan.required(imaging_flow_role_second, any)}, request);
        return plan;
    });
}

// --- [FRAMES]

auto moving(Plan& plan, const Imaging_frame_between& between, const std::array<Resource, 2>& pictures, const scheduling_request& request) -> std::array<Moving, 2> {
    const auto any = any_size(plane(scheduling_format_any, request.width, request.height));
    const auto forward = Moving{.motion = plan.supplied(imaging_flow_role_forward, any), .field = between.forward};
    const auto backward = Moving{.motion = plan.supplied(imaging_flow_role_backward, any), .field = between.backward};
    const auto measured = [&] {
        const auto flow = found(plan, between.flow, pictures, request);
        return std::array{Moving{.motion = flow.forward, .field = motion_field_displacement(between.interval)}, Moving{.motion = flow.backward, .field = motion_field_displacement(-between.interval)}};
    };
    return forward.motion != Resource::none    ? std::array{forward, backward.motion != Resource::none ? backward : forward.read_after(between.interval)}
           : backward.motion != Resource::none ? std::array{backward.read_after(-between.interval), backward}
                                               : measured();
}

auto planned(const Imaging_frame_between& between, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(between.flow)
        .and_then([&] { return within("moment", between.moment, 0.0F, 1.0F); })
        .and_then([&] { return within("interval", between.interval, 0x1p-20F, 1.0e+6F); })
        .transform([&] {
            Plan plan{request, imaging_flow_role_picture};
            const auto any = plane(scheduling_format_any, request.width, request.height);
            const std::array pictures{plan.required(imaging_flow_role_first, any), plan.required(imaging_flow_role_second, any)};
            const auto [first, second] = moving(plan, between, pictures, request);
            const auto reach = between.flow.reach * static_cast<float>(std::min(request.width, request.height));
            const auto tiled = [&](float seconds) { return imaging_motion_tiled(packed_float2{std::min(seconds, 0.0F), std::max(seconds, 0.0F)}, reach, request.width, request.height); };
            const std::array tiles{tiled(between.moment * between.interval), tiled((between.moment - 1.0F) * between.interval)};
            auto record = between;
            record.forward = first.field;
            record.backward = second.field;
            plan.output({.function = "imaging_frame_between"},
                as_role(imaging_flow_role_picture, any),
                {.resources =
                        {pictures[0], pictures[1], first.motion, second.motion, motion_choices(plan, first.field, tiles[0], first.motion), motion_choices(plan, second.field, tiles[1], second.motion)},
                    .records = {Record{record}, Record{tiles}}});
            return plan;
        });
}

}

}

// --- [PLANS]

extern "C" auto imaging_flow_plan(const Imaging_flow* flow, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*flow, *request); }, storage, size, refusal);
}

extern "C" auto imaging_frame_between_plan(const Imaging_frame_between* between, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*between, *request); }, storage, size, refusal);
}
