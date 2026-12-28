#include "multigrid.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

namespace graphics::imaging {

namespace {

using scheduling::buffer;
using scheduling::constant;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto longest_bottom = std::uint32_t{multigrid_most_sweeps} / 2U;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto named = [](const Multigrid::Level& level, const char* deep [[clang::lifetimebound]], const char* flat [[clang::lifetimebound]]) static {
    return level.kind == scheduling_resource_kind_plane ? flat : deep;
};

constexpr auto kernel = [](const Multigrid::Level& level, const char* deep [[clang::lifetimebound]], const char* flat [[clang::lifetimebound]], const char* lanes [[clang::lifetimebound]]) static {
    return level.format == scheduling_format_rgba32_float ? lanes : named(level, deep, flat);
};

auto count_of(const std::array<std::uint32_t, 3>& cells) -> std::uint32_t { return std::ranges::fold_left(cells, 1U, std::multiplies{}); }

auto over(scheduling_pass pass, const std::array<std::uint32_t, 3>& cells) -> scheduling_pass {
    std::ranges::copy(cells, std::begin(pass.grid));
    pass.cut = scheduling_axis_flags_all;
    return pass;
}

auto held_by(const Multigrid::Level& level, scheduling_format format) -> scheduling_resource {
    return {.kind = level.kind, .format = format, .extent = {level.cells[0], level.cells[1], level.cells[2]}};
}

// --- [LEVELS]

constexpr auto parts(std::uint32_t count, std::uint32_t ratio) -> bool { return count % (2U * ratio) == 0U; }

constexpr auto fewer(std::uint32_t count) -> std::uint32_t { return parts(count, 2U) ? count / 2U : parts(count, 3U) ? count / 3U : count; }

auto coarser(const multigrid_box& box, const std::array<std::uint32_t, 3>& cells) -> std::array<std::uint32_t, 3> {
    constexpr auto alike = 1.5F;
    auto widths = std::array{box.size.x, box.size.y, box.size.z};
    std::ranges::transform(
        widths, cells, widths.begin(), [](float size, std::uint32_t count) static { return fewer(count) < count ? size / static_cast<float>(count) : std::numeric_limits<float>::infinity(); });
    const auto divided = [&, narrowest = std::ranges::min(widths)](std::uint32_t ratio) {
        auto less = cells;
        std::ranges::transform(cells, widths, less.begin(), [=](std::uint32_t count, float width) { return parts(count, ratio) && width <= alike * narrowest ? count / ratio : count; });
        return less;
    };
    const auto halved = divided(2U);
    return halved != cells ? halved : divided(3U);
}

auto local(const multigrid_box& box, const Multigrid::Level& level, float reach) -> bool {
    const std::array sizes{box.size.x, box.size.y, box.size.z};
    return std::ranges::all_of(std::views::zip(sizes, level.cells), [reach](const auto& axis) {
        const auto& [size, cells] = axis;
        return cells == 1U || size >= reach * static_cast<float>(cells);
    });
}

auto fits(const Multigrid::Level& level) -> bool { return count_of(level.cells) <= multigrid_bottom_cells && std::ranges::max(level.cells) <= longest_bottom; }

auto pooled(Plan& plan, const Multigrid::Level& fine, const std::array<std::uint32_t, 3>& cells) -> Multigrid::Level {
    Multigrid::Level coarse{.cells = cells, .kind = fine.kind, .format = fine.format};
    const auto made = [&](scheduling_format format, Resource above) { return above != Resource::none ? plan.scratch(held_by(coarse, format)) : Resource::none; };
    coarse.faces = made(fine.format == scheduling_format_rgba32_float ? fine.format : scheduling_format_rgba16_float, fine.faces);
    coarse.drains = made(fine.format, fine.drains);
    const bool weighted = coarse.faces != Resource::none || coarse.drains != Resource::none;
    std::ranges::for_each(std::views::repeat(coarse, weighted ? 1 : 0), [&](const Multigrid::Level& target) {
        plan.update(over({.function = named(fine, "imaging_multigrid_faces", "imaging_multigrid_faces_flat")}, cells),
            std::array{target.faces, target.drains},
            {.resources = {fine.faces, fine.drains}},
            scheduling_access_written);
    });
    return coarse;
}

}

auto coarsenable(std::uint32_t length) -> std::uint32_t {
    const auto settles = [](std::uint32_t count) static {
        const auto steps = std::views::indices(std::numeric_limits<std::uint32_t>::digits);
        const auto least = std::ranges::fold_left(steps, count, [](std::uint32_t held, int) static { return held > longest_bottom ? fewer(held) : held; });
        return least % 2U == 0U && least <= longest_bottom;
    };
    return *std::ranges::find_if(std::views::iota(length), settles);
}

// --- [MULTIGRID]

Multigrid::Multigrid(Plan& plan, const multigrid_box& box, const Level& finest, float reach)
    : box_{box},
      levels_{data::outcomes::iterate(std::vector{finest},
          [&](const std::vector<Level>& held) {
              const auto& cells = held.back().cells;
              const auto less = coarser(box, cells);
              const bool settled = fits(held.back()) || local(box, held.back(), reach);
              const auto next = [&] {
                  auto levels = held;
                  levels.push_back(pooled(plan, held.back(), less));
                  return levels;
              };
              return settled || less == cells ? std::nullopt : std::optional{next()};
          })},
      local_{local(box, levels_.back(), reach) || !fits(levels_.back())} {}

auto Multigrid::solve(Plan& plan, const Equation& equation, std::uint32_t cycles) const -> void {
    std::ranges::for_each(std::views::indices(local_ && levels_.size() == 1U ? 1U : cycles), [&](std::uint32_t) { cycle(plan, equation, true); });
}

auto Multigrid::steer(Plan& plan, const Equation& equation, std::uint32_t cycles) const -> void {
    const auto& finest = levels_.front();
    const auto made = [&] { return plan.scratch(held_by(finest, scheduling_format_r32_float)); };
    const auto run = [&](scheduling_pass pass, const std::vector<Resource>& targets, const Reads& reads, scheduling_access access = scheduling_access_updated) {
        plan.update(over(pass, finest.cells), targets, reads, access);
    };
    const auto tiles = [](std::uint32_t width) static { return (width + multigrid_tile - 1U) / multigrid_tile; };
    const auto count = tiles(finest.cells[0]) * tiles(finest.cells[1]) * finest.cells[2];
    const auto pieces = plan.scratch(buffer(count * sizeof(packed_float2)));
    const auto summed = [&](const char* function, Resource output, const Reads& reads) {
        const auto total = plan.scratch(buffer(sizeof(packed_float2)));
        const std::array targets{pieces, output};
        plan.update(over({.function = function, .group = {multigrid_tile, multigrid_tile, 1U}}, finest.cells),
            std::span{targets}.first(output != Resource::none ? 2UZ : 1UZ),
            reads,
            scheduling_access_written);
        plan.update({.function = "imaging_multigrid_sum", .grid = {multigrid_bottom_lanes, 1U, 1U}, .group = {multigrid_bottom_lanes, 1U, 1U}},
            total,
            {.resources = {pieces}, .records = {Record{count}}},
            scheduling_access_written);
        return total;
    };
    const auto way = made();
    const auto curved = made();
    const auto advance = [&] {
        const auto sums =
            summed(named(finest, "imaging_multigrid_measure_deep", "imaging_multigrid_measure"), curved, {.resources = {way, equation.source, finest.faces, finest.drains}, .records = {Record{box_}}});
        run({.function = named(finest, "imaging_multigrid_advance_deep", "imaging_multigrid_advance")}, {equation.solution, equation.source}, {.resources = {way, curved, sums}});
        return sums;
    };
    const auto turned = [&](Resource previous, std::uint32_t) {
        const auto change = made();
        cycle(plan, {.solution = change, .source = equation.source}, false);
        const auto aligned = summed(named(finest, "imaging_multigrid_align_deep", "imaging_multigrid_align"), Resource::none, {.resources = {change, curved}});
        run({.function = named(finest, "imaging_multigrid_search_deep", "imaging_multigrid_search")}, {way}, {.resources = {change, aligned, previous}});
        return advance();
    };
    std::ranges::for_each(std::views::repeat(equation, finest.kind == scheduling_resource_kind_volume ? 1 : 0),
        [&](const Equation& guess) { run({.function = "imaging_multigrid_residual"}, {guess.source}, {.resources = {guess.solution, finest.faces, finest.drains}, .records = {Record{box_}}}); });
    cycle(plan, {.solution = way, .source = equation.source}, false);
    std::ranges::fold_left(std::views::iota(1U, cycles), advance(), turned);
}

auto Multigrid::cycle(Plan& plan, const Equation& equation, bool guessed, std::size_t level) const -> void {
    const auto relax = [&] {
        sweep(plan, levels_.back(), equation, !guessed);
        sweep(plan, levels_.back(), equation, false);
    };
    level + 1U < levels_.size() ? descend(plan, equation, guessed, level) : local_ ? relax() : settle(plan, equation, guessed);
}

auto Multigrid::settle(Plan& plan, const Equation& equation, bool guessed) const -> void {
    const auto& bottom = levels_.back();
    const auto longest = std::ranges::max(bottom.cells);
    const auto slowest = std::sin(std::numbers::pi / static_cast<double>(longest + 1U));
    const multigrid_bottom settled{.box = box_, .sweeps = 2U * longest, .relaxation = static_cast<float>(2.0 / (1.0 + slowest))};
    const auto visits = static_cast<float>(settled.sweeps * count_of(bottom.cells));
    plan.update({.function = kernel(bottom, "imaging_multigrid_bottom", "imaging_multigrid_bottom_flat", "imaging_multigrid_bottom_lanes"),
                    .grid = {multigrid_bottom_lanes, 1U, 1U},
                    .group = {multigrid_bottom_lanes, 1U, 1U},
                    .weight = visits / static_cast<float>(multigrid_bottom_lanes)},
        equation.solution,
        {.resources = {equation.source, bottom.faces, bottom.drains}, .records = {Record{settled}}, .constants = {constant(multigrid_constant_blank, guessed ? 0U : 1U)}},
        guessed ? scheduling_access_updated : scheduling_access_written);
}

auto Multigrid::sweep(Plan& plan, const Level& fine, const Equation& equation, bool blank, Resource corrected) const -> void {
    const auto function = kernel(fine, "imaging_multigrid_relax", "imaging_multigrid_relax_flat", "imaging_multigrid_relax_lanes");
    std::ranges::for_each(std::views::indices(2U), [&](std::uint32_t parity) {
        const auto change = parity == 0U ? corrected : Resource::none;
        plan.update(over({.function = function}, {(fine.cells[0] + 1U) / 2U, fine.cells[1], fine.cells[2]}),
            equation.solution,
            {.resources = {equation.source, fine.faces, change, fine.drains},
                .records = {Record{multigrid_sweep{.box = box_, .parity = parity}}},
                .constants = {constant(multigrid_constant_blank, blank && parity == 0U ? 1U : 0U), constant(multigrid_constant_corrected, change != Resource::none ? 1U : 0U)}});
    });
}

auto Multigrid::descend(Plan& plan, const Equation& equation, bool guessed, std::size_t level) const -> void {
    const auto& fine = levels_[level];
    const auto& coarse = levels_[level + 1U];
    const auto made = [&] { return plan.scratch(held_by(coarse, coarse.format)); };
    const Equation correction{.solution = made(), .source = made()};
    sweep(plan, fine, equation, !guessed);
    plan.update(over({.function = kernel(fine, "imaging_multigrid_restrict", "imaging_multigrid_restrict_flat", "imaging_multigrid_restrict_lanes")}, coarse.cells),
        correction.source,
        {.resources = {equation.solution, equation.source, fine.faces, fine.drains}, .records = {Record{box_}}},
        scheduling_access_written);
    cycle(plan, correction, false, level + 1U);
    sweep(plan, fine, equation, false, correction.solution);
}

}
