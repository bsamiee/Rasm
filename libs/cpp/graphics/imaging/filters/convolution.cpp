#include "convolution.h"

#include <algorithm>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"
#include "morphology.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::unlimited;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Axis {
    std::uint32_t hop;
    std::uint32_t blocks;
    std::uint32_t tiles;
};

struct Finished {
    std::uint32_t top;
    std::uint32_t rows;
};

struct Tiling {
    imaging_convolution stated;
    std::uint32_t side;
    Axis across;
    Axis down;
    std::uint32_t band;
    imaging_convolution_tiles record;

    auto lines() const -> std::uint32_t { return std::uint32_t{convolution_line_samples} / side; }

    auto rows() const -> std::uint32_t { return down.tiles + down.blocks - 1U; }

    auto row_lines() const -> std::uint32_t { return 2U * record.pairs * side; }

    auto spread_lines() const -> std::uint32_t { return 2U * across.blocks * down.blocks * side; }

    auto bytes(std::uint64_t held) const -> std::uint64_t { return held * side * sizeof(packed_float4); }

    auto spectrum() const -> scheduling_resource { return scheduling::buffer(bytes(spread_lines()) + sizeof(packed_float4)); }

    auto finished(std::uint32_t first, std::uint32_t rows) const -> std::optional<Finished> {
        const auto past = down.blocks - 1U;
        const auto top = std::max(first, past) - past;
        return first + rows > past ? std::optional{Finished{.top = top, .rows = first + rows - past - top}} : std::nullopt;
    }

    auto at(std::uint32_t row) const -> imaging_convolution_tiles {
        auto placed = record;
        placed.first_row = row;
        return placed;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TILES]

auto axis(std::uint32_t taps, std::uint32_t pixels, std::uint32_t side) -> Axis {
    const auto half = side / 2U;
    const auto blocks = taps <= half + 1U ? 1U : (taps + half - 1U) / half;
    const auto hop = blocks == 1U ? side - taps + 1U : half;
    return {.hop = hop, .blocks = blocks, .tiles = (pixels + hop - 1U) / hop};
}

auto tiled(const imaging_convolution& convolution, const scheduling_request& request) -> Tiling {
    constexpr auto kept_bytes = std::int64_t{1} << 27;
    const auto side = std::uint32_t{convolution_line_samples} / (std::max(convolution.width, convolution.height) <= std::uint32_t{convolution_line_samples} / 4U + 1U ? 2U : 1U);
    const auto across = axis(convolution.width, request.width, side);
    const auto down = axis(convolution.height, request.height, side);
    const auto partner = (across.tiles + 1U) / 2U;
    const auto pairs = partner + across.blocks - 1U;
    const auto past = down.blocks - 1U;
    const auto row_bytes = std::int64_t{pairs} * 2 * side * side * std::int64_t{sizeof(packed_float4)};
    const auto band = static_cast<std::uint32_t>(std::clamp(kept_bytes / row_bytes - past, std::int64_t{1}, std::int64_t{down.tiles} + past));
    return {
        .stated = convolution,
        .side = side,
        .across = across,
        .down = down,
        .band = band,
        .record = {
            .hop_across = across.hop,
            .hop_down = down.hop,
            .blocks_across = across.blocks,
            .blocks_down = down.blocks,
            .partner = partner,
            .pairs = pairs,
            .rows_held = (past + band - 1U) / band * band + band,
            .first_row = 0U
        }
    };
}

// --- [PASSES]

auto over_lines(const Tiling& tiling, const char* function, std::uint32_t across, std::uint32_t down, const scheduling_constant& side) -> scheduling_pass {
    return {
        .function = function,
        .constants = &side,
        .constant_count = 1U,
        .grid = {across, down, 1U},
        .unit = scheduling_unit_groups,
        .group = {tiling.side / std::uint32_t{convolution_lane_samples}, tiling.lines(), 1U},
        .cut = scheduling_axis_flags_all
    };
}

auto side_constant(const Tiling& tiling) -> scheduling_constant { return {.index = convolution_constant_side, .value = tiling.side, .type = scheduling_constant_type_uint}; }

auto transformed_lines(Plan& plan, const Tiling& tiling, Resource lines, std::uint32_t first, std::uint32_t count, float sense) -> void {
    const auto side = side_constant(tiling);
    plan.update(over_lines(tiling, "imaging_fourier_lines", count / tiling.lines(), 1U, side), lines, {.records = {Record{imaging_fourier_lines{.first = first, .sense = sense}}}});
}

auto transform_spread(Plan& plan, const Tiling& tiling, Resource spread, Resource spectrum) -> void {
    const auto side = side_constant(tiling);
    const Record record{tiling.record};
    plan.update(over_lines(tiling, "imaging_convolution_spread", 2U * tiling.across.blocks * tiling.down.blocks, tiling.side / tiling.lines(), side),
        spectrum,
        {.resources = {spread}, .records = {record}},
        scheduling_access_written);
    transformed_lines(plan, tiling, spectrum, 0U, tiling.spread_lines(), 1.0F);
    plan.update({.function = "imaging_convolution_total", .constants = &side, .constant_count = 1U, .grid = {1U, 1U, 1U}}, spectrum, {.records = {record}});
}

auto kept_spectrum(Plan& plan, std::uint32_t role, const Tiling& tiling, std::invocable<Plan&> auto spread) -> Resource {
    return plan.prepared(role, tiling.spectrum(), [&](Plan& made) {
        const auto taps = std::invoke(spread, made);
        const auto spectrum = made.result(role, tiling.spectrum());
        transform_spread(made, tiling, taps, spectrum);
        return spectrum;
    });
}

auto spread_in_tiles(Plan& plan, const Tiling& tiling, const scheduling_request& request, Resource scene, Resource spectrum, Resource picture) -> void {
    const auto side = side_constant(tiling);
    const auto band = tiling.band;
    const auto partner = tiling.record.partner;
    const auto light = plan.scratch(scheduling::buffer(tiling.bytes(std::uint64_t{tiling.record.rows_held} * tiling.row_lines())));
    const auto landed = plan.scratch(scheduling::buffer(tiling.bytes(std::uint64_t{std::min(band, tiling.down.tiles)} * partner * 2U * tiling.down.hop)));
    std::ranges::for_each(std::views::indices((tiling.rows() + band - 1U) / band), [&](std::uint32_t turn) {
        const auto first = turn * band;
        const auto rows = std::min(band, tiling.rows() - first);
        plan.update(over_lines(tiling, "imaging_convolution_rows", 2U * tiling.record.pairs, rows * tiling.side / tiling.lines(), side),
            light,
            {.resources = {scene}, .records = {Record{tiling.stated}, Record{tiling.at(first)}}},
            turn == 0U ? scheduling_access_written : scheduling_access_updated);
        transformed_lines(plan, tiling, light, first % tiling.record.rows_held * tiling.row_lines(), rows * tiling.row_lines(), 1.0F);
        std::ranges::for_each(tiling.finished(first, rows), [&](const Finished& made) {
            const Record placed{tiling.at(made.top)};
            const auto lines = 2U * partner * made.rows;
            auto product = over_lines(tiling, "imaging_convolution_product", tiling.side / tiling.lines(), lines, side);
            product.weight = static_cast<float>(tiling.across.blocks * tiling.down.blocks);
            plan.update(product, landed, {.resources = {light, spectrum}, .records = {placed}}, scheduling_access_written);
            transformed_lines(plan, tiling, landed, 0U, lines * tiling.down.hop, -1.0F);
            const scheduling_pass join{
                .function = "imaging_convolution_join",
                .constants = &side,
                .constant_count = 1U,
                .grid = {request.width, std::min(made.rows * tiling.down.hop, request.height - made.top * tiling.down.hop), 1U},
                .origin = {0U, made.top * tiling.down.hop, 0U},
                .cut = scheduling_axis_flags_all
            };
            plan.update(join, picture, {.resources = {scene, landed}, .records = {Record{tiling.stated}, placed}}, made.top == 0U ? scheduling_access_written : scheduling_access_updated);
        });
    });
}

// --- [SPREADING]

auto planned(const imaging_convolution& convolution, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto widest = 16384.0;
    return every(within("width", convolution.width, 1.0, widest), within("height", convolution.height, 1.0, widest)).transform([&] {
        Plan plan{request, imaging_convolution_role_picture};
        const auto any = plan.picture(scheduling_format_any);
        const auto scene = plan.supplied(imaging_convolution_role_scene, any);
        const auto taps = std::uint64_t{convolution.width} * convolution.height;
        const auto directly = [&] {
            const auto spread = plan.supplied(imaging_convolution_role_spread, plane(scheduling_format_any, convolution.width, convolution.height));
            plan.output({.function = "imaging_convolution_taps", .weight = static_cast<float>(taps)},
                as_role(imaging_convolution_role_picture, any),
                {.resources = {scene, spread}, .records = {Record{convolution}}});
        };
        const auto in_tiles = [&] {
            const auto tiling = tiled(convolution, request);
            const auto spectrum = kept_spectrum(plan, imaging_convolution_role_spectrum, tiling, [&](Plan& made) {
                return made.supplied(imaging_convolution_role_spread, plane(scheduling_format_any, convolution.width, convolution.height));
            });
            spread_in_tiles(plan, tiling, request, scene, spectrum, plan.result(imaging_convolution_role_picture, any));
        };
        const auto stated = plan.holds(imaging_convolution_role_spectrum) || plan.wants(imaging_convolution_role_spectrum);
        taps <= std::uint64_t{convolution_direct_taps} && !stated ? directly() : in_tiles();
        return plan;
    });
}

// --- [RESTORING]

auto carried(const imaging_deconvolution& settings, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr auto longest_side = 16384.0;
    const auto& filter = settings.filter;
    return every(within("width", request.width, 1.0, longest_side),
        within("height", request.height, 1.0, longest_side),
        within("filter.width", filter.width, 1.0, imaging_deconvolution_most_taps),
        within("filter.height", filter.height, 1.0, imaging_deconvolution_most_taps),
        within("filter.noise", filter.noise, 1e-6, 1.0),
        within("filter.smoothness", filter.smoothness, 0.0, unlimited),
        within("overshoot", settings.overshoot, 0.0, greatest_finite),
        within("clipping", settings.clipping, least_normal, unlimited),
        within("rounds", settings.rounds, 1.0, imaging_deconvolution_most_rounds));
}

auto laid(const imaging_deconvolution& settings, std::uint32_t width, std::uint32_t height) -> imaging_convolution {
    return {.width = width, .height = height, .across = settings.across, .down = settings.down, .threshold = 0.0F, .share = 1.0F, .lanes = convolution_lanes_light};
}

auto stated_spread(Plan& plan, const imaging_restoring_filter& filter) -> Resource {
    return plan.required(imaging_deconvolution_role_spread, plane(scheduling_format_any, filter.width, filter.height));
}

auto restoring_filter(Plan& plan, const imaging_deconvolution& settings, const Tiling& restoring, const scheduling_request& request) -> Resource {
    return kept_spectrum(plan, imaging_deconvolution_role_filter, restoring, [&](Plan& made) {
        constexpr std::uint32_t samples{convolution_line_samples};
        const scheduling_constant side{.index = convolution_constant_side, .value = samples, .type = scheduling_constant_type_uint};
        const auto widest = tiled(laid(settings, samples / 2U + 1U, samples / 2U + 1U), request);
        const Record record{settings.filter};
        const auto waves = made.scratch(widest.spectrum());
        transform_spread(made, widest, stated_spread(made, settings.filter), waves);
        made.update(
            {.function = "imaging_deconvolution_gain", .constants = &side, .constant_count = 1U, .grid = {samples, 2U * samples, 1U}, .cut = scheduling_axis_flags_all}, waves, {.records = {record}});
        transformed_lines(made, widest, waves, 0U, widest.spread_lines(), -1.0F);
        return made.run({.function = "imaging_deconvolution_taps",
                            .constants = &side,
                            .constant_count = 1U,
                            .grid = {1U, restoring.stated.height, 1U},
                            .unit = scheduling_unit_groups,
                            .group = {samples / std::uint32_t{convolution_lane_samples}, 1U, 1U},
                            .cut = scheduling_axis_flags_all},
            plane(scheduling_format_rgba32_float, restoring.stated.width, restoring.stated.height),
            {.resources = {waves}, .records = {record}});
    });
}

auto planned(const imaging_deconvolution& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(settings, request).transform([&] {
        constexpr auto widths_that_decide = 6U;
        const auto& filter = settings.filter;
        const auto radius = std::min(widths_that_decide * std::max(filter.width, filter.height), std::uint32_t{imaging_deconvolution_most_taps});
        const auto restoring = tiled(laid(settings, 2U * radius + 1U, 2U * radius + 1U), request);
        const auto spreading = tiled(laid(settings, filter.width, filter.height), request);
        const Record record{settings};
        Plan plan{request, imaging_deconvolution_role_restored};
        const auto any = plan.picture(scheduling_format_any);
        const auto light = plan.picture(scheduling_format_rgba32_float);
        const auto picture = plan.required(imaging_deconvolution_role_picture, any);
        const auto spectrum = restoring_filter(plan, settings, restoring, request);
        const Window reach{.across = static_cast<float>(filter.width / 2U), .down = static_cast<float>(filter.height / 2U)};
        const auto least = extremum_within(plan, picture, light, {.across = -reach.across, .down = -reach.down});
        const auto greatest = extremum_within(plan, picture, light, reach);
        const auto restored = [&](Resource given, const scheduling_resource& output) {
            const auto free = plan.scratch(light);
            spread_in_tiles(plan, restoring, request, given, spectrum, free);
            return plan.run({.function = "imaging_deconvolution_bounded"}, output, {.resources = {picture, free, least, greatest}, .records = {record}});
        };
        const auto unclipped = [&] {
            const auto blur = kept_spectrum(plan, imaging_deconvolution_role_spectrum, spreading, [&](Plan& made) { return stated_spread(made, filter); });
            return std::ranges::fold_left(std::views::iota(1U, settings.rounds), picture, [&](Resource given, std::uint32_t) {
                const auto spread = plan.scratch(light);
                spread_in_tiles(plan, spreading, request, restored(given, light), blur, spread);
                return plan.run({.function = "imaging_deconvolution_unclipped"}, light, {.resources = {picture, spread}, .records = {record}});
            });
        };
        restored(settings.rounds > 1U && std::isfinite(settings.clipping) ? unclipped() : picture, as_role(imaging_deconvolution_role_restored, any));
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_convolution_plan(const imaging_convolution* convolution, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*convolution, *request); }, storage, size, refusal);
}

extern "C" auto imaging_deconvolution_plan(const imaging_deconvolution* deconvolution, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*deconvolution, *request); }, storage, size, refusal);
}
