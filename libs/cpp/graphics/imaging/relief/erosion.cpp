#include "erosion.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "domain.h"
#include "padding.h"

namespace {

using graphics::scheduling::buffer;
using graphics::scheduling::constant;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reads;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::storage;
using graphics::scheduling::texture;

// --- [TYPES] ---------------------------------------------------------------------------

struct Ground {
    Resource state{};
    Resource matter{};
    Resource crust{};
    Resource airborne{};
    Resource brim{};
    Resource runoff{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto eroded(const imaging_erosion& asked, const scheduling_request& request) -> Plan {
    constexpr auto smallest_side = 8U;
    constexpr auto fewest_steps = 16.0F;
    constexpr auto brims_followed = 64U;
    Plan plan{request, imaging_erosion_role_ground};
    const auto& [storm, bed] = asked.process;

    // --- [LEVELS]

    const auto image = [&](scheduling_format format, std::uint32_t level) { return plane(format, std::max(request.width >> level, 1U), std::max(request.height >> level, 1U)); };
    const auto over = [&](std::uint32_t level) {
        const auto& [width, height, _] = image(scheduling_format_any, level).extent;
        const auto [across, down] = std::array{static_cast<float>(request.width) / static_cast<float>(width), static_cast<float>(request.height) / static_cast<float>(height)};
        return imaging_relief_domain{.texel_size = {asked.domain.texel_size.x * across, asked.domain.texel_size.y * down}, .across = asked.domain.across, .down = asked.domain.down};
    };
    const auto length = [&](std::uint32_t level) {
        const auto [x, y] = over(level).texel_size;
        return std::sqrt(x * y);
    };
    const auto steps = [&](std::uint32_t level) { return static_cast<std::uint32_t>(std::clamp(std::ceil(bed.travel / length(level)), 1.0F, static_cast<float>(imaging_relief_side))); };
    const auto deepest = std::bit_width(std::max(std::min(request.width, request.height) / smallest_side, 1U)) - 1;
    const auto halvings = [&](float ratio) { return static_cast<std::uint32_t>(std::clamp(std::ilogb(std::max(1.0F, ratio)), 0, deepest)); };
    const auto pitch = length(0U);
    const auto finest = halvings(bed.scale / pitch);
    const auto levels = std::views::iota(finest, std::max(finest, halvings(bed.travel / (fewest_steps * pitch))) + 1U);
    const auto run = [&](std::uint32_t level) { return static_cast<float>(steps(level)) * length(level); };
    const auto distance = std::ranges::fold_left(levels | std::views::transform(run), 0.0F, std::plus{});
    const std::array dose{storm.storms / distance, storm.storms > 0.0F ? 1.0F / run(finest) : 0.0F, asked.reach.x, asked.reach.y};

    // --- [INPUTS]

    std::array<Resource, imaging_erosion_role_positions> maps{};
    std::ranges::transform(std::views::indices(std::uint32_t{imaging_erosion_role_positions}), maps.begin(), [&](std::uint32_t role) { return plan.supplied(role); });
    const auto positions = plan.supplied(imaging_erosion_role_positions);
    const auto rows = asked.continuations > 0U ? std::optional{plan.required(imaging_erosion_role_continuations, buffer<imaging_continuation>(asked.continuations))} : std::nullopt;
    const auto charts = rows ? plan.required(imaging_erosion_role_charts, plan.picture()) : plan.supplied(imaging_erosion_role_charts);
    constexpr auto texels_beside = 4U;

    const auto passes = [&](std::uint32_t level, Resource pasts, Resource arrived = Resource::none, bool ending = false) {
        const auto& [width, height, _] = image(scheduling_format_any, level).extent;
        Reads bindings{
            .records = {Record{asked.process}, Record{over(level)}, Record{dose}},
            .constants = {
                constant(imaging_erosion_constant_crossings, pasts != Resource::none),
                constant(imaging_erosion_constant_arrivals, arrived != Resource::none),
                constant(imaging_erosion_constant_ending, ending)
            }
        };
        return [&, width, height, pasts, arrived, settings = std::move(bindings)](const char* function, scheduling_access access, std::span<const Resource> written, const auto&... read) {
            const bool crosses = access == scheduling_access_updated;
            const scheduling_pass work{.function = function, .grid = {crosses ? asked.continuations : width, crosses ? texels_beside : height, 1U}, .cut = scheduling_axis_flags_all};
            const std::array buffers{storage(3U, pasts), storage(4U, rows.value_or(Resource::none)), storage(5U, arrived, access)};
            const auto bound = std::ranges::subrange{buffers.begin(), std::ranges::find(buffers, 0U, &scheduling_argument::resource)};
            const auto planes = std::views::concat(written, read...);
            const auto bind = [&](std::uint32_t slot, Resource held) { return texture(slot, held, slot < written.size() ? scheduling_access_written : scheduling_access_read); };
            const auto textures = std::views::zip_transform(bind, std::views::indices(static_cast<std::uint32_t>(planes.size())), planes);
            plan.add(work, std::views::concat(bound, textures) | std::ranges::to<std::vector>(), settings);
        };
    };
    const auto begin = [&](const auto& pass, const Ground& target, const Ground& coarse) {
        pass("imaging_erosion_begin",
            scheduling_access_read,
            std::array{target.state, target.matter, target.crust, target.brim, target.runoff},
            std::array{coarse.state, coarse.matter, coarse.brim, coarse.crust, coarse.runoff},
            maps,
            std::array{charts});
    };

    // --- [STORM]

    const auto results = [&](std::uint32_t level) {
        const auto output = [&](imaging_erosion_role role, scheduling_format format) { return plan.wants(role) ? plan.scratch(image(format, level)) : Resource::none; };
        return Ground{
            .state = plan.scratch(image(scheduling_format_rgba32_float, level)),
            .matter = output(imaging_erosion_role_soil, scheduling_format_rgba16_float),
            .crust = output(imaging_erosion_role_crust, scheduling_format_rg32_float),
            .runoff = output(imaging_erosion_role_runoff, scheduling_format_rgba16_float)
        };
    };
    const auto ended = results(finest);
    const bool windy = storm.push.x != 0.0F || storm.push.y != 0.0F;
    const bool salts = plan.wants(imaging_erosion_role_crust) || plan.holds(imaging_erosion_role_sources);
    const auto stormed = [&](const Ground& coarse, std::uint32_t level) {
        const auto made = [&](scheduling_format format, bool holds = true) { return holds ? plan.scratch(image(format, level)) : Resource::none; };
        const auto ground = [&] {
            return Ground{
                .state = made(scheduling_format_rgba32_float),
                .matter = made(scheduling_format_rgba16_float, ended.matter != Resource::none),
                .crust = made(scheduling_format_rgba32_float, level == finest && salts),
                .airborne = made(scheduling_format_r32_float, windy),
                .brim = made(scheduling_format_rg32_float)
            };
        };
        const std::array turns{ground(), ground()};
        const std::array around{made(scheduling_format_rgba16_float), made(scheduling_format_rgba16_float), made(scheduling_format_rgba16_float, windy)};
        const auto shares = made(scheduling_format_rg32_float);
        const auto& [width, height, _] = image(scheduling_format_any, level).extent;
        const auto cells = std::uint64_t{width} * height;
        const auto arrived = rows ? plan.scratch(buffer<imaging_relief_crossing>(cells)) : Resource::none;
        const auto cleared = [&] { return rows ? plan.scratch(buffer<std::uint32_t>(cells, true)) : Resource::none; };
        const auto nearness = cleared();
        const auto pasts = cleared();
        std::ranges::for_each(rows, [&](Resource links) {
            const scheduling_pass work{.function = "imaging_erosion_pasts", .grid = {asked.continuations, texels_beside, 1U}, .cut = scheduling_axis_flags_all};
            std::ranges::for_each(std::array{Resource::none, pasts}, [&](Resource found) {
                const auto access = found == Resource::none ? scheduling_access_updated : scheduling_access_read;
                plan.add(work,
                    {texture(0U, charts), storage(3U, Resource::none), storage(4U, links), storage(5U, nearness, access), storage(7U, found, scheduling_access_updated)},
                    {.records = {Record{}, Record{}, Record{}, Record{std::array{width, height}}}, .constants = {constant(imaging_erosion_constant_crossings, true)}});
            });
        });
        const auto prepare = passes(level, pasts);
        const auto advance = passes(level, pasts, arrived);
        const auto finish = passes(level, pasts, arrived, true);
        prepare("imaging_erosion_arrival", scheduling_access_read, around, std::array{positions, charts}, maps);
        begin(prepare, turns[0], coarse);
        const auto held_planes = [&](const Ground& held, Resource sent) { return std::array{held.state, held.matter, held.crust, around[0], sent, around[1], around[2], held.brim, charts}; };
        const auto shared = [&](const auto& pass, const Ground& held, Resource brim, Resource flux = Resource::none) {
            pass("imaging_erosion_shares", scheduling_access_written, std::array{flux, brim}, held_planes(held, Resource::none));
        };
        const auto& [state, matter, crust, _, rim, _] = turns.front();
        const auto brims = std::views::indices(coarse.brim == Resource::none ? brims_followed : 0U);
        const auto first = std::ranges::fold_left(brims, rim, [&](Resource held, std::uint32_t round) {
            const auto next = turns[(round + 1U) % turns.size()].brim;
            shared(prepare, {.state = state, .brim = held}, next);
            return next;
        });
        const auto count = steps(level);
        const Ground initial{.state = state, .matter = matter, .crust = crust, .airborne = coarse.airborne, .brim = first};
        return std::ranges::fold_left(std::views::indices(count), initial, [&](const Ground& held, std::uint32_t step) {
            const bool last = level == finest && step + 1U == count;
            const auto& next = last ? ended : turns[(step + 1U) % turns.size()];
            shared(advance, held, next.brim, shares);
            const auto planes = held_planes(held, shares);
            std::ranges::for_each(rows, [&](Resource) { advance("imaging_erosion_crossed", scheduling_access_updated, {}, planes); });
            (last ? finish : advance)(
                "imaging_erosion_step", scheduling_access_read, std::array{next.state, next.matter, next.crust, next.runoff, next.airborne}, planes, std::array{held.airborne}, maps);
            return next;
        });
    };
    const auto rested = std::ranges::fold_left(levels | std::views::reverse, Ground{}, stormed);
    const auto expanded = [&] {
        const auto whole = results(0U);
        begin(passes(0U, Resource::none), whole, rested);
        return whole;
    };
    const auto output = finest == 0U ? rested : expanded();
    plan.deliver(imaging_erosion_role_ground, output.state);
    plan.deliver(imaging_erosion_role_soil, output.matter);
    plan.deliver(imaging_erosion_role_crust, output.crust);
    plan.deliver(imaging_erosion_role_runoff, output.runoff);
    return plan;
}

auto planned(const imaging_erosion& erosion, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return graphics::scheduling::every(graphics::scheduling::sized(request, imaging_relief_side),
        graphics::scheduling::within_limits(erosion),
        graphics::scheduling::supplies(request, imaging_erosion_role_levels, "levels"),
        graphics::scheduling::supplies(request, imaging_erosion_role_continuations, "continuations", erosion.continuations > 0U),
        graphics::scheduling::supplies(request, imaging_erosion_role_charts, "charts", erosion.continuations > 0U))
        .transform([&] { return eroded(erosion, request); });
}

}

SCHEDULING_PLAN(imaging_erosion, imaging_erosion, erosion)
