#include "graphics/effects/simulation/pressure.hpp"

#include <numbers>

namespace graphics::simulation {

using scheduling::bytes;
using scheduling::Pass;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto hierarchy(MTLSize finest) -> std::vector<MTLSize> {
    const auto halved = [finest](std::size_t level) {
        return each_axis(finest, [level](std::size_t length) { return length >> std::min(level, static_cast<std::size_t>(std::max(std::countr_zero(length), 1) - 1)); });
    };
    const auto bottom = [&](std::size_t level) { return count_of(halved(level)) <= pressure_bottom_cells && 2U * longest_of(halved(level)) <= pressure_most_sweeps; };
    const auto last = *std::ranges::find_if(std::views::indices(static_cast<std::size_t>(std::bit_width(longest_of(finest)))), bottom);
    return std::views::indices(last + 1U) | std::views::transform(halved) | std::ranges::to<std::vector>();
}

auto Multigrid::kernel(std::string name, std::vector<scheduling::Constant> constants) const -> scheduling::Kernel {
    return {.name = std::move(name) + (levels.front().source.textureType == MTLTextureType2D ? "_flat" : ""), .constants = std::move(constants)};
}

auto Multigrid::coarsened() const -> std::vector<Pass> {
    const auto pooled = [&](const Level& coarse, const Level& fine) {
        return Pass{.kernel = kernel("pressure_faces"), .grid = coarse.cells, .textures = {coarse.faces, fine.faces, coarse.drains, fine.drains}};
    };
    return std::views::zip_transform(pooled, levels | std::views::drop(1), levels) | std::ranges::to<std::vector>();
}

auto Multigrid::cycled(std::size_t level, bool guessed) const -> std::vector<Pass> {
    const auto& [cells, held, wanted, faces, drains] = levels[level];
    const auto below = level + 1U;
    const id<MTLTexture> _Nullable open = fenced ? faces : nil;
    const auto sweep = [&](std::uint32_t parity, bool blank, bool corrected) {
        return Pass{
            .kernel = kernel("pressure_relax", {{.index = pressure_constant_blank, .value = blank}, {.index = pressure_constant_corrected, .value = corrected}}),
            .grid = {.width = (cells.width + 1U) / 2U, .height = cells.height, .depth = cells.depth},
            .textures = {held, wanted, open, corrected ? levels[below].pressure : nil, drains},
            .arguments = {{.slot = 0U, .value = bytes(pressure_sweep{.domain = domain, .parity = parity})}}
        };
    };
    const auto bottom = [&] {
        const auto longest = longest_of(cells);
        const auto slowest = std::sin(std::numbers::pi / static_cast<double>(longest + 1U));
        const pressure_bottom_solve solve{.domain = domain, .sweeps = static_cast<std::uint32_t>(2U * longest), .relaxation = static_cast<float>(2.0 / (1.0 + slowest))};
        const MTLSize lanes{.width = pressure_bottom_lanes, .height = 1U, .depth = 1U};
        return std::vector{Pass{
            .kernel = kernel("pressure_bottom"),
            .grid = lanes,
            .textures = {held, wanted, open, drains},
            .arguments = {{.slot = 0U, .value = bytes(solve)}},
            .group = lanes,
            .weight = static_cast<double>(solve.sweeps * count_of(cells)) / static_cast<double>(lanes.width),
            .partition = scheduling::Collective{}
        }};
    };
    const auto descend = [&] {
        const Pass restriction{
            .kernel = kernel("pressure_restrict"), .grid = levels[below].cells, .textures = {levels[below].source, held, wanted, open, drains}, .arguments = {{.slot = 0U, .value = bytes(domain)}}
        };
        return flatten_passes(
            std::array{std::vector{sweep(0U, !guessed, false), sweep(1U, false, false), restriction}, cycled(below, false), std::vector{sweep(0U, false, true), sweep(1U, false, false)}});
    };
    return below == levels.size() ? bottom() : descend();
}

}
