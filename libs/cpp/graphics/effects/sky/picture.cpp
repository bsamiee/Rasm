#include "picture.h"

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/effects/billows.h"
#include "graphics/effects/effect.hxx"
#include "graphics/effects/particles/sprites.h"
#include "graphics/effects/particles/sprites.hxx"
#include "graphics/effects/seen_scene.hxx"
#include "graphics/effects/volumes/lit_scene.h"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/imaging/patterns/noise.h"
#include "graphics/imaging/records.hxx"
#include "graphics/reconstruction/accumulation.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/climate.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/limits.hxx"
#include "graphics/shading/weather.h"

#include "air.h"
#include "clouds.h"
#include "clouds.hxx"
#include "ephemeris.h"
#include "fog.h"
#include "halos.h"
#include "stars.h"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using graphics::shading::unlimited;
using scheduling::around;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::Control_name;
using scheduling::counted;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::everywhere;
using scheduling::forgetting;
using scheduling::greatest_finite;
using scheduling::Handle;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::until_faded;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto greatest_half = 65504.0F;
constexpr auto depth_table = standing_whole(plane(scheduling_format_rgba32_float, 256U, 96U));
constexpr auto scattering_table = standing_whole(plane(scheduling_format_rgba32_float, 48U, 64U));
constexpr auto light_table = standing_whole(plane(scheduling_format_rgba32_float, 384U, 160U));
constexpr auto laid_apart = standing_whole(plane(scheduling_format_any, 0U, 0U));
constexpr auto finest_turn = 1.0F / 256.0F;
constexpr auto cloud_moments = std::uint32_t{effect_sky_role_cloud_textures} + std::uint32_t{effect_cloud_most_textures};
constexpr auto cloud_shades = cloud_moments + 1U;
constexpr auto cloud_droplets = cloud_shades + std::uint32_t{effect_cloud_most_decks};
constexpr auto cloud_crystals = cloud_droplets + 1U;
constexpr auto cloud_places = cloud_crystals + std::uint32_t{effect_cloud_most_decks};
constexpr auto cloud_rainbow = cloud_places + std::uint32_t{effect_cloud_most_decks};

static_assert(cloud_rainbow + 1U == effect_sky_role_lights && effect_sky_role_curtains < 64);

// --- [TYPES] ---------------------------------------------------------------------------

struct Cloud_fields {
    std::optional<effect_cloud_following> following;
    scheduling::Field_view chain;
    std::ranges::minmax_result<float> base;
    std::ranges::minmax_result<float> depth;
};

struct Seen_sky {
    effect_sky_medium medium{};
    effect_sky_sight sight{};
    std::array<shading_light, effect_sky_most_bodies> lamps{};
    effect_sky_lens lens{};
    effect_cloud_drawing clouds{};
    packed_float2 eye{};
    float time{};
    std::array<Cloud_fields, effect_cloud_most_decks> fields{};

    auto spacing() const -> std::uint16_t { return clouds.share > 0.0F ? static_cast<std::uint16_t>(std::ceil(1.0F / clouds.share)) : std::uint16_t{1}; }

    auto decks() const -> std::span<const effect_cloud_deck> { return borrowed(clouds.decks, clouds.count); }
};

struct Cloud_layers {
    std::vector<Cloud_row> rows;
    Cloud_march march;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NUMBERS]

auto snapped(float value, float step) -> float { return std::round(value / step) * step; }

auto chord(float height, float ground) -> float { return std::sqrt(std::max(height, 0.0F) * ((2.0F * ground) + height)); }

auto steady(const packed_float3& direction) -> packed_float3 {
    const auto rise = snapped(std::asin(std::clamp(direction.y, -1.0F, 1.0F)), finest_turn);
    const auto around = snapped(std::atan2(direction.z, direction.x), finest_turn);
    return {.x = std::cos(rise) * std::cos(around), .y = std::sin(rise), .z = std::cos(rise) * std::sin(around)};
}

auto each_wavelength(auto value, auto... rows) -> packed_float4 { return {value(float{rows.x}...), value(float{rows.y}...), value(float{rows.z}...), value(float{rows.w}...)}; }

auto summed(const packed_float4& light) -> float { return light.x + light.y + light.z + light.w; }

auto lost_by(const effect_sky_matter& matter) -> packed_float4 {
    constexpr auto reference = 0.55F;
    const auto& stated = matter.spectrum;
    const bool follows = std::ranges::all_of(std::array{stated.x, stated.y, stated.z, stated.w}, [](float share) static { return share == 0.0F; });
    return each_wavelength(
        [&](float share, float wavelength) { return matter.extinction * (follows ? std::pow(wavelength / reference, -matter.power) : share); }, stated, shading_air_light_daylit.wavelengths);
}

// --- [COEFFICIENTS]

auto kinds(const effect_sky_air& air) -> std::span<const effect_sky_matter> { return std::span{air.matter}.first(air.count); }

auto bodies(const effect_sky_scene& scene) -> std::span<const effect_sky_body> { return std::span{scene.bodies}.first(scene.count); }

auto towns(const effect_sky_scene& scene) -> std::span<const effect_sky_town> { return std::span{scene.towns}.first(scene.town_count); }

auto fogs(const effect_sky_scene& scene) -> std::span<const effect_sky_fog> { return borrowed(scene.fogs, scene.fog_count); }

auto eye(const effect_sky_scene& scene) -> packed_float4 { return scene.view.camera.view_to_world.rows[3]; }

auto medium_of(const effect_sky_air& air) -> effect_sky_medium {
    const auto top = air.top - air.elevation;
    effect_sky_medium medium{
        .count = air.count,
        .ground = shading_air_shares(air.ground),
        .radius = air.radius + air.elevation,
        .top = top,
        .finest = std::ranges::fold_left(kinds(air) | std::views::transform(&effect_sky_matter::thickness), top, std::ranges::min)
    };
    std::ranges::transform(kinds(air), std::begin(medium.matter), [&](const effect_sky_matter& matter) {
        const auto lost = lost_by(matter);
        const auto sunk = matter.datum == effect_sky_datum_sea ? air.elevation : 0.0F;
        return effect_sky_coefficients{
            .scattering = each_wavelength(std::multiplies{}, lost, shading_air_shares(matter.color)),
            .extinction = lost,
            .height = std::min(matter.height - sunk, top),
            .thickness = std::min(matter.thickness, std::numeric_limits<float>::max()),
            .profile = matter.profile,
            .phase = matter.phase
        };
    });
    return medium;
}

auto source_of(const effect_sky_body& body) -> effect_sky_source {
    const auto length = std::hypot(body.direction.x, body.direction.y, body.direction.z);
    return {
        .direction = {.x = body.direction.x / length, .y = body.direction.y / length, .z = body.direction.z / length},
        .angular_radius = body.angular_radius,
        .irradiance = each_wavelength(std::multiplies{}, shading_air_light_daylit.irradiance, shading_air_shares(body.light)),
        .limb = body.limb,
        .lit = body.lit,
        .north = body.north
    };
}

// --- [ARRIVING_LIGHT]

auto depth_toward(const effect_sky_medium& medium, double altitude, double rise) -> packed_float4 {
    constexpr auto steps = 96U;
    const auto from = double{medium.radius} + altitude;
    const auto along = from * rise;
    const auto climb = (double{medium.top} - altitude) * ((2.0 * double{medium.radius}) + double{medium.top} + altitude);
    const auto farthest = std::sqrt(std::max((along * along) + climb, 0.0)) - along;
    std::array<std::pair<double, float>, steps + 1U> path{};
    std::ranges::transform(std::views::indices(steps + 1U), path.begin(), [&](std::uint32_t step) {
        const auto share = static_cast<double>(step) / steps;
        const auto distance = farthest * share * share * share;
        const auto squared = distance * ((2.0 * along) + distance);
        return std::pair{distance, static_cast<float>(altitude + (squared / (std::sqrt((from * from) + squared) + from)))};
    });
    return std::ranges::fold_left(std::span{medium.matter}.first(medium.count), packed_float4{}, [&](const packed_float4& held, const effect_sky_coefficients& matter) {
        const auto thickness =
            path | std::views::pairwise_transform([&](const auto& first, const auto& last) { return (last.first - first.first) * double{effect_sky_density(matter, first.second, last.second)}; });
        const auto depth = static_cast<float>(std::ranges::fold_left(thickness, 0.0, std::plus{}));
        return each_wavelength([depth](float taken, float extinction) { return taken + (depth * extinction); }, held, matter.extinction);
    });
}

auto arriving(const effect_sky_medium& medium, const effect_sky_source& body, double altitude) -> packed_float4 {
    const auto level = -std::sqrt(altitude * ((2.0 * double{medium.radius}) + altitude)) / (double{medium.radius} + altitude);
    const auto rise = double{body.direction.y};
    const auto chord = std::clamp((rise - level) / std::max(std::sin(double{body.angular_radius}), std::numeric_limits<double>::epsilon()), -1.0, 1.0);
    const auto visible = static_cast<float>(0.5 + (std::numbers::inv_pi * ((chord * std::sqrt(1.0 - (chord * chord))) + std::asin(chord))));
    const auto lit = [&] {
        return each_wavelength([visible](float light, float taken) { return visible * light * std::exp(-taken); }, body.irradiance, depth_toward(medium, altitude, std::max(rise, level)));
    };
    return visible > 0.0F ? lit() : packed_float4{};
}

auto sight_of(const effect_sky_scene& scene, const effect_sky_medium& medium, std::span<shading_light> lamps) -> effect_sky_sight {
    constexpr auto least_angle = 1.0e-4F;
    effect_sky_sight sight{.count = scene.count, .glow_count = scene.town_count, .samples = scene.samples, .altitude = std::max(eye(scene).y, 0.0F), .exposure = scene.exposure};
    const auto sources = std::span{sight.bodies}.first(scene.count);
    std::ranges::for_each(std::views::indices(scene.count), [&](std::uint32_t index) {
        auto source = source_of(bodies(scene)[index]);
        const auto light = arriving(medium, source, double{sight.altitude});
        const auto seen = shading_air_seen(light);
        const auto angle = std::max(source.angular_radius, least_angle);
        const auto spread = scene.exposure / (std::numbers::pi_v<float> * std::sin(angle) * std::sin(angle));
        lamps[index] = {.shape = shading_light_shape_distant, .center = source.direction, .angular_radius = angle, .radiance = {.x = seen.x * spread, .y = seen.y * spread, .z = seen.z * spread}};
        source.body = index;
        source.share = summed(light);
        sources[index] = source;
    });
    std::ranges::stable_sort(sources, std::ranges::greater{}, &effect_sky_source::share);
    const auto whole = std::ranges::fold_left(sources | std::views::transform(&effect_sky_source::share), 0.0F, std::plus{});
    std::ranges::for_each(sources, [whole](effect_sky_source& source) { source.share = whole > 0.0F ? source.share / whole : 0.0F; });
    std::ranges::transform(towns(scene), std::begin(sight.glows), [under = eye(scene)](const effect_sky_town& town) {
        return effect_sky_glow{.radiance = shading_air_emitted(town.light), .center = {town.center.x - under.x, town.center.y - under.z}, .inverse_square = 1.0F / (town.radius * town.radius)};
    });
    return sight;
}

auto sky_of(const effect_sky_scene& scene, const scheduling_request& request) -> Seen_sky {
    const auto medium = medium_of(scene.air);
    std::array<shading_light, effect_sky_most_bodies> lamps{};
    const auto sight = sight_of(scene, medium, lamps);
    auto view = shading_camera_part(scene.view, {}, request.width, request.height);
    view.camera.view_to_world.rows[3] = {0.0F, eye(scene).y, 0.0F, 1.0F};
    return {
        .medium = medium,
        .sight = sight,
        .lamps = lamps,
        .lens = {.view = view, .encoding = scene.encoding, .most = scene.most, .discs = scene.discs, .level = scene.level},
        .clouds = scene.clouds != nullptr ? *scene.clouds : effect_cloud_drawing{},
        .eye = {eye(scene).x, eye(scene).z},
        .time = scene.time
    };
}

// --- [FIELDS]

auto following_of(const Seen_sky& sky, std::size_t deck) -> std::optional<effect_cloud_following> {
    const auto rows = borrowed(sky.clouds.following, sky.clouds.count);
    const auto held = deck < rows.size() ? rows[deck] : effect_cloud_following{};
    const auto cells = held.cells > 0U ? held.cells : std::max(sky.clouds.cells, 16U);
    return held.fields != nullptr ? std::optional{held} : sky.decks()[deck].world != 0U ? std::optional{effect_cloud_following{.cells = cells, .geographic = 1U}} : std::nullopt;
}

auto range_of(const scheduling::Field_view& fields, float stated, std::size_t control) -> std::ranges::minmax_result<float> {
    const std::ranges::minmax_result<float> fixed{.min = stated, .max = stated};
    const auto range = [](std::span<const std::byte> row) static {
        const auto follower = imaging::loaded<field_follower>(row);
        const auto knots = row | std::views::drop(follower.first);
        const auto levels = std::views::indices(std::min<std::size_t>(follower.knots, knots.size() / sizeof(field_knot)))
                            | std::views::transform([knots](std::size_t knot) { return imaging::loaded<field_knot>(knots.subspan(knot * sizeof(field_knot))).value.x; });
        constexpr auto infinity = std::numeric_limits<float>::infinity();
        return levels.empty() ? std::ranges::minmax_result<float>{.min = -infinity, .max = infinity} : std::ranges::minmax(levels);
    };
    return follower_of(fields, control).transform(range).value_or(fixed);
}

// --- [NIGHT]

auto is_dark(const effect_sky_sight& sight) -> bool {
    constexpr auto brightest_moon = 1.0e-3F;
    return std::ranges::none_of(std::span{sight.bodies}.first(sight.count),
        [](const effect_sky_source& body) static { return body.share > 0.0F && summed(body.irradiance) > brightest_moon * summed(shading_air_light_daylit.irradiance); });
}

// --- [REFUSALS]

auto bodied(const effect_cloud_deck& deck, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    const auto& updrafts = deck.updrafts;
    const auto& sheet = deck.sheet;
    const auto& streaks = deck.streaks;
    const auto& volume = deck.volume;
    switch (deck.body) {
    case effect_cloud_body_updrafts:
        return entry_within_limits<&effect_cloud_deck::updrafts>(updrafts, row, updrafts.spacing, updrafts.radius, updrafts.succession, updrafts.cap > 0.0F ? updrafts.cap_width : updrafts.radius);
    case effect_cloud_body_sheet:
        return entry_within_limits<&effect_cloud_deck::sheet>(
            sheet, row, sheet.cell, sheet.roll, sheet.gap, sheet.wave > 0.0F ? sheet.wavelength : sheet.cell, sheet.hanging > 0.0F ? sheet.pouch : sheet.cell);
    case effect_cloud_body_streaks:
        return within("decks.streaks.path.count", streaks.path.count, streaks.path.count == 0U ? 0U : 2U, streaks.path.first != nullptr ? std::uint32_t{effect_cloud_most_stations} : 0U, row)
            .and_then([&] { return entry_within_limits<&effect_cloud_deck::streaks>(streaks, row, streaks.spacing, streaks.radius, streaks.roll, streaks.strand); });
    case effect_cloud_body_volume:
        return entry_within_limits<&effect_cloud_deck::volume>(volume,
            row,
            volume.size,
            volume.reading.first,
            volume.reading.weight,
            volume.reading.extent,
            volume.reading.scale,
            volume.reading.offset,
            volume.kind == effect_cloud_grid_density ? volume.threshold : volume.size.x);
    case effect_cloud_body_noise:
        return entry_within_limits<&effect_cloud_deck::noise>(deck.noise, row, deck.noise.scale, deck.noise.softness);
    }
}

auto shaped(Seen_sky& sky, const scheduling_request& request, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    const auto& stated = sky.decks()[row - 1U];
    const auto& look = stated.paint.look;
    const auto following = following_of(sky, row - 1U);
    const auto chain = scheduling::fields_of(following.value_or(effect_cloud_following{}).fields);
    const auto base = range_of(chain, stated.base_height, offsetof(effect_cloud_deck, base_height));
    const auto depth = range_of(chain, stated.depth, offsetof(effect_cloud_deck, depth));
    const auto stands = [&](float base_height, float rise) {
        auto deck = stated;
        deck.base_height = base_height;
        deck.depth = rise;
        return entry_within_limits<&effect_cloud_drawing::decks>(deck, row, deck.base_height, deck.depth, deck.matter.diameter, deck.matter.crystal, deck.edge.stretch, deck.edge.billows.interface)
            .and_then([&] { return within("decks.edge.billows.turbulence", deck.edge.billows.turbulence, least_normal, greatest_finite, row); });
    };
    const auto given = [&](Control_name control, std::uint32_t number) {
        const bool held = number > 0U && number <= effect_cloud_most_textures && includes(request.held, effect_sky_role_cloud_textures + number - 1U);
        return within(control, held ? 1.0 : 0.0, 1.0, 1.0, row);
    };
    const auto followed = following.transform([&](const effect_cloud_following& held) {
        return every(entry_within_limits<&effect_cloud_drawing::following>(held, row), chain.fits(effect_sky_role_cloud_textures, "clouds.following.fields")).and_then([&] {
            return data::outcomes::each(std::views::indices(chain.header.pictures), [&](std::uint32_t slot) { return given("clouds.following.pictures", held.pictures + slot); });
        });
    });
    const auto inks = [row](Control_name name, const effect_cloud_ink_rows& colors) {
        return within(name, colors.count, 0U, colors.first != nullptr ? std::numeric_limits<std::uint32_t>::max() / sizeof(effect_cloud_ink) : 0UZ, row);
    };
    return every(bodied(stated, row),
        inks("decks.paint.inks.count", stated.paint.inks),
        inks("decks.paint.glow.count", stated.paint.glow),
        stands(base.min, depth.min == 0.0F ? depth.max : depth.min),
        stands(base.max, depth.max),
        followed.value_or(std::expected<void, scheduling_refusal>{}),
        stated.world != 0U ? given("clouds.decks.world", stated.world) : std::expected<void, scheduling_refusal>{},
        within("decks.paint.look.colors", look.colors.handle, 0.0, 0.0, row),
        within("decks.paint.look.glow", look.glow.handle, 0.0, 0.0, row),
        stated.body == effect_cloud_body_volume ? given("clouds.decks.volume.grid", stated.volume.grid) : std::expected<void, scheduling_refusal>{})
        .transform([&] { sky.fields[row - 1U] = {.following = following, .chain = chain, .base = base, .depth = depth}; });
}

auto drawable(Seen_sky& sky, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& clouds = sky.clouds;
    const auto bare = [](const shading_light& lamp, std::uint32_t row) static {
        return every(scheduling::lamp_direction(lamp, row, "clouds.lamps.center"),
            within("clouds.lamps.picture", lamp.picture.handle, 0.0, 0.0, row),
            within("clouds.lamps.profile", lamp.profile.handle, 0.0, 0.0, row),
            within("clouds.lamps.mask_count", lamp.mask_count, 0U, 0U, row),
            within("clouds.lamps.masks", lamp.masks, 0U, 0U, row),
            within("clouds.lamps.emitter", lamp.emitter, 0U, 0U, row));
    };
    return every(counted("clouds.count", clouds.count, clouds.decks != nullptr, effect_cloud_most_decks),
        counted("clouds.lamp_count", clouds.lamp_count, clouds.lamps != nullptr, effect_cloud_most_lamps),
        within_limits(clouds))
        .and_then([&] { return each_row(borrowed(clouds.lamps, clouds.lamp_count), bare); })
        .and_then([&] { return each_row(sky.decks(), [&](const effect_cloud_deck&, std::uint32_t row) { return shaped(sky, request, row); }); })
        .and_then([&] {
            const auto bytes = std::ranges::fold_left(sky.decks(), 0UZ, [](std::size_t held, const effect_cloud_deck& deck) static {
                const auto stations = deck.body == effect_cloud_body_streaks ? deck.streaks.path.count : 0U;
                const auto inks = std::size_t{deck.paint.inks.count} + deck.paint.glow.count;
                return held + sizeof(Cloud_row) + stations * sizeof(effect_cloud_station) + inks * sizeof(effect_cloud_ink);
            });
            return within("clouds.decks", bytes, 0UZ, std::numeric_limits<std::uint32_t>::max());
        });
}

auto drawable(const effect_sky_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& air = scene.air;
    const auto matter = [](const effect_sky_matter& kind, std::uint32_t row) static {
        return every(entry_within_limits<&effect_sky_air::matter>(kind, row),
            within("matter.height", kind.height, -greatest_finite, kind.profile == effect_sky_profile_layer ? greatest_finite : unlimited, row));
    };
    const auto body = [](const effect_sky_body& shown, std::uint32_t row) static {
        return every(entry_within_limits<&effect_sky_scene::bodies>(shown, row),
            within("bodies.direction", std::hypot(shown.direction.x, shown.direction.y, shown.direction.z), least_normal, greatest_finite, row));
    };
    const auto fog = [](const effect_sky_fog& painted, std::uint32_t row) static {
        const auto fields = scheduling::fields_of(painted.fields);
        const auto read = fields.header.pictures;
        return every(entry_within_limits<&effect_sky_scene::fogs>(painted, row),
            fields.fits(effect_sky_role_cloud_textures, "fogs.fields"),
            within("fogs.colors", painted.colors, 1U, effect_cloud_most_textures, row),
            within("fogs.glow", painted.glow, 0U, effect_cloud_most_textures, row),
            within("fogs.pictures", painted.pictures, std::min(read, 1U), effect_cloud_most_textures, row),
            within("fogs.fields", read, 0U, effect_cloud_most_textures + 1U - std::max(painted.pictures, 1U), row));
    };
    const auto night = [&] { return every(within("night.count", scene.night->count, 0.0, effect_sky_most_stars), within_limits(*scene.night)); };
    return every(accepted(scene.view),
        within_limits(scene, air.count, scene.count, scene.town_count, scene.samples, scene.exposure, scene.most),
        counted("fog_count", scene.fog_count, scene.fogs != nullptr, effect_sky_most_fogs))
        .and_then([&] {
            return every(within("air.elevation", air.elevation, 1.0 - double{air.radius}, greatest_finite),
                within("air.top", air.top, double{air.elevation} + 1.0, greatest_finite),
                within("view.camera.view_to_world", eye(scene).y, -greatest_finite, greatest_finite));
        })
        .and_then([&] { return each_row(kinds(air), matter); })
        .and_then([&] { return each_row(bodies(scene), body); })
        .and_then([&] { return each_row(towns(scene), [](const effect_sky_town& town, std::uint32_t row) static { return entry_within_limits<&effect_sky_scene::towns>(town, row); }); })
        .and_then([&] { return each_row(fogs(scene), fog); })
        .and_then([&] { return scene.night != nullptr ? night() : std::expected<void, scheduling_refusal>{}; });
}

// --- [TABLES]

auto depths_of(Plan& plan, effect_sky_medium medium) -> Resource {
    medium.ground = {};
    return plan.prepared(
        effect_sky_role_air_depth, depth_table, [&](Plan& made) { return made.run({.function = "effect_air_depth"}, as_role(effect_sky_role_air_depth, depth_table), {.records = {Record{medium}}}); });
}

auto scattering_of(Plan& plan, const effect_sky_medium& medium) -> Resource {
    return plan.prepared(effect_sky_role_air_scattering, scattering_table, [&](Plan& made) {
        return made.run({.function = "effect_air_scattering"}, as_role(effect_sky_role_air_scattering, scattering_table), {.resources = {depths_of(made, medium)}, .records = {Record{medium}}});
    });
}

auto light_of(Plan& plan, const effect_sky_medium& medium, effect_sky_sight sight) -> Resource {
    sight.exposure = 1.0F;
    std::ranges::transform(sight.bodies, std::begin(sight.bodies), [](const effect_sky_source& body) static {
        return effect_sky_source{.direction = body.direction, .angular_radius = body.angular_radius, .irradiance = body.irradiance, .share = body.share};
    });
    return plan.prepared(effect_sky_role_light, light_table, [&](Plan& made) {
        return made.run({.function = "effect_sky_light", .weight = static_cast<float>(sight.samples * std::max(sight.count, 1U))},
            as_role(effect_sky_role_light, light_table),
            {.resources = {depths_of(made, medium), scattering_of(made, medium)}, .records = {Record{medium}, Record{sight}}});
    });
}

// --- [PHASES]

auto droplets_of(Plan& plan, std::span<const Cloud_row> rows, float source, float rain) -> Resource {
    constexpr auto angles = 2048U;
    constexpr auto widest = 2.5e-3F;
    const bool rainbow = rain > 0.0F;
    const auto role = rainbow ? cloud_rainbow : cloud_droplets;
    const auto count = rainbow ? 1U : static_cast<std::uint32_t>(rows.size());
    const auto table = standing_whole({.kind = rainbow ? scheduling_resource_kind_plane : scheduling_resource_kind_planes, .format = scheduling_format_rgba32_float, .extent = {angles, 2U, count}});
    return plan.prepared(role, table, [&](Plan& made) {
        const auto target = made.result(role, table);
        const auto lit = [&](std::uint32_t deck) { return rainbow || rows[deck].deck.paint.inks.count == 0U; };
        std::ranges::for_each(std::views::indices(count) | std::views::filter(lit), [&](std::uint32_t deck) {
            const auto diameter = rainbow ? 3.0F / shading_weather_drops_of({.rate = rain}, shading_weather_form_rain).slope : rows[deck].deck.matter.diameter;
            const auto spread = rainbow ? 0.4F : rows[deck].deck.matter.spread;
            const effect_halo_droplets water{.diameter = std::min(diameter, widest), .spread = spread, .sizes = 16U, .index = {.x = 1.3323F, .y = 1.3344F, .z = 1.3384F}};
            const auto raw = made.run({.function = "effect_droplet_scattering"}, plane(scheduling_format_rgba32_float, angles, 1U), {.records = {Record{water}}});
            auto written = scheduling::texture(0U, target, scheduling_access_written);
            written.plane = rainbow ? 0U : deck + 1U;
            made.add({.function = "effect_phase_table", .grid = {angles, 2U, 1U}, .cut = scheduling_axis_flags_all}, {written, scheduling::texture(1U, raw)}, {.records = {Record{source}}});
        });
        return target;
    });
}

auto crystals_of(Plan& plan, const effect_cloud_deck& deck, const effect_sky_source& body, std::uint32_t rays, std::uint32_t role) -> Resource {
    constexpr auto cells = 1024U;
    constexpr auto across = 4096U;
    const auto map = standing_whole(plane(scheduling_format_rgba32_float, cells, cells));
    return plan.prepared(role, map, [&](Plan& made) {
        const auto& matter = deck.matter;
        constexpr auto tumbling = std::numbers::pi_v<float>;
        const effect_halo_crystals ice{
            .populations =
                {{.share = std::max(1.0F - matter.plates - matter.columns, 0.0F), .aspect = 1.2F, .tilt = tumbling, .roll = tumbling},
                    {.share = matter.plates, .aspect = 0.1F, .tilt = matter.tilt, .roll = tumbling},
                    {.share = matter.columns, .aspect = 3.0F, .axis = 0.5F * tumbling, .tilt = matter.tilt, .roll = tumbling}},
            .count = 3U,
            .elevation = snapped(std::asin(std::clamp(body.direction.y, -1.0F, 1.0F)), finest_turn),
            .source = body.angular_radius,
            .index = {.x = 1.3090F, .y = 1.3110F, .z = 1.3150F},
            .seed = deck.seed
        };
        const auto bins = made.scratch(buffer<std::array<std::uint32_t, 3>>(std::uint64_t{cells} * cells + 1U, true));
        made.update({.function = "effect_crystal_rays", .grid = {across, (rays + across - 1U) / across, 1U}, .cut = scheduling_axis_flags_y},
            bins,
            {.records = {Record{ice}, Record{std::array{cells, cells}}}});
        return made.run({.function = "effect_crystal_scattering"}, as_role(role, map), {.resources = {bins}, .records = {Record{ice}}});
    });
}

// --- [CLOUDS]

auto timed_deck(const effect_cloud_deck& deck, float time, float paces = 0.0F) -> effect_cloud_deck {
    const auto timed = [&] {
        auto now = deck;
        auto& density = now.noise.density;
        const auto body = imaging_noise_rate(density.noise);
        const auto bend = density.bend_reach > 0.0F ? imaging_noise_rate(density.bend) : 0.0F;
        const auto rate = std::max(body, bend);
        const auto period = body > 0.0F ? density.noise.period : density.bend.period;
        const bool independent = body > 0.0F && bend > 0.0F && std::is_neq(density.bend.period <=> period);
        const auto stepped = [&] {
            const auto span = 1.0F / (paces * rate);
            const auto loop = [&] {
                const auto steps = std::max(1.0F, std::round(period / span));
                const auto frame = std::round(std::fmod(time, period) / period * steps);
                return std::is_eq(std::abs(frame) <=> steps) ? 0.0F : period * (frame / steps);
            };
            return period > 0.0F ? loop() : snapped(time, span);
        };
        density.time = rate <= 0.0F ? 0.0F : paces > 0.0F && !independent ? stepped() : time;
        return now;
    };
    return deck.body == effect_cloud_body_noise ? timed() : deck;
}

auto cloud_row(const Seen_sky& sky, std::size_t index) -> Cloud_row {
    constexpr auto drops = 0.13F;
    constexpr auto crystals = 0.23F;
    constexpr auto mean_square = 0.6175F;
    constexpr auto scraps = 1.8F;
    constexpr auto uneven = 3.0F;
    const auto& deck = sky.decks()[index];
    const auto& edge = deck.edge;
    const auto& billows = edge.billows;
    const auto lift = billows.turbulence * billows.protrusion * (effect_billow_widest - effect_billow_datum) / (1.0F - std::exp2(-billows.roughness));
    const auto reach = lift + (billows.interface + (scraps * edge.mixing_depth * (1.0F + edge.leeward)));
    const auto& [following, chain, base, depth] = sky.fields[index];
    const auto rain = deck.matter.rain > 0.0F ? deck.matter.rain_reach : 0.0F;
    const auto stood = [&](float below = 0.0F, float above = 0.0F) {
        return packed_float2{base.min - (uneven * deck.base_spread) - std::max(below, rain), base.max + depth.max + (uneven * deck.base_spread) + reach + above};
    };
    const auto formation = [&](packed_float2 heights, float spacing, float filled = 0.0F, float standing = 1.0F) {
        const auto& life = deck.life;
        const bool lives = life.growing > 0.0F || life.lasting > 0.0F || life.staggered > 0.0F || life.begun != 0.0F;
        const bool spherical = deck.world != 0U || following.value_or(effect_cloud_following{}).geographic != 0U;
        const bool frozen = std::midpoint(heights.x, heights.y) > deck.matter.freezing + (0.5F * deck.matter.glaciation);
        const packed_float2 carried{deck.wind.x * sky.time, deck.wind.y * sky.time};
        return Cloud_row{
            .deck = timed_deck(deck, sky.time),
            .heights = heights,
            .travel = {carried.x - sky.eye.x, carried.y - sky.eye.y},
            .carried = carried,
            .reach = reach,
            .spacing = spacing,
            .filled = filled,
            .standing = standing,
            .transport = frozen ? crystals : drops,
            .time = lives ? sky.time : 0.0F,
            .boiled = deck.edge.boiling * sky.time,
            .radius = spherical ? sky.medium.radius : 0.0F
        };
    };
    const auto scattered = [](float area, float spacing) { return -std::expm1(-mean_square * std::numbers::pi_v<float> * area / (spacing * spacing)); };
    switch (deck.body) {
    case effect_cloud_body_updrafts: {
        const auto& body = deck.updrafts;
        const auto risen = std::min((0.6F * body.radius) + (0.7F * body.widening * deck.depth), 0.8F * body.spacing);
        const auto radius = std::max({body.radius, risen, std::min(body.anvil * body.radius, 0.75F * body.spacing)});
        const auto cap = (deck.life.lasting > 0.0F ? cloud_lifting * depth.max : 0.0F) + (2.0F * body.cap);
        return formation(stood(0.0F, cap), body.spacing, scattered(radius * radius, body.spacing), 1.0F - (0.5F * body.depth_spread));
    }
    case effect_cloud_body_sheet: {
        const auto& sheet = deck.sheet;
        const auto kept = 1.0F - sheet.gap;
        return formation(stood(sheet.hanging), sheet.cell, sheet.cells == effect_cloud_cells_open ? 1.0F - (sheet.gap * sheet.gap) : kept * kept);
    }
    case effect_cloud_body_streaks: {
        const auto& trail = deck.streaks;
        const auto points = borrowed(trail.path);
        const auto lined = [&] {
            const auto [bottom, top] = std::ranges::minmax(points | std::views::transform([](const effect_cloud_station& station) static { return station.place.y; }));
            const auto radius = std::ranges::max(points | std::views::transform([](const effect_cloud_station& station) static { return std::abs(station.radius); }));
            return formation(packed_float2{bottom - deck.depth, top + radius + reach}, trail.spacing);
        };
        return points.size() > 1U ? lined() : formation(stood(0.0F, trail.radius), trail.spacing, scattered(trail.radius * trail.radius * trail.roll, trail.spacing));
    }
    case effect_cloud_body_volume: {
        const auto& grid = deck.volume.reading;
        const auto& size = grid.extent;
        const auto placed = [&] {
            const auto& turn = grid.place.turn;
            constexpr simd_float3 normal{0.0F, 0.0F, 1.0F};
            const auto tilt = simd_quaternion(turn.y, simd_make_float3(1.0F, 0.0F, 0.0F));
            const auto attitude = simd_mul(simd_quaternion(turn.x, normal), simd_mul(tilt, simd_quaternion(turn.z, normal)));
            const auto up = simd_act(simd_inverse(attitude), simd_make_float3(0.0F, 1.0F, 0.0F));
            const auto sides = simd_make_float3(size.x, size.y, size.z);
            const auto middle = grid.place.origin.y + 0.5F * simd_dot(up, sides);
            const auto radius = 0.5F * simd_dot(simd_abs(up), sides);
            return formation(packed_float2{middle - radius - rain, middle + radius + reach}, 0.25F * simd_reduce_max(sides));
        };
        return std::min({size.x, size.y, size.z}) > 0.0F ? placed() : formation(stood(), 0.25F * std::max(deck.volume.size.x, deck.volume.size.y));
    }
    case effect_cloud_body_noise:
        return formation(stood(), deck.noise.scale);
    }
}

auto rows_of(const Seen_sky& sky) -> Cloud_layers {
    constexpr auto finest = 50.0F;
    constexpr auto steps_per_octave = 2.0F;
    auto rows = std::views::indices(sky.decks().size()) | std::views::transform([&](std::size_t index) { return cloud_row(sky, index); }) | std::ranges::to<std::vector>();
    const auto horizon = [&] {
        const auto highest = std::ranges::fold_left(rows, 1.0F, [](float height, const Cloud_row& row) static { return std::max(height, row.heights.y); });
        const auto distance = chord(highest, sky.medium.radius) + chord(sky.sight.altitude, sky.medium.radius);
        return std::exp2(std::ceil(steps_per_octave * std::log2(distance)) / steps_per_octave);
    };
    const auto reach = sky.clouds.reach > 0.0F ? sky.clouds.reach : horizon();
    std::ranges::for_each(rows, [&](Cloud_row& row) {
        row.scale = std::clamp(row.spacing, finest, std::max(reach, finest));
        row.span = std::log2(1.0F + (reach / row.scale));
        const auto step = 0.5F * row.scale;
        row.shaded = {snapped(sky.eye.x - row.carried.x, step), snapped(sky.eye.y - row.carried.y, step)};
        row.placed = {snapped(sky.eye.x, step), snapped(sky.eye.y, step)};
    });
    const Cloud_march march{
        .count = static_cast<std::uint32_t>(rows.size()),
        .bodies = std::max(sky.sight.count, 1U),
        .samples = sky.clouds.samples,
        .octaves = sky.clouds.octaves,
        .near_steps = sky.clouds.near_steps,
        .lamps = static_cast<std::uint32_t>(borrowed(sky.clouds.lamps, sky.clouds.lamp_count).size()),
        .frame = sky.clouds.frame,
        .reach = reach
    };
    return {.rows = std::move(rows), .march = march};
}

auto listed_rows(std::ranges::contiguous_range auto rows) -> Record {
    std::vector<effect_cloud_station> stations{};
    std::vector<effect_cloud_ink> inks{};
    const auto gather = [](auto& list, auto& held, std::size_t before) {
        const auto items = borrowed(held);
        held = {.first = nullptr, .count = static_cast<std::uint32_t>(items.size()), .offset = static_cast<std::uint32_t>(before + (list.size() * sizeof(items.front())))};
        list.append_range(items);
    };
    const auto indices = std::views::indices(rows.size());
    const auto after = [&](std::size_t index) { return (rows.size() - index) * sizeof(Cloud_row); };
    const auto streaks = [&](std::size_t index) { return rows[index].deck.body == effect_cloud_body_streaks; };
    std::ranges::for_each(indices | std::views::filter(streaks), [&](std::size_t index) { gather(stations, rows[index].deck.streaks.path, after(index)); });
    std::ranges::for_each(indices, [&](std::size_t index) {
        const auto past = after(index) + std::span{stations}.size_bytes();
        auto& paint = rows[index].deck.paint;
        gather(inks, paint.inks, past);
        gather(inks, paint.glow, past);
    });
    return rows.empty() ? Record{Cloud_row{}} : Record{rows, stations, inks};
}

auto cloud_lamps(const Seen_sky& sky) -> std::vector<shading_light> {
    return borrowed(sky.clouds.lamps, sky.clouds.lamp_count) | std::views::transform([&](shading_light lamp) {
        const auto under = lamp.shape == shading_light_shape_distant ? packed_float2{} : sky.eye;
        lamp.center = {.x = lamp.center.x - under.x, .y = lamp.center.y, .z = lamp.center.z - under.y};
        return lamp;
    }) | std::ranges::to<std::vector>();
}

// --- [TEXTURES]

auto textured(Plan& plan, std::uint32_t number, scheduling_resource_kind kind = scheduling_resource_kind_plane) -> Resource {
    return number != 0U ? plan.supplied(effect_sky_role_cloud_textures + number - 1U, standing_whole({.kind = kind, .format = scheduling_format_any})) : Resource::none;
}

auto places_of(Plan& plan, const Seen_sky& sky, std::size_t index, Cloud_row row) -> Resource {
    const auto drawn = [&](const effect_cloud_following& held) {
        const auto role = cloud_places + static_cast<std::uint32_t>(index);
        const auto ground = standing_whole(plane(scheduling_format_rgba32_float, 2U * held.cells, held.cells));
        row.travel = {};
        row.carried = {};
        row.shaded = {};
        row.deck = timed_deck(row.deck, 0.0F);
        row.time = held.moving != 0U ? sky.time : 0.0F;
        row.boiled = 0.0F;
        row.deck.wind = {};
        row.deck.paint = {};
        return plan.prepared(role, ground, [&](Plan& made) {
            const auto& chain = sky.fields[index].chain;
            return made.run({.function = "effect_cloud_placing", .grid = {held.cells, held.cells, 1U}, .cut = scheduling_axis_flags_all},
                as_role(role, ground),
                {.resources = {textured(made, row.deck.world)},
                    .records = {Record{chain}, listed_rows(std::array{row}), Record{held.geographic}},
                    .handles = chain.handles(made, effect_sky_role_cloud_textures + std::max(held.pictures, 1U) - 1U, 0U)});
        });
    };
    return sky.fields[index].following.transform(drawn).value_or(Resource::none);
}

auto textures_of(Plan& plan, const Seen_sky& sky, std::span<const Cloud_row> rows, std::size_t first = 0UZ) -> std::vector<Handle> {
    std::vector<Handle> handles{};
    std::ranges::for_each(std::views::indices(rows.size()), [&](std::size_t index) {
        const auto& row = rows[index];
        const auto at = index * sizeof(Cloud_row);
        const auto grid = row.deck.body == effect_cloud_body_volume ? textured(plan, row.deck.volume.grid, scheduling_resource_kind_volume) : Resource::none;
        handles.push_back({.record = 0U, .offset = at + offsetof(Cloud_row, grid), .texture = grid});
        handles.push_back({.record = 0U, .offset = at + offsetof(Cloud_row, places), .texture = places_of(plan, sky, first + index, row)});
    });
    return handles;
}

auto each_deck(std::span<const Cloud_row> rows, auto make) -> std::array<Resource, effect_cloud_most_decks> {
    std::array<Resource, effect_cloud_most_decks> held{};
    std::ranges::transform(std::views::indices(static_cast<std::uint32_t>(rows.size())), held.begin(), [&](std::uint32_t index) { return make(index, rows[index]); });
    return held;
}

auto shades_of(Plan& plan, const Seen_sky& sky, std::span<const Cloud_row> rows, const Cloud_march& march) -> std::array<Resource, effect_cloud_most_decks> {
    constexpr auto paces = 64.0F;
    const scheduling_resource volume{
        .kind = scheduling_resource_kind_volume, .format = scheduling_format_rgba16_float, .extent = {sky.clouds.cells, std::max(sky.clouds.cells / 4U, 8U) * march.bodies, sky.clouds.cells}
    };
    Cloud_shade shade{.bodies = march.bodies, .steps = sky.clouds.shadow_steps, .ground = sky.medium.radius, .reach = march.reach};
    std::ranges::transform(std::span{sky.sight.bodies}.first(sky.sight.count), std::begin(shade.toward), [](const effect_sky_source& body) static { return steady(body.direction); });
    std::ranges::fill(std::span{shade.toward}.subspan(sky.sight.count), packed_float3{.x = 0.0F, .y = 1.0F, .z = 0.0F});
    return each_deck(rows, [&](std::uint32_t index, Cloud_row row) {
        const auto role = cloud_shades + index;
        const auto& life = row.deck.life;
        const auto pace = std::max({life.growing, life.lasting, life.staggered}) / paces;
        const auto step = 0.25F * row.spacing;
        const bool placed = sky.fields[index].following.has_value();
        row.travel = {-row.shaded.x, -row.shaded.y};
        row.carried = placed ? packed_float2{snapped(row.carried.x, step), snapped(row.carried.y, step)} : packed_float2{};
        row.placed = placed ? row.placed : packed_float2{};
        row.time = pace > 0.0F ? snapped(row.time, pace) : row.time;
        row.deck = timed_deck(row.deck, sky.time, paces);
        row.boiled = 0.0F;
        row.deck.wind = {};
        row.deck.paint = {};
        return plan.prepared(role, volume, [&](Plan& apart) {
            return apart.run({.function = "effect_cloud_shading", .weight = 4.0F * static_cast<float>(shade.steps)},
                as_role(role, volume),
                {.records = {listed_rows(std::array{row}), Record{shade}}, .handles = textures_of(apart, sky, std::span{&row, 1UZ}, index)});
        });
    });
}

auto cloud_inputs(Plan& plan, const Seen_sky& sky, std::span<const Cloud_row> rows, const Record& decks, std::vector<Resource> read) -> Reads {
    const auto source = sky.sight.count > 0U ? std::span{sky.sight.bodies}.front() : effect_sky_source{};
    const auto lit = [](const Cloud_row& row) static { return row.deck.paint.inks.count == 0U; };
    const auto rain = std::ranges::fold_left(rows | std::views::filter(lit) | std::views::transform([](const Cloud_row& row) static { return row.deck.matter.rain; }), 0.0F, std::ranges::max);
    const auto droplets = std::ranges::any_of(rows, lit) ? droplets_of(plan, rows, source.angular_radius, 0.0F) : Resource::none;
    std::vector<std::uint32_t> planes(read.size());
    planes.append_range(std::views::indices(static_cast<std::uint32_t>(rows.size())) | std::views::transform([&](std::uint32_t deck) { return lit(rows[deck]) ? deck + 1U : 0U; }));
    read.append_range(each_deck(rows, [&](std::uint32_t, const Cloud_row& row) { return lit(row) ? droplets : Resource::none; }));
    read.append_range(each_deck(rows, [&](std::uint32_t index, const Cloud_row& row) {
        const bool frozen = row.deck.matter.freezing < row.heights.y && sky.sight.count > 0U && sky.clouds.rays > 0U;
        return frozen && lit(row) ? crystals_of(plan, row.deck, source, sky.clouds.rays, cloud_crystals + index) : Resource::none;
    }));
    read.push_back(rain > 0.0F ? droplets_of(plan, {}, source.angular_radius, rain) : Resource::none);
    return {
        .resources = std::move(read),
        .records = {decks, Record{}, Record{sky.medium}, Record{sky.sight}, Record{}, listed(cloud_lamps(sky), shading_light{})},
        .handles = textures_of(plan, sky, rows),
        .reach = {Reach{}, Reach{}, around(sky.spacing())},
        .planes = std::move(planes)
    };
}

auto clouds_of(Plan& plan, const Seen_sky& sky, const Cloud_layers& layers, Reads& reads, const effect_sky_lens& lens, const scheduling_request& request) -> Resource {
    const auto& [rows, march] = layers;
    const bool globe = lens.octahedral != 0U;
    const auto across = [&](std::uint32_t side) { return std::max(static_cast<std::uint32_t>(std::ceil(static_cast<float>(side) * sky.clouds.share)), 1U); };
    const auto width = across(request.width);
    const auto height = across(request.height);
    const auto drawn_at = [&](scheduling_format format) {
        auto content = plane(format, width, height);
        content.step = globe ? scheduling::stands_whole : sky.spacing();
        return content;
    };
    const auto light = drawn_at(scheduling_format_rgba16_float);
    const auto spread = drawn_at(scheduling_format_rgba32_float);
    Cloud_frame frame{.lens = lens, .ground = sky.medium.radius};
    frame.lens.view = shading_camera_part(lens.view, {}, width, height);
    std::ranges::transform(rows, std::begin(frame.travel), [](const Cloud_row& row) static { return packed_float3{.x = row.travel.x, .y = 0.0F, .z = row.travel.y}; });
    auto& frames = reads.records[4];
    frames = Record{frame};
    const scheduling_pass layer{.function = "effect_cloud_layer", .weight = static_cast<float>(march.samples * (march.near_steps + 3U) * (march.lamps + 1U))};

    const auto still = [&] {
        const auto count = std::max(sky.clouds.averaged, 1U);
        const auto drawing = [&](std::uint32_t index, const scheduling_resource& into) {
            auto sampled = march;
            sampled.frame += index;
            reads.records[1] = Record{sampled};
            return plan.run(layer, std::array{into, count == 1U && !globe ? as_role(cloud_moments, spread) : spread}, reads).front();
        };
        const auto finished = globe ? light : as_role(effect_sky_role_clouds, light);
        return std::ranges::fold_left(std::views::iota(1U, count), drawing(0U, count == 1U ? finished : light), [&](Resource before, std::uint32_t index) {
            return plan.run({.function = "effect_cloud_mean", .weight = 1.0F},
                index + 1U == count ? finished : light,
                {.resources = {before, drawing(index, light)}, .records = {Record{index + 1U}}, .reach = {Reach{}, Reach{}}});
        });
    };
    const auto moving = [&] {
        constexpr auto half_digits = 11.0;
        const auto left = std::exp2(-double{sky.clouds.interval} / double{sky.clouds.half_life});
        const auto [earlier, picture] = plan.kept(0U, forgetting(as_role(effect_sky_role_clouds, light), until_faded(left, half_digits)));
        const auto [earlier_moments, moments] = plan.kept(1U, as_role(cloud_moments, spread));
        const auto [earlier_frame, kept] = plan.kept(2U, buffer<Cloud_frame>());
        const bool started = earlier != Resource::none && earlier_moments != Resource::none && earlier_frame != Resource::none;
        const auto current = started ? plan.scratch(light) : picture;
        const reconstruction_accumulation settings{
            .interval = sky.clouds.interval,
            .half_life = sky.clouds.half_life,
            .clip = sky.clouds.deviations,
            .certainty = std::numeric_limits<float>::infinity(),
            .separation = std::numeric_limits<float>::infinity(),
            .turn = std::numeric_limits<float>::infinity(),
            .exposure = 1.0F
        };
        reads.records[1] = Record{march};
        plan.update(layer, std::array{current, moments}, reads, scheduling_access_written);
        plan.update({.function = "effect_cloud_kept", .grid = {1U, 1U, 1U}}, kept, {.records = {frames}}, scheduling_access_written);
        const auto accumulated = [&] {
            plan.update({.function = "effect_cloud_history", .weight = 9.0F},
                picture,
                {.resources = {current, earlier, moments, earlier_moments, earlier_frame}, .records = {Record{settings}, frames}, .reach = {Reach{}, everywhere, Reach{}, everywhere}},
                scheduling_access_written);
            return picture;
        };
        return started ? accumulated() : picture;
    };
    return !globe && sky.clouds.half_life > 0.0F && sky.clouds.interval > 0.0F ? moving() : still();
}

// --- [STARS]

auto star_count(const Plan& plan, const effect_sky_night& night) -> std::uint32_t {
    const auto counted = std::pow(10.0F, effect_sky_star_count_log(night.faintest)) + 0.5F;
    return plan.holds(effect_sky_role_stars) ? night.count : std::min(static_cast<std::uint32_t>(counted), std::uint32_t{effect_sky_most_stars});
}

auto stars_of(Plan& plan, const effect_sky_night& night, std::uint32_t count) -> Resource {
    const auto list = buffer<effect_sky_star>(count);
    const effect_sky_night places{.faintest = night.faintest, .gathered = night.gathered, .seed = night.seed};
    return plan.prepared(effect_sky_role_stars, list, [&](Plan& made) {
        return made.run({.function = "effect_star_list", .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x}, as_role(effect_sky_role_stars, list), {.records = {Record{places}}});
    });
}

// --- [PASSES]

auto shade_of(const effect_sky_scene& scene) -> effect_volume_shade {
    auto shade = scene.shade != nullptr ? *scene.shade : effect_volume_shade{};
    auto& corner = shade.view.camera.view_to_world.rows[3];
    corner = {corner.x - eye(scene).x, corner.y, corner.z - eye(scene).z, corner.w};
    return shade;
}

auto fogged(Plan& plan, effect_sky_fog fog, float time, Resource before, Resource depth, const effect_sky_lens& lens, const scheduling_resource& target) -> Resource {
    const auto chain = scheduling::fields_of(fog.fields);
    std::vector handles{
        Handle{.record = 0U, .offset = offsetof(effect_sky_fog, paint.colors), .texture = textured(plan, fog.colors)},
        Handle{.record = 0U, .offset = offsetof(effect_sky_fog, paint.glow), .texture = textured(plan, fog.glow)}
    };
    handles.append_range(chain.handles(plan, effect_sky_role_cloud_textures + std::max(fog.pictures, 1U) - 1U, 1U));
    fog.fields = nullptr;
    fog.time = time;
    return plan.run({.function = "effect_fog"},
        target,
        {.resources = {before, depth}, .records = {Record{fog}, Record{chain}, Record{lens}}, .constants = {chain.form()}, .handles = std::move(handles), .reach = {Reach{}}});
}

auto planned(const effect_sky_scene& scene, const Seen_sky& above, const scheduling_request& request) -> Plan {
    Plan plan{request, effect_sky_role_picture};
    const auto& medium = above.medium;
    const auto& sight = above.sight;
    const Record matter{medium};
    const Record seen{sight};
    const auto standing = plan.supplied(effect_sky_role_scene);
    const auto depth = plan.supplied(effect_sky_role_depth);
    const auto cover = plan.supplied(effect_sky_role_cover);
    const auto depths = depths_of(plan, medium);
    const auto scattering = scattering_of(plan, medium);
    const bool read = plan.wants(effect_sky_role_sky);
    const bool given = plan.holds(effect_sky_role_sky);
    auto layer = above.lens;
    layer.encoding = {};
    layer.most = read ? scene.most : std::min(scene.most, greatest_half);

    const bool dark = scene.night != nullptr && is_dark(sight);
    const auto night = dark ? *scene.night : effect_sky_night{};
    const auto count = dark ? star_count(plan, night) : 0U;
    const auto stars = count > 0U ? stars_of(plan, night, count) : Resource::none;
    const bool bare = scene.air.count == 0U && scene.count == 0U && scene.town_count == 0U && !dark && !plan.holds(effect_sky_role_aurora);
    const auto clear_light = light_of(plan, medium, sight);
    const auto galaxy = plan.supplied(effect_sky_role_galaxy, laid_apart);
    const auto background = [&](const effect_sky_lens& lens, const scheduling_resource& target, const scheduling_request& size) {
        const bool globe = lens.octahedral != 0U;
        const auto mask = globe ? Resource::none : cover;
        const auto curtains = globe ? plan.supplied(effect_sky_role_curtains, laid_apart) : plan.supplied(effect_sky_role_aurora);
        std::vector shining{depths, mask, clear_light, curtains, galaxy};
        shining.append_range(std::views::indices(std::uint32_t{effect_sky_most_bodies})
                             | std::views::transform([&](std::uint32_t body) { return globe ? Resource::none : plan.supplied(effect_sky_role_faces + body, laid_apart); }));
        const auto clear = plan.run({.function = "effect_sky"}, target, {.resources = std::move(shining), .records = {matter, seen, Record{night}, Record{lens}}, .reach = {Reach{}}});
        const auto starry = [&] {
            auto drawing = effect_sprites_standard;
            drawing.capacity = count;
            drawing.order = effect_sprite_order_none;
            drawing.view = lens.view;
            const auto sprites = plan.run({.function = "effect_star_sprites", .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x},
                buffer<effect_sprite>(count),
                {.resources = {stars, depths, mask},
                    .records = {Record{night}, matter, seen, Record{lens}},
                    .reach = {Reach{}, Reach{}, turned_reach(lens.view.camera.lens, effect_sky_star_support * night.spread + effect_sky_star_trail(night))}});
            const auto into = !globe && read ? plan.result(effect_sky_role_sky, plan.picture()) : plan.scratch(target);
            draw_sprites(plan, drawing, size, {.sprites = sprites, .scene = clear, .picture = into});
            return into;
        };
        return stars != Resource::none ? starry() : clear;
    };
    const auto target = stars != Resource::none ? plan.picture(read ? scheduling_format_rgba32_float : scheduling_format_rgba16_float)
                                                : as_role(effect_sky_role_sky, plan.picture(read ? scheduling_format_any : scheduling_format_rgba16_float));

    const auto layers = rows_of(above);
    const auto& [rows, march] = layers;
    const auto decks = listed_rows(rows);
    const auto painted = fogs(scene);
    const bool layered = !rows.empty() || (standing != Resource::none && (given || !bare));
    const bool joins = layered || (painted.empty() && (standing != Resource::none || stars != Resource::none || given));
    const bool direct = !joins && painted.empty();
    const auto sky = given ? plan.supplied(effect_sky_role_sky) : bare || (direct && !read) ? Resource::none : background(layer, target, request);
    std::vector lighting{depths, scattering, depth};
    lighting.append_range(shades_of(plan, above, rows, march));
    auto inputs = rows.empty() ? std::nullopt : std::optional{cloud_inputs(plan, above, rows, decks, lighting)};
    const auto clouds_in = [&](const effect_sky_lens& lens, const scheduling_request& size) {
        return inputs
            .transform([&](Reads& reads) {
                reads.resources[2] = lens.octahedral != 0U ? Resource::none : depth;
                return clouds_of(plan, above, layers, reads, lens, size);
            })
            .value_or(Resource::none);
    };
    const auto clouds = clouds_in(above.lens, request);
    const auto illuminate = [&](std::uint32_t side) {
        auto globe = layer;
        globe.octahedral = 1U;
        globe.discs = 0U;
        globe.most = std::numeric_limits<float>::infinity();
        globe.view = shading_camera_part(layer.view, {}, side, side);
        const scheduling_request square{.width = side, .height = side};
        const auto map = standing_whole(plane(scheduling_format_rgba32_float, side, side));
        const auto clear = background(globe, map, square);
        const auto banks = clouds_in(globe, square);
        const auto clouded =
            banks == Resource::none
                ? clear
                : plan.run({.function = "effect_sky_joined"}, map, {.resources = {Resource::none, Resource::none, clear, Resource::none, Resource::none, banks}, .records = {Record{globe}}});
        const auto sky_map = std::ranges::fold_left(painted, clouded, [&](Resource held, const effect_sky_fog& fog) { return fogged(plan, fog, scene.time, held, Resource::none, globe, map); });
        const auto weighted = plan.run({.function = "effect_sky_radiance", .weight = 64.0F}, map, {.resources = {sky_map}});
        return imaging::leveled(
            plan, weighted, as_role(effect_sky_role_radiance, map), imaging::most_levels(map), {.reduction = imaging_pyramid_reduction_mean, .reading = imaging_pyramid_reading_picture});
    };
    std::ranges::for_each(std::views::repeat(std::bit_floor(request.width), plan.wants(effect_sky_role_radiance) ? 1 : 0), illuminate);
    const bool airy = !bare && standing != Resource::none && depth != Resource::none && plan.wants(effect_sky_role_picture);
    lighting.push_back(scene.shade != nullptr ? plan.supplied(effect_sky_role_shade, laid_apart) : Resource::none);
    const auto lamps = std::span{above.lamps}.first(scene.count);
    std::ranges::for_each(std::views::repeat(lamps, plan.wants(effect_sky_role_lights) && !lamps.empty() ? 1 : 0), [&](const auto lights) {
        plan.output({.function = "effect_sky_lights", .grid = {scene.count, 1U, 1U}},
            as_role(effect_sky_role_lights, buffer(lights.size_bytes())),
            {.resources = std::vector(std::from_range, std::span{lighting}.subspan(3U, effect_cloud_most_decks)), .records = {Record{lights}, matter, seen, Record{march}, decks}});
    });
    const auto output = [&](effect_sky_role role, scheduling_format format, bool needed = false) { return needed || plan.wants(role) ? as_role(role, plan.picture(format)) : scheduling_resource{}; };
    const bool marched = airy || plan.wants(effect_sky_role_air) || plan.wants(effect_sky_role_transmission) || plan.wants(effect_sky_role_distances);
    const auto rain = [&] {
        auto handles = std::move(inputs->handles);
        std::ranges::fill(handles | std::views::transform(&Handle::record), 4UZ);
        return handles;
    };
    const auto air = plan.run({.function = "effect_air", .weight = marched ? static_cast<float>(scene.samples * std::max(scene.count, 1U)) : 1.0F},
        std::array{
            output(effect_sky_role_air, scheduling_format_rgba16_float, airy),
            output(effect_sky_role_transmission, scheduling_format_rgba16_float, airy),
            output(effect_sky_role_distances, scheduling_format_rg32_float),
            output(effect_sky_role_sunlight, scheduling_format_rgba16_float)
        },
        {.resources = lighting,
            .records = {matter, seen, Record{layer}, Record{march}, decks, Record{shade_of(scene)}},
            .handles = plan.wants(effect_sky_role_sunlight) && inputs ? rain() : std::vector<Handle>{},
            .reach = {Reach{}, Reach{}, Reach{}}});

    const auto picture = plan.picture();
    const auto intermediate = plan.picture(scheduling_format_rgba16_float);
    const auto joined = [&] {
        const auto beside = static_cast<std::uint16_t>(clouds != Resource::none ? 2U * above.spacing() : 0U);
        return plan.run({.function = "effect_sky_joined"},
            painted.empty() ? picture : intermediate,
            {.resources = {standing, depth, sky, air[0], air[1], clouds},
                .records = {Record{painted.empty() ? above.lens : layer}},
                .reach = {Reach{}, around(beside), Reach{}, Reach{}, Reach{}, around(1U)}});
    };
    const auto under = sky != Resource::none ? sky : standing;
    const auto before = joins ? joined() : direct ? background(above.lens, picture, request) : under;
    const auto result = std::ranges::fold_left(painted, before, [&](Resource held, const effect_sky_fog& fog) {
        const bool last = &fog == &painted.back();
        return fogged(plan, fog, scene.time, held, depth, last ? above.lens : layer, last ? picture : intermediate);
    });
    plan.deliver(effect_sky_role_picture, result);
    return plan;
}

auto planned(const effect_sky_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto bound = [&](const effect_sky_fog& fog, std::uint32_t row) {
        const auto supplied = [&](Control_name name, std::uint32_t slot) { return supplies(request, effect_sky_role_cloud_textures + slot - 1U, name, slot != 0U, row); };
        const auto fields = scheduling::fields_of(fog.fields);
        return every(supplied("fogs.colors", fog.colors), supplied("fogs.glow", fog.glow), data::outcomes::each(std::views::indices(fields.header.pictures), [&](std::uint32_t index) {
            return supplied("fogs.pictures", fog.pictures + index);
        }));
    };
    const bool painted = request.wanted == 0U || includes(request.wanted, effect_sky_role_picture) || includes(request.wanted, effect_sky_role_radiance);
    return every(drawable(scene), supplies(request, effect_sky_role_shade, "shade", scene.shade != nullptr))
        .and_then([&] { return painted ? each_row(fogs(scene), bound) : std::expected<void, scheduling_refusal>{}; })
        .and_then([&] {
            auto above = sky_of(scene, request);
            return (scene.clouds != nullptr ? drawable(above, request) : std::expected<void, scheduling_refusal>{}).transform([&] { return planned(scene, above, request); });
        });
}

// --- [PLACES]

auto daylight(double elevation) -> double {
    struct Fit {
        double least;
        std::array<double, 4> powers;
    };

    constexpr std::array spans{
        Fit{.least = 20.0, .powers = {3.74, 3.97, -4.07, 1.47}},
        Fit{.least = 5.0, .powers = {3.05, 13.28, -45.98, 64.33}},
        Fit{.least = -0.8, .powers = {2.88, 22.26, -207.64, 1034.30}},
        Fit{.least = -5.0, .powers = {2.88, 21.81, -258.11, -858.36}},
        Fit{.least = -12.0, .powers = {2.70, 12.17, -431.69, -1899.83}},
        Fit{.least = -18.0, .powers = {13.84, 262.72, 1447.42, 2797.93}}
    };
    const auto held = std::clamp(elevation, spans.back().least, 90.0);
    const auto span = std::ranges::find_if(spans, [held](const Fit& row) { return held >= row.least; });
    return std::pow(10.0, std::ranges::fold_right(span->powers, 0.0, [share = held / 90.0](double next, double sum) { return std::fma(sum, share, next); }));
}

auto haze_of(const effect_sky_place& place, const effect_sky_matter& haze, std::span<const shading_haze> stations) -> float {
    const auto near = [&](const shading_haze& site) {
        const auto squared = [](float angle) static {
            const auto half = std::sin(0.5F * angle);
            return half * half;
        };
        return std::pair{squared(place.latitude - site.latitude) + std::cos(place.latitude) * std::cos(site.latitude) * squared(place.longitude - site.longitude), &site};
    };
    const std::array measured{shading_haze_london, shading_haze_rome, shading_haze_hamburg, shading_haze_tehran};
    const auto readings = stations.empty() ? std::span<const shading_haze>{measured} : stations;
    std::array<std::pair<float, const shading_haze*>, 2> sites{};
    constexpr auto distance = &decltype(sites)::value_type::first;
    std::ranges::partial_sort_copy(readings | std::views::transform(near), sites, {}, distance, distance);
    const auto share = sites[1].first > 0.0F ? 1.0F - sites[0].first / sites[1].first : 1.0F;
    const std::chrono::sys_time<std::chrono::duration<double>> instant{std::chrono::duration<double>{place.time}};
    const std::chrono::year_month_day today{std::chrono::floor<std::chrono::days>(instant)};
    const auto month = today.year() / today.month();
    const auto start = std::chrono::sys_days{month / 1};
    const auto end = std::chrono::sys_days{month / std::chrono::last} + std::chrono::days{1};
    const auto fraction = static_cast<float>((instant - start) / (end - start)) - 0.5F;
    const auto index = static_cast<unsigned>(today.month()) - 1U;
    const auto depths = std::span{sites.front().second->depth};
    const auto adjacent = (index + (fraction < 0.0F ? depths.size() - 1UZ : 1UZ)) % depths.size();
    const auto daily = std::lerp(depths[index], depths[adjacent], std::abs(fraction));
    return std::lerp(haze.extinction, effect_sky_haze_extinction(haze, daily), share * share);
}

auto scene_over(const effect_sky_place& place, const effect_sky_bodies& seen, std::span<const shading_haze> stations) -> effect_sky_scene {
    constexpr auto shown = 1.6;
    constexpr auto starlight = 2.0e-3;
    const auto lit = [](const effect_sky_body& body) static { return double{body.light.y} * daylight(std::asin(std::clamp(double{body.direction.y}, -1.0, 1.0)) * 180.0 / std::numbers::pi); };
    effect_sky_scene scene{};
    scene.air = effect_sky_air_earth;
    scene.air.elevation = place.elevation;
    auto ground = std::span{scene.air.matter}.first(scene.air.count) | std::views::filter([](const effect_sky_matter& matter) static { return matter.datum == effect_sky_datum_ground; });
    std::ranges::for_each(ground, [&](effect_sky_matter& haze) { haze.extinction = place.haze > 0.0F ? effect_sky_haze_extinction(haze, place.haze) : haze_of(place, haze, stations); });
    scene.bodies[0] = seen.sun;
    scene.bodies[1] = seen.moon;
    scene.count = 2U;
    scene.discs = 1U;
    scene.samples = 32U;
    scene.exposure = static_cast<float>(shown / (lit(seen.sun) + lit(seen.moon) + starlight));
    scene.most = greatest_half;
    return scene;
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(effect_sky, effect_sky_scene, scene)

extern "C" auto effect_sky_lights_read(const effect_sky_scene* scene, shading_light* lights __attribute__((noescape)), std::size_t capacity) noexcept -> std::uint32_t {
    return drawable(*scene)
        .and_then([&] { return within("count", scene->count, 0U, lights != nullptr ? capacity : 0UZ); })
        .transform([&] { return sight_of(*scene, medium_of(scene->air), borrowed(lights, scene->count)).count; })
        .value_or(0U);
}

extern "C" auto effect_sky_scene_read(const effect_sky_place* place, effect_sky_night* night, const shading_haze* stations, std::size_t count) noexcept -> effect_sky_scene {
    const auto seen = effect_sky_bodies_read(place);
    auto scene =
        seen.sun.angular_radius > 0.0F && std::isfinite(seen.sun.direction.y) && std::isfinite(seen.moon.direction.y) ? scene_over(*place, seen, borrowed(stations, count)) : effect_sky_scene{};
    std::ranges::for_each(borrowed(night, 1UZ), [&](effect_sky_night& held) {
        held.turn = seen.stars;
        scene.night = &held;
    });
    return scene;
}

}
