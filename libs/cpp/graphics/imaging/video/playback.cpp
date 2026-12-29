#include "playback.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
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

#include "displays.h"
#include "graphics/imaging/filters/resizing.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "signals.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::constant;
using scheduling::each_row;
using scheduling::every;
using scheduling::forgetting;
using scheduling::greatest_finite;
using scheduling::handing_on;
using scheduling::Kept;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::until_faded;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto any_picture = standing_whole(plane(scheduling_format_any, 0U, 0U));

// --- [TYPES] ---------------------------------------------------------------------------

struct Stage {
    std::span<const char> function;
    imaging_video_wiring wiring;
    float seconds;
    std::optional<Record> record{};
    imaging_video_drive drive{imaging_video_drive_none};
    scheduling_unit unit{scheduling_unit_groups};
};

struct Route {
    std::vector<Stage> stages;
    imaging_video_wiring wiring;
};

struct Studio {
    std::reference_wrapper<const imaging_video_path> path;
    scheduling_resource signal;
    scheduling_resource picture;
    std::uint32_t frame;
};

struct Sent {
    Resource light;
    scheduling_resource image;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MACHINES]

auto transmits(const imaging_video& video) -> bool { return video.path.standard.raster.lines > 0U; }

auto displays(const imaging_video& video) -> bool { return video.display.screen.face.size.y > 0.0F; }

auto period_of(const imaging_video_raster& raster) -> double { return double{raster.line} * raster.lines; }

auto resolved(const imaging_video& source, const scheduling_request& request) -> imaging_video {
    auto video = source;
    const auto& raster = video.path.standard.raster;
    const auto scanned = [&](imaging_display tube) {
        tube.screen.rate = static_cast<float>(1.0 / period_of(raster));
        tube.beam.lines = raster.active;
        return tube;
    };
    video.view = std::abs(source.view.distance) > 0.0F ? source.view : imaging_display_view(source.display);
    video.display = transmits(source) && source.display.beam.lines.count > 0U ? scanned(source.display) : source.display;
    video.whole = scheduling::whole_of(video, request);
    video.width = source.width > 0U ? source.width : video.whole.x;
    video.height = source.height > 0U ? source.height : video.whole.y;
    return video;
}

// --- [REFUSALS]

auto samples_in_line(const imaging_video_path& path) -> double {
    const auto& carrier = path.standard.carrier;
    return std::ceil((path.samples > 0.0F ? double{path.samples} : 4.0) * carrier.cycles / carrier.run);
}

auto playable(const imaging_video& video) -> std::expected<void, scheduling_refusal> {
    const auto& path = video.path;
    const auto& raster = path.standard.raster;
    const auto fields = imaging_raster_fields(raster.active);
    return every(within_limits(video, path.samples, path.standard.carrier, raster),
        within("path.standard.carrier.run", path.standard.carrier.run, 1.0, std::numeric_limits<std::uint32_t>::max()),
        within("path.samples", samples_in_line(path), imaging_video_lanes, imaging_video_sample_limit),
        within("path.standard.raster.lines", raster.lines, fields, imaging_video_line_limit),
        within("path.standard.raster.active.count", raster.active.count, 1.0, static_cast<double>(raster.lines) - static_cast<double>(fields) * raster.field_sync),
        within("path.standard.raster.picture", double{raster.lead} + double{raster.picture}, 0.0, raster.line),
        each_row(path.links, [](const auto& link, std::uint32_t row) static {
            return every(
                within("path.links.copies", link.copies, 0.0, imaging_video_copy_limit, row), within("path.links.drive", link.drive, imaging_video_drive_none, imaging_video_drive_shown, row));
        }));
}

auto viewable(const imaging_video& video) -> std::expected<void, scheduling_refusal> {
    const auto& screen = video.display.screen;
    return every(within("display.screen.face.size.x", screen.face.size.x, least_normal, greatest_finite),
        within("display.screen.face.size.y", screen.face.size.y, least_normal, greatest_finite),
        within("display.screen.layout.count", screen.layout.count, 0.0, imaging_display_aperture_capacity),
        within("display.beam.lines.count", video.display.beam.lines.count, 0.0, double{imaging_display_line_limit} / imaging_display_pictures(screen.wall).y),
        within_limits(video, video.view.distance, video.view.zoom));
}

auto accepted(const imaging_video& video) -> std::expected<void, scheduling_refusal> {
    const auto path = transmits(video) ? playable(video) : std::expected<void, scheduling_refusal>{};
    return path.and_then([&] { return displays(video) || !transmits(video) ? viewable(video) : std::expected<void, scheduling_refusal>{}; });
}

// --- [STAGES]

auto any_set(std::ranges::input_range auto values) -> bool {
    return std::ranges::any_of(values, [](float value) static { return std::abs(value) > 0.0F; });
}

auto reach(const imaging_video_band& band, float hertz) -> float { return hertz > 0.0F ? std::max(band.lobes, 1.0F) / hertz : 0.0F; }

auto joined(std::vector<Stage> stages, std::same_as<std::vector<Stage>> auto... next) -> std::vector<Stage> {
    (stages.append_range(next | std::views::as_rvalue), ...);
    return stages;
}

auto encoding(const imaging_video_standard& standard, imaging_video_wiring wiring) -> std::vector<Stage> {
    const Stage encode{.function = "imaging_video_encode", .wiring = wiring, .seconds = reach(standard.band, standard.band.chroma.y), .record = Record{standard.band}};
    const Stage phase{.function = "imaging_video_phase", .wiring = wiring, .seconds = 0.0F, .unit = scheduling_unit_simdgroups};
    return standard.carrier.system == imaging_video_color_system_secam && wiring != imaging_video_wiring_component ? std::vector{phase, encode} : std::vector{encode};
}

auto decoding(const imaging_video_decoder& decoder, imaging_video_wiring wiring) -> std::vector<Stage> {
    return {
        {.function = "imaging_video_demodulate", .wiring = wiring, .seconds = reach(decoder.band, decoder.band.chroma.x), .record = Record{decoder}},
        {.function = "imaging_video_decode", .wiring = wiring, .seconds = reach(decoder.band, decoder.band.luma), .record = Record{decoder}}
    };
}

auto rewiring(const imaging_video_path& path, const imaging_video_decoder& decoder, imaging_video_wiring before, imaging_video_wiring after) -> std::vector<Stage> {
    auto component = before == after || before == imaging_video_wiring_component ? std::vector<Stage>{} : decoding(decoder, before);
    return before == after || after == imaging_video_wiring_component ? std::move(component) : joined(std::move(component), encoding(path.standard, after));
}

auto bending(const imaging_video_link& link) -> std::vector<Stage> {
    const auto& patch = link.patch;
    const std::array bends{patch.gain, patch.bias, patch.fold, patch.smear, patch.oscillator, patch.mix, patch.product, patch.key_width, patch.pull};
    const auto tail = std::abs(patch.smear) > 0.0F ? imaging_video_settling * patch.smear_time : 0.0F;
    return any_set(bends) ? std::vector{Stage{.function = "imaging_video_patch", .wiring = link.channel.wiring, .seconds = tail, .record = Record{patch}, .drive = link.drive}} : std::vector<Stage>{};
}

auto transmission(const imaging_video_channel& channel) -> std::vector<Stage> {
    const std::array faults{channel.loss, channel.carrier_noise, channel.noise, channel.bandwidth, channel.echo, channel.beat, channel.hum};
    const auto ringing = channel.bandwidth > 0.0F ? 2.0F / channel.bandwidth : 0.0F;
    return any_set(faults) ? std::vector{Stage{.function = "imaging_video_transmit", .wiring = channel.wiring, .seconds = ringing, .record = Record{channel}}} : std::vector<Stage>{};
}

auto copying(const imaging_video_link& link) -> std::vector<Stage> {
    const auto& tape = link.tape;
    return {
        {.function = "imaging_tape_record", .wiring = imaging_video_wiring_component, .seconds = tape.emphasis_time, .record = Record{tape}, .drive = link.drive},
        {.function = "imaging_tape_play", .wiring = imaging_video_wiring_component, .seconds = imaging_video_settling * tape.emphasis_time, .record = Record{tape}, .drive = link.drive}
    };
}

auto crossed(const imaging_video_path& path, Route before, const imaging_video_link& link) -> Route {
    const auto wiring = link.channel.wiring;
    const auto taped = link.tape.deviation > 0.0F;
    return {
        .stages = joined(std::move(before.stages),
            rewiring(path, path.receiver.decoder, before.wiring, wiring),
            bending(link),
            transmission(link.channel),
            taped ? rewiring(path, link.tape.input, wiring, imaging_video_wiring_component) : std::vector<Stage>{},
            taped ? copying(link) : std::vector<Stage>{}),
        .wiring = taped ? imaging_video_wiring_component : wiring
    };
}

auto routed(const imaging_video_path& path) -> Route {
    auto route = std::ranges::fold_left(path.links, Route{.stages = {}, .wiring = imaging_video_wiring_component}, [&](Route held, const imaging_video_link& link) {
        return std::ranges::fold_left(std::views::indices(link.copies), std::move(held), [&](Route before, std::uint32_t) { return crossed(path, std::move(before), link); });
    });
    const auto last = std::ranges::find_last_if(path.links, [](const imaging_video_link& link) static { return link.copies > 0U; });
    const auto wiring = last.empty() ? imaging_video_wiring_component : last.front().channel.wiring;
    return {.stages = joined(std::move(route.stages), rewiring(path, path.receiver.decoder, route.wiring, wiring)), .wiring = wiring};
}

// --- [EARLIER]

auto until_settled(const imaging_video_receiver& receiver, const imaging_video_raster& raster) -> double {
    constexpr auto settled = 8.0;
    const double fields = imaging_raster_fields(raster.active);
    const auto lines = raster.lines / fields;
    const auto eased = receiver.vertical_flywheel > 0.0F ? std::log(lines) / std::log1p(1.0 / double{receiver.vertical_flywheel})
                                                         : double{imaging_video_pull_in} * lines / std::max(double{receiver.vertical_slip}, 0.0);
    return raster.field_sync > 0U ? std::max({1.0, settled * (1.0 + double{receiver.flywheel}) / raster.lines, eased / fields}) : std::numeric_limits<double>::infinity();
}

auto response_times(const imaging_display_response& response) { return std::array{response.rise.x, response.rise.y, response.rise.z, response.fall.x, response.fall.y, response.fall.z}; }

auto until_answered(const imaging_display_response& response, float interval) -> double {
    constexpr auto half_digits = 11.0;
    const auto lagging = [&](float slowness) { return interval > 0.0F ? std::exp(-double{interval} / std::max(double{slowness}, least_normal)) : 0.0; };
    const auto left = [&](float slowness) { return std::lerp(lagging(slowness), 1.0, double{response.residue}); };
    const auto [fastest, slowest] = std::ranges::minmax(response_times(response));
    return until_faded(std::max(left(slowest), double{response.overdrive} * (1.0 - left(fastest))), half_digits);
}

// --- [SIGNAL]

auto studio_of(const imaging_video& video) -> Studio {
    const auto& path = video.path;
    const auto& raster = path.standard.raster;
    const auto width = samples_in_line(path);
    return {
        .path = path,
        .signal = standing_whole(plane(scheduling_format_rgba32_float, static_cast<std::uint32_t>(width), raster.lines)),
        .picture = standing_whole(plane(scheduling_format_rgba16_float, static_cast<std::uint32_t>(std::ceil(width * double{raster.picture} / double{raster.line})), raster.active.count)),
        .frame = imaging_display_pictures_shown(video.seconds / period_of(raster))
    };
}

auto signal_at(const Studio& studio, imaging_video_wiring wiring, std::size_t place) -> Record {
    return Record{imaging_video_signal{.standard = studio.path.get().standard, .wiring = wiring, .frame = studio.frame, .place = static_cast<std::uint32_t>(place), .seed = studio.path.get().seed}};
}

auto over(std::span<const char> function, const scheduling_resource& image) -> scheduling_pass {
    return {.function = function.data(), .grid = {image.extent[0], image.extent[1], 1U}, .cut = scheduling_axis_flags_all};
}

auto along_lines(const Studio& studio, std::span<const char> function, std::uint32_t groups, scheduling_unit unit = scheduling_unit_groups, float weight = 1.0F) -> scheduling_pass {
    return {
        .function = function.data(),
        .grid = {groups, studio.signal.extent[1], 1U},
        .unit = unit,
        .group = {unit == scheduling_unit_groups ? std::uint32_t{imaging_video_lanes} : 0U, 1U, 1U},
        .cut = scheduling_axis_flags_y,
        .weight = weight
    };
}

auto lined(const Studio& studio, const Stage& stage) -> scheduling_pass {
    const auto taps = stage.seconds * static_cast<float>(studio.signal.extent[0]) / studio.path.get().standard.raster.line;
    const auto groups = stage.unit == scheduling_unit_groups ? (studio.signal.extent[0] + imaging_video_lanes - 1U) / imaging_video_lanes : 1U;
    return along_lines(studio, stage.function, groups, stage.unit, std::clamp(taps, 1.0F, static_cast<float>(imaging_video_tap_limit)));
}

auto filmed(const Studio& studio, std::vector<Resource> pictures, const imaging_video_camera& camera) -> Reads {
    return {.resources = std::move(pictures), .records = {signal_at(studio, imaging_video_wiring_component, 0U), Record{camera}}};
}

auto driving(Plan& plan, const Studio& studio, const std::vector<Stage>& stages, Resource shown) -> std::vector<Resource> {
    return std::views::indices(std::uint32_t{imaging_video_drive_shown} + 1U) | std::views::transform([&](std::uint32_t drive) {
        const auto named = drive != imaging_video_drive_none && std::ranges::any_of(stages, [&](const Stage& stage) { return stage.drive == drive; });
        const auto role = std::uint32_t{imaging_video_role_first_drive} + drive - std::uint32_t{imaging_video_drive_first};
        const auto light = !named ? Resource::none : drive == imaging_video_drive_shown ? shown : plan.required(role, any_picture);
        return light == Resource::none ? Resource::none : plan.run({.function = "imaging_video_scan"}, studio.signal, filmed(studio, {light, Resource::none, Resource::none}, {}));
    }) | std::ranges::to<std::vector>();
}

auto passed(Plan& plan, const Studio& studio, const std::vector<Stage>& stages, Resource signal, Resource shown, std::size_t first, imaging_video_role role) -> Resource {
    const auto drives = driving(plan, studio, stages, shown);
    return std::ranges::fold_left(std::views::enumerate(stages), signal, [&](Resource held, const auto& row) {
        const auto& [index, stage] = row;
        const auto place = static_cast<std::size_t>(index);
        std::vector records{signal_at(studio, stage.wiring, first + place)};
        records.append_range(stage.record);
        return plan.run(lined(studio, stage), place + 1U == stages.size() ? as_role(role, studio.signal) : studio.signal, {.resources = {held, drives[stage.drive]}, .records = std::move(records)});
    });
}

auto swept(Plan& plan, const Studio& studio, Resource received, imaging_video_wiring wiring, Resource light) -> void {
    const auto lines = studio.signal.extent[1];
    const auto signal = signal_at(studio, wiring, 0U);
    const Record receiver{studio.path.get().receiver};
    const auto timing = plan.kept(
        imaging_video_pair_timing, forgetting(standing_whole(plane(scheduling_format_rgba32_float, 3U, lines)), until_settled(studio.path.get().receiver, studio.path.get().standard.raster)));
    const auto pulses = plan.run(along_lines(studio, "imaging_video_measure", 1U), standing_whole(plane(scheduling_format_rgba32_float, 2U, lines)), {.resources = {received}, .records = {signal}});
    plan.update({.function = "imaging_video_lock", .grid = {1U, 1U, 1U}, .group = {1U, 1U, 1U}, .weight = static_cast<float>(lines)},
        timing.next,
        {.resources = {pulses, timing.previous}, .records = {signal, receiver}},
        scheduling_access_written);
    plan.update(over("imaging_video_sweep", studio.picture), light, {.resources = {received, timing.next}, .records = {signal, receiver}}, scheduling_access_written);
}

auto transmitted(Plan& plan, const Studio& studio) -> Sent {
    const auto& [source_path, signal, picture, frame] = studio;
    const auto& path = source_path.get();
    const auto route = routed(path);
    const auto kept = [&](bool lasts, imaging_video_pair pair, imaging_video_role role, const scheduling_resource& image) {
        return lasts ? plan.kept(pair, as_role(role, image)) : Kept{.previous = Resource::none, .next = plan.result(role, image)};
    };
    const auto returns = std::ranges::any_of(route.stages, [](const Stage& stage) static { return stage.drive == imaging_video_drive_shown; });
    const auto shown = kept(returns, imaging_video_pair_shown, imaging_video_role_shown, picture);
    const auto held = [&](imaging_video_role role, std::invocable auto make) { return plan.holds(role) ? plan.supplied(role, signal) : make(); };
    const auto source = [&] {
        const auto share = path.camera.lag > 0.0F ? std::exp(-period_of(path.standard.raster) / double{path.camera.lag}) : 0.0;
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
        const auto decoder = rewiring(path, path.receiver.decoder, route.wiring, imaging_video_wiring_component);
        return passed(plan, studio, decoder, held(imaging_video_role_wire, wire), Resource::none, route.stages.size() + 1U, imaging_video_role_received);
    };
    swept(plan, studio, held(imaging_video_role_received, received), route.wiring, shown.next);
    return {.light = shown.next, .image = picture};
}

// --- [DISPLAY]

auto reduced_image(const imaging_display_screen& screen) -> scheduling_resource {
    constexpr auto samples_per_radius = 8.0F;
    constexpr auto narrowest = 16.0F;
    constexpr auto widest = static_cast<float>(imaging_display_reduced_columns);
    const auto pictures = imaging_display_pictures(screen.wall);
    const auto width = screen.face.size.x * static_cast<float>(pictures.x);
    const auto height = screen.face.size.y * static_cast<float>(pictures.y);
    const auto across = std::ceil(std::clamp(samples_per_radius * width / std::max(imaging_display_halo_radius(screen.face.glass), width / widest), narrowest, widest));
    const auto down = std::round(std::clamp(across * height / width, 1.0F, static_cast<float>(imaging_display_reduced_rows)));
    return standing_whole(plane(scheduling_format_rgba16_float, static_cast<std::uint32_t>(across), static_cast<std::uint32_t>(down)));
}

auto responded(Plan& plan, const imaging_video& video, const Sent& sent) -> Kept {
    const auto& response = video.display.cells.response;
    const auto pulses = video.view.shutter > 0.0F;
    const auto follows = response.residue > 0.0F || (video.interval > 0.0F && any_set(response_times(response)));
    const auto state = [&] {
        const auto image = standing_whole(plane(scheduling_format_rgba16_float, sent.image.extent[0], sent.image.extent[1]));
        const auto held = plan.kept(imaging_video_pair_light, forgetting(image, follows ? until_answered(response, video.interval) : 0.0));
        plan.update(over("imaging_display_respond", image),
            held.next,
            {.resources = {sent.light, follows ? held.previous : Resource::none}, .records = {Record{response}, Record{video.interval}}},
            scheduling_access_written);
        return Kept{.previous = pulses ? held.previous : Resource::none, .next = held.next};
    };
    return follows || pulses ? state() : Kept{.previous = Resource::none, .next = sent.light};
}

auto landed(Plan& plan, const imaging_video& video, Resource light, Resource supply) -> Kept {
    const auto lines = plane(scheduling_format_rgba16_float, video.whole.x, video.display.beam.lines.count * imaging_display_pictures(video.display.screen.wall).y);
    const auto beam = plan.kept(imaging_video_pair_light, standing_whole(plane(lines.format, lines.extent[0], 2U * lines.extent[1])));
    plan.update(over("imaging_tube_beam", lines), beam.next, {.resources = {light, supply}, .records = {Record{video.display}}}, scheduling_access_written);
    return beam;
}

auto worn(Plan& plan, const imaging_video& video, Resource light) -> Resource {
    constexpr auto most_across = 2048U;
    const auto& screen = video.display.screen;
    const auto stood = [&] {
        const auto faces = imaging_display_faces(screen.wall);
        const auto width = std::min(video.whole.x, most_across);
        const auto height = static_cast<float>(width) * screen.face.size.y * static_cast<float>(faces.y) / (screen.face.size.x * static_cast<float>(faces.x));
        const auto image = standing_whole(plane(scheduling_format_rgba32_float, width, std::max(static_cast<std::uint32_t>(height), 1U)));
        const auto dose = plan.kept(imaging_video_pair_dose, video.wear > 0.0F ? image : handing_on(image));
        plan.update(over("imaging_display_wear", image), dose.next, {.resources = {light, dose.previous}, .records = {Record{screen}, Record{video.wear}}}, scheduling_access_written);
        return dose.next;
    };
    return any_set(std::array{screen.life.x, screen.life.y, screen.life.z}) ? stood() : Resource::none;
}

auto spread(Plan& plan, const imaging_display_screen& screen, const scheduling_resource& image, Resource light) -> Resource {
    return std::ranges::fold_left(std::views::indices(2U), light, [&](Resource held, std::uint32_t axis) {
        return plan.run({.function = "imaging_display_halo"}, image, {.resources = {held}, .records = {Record{screen}}, .constants = {constant(imaging_display_constant_halo_axis, axis)}});
    });
}

auto supplied(Plan& plan, const imaging_display& display, const scheduling_resource& image, Resource light) -> Resource {
    const auto grouped = [&](const char* function, std::uint32_t columns, std::uint32_t rows, const scheduling_resource& made, std::vector<Record> records) {
        const auto texels = static_cast<float>(std::uint64_t{image.extent[0]} * image.extent[1]) / static_cast<float>(std::uint64_t{columns} * rows);
        return plan.run({.function = function, .grid = {columns, rows, 1U}, .unit = scheduling_unit_simdgroups, .weight = std::max(texels, 1.0F)},
            standing_whole(made),
            {.resources = {light}, .records = std::move(records)});
    };
    const auto& zones = display.cells.backlight;
    const auto pictures = imaging_display_pictures(display.screen.wall);
    const auto drawn = [&] { return grouped("imaging_tube_supply", pictures.x, pictures.y, plane(scheduling_format_rgba16_float, pictures.x, image.extent[1]), {Record{display}}); };
    const auto dimmed = [&] { return grouped("imaging_panel_zones", zones.columns, zones.rows, plane(scheduling_format_r16_float, zones.columns, zones.rows), {}); };
    return display.beam.lines.count > 0U           ? any_set(std::array{display.beam.swelling, display.beam.loosening}) ? drawn() : Resource::none
           : zones.columns > 0U && zones.rows > 0U ? dimmed()
                                                   : Resource::none;
}

auto shown(Plan& plan, const imaging_video& video, const Sent& sent) -> void {
    const auto& display = video.display;
    const auto scanned = display.beam.lines.count > 0U;
    const auto cells = scanned ? Kept{.previous = Resource::none, .next = sent.light} : responded(plan, video, sent);
    const auto image = reduced_image(display.screen);
    const auto reduced = resized(plan, cells.next, sent.image, image);
    const auto supply = supplied(plan, display, image, reduced);
    const auto [previous, next] = scanned ? landed(plan, video, cells.next, supply) : cells;
    plan.output({.function = "imaging_display_seen", .weight = scanned ? 1.0F : 4.0F * static_cast<float>(std::max(display.screen.layout.count, 1U))},
        as_role(imaging_video_role_seen, plan.picture(scheduling_format_any)),
        {.resources =
                {next,
                    previous,
                    spread(plan, display.screen, image, reduced),
                    supply,
                    worn(plan, video, cells.next),
                    plan.supplied(imaging_video_role_tile, any_picture),
                    plan.supplied(imaging_video_role_wall, any_picture)},
            .records = {Record{display}, Record{imaging_display_viewing_shown(video.view, display.screen.rate, video.seconds)}, Record{video.origin, video.whole}},
            .constants = {constant(imaging_display_constant_scanned, scanned)}});
}

// --- [PLAYBACK]

auto planned(const imaging_video& video, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_video_role_seen};
    const auto given = [&] {
        const auto image = transmits(video) ? studio_of(video).picture : standing_whole(plane(scheduling_format_any, video.width, video.height));
        return Sent{.light = plan.required(imaging_video_role_shown, image), .image = image};
    };
    const auto sent = !transmits(video) || plan.holds(imaging_video_role_shown) ? given() : transmitted(plan, studio_of(video));
    const auto fitted = [&] {
        plan.deliver(imaging_video_role_seen, resized(plan, sent.light, sent.image, as_role(imaging_video_role_seen, plan.picture(scheduling_format_any)), video.origin, video.whole));
    };
    displays(video) ? shown(plan, video, sent) : fitted();
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_video_plan(const imaging_video* video, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    const auto planned = [&] {
        const auto played = resolved(*video, *request);
        return every(scheduling::sized(*request), scheduling::inside_whole(played, *request), accepted(played)).transform([&] { return imaging::planned(played, *request); });
    };
    return scheduling::stated(planned, storage, size, refusal);
}

}
