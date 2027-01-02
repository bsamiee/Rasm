#include "regions.h"

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <initializer_list>
#include <limits>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/textures.h"

#include "domain.h"

namespace graphics::imaging {

namespace {

using scheduling::buffer;
using scheduling::constant;
using scheduling::every;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::storage;
using scheduling::supplies;
using scheduling::texture;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const imaging_region_search& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr auto longest = double{std::numeric_limits<std::int16_t>::max()};
    const bool measures = includes(request.wanted, imaging_region_role_distances);
    const bool distances_only = request.wanted == scheduling::role_mask(imaging_region_role_distances);
    const auto& rule = asked.rule;
    return every(sized(request, measures ? longest : double{imaging_relief_side}),
        within_limits(asked),
        measures ? within("rule.low", asked.rule.low, least_normal, 1.0) : std::expected<void, scheduling_refusal>{},
        distances_only ? std::expected<void, scheduling_refusal>{}
                       : every(within("rule.low", rule.low, -std::numeric_limits<double>::infinity(), rule.high), within("rule.step", rule.step, 0.0, std::numeric_limits<double>::infinity())),
        supplies(request, imaging_region_role_positions, "positions", asked.continuations > 0U),
        supplies(request, imaging_region_role_continuations, "continuations", asked.continuations > 0U));
}

auto planned(const imaging_region_search& asked, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(asked, request).transform([&] {
        constexpr auto texels_a_region = 16U;
        Plan plan{request, imaging_region_role_numbers};
        const auto width = request.width;
        const auto height = request.height;
        const auto texels = width * height;
        auto rule = asked.rule;
        rule.capacity = std::min(texels + 1U, rule.capacity > 0U ? rule.capacity : texels / texels_a_region + 2U);
        const auto sides = (asked.domain.across == shading_texture_wrap_periodic ? height : 0U) + (asked.domain.down == shading_texture_wrap_periodic ? width : 0U);
        const auto lines = rule.diagonal != 0U ? 3U : 1U;
        const bool repeats = sides > 0U;
        const auto gated = [](bool active, Resource resource) static { return active ? resource : Resource::none; };
        const auto scratch = [&](bool active, std::uint64_t words, bool zeroed = false) { return active ? plan.scratch(buffer<std::uint32_t>(words, zeroed)) : Resource::none; };
        const auto over = [](const char* function, std::uint32_t across, std::uint32_t down = 1U) static {
            return scheduling_pass{.function = function, .grid = {across, down, 1U}, .cut = scheduling_axis_flags_all, .weight = 1.0F};
        };
        const auto by_row = [&](const char* function) {
            return scheduling_pass{.function = function, .grid = {height, 1U, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(width)};
        };

        const auto shaped = buffer<imaging_region>(rule.capacity);
        const auto picture = plan.required(imaging_region_role_values, plan.picture());
        const auto elements = texture(1U, plan.supplied(imaging_region_role_elements));
        const auto labels = plan.scratch(plan.picture(scheduling_format_r32_uint));
        const auto counts = plan.scratch(buffer<std::uint32_t>(height));
        const auto regions = plan.holds(imaging_region_role_regions) ? plan.required(imaging_region_role_regions, shaped) : plan.result(imaging_region_role_regions, shaped);
        const auto lies = charted(plan,
            {.coverage = imaging_region_role_coverage, .numbers = imaging_region_role_charts, .positions = imaging_region_role_positions, .continuations = imaging_region_role_continuations},
            asked.continuations,
            request);
        const bool meshed = lies.positions != Resource::none;
        const bool measures = plan.wants(imaging_region_role_places) || plan.wants(imaging_region_role_cuts) || plan.wants(imaging_region_role_lifts);
        const bool shapes = !plan.holds(imaging_region_role_regions) && (plan.wants(imaging_region_role_regions) || measures);
        const bool needs_middles = meshed && shapes;
        const auto pieces = scratch(true, std::uint64_t{rule.capacity} * imaging_region_piece_words);
        const auto links = scratch(repeats, std::uint64_t{sides} * lines * imaging_region_link_words);
        const auto middles = scratch(needs_middles, std::uint64_t{rule.capacity} * imaging_region_middle_sums * 2U, true);
        const Reads on_rule{.records = {Record{rule}}};
        const auto on_mesh = constant(imaging_region_constant_meshed, meshed);
        const auto ruled = [&](const scheduling_pass& pass, scheduling_access access, std::initializer_list<scheduling_argument> others, const Reads& reads) {
            const std::array images{texture(0U, picture), elements, texture(2U, labels, access), texture(3U, lies.coverage), texture(4U, lies.numbers)};
            auto arguments = pass.grid[0] != 0U && pass.grid[1] != 0U ? std::optional{std::views::concat(images, others) | std::ranges::to<std::vector>()} : std::nullopt;
            std::ranges::for_each(arguments, [&](auto& bindings) { plan.add(pass, std::move(bindings), reads); });
        };

        // --- [LABELS]

        ruled(by_row("region_runs"), scheduling_access_written, {storage(2U, counts, scheduling_access_written)}, on_rule);
        ruled(over("region_joins", width, height - 1U), scheduling_access_updated, {}, on_rule);
        ruled(over("region_continuations", asked.continuations, rule.diagonal != 0U ? 9U : 5U), scheduling_access_updated, {storage(2U, lies.sites), storage(3U, lies.rows)}, on_rule);
        plan.add(over("region_roots", width, height), {texture(2U, labels, scheduling_access_updated), storage(2U, counts, scheduling_access_updated)});
        const auto above = scheduling::summed(plan, counts, height);
        plan.deliver(imaging_region_role_counts, above);
        plan.add(by_row("region_numbers"), {texture(2U, labels, scheduling_access_updated), storage(2U, above), storage(3U, pieces, scheduling_access_written)}, on_rule);

        // --- [SEAMS]

        ruled(over("region_seams", sides, lines),
            scheduling_access_read,
            {storage(3U, pieces, scheduling_access_updated), storage(4U, links, scheduling_access_written)},
            {.records = {Record{rule}, Record{asked.domain}}, .constants = {on_mesh}});
        plan.add(by_row("region_places"),
            {texture(2U, labels),
                texture(4U, gated(needs_middles, lies.numbers)),
                texture(5U, gated(needs_middles, lies.positions)),
                storage(3U, gated(repeats, pieces), scheduling_access_updated),
                storage(4U, links),
                storage(6U, middles, scheduling_access_updated)},
            {.records = {Record{}, Record{asked.domain}}, .constants = {constant(imaging_region_constant_meshed, needs_middles), constant(imaging_region_constant_repeats, repeats)}});

        // --- [MEASURES]

        const auto spreads = shapes ? std::optional{scratch(true, std::uint64_t{rule.capacity} * imaging_region_spread_sums * 2U, true)} : std::nullopt;
        std::ranges::for_each(spreads, [&](Resource sums) {
            const Reads on_domain{.records = {Record{}, Record{asked.domain}}, .constants = {on_mesh}};
            plan.add(by_row("region_measures"),
                {texture(2U, labels), texture(4U, gated(meshed, lies.numbers)), texture(5U, lies.positions), storage(3U, pieces), storage(6U, middles), storage(7U, sums, scheduling_access_updated)},
                on_domain);
            plan.add(over("region_shapes", rule.capacity),
                {texture(2U, gated(meshed, labels)),
                    storage(2U, above, scheduling_access_read, std::uint64_t{height} * sizeof(std::uint32_t)),
                    storage(3U, pieces),
                    storage(5U, regions, scheduling_access_written),
                    storage(6U, middles),
                    storage(7U, sums)},
                on_domain);
        });

        // --- [TEXELS]

        const auto output = [&](std::uint32_t slot, imaging_region_role role, scheduling_format format = scheduling_format_rgba32_float) {
            return texture(slot, plan.holds(role) ? Resource::none : plan.wanted(role, plan.picture(format)), scheduling_access_written);
        };
        const auto supplied = plan.supplied(imaging_region_role_numbers);
        const bool searched = supplied == Resource::none;
        const auto numbered =
            searched && (plan.wants(imaging_region_role_numbers) || measures) ? plan.result(imaging_region_role_numbers, plan.picture(scheduling_format_rgba32_uint)) : Resource::none;
        plan.add(over("imaging_region_texels", width, height),
            {texture(0U, numbered, scheduling_access_written),
                output(1U, imaging_region_role_entries, scheduling_format_r32_uint),
                texture(2U, searched ? labels : supplied),
                output(3U, imaging_region_role_indices, scheduling_format_r32_float),
                storage(3U, gated(searched, pieces)),
                storage(6U, gated(searched, lies.sites))},
            {.constants = {constant(imaging_region_constant_searched, searched), constant(imaging_region_constant_sites, searched && lies.sites != Resource::none)}});
        plan.add(over("region_frames", width, height),
            {output(0U, imaging_region_role_places),
                output(1U, imaging_region_role_cuts),
                output(2U, imaging_region_role_lifts),
                texture(3U, searched ? numbered : supplied),
                texture(4U, gated(meshed, lies.numbers)),
                texture(5U, lies.positions),
                storage(0U, regions)},
            {.records = {Record{asked.domain}, Record{asked.stock}, Record{rule.capacity}}, .constants = {on_mesh}});

        // --- [DISTANCES]

        const auto distances = [&] {
            const imaging_distance_transform edges{
                .threshold = rule.low,
                .first = 1U << rule.channel,
                .second = 1U << rule.channel,
                .complement = 1U,
                .across = asked.domain.across,
                .down = asked.domain.down,
                .texel_size = asked.domain.texel_size,
                .antialiased = 1U,
                .continuations = asked.continuations
            };
            const auto nearest = Nearest_sites::of(plan, edges, picture, width, height, lies);
            return nearest.field(plan, plan.picture(scheduling_format_rgba32_float));
        };
        plan.deliver(imaging_region_role_distances, plan.wants(imaging_region_role_distances) ? distances() : Resource::none);
        return plan;
    });
}

}

SCHEDULING_PLAN(imaging_regions, imaging_region_search, search)

}
