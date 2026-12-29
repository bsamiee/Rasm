#pragma once

#include "data/parameters/parameter.h"
#include "graphics/shading/primitives.h"
#include "paths.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/reduction.h"
#else
#include <array>
#include <cstdint>
#include <utility>
#include <vector>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#pragma clang assume_nonnull begin
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum class Chain_limit : uint8_t { length_block MEANING("Joints one thread adds up") = 64U };

// --- [TYPES] ---------------------------------------------------------------------------

struct Chain_link {
    uint32_t before MEANING("Twice the number of the piece before this one, and 1 more where it is passed from its end to its start. vector_none where a chain begins");
    uint32_t after MEANING("The piece after this one, numbered the same way. vector_none where a chain ends");
};

struct Chain_place {
    uint32_t contour MEANING("vector_none where the contours had no room");
    uint32_t place MEANING("Twice the place among all pieces in the order of their contours, and 1 more for a piece passed from its end to its start");
};

struct Chain_count {
    uint32_t held MEANING("Rows to dispatch, 0 when the whole result does not fit");
    uint32_t needed;
};

static_assert(sizeof(Chain_link) == 8U && sizeof(Chain_place) == 8U && sizeof(Chain_count) == 8U);

#ifdef __METAL_VERSION__

MEANING("Each stride adds at most UINT32_MAX, so every wrap decreases the sum across one stride") static inline auto wrapped_sum(const device uint* const sums, const uint count, const uint stride)
    -> bool {
    const auto wrapped = [&](const uint interval, const bool found) {
        const uint first = (interval + 1U) * stride;
        return found || sums[first] > sums[metal::min(count, metal::addsat(first, stride))];
    };
    return count > stride && metal::simd_any(fold_share<0x7FFFFFFFU>((count - 1U) / stride, Worker::active(), false, wrapped));
}

#else

namespace graphics::vector {

struct Rows {
    std::uint32_t most;
    scheduling::Resource count;
    scheduling::Resource starts;
    scheduling::Groups groups;

    Rows(scheduling::Plan& plan, std::uint32_t capacity, scheduling::Resource used = scheduling::Resource::none, scheduling::Resource offsets = scheduling::Resource::none)
        : most{capacity}, count{used}, starts{offsets}, groups{scheduling::grouped(plan, most, scheduling_group_threads, count)} {}

    auto reads(std::vector<scheduling::Resource> resources, std::vector<scheduling::Record> records = {}) const -> scheduling::Reads {
        return scheduling::counting({.resources = std::move(resources), .records = std::move(records)}, most, count);
    }

    auto summed(scheduling::Plan& plan, scheduling::Resource values, std::uint32_t room, std::uint32_t per_row, std::uint32_t parts = 1U) const -> Rows {
        const auto sums = scheduling::summed(plan, values, most, count);
        const auto used = plan.run({.function = "vector_chain_count", .grid = {1U, 1U, 1U}, .unit = scheduling_unit_simdgroups},
            scheduling::buffer(sizeof(Chain_count)),
            reads({sums}, {scheduling::Record{room}, scheduling::Record{parts}, scheduling::Record{UINT32_MAX / per_row}}));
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

inline auto chained(scheduling::Plan& plan, const Rows& pieces, scheduling::Resource links, std::uint32_t capacity, bool both, std::uint32_t least_loop = 0U) -> Chains {
    const auto over = [&](const char* function) { return pieces.groups.over({.function = function}); };
    const auto marks = [&] {
        auto content = scheduling::counts(pieces.most);
        content.zeroed = 1U;
        return plan.scratch(content);
    };
    const auto undirected = std::uint32_t{both};
    const scheduling::Record ways{undirected};

    const auto initial = plan.run(over("vector_chain_starts"), scheduling::ranks(pieces.most, undirected + 1U), pieces.reads({links}, {ways}));
    const auto walked = scheduling::ranked(plan, initial, pieces.most, pieces.groups, undirected + 1U, pieces.count);

    const auto ends = marks();
    const auto flags = marks();
    plan.update(over("vector_chain_ends"), std::array{ends, flags}, pieces.reads({walked, links}, {ways, scheduling::Record{least_loop}}));
    const auto rows = pieces.summed(plan, flags, capacity, 1U);
    const auto sizes = plan.run(over("vector_chain_sizes"), scheduling::counts(capacity), pieces.reads({ends, rows.starts, rows.count}));
    const auto firsts = scheduling::summed(plan, sizes, capacity, rows.count);
    const std::array outputs{scheduling::buffer(std::uint64_t{pieces.most} * sizeof(Chain_place)), scheduling::buffer(std::uint64_t{capacity} * sizeof(vector_contour))};
    const auto placed = plan.run(over("vector_chain_places"), outputs, pieces.reads({walked, ends, rows.starts, firsts, rows.count}, {ways}));
    return {.rows = rows, .places = placed[0], .contours = placed[1], .firsts = firsts};
}

inline auto restarting_sums(scheduling::Plan& plan, scheduling::Resource steps, std::uint32_t capacity, scheduling::Resource count, const scheduling_resource& room) -> scheduling::Resource {
    constexpr auto block = std::uint32_t{std::to_underlying(Chain_limit::length_block)};
    const auto blocks = scheduling::grouped(plan, capacity, block, count);
    const auto groups = scheduling::grouped(plan, capacity, block * std::uint32_t{scheduling_group_threads}, count);
    const auto carried = [&] {
        const auto totals = plan.run(groups.over({.function = "vector_length_totals"}), scheduling::counts(blocks.most), scheduling::counting({.resources = {steps}}, capacity, count));
        return restarting_sums(plan, totals, blocks.most, blocks.counted, scheduling::counts(blocks.most));
    };
    const auto carries = blocks.most > 1U ? carried() : plan.scratch(scheduling::buffer(sizeof(float), true));
    return plan.run(groups.over({.function = "vector_length_sums"}), room, scheduling::counting({.resources = {steps, carries}}, capacity, count));
}

}

#pragma clang assume_nonnull end
#endif
