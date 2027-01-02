#include "proof.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/sorting.hxx"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/stripes.hxx"
#include "graphics/imaging/color/dither.h"
#include "graphics/imaging/color/dither.hxx"
#include "graphics/imaging/motion.hxx"
#include "graphics/imaging/records.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/folding.h"

#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "processes.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::constant;
using scheduling::each_row;
using scheduling::every;
using scheduling::everywhere;
using scheduling::greatest_finite;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::planes;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::role_mask;
using scheduling::sized;
using scheduling::standing_whole;
using scheduling::texels;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto inch = 0.0254F;
constexpr auto longest_side = static_cast<float>(shading_grid_longest_side);

// --- [TYPES] ---------------------------------------------------------------------------

struct Shop {
    imaging_print_proof proof;
    std::vector<imaging_print_plate> plates;
    std::vector<imaging_print_screen> alternatives;
    scheduling::Field_view fields;
    scheduling_constant marks;
    std::uint32_t groups;

    auto screens() const [[clang::lifetimebound]] { return std::views::concat(plates | std::views::transform(&imaging_print_plate::screen), alternatives); }

    auto job(imaging_print_process process, auto kept) const -> Record {
        process.count = proof.process.count;
        return Record{process, plates | std::views::transform(kept)};
    }

    auto inks() const -> Record { return Record{plates | std::views::transform(&imaging_print_plate::ink)}; }
};

struct Sheet_view {
    packed_float2 center;
    float texel;
    std::uint32_t columns;
    std::uint32_t rows;

    auto plane(scheduling_format format) const -> scheduling_resource { return scheduling::plane(format, columns, rows); }
};

struct Sheet_planes {
    Resource bare;
    Resource place;
    Resource stain;
};

struct Impression {
    Sheet_view view;
    Record job;
    Resource films;
};

struct Raised_dots {
    imaging_print_raster marks;
    std::array<Resource, (imaging_plate_limit_count + 3U) / 4U> planes{};
};

struct Exposing {
    Resource inks;
    Resource tones;
    Resource thresholds;
    Resource bends;
    Resource tooth;
    Resource toner;
    std::array<Resource, 1U + 4U * imaging_screen_tile_fields> rows;
    std::optional<Raised_dots> dots;
    float carrying;
    float stray;

    auto with_rows(auto... inputs) const { return std::views::concat(std::array{inputs...}, rows) | std::ranges::to<std::vector>(); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASURES]

auto tallest(const auto& items, auto measure) -> float { return std::ranges::fold_left(items | std::views::transform(measure), 0.0F, std::ranges::max); }

auto turned_up(const imaging_whole_sheet& sheet, const imaging_paper_curl& curl) -> float {
    const float along_x = curl.to.x - curl.from.x;
    const float along_y = curl.to.y - curl.from.y;
    const float across = std::copysign(0.5F * sheet.paper.size.x, along_y) - curl.from.x;
    const float down = std::copysign(0.5F * sheet.paper.size.y, -along_x) - curl.from.y;
    return std::max(((across * along_y) - (down * along_x)) / std::hypot(along_x, along_y), 0.0F);
}

auto highest(const Shop& shop) -> float {
    const auto& sheet = shop.proof.sheet;
    const auto& paper = sheet.paper;
    const auto& stock = shop.proof.process.stock;
    const float curled = tallest(borrowed(sheet.curls),
        [&](const imaging_paper_curl& curl) { return (std::max(curl.radius.x, curl.radius.y) * (1.0F - std::cos(curl.turn))) + (turned_up(sheet, curl) * std::sin(curl.turn)); });
    const float creased = tallest(borrowed(sheet.folds), [&](const shading_sheet_crease& fold) { return 0.5F * std::abs(fold.angle) * stock.relaxation; });
    const float lipped = tallest(borrowed(sheet.rips), [](const imaging_paper_rip& rip) static { return 2.0F * rip.lift; });
    const float fastened = tallest(borrowed(sheet.fasteners), &imaging_paper_fastener::thickness);
    const float crushed = paper.crushing.count > 0U ? paper.crushing.slope * paper.crushing.size : 0.0F;
    const float waved = 2.0F * std::ranges::fold_left(borrowed(sheet.waves) | std::views::transform(&imaging_paper_waves::height), 0.0F, std::plus{});
    const float marked = tallest(borrowed(sheet.marks), &imaging_paper_marks::height);
    const float inked = tallest(shop.plates, [](const imaging_print_plate& plate) static { return (plate.press.film * (1.0F - plate.press.absorbed)) + std::max(-plate.press.bite, 0.0F); });
    return curled + creased + lipped + fastened + crushed + waved + marked + inked + paper.plate_mark.depth + paper.burn.flake_lift + (stock.grade.weight / stock.grade.density);
}

auto shown_whole(const Shop& shop, const Sheet_view& view) -> bool {
    const auto holds = [&](float length, float center, std::uint32_t pixels) { return (0.5F * length) + std::abs(center) <= 0.5F * static_cast<float>(pixels + 1U) * view.texel; };
    return holds(shop.proof.sheet.paper.size.x, view.center.x, view.columns) && holds(shop.proof.sheet.paper.size.y, view.center.y, view.rows);
}

// --- [JOB]

auto mark_plates(const scheduling::Field_view& fields) -> std::expected<scheduling_constant, scheduling_refusal> {
    const auto records = fields.bytes.subspan(std::min(fields.bytes.size(), sizeof(fields.header)));
    const Steps<field_steps_limit> steps{records, fields.header.steps};
    const auto starts = steps.starts();
    const auto step = [&](std::uint32_t held, std::uint32_t index) {
        const auto bytes = steps[index];
        const auto row = loaded<field_step>(bytes);
        const auto added = [&](std::uint32_t plates, std::size_t item) {
            const auto follow = loaded<field_follower>(bytes.subspan(sizeof(row) + (row.own + item) * sizeof(field_follower)));
            const auto plate = follow.offset / sizeof(imaging_print_plate);
            const auto member = follow.offset % sizeof(imaging_print_plate) - offsetof(imaging_print_plate, screen.mark);
            const bool varies =
                member == offsetof(imaging_screen_mark, outline) || member == offsetof(imaging_screen_mark, turn) || member - offsetof(imaging_screen_mark, size) < sizeof(packed_float2);
            return varies && plate < imaging_plate_limit_count ? plates | (1U << plate) : plates;
        };
        return within("fields.followers", row.own + row.followers, 0U, (bytes.size() - sizeof(row)) / sizeof(field_follower), index + 1U).transform([&] {
            return std::ranges::fold_left(std::views::indices(std::size_t{row.followers}), held, added);
        });
    };
    return every(within("fields.steps", fields.header.steps, starts.size() - 1UZ, starts.size() - 1UZ), within("fields.bytes", starts.back(), records.size(), records.size()))
        .and_then([&] { return data::outcomes::fold(std::views::indices(fields.header.steps), 0U, step); })
        .transform([](std::uint32_t plates) static { return constant(imaging_plate_constant_marks, plates); });
}

auto shop_of(imaging_print_proof proof, const scheduling_request& request) -> std::expected<Shop, scheduling_refusal> {
    constexpr float wearing_sheets = 1000.0F;
    const auto after = [&](shading_random_seed seed) {
        seed.draw += proof.impression;
        return seed;
    };
    auto& process = proof.process;
    process.size = std::min(process.size.x, process.size.y) > 0.0F ? process.size : proof.sheet.paper.size;
    const float scale = includes(request.held, imaging_print_role_bends) ? 1.0F : -std::min(process.size.x, process.size.y);
    const auto ruled = [scale](imaging_print_screen screen) {
        screen.bend *= scale;
        screen.ruling = imaging_screen_ruling(screen);
        return screen;
    };
    const auto worn = [&](imaging_print_plate plate) {
        plate.press.wear *= static_cast<float>(proof.impression) / wearing_sheets;
        plate.screen = ruled(plate.screen);
        return plate;
    };
    auto plates = borrowed(proof.plates) | std::views::transform(worn) | std::ranges::to<std::vector>();
    auto alternatives = borrowed(proof.screens) | std::views::transform(ruled) | std::ranges::to<std::vector>();
    process.alternatives = static_cast<std::uint32_t>(alternatives.size());
    process.time = proof.time;
    process.paper = after(proof.sheet.paper.seed);
    process.registration = after(process.registration);
    process.press = after(process.press);
    process.count = static_cast<std::uint32_t>(plates.size());
    process.texel_size = process.texel_size > 0.0F ? process.texel_size : process.size.x / static_cast<float>(request.width);
    process.stock.flecks = includes(request.held, imaging_print_role_stock) ? imaging_paper_marks{} : process.stock.flecks;
    proof.sheet.paper.seed = process.paper;
    const auto fields = scheduling::fields_of(proof.fields);
    return mark_plates(fields).transform([&](scheduling_constant marks) {
        return Shop{.proof = proof, .plates = std::move(plates), .alternatives = std::move(alternatives), .fields = fields, .marks = marks, .groups = (process.count + 3U) / 4U};
    });
}

auto solved_job(const Shop& shop) -> Record {
    return shop.job({.separation = shop.proof.process.separation, .stock = shop.proof.process.stock}, [&](const imaging_print_plate& plate) {
        const auto& screen = plate.choice == 0U ? plate.screen : shop.alternatives[plate.choice - 1U];
        return imaging_print_plate{
            .ink = plate.ink,
            .screen = {.ruling = screen.ruling},
            .press = {.film = plate.press.film, .depth = plate.press.depth, .land = plate.press.land, .spread = plate.press.spread},
            .run = plate.run,
            .tones = plate.tones,
            .shared = plate.shared,
            .neutral = plate.neutral,
            .curve = plate.curve
        };
    });
}

auto seen(const Shop& shop, const Sheet_view& view) -> imaging_print_process {
    auto shown = shop.proof.process;
    shown.center = view.center;
    shown.texel_size = view.texel;
    return shown;
}

auto listed(const Shop& shop) -> Record {
    const auto& sheet = shop.proof.sheet;
    const auto record = [&](const auto&... rows) { return Record{imaging_whole_sheet{sheet.paper, {nullptr, static_cast<std::uint32_t>(rows.size()), 0U}...}, rows...}; };
    return record(borrowed(sheet.folds), borrowed(sheet.curls), borrowed(sheet.rips), borrowed(sheet.points), borrowed(sheet.fasteners), borrowed(sheet.waves), borrowed(sheet.marks));
}

auto bends(const Shop& shop) -> bool { return !borrowed(shop.proof.sheet.folds).empty() || !borrowed(shop.proof.sheet.curls).empty(); }

auto strays(const Shop& shop) -> float {
    constexpr float deviations = 5.3F;
    const float farthest = 0.5F * std::hypot(shop.proof.sheet.paper.size.x, shop.proof.sheet.paper.size.y);
    const auto far = [](const packed_float2& way) static { return std::hypot(way.x, way.y); };
    return tallest(shop.plates, [&](const imaging_print_plate& plate) {
        const auto& press = plate.press;
        const float turned = std::abs(plate.turn) + (deviations * press.skew) + std::abs(plate.stretch);
        const float again = std::max(press.ghost > 0.0F ? far(press.ghost_offset) : 0.0F, press.feed.lift > 0.0F ? press.feed.circumference : 0.0F);
        const float shift = far(plate.offset) + (std::hypot(deviations, deviations) * press.misregistration);
        return (shift + (turned * farthest) + far(press.slur) + again) / (1.0F + plate.stretch);
    });
}

auto plate_reach(const Shop& shop, const Sheet_view& view, float stray) -> float {
    const float reach = tallest(shop.plates, [](const imaging_print_plate& plate) static { return plate.press.reach(); });
    const float support = tallest(shop.screens(), [&](const imaging_print_screen& screen) {
        constexpr float deviations = 2.5F;
        const auto& drops = screen.drops;
        const float thrown = drops.size > 0.0F ? (0.5F * drops.size * std::exp(deviations * drops.size_spread) * (1.0F + (deviations * drops.roughness))) + view.texel : 0.0F;
        return std::max({screen.tool, thrown, screen.ruling == 0.0F ? reach : 0.0F}) + (0.5F * screen.mesh.pitch);
    });
    return ((stray + support) / shop.proof.process.texel_size) + 1.0F;
}

auto windowed(const Shop& shop, const Sheet_view& view, float reach, float texel, bool turned = false) -> Sheet_view {
    struct Span {
        float middle;
        std::uint32_t texels;
    };

    constexpr float support = 2.0F;
    const auto& paper = shop.proof.sheet.paper;
    const auto along = [&](float length, float center, std::uint32_t pixels, bool both) {
        const float half = (0.5F * static_cast<float>(pixels) * view.texel) + reach;
        const float edge = 0.5F * length;
        const float last = both ? std::abs(center) : center;
        const float low = std::floor(std::clamp((both ? -last : center) - half, -edge, edge) / texel) - support;
        const float count = std::min(std::ceil(std::clamp(last + half, -edge, edge) / texel) + support - low, static_cast<float>(shading_grid_longest_side));
        return Span{.middle = (low + (0.5F * count)) * texel, .texels = static_cast<std::uint32_t>(count)};
    };
    const auto across = along(paper.size.x, view.center.x, view.columns, turned);
    const auto down = along(paper.size.y, view.center.y, view.rows, false);
    return {.center = {across.middle, down.middle}, .texel = texel, .columns = across.texels, .rows = down.texels};
}

// --- [REFUSALS]

auto handled(const Shop& shop) -> std::expected<void, scheduling_refusal> {
    const auto& [paper, folds, curls, rips, points, fasteners, waves, marks] = shop.proof.sheet;
    const auto& plate = paper.plate_mark;
    const auto& rubbing = paper.rubbing;
    const auto bent = [](const imaging_paper_curl& curl, std::uint32_t row) static {
        return within("sheet.curls.to", std::hypot(curl.to.x - curl.from.x, curl.to.y - curl.from.y), least_normal, greatest_finite, row);
    };
    const auto raised = [](const imaging_paper_waves& wave, std::uint32_t row) static {
        return within("sheet.waves.width", wave.width, wave.height > 0.0F ? least_normal : 0.0, greatest_finite, row);
    };
    const auto drawn = [&] {
        return each_row(borrowed(rips), [&](const auto& rip, std::uint32_t row) {
            return every(within("sheet.rips.count", rip.count, 2.0, double{imaging_paper_limit_rip_points}, row),
                within("sheet.rips.first", rip.first, 0.0, static_cast<double>(borrowed(points).size()) - rip.count, row),
                within("sheet.rips.straying", rip.straying, least_normal, greatest_finite, row));
        });
    };
    return every(within("sheet.folds", borrowed(folds).size(), 0.0, double{imaging_paper_limit_folds}),
        within("sheet.curls", borrowed(curls).size(), 0.0, double{imaging_paper_limit_curls}),
        within("sheet.rips", borrowed(rips).size(), 0.0, double{imaging_paper_limit_rips}),
        within("sheet.fasteners", borrowed(fasteners).size(), 0.0, double{imaging_paper_limit_fasteners}),
        within("sheet.waves", borrowed(waves).size(), 0.0, double{imaging_paper_limit_waves}),
        within("sheet.marks", borrowed(marks).size(), 0.0, double{imaging_paper_limit_marks}),
        within("sheet.paper.size", std::min(paper.size.x, paper.size.y), least_normal, greatest_finite),
        within("sheet.paper.plate_mark.bevel", plate.bevel, plate.size.x > 0.0F && plate.depth > 0.0F ? least_normal : 0.0, greatest_finite),
        within("sheet.paper.rubbing.swing", rubbing.swing, rubbing.pitch > 0.0F ? least_normal : 0.0, greatest_finite),
        within("process.stock.grade.density", shop.proof.process.stock.grade.density, least_normal, greatest_finite),
        within("process.stock.fiber", shop.proof.process.stock.fiber, least_normal, greatest_finite))
        .and_then([&] { return every(each_row(borrowed(curls), bent), each_row(borrowed(waves), raised), drawn()); });
}

auto tiled(const imaging_print_screen& screen) -> bool { return screen.ruling > 0.0F && !(screen.drops.size > 0.0F); }

auto follows_form(const imaging_print_screen& screen) -> bool { return screen.layout == imaging_screen_layout_form && screen.ruling > 0.0F; }

auto printable(const Shop& shop, float side) -> std::expected<void, scheduling_refusal> {
    const auto drawn = each_row(shop.screens(), [side](const imaging_print_screen& screen, std::uint32_t row) {
        return within("plates.screen.lattice.columns", screen.lattice.columns, tiled(screen) ? 1.0 : 0.0, double{imaging_screen_tile_side}, row)
            .and_then([&] {
                const auto rows = imaging_screen_stripes(screen, 1.0F, 0U);
                const float solved = side / rows.spacing * imaging_stripes_texels(imaging_stripes_crowded(rows));
                return within("plates.screen.ruling", screen.ruling, 0.0, follows_form(screen) ? double{screen.ruling * longest_side / solved} : greatest_finite, row);
            })
            .and_then([&] { return within("plates.screen.grain.rounds", screen.grain.rounds, screen.grain.dot > 0.0F ? 1.0 : 0.0, 32.0, row); });
    });
    return drawn.and_then([&] {
        return each_row(shop.plates, [&](const imaging_print_plate& plate, std::uint32_t row) {
            return every(within("plates.channel", plate.channel, 0.0, double{imaging_plate_limit_count - 1U}, row), within("plates.choice", plate.choice, 0.0, shop.proof.process.alternatives, row));
        });
    });
}

auto exposable(std::optional<const imaging_plate_setter&> setter) -> std::expected<void, scheduling_refusal> {
    return !setter ? within("setter", 0.0, 1.0, 1.0) : within("setter.resolution", setter->resolution, least_normal, greatest_finite).and_then([&] {
        return within("setter.first_column", setter->first_column % std::numeric_limits<std::uint8_t>::digits, 0.0, 0.0);
    });
}

auto stays_bare(const scheduling_request& request) -> bool {
    constexpr auto bare = role_mask(imaging_print_role_bare_sheet, imaging_print_role_place, imaging_print_role_stain);
    return request.wanted != 0U && (request.wanted & ~bare) == 0U;
}

auto carried(const Shop& shop, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& proof = shop.proof;
    constexpr double most_charted = 20.0;
    const auto accepted = std::expected<void, scheduling_refusal>{};
    return every(shop.fields.fits(imaging_print_role_followed),
        within("screens", shop.screens().size(), 1.0, double{imaging_screen_tile_limit}),
        within("plate_count", shop.plates.size(), 1.0, includes(request.wanted, imaging_print_role_chart) ? most_charted : double{imaging_plate_limit_count}),
        within("columns", proof.columns, 1.0, shading_grid_longest_side),
        within("rows", proof.rows, 1.0, shading_grid_longest_side),
        within("process.size", std::min(shop.proof.process.size.x, shop.proof.process.size.y), least_normal, greatest_finite),
        within_limits(proof, proof.slack),
        motion_span(proof.motion, includes(request.held, imaging_print_role_motion)))
        .and_then([&] {
            const auto& head = proof.head;
            return head.marks.resolution.x > 0.0F
                       ? every(within("head.marks.resolution.y", head.marks.resolution.y, least_normal, greatest_finite), within_limits(proof, head.marks, head.errors, head.sizes)).and_then([&] {
                             return passes_on(head.errors);
                         })
                       : accepted;
        })
        .and_then([&] { return printable(shop, std::max(shop.proof.process.size.x, shop.proof.process.size.y)); })
        .and_then([&] { return includes(request.wanted, imaging_print_role_bits) ? exposable(borrowed(proof.setter)) : accepted; });
}

// --- [TABLES]

auto ink_table(Plan& plan, const Shop& shop) -> Resource {
    const auto content = standing_whole(plane(scheduling_format_rgba32_float, imaging_ink_table_width, shop.proof.process.count));
    return plan.prepared(imaging_print_role_inks, content, [&](Plan& made) {
        const auto films = shop.plates | std::views::transform(&imaging_print_plate::press) | std::views::transform(&imaging_print_press::film);
        return made.run({.function = "imaging_ink_table", .grid = {1U, shop.proof.process.count, 1U}, .cut = scheduling_axis_flags_y},
            as_role(imaging_print_role_inks, content),
            {.records = {shop.inks(), Record{films}}});
    });
}

auto film_table(Plan& plan, const Shop& shop, Resource inks = Resource::none) -> Resource {
    const auto content = [&](std::uint32_t side) { return standing_whole(plane(scheduling_format_rgba32_float, side * side, side * shop.groups)); };
    const auto work = static_cast<float>(shop.proof.process.count * shop.proof.process.count);
    return plan.prepared(imaging_print_role_films, content(imaging_separation_table_side), [&](Plan& made) {
        const auto colors = &made == &plan && inks != Resource::none ? inks : ink_table(made, shop);
        const auto job = solved_job(shop);
        const auto solved = [&](this const auto& self, std::uint32_t side, Resource coarser) -> Resource {
            const auto finished = side >= imaging_separation_table_side;
            const auto table = made.run({.function = "imaging_separation_table", .grid = {side * side, side, 1U}, .cut = scheduling_axis_flags_all, .weight = work},
                finished ? as_role(imaging_print_role_films, content(side)) : content(side),
                {.resources = {colors, coarser}, .records = {job}});
            return finished ? table : self((2U * side) - 1U, table);
        };
        return solved(imaging_separation_table_coarsest, Resource::none);
    });
}

auto screen_tile(Plan& plan, const imaging_print_screen& screen, std::uint32_t index, Resource thresholds, Resource mark) -> void {
    constexpr std::uint32_t side = imaging_screen_tile_side;
    const auto tile = standing_whole(plane(scheduling_format_rgba32_float, side, side));
    const Record record{imaging_print_screen{.lattice = screen.lattice, .mark = screen.mark, .sequence = screen.sequence, .grain = screen.grain}};
    const auto spread = [&](Resource ranks) {
        return std::ranges::fold_left(std::views::indices(2U), ranks, [&](Resource held, std::uint32_t upright) {
            return plan.run({.function = "imaging_grain_spread"}, tile, {.resources = {held}, .records = {record}, .constants = {constant(imaging_screen_constant_upright, upright != 0U)}});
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
    const auto filled = [&](const char* function, std::uint32_t columns, std::uint32_t first, std::vector<Resource> read) {
        plan.update({.function = function, .grid = {columns, side, 1U}, .origin = {first, side * index, 0U}, .cut = scheduling_axis_flags_all}, thresholds, {.resources = std::move(read)});
    };
    filled("imaging_screen_thresholds", side, 0U, {order, rows});
    filled("imaging_screen_starts", imaging_screen_tile_width - side, side, {rows});
}

auto threshold_tiles(Plan& plan, const Shop& shop) -> Resource {
    const auto screens = shop.screens();
    const auto count = static_cast<std::uint32_t>(screens.size());
    const auto content = standing_whole(plane(scheduling_format_r32_float, imaging_screen_tile_width, imaging_screen_tile_side * count));
    return plan.prepared(imaging_print_role_thresholds, content, [&](Plan& made) {
        const auto thresholds = made.result(imaging_print_role_thresholds, content);
        const auto mark = made.supplied(imaging_print_role_mark, standing_whole(plane(scheduling_format_any, 1U, 1U)));
        const auto screened = [&](std::uint32_t index) { return index == 0U || tiled(screens[index]); };
        std::ranges::for_each(std::views::indices(count) | std::views::filter(screened), [&](std::uint32_t index) { screen_tile(made, screens[index], index, thresholds, mark); });
        return thresholds;
    });
}

// --- [WINDOWS]

auto view_of(const Shop& shop, const scheduling_request& request) -> Sheet_view {
    return {.center = shop.proof.process.center, .texel = shop.proof.process.texel_size, .columns = request.width, .rows = request.height};
}

auto surroundings(const Shop& shop, const Sheet_view& view, float carrying) -> std::optional<Sheet_view> {
    constexpr float splined = 1.5491933F;
    constexpr float widest = 2048.0F;
    const float stray = splined * shop.proof.process.stock.spread;
    const auto& sheet = shop.proof.sheet;
    const bool duplex = sheet.paper.duplex > 0.0F;
    const auto around = [&] {
        const float reach = (2.0F * tallest(borrowed(sheet.curls), [&](const imaging_paper_curl& curl) { return turned_up(sheet, curl); })) + carrying;
        return windowed(shop, view, reach, std::max({view.texel, stray, reach / widest}), duplex);
    };
    return stray > view.texel || carrying > 0.0F || duplex ? std::optional{around()} : std::nullopt;
}

// --- [PLATES]

auto rows_along_form(Plan& plan, const Shop& shop, Resource picture, Resource tones) {
    const auto& proof = shop.proof;
    const float texel = proof.process.size.x / static_cast<float>(proof.columns);
    const auto screens = shop.screens();
    auto forms = std::views::indices(std::ranges::ssize(screens)) | std::views::filter([&](std::ptrdiff_t index) { return follows_form(screens[index]); });
    const auto spacing = [&](std::ptrdiff_t index) { return imaging_screen_stripes(screens[index], texel, 0U).spacing; };
    const auto closest = std::ranges::min_element(forms, {}, spacing);
    const auto smoothing = closest != forms.end() ? 0.5F * spacing(*closest) / static_cast<float>(std::min(proof.columns, proof.rows)) : 0.0F;
    const auto stated = [&](std::ptrdiff_t index, std::uint32_t channel) {
        auto rows = imaging_screen_stripes(screens[index], texel, channel % 4U);
        rows.course.smoothing = smoothing;
        rows.course.slack = proof.slack;
        rows.course.interval = proof.interval;
        rows.course.motion = proof.motion;
        return rows;
    };
    const auto lead = closest != forms.end() ? led(plan, stated(*closest, 0U), imaging_print_role_strokes, picture, proof.columns, proof.rows) : Rows_lead{};
    const bool lasts = proof.slack > 0.0F && proof.interval > 0.0F;
    const auto solve = [&](const imaging_stripes& rows, const std::optional<Stripe_pairs>& pairs, std::uint32_t tone_plane = 0U) {
        return stripes(plan, rows, Stripe_grid::over(proof.columns, proof.rows, rows), lead, tone_plane > 0U ? tones : Resource::none, pairs, tone_plane);
    };
    const auto leader = [&](std::ptrdiff_t index) -> std::uint32_t {
        const auto other = index - std::ranges::ssize(shop.plates);
        const auto chosen = other < 0 ? shop.plates.begin() + index : std::ranges::find(shop.plates, other + 1, &imaging_print_plate::choice);
        return chosen == shop.plates.end() ? 0U : static_cast<std::uint32_t>(chosen - shop.plates.begin());
    };
    const auto guided = [&](std::uint32_t field) {
        const auto first = std::to_underlying(imaging_print_role_rows) + 2U * field;
        const auto matching = [&](std::ptrdiff_t index) { return screens[index].field == field; };
        const auto plate = std::ranges::find_if(forms, matching);
        const auto wave = std::ranges::find_if(plate, forms.end(), [&](std::ptrdiff_t index) { return matching(index) && screens[index].wave.amplitude > 0.0F; });
        const auto ruled = [&] {
            const auto channel = leader(*plate);
            const auto rows = stated(*plate, channel);
            const bool crowded = rows.crowding.x != 0.0F || rows.crowding.y != 0.0F;
            const auto pairs = lasts ? std::optional{Stripe_pairs{.first = first, .stripes = first, .waves = first + 1U}} : std::nullopt;
            const auto row = solve(rows, pairs, crowded ? channel / 4U + 1U : 0U);
            return Solved_stripes{.stripes = plan.delivered(first, row.stripes), .waves = plan.delivered(first + 1U, row.waves)};
        };
        const auto swung = [&] {
            const auto& screen = screens[*wave];
            auto rows = stated(*wave, 0U);
            rows.angle += screen.run != 0 || screen.rise != 0 ? std::atan2(static_cast<float>(screen.rise), static_cast<float>(screen.run)) : 0.0F;
            rows.pitch = screen.wave.length * static_cast<float>(proof.columns) / (proof.process.size.x * rows.spacing);
            rows.stagger = 0.0F;
            rows.crowding = {};
            const Stripe_pairs pairs{.first = 2U * field, .stripes = imaging_print_role_swells, .waves = imaging_print_role_swells};
            return solve(rows, lasts && !plan.holds(first) ? std::optional{pairs} : std::nullopt);
        };
        const auto rows = plate != forms.end() ? ruled() : Solved_stripes{};
        const auto swells = wave != forms.end() ? swung() : Solved_stripes{};
        return std::array{rows.stripes, rows.waves, swells.stripes, swells.waves};
    };
    decltype(Exposing::rows) reads{plan.supplied(imaging_print_role_mark, standing_whole(plane(scheduling_format_any, 1U, 1U)))};
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(imaging_screen_tile_fields)), [&](std::uint32_t field) {
        const auto guides = guided(field);
        std::ranges::copy(guides, std::span{reads}.subspan(1U + field * guides.size()).begin());
    });
    return reads;
}

auto separated(Plan& plan, const Shop& shop, Resource inks) -> Resource {
    const auto& proof = shop.proof;
    const auto content = planes(scheduling_format_rgba16_float, proof.columns, proof.rows, shop.groups);
    const auto films = plan.wants(imaging_print_role_films) ? film_table(plan, shop, inks) : Resource::none;
    return plan.prepared(imaging_print_role_separations, content, [&](Plan& made) {
        const auto over_planes = [&](const char* function) { return scheduling_pass{.function = function, .grid = {0U, 0U, shop.groups}}; };
        const auto channels =
            std::ranges::max(shop.plates | std::views::transform([](const imaging_print_plate& plate) static { return plate.tones == imaging_plate_source_artwork ? plate.channel / 4U + 1U : 1U; }));
        const float radius = std::max(proof.process.separation.trap, tallest(shop.plates, [](const imaging_print_plate& plate) static { return std::abs(plate.growth); }));
        const auto margin = [radius](std::uint32_t pixels, float size) { return texels((radius * static_cast<float>(pixels) / size) + 1.0F); };
        const Reach trap{.across = margin(proof.columns, proof.process.size.x), .down = margin(proof.rows, proof.process.size.y)};
        const auto finished = as_role(imaging_print_role_separations, content);
        const auto picture = made.supplied(imaging_print_role_picture, plane(scheduling_format_any, proof.columns, proof.rows));
        const auto artwork = made.supplied(imaging_print_role_artwork, planes(scheduling_format_any, proof.columns, proof.rows, channels));
        const auto table = &made == &plan && films != Resource::none ? films : film_table(made, shop);
        const auto job = shop.job({.size = proof.process.size, .separation = {.trap = proof.process.separation.trap}}, [](const imaging_print_plate& plate) static {
            return imaging_print_plate{.tones = plate.tones, .channel = plate.channel, .curve = plate.curve, .tints = plate.tints, .growth = plate.growth};
        });
        const auto tones = made.run(over_planes("imaging_plate_separations"), radius > 0.0F ? content : finished, {.resources = {picture, table, artwork}, .records = {job}, .reach = {Reach{}}});
        return radius > 0.0F ? made.run(over_planes("imaging_plate_traps"), finished, {.resources = {tones, &made == &plan ? inks : ink_table(made, shop)}, .records = {job}, .reach = {trap}}) : tones;
    });
}

auto dots_of_head(Plan& plan, const Shop& shop, const Sheet_view& view, Resource tones, float stray) -> std::optional<Raised_dots> {
    struct Part {
        std::uint32_t first;
        std::uint32_t count;
        float ratio;
    };

    const auto& process = shop.proof.process;
    const auto& head = shop.proof.head;
    const auto raised = [&] {
        const auto passed = diffusion_reach(head.errors);
        const auto part = [&](float resolution, float size, float middle, std::uint32_t shown, std::uint32_t beside, std::uint32_t pixels) {
            const float dots = resolution / inch;
            const float whole = std::max(std::ceil(size * dots), 1.0F);
            const float half = bends(shop) ? std::numeric_limits<float>::infinity() : (0.5F * static_cast<float>(shown) * view.texel) + stray;
            const auto padding = static_cast<float>((2U * beside) + imaging_print_limit_reach + imaging_print_limit_footprint);
            const float first = std::clamp(std::floor((middle + (0.5F * size) - half) * dots) - padding, 0.0F, whole - 1.0F);
            const float last = std::clamp(std::ceil((middle + (0.5F * size) + half) * dots) + padding, first + 1.0F, whole);
            return Part{.first = static_cast<std::uint32_t>(first), .count = static_cast<std::uint32_t>(last - first), .ratio = static_cast<float>(pixels) / whole};
        };
        const auto across = part(head.marks.resolution.x, process.size.x, view.center.x - process.place.x, view.columns, passed[0], shop.proof.columns);
        const auto down = part(head.marks.resolution.y, process.size.y, view.center.y - process.place.y, view.rows, passed[1], shop.proof.rows);
        const auto raster = plane(scheduling_format_rgba8_unorm, across.count, down.count);
        Raised_dots dots{.marks = head.marks};
        dots.marks.origin = {.x = across.first, .y = down.first};
        std::ranges::for_each(std::views::indices(shop.groups), [&](std::uint32_t group) {
            const auto dotted = plan.scratch(raster);
            imaging_dither dither{};
            dither.rounding.max_code = static_cast<float>(head.sizes);
            dither.rounding.amount = 1.0F;
            dither.rounding.dither.origin = dots.marks.origin;
            dither.errors = head.errors;
            dither.errors.seed += group;
            diffuse(plan, dither, {.scene = tones, .plane = group + 1U, .ratio = {across.ratio, down.ratio}}, dotted, raster);
            dots.planes[group] = dotted;
        });
        return dots;
    };
    return head.marks.resolution.x > 0.0F ? std::optional{raised()} : std::nullopt;
}

auto exposed(Plan& plan, const Shop& shop, const Exposing& from, const Sheet_view& view, const Record& job, Resource place, imaging_plate_exposure exposure, bool finished, const auto& near)
    -> Resource {
    const auto content = planes(scheduling_format_rgba16_float, view.columns, view.rows, shop.groups);
    const auto named = constant(imaging_plate_constant_exposure, exposure);
    const auto screened = [&] {
        const bool distant = shop.marks.value != 0U && (shop.fields.header.pictures > 0U || from.bends != Resource::none);
        const auto local = [&] { return std::views::concat(std::array{near(), Reach{}, near(1.0F), Reach{}}, std::views::repeat(everywhere, from.rows.size())) | std::ranges::to<std::vector>(); };
        return plan.run({.function = "imaging_plate_screens", .grid = {0U, 0U, shop.groups}},
            finished ? as_role(imaging_print_role_edges, content) : content,
            shop.fields.reads(plan,
                imaging_print_role_followed,
                {.resources = from.with_rows(from.tones, from.thresholds, from.bends, place), .records = {job}, .constants = {named, shop.marks}, .reach = distant ? std::vector<Reach>{} : local()}));
    };
    const auto marked = [&] {
        const auto edges = finished ? plan.result(imaging_print_role_edges, content) : plan.scratch(content);
        const auto& [marks, rasters] = *from.dots;
        scheduling::Reads reads{.records = {Record{marks}, job, Record{}}, .constants = {named}};
        std::ranges::for_each(std::views::indices(shop.groups), [&](std::uint32_t group) {
            const std::array inputs{rasters[group], place};
            reads.records.back() = Record{group};
            std::vector<scheduling_argument> arguments;
            arguments.reserve(1UZ + inputs.size() + reads.records.size());
            arguments.emplace_back(plan.binding(edges, scheduling_access_written)).plane = group + 1U;
            std::ranges::for_each(inputs, [&](Resource input) { arguments.push_back(plan.bound(arguments, input)); });
            plan.add(Plan::spread_over({.function = "imaging_raster_marks"}, content), std::move(arguments), reads);
        });
        return edges;
    };
    return !from.dots || (finished && plan.holds(imaging_print_role_edges)) ? screened() : marked();
}

auto pressed(Plan& plan, const Shop& shop, const Exposing& from, const Sheet_view& view, std::optional<const Sheet_planes&> form = {}) -> Impression {
    const auto& plates = shop.plates;
    const auto weight = static_cast<float>(plates.size());
    const auto& picture = shop.proof.process.stock.tooth.picture;
    const bool uses_plates = from.toner == Resource::none;
    auto films = planes(scheduling_format_rgba16_float, view.columns, view.rows, 2U * shop.groups);
    films.step = static_cast<std::uint32_t>(texels(view.texel / shop.proof.process.texel_size));
    const auto footprint = [&](std::uint32_t pixels, float size) { return texels((view.texel * static_cast<float>(pixels) / size) + 1.0F); };
    const Reach toner{.across = footprint(shop.proof.columns, shop.proof.process.size.x), .down = footprint(shop.proof.rows, shop.proof.process.size.y)};
    const bool bent = bends(shop);
    const auto place = bent && form ? form->place : Resource::none;
    Record job{seen(shop, view), shop.plates, shop.alternatives};
    const float radius = bent ? 0.0F : plate_reach(shop, view, from.stray);
    const auto near = [bent, radius](float extra = 0.0F) { return bent ? everywhere : scheduling::around(texels(radius + extra)); };
    const auto laid_down = [&](imaging_plate_exposure exposure, bool active) {
        const bool own = form && exposure == imaging_plate_exposure_own;
        return active ? exposed(plan, shop, from, view, job, place, exposure, own, near) : Resource::none;
    };
    const auto presses = plates | std::views::transform(&imaging_print_plate::press);
    const auto edges = laid_down(imaging_plate_exposure_own, uses_plates);
    const auto ghosts = laid_down(imaging_plate_exposure_ghost, uses_plates && std::ranges::any_of(presses, [](const imaging_print_press& press) static { return press.ghost > 0.0F; }));
    const auto tracks = laid_down(imaging_plate_exposure_track, uses_plates && std::ranges::any_of(presses, [](const imaging_print_press& press) static { return press.feed.lift > 0.0F; }));
    const float brush = tallest(presses, &imaging_print_press::brush);
    const bool pooled = form && std::ranges::any_of(presses, [](const imaging_print_press& press) static { return press.wash.head > 0.0F; });
    const auto impressions = plan.run({.function = "imaging_impressions", .grid = {0U, 0U, shop.groups}, .weight = weight},
        form ? as_role(imaging_print_role_impressions, films) : films,
        shop.fields.reads(plan,
            imaging_print_role_followed,
            {.resources =
                    {edges,
                        uses_plates ? from.tones : Resource::none,
                        form || std::min(picture.x, picture.y) > 0.0F ? from.tooth : Resource::none,
                        ghosts,
                        tracks,
                        place,
                        from.toner,
                        pooled ? form->bare : Resource::none},
                .records = {job},
                .reach = {Reach{}, near(brush / shop.proof.process.texel_size), scheduling::around(1U), Reach{}, Reach{}, Reach{}, bent ? everywhere : toner}}));
    return {.view = view, .job = std::move(job), .films = impressions};
}

auto expose_bits(Plan& plan, const Shop& shop, const Exposing& from, const Record& job) -> void {
    const auto& requested = *shop.proof.setter;
    auto setter = requested;
    setter.trim = std::min(requested.trim.x, requested.trim.y) > 0.0F ? requested.trim : shop.proof.sheet.paper.size;
    const auto whole = imaging_plate_setter_extent(setter);
    const auto left = whole.rows - std::min(setter.first_row, whole.rows);
    const auto rows = shop.proof.exposed_rows > 0U ? std::min(shop.proof.exposed_rows, left) : left;
    const auto dots = whole.columns - std::min(setter.first_column, whole.columns);
    const auto columns = dots / std::numeric_limits<std::uint8_t>::digits + static_cast<std::uint32_t>(dots % std::numeric_limits<std::uint8_t>::digits != 0U);
    const auto labels = plan.supplied(imaging_print_role_labels, standing_whole(planes(scheduling_format_any, 1U, 1U, shop.proof.process.count)));
    plan.output({.function = "imaging_plate_bits", .grid = {0U, 0U, shop.proof.process.count}},
        as_role(imaging_print_role_bits, planes(scheduling_format_r8_unorm, columns, rows, shop.proof.process.count)),
        shop.fields.reads(
            plan, imaging_print_role_followed, {.resources = from.with_rows(from.tones, from.thresholds, Resource::none, from.bends, labels), .records = {job}, .constants = {shop.marks}}, setter));
}

auto chart_overprints(Plan& plan, const Shop& shop, const Exposing& from, const Record& job) -> void {
    const auto across = (shop.proof.process.count + 1U) / 2U;
    plan.output({.function = "imaging_overprint_chart"},
        as_role(imaging_print_role_chart, plane(scheduling_format_rgba32_float, 1U << across, 1U << (shop.proof.process.count - across))),
        {.resources = {from.inks}, .records = {job}});
}

// --- [SHEET]

auto rip_paths(Plan& plan, const Shop& shop) -> Resource {
    const auto ripped = static_cast<std::uint32_t>(borrowed(shop.proof.sheet.rips).size());
    return ripped > 0U ? plan.run({.function = "imaging_rip_paths", .grid = {1U, ripped, 1U}, .cut = scheduling_axis_flags_y},
                             standing_whole(plane(scheduling_format_rgba32_float, imaging_rip_table_width, ripped)),
                             {.records = {Record{shop.proof.process.stock}, listed(shop)}})
                       : Resource::none;
}

auto form_sheet(const Shop& shop, const Sheet_view& view, Resource paths, bool finished, auto emit) {
    const auto kept = [&](std::uint32_t role, scheduling_format format) { return finished ? as_role(role, view.plane(format)) : scheduling_resource{}; };
    const std::array targets{
        finished ? kept(imaging_print_role_bare_sheet, scheduling_format_rgba32_float) : view.plane(scheduling_format_rgba16_float),
        kept(imaging_print_role_place, scheduling_format_rgba32_float),
        kept(imaging_print_role_stain, scheduling_format_rgba16_float)
    };
    return std::invoke(emit, scheduling_pass{.function = "imaging_sheet_form"}, targets, scheduling::Reads{.resources = {paths}, .records = {Record{seen(shop, view)}, listed(shop)}});
}

auto formed(Plan& plan, const Shop& shop, const Sheet_view& view, Resource paths, bool finished) -> Sheet_planes {
    const auto made = form_sheet(shop, view, paths, finished, [&](const auto&... inputs) { return plan.run(inputs...); });
    return {.bare = made[0], .place = made[1], .stain = made[2]};
}

auto surfaced(Plan& plan, const Shop& shop, const Exposing& from, const Sheet_planes& form, const Impression& main, const std::optional<Impression>& wider) -> std::vector<Resource> {
    const auto& [view, job, impressions] = main;
    const auto& around = wider ? wider->view : view;
    const auto count = shop.proof.process.count;
    const auto relief =
        plan.run({.function = "imaging_print_relief"}, as_role(imaging_print_role_relief, view.plane(scheduling_format_r32_float)), {.resources = {impressions}, .records = {job}, .reach = {Reach{}}});
    const auto lamp = plan.run({.function = "imaging_lamp_table", .grid = {shading_spectral_bands, count + 1U, 1U}, .cut = scheduling_axis_flags_all},
        standing_whole(plane(scheduling_format_rgba32_float, shading_spectral_bands, (2U * count) + 1U)),
        {.records = {shop.inks(), Record{shop.proof.lamp}}});
    const auto image = view.plane(scheduling_format_rgba16_float);
    const auto asked = [&](std::uint32_t role) { return plan.wants(role) ? as_role(role, image) : scheduling_resource{}; };
    const std::array targets{
        as_role(imaging_print_role_reflectance, image),
        as_role(imaging_print_role_surface, view.plane(scheduling_format_rgba32_float)),
        as_role(imaging_print_role_specular, image),
        as_role(imaging_print_role_transmission, image),
        asked(imaging_print_role_passed),
        asked(imaging_print_role_emission)
    };
    const bool bent = bends(shop);
    const auto neighbor = bent ? everywhere : scheduling::around(1U);
    const auto scattered = bent || shop.proof.sheet.paper.duplex > 0.0F ? everywhere : scheduling::around(texels(2.0F + (from.carrying / around.texel)));
    const auto handed = [&](std::uint32_t role) { return plan.supplied(role, image); };
    return plan.run({.function = "imaging_sheet_surface", .weight = static_cast<float>(count)},
        targets,
        shop.fields.reads(plan,
            imaging_print_role_followed,
            {.resources =
                    {form.bare,
                        form.place,
                        form.stain,
                        impressions,
                        wider ? wider->films : Resource::none,
                        from.inks,
                        from.tooth,
                        relief,
                        lamp,
                        handed(imaging_print_role_beneath),
                        handed(imaging_print_role_beneath_relief),
                        handed(imaging_print_role_back),
                        plan.supplied(imaging_print_role_stock),
                        plan.supplied(imaging_print_role_stock_light)},
                .records = {job, Record{seen(shop, around)}, listed(shop)},
                .reach = {Reach{}, bent ? everywhere : Reach{}, Reach{}, Reach{}, scattered, Reach{}, neighbor, scheduling::around(1U), Reach{}, Reach{}, Reach{}, neighbor, neighbor, neighbor}}));
}

auto light_sheet(Plan& plan, const Shop& shop, const Sheet_view& view, Resource paths, std::span<const Resource> surface) -> void {
    constexpr float lowest = 0.02F;
    constexpr float shadow_samples = 256.0F;
    const auto& light = shop.proof.light;
    const float tall = highest(shop);
    const float level = std::hypot(light.toward.x, light.toward.y);
    const float cast = level > 0.0F && light.ambient < 1.0F ? tall * level / std::max(light.toward.z, lowest * std::hypot(level, light.toward.z)) : 0.0F;
    const auto around = windowed(shop, view, cast, std::max(view.texel, cast / shadow_samples));
    const auto beyond = cast > 0.0F && !shown_whole(shop, view) ? formed(plan, shop, around, paths, false).bare : Resource::none;
    plan.output({.function = "imaging_sheet_light"},
        as_role(imaging_print_role_sheet, plan.picture()),
        {.resources = {surface[0], surface[1], surface[2], surface[3], beyond},
            .records = {Record{seen(shop, view)}, Record{seen(shop, around)}, Record{light}, Record{tall}},
            .reach = {Reach{}, scheduling::around(texels((cast / view.texel) + 1.0F))}});
}

// --- [PRINT]

auto printed(const Shop& shop, const scheduling_request& request) -> Plan {
    const auto& proof = shop.proof;
    Plan plan{request, imaging_print_role_sheet};
    const auto view = view_of(shop, request);
    const float carrying = tallest(borrowed(proof.sheet.marks), &imaging_paper_marks::carrying);
    const float stray = bends(shop) ? 0.0F : strays(shop);
    const auto around = surroundings(shop, view, carrying);
    const auto paths = rip_paths(plan, shop);
    const auto sheet = formed(plan, shop, view, paths, true);
    const auto inks = ink_table(plan, shop);
    const auto pictured = plane(scheduling_format_any, proof.columns, proof.rows);
    const auto tones = separated(plan, shop, inks);
    const Exposing from{
        .inks = inks,
        .tones = tones,
        .thresholds = threshold_tiles(plan, shop),
        .bends = plan.supplied(plan.holds(imaging_print_role_bends) ? imaging_print_role_bends : imaging_print_role_strokes, pictured),
        .tooth = plan.supplied(imaging_print_role_tooth),
        .toner = plan.supplied(imaging_print_role_toner, pictured),
        .rows = rows_along_form(plan, shop, plan.supplied(imaging_print_role_picture, pictured), tones),
        .dots = dots_of_head(plan, shop, around.value_or(view), tones, stray),
        .carrying = carrying,
        .stray = stray
    };
    const auto impressions = pressed(plan, shop, from, view, sheet);
    const auto wider = around.transform([&](const Sheet_view& area) { return pressed(plan, shop, from, area); });
    const bool refusal = std::ranges::any_of(shop.plates, [](const imaging_print_plate& plate) static { return plate.ink.refusal > 0.0F; });
    const auto fresh = [&](const Impression& impression) { return refusal && (impression.films != impressions.films || !plan.holds(imaging_print_role_impressions)); };
    std::ranges::for_each(std::views::concat(std::span{&impressions, 1UZ}, std::span{wider}) | std::views::filter(fresh), [&](const Impression& impression) {
        plan.update({.function = "imaging_film_refusal", .weight = static_cast<float>(shop.plates.size())}, impression.films, {.records = {impression.job}, .reach = {Reach{}}});
    });
    light_sheet(plan, shop, view, paths, surfaced(plan, shop, from, sheet, impressions, wider));
    constexpr std::array outputs{std::pair{imaging_print_role_bits, &expose_bits}, std::pair{imaging_print_role_chart, &chart_overprints}};
    std::ranges::for_each(outputs | std::views::filter([&](const auto& output) { return plan.wants(output.first); }), [&](const auto& output) { output.second(plan, shop, from, impressions.job); });
    return plan;
}

auto laid_bare(const Shop& shop, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_print_role_bare_sheet};
    form_sheet(shop, view_of(shop, request), rip_paths(plan, shop), true, [&](const auto&... inputs) { plan.output(inputs...); });
    return plan;
}

auto planned(const imaging_print_proof& proof, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return shop_of(proof, request).and_then([&](const Shop& shop) {
        const auto bare = stays_bare(request);
        const auto accepted = std::expected<void, scheduling_refusal>{};
        return every(sized(request), within("process.texel_size", shop.proof.process.texel_size, least_normal, greatest_finite))
            .and_then([&] { return handled(shop); })
            .and_then([&] { return bare ? accepted : carried(shop, request); })
            .transform([&] { return bare ? laid_bare(shop, request) : printed(shop, request); });
    });
}

}

SCHEDULING_PLAN(imaging_print, imaging_print_proof, proof)

}
