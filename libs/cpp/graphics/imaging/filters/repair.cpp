#include "repair.h"

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/motion.h"
#include "graphics/shading/primitives.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::halved;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Donors {
    Imaging_repair repair;
    std::vector<Resource> images;
};

struct Spread {
    std::vector<Resource> known;
    std::vector<Resource> joined;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto carried(const Picture_repair& settings, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest_side = 16384.0;
    constexpr auto smallest = double{std::numeric_limits<float>::min()};
    constexpr auto greatest = double{std::numeric_limits<float>::max()};
    const auto asks = [&](imaging_repair_role role) { return (request.held >> std::uint32_t{role} & 1U) != 0U; };
    const auto& search = settings.search;
    const auto stated = static_cast<double>(repair_most_donors - settings.searches);
    return within("width", request.width, 1.0, longest_side)
        .and_then([&] { return within("height", request.height, 1.0, longest_side); })
        .and_then([&] { return within("picture", asks(imaging_repair_role_picture) ? 1.0 : 0.0, 1.0, 1.0); })
        .and_then([&] { return within("holes", asks(imaging_repair_role_holes) ? 1.0 : 0.0, 1.0, 1.0); })
        .and_then([&] { return within("repair.black", double{settings.repair.black}, smallest, greatest); })
        .and_then([&] { return within("repair.donors", settings.repair.donors, 0.0, stated); })
        .and_then([&] { return within("widest", double{settings.widest}, 0.0, longest_side); })
        .and_then([&] { return within("rounds", settings.rounds, 1.0, 8.0); })
        .and_then([&] { return within("search.radius", search.radius, 1.0, repair_most_radius); })
        .and_then([&] { return within("search.along", double{std::hypot(search.along.x, search.along.y)}, settings.searches != 0U ? 0.999 : 0.0, 1.001); });
}

// --- [SPREAD]

auto levels_of(const scheduling_resource& picture) -> std::vector<scheduling_resource> {
    const auto halvings = static_cast<std::uint32_t>(std::bit_width(std::max(picture.extent[0], picture.extent[1]) - 1U));
    return std::ranges::fold_left(std::views::indices(halvings), std::vector{picture}, [](std::vector<scheduling_resource> held, std::uint32_t) static {
        held.push_back(halved(held.back()));
        return held;
    });
}

auto spread_out(Plan& plan, const Donors& donors, Resource picture, Resource holes, const scheduling_resource& content) -> Spread {
    const auto levels = levels_of(content);
    auto reads = std::vector{picture, holes};
    reads.append_range(donors.images);
    Spread spread{.known = {plan.run({.function = "imaging_repair_differences"}, content, {.resources = std::move(reads), .records = {Record{donors.repair}}})}, .joined = {}};
    std::ranges::for_each(
        levels | std::views::drop(1), [&](const scheduling_resource& level) { spread.known.push_back(plan.run({.function = "imaging_spread_reduced"}, level, {.resources = {spread.known.back()}})); });
    spread.joined = std::vector(levels.size(), spread.known.back());
    std::ranges::for_each(std::views::indices(levels.size() - 1U) | std::views::reverse,
        [&](std::size_t level) { spread.joined[level] = plan.run({.function = "imaging_spread_joined"}, levels[level], {.resources = {spread.known[level], spread.joined[level + 1U]}}); });
    return spread;
}

// --- [PATCHES]

auto found_places(Plan& plan, const Picture_repair& settings, const Spread& spread, const scheduling_resource& content) -> Resource {
    const auto levels = levels_of(content);
    const auto allowed = plan.supplied(imaging_repair_role_allowed, plane(scheduling_format_any, content.extent[0], content.extent[1]));
    const float side = 2.0F * static_cast<float>(settings.search.radius) + 1.0F;
    const auto fitting =
        static_cast<std::size_t>(std::ranges::count_if(levels, [&](const scheduling_resource& level) { return static_cast<float>(std::min(level.extent[0], level.extent[1])) >= 4.0F * side; }));
    const auto wanted = static_cast<std::size_t>(std::max(std::ilogb(std::max(settings.widest, 1.0F) / side) + 2, 1));
    const auto coarsest = std::min(wanted, std::max(fitting, 1UZ)) - 1U;
    std::uint32_t draw{};
    Resource places{};
    std::ranges::for_each(std::views::indices(coarsest + 1U) | std::views::reverse, [&](std::size_t level) {
        const auto known = spread.known[level];
        const auto field = [&](scheduling_format format) { return plane(format, levels[level].extent[0], levels[level].extent[1]); };
        const auto pass = [&](std::uint32_t step) { return Record{Patch_pass{.search = settings.search, .level = static_cast<std::uint32_t>(level), .step = step, .draw = draw++}}; };
        const auto joined = [&](Resource filled) {
            return plan.run({.function = "imaging_patches_joined"}, field(scheduling_format_rgba16_float), {.resources = {known, filled, places}, .records = {pass(0U)}});
        };
        const auto searched = [&](Resource filled, std::uint32_t step, scheduling_resource content_of) {
            const float tries = step == 0U ? places == Resource::none ? 24.0F : 1.0F : 13.0F;
            places = plan.run({.function = "imaging_patch_places", .weight = tries}, content_of, {.resources = {known, filled, places, allowed}, .records = {pass(step)}});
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
    return places;
}

// --- [PICTURE]

auto planned(const Picture_repair& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return carried(settings, request).transform([&] {
        Plan plan{request, imaging_repair_role_repaired};
        const auto image = [&](scheduling_format format) { return plane(format, request.width, request.height); };
        const auto supplied = [&](imaging_repair_role role) { return plan.supplied(role, image(scheduling_format_any)); };
        const auto differences = image(scheduling_format_rgba32_float);
        const auto picture = supplied(imaging_repair_role_picture);
        const auto holes = supplied(imaging_repair_role_holes);
        auto smooth = settings.repair;
        smooth.donors = 0U;
        const Donors around{.repair = smooth, .images = {}};
        const auto repaired = [&](const Donors& donors, Resource source, Resource marks, Resource before, bool last) {
            const auto spread = spread_out(plan, donors, source, marks, differences);
            auto reads = std::vector{source, marks};
            reads.append_range(donors.images);
            reads.resize(2U + 2U * std::size_t{repair_most_donors});
            reads.append_range(std::vector{spread.joined.front(), before});
            const auto evidence = as_role(imaging_repair_role_evidence, image(scheduling_format_rgba16_float));
            const std::vector finished{as_role(imaging_repair_role_repaired, image(scheduling_format_any)), plan.wants(imaging_repair_role_evidence) ? evidence : scheduling_resource{}};
            const std::vector outputs = last ? finished : std::vector{image(scheduling_format_rgba32_float), image(scheduling_format_rgba16_float)};
            return plan.run({.function = "imaging_repaired"}, outputs, {.resources = std::move(reads), .records = {Record{donors.repair}}});
        };
        const std::vector images{supplied(imaging_repair_role_first), supplied(imaging_repair_role_second), supplied(imaging_repair_role_first_motion), supplied(imaging_repair_role_second_motion)};
        const auto searched = [&] {
            constexpr Repair_donor beside{
                .motion = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = 1.0F, .moment = 0.0F, .confident = 1U, .fit = picture_fit_stretched},
                .seconds = 1.0F,
                .offset = {0.0F, 0.0F},
                .evidence = repair_evidence_copied
            };
            const auto places =
                plan.holds(imaging_repair_role_places) ? supplied(imaging_repair_role_places) : found_places(plan, settings, spread_out(plan, around, picture, holes, differences), differences);
            auto repair = settings.repair;
            repair.donor[1] = repair.donor[0];
            repair.donor[0] = beside;
            repair.donors += 1U;
            return Donors{.repair = repair, .images = {picture, images[0], places, images[2]}};
        };
        const auto filled = [&](const Donors& donors) {
            const auto given = repaired(donors, picture, holes, Resource::none, false);
            return repaired(around, given[0], given[1], given[1], true);
        };
        const auto donated = [&] { return filled(settings.searches != 0U ? searched() : Donors{.repair = settings.repair, .images = images}); };
        settings.repair.donors + settings.searches > 0U ? donated() : repaired(around, picture, holes, Resource::none, true);
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_repair_plan(const Picture_repair* repair, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*repair, *request); }, storage, size, refusal);
}
