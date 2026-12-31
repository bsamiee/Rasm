#include "sprites.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <limits>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/imaging/camera/aperture.h"
#include "graphics/scheduling/ordering.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "sprites.hxx"

namespace graphics::effects {

namespace {

using scheduling::buffer;
using scheduling::constant;
using scheduling::counting;
using scheduling::counts;
using scheduling::every;
using scheduling::grouped;
using scheduling::pairs;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Tiles {
    effect_sprite_grid grid;
    std::uint32_t finest;
    std::uint32_t every;

    static auto of(const effect_sprites& drawing, const scheduling_request& request) -> Tiles {
        const auto side = std::max(request.width, request.height);
        const auto levels = static_cast<std::uint32_t>(std::bit_width((side - 1U) / effect_sprite_tile)) + 1U;
        const auto held = [&](std::uint32_t level) {
            const auto across = std::uint32_t{effect_sprite_tile} << level;
            return ((request.width + across - 1U) / across) * ((request.height + across - 1U) / across);
        };
        effect_sprite_grid grid{.across = request.width, .down = request.height, .tiles = drawing.tiles, .levels = levels};
        const auto sizes = std::views::indices(levels) | std::views::transform(held);
        std::exclusive_scan(sizes.begin(), sizes.end(), std::ranges::begin(grid.first), 0U);
        return {.grid = grid, .finest = held(0U), .every = std::span{grid.first}[levels - 1U] + 1U};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sprite_buffers(Plan& plan, const effect_sprites& drawing, const Tiles& tiles, const Sprite_drawing& reads) -> std::array<Resource, 4> {
    const auto capacity = drawing.capacity;
    const std::vector settings{Record{tiles.grid}, Record{drawing}};
    const auto listed_by = [&](Resource count, const char* count_function, const char* list_function, Resource source, std::uint32_t most, const auto& inputs) {
        const auto group = grouped(plan, capacity, scheduling_group_threads, count);
        const auto over = [&](const char* function, const auto& target, scheduling::Reads records) {
            records.reach = {Reach{}};
            return plan.run(group.over({.function = function}), target, counting(std::move(records), capacity, count));
        };
        const auto kept = over(count_function, counts(capacity), {.resources = {reads.sprites, source}, .records = settings});
        return over(list_function, std::array{pairs(most), buffer<std::uint32_t>()}, inputs(scheduling::summed(plan, kept, capacity, count)));
    };
    const auto near =
        listed_by(reads.count, "effect_sprites_visible", "effect_sprites_depths", reads.depth, capacity, [&](Resource sums) { return scheduling::Reads{.resources = {reads.sprites, sums}}; });
    const auto ranked =
        drawing.order == effect_sprite_order_none ? near[0] : scheduling::sorted(plan, near[0], {.capacity = capacity, .first = scheduling_sort_digit_bits, .last = 32U, .descending = 0U}, near[1]);
    const auto most = capacity * drawing.tiles;
    const auto unordered = listed_by(near[1], "effect_sprites_crossings", "effect_sprites_list", ranked, most, [&](Resource firsts) {
        return scheduling::Reads{.resources = {reads.sprites, ranked, firsts}, .records = settings};
    });
    const auto [starts, entries] = scheduling::indexed(plan, unordered[0], {.capacity = most, .buckets = tiles.every}, unordered[1]);
    return {reads.sprites, ranked, entries, starts};
}

auto planned(const effect_sprites& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto slices = scheduling::includes(request.held, effect_sprites_role_froxel_light);
    return every(within_limits(drawing, drawing.tiles, drawing.rounds, drawing.support, drawing.bokeh.clipping, drawing.flash.share, drawing.flash.moment, drawing.flash.decay),
        within("capacity", static_cast<double>(drawing.capacity) * drawing.tiles, 0.0, std::numeric_limits<std::uint32_t>::max()),
        scheduling::supplies(request, effect_sprites_role_sprites, "sprites", drawing.capacity > 0U),
        scheduling::supplies(request, effect_sprites_role_froxel_transmission, "froxel_transmission", slices),
        slices ? every(within_limits(drawing.froxels), within("froxels.reach", drawing.froxels.reach, scheduling::least_normal, scheduling::greatest_finite))
               : std::expected<void, scheduling_refusal>{},
        sized(request))
        .transform([&] {
            Plan plan{request, effect_sprites_role_picture};
            draw_sprites(plan,
                drawing,
                request,
                {.sprites = drawing.capacity > 0U ? plan.supplied(effect_sprites_role_sprites, buffer<effect_sprite>(drawing.capacity)) : Resource::none,
                    .count = drawing.capacity > 0U ? scheduling::bounded_count(plan, effect_sprites_role_count, drawing.capacity) : Resource::none,
                    .scene = plan.supplied(effect_sprites_role_scene),
                    .depth = plan.supplied(effect_sprites_role_depth),
                    .pictures = plan.supplied(effect_sprites_role_pictures, scheduling::standing_whole({.kind = scheduling_resource_kind_planes})),
                    .light = plan.supplied(effect_sprites_role_light),
                    .transmission = plan.supplied(effect_sprites_role_transmission),
                    .froxel_light = plan.supplied(effect_sprites_role_froxel_light, {.kind = scheduling_resource_kind_volume}),
                    .froxel_transmission = plan.supplied(effect_sprites_role_froxel_transmission, {.kind = scheduling_resource_kind_volume}),
                    .picture = plan.result(effect_sprites_role_picture, plan.picture(scheduling_format_rgba16_float)),
                    .nearest = plan.wanted(effect_sprites_role_nearest, plan.picture(scheduling_format_r32_float)),
                    .surface = plan.wanted(effect_sprites_role_surface, plan.picture(scheduling_format_rgba16_float)),
                    .motion = plan.wanted(effect_sprites_role_motion, plan.picture(scheduling_format_rg16_float)),
                    .identity = plan.wanted(effect_sprites_role_identity, plan.picture(scheduling_format_r32_uint))});
            return plan;
        });
}

}

auto draw_sprites(Plan& plan, effect_sprites drawing, const scheduling_request& request, const Sprite_drawing& reads) -> void {
    auto& iris = drawing.bokeh.iris;
    iris.circumradius = iris.blades >= 3 && iris.squeeze > 0.0F ? imaging_iris_circumradius(iris.blades, iris.roundness) : 0.0F;
    const auto tiles = Tiles::of(drawing, request);
    const auto empty = [&] {
        const auto pair = plan.scratch(pairs(1U));
        return std::array{plan.scratch(buffer<effect_sprite>()), pair, pair, plan.scratch(buffer<std::uint32_t>(std::uint64_t{tiles.every} + 1U, true))};
    };
    const auto buffers = drawing.capacity == 0U ? empty() : sprite_buffers(plan, drawing, tiles, reads);
    const std::array targets{reads.picture, reads.nearest, reads.surface, reads.motion, reads.identity};
    const std::array sources{reads.scene, reads.depth, reads.pictures, reads.light, reads.transmission, reads.froxel_light, reads.froxel_transmission};
    std::array queued{Resource::none, Resource::none};
    std::ranges::for_each(std::views::indices(drawing.rounds), [&](std::uint32_t round) {
        const bool last = round + 1U == drawing.rounds;
        const auto previous = std::exchange(queued, std::array{plan.scratch(pairs(last ? 1U : tiles.finest)), plan.scratch(buffer<std::uint32_t>(1U, true))});
        const bool resumes = previous.back() != Resource::none;
        const auto groups = resumes ? grouped(plan, tiles.finest, 1U, previous.back()) : scheduling::Groups{.most = tiles.finest, .counted = Resource::none};
        auto grid = tiles.grid;
        grid.last = static_cast<std::uint32_t>(last);
        std::vector<scheduling_argument> arguments{};
        arguments.reserve(targets.size() + sources.size() + buffers.size() + queued.size() + previous.size());
        const auto bind = [&](Resource resource, scheduling_access access) {
            auto argument = plan.bound(arguments, resource, access);
            std::ranges::fill(argument.reach, static_cast<std::uint16_t>(access == scheduling_access_read));
            arguments.push_back(argument);
        };
        const auto read = [&](Resource resource) { bind(resource, scheduling_access_read); };
        std::ranges::for_each(targets, [&](Resource target) { bind(target, resumes ? scheduling_access_updated : scheduling_access_written); });
        std::ranges::for_each(sources, read);
        bind(queued.front(), scheduling_access_written);
        bind(queued.back(), scheduling_access_updated);
        std::ranges::for_each(std::views::concat(buffers, std::span{previous}.first(resumes ? previous.size() : 0UZ)), read);
        auto records = resumes ? std::vector<Record>{} : std::vector{Record{}, Record{tiles.finest}};
        records.emplace_back(grid);
        records.emplace_back(drawing);
        plan.add(groups.over({.function = "effect_sprites_draw"}),
            std::move(arguments),
            {.records = std::move(records), .constants = {constant(effect_sprites_constant_order, drawing.order), constant(effect_sprites_constant_resumes, resumes)}});
    });
}

SCHEDULING_PLAN(effect_sprites, effect_sprites, sprites)

}
