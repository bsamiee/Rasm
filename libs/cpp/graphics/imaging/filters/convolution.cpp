#include "convolution.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/textures.h"
#include "morphology.hxx"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::any_size;
using scheduling::around;
using scheduling::as_role;
using scheduling::constant;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::includes;
using scheduling::inside_whole;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::texels;
using scheduling::whole_of;
using scheduling::within;
using scheduling::within_limits;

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

    auto lines() const -> std::uint32_t { return std::uint32_t{imaging_convolution_line_samples} / side; }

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

struct Sweep {
    imaging_correlation_filter filter;
    std::vector<float> weights;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CORRELATION]

auto taps_of(const imaging_correlation_filter& filter) -> std::size_t { return std::size_t{filter.width} * filter.height; }

auto window_of(std::span<const imaging_correlation_filter> filters) -> imaging_correlation_filter {
    const auto right = [](const imaging_correlation_filter& filter) static { return filter.left + static_cast<std::int32_t>(filter.width); };
    const auto bottom = [](const imaging_correlation_filter& filter) static { return filter.top + static_cast<std::int32_t>(filter.height); };
    const auto left = std::ranges::min(filters | std::views::transform(&imaging_correlation_filter::left));
    const auto top = std::ranges::min(filters | std::views::transform(&imaging_correlation_filter::top));
    return {
        .width = static_cast<std::uint32_t>(std::ranges::max(filters | std::views::transform(right)) - left),
        .height = static_cast<std::uint32_t>(std::ranges::max(filters | std::views::transform(bottom)) - top),
        .left = left,
        .top = top
    };
}

auto laid(std::span<const imaging_correlation_filter> filters, std::span<const float> weights) -> Sweep {
    const auto window = window_of(filters);
    std::vector<std::size_t> starts{};
    std::transform_exclusive_scan(filters.begin(), filters.end(), std::back_inserter(starts), 0UZ, std::plus{}, taps_of);
    const auto tap = [&](std::size_t at) {
        const auto place = at / taps_of(window);
        const auto& filter = filters[place];
        const auto column = static_cast<std::int32_t>(at % window.width) + window.left - filter.left;
        const auto row = static_cast<std::int32_t>(at % taps_of(window) / window.width) + window.top - filter.top;
        const bool own = column >= 0 && std::cmp_less(column, filter.width) && row >= 0 && std::cmp_less(row, filter.height);
        return own ? weights[starts[place] + static_cast<std::size_t>(row) * filter.width + static_cast<std::size_t>(column)] : 0.0F;
    };
    return {.filter = window, .weights = std::views::indices(filters.size() * taps_of(window)) | std::views::transform(tap) | std::ranges::to<std::vector>()};
}

auto swept(const Sweep& whole) -> std::vector<Sweep> {
    const auto [width, height, left, top] = whole.filter;
    const std::span<const float> weights{whole.weights};
    const auto middle = static_cast<std::size_t>(std::ranges::distance(weights.begin(), std::ranges::max_element(weights, {}, [](float weight) static { return std::abs(weight); })));
    const auto peak = weights[middle];
    const auto across = weights.subspan(middle / width * width, width);
    const auto down = std::views::indices(std::size_t{height}) | std::views::transform([&](std::size_t row) { return weights[row * width + middle % width] / peak; }) | std::ranges::to<std::vector>();
    const auto matches = [&](std::size_t at) { return std::abs(weights[at] - across[at % width] * down[at / width]) <= 4.0F * std::numeric_limits<float>::epsilon() * std::abs(peak); };
    const bool parts = std::size_t{width} + height < weights.size() && std::ranges::all_of(std::views::indices(weights.size()), matches);
    return parts
               ? std::
                     vector{Sweep{.filter = {.width = width, .height = 1U, .left = left, .top = 0}, .weights = {std::from_range, across}}, Sweep{.filter = {.width = 1U, .height = height, .left = 0, .top = top}, .weights = down}}
               : std::vector{whole};
}

auto group_of(const imaging_correlation_filter& filter) -> std::array<std::uint32_t, 2> {
    constexpr auto room = std::size_t{imaging_convolution_tile_bytes} / sizeof(packed_float4);
    const auto group = filter.width == 1U && filter.height > 1U ? std::array{8U, 32U} : std::array{32U, 8U};
    return (std::size_t{group[0]} + filter.width - 1U) * (group[1] + filter.height - 1U) <= room ? group : std::array{0U, 0U};
}

auto carried(const imaging_correlation& correlation) -> std::expected<void, scheduling_refusal> {
    const auto filters = borrowed(correlation.filters, correlation.filter_count);
    const auto weights = borrowed(correlation.weights, correlation.weight_count);
    const auto stated = std::transform_reduce(filters.begin(), filters.end(), 0UZ, std::plus{}, taps_of);
    return within_limits(correlation)
        .and_then([&] { return each_row(filters, [](const imaging_correlation_filter& filter, std::uint32_t row) static { return entry_within_limits<&imaging_correlation::filters>(filter, row); }); })
        .and_then([&] {
            const auto window = window_of(filters);
            return every(within("weight_count", correlation.weight_count, stated, stated),
                within("filters", static_cast<double>(window.width) * window.height * static_cast<double>(filters.size()), 1.0, imaging_convolution_tap_limit));
        })
        .and_then([&] { return each_row(weights, [](float weight, std::uint32_t row) static { return within("weights", weight, -greatest_finite, greatest_finite, row); }); });
}

auto planned(const imaging_correlation& correlation, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(correlation).transform([&] {
        Plan plan{request, imaging_correlation_role_answer};
        const auto whole = laid(borrowed(correlation.filters, correlation.filter_count), borrowed(correlation.weights, correlation.weight_count));
        const auto count = static_cast<std::uint32_t>(correlation.filter_count);
        const auto sweeps = correlation.joining == imaging_correlation_joining_sum && count == 1U ? swept(whole) : std::vector{whole};
        const bool wraps = correlation.across == shading_texture_wrap_periodic || correlation.down == shading_texture_wrap_periodic;
        const auto joining = constant(imaging_convolution_constant_joining, correlation.joining);
        const auto weighed = [&](Resource read, const Sweep& sweep) {
            const auto& filter = sweep.filter;
            const bool last = &sweep == &sweeps.back();
            const auto farthest = [](std::int32_t first, std::uint32_t taps) static {
                return static_cast<std::uint16_t>(std::max(std::abs(first), std::abs(first + static_cast<std::int32_t>(taps) - 1)));
            };
            const auto [columns, rows] = group_of(filter);
            const imaging_correlation_window window{.filter = filter, .count = count, .gain = last ? correlation.gain : 1.0F, .across = correlation.across, .down = correlation.down};
            return plan.run(
                {.function = "imaging_correlation_taps", .group = {columns, rows, columns == 0U ? 0U : 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(sweep.weights.size())},
                plan.picture(last ? scheduling_format_any : scheduling_format_rgba32_float),
                {.resources = {read},
                    .records = {Record{window}, Record{sweep.weights}},
                    .constants = {joining},
                    .reach = wraps ? std::vector<Reach>{} : std::vector{Reach{.across = farthest(filter.left, filter.width), .down = farthest(filter.top, filter.height)}}});
        };
        plan.deliver(imaging_correlation_role_answer, std::ranges::fold_left(sweeps, plan.supplied(imaging_correlation_role_picture), weighed));
        return plan;
    });
}

// --- [CONVOLUTION]

// --- [TILES]

auto axis(std::uint32_t taps, std::uint32_t pixels, std::uint32_t side) -> Axis {
    const auto half = side / 2U;
    const auto blocks = taps <= half + 1U ? 1U : (taps + half - 1U) / half;
    const auto hop = blocks == 1U ? side - taps + 1U : half;
    return {.hop = hop, .blocks = blocks, .tiles = (pixels + hop - 1U) / hop};
}

auto tiled(const imaging_convolution& convolution, const scheduling_request& request) -> Tiling {
    constexpr std::int64_t kept_bytes = 1UZ << 27U;
    const auto side = std::uint32_t{imaging_convolution_line_samples} / (std::max(convolution.width, convolution.height) <= std::uint32_t{imaging_convolution_line_samples} / 4U + 1U ? 2U : 1U);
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

auto over_lines(const Tiling& tiling, std::span<const char> function, std::uint32_t across, std::uint32_t down) -> scheduling_pass {
    return {
        .function = function.data(),
        .grid = {across, down, 1U},
        .unit = scheduling_unit_groups,
        .group = {tiling.side / std::uint32_t{imaging_convolution_lane_samples}, tiling.lines(), 1U},
        .cut = scheduling_axis_flags_all
    };
}

auto side_constant(const Tiling& tiling) -> scheduling_constant { return constant(imaging_convolution_constant_side, tiling.side); }

auto transformed_lines(Plan& plan, const Tiling& tiling, Resource lines, std::uint32_t first, std::uint32_t count, float sense) -> void {
    plan.update(over_lines(tiling, "imaging_fourier_lines", count / tiling.lines(), 1U),
        lines,
        {.records = {Record{imaging_fourier_lines{.first = first, .sense = sense}}}, .constants = {side_constant(tiling)}});
}

auto transform_spread(Plan& plan, const Tiling& tiling, Resource spread, Resource spectrum) -> void {
    const auto side = side_constant(tiling);
    const Record record{tiling.record};
    plan.update(over_lines(tiling, "imaging_convolution_spread", 2U * tiling.across.blocks * tiling.down.blocks, tiling.side / tiling.lines()),
        spectrum,
        {.resources = {spread}, .records = {record}, .constants = {side}},
        scheduling_access_written);
    transformed_lines(plan, tiling, spectrum, 0U, tiling.spread_lines(), 1.0F);
    plan.update({.function = "imaging_convolution_total", .grid = {1U, 1U, 1U}}, spectrum, {.records = {record}, .constants = {side}});
}

auto kept_spectrum(Plan& plan, std::uint32_t role, const Tiling& tiling, std::invocable<Plan&> auto spread) -> Resource {
    return plan.prepared(role, tiling.spectrum(), [&](Plan& made) {
        const auto taps = std::invoke(spread, made);
        const auto spectrum = made.result(role, tiling.spectrum());
        transform_spread(made, tiling, taps, spectrum);
        return spectrum;
    });
}

auto reach_of(const imaging_convolution& spread) -> std::vector<Reach> {
    const bool wraps = spread.across == shading_texture_wrap_periodic || spread.down == shading_texture_wrap_periodic;
    return wraps ? std::vector<Reach>{} : std::vector{Reach{.across = static_cast<std::uint16_t>(spread.width / 2U), .down = static_cast<std::uint16_t>(spread.height / 2U)}};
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
        plan.update(over_lines(tiling, "imaging_convolution_rows", 2U * tiling.record.pairs, rows * tiling.side / tiling.lines()),
            light,
            {.resources = {scene}, .records = {Record{tiling.stated}, Record{tiling.at(first)}}, .constants = {side}, .reach = reach_of(tiling.stated)},
            turn == 0U ? scheduling_access_written : scheduling_access_updated);
        transformed_lines(plan, tiling, light, first % tiling.record.rows_held * tiling.row_lines(), rows * tiling.row_lines(), 1.0F);
        std::ranges::for_each(tiling.finished(first, rows), [&](const Finished& made) {
            const Record placed{tiling.at(made.top)};
            const auto lines = 2U * partner * made.rows;
            auto product = over_lines(tiling, "imaging_convolution_product", tiling.side / tiling.lines(), lines);
            product.weight = static_cast<float>(tiling.across.blocks * tiling.down.blocks);
            plan.update(product, landed, {.resources = {light, spectrum}, .records = {placed}, .constants = {side}, .reach = {Reach{}, Reach{}}}, scheduling_access_written);
            transformed_lines(plan, tiling, landed, 0U, lines * tiling.down.hop, -1.0F);
            const scheduling_pass join{
                .function = "imaging_convolution_join",
                .grid = {request.width, std::min(made.rows * tiling.down.hop, request.height - made.top * tiling.down.hop), 1U},
                .origin = {0U, made.top * tiling.down.hop, 0U},
                .cut = scheduling_axis_flags_all
            };
            plan.update(join,
                picture,
                {.resources = {scene, landed}, .records = {Record{tiling.stated}, placed}, .constants = {side}, .reach = {Reach{}, Reach{}}},
                made.top == 0U ? scheduling_access_written : scheduling_access_updated);
        });
    });
}

// --- [SPREADING]

auto planned(const imaging_convolution& convolution, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within_limits(convolution, convolution.width, convolution.height).transform([&] {
        Plan plan{request, imaging_convolution_role_picture};
        const auto any = plan.picture(scheduling_format_any);
        const auto scene = plan.supplied(imaging_convolution_role_scene, any);
        const auto stated = standing_whole(plane(scheduling_format_any, convolution.width, convolution.height));
        const auto taps = std::uint64_t{convolution.width} * convolution.height;
        const auto directly = [&] {
            const auto spread = plan.supplied(imaging_convolution_role_spread, stated);
            plan.output({.function = "imaging_convolution_taps", .weight = static_cast<float>(taps)},
                as_role(imaging_convolution_role_picture, any),
                {.resources = {scene, spread}, .records = {Record{convolution}}, .reach = reach_of(convolution)});
        };
        const auto in_tiles = [&] {
            const auto tiling = tiled(convolution, request);
            const auto spectrum = kept_spectrum(plan, imaging_convolution_role_spectrum, tiling, [&](Plan& made) { return made.supplied(imaging_convolution_role_spread, stated); });
            spread_in_tiles(plan, tiling, request, scene, spectrum, plan.result(imaging_convolution_role_picture, any));
        };
        const bool transformed = plan.holds(imaging_convolution_role_spectrum) || plan.wants(imaging_convolution_role_spectrum);
        taps <= std::uint64_t{imaging_convolution_direct_taps} && !transformed ? directly() : in_tiles();
        return plan;
    });
}

// --- [RESTORING]

auto by_area(const imaging_deconvolution& settings) -> bool { return settings.turn != 0.0F || settings.corners > 0.0F || std::max(settings.columns, settings.rows) > 1U; }

auto carried(const imaging_deconvolution& settings, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& filter = settings.filter;
    const bool given = includes(request.held, imaging_deconvolution_role_spread);
    const bool moves = settings.shake.x != 0.0F || settings.shake.y != 0.0F || settings.turn != 0.0F;
    const auto areas = given ? double{imaging_deconvolution_most_areas} : 0.0;
    const auto taps = static_cast<double>(filter.width) * filter.height;
    return every(sized(request),
        given ? within_limits(settings, filter.width, filter.height) : within_limits(settings, settings.shake),
        within_limits(settings, filter.noise, filter.smoothness, settings.overshoot, settings.rounds, settings.clipping),
        given ? within("turn", settings.turn, 0.0, 0.0) : within_limits(settings, settings.turn),
        given || moves ? within("corners", settings.corners, 0.0, 0.0) : within_limits(settings, settings.corners),
        within("columns", settings.columns, 0.0, areas),
        within("rows", settings.rows, 0.0, areas),
        within("filter", taps, 0.0, given && by_area(settings) ? double{imaging_convolution_tap_limit} : greatest_finite),
        inside_whole(settings, request));
}

auto laid(const imaging_deconvolution& settings, std::uint32_t width, std::uint32_t height) -> imaging_convolution {
    return {.width = width, .height = height, .across = settings.across, .down = settings.down, .threshold = 0.0F, .share = 1.0F, .lanes = imaging_convolution_lanes_light};
}

auto spread_sized(const imaging_deconvolution& stated, const scheduling_request& request) -> imaging_deconvolution {
    const auto side = [](float way) static { return (2U * static_cast<std::uint32_t>(std::ceil(0.5F * std::abs(way)))) + 1U; };
    const bool given = includes(request.held, imaging_deconvolution_role_spread);
    auto settings = stated;
    settings.filter.width = given ? stated.filter.width : side(stated.shake.x);
    settings.filter.height = given ? stated.filter.height : side(stated.shake.y);
    return settings;
}

auto spread_of(Plan& plan, const imaging_deconvolution& settings) -> Resource {
    const auto [width, height, noise, smoothness] = settings.filter;
    const auto given = plan.supplied(imaging_deconvolution_role_spread, standing_whole(plane(scheduling_format_any, width, height)));
    return given != Resource::none ? given
                                   : plan.run({.function = "imaging_shake_spread"}, standing_whole(plane(scheduling_format_rgba16_float, width, height)), {.records = {Record{settings.shake}}});
}

auto restoring_filter(Plan& plan, const imaging_deconvolution& settings, const Tiling& restoring, const scheduling_request& request) -> Resource {
    return kept_spectrum(plan, imaging_deconvolution_role_filter, restoring, [&](Plan& made) {
        constexpr std::uint32_t samples{imaging_convolution_line_samples};
        const auto side = constant(imaging_convolution_constant_side, samples);
        const auto widest = tiled(laid(settings, samples / 2U + 1U, samples / 2U + 1U), request);
        const Record record{settings.filter};
        const auto waves = made.scratch(widest.spectrum());
        transform_spread(made, widest, spread_of(made, settings), waves);
        made.update({.function = "imaging_deconvolution_gain", .grid = {samples, 2U * samples, 1U}, .cut = scheduling_axis_flags_all}, waves, {.records = {record}, .constants = {side}});
        transformed_lines(made, widest, waves, 0U, widest.spread_lines(), -1.0F);
        return made.run({.function = "imaging_deconvolution_taps",
                            .grid = {1U, restoring.stated.height, 1U},
                            .unit = scheduling_unit_groups,
                            .group = {samples / std::uint32_t{imaging_convolution_lane_samples}, 1U, 1U},
                            .cut = scheduling_axis_flags_all},
            standing_whole(plane(scheduling_format_rgba32_float, restoring.stated.width, restoring.stated.height)),
            {.resources = {waves}, .records = {record}, .constants = {side}});
    });
}

auto evenly(const imaging_deconvolution& stated, const scheduling_request& request) -> Plan {
    constexpr auto widths_that_decide = 6U;
    const auto settings = spread_sized(stated, request);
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
    const Window reach{.across = static_cast<float>(std::midpoint(0U, filter.width)), .down = static_cast<float>(std::midpoint(0U, filter.height))};
    const auto least = extremum_within(plan, picture, light, {.across = -reach.across, .down = -reach.down});
    const auto greatest = extremum_within(plan, picture, light, reach);
    const auto strength = plan.supplied(imaging_deconvolution_role_strength, plane(scheduling_format_any, 0U, 0U));
    const auto restored = [&](Resource given, const scheduling_resource& output, Resource share) {
        const auto free = plan.scratch(light);
        spread_in_tiles(plan, restoring, request, given, spectrum, free);
        return plan.run({.function = "imaging_deconvolution_bounded"},
            output,
            {.resources = {picture, free, least, greatest, share}, .records = {record}, .reach = {Reach{}, Reach{}, Reach{}, Reach{}, around(1U)}});
    };
    const auto unclipped = [&] {
        const auto blur = kept_spectrum(plan, imaging_deconvolution_role_spectrum, spreading, [&](Plan& made) { return spread_of(made, settings); });
        return std::ranges::fold_left(std::views::iota(1U, settings.rounds), picture, [&](Resource given, std::uint32_t) {
            const auto spread = plan.scratch(light);
            spread_in_tiles(plan, spreading, request, restored(given, light, Resource::none), blur, spread);
            return plan.run({.function = "imaging_deconvolution_unclipped"}, light, {.resources = {picture, spread}, .records = {record}, .reach = {Reach{}, Reach{}}});
        });
    };
    plan.deliver(
        imaging_deconvolution_role_restored, restored(settings.rounds > 1U && std::isfinite(settings.clipping) ? unclipped() : picture, as_role(imaging_deconvolution_role_restored, any), strength));
    return plan;
}

// --- [RESTORING_BY_AREA]

auto area_sized(const imaging_deconvolution& stated, const scheduling_request& request) -> imaging_deconvolution {
    constexpr auto corner_areas = 9U;
    constexpr auto deviations = 3.0F;
    constexpr auto smoothest = 100.0F;
    const auto side = (2U * static_cast<std::uint32_t>(std::ceil(deviations * stated.corners))) + 1U;
    const bool soft = stated.corners > 0.0F;
    auto settings = stated;
    settings.whole = whole_of(stated, request);
    settings.filter.smoothness = std::min(stated.filter.smoothness, smoothest / stated.filter.noise);
    settings.filter.width = soft ? side : stated.filter.width;
    settings.filter.height = soft ? side : stated.filter.height;
    settings.columns = soft ? corner_areas : std::max(stated.columns, 1U);
    settings.rows = soft ? corner_areas : std::max(stated.rows, 1U);
    return settings;
}

auto area_steps(const imaging_restoring_filter& filter) -> std::vector<imaging_area_step> {
    constexpr auto most_steps = 64.0F;
    constexpr auto enough = 1.3F;
    constexpr auto roughest = 2.0F / (std::numbers::pi_v<float> * std::numbers::pi_v<float>);
    const auto greatest = 1.0F + filter.noise * (1.0F + roughest * filter.smoothness);
    const auto middle = 0.5F * (greatest + filter.noise);
    const auto spread = 0.5F * (greatest - filter.noise);
    const auto count = static_cast<std::uint32_t>(std::min(std::ceil(enough * std::sqrt(greatest / filter.noise)), most_steps));

    struct Series {
        std::vector<imaging_area_step> steps;
        float ratio;
    };

    return std::ranges::fold_left(std::views::iota(1U, count), Series{.steps = {{.residual = 1.0F / middle, .momentum = 0.0F}}, .ratio = spread / middle}, [&](Series held, std::uint32_t) {
        const auto next = 1.0F / (2.0F * middle / spread - held.ratio);
        held.steps.push_back({.residual = 2.0F * next / spread, .momentum = next * held.ratio});
        held.ratio = next;
        return held;
    }).steps;
}

auto area_shares(Plan& plan, const imaging_deconvolution& settings) -> Resource {
    const Record record{settings};
    const auto sheet = [&](scheduling_format format) { return standing_whole(plane(format, settings.columns * settings.filter.width, settings.rows * settings.filter.height)); };
    const auto spreads = settings.corners > 0.0F ? plan.run({.function = "imaging_corner_spreads"}, sheet(scheduling_format_rgba16_float), {.records = {record}})
                                                 : plan.supplied(imaging_deconvolution_role_spread, sheet(scheduling_format_any));
    const auto totals = plan.run({.function = "imaging_area_totals", .weight = static_cast<float>(settings.filter.width) * static_cast<float>(settings.filter.height)},
        standing_whole(plane(scheduling_format_rgba32_float, settings.columns, settings.rows)),
        {.resources = {spreads}, .records = {record}});
    return plan.run({.function = "imaging_area_shares"}, sheet(scheduling_format_rgba16_float), {.resources = {spreads, totals}, .records = {record}});
}

auto area_reach(const imaging_deconvolution& settings) -> Window {
    const auto& [across, down] = settings.shake;
    const auto turned = [half = 0.5F * std::abs(settings.turn)](float along, float aside, std::uint32_t side, std::uint32_t other) {
        return 0.5F * (std::abs(along) + std::sin(0.5F * half) * std::abs(aside) + (1.0F - std::cos(half)) * static_cast<float>(side) + std::sin(half) * static_cast<float>(other));
    };
    return settings.turn != 0.0F ? Window{.across = turned(across, down, settings.whole.x, settings.whole.y), .down = turned(down, across, settings.whole.y, settings.whole.x)}
                                 : Window{.across = static_cast<float>(std::midpoint(0U, settings.filter.width)), .down = static_cast<float>(std::midpoint(0U, settings.filter.height))};
}

auto by_places(const imaging_deconvolution& stated, const scheduling_request& request) -> Plan {
    const auto settings = area_sized(stated, request);
    const Record record{settings};
    Plan plan{request, imaging_deconvolution_role_restored};
    const auto any = plan.picture(scheduling_format_any);
    const auto light = plan.picture(scheduling_format_rgba32_float);
    const auto picture = plan.required(imaging_deconvolution_role_picture, any);
    const auto strength = plan.supplied(imaging_deconvolution_role_strength, plane(scheduling_format_any, 0U, 0U));
    const bool moves = settings.turn != 0.0F;
    const auto shares = moves ? Resource::none : area_shares(plan, settings);
    const auto farthest = area_reach(settings);
    const Reach around_blur{.across = texels(farthest.across + 1.0F), .down = texels(farthest.down + 1.0F)};
    const auto weight = moves ? 2.0F * std::hypot(farthest.across, farthest.down) + 1.0F : static_cast<float>(settings.filter.width) * static_cast<float>(settings.filter.height);

    struct Estimate {
        Resource now;
        Resource before;
    };

    const auto estimate = std::ranges::fold_left(area_steps(settings.filter), Estimate{.now = picture, .before = picture}, [&](const Estimate& held, const imaging_area_step& step) {
        const auto missing =
            plan.run({.function = "imaging_area_missing", .weight = weight}, light, {.resources = {picture, held.now, shares}, .records = {record}, .reach = {Reach{}, around_blur, Reach{}}});
        const auto next = plan.run({.function = "imaging_area_advanced", .weight = weight},
            light,
            {.resources = {held.now, held.before, missing, shares}, .records = {record, Record{step}}, .reach = {around(1U), Reach{}, around_blur, Reach{}}});
        return Estimate{.now = next, .before = held.now};
    });
    const auto least = extremum_within(plan, picture, light, {.across = -farthest.across, .down = -farthest.down});
    const auto greatest = extremum_within(plan, picture, light, farthest);
    plan.output({.function = "imaging_deconvolution_bounded"},
        as_role(imaging_deconvolution_role_restored, any),
        {.resources = {picture, estimate.now, least, greatest, strength}, .records = {record}, .reach = {Reach{}, Reach{}, Reach{}, Reach{}, around(1U)}});
    return plan;
}

auto planned(const imaging_deconvolution& stated, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(stated, request).transform([&] { return by_area(stated) ? by_places(stated, request) : evenly(stated, request); });
}

// --- [DETAIL]

auto planned(const imaging_detail& detail, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(supplies(request, imaging_detail_role_picture, "picture"),
        supplies(request, imaging_detail_role_reference, "reference"),
        supplies(request, imaging_detail_role_estimate, "estimate"),
        inside_whole(detail, request))
        .transform([&] {
            Plan plan{request, imaging_detail_role_restored};
            const auto any = plan.picture(scheduling_format_any);
            const auto all = standing_whole(any_size(any));
            const bool denoised = detail.denoised != 0U;
            plan.output({.function = "imaging_residual_restored"},
                as_role(imaging_detail_role_restored, any),
                {.resources = {plan.supplied(imaging_detail_role_picture), plan.supplied(imaging_detail_role_reference, all), plan.supplied(imaging_detail_role_estimate, all)},
                    .records = {Record{detail}},
                    .constants = {constant(imaging_residual_constant_denoised, denoised ? 1U : 0U)},
                    .reach = {around(denoised ? 1U : 0U), Reach{}, Reach{}}});
            return plan;
        });
}

}

// --- [INTERFACE]

extern "C" auto imaging_convolution_plan(const imaging_convolution* convolution, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*convolution, *request); }, storage, size, refusal);
}

extern "C" auto imaging_deconvolution_plan(const imaging_deconvolution* deconvolution, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*deconvolution, *request); }, storage, size, refusal);
}

extern "C" auto imaging_correlation_plan(const imaging_correlation* correlation, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*correlation, *request); }, storage, size, refusal);
}

extern "C" auto imaging_detail_plan(const imaging_detail* detail, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*detail, *request); }, storage, size, refusal);
}

}
