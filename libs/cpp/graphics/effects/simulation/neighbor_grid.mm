#include <limits>

#include "graphics/effects/simulation/simulation.hpp"

namespace {

using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Outcome;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Schedule;
using graphics::simulation::borrowed;
using graphics::simulation::buffer;
using graphics::simulation::reported;
using graphics::simulation::valid;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto prefix_lanes = 32UZ;
constexpr auto prefix_block = prefix_lanes * sizeof(simd_uint4) / sizeof(std::uint32_t);
constexpr auto interleaved_bits = 16UZ;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto blocks_of(std::size_t entries) -> std::size_t { return (entries + prefix_block - 1U) / prefix_block; }

constexpr auto spread(std::size_t bits) -> std::size_t {
    return std::ranges::fold_left(std::views::indices(interleaved_bits), 0UZ, [bits](std::size_t held, std::size_t at) { return held | (((bits >> at) & 1U) << (2U * at)); });
}

constexpr auto entries_of(const neighbor_grid& grid) -> std::size_t {
    const std::array<std::size_t, 3> cells{grid.cells[0], grid.cells[1], grid.cells[2]};
    const auto entries = [&] {
        const auto rows = cells[2] > 1U ? (spread(cells[1] - 1U) | (spread(cells[2] - 1U) << 1U)) + 1U : cells[1];
        return cells[0] * rows + 1U;
    };
    const bool ordered = std::ranges::min(cells) > 0U && (cells[2] == 1U || std::max(cells[1], cells[2]) <= 1UZ << interleaved_bits);
    return ordered && entries() <= std::numeric_limits<std::uint32_t>::max() ? entries() : 0U;
}

auto summed(Schedule& schedule, id<MTLBuffer> counts, std::size_t entries) -> Outcome<> {
    const auto blocks = blocks_of(entries);
    return buffer(counts.device, blocks_of(blocks) * prefix_block * sizeof(std::uint32_t), MTLResourceStorageModePrivate).and_then([&](id<MTLBuffer> carries) {
        const auto pass = [&](const char* kernel) {
            return schedule.run(Pass{.kernel = {kernel}, .grid = {blocks * prefix_lanes, 1U, 1U}, .arguments = {{0U, Range{counts}}, {1U, Range{carries}}}, .group = MTLSize{prefix_lanes, 1U, 1U}});
        };
        const auto carried = [&] { return pass("prefix_reduce").and_then([&] { return summed(schedule, carries, blocks); }); };
        return schedule.fill(Range{carries}).and_then([&] { return blocks > 1U ? carried() : Outcome<>{}; }).and_then([&] { return pass("prefix_scan"); });
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_neighbors_size_read(const neighbor_grid* grid) noexcept -> size_t { return blocks_of(entries_of(*grid)) * prefix_block * sizeof(std::uint32_t); }

auto simulation_neighbors_index(
    simulation_library* library, void* metal4_queue, void* points, uint32_t count, const neighbor_grid* grid, void* offsets, void* ordered, const simulation_error** error) noexcept -> simulation_status {
    return reported(error, [&] {
        const auto device = library->machine->device();
        const auto placed = borrowed<id<MTLBuffer>>(points);
        const auto starts = borrowed<id<MTLBuffer>>(offsets);
        const auto sorted = borrowed<id<MTLBuffer>>(ordered);
        const auto read = count > 0U ? (count - 1UZ) * grid->stride + std::min(grid->stride, 3U) : 0UZ;
        return valid({
                         {entries_of(*grid) > 0U, "a grid has cells on every axis, at most 65,536 rows and layers where it is deep, and fewer than 2^32 in all"},
                         {grid->reach > 0.0F && grid->stride >= 2U, "a grid states the reach of a neighbor and at least 2 floats a point"},
                         {placed.length >= read * sizeof(float), "the points end before their count"},
                         {starts.length >= simulation_neighbors_size_read(grid), "the offsets need the bytes simulation_neighbors_size_read states"},
                         {sorted.length >= count * sizeof(std::uint32_t), "the order needs 4 bytes a point"},
                     })
            .and_then([&] { return buffer(device, std::max(count, 1U) * sizeof(simd_uint2), MTLResourceStorageModePrivate); })
            .and_then([&](id<MTLBuffer> slots) {
                Schedule schedule{*library->machine, borrowed<id<MTL4CommandQueue>>(metal4_queue), library->pace};
                const auto pass = [&](const char* kernel, std::vector<Argument> arguments) { return schedule.run(Pass{.kernel = {kernel}, .grid = {count, 1U, 1U}, .arguments = std::move(arguments)}); };
                return schedule.fill(Range{starts})
                    .and_then([&] { return pass("neighbor_grid_count", {{0U, Range{placed}}, {1U, Range{starts}}, {2U, Range{slots}}, {3U, bytes(*grid)}}); })
                    .and_then([&] { return summed(schedule, starts, entries_of(*grid)); })
                    .and_then([&] { return pass("neighbor_grid_scatter", {{0U, Range{starts}}, {1U, Range{slots}}, {2U, Range{sorted}}}); })
                    .and_then([&] { return schedule.finish(); });
            });
    });
}
