#include "photograph.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <functional>
#include <limits>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/vectors.hxx"

#include "burn.h"
#include "damage.h"
#include "emulsions.h"
#include "frame.h"
#include "grain.h"
#include "light_leaks.h"
#include "stocks.h"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::around;
using scheduling::as_role;
using scheduling::constant;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::role_mask;
using scheduling::texels;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr double widest_picture = std::numeric_limits<std::uint16_t>::max();
constexpr scheduling_pass film_table{.function = "imaging_film_table"};
constexpr auto table_format = as_role(imaging_film_role_table, plane(scheduling_format_rgba32_float, imaging_film_table_width, imaging_film_table_height));
constexpr auto photograph_inputs = role_mask(
    imaging_film_role_scene, imaging_film_role_spectrum, imaging_film_role_light, imaging_film_role_negative, imaging_film_role_print, imaging_film_role_transmitted, imaging_film_role_projected);

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied_marks {
    Resource drawings{Resource::none};
    Resource guide{Resource::none};

    static auto of(Plan& plan, std::uint32_t drawings_role, std::uint32_t guide_role) -> Supplied_marks {
        return {.drawings = plan.supplied(drawings_role, {.kind = scheduling_resource_kind_planes, .extent = {1U, 1U}}), .guide = plan.supplied(guide_role, plane(scheduling_format_any, 1U, 1U))};
    }
};

struct Burning_film {
    std::int64_t first{};
    Resource film{};
    Resource table{};
    std::uint32_t heat{};
    bool pictured{};
    bool crept{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROCESS]

auto tabled(imaging_film_process process) -> scheduling::Reads {
    const auto stripped = [](imaging_film_stage& stage) static {
        stage.stock.grain = {};
        stage.stock.halation = {};
        stage.stock.inhibitor_reach = 0.0F;
        stage.crystal_size = 0.0F;
        stage.halation_size = 0.0F;
        stage.backing = 0.0F;
    };
    stripped(process.camera);
    stripped(process.print);
    process.projection.lens = 0.0F;
    return {.records = {Record{process}}};
}

auto diffused(Plan& plan, const scheduling_resource& image, float pixel, Resource light, const packed_float4& deviation, float halo = 0.0F, float halo_width = 1.0F) -> Resource {
    const auto width = deviation / pixel;
    const auto end = texels(imaging_film_spread_end(simd_reduce_max(width), halo_width));
    const auto along = [&](Resource read, std::uint32_t vertical) {
        const imaging_film_spread spread{.deviation = width, .halo = halo, .halo_width = halo_width, .vertical = vertical};
        return plan.run({.function = "imaging_film_spread"}, image, {.resources = {read}, .records = {Record{spread}}, .reach = {vertical != 0U ? Reach{.down = end} : Reach{.across = end}}});
    };
    return end > 0U ? along(along(light, 0U), 1U) : light;
}

// --- [WEAR]

auto marked(auto record, const imaging_film_wear& wear, const imaging_film_frame& frame) -> Record {
    const auto marks = borrowed(wear.marks, wear.mark_count);
    const auto events = borrowed(wear.events, wear.event_count);
    record.marking.frame = frame;
    record.marking.marks = static_cast<std::uint32_t>(marks.size());
    record.marking.events = static_cast<std::uint32_t>(events.size());
    return Record{record, marks, events, borrowed(wear.points, wear.point_count)};
}

auto worn(Plan& plan,
    imaging_film_damage damage,
    std::optional<const imaging_film_stock&> stock,
    bool pictured,
    const imaging_film_wear& wear,
    const imaging_film_frame& frame,
    const Supplied_marks& marks,
    const scheduling_resource& output,
    Resource film) -> Resource {
    damage.depths = stock.transform(imaging_film_dye_depths).value_or(damage.depths);
    damage.pictured = pictured ? 1U : 0U;
    const auto shift = [](const imaging_film_marks& mark) static { return mark.place == imaging_film_place_strip ? std::abs(mark.misalignment) : 0.0F; };
    const auto total = std::ranges::fold_left(borrowed(wear.marks, wear.mark_count) | std::views::transform(shift), 0.0F, std::plus{});
    const auto reach = imaging_film_splice_shift(frame, total);
    const auto extent = [total](float pixels) { return texels(total > 0.0F ? std::abs(pixels) + static_cast<float>(imaging_film_gate_lobes) : 0.0F); };
    return plan.run({.function = "imaging_film_damage", .weight = 1.0F + static_cast<float>(wear.mark_count)},
        output,
        {.resources = {film, marks.drawings, marks.guide}, .records = {marked(damage, wear, frame)}, .reach = {Reach{.across = extent(reach.x), .down = extent(reach.y)}}});
}

auto leaked(Plan& plan, std::span<const imaging_light_leak> given, const imaging_film_frame& film, const imaging_film_frame& lens, const scheduling_resource& output, Resource picture) -> Resource {
    const auto leaks = given | std::views::transform([&](imaging_light_leak leak) {
        leak.frame = leak.place == imaging_film_place_strip ? film : lens;
        return leak;
    });
    const auto count = static_cast<std::uint32_t>(leaks.size());
    return plan.run({.function = "imaging_light_leak", .weight = static_cast<float>(std::max(count, 1U))},
        output,
        {.resources = {picture}, .records = {scheduling::listed(leaks, imaging_light_leak{}), Record{count}}, .reach = {Reach{}}});
}

auto carried(scheduling::Control_name place, const imaging_film_wear& wear) -> std::expected<void, scheduling_refusal> {
    const auto last_point = [](const imaging_film_marks& mark) static { return mark.shape == imaging_film_mark_path ? std::uint64_t{mark.first_point} + mark.points : std::uint64_t{0U}; };
    return every(within(place, wear.mark_count, 0.0, imaging_film_damage_limit_populations), within(place, wear.event_count, 0.0, imaging_film_damage_limit_events)).and_then([&] {
        const auto points = std::ranges::fold_left(borrowed(wear.marks, wear.mark_count) | std::views::transform(last_point), std::uint64_t{0U}, std::ranges::max);
        return within(place, points, 0.0, wear.point_count);
    });
}

// --- [GATES]

struct Gate_pass {
    imaging_film_wear wear{};
    imaging_film_gate gate{};
    bool fitted{};

    static auto of(std::optional<const imaging_film_gate&> given, const imaging_film_wear& wear, const imaging_film_frame& frame) -> Gate_pass {
        auto held = given ? Gate_pass{.wear = wear, .gate = *given, .fitted = true} : Gate_pass{}.opened();
        held.gate.marking.frame = frame;
        return held;
    }

    auto opened(this Gate_pass held) -> Gate_pass {
        constexpr auto beyond_every_frame = 1.0e+3F;
        held.wear = {};
        held.gate.opening = {beyond_every_frame, beyond_every_frame};
        held.gate.center = {};
        held.gate.burrs = {};
        held.gate.flicker = 0.0F;
        return held;
    }

    auto stopped(this Gate_pass held, imaging_film_stop stop, double seconds, bool creeps) -> Gate_pass {
        stop.crawl = creeps ? stop.crawl : 0.0F;
        held.gate = imaging_film_gate_stopped(held.gate, stop, held.gate.marking.frame.gauge.rate, seconds);
        return held;
    }

    auto on_moved_film(this Gate_pass held, const imaging_film_frame& frame) -> Gate_pass {
        held.gate.marking.frame = frame;
        held.gate.shift = {};
        held.gate.weave = {};
        held.gate.jump = 0.0F;
        held.gate.slip = {};
        held.gate.focal_length = 0.0F;
        return held;
    }

    auto reach(bool drawn = false) const -> std::vector<Reach> {
        const auto span = imaging_film_gate_reach(gate);
        const auto beside = drawn ? static_cast<float>(imaging_film_gate_lobes) : 1.0F;
        const auto pixel = gate.marking.frame.pixel;
        return std::isfinite(span.x) ? std::vector{Reach{.across = texels(span.x / pixel + beside), .down = texels(span.y / pixel + beside)}} : std::vector<Reach>{};
    }

    auto apply(Plan& plan, const Supplied_marks& marks, const scheduling_resource& output, Resource light, bool drawn = false) const -> Resource {
        const auto moves = [](const imaging_film_motion& motion) static { return motion.shift.x != 0.0F || motion.shift.y != 0.0F || motion.reduction != 0.0F; };
        const auto run = [&] {
            return plan.run({.function = "imaging_film_gate", .weight = 2.0F + static_cast<float>(wear.mark_count)},
                output,
                {.resources = {light, marks.drawings, marks.guide},
                    .records = {marked(gate, wear, gate.marking.frame)},
                    .constants = {constant(imaging_film_gate_constant_drawn, drawn), constant(imaging_film_gate_constant_marked, wear.mark_count > 0U)},
                    .reach = reach(drawn)});
        };
        return light != Resource::none && (fitted || moves(gate.marking.frame.motion) || moves(imaging_film_gate_moved(gate))) ? run() : light;
    }
};

// --- [STRIPS]

struct Film_strip {
    imaging_film_strip strip;
    std::reference_wrapper<const imaging_film_stage> stage;
    imaging_film_frame frame;
    scheduling_resource image;
    shading_kernel_origin whole;
    imaging_film_role returned;
    Resource table;
    Supplied_marks marks;

    auto gathered_by_base(Plan& plan, Resource light) const -> Resource {
        constexpr float longest_texel = 60.0F;
        constexpr float outermost = 1.0F - 0.5F / static_cast<float>(imaging_film_halation_rays);
        const auto& film = stage.get();
        const auto& [shares, thickness, index, antihalation] = film.stock.halation;
        const auto pixel = frame.pixel;
        const auto side = std::max(std::lround(std::min(frame.gauge.picture.x, frame.gauge.picture.y) / pixel), 1L);
        const auto halvings = static_cast<std::uint32_t>(std::clamp(std::ilogb(longest_texel / pixel), 0, std::bit_width(static_cast<unsigned long>(side)) - 1));
        const auto half = level_of(image, 1U);
        const auto content = level_of(image, halvings);
        const auto reduced = halvings > 0U ? downsampled(plan, light, half, halvings) : light;
        const auto texel = pixel * static_cast<float>(image.extent[0]) / static_cast<float>(content.extent[0]);
        const imaging_film_halo halo{.shares = shares * std::pow(10.0F, -2.0F * film.backing * antihalation), .thickness = film.halation_size * thickness / texel, .index = index};
        const auto farthest = texels((imaging_film_halation_radius(halo.thickness, outermost) + 1.0F) * texel / pixel / static_cast<float>(halvings > 0U ? half.step : 1U));
        return plan.run({.function = "imaging_film_halation"}, as_role(returned, content), {.resources = {reduced}, .records = {Record{halo}}, .reach = {around(farthest)}});
    }

    auto developed(Plan& plan, Resource light) const -> Resource {
        const Record framed{frame};
        const auto& film = stage.get();
        const auto& layers = film.stock.layers;
        const auto soft = diffused(plan, image, frame.pixel, light, packed_float4{layers[0].scatter, layers[1].scatter, layers[2].scatter, layers[3].scatter});
        const auto formed = plan.run({.function = "imaging_film_inhibition"}, image, {.resources = {soft, table}, .records = {framed}, .reach = {Reach{}}});
        const auto inhibitor = diffused(plan, image, frame.pixel, formed, packed_float4(film.stock.inhibitor_reach * (1.0F + 3.0F * (1.0F - film.development.agitation))));
        const bool returns = simd_reduce_max(film.stock.halation.shares) > 0.0F || plan.wants(returned);
        const auto held = plan.supplied(returned, scheduling::standing_whole(plane(scheduling_format_any, 0U, 0U)));
        const auto halo = held == Resource::none && returns ? gathered_by_base(plan, light) : held;
        const auto spanned = held != Resource::none ? Record{frame.origin, whole} : Record{shading_kernel_origin{}, shading_kernel_origin{.x = image.extent[0], .y = image.extent[1]}};
        return plan.run({.function = "imaging_film_development"}, image, {.resources = {soft, halo, inhibitor, table}, .records = {framed, spanned}, .reach = {Reach{}, around(1U)}});
    }

    auto dyed(Plan& plan, const scheduling_resource& output, Resource exposed_image) const -> Resource {
        const auto& amount = strip.grain;
        const bool grained = simd_reduce_max(shading::unpacked(amount)) > 0.0F;
        const imaging_film_grain grain{.frame = frame, .amount = amount, .crystals = grained ? imaging_film_crystals_of(stage.get()) : imaging_film_crystals{}};
        const auto widest = [&] {
            const auto& crystals = grain.crystals.developed;
            const auto heaviest = [&](const imaging_film_layer_crystals& layer) { return simd_reduce_max(shading::unpacked(imaging_film_cloud_masses(layer, crystals.cloud_spread))); };
            return imaging_film_cloud_radius(std::ranges::max(crystals.layers | std::views::transform(heaviest)), crystals.cloud_density);
        };
        const auto end = grained ? texels(imaging_film_spread_end(widest() / frame.pixel, 1.0F)) : std::uint16_t{};
        const Record record{grain};
        const std::array planes{image, image, image};
        const auto spread = [&] {
            return plan.run({.function = "imaging_film_clouds"},
                planes,
                {.resources = plan.run({.function = "imaging_film_grain"}, planes, {.resources = {exposed_image}, .records = {record}, .reach = {Reach{}}}),
                    .records = {record},
                    .reach = std::vector(planes.size(), Reach{.across = end})});
        };
        const auto clouds = grained ? spread() : std::vector(planes.size(), Resource::none);
        const Reach down{.down = end};
        return plan.run({.function = "imaging_film_dyes"}, output, {.resources = {exposed_image, clouds[0], clouds[1], clouds[2], table}, .records = {record}, .reach = {Reach{}, down, down, down}});
    }

    auto process(Plan& plan, imaging_film_role role, Resource light) const -> Resource {
        const auto finished = as_role(role, image);
        const auto dyes = dyed(plan, strip.damage != nullptr ? image : finished, developed(plan, light));
        return borrowed(strip.damage)
            .transform([&](const imaging_film_damage& damage) { return worn(plan, damage, stage.get().stock, false, strip.wear, frame, marks, finished, dyes); })
            .value_or(dyes);
    }
};

// --- [BURN]

auto accepted(const imaging_film_burning& burning) -> std::expected<void, scheduling_refusal> {
    const auto& burn = burning.burn;
    return every(within_limits(burning, burning.frame.pixel, burn.lamp, burn.blisters, burn.support, burn.dyes.cooking, burning.seconds),
        within("frame.gauge.picture", double{std::max(burning.frame.gauge.picture.x, burning.frame.gauge.picture.y)}, least_normal, greatest_finite));
}

auto burned(Plan& plan, const imaging_film_burning& burning, const scheduling_resource& output, const Burning_film& film) -> Resource {
    constexpr auto heat_steps = 96U;
    constexpr auto heat_growth = 1.02;
    constexpr auto first_heat = 0.018;
    const auto& [seconds, earlier, burn, stop, frame] = burning;
    const auto stopped = std::saturating_cast<std::int32_t>(film.first + imaging_film_frame_index(frame.gauge, double{stop.start}));
    const auto pace = double{burn.lamp.pace};
    const auto heating = double{burn.lamp.heating};
    const auto now = pace * imaging_film_stood(stop, seconds);
    const auto start = [heating](std::uint32_t step) { return step == 0U ? 0.0 : first_heat / heating * (std::pow(heat_growth, step) - 1.0) / (heat_growth - 1.0); };
    const auto steps = std::views::iota(1U, heating > 0.0 ? heat_steps : 1U);
    const auto whole = [&](double elapsed) { return static_cast<std::uint32_t>(std::ranges::upper_bound(steps, elapsed, {}, start) - steps.begin()); };
    const auto still = whole(now);
    const auto stated_pass = [&](std::uint32_t step, double duration, double heated) {
        const auto crawled = imaging_film_crawled(stop, double{stop.start} + (pace > 0.0 ? heated / pace : 0.0));
        return Record{imaging_film_burn_pass{
            .burn = burn,
            .frame = frame,
            .stopped = stopped,
            .step = step,
            .duration = static_cast<float>(duration),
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
        kept.identity = scheduling::Digest{}.add(std::as_bytes(std::span{&burn, 1UZ})).add(std::as_bytes(std::span{&stop, 1UZ})).add(std::as_bytes(std::span{&lying, 1UZ})).value();
        const auto held = plan.kept(0U, kept);
        const auto before = pace * imaging_film_stood(stop, earlier);
        const bool goes_on = held.previous != Resource::none && before > 0.0 && earlier <= seconds;
        const auto taken = std::views::iota(goes_on ? whole(before) : 0U, still);
        const auto heated = [&](Resource from, std::uint32_t step, double duration, Resource into) {
            plan.update({.function = "imaging_film_burn_heat"},
                into,
                {.resources = {from, from == Resource::none ? film.film : Resource::none, film.table}, .records = {stated_pass(step, duration, start(step) + 0.5 * duration)}},
                scheduling_access_written);
            return into;
        };
        const auto place = [&](bool last) { return last ? held.next : plan.scratch(state); };
        const auto first = goes_on && !taken.empty() ? held.previous : heated(goes_on ? held.previous : Resource::none, still, 0.0, place(taken.empty()));
        const auto reached =
            std::ranges::fold_left(taken, first, [&](Resource from, std::uint32_t index) { return heated(from, index, start(index + 1U) - start(index), place(index + 1U == still)); });
        const auto left = now - start(still);
        return left > 0.0 || plan.wants(film.heat) ? heated(reached, still, left, plan.result(film.heat, state)) : reached;
    };
    const auto farthest = texels(imaging_film_burn_reach(burn) / frame.pixel + 1.0F);
    const bool lies_there = film.crept || imaging_film_crawled(stop, seconds) == 0.0F;
    return plan.run({.function = "imaging_film_burn"},
        output,
        {.resources = {film.film, film.table, plan.holds(film.heat) ? plan.supplied(film.heat, state) : heat()},
            .records = {stated_pass(still, 0.0, now)},
            .reach = lies_there ? std::vector{around(farthest), Reach{}, Reach{}} : std::vector<Reach>{}});
}

// --- [PLANS]

auto planned(const imaging_film_photograph& photograph, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto stop = borrowed(photograph.stop).value_or(imaging_film_stop{.start = std::numeric_limits<float>::infinity()});
    const auto whole = scheduling::whole_of(photograph, request);
    const auto stood = imaging_film_stood(stop, photograph.seconds);
    const auto unshifted = imaging_film_frame_shown(photograph.gauge, whole.x, whole.y, photograph.seconds - stood);
    const bool prints = photograph.process.print.stock.layers[0].curve.contrast > 0.0F;
    const auto enlargement = prints ? photograph.process.printing.enlargement : 1.0F;
    const bool burning = photograph.burn != nullptr && stood > 0.0;
    const auto burn_on = [&](const imaging_film_frame& frame) {
        return imaging_film_burning{.seconds = photograph.seconds, .before = photograph.before, .burn = *photograph.burn, .stop = stop, .frame = frame};
    };
    return every(scheduling::sized(request, widest_picture),
        scheduling::inside_whole(photograph, request),
        within("scene", std::popcount(request.held & photograph_inputs), 1.0, greatest_finite),
        within("process.print.stock", std::popcount((request.held | request.wanted) & role_mask(imaging_film_role_print)), 0.0, prints ? 1.0 : 0.0),
        within("gauge.picture", unshifted.pixel, least_normal, greatest_finite),
        within("process.printing.enlargement", enlargement, least_normal, greatest_finite),
        carried("camera.wear", photograph.camera.wear),
        carried("print.wear", photograph.print.wear),
        carried("taking.wear", photograph.taking.wear),
        carried("showing.wear", photograph.showing.wear),
        within("leak_count", photograph.leak_count, 0.0, imaging_light_leak_limit_leaks),
        burning ? accepted(burn_on(unshifted)) : std::expected<void, scheduling_refusal>{})
        .transform([&] {
            Plan plan{request, imaging_film_role_picture};
            const auto image = plan.picture(scheduling_format_rgba16_float);
            const auto scene = plan.supplied(imaging_film_role_scene);
            const auto spectrum = plan.supplied(imaging_film_role_spectrum, {.kind = scheduling_resource_kind_planes, .extent = {request.width, request.height}});
            const auto table = plan.prepared(imaging_film_role_table, table_format, [&](Plan& made) { return made.run(film_table, table_format, tabled(photograph.process)); });
            const auto marks = Supplied_marks::of(plan, imaging_film_role_drawings, imaging_film_role_guide);
            const auto& process = photograph.process;
            const auto index = unshifted.index;
            auto negative_frame = unshifted;
            negative_frame.stage = imaging_film_stage_kind_camera;
            negative_frame.index = std::saturating_add(index, photograph.first);
            negative_frame.reel = photograph.camera.reel;
            negative_frame.origin = photograph.origin;
            const auto printed_frame = [&](const imaging_film_frame& negative) {
                auto frame = imaging_film_frame_printed(negative, photograph.print_gauge, process.printing.enlargement);
                frame.reel = photograph.print.reel;
                return frame;
            };
            const auto last_frame = prints ? printed_frame(negative_frame) : negative_frame;
            const auto showing_gate = Gate_pass::of(borrowed(photograph.showing.gate), photograph.showing.wear, last_frame);
            const auto running = showing_gate.stopped(stop, photograph.seconds, true);
            const bool continues = std::abs(last_frame.gauge.pitch - enlargement * negative_frame.gauge.pitch) < 1.0F && std::abs(last_frame.gauge.travel - negative_frame.gauge.travel) < 1.0e-3F;
            const bool straight = photograph.straight != 0U || (!std::isfinite(imaging_film_gate_reach(running.gate).x) && !continues);
            const auto showing = straight && burning ? showing_gate.stopped(stop, photograph.seconds, false) : running;
            const auto motion = straight ? imaging_film_motion{} : imaging_film_gate_moved(showing.gate);
            const auto strip = [&](const imaging_film_strip& stock, const imaging_film_stage& stage, const imaging_film_frame& frame, imaging_film_role returned) {
                return Film_strip{.strip = stock, .stage = stage, .frame = frame, .image = image, .whole = whole, .returned = returned, .table = table, .marks = marks};
            };
            auto moved_negative = negative_frame;
            moved_negative.motion = {.shift = (1.0F / enlargement) * motion.shift, .reduction = motion.reduction};
            const auto camera = strip(photograph.camera, process.camera, moved_negative, imaging_film_role_returned);
            const auto loaded = Gate_pass::of(borrowed(photograph.taking.gate), photograph.taking.wear, negative_frame);
            const auto taken_motion = imaging_film_gate_moved(loaded.gate);
            auto lens_frame = camera.frame;
            const auto scale = 1.0F + taken_motion.reduction;
            lens_frame.motion = {.shift = (lens_frame.motion.shift - taken_motion.shift) / scale, .reduction = (1.0F + lens_frame.motion.reduction) / scale - 1.0F};
            const auto taking = loaded.on_moved_film(lens_frame);
            const auto taken = taking.apply(plan, marks, image, scene);
            auto exposure = photograph.exposure;
            const auto since = std::abs(std::int64_t{index});
            const auto left = static_cast<float>(std::int64_t{photograph.length} - 1 - since);
            const auto climbed = left >= 0.0F ? std::max(1.0F - (left / std::max(photograph.slowing, 1.0F)), 0.0F) : 0.0F;
            exposure.flicker += photograph.starting * std::exp2(-2.0F * static_cast<float>(since) / (photograph.settling > 0.0F ? photograph.settling : 1.0F)) + photograph.ending * climbed;
            const auto leaks = borrowed(photograph.leaks, photograph.leak_count);
            const auto fogged = plan.holds(imaging_film_role_exposed) ? plan.supplied(imaging_film_role_exposed)
                                : leaks.empty()                       ? Resource::none
                                                                      : leaked(plan, leaks, camera.frame, taking.gate.marking.frame, as_role(imaging_film_role_exposed, image), Resource::none);
            const bool spectral = plan.holds(imaging_film_role_spectrum);
            const bool stained = spectral && taking.wear.mark_count > 0U;
            const auto spectral_reach = spectral ? taking.reach() : std::vector{Reach{}};
            const auto light = plan.run({.function = "imaging_film_exposure"},
                as_role(imaging_film_role_light, image),
                {.resources = {taken, spectrum, fogged, table, stained ? marks.drawings : Resource::none, stained ? marks.guide : Resource::none},
                    .records = spectral ? std::vector{Record{exposure}, marked(taking.gate, taking.wear, lens_frame)} : std::vector{Record{exposure}},
                    .constants = {constant(imaging_film_constant_moved, spectral), constant(imaging_film_gate_constant_marked, stained)},
                    .reach = spectral_reach.empty() ? std::vector<Reach>{} : std::vector{Reach{}, spectral_reach.front()}});
            const auto negative = camera.process(plan, imaging_film_role_negative, light);
            const auto last = prints ? strip(photograph.print, process.print, printed_frame(camera.frame), imaging_film_role_print_returned) : camera;
            const auto printed = [&] {
                const auto through = plan.run({.function = "imaging_film_printing"}, image, {.resources = {negative, plan.supplied(imaging_film_role_dodging), table}, .reach = {Reach{}}});
                return last.process(plan, imaging_film_role_print, through);
            };
            const auto dyes = prints ? printed() : negative;
            const auto passed = as_role(imaging_film_role_transmitted, image);
            const auto transmitted = burning ? burned(plan, burn_on(last.frame), passed, {.first = photograph.first, .film = dyes, .table = table, .heat = imaging_film_role_heat, .crept = !straight})
                                             : plan.run({.function = "imaging_film_transmission"}, passed, {.resources = {dyes, table}, .records = {Record{last.frame}}, .reach = {Reach{}}});
            const auto shown = (straight ? showing : showing.on_moved_film(last_frame)).apply(plan, marks, image, transmitted, straight);
            const auto followed = straight ? showing.opened().apply(plan, {}, image, taken, true) : taken;
            const auto projected =
                plan.run({.function = "imaging_film_projection"}, as_role(imaging_film_role_projected, image), {.resources = {shown, table}, .records = {Record{last_frame}}, .reach = {Reach{}}});
            constexpr float lens_halo = 0.25F;
            constexpr float lens_halo_width = 2.3F;
            const auto focused = diffused(plan, image, last.frame.pixel, projected, packed_float4(process.projection.lens), lens_halo, lens_halo_width);
            plan.output({.function = "imaging_film_finish"},
                as_role(imaging_film_role_picture, plan.picture(scheduling_format_any)),
                {.resources = {focused, followed, table}, .records = {Record{photograph.finish}}, .reach = {Reach{}}});
            return plan;
        });
}

auto planned(const imaging_film_burning& burning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto pictures = std::popcount(request.held & role_mask(imaging_film_burn_role_picture, imaging_film_burn_role_dyes));
    return within("picture", pictures, 1.0, greatest_finite).and_then([&] { return accepted(burning); }).transform([&] {
        Plan plan{request, imaging_film_burn_role_transmitted};
        const auto any = plan.picture(scheduling_format_any);
        const bool filmed = plan.holds(imaging_film_burn_role_dyes);
        const auto film = plan.supplied(filmed ? imaging_film_burn_role_dyes : imaging_film_burn_role_picture, any);
        const auto table = plan.supplied(imaging_film_burn_role_table, plane(scheduling_format_any, imaging_film_table_width, imaging_film_table_height));
        const auto running = burning.seconds - imaging_film_stood(burning.stop, burning.seconds);
        const auto first = std::int64_t{burning.frame.index} - imaging_film_frame_index(burning.frame.gauge, running);
        plan.deliver(imaging_film_burn_role_transmitted, burned(plan, burning, any, {.first = first, .film = film, .table = table, .heat = imaging_film_burn_role_heat, .pictured = !filmed}));
        return plan;
    });
}

auto planned(const imaging_film_wearing& film, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(scheduling::sized(request, widest_picture),
        scheduling::supplies(request, imaging_film_wear_role_picture, "picture", film.leak_count == 0U || film.damage != nullptr || film.gate != nullptr),
        within("frame.pixel", film.frame.pixel, least_normal, greatest_finite),
        within("frame.gauge.picture", std::min(film.frame.gauge.picture.x, film.frame.gauge.picture.y), least_normal, greatest_finite),
        within("frame.gauge.pitch", film.frame.gauge.pitch, least_normal, greatest_finite),
        within("leak_count", film.leak_count, 0.0, imaging_light_leak_limit_leaks),
        carried("wear", film.wear))
        .transform([&] {
            Plan plan{request, imaging_film_wear_role_shown};
            const auto image = plan.picture(scheduling_format_rgba16_float);
            const auto marks = Supplied_marks::of(plan, imaging_film_wear_role_drawings, imaging_film_wear_role_guide);
            const auto shown = as_role(imaging_film_wear_role_shown, plan.picture(scheduling_format_any));
            const auto picture = plan.supplied(imaging_film_wear_role_picture);
            const auto leaks = borrowed(film.leaks, film.leak_count);
            const auto gate = borrowed(film.gate);
            const auto damage = borrowed(film.damage);
            const bool goes_on = damage || gate;
            const auto fogged = [&] {
                auto negative = film.frame;
                negative.stage = imaging_film_stage_kind_camera;
                return leaked(plan, leaks, negative, negative, goes_on ? image : shown, picture);
            };
            const auto exposed_film = leaks.empty() && goes_on ? picture : fogged();
            const auto dirty = damage ? worn(plan, *damage, borrowed(film.stock), true, film.wear, film.frame, marks, gate ? image : shown, exposed_film) : exposed_film;
            plan.deliver(imaging_film_wear_role_shown, gate ? Gate_pass::of(gate, film.wear, film.frame).apply(plan, marks, shown, dirty) : dirty);
            return plan;
        });
}

auto planned(const imaging_film_process& process, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_film_role_table};
    plan.output(film_table, table_format, tabled(process));
    return plan;
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_film, imaging_film_photograph, photograph)
SCHEDULING_PLAN(imaging_film_burn, imaging_film_burning, burning)
SCHEDULING_PLAN(imaging_film_wear, imaging_film_wearing, wearing)
SCHEDULING_PLAN(imaging_film_table, imaging_film_process, process)

}
