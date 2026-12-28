#include "proof.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/analysis/sorting.hpp"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hpp"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/analysis/structure_tensor.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/spectra.h"
#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "processes.h"
#include "tearing.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto inch = 0.0254F;
constexpr auto longest_side = 16384.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Shop {
    const Print_proof& proof;
    Print_process process;
    std::vector<Print_plate> plates;
    Paper_sheet sheet;
    std::uint32_t groups;

    auto job() const -> Record { return Record{process, plates}; }
};

struct Inked {
    scheduling_resource films;
    Resource impressions;
    Resource relief;
    Resource inks;
    Resource tooth;
    Resource lamp;
};

struct Exposing {
    Resource tones;
    Resource thresholds;
    Resource bends;
    std::span<const Resource> rows;
    std::vector<Resource> dots;
};

struct Margin {
    std::uint32_t across;
    std::uint32_t down;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JOB]

auto asks(std::uint64_t among, print_role role) -> bool { return (among >> std::to_underlying(role) & 1U) != 0U; }

auto laid(const auto& rows) { return listed(rows.first, rows.count); }

auto counted(const auto& rows) -> std::uint32_t { return rows.first != nullptr ? rows.count : 0U; }

auto shop_of(const Print_proof& proof, const scheduling_request& request) -> Shop {
    constexpr float wearing_sheets = 1000.0F;
    const auto after = [&](metal_seed_parameters seed) {
        seed.draw += proof.impression;
        return seed;
    };
    const auto worn = [&](Print_plate plate) {
        plate.press.wear *= static_cast<float>(proof.impression) / wearing_sheets;
        return plate;
    };
    auto process = proof.process;
    process.paper = after(proof.sheet.paper.seed);
    process.registration = after(process.registration);
    process.press = after(process.press);
    process.count = counted(proof.plates);
    process.size = std::min(process.size.x, process.size.y) > 0.0F ? process.size : proof.sheet.paper.size;
    process.texel_size = process.texel_size > 0.0F ? process.texel_size : process.size.x / static_cast<float>(request.width);
    auto sheet = proof.sheet.paper;
    sheet.seed = process.paper;
    sheet.fold_count = counted(proof.sheet.folds);
    sheet.curl_count = counted(proof.sheet.curls);
    sheet.rip_count = counted(proof.sheet.rips);
    sheet.point_count = counted(proof.sheet.points);
    sheet.fastener_count = counted(proof.sheet.fasteners);
    sheet.wave_count = counted(proof.sheet.waves);
    sheet.mark_count = counted(proof.sheet.marks);
    return {.proof = proof, .process = process, .plates = laid(proof.plates) | std::views::transform(worn) | std::ranges::to<std::vector>(), .sheet = sheet, .groups = (process.count + 3U) / 4U};
}

auto solved_job(const Shop& shop) -> Record {
    const Print_process process{.count = shop.process.count, .separation = shop.process.separation, .stock = shop.process.stock};
    const auto plates = shop.plates | std::views::transform([](const Print_plate& plate) static {
        return Print_plate{
            .ink = plate.ink,
            .screen = {.ruling = plate.screen.ruling},
            .press = {.film = plate.press.film, .depth = plate.press.depth, .land = plate.press.land, .spread = plate.press.spread},
            .run = plate.run,
            .tones = plate.tones,
            .shared = plate.shared,
            .neutral = plate.neutral,
            .curve = plate.curve
        };
    }) | std::ranges::to<std::vector>();
    return Record{process, plates};
}

auto separated_job(const Shop& shop) -> Record {
    const Print_process process{.count = shop.process.count, .size = shop.process.size, .separation = {.trap = shop.process.separation.trap}};
    const auto plates = shop.plates | std::views::transform([](const Print_plate& plate) static {
        return Print_plate{.tones = plate.tones, .channel = plate.channel, .curve = plate.curve, .growth = plate.growth};
    }) | std::ranges::to<std::vector>();
    return Record{process, plates};
}

auto stacked(scheduling_format format, std::uint32_t width, std::uint32_t height, std::uint32_t count) -> scheduling_resource {
    return {.kind = scheduling_resource_kind_planes, .format = format, .extent = {width, height, count}};
}

// --- [REFUSALS]

auto printable(std::span<const Print_plate> plates, float side) -> std::expected<void, scheduling_refusal> {
    return each_row(plates, [side](const Print_plate& plate, std::uint32_t row) {
        return within("plates.screen.lattice.columns", plate.screen.lattice.columns, plate.screen.ruling > 0.0F ? 1.0 : 0.0, double{screen_tile_side}, row)
            .and_then([&] {
                const auto rows = screen_stripes(plate.screen, 1.0F, 0U);
                const float solved = side / rows.spacing * imaging_stripes_texels(imaging_stripes_crowded(rows));
                const bool follows = plate.screen.layout == screen_layout_form && plate.screen.ruling > 0.0F;
                return within("plates.screen.ruling", plate.screen.ruling, 0.0, follows ? double{plate.screen.ruling * longest_side / solved} : greatest_finite, row);
            })
            .and_then([&] { return within("plates.screen.grain.rounds", plate.screen.grain.rounds, plate.screen.grain.dot > 0.0F ? 1.0 : 0.0, 32.0, row); })
            .and_then([&] { return within("plates.channel", plate.channel, 0.0, double{plate_limit_count - 1U}, row); });
    });
}

auto exposable(const Plate_setter* _Nullable setter) -> std::expected<void, scheduling_refusal> {
    return within("setter", setter != nullptr ? 1.0 : 0.0, 1.0, 1.0).and_then([&] { return within("setter.resolution", setter->resolution, least_normal, greatest_finite); }).and_then([&] {
        return within("setter.first_column", setter->first_column % 8U, 0.0, 0.0);
    });
}

auto creased(const Shop& shop) -> std::expected<void, scheduling_refusal> {
    const auto drawn = [&] {
        return each_row(laid(shop.proof.sheet.rips), [&](const auto& rip, std::uint32_t row) {
            return every(within("rips.count", rip.count, 2.0, double{tearing_limit_points}, row),
                within("rips.first", rip.first, 0.0, static_cast<double>(shop.sheet.point_count) - rip.count, row),
                within("rips.straying", rip.straying, least_normal, greatest_finite, row));
        });
    };
    return every(within("fold_count", shop.sheet.fold_count, 0.0, double{paper_limit_folds}),
        within("curl_count", shop.sheet.curl_count, 0.0, double{paper_limit_curls}),
        within("rip_count", shop.sheet.rip_count, 0.0, double{tearing_limit_rips}),
        within("fastener_count", shop.sheet.fastener_count, 0.0, double{tearing_limit_fasteners}),
        within("wave_count", shop.sheet.wave_count, 0.0, double{paper_limit_waves}),
        within("mark_count", shop.sheet.mark_count, 0.0, double{paper_limit_marks}),
        within("sheet.size", std::min(shop.sheet.size.x, shop.sheet.size.y), least_normal, greatest_finite),
        within("process.stock.density", shop.process.stock.density, least_normal, greatest_finite),
        within("process.stock.fiber", shop.process.stock.fiber, least_normal, greatest_finite))
        .and_then(drawn);
}

auto stays_bare(const scheduling_request& request) -> bool {
    constexpr std::uint64_t bare =
        std::uint64_t{1} << std::to_underlying(print_role_bare_sheet) | std::uint64_t{1} << std::to_underlying(print_role_place) | std::uint64_t{1} << std::to_underlying(print_role_stain);
    return request.wanted != 0U && (request.wanted & ~bare) == 0U;
}

auto carried(const Print_proof& proof, const scheduling_request& request, const Shop& shop) -> std::expected<void, scheduling_refusal> {
    constexpr double most_charted = 20.0;
    const auto accepted = std::expected<void, scheduling_refusal>{};
    return every(within("plate_count", static_cast<double>(shop.plates.size()), 1.0, asks(request.wanted, print_role_chart) ? most_charted : double{plate_limit_count}),
        within("columns", proof.columns, 1.0, double{longest_side}),
        within("rows", proof.rows, 1.0, double{longest_side}),
        within("process.size", std::min(shop.process.size.x, shop.process.size.y), least_normal, greatest_finite),
        within("slack", proof.slack, 0.0, 1.0),
        within("motion.span", asks(request.held, print_role_motion) ? std::abs(double{proof.motion.span}) : 1.0, least_normal, greatest_finite))
        .and_then([&] { return printable(shop.plates, std::max(shop.process.size.x, shop.process.size.y)); })
        .and_then([&] { return asks(request.wanted, print_role_bits) ? exposable(proof.setter) : accepted; });
}

// --- [TABLES]

auto ink_table(Plan& plan, const Shop& shop) -> Resource {
    const auto content = plane(scheduling_format_rgba32_float, ink_table_width, shop.process.count);
    return plan.prepared(print_role_inks, content, [&](Plan& made) { return made.run({.function = "imaging_ink_table"}, as_role(print_role_inks, content), {.records = {solved_job(shop)}}); });
}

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
    const auto spread = [&](Resource ranks) {
        return std::ranges::fold_left(std::views::indices(2U), ranks, [&](Resource held, std::uint32_t upright) {
            const scheduling_constant axis{.index = screen_constant_upright, .value = upright, .type = scheduling_constant_type_bool};
            return plan.run({.function = "imaging_grain_spread", .constants = &axis, .constant_count = 1U}, tile, {.resources = {held}, .records = {record}});
        });
    };
    const auto apart = [&] {
        return std::ranges::fold_left(std::views::iota(1U, screen.grain.rounds), spread(Resource::none), [&](Resource order, std::uint32_t) {
            const auto rows = sorted_rows(plan, order, order, {.channel = 1}, tile);
            return spread(plan.run({.function = "imaging_screen_thresholds"}, tile, {.resources = {order, rows}}));
        });
    };
    const auto order = screen.grain.dot > 0.0F ? apart() : plan.run({.function = "imaging_screen_order"}, tile, {.resources = {mark}, .records = {record}});
    const auto rows = sorted_rows(plan, order, order, {.channel = 1}, tile);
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

auto tallest(auto lengths) -> float {
    return std::ranges::fold_left(lengths, 0.0F, [](float held, float length) static { return std::max(held, length); });
}

auto margin_around(const Shop& shop, const scheduling_resource& window, const packed_float2& size, float across, float down, auto needed) -> Margin {
    const auto beyond = [&](float length, float center, std::uint32_t shown) {
        const float outside = std::max((0.5F * length) + std::abs(center) - (0.5F * static_cast<float>(shown) * shop.process.texel_size), 0.0F);
        return pixels(needed(outside), shop) + 2U;
    };
    return {.across = beyond(size.x, across, window.extent[0]), .down = beyond(size.y, down, window.extent[1])};
}

auto smear_margin(const Shop& shop) -> Margin {
    const auto longest = [&](auto along) { return pixels(tallest(shop.plates | std::views::transform([&](const Print_plate& plate) { return std::abs(along(plate.press.slur)); })), shop) + 1U; };
    return {.across = longest([](const packed_float2& slur) static { return slur.x; }), .down = longest([](const packed_float2& slur) static { return slur.y; })};
}

auto scatters(const Shop& shop) -> bool { return shop.process.stock.spread > 0.5F * shop.process.texel_size; }

auto side_of(const Paper_curl& curl, float across, float down) -> float {
    const float along_x = curl.to.x - curl.from.x;
    const float along_y = curl.to.y - curl.from.y;
    return (((across - curl.from.x) * along_y) - ((down - curl.from.y) * along_x)) / std::hypot(along_x, along_y);
}

auto turned_up(const Shop& shop, const Paper_curl& curl) -> float {
    const auto& size = shop.sheet.size;
    const std::array corners{
        side_of(curl, 0.5F * size.x, 0.5F * size.y), side_of(curl, -0.5F * size.x, 0.5F * size.y), side_of(curl, 0.5F * size.x, -0.5F * size.y), side_of(curl, -0.5F * size.x, -0.5F * size.y)
    };
    return std::max(std::ranges::max(corners), 0.0F);
}

auto highest(const Shop& shop) -> float {
    const auto& sheet = shop.sheet;
    const float curled = tallest(laid(shop.proof.sheet.curls) | std::views::transform([&](const Paper_curl& curl) {
        return (std::max(curl.radius.x, curl.radius.y) * (1.0F - std::cos(curl.turn))) + (turned_up(shop, curl) * std::sin(curl.turn));
    }));
    const float creased = tallest(laid(shop.proof.sheet.folds) | std::views::transform([&](const Sheet_crease& fold) { return 0.5F * std::abs(fold.angle) * shop.process.stock.relaxation; }));
    const float lipped = tallest(laid(shop.proof.sheet.rips) | std::views::transform([](const Paper_rip& rip) static { return 2.0F * rip.lift; }));
    const float fastened = tallest(laid(shop.proof.sheet.fasteners) | std::views::transform([](const Paper_fastener& fastener) static { return fastener.thickness; }));
    const float crushed = sheet.crushing.count > 0U ? sheet.crushing.slope * sheet.crushing.size : 0.0F;
    const float waved = 2.0F * std::ranges::fold_left(laid(shop.proof.sheet.waves) | std::views::transform(&Paper_waves::height), 0.0F, std::plus{});
    const float marked = tallest(laid(shop.proof.sheet.marks) | std::views::transform(&Paper_marks::height));
    return curled + creased + lipped + fastened + crushed + waved + marked + sheet.plate_mark.depth + sheet.burn.flake_lift + (shop.process.stock.weight / shop.process.stock.density);
}

auto light_margin(const Shop& shop, const scheduling_resource& window) -> Margin {
    constexpr float reaches = 4.0F;
    const float folded = 2.0F * tallest(laid(shop.proof.sheet.curls) | std::views::transform([&](const Paper_curl& curl) { return turned_up(shop, curl); }));
    const float moved = folded + tallest(laid(shop.proof.sheet.marks) | std::views::transform(&Paper_marks::carrying));
    const float strayed = scatters(shop) ? reaches * shop.process.stock.spread : 0.0F;
    return margin_around(shop, window, shop.sheet.size, shop.process.center.x, shop.process.center.y, [&](float outside) { return std::min(moved, outside) + strayed; });
}

auto shadow_margin(const Shop& shop, const scheduling_request& request) -> Margin {
    constexpr float lowest = 0.02F;
    constexpr std::uint64_t handed = (std::uint64_t{2} << std::to_underlying(print_role_transmission)) - (std::uint64_t{1} << std::to_underlying(print_role_beneath))
                                     | std::uint64_t{1} << std::to_underlying(print_role_passed)
                                     | std::uint64_t{1} << std::to_underlying(print_role_back)
                                     | std::uint64_t{1} << std::to_underlying(print_role_emission);
    const auto& toward = shop.sheet.light.toward;
    const float level = std::hypot(toward.x, toward.y);
    const float cast = highest(shop) * level / std::max(toward.z, lowest * std::hypot(level, toward.z));
    const bool alone = ((request.held | request.wanted) & handed) == 0U && shop.sheet.light.ambient < 1.0F && level > 0.0F;
    const auto window = plane(scheduling_format_any, request.width, request.height);
    return alone ? margin_around(shop, window, shop.sheet.size, shop.process.center.x, shop.process.center.y, [&](float outside) { return std::min(cast, outside); })
                 : Margin{.across = 0U, .down = 0U};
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
    const auto content = plane(scheduling_format_any, proof.columns, proof.rows);
    const auto follows = [](const Print_plate& plate) static { return plate.screen.layout == screen_layout_form && plate.screen.ruling > 0.0F; };
    const auto stated = [&](std::size_t index) {
        auto rows = screen_stripes(shop.plates[index].screen, shop.process.size.x / static_cast<float>(proof.columns), static_cast<std::uint32_t>(index % 4U));
        rows.slack = proof.slack;
        rows.interval = proof.interval;
        return rows;
    };
    const float closest = std::ranges::fold_left(std::views::indices(shop.plates.size()) | std::views::filter([&](std::size_t index) { return follows(shop.plates[index]); }),
        std::numeric_limits<float>::infinity(),
        [&](float held, std::size_t index) { return std::min(held, stated(index).spacing); });
    const auto outlines = plan.supplied(print_role_outlines, content);
    const auto motion = plan.supplied(print_role_motion, content);
    const auto measured = [&] {
        return form(plan,
            {{.picture = plan.supplied(print_role_strokes, content), .source = structure_source_vectors},
                {.picture = plan.supplied(print_role_positions, content), .source = structure_source_positions},
                {.picture = plan.supplied(print_role_normals, content)},
                {.picture = picture}},
            plane(scheduling_format_rgba32_float, proof.columns, proof.rows),
            {.deviation = 0.5F * closest, .faint = imaging_structure_faint},
            outlines);
    };
    const bool lasts = proof.slack > 0.0F && proof.interval > 0.0F;
    const auto held = plan.supplied(print_role_form, content);
    const auto directions = held == Resource::none && std::isfinite(closest) ? measured() : held;
    const auto toned = [&](std::size_t index) {
        const auto tone = plan.scratch(plane(scheduling_format_rgba16_float, proof.columns, proof.rows));
        plan.add(
            {.function = "present_copy", .grid = {proof.columns, proof.rows, 1U}, .cut = scheduling_axis_flags_all}, one_plane(plan, tone, 0U, tones, static_cast<std::uint32_t>(index / 4U) + 1U));
        return tone;
    };
    const auto solved = std::views::indices(static_cast<std::uint32_t>(screen_tile_fields)) | std::views::transform([&](std::uint32_t field) {
        const auto plate = std::ranges::find_if(shop.plates, [&](const Print_plate& other) { return follows(other) && other.screen.field == field; });
        const auto laid = [&] {
            const auto index = static_cast<std::size_t>(std::ranges::distance(shop.plates.begin(), plate));
            const auto rows = stated(index);
            const bool crowded = std::abs(rows.crowding.x) + std::abs(rows.crowding.y) > 0.0F;
            const auto first = std::to_underlying(print_role_rows) + (2U * field);
            const auto pairs = lasts ? std::optional{Stripe_pairs{.stripes = first, .waves = first + 1U}} : std::nullopt;
            const auto solved = stripes(plan,
                rows,
                Stripe_grid::over(proof.columns, proof.rows, rows),
                directions,
                crowded ? toned(index) : Resource::none,
                {.outlines = outlines, .motion = motion, .field = proof.motion, .pairs = pairs});
            return Solved_stripes{.stripes = plan.delivered(first, solved.stripes), .waves = plan.delivered(first + 1U, solved.waves)};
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

auto separated(Plan& plan, const Shop& shop) -> Resource {
    const auto& proof = shop.proof;
    const auto content = stacked(scheduling_format_rgba16_float, proof.columns, proof.rows, shop.groups);
    const auto over_planes = [&](const char* function) { return scheduling_pass{.function = function, .grid = {0U, 0U, shop.groups}}; };
    const auto channels = std::ranges::max(shop.plates | std::views::transform([](const Print_plate& plate) static { return plate.tones == plate_source_artwork ? plate.channel / 4U + 1U : 1U; }));
    const bool altered = shop.process.separation.trap > 0.0F || std::ranges::any_of(shop.plates, [](const Print_plate& plate) static { return std::abs(plate.growth) > 0.0F; });
    return plan.prepared(print_role_separations, content, [&](Plan& made) {
        const auto finished = as_role(print_role_separations, content);
        const auto picture = made.supplied(print_role_picture, plane(scheduling_format_any, proof.columns, proof.rows));
        const auto artwork = made.supplied(print_role_artwork, stacked(scheduling_format_any, proof.columns, proof.rows, channels));
        const auto tones =
            made.run(over_planes("imaging_plate_separations"), altered ? content : finished, {.resources = {picture, film_table(made, shop), artwork}, .records = {separated_job(shop)}});
        return altered ? made.run(over_planes("imaging_plate_traps"), finished, {.resources = {tones, ink_table(made, shop)}, .records = {separated_job(shop)}}) : tones;
    });
}

auto dots_of_head(Plan& plan, const Shop& shop, Resource tones) -> std::vector<Resource> {
    const auto& head = shop.proof.head;
    const auto dots = [](float length, float resolution) static { return std::max(static_cast<std::uint32_t>(std::ceil(length / inch * resolution)), 1U); };
    const auto raster = plane(scheduling_format_rgba16_float, dots(shop.process.size.x, head.marks.resolution.x), dots(shop.process.size.y, head.marks.resolution.y));
    return std::views::indices(head.marks.resolution.x > 0.0F ? shop.groups : 0U) | std::views::transform([&](std::uint32_t group) {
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
        return raised;
    }) | std::ranges::to<std::vector>();
}

auto exposed(Plan& plan, const Shop& shop, const Exposing& from, const scheduling_resource& content, Plate_exposure exposure) -> Resource {
    const auto own = exposure == plate_exposure_own;
    const scheduling_constant placed{.index = plate_constant_exposure, .value = std::to_underlying(exposure), .type = scheduling_constant_type_uint};
    const auto screened = [&] {
        return plan.run({.function = "imaging_plate_screens", .constants = &placed, .constant_count = 1U, .grid = {0U, 0U, shop.groups}},
            own ? as_role(print_role_edges, content) : content,
            {.resources = with_rows({from.tones, from.thresholds, from.bends}, from.rows), .records = {shop.job()}});
    };
    const auto marked = [&] {
        const auto edges = own ? plan.result(print_role_edges, content) : plan.scratch(content);
        std::ranges::for_each(std::views::zip(std::views::iota(0U), from.dots), [&](const auto& row) {
            const auto& [group, raised] = row;
            plan.add({.function = "imaging_raster_marks", .constants = &placed, .constant_count = 1U, .grid = {content.extent[0], content.extent[1], 1U}, .cut = scheduling_axis_flags_all},
                one_plane(plan, edges, group + 1U, raised, 0U),
                {.records = {Record{shop.proof.head.marks}, shop.job(), Record{group}}});
        });
        return edges;
    };
    return from.dots.empty() || (own && plan.holds(print_role_edges)) ? screened() : marked();
}

auto expose_bits(Plan& plan, const Shop& shop, Plate_setter setter, Resource tones, Resource thresholds, Resource bends, std::span<const Resource> followed) -> void {
    setter.trim = std::min(setter.trim.x, setter.trim.y) > 0.0F ? setter.trim : shop.sheet.size;
    const auto whole = plate_extent(setter);
    const auto left = whole.rows - std::min(setter.first_row, whole.rows);
    const auto rows = shop.proof.exposed_rows > 0U ? std::min(shop.proof.exposed_rows, left) : left;
    const auto columns = (whole.columns - std::min(setter.first_column, whole.columns) + 7U) / 8U;
    const auto labels = plan.supplied(print_role_labels, stacked(scheduling_format_any, 1U, 1U, shop.process.count));
    plan.output({.function = "imaging_plate_bits", .grid = {0U, 0U, shop.process.count}},
        as_role(print_role_bits, stacked(scheduling_format_r8_unorm, columns, rows, shop.process.count)),
        {.resources = with_rows({tones, thresholds, Resource::none, bends, labels}, followed), .records = {shop.job(), Record{}, Record{setter}}});
}

auto chart_overprints(Plan& plan, const Shop& shop, Resource inks) -> void {
    const auto across = (shop.process.count + 1U) / 2U;
    plan.output({.function = "imaging_overprint_chart"},
        as_role(print_role_chart, plane(scheduling_format_rgba32_float, 1U << across, 1U << (shop.process.count - across))),
        {.resources = {inks}, .records = {shop.job()}});
}

// --- [SHEET]

auto sheet_record(const Shop& shop) -> Record {
    return Record{
        shop.sheet,
        laid(shop.proof.sheet.folds),
        laid(shop.proof.sheet.curls),
        laid(shop.proof.sheet.rips),
        laid(shop.proof.sheet.points),
        laid(shop.proof.sheet.fasteners),
        laid(shop.proof.sheet.waves),
        laid(shop.proof.sheet.marks)
    };
}

auto formed(Plan& plan, const Shop& shop, const scheduling_resource& image) -> std::vector<Resource> {
    const auto ripped = shop.sheet.rip_count;
    const auto paths = ripped > 0U ? plan.run({.function = "imaging_rip_paths", .grid = {1U, ripped, 1U}, .cut = scheduling_axis_flags_y},
                                         plane(scheduling_format_rgba32_float, rip_table_width, ripped),
                                         {.records = {shop.job(), Record{}, sheet_record(shop)}})
                                   : Resource::none;
    const std::array planes{
        as_role(print_role_bare_sheet, plane(scheduling_format_rgba32_float, image.extent[0], image.extent[1])),
        as_role(print_role_place, plane(scheduling_format_rgba32_float, image.extent[0], image.extent[1])),
        as_role(print_role_stain, image)
    };
    return plan.run({.function = "imaging_sheet_form"}, planes, {.resources = {paths}, .records = {shop.job(), Record{}, sheet_record(shop)}});
}

auto scattered(Plan& plan, const Shop& shop, const scheduling_resource& films, Resource impressions) -> Resource {
    return std::ranges::fold_left(std::views::indices(2U), impressions, [&](Resource held, std::uint32_t down) {
        const scheduling_constant axis{.index = sheet_scatter_constant_down, .value = down, .type = scheduling_constant_type_uint};
        return plan.run({.function = "imaging_sheet_scatter", .constants = &axis, .constant_count = 1U, .grid = {0U, 0U, films.extent[2]}}, films, {.resources = {held}, .records = {shop.job()}});
    });
}

auto surfaced(Plan& plan, const Shop& shop, const scheduling_resource& image, const Inked& inked) -> std::vector<Resource> {
    const auto form = formed(plan, shop, image);
    const auto spread = scatters(shop) ? scattered(plan, shop, inked.films, inked.impressions) : Resource::none;
    const auto beneath = plan.supplied(print_role_beneath, image);
    const auto beneath_relief = plan.supplied(print_role_beneath_relief, image);
    const std::array planes{
        as_role(print_role_reflectance, image),
        as_role(print_role_surface, plane(scheduling_format_rgba32_float, image.extent[0], image.extent[1])),
        as_role(print_role_specular, image),
        as_role(print_role_transmission, image),
        plan.wants(print_role_passed) ? as_role(print_role_passed, image) : scheduling_resource{},
        plan.wants(print_role_emission) ? as_role(print_role_emission, image) : scheduling_resource{}
    };
    auto surface = plan.run({.function = "imaging_sheet_surface", .weight = static_cast<float>(shop.process.count)},
        planes,
        {.resources = {form[0], form[1], form[2], inked.impressions, spread, inked.inks, inked.tooth, inked.relief, inked.lamp, beneath, beneath_relief, plan.supplied(print_role_back, image)},
            .records = {shop.job(), Record{}, sheet_record(shop)}});
    surface.resize(std::to_underlying(print_role_transmission) - std::to_underlying(print_role_reflectance) + 1U);
    return surface;
}

auto light_sheet(Plan& plan, const Shop& shop, const std::vector<Resource>& surface) -> void {
    const Imaging_sheet_light lighting{.light = shop.sheet.light, .texel_size = shop.process.texel_size, .highest = highest(shop)};
    plan.output({.function = "imaging_sheet_light"}, as_role(print_role_sheet, plan.picture(scheduling_format_any)), {.resources = surface, .records = {Record{lighting}}});
}

// --- [PRINT]

auto printed(const Shop& shop, const scheduling_request& request) -> Plan {
    const auto& proof = shop.proof;
    Plan plan{request, print_role_sheet};
    const auto image = widened(plan.picture(scheduling_format_rgba16_float), shadow_margin(shop, request));
    const auto inks = ink_table(plan, shop);
    film_table(plan, shop);
    const auto bends = plan.supplied(print_role_bends, plane(scheduling_format_any, proof.columns, proof.rows));
    const auto picture = plan.supplied(print_role_picture, plane(scheduling_format_any, proof.columns, proof.rows));
    const auto tones = separated(plan, shop);
    const auto rows = rows_along_form(plan, shop, picture, tones);
    const auto thresholds = threshold_tiles(plan, shop);
    const auto shown = widened(image, light_margin(shop, image));
    const auto laid = stacked(scheduling_format_rgba16_float, shown.extent[0], shown.extent[1], shop.groups);
    const Exposing from{.tones = tones, .thresholds = thresholds, .bends = bends, .rows = rows, .dots = dots_of_head(plan, shop, tones)};
    const auto again = [&](Plate_exposure exposure, auto leaves) { return std::ranges::any_of(shop.plates, leaves) ? exposed(plan, shop, from, laid, exposure) : Resource::none; };
    const auto edges = exposed(plan, shop, from, widened(laid, smear_margin(shop)), plate_exposure_own);
    const auto ghosts = again(plate_exposure_ghost, [](const Print_plate& plate) static { return plate.press.ghost > 0.0F; });
    const auto tracks = again(plate_exposure_track, [](const Print_plate& plate) static { return plate.press.feed.lift > 0.0F; });
    const auto tooth = plan.supplied(print_role_tooth, shown);
    const auto films = stacked(scheduling_format_rgba16_float, shown.extent[0], shown.extent[1], 2U * shop.groups);
    const auto impressions = plan.run({.function = "imaging_impressions", .grid = {0U, 0U, shop.groups}, .weight = static_cast<float>(shop.process.count)},
        as_role(print_role_impressions, films),
        {.resources = {edges, tones, tooth, ghosts, tracks}, .records = {shop.job()}});
    const auto refuses = [&](const Print_plate& plate) { return !plan.holds(print_role_impressions) && plate.ink.refusal > 0.0F; };
    std::ranges::for_each(shop.plates | std::views::filter(refuses) | std::views::take(1), [&](const Print_plate&) {
        plan.update({.function = "imaging_film_refusal", .grid = {films.extent[0], films.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(shop.process.count)},
            impressions,
            {.records = {shop.job()}});
    });
    const auto relief = plan.run(
        {.function = "imaging_print_relief"}, as_role(print_role_relief, plane(scheduling_format_r32_float, shown.extent[0], shown.extent[1])), {.resources = {impressions}, .records = {shop.job()}});
    const auto lamp = plan.run(
        {.function = "imaging_lamp_table"}, plane(scheduling_format_rgba32_float, metal_spectral_bands, (2U * shop.process.count) + 1U), {.records = {solved_job(shop), Record{}, Record{proof.lamp}}});
    light_sheet(plan, shop, surfaced(plan, shop, image, {.films = films, .impressions = impressions, .relief = relief, .inks = inks, .tooth = tooth, .lamp = lamp}));
    std::ranges::for_each(listed(proof.setter, 1UZ), [&](const Plate_setter& setter) { expose_bits(plan, shop, setter, tones, thresholds, bends, rows); });
    chart_overprints(plan, shop, inks);
    return plan;
}

auto laid_bare(const Shop& shop, const scheduling_request& request) -> Plan {
    Plan plan{request, print_role_bare_sheet};
    formed(plan, shop, plan.picture(scheduling_format_rgba16_float));
    return plan;
}

auto planned(const Print_proof& proof, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto shop = shop_of(proof, request);
    const auto bare = stays_bare(request);
    const auto accepted = std::expected<void, scheduling_refusal>{};
    return every(within("width", request.width, 1.0, double{longest_side}),
        within("height", request.height, 1.0, double{longest_side}),
        within("process.texel_size", shop.process.texel_size, least_normal, greatest_finite))
        .and_then([&] { return creased(shop); })
        .and_then([&] { return bare ? accepted : carried(proof, request, shop); })
        .transform([&] { return bare ? laid_bare(shop, request) : printed(shop, request); });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_print_plan(const Print_proof* proof, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*proof, *request); }, storage, size, refusal);
}
