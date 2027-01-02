#include "measurement.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/pixel_format.h"
#include "graphics/shading/primitives.h"

#include "measurement.h"
#include "pyramids.hxx"
#include "scores.hxx"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using data::outcomes::each;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::includes;
using scheduling::Kept;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::storage;
using scheduling::texture;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t key_bits = std::numeric_limits<decltype(Ranks_found::key)>::digits;
constexpr std::uint32_t word_bits = std::numeric_limits<std::uint32_t>::digits;
constexpr auto digits_per_word = 3U;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Going_on : std::uint8_t { followed, readings, quantities, ranks, tallies, patches, sums, digest };

struct Sampled_source {
    Measured_source source;
    scheduling_resource content;
};

struct Measured_regions {
    shading_kernel_origin whole;
    shading_sample_region held;
    shading_sample_region region;
    shading_sample_region own;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PARTS]

auto is_part(const imaging_part& part) -> bool { return part.whole.x != 0U && part.whole.y != 0U; }

auto is_aligned(const packed_float3x2& alignment) -> bool {
    return std::ranges::any_of(alignment.rows, [](const packed_float2& row) static { return row.x != 0.0F || row.y != 0.0F; });
}

auto met(const shading_sample_region& first, const shading_sample_region& second) -> shading_sample_region {
    return {.left = std::max(first.left, second.left), .top = std::max(first.top, second.top), .right = std::min(first.right, second.right), .bottom = std::min(first.bottom, second.bottom)};
}

auto around(const shading_sample_region& held, const shading_sample_region& next) -> shading_sample_region {
    return {.left = std::min(held.left, next.left), .top = std::min(held.top, next.top), .right = std::max(held.right, next.right), .bottom = std::max(held.bottom, next.bottom)};
}

auto regions_of(const imaging_part& part, const shading_sample_region& wanted, std::uint32_t width, std::uint32_t height) -> Measured_regions {
    const auto whole = is_part(part) ? part.whole : shading_kernel_origin{.x = width, .y = height};
    const auto left = static_cast<std::int32_t>(part.origin.x);
    const auto top = static_cast<std::int32_t>(part.origin.y);
    const shading_sample_region held{.left = left, .top = top, .right = left + static_cast<std::int32_t>(width), .bottom = top + static_cast<std::int32_t>(height)};
    const auto region = met(region_of(wanted, whole.x, whole.y), region_of({}, whole.x, whole.y));
    const auto own = met(met(region, region_of(part.counted, whole.x, whole.y)), held);
    return {.whole = whole, .held = held, .region = region, .own = own};
}

// --- [RESOURCES]

auto numbers(std::uint32_t width, std::uint32_t height) -> scheduling_resource { return plane(scheduling_format_rgba32_float, width, height); }

auto read_by(const Measured_pictures& pictures, std::same_as<Resource> auto... beside) -> std::vector<Resource> {
    return {pictures.picture, pictures.other, pictures.ranks, pictures.selection, beside...};
}

auto added_up(Plan& plan, bool parted, Going_on pair, const scheduling_resource& content, const auto& count) -> Resource {
    const auto kept = parted ? plan.kept(std::to_underlying(pair), content, as_role(content.role, buffer(content.bytes))) : Kept{.previous = Resource::none, .next = plan.result(content)};
    const bool joins = kept.previous != Resource::none;
    const auto own = joins ? plan.scratch(content) : kept.next;
    count(own);
    constexpr std::uint64_t span = std::bit_floor(std::numeric_limits<std::uint32_t>::max());
    const std::uint64_t length = joins ? content.bytes / sizeof(std::uint32_t) : 0U;
    std::ranges::for_each(std::views::indices(length) | std::views::stride(span), [&](std::uint64_t first) {
        const auto width = static_cast<std::uint32_t>(std::min(length - first, span));
        const auto offset = first * sizeof(std::uint32_t);
        plan.add({.function = "imaging_tallies_joined", .grid = {width, 1U, 1U}, .cut = scheduling_axis_flags_x},
            {storage(0U, kept.next, scheduling_access_written, offset), storage(1U, own, scheduling_access_read, offset), storage(2U, kept.previous, scheduling_access_read, offset)});
    });
    return kept.next;
}

auto over_region(scheduling_pass pass, const shading_sample_region& region) -> scheduling_pass {
    const auto [width, height] = region_extent(region);
    const auto [left, top] = region_extent({.left = 0, .top = 0, .right = region.left, .bottom = region.top});
    std::ranges::copy(std::array{std::max(width, 1U), std::max(height, 1U), 1U}, std::begin(pass.grid));
    std::ranges::copy(std::array{left, top, 0U}, std::begin(pass.origin));
    pass.cut = scheduling_axis_flags_all;
    return pass;
}

// --- [RANKS]

auto ranked_by(imaging_measured reading, imaging_ranks_order order) -> imaging_measured {
    const auto ranged = [&] {
        const auto measure = reading.ranged;
        reading.reading = imaging_reading_measures;
        reading.measures = {.x = measure, .y = measure, .z = measure, .w = measure};
        reading.stops = 0U;
        return reading;
    };
    reading.band = reading.band == imaging_measured_band_ranks ? imaging_measured_band_none : reading.band;
    return order == imaging_ranks_order_ranged ? ranged() : reading;
}

auto rising(const imaging_ranks& ranks) -> std::vector<Ranked_share> {
    const auto numbered = [](float share, std::uint32_t column) static { return Ranked_share{.share = share, .column = column}; };
    auto shares = std::views::zip_transform(numbered, borrowed(ranks.shares, ranks.count), std::views::iota(0U)) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(shares, {}, &Ranked_share::share);
    return shares;
}

// --- [QUANTITIES]

auto thinned(const shading_kernel_origin& whole, std::uint32_t most) -> scheduling_resource {
    constexpr std::uint32_t longest = imaging_pixel_maximum_texture_side;
    const auto pixels = std::uint64_t{whole.x} * whole.y;
    const auto wanted = most == 0U ? pixels : std::min(std::uint64_t{most}, pixels);
    const auto even = static_cast<std::uint32_t>(std::lround(std::sqrt(static_cast<double>(wanted) * whole.x / whole.y)));
    const auto across = std::min(wanted == pixels ? whole.x : std::clamp(even, 1U, whole.x), longest);
    return numbers(across, static_cast<std::uint32_t>(std::clamp(wanted / across, std::uint64_t{1}, std::uint64_t{std::min(whole.y, longest)})));
}

auto as_quantities(Resource quantities, const scheduling_resource& content) -> Sampled_source {
    const imaging_measured reading{
        .measures = {.x = imaging_measure_red, .y = imaging_measure_green, .z = imaging_measure_blue, .w = imaging_measure_coverage},
        .ranged = imaging_measure_coverage,
        .alpha = shading_color_alpha_straight,
        .gain = 1.0F,
        .ranged_power = 1.0F
    };
    return {.source = {.pictures = {.picture = quantities}, .reading = placed(reading, content.extent[0], content.extent[1])}, .content = content};
}

// --- [PALETTES]

auto clustered(Plan& plan, const Sampled_source& sampled, const imaging_palette& palette, const scheduling_resource& table) -> Resource {
    const auto& [source, content] = sampled;
    const auto shares = std::views::indices(palette.count)
                        | std::views::transform([&](std::uint32_t at) { return (static_cast<float>(at) + 0.5F) / static_cast<float>(palette.count); })
                        | std::ranges::to<std::vector>();
    const imaging_ranks steps{.shares = shares.data(), .count = shares.size(), .order = imaging_ranks_order_greatest, .lanes = 1U};
    const auto seeds = ranked(plan, source, content, steps, rank_table(steps));
    const Record record{palette};
    return std::ranges::fold_left(std::views::indices(palette.turns), seeds, [&](Resource held, std::uint32_t turn) {
        const std::array gathered{plan.scratch(buffer<std::array<std::uint64_t, palette_lanes>>(palette.count, true)), plan.scratch(buffer<std::uint32_t>(palette_slots, true))};
        plan.update(Plan::spread_over({.function = "imaging_palette_gather", .weight = static_cast<float>(palette.count)}, content),
            gathered,
            {.resources = read_by(source.pictures, held), .records = {Record{source.reading}, record}});
        return plan.run({.function = "imaging_palette_means"},
            turn + 1U == palette.turns ? table : numbers(palette.count, 2U),
            {.resources = read_by(source.pictures, held, gathered[0], gathered[1]), .records = {Record{source.reading}, record}});
    });
}

// --- [SCOPES]

auto scope_bins(const imaging_scope& scope) -> std::uint64_t { return imaging_scope_bytes(&scope) / sizeof(std::uint32_t); }

// --- [CELLS]

auto tile_pixels(const shading_sample_region& region, const imaging_tiles& tiles) -> std::uint64_t {
    const auto [width, height] = region_extent(region);
    const auto longest = [](std::uint32_t side, std::uint32_t count) static { return std::uint64_t{(side + count - 1U) / count}; };
    return std::max(longest(width, tiles.columns) * longest(height, tiles.rows), std::uint64_t{1});
}

// --- [REFUSALS]

auto reaches_beside(const imaging_measurement& measurement, const imaging_measured& reading, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto [whole, held, region, own] = regions_of(measurement.part, reading.region, request.width, request.height);
    const bool reads = reading.reading == imaging_reading_slope && own.left < own.right && own.top < own.bottom;
    const auto beside = [&](scheduling::Control_name control, std::int32_t edge, std::int32_t end, std::int32_t least, std::int32_t most) {
        return within(control, reads && edge != end ? edge : least, least, most);
    };
    return every(beside("part.counted.left", own.left, region.left, held.left + 1, static_cast<std::int32_t>(whole.x)),
        beside("part.counted.top", own.top, region.top, held.top + 1, static_cast<std::int32_t>(whole.y)),
        beside("part.counted.right", own.right, region.right, 0, held.right - 1),
        beside("part.counted.bottom", own.bottom, region.bottom, 0, held.bottom - 1));
}

auto joinable(const imaging_measurement& measurement, const scheduling_request& request, std::span<const imaging_scope_view> views) -> std::expected<void, scheduling_refusal> {
    const auto& [origin, whole, counted] = measurement.part;
    const auto asked = [&](std::same_as<imaging_measurement_role> auto... roles) { return (request.wanted & ~request.held & scheduling::role_mask(roles...)) != 0U; };
    const auto refused = [](scheduling::Control_name control, bool holds) static { return within(control, holds ? 1.0 : 0.0, 0.0, 0.0); };
    const bool in_lanes = measurement.ranks != nullptr && measurement.ranks->lanes != 0U && asked(imaging_measurement_role_ranks);
    const bool sampled = in_lanes || asked(imaging_measurement_role_quantities, imaging_measurement_role_palette)
                         || (!includes(request.held, imaging_measurement_role_palette) && asked(imaging_measurement_role_entries, imaging_measurement_role_labels));
    const auto most_bands = includes(request.held, imaging_measurement_role_ranks) ? imaging_measured_band_ranks : imaging_measured_band_limits;
    return every(within("part.whole.x", whole.x, 1.0, imaging_whole_longest_side),
        within("part.whole.y", whole.y, 1.0, imaging_whole_longest_side),
        within("part.origin.x", origin.x, 0.0, static_cast<double>(whole.x) - request.width),
        within("part.origin.y", origin.y, 0.0, static_cast<double>(whole.y) - request.height),
        refused("followed", measurement.followed != nullptr),
        refused("scores", asked(imaging_measurement_role_scores, imaging_measurement_role_score_values)),
        refused("tiles", asked(imaging_measurement_role_tones)),
        within("sum.whole", measurement.sum != nullptr && asked(imaging_measurement_role_sums) ? measurement.sum->whole : 1U, 1U, 1U),
        within("ranks.order", in_lanes ? measurement.ranks->order : imaging_ranks_order_first, imaging_ranks_order_first, imaging_ranks_order_greatest),
        within("samples", measurement.samples, sampled && !includes(request.held, imaging_measurement_role_quantities) ? 1.0 : 0.0, scheduling::greatest_finite))
        .and_then([&] {
            return each_row(borrowed(measurement.rows, measurement.row_count), [&](const imaging_measured& reading, std::uint32_t row) {
                return within("rows.band", reading.band, imaging_measured_band_none, most_bands, row).and_then([&] { return reaches_beside(measurement, reading, request); });
            });
        })
        .and_then([&] { return each(views, [&](const imaging_scope_view& view) { return reaches_beside(measurement, view.drawing.scope.pixels, request); }); });
}

template <auto Part>
auto part_within_limits(const imaging_measurement& measurement) -> std::expected<void, scheduling_refusal> {
    return each(borrowed(measurement.*Part), [](const auto& part) static { return entry_within_limits<Part>(part, 0U); });
}

// --- [ANSWERS]

auto measured(const imaging_measurement& measurement, const scheduling_request& request, std::span<const imaging_scope_view> views) -> Plan {
    const bool parted = is_part(measurement.part);
    const auto placed_here = [&](const imaging_measured& reading) {
        auto held = placed(reading, request.width, request.height, measurement.part);
        held.place.alignment = measurement.alignment;
        return held;
    };
    const auto rows = borrowed(measurement.rows, measurement.row_count) | std::views::transform(placed_here) | std::ranges::to<std::vector>();
    const auto& first = rows.front();
    const auto everything = placed_here({});
    const auto whole = first.place.whole;
    Plan plan{request, measurement.followed != nullptr ? imaging_measurement_role_followed : imaging_measurement_role_readings};
    const auto any_size = plane(scheduling_format_any, 0U, 0U);
    const auto each_pixel = plan.picture(scheduling_format_rgba32_float);
    const auto going_on = [&](Going_on pair, const scheduling_resource& content) {
        return parted ? plan.kept(std::to_underlying(pair), content) : Kept{.previous = Resource::none, .next = plan.result(content)};
    };
    Measured_pictures pictures{
        .picture = plan.supplied(imaging_measurement_role_picture),
        .other = plan.supplied(imaging_measurement_role_other, is_aligned(measurement.alignment) ? any_size : plan.picture()),
        .ranks = plan.supplied(imaging_measurement_role_ranks, any_size),
        .selection = plan.supplied(imaging_measurement_role_selection, any_size)
    };

    const auto grid = thinned(whole, measurement.samples);
    const auto quantified_by = [&](const Placed_reading& reading, const Kept& kept) {
        plan.update({.function = "imaging_quantities"}, kept.next, {.resources = read_by(pictures, kept.previous), .records = {Record{reading}}}, scheduling_access_written);
        return kept.next;
    };
    const auto quantified = [&] { return quantified_by(first, going_on(Going_on::quantities, as_role(imaging_measurement_role_quantities, grid))); };
    const bool thinned_out = grid.extent[0] != request.width || grid.extent[1] != request.height;
    const bool given = plan.holds(imaging_measurement_role_quantities);
    const bool gathers = parted && measurement.samples != 0U;
    const auto gathered = as_quantities(given ? plan.supplied(imaging_measurement_role_quantities, grid) : gathers ? quantified() : Resource::none, grid);
    std::ranges::for_each(borrowed(measurement.ranks, plan.holds(imaging_measurement_role_ranks) ? 0UZ : 1UZ), [&](const imaging_ranks& ranks) {
        const bool in_lanes = ranks.lanes != 0U;
        const auto table = as_role(imaging_measurement_role_ranks, rank_table(ranks));
        const Measured_source pixels{.pictures = pictures, .reading = placed_here(ranked_by(*measurement.rows, ranks.order))};
        const auto sampled = [&] { return as_quantities(quantified_by(pixels.reading, {.previous = Resource::none, .next = plan.scratch(grid)}), grid).source; };
        pictures.ranks = given || (parted && in_lanes) ? ranked(plan, gathered.source, grid, ranks, table)
                         : thinned_out && in_lanes     ? ranked(plan, sampled(), grid, ranks, table)
                                                       : ranked(plan, pixels, each_pixel, ranks, table, parted);
    });
    const auto quantities = given || parted ? gathered : as_quantities(quantified(), grid);

    const auto table = numbers(measurement.single != 0U ? 1U : std::uint32_t{imaging_measured_columns}, static_cast<std::uint32_t>(rows.size()));
    const auto read = [&] {
        const auto kept = parted ? plan.kept(std::to_underlying(Going_on::readings), buffer<std::array<packed_uint4, measured_part_rows>>(rows.size())) : Kept{};
        return measured_rows(plan, pictures, rows, plan.result(imaging_measurement_role_readings, table), 0U, kept);
    };
    const auto readings = plan.holds(imaging_measurement_role_readings) ? plan.supplied(imaging_measurement_role_readings, table) : read();
    std::ranges::for_each(borrowed(measurement.followed),
        [&](const imaging_followed& settings) { follow(plan, readings, as_role(imaging_measurement_role_followed, table), std::to_underlying(Going_on::followed), settings); });
    const auto lanes = plan.run({.function = "imaging_quantities"},
        each_pixel,
        {.resources = read_by(pictures, Resource::none), .records = {Record{first}}, .constants = {scheduling::constant(quantities_constant_whole, true)}});
    plan.deliver(
        imaging_measurement_role_scores, scored(plan, lanes, as_role(imaging_measurement_role_scores, each_pixel), as_role(imaging_measurement_role_score_values, score_table(each_pixel))).scores);

    std::ranges::for_each(borrowed(measurement.palette), [&](const imaging_palette& palette) {
        const auto held = numbers(palette.count, 2U);
        const Sampled_source pixels{.source = {.pictures = pictures, .reading = first}, .content = each_pixel};
        const bool sampled = given || parted || thinned_out;
        const auto colors = plan.holds(imaging_measurement_role_palette) ? plan.supplied(imaging_measurement_role_palette, held)
                                                                         : clustered(plan, sampled ? quantities : pixels, palette, as_role(imaging_measurement_role_palette, held));
        const Record record{palette};
        const auto& [labeled, reading] = given ? quantities.source : pixels.source;
        plan.output({.function = "imaging_palette_entries"}, as_role(imaging_measurement_role_entries, numbers(palette.count, 1U)), {.resources = {colors}, .records = {record}});
        plan.output({.function = "imaging_palette_labels", .weight = static_cast<float>(palette.count)},
            as_role(imaging_measurement_role_labels, given ? grid : each_pixel),
            {.resources = read_by(labeled, colors), .records = {Record{reading}, record}});
    });

    auto scopes = views | std::views::transform([&](const imaging_scope_view& view) {
        auto scope = view.drawing.scope;
        const auto [settings, place] = placed_here(scope.pixels);
        scope.pixels = settings;
        return Placed_scope{.scope = scope, .place = place};
    }) | std::ranges::to<std::vector>();
    const auto offsets = scopes | std::views::transform(&Placed_scope::first);
    std::transform_exclusive_scan(views.begin(), views.end(), offsets.begin(), std::uint64_t{}, std::plus{}, [](const imaging_scope_view& view) static { return scope_bins(view.drawing.scope); });
    const auto regions = scopes | std::views::transform([](const Placed_scope& placed) static { return placed.scope.pixels.region; });
    std::ranges::for_each(std::ranges::fold_left_first(regions, around), [&](const shading_sample_region& region) {
        const auto bins = scopes.back().first + scope_bins(scopes.back().scope);
        const bool supplied = plan.holds(imaging_measurement_role_tallies);
        const auto counts = as_role(imaging_measurement_role_tallies, buffer<std::uint32_t>(bins, !supplied));
        const auto counted = [&](Resource own) {
            const Scope_batch batch{.count = static_cast<std::uint32_t>(scopes.size()), .bins = bins};
            plan.add(over_region({.function = "imaging_scope_tally", .weight = static_cast<float>(scopes.size())}, region),
                {texture(0U, pictures.picture), texture(1U, pictures.other), texture(2U, pictures.ranks), texture(3U, pictures.selection), storage(2U, own, scheduling_access_updated)},
                {.records = {Record{scopes}, Record{batch}}});
        };
        const auto tallies = supplied ? plan.required(counts.role, counts) : added_up(plan, parted, Going_on::tallies, counts, counted);
        std::ranges::for_each(std::views::zip(std::views::iota(0U), views, scopes), [&](const auto& row) {
            const auto& [at, view, placed] = row;
            const auto& scope = placed.scope;
            const auto role = [&](imaging_measurement_role base) { return imaging_scope_role(at, base); };
            const auto bins_read = storage(2U, tallies, scheduling_access_read, placed.first * sizeof(std::uint32_t));
            auto drawing = view.drawing;
            drawing.pixels = static_cast<float>(placed.place.pixels);
            drawing.marks = static_cast<std::uint32_t>(view.mark_count);
            const auto image = plan.result(role(imaging_measurement_role_drawing), plane(scheduling_format_rgba16_float, view.width, view.height));
            plan.add({.function = "imaging_scope_drawn", .grid = {view.width, view.height, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(1UZ + view.mark_count)},
                {texture(0U, image, scheduling_access_written), bins_read},
                {.records = {Record{drawing}, scheduling::listed(borrowed(view.marks, view.mark_count), imaging_scope_mark{})}});
            plan.add({.function = "imaging_scope_tallies", .grid = {scope.columns, scope.rows, 1U}, .cut = scheduling_axis_flags_all},
                {texture(0U, plan.result(role(imaging_measurement_role_counts), numbers(scope.columns, scope.rows)), scheduling_access_written), bins_read},
                {.records = {Record{scope}}});
            plan.output({.function = "imaging_scope_cells"}, as_role(role(imaging_measurement_role_cells), each_pixel), {.resources = read_by(pictures), .records = {Record{placed}}});
        });
    });

    std::ranges::for_each(borrowed(measurement.tiles), [&](const imaging_tiles& tiles) {
        const auto pixels = tile_pixels(first.settings.region, tiles);
        const auto threads = static_cast<std::uint32_t>(std::min(pixels, std::uint64_t{imaging_tile_threads}));
        plan.output({.function = "imaging_tile_tones",
                        .grid = {tiles.columns, tiles.rows, 1U},
                        .unit = scheduling_unit_groups,
                        .group = {threads, 1U, 1U},
                        .cut = scheduling_axis_flags_all,
                        .weight = static_cast<float>(pixels)},
            as_role(imaging_measurement_role_tones, numbers(tiles.columns, tiles.rows)),
            {.resources = read_by(pictures), .records = {Record{first}, Record{tiles}}});
    });
    std::ranges::for_each(borrowed(measurement.patches), [&](const imaging_patches& patches) {
        constexpr std::int32_t most{imaging_patch_most_taps};
        const auto kept = going_on(Going_on::patches, as_role(imaging_measurement_role_patches, numbers(patches.columns, patches.rows)));
        plan.update({.function = "imaging_patch_means",
                        .grid = {patches.columns, patches.rows, 1U},
                        .cut = scheduling_axis_flags_all,
                        .weight = static_cast<float>(std::clamp(patches.taps_across, 1, most) * std::clamp(patches.taps_down, 1, most))},
            kept.next,
            {.resources = read_by(pictures, kept.previous), .records = {Record{first}, Record{patches}}},
            scheduling_access_written);
    });

    std::ranges::for_each(borrowed(measurement.sum), [&](const imaging_running_sum& sum) {
        const bool upright = sum.upright != 0U;
        const auto lines = upright ? whole.x : whole.y;
        const auto along = std::min(lines, std::uint32_t{shading_grid_longest_side});
        const auto beside = (lines - 1U) / std::uint32_t{shading_grid_longest_side} + 1U;
        const auto totals = upright ? numbers(along, beside) : numbers(beside, along);
        const auto kept = going_on(Going_on::sums, as_role(imaging_measurement_role_sums, sum.whole != 0U ? totals : each_pixel));
        plan.update({.function = "imaging_running_sum", .grid = {1U, lines, 1U}, .unit = scheduling_unit_simdgroups, .weight = static_cast<float>(upright ? request.height : request.width)},
            kept.next,
            {.resources = {pictures.picture, kept.previous}, .records = {Record{sum}, Record{everything}}},
            scheduling_access_written);
    });
    const auto digested = [&](Resource own) {
        plan.update(over_region({.function = "imaging_digest"}, everything.settings.region), own, {.resources = {pictures.picture}, .records = {Record{everything}}});
    };
    const auto digest = as_role(imaging_measurement_role_digest, buffer<std::uint32_t>(imaging_digest_words, true));
    plan.deliver(digest.role, plan.wants(digest.role) ? added_up(plan, parted, Going_on::digest, digest, digested) : Resource::none);
    return plan;
}

auto planned(const imaging_measurement& measurement, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto views = borrowed(measurement.scopes, measurement.scope_count);
    return every(sized(request, imaging_pixel_maximum_texture_side),
        within("row_count", measurement.row_count, 1.0, imaging_measurement_row_limit),
        part_within_limits<&imaging_measurement::ranks>(measurement),
        part_within_limits<&imaging_measurement::palette>(measurement),
        within("scope_count", measurement.scope_count, 0.0, measurement.scopes != nullptr ? imaging_scope_limit : 0U),
        part_within_limits<&imaging_measurement::patches>(measurement),
        part_within_limits<&imaging_measurement::tiles>(measurement))
        .and_then([&] {
            return each_row(views, [&](const imaging_scope_view& view, std::uint32_t row) {
                const auto& scope = view.drawing.scope;
                const bool drawn = includes(request.wanted, imaging_scope_role(row - 1U, imaging_measurement_role_drawing));
                const bool levels = scope.kind != imaging_scope_kind_plane;
                return every(entry_within_limits<&imaging_measurement::scopes>(view, row),
                    within("scopes.width", view.width, drawn, imaging_pixel_maximum_texture_side, row),
                    within("scopes.height", view.height, drawn, imaging_pixel_maximum_texture_side, row),
                    within("scopes.mark_count", view.mark_count, 0U, view.marks != nullptr ? imaging_scope_most_marks : 0U, row),
                    within("scopes.drawing.scope.levels.bins", levels ? scope.levels.bins : 1.0F, scheduling::least_normal, scheduling::greatest_finite, row),
                    within("scopes.drawing.scope.levels.start",
                        scope.levels.start,
                        levels && scope.levels.stops != 0U ? scheduling::least_normal : -scheduling::greatest_finite,
                        scheduling::greatest_finite,
                        row));
            });
        })
        .and_then([&] {
            return each(borrowed(measurement.tiles), [&](const imaging_tiles& tiles) {
                return every(within("tiles.high", tiles.high, tiles.low, 1.0),
                    within("tiles.pixels", tile_pixels(region_of(measurement.rows->region, request.width, request.height), tiles), 1.0, imaging_tile_most_pixels));
            });
        })
        .and_then([&] { return is_part(measurement.part) ? joinable(measurement, request, views) : std::expected<void, scheduling_refusal>{}; })
        .transform([&] { return measured(measurement, request, views); });
}

}

// --- [STEPS]

auto placed(const imaging_measured& reading, std::uint32_t width, std::uint32_t height, const imaging_part& part) -> Placed_reading {
    const auto [whole, held, region, own] = regions_of(part, reading.region, width, height);
    const auto [across, down] = region_extent(region);
    auto settings = reading;
    settings.region = {.left = own.left - held.left, .top = own.top - held.top, .right = own.right - held.left, .bottom = own.bottom - held.top};
    settings.center = region_of(reading.center, whole.x, whole.y);
    return {.settings = settings, .place = {.origin = part.origin, .whole = whole, .pixels = across * down, .region = region, .alignment = {}}};
}

auto measured_rows(Plan& plan, const Measured_pictures& pictures, std::span<const Placed_reading> rows, Resource table, std::uint32_t first, const Kept& earlier) -> Resource {
    constexpr auto most = std::size_t{measured_batch_rows};
    const auto sums = buffer<std::array<packed_uint4, measured_part_rows>>(first + rows.size(), true);
    const auto kept = earlier.next != Resource::none ? earlier.next : plan.scratch(sums);
    const auto before = earlier.previous != Resource::none ? earlier.previous : plan.scratch(sums);
    std::ranges::for_each(std::views::indices(rows.size()) | std::views::stride(most), [&](std::size_t start) {
        const auto read = rows.subspan(start, std::min(most, rows.size() - start));
        const auto row = first + static_cast<std::uint32_t>(start);
        const auto region = std::ranges::fold_left(read | std::views::transform([](const Placed_reading& reading) static { return reading.settings.region; }), read.front().settings.region, around);
        const auto [width, height] = region_extent(region);
        const auto tiles = [](std::uint32_t side) static { return std::max((side + measured_tile_side - 1U) / measured_tile_side, 1U); };
        const auto count = static_cast<std::uint32_t>(read.size());
        const auto parts = plan.scratch(buffer<std::array<packed_uint4, measured_part_rows>>(std::uint64_t{tiles(width)} * tiles(height) * count));
        plan.add({.function = "imaging_measured",
                     .grid = {tiles(width), tiles(height), 1U},
                     .unit = scheduling_unit_groups,
                     .group = {measured_group_side, measured_group_side, 1U},
                     .cut = scheduling_axis_flags_all,
                     .weight = static_cast<float>(count)},
            {texture(0U, table, row == 0U ? scheduling_access_written : scheduling_access_updated),
                texture(1U, pictures.picture),
                texture(2U, pictures.other),
                texture(3U, pictures.ranks),
                texture(4U, pictures.selection),
                storage(2U, plan.scratch(buffer<std::uint32_t>(1U, true)), scheduling_access_updated),
                storage(3U, parts, scheduling_access_updated),
                storage(4U, kept, scheduling_access_updated),
                storage(5U, before)},
            {.records = {Record{read}, Record{Measured_batch{.region = region, .count = count, .first = row}}}});
    });
    return table;
}

auto follow(Plan& plan, Resource table, const scheduling_resource& content, std::uint32_t pair, const imaging_followed& settings) -> void {
    const auto kept = plan.kept(pair, content);
    plan.update({.function = "imaging_followed"}, kept.next, {.resources = {table, kept.previous}, .records = {Record{settings}}}, scheduling_access_written);
}

auto ranked(Plan& plan, const Measured_source& source, const scheduling_resource& content, const imaging_ranks& ranks, const scheduling_resource& table, bool parted) -> Resource {
    const auto count = static_cast<std::uint32_t>(ranks.count);
    const Record shares{rising(ranks)};
    const Record pixels{source.reading};
    const auto reads = [&](Resource held) { return std::vector{source.pictures.picture, source.pictures.other, Resource::none, source.pictures.selection, held}; };
    const auto places = buffer<Ranks_found>(count);
    const auto digits = parted ? 1U : digits_per_word * (1U + static_cast<std::uint32_t>(ranks.lanes != 0U));
    const auto seen = [parted](std::uint32_t digit) {
        constexpr auto part_bits = static_cast<std::uint32_t>(std::bit_width(ranks_most_digits) - 1);
        return parted ? digit * part_bits : (digit * word_bits + digits_per_word - 1U) / digits_per_word;
    };
    const auto turns = std::views::indices(digits + 1U) | std::views::transform(seen) | std::views::pairwise_transform([&](std::uint32_t first, std::uint32_t end) {
        return Ranks_turn{.count = count, .shift = key_bits - end, .bits = end - first, .order = ranks.order};
    });
    const auto start = plan.scratch(buffer<Ranks_found>(count, true));
    const auto found = std::ranges::fold_left(turns, start, [&](Resource held, const Ranks_turn& digit) {
        const Record turn{digit};
        const auto tallies = buffer<std::uint32_t>(std::uint64_t{held == start ? 1U : count} << digit.bits, true);
        const auto counts = added_up(plan, parted, Going_on::ranks, tallies, [&](Resource own) {
            plan.update(Plan::spread_over({.function = "imaging_ranks_count"}, content), own, {.resources = reads(held), .records = {pixels, turn}});
        });
        const scheduling_pass finding{.function = "imaging_ranks_find", .grid = {count, 1U, 1U}, .unit = scheduling_unit_simdgroups};
        return plan.run(finding, places, {.resources = {counts, held}, .records = {turn, shares}});
    });
    return plan.run({.function = "imaging_ranks_values", .grid = {count, 1U, 1U}}, table, {.resources = reads(found), .records = {pixels, Record{turns.back()}, shares}});
}

#pragma clang assume_nonnull end

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_measurement, imaging_measurement, measurement)

}
