#include "clouds.hpp"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <expected>
#include <iterator>
#include <limits>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "air.h"
#include "clouds.h"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/reconstruction/accumulation.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/weather.h"
#include "halos.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Handle;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto turn = 1.0F / 256.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Span {
    float least;
    float most;
};

struct Crowd {
    float spacing;
    float filled;
    float standing;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NUMBERS]

auto snapped(float value, float step) -> float { return std::round(value / step) * step; }

auto chord(float height, float ground) -> float { return std::sqrt(std::max(height, 0.0F) * ((2.0F * ground) + height)); }

auto steady(const packed_float3& direction) -> packed_float3 {
    const auto rise = snapped(std::asin(std::clamp(direction.y, -1.0F, 1.0F)), turn);
    const auto around = snapped(std::atan2(direction.z, direction.x), turn);
    return {.x = std::cos(rise) * std::cos(around), .y = std::sin(rise), .z = std::cos(rise) * std::sin(around)};
}

// --- [FIELDS]

auto following_of(const Cloud_sky& sky, std::size_t deck) -> std::optional<effect_cloud_following> {
    const auto rows = data::outcomes::borrowed(sky.clouds.following, sky.clouds.count);
    return deck < rows.size() && rows[deck].chain != nullptr ? std::optional{rows[deck]} : std::nullopt;
}

template <typename Item>
auto read_at(std::span<const std::byte> bytes, std::size_t offset) -> Item {
    Item item{};
    std::memcpy(&item, bytes.subspan(offset, sizeof(Item)).data(), sizeof(Item));
    return item;
}

auto answers_of(const effect_cloud_following& following, std::size_t control) -> std::optional<Span> {
    struct Walk {
        std::size_t place;
        std::optional<Span> found;
    };

    constexpr auto anywhere = Span{.least = -std::numeric_limits<float>::infinity(), .most = std::numeric_limits<float>::infinity()};
    const auto chain = data::outcomes::borrowed(static_cast<const std::byte*>(following.chain), following.bytes);
    const Walk start{.place = sizeof(field_chain_header), .found = std::nullopt};
    return std::ranges::fold_left(std::views::indices(read_at<field_chain_header>(chain, 0UZ).steps), start, [&](const Walk& walk, std::uint32_t) {
        const auto step = read_at<field_step>(chain, walk.place);
        const auto rows = std::views::indices(std::size_t{step.followers})
                          | std::views::transform([&](std::size_t index) { return walk.place + sizeof(field_step) + ((step.own + index) * sizeof(field_follower)); });
        const auto answer = [&](std::size_t row) {
            const auto follower = read_at<field_follower>(chain, row);
            const auto levels = std::views::indices(std::size_t{follower.knots})
                                | std::views::transform([&](std::size_t knot) { return read_at<field_knot>(chain, row + follower.first + (knot * sizeof(field_knot))).value.x; })
                                | std::ranges::to<std::vector>();
            return levels.empty() ? anywhere : Span{.least = std::ranges::min(levels), .most = std::ranges::max(levels)};
        };
        const auto match = std::ranges::find_if(rows, [&](std::size_t row) { return read_at<field_follower>(chain, row).offset == control; });
        return Walk{.place = walk.place + step.stride, .found = match != rows.end() ? std::optional{answer(*match)} : walk.found};
    }).found;
}

auto range_of(const Cloud_sky& sky, std::size_t deck, float stated, std::size_t control) -> Span {
    return following_of(sky, deck).and_then([control](const effect_cloud_following& held) { return answers_of(held, control); }).value_or(Span{.least = stated, .most = stated});
}

// --- [REFUSALS]

auto bodied(const effect_cloud_deck& deck, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    switch (deck.body) {
    case effect_cloud_body_updrafts:
        return every(within("clouds.decks.updrafts.spacing", deck.updrafts.spacing, 1.0, greatest_finite, row),
            within("clouds.decks.updrafts.radius", deck.updrafts.radius, least_normal, greatest_finite, row),
            within("clouds.decks.updrafts.succession", deck.updrafts.succession, least_normal, greatest_finite, row),
            within("clouds.decks.updrafts.cap_width", deck.updrafts.cap > 0.0F ? deck.updrafts.cap_width : 1.0F, least_normal, greatest_finite, row));
    case effect_cloud_body_sheet:
        return every(within("clouds.decks.sheet.cell", deck.sheet.cell, 1.0, greatest_finite, row),
            within("clouds.decks.sheet.roll", deck.sheet.roll, least_normal, greatest_finite, row),
            within("clouds.decks.sheet.gap", deck.sheet.gap, 0.0, 0.95, row),
            within("clouds.decks.sheet.wavelength", deck.sheet.wave > 0.0F ? deck.sheet.wavelength : 1.0F, least_normal, greatest_finite, row),
            within("clouds.decks.sheet.pouch", deck.sheet.hanging > 0.0F ? deck.sheet.pouch : 1.0F, least_normal, greatest_finite, row));
    case effect_cloud_body_streaks:
        return every(within("clouds.decks.streaks.spacing", deck.streaks.spacing, 1.0, greatest_finite, row),
            within("clouds.decks.streaks.radius", deck.streaks.radius, least_normal, greatest_finite, row),
            within("clouds.decks.streaks.roll", deck.streaks.roll, least_normal, greatest_finite, row),
            within("clouds.decks.streaks.strand", deck.streaks.strand, least_normal, greatest_finite, row),
            within("clouds.decks.streaks.path.count", deck.streaks.path.count, 0.0, effect_cloud_most_stations, row));
    case effect_cloud_body_volume:
        return every(within("clouds.decks.volume.size.x", deck.volume.size.x, least_normal, greatest_finite, row),
            within("clouds.decks.volume.size.y", deck.volume.size.y, least_normal, greatest_finite, row),
            within("clouds.decks.volume.threshold", deck.volume.kind == effect_cloud_grid_density ? deck.volume.threshold : 1.0F, least_normal, greatest_finite, row));
    case effect_cloud_body_noise:
        return every(within("clouds.decks.noise.scale", deck.noise.scale, 1.0, greatest_finite, row), within("clouds.decks.noise.softness", deck.noise.softness, least_normal, greatest_finite, row));
    }
}

auto drawable(const effect_cloud_deck& deck, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return bodied(deck, row).and_then([&] {
        return every(within("clouds.decks.base_height", deck.base_height, 0.0, greatest_finite, row),
            within("clouds.decks.depth", deck.depth, least_normal, greatest_finite, row),
            within("clouds.decks.matter.diameter", deck.matter.diameter, 0.5e-6, 5.0e-3, row),
            within("clouds.decks.matter.crystal", deck.matter.crystal, 1.0e-6, 1.0, row),
            within("clouds.decks.edge.turbulence", deck.edge.turbulence, least_normal, greatest_finite, row),
            within("clouds.decks.edge.stretch", deck.edge.stretch, least_normal, greatest_finite, row),
            within("clouds.decks.edge.interface", deck.edge.interface, least_normal, greatest_finite, row),
            within("clouds.decks.paint.look.colors", deck.paint.look.colors.handle, 0.0, 0.0, row),
            within("clouds.decks.paint.look.glow", deck.paint.look.glow.handle, 0.0, 0.0, row));
    });
}

auto given(const scheduling_request& request, const Cloud_roles& roles, std::uint32_t number) -> bool {
    return number > 0U && number <= effect_cloud_most_textures && scheduling::includes(request.held, roles.textures + number - 1U);
}

auto answered(const Cloud_sky& sky, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    const auto& deck = sky.decks()[row - 1U];
    const auto base = range_of(sky, row - 1U, deck.base_height, offsetof(effect_cloud_deck, base_height));
    const auto depth = range_of(sky, row - 1U, deck.depth, offsetof(effect_cloud_deck, depth));
    const auto cells = following_of(sky, row - 1U).transform([](const effect_cloud_following& held) static { return held.cells; }).value_or(16U);
    return every(within("clouds.following.base_height", base.least, 0.0, greatest_finite, row),
        within("clouds.following.base_height", base.most, 0.0, greatest_finite, row),
        within("clouds.following.depth", depth.least, 0.0, greatest_finite, row),
        within("clouds.following.depth", depth.most, 0.0, greatest_finite, row),
        within("clouds.following.cells", cells, 16.0, 4096.0, row));
}

auto supplied(const Cloud_sky& sky, const Cloud_roles& roles, const scheduling_request& request, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    const auto& deck = sky.decks()[row - 1U];
    const auto named = [&](std::string_view control, std::uint32_t number) { return within(control, given(request, roles, number) ? 1.0 : 0.0, 1.0, 1.0, row); };
    const auto pictures = following_of(sky, row - 1U).transform([](const effect_cloud_following& held) static { return data::outcomes::borrowed(held.pictures, held.picture_count); });
    const auto grid = deck.body == effect_cloud_body_volume ? named("clouds.decks.volume.grid", deck.volume.grid) : std::expected<void, scheduling_refusal>{};
    return grid.and_then([&] { return data::outcomes::each(pictures.value_or(std::span<const std::uint32_t>{}), [&](std::uint32_t number) { return named("clouds.following.pictures", number); }); });
}

// --- [ROWS]

auto lift_of(const effect_cloud_edge& edge) -> float {
    const auto gain = std::exp2(-edge.roughness);
    return edge.turbulence * edge.protrusion * (cloud_lobe_widest - cloud_lobe_datum) / (1.0F - gain);
}

auto strayed(const effect_cloud_edge& edge) -> float {
    constexpr auto scraps = 1.8F;
    return edge.interface + (scraps * edge.mixing_depth * (1.0F + edge.leeward));
}

auto heights_of(const effect_cloud_deck& deck, Span base, Span depth) -> Span {
    constexpr auto uneven = 3.0F;
    const auto rain = deck.matter.rain > 0.0F ? deck.matter.rain_reach : 0.0F;
    const auto reach = lift_of(deck.edge) + strayed(deck.edge);
    const auto stood = [&](float below, float above) {
        return Span{.least = base.least - (uneven * deck.base_spread) - std::max(below, rain), .most = base.most + depth.most + (uneven * deck.base_spread) + reach + above};
    };
    const auto lined = [&] {
        const auto points = data::outcomes::borrowed(deck.streaks.path.first, deck.streaks.path.count);
        const auto height = [](const effect_cloud_station& station) static { return station.place.y; };
        const auto radius = std::ranges::max(points | std::views::transform([](const effect_cloud_station& station) static { return std::abs(station.radius); }));
        return Span{.least = std::ranges::min(points | std::views::transform(height)) - deck.depth, .most = std::ranges::max(points | std::views::transform(height)) + radius + reach};
    };
    switch (deck.body) {
    case effect_cloud_body_updrafts:
        return stood(0.0F, (deck.life.lasting > 0.0F ? cloud_lifting * depth.most : 0.0F) + (2.0F * deck.updrafts.cap));
    case effect_cloud_body_sheet:
        return stood(deck.sheet.hanging, 0.0F);
    case effect_cloud_body_streaks:
        return deck.streaks.path.count > 1U ? lined() : stood(0.0F, deck.streaks.radius);
    case effect_cloud_body_volume:
    case effect_cloud_body_noise:
        return stood(0.0F, 0.0F);
    }
}

auto crowd_of(const effect_cloud_deck& deck) -> Crowd {
    constexpr auto mean_square = 0.6175F;
    const auto scattered = [](float area, float spacing) { return 1.0F - std::exp(-mean_square * std::numbers::pi_v<float> * area / (spacing * spacing)); };
    switch (deck.body) {
    case effect_cloud_body_updrafts: {
        const auto& body = deck.updrafts;
        const auto risen = std::min((0.6F * body.radius) + (0.7F * body.widening * deck.depth), 0.8F * body.spacing);
        const auto radius = std::max({body.radius, risen, std::min(body.anvil * body.radius, 0.75F * body.spacing)});
        return {.spacing = body.spacing, .filled = scattered(radius * radius, body.spacing), .standing = 1.0F - (0.5F * body.depth_spread)};
    }
    case effect_cloud_body_sheet: {
        const auto clear = deck.sheet.gap * deck.sheet.gap;
        const auto kept = 1.0F - deck.sheet.gap;
        return {.spacing = deck.sheet.cell, .filled = deck.sheet.cells == effect_cloud_cells_open ? 1.0F - clear : kept * kept, .standing = 1.0F};
    }
    case effect_cloud_body_streaks:
        return {
            .spacing = deck.streaks.spacing,
            .filled = deck.streaks.path.count > 1U ? 0.0F : scattered(deck.streaks.radius * deck.streaks.radius * deck.streaks.roll, deck.streaks.spacing),
            .standing = 1.0F
        };
    case effect_cloud_body_volume:
        return {.spacing = 0.25F * std::max(deck.volume.size.x, deck.volume.size.y), .filled = 0.0F, .standing = 1.0F};
    case effect_cloud_body_noise:
        return {.spacing = deck.noise.scale, .filled = 0.0F, .standing = 1.0F};
    }
}

auto turned_back(const effect_cloud_deck& deck, Span heights) -> float {
    constexpr auto drops = 0.13F;
    constexpr auto crystals = 0.23F;
    const auto middle = std::midpoint(heights.least, heights.most);
    return middle > deck.matter.freezing + (0.5F * deck.matter.glaciation) ? crystals : drops;
}

auto seen_to(const Cloud_sky& sky, float highest) -> float {
    constexpr auto steps_per_octave = 2.0F;
    const auto ground = sky.medium.radius;
    const auto horizon = [&] { return std::exp2(std::ceil(steps_per_octave * std::log2(chord(highest, ground) + chord(sky.sight.altitude, ground))) / steps_per_octave); };
    return sky.clouds.reach > 0.0F ? sky.clouds.reach : horizon();
}

auto rows_of(const Cloud_sky& sky) -> std::vector<Cloud_row> {
    constexpr auto finest = 50.0F;
    const auto decks = sky.decks();
    const auto heights = std::views::indices(decks.size()) | std::views::transform([&](std::size_t index) {
        const auto& deck = decks[index];
        return heights_of(deck, range_of(sky, index, deck.base_height, offsetof(effect_cloud_deck, base_height)), range_of(sky, index, deck.depth, offsetof(effect_cloud_deck, depth)));
    }) | std::ranges::to<std::vector>();
    const auto reach = seen_to(sky, std::ranges::fold_left(heights | std::views::transform(&Span::most), 1.0F, std::ranges::max));
    return std::views::zip(decks, heights) | std::views::transform([&](const auto& row) {
        const auto& [deck, held] = row;
        const auto crowd = crowd_of(deck);
        const auto scale = std::clamp(crowd.spacing, finest, std::max(reach, finest));
        const auto step = 0.5F * scale;
        const packed_float2 carried{deck.wind.x * sky.time, deck.wind.y * sky.time};
        const auto& life = deck.life;
        const bool lives = life.growing > 0.0F || life.lasting > 0.0F || life.staggered > 0.0F || life.begun != 0.0F;
        return Cloud_row{
            .deck = deck,
            .heights = {held.least, held.most},
            .travel = {carried.x - sky.eye.x, carried.y - sky.eye.y},
            .carried = carried,
            .shaded = {snapped(sky.eye.x - carried.x, step), snapped(sky.eye.y - carried.y, step)},
            .placed = {snapped(sky.eye.x, step), snapped(sky.eye.y, step)},
            .scale = scale,
            .span = std::log2(1.0F + (reach / scale)),
            .reach = lift_of(deck.edge) + strayed(deck.edge),
            .spacing = crowd.spacing,
            .filled = crowd.filled,
            .standing = crowd.standing,
            .transport = turned_back(deck, held),
            .time = lives ? sky.time : 0.0F,
            .boiled = deck.edge.boiling * sky.time
        };
    }) | std::ranges::to<std::vector>();
}

auto march_of(const Cloud_sky& sky, std::span<const Cloud_row> rows) -> Cloud_march {
    return {
        .count = static_cast<std::uint32_t>(rows.size()),
        .bodies = std::max(sky.sight.count, 1U),
        .samples = sky.clouds.samples,
        .octaves = sky.clouds.octaves,
        .near_steps = sky.clouds.near_steps,
        .frame = sky.clouds.frame,
        .reach = seen_to(sky, std::ranges::fold_left(rows | std::views::transform([](const Cloud_row& row) static { return row.heights.y; }), 1.0F, std::ranges::max))
    };
}

auto listed_rows(std::vector<Cloud_row> rows) -> Record {
    std::vector<effect_cloud_station> stations{};
    std::vector<effect_cloud_ink> inks{};
    const auto gather = [](auto& list, auto& held, std::size_t before) {
        const auto items = data::outcomes::borrowed(held.first, held.count);
        held = {.first = nullptr, .count = static_cast<std::uint32_t>(items.size()), .offset = static_cast<std::uint32_t>(before + (list.size() * sizeof(items.front())))};
        list.append_range(items);
    };
    const auto after = [&](std::size_t index) { return (rows.size() - index) * sizeof(Cloud_row); };
    const auto each = [&](auto visit) { std::ranges::for_each(std::views::indices(rows.size()), [&](std::size_t index) { visit(rows[index].deck, after(index)); }); };
    each([&](effect_cloud_deck& deck, std::size_t before) {
        effect_cloud_station_rows none{};
        gather(stations, deck.body == effect_cloud_body_streaks ? deck.streaks.path : none, before);
    });
    each([&](effect_cloud_deck& deck, std::size_t before) {
        const auto past = before + (stations.size() * sizeof(effect_cloud_station));
        gather(inks, deck.paint.inks, past);
        gather(inks, deck.paint.glow, past);
    });
    return Record{rows, stations, inks};
}

// --- [TEXTURES]

auto textured(Plan& plan, const Cloud_roles& roles, std::uint32_t number, scheduling_resource_kind kind) -> Resource {
    return number != 0U ? plan.supplied(roles.textures + number - 1U, {.kind = kind, .format = scheduling_format_any}) : Resource::none;
}

auto places_of(Plan& plan, const Cloud_sky& sky, const Cloud_roles& roles, std::size_t index, Cloud_row row) -> Resource {
    const auto drawn = [&](const effect_cloud_following& held) {
        const auto role = roles.places + static_cast<std::uint32_t>(index);
        const auto ground = plane(scheduling_format_rgba32_float, 2U * held.cells, held.cells);
        row.travel = {};
        row.carried = {};
        row.shaded = {};
        row.time = held.moving != 0U ? sky.time : 0.0F;
        row.boiled = 0.0F;
        row.deck.wind = {};
        row.deck.paint = {};
        return plan.prepared(role, ground, [&](Plan& made) {
            const auto numbers = data::outcomes::borrowed(held.pictures, held.picture_count);
            const auto handles = std::views::indices(numbers.size()) | std::views::transform([&](std::size_t place) {
                return Handle{.record = 2U, .offset = place * sizeof(std::uint64_t), .texture = textured(made, roles, numbers[place], scheduling_resource_kind_plane)};
            }) | std::ranges::to<std::vector>();
            return made.run({.function = "effect_cloud_placing", .grid = {held.cells, held.cells, 1U}, .cut = scheduling_axis_flags_all},
                as_role(role, ground),
                {.records =
                        {Record{data::outcomes::borrowed(static_cast<const std::byte*>(held.chain), held.bytes)},
                            listed_rows({row}),
                            Record{std::vector<std::uint64_t>(std::max(numbers.size(), 1UZ))}},
                    .handles = handles});
        });
    };
    const auto following = following_of(sky, index);
    return following ? drawn(*following) : Resource::none;
}

auto textures_of(Plan& plan, const Cloud_sky& sky, const Cloud_roles& roles, std::span<const Cloud_row> rows, std::size_t record, std::size_t first = 0UZ) -> std::vector<Handle> {
    std::vector<Handle> handles{};
    std::ranges::for_each(std::views::indices(rows.size()), [&](std::size_t index) {
        const auto& row = rows[index];
        const auto at = index * sizeof(Cloud_row);
        const auto grid = row.deck.body == effect_cloud_body_volume ? textured(plan, roles, row.deck.volume.grid, scheduling_resource_kind_volume) : Resource::none;
        handles.push_back({.record = record, .offset = at + offsetof(Cloud_row, grid), .texture = grid});
        handles.push_back({.record = record, .offset = at + offsetof(Cloud_row, places), .texture = places_of(plan, sky, roles, first + index, row)});
    });
    return handles;
}

// --- [PHASES]

auto droplets_of(Plan& plan, float diameter, float spread, float source, std::uint32_t role) -> Resource {
    constexpr auto angles = 2048U;
    constexpr auto widest = 2.5e-3F;
    const auto table = plane(scheduling_format_rgba32_float, angles, 2U);
    return plan.prepared(role, table, [&](Plan& made) {
        const effect_halo_droplets water{.diameter = std::min(diameter, widest), .spread = spread, .sizes = 16U, .index = {1.3323F, 1.3344F, 1.3384F}};
        const auto raw = made.run({.function = "effect_droplet_scattering"}, plane(scheduling_format_rgba32_float, angles, 1U), {.records = {Record{water}}});
        return made.run({.function = "effect_phase_table"}, as_role(role, table), {.resources = {raw}, .records = {Record{source}}});
    });
}

auto crystals_of(Plan& plan, const effect_cloud_deck& deck, const effect_sky_source& body, std::uint32_t rays, std::uint32_t role) -> Resource {
    constexpr auto cells = 1024U;
    constexpr auto across = 4096U;
    const auto map = plane(scheduling_format_rgba32_float, cells, cells);
    return plan.prepared(role, map, [&](Plan& made) {
        const auto& matter = deck.matter;
        constexpr auto tumbling = std::numbers::pi_v<float>;
        const effect_halo_crystals ice{
            .populations =
                {{.share = std::max(1.0F - matter.plates - matter.columns, 0.0F), .aspect = 1.2F, .tilt = tumbling, .roll = tumbling},
                    {.share = matter.plates, .aspect = 0.1F, .tilt = matter.tilt, .roll = tumbling},
                    {.share = matter.columns, .aspect = 3.0F, .axis = 0.5F * tumbling, .tilt = matter.tilt, .roll = tumbling}},
            .count = 3U,
            .elevation = snapped(std::asin(std::clamp(body.direction.y, -1.0F, 1.0F)), turn),
            .source = body.angular_radius,
            .index = {1.3090F, 1.3110F, 1.3150F},
            .seed = deck.seed
        };
        const auto bins = made.scratch(scheduling::buffer(((std::uint64_t{3U} * cells * cells) + 3U) * sizeof(std::uint32_t), true));
        made.update({.function = "effect_crystal_rays", .grid = {across, (rays + across - 1U) / across, 1U}, .cut = scheduling_axis_flags_y},
            bins,
            {.records = {Record{ice}, Record{std::array{cells, cells}}}});
        return made.run({.function = "effect_crystal_scattering"}, as_role(role, map), {.resources = {bins}, .records = {Record{ice}}});
    });
}

auto each_deck(std::span<const Cloud_row> rows, auto make) -> std::vector<Resource> {
    auto held = std::views::indices(static_cast<std::uint32_t>(rows.size())) | std::views::transform([&](std::uint32_t index) { return make(index, rows[index]); }) | std::ranges::to<std::vector>();
    held.resize(effect_cloud_most_decks, Resource::none);
    return held;
}

}

auto drawable(const Cloud_sky& sky, const Cloud_roles& roles, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& clouds = sky.clouds;
    return every(within("clouds.count", clouds.count, 0.0, effect_cloud_most_decks),
        within("clouds.reach", clouds.reach, 0.0, 1.0e7),
        within("clouds.samples", clouds.samples, 1.0, effect_cloud_most_steps),
        within("clouds.octaves", clouds.octaves, 0.0, 8.0),
        within("clouds.shadow_steps", clouds.shadow_steps, 1.0, effect_cloud_most_shadow_steps),
        within("clouds.near_steps", clouds.near_steps, 1.0, effect_cloud_most_near_steps),
        within("clouds.cells", clouds.cells, 8.0, effect_cloud_most_cells),
        within("clouds.share", clouds.share, 0.01, 1.0))
        .and_then([&] {
            return each_row(sky.decks(), [&](const effect_cloud_deck& deck, std::uint32_t row) {
                return drawable(deck, row).and_then([&] { return answered(sky, row); }).and_then([&] { return supplied(sky, roles, request, row); });
            });
        });
}

auto shaded(Plan& plan, const Cloud_sky& sky, const Cloud_roles& roles) -> Cloud_shadows {
    constexpr auto paces = 64.0F;
    const auto rows = rows_of(sky);
    const auto march = march_of(sky, rows);
    const scheduling_resource volume{
        .kind = scheduling_resource_kind_volume, .format = scheduling_format_rgba16_float, .extent = {sky.clouds.cells, std::max(sky.clouds.cells / 4U, 8U) * march.bodies, sky.clouds.cells}
    };
    Cloud_shade shade{.bodies = march.bodies, .steps = sky.clouds.shadow_steps, .ground = sky.medium.radius, .reach = march.reach};
    std::ranges::transform(std::span{sky.sight.bodies}.first(sky.sight.count), std::begin(shade.toward), [](const effect_sky_source& body) static { return steady(body.direction); });
    std::ranges::fill(std::span{shade.toward}.subspan(sky.sight.count), packed_float3{.x = 0.0F, .y = 1.0F, .z = 0.0F});
    auto volumes = each_deck(rows, [&](std::uint32_t index, Cloud_row row) {
        const auto role = roles.shades + index;
        const auto& life = row.deck.life;
        const auto pace = std::max({life.growing, life.lasting, life.staggered}) / paces;
        const auto step = 0.25F * row.spacing;
        const bool placed = following_of(sky, index).has_value();
        row.travel = {-row.shaded.x, -row.shaded.y};
        row.carried = placed ? packed_float2{snapped(row.carried.x, step), snapped(row.carried.y, step)} : packed_float2{};
        row.placed = placed ? row.placed : packed_float2{};
        row.time = pace > 0.0F ? snapped(row.time, pace) : row.time;
        row.boiled = 0.0F;
        row.deck.wind = {};
        row.deck.paint = {};
        return plan.prepared(role, volume, [&](Plan& apart) {
            return apart.run({.function = "effect_cloud_shading", .weight = 4.0F * static_cast<float>(shade.steps)},
                as_role(role, volume),
                {.records = {listed_rows({row}), Record{shade}}, .handles = textures_of(apart, sky, roles, std::span{&row, 1UZ}, 0U, index)});
        });
    });
    return {.volumes = std::move(volumes), .records = {Record{march}, listed_rows(rows)}};
}

auto drawn(Plan& plan, const Cloud_sky& sky, const Cloud_roles& roles, const Cloud_shadows& shadows, std::uint32_t pair, const Cloud_air& air, const scheduling_request& request) -> Resource {
    const auto across = [&](std::uint32_t side) { return std::max(static_cast<std::uint32_t>(std::ceil(static_cast<float>(side) * sky.clouds.share)), 1U); };
    const auto width = across(request.width);
    const auto height = across(request.height);
    const auto light = plane(scheduling_format_rgba16_float, width, height);
    const auto spread = plane(scheduling_format_rgba32_float, width, height);
    const auto rows = rows_of(sky);
    const auto march = march_of(sky, rows);
    const auto source = sky.sight.count > 0U ? std::span{sky.sight.bodies}.front() : effect_sky_source{};
    Cloud_frame frame{.lens = sky.lens, .time = sky.time, .ground = sky.medium.radius};
    frame.lens.view = shading_camera_part(sky.lens.view, {}, width, height);
    std::ranges::transform(rows, std::begin(frame.travel), [](const Cloud_row& row) static { return packed_float3{.x = row.travel.x, .y = 0.0F, .z = row.travel.y}; });

    const auto lit = [](const Cloud_row& row) static { return row.deck.paint.inks.count == 0U; };
    const auto rain = std::ranges::fold_left(rows | std::views::filter(lit) | std::views::transform([](const Cloud_row& row) static { return row.deck.matter.rain; }), 0.0F, std::ranges::max);
    auto read = std::vector{air.depths, air.scattering, air.surfaces};
    read.append_range(shadows.volumes);
    read.append_range(each_deck(rows, [&](std::uint32_t index, const Cloud_row& row) {
        const auto& matter = row.deck.matter;
        return lit(row) ? droplets_of(plan, matter.diameter, matter.spread, source.angular_radius, roles.droplets + index) : Resource::none;
    }));
    read.append_range(each_deck(rows, [&](std::uint32_t index, const Cloud_row& row) {
        const bool frozen = row.deck.matter.freezing < row.heights.y && sky.sight.count > 0U && sky.clouds.rays > 0U;
        return frozen && lit(row) ? crystals_of(plan, row.deck, source, sky.clouds.rays, roles.crystals + index) : Resource::none;
    }));
    read.push_back(rain > 0.0F ? droplets_of(plan, 3.0F / shading_weather_drops_of({.rate = rain}, shading_weather_form_rain).slope, 0.4F, source.angular_radius, roles.rainbow) : Resource::none);
    const Record frames{frame};
    const scheduling::Reads reads{.resources = read, .records = {listed_rows(rows), Record{march}, Record{sky.medium}, Record{sky.sight}, frames}, .handles = textures_of(plan, sky, roles, rows, 0U)};
    const auto pass = [&](const char* function, float weight) { return scheduling_pass{.function = function, .grid = {width, height, 1U}, .cut = scheduling_axis_flags_all, .weight = weight}; };
    const auto layer = pass("effect_cloud_layer", static_cast<float>(march.samples * (march.near_steps + 3U)));

    const auto still = [&] { return plan.run(layer, std::array{as_role(roles.picture, light), as_role(roles.moments, spread)}, reads).front(); };
    const auto moving = [&] {
        const auto [earlier, picture] = plan.kept(pair, as_role(roles.picture, light));
        const auto [earlier_moments, moments] = plan.kept(pair + 1U, as_role(roles.moments, spread));
        const auto [earlier_frame, kept] = plan.kept(pair + 2U, scheduling::buffer(sizeof(Cloud_frame)));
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
    return rows.empty() ? Resource::none : sky.clouds.half_life > 0.0F ? moving() : still();
}

}
