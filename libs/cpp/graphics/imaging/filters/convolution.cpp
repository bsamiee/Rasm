#include "convolution.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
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
    std::uint32_t tiles_down;
    std::uint32_t band;
    imaging_convolution_tiles record;

    auto lines() const -> std::uint32_t { return std::uint32_t{imaging_convolution_line_samples} / side; }

    auto rows() const -> std::uint32_t { return tiles_down + record.blocks_down - 1U; }

    auto row_lines() const -> std::uint32_t { return 2U * record.pairs * side; }

    auto blocks() const -> std::uint32_t { return record.blocks_across * record.blocks_down; }

    auto spread_lines() const -> std::uint32_t { return 2U * blocks() * side; }

    auto storage(std::uint64_t held, std::uint32_t extra = 0U) const -> scheduling_resource { return scheduling::buffer<packed_float4>(held * side + extra); }

    auto spectrum() const -> scheduling_resource { return storage(spread_lines(), 1U); }

    auto groups() const -> std::uint32_t { return side / lines(); }

    auto size_constant() const -> scheduling_constant { return constant(imaging_convolution_constant_side, side); }

    auto over_lines(std::span<const char> function, std::uint32_t across, std::uint32_t down, float weight = 0.0F) const -> scheduling_pass {
        return {
            .function = function.data(),
            .grid = {across, down, 1U},
            .unit = scheduling_unit_groups,
            .group = {side / std::uint32_t{imaging_convolution_lane_samples}, lines(), 1U},
            .cut = scheduling_axis_flags_all,
            .weight = weight
        };
    }

    auto transform(Plan& plan, Resource buffer, std::uint32_t first, std::uint32_t count, float sense) const -> void {
        plan.update(over_lines("imaging_fourier_lines", count / lines(), 1U), buffer, {.records = {Record{imaging_fourier_lines{.first = first, .sense = sense}}}, .constants = {size_constant()}});
    }

    auto finished(std::uint32_t first, std::uint32_t rows) const -> std::optional<Finished> {
        const auto past = record.blocks_down - 1U;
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

// --- [CORRELATION]

auto reach_of(const auto& filter, Reach reach) -> Reach { return filter.across == shading_texture_wrap_periodic || filter.down == shading_texture_wrap_periodic ? scheduling::everywhere : reach; }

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

auto laid(const imaging_correlation_filter& window, std::span<const imaging_correlation_filter> filters, std::span<const float> weights) -> std::vector<float> {
    std::vector<float> placed(filters.size() * taps_of(window));
    std::span output{placed};
    std::ranges::for_each(filters, [&](const imaging_correlation_filter& filter) {
        const auto first = static_cast<std::size_t>(filter.top - window.top) * window.width + static_cast<std::size_t>(filter.left - window.left);
        std::ranges::for_each(
            std::views::indices(filter.height), [&](std::size_t row) { std::ranges::copy(weights.subspan(row * filter.width, filter.width), output.subspan(first + row * window.width).begin()); });
        output = output.subspan(taps_of(window));
        weights = weights.subspan(taps_of(filter));
    });
    return placed;
}

auto swept(const imaging_correlation_filter& filter, std::span<const float> weights, Resource picture, const auto& weigh) -> Resource {
    const auto [width, height, left, top] = filter;
    const auto middle = static_cast<std::size_t>(std::ranges::max_element(weights, {}, [](float weight) static { return std::abs(weight); }) - weights.begin());
    const auto peak = weights[middle];
    const auto across = weights.subspan(middle / width * width, width);
    const auto rows = std::views::indices(std::size_t{height});
    const auto down = [&](std::size_t row) { return weights[row * width + middle % width] / peak; };
    const auto tolerance = 4.0F * std::numeric_limits<float>::epsilon() * std::abs(peak);
    const auto matches = [&](std::size_t row) {
        return std::ranges::equal(weights.subspan(row * width, width), across, [scale = down(row), tolerance](float value, float tap) { return std::abs(value - tap * scale) <= tolerance; });
    };
    const auto split = [&] {
        const auto horizontal = weigh(picture, {.width = width, .height = 1U, .left = left}, across, false);
        return weigh(horizontal, {.width = 1U, .height = height, .top = top}, rows | std::views::transform(down), true);
    };
    return peak != 0.0F && std::ranges::all_of(rows, matches) ? split() : weigh(picture, filter, weights, true);
}

auto group_of(const imaging_correlation_filter& filter) -> std::array<std::uint32_t, 2> {
    constexpr auto room = std::size_t{imaging_convolution_tile_bytes} / sizeof(packed_float4);
    const auto group = filter.width == 1U && filter.height > 1U ? std::array{8U, 32U} : std::array{32U, 8U};
    return (std::size_t{group[0]} + filter.width - 1U) * (group[1] + filter.height - 1U) <= room ? group : std::array{0U, 0U};
}

auto planned(const imaging_correlation& correlation, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto filters = borrowed(correlation.filters, correlation.filter_count);
    const auto weights = borrowed(correlation.weights, correlation.weight_count);
    return every(sized(request), supplies(request, imaging_correlation_role_picture, "picture"), within_limits(correlation))
        .and_then([&] { return each_row(filters, [](const imaging_correlation_filter& filter, std::uint32_t row) static { return entry_within_limits<&imaging_correlation::filters>(filter, row); }); })
        .and_then([&] {
            const auto window = window_of(filters);
            const auto stated = std::transform_reduce(filters.begin(), filters.end(), 0UZ, std::plus{}, taps_of);
            return every(within("weight_count", correlation.weight_count, stated, stated),
                within("filters", static_cast<double>(window.width) * window.height * static_cast<double>(filters.size()), 1.0, imaging_convolution_tap_limit))
                .and_then([&] { return each_row(weights, [](float weight, std::uint32_t row) static { return within("weights", weight, -greatest_finite, greatest_finite, row); }); })
                .transform([&] { return window; });
        })
        .transform([&](const imaging_correlation_filter& bounds) {
            Plan plan{request, imaging_correlation_role_answer};
            const auto count = static_cast<std::uint32_t>(filters.size());
            const auto joining = constant(imaging_convolution_constant_joining, correlation.joining);
            const auto weigh = [&](Resource read, const imaging_correlation_filter& filter, const std::ranges::sized_range auto& taps, bool last) {
                const auto farthest = [](std::int32_t first, std::uint32_t length) static {
                    return static_cast<std::uint16_t>(std::max(std::abs(first), std::abs(first + static_cast<std::int32_t>(length) - 1)));
                };
                const auto [columns, rows] = group_of(filter);
                const imaging_correlation_window window{.filter = filter, .count = count, .gain = last ? correlation.gain : 1.0F, .across = correlation.across, .down = correlation.down};
                return plan.run({.function = "imaging_correlation_taps", .group = {columns, rows, columns == 0U ? 0U : 1U}, .weight = static_cast<float>(taps.size())},
                    plan.picture(last ? scheduling_format_any : scheduling_format_rgba32_float),
                    {.resources = {read},
                        .records = {Record{window}, Record{taps}},
                        .constants = {joining},
                        .reach = {reach_of(correlation, {.across = farthest(filter.left, filter.width), .down = farthest(filter.top, filter.height)})}});
            };
            const auto picture = plan.supplied(imaging_correlation_role_picture);
            const bool split = count == 1U && correlation.joining == imaging_correlation_joining_sum && std::size_t{bounds.width} + bounds.height < weights.size();
            plan.deliver(imaging_correlation_role_answer,
                split         ? swept(bounds, weights, picture, weigh)
                : count == 1U ? weigh(picture, bounds, weights, true)
                              : weigh(picture, bounds, laid(bounds, filters, weights), true));
            return plan;
        });
}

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
        .tiles_down = down.tiles,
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

// --- [SPREADS]

auto transform_spread(Plan& plan, const Tiling& tiling, Resource spread, Resource spectrum) -> void {
    const auto side = tiling.size_constant();
    const Record record{tiling.record};
    plan.update(tiling.over_lines("imaging_convolution_rows", 2U * tiling.blocks(), tiling.groups()),
        spectrum,
        {.resources = {spread}, .records = {record}, .constants = {side, constant(imaging_convolution_constant_scene, false)}},
        scheduling_access_written);
    tiling.transform(plan, spectrum, 0U, tiling.spread_lines(), 1.0F);
    plan.update({.function = "imaging_convolution_total", .grid = {1U, 1U, 1U}}, spectrum, {.records = {record}, .constants = {side}});
}

auto kept_spectrum(Plan& plan, std::uint32_t role, const Tiling& tiling, const auto& spread) -> Resource {
    return plan.prepared(role, tiling.spectrum(), [&](Plan& made) {
        const auto taps = spread(made);
        const auto spectrum = made.result(role, tiling.spectrum());
        transform_spread(made, tiling, taps, spectrum);
        return spectrum;
    });
}

auto reach_of(const imaging_convolution& spread) -> Reach {
    return reach_of(spread, {.across = static_cast<std::uint16_t>(spread.width / 2U), .down = static_cast<std::uint16_t>(spread.height / 2U)});
}

auto spread_in_tiles(Plan& plan, const Tiling& tiling, Resource scene, Resource spectrum, const scheduling_resource& output) -> Resource {
    const auto picture = plan.result(output);
    const auto side = tiling.size_constant();
    const auto band = tiling.band;
    const auto partner = tiling.record.partner;
    const auto light = plan.scratch(tiling.storage(std::uint64_t{tiling.record.rows_held} * tiling.row_lines()));
    const auto hop = tiling.record.hop_down;
    const auto landed = plan.scratch(tiling.storage(std::uint64_t{std::min(band, tiling.tiles_down)} * partner * 2U * hop));
    std::ranges::for_each(std::views::indices(tiling.rows()) | std::views::stride(band), [&](std::uint32_t first) {
        const auto rows = std::min(band, tiling.rows() - first);
        plan.update(tiling.over_lines("imaging_convolution_rows", 2U * tiling.record.pairs, rows * tiling.groups()),
            light,
            {.resources = {scene},
                .records = {Record{tiling.at(first)}, Record{tiling.stated}},
                .constants = {side, constant(imaging_convolution_constant_scene, true)},
                .reach = {reach_of(tiling.stated)}},
            first == 0U ? scheduling_access_written : scheduling_access_updated);
        tiling.transform(plan, light, first % tiling.record.rows_held * tiling.row_lines(), rows * tiling.row_lines(), 1.0F);
        std::ranges::for_each(tiling.finished(first, rows), [&](const Finished& made) {
            const Record placed{tiling.at(made.top)};
            const auto lines = 2U * partner * made.rows;
            const auto product = tiling.over_lines("imaging_convolution_product", tiling.groups(), lines, static_cast<float>(tiling.blocks()));
            plan.update(product, landed, {.resources = {light, spectrum}, .records = {placed}, .constants = {side}, .reach = {Reach{}}}, scheduling_access_written);
            tiling.transform(plan, landed, 0U, lines * hop, -1.0F);
            const scheduling_pass join{
                .function = "imaging_convolution_join",
                .grid = {output.extent[0], std::min(made.rows * hop, output.extent[1] - made.top * hop), 1U},
                .origin = {0U, made.top * hop, 0U},
                .cut = scheduling_axis_flags_all
            };
            plan.update(join,
                picture,
                {.resources = {scene, landed}, .records = {Record{tiling.stated}, placed}, .constants = {side}, .reach = {Reach{}}},
                made.top == 0U ? scheduling_access_written : scheduling_access_updated);
        });
    });
    return picture;
}

auto planned(const imaging_convolution& convolution, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const bool picture = request.wanted == 0U || scheduling::includes(request.wanted, imaging_convolution_role_picture);
    return every(sized(request),
        supplies(request, imaging_convolution_role_scene, "scene", picture),
        supplies(request, imaging_convolution_role_spread, "spread", !scheduling::includes(request.held, imaging_convolution_role_spectrum)),
        within_limits(convolution))
        .transform([&] {
            Plan plan{request, imaging_convolution_role_picture};
            const auto any = plan.picture();
            const auto scene = plan.supplied(imaging_convolution_role_scene, any);
            const auto stated = standing_whole(plane(scheduling_format_any, convolution.width, convolution.height));
            const auto taps = std::uint64_t{convolution.width} * convolution.height;
            const auto directly = [&] {
                const auto spread = plan.supplied(imaging_convolution_role_spread, stated);
                return plan.run({.function = "imaging_convolution_taps", .weight = static_cast<float>(taps)},
                    any,
                    {.resources = {scene, spread}, .records = {Record{convolution}}, .reach = {reach_of(convolution)}});
            };
            const auto in_tiles = [&] {
                const auto tiling = tiled(convolution, request);
                const auto spectrum = kept_spectrum(plan, imaging_convolution_role_spectrum, tiling, [&](Plan& made) { return made.supplied(imaging_convolution_role_spread, stated); });
                return spread_in_tiles(plan, tiling, scene, spectrum, any);
            };
            const bool transformed = plan.holds(imaging_convolution_role_spectrum) || plan.wants(imaging_convolution_role_spectrum);
            plan.deliver(imaging_convolution_role_picture, taps <= std::uint64_t{imaging_convolution_direct_taps} && !transformed ? directly() : in_tiles());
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

auto spread_sized(const imaging_deconvolution& stated) -> imaging_deconvolution {
    const auto side = [](float way) static { return (2U * static_cast<std::uint32_t>(std::ceil(0.5F * std::abs(way)))) + 1U; };
    auto settings = stated;
    settings.filter.width = side(stated.shake.x);
    settings.filter.height = side(stated.shake.y);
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
        const auto widest = tiled(laid(settings, samples / 2U + 1U, samples / 2U + 1U), request);
        const auto side = widest.size_constant();
        const Record record{settings.filter};
        const auto waves = made.scratch(widest.spectrum());
        transform_spread(made, widest, spread_of(made, settings), waves);
        made.update({.function = "imaging_deconvolution_gain", .grid = {samples, 2U * samples, 1U}, .cut = scheduling_axis_flags_all}, waves, {.records = {record}, .constants = {side}});
        widest.transform(made, waves, 0U, widest.spread_lines(), -1.0F);
        return made.run(widest.over_lines("imaging_deconvolution_taps", 1U, restoring.stated.height),
            standing_whole(plane(scheduling_format_rgba32_float, restoring.stated.width, restoring.stated.height)),
            {.resources = {waves}, .records = {record}, .constants = {side}});
    });
}

auto evenly(Plan& plan, const imaging_deconvolution& settings, const scheduling_request& request, Resource picture, const auto& bounded) -> Resource {
    constexpr auto widths_that_decide = 6U;
    const auto& filter = settings.filter;
    const auto radius = std::min(widths_that_decide * std::max(filter.width, filter.height), std::uint32_t{imaging_deconvolution_most_taps});
    const auto restoring = tiled(laid(settings, 2U * radius + 1U, 2U * radius + 1U), request);
    const auto light = plan.picture(scheduling_format_rgba32_float);
    const auto spectrum = restoring_filter(plan, settings, restoring, request);
    const auto restored = [&](Resource given) { return spread_in_tiles(plan, restoring, given, spectrum, light); };
    const auto unclipped = [&] {
        const auto spreading = tiled(laid(settings, filter.width, filter.height), request);
        const auto blur = kept_spectrum(plan, imaging_deconvolution_role_spectrum, spreading, [&](Plan& made) { return spread_of(made, settings); });
        return std::ranges::fold_left(std::views::iota(1U, settings.rounds), picture, [&](Resource given, std::uint32_t) {
            const auto spread = spread_in_tiles(plan, spreading, bounded(restored(given), light, Resource::none), blur, light);
            return plan.run({.function = "imaging_deconvolution_unclipped"}, light, {.resources = {picture, spread}, .records = {Record{settings}}, .reach = {Reach{}}});
        });
    };
    return restored(settings.rounds > 1U && std::isfinite(settings.clipping) ? unclipped() : picture);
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

auto by_places(Plan& plan, const imaging_deconvolution& settings, Resource picture, const Window& farthest) -> Resource {
    const Record record{settings};
    const auto light = plan.picture(scheduling_format_rgba32_float);
    const bool moves = settings.turn != 0.0F;
    const auto shares = moves ? Resource::none : area_shares(plan, settings);
    const auto around_blur = reach_of(settings, {.across = texels(farthest.across + 1.0F), .down = texels(farthest.down + 1.0F)});
    const auto weight = moves ? 2.0F * std::hypot(farthest.across, farthest.down) + 1.0F : static_cast<float>(settings.filter.width) * static_cast<float>(settings.filter.height);
    constexpr auto most_steps = 64.0F;
    constexpr auto enough = 1.3F;
    constexpr auto roughest = 2.0F / (std::numbers::pi_v<float> * std::numbers::pi_v<float>);
    const auto& filter = settings.filter;
    const auto greatest = 1.0F + filter.noise * (1.0F + roughest * filter.smoothness);
    const auto middle = 0.5F * (greatest + filter.noise);
    const auto spread = 0.5F * (greatest - filter.noise);
    const auto count = static_cast<std::uint32_t>(std::min(std::ceil(enough * std::sqrt(greatest / filter.noise)), most_steps));

    struct Estimate {
        Resource now;
        Resource before;
        float ratio{};
    };

    return std::ranges::fold_left(std::views::indices(count), Estimate{.now = picture, .before = picture}, [&](const Estimate& held, std::uint32_t index) {
        const auto ratio = index == 0U ? spread / middle : 1.0F / (2.0F * middle / spread - held.ratio);
        const imaging_area_step step{.residual = index == 0U ? 1.0F / middle : 2.0F * ratio / spread, .momentum = ratio * held.ratio};
        const auto missing = plan.run({.function = "imaging_area_missing", .weight = weight}, light, {.resources = {picture, held.now, shares}, .records = {record}, .reach = {Reach{}, around_blur}});
        const auto next = plan.run({.function = "imaging_area_advanced", .weight = weight},
            light,
            {.resources = {held.now, held.before, missing, shares}, .records = {record, Record{step}}, .reach = {around(1U), Reach{}, around_blur}});
        return Estimate{.now = next, .before = held.now, .ratio = ratio};
    }).now;
}

auto planned(const imaging_deconvolution& stated, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(stated, request).transform([&] {
        Plan plan{request, imaging_deconvolution_role_restored};
        const auto any = plan.picture();
        const auto light = plan.picture(scheduling_format_rgba32_float);
        const auto picture = plan.required(imaging_deconvolution_role_picture, any);
        const auto strength = plan.supplied(imaging_deconvolution_role_strength, plane(scheduling_format_any, 0U, 0U));
        const bool varies = by_area(stated);
        const auto settings = varies ? area_sized(stated, request) : plan.holds(imaging_deconvolution_role_spread) ? stated : spread_sized(stated);
        const auto reach = area_reach(settings);
        const auto estimate = varies ? by_places(plan, settings, picture, reach) : Resource::none;
        const auto least = extremum_within(plan, picture, light, {.across = -reach.across, .down = -reach.down});
        const auto greatest = extremum_within(plan, picture, light, reach);
        const auto bounded = [&](Resource free, const scheduling_resource& output, Resource share) {
            return plan.run({.function = "imaging_deconvolution_bounded"},
                output,
                {.resources = {picture, free, least, greatest, share}, .records = {Record{settings}}, .reach = {Reach{}, Reach{}, Reach{}, Reach{}, around(1U)}});
        };
        const auto restored = varies ? estimate : evenly(plan, settings, request, picture, bounded);
        plan.deliver(imaging_deconvolution_role_restored, bounded(restored, any, strength));
        return plan;
    });
}

// --- [DETAIL]

auto planned(const imaging_detail& detail, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(sized(request),
        supplies(request, imaging_detail_role_picture, "picture"),
        supplies(request, imaging_detail_role_reference, "reference"),
        supplies(request, imaging_detail_role_estimate, "estimate"),
        inside_whole(detail, request))
        .transform([&] {
            Plan plan{request, imaging_detail_role_restored};
            const auto any = plan.picture();
            const auto all = standing_whole(any_size(any));
            const bool denoised = detail.denoised != 0U;
            plan.output({.function = "imaging_residual_restored"},
                as_role(imaging_detail_role_restored, any),
                {.resources = {plan.supplied(imaging_detail_role_picture), plan.supplied(imaging_detail_role_reference, all), plan.supplied(imaging_detail_role_estimate, all)},
                    .records = {Record{detail}},
                    .constants = {constant(imaging_residual_constant_denoised, denoised)},
                    .reach = {around(denoised ? 1U : 0U)}});
            return plan;
        });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_convolution, imaging_convolution, convolution)
SCHEDULING_PLAN(imaging_deconvolution, imaging_deconvolution, deconvolution)
SCHEDULING_PLAN(imaging_correlation, imaging_correlation, correlation)
SCHEDULING_PLAN(imaging_detail, imaging_detail, detail)

}
