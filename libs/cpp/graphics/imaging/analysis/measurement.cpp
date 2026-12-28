#include "measurement.hpp"

#include <algorithm>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"
#include "measurement.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using data::outcomes::each;
using scheduling::as_role;
using scheduling::every;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::storage;
using scheduling::texture;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Measured_source {
    Measured_pictures pictures;
    Imaging_measured reading;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RESOURCES]

auto made(Plan& plan, const scheduling_resource& content) -> Resource { return content.source == scheduling_source_caller ? plan.result(content.role, content) : plan.scratch(content); }

auto numbers(std::uint32_t width, std::uint32_t height) -> scheduling_resource { return plane(scheduling_format_rgba32_float, width, height); }

auto read_by(const Measured_pictures& pictures, std::same_as<Resource> auto... beside) -> std::vector<Resource> {
    return {pictures.picture, pictures.other, pictures.selection, pictures.ranks, beside...};
}

// --- [RANKS]

auto ranked_by(const Imaging_measured& reading, imaging_ranks_order order) -> Imaging_measured {
    const bool ranges = order == imaging_ranks_order_ranged;
    const auto measure = reading.ranged;
    return {
        .reading = ranges ? imaging_reading_measures : reading.reading,
        .measures = ranges ? imaging_measures{.x = measure, .y = measure, .z = measure, .w = measure} : reading.measures,
        .ranged = measure,
        .alpha = reading.alpha,
        .light = reading.light,
        .stops = ranges ? 0U : reading.stops,
        .floor = reading.floor,
        .limits = reading.limits,
        .region = reading.region,
        .band = reading.band == measured_band_limits ? measured_band_limits : measured_band_none,
        .low = reading.low,
        .high = reading.high,
        .coverage = reading.coverage
    };
}

auto rising(const imaging_ranks& ranks) -> std::vector<Ranked_share> {
    auto shares = std::views::enumerate(borrowed(ranks.shares, ranks.count))
                  | std::views::transform([](const auto& row) static { return Ranked_share{.share = std::get<1>(row), .column = static_cast<std::uint32_t>(std::get<0>(row))}; })
                  | std::ranges::to<std::vector>();
    std::ranges::stable_sort(shares, {}, &Ranked_share::share);
    return shares;
}

auto scored(Plan& plan, const Measured_pictures& pictures, const Imaging_measured& pixels, const scheduling_resource& output) -> void {
    constexpr auto lanes = 4U;
    const auto [width, height, _] = output.extent;
    const auto count = width * height;
    const auto scores = plan.scratch(scheduling::buffer(std::uint64_t{count} * sizeof(packed_float4)));
    std::ranges::for_each(std::views::indices(lanes), [&](std::uint32_t lane) {
        const Record record{Scored_lane{.lane = lane, .count = count}};
        const auto keys = plan.run({.function = "imaging_score_keys", .grid = {width, height, 1U}, .cut = scheduling_axis_flags_all},
            scheduling::pairs(count),
            {.resources = {pictures.picture, pictures.other}, .records = {Record{pixels}, record}});
        const auto pairs = scheduling::sorted(plan, keys, {.capacity = count, .first = 0U, .last = 32U, .descending = 0U});
        const auto starts = plan.run({.function = "imaging_score_runs", .grid = {count, 1U, 1U}}, scheduling::counts(count), {.resources = {pairs}});
        const auto runs = scheduling::summed(plan, starts, count);
        const auto firsts = scheduling::kept(plan, runs, count);
        plan.update({.function = "imaging_score_ranks", .grid = {count, 1U, 1U}}, scores, {.resources = {pairs, runs, firsts}, .records = {record}});
    });
    plan.run({.function = "imaging_score_picture"}, output, {.resources = {scores}});
}

// --- [PALETTES]

auto thinned(const scheduling_request& request, std::uint32_t most) -> scheduling_resource {
    const auto [width, height] = std::pair{request.width, request.height};
    const auto across = std::clamp(static_cast<std::uint32_t>(std::lround(std::sqrt(static_cast<double>(most) * width / height))), 1U, std::min(width, std::max(most, 1U)));
    return most == 0U || std::uint64_t{width} * height <= most ? numbers(width, height) : numbers(across, std::clamp(most / across, 1U, height));
}

auto as_quantities(Resource quantities, const scheduling_resource& content) -> Measured_source {
    return {
        .pictures = {.picture = quantities},
        .reading = {
            .measures = {.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_coverage},
            .ranged = imaging_measure_coverage,
            .alpha = metal_pixel_alpha_straight,
            .region = {.left = 0, .top = 0, .right = static_cast<std::int32_t>(content.extent[0]), .bottom = static_cast<std::int32_t>(content.extent[1])},
            .gain = 1.0F,
            .ranged_power = 1.0F
        }
    };
}

auto clustered(Plan& plan, const Measured_source& source, const scheduling_resource& content, const imaging_palette& palette, const scheduling_resource& table) -> Resource {
    const auto shares = std::views::indices(palette.count)
                        | std::views::transform([&](std::uint32_t at) { return (static_cast<float>(at) + 0.5F) / static_cast<float>(palette.count); })
                        | std::ranges::to<std::vector>();
    const imaging_ranks steps{.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_greatest, .lanes = 1U};
    const auto seeds = ranked(plan, source.pictures, source.reading, content, steps, rank_table(steps));
    const Record record{palette};
    return std::ranges::fold_left(std::views::indices(palette.turns), seeds, [&](Resource held, std::uint32_t turn) {
        const auto sums = plan.scratch(scheduling::buffer(std::uint64_t{palette.count} * sizeof(Palette_sums), true));
        plan.update({.function = "imaging_palette_gather", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(palette.count)},
            sums,
            {.resources = read_by(source.pictures, held), .records = {Record{source.reading}, record}});
        return plan.run({.function = "imaging_palette_means"}, turn + 1U == palette.turns ? table : numbers(palette.count, 2U), {.resources = {held, sums}, .records = {record}});
    });
}

// --- [SCOPES]

auto tallied(Plan& plan, const Measured_pictures& pictures, const imaging_scope& scope, const scheduling_resource& tallies) -> Resource {
    const auto held = made(plan, tallies);
    const auto& region = scope.pixels.region;
    const auto [width, height] = region_extent(region);
    const auto [left, top] = region_extent({.left = 0, .top = 0, .right = region.left, .bottom = region.top});
    plan.add({.function = "imaging_scope_tally", .grid = {width, height, 1U}, .origin = {left, top, 0U}, .cut = scheduling_axis_flags_all},
        {texture(0U, pictures.picture), texture(1U, pictures.other), texture(2U, pictures.selection), texture(3U, pictures.ranks), storage(2U, held, scheduling_access_updated)},
        {.records = {Record{scope}}});
    return held;
}

auto drawn(Plan& plan, Resource tallies, const imaging_scope_view& view, const scheduling_resource& content) -> Resource {
    const auto held = made(plan, content);
    const auto [width, height] = region_extent(view.drawing.scope.pixels.region);
    auto drawing = view.drawing;
    drawing.pixels = static_cast<float>(width) * static_cast<float>(height);
    drawing.marks = static_cast<std::uint32_t>(view.mark_count);
    std::vector marks(std::from_range, borrowed(view.marks, view.mark_count));
    marks.resize(std::max(marks.size(), 1UZ));
    plan.add({.function = "imaging_scope_drawn", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(1UZ + view.mark_count)},
        {texture(0U, held, scheduling_access_written), storage(2U, tallies, scheduling_access_read)},
        {.records = {Record{drawing}, Record{marks}}});
    return held;
}

// --- [CELLS]

auto tile_pixels(const Imaging_measured& pixels, const imaging_tiles& tiles) -> std::uint64_t {
    const auto [width, height] = region_extent(pixels.region);
    const auto longest = [](std::uint32_t side, std::uint32_t count) static { return std::uint64_t{(side + count - 1U) / count}; };
    return std::max(longest(width, tiles.columns) * longest(height, tiles.rows), std::uint64_t{1});
}

// --- [REFUSALS]

auto carried(const imaging_measurement& measurement, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr auto most_rows = 16384.0;
    constexpr auto longest = 32768.0;
    const auto asked = [](auto wanted, auto check) static { return each(borrowed(wanted, 1UZ), check); };
    return every(sized(request, longest),
        within("row_count", measurement.row_count, 1.0, most_rows),
        asked(measurement.ranks, [](const imaging_ranks& ranks) static { return within("ranks.count", ranks.count, 1.0, imaging_ranks_limit); }),
        asked(measurement.palette,
            [](const imaging_palette& palette) static {
                return every(within("palette.count", palette.count, 1.0, imaging_palette_limit), within("palette.turns", palette.turns, 1.0, imaging_palette_turn_limit));
            }),
        asked(measurement.scope,
            [](const imaging_scope_view& view) static {
                const auto& scope = view.drawing.scope;
                return every(within("scope.mark_count", view.mark_count, 0.0, imaging_scope_most_marks),
                    within("scope.planes", scope.planes, 1.0, imaging_scope_planes),
                    within("scope.columns", scope.columns, 1.0, imaging_scope_most_bins),
                    within("scope.rows", scope.rows, 1.0, imaging_scope_most_bins));
            }),
        asked(measurement.patches,
            [](const imaging_patches& patches) static { return every(within("patches.columns", patches.columns, 1.0, longest), within("patches.rows", patches.rows, 1.0, longest)); }),
        asked(measurement.tiles,
            [](const imaging_tiles& tiles) static {
                return every(within("tiles.columns", tiles.columns, 1.0, longest),
                    within("tiles.rows", tiles.rows, 1.0, longest),
                    within("tiles.high", tiles.high, tiles.low, 1.0),
                    within("tiles.low", tiles.low, 0.0, 1.0));
            }))
        .and_then([&] { return asked(measurement.tiles, [&](const imaging_tiles& tiles) { return within("tiles.pixels", tile_pixels(*measurement.rows, tiles), 1.0, imaging_tile_most_pixels); }); });
}

// --- [ANSWERS]

auto planned(const imaging_measurement& measurement, const scheduling_request& request) -> Plan {
    const auto rows = borrowed(measurement.rows, measurement.row_count);
    const auto& pixels = rows.front();
    const auto any = plane(scheduling_format_any, request.width, request.height);
    const auto any_size = plane(scheduling_format_any, 0U, 0U);
    const auto each_pixel = numbers(request.width, request.height);
    Plan plan{request, measurement.followed != nullptr ? imaging_measurement_role_followed : imaging_measurement_role_readings};
    const auto given = plan.supplied(imaging_measurement_role_quantities, any);
    const auto source_of = [&](const Imaging_measured& reading, const Measured_pictures& pictures) {
        return given != Resource::none ? as_quantities(given, each_pixel) : Measured_source{.pictures = pictures, .reading = reading};
    };
    Measured_pictures pictures{
        .picture = plan.supplied(imaging_measurement_role_picture, any),
        .other = plan.supplied(imaging_measurement_role_other, any),
        .selection = plan.supplied(imaging_measurement_role_selection, any_size),
        .ranks = plan.supplied(imaging_measurement_role_ranks, any_size)
    };
    std::ranges::for_each(borrowed(measurement.ranks, plan.holds(imaging_measurement_role_ranks) ? 0UZ : 1UZ), [&](const imaging_ranks& ranks) {
        const auto source = source_of(ranked_by(pixels, ranks.order), pictures);
        pictures.ranks = ranked(plan, source.pictures, source.reading, each_pixel, ranks, as_role(imaging_measurement_role_ranks, rank_table(ranks)));
    });

    const auto table = numbers(measurement.single != 0U ? 1U : std::uint32_t{measured_columns}, static_cast<std::uint32_t>(rows.size()));
    const auto readings = plan.holds(imaging_measurement_role_readings) ? plan.supplied(imaging_measurement_role_readings, table)
                                                                        : measured_rows(plan, pictures, rows, as_role(imaging_measurement_role_readings, table));
    std::ranges::for_each(borrowed(measurement.followed, 1UZ), [&](const Imaging_followed& settings) { followed(plan, readings, as_role(imaging_measurement_role_followed, table), 0U, settings); });
    std::ranges::for_each(rows.first(plan.wants(imaging_measurement_role_scores) ? 1UZ : 0UZ),
        [&](const Imaging_measured& reading) { scored(plan, pictures, reading, as_role(imaging_measurement_role_scores, each_pixel)); });

    const auto source = source_of(pixels, pictures);
    const auto quantified = [&](const scheduling_resource& content) {
        return plan.run({.function = "imaging_quantities"}, content, {.resources = read_by(source.pictures), .records = {Record{source.reading}}});
    };
    quantified(as_role(imaging_measurement_role_quantities, each_pixel));
    std::ranges::for_each(borrowed(measurement.palette, 1UZ), [&](const imaging_palette& palette) {
        const auto held = numbers(palette.count, 2U);
        const auto samples = thinned(request, palette.samples);
        const bool fewer = samples.extent[0] != request.width || samples.extent[1] != request.height;
        const auto found = [&] { return clustered(plan, fewer ? as_quantities(quantified(samples), samples) : source, samples, palette, as_role(imaging_measurement_role_palette, held)); };
        const auto colors = plan.holds(imaging_measurement_role_palette) ? plan.supplied(imaging_measurement_role_palette, held) : found();
        const Record record{palette};
        plan.run({.function = "imaging_palette_entries"}, as_role(imaging_measurement_role_entries, numbers(palette.count, 1U)), {.resources = {colors}, .records = {record}});
        plan.run({.function = "imaging_palette_labels", .weight = static_cast<float>(palette.count)},
            as_role(imaging_measurement_role_labels, each_pixel),
            {.resources = read_by(source.pictures, colors), .records = {Record{source.reading}, record}});
    });

    std::ranges::for_each(borrowed(measurement.scope, 1UZ), [&](const imaging_scope_view& view) {
        const auto& scope = view.drawing.scope;
        const auto counts = as_role(imaging_measurement_role_tallies, scheduling::buffer(imaging_scope_bytes(&scope), true));
        const auto tallies = plan.holds(imaging_measurement_role_tallies) ? plan.supplied(imaging_measurement_role_tallies, counts) : tallied(plan, pictures, scope, counts);
        drawn(plan, tallies, view, as_role(imaging_measurement_role_drawing, plane(scheduling_format_rgba16_float, view.width, view.height)));
        const auto counted = made(plan, as_role(imaging_measurement_role_counts, numbers(scope.columns, scope.rows)));
        plan.add({.function = "imaging_scope_tallies", .grid = {scope.columns, scope.rows, 1U}, .cut = scheduling_axis_flags_all},
            {texture(0U, counted, scheduling_access_written), storage(2U, tallies)},
            {.records = {Record{scope}}});
        plan.output({.function = "imaging_scope_cells"}, as_role(imaging_measurement_role_cells, each_pixel), {.resources = {pictures.picture}, .records = {Record{scope}}});
    });

    std::ranges::for_each(borrowed(measurement.tiles, 1UZ), [&](const imaging_tiles& tiles) {
        const auto threads = static_cast<std::uint32_t>(std::min(tile_pixels(pixels, tiles), std::uint64_t{imaging_tile_threads}));
        plan.run({.function = "imaging_tile_tones",
                     .grid = {tiles.columns, tiles.rows, 1U},
                     .unit = scheduling_unit_groups,
                     .group = {threads, 1U, 1U},
                     .cut = scheduling_axis_flags_all,
                     .weight = static_cast<float>(tile_pixels(pixels, tiles))},
            as_role(imaging_measurement_role_tones, numbers(tiles.columns, tiles.rows)),
            {.resources = read_by(pictures), .records = {Record{pixels}, Record{tiles}}});
    });
    std::ranges::for_each(borrowed(measurement.patches, 1UZ), [&](const imaging_patches& patches) {
        constexpr std::int32_t most{imaging_patch_most_taps};
        plan.run({.function = "imaging_patch_means", .weight = static_cast<float>(std::clamp(patches.taps_across, 1, most) * std::clamp(patches.taps_down, 1, most))},
            as_role(imaging_measurement_role_patches, numbers(patches.columns, patches.rows)),
            {.resources = read_by(pictures), .records = {Record{pixels}, Record{patches}}});
    });

    std::ranges::for_each(borrowed(measurement.sum, 1UZ), [&](const imaging_running_sum& sum) {
        const bool upright = sum.upright != 0U;
        const bool whole = sum.whole != 0U;
        const auto lines = upright ? request.width : request.height;
        plan.run({.function = "imaging_running_sum", .grid = {1U, lines, 1U}, .unit = scheduling_unit_simdgroups, .weight = static_cast<float>(upright ? request.height : request.width)},
            as_role(imaging_measurement_role_sums, numbers(whole && !upright ? 1U : request.width, whole && upright ? 1U : request.height)),
            {.resources = {pictures.picture}, .records = {Record{sum}}});
    });
    const auto digest = as_role(imaging_measurement_role_digest, scheduling::buffer(std::uint64_t{imaging_digest_words} * sizeof(std::uint32_t), true));
    plan.update({.function = "imaging_digest", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all}, made(plan, digest), {.resources = {pictures.picture}});
    return plan;
}

}

// --- [STEPS]

auto measured_rows(Plan& plan, const Measured_pictures& pictures, std::span<const Imaging_measured> rows, Resource table, std::uint32_t first) -> Resource {
    constexpr auto most = std::size_t{measured_batch_rows};
    const auto around = [](const Sample_region& held, const Sample_region& next) static {
        return Sample_region{.left = std::min(held.left, next.left), .top = std::min(held.top, next.top), .right = std::max(held.right, next.right), .bottom = std::max(held.bottom, next.bottom)};
    };
    std::ranges::for_each(std::views::indices((rows.size() + most - 1U) / most), [&](std::size_t turn) {
        const auto read = rows.subspan(turn * most, std::min(most, rows.size() - turn * most));
        const auto row = first + static_cast<std::uint32_t>(turn * most);
        const auto region = std::ranges::fold_left(read | std::views::transform(&Imaging_measured::region), read.front().region, around);
        const auto [width, height] = region_extent(region);
        const auto tiles = [](std::uint32_t side) static { return std::max((side + measured_tile_side - 1U) / measured_tile_side, 1U); };
        const auto count = static_cast<std::uint32_t>(read.size());
        const auto parts = plan.scratch(scheduling::buffer(std::uint64_t{tiles(width)} * tiles(height) * count * measured_part_rows * sizeof(packed_float4)));
        plan.add({.function = "imaging_measured",
                     .grid = {tiles(width), tiles(height), 1U},
                     .unit = scheduling_unit_groups,
                     .group = {measured_group_side, measured_group_side, 1U},
                     .cut = scheduling_axis_flags_all,
                     .weight = static_cast<float>(count)},
            {texture(0U, table, row == 0U ? scheduling_access_written : scheduling_access_updated),
                texture(1U, pictures.picture),
                texture(2U, pictures.other),
                texture(3U, pictures.selection),
                texture(4U, pictures.ranks),
                storage(2U, plan.scratch(scheduling::buffer(sizeof(std::uint32_t), true)), scheduling_access_updated),
                storage(3U, parts, scheduling_access_updated)},
            {.records = {Record{read}, Record{Measured_batch{.region = region, .count = count, .first = row}}}});
    });
    return table;
}

auto measured_rows(Plan& plan, const Measured_pictures& pictures, std::span<const Imaging_measured> rows, const scheduling_resource& table) -> Resource {
    return measured_rows(plan, pictures, rows, made(plan, table), 0U);
}

auto followed(Plan& plan, Resource table, const scheduling_resource& content, std::uint32_t pair, const Imaging_followed& settings) -> Resource {
    const auto kept = plan.kept(pair, content);
    plan.update({.function = "imaging_followed", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all},
        kept.next,
        {.resources = {table, kept.previous}, .records = {Record{settings}}},
        scheduling_access_written);
    return kept.next;
}

auto ranked(Plan& plan, const Measured_pictures& pictures, const Imaging_measured& reading, const scheduling_resource& content, const imaging_ranks& ranks, const scheduling_resource& table)
    -> Resource {
    constexpr auto key_bits = 64U;
    constexpr auto value_bits = 32U;
    constexpr std::uint32_t digit_bits{ranks_digit_bits};
    const auto count = static_cast<std::uint32_t>(ranks.count);
    const Record shares{rising(ranks)};
    const Record pixels{reading};
    const auto reads = [&](Resource held) { return std::vector{pictures.picture, pictures.other, pictures.selection, held}; };
    const auto places = scheduling::buffer(std::uint64_t{count} * sizeof(Ranks_found));
    const auto turn_at = [&](std::uint32_t digits) { return Ranks_turn{.count = count, .shift = key_bits - digit_bits * digits, .order = ranks.order}; };
    const auto digits = (ranks.lanes != 0U ? key_bits : value_bits) / digit_bits;
    const auto nothing = plan.scratch(scheduling::buffer(places.bytes, true));
    const auto found = std::ranges::fold_left(std::views::indices(digits), nothing, [&](Resource held, std::uint32_t digit) {
        const Record turn{turn_at(digit + 1U)};
        const auto counts = plan.scratch(scheduling::buffer(std::uint64_t{count} * ranks_digits * sizeof(std::uint32_t), true));
        plan.update(
            {.function = "imaging_ranks_count", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all}, counts, {.resources = reads(held), .records = {pixels, turn}});
        return plan.run({.function = "imaging_ranks_find", .grid = {count, 1U, 1U}, .unit = scheduling_unit_simdgroups}, places, {.resources = {counts, held}, .records = {turn, shares}});
    });
    return plan.run({.function = "imaging_ranks_values", .grid = {count, 1U, 1U}}, table, {.resources = reads(found), .records = {pixels, Record{turn_at(digits)}, shares}});
}

#pragma clang assume_nonnull end

// --- [INTERFACE]

extern "C" auto imaging_measurement_plan(const imaging_measurement* measurement, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return carried(*measurement, *request).transform([&] { return planned(*measurement, *request); }); }, storage, size, refusal);
}

}
