#include "neighbors.h"

#include <limits>

#include "graphics/simulation/library.hpp"

namespace {

using graphics::scheduling::Argument;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Schedule;
using graphics::scheduling::target_of;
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

auto summed(Schedule& schedule, id<MTLBuffer> counts, std::size_t entries) -> std::expected<void, Failure> {
    const auto blocks = blocks_of(entries);
    return buffer(counts.device, blocks_of(blocks) * prefix_block * sizeof(std::uint32_t)).and_then([&](id<MTLBuffer> carries) {
        const auto pass = [&](const char* kernel) {
            const MTLSize lanes{.width = prefix_lanes, .height = 1U, .depth = 1U};
            return schedule.run(Pass{
                .kernel = {.name = kernel},
                .grid = {.width = blocks * lanes.width, .height = 1U, .depth = 1U},
                .arguments = {{.slot = 0U, .value = Range{.buffer = counts}}, {.slot = 1U, .value = Range{.buffer = carries}}},
                .group = lanes
            });
        };
        const auto carried = [&] { return pass("prefix_reduce").and_then([&] { return summed(schedule, carries, blocks); }); };
        return schedule.fill(Range{.buffer = carries}).and_then([&] { return blocks > 1U ? carried() : std::expected<void, Failure>{}; }).and_then([&] { return pass("prefix_scan"); });
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_neighbors_size_read(const neighbor_grid* grid) noexcept -> size_t { return blocks_of(entries_of(*grid)) * prefix_block * sizeof(std::uint32_t); }

auto simulation_neighbors_index(simulation_library* library, void* points, uint32_t count, const neighbor_grid* grid, void* offsets, void* ordered, const simulation_error** error) noexcept
    -> simulation_status {
    return reported(target_of(error), [&] {
        const auto placed = borrowed<id<MTLBuffer>>(points);
        const auto starts = borrowed<id<MTLBuffer>>(offsets);
        const auto sorted = borrowed<id<MTLBuffer>>(ordered);
        const auto read = count > 0U ? (count - 1UZ) * grid->stride + std::min(grid->stride, 3U) : 0UZ;
        return valid({
                         {.holds = entries_of(*grid) > 0U, .reason = "a grid has cells on every axis, and fewer than 2^32 in all"},
                         {.holds = grid->reach > 0.0F && std::isfinite(grid->reach) && grid->stride >= 2U, .reason = "a grid states a finite reach of a neighbor and at least 2 floats a point"},
                         {.holds = placed.length / sizeof(float) >= read, .reason = "the points end before their count"},
                         {.holds = starts.length >= simulation_neighbors_size_read(grid), .reason = "the offsets need the bytes simulation_neighbors_size_read states"},
                         {.holds = sorted.length >= count * sizeof(std::uint32_t), .reason = "the order needs 4 bytes a point"},
                     })
            .and_then([&] { return buffer(library->device(), count * sizeof(simd_uint2)); })
            .and_then([&](id<MTLBuffer> slots) {
                auto schedule = library->schedule();
                const auto pass = [&](const char* kernel, std::vector<Argument> arguments) {
                    return schedule.run(Pass{.kernel = {.name = kernel}, .grid = {.width = count, .height = 1U, .depth = 1U}, .arguments = std::move(arguments)});
                };
                return schedule.finish([&] {
                    return schedule.fill(Range{.buffer = starts})
                        .and_then([&] {
                            return pass("neighbor_grid_count",
                                {{.slot = 0U, .value = Range{.buffer = placed}},
                                    {.slot = 1U, .value = Range{.buffer = starts}},
                                    {.slot = 2U, .value = Range{.buffer = slots}},
                                    {.slot = 3U, .value = bytes(*grid)}});
                        })
                        .and_then([&] { return summed(schedule, starts, entries_of(*grid)); })
                        .and_then([&] {
                            return pass("neighbor_grid_scatter",
                                {{.slot = 0U, .value = Range{.buffer = starts}}, {.slot = 1U, .value = Range{.buffer = slots}}, {.slot = 2U, .value = Range{.buffer = sorted}}});
                        });
                });
            });
    });
}
