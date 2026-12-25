#include <limits>

#include "graphics/effects/simulation/simulation.hpp"

namespace {

using graphics::scheduling::Argument;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Outcome;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Schedule;
using graphics::simulation::borrowed;
using graphics::simulation::reported;
using graphics::simulation::valid;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto prefix_lanes = 32UZ;
constexpr auto prefix_block = prefix_lanes * sizeof(simd_uint4) / sizeof(std::uint32_t);

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto blocks_of(std::size_t entries) -> std::size_t { return (entries + prefix_block - 1U) / prefix_block; }

constexpr auto entries_of(const neighbor_grid& grid) -> std::size_t {
    constexpr std::size_t most = std::numeric_limits<std::uint32_t>::max();
    const auto cells = std::ranges::fold_left(grid.cells, 1UZ, [](std::size_t held, std::uint32_t side) static { return side <= most / std::max(held, 1UZ) ? held * side : 0U; });
    return cells > 0U && cells < most ? cells + 1U : 0U;
}

auto summed(Schedule& schedule, id<MTLBuffer> counts, std::size_t entries) -> Outcome<> {
    const auto blocks = blocks_of(entries);
    return buffer(counts.device, blocks_of(blocks) * prefix_block * sizeof(std::uint32_t)).and_then([&](id<MTLBuffer> carries) {
        const auto pass = [&](const char* kernel) {
            const MTLSize lanes{prefix_lanes, 1U, 1U};
            return schedule.run(Pass{.kernel = {kernel}, .grid = {blocks * lanes.width, 1U, 1U}, .arguments = {{0U, Range{counts}}, {1U, Range{carries}}}, .group = lanes});
        };
        const auto carried = [&] { return pass("prefix_reduce").and_then([&] { return summed(schedule, carries, blocks); }); };
        return schedule.fill(Range{carries}).and_then([&] { return blocks > 1U ? carried() : Outcome<>{}; }).and_then([&] { return pass("prefix_scan"); });
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_neighbors_size_read(const neighbor_grid* grid) noexcept -> size_t { return blocks_of(entries_of(*grid)) * prefix_block * sizeof(std::uint32_t); }

auto simulation_neighbors_index(simulation_library* library,
    void* points,
    uint32_t count,
    const neighbor_grid* grid,
    void* offsets,
    void* ordered,
    const simulation_error** error) noexcept -> simulation_status {
    return reported(error, [&] {
        const auto placed = borrowed<id<MTLBuffer>>(points);
        const auto starts = borrowed<id<MTLBuffer>>(offsets);
        const auto sorted = borrowed<id<MTLBuffer>>(ordered);
        const auto read = count > 0U ? (count - 1UZ) * grid->stride + std::min(grid->stride, 3U) : 0UZ;
        return valid({
                         {entries_of(*grid) > 0U, "a grid has cells on every axis, and fewer than 2^32 in all"},
                         {grid->reach > 0.0F && grid->stride >= 2U, "a grid states the reach of a neighbor and at least 2 floats a point"},
                         {placed.length >= read * sizeof(float), "the points end before their count"},
                         {starts.length >= simulation_neighbors_size_read(grid), "the offsets need the bytes simulation_neighbors_size_read states"},
                         {sorted.length >= count * sizeof(std::uint32_t), "the order needs 4 bytes a point"},
                     })
            .and_then([&] { return buffer(library->device(), count * sizeof(simd_uint2)); })
            .and_then([&](id<MTLBuffer> slots) {
                auto schedule = library->schedule();
                const auto pass = [&](const char* kernel, std::vector<Argument> arguments) {
                    return schedule.run(Pass{.kernel = {kernel}, .grid = {count, 1U, 1U}, .arguments = std::move(arguments)});
                };
                return schedule.fill(Range{starts})
                    .and_then([&] { return pass("neighbor_grid_count", {{0U, Range{placed}}, {1U, Range{starts}}, {2U, Range{slots}}, {3U, bytes(*grid)}}); })
                    .and_then([&] { return summed(schedule, starts, entries_of(*grid)); })
                    .and_then([&] { return pass("neighbor_grid_scatter", {{0U, Range{starts}}, {1U, Range{slots}}, {2U, Range{sorted}}}); })
                    .and_then([&] { return schedule.finish(); });
            });
    });
}
