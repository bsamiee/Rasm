#include "paper.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <ranges>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/folding.h"
#include "paper.h"
#include "processes.h"
#include "proof.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASURES]

auto laid(const auto& rows) { return borrowed(rows.first, rows.count); }

auto counted(const Whole_sheet& sheet) -> Sheet_rows {
    const auto rows = [](const auto& list) static { return static_cast<std::uint32_t>(laid(list).size()); };
    return {
        .folds = rows(sheet.folds),
        .curls = rows(sheet.curls),
        .rips = rows(sheet.rips),
        .points = rows(sheet.points),
        .fasteners = rows(sheet.fasteners),
        .waves = rows(sheet.waves),
        .marks = rows(sheet.marks)
    };
}

auto tallest(auto lengths) -> float {
    return std::ranges::fold_left(lengths, 0.0F, [](float held, float length) static { return std::max(held, length); });
}

auto side_of(const Paper_curl& curl, float across, float down) -> float {
    const float along_x = curl.to.x - curl.from.x;
    const float along_y = curl.to.y - curl.from.y;
    return (((across - curl.from.x) * along_y) - ((down - curl.from.y) * along_x)) / std::hypot(along_x, along_y);
}

auto turned_up(const Whole_sheet& sheet, const Paper_curl& curl) -> float {
    const float across = 0.5F * sheet.paper.size.x;
    const float down = 0.5F * sheet.paper.size.y;
    const std::array corners{side_of(curl, across, down), side_of(curl, -across, down), side_of(curl, across, -down), side_of(curl, -across, -down)};
    return std::max(std::ranges::max(corners), 0.0F);
}

auto highest(const Print_job& job) -> float {
    const auto& sheet = job.sheet;
    const auto& paper = sheet.paper;
    const auto& stock = job.process.stock;
    const float curled = tallest(laid(sheet.curls) | std::views::transform([&](const Paper_curl& curl) {
        return (std::max(curl.radius.x, curl.radius.y) * (1.0F - std::cos(curl.turn))) + (turned_up(sheet, curl) * std::sin(curl.turn));
    }));
    const float creased = tallest(laid(sheet.folds) | std::views::transform([&](const Sheet_crease& fold) { return 0.5F * std::abs(fold.angle) * stock.relaxation; }));
    const float lipped = tallest(laid(sheet.rips) | std::views::transform([](const Paper_rip& rip) static { return 2.0F * rip.lift; }));
    const float fastened = tallest(laid(sheet.fasteners) | std::views::transform([](const Paper_fastener& fastener) static { return fastener.thickness; }));
    const float crushed = paper.crushing.count > 0U ? paper.crushing.slope * paper.crushing.size : 0.0F;
    const float waved = 2.0F * std::ranges::fold_left(laid(sheet.waves) | std::views::transform(&Paper_waves::height), 0.0F, std::plus{});
    const float marked = tallest(laid(sheet.marks) | std::views::transform(&Paper_marks::height));
    return curled + creased + lipped + fastened + crushed + waved + marked + paper.plate_mark.depth + paper.burn.flake_lift + (stock.grade.weight / stock.grade.density);
}

auto shown_whole(const Print_job& job, const Sheet_view& view) -> bool {
    const auto holds = [&](float length, float center, std::uint32_t pixels) { return (0.5F * length) + std::abs(center) <= 0.5F * static_cast<float>(pixels + 1U) * view.texel; };
    return holds(job.sheet.paper.size.x, view.center.x, view.columns) && holds(job.sheet.paper.size.y, view.center.y, view.rows);
}

// --- [PASSES]

auto surfaced(Plan& plan, const Print_job& job, const Sheet_view& view, const Sheet_planes& form, const Printed_films& films) -> std::vector<Resource> {
    const auto image = view.plane(scheduling_format_rgba16_float);
    const auto asked = [&](std::uint32_t role) { return plan.wants(role) ? as_role(role, image) : scheduling_resource{}; };
    const std::array planes{
        as_role(print_role_reflectance, image),
        as_role(print_role_surface, view.plane(scheduling_format_rgba32_float)),
        as_role(print_role_specular, image),
        as_role(print_role_transmission, image),
        asked(print_role_passed),
        asked(print_role_emission)
    };
    const auto handed = [&](std::uint32_t role) { return plan.supplied(role, image); };
    return plan.run({.function = "imaging_sheet_surface", .weight = static_cast<float>(job.process.count)},
        planes,
        {.resources =
                {form.bare,
                    form.place,
                    form.stain,
                    films.impressions,
                    films.surroundings,
                    films.inks,
                    films.tooth,
                    films.relief,
                    films.lamp,
                    handed(print_role_beneath),
                    handed(print_role_beneath_relief),
                    handed(print_role_back),
                    plan.supplied(print_role_stock),
                    plan.supplied(print_role_stock_light)},
            .records = {job.seen(view), job.seen(films.around), job.rows()}});
}

}

// --- [JOB]

auto Print_job::plated() const -> Record { return Record{process, plates}; }

auto Print_job::seen(const Sheet_view& view) const -> Record {
    auto shown = process;
    shown.center = view.center;
    shown.texel_size = view.texel;
    return Record{shown, plates};
}

auto Print_job::rows() const -> Record {
    return Record{counted(sheet), sheet.paper, laid(sheet.folds), laid(sheet.curls), laid(sheet.rips), laid(sheet.points), laid(sheet.fasteners), laid(sheet.waves), laid(sheet.marks)};
}

auto Print_job::bends() const -> bool { return !laid(sheet.folds).empty() || !laid(sheet.curls).empty(); }

auto Print_job::carries() const -> float { return tallest(laid(sheet.marks) | std::views::transform(&Paper_marks::carrying)); }

auto Print_job::moves() const -> float {
    return (2.0F * tallest(laid(sheet.curls) | std::views::transform([&](const Paper_curl& curl) { return turned_up(sheet, curl); }))) + carries();
}

auto Print_job::around(const Sheet_view& view, float reach, float texel, bool turned) const -> Sheet_view {
    struct Span {
        float middle;
        std::uint32_t texels;
    };

    constexpr float support = 2.0F;
    const auto along = [&](float length, float center, std::uint32_t pixels, bool both) {
        const float half = (0.5F * static_cast<float>(pixels) * view.texel) + reach;
        const float edge = 0.5F * length;
        const float last = both ? std::abs(center) : center;
        const float low = std::floor(std::clamp((both ? -last : center) - half, -edge, edge) / texel) - support;
        const float count = std::min(std::ceil(std::clamp(last + half, -edge, edge) / texel) + support - low, static_cast<float>(grid_longest_side));
        return Span{.middle = (low + (0.5F * count)) * texel, .texels = static_cast<std::uint32_t>(count)};
    };
    const auto across = along(sheet.paper.size.x, view.center.x, view.columns, turned);
    const auto down = along(sheet.paper.size.y, view.center.y, view.rows, false);
    return {.center = {across.middle, down.middle}, .texel = texel, .columns = across.texels, .rows = down.texels};
}

auto handled(const Print_job& job) -> std::expected<void, scheduling_refusal> {
    const auto& paper = job.sheet.paper;
    const auto rows = counted(job.sheet);
    const auto drawn = [&] {
        return each_row(laid(job.sheet.rips), [&](const auto& rip, std::uint32_t row) {
            return every(within("sheet.rips.count", rip.count, 2.0, double{paper_limit_rip_points}, row),
                within("sheet.rips.first", rip.first, 0.0, static_cast<double>(rows.points) - rip.count, row),
                within("sheet.rips.straying", rip.straying, least_normal, greatest_finite, row));
        });
    };
    return every(within("sheet.folds", rows.folds, 0.0, double{paper_limit_folds}),
        within("sheet.curls", rows.curls, 0.0, double{paper_limit_curls}),
        within("sheet.rips", rows.rips, 0.0, double{paper_limit_rips}),
        within("sheet.fasteners", rows.fasteners, 0.0, double{paper_limit_fasteners}),
        within("sheet.waves", rows.waves, 0.0, double{paper_limit_waves}),
        within("sheet.marks", rows.marks, 0.0, double{paper_limit_marks}),
        within("sheet.paper.size", std::min(paper.size.x, paper.size.y), least_normal, greatest_finite),
        within("process.stock.grade.density", job.process.stock.grade.density, least_normal, greatest_finite),
        within("process.stock.fiber", job.process.stock.fiber, least_normal, greatest_finite))
        .and_then(drawn);
}

// --- [SHEET]

auto rip_paths(Plan& plan, const Print_job& job) -> Resource {
    const auto ripped = counted(job.sheet).rips;
    return ripped > 0U ? plan.run({.function = "imaging_rip_paths", .grid = {1U, ripped, 1U}, .cut = scheduling_axis_flags_y},
                             plane(scheduling_format_rgba32_float, rip_table_width, ripped),
                             {.records = {job.plated(), Record{}, job.rows()}})
                       : Resource::none;
}

auto formed(Plan& plan, const Print_job& job, const Sheet_view& view, Resource paths, bool finished) -> Sheet_planes {
    const auto kept = [&](std::uint32_t role, scheduling_format format) { return finished ? as_role(role, view.plane(format)) : scheduling_resource{}; };
    const std::array planes{
        finished ? kept(print_role_bare_sheet, scheduling_format_rgba32_float) : view.plane(scheduling_format_rgba16_float),
        kept(print_role_place, scheduling_format_rgba32_float),
        kept(print_role_stain, scheduling_format_rgba16_float)
    };
    const auto made = plan.run({.function = "imaging_sheet_form"}, planes, {.resources = {paths}, .records = {job.seen(view), Record{}, job.rows()}});
    return {.bare = made[0], .place = made[1], .stain = made[2]};
}

auto light_sheet(Plan& plan, const Print_job& job, const Sheet_view& view, Resource paths, const Sheet_planes& form, const Printed_films& films) -> void {
    constexpr float lowest = 0.02F;
    constexpr float texels = 256.0F;
    const auto surface = surfaced(plan, job, view, form, films);
    const auto& light = job.light;
    const float tall = highest(job);
    const float level = std::hypot(light.toward.x, light.toward.y);
    const float cast = level > 0.0F && light.ambient < 1.0F ? tall * level / std::max(light.toward.z, lowest * std::hypot(level, light.toward.z)) : 0.0F;
    const auto around = job.around(view, cast, std::max(view.texel, cast / texels));
    const auto beyond = cast > 0.0F && !shown_whole(job, view) ? formed(plan, job, around, paths, false).bare : Resource::none;
    const Sheet_lighting lighting{.light = light, .center = view.center, .texel_size = view.texel, .highest = tall, .around = around.center, .around_texel = around.texel};
    plan.output({.function = "imaging_sheet_light"},
        as_role(print_role_sheet, plan.picture(scheduling_format_any)),
        {.resources = {surface[0], surface[1], surface[2], surface[3], beyond}, .records = {Record{lighting}}});
}

}
