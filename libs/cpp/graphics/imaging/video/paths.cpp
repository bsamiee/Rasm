#include "paths.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "signals.h"
#include "tapes.h"

using graphics::scheduling::as_role;
using graphics::scheduling::Kept;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reads;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::within;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto settling = 4.2F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Stage {
    const char* function;
    std::uint32_t lanes;
    Video_wiring wiring;
    float seconds;
    Video_drive drive;
    std::vector<Record> records;
};

struct Route {
    std::vector<Stage> stages;
    Video_wiring wiring;
};

struct Studio {
    const Video_path& path;
    const scheduling_request& request;
    scheduling_resource signal;
    std::uint32_t frame;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto samples_in_line(const Video_path& path) -> double {
    const auto& carrier = path.standard.carrier;
    return std::ceil((path.samples > 0.0F ? double{path.samples} : 4.0) * carrier.cycles / carrier.run);
}

auto accepted(const Video_path& path) -> std::expected<void, scheduling_refusal> {
    const auto& raster = path.standard.raster;
    const auto fields = raster.scan == video_scan_mode_progressive ? 1U : 2U;
    return within("standard.carrier.run", path.standard.carrier.run, 1.0, std::numeric_limits<std::uint32_t>::max())
        .and_then([&] { return within("samples", samples_in_line(path), video_lanes, video_sample_limit); })
        .and_then([&] { return within("standard.raster.lines", raster.lines, 1.0, video_line_limit); })
        .and_then([&] { return within("standard.raster.active", raster.active, 1.0, static_cast<double>(raster.lines) - static_cast<double>(fields * raster.field_sync)); })
        .and_then([&] { return within("standard.raster.picture", double{raster.lead} + double{raster.picture}, 0.0, raster.line); })
        .and_then([&] {
            return std::ranges::fold_left(std::views::enumerate(path.links), std::expected<void, scheduling_refusal>{}, [](const auto& held, const auto& row) static {
                const auto& [index, link] = row;
                return held.and_then([&] { return within("links.copies", link.copies, 0.0, video_copy_limit, static_cast<std::uint32_t>(index)); });
            });
        });
}

// --- [STAGES]

auto reach(const Video_band& band, float hertz) -> float { return hertz > 0.0F ? std::max(band.lobes, 1.0F) / hertz : 0.0F; }

auto joined(std::vector<Stage> stages, std::vector<Stage> next) -> std::vector<Stage> {
    stages.append_range(std::move(next) | std::views::as_rvalue);
    return stages;
}

auto encoding(const Video_standard& standard, Video_wiring wiring) -> std::vector<Stage> {
    const Stage encode{
        .function = "imaging_video_encode", .lanes = video_lanes, .wiring = wiring, .seconds = reach(standard.source, standard.source.chroma.y), .drive = video_drive_none, .records = {}
    };
    const Stage phase{.function = "imaging_video_phase", .lanes = video_phase_lanes, .wiring = wiring, .seconds = 0.0F, .drive = video_drive_none, .records = {}};
    return standard.carrier.system == video_color_system_secam && wiring != video_wiring_component ? std::vector{phase, encode} : std::vector{encode};
}

auto decoding(const Video_decoder& decoder, Video_wiring wiring) -> std::vector<Stage> {
    return {
        {.function = "imaging_video_demodulate",
            .lanes = video_lanes,
            .wiring = wiring,
            .seconds = reach(decoder.band, decoder.band.chroma.x),
            .drive = video_drive_none,
            .records = {Record{decoder}}},
        {.function = "imaging_video_decode", .lanes = video_lanes, .wiring = wiring, .seconds = reach(decoder.band, decoder.band.luma), .drive = video_drive_none, .records = {Record{decoder}}}
    };
}

auto rewiring(const Video_path& path, const Video_decoder& decoder, Video_wiring before, Video_wiring after) -> std::vector<Stage> {
    const auto component = before == after || before == video_wiring_component ? std::vector<Stage>{} : decoding(decoder, before);
    return before == after || after == video_wiring_component ? component : joined(component, encoding(path.standard, after));
}

auto bending(const Video_link& link) -> std::vector<Stage> {
    const auto& patch = link.patch;
    const std::array bends{patch.gain, patch.bias, patch.fold, patch.smear, patch.oscillator, patch.mix, patch.product, patch.key_width, patch.pull};
    const Stage bend{
        .function = "imaging_video_patch",
        .lanes = video_lanes,
        .wiring = link.channel.wiring,
        .seconds = std::abs(patch.smear) > 0.0F ? settling * patch.smear_time : 0.0F,
        .drive = link.drive,
        .records = {Record{patch}}
    };
    return std::ranges::any_of(bends, [](float value) static { return std::abs(value) > 0.0F; }) ? std::vector{bend} : std::vector<Stage>{};
}

auto transmission(const Video_channel& channel) -> std::vector<Stage> {
    const std::array faults{channel.loss, channel.carrier_noise, channel.noise, channel.bandwidth, channel.echo, channel.beat, channel.hum};
    const Stage transmit{
        .function = "imaging_video_transmit",
        .lanes = video_lanes,
        .wiring = channel.wiring,
        .seconds = channel.bandwidth > 0.0F ? 2.0F / channel.bandwidth : 0.0F,
        .drive = video_drive_none,
        .records = {Record{channel}}
    };
    return std::ranges::any_of(faults, [](float value) static { return std::abs(value) > 0.0F; }) ? std::vector{transmit} : std::vector<Stage>{};
}

auto copying(const Video_link& link) -> std::vector<Stage> {
    return {
        {.function = "imaging_tape_record", .lanes = video_lanes, .wiring = video_wiring_component, .seconds = link.tape.emphasis_time, .drive = link.drive, .records = {Record{link.tape}}},
        {.function = "imaging_tape_play", .lanes = video_lanes, .wiring = video_wiring_component, .seconds = settling * link.tape.emphasis_time, .drive = link.drive, .records = {Record{link.tape}}}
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

// --- [PASSES]

auto signal_at(const Studio& studio, Video_wiring wiring, std::size_t place) -> Record {
    return Record{Video_signal{.standard = studio.path.standard, .wiring = wiring, .frame = studio.frame, .place = static_cast<std::uint32_t>(place), .seed = studio.path.seed}};
}

auto lined(const Studio& studio, const Stage& stage) -> scheduling_pass {
    const auto groups = stage.lanes == video_phase_lanes ? 1U : (studio.signal.extent[0] + stage.lanes - 1U) / stage.lanes;
    const auto taps = stage.seconds * static_cast<float>(studio.signal.extent[0]) / studio.path.standard.raster.line;
    return {
        .function = stage.function,
        .grid = {groups, studio.signal.extent[1], 1U},
        .unit = scheduling_unit_groups,
        .group = {stage.lanes, 1U, 1U},
        .cut = scheduling_axis_flags_y,
        .weight = std::clamp(taps, 1.0F, static_cast<float>(video_tap_limit))
    };
}

auto scan(const Studio& studio) -> scheduling_pass {
    return {.function = "imaging_video_scan", .grid = {studio.signal.extent[0], studio.signal.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = 1.0F};
}

auto seen(const Studio& studio, std::vector<Resource> pictures, const Video_camera& camera) -> Reads {
    return {.resources = std::move(pictures), .records = {signal_at(studio, video_wiring_component, 0U), Record{camera}}};
}

auto outside(Plan& plan, const Studio& studio, std::uint32_t role) -> Resource { return plan.supplied(role, plane(scheduling_format_any, studio.request.width, studio.request.height)); }

auto driving(Plan& plan, const Studio& studio, const std::vector<Stage>& stages, Resource shown) -> std::vector<Resource> {
    return std::views::indices(std::uint32_t{video_drive_shown} + 1U) | std::views::transform([&](std::uint32_t drive) {
        const auto named = drive != video_drive_none && std::ranges::any_of(stages, [&](const Stage& stage) { return stage.drive == drive; });
        const auto role = std::uint32_t{video_role_first_drive} + drive - std::uint32_t{video_drive_first};
        const auto light = !named ? Resource::none : drive == video_drive_shown ? shown : outside(plan, studio, role);
        return light == Resource::none ? Resource::none : plan.run(scan(studio), studio.signal, seen(studio, {light, Resource::none, Resource::none}, {}));
    }) | std::ranges::to<std::vector>();
}

auto passed(Plan& plan, const Studio& studio, const std::vector<Stage>& stages, Resource signal, Resource shown, std::size_t first, Video_role role) -> Resource {
    const auto drives = driving(plan, studio, stages, shown);
    return std::ranges::fold_left(std::views::enumerate(stages), signal, [&](Resource held, const auto& row) {
        const auto& [index, stage] = row;
        const auto place = static_cast<std::size_t>(index);
        std::vector records{signal_at(studio, stage.wiring, first + place)};
        records.append_range(stage.records);
        return plan.run(lined(studio, stage),
            place + 1U == stages.size() ? as_role(role, studio.signal) : studio.signal,
            {.resources = stage.drive != video_drive_none ? std::vector{held, drives.at(stage.drive)} : std::vector{held}, .records = std::move(records)});
    });
}

auto swept(Plan& plan, const Studio& studio, Resource received, Video_wiring wiring, Resource light, const scheduling_resource& picture) -> void {
    const auto lines = studio.signal.extent[1];
    const auto signal = signal_at(studio, wiring, 0U);
    const Record receiver{studio.path.receiver};
    const auto timing = plan.kept(video_pair_timing, plane(scheduling_format_rgba32_float, 3U, lines));
    const auto pulses =
        plan.run({.function = "imaging_video_measure", .grid = {1U, lines, 1U}, .unit = scheduling_unit_groups, .group = {video_lanes, 1U, 1U}, .cut = scheduling_axis_flags_y, .weight = 1.0F},
            plane(scheduling_format_rgba32_float, 2U, lines),
            {.resources = {received}, .records = {signal}});
    plan.update({.function = "imaging_video_lock", .grid = {1U, 1U, 1U}, .group = {1U, 1U, 1U}, .weight = static_cast<float>(lines)},
        timing.next,
        {.resources = {pulses, timing.previous}, .records = {signal, receiver}},
        scheduling_access_written);
    plan.update({.function = "imaging_video_sweep", .grid = {picture.extent[0], picture.extent[1], 1U}, .cut = scheduling_axis_flags_all, .weight = 1.0F},
        light,
        {.resources = {received, timing.next}, .records = {signal, receiver}},
        scheduling_access_written);
}

auto planned(const Video_path& path, const scheduling_request& request) -> Plan {
    Plan plan{request, video_role_shown};
    const auto& raster = path.standard.raster;
    const auto width = samples_in_line(path);
    const auto frames = std::max(std::floor(path.seconds / (double{raster.line} * raster.lines)), 0.0);
    const Studio studio{
        .path = path,
        .request = request,
        .signal = plane(scheduling_format_rgba32_float, static_cast<std::uint32_t>(width), raster.lines),
        .frame = static_cast<std::uint32_t>(std::fmod(frames, 0x1p32))
    };
    const auto picture = plane(scheduling_format_rgba16_float, static_cast<std::uint32_t>(std::ceil(width * double{raster.picture} / double{raster.line})), raster.active);
    const auto route = routed(path);
    const auto returns = std::ranges::any_of(route.stages, [](const Stage& stage) static { return stage.drive == video_drive_shown; });
    const auto shown = returns ? plan.kept(video_pair_shown, as_role(video_role_shown, picture)) : Kept{.previous = Resource::none, .next = plan.result(video_role_shown, picture)};
    const auto filmed = [&] {
        const auto source =
            path.camera.lag > 0.0F ? plan.kept(video_pair_source, as_role(video_role_source, studio.signal)) : Kept{.previous = Resource::none, .next = plan.result(video_role_source, studio.signal)};
        plan.update(
            scan(studio), source.next, seen(studio, {outside(plan, studio, video_role_picture), outside(plan, studio, video_role_later), source.previous}, path.camera), scheduling_access_written);
        return source.next;
    };
    const auto wire = [&] {
        const auto source = plan.holds(video_role_source) ? plan.supplied(video_role_source, studio.signal) : filmed();
        return passed(plan, studio, route.stages, source, shown.previous, 1U, video_role_wire);
    };
    const auto received = [&] {
        const auto decoder = rewiring(path, path.receiver.decoder, route.wiring, video_wiring_component);
        const auto signal = plan.holds(video_role_wire) ? plan.supplied(video_role_wire, studio.signal) : wire();
        return passed(plan, studio, decoder, signal, Resource::none, route.stages.size() + 1U, video_role_received);
    };
    swept(plan, studio, plan.holds(video_role_received) ? plan.supplied(video_role_received, studio.signal) : received(), route.wiring, shown.next, picture);
    return plan;
}

}

size_t imaging_video_plan(const Video_path* const path, const scheduling_request* const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) {
    return stated([&] { return accepted(*path).transform([&] { return planned(*path, *request); }); }, storage, size, refusal);
}
