#include "frames.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <limits>
#include <vector>

#include "displays.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "panels.h"
#include "tubes.h"

using graphics::scheduling::halved;
using graphics::scheduling::Kept;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::within;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto halo_samples = 8.0F;
constexpr auto least_halo = 16.0F;
constexpr auto widest_halo = 256.0F;
constexpr auto tallest_halo = 1024.0F;
constexpr auto longest_mean = 31U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Counted {
    std::uint32_t columns;
    std::uint32_t rows;
};

struct Shown {
    const Display_screen& screen;
    Display_view view;
    const scheduling_request& request;
    scheduling_resource picture;
    Counted faces;
    Counted pictures;
    scheduling_resource reduced;
};

struct Lit {
    Resource light;
    Resource reduced;
    Resource halo;
    Resource dose;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto accepted(const Display_screen& screen, const Display_view& view) -> std::expected<void, scheduling_refusal> {
    constexpr double least = std::numeric_limits<float>::min();
    constexpr double most = std::numeric_limits<float>::max();
    return within("display.screen.face.size.x", screen.face.size.x, least, most)
        .and_then([&] { return within("display.screen.face.size.y", screen.face.size.y, least, most); })
        .and_then([&] { return within("display.screen.layout.count", screen.layout.count, 0.0, display_aperture_capacity); })
        .and_then([&] { return within("frame.view.distance", view.distance, least, most); })
        .and_then([&] { return within("frame.view.zoom", view.zoom, least, most); });
}

// --- [HOUSING]

auto shown(const Display_screen& screen, const Display_frame& frame, const scheduling_request& request) -> Shown {
    const auto& wall = screen.wall;
    const Counted faces{.columns = std::max(wall.columns, 1U), .rows = std::max(wall.rows, 1U)};
    const auto pictures = wall.repeated != 0U ? Counted{.columns = 1U, .rows = 1U} : faces;
    const auto width = screen.face.size.x * static_cast<float>(pictures.columns);
    const auto height = screen.face.size.y * static_cast<float>(pictures.rows);
    const auto& glass = screen.face.glass;
    const auto radius = glass.thickness > 0.0F && glass.index > 1.0F ? 2.0F * glass.thickness / std::sqrt((glass.index * glass.index) - 1.0F) : 0.0F;
    const auto across = std::ceil(std::clamp(halo_samples * width / std::max(radius, width / widest_halo), least_halo, widest_halo));
    const auto down = std::round(std::clamp(across * height / width, 1.0F, tallest_halo));
    return {
        .screen = screen,
        .view = display_view_shown(frame.view, screen.rate, frame.seconds),
        .request = request,
        .picture = plane(scheduling_format_rgba16_float, frame.width > 0U ? frame.width : request.width, frame.height > 0U ? frame.height : request.height),
        .faces = faces,
        .pictures = pictures,
        .reduced = plane(scheduling_format_rgba16_float, static_cast<std::uint32_t>(across), static_cast<std::uint32_t>(down))
    };
}

auto sent(Plan& plan, const Shown& seen) -> Resource { return plan.required(display_role_picture, plane(scheduling_format_any, seen.picture.extent[0], seen.picture.extent[1])); }

auto beside(Plan& plan, Display_role role) -> Resource { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); }

auto averaged(Plan& plan, Resource picture, const scheduling_resource& image, const scheduling_resource& wanted) -> Resource {
    const auto next = halved(image);
    const auto fits = image.extent[0] <= longest_mean * wanted.extent[0] && image.extent[1] <= longest_mean * wanted.extent[1];
    const scheduling_pass reduce{.function = "imaging_display_respond", .weight = 4.0F};
    return fits ? plan.run({.function = "imaging_display_respond", .weight = 64.0F}, wanted, {.resources = {picture, Resource::none}, .records = {Record{Display_response{}}}})
                : averaged(plan, plan.run(reduce, next, {.resources = {picture, Resource::none}, .records = {Record{Display_response{}}}}), next, wanted);
}

auto spread(Plan& plan, const Shown& seen, Resource light) -> Resource {
    const auto along = [&](std::uint32_t axis, Resource source) {
        const std::array constants{scheduling_constant{.index = display_constant_halo_axis, .value = axis, .type = scheduling_constant_type_uint}};
        return plan.run({.function = "imaging_display_halo", .constants = constants.data(), .constant_count = constants.size(), .weight = 1.0F},
            seen.reduced,
            {.resources = {source}, .records = {Record{seen.screen}}});
    };
    return along(1U, along(0U, light));
}

auto worn(Plan& plan, const Shown& seen, Resource light, float years) -> Resource {
    const auto fades = std::ranges::any_of(std::array{seen.screen.life.x, seen.screen.life.y, seen.screen.life.z}, [](float life) static { return life > 0.0F; });
    const auto stand = [&] {
        const auto width = std::min(seen.request.width, 2048U);
        const auto height = std::max(
            static_cast<std::uint32_t>(static_cast<float>(width) * seen.screen.face.size.y * static_cast<float>(seen.faces.rows) / (seen.screen.face.size.x * static_cast<float>(seen.faces.columns))),
            1U);
        const auto dose = plan.kept(display_pair_dose, plane(scheduling_format_rgba32_float, width, height));
        plan.update({.function = "imaging_display_wear", .grid = {width, height, 1U}, .cut = scheduling_axis_flags_all, .weight = 1.0F},
            dose.next,
            {.resources = {light, dose.previous}, .records = {Record{seen.screen}, Record{Display_wear{.interval = years}}}},
            scheduling_access_written);
        return dose.next;
    };
    return fades ? stand() : Resource::none;
}

auto lit(Plan& plan, const Shown& seen, Resource light, float years) -> Lit {
    const auto reduced = averaged(plan, light, seen.picture, seen.reduced);
    return {.light = light, .reduced = reduced, .halo = spread(plan, seen, reduced), .dose = worn(plan, seen, light, years)};
}

auto look(Plan& plan, const Shown& seen, const char* function, std::vector<Resource> resources, Record machine, float weight) -> void {
    plan.update({.function = function, .grid = {seen.request.width, seen.request.height, 1U}, .cut = scheduling_axis_flags_all, .weight = weight},
        plan.result(display_role_seen, plane(scheduling_format_any, seen.request.width, seen.request.height)),
        {.resources = std::move(resources), .records = {std::move(machine), Record{seen.view}}},
        scheduling_access_written);
}

// --- [MACHINES]

auto planned(const Display_tube_showing& showing, const scheduling_request& request) -> Plan {
    Plan plan{request, display_role_seen};
    const auto& [tube, frame] = showing;
    const auto seen = shown(tube.screen, frame, request);
    const auto face = lit(plan, seen, sent(plan, seen), frame.wear);
    const Record record{tube};
    const auto gives_way = tube.swelling > 0.0F || tube.loosening > 0.0F;
    const auto load = gives_way ? plan.run({.function = "imaging_tube_supply",
                                               .grid = {seen.pictures.columns, seen.pictures.rows, 1U},
                                               .unit = scheduling_unit_groups,
                                               .group = {display_supply_lanes, 1U, 1U},
                                               .weight = static_cast<float>(seen.reduced.extent[1])},
                                      plane(scheduling_format_rgba16_float, seen.pictures.columns, seen.reduced.extent[1]),
                                      {.resources = {face.reduced}, .records = {record}})
                                : Resource::none;
    const auto lines = tube.lines * seen.pictures.rows;
    const auto beam = plan.kept(display_pair_light, plane(scheduling_format_rgba16_float, request.width, 2U * lines));
    plan.update({.function = "imaging_tube_beam", .grid = {request.width, lines, 1U}, .cut = scheduling_axis_flags_all, .weight = 1.0F},
        beam.next,
        {.resources = {face.light, load}, .records = {record}},
        scheduling_access_written);
    look(plan, seen, "imaging_tube_face", {beam.next, face.halo, load, beam.previous, face.dose, beside(plan, display_role_tile)}, record, 1.0F);
    return plan;
}

auto planned(const Display_panel_showing& showing, const scheduling_request& request) -> Plan {
    Plan plan{request, display_role_seen};
    const auto& [panel, frame] = showing;
    const auto seen = shown(panel.screen, frame, request);
    const auto& image = seen.picture;
    const auto picture = sent(plan, seen);
    auto response = panel.response;
    response.interval = frame.interval;
    const auto follows = response.residue > 0.0F || (frame.interval > 0.0F && std::max({response.rise.x, response.rise.y, response.rise.z, response.fall.x, response.fall.y, response.fall.z}) > 0.0F);
    const auto pulses = seen.view.shutter > 0.0F;
    const auto responded = [&] {
        const auto held = plan.kept(display_pair_light, image);
        plan.update({.function = "imaging_display_respond", .grid = {image.extent[0], image.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = 1.0F},
            held.next,
            {.resources = {picture, follows ? held.previous : Resource::none}, .records = {Record{response}}},
            scheduling_access_written);
        return held;
    };
    const auto cells = follows || pulses ? responded() : Kept{.previous = Resource::none, .next = Resource::none};
    const auto face = lit(plan, seen, follows ? cells.next : picture, frame.wear);
    const auto& backlight = panel.backlight;
    const auto zones = backlight.columns > 0U && backlight.rows > 0U
                           ? plan.run({.function = "imaging_panel_zones", .weight = 1.0F}, plane(scheduling_format_r16_float, backlight.columns, backlight.rows), {.resources = {face.reduced}})
                           : Resource::none;
    look(plan,
        seen,
        "imaging_panel_face",
        {face.light, face.halo, zones, pulses ? cells.previous : Resource::none, face.dose, beside(plan, display_role_wall), beside(plan, display_role_tile)},
        Record{panel},
        4.0F * static_cast<float>(std::max(panel.screen.layout.count, 1U)));
    return plan;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

size_t imaging_tube_plan(
    const Display_tube_showing* const showing, const scheduling_request* const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) noexcept {
    const auto& [tube, frame] = *showing;
    const auto lined = [&] { return within("display.lines", tube.lines, 1.0, 8192.0 / std::max(tube.screen.wall.repeated != 0U ? 1U : tube.screen.wall.rows, 1U)); };
    return stated([&] { return accepted(tube.screen, frame.view).and_then(lined).transform([&] { return planned(*showing, *request); }); }, storage, size, refusal);
}

size_t imaging_panel_plan(
    const Display_panel_showing* const showing, const scheduling_request* const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) noexcept {
    return stated([&] { return accepted(showing->display.screen, showing->frame.view).transform([&] { return planned(*showing, *request); }); }, storage, size, refusal);
}
