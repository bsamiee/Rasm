#include "multigrid.hxx"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>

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

constexpr auto named = [](const Multigrid::Level& level, std::span<const char> deep [[clang::lifetimebound]], std::span<const char> flat [[clang::lifetimebound]]) static {
    return level.kind == scheduling_resource_kind_plane ? flat : deep;
};

constexpr auto kernel = [](const Multigrid::Level& level,
                            std::span<const char> deep [[clang::lifetimebound]],
                            std::span<const char> flat [[clang::lifetimebound]],
                            std::span<const char> lanes [[clang::lifetimebound]],
                            std::span<const char> flat_lanes
                            [[clang::lifetimebound]]) static { return level.format == scheduling_format_rgba32_float ? named(level, lanes, flat_lanes) : named(level, deep, flat); };

auto count_of(const std::array<std::uint32_t, 3>& cells) -> std::uint32_t { return std::ranges::fold_left(cells, 1U, std::multiplies{}); }

auto over(std::span<const char> function, const std::array<std::uint32_t, 3>& cells, const std::array<std::uint32_t, 3>& group = {}) -> scheduling_pass {
    return {.function = function.data(), .grid = {cells[0], cells[1], cells[2]}, .group = {group[0], group[1], group[2]}, .cut = scheduling_axis_flags_all};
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
    const auto content = held_by(coarse, coarse.format);
    coarse.correction = {.solution = plan.scratch(content), .source = plan.scratch(content)};
    const auto weighted = [&](Multigrid::Level level) {
        const auto made = [&](scheduling_format format, Resource above) { return above != Resource::none ? plan.scratch(held_by(level, format)) : Resource::none; };
        level.faces = made(fine.format == scheduling_format_rgba32_float ? fine.format : scheduling_format_rgba16_float, fine.faces);
        level.drains = made(fine.format, fine.drains);
        plan.update(over(named(fine, "imaging_multigrid_faces", "imaging_multigrid_faces_flat"), cells),
            std::array{level.faces, level.drains},
            {.resources = {fine.faces, fine.drains}},
            scheduling_access_written);
        return level;
    };
    return fine.faces != Resource::none || fine.drains != Resource::none ? weighted(coarse) : coarse;
}

auto sweep(Plan& plan, const multigrid_box& box, const Multigrid::Level& fine, const Multigrid::Equation& equation, bool blank, Resource corrected = {}) -> void {
    const auto function = kernel(fine, "imaging_multigrid_relax", "imaging_multigrid_relax_flat", "imaging_multigrid_relax_lanes", "imaging_multigrid_relax_flat_lanes");
    std::ranges::for_each(std::views::indices(2U), [&](std::uint32_t parity) {
        const auto change = parity == 0U ? corrected : Resource::none;
        const bool first = blank && parity == 0U;
        plan.update(over(function, {(fine.cells[0] + 1U) / 2U, fine.cells[1], fine.cells[2]}),
            equation.solution,
            {.resources = {equation.source, fine.faces, change, fine.drains},
                .records = {Record{multigrid_sweep{.box = box, .parity = parity}}},
                .constants = {constant(multigrid_constant_blank, first), constant(multigrid_constant_corrected, change != Resource::none)}},
            first ? scheduling_access_written : scheduling_access_updated);
    });
}

auto cycle(Plan& plan, const multigrid_box& box, std::span<const Multigrid::Level> levels, bool localized, const Multigrid::Equation& equation, bool guessed) -> void {
    const auto& fine = levels.front();
    const auto descend = [&] {
        const auto& coarse = levels[1];
        plan.update(over(kernel(fine, "imaging_multigrid_restrict", "imaging_multigrid_restrict_flat", "imaging_multigrid_restrict_lanes", "imaging_multigrid_restrict_flat_lanes"), coarse.cells),
            coarse.correction.source,
            {.resources = {equation.solution, equation.source, fine.faces, fine.drains}, .records = {Record{box}}},
            scheduling_access_written);
        cycle(plan, box, levels.subspan(1U), localized, coarse.correction, false);
        return coarse.correction.solution;
    };
    const auto relax = [&] {
        sweep(plan, box, fine, equation, !guessed);
        sweep(plan, box, fine, equation, false, levels.size() > 1U ? descend() : Resource::none);
    };
    const auto settle = [&] {
        const auto longest = std::ranges::max(fine.cells);
        const auto slowest = std::sin(std::numbers::pi / static_cast<double>(longest + 1U));
        const multigrid_bottom settled{.box = box, .sweeps = 2U * longest, .relaxation = static_cast<float>(2.0 / (1.0 + slowest))};
        const auto visits = static_cast<float>(settled.sweeps * count_of(fine.cells));
        plan.update({.function = kernel(fine, "imaging_multigrid_bottom", "imaging_multigrid_bottom_flat", "imaging_multigrid_bottom_lanes", "imaging_multigrid_bottom_flat_lanes").data(),
                        .grid = {multigrid_bottom_lanes, 1U, 1U},
                        .group = {multigrid_bottom_lanes, 1U, 1U},
                        .weight = visits / static_cast<float>(multigrid_bottom_lanes)},
            equation.solution,
            {.resources = {equation.source, fine.faces, fine.drains}, .records = {Record{settled}}, .constants = {constant(multigrid_constant_blank, !guessed)}},
            guessed ? scheduling_access_updated : scheduling_access_written);
    };
    levels.size() > 1U || localized ? relax() : settle();
}

}

auto coarsenable(std::uint32_t length) -> std::uint32_t {
    const auto settles = [](std::uint32_t count) static {
        const auto least = data::outcomes::iterate(count, [](std::uint32_t held) static {
            const auto next = fewer(held);
            return held > longest_bottom && next < held ? std::optional{next} : std::nullopt;
        });
        return least % 2U == 0U && least <= longest_bottom;
    };
    return *std::ranges::find_if(std::views::iota(length), settles);
}

// --- [MULTIGRID]

Multigrid::Multigrid(Plan& plan, const multigrid_box& box, const Level& finest, float reach)
    : box_{box} {
    const auto bottom = data::outcomes::iterate(finest, [&](const Level& level) {
        levels_.push_back(level);
        const auto less = coarser(box, level.cells);
        return fits(level) || local(box, level, reach) || less == level.cells ? std::nullopt : std::optional{pooled(plan, level, less)};
    });
    local_ = local(box, bottom, reach) || !fits(bottom);
}

auto Multigrid::solve(Plan& plan, const Equation& equation, std::uint32_t cycles, bool guessed) const -> void {
    const auto count = local_ && levels_.size() == 1U ? 1U : cycles;
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t turn) { cycle(plan, box_, levels_, local_, equation, guessed || turn != 0U); });
}

auto Multigrid::steer(Plan& plan, const Equation& equation, std::uint32_t cycles, bool guessed) const -> void {
    const auto& finest = levels_.front();
    const auto made = [&] { return plan.scratch(held_by(finest, finest.format)); };
    const bool lanes = finest.format == scheduling_format_rgba32_float;
    const auto pair = [&](std::uint64_t size = 1U) { return plan.scratch(buffer<packed_float2>(size * (lanes ? 4U : 1U))); };
    const auto tiles = [](std::uint32_t width) static { return (width + multigrid_tile - 1U) / multigrid_tile; };
    const auto count = tiles(finest.cells[0]) * tiles(finest.cells[1]) * finest.cells[2];
    const auto pieces = pair(count);
    const auto measure = over(kernel(finest, "imaging_multigrid_measure_deep", "imaging_multigrid_measure", "imaging_multigrid_measure_deep_lanes", "imaging_multigrid_measure_lanes"),
        finest.cells,
        {multigrid_tile, multigrid_tile, 1U});
    const auto summed = [&](Resource total, Resource output, Reads reads) {
        reads.constants.push_back(constant(multigrid_constant_curvature, output != Resource::none));
        plan.update(measure, std::array{pieces, output}, reads, scheduling_access_written);
        plan.update({.function = lanes ? "imaging_multigrid_sum_lanes" : "imaging_multigrid_sum", .grid = {multigrid_bottom_lanes, 1U, 1U}, .group = {multigrid_bottom_lanes, 1U, 1U}},
            total,
            {.resources = {pieces}, .records = {Record{count}}},
            scheduling_access_written);
    };
    const auto way = made();
    const auto curved = made();
    const auto change = made();
    const auto sums = pair();
    const auto aligned = pair();
    const auto turn = [&](Resource correction) {
        summed(aligned, Resource::none, {.resources = {correction, curved}});
        plan.update(over(kernel(finest, "imaging_multigrid_search_deep", "imaging_multigrid_search", "imaging_multigrid_search_deep_lanes", "imaging_multigrid_search_lanes"), finest.cells),
            way,
            {.resources = {correction, aligned, sums}});
    };
    const auto residual = [&] {
        plan.update(over(kernel(finest, "imaging_multigrid_residual", "imaging_multigrid_residual_flat", "imaging_multigrid_residual_lanes", "imaging_multigrid_residual_flat_lanes"), finest.cells),
            equation.source,
            {.resources = {equation.solution, finest.faces, finest.drains}, .records = {Record{box_}}});
        return equation.source;
    };
    const auto source = guessed ? residual() : equation.source;
    std::ranges::for_each(std::views::indices(cycles), [&](std::uint32_t step) {
        const auto correction = step == 0U ? std::nullopt : std::optional{change};
        cycle(plan, box_, levels_, local_, {.solution = correction.value_or(way), .source = source}, false);
        std::ranges::for_each(correction, turn);
        summed(sums, curved, {.resources = {way, source, finest.faces, finest.drains}, .records = {Record{box_}}});
        plan.update(over(kernel(finest, "imaging_multigrid_advance_deep", "imaging_multigrid_advance", "imaging_multigrid_advance_deep_lanes", "imaging_multigrid_advance_lanes"), finest.cells),
            std::array{equation.solution, source},
            {.resources = {way, curved, sums}, .constants = {constant(multigrid_constant_blank, !guessed && step == 0U)}});
    });
}

}
