#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "paths.h"
#ifndef __METAL_VERSION__
#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <iterator>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

#pragma clang assume_nonnull begin
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_chain_step_bits = 3U, vector_chain_steps = 1U << vector_chain_step_bits };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct vector_link {
    uint32_t before MEANING("Twice the number of the piece before this one, and 1 more where it is passed from its end to its start. vector_none where a chain begins");
    uint32_t after MEANING("The piece after this one, numbered the same way. vector_none where a chain ends");
} vector_link;

typedef struct vector_chain_walk {
    uint32_t link MEANING("First piece the walk back has not reached, vector_none past the start of an open chain");
    uint32_t last MEANING("Piece the walk has reached last");
    uint32_t lowest MEANING("Lowest piece of the walk");
    uint32_t away MEANING("Pieces to the start of an open chain, and before it is reached to the lowest piece");
} vector_chain_walk;

typedef struct vector_chain_place {
    uint32_t contour MEANING("vector_none where the contours had no room");
    uint32_t place MEANING("Twice the place among all pieces in the order of their contours, and 1 more for a piece passed from its end to its start");
} vector_chain_place;

static_assert(sizeof(vector_link) == 8U && sizeof(vector_chain_walk) == 16U && sizeof(vector_chain_place) == 8U);

#ifndef __METAL_VERSION__

namespace graphics::vector {

struct Loose_pieces {
    scheduling::Resource links;
    scheduling::Resource count;
    std::uint32_t capacity;
    std::uint32_t contours;
    std::uint32_t least_loop;
    bool undirected;
};

struct Chains {
    scheduling::Resource places;
    scheduling::Resource contours;
    scheduling::Resource count;
    scheduling::Resource starts;
    scheduling::Resource firsts;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto chained(scheduling::Plan& plan, const Loose_pieces& pieces) -> Chains {
    const auto groups = scheduling::grouped(plan, pieces.capacity, scheduling_group_threads, pieces.count);
    const auto over = [&](const char* function) { return groups.over({.function = function}); };
    const auto reads = [&](std::vector<scheduling::Resource> resources, std::vector<scheduling::Record> records = {}) {
        return scheduling::counting({.resources = std::move(resources), .records = std::move(records)}, pieces.capacity, pieces.count);
    };
    const auto marks = [&] {
        auto content = scheduling::counts(pieces.capacity);
        content.zeroed = 1U;
        return plan.scratch(content);
    };
    const auto undirected = pieces.undirected ? 1U : 0U;
    const scheduling::Record ways{undirected};

    const auto walks = scheduling::buffer(std::uint64_t{pieces.capacity} * (undirected + 1U) * sizeof(vector_chain_walk));
    const auto rounds = (static_cast<std::uint32_t>(std::bit_width(pieces.capacity - 1U)) + vector_chain_step_bits - 1U) / vector_chain_step_bits;
    const auto walked =
        std::ranges::fold_left(std::views::indices(rounds), plan.run(over("vector_chain_starts"), walks, reads({pieces.links}, {ways})), [&](scheduling::Resource held, std::uint32_t round) {
            return plan.run(over("vector_chain_rounds"), walks, reads({held}, {ways, scheduling::Record{1U << (round * vector_chain_step_bits)}}));
        });

    const auto ends = marks();
    const auto flags = marks();
    plan.update(over("vector_chain_ends"), std::array{ends, flags}, reads({walked, pieces.links}, {ways, scheduling::Record{pieces.least_loop}}));
    const auto starts = scheduling::summed(plan, flags, pieces.capacity, pieces.count);
    const auto count = plan.run({.function = "vector_chain_count", .grid = {1U, 1U, 1U}}, scheduling::buffer(sizeof(std::uint32_t)), reads({starts}, {scheduling::Record{pieces.contours}}));

    const auto sizes = plan.run(over("vector_chain_sizes"), scheduling::counts(pieces.contours), reads({ends, starts, count}));
    const auto firsts = scheduling::summed(plan, sizes, pieces.contours, count);
    const std::array rows{scheduling::buffer(std::uint64_t{pieces.capacity} * sizeof(vector_chain_place)), scheduling::buffer(std::uint64_t{pieces.contours} * sizeof(vector_contour))};
    const auto placed = plan.run(over("vector_chain_places"), rows, reads({walked, ends, starts, firsts, count}, {ways}));
    return {.places = placed[0], .contours = placed[1], .count = count, .starts = starts, .firsts = firsts};
}

}

#pragma clang assume_nonnull end
#endif
