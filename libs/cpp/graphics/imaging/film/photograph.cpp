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
#include <string_view>
#include <vector>

#include "burn.h"
#include "burn.hpp"
#include "damage.h"
#include "data/outcomes/borrowed.hpp"
#include "emulsions.h"
#include "frame.h"
#include "grain.h"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"
#include "light_leaks.h"
#include "stocks.h"

using data::outcomes::borrowed;
using graphics::imaging::burned;
using graphics::imaging::downsampled;
using graphics::imaging::level_of;
using graphics::scheduling::as_role;
using graphics::scheduling::every;
using graphics::scheduling::greatest_finite;
using graphics::scheduling::least_normal;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reach;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::sized;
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
    const Film_stage& stage;
    Film_frame frame;
    scheduling_resource image;
    Resource table;
    Supplied_marks marks;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROCESS]

auto table_content() -> scheduling_resource { return plane(scheduling_format_rgba32_float, film_table_width, film_table_height); }

auto fill_table(Plan& plan, const Film_process& process, Resource table) -> void {
    plan.update(
        {.function = "imaging_film_table", .grid = {film_table_width, film_table_height, 1U}, .cut = scheduling_axis_flags_all}, table, {.records = {Record{process}}}, scheduling_access_written);
}

auto process_table(Plan& plan, const Film_process& process) -> Resource {
    return plan.prepared(film_role_table, table_content(), [&](Plan& made) {
        const auto table = made.result(film_role_table, table_content());
        fill_table(made, process, table);
        return table;
    });
}

// --- [LIGHT_IN_THE_FILM]

auto texels(float length) -> std::uint16_t {
    constexpr float widest = std::numeric_limits<std::uint16_t>::max() - 1;
    return static_cast<std::uint16_t>(std::fmin(std::ceil(length), widest));
}

auto every_layer(float value) -> packed_float4 { return {value, value, value, value}; }

auto diffused(Plan& plan, const Exposed_strip& film, Resource light, const packed_float4& deviation, float halo = 0.0F, float halo_width = 1.0F) -> Resource {
    const auto along = [&](Resource read, std::uint32_t vertical) {
        const Film_spread spread{.deviation = deviation / film.frame.pixel, .halo = halo, .halo_width = halo_width, .vertical = vertical};
        const auto end = texels(film_spread_end(std::max({spread.deviation.x, spread.deviation.y, spread.deviation.z, spread.deviation.w}), halo_width));
        return plan.run({.function = "imaging_film_spread"},
            film.image,
            {.resources = {read}, .records = {Record{spread}}, .reach = {vertical != 0U ? Reach{.across = 0U, .down = end} : Reach{.across = end, .down = 0U}}});
    };
    return along(along(light, 0U), 1U);
}

auto returned_by_base(Plan& plan, const Exposed_strip& film, Resource light) -> Resource {
    constexpr float longest_texel = 60.0F;
    constexpr float outermost = 1.0F - 0.5F / static_cast<float>(film_halation_rays);
    const auto& [shares, thickness, index, antihalation] = film.stage.stock.halation;
    const auto& pixel = film.frame.pixel;
    const auto side = std::max(std::lround(std::min(film.frame.gauge.picture.x, film.frame.gauge.picture.y) / pixel), 1L);
    const auto halvings = static_cast<std::uint32_t>(std::clamp(std::ilogb(longest_texel / pixel), 0, static_cast<int>(std::bit_width(static_cast<unsigned long>(side))) - 1));
    const auto half = level_of(film.image, 1U);
    const auto content = level_of(film.image, halvings);
    const auto reduced = halvings > 0U ? downsampled(plan, light, half, halvings) : light;
    const auto texel = pixel * static_cast<float>(film.image.extent[0]) / static_cast<float>(content.extent[0]);
    const Film_halo halo{.shares = shares * std::pow(10.0F, -2.0F * film.stage.backing * antihalation), .thickness = film.stage.halation_size * thickness / texel, .index = index};
    const auto farthest = texels((film_halation_radius(halo.thickness, outermost) + 1.0F) * texel / pixel / static_cast<float>(halvings > 0U ? half.step : 1U));
    return plan.run({.function = "imaging_film_halation"}, content, {.resources = {reduced}, .records = {Record{halo}}, .reach = {Reach{.across = farthest, .down = farthest}}});
}

// --- [DEVELOPMENT]

auto developed(Plan& plan, const Exposed_strip& film, Resource light) -> Resource {
    const Record frame{film.frame};
    const auto& layers = film.stage.stock.layers;
    const auto soft = diffused(plan, film, light, packed_float4{layers[0].scatter, layers[1].scatter, layers[2].scatter, layers[3].scatter});
    const auto formed = plan.run({.function = "imaging_film_inhibition"}, film.image, {.resources = {soft, film.table}, .records = {frame}, .reach = {Reach{}}});
    const auto stillness = 1.0F - film.stage.development.agitation;
    const auto inhibitor = diffused(plan, film, formed, every_layer(film.stage.stock.inhibitor_reach * (1.0F + 3.0F * stillness)));
    return plan.run({.function = "imaging_film_development"},
        film.image,
        {.resources = {soft, returned_by_base(plan, film, light), inhibitor, film.table}, .records = {frame}, .reach = {Reach{}, Reach{.across = 1U, .down = 1U}}});
}

auto widest_cloud(const Film_granularity& crystals) -> float {
    const auto heaviest = [](const Film_layer_crystals& layer) static { return std::ranges::max(layer.speeds, {}, &Film_population::mass).mass; };
    return film_cloud_radius(std::ranges::max(crystals.layers | std::views::transform(heaviest)), crystals.cloud_density);
}

auto dyed(Plan& plan, const Exposed_strip& film, const scheduling_resource& output, Resource image) -> Resource {
    const auto& amount = film.strip.grain;
    const Film_grain grain{.frame = film.frame, .amount = amount, .crystals = film_crystals(film.stage)};
    const auto end = texels(film_spread_end(widest_cloud(grain.crystals.developed), 1.0F) / film.frame.pixel);
    const std::array planes{film.image, film.image, film.image};
    const auto spread = [&] {
        const auto crystals = plan.run({.function = "imaging_film_grain"}, planes, {.resources = {image}, .records = {Record{grain}}, .reach = {Reach{}}});
        const Reach across{.across = end, .down = 0U};
        return plan.run({.function = "imaging_film_clouds"}, planes, {.resources = {crystals[0], crystals[1], crystals[2]}, .records = {Record{grain}}, .reach = {across, across, across}});
    };
    const auto clouds = std::max({amount.x, amount.y, amount.z}) > 0.0F ? spread() : std::vector(planes.size(), Resource::none);
    const Reach down{.across = 0U, .down = end};
    return plan.run({.function = "imaging_film_dyes"}, output, {.resources = {image, clouds[0], clouds[1], clouds[2], film.table}, .records = {Record{grain}}, .reach = {Reach{}, down, down, down}});
}

auto marked(auto record, const Film_wear& wear, const Film_frame& frame) -> Record {
    const auto marks = borrowed(wear.marks, wear.mark_count);
    const auto events = borrowed(wear.events, wear.event_count);
    record.marking.frame = frame;
    record.marking.marks = static_cast<std::uint32_t>(marks.size());
    record.marking.events = static_cast<std::uint32_t>(events.size());
    return Record{record, marks, events, borrowed(wear.points, wear.point_count)};
}

auto worn(Plan& plan, const Exposed_strip& film, const scheduling_resource& output, Resource dyes) -> Resource {
    const auto& wear = film.strip.wear;
    auto damage = *film.strip.damage;
    damage.depths = film_dye_depths(film.stage.stock);
    damage.pictured = 0U;
    return plan.run({.function = "imaging_film_damage", .weight = 1.0F + static_cast<float>(wear.mark_count)},
        output,
        {.resources = {dyes, film.marks.drawings, film.marks.guide}, .records = {marked(damage, wear, film.frame)}, .reach = {Reach{}}});
}

auto gate_of(const Film_passage& passage) -> std::optional<Film_gate> { return passage.gate != nullptr ? std::optional{*passage.gate} : std::nullopt; }

auto stop_of(const Film_photograph& photograph) -> imaging_film_stop {
    return photograph.stop != nullptr ? *photograph.stop : imaging_film_stop{.start = std::numeric_limits<float>::infinity(), .length = 0.0F, .crawl = 0.0F, .settling = 0.0F};
}

auto burning_of(const Film_photograph& photograph, const Film_frame& frame) -> std::optional<Imaging_film_burning> {
    const auto stop = stop_of(photograph);
    const auto burning = [&] {
        return Imaging_film_burning{
            .seconds = photograph.seconds,
            .before = photograph.before,
            .burn = *photograph.burn,
            .stop = stop,
            .frame = frame,
            .stopped = photograph.first + film_frame_index(photograph.gauge, double{stop.start})
        };
    };
    return photograph.burn != nullptr && imaging_film_stood(stop, photograph.seconds) > 0.0 ? std::optional{burning()} : std::nullopt;
}

auto showing_of(const Film_photograph& photograph, bool burns) -> std::optional<Film_gate> {
    auto stop = stop_of(photograph);
    stop.crawl = burns ? 0.0F : stop.crawl;
    return gate_of(photograph.showing).transform([&](const Film_gate& gate) { return imaging_film_gate_stopped(gate, stop, photograph.gauge.rate, photograph.seconds); });
}

auto open_gate(Film_gate gate) -> Film_gate {
    constexpr auto beyond_every_frame = 1.0e+3F;
    gate.opening = beyond_every_frame;
    gate.flicker = 0.0F;
    return gate;
}

auto seen_through(const Film_gate& gate) -> std::vector<Reach> {
    const auto& frame = gate.marking.frame;
    const auto moved = imaging_film_gate_reach(gate);
    return std::isfinite(moved.x) ? std::vector{Reach{.across = texels(moved.x / frame.pixel + 1.0F), .down = texels(moved.y / frame.pixel + 1.0F)}} : std::vector<Reach>{};
}

auto passed_through(Plan& plan, const std::optional<Film_gate>& gate, const Film_wear& wear, const Film_frame& frame, const Supplied_marks& marks, const scheduling_resource& output, Resource light)
    -> Resource {
    const auto framed = [&](Film_gate held) {
        held.marking.frame = frame;
        return plan.run({.function = "imaging_film_gate", .weight = 2.0F + static_cast<float>(wear.mark_count)},
            output,
            {.resources = {light, marks.drawings, marks.guide}, .records = {marked(held, wear, frame)}, .reach = seen_through(held)});
    };
    return gate && light != Resource::none ? framed(*gate) : light;
}

auto leaked(Plan& plan, const Film_photograph& photograph, const Film_frame& frame, const scheduling_resource& image) -> Resource {
    auto leaks = borrowed(photograph.leaks, photograph.leak_count) | std::ranges::to<std::vector>();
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
    const auto dyes = dyed(plan, film, wears ? film.image : finished, developed(plan, film, light));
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
    auto frame = imaging_film_frame_printed(negative, photograph.print_gauge, photograph.process.printing.enlargement);
    frame.reel = photograph.print.reel;
    return frame;
}

auto is_printed(const Film_photograph& photograph) -> bool { return photograph.process.print.stock.layers[0].curve.contrast > 0.0F; }

auto roles(std::uint64_t named, std::initializer_list<film_role> among) -> double {
    return static_cast<double>(std::ranges::count_if(among, [named](film_role role) { return (named >> std::uint32_t{role} & 1U) != 0U; }));
}

auto carried(std::string_view place, const Film_wear& wear) -> std::expected<void, scheduling_refusal> {
    const auto last_point = [](const Film_marks& mark) static { return mark.shape == film_mark_code_path ? std::uint64_t{mark.first_point} + mark.points : std::uint64_t{0U}; };
    const auto points = std::ranges::fold_left(borrowed(wear.marks, wear.mark_count) | std::views::transform(last_point), std::uint64_t{0U}, std::ranges::max);
    return every(within(place, wear.mark_count, 0.0, film_damage_limit_populations), within(place, wear.event_count, 0.0, film_damage_limit_events)).and_then([&] {
        return within(place, points, 0.0, wear.point_count);
    });
}

auto accepted(const Film_photograph& photograph, const scheduling_request& request, const Film_frame& frame) -> std::expected<void, scheduling_refusal> {
    constexpr double widest = std::numeric_limits<std::uint16_t>::max();
    const bool prints = is_printed(photograph);
    return sized(request, widest)
        .and_then([&] {
            return within("scene",
                roles(request.held, {film_role_scene, film_role_spectrum, film_role_light, film_role_negative, film_role_print, film_role_transmitted, film_role_projected}),
                1.0,
                greatest_finite);
        })
        .and_then([&] { return within("process.print.stock", roles(request.held | request.wanted, {film_role_print}), 0.0, prints ? 1.0 : 0.0); })
        .and_then([&] {
            return every(within("gauge.picture", frame.pixel, least_normal, greatest_finite),
                within("process.printing.enlargement", prints ? photograph.process.printing.enlargement : 1.0F, least_normal, greatest_finite));
        })
        .and_then([&] { return carried("camera.wear", photograph.camera.wear); })
        .and_then([&] { return carried("print.wear", photograph.print.wear); })
        .and_then([&] { return carried("taking.wear", photograph.taking.wear); })
        .and_then([&] { return carried("showing.wear", photograph.showing.wear); })
        .and_then([&] { return within("leak_count", photograph.leak_count, 0.0, light_leak_limit_leaks); })
        .and_then([&] {
            const auto burning = burning_of(photograph, frame);
            return burning ? graphics::imaging::accepted(*burning) : std::expected<void, scheduling_refusal>{};
        });
}

auto photographed(const Film_photograph& photograph, const scheduling_request& request) -> Plan {
    Plan plan{request, film_role_picture};
    const auto image = plan.picture(scheduling_format_rgba16_float);
    const auto scene = plan.supplied(film_role_scene);
    const auto spectrum = plan.supplied(film_role_spectrum, {.kind = scheduling_resource_kind_planes, .extent = {request.width, request.height}});
    const auto table = process_table(plan, photograph.process);
    const Supplied_marks marks{
        .drawings = plan.supplied(film_role_drawings, {.kind = scheduling_resource_kind_planes, .extent = {1U, 1U}}), .guide = plan.supplied(film_role_guide, plane(scheduling_format_any, 1U, 1U))
    };
    const auto& process = photograph.process;
    const Exposed_strip camera{.strip = photograph.camera, .stage = process.camera, .frame = camera_frame(photograph, request), .image = image, .table = table, .marks = marks};
    const auto taken = passed_through(plan, gate_of(photograph.taking), photograph.taking.wear, camera.frame, marks, image, scene);
    const auto light = plan.run({.function = "imaging_film_exposure"},
        as_role(film_role_light, image),
        {.resources = {taken, spectrum, leaked(plan, photograph, camera.frame, image), table}, .records = {Record{photograph.exposure}}, .reach = {Reach{}}});
    const auto negative = strip_image(plan, camera, film_role_negative, light);
    const bool prints = is_printed(photograph);
    const Exposed_strip print{.strip = photograph.print, .stage = process.print, .frame = printed_frame(photograph, camera.frame), .image = image, .table = table, .marks = marks};
    const auto printed = [&] {
        const auto exposure = plan.run({.function = "imaging_film_printing"}, image, {.resources = {negative, plan.supplied(film_role_dodging), table}, .reach = {Reach{}}});
        return strip_image(plan, print, film_role_print, exposure);
    };
    const auto& last = prints ? print : camera;
    const auto dyes = prints ? printed() : negative;
    const auto burning = burning_of(photograph, last.frame);
    const auto passed = as_role(film_role_transmitted, image);
    const auto transmitted = burning ? burned(plan, *burning, passed, {.film = dyes, .table = table}, 0U)
                                     : plan.run({.function = "imaging_film_transmission"}, passed, {.resources = {dyes, table}, .records = {Record{last.frame}}, .reach = {Reach{}}});
    const auto showing = showing_of(photograph, burning.has_value());
    const auto shown = passed_through(plan, showing, photograph.showing.wear, last.frame, marks, image, transmitted);
    const auto followed = passed_through(plan, showing.transform(open_gate), {}, last.frame, {.drawings = Resource::none, .guide = Resource::none}, image, taken);
    const auto projected = plan.run({.function = "imaging_film_projection"}, as_role(film_role_projected, image), {.resources = {shown, table}, .records = {Record{last.frame}}, .reach = {Reach{}}});
    constexpr float lens_halo = 0.25F;
    constexpr float lens_halo_width = 2.3F;
    const auto focused = diffused(plan, last, projected, every_layer(process.projection.lens), lens_halo, lens_halo_width);
    plan.update({.function = "imaging_film_finish", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
        plan.result(film_role_picture, plan.picture(scheduling_format_any)),
        {.resources = {focused, followed, table}, .records = {Record{photograph.finish}}, .reach = {Reach{}}},
        scheduling_access_written);
    return plan;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_film_plan(const Film_photograph* photograph, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return stated([&] { return accepted(*photograph, *request, camera_frame(*photograph, *request)).transform([&] { return photographed(*photograph, *request); }); }, storage, size, refusal);
}

extern "C" auto imaging_film_table_plan(const Film_process* process, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    const auto baked = [&] {
        Plan plan{*request, film_role_table};
        fill_table(plan, *process, plan.result(film_role_table, table_content()));
        return plan;
    };
    return stated([&] { return std::expected<void, scheduling_refusal>{}.transform(baked); }, storage, size, refusal);
}
