#pragma once

#include <array>
#include <cstdint>
#include <functional>
#include <utility>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "chains.hxx"
#include "paths.h"

#pragma clang assume_nonnull begin

namespace graphics::vector {

// --- [TYPES] ---------------------------------------------------------------------------

struct Rows {
    std::reference_wrapper<scheduling::Plan> plan;
    std::uint32_t most;
    scheduling::Resource count;
    scheduling::Resource starts;
    scheduling::Groups groups;

    Rows(scheduling::Plan& owner [[clang::lifetimebound]], std::uint32_t capacity, scheduling::Resource used = scheduling::Resource::none, scheduling::Resource offsets = scheduling::Resource::none)
        : plan{owner}, most{capacity}, count{used}, starts{offsets}, groups{scheduling::grouped(owner, most, scheduling_group_threads, count)} {}

    auto run(const scheduling_pass& pass, const auto& output, scheduling::Reads reads) const { return plan.get().run(groups.over(pass), output, scheduling::counting(std::move(reads), most, count)); }

    auto update(const scheduling_pass& pass, const auto& targets, scheduling::Reads reads) const -> void {
        plan.get().update(groups.over(pass), targets, scheduling::counting(std::move(reads), most, count));
    }

    auto output(const scheduling_pass& pass, const auto& outputs, scheduling::Reads reads) const -> void {
        plan.get().output(groups.over(pass), outputs, scheduling::counting(std::move(reads), most, count));
    }

    auto summed(scheduling::Resource values, std::uint32_t room, std::uint32_t per_row, std::uint32_t parts = 1U) const -> Rows {
        const auto sums = scheduling::summed(plan, values, most, count);
        const auto used = plan.get().run({.function = "vector_chain_count", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_simdgroups},
            scheduling::buffer<Chain_count>(),
            scheduling::counting({.resources = {sums}, .records = {scheduling::Record{room}, scheduling::Record{parts}, scheduling::Record{UINT32_MAX / per_row}}}, most, count));
        return {plan, room, used, sums};
    }
};

struct Chains {
    Rows rows;
    scheduling::Resource places;
    scheduling::Resource contours;
    scheduling::Resource firsts;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto chained(const Rows& pieces, scheduling::Resource links, std::uint32_t capacity, bool both, std::uint32_t least_loop = 0U) -> Chains {
    auto& plan = pieces.plan.get();
    const auto undirected = std::uint32_t{both};
    const scheduling::Record ways{undirected};
    const auto initial = pieces.run({.function = "vector_chain_starts"}, scheduling::ranks(pieces.most, undirected + 1U), {.resources = {links}, .records = {ways}});
    const auto walked = scheduling::ranked(plan, initial, pieces.most, pieces.groups, undirected + 1U, pieces.count);
    const auto ends = plan.scratch(scheduling::counts(pieces.most, true));
    const auto flags = plan.scratch(scheduling::counts(pieces.most, true));
    pieces.update({.function = "vector_chain_ends"}, std::array{ends, flags}, {.resources = {walked, links}, .records = {ways, scheduling::Record{least_loop}}});
    const auto rows = pieces.summed(flags, capacity, 1U);
    const auto sizes = pieces.run({.function = "vector_chain_sizes"}, scheduling::counts(capacity), {.resources = {ends, rows.starts, rows.count}});
    const auto firsts = scheduling::summed(plan, sizes, capacity, rows.count);
    const std::array outputs{scheduling::buffer<Chain_place>(pieces.most), scheduling::buffer<vector_contour>(capacity)};
    const auto placed = pieces.run({.function = "vector_chain_places"}, outputs, {.resources = {walked, ends, rows.starts, firsts, rows.count}, .records = {ways}});
    return {.rows = rows, .places = placed[0], .contours = placed[1], .firsts = firsts};
}

inline auto restarting_sums(scheduling::Plan& plan, scheduling::Resource steps, std::uint32_t capacity, scheduling::Resource count, const scheduling_resource& room) -> scheduling::Resource {
    const auto blocks = scheduling::grouped(plan, capacity, chain_length_block, count);
    const auto groups = scheduling::grouped(plan, capacity, chain_length_block * std::uint32_t{scheduling_group_threads}, count);
    const auto carried = [&] {
        const auto totals =
            plan.run(groups.over({.function = "vector_length_totals", .cut = scheduling_axis_flags_x}), scheduling::counts(blocks.most), scheduling::counting({.resources = {steps}}, capacity, count));
        return restarting_sums(plan, totals, blocks.most, blocks.counted, scheduling::counts(blocks.most));
    };
    const auto carries = blocks.most > 1U ? carried() : plan.scratch(scheduling::buffer<float>(1U, true));
    return plan.run(groups.over({.function = "vector_length_sums", .cut = scheduling_axis_flags_x}), room, scheduling::counting({.resources = {steps, carries}}, capacity, count));
}

}

#pragma clang assume_nonnull end
