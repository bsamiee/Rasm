#include "playback.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/filters/resizing.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "displays.h"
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
using scheduling::includes;
using scheduling::Kept;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::role_mask;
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
    float seconds{};
    imaging_video_drive drive{imaging_video_drive_none};
    scheduling_unit unit{scheduling_unit_groups};
};

struct Studio {
    std::reference_wrapper<const imaging_video_path> path;
    scheduling_resource signal;
    scheduling_resource picture;
    std::uint32_t frame;

    auto reads(std::vector<Resource> resources, imaging_video_wiring wiring, std::uint32_t place, const auto&... settings) const -> Reads {
        Reads input{.resources = std::move(resources)};
        input.records.reserve(1U + sizeof...(settings));
        input.records.emplace_back(imaging_video_signal{.standard = path.get().standard, .wiring = wiring, .frame = frame, .place = place, .seed = path.get().seed});
        (input.records.emplace_back(settings), ...);
        return input;
    }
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
    const auto& raster = source.path.standard.raster;
    const auto& tube = source.display;
    const bool scanned = transmits(source) && tube.beam.lines.count > 0U;
    auto video = source;
    video.view = std::abs(source.view.distance) > 0.0F ? source.view : imaging_display_view(tube);
    video.display.screen.rate = scanned ? static_cast<float>(1.0 / period_of(raster)) : tube.screen.rate;
    video.display.beam.lines = scanned ? raster.active : tube.beam.lines;
    video.whole = scheduling::whole_of(source, request);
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
    return every(within_limits(video, path.samples, path.standard.carrier, raster, path.standard.gamma, path.receiver.gamma),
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

auto viewable(const imaging_video& video, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& screen = video.display.screen;
    const auto& cells = video.display.cells;
    const bool panel = video.display.beam.lines.count == 0U;
    const bool tiled = includes(request.held, imaging_video_role_tile);
    const bool openings = screen.layout.count > 0U && !tiled;
    const bool pitched = tiled || openings || (panel && (cells.dither > 0.0F || cells.stuck > 0.0F || cells.capsule > 0.0F));
    const auto accepted = std::expected<void, scheduling_refusal>{};
    return every(within("display.screen.face.size.x", screen.face.size.x, least_normal, greatest_finite),
        within("display.screen.face.size.y", screen.face.size.y, least_normal, greatest_finite),
        within("display.screen.layout.count", screen.layout.count, 0.0, imaging_display_aperture_capacity),
        pitched ? every(within_limits(video, screen.layout.aspect), within("display.screen.pitch", screen.pitch, least_normal, greatest_finite)) : accepted,
        panel && cells.levels > 1.0F ? within_limits(video, cells.gamma) : accepted,
        panel && openings && cells.core.x > 0.0F ? within("display.cells.core.y", cells.core.y, least_normal, greatest_finite) : accepted,
        within("display.beam.lines.count", video.display.beam.lines.count, 0.0, double{imaging_display_line_limit} / imaging_display_pictures(screen.wall).y),
        within_limits(video, video.view.distance, video.view.zoom));
}

auto accepted(const imaging_video& video, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto path = transmits(video) ? playable(video) : std::expected<void, scheduling_refusal>{};
    return path.and_then([&] { return displays(video) || !transmits(video) ? viewable(video, request) : std::expected<void, scheduling_refusal>{}; });
}

// --- [STAGES]

auto any_set(std::ranges::input_range auto values) -> bool {
    return std::ranges::any_of(values, [](float value) static { return std::abs(value) > 0.0F; });
}

auto reach(const imaging_video_band& band, float hertz) -> float { return hertz > 0.0F ? std::max(band.lobes, 1.0F) / hertz : 0.0F; }

auto rewire(const imaging_video_standard& standard, const imaging_video_decoder& decoder, imaging_video_wiring before, imaging_video_wiring after, const auto& send) -> void {
    const bool crossed = before != after;
    const bool decode = crossed && before != imaging_video_wiring_component;
    const bool encode = crossed && after != imaging_video_wiring_component;
    send(decode, {.function = "imaging_video_demodulate", .wiring = before, .seconds = reach(decoder.band, decoder.band.chroma.x)}, decoder);
    send(decode, {.function = "imaging_video_decode", .wiring = before, .seconds = reach(decoder.band, decoder.band.luma)}, decoder);
    send(encode && standard.carrier.system == imaging_video_color_system_secam, {.function = "imaging_video_phase", .wiring = after, .unit = scheduling_unit_simdgroups});
    send(encode, {.function = "imaging_video_encode", .wiring = after, .seconds = reach(standard.band, standard.band.chroma.y)}, standard.band);
}

auto bends(const imaging_video_patch& patch) -> bool {
    return any_set(std::array{patch.gain, patch.bias, patch.fold, patch.smear, patch.oscillator, patch.mix, patch.product, patch.key_width, patch.pull});
}

auto routed(const imaging_video_path& path, std::ranges::input_range auto& links, imaging_video_wiring output, const auto& send) -> void {
    auto recorded = imaging_video_wiring_component;
    std::ranges::for_each(links, [&](const imaging_video_link& link) {
        const auto& [patch, channel, tape, drive, copies] = link;
        const auto wiring = channel.wiring;
        const bool taped = tape.deviation > 0.0F;
        const auto before = std::exchange(recorded, taped ? imaging_video_wiring_component : wiring);
        const bool patched = bends(patch);
        const auto loses = any_set(std::array{channel.loss, channel.carrier_noise, channel.noise, channel.bandwidth, channel.echo, channel.beat, channel.hum});
        const auto tail = std::abs(patch.smear) > 0.0F ? imaging_video_settling * patch.smear_time : 0.0F;
        const auto ringing = channel.bandwidth > 0.0F ? 2.0F / channel.bandwidth : 0.0F;
        std::ranges::for_each(std::views::indices(copies), [&](std::uint32_t copy) {
            rewire(path.standard, path.receiver.decoder, copy == 0U ? before : recorded, wiring, send);
            send(patched, {.function = "imaging_video_patch", .wiring = wiring, .seconds = tail, .drive = drive}, patch);
            send(loses, {.function = "imaging_video_transmit", .wiring = wiring, .seconds = ringing}, channel);
            rewire(path.standard, tape.input, wiring, recorded, send);
            send(taped, {.function = "imaging_tape_record", .wiring = recorded, .seconds = tape.emphasis_time, .drive = drive}, tape);
            send(taped, {.function = "imaging_tape_play", .wiring = recorded, .seconds = imaging_video_settling * tape.emphasis_time, .drive = drive}, tape);
        });
    });
    rewire(path.standard, path.receiver.decoder, recorded, output, send);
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

auto swept(Plan& plan, const Studio& studio, Resource received, imaging_video_wiring wiring, Resource light) -> void {
    const auto lines = studio.signal.extent[1];
    const auto& path = studio.path.get();
    const auto state = standing_whole(plane(scheduling_format_rgba32_float, 3U, std::max(lines, 2U)));
    const auto timing = plan.kept(imaging_video_pair_timing, forgetting(state, until_settled(path.receiver, path.standard.raster)));
    const auto pulses = plan.run(along_lines(studio, "imaging_video_measure", 1U), standing_whole(plane(scheduling_format_rgba32_float, 2U, lines)), studio.reads({received}, wiring, 0U));
    plan.update({.function = "imaging_video_lock", .grid = {1U, 1U, 1U}, .group = {1U, 1U, 1U}, .weight = static_cast<float>(lines)},
        timing.next,
        studio.reads({pulses, timing.previous}, wiring, 0U, path.receiver),
        scheduling_access_written);
    plan.update({.function = "imaging_video_sweep"}, light, studio.reads({received, timing.next}, wiring, 0U, path.receiver), scheduling_access_written);
}

auto transmitted(Plan& plan, const Studio& studio) -> Sent {
    const auto& path = studio.path.get();
    const auto& signal = studio.signal;
    auto links = std::views::filter(path.links, [](const imaging_video_link& link) static { return link.copies > 0U; });
    const auto wiring = links.empty() ? imaging_video_wiring_component : links.back().channel.wiring;
    const auto driven = [](const imaging_video_link& link) static { return link.drive != imaging_video_drive_none && (link.tape.deviation > 0.0F || bends(link.patch)); };
    const auto used = role_mask(links | std::views::filter(driven) | std::views::transform(&imaging_video_link::drive));
    const auto kept = [&](bool lasts, imaging_video_pair pair, imaging_video_role role, const scheduling_resource& image) {
        return lasts ? plan.kept(pair, as_role(role, image)) : Kept{.previous = Resource::none, .next = plan.result(role, image)};
    };
    const auto shown = kept(includes(used, imaging_video_drive_shown), imaging_video_pair_shown, imaging_video_role_shown, studio.picture);
    const auto held = [&](imaging_video_role role, std::invocable auto make) { return plan.holds(role) ? plan.required(role, signal) : make(); };
    const auto source = [&] {
        const bool lasts = path.camera.lag > 0.0F;
        const auto share = lasts ? std::exp(-period_of(path.standard.raster) / double{path.camera.lag}) : 0.0;
        const auto lasting = forgetting(signal, until_faded(share, double{path.standard.gamma} * std::numeric_limits<float>::digits));
        const auto [previous, next] = kept(lasts, imaging_video_pair_source, imaging_video_role_source, lasting);
        plan.update({.function = "imaging_video_scan"},
            next,
            studio.reads({plan.required(imaging_video_role_picture, any_picture), plan.supplied(imaging_video_role_later, any_picture), previous}, imaging_video_wiring_component, 0U, path.camera),
            scheduling_access_written);
        return next;
    };
    const auto received = [&] {
        std::array<Resource, std::uint32_t{imaging_video_drive_shown} + 1U> drives{};
        auto picture = Resource::none;
        std::uint32_t place{1U};
        const auto send = [&](bool active, const Stage& stage, const auto&... settings) {
            const auto next = [&] {
                const auto taps = stage.seconds * static_cast<float>(signal.extent[0]) / path.standard.raster.line;
                const auto groups = stage.unit == scheduling_unit_groups ? (signal.extent[0] + imaging_video_lanes - 1U) / imaging_video_lanes : 1U;
                const auto pass = along_lines(studio, stage.function, groups, stage.unit, std::clamp(taps, 1.0F, static_cast<float>(imaging_video_tap_limit)));
                return plan.run(pass, signal, studio.reads({picture, drives[stage.drive]}, stage.wiring, place++, settings...));
            };
            picture = active ? next() : picture;
        };
        const auto delivered = [&](imaging_video_role role) { return plan.delivered(role, picture, [&] { return resized(plan, picture, signal, as_role(role, signal)); }); };
        const auto wired = [&] {
            picture = held(imaging_video_role_source, source);
            const auto names = std::views::iota(std::uint32_t{imaging_video_drive_first}, static_cast<std::uint32_t>(drives.size()));
            std::ranges::for_each(names | std::views::filter([&](std::uint32_t drive) { return includes(used, drive); }), [&](std::uint32_t drive) {
                const auto target = std::uint32_t{imaging_video_role_first_drive} + drive - std::uint32_t{imaging_video_drive_first};
                const auto light = drive == imaging_video_drive_shown ? shown.previous : plan.required(target, any_picture);
                const auto scan = [&] {
                    return plan.run({.function = "imaging_video_scan"}, signal, studio.reads({light, Resource::none, Resource::none}, imaging_video_wiring_component, 0U, imaging_video_camera{}));
                };
                drives[drive] = light == Resource::none ? Resource::none : scan();
            });
            routed(path, links, wiring, send);
            return delivered(imaging_video_role_wire);
        };
        const auto skipped = [&] {
            routed(path, links, wiring, [&](bool active, const Stage&, const auto&...) { place += static_cast<std::uint32_t>(active); });
            return plan.required(imaging_video_role_wire, signal);
        };
        picture = plan.holds(imaging_video_role_wire) ? skipped() : wired();
        rewire(path.standard, path.receiver.decoder, wiring, imaging_video_wiring_component, send);
        return delivered(imaging_video_role_received);
    };
    swept(plan, studio, held(imaging_video_role_received, received), wiring, shown.next);
    return {.light = shown.next, .image = studio.picture};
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
        plan.update({.function = "imaging_display_respond"},
            held.next,
            {.resources = {sent.light, follows ? held.previous : Resource::none}, .records = {Record{response}, Record{video.interval}}},
            scheduling_access_written);
        return Kept{.previous = pulses ? held.previous : Resource::none, .next = held.next};
    };
    return follows || pulses ? state() : Kept{.previous = Resource::none, .next = sent.light};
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
        plan.update({.function = "imaging_display_wear"}, dose.next, {.resources = {light, dose.previous}, .records = {Record{screen}, Record{video.wear}}}, scheduling_access_written);
        return dose.next;
    };
    return any_set(std::array{screen.life.x, screen.life.y, screen.life.z}) ? stood() : Resource::none;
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
    const auto landed = [&] {
        const auto lines = plane(scheduling_format_rgba16_float, video.whole.x, display.beam.lines.count * imaging_display_pictures(display.screen.wall).y);
        const auto beam = plan.kept(imaging_video_pair_light, standing_whole(plane(lines.format, lines.extent[0], 2U * lines.extent[1])));
        plan.update(Plan::spread_over({.function = "imaging_tube_beam"}, lines), beam.next, {.resources = {cells.next, supply}, .records = {Record{display}}}, scheduling_access_written);
        return beam;
    };
    const auto halo = std::ranges::fold_left(std::views::indices(2U), reduced, [&](Resource held, std::uint32_t axis) {
        return plan.run({.function = "imaging_display_halo"}, image, {.resources = {held}, .records = {Record{display.screen}}, .constants = {constant(imaging_display_constant_halo_axis, axis)}});
    });
    const auto [previous, next] = scanned ? landed() : cells;
    plan.output({.function = "imaging_display_seen", .weight = scanned ? 1.0F : 4.0F * static_cast<float>(std::max(display.screen.layout.count, 1U))},
        as_role(imaging_video_role_seen, plan.picture()),
        {.resources = {next, previous, halo, supply, worn(plan, video, cells.next), plan.supplied(imaging_video_role_tile, any_picture), plan.supplied(imaging_video_role_wall, any_picture)},
            .records = {Record{display}, Record{imaging_display_viewing_shown(video.view, display.screen.rate, video.seconds)}, Record{video.origin, video.whole}},
            .constants = {constant(imaging_display_constant_scanned, scanned)}});
}

// --- [PLAYBACK]

auto planned(const imaging_video& source, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto video = resolved(source, request);
    return every(scheduling::sized(request), scheduling::inside_whole(video, request), accepted(video, request)).transform([&] {
        Plan plan{request, imaging_video_role_seen};
        const auto given = [&] {
            const auto image = transmits(video) ? studio_of(video).picture : standing_whole(plane(scheduling_format_any, video.width, video.height));
            return Sent{.light = plan.required(imaging_video_role_shown, image), .image = image};
        };
        const auto sent = !transmits(video) || plan.holds(imaging_video_role_shown) ? given() : transmitted(plan, studio_of(video));
        const auto fitted = [&] { plan.deliver(imaging_video_role_seen, resized(plan, sent.light, sent.image, as_role(imaging_video_role_seen, plan.picture()), video.origin, video.whole)); };
        displays(video) ? shown(plan, video, sent) : fitted();
        return plan;
    });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_video, imaging_video, video)

}
