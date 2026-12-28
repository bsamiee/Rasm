#include "playback.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "displays.h"
#include "graphics/imaging/analysis/pyramids.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "signals.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::constant;
using scheduling::each_row;
using scheduling::every;
using scheduling::forgetting;
using scheduling::greatest_finite;
using scheduling::halved;
using scheduling::Kept;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto settling = 4.2F;
constexpr auto any_picture = plane(scheduling_format_any, 0U, 0U);

// --- [TYPES] ---------------------------------------------------------------------------

struct Stage {
    const char* function;
    Video_wiring wiring;
    float seconds;
    std::vector<Record> records;
    Video_drive drive{video_drive_none};
    std::uint32_t lanes{video_lanes};
};

struct Route {
    std::vector<Stage> stages;
    Video_wiring wiring;
};

struct Studio {
    const Video_path& path;
    scheduling_resource signal;
    scheduling_resource picture;
    std::uint32_t frame;
};

struct Sent {
    Resource light;
    scheduling_resource image;
};

struct Tiling {
    std::uint32_t columns;
    std::uint32_t rows;
};

struct Room {
    const imaging_video& video;
    const scheduling_request& request;
    Tiling faces;
    Tiling pictures;
    scheduling_resource sent;
    scheduling_resource reduced;
};

struct Lit {
    Resource reduced;
    Resource halo;
    Resource dose;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MACHINES]

auto transmits(const imaging_video& video) -> bool { return video.path.standard.raster.lines > 0U; }

auto displays(const imaging_video& video) -> bool { return video.display.screen.face.size.y > 0.0F; }

auto fields_of(const Video_raster& raster) -> std::uint32_t { return raster.scan == video_scan_mode_progressive ? 1U : 2U; }

auto period_of(const Video_raster& raster) -> double { return double{raster.line} * raster.lines; }

auto resolved(imaging_video video) -> imaging_video {
    const auto& raster = video.path.standard.raster;
    const auto scanned = [&](imaging_display tube) {
        tube.screen.rate = static_cast<float>(1.0 / period_of(raster));
        tube.beam.lines = raster.active;
        tube.beam.fields = fields_of(raster);
        tube.beam.first = raster.scan == video_scan_mode_bottom_first ? 1U : 0U;
        return tube;
    };
    video.view = std::abs(video.view.distance) > 0.0F ? video.view : imaging_display_view(video.display);
    video.display = transmits(video) && video.display.beam.lines > 0U ? scanned(video.display) : video.display;
    return video;
}

// --- [REFUSALS]

auto samples_in_line(const Video_path& path) -> double {
    const auto& carrier = path.standard.carrier;
    return std::ceil((path.samples > 0.0F ? double{path.samples} : 4.0) * carrier.cycles / carrier.run);
}

auto playable(const Video_path& path) -> std::expected<void, scheduling_refusal> {
    const auto& raster = path.standard.raster;
    return every(within("path.standard.carrier.run", path.standard.carrier.run, 1.0, std::numeric_limits<std::uint32_t>::max()),
        within("path.samples", samples_in_line(path), video_lanes, video_sample_limit),
        within("path.standard.raster.line", raster.line, least_normal, greatest_finite),
        within("path.standard.raster.lines", raster.lines, 1.0, video_line_limit),
        within("path.standard.raster.active", raster.active, 1.0, static_cast<double>(raster.lines) - static_cast<double>(fields_of(raster) * raster.field_sync)),
        within("path.standard.raster.picture", double{raster.lead} + double{raster.picture}, 0.0, raster.line),
        each_row(path.links, [](const auto& link, std::uint32_t row) static { return within("path.links.copies", link.copies, 0.0, video_copy_limit, row); }));
}

auto viewable(const imaging_video& video) -> std::expected<void, scheduling_refusal> {
    const auto& screen = video.display.screen;
    const auto rows = screen.wall.repeated != 0U ? 1U : std::max(screen.wall.rows, 1U);
    return every(within("display.screen.face.size.x", screen.face.size.x, least_normal, greatest_finite),
        within("display.screen.face.size.y", screen.face.size.y, least_normal, greatest_finite),
        within("display.screen.layout.count", screen.layout.count, 0.0, display_aperture_capacity),
        within("display.beam.lines", video.display.beam.lines, 0.0, 8192.0 / rows),
        within_limits(video, video.view.distance, video.view.zoom));
}

auto accepted(const imaging_video& video) -> std::expected<void, scheduling_refusal> {
    const auto path = transmits(video) ? playable(video.path) : std::expected<void, scheduling_refusal>{};
    return path.and_then([&] { return displays(video) || !transmits(video) ? viewable(video) : std::expected<void, scheduling_refusal>{}; });
}

// --- [STAGES]

auto any_set(std::ranges::input_range auto values) -> bool {
    return std::ranges::any_of(values, [](float value) static { return std::abs(value) > 0.0F; });
}

auto reach(const Video_band& band, float hertz) -> float { return hertz > 0.0F ? std::max(band.lobes, 1.0F) / hertz : 0.0F; }

auto joined(std::vector<Stage> stages, std::vector<Stage> next) -> std::vector<Stage> {
    stages.append_range(std::move(next) | std::views::as_rvalue);
    return stages;
}

auto encoding(const Video_standard& standard, Video_wiring wiring) -> std::vector<Stage> {
    const Stage encode{.function = "imaging_video_encode", .wiring = wiring, .seconds = reach(standard.band, standard.band.chroma.y), .records = {Record{standard.band}}};
    const Stage phase{.function = "imaging_video_phase", .wiring = wiring, .seconds = 0.0F, .records = {}, .lanes = video_phase_lanes};
    return standard.carrier.system == video_color_system_secam && wiring != video_wiring_component ? std::vector{phase, encode} : std::vector{encode};
}

auto decoding(const Video_decoder& decoder, Video_wiring wiring) -> std::vector<Stage> {
    return {
        {.function = "imaging_video_demodulate", .wiring = wiring, .seconds = reach(decoder.band, decoder.band.chroma.x), .records = {Record{decoder}}},
        {.function = "imaging_video_decode", .wiring = wiring, .seconds = reach(decoder.band, decoder.band.luma), .records = {Record{decoder}}}
    };
}

auto rewiring(const Video_path& path, const Video_decoder& decoder, Video_wiring before, Video_wiring after) -> std::vector<Stage> {
    const auto component = before == after || before == video_wiring_component ? std::vector<Stage>{} : decoding(decoder, before);
    return before == after || after == video_wiring_component ? component : joined(component, encoding(path.standard, after));
}

auto bending(const Video_link& link) -> std::vector<Stage> {
    const auto& patch = link.patch;
    const std::array bends{patch.gain, patch.bias, patch.fold, patch.smear, patch.oscillator, patch.mix, patch.product, patch.key_width, patch.pull};
    const auto tail = std::abs(patch.smear) > 0.0F ? settling * patch.smear_time : 0.0F;
    return any_set(bends) ? std::vector{Stage{.function = "imaging_video_patch", .wiring = link.channel.wiring, .seconds = tail, .records = {Record{patch}}, .drive = link.drive}}
                          : std::vector<Stage>{};
}

auto transmission(const Video_channel& channel) -> std::vector<Stage> {
    const std::array faults{channel.loss, channel.carrier_noise, channel.noise, channel.bandwidth, channel.echo, channel.beat, channel.hum};
    const auto ringing = channel.bandwidth > 0.0F ? 2.0F / channel.bandwidth : 0.0F;
    return any_set(faults) ? std::vector{Stage{.function = "imaging_video_transmit", .wiring = channel.wiring, .seconds = ringing, .records = {Record{channel}}}} : std::vector<Stage>{};
}

auto copying(const Video_link& link) -> std::vector<Stage> {
    const auto& tape = link.tape;
    return {
        {.function = "imaging_tape_record", .wiring = video_wiring_component, .seconds = tape.emphasis_time, .records = {Record{tape}}, .drive = link.drive},
        {.function = "imaging_tape_play", .wiring = video_wiring_component, .seconds = settling * tape.emphasis_time, .records = {Record{tape}}, .drive = link.drive}
    };
}

auto crossed(const Video_path& path, Route before, const Video_link& link) -> Route {
    const auto wiring = link.channel.wiring;
    const auto taped = link.tape.deviation > 0.0F;
    const std::array parts{
        rewiring(path, path.receiver.decoder, before.wiring, wiring),
        bending(link),
        transmission(link.channel),
        taped ? rewiring(path, link.tape.input, wiring, video_wiring_component) : std::vector<Stage>{},
        taped ? copying(link) : std::vector<Stage>{}
    };
    return {.stages = std::ranges::fold_left(parts, std::move(before.stages), joined), .wiring = taped ? video_wiring_component : wiring};
}

auto routed(const Video_path& path) -> Route {
    auto route = std::ranges::fold_left(path.links, Route{.stages = {}, .wiring = video_wiring_component}, [&](Route held, const Video_link& link) {
        return std::ranges::fold_left(std::views::indices(link.copies), std::move(held), [&](Route before, std::uint32_t) { return crossed(path, std::move(before), link); });
    });
    const auto wiring = std::ranges::fold_left(path.links, video_wiring_component, [](Video_wiring held, const Video_link& link) static { return link.copies > 0U ? link.channel.wiring : held; });
    return {.stages = joined(std::move(route.stages), rewiring(path, path.receiver.decoder, route.wiring, wiring)), .wiring = wiring};
}

// --- [EARLIER]

auto until_settled(const Video_receiver& receiver, const Video_raster& raster) -> double {
    constexpr auto settled = 8.0;
    constexpr auto pull_in = 0.85;
    const double fields = fields_of(raster);
    const auto lines = raster.lines / fields;
    const auto eased = receiver.vertical_flywheel > 0.0F ? std::log(lines) / std::log1p(1.0 / double{receiver.vertical_flywheel}) : pull_in * lines / std::max(double{receiver.vertical_slip}, 0.0);
    return raster.field_sync > 0U ? std::max({1.0, settled * (1.0 + double{receiver.flywheel}) / raster.lines, eased / fields}) : std::numeric_limits<double>::infinity();
}

auto until_faded(double share, double bits) -> double { return share < 1.0 ? bits * std::numbers::ln2 / -std::log(share) : std::numeric_limits<double>::infinity(); }

auto until_answered(const Display_response& response, float interval) -> double {
    constexpr auto half_digits = 11.0;
    const auto lagging = [&](float slowness) { return interval > 0.0F ? std::exp(-double{interval} / std::max(double{slowness}, least_normal)) : 0.0; };
    const auto left = [&](float slowness) { return std::lerp(lagging(slowness), 1.0, double{response.residue}); };
    const std::array times{response.rise.x, response.rise.y, response.rise.z, response.fall.x, response.fall.y, response.fall.z};
    const auto [fastest, slowest] = std::ranges::minmax(times);
    return until_faded(std::max(left(slowest), double{response.overdrive} * (1.0 - left(fastest))), half_digits);
}

// --- [SIGNAL]

auto studio_of(const imaging_video& video) -> Studio {
    const auto& path = video.path;
    const auto& raster = path.standard.raster;
    const auto width = samples_in_line(path);
    return {
        .path = path,
        .signal = plane(scheduling_format_rgba32_float, static_cast<std::uint32_t>(width), raster.lines),
        .picture = plane(scheduling_format_rgba16_float, static_cast<std::uint32_t>(std::ceil(width * double{raster.picture} / double{raster.line})), raster.active),
        .frame = display_pictures_shown(video.seconds / period_of(raster))
    };
}

auto signal_at(const Studio& studio, Video_wiring wiring, std::size_t place) -> Record {
    return Record{Video_signal{.standard = studio.path.standard, .wiring = wiring, .frame = studio.frame, .place = static_cast<std::uint32_t>(place), .seed = studio.path.seed}};
}

auto over(const char* function, const scheduling_resource& image, float weight = 1.0F) -> scheduling_pass {
    return {.function = function, .grid = {image.extent[0], image.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = weight};
}

auto along_lines(const Studio& studio, const char* function, std::uint32_t lanes, std::uint32_t groups, float weight) -> scheduling_pass {
    return {.function = function, .grid = {groups, studio.signal.extent[1], 1U}, .unit = scheduling_unit_groups, .group = {lanes, 1U, 1U}, .cut = scheduling_axis_flags_y, .weight = weight};
}

auto lined(const Studio& studio, const Stage& stage) -> scheduling_pass {
    const auto taps = stage.seconds * static_cast<float>(studio.signal.extent[0]) / studio.path.standard.raster.line;
    return along_lines(studio,
        stage.function,
        stage.lanes,
        stage.lanes == video_phase_lanes ? 1U : (studio.signal.extent[0] + stage.lanes - 1U) / stage.lanes,
        std::clamp(taps, 1.0F, static_cast<float>(video_tap_limit)));
}

auto filmed(const Studio& studio, std::vector<Resource> pictures, const Video_camera& camera) -> Reads {
    return {.resources = std::move(pictures), .records = {signal_at(studio, video_wiring_component, 0U), Record{camera}}};
}

auto driving(Plan& plan, const Studio& studio, const std::vector<Stage>& stages, Resource shown) -> std::vector<Resource> {
    return std::views::indices(std::uint32_t{video_drive_shown} + 1U) | std::views::transform([&](std::uint32_t drive) {
        const auto named = drive != video_drive_none && std::ranges::any_of(stages, [&](const Stage& stage) { return stage.drive == drive; });
        const auto role = std::uint32_t{imaging_video_role_first_drive} + drive - std::uint32_t{video_drive_first};
        const auto light = !named ? Resource::none : drive == video_drive_shown ? shown : plan.required(role, any_picture);
        return light == Resource::none ? Resource::none : plan.run(over("imaging_video_scan", studio.signal), studio.signal, filmed(studio, {light, Resource::none, Resource::none}, {}));
    }) | std::ranges::to<std::vector>();
}

auto passed(Plan& plan, const Studio& studio, const std::vector<Stage>& stages, Resource signal, Resource shown, std::size_t first, imaging_video_role role) -> Resource {
    const auto drives = driving(plan, studio, stages, shown);
    return std::ranges::fold_left(std::views::enumerate(stages), signal, [&](Resource held, const auto& row) {
        const auto& [index, stage] = row;
        const auto place = static_cast<std::size_t>(index);
        std::vector records{signal_at(studio, stage.wiring, first + place)};
        records.append_range(stage.records);
        return plan.run(lined(studio, stage), place + 1U == stages.size() ? as_role(role, studio.signal) : studio.signal, {.resources = {held, drives.at(stage.drive)}, .records = std::move(records)});
    });
}

auto swept(Plan& plan, const Studio& studio, Resource received, Video_wiring wiring, Resource light) -> void {
    const auto lines = studio.signal.extent[1];
    const auto signal = signal_at(studio, wiring, 0U);
    const Record receiver{studio.path.receiver};
    const auto timing = plan.kept(imaging_video_pair_timing, forgetting(plane(scheduling_format_rgba32_float, 3U, lines), until_settled(studio.path.receiver, studio.path.standard.raster)));
    const auto pulses = plan.run(along_lines(studio, "imaging_video_measure", video_lanes, 1U, 1.0F), plane(scheduling_format_rgba32_float, 2U, lines), {.resources = {received}, .records = {signal}});
    plan.update({.function = "imaging_video_lock", .grid = {1U, 1U, 1U}, .group = {1U, 1U, 1U}, .weight = static_cast<float>(lines)},
        timing.next,
        {.resources = {pulses, timing.previous}, .records = {signal, receiver}},
        scheduling_access_written);
    plan.update(over("imaging_video_sweep", studio.picture), light, {.resources = {received, timing.next}, .records = {signal, receiver}}, scheduling_access_written);
}

auto transmitted(Plan& plan, const Studio& studio) -> Sent {
    const auto& [path, signal, picture, frame] = studio;
    const auto route = routed(path);
    const auto kept = [&](bool lasts, imaging_video_pair pair, imaging_video_role role, const scheduling_resource& image) {
        return lasts ? plan.kept(pair, as_role(role, image)) : Kept{.previous = Resource::none, .next = plan.result(role, image)};
    };
    const auto returns = std::ranges::any_of(route.stages, [](const Stage& stage) static { return stage.drive == video_drive_shown; });
    const auto shown = kept(returns, imaging_video_pair_shown, imaging_video_role_shown, picture);
    const auto held = [&](imaging_video_role role, std::invocable auto make) { return plan.holds(role) ? plan.supplied(role, signal) : make(); };
    const auto source = [&] {
        const auto share = std::exp(-period_of(path.standard.raster) / double{path.camera.lag});
        const auto lasting = forgetting(signal, until_faded(share, double{path.standard.gamma} * std::numeric_limits<float>::digits));
        const auto [previous, next] = kept(path.camera.lag > 0.0F, imaging_video_pair_source, imaging_video_role_source, lasting);
        plan.update(over("imaging_video_scan", signal),
            next,
            filmed(studio, {plan.required(imaging_video_role_picture, any_picture), plan.supplied(imaging_video_role_later, any_picture), previous}, path.camera),
            scheduling_access_written);
        return next;
    };
    const auto wire = [&] { return passed(plan, studio, route.stages, held(imaging_video_role_source, source), shown.previous, 1U, imaging_video_role_wire); };
    const auto received = [&] {
        const auto decoder = rewiring(path, path.receiver.decoder, route.wiring, video_wiring_component);
        return passed(plan, studio, decoder, held(imaging_video_role_wire, wire), Resource::none, route.stages.size() + 1U, imaging_video_role_received);
    };
    swept(plan, studio, held(imaging_video_role_received, received), route.wiring, shown.next);
    return {.light = shown.next, .image = picture};
}

// --- [DISPLAY]

auto room_of(const imaging_video& video, const scheduling_request& request, const scheduling_resource& sent) -> Room {
    constexpr auto samples_per_radius = 8.0F;
    constexpr auto narrowest = 16.0F;
    constexpr auto widest = static_cast<float>(display_reduced_columns);
    constexpr auto tallest = static_cast<float>(display_reduced_rows);
    const auto& face = video.display.screen.face;
    const auto& wall = video.display.screen.wall;
    const Tiling faces{.columns = std::max(wall.columns, 1U), .rows = std::max(wall.rows, 1U)};
    const auto pictures = wall.repeated != 0U ? Tiling{.columns = 1U, .rows = 1U} : faces;
    const auto width = face.size.x * static_cast<float>(pictures.columns);
    const auto height = face.size.y * static_cast<float>(pictures.rows);
    const auto& glass = face.glass;
    const auto radius = glass.thickness > 0.0F && glass.index > 1.0F ? 2.0F * glass.thickness / std::sqrt((glass.index * glass.index) - 1.0F) : 0.0F;
    const auto across = std::ceil(std::clamp(samples_per_radius * width / std::max(radius, width / widest), narrowest, widest));
    const auto down = std::round(std::clamp(across * height / width, 1.0F, tallest));
    return {
        .video = video,
        .request = request,
        .faces = faces,
        .pictures = pictures,
        .sent = sent,
        .reduced = plane(scheduling_format_rgba16_float, static_cast<std::uint32_t>(across), static_cast<std::uint32_t>(down))
    };
}

auto averaged(Plan& plan, Resource picture, const scheduling_resource& image, const scheduling_resource& wanted) -> Resource {
    constexpr auto longest_mean = 31U;
    const auto fits = image.extent[0] <= longest_mean * wanted.extent[0] && image.extent[1] <= longest_mean * wanted.extent[1];
    const auto next = fits ? wanted : halved(image);
    const auto reduced =
        plan.run({.function = "imaging_display_respond", .weight = fits ? 64.0F : 4.0F}, next, {.resources = {picture, Resource::none}, .records = {Record{Display_response{}}, Record{0.0F}}});
    return fits ? reduced : averaged(plan, reduced, next, wanted);
}

auto spread(Plan& plan, const Room& room, Resource light) -> Resource {
    return std::ranges::fold_left(std::views::indices(2U), light, [&](Resource held, std::uint32_t axis) {
        return plan.run({.function = "imaging_display_halo", .weight = 1.0F},
            room.reduced,
            {.resources = {held}, .records = {Record{room.video.display.screen}}, .constants = {constant(display_constant_halo_axis, axis)}});
    });
}

auto worn(Plan& plan, const Room& room, Resource light) -> Resource {
    constexpr auto most_across = 2048U;
    const auto& screen = room.video.display.screen;
    const auto stood = [&] {
        const auto width = std::min(room.request.width, most_across);
        const auto height = static_cast<float>(width) * screen.face.size.y * static_cast<float>(room.faces.rows) / (screen.face.size.x * static_cast<float>(room.faces.columns));
        const auto image = plane(scheduling_format_rgba32_float, width, std::max(static_cast<std::uint32_t>(height), 1U));
        const auto dose = plan.kept(imaging_video_pair_dose, forgetting(image, room.video.wear > 0.0F ? std::numeric_limits<double>::infinity() : 0.0));
        plan.update(over("imaging_display_wear", image), dose.next, {.resources = {light, dose.previous}, .records = {Record{screen}, Record{room.video.wear}}}, scheduling_access_written);
        return dose.next;
    };
    return any_set(std::array{screen.life.x, screen.life.y, screen.life.z}) ? stood() : Resource::none;
}

auto lit(Plan& plan, const Room& room, Resource light) -> Lit {
    const auto reduced = averaged(plan, light, room.sent, room.reduced);
    return {.reduced = reduced, .halo = spread(plan, room, reduced), .dose = worn(plan, room, light)};
}

auto look(Plan& plan, const Room& room, const char* function, std::vector<Resource> light, float weight) -> void {
    const auto& display = room.video.display;
    const auto view = display_view_shown(room.video.view, display.screen.rate, room.video.seconds);
    const auto image = plane(scheduling_format_any, room.request.width, room.request.height);
    light.append_range(std::array{plan.supplied(imaging_video_role_tile, any_picture), plan.supplied(imaging_video_role_wall, any_picture)});
    plan.update(over(function, image, weight), plan.result(imaging_video_role_seen, image), {.resources = std::move(light), .records = {Record{display}, Record{view}}}, scheduling_access_written);
}

auto scanned_by_beam(Plan& plan, const Room& room, Resource picture) -> void {
    const auto& beam = room.video.display.beam;
    const Record record{room.video.display};
    const auto [reduced, halo, dose] = lit(plan, room, picture);
    const auto load = beam.swelling > 0.0F || beam.loosening > 0.0F ? plan.run({.function = "imaging_tube_supply",
                                                                                   .grid = {room.pictures.columns, room.pictures.rows, 1U},
                                                                                   .unit = scheduling_unit_groups,
                                                                                   .group = {display_group_lanes, 1U, 1U},
                                                                                   .weight = static_cast<float>(room.reduced.extent[1])},
                                                                          plane(scheduling_format_rgba16_float, room.pictures.columns, room.reduced.extent[1]),
                                                                          {.resources = {reduced}, .records = {record}})
                                                                    : Resource::none;
    const auto lines = plane(scheduling_format_rgba16_float, room.request.width, beam.lines * room.pictures.rows);
    const auto landed = plan.kept(imaging_video_pair_light, plane(scheduling_format_rgba16_float, lines.extent[0], 2U * lines.extent[1]));
    plan.update(over("imaging_tube_beam", lines), landed.next, {.resources = {picture, load}, .records = {record}}, scheduling_access_written);
    look(plan, room, "imaging_tube_face", {landed.next, landed.previous, halo, load, dose}, 1.0F);
}

auto held_by_cells(Plan& plan, const Room& room, Resource picture) -> void {
    const auto& cells = room.video.display.cells;
    const auto [columns, rows] = Tiling{.columns = cells.backlight.columns, .rows = cells.backlight.rows};
    const auto& response = cells.response;
    const auto interval = room.video.interval;
    const auto follows = response.residue > 0.0F || (interval > 0.0F && any_set(std::array{response.rise.x, response.rise.y, response.rise.z, response.fall.x, response.fall.y, response.fall.z}));
    const auto pulses = room.video.view.shutter > 0.0F;
    const auto responded = [&] {
        const auto state = plane(scheduling_format_rgba16_float, room.sent.extent[0], room.sent.extent[1]);
        const auto held = plan.kept(imaging_video_pair_light, forgetting(state, follows ? until_answered(response, interval) : 0.0));
        plan.update(over("imaging_display_respond", room.sent),
            held.next,
            {.resources = {picture, follows ? held.previous : Resource::none}, .records = {Record{response}, Record{interval}}},
            scheduling_access_written);
        return held;
    };
    const auto state = follows || pulses ? responded() : Kept{.previous = Resource::none, .next = Resource::none};
    const auto light = follows ? state.next : picture;
    const auto [reduced, halo, dose] = lit(plan, room, light);
    const auto dimmed = [&] {
        const auto turns = static_cast<float>(room.reduced.extent[0] * room.reduced.extent[1]) / static_cast<float>(columns * rows * display_group_lanes);
        return plan.run({.function = "imaging_panel_zones", .grid = {columns, rows, 1U}, .unit = scheduling_unit_groups, .group = {display_group_lanes, 1U, 1U}, .weight = std::max(turns, 1.0F)},
            plane(scheduling_format_r16_float, columns, rows),
            {.resources = {reduced}});
    };
    const auto zones = columns > 0U && rows > 0U ? dimmed() : Resource::none;
    look(plan, room, "imaging_panel_face", {light, pulses ? state.previous : Resource::none, halo, zones, dose}, 4.0F * static_cast<float>(std::max(room.video.display.screen.layout.count, 1U)));
}

// --- [PLAYBACK]

auto planned(const imaging_video& video, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_video_role_seen};
    const auto given = [&] {
        const auto image = plane(scheduling_format_any, video.width > 0U ? video.width : request.width, video.height > 0U ? video.height : request.height);
        return Sent{.light = plan.required(imaging_video_role_shown, image), .image = image};
    };
    const auto [light, image] = !transmits(video) || plan.holds(imaging_video_role_shown) ? given() : transmitted(plan, studio_of(video));
    const auto shown = [&](const auto& machine) { machine(plan, room_of(video, request, image), light); };
    const auto fitted = [&] { resized(plan, light, image, as_role(imaging_video_role_seen, plan.picture(scheduling_format_any))); };
    !displays(video) ? fitted() : video.display.beam.lines > 0U ? shown(scanned_by_beam) : shown(held_by_cells);
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_video_plan(const imaging_video* video, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    const auto planned = [&] {
        const auto played = resolved(*video);
        return accepted(played).transform([&] { return imaging::planned(played, *request); });
    };
    return scheduling::stated(planned, storage, size, refusal);
}

}
