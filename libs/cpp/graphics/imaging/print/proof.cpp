#include "proof.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hpp"
#include "graphics/imaging/analysis/structure_tensor.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/spectra.h"
#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "plates.h"
#include "press.h"
#include "processes.h"
#include "separations.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto inch = 0.0254F;
constexpr auto texels_per_row = 4.0F;
constexpr auto longest_side = 16384.0F;
constexpr auto smallest = double{std::numeric_limits<float>::min()};
constexpr auto greatest = double{std::numeric_limits<float>::max()};

// --- [TYPES] ---------------------------------------------------------------------------

struct Shop {
    const Print_proof& proof;
    Print_process process;
    std::span<const Print_plate> plates;
    std::uint32_t groups;

    auto job() const -> Record { return Record{process, plates}; }
};

struct Margin {
    std::uint32_t across;
    std::uint32_t down;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JOB]

auto asks(std::uint64_t among, print_role role) -> bool { return (among >> std::to_underlying(role) & 1U) != 0U; }

auto shop_of(const Print_proof& proof, const scheduling_request& request) -> Shop {
    const auto plates = listed(proof.plates, proof.plate_count);
    auto process = proof.process;
    process.count = static_cast<std::uint32_t>(plates.size());
    process.texel_size = process.texel_size > 0.0F ? process.texel_size : process.size.x / static_cast<float>(request.width);
    return {.proof = proof, .process = process, .plates = plates, .groups = (process.count + 3U) / 4U};
}

auto solved_job(const Shop& shop) -> Record {
    const Print_process process{.count = shop.process.count, .separation = shop.process.separation, .stock = shop.process.stock};
    const auto plates = shop.plates | std::views::transform([](const Print_plate& plate) static {
        return Print_plate{
            .ink = plate.ink,
            .screen = {.ruling = plate.screen.ruling},
            .press = {.film = plate.press.film, .depth = plate.press.depth, .spread = plate.press.spread},
            .source = plate.source,
            .shared = plate.shared,
            .neutral = plate.neutral,
            .curve = plate.curve
        };
    }) | std::ranges::to<std::vector>();
    return Record{process, plates};
}

auto stacked(scheduling_format format, std::uint32_t width, std::uint32_t height, std::uint32_t count) -> scheduling_resource {
    return {.kind = scheduling_resource_kind_planes, .format = format, .extent = {width, height, count}};
}

// --- [REFUSALS]

auto printable(std::span<const Print_plate> plates, float side) -> std::expected<void, scheduling_refusal> {
    return std::ranges::fold_left(std::views::indices(plates.size()), std::expected<void, scheduling_refusal>{}, [plates, side](const auto& held, std::size_t index) {
        const auto& plate = plates[index];
        const auto row = static_cast<std::uint32_t>(index) + 1U;
        return held.and_then([&] { return within("plates.screen.lattice.columns", plate.screen.lattice.columns, plate.screen.ruling > 0.0F ? 1.0 : 0.0, double{screen_tile_side}, row); })
            .and_then([&] {
                const float finest = longest_side / texels_per_row * plate.screen.lattice.aspect * inch / side;
                return within("plates.screen.ruling", double{plate.screen.ruling}, 0.0, plate.screen.layout == screen_layout_form ? double{finest} : greatest, row);
            })
            .and_then([&] { return within("plates.channel", plate.channel, 0.0, double{plate_limit_count - 1U}, row); });
    });
}

auto exposable(const Plate_setter* _Nullable setter) -> std::expected<void, scheduling_refusal> {
    return within("setter", setter != nullptr ? 1.0 : 0.0, 1.0, 1.0).and_then([&] { return within("setter.resolution", double{setter->resolution}, smallest, greatest); }).and_then([&] {
        return within("setter.first_column", setter->first_column % 8U, 0.0, 0.0);
    });
}

auto carried(const Print_proof& proof, const scheduling_request& request, const Shop& shop) -> std::expected<void, scheduling_refusal> {
    constexpr double most_charted = 20.0;
    const auto accepted = std::expected<void, scheduling_refusal>{};
    return within("plate_count", static_cast<double>(shop.plates.size()), 1.0, asks(request.wanted, print_role_chart) ? most_charted : double{plate_limit_count})
        .and_then([&] { return within("width", request.width, 1.0, double{longest_side}); })
        .and_then([&] { return within("height", request.height, 1.0, double{longest_side}); })
        .and_then([&] { return within("columns", proof.columns, 1.0, double{longest_side}); })
        .and_then([&] { return within("rows", proof.rows, 1.0, double{longest_side}); })
        .and_then([&] { return within("rounds", proof.rounds, 1.0, 32.0); })
        .and_then([&] { return within("process.size", double{std::min(proof.process.size.x, proof.process.size.y)}, smallest, greatest); })
        .and_then([&] { return within("process.texel_size", double{shop.process.texel_size}, smallest, greatest); })
        .and_then([&] { return printable(shop.plates, std::max(proof.process.size.x, proof.process.size.y)); })
        .and_then([&] { return asks(request.wanted, print_role_bits) ? exposable(proof.setter) : accepted; });
}

// --- [TABLES]

auto ink_content(const Shop& shop) -> scheduling_resource { return plane(scheduling_format_rgba32_float, ink_table_width, shop.process.count); }

auto ink_table(Plan& plan, const Shop& shop) -> Resource { return plan.run({.function = "imaging_ink_table"}, ink_content(shop), {.records = {solved_job(shop)}}); }

auto film_table(Plan& plan, const Shop& shop) -> Resource {
    const auto content = [&](std::uint32_t side) { return plane(scheduling_format_rgba32_float, side * side, side * shop.groups); };
    return plan.prepared(print_role_films, content(separation_table_side), [&](Plan& made) {
        const auto inks = ink_table(made, shop);
        const auto solved = [&](this const auto& self, std::uint32_t side, Resource coarser) -> Resource {
            const auto finished = side >= separation_table_side;
            const auto table =
                made.run({.function = "imaging_separation_table"}, finished ? as_role(print_role_films, content(side)) : content(side), {.resources = {inks, coarser}, .records = {solved_job(shop)}});
            return finished ? table : self((2U * side) - 1U, table);
        };
        return solved(separation_table_coarsest, Resource::none);
    });
}

auto screen_tile(Plan& plan, const Shop& shop, std::uint32_t index, Resource thresholds, Resource mark) -> void {
    constexpr std::uint32_t side = screen_tile_side;
    const auto tile = plane(scheduling_format_rgba32_float, side, side);
    const auto& screen = shop.plates[index].screen;
    const Record record{Print_screen{.lattice = screen.lattice, .mark = screen.mark, .sequence = screen.sequence, .grain = screen.grain}};
    const auto sorted = [&](Resource order) { return plan.run({.function = "imaging_order_rows"}, tile, {.resources = {order}}); };
    const auto spread = [&](Resource ranks) {
        const auto along = plan.run({.function = "imaging_grain_rows"}, tile, {.resources = {ranks}, .records = {record}});
        return plan.run({.function = "imaging_grain_order"}, tile, {.resources = {along}, .records = {record}});
    };
    const auto apart = [&] {
        return std::ranges::fold_left(std::views::iota(1U, shop.proof.rounds), spread(Resource::none), [&](Resource order, std::uint32_t) {
            const auto rows = sorted(order);
            return spread(plan.run({.function = "imaging_screen_thresholds"}, tile, {.resources = {order, rows}}));
        });
    };
    const auto order = screen.grain.dot > 0.0F ? apart() : plan.run({.function = "imaging_screen_order"}, tile, {.resources = {mark}, .records = {record}});
    const auto rows = sorted(order);
    plan.update({.function = "imaging_screen_thresholds", .grid = {side, side, 1U}, .origin = {0U, side * index, 0U}, .cut = scheduling_axis_flags_all},
        thresholds,
        {.resources = {order, rows}},
        scheduling_access_updated);
}

auto threshold_tiles(Plan& plan, const Shop& shop) -> Resource {
    const auto content = plane(scheduling_format_r32_float, screen_tile_side, screen_tile_side * shop.process.count);
    return plan.prepared(print_role_thresholds, content, [&](Plan& made) {
        const auto thresholds = made.result(print_role_thresholds, content);
        const auto mark = made.supplied(print_role_mark, plane(scheduling_format_any, 1U, 1U));
        std::ranges::for_each(std::views::indices(shop.process.count), [&](std::uint32_t index) { screen_tile(made, shop, index, thresholds, mark); });
        return thresholds;
    });
}

// --- [WINDOWS]

auto pixels(float length, const Shop& shop) -> std::uint32_t { return static_cast<std::uint32_t>(std::ceil(std::clamp(length / shop.process.texel_size, 0.0F, longest_side))); }

auto press_margin(const Shop& shop, const scheduling_request& request) -> Margin {
    constexpr float deviations = 4.0F;
    const auto& process = shop.process;
    const float farthest = std::hypot(process.place.x, process.place.y) + (0.5F * std::hypot(process.size.x, process.size.y));
    const auto landed = [&](const Print_plate& plate) {
        const auto& press = plate.press;
        const float turned = std::abs(plate.turn) + (deviations * press.skew) + std::abs(plate.stretch);
        return std::hypot(plate.offset.x, plate.offset.y) + (deviations * press.misregistration) + (turned * farthest) + std::hypot(press.slur.x, press.slur.y) + std::max(press.spread, 0.0F);
    };
    const auto repeated = [](const Print_plate& plate) static {
        const auto& press = plate.press;
        return std::max(press.ghost > 0.0F ? std::hypot(press.ghost_offset.x, press.ghost_offset.y) : 0.0F, press.feed.lift > 0.0F ? press.feed.circumference : 0.0F);
    };
    const float register_shift = std::ranges::max(shop.plates | std::views::transform(landed));
    const float reach = register_shift + std::ranges::max(shop.plates | std::views::transform(repeated));
    const auto beyond = [&](float size, float center, std::uint32_t window) {
        const float outside = std::max((0.5F * size) + std::abs(center) - (0.5F * static_cast<float>(window) * process.texel_size), 0.0F);
        return pixels(std::min(reach, outside + register_shift), shop) + 2U;
    };
    return {.across = beyond(process.size.x, process.center.x - process.place.x, request.width), .down = beyond(process.size.y, process.center.y - process.place.y, request.height)};
}

auto light_margin(const Shop& shop) -> std::uint32_t {
    constexpr float reaches = 4.0F;
    return shop.process.stock.scattering > 0.5F * shop.process.texel_size ? pixels(reaches * shop.process.stock.scattering, shop) + 1U : 1U;
}

auto widened(scheduling_resource content, const Margin& margin) -> scheduling_resource {
    content.extent[0] += 2U * margin.across;
    content.extent[1] += 2U * margin.down;
    return content;
}

// --- [PLATES]

auto one_plane(const Plan& plan, Resource written, std::uint32_t into, Resource read, std::uint32_t from) -> std::vector<scheduling_argument> {
    std::vector<scheduling_argument> arguments{plan.bound({}, written, scheduling_access_written)};
    arguments.push_back(plan.bound(arguments, read, scheduling_access_read));
    arguments.front().plane = into;
    arguments.back().plane = from;
    return arguments;
}

auto rows_along_form(Plan& plan, const Shop& shop, Resource picture, Resource tones) -> std::vector<Resource> {
    const auto& proof = shop.proof;
    const float pixel = shop.process.size.x / static_cast<float>(proof.columns);
    const auto follows = [](const Print_plate& plate) static { return plate.screen.layout == screen_layout_form && plate.screen.ruling > 0.0F; };
    const auto stated = [&](std::size_t index) { return screen_stripes(shop.plates[index].screen, pixel, static_cast<std::uint32_t>(index % 4U)); };
    const float closest = std::ranges::fold_left(std::views::indices(shop.plates.size()) | std::views::filter([&](std::size_t index) { return follows(shop.plates[index]); }),
        std::numeric_limits<float>::infinity(),
        [&](float held, std::size_t index) { return std::min(held, stated(index).spacing); });
    const auto measured = [&] {
        const auto held = plan.supplied(print_role_form, plane(scheduling_format_any, proof.columns, proof.rows));
        return held != Resource::none || picture == Resource::none ? held : form(plan, {{.picture = picture}}, plane(scheduling_format_rgba32_float, proof.columns, proof.rows), 0.5F * closest);
    };
    const auto directions = std::isfinite(closest) ? measured() : Resource::none;
    const auto toned = [&](std::size_t index) {
        const auto tone = plan.scratch(plane(scheduling_format_rgba16_float, proof.columns, proof.rows));
        plan.add(
            {.function = "present_copy", .grid = {proof.columns, proof.rows, 1U}, .cut = scheduling_axis_flags_all}, one_plane(plan, tone, 0U, tones, static_cast<std::uint32_t>(index / 4U) + 1U));
        return tone;
    };
    const auto solved = std::views::indices(static_cast<std::uint32_t>(screen_tile_fields)) | std::views::transform([&](std::uint32_t field) {
        const auto plate = std::ranges::find_if(shop.plates, [&](const Print_plate& held) { return follows(held) && held.screen.field == field; });
        const auto index = static_cast<std::size_t>(std::ranges::distance(shop.plates.begin(), plate));
        const auto laid = [&] {
            const auto rows = stated(index);
            const auto finer = static_cast<std::uint32_t>(std::ceil(std::max(texels_per_row / rows.spacing, 1.0F)));
            const bool crowded = std::abs(rows.crowding.x) + std::abs(rows.crowding.y) > 0.0F;
            return stripes(plan, rows, Stripe_grid::over(proof.columns * finer, proof.rows * finer, rows.spacing * static_cast<float>(finer)), directions, crowded ? toned(index) : Resource::none);
        };
        return plate != shop.plates.end() ? laid() : Solved_stripes{};
    }) | std::ranges::to<std::vector>();
    std::vector<Resource> rows{};
    std::ranges::transform(solved, std::back_inserter(rows), &Solved_stripes::stripes);
    std::ranges::transform(solved, std::back_inserter(rows), &Solved_stripes::waves);
    return rows;
}

auto with_rows(std::vector<Resource> reads, std::span<const Resource> rows) -> std::vector<Resource> {
    reads.insert(reads.end(), rows.begin(), rows.end());
    return reads;
}

auto separated(Plan& plan, const Shop& shop, Resource picture, Resource inks) -> Resource {
    const auto& proof = shop.proof;
    const auto content = stacked(scheduling_format_rgba16_float, proof.columns, proof.rows, shop.groups);
    const auto over_planes = [&](const char* function) { return scheduling_pass{.function = function, .grid = {0U, 0U, shop.groups}}; };
    const auto channels = std::ranges::max(shop.plates | std::views::transform([](const Print_plate& plate) static { return plate.source == plate_source_artwork ? plate.channel / 4U + 1U : 1U; }));
    const auto artwork = plan.supplied(print_role_artwork, stacked(scheduling_format_any, proof.columns, proof.rows, channels));
    const bool altered = shop.process.separation.trap > 0.0F || std::ranges::any_of(shop.plates, [](const Print_plate& plate) static { return std::abs(plate.growth) > 0.0F; });
    const auto finished = as_role(print_role_separations, content);
    const auto tones = plan.run(over_planes("imaging_plate_separations"), altered ? content : finished, {.resources = {picture, film_table(plan, shop), artwork}, .records = {shop.job()}});
    return altered ? plan.run(over_planes("imaging_plate_traps"), finished, {.resources = {tones, inks}, .records = {shop.job()}}) : tones;
}

auto set_by_head(Plan& plan, const Shop& shop, const Print_head& head, const scheduling_resource& content, Resource tones) -> Resource {
    const auto& size = shop.process.size;
    const auto dots = [](float length, float resolution) static { return std::max(static_cast<std::uint32_t>(std::ceil(length / inch * resolution)), 1U); };
    const auto raster = plane(scheduling_format_rgba16_float, dots(size.x, head.marks.resolution.x), dots(size.y, head.marks.resolution.y));
    const auto edges = plan.result(print_role_edges, content);
    const auto along = [&](std::uint32_t axis, float center, float length) { return center + (0.5F * (length - (static_cast<float>(content.extent[axis]) * shop.process.texel_size))); };
    std::ranges::for_each(std::views::indices(shop.groups), [&](std::uint32_t group) {
        const auto raised = plan.scratch(raster);
        auto diffusion = head.diffusion;
        diffusion.seed += group;
        plan.add({.function = "imaging_plate_diffusion",
                     .grid = {(raster.extent[0] + diffusion_tile_width - 1U) / diffusion_tile_width, (raster.extent[1] + diffusion_tile_height - 1U) / diffusion_tile_height, 1U},
                     .unit = scheduling_unit_groups,
                     .group = {diffusion_tile_rows, 1U, 1U},
                     .cut = scheduling_axis_flags_all},
            one_plane(plan, raised, 0U, tones, group + 1U),
            {.records = {Record{diffusion}}});
        auto marks = head.marks;
        marks.texel_size = shop.process.texel_size;
        marks.corner = {.x = along(0U, shop.process.center.x - shop.process.place.x, size.x), .y = along(1U, shop.process.center.y - shop.process.place.y, size.y)};
        marks.first_column = 0;
        marks.first_row = 0;
        plan.add({.function = "imaging_raster_marks", .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all},
            one_plane(plan, edges, group + 1U, raised, 0U),
            {.records = {Record{marks}}});
    });
    return edges;
}

auto exposed(Plan& plan, const Shop& shop, const scheduling_resource& content, Resource tones, Resource thresholds, Resource bends, std::span<const Resource> rows) -> Resource {
    const auto* const head = shop.proof.head;
    return head != nullptr && !plan.holds(print_role_edges) ? set_by_head(plan, shop, *head, content, tones)
                                                            : plan.run({.function = "imaging_plate_screens", .grid = {0U, 0U, shop.groups}},
                                                                  as_role(print_role_edges, content),
                                                                  {.resources = with_rows({tones, thresholds, bends}, rows), .records = {shop.job()}});
}

auto expose_bits(Plan& plan, const Shop& shop, const Plate_setter& setter, Resource tones, Resource thresholds, Resource bends, std::span<const Resource> followed) -> void {
    const auto whole = plate_extent(setter);
    const auto left = whole.rows - std::min(setter.first_row, whole.rows);
    const auto rows = shop.proof.exposed_rows > 0U ? std::min(shop.proof.exposed_rows, left) : left;
    const auto columns = (whole.columns - std::min(setter.first_column, whole.columns) + 7U) / 8U;
    const auto labels = plan.supplied(print_role_labels, stacked(scheduling_format_any, 1U, 1U, shop.process.count));
    plan.run({.function = "imaging_plate_bits", .grid = {0U, 0U, shop.process.count}},
        as_role(print_role_bits, stacked(scheduling_format_r8_unorm, columns, rows, shop.process.count)),
        {.resources = with_rows({tones, thresholds, Resource::none, bends, labels}, followed), .records = {shop.job(), Record{}, Record{setter}}});
}

auto chart_overprints(Plan& plan, const Shop& shop, Resource inks) -> void {
    const auto across = (shop.process.count + 1U) / 2U;
    plan.run({.function = "imaging_overprint_chart"},
        as_role(print_role_chart, plane(scheduling_format_rgba32_float, 1U << across, 1U << (shop.process.count - across))),
        {.resources = {inks}, .records = {shop.job()}});
}

// --- [PRINT]

auto planned(const Print_proof& proof, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto shop = shop_of(proof, request);
    return carried(proof, request, shop).transform([&] {
        Plan plan{request, print_role_sheet};
        const auto image = plane(scheduling_format_rgba16_float, request.width, request.height);
        const auto inks = ink_table(plan, shop);
        const auto bends = plan.supplied(print_role_bends, plane(scheduling_format_any, proof.columns, proof.rows));
        const auto picture = plan.supplied(print_role_picture, plane(scheduling_format_any, proof.columns, proof.rows));
        const auto tones = separated(plan, shop, picture, inks);
        const auto rows = rows_along_form(plan, shop, picture, tones);
        const auto thresholds = threshold_tiles(plan, shop);
        const auto shown = widened(image, {.across = light_margin(shop), .down = light_margin(shop)});
        const auto margin = press_margin(shop, {.width = shown.extent[0], .height = shown.extent[1]});
        const auto edges = exposed(plan, shop, widened(stacked(scheduling_format_rgba16_float, shown.extent[0], shown.extent[1], shop.groups), margin), tones, thresholds, bends, rows);
        const auto tooth = plan.supplied(print_role_tooth, shown);
        const auto impressions = plan.run({.function = "imaging_impressions", .grid = {0U, 0U, shop.groups}, .weight = static_cast<float>(shop.process.count)},
            as_role(print_role_impressions, stacked(scheduling_format_rgba16_float, shown.extent[0], shown.extent[1], 2U * shop.groups)),
            {.resources = {edges, tones, tooth}, .records = {shop.job()}});
        const auto relief = plan.run({.function = "imaging_print_relief"},
            as_role(print_role_relief, plane(scheduling_format_r32_float, shown.extent[0], shown.extent[1])),
            {.resources = {impressions}, .records = {shop.job()}});
        const auto lamp = plan.run(
            {.function = "imaging_lamp_table"}, plane(scheduling_format_rgba32_float, metal_spectral_bands, shop.process.count + 1U), {.records = {solved_job(shop), Record{}, Record{proof.lamp}}});
        plan.run({.function = "printed_sheet", .weight = static_cast<float>(shop.process.count)},
            as_role(print_role_sheet, plane(scheduling_format_any, request.width, request.height)),
            {.resources = {impressions, inks, tooth, relief, lamp}, .records = {shop.job(), Record{}, Record{proof.sheet}}});
        std::ranges::for_each(listed(proof.setter, 1UZ), [&](const Plate_setter& setter) { expose_bits(plan, shop, setter, tones, thresholds, bends, rows); });
        chart_overprints(plan, shop, inks);
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_print_plan(const Print_proof* proof, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*proof, *request); }, storage, size, refusal);
}
