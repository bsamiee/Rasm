#include "erosion.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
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
using graphics::scheduling::every;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::sized;
using graphics::scheduling::stated;
using graphics::scheduling::storage;
using graphics::scheduling::texture;
using graphics::scheduling::within_limits;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto eroded(const imaging_erosion& asked, const scheduling_request& request) -> Plan {
    constexpr auto smallest_side = 8.0F;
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
    const auto length = [&](std::uint32_t level) { return std::sqrt(over(level).texel_size.x * over(level).texel_size.y); };
    const auto steps = [&](std::uint32_t level) { return static_cast<std::uint32_t>(std::clamp(std::ceil(bed.travel / length(level)), 1.0F, static_cast<float>(imaging_relief_side))); };
    const auto halvings = [](float ratio, std::uint32_t least, std::uint32_t most) static { return std::clamp(ratio >= 2.0F ? static_cast<std::uint32_t>(std::ilogb(ratio)) : 0U, least, most); };
    const auto deepest = halvings(static_cast<float>(std::min(request.width, request.height)) / smallest_side, 0U, std::numeric_limits<std::uint32_t>::digits);
    const auto finest = halvings(bed.scale / length(0U), 0U, deepest);
    const auto levels = std::views::iota(finest, halvings(bed.travel / (fewest_steps * length(0U)), finest, deepest) + 1U);
    const auto run = [&](std::uint32_t level) { return static_cast<float>(steps(level)) * length(level); };
    const std::array dose{storm.storms / std::ranges::fold_left(levels | std::views::transform(run), 0.0F, std::plus{}), storm.storms / run(finest)};

    // --- [INPUTS]

    const auto maps =
        std::views::indices(std::uint32_t{imaging_erosion_role_positions}) | std::views::transform([&](std::uint32_t role) { return plan.supplied(role); }) | std::ranges::to<std::vector>();
    const auto positions = plan.supplied(imaging_erosion_role_positions);
    const auto charts = asked.continuations > 0U ? plan.required(imaging_erosion_role_charts, plan.picture(scheduling_format_any)) : plan.supplied(imaging_erosion_role_charts);
    const auto rows = asked.continuations > 0U ? plan.required(imaging_erosion_role_continuations, buffer(std::uint64_t{asked.continuations} * sizeof(imaging_continuation))) : Resource::none;
    const auto crossings = constant(imaging_erosion_constant_crossings, rows != Resource::none);
    const auto each_past = std::views::indices(std::min(asked.continuations, 1U));
    constexpr auto texels_beside = 4U;

    struct Crossing {
        Resource pasts{};
        Resource arrived{};
        scheduling_access access{};
    };

    const auto pass = [&](const char* function, std::uint32_t level, std::uint32_t count, std::span<const Resource> written, std::span<const Resource> read, const Crossing& crossing) {
        const auto& [width, height, _] = image(scheduling_format_any, level).extent;
        const auto planes = std::views::concat(written, read, maps, std::views::single(charts)) | std::ranges::to<std::vector>();
        std::vector arguments{storage(3U, crossing.pasts), storage(4U, rows), storage(5U, crossing.arrived, crossing.access)};
        std::ranges::transform(std::views::indices(static_cast<std::uint32_t>(planes.size())), std::back_inserter(arguments), [&](std::uint32_t slot) {
            return texture(slot, planes[slot], slot < written.size() ? scheduling_access_written : scheduling_access_read);
        });
        const scheduling_pass work{.function = function, .grid = {count > 0U ? count : width, count > 0U ? texels_beside : height, 1U}, .cut = scheduling_axis_flags_all};
        plan.add(work,
            std::move(arguments),
            {.records = {Record{asked.process}, Record{over(level)}, Record{dose}}, .constants = {crossings, constant(imaging_erosion_constant_arrivals, crossing.arrived != Resource::none)}});
    };
    const auto begun = [&](const auto& target, const auto& coarse, std::uint32_t level, Resource pasts) {
        pass("imaging_erosion_begin", level, 0U, std::array{target[0], target[1], target[2], target[4]}, std::array{coarse[0], coarse[1], coarse[4]}, {.pasts = pasts});
        return std::array{target[0], target[1], target[2], coarse[3], target[4]};
    };

    // --- [STORM]

    const auto resting = [&](imaging_erosion_role role, scheduling_format format) { return plan.wants(role) ? plan.result(role, image(format, finest)) : Resource::none; };
    const auto whole = plan.result(imaging_erosion_role_ground, image(scheduling_format_rgba32_float, 0U));
    const auto runoff = plan.result(imaging_erosion_role_runoff, image(scheduling_format_rgba16_float, finest));
    const auto rest = finest > 0U ? plan.scratch(image(scheduling_format_rgba32_float, finest)) : whole;
    const std::array ended{rest, resting(imaging_erosion_role_soil, scheduling_format_rgba16_float), resting(imaging_erosion_role_crust, scheduling_format_rg32_float), Resource::none, Resource::none};
    const auto stormed = [&](const std::array<Resource, 5U>& coarse, std::uint32_t level) {
        const auto made = [&](scheduling_format format, bool holds = true) { return holds ? plan.scratch(image(format, level)) : Resource::none; };
        const bool soils = plan.wants(imaging_erosion_role_soil);
        const bool windy = storm.push.x != 0.0F || storm.push.y != 0.0F;
        const bool salted = level == finest && (plan.wants(imaging_erosion_role_crust) || plan.holds(imaging_erosion_role_sources));
        const auto ground = [&] {
            const auto state = made(scheduling_format_rgba32_float);
            return std::array{
                state, made(scheduling_format_rgba16_float, soils), made(scheduling_format_rgba32_float, salted), made(scheduling_format_r32_float, windy), made(scheduling_format_rg32_float)
            };
        };
        const std::array turns{ground(), ground()};
        const std::array around{made(scheduling_format_rgba16_float), made(scheduling_format_rgba16_float), made(scheduling_format_rgba16_float, windy)};
        const auto shares = made(scheduling_format_rg32_float);
        const auto& [width, height, _] = image(scheduling_format_any, level).extent;
        const auto each_texel = [&](std::size_t bytes, bool zeroed) { return rows != Resource::none ? plan.scratch(buffer(std::uint64_t{width} * height * bytes, zeroed)) : Resource::none; };
        const auto arrived = each_texel(sizeof(imaging_relief_crossing), false);
        const auto nearness = each_texel(sizeof(std::uint32_t), true);
        const auto pasts = each_texel(sizeof(std::uint32_t), true);
        const auto beside = [&](Resource found) {
            const scheduling_pass work{.function = "imaging_erosion_pasts", .grid = {asked.continuations, texels_beside, 1U}, .cut = scheduling_axis_flags_all};
            const auto access = found == Resource::none ? scheduling_access_updated : scheduling_access_read;
            plan.add(work,
                {texture(0U, charts), storage(3U, Resource::none), storage(4U, rows), storage(5U, nearness, access), storage(7U, found, scheduling_access_updated)},
                {.records = {Record{asked.process}, Record{over(level)}, Record{dose}, Record{std::array{width, height}}}, .constants = {crossings}});
        };
        const auto held_planes = [&](const auto& held, Resource sent) { return std::array{held[0], held[1], held[2], around[0], sent, around[1], around[2], held[4], charts, held[3]}; };
        std::ranges::for_each(each_past, [&](std::uint32_t) {
            beside(Resource::none);
            beside(pasts);
        });
        pass("imaging_erosion_arrival", level, 0U, around, std::array{positions, charts}, {.pasts = pasts});
        const auto shared = [&](const std::array<Resource, 5U>& held, Resource brim, Resource crossed) {
            pass("imaging_erosion_shares", level, 0U, std::array{shares, brim}, held_planes(held, Resource::none), {.pasts = pasts, .arrived = crossed, .access = scheduling_access_written});
        };
        const auto first = begun(turns[0], coarse, level, pasts);
        std::ranges::for_each(std::views::indices(coarse[4] == Resource::none ? brims_followed : 0U), [&](std::uint32_t round) {
            const auto& [state, matter, crust, airborne, _] = first;
            shared(std::array{state, matter, crust, airborne, turns[round % 2U][4]}, turns[(round + 1U) % 2U][4], Resource::none);
        });
        return std::ranges::fold_left(std::views::indices(steps(level)), first, [&](const std::array<Resource, 5U>& held, std::uint32_t step) {
            const bool last = level == finest && step + 1U == steps(level);
            const auto& next = last ? ended : turns[(step + 1U) % 2U];
            shared(held, next[4], arrived);
            std::ranges::for_each(each_past, [&](std::uint32_t) {
                pass("imaging_erosion_crossed", level, asked.continuations, {}, held_planes(held, shares), {.pasts = pasts, .arrived = arrived, .access = scheduling_access_updated});
            });
            pass("imaging_erosion_step",
                level,
                0U,
                std::array{next[0], next[1], next[2], last ? runoff : Resource::none, next[3]},
                held_planes(held, shares),
                {.pasts = pasts, .arrived = arrived, .access = scheduling_access_read});
            return next;
        });
    };
    const auto rested = std::ranges::fold_left(levels | std::views::reverse, std::array<Resource, 5U>{}, stormed);
    std::ranges::for_each(std::views::indices(std::min(finest, 1U)), [&](std::uint32_t level) { begun(std::array<Resource, 5U>{whole}, std::array<Resource, 5U>{rested[0]}, level, Resource::none); });
    return plan;
}

}

// --- [INTERFACE]

size_t imaging_erosion_plan(
    const imaging_erosion* const erosion, const scheduling_request* const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) noexcept {
    const auto& [domain, process, continuations] = *erosion;
    const auto accepted = [&] { return every(sized(*request, imaging_relief_side), within_limits(*erosion, domain, process.storm.storms, process.ground.travel)); };
    return stated([&] { return accepted().transform([&] { return eroded(*erosion, *request); }); }, storage, size, refusal);
}
