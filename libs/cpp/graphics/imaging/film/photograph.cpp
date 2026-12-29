#include "photograph.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <functional>
#include <initializer_list>
#include <iterator>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "burn.h"
#include "damage.h"
#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "emulsions.h"
#include "frame.h"
#include "grain.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "light_leaks.h"
#include "stocks.h"

using data::outcomes::borrowed;
using graphics::imaging::downsampled;
using graphics::imaging::level_of;
using graphics::scheduling::around;
using graphics::scheduling::as_role;
using graphics::scheduling::constant;
using graphics::scheduling::Digest;
using graphics::scheduling::every;
using graphics::scheduling::greatest_finite;
using graphics::scheduling::includes;
using graphics::scheduling::inside_whole;
using graphics::scheduling::least_normal;
using graphics::scheduling::listed;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reach;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::sized;
using graphics::scheduling::standing_whole;
using graphics::scheduling::stated;
using graphics::scheduling::supplies;
using graphics::scheduling::texels;
using graphics::scheduling::whole_of;
using graphics::scheduling::within;
using graphics::scheduling::within_limits;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double widest_picture = std::numeric_limits<std::uint16_t>::max();

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied_marks {
    Resource drawings;
    Resource guide;
};

struct Exposed_strip {
    imaging_film_strip strip;
    std::reference_wrapper<const imaging_film_stage> stage;
    imaging_film_frame frame;
    scheduling_resource image;
    shading_kernel_origin whole;
    imaging_film_role returned;
    Resource table;
    Supplied_marks marks;
};

struct Fitted_gate {
    imaging_film_wear wear{};
    imaging_film_gate gate{};
    bool fitted{};
};

struct Burning_film {
    Resource film{};
    Resource table{};
    std::uint32_t heat{};
    std::int64_t first{};
    bool pictured{};
    bool crept{};
};

struct Heat_step {
    std::uint32_t index;
    double duration;
};

struct Heat_schedule {
    static constexpr auto steps = 96U;
    static constexpr auto growth = 1.02;
    static constexpr auto first_heat = 0.018;

    double heating;

    auto start(std::uint32_t step) const -> double { return step == 0U ? 0.0 : first_heat / heating * (std::pow(growth, step) - 1.0) / (growth - 1.0); }

    auto whole(double seconds) const -> std::uint32_t {
        const auto ended = std::views::indices(steps - 1U);
        return static_cast<std::uint32_t>(std::ranges::distance(ended.begin(), std::ranges::partition_point(ended, [&](std::uint32_t step) { return start(step + 1U) <= seconds; })));
    }

    auto between(std::uint32_t from, std::uint32_t until) const -> std::vector<Heat_step> {
        return std::views::iota(from, until)
               | std::views::transform([this](std::uint32_t step) { return Heat_step{.index = step, .duration = start(step + 1U) - start(step)}; })
               | std::ranges::to<std::vector>();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROCESS]

auto tabled(imaging_film_process process) -> imaging_film_process {
    const auto stage_of = [](imaging_film_stage stage) static {
        stage.stock.grain = {};
        stage.stock.halation = {};
        stage.stock.inhibitor_reach = 0.0F;
        stage.crystal_size = 0.0F;
        stage.halation_size = 0.0F;
        stage.backing = 0.0F;
        return stage;
    };
    process.camera = stage_of(process.camera);
    process.print = stage_of(process.print);
    process.projection.lens = 0.0F;
    return process;
}

auto process_table(Plan& plan, const imaging_film_process& process) -> Resource {
    const auto content = plane(scheduling_format_rgba32_float, imaging_film_table_width, imaging_film_table_height);
    return plan.prepared(imaging_film_role_table, content, [&](Plan& made) {
        const auto table = made.result(imaging_film_role_table, content);
        made.update({.function = "imaging_film_table", .grid = {imaging_film_table_width, imaging_film_table_height, 1U}, .cut = scheduling_axis_flags_all},
            table,
            {.records = {Record{tabled(process)}}},
            scheduling_access_written);
        return table;
    });
}

// --- [LIGHT_IN_THE_FILM]

auto every_layer(float value) -> packed_float4 { return {value, value, value, value}; }

auto diffused(Plan& plan, const Exposed_strip& film, Resource light, const packed_float4& deviation, float halo = 0.0F, float halo_width = 1.0F) -> Resource {
    const auto along = [&](Resource read, std::uint32_t vertical) {
        const imaging_film_spread spread{.deviation = deviation / film.frame.pixel, .halo = halo, .halo_width = halo_width, .vertical = vertical};
        const auto end = texels(imaging_film_spread_end(std::max({spread.deviation.x, spread.deviation.y, spread.deviation.z, spread.deviation.w}), halo_width));
        return plan.run({.function = "imaging_film_spread"},
            film.image,
            {.resources = {read}, .records = {Record{spread}}, .reach = {vertical != 0U ? Reach{.across = 0U, .down = end} : Reach{.across = end, .down = 0U}}});
    };
    return along(along(light, 0U), 1U);
}

auto gathered_by_base(Plan& plan, const Exposed_strip& film, Resource light) -> Resource {
    constexpr float longest_texel = 60.0F;
    constexpr float outermost = 1.0F - 0.5F / static_cast<float>(imaging_film_halation_rays);
    const auto& [shares, thickness, index, antihalation] = film.stage.get().stock.halation;
    const auto& pixel = film.frame.pixel;
    const auto side = std::max(std::lround(std::min(film.frame.gauge.picture.x, film.frame.gauge.picture.y) / pixel), 1L);
    const auto halvings = static_cast<std::uint32_t>(std::clamp(std::ilogb(longest_texel / pixel), 0, std::bit_width(static_cast<unsigned long>(side)) - 1));
    const auto half = level_of(film.image, 1U);
    const auto content = level_of(film.image, halvings);
    const auto reduced = halvings > 0U ? downsampled(plan, light, half, halvings) : light;
    const auto texel = pixel * static_cast<float>(film.image.extent[0]) / static_cast<float>(content.extent[0]);
    const imaging_film_halo halo{.shares = shares * std::pow(10.0F, -2.0F * film.stage.get().backing * antihalation), .thickness = film.stage.get().halation_size * thickness / texel, .index = index};
    const auto farthest = texels((imaging_film_halation_radius(halo.thickness, outermost) + 1.0F) * texel / pixel / static_cast<float>(halvings > 0U ? half.step : 1U));
    return plan.delivered(film.returned, plan.run({.function = "imaging_film_halation"}, content, {.resources = {reduced}, .records = {Record{halo}}, .reach = {around(farthest)}}));
}

// --- [DEVELOPMENT]

auto developed(Plan& plan, const Exposed_strip& film, Resource light) -> Resource {
    const Record frame{film.frame};
    const auto& layers = film.stage.get().stock.layers;
    const auto soft = diffused(plan, film, light, packed_float4{layers[0].scatter, layers[1].scatter, layers[2].scatter, layers[3].scatter});
    const auto formed = plan.run({.function = "imaging_film_inhibition"}, film.image, {.resources = {soft, film.table}, .records = {frame}, .reach = {Reach{}}});
    const auto stillness = 1.0F - film.stage.get().development.agitation;
    const auto inhibitor = diffused(plan, film, formed, every_layer(film.stage.get().stock.inhibitor_reach * (1.0F + 3.0F * stillness)));
    const auto& shares = film.stage.get().stock.halation.shares;
    const bool returns = std::max({shares.x, shares.y, shares.z, shares.w}) > 0.0F || plan.wants(film.returned);
    const auto held = plan.supplied(film.returned, standing_whole(plane(scheduling_format_any, 0U, 0U)));
    const auto returned = held == Resource::none && returns ? gathered_by_base(plan, film, light) : held;
    const auto spanned = held != Resource::none ? Record{film.frame.origin, film.whole} : Record{shading_kernel_origin{}, shading_kernel_origin{.x = film.image.extent[0], .y = film.image.extent[1]}};
    return plan.run({.function = "imaging_film_development"}, film.image, {.resources = {soft, returned, inhibitor, film.table}, .records = {frame, spanned}, .reach = {Reach{}, around(1U)}});
}

auto widest_cloud(const imaging_film_granularity& crystals) -> float {
    const auto heaviest = [&](const imaging_film_layer_crystals& layer) {
        const auto masses = imaging_film_cloud_masses(layer, crystals.cloud_spread);
        return std::max({masses.x, masses.y, masses.z});
    };
    return imaging_film_cloud_radius(std::ranges::max(crystals.layers | std::views::transform(heaviest)), crystals.cloud_density);
}

auto dyed(Plan& plan, const Exposed_strip& film, const scheduling_resource& output, Resource image) -> Resource {
    const auto& amount = film.strip.grain;
    const imaging_film_grain grain{.frame = film.frame, .amount = amount, .crystals = imaging_film_crystals_of(film.stage.get())};
    const auto end = texels(imaging_film_spread_end(widest_cloud(grain.crystals.developed) / film.frame.pixel, 1.0F));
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

auto marked(auto record, const imaging_film_wear& wear, const imaging_film_frame& frame) -> Record {
    const auto marks = borrowed(wear.marks, wear.mark_count);
    const auto events = borrowed(wear.events, wear.event_count);
    record.marking.frame = frame;
    record.marking.marks = static_cast<std::uint32_t>(marks.size());
    record.marking.events = static_cast<std::uint32_t>(events.size());
    return Record{record, marks, events, borrowed(wear.points, wear.point_count)};
}

auto worn(Plan& plan, const imaging_film_damage& damage, const imaging_film_wear& wear, const imaging_film_frame& frame, const Supplied_marks& marks, const scheduling_resource& output, Resource film)
    -> Resource {
    const auto shift = [](const imaging_film_marks& mark) static { return mark.place == imaging_film_place_strip ? std::abs(mark.misalignment) : 0.0F; };
    const auto total = std::ranges::fold_left(borrowed(wear.marks, wear.mark_count) | std::views::transform(shift), 0.0F, std::plus{});
    const auto reach = imaging_film_splice_shift(frame, total);
    const auto extent = [total](float pixels) { return texels(total > 0.0F ? std::abs(pixels) + static_cast<float>(imaging_film_gate_lobes) : 0.0F); };
    return plan.run({.function = "imaging_film_damage", .weight = 1.0F + static_cast<float>(wear.mark_count)},
        output,
        {.resources = {film, marks.drawings, marks.guide}, .records = {marked(damage, wear, frame)}, .reach = {Reach{.across = extent(reach.x), .down = extent(reach.y)}}});
}

auto strip_image(Plan& plan, const Exposed_strip& film, imaging_film_role role, Resource light) -> Resource {
    const auto finished = as_role(role, film.image);
    const bool wears = film.strip.damage != nullptr;
    const auto dyes = dyed(plan, film, wears ? film.image : finished, developed(plan, film, light));
    const auto aged = [&] {
        auto damage = *film.strip.damage;
        damage.depths = imaging_film_dye_depths(film.stage.get().stock);
        damage.pictured = 0U;
        return worn(plan, damage, film.strip.wear, film.frame, film.marks, finished, dyes);
    };
    return wears ? aged() : dyes;
}

// --- [GATES]

auto opened(imaging_film_gate gate) -> imaging_film_gate {
    constexpr auto beyond_every_frame = 1.0e+3F;
    gate.opening = {beyond_every_frame, beyond_every_frame};
    gate.center = {};
    gate.burrs = {};
    gate.flicker = 0.0F;
    return gate;
}

auto fitted(const imaging_film_passage& passage, const imaging_film_frame& frame) -> Fitted_gate {
    auto held = passage.gate != nullptr ? Fitted_gate{.wear = passage.wear, .gate = *passage.gate, .fitted = true} : Fitted_gate{.gate = opened({})};
    held.gate.marking.frame = frame;
    return held;
}

auto over_moved_film(Fitted_gate held, const imaging_film_frame& frame) -> Fitted_gate {
    held.gate.marking.frame = frame;
    held.gate.shift = {0.0F, 0.0F};
    held.gate.weave = {0.0F, 0.0F};
    held.gate.jump = 0.0F;
    held.gate.slip = {};
    held.gate.focal_length = 0.0F;
    return held;
}

auto moved(imaging_film_frame frame, const imaging_film_motion& motion, float scale) -> imaging_film_frame {
    frame.motion = {.shift = {scale * motion.shift.x, scale * motion.shift.y}, .reduction = motion.reduction};
    return frame;
}

auto through_lens(imaging_film_frame film, const imaging_film_motion& taken) -> imaging_film_frame {
    const auto& [shift, reduction] = film.motion;
    const auto size = 1.0F + taken.reduction;
    film.motion = {.shift = {(shift.x - taken.shift.x) / size, (shift.y - taken.shift.y) / size}, .reduction = (1.0F + reduction) / size - 1.0F};
    return film;
}

auto moves(const imaging_film_gate& gate) -> bool {
    const auto held = imaging_film_gate_moved(gate);
    const auto& laid = gate.marking.frame.motion;
    return std::ranges::max({held.shift.x, held.shift.y, held.reduction, laid.shift.x, laid.shift.y, laid.reduction}, {}, [](float way) static { return std::abs(way); }) != 0.0F;
}

auto seen_through(const imaging_film_gate& gate, bool drawn = false) -> std::vector<Reach> {
    const auto& frame = gate.marking.frame;
    const auto reach = imaging_film_gate_reach(gate);
    const auto beside = drawn ? static_cast<float>(imaging_film_gate_lobes) : 1.0F;
    return std::isfinite(reach.x) ? std::vector{Reach{.across = texels(reach.x / frame.pixel + beside), .down = texels(reach.y / frame.pixel + beside)}} : std::vector<Reach>{};
}

auto passed_through(Plan& plan, const Fitted_gate& held, const Supplied_marks& marks, const scheduling_resource& output, Resource light, bool drawn = false) -> Resource {
    const auto moving = [&] {
        return plan.run({.function = "imaging_film_gate", .weight = 2.0F + static_cast<float>(held.wear.mark_count)},
            output,
            {.resources = {light, marks.drawings, marks.guide},
                .records = {marked(held.gate, held.wear, held.gate.marking.frame)},
                .constants = {constant(imaging_film_gate_constant_drawn, drawn), constant(imaging_film_gate_constant_marked, held.wear.mark_count > 0U)},
                .reach = seen_through(held.gate, drawn)});
    };
    return light != Resource::none && (held.fitted || moves(held.gate)) ? moving() : light;
}

// --- [EXPOSURE]

auto leaked(Plan& plan, std::span<const imaging_light_leak> given, const imaging_film_frame& film, const imaging_film_frame& lens, const scheduling_resource& output, Resource picture) -> Resource {
    auto leaks = given | std::ranges::to<std::vector>();
    std::ranges::for_each(leaks, [&](imaging_light_leak& leak) { leak.frame = leak.place == imaging_film_place_strip ? film : lens; });
    const auto count = static_cast<std::uint32_t>(leaks.size());
    return plan.run({.function = "imaging_light_leak", .weight = static_cast<float>(std::max(count, 1U))},
        output,
        {.resources = {picture}, .records = {listed(leaks, imaging_light_leak{}), Record{count}}, .reach = {Reach{}}});
}

auto exposed(Plan& plan, const imaging_film_exposure& exposure, const imaging_film_gate& lens, std::vector<Resource> reads, const scheduling_resource& output) -> Resource {
    const bool spectral = plan.holds(imaging_film_role_spectrum);
    const auto spectrum = spectral ? seen_through(lens) : std::vector{Reach{}};
    return plan.run({.function = "imaging_film_exposure"},
        output,
        {.resources = std::move(reads),
            .records = spectral ? std::vector{Record{exposure}, Record{lens.marking.frame}} : std::vector{Record{exposure}},
            .constants = {constant(imaging_film_constant_moved, spectral)},
            .reach = spectrum.empty() ? std::vector<Reach>{} : std::vector{Reach{}, spectrum.front()}});
}

// --- [BURN]

auto accepted(const imaging_film_burning& burning) -> std::expected<void, scheduling_refusal> {
    const auto& [center, beam, pace, heating, cooling, spreading, soaking, absorption, unevenness, unevenness_size] = burning.burn.lamp;
    return every(within_limits(burning, burning.frame.pixel, beam, pace, heating, soaking, unevenness_size, burning.burn.blisters.size, burning.burn.support.shards, burning.seconds),
        within("frame.gauge.picture", double{std::max(burning.frame.gauge.picture.x, burning.frame.gauge.picture.y)}, least_normal, greatest_finite));
}

auto burned(Plan& plan, const imaging_film_burning& burning, const scheduling_resource& output, const Burning_film& film) -> Resource {
    const auto& [seconds, earlier, burn, stop, frame] = burning;
    const auto stopped = std::saturating_cast<std::int32_t>(film.first + imaging_film_frame_index(frame.gauge, double{stop.start}));
    const auto pace = double{burn.lamp.pace};
    const auto now = pace * imaging_film_stood(stop, seconds);
    const Heat_schedule schedule{.heating = double{burn.lamp.heating}};
    const Heat_step still{.index = schedule.whole(now), .duration = 0.0};
    const auto stated_pass = [&](const Heat_step& step, double heated) {
        const auto crawled = imaging_film_crawled(stop, double{stop.start} + (pace > 0.0 ? heated / pace : 0.0));
        return Record{imaging_film_burn_pass{
            .burn = burn,
            .frame = frame,
            .stopped = stopped,
            .step = step.index,
            .duration = static_cast<float>(step.duration),
            .crawled = crawled,
            .creeps = !film.crept && crawled != 0.0F ? 1U : 0U,
            .pictured = film.pictured ? 1U : 0U
        }};
    };
    const auto state = plane(scheduling_format_rgba16_float, imaging_film_burn_cells, imaging_film_burn_planes * imaging_film_burn_cells);
    const auto heat = [&] {
        auto lying = frame;
        lying.index = stopped;
        lying.motion = {};
        auto kept = state;
        kept.identity = Digest{}.add(std::as_bytes(std::span{&burn, 1UZ})).add(std::as_bytes(std::span{&stop, 1UZ})).add(std::as_bytes(std::span{&lying, 1UZ})).value();
        const auto held = plan.kept(0U, kept);
        const auto before = pace * imaging_film_stood(stop, earlier);
        const bool goes_on = held.previous != Resource::none && before > 0.0 && earlier <= seconds;
        const auto taken = schedule.between(goes_on ? schedule.whole(before) : 0U, still.index);
        const auto heated = [&](Resource from, const Heat_step& step, Resource into) {
            plan.update({.function = "imaging_film_burn_heat", .grid = {state.extent[0], state.extent[1], 1U}, .cut = scheduling_axis_flags_all},
                into,
                {.resources = {from, from == Resource::none ? film.film : Resource::none, film.table}, .records = {stated_pass(step, schedule.start(step.index) + 0.5 * step.duration)}},
                scheduling_access_written);
            return into;
        };
        const auto place = [&](bool last) { return last ? held.next : plan.scratch(state); };
        const auto first = goes_on && !taken.empty() ? held.previous : heated(goes_on ? held.previous : Resource::none, still, place(taken.empty()));
        const auto reached =
            std::ranges::fold_left(std::views::indices(taken.size()), first, [&](Resource from, std::size_t index) { return heated(from, taken[index], place(index + 1U == taken.size())); });
        const auto left = now - schedule.start(still.index);
        return left > 0.0 || plan.wants(film.heat) ? heated(reached, {.index = still.index, .duration = left}, plan.result(film.heat, state)) : reached;
    };
    const auto farthest = texels(imaging_film_burn_reach(burn) / frame.pixel + 1.0F);
    const bool lies_there = film.crept || imaging_film_crawled(stop, seconds) == 0.0F;
    return plan.run({.function = "imaging_film_burn"},
        output,
        {.resources = {film.film, film.table, plan.holds(film.heat) ? plan.supplied(film.heat, state) : heat()},
            .records = {stated_pass(still, now)},
            .reach = lies_there ? std::vector{around(farthest), Reach{}, Reach{}} : std::vector<Reach>{}});
}

// --- [PHOTOGRAPH]

auto stop_of(const imaging_film_photograph& photograph) -> imaging_film_stop {
    return photograph.stop != nullptr ? *photograph.stop : imaging_film_stop{.start = std::numeric_limits<float>::infinity(), .length = 0.0F, .crawl = 0.0F, .settling = 0.0F};
}

auto burns(const imaging_film_photograph& photograph) -> bool { return photograph.burn != nullptr && imaging_film_stood(stop_of(photograph), photograph.seconds) > 0.0; }

auto burning_of(const imaging_film_photograph& photograph, const imaging_film_frame& frame) -> imaging_film_burning {
    return {.seconds = photograph.seconds, .before = photograph.before, .burn = *photograph.burn, .stop = stop_of(photograph), .frame = frame};
}

auto camera_frame(const imaging_film_photograph& photograph, const scheduling_request& request) -> imaging_film_frame {
    const auto whole = whole_of(photograph, request);
    const auto running = photograph.seconds - imaging_film_stood(stop_of(photograph), photograph.seconds);
    auto frame = imaging_film_frame_shown(photograph.gauge, whole.x, whole.y, running);
    frame.stage = imaging_film_stage_kind_camera;
    frame.reel = photograph.camera.reel;
    frame.origin = photograph.origin;
    return frame;
}

auto printed_frame(const imaging_film_photograph& photograph, const imaging_film_frame& negative) -> imaging_film_frame {
    auto frame = imaging_film_frame_printed(negative, photograph.print_gauge, photograph.process.printing.enlargement);
    frame.reel = photograph.print.reel;
    return frame;
}

auto continues(const imaging_film_frame& negative, const imaging_film_frame& print, float enlargement) -> bool {
    return std::abs(print.gauge.pitch - enlargement * negative.gauge.pitch) < 1.0F && std::abs(print.gauge.travel - negative.gauge.travel) < 1.0e-3F;
}

auto is_printed(const imaging_film_photograph& photograph) -> bool { return photograph.process.print.stock.layers[0].curve.contrast > 0.0F; }

auto roles(std::uint64_t named, std::initializer_list<std::uint32_t> among) -> double {
    return static_cast<double>(std::ranges::count_if(among, [named](std::uint32_t role) { return includes(named, role); }));
}

auto carried(graphics::scheduling::Control_name place, const imaging_film_wear& wear) -> std::expected<void, scheduling_refusal> {
    const auto last_point = [](const imaging_film_marks& mark) static { return mark.shape == imaging_film_mark_path ? std::uint64_t{mark.first_point} + mark.points : std::uint64_t{0U}; };
    return every(within(place, wear.mark_count, 0.0, imaging_film_damage_limit_populations), within(place, wear.event_count, 0.0, imaging_film_damage_limit_events)).and_then([&] {
        const auto points = std::ranges::fold_left(borrowed(wear.marks, wear.mark_count) | std::views::transform(last_point), std::uint64_t{0U}, std::ranges::max);
        return within(place, points, 0.0, wear.point_count);
    });
}

auto accepted(const imaging_film_photograph& photograph, const scheduling_request& request, const imaging_film_frame& frame) -> std::expected<void, scheduling_refusal> {
    const bool prints = is_printed(photograph);
    return every(sized(request, widest_picture),
        inside_whole(photograph, request),
        within("scene",
            roles(request.held,
                {imaging_film_role_scene,
                    imaging_film_role_spectrum,
                    imaging_film_role_light,
                    imaging_film_role_negative,
                    imaging_film_role_print,
                    imaging_film_role_transmitted,
                    imaging_film_role_projected}),
            1.0,
            greatest_finite),
        within("process.print.stock", roles(request.held | request.wanted, {imaging_film_role_print}), 0.0, prints ? 1.0 : 0.0),
        within("gauge.picture", frame.pixel, least_normal, greatest_finite),
        within("process.printing.enlargement", prints ? photograph.process.printing.enlargement : 1.0F, least_normal, greatest_finite),
        carried("camera.wear", photograph.camera.wear),
        carried("print.wear", photograph.print.wear),
        carried("taking.wear", photograph.taking.wear),
        carried("showing.wear", photograph.showing.wear),
        within("leak_count", photograph.leak_count, 0.0, imaging_light_leak_limit_leaks),
        burns(photograph) ? accepted(burning_of(photograph, frame)) : std::expected<void, scheduling_refusal>{});
}

auto changed_speed(const imaging_film_photograph& photograph, std::int32_t index) -> float {
    const auto since = std::abs(std::int64_t{index});
    const auto left = static_cast<float>(std::int64_t{photograph.length} - 1 - since);
    const auto settled = photograph.settling > 0.0F ? photograph.settling : 1.0F;
    const auto climbed = photograph.length > 0U && left >= 0.0F ? std::max(1.0F - (left / std::max(photograph.slowing, 1.0F)), 0.0F) : 0.0F;
    return photograph.starting * std::exp2(-2.0F * static_cast<float>(since) / settled) + photograph.ending * climbed;
}

auto photographed(const imaging_film_photograph& photograph, const scheduling_request& request, imaging_film_frame negative_frame) -> Plan {
    Plan plan{request, imaging_film_role_picture};
    const auto image = plan.picture(scheduling_format_rgba16_float);
    const auto scene = plan.supplied(imaging_film_role_scene);
    const auto spectrum = plan.supplied(imaging_film_role_spectrum, {.kind = scheduling_resource_kind_planes, .extent = {request.width, request.height}});
    const auto table = process_table(plan, photograph.process);
    const Supplied_marks marks{
        .drawings = plan.supplied(imaging_film_role_drawings, {.kind = scheduling_resource_kind_planes, .extent = {1U, 1U}}),
        .guide = plan.supplied(imaging_film_role_guide, plane(scheduling_format_any, 1U, 1U))
    };
    const auto& process = photograph.process;
    const bool prints = is_printed(photograph);
    const auto enlargement = prints ? process.printing.enlargement : 1.0F;
    const auto index = negative_frame.index;
    negative_frame.index = std::saturating_add(index, photograph.first);
    const auto last_frame = prints ? printed_frame(photograph, negative_frame) : negative_frame;
    const auto stopped = stop_of(photograph);
    const auto stands_in = [&](bool creeps) {
        auto stop = stopped;
        stop.crawl = creeps ? stopped.crawl : 0.0F;
        auto held = fitted(photograph.showing, last_frame);
        held.gate = imaging_film_gate_stopped(held.gate, stop, photograph.gauge.rate, photograph.seconds);
        return held;
    };
    const auto running = stands_in(true);
    const bool shows_next = !std::isfinite(imaging_film_gate_reach(running.gate).x);
    const bool straight = photograph.straight != 0U || (shows_next && !continues(negative_frame, last_frame, enlargement));
    const auto showing = straight && burns(photograph) ? stands_in(false) : running;
    const auto motion = straight ? imaging_film_motion{} : imaging_film_gate_moved(showing.gate);

    const auto whole = whole_of(photograph, request);
    const auto strip = [&](const imaging_film_strip& stock, const imaging_film_stage& stage, const imaging_film_frame& frame, imaging_film_role returned) {
        return Exposed_strip{.strip = stock, .stage = stage, .frame = frame, .image = image, .whole = whole, .returned = returned, .table = table, .marks = marks};
    };
    const auto camera = strip(photograph.camera, process.camera, moved(negative_frame, motion, 1.0F / enlargement), imaging_film_role_returned);
    const auto loaded = fitted(photograph.taking, negative_frame);
    const auto taking = over_moved_film(loaded, through_lens(camera.frame, imaging_film_gate_moved(loaded.gate)));
    const auto taken = passed_through(plan, taking, marks, image, scene);
    auto exposure = photograph.exposure;
    exposure.flicker += changed_speed(photograph, index);
    const auto leaks = borrowed(photograph.leaks, photograph.leak_count);
    const auto fogged = plan.holds(imaging_film_role_exposed) ? plan.supplied(imaging_film_role_exposed)
                        : leaks.empty()                       ? Resource::none
                                                              : leaked(plan, leaks, camera.frame, taking.gate.marking.frame, as_role(imaging_film_role_exposed, image), Resource::none);
    const auto light = exposed(plan, exposure, taking.gate, {taken, spectrum, fogged, table}, as_role(imaging_film_role_light, image));
    const auto negative = strip_image(plan, camera, imaging_film_role_negative, light);
    const auto last = prints ? strip(photograph.print, process.print, printed_frame(photograph, camera.frame), imaging_film_role_print_returned) : camera;
    const auto printed = [&] {
        const auto through = plan.run({.function = "imaging_film_printing"}, image, {.resources = {negative, plan.supplied(imaging_film_role_dodging), table}, .reach = {Reach{}}});
        return strip_image(plan, last, imaging_film_role_print, through);
    };
    const auto dyes = prints ? printed() : negative;
    const auto passed = as_role(imaging_film_role_transmitted, image);
    const auto transmitted =
        burns(photograph) ? burned(plan, burning_of(photograph, last.frame), passed, {.film = dyes, .table = table, .heat = imaging_film_role_heat, .first = photograph.first, .crept = !straight})
                          : plan.run({.function = "imaging_film_transmission"}, passed, {.resources = {dyes, table}, .records = {Record{last.frame}}, .reach = {Reach{}}});
    const auto shown = passed_through(plan, straight ? showing : over_moved_film(showing, last_frame), marks, image, transmitted, straight);
    const auto followed = straight ? passed_through(plan, {.gate = opened(showing.gate), .fitted = showing.fitted}, {.drawings = Resource::none, .guide = Resource::none}, image, taken, true) : taken;
    const auto projected =
        plan.run({.function = "imaging_film_projection"}, as_role(imaging_film_role_projected, image), {.resources = {shown, table}, .records = {Record{last_frame}}, .reach = {Reach{}}});
    constexpr float lens_halo = 0.25F;
    constexpr float lens_halo_width = 2.3F;
    const auto focused = diffused(plan, last, projected, every_layer(process.projection.lens), lens_halo, lens_halo_width);
    plan.update({.function = "imaging_film_finish", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
        plan.result(imaging_film_role_picture, plan.picture(scheduling_format_any)),
        {.resources = {focused, followed, table}, .records = {Record{photograph.finish}}, .reach = {Reach{}}},
        scheduling_access_written);
    return plan;
}

// --- [FINISHED_PICTURES]

auto accepted(const imaging_film_wearing& film, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return every(sized(request, widest_picture),
        supplies(request, imaging_film_wear_role_picture, "picture", film.leak_count == 0U || film.damage != nullptr || film.gate != nullptr),
        within("frame.pixel", film.frame.pixel, least_normal, greatest_finite),
        within("frame.gauge.picture", std::min(film.frame.gauge.picture.x, film.frame.gauge.picture.y), least_normal, greatest_finite),
        within("frame.gauge.pitch", film.frame.gauge.pitch, least_normal, greatest_finite),
        within("leak_count", film.leak_count, 0.0, imaging_light_leak_limit_leaks),
        carried("wear", film.wear));
}

auto shown_worn(const imaging_film_wearing& film, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_film_wear_role_shown};
    const auto image = plan.picture(scheduling_format_rgba16_float);
    const Supplied_marks marks{
        .drawings = plan.supplied(imaging_film_wear_role_drawings, {.kind = scheduling_resource_kind_planes, .extent = {1U, 1U}}),
        .guide = plan.supplied(imaging_film_wear_role_guide, plane(scheduling_format_any, 1U, 1U))
    };
    const auto shown = as_role(imaging_film_wear_role_shown, plan.picture(scheduling_format_any));
    const auto picture = plan.supplied(imaging_film_wear_role_picture);
    const auto leaks = borrowed(film.leaks, film.leak_count);
    const bool ages = film.damage != nullptr;
    const bool opens = film.gate != nullptr;
    const bool goes_on = ages || opens;
    const auto fogged = [&] {
        auto negative = film.frame;
        negative.stage = imaging_film_stage_kind_camera;
        return leaked(plan, leaks, negative, negative, goes_on ? image : shown, picture);
    };
    const auto exposed_film = leaks.empty() && goes_on ? picture : fogged();
    const auto aged = [&] {
        auto damage = *film.damage;
        damage.depths = film.stock != nullptr ? imaging_film_dye_depths(*film.stock) : film.damage->depths;
        damage.pictured = 1U;
        return worn(plan, damage, film.wear, film.frame, marks, opens ? image : shown, exposed_film);
    };
    const auto dirty = ages ? aged() : exposed_film;
    plan.deliver(imaging_film_wear_role_shown, opens ? passed_through(plan, fitted({.gate = film.gate, .wear = film.wear}, film.frame), marks, shown, dirty) : dirty);
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_film_plan(const imaging_film_photograph* photograph, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    const auto frame = camera_frame(*photograph, *request);
    return stated([&] { return accepted(*photograph, *request, frame).transform([&] { return photographed(*photograph, *request, frame); }); }, storage, size, refusal);
}

extern "C" auto imaging_film_burn_plan(const imaging_film_burning* burning, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    const auto planned = [&] {
        Plan plan{*request, imaging_film_burn_role_transmitted};
        const auto any = plan.picture(scheduling_format_any);
        const bool filmed = plan.holds(imaging_film_burn_role_dyes);
        const auto film = plan.supplied(filmed ? imaging_film_burn_role_dyes : imaging_film_burn_role_picture, any);
        const auto table = plan.supplied(imaging_film_burn_role_table, plane(scheduling_format_any, imaging_film_table_width, imaging_film_table_height));
        const auto shown = as_role(imaging_film_burn_role_transmitted, any);
        const auto running = burning->seconds - imaging_film_stood(burning->stop, burning->seconds);
        const auto first = std::int64_t{burning->frame.index} - imaging_film_frame_index(burning->frame.gauge, running);
        plan.deliver(imaging_film_burn_role_transmitted, burned(plan, *burning, shown, {.film = film, .table = table, .heat = imaging_film_burn_role_heat, .first = first, .pictured = !filmed}));
        return plan;
    };
    const auto pictures = roles(request->held, {imaging_film_burn_role_picture, imaging_film_burn_role_dyes});
    return stated([&] { return within("picture", pictures, 1.0, greatest_finite).and_then([&] { return accepted(*burning); }).transform(planned); }, storage, size, refusal);
}

extern "C" auto imaging_film_wear_plan(const imaging_film_wearing* wearing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return stated([&] { return accepted(*wearing, *request).transform([&] { return shown_worn(*wearing, *request); }); }, storage, size, refusal);
}

extern "C" auto imaging_film_table_plan(const imaging_film_process* process, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    const auto baked = [&] {
        Plan plan{*request, imaging_film_role_table};
        plan.deliver(imaging_film_role_table, process_table(plan, *process));
        return plan;
    };
    return stated([&] { return std::expected<void, scheduling_refusal>{}.transform(baked); }, storage, size, refusal);
}
