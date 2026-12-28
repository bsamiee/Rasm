#include "convolution.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>

#include "convolution.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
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

}

auto spread_spectrum(const imaging_convolution& convolution, const scheduling_request& request) -> scheduling_resource {
    const auto tiling = tiled(convolution, request);
    return scheduling::buffer(tiling.bytes(tiling.spread_lines()) + sizeof(packed_float4));
}

auto transform_lines(Plan& plan, const imaging_convolution& convolution, const scheduling_request& request, Resource spectrum, float sense) -> void {
    const auto tiling = tiled(convolution, request);
    transformed_lines(plan, tiling, spectrum, 0U, tiling.spread_lines(), sense);
}

auto transform_spread(Plan& plan, const imaging_convolution& convolution, const scheduling_request& request, Resource spread, Resource spectrum) -> void {
    const auto tiling = tiled(convolution, request);
    const auto side = side_constant(tiling);
    const Record record{tiling.record};
    plan.update(over_lines(tiling, "imaging_convolution_spread", 2U * tiling.across.blocks * tiling.down.blocks, tiling.side / tiling.lines(), side),
        spectrum,
        {.resources = {spread}, .records = {record}},
        scheduling_access_written);
    transform_lines(plan, convolution, request, spectrum, 1.0F);
    plan.update({.function = "imaging_convolution_total", .constants = &side, .constant_count = 1U, .grid = {1U, 1U, 1U}}, spectrum, {.records = {record}});
}

auto spread_in_tiles(Plan& plan, const imaging_convolution& convolution, const scheduling_request& request, Resource scene, Resource spectrum, Resource picture) -> void {
    const auto tiling = tiled(convolution, request);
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
            {.resources = {scene}, .records = {Record{convolution}, Record{tiling.at(first)}}},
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
            plan.update(join, picture, {.resources = {scene, landed}, .records = {Record{convolution}, placed}}, made.top == 0U ? scheduling_access_written : scheduling_access_updated);
        });
    });
}

namespace {

// --- [PLANS]

auto planned(const imaging_convolution& convolution, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto widest = 16384.0;
    return within("width", convolution.width, 1.0, widest).and_then([&] { return within("height", convolution.height, 1.0, widest); }).transform([&] {
        Plan plan{request, imaging_convolution_role_picture};
        const auto any = plane(scheduling_format_any, request.width, request.height);
        const auto scene = plan.supplied(imaging_convolution_role_scene, any);
        const auto taps = std::uint64_t{convolution.width} * convolution.height;
        const auto directly = [&] {
            const auto spread = plan.supplied(imaging_convolution_role_spread, plane(scheduling_format_any, convolution.width, convolution.height));
            plan.run({.function = "imaging_convolution_taps", .weight = static_cast<float>(taps)},
                as_role(imaging_convolution_role_picture, any),
                {.resources = {scene, spread}, .records = {Record{convolution}}});
        };
        const auto in_tiles = [&] {
            const auto content = spread_spectrum(convolution, request);
            const auto spectrum = plan.prepared(imaging_convolution_role_spectrum, content, [&](Plan& made) {
                const auto spread = made.supplied(imaging_convolution_role_spread, plane(scheduling_format_any, convolution.width, convolution.height));
                const auto written = made.result(imaging_convolution_role_spectrum, content);
                transform_spread(made, convolution, request, spread, written);
                return written;
            });
            spread_in_tiles(plan, convolution, request, scene, spectrum, plan.result(imaging_convolution_role_picture, any));
        };
        const auto stated = plan.holds(imaging_convolution_role_spectrum) || plan.wants(imaging_convolution_role_spectrum);
        taps <= std::uint64_t{convolution_direct_taps} && !stated ? directly() : in_tiles();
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
