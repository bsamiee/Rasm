#include "clouds.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "air.h"
#include "clouds.h"
#include "data/outcomes/traversal.hpp"
#include "graphics/reconstruction/accumulation.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "halos.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto phase_angles = 2048U;
constexpr auto halo_cells = 1024U;
constexpr auto rays_across = 4096U;
constexpr effect_halo_droplets water{.sizes = 16U, .index = {1.3323F, 1.3344F, 1.3384F}};
constexpr packed_float3 ice_index{1.3090F, 1.3110F, 1.3150F};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto drawable(const effect_cloud_deck& deck, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    const auto spaced = [&]() -> std::expected<void, scheduling_refusal> {
        switch (deck.body) {
        case effect_cloud_body_updrafts:
            return within("decks.updrafts.spacing", deck.updrafts.spacing, 1.0, unbounded, row);
        case effect_cloud_body_sheet:
            return within("decks.sheet.cell", deck.sheet.cell, 1.0, unbounded, row);
        case effect_cloud_body_streaks:
            return within("decks.streaks.spacing", deck.streaks.spacing, 1.0, unbounded, row);
        case effect_cloud_body_volume:
            return within("decks.volume.upper", deck.volume.upper.y - deck.volume.lower.y, std::numeric_limits<float>::min(), unbounded, row);
        case effect_cloud_body_noise:
            return within("decks.noise.scale", deck.noise.scale, 1.0, unbounded, row);
        }
    };
    return spaced()
        .and_then([&] { return within("decks.matter.diameter", deck.matter.diameter, 0.5e-6, 5.0e-3, row); })
        .and_then([&] { return within("decks.matter.crystal", deck.matter.crystal, 1.0e-6, 1.0, row); })
        .and_then([&] { return within("decks.edge.interface", deck.edge.interface, std::numeric_limits<float>::min(), unbounded, row); });
}

// --- [PHASES]

auto freezes(const effect_cloud_deck& deck, float top) -> bool { return deck.matter.freezing < top; }

auto top_of(const effect_cloud_deck& deck) -> float {
    switch (deck.body) {
    case effect_cloud_body_updrafts:
        return deck.updrafts.condensation + deck.updrafts.growth;
    case effect_cloud_body_sheet:
        return deck.sheet.base + deck.sheet.depth;
    case effect_cloud_body_streaks:
        return deck.streaks.head;
    case effect_cloud_body_volume:
        return deck.volume.upper.y;
    case effect_cloud_body_noise:
        return deck.noise.base + deck.noise.depth;
    }
}

auto droplets_of(Plan& plan, const effect_cloud_deck& deck, float source, std::uint32_t role) -> Resource {
    const auto table = plane(scheduling_format_rgba32_float, phase_angles, 2U);
    return plan.prepared(role, table, [&](Plan& made) {
        auto drops = water;
        drops.diameter = std::min(deck.matter.diameter, 2.5e-3F);
        drops.spread = deck.matter.spread;
        const auto raw = made.run({.function = "effect_droplet_scattering"}, plane(scheduling_format_rgba32_float, phase_angles, 1U), {.records = {Record{drops}}});
        return made.run({.function = "effect_phase_table"}, as_role(role, table), {.resources = {raw}, .records = {Record{source}}});
    });
}

auto crystals_of(Plan& plan, const effect_cloud_deck& deck, const effect_sky_source& body, std::uint32_t rays, std::uint32_t role) -> Resource {
    const auto map = plane(scheduling_format_rgba32_float, halo_cells, halo_cells);
    return plan.prepared(role, map, [&](Plan& made) {
        const auto& matter = deck.matter;
        constexpr auto turned = std::numbers::pi_v<float>;
        const effect_halo_crystals ice{
            .populations =
                {{.share = std::max(1.0F - matter.plates - matter.columns, 0.0F), .aspect = 1.2F, .tilt = turned, .roll = turned},
                    {.share = matter.plates, .aspect = 0.1F, .tilt = matter.tilt, .roll = turned},
                    {.share = matter.columns, .aspect = 3.0F, .axis = 0.5F * turned, .tilt = matter.tilt, .roll = turned}},
            .count = 3U,
            .elevation = std::asin(std::clamp(body.direction.y, -1.0F, 1.0F)),
            .source = body.angular_radius,
            .index = ice_index,
            .seed = deck.seed
        };
        const auto bins = made.scratch(scheduling::buffer((std::uint64_t{3U} * halo_cells * halo_cells + 3U) * sizeof(std::uint32_t), true));
        made.update({.function = "effect_crystal_rays", .grid = {rays_across, (rays + rays_across - 1U) / rays_across, 1U}, .cut = scheduling_axis_flags_y},
            bins,
            {.records = {Record{ice}, Record{std::array{halo_cells, halo_cells}}}});
        return made.run({.function = "effect_crystal_scattering"}, as_role(role, map), {.resources = {bins}, .records = {Record{ice}}});
    });
}

// --- [PLACES]

auto following_of(const Cloud_sky& sky, std::size_t deck) -> std::optional<effect_cloud_following> {
    const auto rows = scheduling::listed(sky.clouds.following, sky.clouds.march.decks);
    return deck < rows.size() && rows[deck].chain != nullptr ? std::optional{rows[deck]} : std::nullopt;
}

auto placed(Plan& plan, const effect_cloud_deck& deck, const std::optional<effect_cloud_following>& following, std::size_t record, std::size_t offset) -> std::vector<scheduling::Handle> {
    return following
        .transform([&](const effect_cloud_following& held) {
            const auto ground = plane(scheduling_format_rgba32_float, held.cells, held.cells);
            const auto pictures = plan.run({.function = "effect_cloud_placing"},
                std::array{ground, plane(scheduling_format_r32_float, held.cells, held.cells)},
                {.records = {
                     Record{scheduling::listed(static_cast<const std::byte*>(held.chain), held.bytes)},
                     Record{deck.places},
                     Record{held.time},
                     Record{scheduling::listed(held.pictures, std::max(held.picture_count, 1U))}
                 }});
            constexpr auto places = offsetof(effect_cloud_deck, places);
            return std::vector{
                scheduling::Handle{.record = record, .offset = offset + places + offsetof(effect_cloud_places, answered), .texture = pictures[0]},
                scheduling::Handle{.record = record, .offset = offset + places + offsetof(effect_cloud_places, refined), .texture = pictures[1]}
            };
        })
        .value_or(std::vector<scheduling::Handle>{});
}

// --- [LISTS]

auto padded(std::vector<Resource> held, std::size_t count) -> std::vector<Resource> {
    held.resize(count, Resource::none);
    return held;
}

}

auto drawable(const Cloud_sky& sky) -> std::expected<void, scheduling_refusal> {
    const auto each_deck = [&] {
        return data::outcomes::each(std::views::zip(std::views::iota(1U), sky.decks()), [](const auto& numbered) static { return drawable(std::get<1>(numbered), std::get<0>(numbered)); });
    };
    return within("clouds.march.decks", sky.clouds.march.decks, 0.0, effect_cloud_most_decks)
        .and_then([&] { return within("clouds.march.samples", sky.clouds.march.march.samples, 1.0, effect_cloud_most_steps); })
        .and_then([&] { return within("clouds.shadow_steps", sky.clouds.march.shadow_steps, 1.0, effect_cloud_most_shadow_steps); })
        .and_then([&] { return within("clouds.near_steps", sky.clouds.march.near_steps, 1.0, effect_cloud_most_near_steps); })
        .and_then([&] { return within("clouds.reach", sky.clouds.march.reach, 1.0, 1.0e6); })
        .and_then([&] { return within("clouds.cells", sky.clouds.cells, 8.0, 512.0); })
        .and_then([&] { return within("clouds.share", sky.clouds.share, 0.01, 1.0); })
        .and_then(each_deck);
}

auto shaded(Plan& plan, const Cloud_sky& sky, const Cloud_roles& roles) -> std::vector<Resource> {
    const scheduling_resource volume{
        .kind = scheduling_resource_kind_volume, .format = scheduling_format_rgba16_float, .extent = {sky.clouds.cells, std::max(sky.clouds.cells / 4U, 8U), sky.clouds.cells}
    };
    const auto bodies = std::span{sky.sight.bodies}.first(sky.sight.count);
    const auto made = std::views::cartesian_product(std::views::indices(bodies.size()), std::views::indices(sky.decks().size())) | std::views::transform([&](const auto& place) {
        const auto [body, deck] = place;
        const auto role = roles.shades + static_cast<std::uint32_t>(body * effect_cloud_most_decks + deck);
        const effect_cloud_shade shade{
            .toward = bodies[body].direction, .ground = sky.medium.radius, .reach = sky.clouds.march.reach, .steps = sky.clouds.march.shadow_steps, .growth = sky.clouds.march.shadow_growth
        };
        auto matter = sky.decks()[deck];
        matter.paint = {};
        return plan.prepared(role, volume, [&](Plan& apart) {
            return apart.run({.function = "effect_cloud_shading", .weight = 4.0F * static_cast<float>(shade.steps)},
                as_role(role, volume),
                {.records = {Record{matter}, Record{shade}}, .handles = placed(apart, matter, following_of(sky, deck), 0U, 0U)});
        });
    });
    return made | std::ranges::to<std::vector>();
}

auto drawn(Plan& plan, const Cloud_sky& sky, const Cloud_roles& roles, std::uint32_t pair, const Cloud_air& air, const scheduling_request& request) -> Resource {
    const auto across = [&](std::uint32_t side) { return std::max(static_cast<std::uint32_t>(std::ceil(static_cast<float>(side) * sky.clouds.share)), 1U); };
    const auto width = across(request.width);
    const auto height = across(request.height);
    const auto light = plane(scheduling_format_rgba16_float, width, height);
    const auto spread = plane(scheduling_format_rgba32_float, width, height);
    const auto numbered = std::views::zip(std::views::iota(0U), sky.decks());
    const auto source = sky.sight.count > 0U ? std::span{sky.sight.bodies}.front() : effect_sky_source{};
    auto frame = sky.frame;
    frame.pitch = {frame.pitch.x * static_cast<float>(request.width) / static_cast<float>(width), frame.pitch.y * static_cast<float>(request.height) / static_cast<float>(height)};
    std::ranges::transform(sky.decks(), std::begin(frame.travel), &effect_cloud_deck::travel);
    const auto& march = sky.clouds.march;

    auto read = std::vector{air.depths, air.scattering, air.surfaces};
    read.append_range(padded(shaded(plan, sky, roles), effect_cloud_most_shades));
    read.append_range(padded(numbered | std::views::transform([&](const auto& row) {
        const auto& [index, deck] = row;
        return droplets_of(plan, deck, source.angular_radius, roles.droplets + index);
    }) | std::ranges::to<std::vector>(),
        effect_cloud_most_decks));
    read.append_range(padded(numbered | std::views::transform([&](const auto& row) {
        const auto& [index, deck] = row;
        return march.rays > 0U && sky.sight.count > 0U && freezes(deck, top_of(deck)) ? crystals_of(plan, deck, source, march.rays, roles.crystals + index) : Resource::none;
    }) | std::ranges::to<std::vector>(),
        effect_cloud_most_decks));
    const Record frames{frame};
    const auto grounds = numbered | std::views::transform([&](const auto& row) {
        const auto& [index, deck] = row;
        return placed(plan, deck, following_of(sky, index), 0U, index * sizeof(effect_cloud_deck));
    }) | std::ranges::to<std::vector>();
    const scheduling::Reads reads{
        .resources = read, .records = {Record{sky.decks()}, Record{march}, Record{sky.medium}, Record{sky.sight}, frames}, .handles = grounds | std::views::join | std::ranges::to<std::vector>()
    };
    const auto pass = [&](const char* function, float weight) { return scheduling_pass{.function = function, .grid = {width, height, 1U}, .cut = scheduling_axis_flags_all, .weight = weight}; };
    const auto layer = pass("effect_cloud_layer", static_cast<float>(march.march.samples * (march.near_steps + 3U)));

    const auto still = [&] { return plan.run(layer, std::array{as_role(roles.picture, light), as_role(roles.moments, spread)}, reads).front(); };
    const auto moving = [&] {
        const auto [earlier, picture] = plan.kept(pair, as_role(roles.picture, light));
        const auto [earlier_moments, moments] = plan.kept(pair + 1U, as_role(roles.moments, spread));
        const auto [earlier_frame, kept] = plan.kept(pair + 2U, scheduling::buffer(sizeof(effect_cloud_frame)));
        const bool started = earlier != Resource::none && earlier_moments != Resource::none && earlier_frame != Resource::none;
        const auto current = started ? plan.scratch(light) : picture;
        const std::vector joined{current, earlier, moments, earlier_moments, earlier_frame};
        const metal_accumulation settings{
            .half_life = sky.clouds.half_life,
            .clip = sky.clouds.deviations,
            .certainty = std::numeric_limits<float>::infinity(),
            .separation = std::numeric_limits<float>::infinity(),
            .turn = std::numeric_limits<float>::infinity(),
            .exposure = 1.0F
        };
        plan.update(layer, std::array{current, moments}, reads, scheduling_access_written);
        plan.update({.function = "effect_cloud_kept", .grid = {1U, 1U, 1U}}, kept, {.records = {frames}}, scheduling_access_written);
        std::ranges::for_each(started ? std::optional{scheduling::Reads{.resources = joined, .records = {Record{settings}, frames}}} : std::nullopt,
            [&](const scheduling::Reads& held) { plan.update(pass("effect_cloud_history", 9.0F), picture, held, scheduling_access_written); });
        return picture;
    };
    return sky.decks().empty() ? Resource::none : sky.clouds.half_life > 0.0F ? moving() : still();
}

}
