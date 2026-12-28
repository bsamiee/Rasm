#include "photograph.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "damage.h"
#include "emulsions.h"
#include "frame.h"
#include "grain.h"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "light_leaks.h"

using graphics::imaging::downsampled;
using graphics::imaging::level_of;
using graphics::scheduling::as_role;
using graphics::scheduling::listed;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::within;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied_marks {
    Resource drawings;
    Resource guide;
};

struct Exposed_strip {
    const Film_strip& strip;
    Film_frame frame;
    scheduling_resource image;
    Resource table;
    Supplied_marks marks;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROCESS]

auto measured_stocks(const Film_chemistry& chemistry) -> std::span<const Film_stock> { return listed(chemistry.stocks, chemistry.stock_count); }

auto stocks_named(const Film_chemistry& chemistry) -> std::expected<void, scheduling_refusal> {
    const std::array named{chemistry.process.camera.stock, chemistry.process.print.stock};
    const auto count = static_cast<double>(std::ranges::count(named, film_stock_code_measured));
    return within("chemistry.stock_count", static_cast<double>(measured_stocks(chemistry).size()), count, count);
}

auto table_content() -> scheduling_resource { return plane(scheduling_format_rgba32_float, film_table_width, film_table_height); }

auto fill_table(Plan& plan, const Film_chemistry& chemistry, Resource table) -> void {
    plan.update({.function = "imaging_film_table", .grid = {film_table_width, film_table_height, 1U}, .cut = scheduling_axis_flags_all},
        table,
        {.records = {Record{chemistry.process, measured_stocks(chemistry)}}},
        scheduling_access_written);
}

auto process_table(Plan& plan, const Film_chemistry& chemistry) -> Resource {
    return plan.prepared(film_role_table, table_content(), [&](Plan& made) {
        const auto table = made.result(film_role_table, table_content());
        fill_table(made, chemistry, table);
        return table;
    });
}

// --- [LIGHT_IN_THE_FILM]

auto diffused(Plan& plan, const Exposed_strip& film, Resource light, film_spread_code cause) -> Resource {
    const auto along = [&](Resource read, std::uint32_t vertical) {
        return plan.run(
            {.function = "imaging_film_spread"}, film.image, {.resources = {read, film.table}, .records = {Record{Film_spread{.frame = film.frame, .cause = cause, .vertical = vertical}}}});
    };
    return along(along(light, 0U), 1U);
}

auto returned_by_base(Plan& plan, const Exposed_strip& film, Resource light) -> Resource {
    constexpr float longest_texel = 60.0F;
    const auto& picture = film.frame.gauge.picture;
    const auto texels = [&](float length) { return static_cast<std::uint32_t>(std::max(std::lround(length / film.frame.pixel), 1L)); };
    const auto wide = texels(picture.x);
    const auto sides = std::bit_width(std::min(wide, texels(picture.y))) - 1;
    const auto halvings = static_cast<std::uint32_t>(std::clamp(std::ilogb(longest_texel / film.frame.pixel), 0, sides));
    const auto reduced = halvings > 0U ? downsampled(plan, light, level_of(film.image, 1U), halvings) : light;
    auto coarse = film.frame;
    coarse.pixel *= static_cast<float>(wide) / static_cast<float>(wide >> halvings);
    return plan.run({.function = "imaging_film_halation"}, level_of(film.image, halvings), {.resources = {reduced, film.table}, .records = {Record{coarse}}});
}

// --- [DEVELOPMENT]

auto developed(Plan& plan, const Exposed_strip& film, Resource light) -> Resource {
    const Record frame{film.frame};
    const auto soft = diffused(plan, film, light, film_spread_code_light);
    const auto formed = plan.run({.function = "imaging_film_inhibition"}, film.image, {.resources = {soft, film.table}, .records = {frame}});
    const auto inhibitor = diffused(plan, film, formed, film_spread_code_inhibitor);
    return plan.run({.function = "imaging_film_development"}, film.image, {.resources = {soft, returned_by_base(plan, film, light), inhibitor, film.table}, .records = {frame}});
}

auto clouded(Plan& plan, const Exposed_strip& film, Resource image) -> std::array<Resource, film_population_count> {
    const auto& amount = film.strip.grain;
    const std::array planes{film.image, film.image, film.image};
    const auto spread = [&] {
        const auto crystals = plan.run({.function = "imaging_film_grain"}, planes, {.resources = {image, film.table}, .records = {Record{Film_grain{.frame = film.frame, .amount = amount}}}});
        const auto clouds = plan.run({.function = "imaging_film_clouds"}, planes, {.resources = {crystals[0], crystals[1], crystals[2], film.table}, .records = {Record{film.frame}}});
        return std::array{clouds[0], clouds[1], clouds[2]};
    };
    return std::max({amount.x, amount.y, amount.z}) > 0.0F ? spread() : std::array{Resource::none, Resource::none, Resource::none};
}

auto marked(auto record, const Film_wear& wear, const Film_frame& frame) -> Record {
    const auto marks = listed(wear.marks, wear.mark_count);
    const auto events = listed(wear.events, wear.event_count);
    record.marking.frame = frame;
    record.marking.marks = static_cast<std::uint32_t>(marks.size());
    record.marking.events = static_cast<std::uint32_t>(events.size());
    return Record{record, marks, events, listed(wear.points, wear.point_count)};
}

auto worn(Plan& plan, const Exposed_strip& film, const scheduling_resource& output, Resource dyes) -> Resource {
    const auto& wear = film.strip.wear;
    auto damage = *film.strip.damage;
    damage.stock = film_stock_code_none;
    return plan.run({.function = "imaging_film_damage", .weight = 1.0F + static_cast<float>(wear.mark_count)},
        output,
        {.resources = {dyes, film.marks.drawings, film.marks.guide, film.table}, .records = {marked(damage, wear, film.frame)}});
}

auto gate_of(const Film_passage& passage) -> std::optional<Film_gate> { return passage.gate != nullptr ? std::optional{*passage.gate} : std::nullopt; }

auto stop_of(const Film_photograph& photograph) -> imaging_film_stop {
    return photograph.stop != nullptr ? *photograph.stop : imaging_film_stop{.start = std::numeric_limits<float>::infinity(), .length = 0.0F, .crawl = 0.0F, .settling = 0.0F};
}

auto stood_in(Film_gate gate, const Film_photograph& photograph) -> Film_gate {
    const auto stop = stop_of(photograph);
    gate.shift.y -= imaging_film_crawled(stop, photograph.seconds);
    gate.stood += static_cast<std::int32_t>(std::lround(imaging_film_stood(stop, photograph.seconds) * double{photograph.gauge.rate}));
    return gate;
}

auto passed_through(Plan& plan, const std::optional<Film_gate>& gate, const Film_wear& wear, const Film_frame& frame, const Supplied_marks& marks, const scheduling_resource& output, Resource light)
    -> Resource {
    return gate && light != Resource::none ? plan.run({.function = "imaging_film_gate", .weight = 2.0F + static_cast<float>(wear.mark_count)},
                                                 output,
                                                 {.resources = {light, marks.drawings, marks.guide}, .records = {marked(*gate, wear, frame)}})
                                           : light;
}

auto leaked(Plan& plan, const Film_photograph& photograph, const Film_frame& frame, const scheduling_resource& image) -> Resource {
    auto leaks = listed(photograph.leaks, photograph.leak_count) | std::ranges::to<std::vector>();
    std::ranges::for_each(leaks, [&frame](Light_leak& leak) { leak.frame = frame; });
    const auto count = static_cast<std::uint32_t>(leaks.size());
    return plan.holds(film_role_exposed) ? plan.supplied(film_role_exposed, plane(scheduling_format_any, image.extent[0], image.extent[1]))
           : leaks.empty()               ? Resource::none
                                         : plan.run({.function = "imaging_light_leak", .weight = static_cast<float>(count)},
                                               as_role(film_role_exposed, image),
                                               {.resources = {Resource::none}, .records = {Record{leaks}, Record{count}}});
}

auto strip_image(Plan& plan, const Exposed_strip& film, film_role role, Resource light) -> Resource {
    const auto finished = as_role(role, film.image);
    const bool wears = film.strip.damage != nullptr;
    const auto image = developed(plan, film, light);
    const auto clouds = clouded(plan, film, image);
    const auto dyes = plan.run({.function = "imaging_film_dyes"}, wears ? film.image : finished, {.resources = {image, clouds[0], clouds[1], clouds[2], film.table}, .records = {Record{film.frame}}});
    return wears ? worn(plan, film, finished, dyes) : dyes;
}

// --- [PHOTOGRAPH]

auto camera_frame(const Film_photograph& photograph, const scheduling_request& request) -> Film_frame {
    const bool whole = photograph.width == 0U || photograph.height == 0U;
    const auto running = photograph.seconds - imaging_film_stood(stop_of(photograph), photograph.seconds);
    auto frame = film_frame_shown(photograph.gauge, whole ? request.width : photograph.width, whole ? request.height : photograph.height, running);
    frame.stage = film_stage_code_camera;
    frame.index += photograph.first;
    frame.reel = photograph.camera.reel;
    frame.origin = photograph.origin;
    return frame;
}

auto printed_frame(const Film_photograph& photograph, const Film_frame& negative) -> Film_frame {
    auto frame = imaging_film_frame_printed(negative, photograph.print_gauge, photograph.chemistry.process.printing.enlargement);
    frame.reel = photograph.print.reel;
    return frame;
}

auto is_printed(const Film_photograph& photograph) -> bool { return photograph.chemistry.process.print.stock != film_stock_code_none; }

auto roles(std::uint64_t named, std::initializer_list<film_role> among) -> double {
    return static_cast<double>(std::ranges::count_if(among, [named](film_role role) { return (named >> std::uint32_t{role} & 1U) != 0U; }));
}

auto carried(const char* place, const Film_wear& wear) -> std::expected<void, scheduling_refusal> {
    const auto last_point = [](const Film_marks& mark) static { return mark.shape == film_mark_code_path ? double{mark.first_point} + double{mark.points} : 0.0; };
    const auto points = std::ranges::fold_left(listed(wear.marks, wear.mark_count) | std::views::transform(last_point), 0.0, std::ranges::max);
    return within(place, static_cast<double>(wear.mark_count), 0.0, film_damage_limit_populations)
        .and_then([&] { return within(place, static_cast<double>(wear.event_count), 0.0, film_damage_limit_events); })
        .and_then([&] { return within(place, points, 0.0, static_cast<double>(wear.point_count)); });
}

auto accepted(const Film_photograph& photograph, const scheduling_request& request, const Film_frame& frame) -> std::expected<void, scheduling_refusal> {
    constexpr double least = std::numeric_limits<float>::min();
    constexpr double most = std::numeric_limits<float>::max();
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    const bool prints = is_printed(photograph);
    return within("width", request.width, 1.0, widest)
        .and_then([&] { return within("height", request.height, 1.0, widest); })
        .and_then([&] {
            return within(
                "scene", roles(request.held, {film_role_scene, film_role_spectrum, film_role_light, film_role_negative, film_role_print, film_role_transmitted, film_role_projected}), 1.0, most);
        })
        .and_then([&] { return within("chemistry.process.print.stock", roles(request.held | request.wanted, {film_role_print}), 0.0, prints ? 1.0 : 0.0); })
        .and_then([&] { return within("gauge.picture", double{frame.pixel}, least, most); })
        .and_then([&] { return within("chemistry.process.printing.enlargement", prints ? double{photograph.chemistry.process.printing.enlargement} : 1.0, least, most); })
        .and_then([&] { return carried("camera.wear", photograph.camera.wear); })
        .and_then([&] { return carried("print.wear", photograph.print.wear); })
        .and_then([&] { return carried("taking.wear", photograph.taking.wear); })
        .and_then([&] { return carried("showing.wear", photograph.showing.wear); })
        .and_then([&] { return within("leak_count", static_cast<double>(photograph.leak_count), 0.0, light_leak_limit_leaks); })
        .and_then([&] { return stocks_named(photograph.chemistry); });
}

auto photographed(const Film_photograph& photograph, const scheduling_request& request) -> Plan {
    Plan plan{request, film_role_picture};
    const auto image = plane(scheduling_format_rgba16_float, request.width, request.height);
    const auto supplied = [&](film_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
    const auto scene = supplied(film_role_scene);
    const auto spectrum = plan.supplied(film_role_spectrum, {.kind = scheduling_resource_kind_planes, .extent = {request.width, request.height}});
    const auto table = process_table(plan, photograph.chemistry);
    const Supplied_marks marks{
        .drawings = plan.supplied(film_role_drawings, {.kind = scheduling_resource_kind_planes, .extent = {1U, 1U}}), .guide = plan.supplied(film_role_guide, plane(scheduling_format_any, 1U, 1U))
    };
    const Exposed_strip camera{.strip = photograph.camera, .frame = camera_frame(photograph, request), .image = image, .table = table, .marks = marks};
    const auto taken = passed_through(plan, gate_of(photograph.taking), photograph.taking.wear, camera.frame, marks, image, scene);
    const auto light = plan.run({.function = "imaging_film_exposure"},
        as_role(film_role_light, image),
        {.resources = {taken, spectrum, leaked(plan, photograph, camera.frame, image), table}, .records = {Record{photograph.exposure}}});
    const auto negative = strip_image(plan, camera, film_role_negative, light);
    const bool prints = is_printed(photograph);
    const Exposed_strip print{.strip = photograph.print, .frame = printed_frame(photograph, camera.frame), .image = image, .table = table, .marks = marks};
    const auto printed = [&] {
        const auto exposure = plan.run({.function = "imaging_film_printing"}, image, {.resources = {negative, supplied(film_role_dodging), table}});
        return strip_image(plan, print, film_role_print, exposure);
    };
    const auto& last = prints ? print : camera;
    const auto dyes = prints ? printed() : negative;
    const auto transmitted = plan.run({.function = "imaging_film_transmission"}, as_role(film_role_transmitted, image), {.resources = {dyes, table}, .records = {Record{last.frame}}});
    const auto showing = gate_of(photograph.showing).transform([&photograph](const Film_gate& gate) { return stood_in(gate, photograph); });
    const auto shown = passed_through(plan, showing, photograph.showing.wear, last.frame, marks, image, transmitted);
    const auto projected = plan.run({.function = "imaging_film_projection"}, as_role(film_role_projected, image), {.resources = {shown, table}, .records = {Record{last.frame}}});
    const auto focused = diffused(plan, last, projected, film_spread_code_lens);
    plan.update({.function = "imaging_film_finish", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
        plan.result(film_role_picture, plane(scheduling_format_any, request.width, request.height)),
        {.resources = {focused, scene, table}, .records = {Record{photograph.finish}}},
        scheduling_access_written);
    return plan;
}

}

size_t imaging_film_plan(
    const Film_photograph* const photograph, const scheduling_request* const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) {
    return stated([&] { return accepted(*photograph, *request, camera_frame(*photograph, *request)).transform([&] { return photographed(*photograph, *request); }); }, storage, size, refusal);
}

size_t imaging_film_table_plan(
    const Film_chemistry* const chemistry, const scheduling_request* const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) {
    const auto baked = [&] {
        Plan plan{*request, film_role_table};
        fill_table(plan, *chemistry, plan.result(film_role_table, table_content()));
        return plan;
    };
    return stated([&] { return stocks_named(*chemistry).transform(baked); }, storage, size, refusal);
}
