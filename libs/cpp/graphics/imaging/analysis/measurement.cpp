#include "measurement.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <utility>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "measurement.h"
#include "ranks.h"
#include "ranks.hpp"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto ranged(const Imaging_measured& reading) -> Imaging_measured {
    return {
        .reading = imaging_reading_measures,
        .measures = {.x = reading.ranged, .y = reading.ranged, .z = reading.ranged, .w = reading.ranged},
        .ranged = reading.ranged,
        .alpha = reading.alpha,
        .light = reading.light,
        .region = reading.region,
        .coverage = reading.coverage
    };
}

auto limits(Plan& plan, const Measured_pictures& pictures, const Imaging_measured& reading, std::span<const float> shares, const scheduling_request& request) -> Resource {
    const auto content = plane(scheduling_format_rgba32_float, request.width, request.height);
    const auto quantities = plan.run({.function = "imaging_quantities"}, content, {.resources = {pictures.picture, Resource::none, pictures.selection}, .records = {Record{ranged(reading)}}});
    const imaging_ranks ranks{.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_red, .colors = 0U};
    return ranked(plan, quantities, content, ranks, as_role(imaging_measurement_role_ranks, rank_table(ranks)));
}

auto planned(const imaging_measurement& measurement, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto most_rows = 16384.0;
    const auto rows = scheduling::listed(measurement.rows, measurement.row_count);
    const auto shares = scheduling::listed(measurement.shares, measurement.share_count);
    return within("row_count", static_cast<double>(rows.size()), 1.0, most_rows)
        .and_then([&] { return within("share_count", static_cast<double>(shares.size()), 0.0, imaging_ranks_limit); })
        .transform([&] {
            const auto finished = measurement.followed != nullptr ? imaging_measurement_role_followed : imaging_measurement_role_readings;
            Plan plan{request, finished};
            const auto content = plane(scheduling_format_any, request.width, request.height);
            const auto table = plane(scheduling_format_rgba32_float, measured_columns, static_cast<std::uint32_t>(rows.size()));
            Measured_pictures pictures{
                .picture = plan.supplied(imaging_measurement_role_picture, content),
                .other = plan.supplied(imaging_measurement_role_other, content),
                .selection = plan.supplied(imaging_measurement_role_selection, plane(scheduling_format_any, 0U, 0U)),
                .ranks = plan.supplied(imaging_measurement_role_ranks, plane(scheduling_format_any, static_cast<std::uint32_t>(shares.size()), 1U))
            };
            pictures.ranks = pictures.ranks != Resource::none || shares.empty() ? pictures.ranks : limits(plan, pictures, rows.front(), shares, request);
            const auto readings = plan.holds(imaging_measurement_role_readings) ? plan.supplied(imaging_measurement_role_readings, table)
                                                                                : measured_rows(plan, pictures, rows, as_role(imaging_measurement_role_readings, table));
            std::ranges::for_each(
                scheduling::listed(measurement.followed, 1UZ), [&](const Imaging_followed& settings) { followed(plan, readings, as_role(imaging_measurement_role_followed, table), 0U, settings); });
            return plan;
        });
}

}

auto measured_rows(Plan& plan, const Measured_pictures& pictures, std::span<const Imaging_measured> rows, Resource table, std::uint32_t first) -> Resource {
    const auto side = [](std::int32_t first, std::int32_t end) static { return static_cast<std::uint32_t>(std::max(end - first, 0)); };
    const auto read = [](std::uint32_t slot, Resource picture) static {
        return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(picture), .access = scheduling_access_read};
    };
    std::ranges::for_each(std::views::indices(rows.size()), [&](std::size_t index) {
        auto row = rows[index];
        row.row = first + static_cast<std::uint32_t>(index);
        const auto width = side(row.region.left, row.region.right);
        const auto height = side(row.region.top, row.region.bottom);
        const auto parts = plan.scratch(scheduling::buffer(measured_scratch_bytes(width, height), true));
        plan.add({.function = "imaging_measured",
                     .grid = {measured_tiles(width), measured_tiles(height), 1U},
                     .unit = scheduling_unit_groups,
                     .group = {measured_group_side, measured_group_side, 1U},
                     .cut = scheduling_axis_flags_all},
            {{.kind = scheduling_argument_kind_texture, .slot = 0U, .resource = std::to_underlying(table), .access = row.row == 0U ? scheduling_access_written : scheduling_access_updated},
                read(1U, pictures.picture),
                read(2U, pictures.other),
                read(3U, pictures.selection),
                read(4U, pictures.ranks),
                {.kind = scheduling_argument_kind_buffer, .slot = 2U, .resource = std::to_underlying(parts), .access = scheduling_access_updated}},
            {.records = {Record{row}}});
    });
    return table;
}

auto measured_rows(Plan& plan, const Measured_pictures& pictures, std::span<const Imaging_measured> rows, const scheduling_resource& table) -> Resource {
    return measured_rows(plan, pictures, rows, table.source == scheduling_source_caller ? plan.result(table.role, table) : plan.scratch(table), 0U);
}

auto followed(Plan& plan, Resource table, const scheduling_resource& content, std::uint32_t pair, const Imaging_followed& settings) -> Resource {
    const auto kept = plan.kept(pair, content);
    plan.update({.function = "imaging_followed", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all},
        kept.next,
        {.resources = {table, kept.previous}, .records = {Record{settings}}},
        scheduling_access_written);
    return kept.next;
}

}

#pragma clang assume_nonnull end

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_measurement_plan(const imaging_measurement* measurement, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*measurement, *request); }, storage, size, refusal);
}
