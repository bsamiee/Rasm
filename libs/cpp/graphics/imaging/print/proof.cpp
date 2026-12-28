#include "proof.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/imaging/analysis/sorting.hpp"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hpp"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/analysis/structure_tensor.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "halftones.h"
#include "inks.h"
#include "paper.hpp"
#include "processes.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::constant;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto inch = 0.0254F;
constexpr auto longest_side = static_cast<float>(grid_longest_side);

// --- [TYPES] ---------------------------------------------------------------------------

struct Shop {
    Print_proof proof;
    Print_job job;
    std::uint32_t groups;
};

struct Exposing {
    Resource tones;
    Resource thresholds;
    Resource bends;
    Resource tooth;
    Resource toner;
    std::vector<Resource> rows;
    std::vector<Resource> dots;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [JOB]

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
    const auto plates = borrowed(proof.plates.first, proof.plates.count);
    auto process = proof.process;
    process.paper = after(proof.sheet.paper.seed);
    process.registration = after(process.registration);
    process.press = after(process.press);
    process.count = static_cast<std::uint32_t>(plates.size());
    process.size = std::min(process.size.x, process.size.y) > 0.0F ? process.size : proof.sheet.paper.size;
    process.texel_size = process.texel_size > 0.0F ? process.texel_size : process.size.x / static_cast<float>(request.width);
    auto sheet = counted(proof.sheet);
    sheet.paper.seed = process.paper;
    return {.proof = proof, .job = {.process = process, .plates = plates | std::views::transform(worn) | std::ranges::to<std::vector>(), .sheet = sheet}, .groups = (process.count + 3U) / 4U};
}

auto job_of(const Shop& shop, Print_process process, auto kept) -> Record {
    process.count = shop.job.process.count;
    return Record{process, shop.job.plates | std::views::transform(kept) | std::ranges::to<std::vector>()};
}

auto solved_job(const Shop& shop) -> Record {
    return job_of(shop, {.separation = shop.job.process.separation, .stock = shop.job.process.stock}, [](const Print_plate& plate) static {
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
    });
}

auto separated_job(const Shop& shop) -> Record {
    return job_of(shop, {.size = shop.job.process.size, .separation = {.trap = shop.job.process.separation.trap}}, [](const Print_plate& plate) static {
        return Print_plate{.tones = plate.tones, .channel = plate.channel, .curve = plate.curve, .growth = plate.growth};
    });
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

auto stays_bare(const scheduling_request& request) -> bool {
    constexpr std::uint64_t bare =
        std::uint64_t{1} << std::to_underlying(print_role_bare_sheet) | std::uint64_t{1} << std::to_underlying(print_role_place) | std::uint64_t{1} << std::to_underlying(print_role_stain);
    return request.wanted != 0U && (request.wanted & ~bare) == 0U;
}

auto carried(const Print_proof& proof, const scheduling_request& request, const Shop& shop) -> std::expected<void, scheduling_refusal> {
    constexpr double most_charted = 20.0;
    const auto accepted = std::expected<void, scheduling_refusal>{};
    return every(within("plate_count", static_cast<double>(shop.job.plates.size()), 1.0, includes(request.wanted, print_role_chart) ? most_charted : double{plate_limit_count}),
        within("columns", proof.columns, 1.0, grid_longest_side),
        within("rows", proof.rows, 1.0, grid_longest_side),
        within("process.size", std::min(shop.job.process.size.x, shop.job.process.size.y), least_normal, greatest_finite),
        within("slack", proof.slack, 0.0, 1.0),
        within("motion.span", includes(request.held, print_role_motion) ? std::abs(double{proof.motion.span}) : 1.0, least_normal, greatest_finite))
        .and_then([&] { return printable(shop.job.plates, std::max(shop.job.process.size.x, shop.job.process.size.y)); })
        .and_then([&] { return includes(request.wanted, print_role_bits) ? exposable(proof.setter) : accepted; });
}

// --- [TABLES]

auto ink_table(Plan& plan, const Shop& shop) -> Resource {
    const auto content = plane(scheduling_format_rgba32_float, ink_table_width, shop.job.process.count);
    return plan.prepared(print_role_inks, content, [&](Plan& made) { return made.run({.function = "imaging_ink_table"}, as_role(print_role_inks, content), {.records = {solved_job(shop)}}); });
}

auto film_table(Plan& plan, const Shop& shop) -> Resource {
    const auto content = [&](std::uint32_t side) { return plane(scheduling_format_rgba32_float, side * side, side * shop.groups); };
    const auto work = static_cast<float>(shop.job.process.count * shop.job.process.count);
    return plan.prepared(print_role_films, content(separation_table_side), [&](Plan& made) {
        const auto inks = ink_table(made, shop);
        const auto solved = [&](this const auto& self, std::uint32_t side, Resource coarser) -> Resource {
            const auto finished = side >= separation_table_side;
            const auto table = made.run({.function = "imaging_separation_table", .grid = {side * side, side, 1U}, .cut = scheduling_axis_flags_all, .weight = work},
                finished ? as_role(print_role_films, content(side)) : content(side),
                {.resources = {inks, coarser}, .records = {solved_job(shop)}});
            return finished ? table : self((2U * side) - 1U, table);
        };
        return solved(separation_table_coarsest, Resource::none);
    });
}

auto screen_tile(Plan& plan, const Shop& shop, std::uint32_t index, Resource thresholds, Resource mark) -> void {
    constexpr std::uint32_t side = screen_tile_side;
    const auto tile = plane(scheduling_format_rgba32_float, side, side);
    const auto& screen = shop.job.plates[index].screen;
    const Record record{Print_screen{.lattice = screen.lattice, .mark = screen.mark, .sequence = screen.sequence, .grain = screen.grain}};
    const auto spread = [&](Resource ranks) {
        return std::ranges::fold_left(std::views::indices(2U), ranks, [&](Resource held, std::uint32_t upright) {
            return plan.run({.function = "imaging_grain_spread"}, tile, {.resources = {held}, .records = {record}, .constants = {constant(screen_constant_upright, upright != 0U)}});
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
    const auto content = plane(scheduling_format_r32_float, screen_tile_side, screen_tile_side * shop.job.process.count);
    return plan.prepared(print_role_thresholds, content, [&](Plan& made) {
        const auto thresholds = made.result(print_role_thresholds, content);
        const auto mark = made.supplied(print_role_mark, plane(scheduling_format_any, 1U, 1U));
        std::ranges::for_each(std::views::indices(shop.job.process.count), [&](std::uint32_t index) { screen_tile(made, shop, index, thresholds, mark); });
        return thresholds;
    });
}

// --- [WINDOWS]

auto view_of(const Shop& shop, const scheduling_request& request) -> Sheet_view {
    return {.center = shop.job.process.center, .texel = shop.job.process.texel_size, .columns = request.width, .rows = request.height};
}

auto surroundings(const Shop& shop, const Sheet_view& view) -> std::optional<Sheet_view> {
    constexpr float splined = 1.5491933F;
    constexpr float widest = 2048.0F;
    const float stray = splined * shop.job.process.stock.spread;
    const float reach = shop.job.moves();
    const float duplex = shop.job.sheet.paper.duplex;
    const bool read = stray > view.texel || shop.job.carries() > 0.0F || duplex > 0.0F;
    return read ? std::optional{shop.job.around(view, reach, std::max({view.texel, stray, reach / widest}), duplex > 0.0F)} : std::nullopt;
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
        auto rows = screen_stripes(shop.job.plates[index].screen, shop.job.process.size.x / static_cast<float>(proof.columns), static_cast<std::uint32_t>(index % 4U));
        rows.slack = proof.slack;
        rows.interval = proof.interval;
        return rows;
    };
    const float closest = std::ranges::fold_left(std::views::indices(shop.job.plates.size()) | std::views::filter([&](std::size_t index) { return follows(shop.job.plates[index]); }),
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
        plan.add({.function = "imaging_present_copy", .grid = {proof.columns, proof.rows, 1U}, .cut = scheduling_axis_flags_all},
            one_plane(plan, tone, 0U, tones, static_cast<std::uint32_t>(index / 4U) + 1U));
        return tone;
    };
    const auto solved = std::views::indices(static_cast<std::uint32_t>(screen_tile_fields)) | std::views::transform([&](std::uint32_t field) {
        const auto plate = std::ranges::find_if(shop.job.plates, [&](const Print_plate& other) { return follows(other) && other.screen.field == field; });
        const auto laid = [&] {
            const auto index = static_cast<std::size_t>(std::ranges::distance(shop.job.plates.begin(), plate));
            const auto rows = stated(index);
            const bool crowded = std::abs(rows.crowding.x) + std::abs(rows.crowding.y) > 0.0F;
            const auto first = std::to_underlying(print_role_rows) + (2U * field);
            const auto pairs = lasts ? std::optional{Stripe_pairs{.stripes = first, .waves = first + 1U}} : std::nullopt;
            const auto row = stripes(plan,
                rows,
                Stripe_grid::over(proof.columns, proof.rows, rows),
                directions,
                crowded ? toned(index) : Resource::none,
                {.outlines = outlines, .motion = motion, .field = proof.motion, .pairs = pairs});
            return Solved_stripes{.stripes = plan.delivered(first, row.stripes), .waves = plan.delivered(first + 1U, row.waves)};
        };
        return plate != shop.job.plates.end() ? laid() : Solved_stripes{};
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
    const auto channels = std::ranges::max(shop.job.plates | std::views::transform([](const Print_plate& plate) static { return plate.tones == plate_source_artwork ? plate.channel / 4U + 1U : 1U; }));
    const bool altered = shop.job.process.separation.trap > 0.0F || std::ranges::any_of(shop.job.plates, [](const Print_plate& plate) static { return std::abs(plate.growth) > 0.0F; });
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
    const auto raster = plane(scheduling_format_rgba16_float, dots(shop.job.process.size.x, head.marks.resolution.x), dots(shop.job.process.size.y, head.marks.resolution.y));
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

auto exposed(Plan& plan, const Shop& shop, const Exposing& from, const Sheet_view& view, Resource place, Plate_exposure exposure, bool finished) -> Resource {
    const auto content = stacked(scheduling_format_rgba16_float, view.columns, view.rows, shop.groups);
    const auto named = constant(plate_constant_exposure, exposure);
    const auto screened = [&] {
        return plan.run({.function = "imaging_plate_screens", .grid = {0U, 0U, shop.groups}},
            finished ? as_role(print_role_edges, content) : content,
            {.resources = with_rows({from.tones, from.thresholds, from.bends, place}, from.rows), .records = {shop.job.seen(view)}, .constants = {named}});
    };
    const auto marked = [&] {
        const auto edges = finished ? plan.result(print_role_edges, content) : plan.scratch(content);
        std::ranges::for_each(std::views::zip(std::views::iota(0U), from.dots), [&](const auto& row) {
            const auto& [group, raised] = row;
            auto arguments = one_plane(plan, edges, group + 1U, raised, 0U);
            arguments.push_back(plan.bound(arguments, place, scheduling_access_read));
            plan.add({.function = "imaging_raster_marks", .grid = {view.columns, view.rows, 1U}, .cut = scheduling_axis_flags_all},
                std::move(arguments),
                {.records = {Record{shop.proof.head.marks}, shop.job.seen(view), Record{group}}, .constants = {named}});
        });
        return edges;
    };
    return from.dots.empty() || (finished && plan.holds(print_role_edges)) ? screened() : marked();
}

auto pressed(Plan& plan, const Shop& shop, const Exposing& from, const Sheet_view& view, Resource place, bool finished) -> Resource {
    const auto& plates = shop.job.plates;
    const auto weight = static_cast<float>(plates.size());
    const auto& picture = shop.job.process.stock.tooth.picture;
    const bool plated = from.toner == Resource::none;
    const auto films = stacked(scheduling_format_rgba16_float, view.columns, view.rows, 2U * shop.groups);
    const auto laid_down = [&](Plate_exposure exposure, auto prints) {
        const bool own = finished && exposure == plate_exposure_own;
        return plated && std::ranges::any_of(plates, prints) ? exposed(plan, shop, from, view, place, exposure, own) : Resource::none;
    };
    const auto edges = laid_down(plate_exposure_own, [](const Print_plate&) static { return true; });
    const auto ghosts = laid_down(plate_exposure_ghost, [](const Print_plate& plate) static { return plate.press.ghost > 0.0F; });
    const auto tracks = laid_down(plate_exposure_track, [](const Print_plate& plate) static { return plate.press.feed.lift > 0.0F; });
    const auto impressions = plan.run({.function = "imaging_impressions", .grid = {0U, 0U, shop.groups}, .weight = weight},
        finished ? as_role(print_role_impressions, films) : films,
        {.resources = {edges, plated ? from.tones : Resource::none, finished || std::min(picture.x, picture.y) > 0.0F ? from.tooth : Resource::none, ghosts, tracks, place, from.toner},
            .records = {shop.job.seen(view)}});
    const auto refuses = [&](const Print_plate& plate) { return !(finished && plan.holds(print_role_impressions)) && plate.ink.refusal > 0.0F; };
    std::ranges::for_each(plates | std::views::filter(refuses) | std::views::take(1), [&](const Print_plate&) {
        plan.update({.function = "imaging_film_refusal", .grid = {view.columns, view.rows, 1U}, .cut = scheduling_axis_flags_all, .weight = weight}, impressions, {.records = {shop.job.seen(view)}});
    });
    return impressions;
}

auto expose_bits(Plan& plan, const Shop& shop, Plate_setter setter, const Exposing& from) -> void {
    setter.trim = std::min(setter.trim.x, setter.trim.y) > 0.0F ? setter.trim : shop.job.sheet.paper.size;
    const auto whole = plate_extent(setter);
    const auto left = whole.rows - std::min(setter.first_row, whole.rows);
    const auto rows = shop.proof.exposed_rows > 0U ? std::min(shop.proof.exposed_rows, left) : left;
    const auto columns = (whole.columns - std::min(setter.first_column, whole.columns) + 7U) / 8U;
    const auto labels = plan.supplied(print_role_labels, stacked(scheduling_format_any, 1U, 1U, shop.job.process.count));
    plan.output({.function = "imaging_plate_bits", .grid = {0U, 0U, shop.job.process.count}},
        as_role(print_role_bits, stacked(scheduling_format_r8_unorm, columns, rows, shop.job.process.count)),
        {.resources = with_rows({from.tones, from.thresholds, Resource::none, from.bends, labels}, from.rows), .records = {shop.job.plated(), Record{}, Record{setter}}});
}

auto chart_overprints(Plan& plan, const Shop& shop, Resource inks) -> void {
    const auto across = (shop.job.process.count + 1U) / 2U;
    plan.output({.function = "imaging_overprint_chart"},
        as_role(print_role_chart, plane(scheduling_format_rgba32_float, 1U << across, 1U << (shop.job.process.count - across))),
        {.resources = {inks}, .records = {shop.job.plated()}});
}

// --- [PRINT]

auto printed(const Shop& shop, const scheduling_request& request) -> Plan {
    const auto& proof = shop.proof;
    const auto& process = shop.job.process;
    Plan plan{request, print_role_sheet};
    const auto view = view_of(shop, request);
    const auto paths = rip_paths(plan, shop.job);
    const auto sheet = formed(plan, shop.job, view, paths, true);
    const auto inks = ink_table(plan, shop);
    film_table(plan, shop);
    const auto pictured = plane(scheduling_format_any, proof.columns, proof.rows);
    const auto tones = separated(plan, shop);
    const Exposing from{
        .tones = tones,
        .thresholds = threshold_tiles(plan, shop),
        .bends = plan.supplied(print_role_bends, pictured),
        .tooth = plan.supplied(print_role_tooth),
        .toner = plan.supplied(print_role_toner, pictured),
        .rows = rows_along_form(plan, shop, plan.supplied(print_role_picture, pictured), tones),
        .dots = dots_of_head(plan, shop, tones)
    };
    const auto impressions = pressed(plan, shop, from, view, shop.job.bends() ? sheet.place : Resource::none, true);
    const auto around = surroundings(shop, view);
    const Printed_films films{
        .impressions = impressions,
        .surroundings = around.transform([&](const Sheet_view& wider) { return pressed(plan, shop, from, wider, Resource::none, false); }).value_or(Resource::none),
        .around = around.value_or(view),
        .relief = plan.run({.function = "imaging_print_relief"}, as_role(print_role_relief, view.plane(scheduling_format_r32_float)), {.resources = {impressions}, .records = {shop.job.seen(view)}}),
        .inks = inks,
        .tooth = from.tooth,
        .lamp = plan.run(
            {.function = "imaging_lamp_table"}, plane(scheduling_format_rgba32_float, metal_spectral_bands, (2U * process.count) + 1U), {.records = {solved_job(shop), Record{}, Record{proof.lamp}}})
    };
    light_sheet(plan, shop.job, view, paths, sheet, films);
    std::ranges::for_each(borrowed(proof.setter, 1UZ), [&](const Plate_setter& setter) { expose_bits(plan, shop, setter, from); });
    chart_overprints(plan, shop, inks);
    return plan;
}

auto laid_bare(const Shop& shop, const scheduling_request& request) -> Plan {
    Plan plan{request, print_role_bare_sheet};
    formed(plan, shop.job, view_of(shop, request), rip_paths(plan, shop.job), true);
    return plan;
}

auto planned(const Print_proof& proof, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto shop = shop_of(proof, request);
    const auto bare = stays_bare(request);
    const auto accepted = std::expected<void, scheduling_refusal>{};
    return every(sized(request), within("process.texel_size", shop.job.process.texel_size, least_normal, greatest_finite))
        .and_then([&] { return handled(shop.job); })
        .and_then([&] { return bare ? accepted : carried(proof, request, shop); })
        .transform([&] { return bare ? laid_bare(shop, request) : printed(shop, request); });
}

}

// --- [INTERFACE]

extern "C" auto imaging_print_plan(const Print_proof* proof, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*proof, *request); }, storage, size, refusal);
}

}
