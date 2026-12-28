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

struct Listed {
    Resource ranked;
    Resource entries;
    Resource starts;
};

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
        Tiles tiles{.grid = {.across = request.width, .down = request.height, .tiles = drawing.tiles, .levels = levels, .last = 0U, .first = {}}, .finest = held(0U), .every = 0U};
        const auto sizes = std::views::indices(levels) | std::views::transform(held);
        std::exclusive_scan(sizes.begin(), sizes.end(), std::ranges::begin(tiles.grid.first), 0U);
        tiles.every = std::ranges::fold_left(sizes, 0U, std::plus{});
        return tiles;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto listed(Plan& plan, const effect_sprites& drawing, const Tiles& tiles, const Sprite_reads& reads) -> Listed {
    const auto sprites = reads.sprites;
    const auto count = reads.count;
    const std::vector settings{Record{tiles.grid}, Record{drawing}};
    const auto every = grouped(plan, drawing.capacity, scheduling_group_threads, count);
    const auto kept = plan.run(every.over({.function = "effect_sprites_visible"}),
        counts(drawing.capacity),
        counting({.resources = {sprites, reads.depth}, .records = settings, .reach = {Reach{}}}, drawing.capacity, count));
    const auto sums = scheduling::summed(plan, kept, drawing.capacity, count);
    const auto near = plan.run(every.over({.function = "effect_sprites_depths"}),
        std::array{pairs(drawing.capacity), buffer(sizeof(std::uint32_t))},
        counting({.resources = {sprites, sums}, .reach = {Reach{}}}, drawing.capacity, count));
    const auto visible = near[1];
    const auto ranked = drawing.order == effect_sprite_order_none
                            ? near[0]
                            : scheduling::sorted(plan, near[0], {.capacity = drawing.capacity, .first = scheduling_sort_digit_bits, .last = 32U, .descending = 0U}, visible);

    const auto shown = grouped(plan, drawing.capacity, scheduling_group_threads, visible);
    const auto crossings = plan.run(
        shown.over({.function = "effect_sprites_crossings"}), counts(drawing.capacity), counting({.resources = {sprites, ranked}, .records = settings, .reach = {Reach{}}}, drawing.capacity, visible));
    const auto firsts = scheduling::summed(plan, crossings, drawing.capacity, visible);
    const auto most = drawing.capacity * drawing.tiles;
    const auto unordered = plan.run(shown.over({.function = "effect_sprites_list"}),
        std::array{pairs(most), buffer(sizeof(std::uint32_t))},
        counting({.resources = {sprites, ranked, firsts}, .records = settings, .reach = {Reach{}}}, drawing.capacity, visible));
    const auto total = unordered[1];
    const auto [starts, entries] = scheduling::indexed(plan, unordered[0], {.capacity = most, .buckets = tiles.every}, total);
    return {.ranked = ranked, .entries = entries, .starts = starts};
}

auto draw(Plan& plan, const effect_sprites& settings, const scheduling_request& request, const Sprite_reads& reads, const Sprite_pictures& into) -> void {
    auto drawing = settings;
    auto& iris = drawing.bokeh.iris;
    iris.circumradius = iris.blades >= 3 && iris.squeeze > 0.0F ? imaging_iris_circumradius(iris.blades, iris.roundness) : iris.circumradius;
    const auto tiles = Tiles::of(drawing, request);
    const auto listing = listed(plan, drawing, tiles, reads);
    const auto go_on = [&](this const auto& self, std::uint32_t round, const scheduling::Groups& groups, Resource resumed, Resource waits) -> void {
        auto grid = tiles.grid;
        grid.last = round + 1U == drawing.rounds ? 1U : 0U;
        const auto resumes = resumed != Resource::none;
        const auto waiting = plan.scratch(pairs(tiles.finest));
        const auto next = plan.scratch(buffer(sizeof(std::uint32_t), true));
        const auto held = std::views::repeat(resumed, resumes ? 1 : 0);
        const auto counted = std::views::repeat(waits, resumes ? 1 : 0);
        std::vector<scheduling_argument> arguments{};
        const auto bind = [&](scheduling_access access) {
            return [&, access](Resource resource) {
                auto argument = plan.bound(arguments, resource, access);
                std::ranges::fill(argument.reach, static_cast<std::uint16_t>(access == scheduling_access_read));
                arguments.push_back(argument);
            };
        };
        std::ranges::for_each(std::array{into.picture, into.nearest, into.surface, into.motion, into.identity}, bind(resumes ? scheduling_access_updated : scheduling_access_written));
        std::ranges::for_each(std::array{reads.scene, reads.depth, reads.pictures, reads.light, reads.transmission, reads.froxel_light, reads.froxel_transmission}, bind(scheduling_access_read));
        bind(scheduling_access_written)(waiting);
        bind(scheduling_access_updated)(next);
        std::ranges::for_each(std::array{reads.sprites, listing.ranked, listing.entries, listing.starts}, bind(scheduling_access_read));
        std::ranges::for_each(held, bind(scheduling_access_read));
        std::ranges::for_each(counted, bind(scheduling_access_read));
        const std::vector begun{Record{}, Record{tiles.finest}, Record{grid}, Record{drawing}};
        const std::vector gone_on{Record{grid}, Record{drawing}};
        plan.add(groups.over({.function = "effect_sprites_draw"}),
            std::move(arguments),
            {.records = resumes ? gone_on : begun, .constants = {constant(effect_sprites_constant_order, drawing.order), constant(effect_sprites_constant_resumes, resumes)}});
        std::ranges::for_each(std::views::iota(round + 1U, std::min(round + 2U, drawing.rounds)), [&](std::uint32_t later) { self(later, grouped(plan, tiles.finest, 1U, next), waiting, next); });
    };
    go_on(0U, {.most = tiles.finest, .counted = Resource::none}, Resource::none, Resource::none);
}

}

// --- [INTERFACE]

auto drawable(const effect_sprites& drawing, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    return every(within_limits(drawing, drawing.tiles, drawing.rounds, drawing.support, drawing.bokeh.clipping, drawing.flash.share, drawing.flash.moment, drawing.flash.decay),
        within("capacity", static_cast<double>(drawing.capacity) * drawing.tiles, 0.0, std::numeric_limits<std::uint32_t>::max()),
        sized(request));
}

auto drawn(Plan& plan, const effect_sprites& drawing, const scheduling_request& request, const Sprite_reads& reads, Sprite_pictures into) -> Sprite_pictures {
    into.picture = into.picture == Resource::none ? plan.scratch(plan.picture(scheduling_format_rgba16_float)) : into.picture;
    draw(plan, drawing, request, reads, into);
    return into;
}

namespace {

auto planned(const effect_sprites& drawing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(drawing, request).transform([&] {
        Plan plan{request, effect_sprites_role_picture};
        const auto wanted = [&](effect_sprites_role role, scheduling_format format) { return plan.wants(role) ? plan.result(role, plan.picture(format)) : Resource::none; };
        const Sprite_reads reads{
            .sprites = plan.supplied(effect_sprites_role_sprites, buffer(std::uint64_t{drawing.capacity} * sizeof(effect_sprite))),
            .count = plan.supplied(effect_sprites_role_count, buffer(sizeof(std::uint32_t))),
            .scene = plan.supplied(effect_sprites_role_scene),
            .depth = plan.supplied(effect_sprites_role_depth),
            .pictures = plan.supplied(effect_sprites_role_pictures, scheduling::standing_whole({.kind = scheduling_resource_kind_planes})),
            .light = plan.supplied(effect_sprites_role_light),
            .transmission = plan.supplied(effect_sprites_role_transmission),
            .froxel_light = plan.supplied(effect_sprites_role_froxel_light, {.kind = scheduling_resource_kind_volume}),
            .froxel_transmission = plan.supplied(effect_sprites_role_froxel_transmission, {.kind = scheduling_resource_kind_volume})
        };
        draw(plan,
            drawing,
            request,
            reads,
            {.picture = plan.result(effect_sprites_role_picture, plan.picture(scheduling_format_rgba16_float)),
                .nearest = wanted(effect_sprites_role_nearest, scheduling_format_r32_float),
                .surface = wanted(effect_sprites_role_surface, scheduling_format_rgba16_float),
                .motion = wanted(effect_sprites_role_motion, scheduling_format_rg16_float),
                .identity = wanted(effect_sprites_role_identity, scheduling_format_r32_uint)});
        return plan;
    });
}

}

extern "C" auto effect_sprites_plan(const effect_sprites* sprites, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*sprites, *request); }, storage, size, refusal);
}

}
