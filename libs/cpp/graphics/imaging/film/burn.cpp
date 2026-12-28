#include "burn.hpp"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "burn.h"
#include "emulsions.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Digest;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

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

auto state_of(const Imaging_film_burning& burning) -> scheduling_resource {
    auto content = plane(scheduling_format_rgba16_float, imaging_film_burn_cells, imaging_film_burn_planes * imaging_film_burn_cells);
    auto frame = burning.frame;
    frame.index = burning.stopped;
    content.identity = Digest{}.add(std::as_bytes(std::span{&burning.burn, 1UZ})).add(std::as_bytes(std::span{&burning.stop, 1UZ})).add(std::as_bytes(std::span{&frame, 1UZ})).value();
    return content;
}

auto pass_of(const Imaging_film_burning& burning, const Heat_step& step, double burned, bool pictured) -> Record {
    const auto& [seconds, before, burn, stop, frame, stopped] = burning;
    const auto pace = double{burn.lamp.pace};
    return Record{Imaging_film_burn_pass{
        .burn = burn,
        .frame = frame,
        .stopped = stopped,
        .step = step.index,
        .duration = static_cast<float>(step.duration),
        .crawled = imaging_film_crawled(stop, double{stop.start} + (pace > 0.0 ? burned / pace : 0.0)),
        .pictured = pictured ? 1U : 0U
    }};
}

auto planned(const Imaging_film_burning& burning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto pictures = std::uint64_t{1} << imaging_film_burn_role_picture | std::uint64_t{1} << imaging_film_burn_role_dyes;
    return within("picture", (request.held & pictures) != 0U ? 1.0 : 0.0, 1.0, 1.0).and_then([&] { return accepted(burning); }).transform([&] {
        Plan plan{request, imaging_film_burn_role_transmitted};
        const auto any = plane(scheduling_format_any, request.width, request.height);
        const bool filmed = plan.holds(imaging_film_burn_role_dyes);
        const auto film = plan.supplied(filmed ? imaging_film_burn_role_dyes : imaging_film_burn_role_picture, any);
        const auto table = plan.supplied(imaging_film_burn_role_table, plane(scheduling_format_any, film_table_width, film_table_height));
        burned(plan, burning, as_role(imaging_film_burn_role_transmitted, any), {.film = film, .table = table, .pictured = !filmed}, 0U);
        return plan;
    });
}

}

auto accepted(const Imaging_film_burning& burning) -> std::expected<void, scheduling_refusal> {
    constexpr auto least = std::numeric_limits<float>::min();
    constexpr auto most = std::numeric_limits<float>::max();
    const auto& [center, beam, pace, heating, cooling, spreading, soaking, absorption, unevenness, unevenness_size] = burning.burn.lamp;
    return within("frame.pixel", double{burning.frame.pixel}, least, most)
        .and_then([&] { return within("frame.gauge.picture", double{std::max(burning.frame.gauge.picture.x, burning.frame.gauge.picture.y)}, least, most); })
        .and_then([&] { return within("burn.lamp.beam", double{beam}, least, most); })
        .and_then([&] { return within("burn.lamp.pace", double{pace}, 0.0, most); })
        .and_then([&] { return within("burn.lamp.heating", double{heating}, 0.0, most); })
        .and_then([&] { return within("burn.lamp.soaking", double{soaking}, least, most); })
        .and_then([&] { return within("burn.lamp.unevenness_size", double{unevenness_size}, least, most); })
        .and_then([&] { return within("burn.blisters.size", double{burning.burn.blisters.size}, least, most); })
        .and_then([&] { return within("burn.support.shards", double{burning.burn.support.shards}, least, most); })
        .and_then([&] { return within("seconds", burning.seconds, 0.0, most); });
}

auto burned(Plan& plan, const Imaging_film_burning& burning, const scheduling_resource& output, const Burning_film& film, std::uint32_t pair) -> Resource {
    const Heat_schedule schedule{.heating = double{burning.burn.lamp.heating}};
    const auto pace = double{burning.burn.lamp.pace};
    const auto now = pace * imaging_film_stood(burning.stop, burning.seconds);
    const auto before = pace * imaging_film_stood(burning.stop, burning.before);
    const auto state = state_of(burning);
    const auto held = plan.kept(pair, state);
    const bool goes_on = held.previous != Resource::none && before > 0.0 && burning.before <= burning.seconds;
    const auto whole = schedule.whole(now);
    const auto taken = schedule.between(goes_on ? schedule.whole(before) : 0U, whole);

    const auto heated = [&](Resource from, const Heat_step& step, Resource into) {
        const bool starts = from == Resource::none;
        plan.update({.function = "imaging_film_burn_heat", .grid = {state.extent[0], state.extent[1], 1U}, .cut = scheduling_axis_flags_all},
            into,
            {.resources = {from, starts ? film.film : Resource::none, film.table}, .records = {pass_of(burning, step, schedule.start(step.index) + 0.5 * step.duration, film.pictured)}},
            scheduling_access_written);
        return into;
    };
    const auto place = [&](bool last) { return last ? held.next : plan.scratch(state); };
    const Heat_step still{.index = whole, .duration = 0.0};
    const auto first = goes_on && !taken.empty() ? held.previous : heated(goes_on ? held.previous : Resource::none, still, place(taken.empty()));
    const auto reached =
        std::ranges::fold_left(std::views::indices(taken.size()), first, [&](Resource from, std::size_t index) { return heated(from, taken[index], place(index + 1U == taken.size())); });
    const auto left = now - schedule.start(whole);
    const auto shown = left > 0.0 ? heated(reached, {.index = whole, .duration = left}, plan.scratch(state)) : reached;
    return plan.run({.function = "imaging_film_burn"}, output, {.resources = {film.film, film.table, shown}, .records = {pass_of(burning, still, now, film.pictured)}});
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_film_burn_plan(const Imaging_film_burning* burning, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*burning, *request); }, storage, size, refusal);
}
