#include "sprites.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::buffer;
using scheduling::counting;
using scheduling::counts;
using scheduling::grouped;
using scheduling::pairs;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Listed {
    Resource ranked;
    Resource entries;
    Resource ranges;
};

struct Tiles {
    effect_sprite_grid grid;
    std::uint32_t finest;
    std::uint32_t every;

    static auto of(const effect_sprites& drawing, const scheduling_request& request) -> Tiles {
        const auto side = std::max(request.width, request.height);
        const auto levels = static_cast<std::uint32_t>(std::bit_width((side - 1U) / effect_sprite_tile)) + 1U;
        const auto held = [&](std::uint32_t level) {
            const auto across = effect_sprite_tile << level;
            return ((request.width + across - 1U) / across) * ((request.height + across - 1U) / across);
        };
        Tiles tiles{.grid = {.across = request.width, .down = request.height, .tiles = drawing.tiles, .levels = levels, .last = 0U, .first = {}}, .finest = held(0U), .every = 0U};
        const auto sizes = std::views::indices(levels) | std::views::transform(held);
        std::exclusive_scan(sizes.begin(), sizes.end(), std::ranges::begin(tiles.grid.first), 0U);
        tiles.every = std::ranges::fold_left(sizes, 0U, std::plus{});
        return tiles;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const effect_sprites& drawing, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return within("tiles", drawing.tiles, 4.0, effect_sprite_tile_limit)
        .and_then([&] { return within("rounds", drawing.rounds, 1.0, effect_sprite_round_limit); })
        .and_then([&] { return within("capacity", static_cast<double>(drawing.capacity) * drawing.tiles, 0.0, std::numeric_limits<std::uint32_t>::max()); })
        .and_then([&] { return within("width", request.width, 1.0, grid_longest_side); })
        .and_then([&] { return within("height", request.height, 1.0, grid_longest_side); });
}

auto listed(Plan& plan, const effect_sprites& drawing, const Tiles& tiles, Resource sprites, Resource count, Resource depth) -> Listed {
    const std::vector settings{Record{tiles.grid}, Record{drawing}};
    const auto every = grouped(plan, drawing.capacity, scheduling_group_threads, count);
    const auto kept = plan.run(every.over({.function = "effect_sprites_visible"}), counts(drawing.capacity), counting({.resources = {sprites, depth}, .records = settings}, drawing.capacity, count));
    const auto sums = scheduling::summed(plan, kept, drawing.capacity, count);
    const auto near = plan.run(
        every.over({.function = "effect_sprites_depths"}), std::array{pairs(drawing.capacity), buffer(sizeof(std::uint32_t))}, counting({.resources = {sprites, sums}}, drawing.capacity, count));
    const auto visible = near[1];
    const auto ranked = scheduling::sorted(plan, near[0], {.capacity = drawing.capacity, .first = scheduling_sort_digit_bits, .last = 32U, .descending = 0U}, visible);

    const auto shown = grouped(plan, drawing.capacity, scheduling_group_threads, visible);
    const auto crossings =
        plan.run(shown.over({.function = "effect_sprites_crossings"}), counts(drawing.capacity), counting({.resources = {sprites, ranked}, .records = settings}, drawing.capacity, visible));
    const auto starts = scheduling::summed(plan, crossings, drawing.capacity, visible);
    const auto most = drawing.capacity * drawing.tiles;
    const auto unordered = plan.run(shown.over({.function = "effect_sprites_list"}),
        std::array{pairs(most), buffer(sizeof(std::uint32_t))},
        counting({.resources = {sprites, ranked, starts}, .records = settings}, drawing.capacity, visible));
    const auto total = unordered[1];
    const auto entries =
        scheduling::sorted(plan, unordered[0], {.capacity = most, .first = 0U, .last = std::max(static_cast<std::uint32_t>(std::bit_width(tiles.every - 1U)), 1U), .descending = 0U}, total);
    const auto ranges = plan.scratch(buffer(std::uint64_t{tiles.every} * 2U * sizeof(std::uint32_t), true));
    plan.update(grouped(plan, most, scheduling_group_threads, total).over({.function = "effect_sprites_ranges"}), ranges, counting({.resources = {entries}}, most, total));
    return {.ranked = ranked, .entries = entries, .ranges = ranges};
}

auto planned(const effect_sprites& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(drawing, request).transform([&] {
        Plan plan{request, effect_sprites_role_picture};
        const auto tiles = Tiles::of(drawing, request);
        const auto picture = [&](scheduling_format format) { return plane(format, request.width, request.height); };
        const auto supplied = [&](effect_sprites_role role) { return plan.supplied(role, picture(scheduling_format_any)); };
        const auto wanted = [&](effect_sprites_role role, scheduling_format format) { return plan.wants(role) ? plan.result(role, picture(format)) : Resource::none; };
        const auto count = plan.supplied(effect_sprites_role_count, buffer(sizeof(std::uint32_t)));
        const auto sprites = plan.supplied(effect_sprites_role_sprites, buffer(std::uint64_t{drawing.capacity} * sizeof(effect_sprite)));
        const auto scene = supplied(effect_sprites_role_scene);
        const auto depth = supplied(effect_sprites_role_depth);
        const auto pictures = plan.supplied(effect_sprites_role_pictures, {.kind = scheduling_resource_kind_planes});
        const auto [ranked, entries, ranges] = listed(plan, drawing, tiles, sprites, count, depth);
        const std::array targets{
            plan.result(effect_sprites_role_picture, picture(scheduling_format_rgba16_float)),
            wanted(effect_sprites_role_nearest, scheduling_format_r32_float),
            wanted(effect_sprites_role_surface, scheduling_format_rgba16_float),
            wanted(effect_sprites_role_motion, scheduling_format_rg16_float),
            wanted(effect_sprites_role_identity, scheduling_format_r32_uint)
        };
        const auto drawn = [&](std::uint32_t round, const scheduling::Groups& groups, Resource resumed, Resource waits) {
            auto grid = tiles.grid;
            grid.last = round + 1U == drawing.rounds ? 1U : 0U;
            const auto resumes = resumed != Resource::none;
            const std::array constants{
                scheduling_constant{.index = effect_sprites_constant_by_pixel, .value = drawing.by_pixel != 0U ? 1U : 0U, .type = scheduling_constant_type_bool},
                scheduling_constant{.index = effect_sprites_constant_resumes, .value = resumes ? 1U : 0U, .type = scheduling_constant_type_bool}
            };
            const auto waiting = plan.scratch(pairs(tiles.finest));
            const auto next = plan.scratch(buffer(sizeof(std::uint32_t), true));
            std::vector<scheduling_argument> arguments{};
            const auto bind = [&](Resource resource, scheduling_access access) { arguments.push_back(plan.bound(arguments, resource, access)); };
            std::ranges::for_each(targets, [&](Resource target) { bind(target, resumes ? scheduling_access_updated : scheduling_access_written); });
            std::ranges::for_each(std::array{scene, depth, pictures}, [&](Resource read) { bind(read, scheduling_access_read); });
            bind(waiting, scheduling_access_written);
            bind(next, scheduling_access_updated);
            std::ranges::for_each(std::array{sprites, ranked, entries, ranges}, [&](Resource read) { bind(read, scheduling_access_read); });
            std::ranges::for_each(std::views::repeat(resumed, resumes ? 1 : 0), [&](Resource read) { bind(read, scheduling_access_read); });
            std::ranges::for_each(std::views::repeat(waits, resumes ? 1 : 0), [&](Resource read) { bind(read, scheduling_access_read); });
            const std::vector begun{Record{}, Record{tiles.finest}, Record{grid}, Record{drawing}};
            const std::vector gone_on{Record{grid}, Record{drawing}};
            plan.add(groups.over({.function = "effect_sprites_draw", .constants = constants.data(), .constant_count = constants.size()}), std::move(arguments), {.records = resumes ? gone_on : begun});
            return std::pair{waiting, next};
        };
        const auto first = drawn(0U, {.most = tiles.finest, .counted = Resource::none}, Resource::none, Resource::none);
        std::ranges::fold_left(std::views::iota(1U, drawing.rounds), first, [&](const auto& held, std::uint32_t round) {
            const auto& [waiting, waits] = held;
            return drawn(round, grouped(plan, tiles.finest, 1U, waits), waiting, waits);
        });
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_sprites_plan(const effect_sprites* sprites, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*sprites, *request); }, storage, size, refusal);
}
