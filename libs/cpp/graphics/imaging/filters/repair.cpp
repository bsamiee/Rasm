#include "repair.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>

#include "graphics/imaging/motion.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/motion.h"

#include "downsampling.hxx"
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
    imaging_repair repair{};
    std::array<Resource, 2UZ * imaging_repair_most_donors> images{};
    std::array<Reach, 2UZ * imaging_repair_most_donors> reach{};

    auto compared(Resource picture, Resource holes, std::span<const Resource> extra = {}) const -> Reads {
        return {
            .resources = {std::from_range, std::views::concat(std::array{picture, holes}, images, extra)},
            .records = {Record{repair}},
            .reach = {std::from_range, std::views::concat(std::array{Reach{}, Reach{}}, reach)}
        };
    }
};

struct Found {
    Resource places{};
    Reach reach{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto carried(const imaging_picture_repair& settings, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& search = settings.search;
    const auto stated = static_cast<double>(imaging_repair_most_donors) - settings.searches;
    const auto movement = [&](const imaging_repair_donor& donor, std::uint32_t row) {
        const auto role = row == 1U ? imaging_repair_role_first_motion : imaging_repair_role_second_motion;
        return every(supplies(request, row == 1U ? imaging_repair_role_first : imaging_repair_role_second, "repair.donor", true, row),
            motion_span(donor.motion, scheduling::includes(request.held, role), "repair.donor.motion.span", row),
            scheduling::finite("repair.donor.seconds", donor.seconds),
            scheduling::finite("repair.donor.offset", donor.offset));
    };
    return every(sized(request),
        supplies(request, imaging_repair_role_picture, "picture"),
        supplies(request, imaging_repair_role_holes, "holes"),
        within_limits(settings, settings.repair.black, settings.widest, settings.grain),
        within("searches", settings.searches, 0.0, 1.0),
        within("repair.donors", settings.repair.donors, 0.0, stated),
        scheduling::each_row(settings.repair.donor | std::views::take(settings.repair.donors), movement),
        settings.searches != 0U ? every(within_limits(settings, settings.rounds, search), within("search.along", std::hypot(search.along.x, search.along.y), 0.999, 1.001))
                                : std::expected<void, scheduling_refusal>{});
}

// --- [PATCHES]

auto sought(const imaging_patch_search& search, std::uint32_t level, float texel) -> Reach {
    const auto away = [&](float along, float aside) {
        return texels((std::abs(along) * search.reach + std::abs(aside) * search.aside + std::ldexp(static_cast<float>(search.radius + 1U), static_cast<int>(level))) / texel);
    };
    return {.across = away(search.along.x, search.along.y), .down = away(search.along.y, search.along.x)};
}

auto found_places(Plan& plan, const imaging_picture_repair& settings, Resource source, const scheduling_resource& content) -> Found {
    constexpr std::array steps{4U, 2U, 1U};
    constexpr auto stride = static_cast<std::uint32_t>(steps.size()) + 1U;
    const auto& search = settings.search;
    const auto levels = halvings(content, settings.widest);
    const auto allowed = plan.supplied(imaging_repair_role_allowed, scheduling::any_size(plan.picture()));
    const float side = 2.0F * static_cast<float>(search.radius) + 1.0F;
    const auto fits = [&](const scheduling_resource& level) { return static_cast<float>(std::min(level.extent[0], level.extent[1])) >= 4.0F * side; };
    const auto fitting = static_cast<std::uint32_t>(std::ranges::count_if(levels, fits));
    const bool told = settings.widest > 0.0F;
    const auto wanted = told ? static_cast<std::uint32_t>(std::max(std::ilogb(settings.widest / side) + 2, 1)) : fitting;
    const auto coarsest = std::max(std::min(wanted, fitting), 1U) - 1U;
    const auto refined = [&](std::uint32_t level, Resource known, Resource joined, Resource prior) {
        struct Match {
            Resource places;
            Resource filled;
        };

        const auto first = (coarsest - level) * (2U + stride * settings.rounds);
        const auto known_there = sought(search, level, std::ldexp(1.0F, static_cast<int>(level)));
        const auto permitted = sought(search, level, 1.0F);
        auto light = levels[level];
        light.format = scheduling_format_rgba16_float;
        const auto searched = [&](Resource places, Resource filled, std::uint32_t step, std::uint32_t draw) {
            const imaging_patch_pass pass{.search = search, .origin = {.x = settings.origin.x >> level, .y = settings.origin.y >> level}, .level = level, .step = step, .draw = first + draw};
            const float tries = step != 0U ? 13.0F : places == Resource::none ? 24.0F : 1.0F;
            return plan.run({.function = "imaging_patch_places", .weight = tries},
                levels[level],
                {.resources = {known, filled, places, allowed}, .records = {Record{pass}}, .reach = {known_there, Reach{}, Reach{}, permitted}});
        };
        const Match seeded{.places = searched(prior, joined, 0U, 0U), .filled = joined};
        return std::ranges::fold_left(std::views::indices(settings.rounds), seeded, [&](const Match& held, std::uint32_t round) {
            const auto filled = plan.run({.function = "imaging_patches_joined"}, light, {.resources = {known, held.filled, held.places}, .records = {Record{search}}, .reach = {known_there}});
            const auto advance = [&](Resource places, std::uint32_t tap) { return searched(places, filled, steps[tap], 2U + stride * round + tap); };
            return Match{.places = std::ranges::fold_left(std::views::indices(stride - 1U), held.places, advance), .filled = filled};
        }).places;
    };
    const auto places = spread_light(
        plan, source, levels, [&](std::uint32_t level, Resource known, Resource joined, Resource prior) { return level <= coarsest ? refined(level, known, joined, prior) : Resource::none; });
    plan.deliver(imaging_repair_role_places, places);
    return {.places = places, .reach = told ? around(texels(settings.widest + std::ldexp(static_cast<float>(search.radius), static_cast<int>(coarsest)))) : everywhere};
}

// --- [GRAIN]

auto grain_sizes(Plan& plan, const imaging_repair_grain& grain, Resource picture) -> Resource {
    const auto measured = [&] {
        const auto stated = grain.sizes != 0U ? grain.sizes : std::uint32_t{imaging_noise_most_sizes};
        const auto sizes = std::min(stated, most_levels(plan.picture()));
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
        const Donors alone{.repair = smooth};
        const auto grain = settings.grain.amount > 0.0F || plan.wants(imaging_repair_role_noise) ? grain_sizes(plan, settings.grain, picture) : Resource::none;
        const imaging_repair_grain_pass laid{.amount = settings.grain.amount, .seed = settings.search.seed, .origin = settings.origin};
        const auto difference = [&](const Donors& donors, Resource source, Resource marks) {
            return plan.run({.function = "imaging_repair_differences"}, differences, donors.compared(source, marks));
        };
        const auto repaired = [&](const Donors& donors, Resource source, Resource marks, Resource before = Resource::none) {
            const bool last = donors.repair.donors == 0U;
            const auto spread = spread_light(plan, difference(donors, source, marks), differences, settings.widest);
            auto reads = donors.compared(source, marks, std::array{spread, before, last && settings.grain.amount > 0.0F ? grain : Resource::none});
            reads.records.emplace_back(laid);
            const auto marks_content = plan.picture(scheduling_format_rgba16_float);
            const auto evidence = plan.wants(imaging_repair_role_evidence) ? as_role(imaging_repair_role_evidence, marks_content) : scheduling_resource{};
            const std::array outputs = last ? std::array{as_role(imaging_repair_role_repaired, plan.picture()), evidence} : std::array{differences, marks_content};
            return plan.run({.function = "imaging_repaired"}, outputs, reads);
        };
        const auto offered = [&](std::uint32_t motion, const imaging_repair_donor& donor) {
            constexpr float widest_filter = 3.0F;
            return plan.holds(motion) ? everywhere : Reach{.across = texels(std::abs(donor.offset.x) + widest_filter), .down = texels(std::abs(donor.offset.y) + widest_filter)};
        };
        const auto first = offered(imaging_repair_role_first_motion, settings.repair.donor[0]);
        const auto second = offered(imaging_repair_role_second_motion, settings.repair.donor[1]);
        const std::array images{
            plan.supplied(imaging_repair_role_first),
            plan.supplied(imaging_repair_role_second),
            plan.supplied(imaging_repair_role_first_motion, scheduling::any_size(plan.picture())),
            plan.supplied(imaging_repair_role_second_motion, scheduling::any_size(plan.picture()))
        };
        const auto searched = [&] {
            const imaging_repair_donor beside{.motion = shading_motion_field_displacement(1.0F), .seconds = 1.0F, .offset = {0.0F, 0.0F}, .evidence = imaging_repair_evidence_copied};
            const auto [places, across_hole] = plan.holds(imaging_repair_role_places) ? Found{.places = plan.supplied(imaging_repair_role_places), .reach = around(1U)}
                                                                                      : found_places(plan, settings, difference(alone, picture, holes), differences);
            auto repair = settings.repair;
            repair.donor[1] = repair.donor[0];
            repair.donor[0] = beside;
            repair.donors += 1U;
            return Donors{.repair = repair, .images = {picture, images[0], places, images[2]}, .reach = {sought(settings.search, 1U, 1.0F), first, across_hole, around(1U)}};
        };
        const auto donated = [&] {
            const auto donors = settings.searches != 0U ? searched() : Donors{.repair = settings.repair, .images = images, .reach = {first, second, around(1U), around(1U)}};
            const auto given = repaired(donors, picture, holes);
            return repaired(alone, given[0], given[1], given[1]);
        };
        settings.repair.donors + settings.searches > 0U ? donated() : repaired(alone, picture, holes);
        return plan;
    });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_repair, imaging_picture_repair, repair)

}
