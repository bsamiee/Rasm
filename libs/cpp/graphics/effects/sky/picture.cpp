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

#include "air.h"
#include "clouds.h"
#include "clouds.hxx"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "ephemeris.h"
#include "fog.h"
#include "graphics/effects/billows.h"
#include "graphics/effects/effect.hxx"
#include "graphics/effects/particles/sprites.h"
#include "graphics/effects/particles/sprites.hxx"
#include "graphics/effects/seen_scene.hxx"
#include "graphics/imaging/analysis/pyramids.h"
#include "graphics/imaging/analysis/pyramids.hxx"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/imaging/patterns/noise.h"
#include "graphics/reconstruction/accumulation.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/climate.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/limits.hxx"
#include "graphics/shading/weather.h"
#include "halos.h"
#include "stars.h"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using graphics::shading::unlimited;
using scheduling::around;
using scheduling::as_role;
using scheduling::buffer;
using scheduling::chain_of;
using scheduling::Control_name;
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

struct Span {
    float least;
    float most;
};

struct Crowd {
    float spacing;
    float filled;
    float standing;
};

struct Seen_sky {
    effect_sky_medium medium;
    effect_sky_sight sight;
    effect_sky_lens lens;
    effect_cloud_drawing clouds;
    packed_float2 eye;
    float time;

    auto spacing() const -> std::uint16_t { return clouds.share > 0.0F ? static_cast<std::uint16_t>(std::ceil(1.0F / clouds.share)) : std::uint16_t{1}; }

    auto decks() const -> std::span<const effect_cloud_deck> { return borrowed(clouds.decks, clouds.count); }
};

struct Stage {
    const char* function{};
    Reads reads;
    std::vector<std::size_t> before{};
};

struct Star_reads {
    Resource depths;
    Resource cover;
    Resource sky;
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
    const auto place = [&](std::uint32_t step) {
        const auto share = static_cast<double>(step) / steps;
        return farthest * share * share * share;
    };
    const auto height = [&](double distance) {
        const auto squared = distance * ((2.0 * along) + distance);
        return static_cast<float>(altitude + (squared / (std::sqrt((from * from) + squared) + from)));
    };
    const auto column = [&](const effect_sky_coefficients& matter) {
        return std::ranges::fold_left(std::views::indices(steps), 0.0, [&](double held, std::uint32_t step) {
            const auto first = place(step);
            const auto last = place(step + 1U);
            return held + ((last - first) * double{effect_sky_density(matter, height(first), height(last))});
        });
    };
    return std::ranges::fold_left(std::span{medium.matter}.first(medium.count), packed_float4{}, [&](const packed_float4& held, const effect_sky_coefficients& matter) {
        return each_wavelength([depth = static_cast<float>(column(matter))](float taken, float extinction) { return taken + (depth * extinction); }, held, matter.extinction);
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

auto altitude_of(const effect_sky_scene& scene) -> float { return std::max(eye(scene).y, 0.0F); }

auto sight_of(const effect_sky_scene& scene, const effect_sky_medium& medium) -> effect_sky_sight {
    effect_sky_sight sight{.count = scene.count, .glow_count = scene.town_count, .samples = scene.samples, .altitude = altitude_of(scene), .exposure = scene.exposure};
    auto sources = std::views::indices(scene.count) | std::views::transform([&](std::uint32_t index) {
        auto source = source_of(bodies(scene)[index]);
        source.body = index;
        source.share = summed(arriving(medium, source, double{sight.altitude}));
        return source;
    }) | std::ranges::to<std::vector>();
    std::ranges::stable_sort(sources, std::ranges::greater{}, &effect_sky_source::share);
    const auto whole = std::ranges::fold_left(sources | std::views::transform(&effect_sky_source::share), 0.0F, std::plus{});
    std::ranges::transform(sources, std::begin(sight.bodies), [whole](effect_sky_source source) {
        source.share = whole > 0.0F ? source.share / whole : 0.0F;
        return source;
    });
    std::ranges::transform(towns(scene), std::begin(sight.glows), [under = eye(scene)](const effect_sky_town& town) {
        return effect_sky_glow{.radiance = shading_air_emitted(town.light), .center = {town.center.x - under.x, town.center.y - under.z}, .inverse_square = 1.0F / (town.radius * town.radius)};
    });
    return sight;
}

auto lens_of(const effect_sky_scene& scene, const scheduling_request& request) -> effect_sky_lens {
    effect_sky_lens placed{.view = shading_camera_part(scene.view, {}, request.width, request.height), .encoding = scene.encoding, .most = scene.most, .discs = scene.discs, .level = scene.level};
    placed.view.camera.view_to_world.rows[3] = {0.0F, eye(scene).y, 0.0F, 1.0F};
    return placed;
}

auto sky_of(const effect_sky_scene& scene, const scheduling_request& request) -> Seen_sky {
    const auto medium = medium_of(scene.air);
    return {
        .medium = medium,
        .sight = sight_of(scene, medium),
        .lens = lens_of(scene, request),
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

auto answers_of(const effect_cloud_following& following, std::size_t control) -> std::optional<Span> {
    constexpr auto anywhere = Span{.least = -std::numeric_limits<float>::infinity(), .most = std::numeric_limits<float>::infinity()};
    const auto chain = chain_of(following.fields).bytes;
    return follower_of(chain, control).transform([&](std::size_t row) {
        const auto follower = read_at<field_follower>(chain, row);
        const auto levels = std::views::indices(std::size_t{follower.knots})
                            | std::views::transform([&](std::size_t knot) { return read_at<field_knot>(chain, row + follower.first + (knot * sizeof(field_knot))).value.x; })
                            | std::ranges::to<std::vector>();
        return levels.empty() ? anywhere : Span{.least = std::ranges::min(levels), .most = std::ranges::max(levels)};
    });
}

auto range_of(const Seen_sky& sky, std::size_t deck, float stated, std::size_t control) -> Span {
    return following_of(sky, deck).and_then([control](const effect_cloud_following& held) { return answers_of(held, control); }).value_or(Span{.least = stated, .most = stated});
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
        return within("decks.streaks.path.count", streaks.path.count, 0.0, effect_cloud_most_stations, row).and_then([&] {
            return entry_within_limits<&effect_cloud_deck::streaks>(streaks, row, streaks.spacing, streaks.radius, streaks.roll, streaks.strand);
        });
    case effect_cloud_body_volume:
        return entry_within_limits<&effect_cloud_deck::volume>(
            volume, row, volume.size, volume.lane, volume.scale, volume.z_up, volume.kind == effect_cloud_grid_density ? volume.threshold : volume.size.x);
    case effect_cloud_body_noise:
        return entry_within_limits<&effect_cloud_deck::noise>(deck.noise, row, deck.noise.scale, deck.noise.softness);
    }
}

auto shaped(const Seen_sky& sky, const scheduling_request& request, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    const auto& stated = sky.decks()[row - 1U];
    const auto& look = stated.paint.look;
    const auto base = range_of(sky, row - 1U, stated.base_height, offsetof(effect_cloud_deck, base_height));
    const auto depth = range_of(sky, row - 1U, stated.depth, offsetof(effect_cloud_deck, depth));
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
    const auto followed = following_of(sky, row - 1U).transform([&](const effect_cloud_following& held) {
        return entry_within_limits<&effect_cloud_drawing::following>(held, row).and_then(
            [&] { return data::outcomes::each(std::views::indices(chain_of(held.fields).pictures), [&](std::uint32_t slot) { return given("clouds.following.pictures", held.pictures + slot); }); });
    });
    return every(bodied(stated, row),
        stands(base.least, depth.least == 0.0F ? depth.most : depth.least),
        stands(base.most, depth.most),
        followed.value_or(std::expected<void, scheduling_refusal>{}),
        stated.world != 0U ? given("clouds.decks.world", stated.world) : std::expected<void, scheduling_refusal>{},
        within("decks.paint.look.colors", look.colors.handle, 0.0, 0.0, row),
        within("decks.paint.look.glow", look.glow.handle, 0.0, 0.0, row),
        stated.body == effect_cloud_body_volume ? given("clouds.decks.volume.grid", stated.volume.grid) : std::expected<void, scheduling_refusal>{});
}

auto drawable(const Seen_sky& sky, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& clouds = sky.clouds;
    const auto bare = [](const shading_light& lamp, std::uint32_t row) static {
        return every(within("clouds.lamps.picture", lamp.picture.handle, 0.0, 0.0, row),
            within("clouds.lamps.profile", lamp.profile.handle, 0.0, 0.0, row),
            within("clouds.lamps.mask_count", lamp.mask_count, 0.0, 0.0, row));
    };
    return every(within("clouds.count", clouds.count, 0.0, effect_cloud_most_decks), within("clouds.lamp_count", clouds.lamp_count, 0.0, effect_cloud_most_lamps), within_limits(clouds))
        .and_then([&] { return each_row(borrowed(clouds.lamps, clouds.lamp_count), bare); })
        .and_then([&] { return each_row(sky.decks(), [&](const effect_cloud_deck&, std::uint32_t row) { return shaped(sky, request, row); }); });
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
        const auto read = chain_of(painted.fields).pictures;
        return every(entry_within_limits<&effect_sky_scene::fogs>(painted, row),
            within("fogs.colors", painted.colors, 1U, effect_cloud_most_textures, row),
            within("fogs.glow", painted.glow, 0U, effect_cloud_most_textures, row),
            within("fogs.pictures", painted.pictures, std::min(read, 1U), effect_cloud_most_textures, row),
            within("fogs.fields", read, 0U, effect_cloud_most_textures + 1U - std::max(painted.pictures, 1U), row));
    };
    const auto night = [&] { return every(within("night.count", scene.night->count, 0.0, effect_sky_most_stars), within_limits(*scene.night)); };
    return every(accepted(scene.view), within_limits(scene, air.count, scene.count, scene.town_count, scene.fog_count, scene.samples, scene.exposure, scene.most))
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
        const auto bins = made.scratch(buffer(((std::uint64_t{3U} * cells * cells) + 3U) * sizeof(std::uint32_t), true));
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

// --- [CLOUDS]

auto lift_of(const effect_cloud_edge& edge) -> float {
    const auto gain = std::exp2(-edge.billows.roughness);
    return edge.billows.turbulence * edge.billows.protrusion * (effect_billow_widest - effect_billow_datum) / (1.0F - gain);
}

auto strayed(const effect_cloud_edge& edge) -> float {
    constexpr auto scraps = 1.8F;
    return edge.billows.interface + (scraps * edge.mixing_depth * (1.0F + edge.leeward));
}

auto heights_of(const effect_cloud_deck& deck, Span base, Span depth) -> Span {
    constexpr auto uneven = 3.0F;
    const auto rain = deck.matter.rain > 0.0F ? deck.matter.rain_reach : 0.0F;
    const auto reach = lift_of(deck.edge) + strayed(deck.edge);
    const auto stood = [&](float below, float above) {
        return Span{.least = base.least - (uneven * deck.base_spread) - std::max(below, rain), .most = base.most + depth.most + (uneven * deck.base_spread) + reach + above};
    };
    const auto lined = [&] {
        const auto points = borrowed(deck.streaks.path.first, deck.streaks.path.count);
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

auto seen_to(const Seen_sky& sky, float highest) -> float {
    constexpr auto steps_per_octave = 2.0F;
    const auto ground = sky.medium.radius;
    const auto horizon = [&] { return std::exp2(std::ceil(steps_per_octave * std::log2(chord(highest, ground) + chord(sky.sight.altitude, ground))) / steps_per_octave); };
    return sky.clouds.reach > 0.0F ? sky.clouds.reach : horizon();
}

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

auto rows_of(const Seen_sky& sky) -> std::vector<Cloud_row> {
    constexpr auto finest = 50.0F;
    const auto decks = sky.decks();
    const auto heights = std::views::indices(decks.size()) | std::views::transform([&](std::size_t index) {
        const auto& deck = decks[index];
        return heights_of(deck, range_of(sky, index, deck.base_height, offsetof(effect_cloud_deck, base_height)), range_of(sky, index, deck.depth, offsetof(effect_cloud_deck, depth)));
    }) | std::ranges::to<std::vector>();
    const auto reach = seen_to(sky, std::ranges::fold_left(heights | std::views::transform(&Span::most), 1.0F, std::ranges::max));
    return std::views::zip(std::views::indices(decks.size()), decks, heights) | std::views::transform([&](const auto& row) {
        const auto& [index, deck, held] = row;
        const bool spherical = deck.world != 0U || following_of(sky, index).value_or(effect_cloud_following{}).geographic != 0U;
        const auto crowd = crowd_of(deck);
        const auto scale = std::clamp(crowd.spacing, finest, std::max(reach, finest));
        const auto step = 0.5F * scale;
        const packed_float2 carried{deck.wind.x * sky.time, deck.wind.y * sky.time};
        const auto& life = deck.life;
        const bool lives = life.growing > 0.0F || life.lasting > 0.0F || life.staggered > 0.0F || life.begun != 0.0F;
        return Cloud_row{
            .deck = timed_deck(deck, sky.time),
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
            .boiled = deck.edge.boiling * sky.time,
            .radius = spherical ? sky.medium.radius : 0.0F
        };
    }) | std::ranges::to<std::vector>();
}

auto march_of(const Seen_sky& sky, std::span<const Cloud_row> rows) -> Cloud_march {
    return {
        .count = static_cast<std::uint32_t>(rows.size()),
        .bodies = std::max(sky.sight.count, 1U),
        .samples = sky.clouds.samples,
        .octaves = sky.clouds.octaves,
        .near_steps = sky.clouds.near_steps,
        .lamps = sky.clouds.lamp_count,
        .frame = sky.clouds.frame,
        .reach = seen_to(sky, std::ranges::fold_left(rows | std::views::transform([](const Cloud_row& row) static { return row.heights.y; }), 1.0F, std::ranges::max))
    };
}

auto listed_rows(std::vector<Cloud_row> rows) -> Record {
    std::vector<effect_cloud_station> stations{};
    std::vector<effect_cloud_ink> inks{};
    const auto gather = [](auto& list, auto& held, std::size_t before) {
        const auto items = borrowed(held.first, held.count);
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
            const auto chain = chain_of(held.fields);
            return made.run({.function = "effect_cloud_placing", .grid = {held.cells, held.cells, 1U}, .cut = scheduling_axis_flags_all},
                as_role(role, ground),
                {.resources = {textured(made, row.deck.world)},
                    .records = {Record{chain.bytes}, listed_rows({row})},
                    .handles = chain.handles(made, effect_sky_role_cloud_textures + std::max(held.pictures, 1U) - 1U, 0U)});
        });
    };
    return following_of(sky, index).transform(drawn).value_or(Resource::none);
}

auto textures_of(Plan& plan, const Seen_sky& sky, std::span<const Cloud_row> rows, std::size_t record, std::size_t first = 0UZ) -> std::vector<Handle> {
    std::vector<Handle> handles{};
    std::ranges::for_each(std::views::indices(rows.size()), [&](std::size_t index) {
        const auto& row = rows[index];
        const auto at = index * sizeof(Cloud_row);
        const auto grid = row.deck.body == effect_cloud_body_volume ? textured(plan, row.deck.volume.grid, scheduling_resource_kind_volume) : Resource::none;
        handles.push_back({.record = record, .offset = at + offsetof(Cloud_row, grid), .texture = grid});
        handles.push_back({.record = record, .offset = at + offsetof(Cloud_row, places), .texture = places_of(plan, sky, first + index, row)});
    });
    return handles;
}

auto shades_of(Plan& plan, const Seen_sky& sky, std::span<const Cloud_row> rows, const Cloud_march& march) -> std::vector<Resource> {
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
        const bool placed = following_of(sky, index).has_value();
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
                {.records = {listed_rows({row}), Record{shade}}, .handles = textures_of(apart, sky, std::span{&row, 1UZ}, 0U, index)});
        });
    });
}

auto clouds_of(Plan& plan, const Seen_sky& sky, const std::vector<Cloud_row>& rows, const Cloud_march& march, std::vector<Resource> read, const scheduling_request& request) -> Resource {
    const auto across = [&](std::uint32_t side) { return std::max(static_cast<std::uint32_t>(std::ceil(static_cast<float>(side) * sky.clouds.share)), 1U); };
    const auto width = across(request.width);
    const auto height = across(request.height);
    const auto drawn_at = [&](scheduling_format format) {
        auto content = plane(format, width, height);
        content.step = sky.lens.octahedral != 0U ? scheduling::stands_whole : sky.spacing();
        return content;
    };
    const auto light = drawn_at(scheduling_format_rgba16_float);
    const auto spread = drawn_at(scheduling_format_rgba32_float);
    const auto source = sky.sight.count > 0U ? std::span{sky.sight.bodies}.front() : effect_sky_source{};
    Cloud_frame frame{.lens = sky.lens, .ground = sky.medium.radius};
    frame.lens.view = shading_camera_part(sky.lens.view, {}, width, height);
    std::ranges::transform(rows, std::begin(frame.travel), [](const Cloud_row& row) static { return packed_float3{.x = row.travel.x, .y = 0.0F, .z = row.travel.y}; });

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
    const Record frames{frame};
    const Reads reads{
        .resources = read,
        .records = {listed_rows(rows), Record{march}, Record{sky.medium}, Record{sky.sight}, frames, listed(cloud_lamps(sky), shading_light{})},
        .handles = textures_of(plan, sky, rows, 0U),
        .reach = {Reach{}, Reach{}, around(sky.spacing())},
        .planes = std::move(planes)
    };
    const auto pass = [&](const char* function, float weight) { return scheduling_pass{.function = function, .grid = {width, height, 1U}, .cut = scheduling_axis_flags_all, .weight = weight}; };
    const auto layer = pass("effect_cloud_layer", static_cast<float>(march.samples * (march.near_steps + 3U) * (march.lamps + 1U)));

    const auto still = [&] {
        const auto count = std::max(sky.clouds.averaged, 1U);
        const auto drawing = [&](std::uint32_t index, const scheduling_resource& into) {
            auto sampled = march;
            sampled.frame += index;
            auto own = reads;
            own.records[1] = Record{sampled};
            return plan.run(layer, std::array{into, count == 1U && sky.lens.octahedral == 0U ? as_role(cloud_moments, spread) : spread}, own).front();
        };
        const auto finished = sky.lens.octahedral != 0U ? light : as_role(effect_sky_role_clouds, light);
        return std::ranges::fold_left(std::views::iota(1U, count), drawing(0U, count == 1U ? finished : light), [&](Resource before, std::uint32_t index) {
            return plan.run(
                pass("effect_cloud_mean", 1.0F), index + 1U == count ? finished : light, {.resources = {before, drawing(index, light)}, .records = {Record{index + 1U}}, .reach = {Reach{}, Reach{}}});
        });
    };
    const auto moving = [&] {
        constexpr auto half_digits = 11.0;
        const auto left = std::exp2(-double{sky.clouds.interval} / double{sky.clouds.half_life});
        const auto [earlier, picture] = plan.kept(0U, forgetting(as_role(effect_sky_role_clouds, light), until_faded(left, half_digits)));
        const auto [earlier_moments, moments] = plan.kept(1U, as_role(cloud_moments, spread));
        const auto [earlier_frame, kept] = plan.kept(2U, buffer(sizeof(Cloud_frame)));
        const bool started = earlier != Resource::none && earlier_moments != Resource::none && earlier_frame != Resource::none;
        const auto current = started ? plan.scratch(light) : picture;
        const std::vector joined{current, earlier, moments, earlier_moments, earlier_frame};
        const reconstruction_accumulation settings{
            .interval = sky.clouds.interval,
            .half_life = sky.clouds.half_life,
            .clip = sky.clouds.deviations,
            .certainty = std::numeric_limits<float>::infinity(),
            .separation = std::numeric_limits<float>::infinity(),
            .turn = std::numeric_limits<float>::infinity(),
            .exposure = 1.0F
        };
        plan.update(layer, std::array{current, moments}, reads, scheduling_access_written);
        plan.update({.function = "effect_cloud_kept", .grid = {1U, 1U, 1U}}, kept, {.records = {frames}}, scheduling_access_written);
        std::ranges::for_each(std::views::repeat(Reads{.resources = joined, .records = {Record{settings}, frames}, .reach = {Reach{}, everywhere, Reach{}, everywhere}}, started ? 1 : 0),
            [&](const Reads& held) { plan.update(pass("effect_cloud_history", 9.0F), picture, held, scheduling_access_written); });
        return picture;
    };
    return rows.empty() ? Resource::none : sky.lens.octahedral == 0U && sky.clouds.half_life > 0.0F && sky.clouds.interval > 0.0F ? moving() : still();
}

// --- [STARS]

auto star_count(const Plan& plan, const effect_sky_night& night) -> std::uint32_t {
    const auto counted = std::pow(10.0F, effect_sky_star_count_log(night.faintest)) + 0.5F;
    return plan.holds(effect_sky_role_stars) ? night.count : std::min(static_cast<std::uint32_t>(counted), std::uint32_t{effect_sky_most_stars});
}

auto stars_of(Plan& plan, const effect_sky_night& night, std::uint32_t count) -> Resource {
    const auto list = buffer(std::uint64_t{count} * sizeof(effect_sky_star));
    const effect_sky_night places{.faintest = night.faintest, .gathered = night.gathered, .seed = night.seed};
    return plan.prepared(effect_sky_role_stars, list, [&](Plan& made) {
        return made.run({.function = "effect_star_list", .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x}, as_role(effect_sky_role_stars, list), {.records = {Record{places}}});
    });
}

auto starry(Plan& plan, const Seen_sky& above, const effect_sky_night& night, const effect_sky_lens& lens, const Star_reads& reads, const scheduling_request& request) -> Resource {
    auto drawing = effect_sprites_standard;
    drawing.capacity = star_count(plan, night);
    drawing.order = effect_sprite_order_none;
    drawing.view = lens.view;
    const auto sprites = plan.run({.function = "effect_star_sprites", .grid = {drawing.capacity, 1U, 1U}, .cut = scheduling_axis_flags_x},
        buffer(std::uint64_t{drawing.capacity} * sizeof(effect_sprite)),
        {.resources = {stars_of(plan, night, drawing.capacity), reads.depths, reads.cover},
            .records = {Record{night}, Record{above.medium}, Record{above.sight}, Record{lens}},
            .reach = {Reach{}, Reach{}, turned_reach(lens.view.camera.lens, effect_sky_star_support * night.spread + effect_sky_star_trail(night))}});
    const auto target = lens.octahedral != 0U             ? plan.scratch(standing_whole(plane(scheduling_format_rgba32_float, request.width, request.height)))
                        : plan.wants(effect_sky_role_sky) ? plan.result(effect_sky_role_sky, plan.picture(scheduling_format_any))
                                                          : Resource::none;
    return drawn(plan, drawing, request, {.sprites = sprites, .scene = reads.sky}, {.picture = target}).picture;
}

// --- [LAMPS]

auto lamp_of(const effect_sky_medium& medium, const effect_sky_body& body, double altitude, float exposure) -> shading_light {
    constexpr auto least_angle = 1.0e-4F;
    const auto source = source_of(body);
    const auto angle = std::max(source.angular_radius, least_angle);
    const auto spread = exposure / (std::numbers::pi_v<float> * std::sin(angle) * std::sin(angle));
    const auto seen = shading_air_seen(arriving(medium, source, altitude));
    return {.shape = shading_light_shape_distant, .center = source.direction, .angular_radius = angle, .radiance = {.x = seen.x * spread, .y = seen.y * spread, .z = seen.z * spread}};
}

auto lamps_of(const effect_sky_scene& scene) -> std::vector<shading_light> {
    return bodies(scene)
           | std::views::transform([&, medium = medium_of(scene.air)](const effect_sky_body& body) { return lamp_of(medium, body, double{altitude_of(scene)}, scene.exposure); })
           | std::ranges::to<std::vector>();
}

auto shade_of(const effect_sky_scene& scene) -> effect_volume_shade {
    auto shade = scene.shade != nullptr ? *scene.shade : effect_volume_shade{};
    auto& corner = shade.view.camera.view_to_world.rows[3];
    corner = {corner.x - eye(scene).x, corner.y, corner.z - eye(scene).z, corner.w};
    return shade;
}

// --- [PASSES]

auto fogged(Plan& plan, effect_sky_fog fog, float time, Resource depth) -> Stage {
    const auto chain = chain_of(fog.fields);
    std::vector handles{
        Handle{.record = 0U, .offset = offsetof(effect_sky_fog, paint.colors), .texture = textured(plan, fog.colors)},
        Handle{.record = 0U, .offset = offsetof(effect_sky_fog, paint.glow), .texture = textured(plan, fog.glow)}
    };
    handles.append_range(chain.handles(plan, effect_sky_role_cloud_textures + std::max(fog.pictures, 1U) - 1U, 1U));
    fog.fields = nullptr;
    fog.time = time;
    return {
        .function = "effect_fog",
        .reads = {.resources = {Resource::none, depth}, .records = {Record{fog}, Record{chain.bytes}}, .constants = {chain.form}, .handles = std::move(handles), .reach = {Reach{}}},
        .before = {0U}
    };
}

auto reads_of(const Stage& stage, Resource before, const effect_sky_lens& lens) -> Reads {
    auto reads = stage.reads;
    std::ranges::for_each(stage.before, [&](std::size_t place) { reads.resources[place] = before; });
    reads.records.emplace_back(lens);
    return reads;
}

auto planned(const effect_sky_scene& scene, const Seen_sky& above, const scheduling_request& request) -> Plan {
    Plan plan{request, effect_sky_role_picture};
    const auto& medium = above.medium;
    const auto& sight = above.sight;
    const Record matter{medium};
    const Record seen{sight};
    const auto whole = [&](const char* function, std::uint32_t steps = 1U) {
        return scheduling_pass{.function = function, .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(steps)};
    };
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
    const bool starred = dark && star_count(plan, night) > 0U;
    const bool bare = scene.air.count == 0U && scene.count == 0U && scene.town_count == 0U && !dark && !plan.holds(effect_sky_role_aurora);
    const auto clear_light = light_of(plan, medium, sight);
    const auto galaxy = plan.supplied(effect_sky_role_galaxy, laid_apart);
    std::vector shining{depths, cover, clear_light, plan.supplied(effect_sky_role_aurora), galaxy};
    shining.append_range(
        std::views::indices(std::uint32_t{effect_sky_most_bodies}) | std::views::transform([&](std::uint32_t body) { return plan.supplied(effect_sky_role_faces + body, laid_apart); }));
    const Stage open{.function = "effect_sky", .reads = {.resources = shining, .records = {matter, seen, Record{night}}, .reach = {Reach{}}}};
    const auto clear = [&] {
        const auto target = starred ? plan.picture(read ? scheduling_format_rgba32_float : scheduling_format_rgba16_float)
                                    : as_role(effect_sky_role_sky, plan.picture(read ? scheduling_format_any : scheduling_format_rgba16_float));
        return plan.run(whole(open.function), target, reads_of(open, Resource::none, layer));
    };
    const auto behind = [&] { return starred ? starry(plan, above, night, layer, {.depths = depths, .cover = cover, .sky = clear()}, request) : clear(); };
    const auto sky = given ? plan.supplied(effect_sky_role_sky) : bare ? Resource::none : behind();

    const auto rows = rows_of(above);
    const auto march = march_of(above, rows);
    std::vector lighting{depths, scattering, depth};
    lighting.append_range(shades_of(plan, above, rows, march));
    const auto clouds = clouds_of(plan, above, rows, march, lighting, request);
    const auto illuminate = [&](std::uint32_t side) {
        auto globe = above;
        globe.lens = layer;
        globe.lens.octahedral = 1U;
        globe.lens.discs = 0U;
        globe.lens.most = std::numeric_limits<float>::infinity();
        globe.lens.view = shading_camera_part(layer.view, {}, side, side);
        const scheduling_request square{.width = side, .height = side};
        const auto map = standing_whole(plane(scheduling_format_rgba32_float, side, side));
        const auto draw = [&](const Stage& stage, Resource before) {
            return plan.run({.function = stage.function, .grid = {side, side, 1U}, .cut = scheduling_axis_flags_all}, map, reads_of(stage, before, globe.lens));
        };
        auto sky_light = open;
        sky_light.reads.resources = {depths, Resource::none, clear_light, plan.supplied(effect_sky_role_curtains, laid_apart), galaxy};
        sky_light.reads.resources.resize(shining.size(), Resource::none);
        const auto background = draw(sky_light, Resource::none);
        const auto stars = starred ? starry(plan, globe, night, globe.lens, {.depths = depths, .cover = Resource::none, .sky = background}, square) : background;
        auto lights = lighting;
        lights[2] = Resource::none;
        const auto banks = clouds_of(plan, globe, rows, march, std::move(lights), square);
        const auto clouded = banks == Resource::none
                                 ? stars
                                 : draw({.function = "effect_sky_joined", .reads = {.resources = {Resource::none, Resource::none, stars, Resource::none, Resource::none, banks}}}, Resource::none);
        const auto sky_map = std::ranges::fold_left(fogs(scene), clouded, [&](Resource held, const effect_sky_fog& fog) { return draw(fogged(plan, fog, scene.time, Resource::none), held); });
        const auto weighted = plan.run({.function = "effect_sky_radiance", .weight = 64.0F}, map, {.resources = {sky_map}});
        return imaging::leveled(
            plan, weighted, as_role(effect_sky_role_radiance, map), imaging::most_levels(map), {.reduction = imaging_pyramid_reduction_mean, .reading = imaging_pyramid_reading_picture});
    };
    std::ranges::for_each(std::views::repeat(std::bit_floor(request.width), plan.wants(effect_sky_role_radiance) ? 1 : 0), illuminate);
    const bool airy = !bare && standing != Resource::none && depth != Resource::none && plan.wants(effect_sky_role_picture);
    const auto cast = shade_of(scene);
    lighting.push_back(scene.shade != nullptr ? plan.supplied(effect_sky_role_shade, laid_apart) : Resource::none);
    const std::vector lit_by{matter, seen, Record{layer}, Record{march}, listed_rows(rows), Record{cast}};
    std::ranges::for_each(std::views::repeat(plan.picture(scheduling_format_rgba16_float), plan.wants(effect_sky_role_sunlight) ? 1 : 0), [&](const scheduling_resource& sunlight) {
        plan.output(whole("effect_sky_ground"), as_role(effect_sky_role_sunlight, sunlight), {.resources = lighting, .records = lit_by, .reach = {Reach{}, Reach{}, Reach{}}});
    });
    std::ranges::for_each(std::views::repeat(lamps_of(scene), plan.wants(effect_sky_role_lights) && scene.count > 0U ? 1 : 0), [&](const std::vector<shading_light>& lights) {
        plan.output({.function = "effect_sky_lights", .grid = {scene.count, 1U, 1U}},
            as_role(effect_sky_role_lights, buffer(lights.size() * sizeof(shading_light))),
            {.resources = std::vector(std::from_range, std::span{lighting}.subspan(3U, effect_cloud_most_decks)), .records = {Record{lights}, matter, seen, Record{march}, listed_rows(rows)}});
    });
    const auto output = [&](effect_sky_role role, scheduling_format format, bool joins) { return joins || plan.wants(role) ? as_role(role, plan.picture(format)) : scheduling_resource{}; };
    const auto air = plan.run(whole("effect_air", scene.samples * std::max(scene.count, 1U)),
        std::array{
            output(effect_sky_role_air, scheduling_format_rgba16_float, airy),
            output(effect_sky_role_transmission, scheduling_format_rgba16_float, airy),
            output(effect_sky_role_distances, scheduling_format_rg32_float, false)
        },
        {.resources = lighting, .records = lit_by, .reach = {Reach{}, Reach{}, Reach{}}});

    const auto painted = fogs(scene);
    const auto beside = static_cast<std::uint16_t>(clouds != Resource::none ? 2U * above.spacing() : 0U);
    const bool layered = clouds != Resource::none || (standing != Resource::none && sky != Resource::none);
    const bool joins = layered || (painted.empty() && (standing != Resource::none || starred || given));
    const Stage joined{
        .function = "effect_sky_joined",
        .reads = {.resources = {standing, depth, Resource::none, air[0], air[1], clouds}, .reach = {Reach{}, around(beside), Reach{}, Reach{}, Reach{}, around(1U)}},
        .before = {2U}
    };
    auto stages = joins ? std::vector{joined} : painted.empty() ? std::vector{open} : std::vector<Stage>{};
    std::ranges::transform(painted, std::back_inserter(stages), [&](const effect_sky_fog& fog) { return fogged(plan, fog, scene.time, depth); });
    const auto before = std::ranges::fold_left(std::span{stages}.first(stages.size() - 1U), joins || sky != Resource::none ? sky : standing, [&](Resource held, const Stage& stage) {
        return plan.run(whole(stage.function), plan.picture(scheduling_format_rgba16_float), reads_of(stage, held, layer));
    });
    plan.update(whole(stages.back().function), plan.result(effect_sky_role_picture, plan.picture(scheduling_format_any)), reads_of(stages.back(), before, above.lens), scheduling_access_written);
    return plan;
}

auto planned(const effect_sky_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(drawable(scene), supplies(request, effect_sky_role_shade, "shade", scene.shade != nullptr)).transform([&] { return sky_of(scene, request); }).and_then([&](const Seen_sky& above) {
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

auto haze_of(const effect_sky_place& place, const effect_sky_matter& haze) -> float {
    const std::array sites{shading_haze_london, shading_haze_rome, shading_haze_hamburg, shading_haze_tehran};
    const auto distance = [](const auto& first, const auto& second) static {
        const auto squared = [](float angle) static {
            const auto half = std::sin(0.5F * angle);
            return half * half;
        };
        return squared(first.latitude - second.latitude) + std::cos(first.latitude) * std::cos(second.latitude) * squared(first.longitude - second.longitude);
    };
    const auto& nearest = *std::ranges::min_element(sites, {}, [&](const shading_haze& site) { return distance(place, site); });
    auto others = sites | std::views::filter([&](const shading_haze& site) { return &site != &nearest; });
    const auto away = std::ranges::min(others | std::views::transform([&](const shading_haze& site) { return distance(place, site); }));
    const auto share = 1.0F - distance(place, nearest) / away;
    const auto date = std::chrono::floor<std::chrono::days>(std::chrono::sys_time<std::chrono::duration<double>>{std::chrono::duration<double>{place.time}});
    const std::chrono::year_month_day today{date};
    const auto month = today.year() / today.month();
    const auto start = std::chrono::sys_days{month / 1};
    const auto end = std::chrono::sys_days{(month + std::chrono::months{1}) / 1};
    const auto fraction = static_cast<float>((date - start).count()) / static_cast<float>((end - start).count()) - 0.5F;
    const auto index = static_cast<unsigned>(today.month()) - 1U;
    const auto depths = std::span{nearest.depth};
    const auto adjacent = (index + (fraction < 0.0F ? depths.size() - 1UZ : 1UZ)) % depths.size();
    const auto daily = std::lerp(depths[index], depths[adjacent], std::abs(fraction));
    return std::lerp(haze.extinction, effect_sky_haze_extinction(haze, daily), share * share);
}

auto scene_over(const effect_sky_place& place, const effect_sky_bodies& seen) -> effect_sky_scene {
    constexpr auto shown = 1.6;
    constexpr auto starlight = 2.0e-3;
    const auto lit = [](const effect_sky_body& body) static { return double{body.light.y} * daylight(std::asin(std::clamp(double{body.direction.y}, -1.0, 1.0)) * 180.0 / std::numbers::pi); };
    effect_sky_scene scene{};
    scene.air = effect_sky_air_earth;
    scene.air.elevation = place.elevation;
    auto ground = std::span{scene.air.matter}.first(scene.air.count) | std::views::filter([](const effect_sky_matter& matter) static { return matter.datum == effect_sky_datum_ground; });
    std::ranges::for_each(ground, [&](effect_sky_matter& haze) { haze.extinction = place.haze > 0.0F ? effect_sky_haze_extinction(haze, place.haze) : haze_of(place, haze); });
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

extern "C" auto effect_sky_plan(const effect_sky_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

extern "C" auto effect_sky_lights_read(const effect_sky_scene* scene, shading_light* lights) noexcept -> std::uint32_t {
    const auto written = drawable(*scene).transform([&] { return std::ranges::copy(lamps_of(*scene), borrowed(lights, scene->count).begin()); });
    return written ? scene->count : 0U;
}

extern "C" auto effect_sky_scene_read(const effect_sky_place* place, effect_sky_night* night) noexcept -> effect_sky_scene {
    const auto seen = effect_sky_bodies_read(place);
    auto scene = scene_over(*place, seen);
    std::ranges::for_each(borrowed(night, 1UZ), [&](effect_sky_night& held) {
        held.turn = seen.stars;
        scene.night = &held;
    });
    return scene;
}

}
