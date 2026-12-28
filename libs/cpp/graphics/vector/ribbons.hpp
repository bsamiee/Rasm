#pragma once

#include "graphics/shading/parameter.h"
#include "ribbons.h"
#ifndef __METAL_VERSION__
#include <cstdint>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_ribbon_block MEANING("Joints one thread adds up") = 64U, vector_ribbon_restart MEANING("Sign bit of a length, set where a path begins") = 1U << 31U };

#ifndef __METAL_VERSION__

namespace graphics::vector {

// --- [TYPES] ---------------------------------------------------------------------------

struct Joined_paths {
    scheduling::Resource joints;
    scheduling::Resource paths;
    scheduling::Resource joint_count;
    scheduling::Resource path_count;
    std::uint32_t joint_capacity;
    std::uint32_t path_capacity;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto restarting_sums(scheduling::Plan& plan, scheduling::Resource steps, std::uint32_t capacity, scheduling::Resource count, const scheduling_resource& room) -> scheduling::Resource {
    const auto blocks = scheduling::grouped(plan, capacity, vector_ribbon_block, count);
    const auto groups = scheduling::grouped(plan, capacity, std::uint32_t{vector_ribbon_block} * std::uint32_t{scheduling_group_threads}, count);
    const auto carried = [&] {
        const auto totals = plan.run(groups.over({.function = "vector_ribbon_totals"}), scheduling::counts(blocks.most), scheduling::counting({.resources = {steps}}, capacity, count));
        return restarting_sums(plan, totals, blocks.most, blocks.counted, scheduling::counts(blocks.most));
    };
    const auto carries = blocks.most > 1U ? carried() : plan.scratch(scheduling::buffer(sizeof(float), true));
    return plan.run(groups.over({.function = "vector_ribbon_sums"}), room, scheduling::counting({.resources = {steps, carries}}, capacity, count));
}

inline auto measured(scheduling::Plan& plan, const Joined_paths& lines, const scheduling_resource& room) -> scheduling::Resource {
    const auto over = [&](const char* function, std::uint32_t capacity, scheduling::Resource count) {
        return scheduling::grouped(plan, capacity, scheduling_group_threads, count).over({.function = function});
    };
    const auto steps = plan.run(over("vector_ribbon_steps", lines.joint_capacity, lines.joint_count),
        scheduling::counts(lines.joint_capacity),
        scheduling::counting({.resources = {lines.joints}}, lines.joint_capacity, lines.joint_count));
    plan.update(over("vector_ribbon_starts", lines.path_capacity, lines.path_count), steps, scheduling::counting({.resources = {lines.paths}}, lines.path_capacity, lines.path_count));
    return restarting_sums(plan, steps, lines.joint_capacity, lines.joint_count, room);
}

}

#pragma clang assume_nonnull end
#endif
