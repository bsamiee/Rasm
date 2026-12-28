#include "repair.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "downsampling.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/motion.h"
#include "restoration.h"
#include "restoration.hxx"

namespace graphics::imaging {

namespace {

using scheduling::around;
using scheduling::as_role;
using scheduling::every;
using scheduling::everywhere;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::texels;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

struct Donors {
    imaging_repair repair;
    std::vector<Resource> images;
    std::vector<Reach> reach;
};

struct Spread {
    std::vector<Resource> known;
    std::vector<Resource> joined;
};

struct Found {
    Resource places;
    Reach reach;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto carried(const imaging_picture_repair& settings, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& search = settings.search;
    const auto stated = static_cast<double>(imaging_repair_most_donors - settings.searches);
    return sized(request).and_then([&] { return every(supplies(request, imaging_repair_role_picture, "picture"), supplies(request, imaging_repair_role_holes, "holes")); }).and_then([&] {
        return every(within_limits(settings, settings.repair.black, settings.widest, settings.rounds, search.radius, settings.grain),
            within("repair.donors", settings.repair.donors, 0.0, stated),
            within("search.along", std::hypot(search.along.x, search.along.y), settings.searches != 0U ? 0.999 : 0.0, 1.001));
    });
}

// --- [SPREAD]

auto compared(const Donors& donors, Resource picture, Resource holes) -> Reads {
    Reads reads{.resources = {picture, holes}, .records = {Record{donors.repair}}, .reach = {Reach{}, Reach{}}};
    reads.resources.append_range(donors.images);
    reads.reach.append_range(donors.reach);
    return reads;
}

auto spread_out(Plan& plan, const Donors& donors, Resource picture, Resource holes, const scheduling_resource& content, float widest) -> Spread {
    auto levels = halvings(content);
    const auto to_middle = static_cast<std::size_t>(std::bit_width(static_cast<std::uint32_t>(std::ceil(0.5F * widest)) + 1U));
    levels.resize(widest > 0.0F ? std::min(levels.size(), to_middle) : levels.size());
    Spread spread{.known = {plan.run({.function = "imaging_repair_differences"}, content, compared(donors, picture, holes))}, .joined = {}};
    std::ranges::for_each(levels | std::views::drop(1),
        [&](const scheduling_resource& level) { spread.known.push_back(plan.run({.function = "imaging_spread_reduced"}, level, {.resources = {spread.known.back()}, .reach = {around(2U)}})); });
    spread.joined = std::vector(levels.size(), spread.known.back());
    std::ranges::for_each(std::views::indices(levels.size() - 1U) | std::views::reverse, [&](std::size_t level) {
        const Reads levels_beside{.resources = {spread.known[level], spread.joined[level + 1U]}, .reach = {around(1U), around(1U)}};
        spread.joined[level] = plan.run({.function = "imaging_spread_joined"}, levels[level], levels_beside);
    });
    return spread;
}

// --- [PATCHES]

auto sought(const imaging_patch_search& search, std::size_t level, float texel) -> Reach {
    const auto away = [&](float along, float aside) {
        return texels((std::abs(along) * search.reach + std::abs(aside) * search.aside + std::ldexp(static_cast<float>(search.radius + 1U), static_cast<int>(level))) / texel);
    };
    return {.across = away(search.along.x, search.along.y), .down = away(search.along.y, search.along.x)};
}

auto found_places(Plan& plan, const imaging_picture_repair& settings, const Spread& spread, const scheduling_resource& content) -> Found {
    constexpr Reach in_hole{};
    const auto& search = settings.search;
    const auto levels = halvings(content);
    const auto allowed = plan.supplied(imaging_repair_role_allowed, plane(scheduling_format_any, content.extent[0], content.extent[1]));
    const float side = 2.0F * static_cast<float>(search.radius) + 1.0F;
    const auto fitting =
        static_cast<std::size_t>(std::ranges::count_if(levels, [&](const scheduling_resource& level) { return static_cast<float>(std::min(level.extent[0], level.extent[1])) >= 4.0F * side; }));
    const bool told = settings.widest > 0.0F;
    const auto wanted = told ? static_cast<std::size_t>(std::max(std::ilogb(settings.widest / side) + 2, 1)) : levels.size();
    const auto coarsest = std::min({wanted, std::max(fitting, 1UZ), spread.known.size()}) - 1U;
    std::uint32_t draw{};
    Resource places{};
    std::ranges::for_each(std::views::indices(coarsest + 1U) | std::views::reverse, [&](std::size_t level) {
        const auto known = spread.known[level];
        const auto known_there = sought(search, level, std::ldexp(1.0F, static_cast<int>(level)));
        const auto field = [&](scheduling_format format) {
            auto texel = levels[level];
            texel.format = format;
            return texel;
        };
        const auto pass = [&](std::uint32_t step) {
            return Record{imaging_patch_pass{
                .search = search, .origin = {.x = settings.origin.x >> level, .y = settings.origin.y >> level}, .level = static_cast<std::uint32_t>(level), .step = step, .draw = draw++
            }};
        };
        const auto joined = [&](Resource filled) {
            return plan.run(
                {.function = "imaging_patches_joined"}, field(scheduling_format_rgba16_float), {.resources = {known, filled, places}, .records = {pass(0U)}, .reach = {known_there, in_hole, in_hole}});
        };
        const auto searched = [&](Resource filled, std::uint32_t step, scheduling_resource content_of) {
            const float tries = step == 0U ? places == Resource::none ? 24.0F : 1.0F : 13.0F;
            places = plan.run({.function = "imaging_patch_places", .weight = tries},
                content_of,
                {.resources = {known, filled, places, allowed}, .records = {pass(step)}, .reach = {known_there, in_hole, in_hole, sought(search, level, 1.0F)}});
        };
        searched(spread.joined[level], 0U, field(scheduling_format_rgba32_float));
        auto filled = joined(spread.joined[level]);
        std::ranges::for_each(std::views::iota(1U, settings.rounds + 1U), [&](std::uint32_t round) {
            const bool finished = level == 0U && round == settings.rounds;
            std::ranges::for_each(std::vector{4U, 2U, 1U}, [&](std::uint32_t step) {
                searched(filled, step, finished && step == 1U ? as_role(imaging_repair_role_places, field(scheduling_format_rgba32_float)) : field(scheduling_format_rgba32_float));
            });
            filled = joined(filled);
        });
    });
    return {.places = places, .reach = told ? around(texels(settings.widest + std::ldexp(static_cast<float>(search.radius), static_cast<int>(coarsest)))) : everywhere};
}

// --- [GRAIN]

auto grain_sizes(Plan& plan, const imaging_repair_grain& grain, Resource picture) -> Resource {
    const auto measured = [&] {
        const auto stated = grain.sizes != 0U ? grain.sizes : std::uint32_t{imaging_noise_most_sizes};
        const auto sizes = std::min(stated, most_levels(plan.picture(scheduling_format_any)));
        return noise_seen(plan, {.reduction = {.measured = 1U}, .measurement = grain.measurement, .levels = sizes}, picture, imaging_repair_role_noise).profile;
    };
    const auto row = plan.holds(imaging_repair_role_noise) ? plan.supplied(imaging_repair_role_noise, standing_whole(plane(scheduling_format_any, 0U, 0U))) : measured();
    return plan.run({.function = "imaging_grain_sizes", .grid = {1U, 1U, 1U}, .group = {1U, 1U, 1U}},
        standing_whole(plane(scheduling_format_rgba32_float, 1U + imaging_noise_most_sizes, 1U)),
        {.resources = {row}});
}

// --- [PICTURE]

auto planned(const imaging_picture_repair& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(settings, request).transform([&] {
        Plan plan{request, imaging_repair_role_repaired};
        const auto differences = plan.picture(scheduling_format_rgba32_float);
        const auto picture = plan.supplied(imaging_repair_role_picture);
        const auto holes = plan.supplied(imaging_repair_role_holes);
        auto smooth = settings.repair;
        smooth.donors = 0U;
        const Donors alone{.repair = smooth, .images = {}, .reach = {}};
        const auto grain = settings.grain.amount > 0.0F || plan.wants(imaging_repair_role_noise) ? grain_sizes(plan, settings.grain, picture) : Resource::none;
        const imaging_repair_grain_pass laid{.amount = settings.grain.amount, .seed = settings.search.seed, .origin = settings.origin};
        const auto repaired = [&](const Donors& donors, Resource source, Resource marks, Resource before, bool last) {
            const auto spread = spread_out(plan, donors, source, marks, differences, settings.widest);
            auto reads = compared(donors, source, marks);
            reads.resources.resize(2U + 2U * std::size_t{imaging_repair_most_donors});
            reads.resources.append_range(std::vector{spread.joined.front(), before, last && settings.grain.amount > 0.0F ? grain : Resource::none});
            reads.records.emplace_back(laid);
            const auto evidence = as_role(imaging_repair_role_evidence, plan.picture(scheduling_format_rgba16_float));
            const std::vector finished{as_role(imaging_repair_role_repaired, plan.picture(scheduling_format_any)), plan.wants(imaging_repair_role_evidence) ? evidence : scheduling_resource{}};
            const std::vector outputs = last ? finished : std::vector{plan.picture(scheduling_format_rgba32_float), plan.picture(scheduling_format_rgba16_float)};
            return plan.run({.function = "imaging_repaired"}, outputs, reads);
        };
        const auto offered = [&](std::uint32_t motion, const imaging_repair_donor& donor) {
            constexpr float widest_filter = 3.0F;
            return plan.holds(motion) ? everywhere : Reach{.across = texels(std::abs(donor.offset.x) + widest_filter), .down = texels(std::abs(donor.offset.y) + widest_filter)};
        };
        const auto first = offered(imaging_repair_role_first_motion, settings.repair.donor[0]);
        const auto second = offered(imaging_repair_role_second_motion, settings.repair.donor[1]);
        const std::vector images{
            plan.supplied(imaging_repair_role_first), plan.supplied(imaging_repair_role_second), plan.supplied(imaging_repair_role_first_motion), plan.supplied(imaging_repair_role_second_motion)
        };
        const auto searched = [&] {
            const imaging_repair_donor beside{.motion = shading_motion_field_displacement(1.0F), .seconds = 1.0F, .offset = {0.0F, 0.0F}, .evidence = imaging_repair_evidence_copied};
            const auto [places, across_hole] = plan.holds(imaging_repair_role_places)
                                                   ? Found{.places = plan.supplied(imaging_repair_role_places), .reach = around(1U)}
                                                   : found_places(plan, settings, spread_out(plan, alone, picture, holes, differences, settings.widest), differences);
            auto repair = settings.repair;
            repair.donor[1] = repair.donor[0];
            repair.donor[0] = beside;
            repair.donors += 1U;
            return Donors{.repair = repair, .images = {picture, images[0], places, images[2]}, .reach = {sought(settings.search, 1U, 1.0F), first, across_hole, around(1U)}};
        };
        const auto filled = [&](const Donors& donors) {
            const auto given = repaired(donors, picture, holes, Resource::none, false);
            return repaired(alone, given[0], given[1], given[1], true);
        };
        const auto donated = [&] { return filled(settings.searches != 0U ? searched() : Donors{.repair = settings.repair, .images = images, .reach = {first, second, around(1U), around(1U)}}); };
        settings.repair.donors + settings.searches > 0U ? donated() : repaired(alone, picture, holes, Resource::none, true);
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_repair_plan(const imaging_picture_repair* repair, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*repair, *request); }, storage, size, refusal);
}

}
