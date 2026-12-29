#include "erosion.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "domain.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "padding.h"

using graphics::scheduling::buffer;
using graphics::scheduling::constant;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Reads;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::storage;
using graphics::scheduling::texture;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Ground {
    Resource state{};
    Resource matter{};
    Resource crust{};
    Resource airborne{};
    Resource brim{};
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
    const std::array dose{storm.storms / std::ranges::fold_left(levels | std::views::transform(run), 0.0F, std::plus{}), storm.storms / run(finest)};

    // --- [INPUTS]

    const auto maps =
        std::views::indices(std::uint32_t{imaging_erosion_role_positions}) | std::views::transform([&](std::uint32_t role) { return plan.supplied(role); }) | std::ranges::to<std::vector>();
    const auto positions = plan.supplied(imaging_erosion_role_positions);
    const auto rows = asked.continuations > 0U ? std::optional{plan.required(imaging_erosion_role_continuations, buffer(asked.continuations * sizeof(imaging_continuation)))} : std::nullopt;
    const auto charts = rows ? plan.required(imaging_erosion_role_charts, plan.picture(scheduling_format_any)) : plan.supplied(imaging_erosion_role_charts);
    constexpr auto texels_beside = 4U;

    const auto passes = [&](std::uint32_t level, Resource pasts, Resource arrived = Resource::none) {
        const auto& [width, height, _] = image(scheduling_format_any, level).extent;
        Reads bindings{
            .records = {Record{asked.process}, Record{over(level)}, Record{dose}},
            .constants = {constant(imaging_erosion_constant_crossings, pasts != Resource::none), constant(imaging_erosion_constant_arrivals, arrived != Resource::none)}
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
            std::array{target.state, target.matter, target.crust, target.brim},
            std::array{coarse.state, coarse.matter, coarse.brim},
            maps,
            std::array{charts});
    };

    // --- [STORM]

    const auto resting = [&](imaging_erosion_role role, scheduling_format format) { return plan.wants(role) ? plan.result(role, image(format, finest)) : Resource::none; };
    const auto runoff = plan.result(imaging_erosion_role_runoff, image(scheduling_format_rgba16_float, finest));
    const auto rest = plan.scratch(image(scheduling_format_rgba32_float, finest));
    const Ground ended{.state = rest, .matter = resting(imaging_erosion_role_soil, scheduling_format_rgba16_float), .crust = resting(imaging_erosion_role_crust, scheduling_format_rg32_float)};
    const auto stormed = [&](const Ground& coarse, std::uint32_t level) {
        const auto made = [&](scheduling_format format, bool holds = true) { return holds ? plan.scratch(image(format, level)) : Resource::none; };
        const bool soils = plan.wants(imaging_erosion_role_soil);
        const bool windy = storm.push.x != 0.0F || storm.push.y != 0.0F;
        const bool salted = level == finest && (plan.wants(imaging_erosion_role_crust) || plan.holds(imaging_erosion_role_sources));
        const auto ground = [&] {
            return Ground{
                .state = made(scheduling_format_rgba32_float),
                .matter = made(scheduling_format_rgba16_float, soils),
                .crust = made(scheduling_format_rgba32_float, salted),
                .airborne = made(scheduling_format_r32_float, windy),
                .brim = made(scheduling_format_rg32_float)
            };
        };
        const std::array turns{ground(), ground()};
        const std::array around{made(scheduling_format_rgba16_float), made(scheduling_format_rgba16_float), made(scheduling_format_rgba16_float, windy)};
        const auto shares = made(scheduling_format_rg32_float);
        const auto& [width, height, _] = image(scheduling_format_any, level).extent;
        const auto each_texel = [&](std::size_t bytes, bool zeroed) { return rows ? plan.scratch(buffer(std::uint64_t{width} * height * bytes, zeroed)) : Resource::none; };
        const auto arrived = each_texel(sizeof(imaging_relief_crossing), false);
        const auto nearness = each_texel(sizeof(std::uint32_t), true);
        const auto pasts = each_texel(sizeof(std::uint32_t), true);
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
        prepare("imaging_erosion_arrival", scheduling_access_read, around, std::array{positions, charts}, maps);
        begin(prepare, turns[0], coarse);
        const auto held_planes = [&](const Ground& held, Resource sent) { return std::array{held.state, held.matter, held.crust, around[0], sent, around[1], around[2], held.brim, charts}; };
        const auto shared = [&](const auto& pass, const Ground& held, Resource brim, Resource flux = Resource::none) {
            pass("imaging_erosion_shares", scheduling_access_written, std::array{flux, brim}, held_planes(held, Resource::none));
        };
        const auto& [state, matter, crust, _, rim] = turns.front();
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
            advance("imaging_erosion_step",
                scheduling_access_read,
                std::array{next.state, next.matter, next.crust, last ? runoff : Resource::none, next.airborne},
                planes,
                std::array{held.airborne},
                maps);
            return next;
        });
    };
    const auto rested = std::ranges::fold_left(levels | std::views::reverse, Ground{}, stormed);
    const auto expanded = [&] {
        const auto whole = plan.scratch(image(scheduling_format_rgba32_float, 0U));
        begin(passes(0U, Resource::none), {.state = whole}, {.state = rested.state});
        return whole;
    };
    plan.deliver(imaging_erosion_role_ground, finest == 0U ? rested.state : expanded());
    return plan;
}

auto planned(const imaging_erosion& erosion, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return graphics::scheduling::every(
        graphics::scheduling::sized(request, imaging_relief_side), graphics::scheduling::within_limits(erosion, erosion.domain, erosion.process.storm.storms, erosion.process.ground.travel))
        .transform([&] { return eroded(erosion, request); });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_erosion, imaging_erosion, erosion)
