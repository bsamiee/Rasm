#include "graphics/effects/simulation/pressure.hpp"

namespace {

using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::each;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Shape;
using graphics::scheduling::target_of;
using graphics::scheduling::texture;
using graphics::simulation::borrowed;
using graphics::simulation::hierarchy;
using graphics::simulation::joined;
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
    const auto device = library.device();
    const MTLSize finest{.width = padded(result.width), .height = padded(result.height), .depth = 1U};
    const auto side = problem.edge == simulation_side_periodic ? simulation_side_periodic : simulation_side_closed;
    const simulation_domain domain{
        .size = {.x = static_cast<float>(finest.width) * problem.pitch, .y = static_cast<float>(finest.height) * problem.pitch, .z = problem.pitch},
        .lower = {side, side, simulation_side_closed},
        .upper = {side, side, simulation_side_closed}
    };
    std::vector<Level> levels{};
    std::array<id<MTLTexture> _Nullable, 4> channels{};
    const auto cells = [&](MTLPixelFormat format, MTLSize extent) { return texture(device, Shape{.format = format, .extent = extent}); };
    const auto level = [&](MTLSize extent) {
        return cells(MTLPixelFormatR32Float, extent).and_then([&](id<MTLTexture> pressure) {
            return cells(MTLPixelFormatR32Float, extent).and_then([&](id<MTLTexture> source) {
                return cells(MTLPixelFormatRGBA16Float, extent).and_then([&](id<MTLTexture> faces) {
                    return cells(MTLPixelFormatR32Float, extent).transform([&](id<MTLTexture> drains) {
                        levels.push_back({.cells = extent, .pressure = pressure, .source = source, .faces = faces, .drains = drains});
                    });
                });
            });
        });
    };
    const auto indices = std::views::indices(static_cast<std::size_t>(problem.channels));
    const auto other = [&](id<MTLTexture> _Nullable __strong& held) { return cells(MTLPixelFormatR32Float, finest).transform([&](id<MTLTexture> made) { held = made; }); };
    id<MTLTexture> _Nullable way{};
    id<MTLTexture> _Nullable curved{};
    const auto mask = borrowed<id<MTLTexture>>(potential.mask);
    const bool steered = mask != nil;
    const auto stated = [&](std::size_t at) {
        return bytes(
            potential_step{.problem = problem, .width = static_cast<std::uint32_t>(result.width), .height = static_cast<std::uint32_t>(result.height), .channel = static_cast<std::uint32_t>(at)});
    };
    const auto solve = [&](id<MTLBuffer> sums) {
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
                    {finer.source,
                        finer.faces,
                        finer.drains,
                        solution,
                        borrowed<id<MTLTexture>>(potential.source),
                        borrowed<id<MTLTexture>>(potential.slopes),
                        borrowed<id<MTLTexture>>(potential.guide),
                        mask,
                        borrowed<id<MTLTexture>>(potential.held)},
                .arguments = {{.slot = 0U, .value = stated(at)}}
            };
            return schedule.run(joined(std::array{std::vector{prepare}, at == 0U ? grid.coarsened() : std::vector<Pass>{}}))
                .and_then([&] { return schedule.fill(Range{.buffer = sums}); })
                .and_then([&] { return each(std::views::indices(potential.cycles), [&](std::uint32_t) { return steered ? steer() : schedule.run(grid.cycled(0U, true)); }); });
        };
        const Pass compose{
            .kernel = {.name = "potential_compose"},
            .grid = {.width = result.width, .height = result.height, .depth = 1U},
            .textures = {result, channels[0], channels[1], channels[2], channels[3], mask, borrowed<id<MTLTexture>>(potential.held)},
            .arguments = {{.slot = 0U, .value = stated(0U)}}
        };
        return each(indices, channel).and_then([&] { return schedule.run(compose); }).and_then([&] { return schedule.finish(); });
    };
    return each(hierarchy(finest), level)
        .and_then([&] { return each(indices, [&](std::size_t at) { return other(channels[at]); }); })
        .and_then([&] { return steered ? other(way).and_then([&] { return other(curved); }) : std::expected<void, Failure>{}; })
        .and_then([&] { return buffer(device, pressure_sums * sizeof(float)); })
        .and_then(solve);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_potential_solve(simulation_library* library, const simulation_potential* potential, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        const auto& problem = potential->problem;
        const id<MTLTexture> result = borrowed<id<MTLTexture>>(potential->result);
        const std::array inputs{
            borrowed<id<MTLTexture>>(potential->source),
            borrowed<id<MTLTexture>>(potential->slopes),
            borrowed<id<MTLTexture>>(potential->guide),
            borrowed<id<MTLTexture>>(potential->mask),
            borrowed<id<MTLTexture>>(potential->held)
        };
        const auto fits = [&](id<MTLTexture> _Nullable held) { return held == nil || (held.width == result.width && held.height == result.height && held.textureType == MTLTextureType2D); };
        return valid({
                         {.holds = result.textureType == MTLTextureType2D && std::ranges::all_of(inputs, fits), .reason = "every picture has the pixels of the result"},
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
