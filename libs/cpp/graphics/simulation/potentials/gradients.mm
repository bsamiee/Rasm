#include "gradients.h"

#include "data/outcomes/traversal.hpp"
#include "poisson.hpp"

namespace {

using data::outcomes::each;
using graphics::scheduling::bytes;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Storing;
using graphics::scheduling::target_of;
using graphics::simulation::borrowed;
using graphics::simulation::flatten_passes;
using graphics::simulation::hierarchy;
using graphics::simulation::Level;
using graphics::simulation::Multigrid;
using graphics::simulation::reported;
using graphics::simulation::valid;
using graphics::simulation::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto padded(std::size_t length) -> std::size_t {
    constexpr auto coarsest = std::size_t{pressure_most_sweeps} / 2U;
    const auto level = *std::ranges::find_if(std::views::iota(0U), [&](unsigned at) { return ((length - 1U) >> at) + 1U < coarsest; });
    const auto cells = ((length - 1U) >> level) + 1U;
    return (cells + cells % 2U) << level;
}

auto solved(const simulation_library& library, const simulation_potential& potential, id<MTLTexture> result) -> std::expected<void, Failure> {
    const auto& problem = potential.problem;
    const MTLSize finest{.width = padded(result.width), .height = padded(result.height), .depth = 1U};
    const auto side = problem.edge == simulation_side_periodic ? simulation_side_periodic : simulation_side_closed;
    const simulation_domain domain{
        .size = {.x = static_cast<float>(finest.width) * problem.pitch, .y = static_cast<float>(finest.height) * problem.pitch, .z = problem.pitch},
        .lower = {side, side, simulation_side_closed},
        .upper = {side, side, simulation_side_closed}
    };
    const auto mask = borrowed<>(potential.mask);
    const bool steered = mask != nil;
    const auto indices = std::views::indices(static_cast<std::size_t>(problem.channels));
    Storing storing{.device = library.device()};
    const auto plane = [&](MTLSize extent, MTLPixelFormat format = MTLPixelFormatR32Float) { return storing.image({.format = format, .extent = extent}); };
    std::vector<Level> levels{};
    std::ranges::for_each(hierarchy(finest),
        [&](MTLSize extent) { levels.push_back({.cells = extent, .pressure = plane(extent), .source = plane(extent), .faces = plane(extent, MTLPixelFormatRGBA16Float), .drains = plane(extent)}); });
    std::array<id<MTLTexture> _Nullable, 4> channels{};
    std::ranges::for_each(indices, [&](std::size_t at) { channels[at] = plane(finest); });
    const id<MTLTexture> _Nullable way = steered ? plane(finest) : nil;
    const id<MTLTexture> _Nullable curved = steered ? plane(finest) : nil;
    const auto sums = storing.room<float>(pressure_sums);
    const auto stated = [&](std::size_t at) {
        return bytes(
            potential_step{.problem = problem, .width = static_cast<std::uint32_t>(result.width), .height = static_cast<std::uint32_t>(result.height), .channel = static_cast<std::uint32_t>(at)});
    };
    const auto solve = [&] {
        auto schedule = library.schedule();
        const auto channel = [&](std::size_t at) {
            auto& finer = levels.front();
            const auto solution = channels[at];
            finer.pressure = steered ? finer.pressure : solution;
            const Multigrid grid{.domain = domain, .fenced = true, .levels = levels};
            const auto flat = [&](const char* kernel, std::vector<id<MTLTexture> _Nullable> textures) {
                return Pass{.kernel = {.name = kernel}, .grid = finest, .textures = std::move(textures), .arguments = {{.slot = 0U, .value = Range{.buffer = sums}}}};
            };
            const Pass measure{
                .kernel = {.name = "pressure_measure"},
                .grid = finest,
                .textures = {curved, way, finer.source, finer.faces, finer.drains},
                .arguments = {{.slot = 0U, .value = bytes(domain)}, {.slot = 1U, .value = Range{.buffer = sums}}}
            };
            const auto steer = [&] {
                return schedule.run(grid.cycled(0U, false))
                    .and_then([&] { return schedule.fill(Range{.buffer = sums, .offset = pressure_sum_aligned * sizeof(float)}); })
                    .and_then([&] { return schedule.run(std::array{flat("pressure_align", {finer.pressure, curved}), flat("pressure_search", {way, finer.pressure})}); })
                    .and_then([&] { return schedule.fill(Range{.buffer = sums}); })
                    .and_then([&] { return schedule.run(std::array{measure, flat("pressure_advance", {solution, finer.source, way, curved})}); });
            };
            const Pass prepare{
                .kernel = {.name = "potential_prepare"},
                .grid = finest,
                .textures =
                    {finer.source, finer.faces, finer.drains, solution, borrowed<>(potential.source), borrowed<>(potential.slopes), borrowed<>(potential.guide), mask, borrowed<>(potential.held)},
                .arguments = {{.slot = 0U, .value = stated(at)}}
            };
            return schedule.run(flatten_passes(std::array{std::vector{prepare}, at == 0U ? grid.coarsened() : std::vector<Pass>{}}))
                .and_then([&] { return schedule.fill(Range{.buffer = sums}); })
                .and_then([&] { return each(std::views::indices(potential.cycles), [&](std::uint32_t) { return steered ? steer() : schedule.run(grid.cycled(0U, true)); }); });
        };
        const Pass compose{
            .kernel = {.name = "potential_compose"},
            .grid = {.width = result.width, .height = result.height, .depth = 1U},
            .textures = {result, channels[0], channels[1], channels[2], channels[3], mask, borrowed<>(potential.held)},
            .arguments = {{.slot = 0U, .value = stated(0U)}}
        };
        return schedule.finish([&] { return each(indices, channel).and_then([&] { return schedule.run(compose); }); });
    };
    return std::move(storing.outcome).and_then(solve);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_potential_solve(simulation_library* library, const simulation_potential* potential, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        const auto& problem = potential->problem;
        const id<MTLTexture> result = borrowed<>(potential->result);
        const std::array inputs{potential->source, potential->slopes, potential->guide, potential->mask, potential->held};
        const auto fits = [&](id<MTLTexture> _Nullable held) { return held == nil || (held.width == result.width && held.height == result.height && held.textureType == MTLTextureType2D); };
        return valid({
                         {.holds = result.textureType == MTLTextureType2D && std::ranges::all_of(inputs, fits, borrowed<>), .reason = "every picture has the pixels of the result"},
                         {.holds = problem.pitch > 0.0F && std::isfinite(problem.pitch) && problem.screening >= 0.0F && std::isfinite(problem.screening),
                             .reason = "the pitch is above zero, and the screening zero or more"},
                         {.holds = within(problem.channels, 4U), .reason = "1 to 4 channels are solved"},
                         {.holds = within(potential->cycles, simulation_most_cycles), .reason = std::format("a solve takes 1 to {} multigrid cycles", +simulation_most_cycles)},
                         {.holds = problem.edge <= simulation_side_periodic, .reason = "an edge is closed, open or periodic"},
                         {.holds = problem.edge != simulation_side_periodic || (padded(result.width) == result.width && padded(result.height) == result.height),
                             .reason = "a picture that repeats has sides of an even number up to 32, times a power of 2"},
                     })
            .and_then([&] { return solved(*library, *potential, result); });
    });
}
