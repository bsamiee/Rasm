#include "picture.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "air.h"
#include "clouds.h"
#include "clouds.hpp"
#include "ephemeris.h"
#include "fog.h"
#include "graphics/effects/particles/sprites.h"
#include "graphics/effects/particles/sprites.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"
#include "stars.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::buffer;
using scheduling::each_row;
using scheduling::every;
using scheduling::Field_chain;
using scheduling::greatest_finite;
using scheduling::Handle;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::unlimited;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto greatest_half = 65504.0F;
constexpr auto depth_table = plane(scheduling_format_rgba32_float, 256U, 96U);
constexpr auto scattering_table = plane(scheduling_format_rgba32_float, 48U, 64U);
constexpr auto light_table = plane(scheduling_format_rgba32_float, 384U, 160U);

// --- [TYPES] ---------------------------------------------------------------------------

struct Stage {
    const char* function;
    Reads reads;
    std::optional<std::size_t> before{};
    std::optional<scheduling_constant> constant{};
};

struct Star_reads {
    Resource depths;
    Resource cover;
    Resource sky;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WAVELENGTHS]

auto each_wavelength(auto value, auto... rows) -> packed_float4 { return {value(float{rows.x}...), value(float{rows.y}...), value(float{rows.z}...), value(float{rows.w}...)}; }

auto summed(const packed_float4& light) -> float { return light.x + light.y + light.z + light.w; }

auto lost_by(const effect_sky_matter& matter) -> packed_float4 {
    constexpr auto reference = 0.55F;
    const auto& stated = matter.spectrum;
    const bool follows = std::ranges::all_of(std::array{stated.x, stated.y, stated.z, stated.w}, [](float share) static { return share == 0.0F; });
    return each_wavelength([&](float share, float wavelength) { return matter.extinction * (follows ? std::pow(wavelength / reference, -matter.power) : share); }, stated, daylit_air.wavelengths);
}

// --- [COEFFICIENTS]

auto kinds(const effect_sky_air& air) -> std::span<const effect_sky_matter> { return std::span{air.matter}.first(air.count); }

auto bodies(const effect_sky_scene& scene) -> std::span<const effect_sky_body> { return std::span{scene.bodies}.first(scene.count); }

auto towns(const effect_sky_scene& scene) -> std::span<const effect_sky_town> { return std::span{scene.towns}.first(scene.town_count); }

auto fogs(const effect_sky_scene& scene) -> std::span<const effect_sky_fog> { return scheduling::listed(scene.fogs, scene.fog_count); }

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
        .irradiance = each_wavelength(std::multiplies{}, daylit_air.irradiance, shading_air_shares(body.light)),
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
    effect_sky_lens placed{.view = shading_camera_part(scene.view, {}, request.width, request.height), .encoding = scene.encoding, .most = scene.most, .discs = scene.discs};
    placed.view.camera.view_to_world.rows[3] = {0.0F, eye(scene).y, 0.0F, 1.0F};
    return placed;
}

// --- [CLOUDS]

auto clouds_of(const effect_sky_scene& scene, const effect_sky_medium& medium, const effect_sky_sight& sight, const effect_sky_lens& lens) -> Cloud_sky {
    return {.clouds = scene.clouds != nullptr ? *scene.clouds : effect_cloud_drawing{}, .lens = lens, .eye = {eye(scene).x, eye(scene).z}, .time = scene.time, .medium = medium, .sight = sight};
}

// --- [NIGHT]

auto is_dark(const effect_sky_sight& sight) -> bool {
    constexpr auto brightest_moon = 1.0e-3F;
    return std::ranges::none_of(
        std::span{sight.bodies}.first(sight.count), [](const effect_sky_source& body) static { return body.share > 0.0F && summed(body.irradiance) > brightest_moon * summed(daylit_air.irradiance); });
}

// --- [REFUSALS]

auto summed(const packed_float3& light) -> double { return double{light.x} + double{light.y} + double{light.z}; }

auto drawable(const effect_sky_matter& matter, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return every(within("air.matter.extinction", double{matter.extinction}, 0.0, greatest_finite, row),
        within("air.matter.thickness", double{matter.thickness}, 0.1, unlimited, row),
        within("air.matter.height", double{matter.height}, -greatest_finite, matter.profile == effect_sky_profile_layer ? greatest_finite : unlimited, row));
}

auto drawable(const effect_sky_body& body, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return every(within("bodies.direction", double{std::hypot(body.direction.x, body.direction.y, body.direction.z)}, least_normal, greatest_finite, row),
        within("bodies.angular_radius", double{body.angular_radius}, 0.0, 0.8, row))
        .and_then([&] { return within("bodies.light", summed(body.light), 0.0, greatest_finite, row); });
}

auto drawable(const effect_sky_town& town, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return within("towns.radius", double{town.radius}, 1.0, unlimited, row).and_then([&] { return within("towns.light", summed(town.light), 0.0, greatest_finite, row); });
}

auto drawable(const effect_sky_fog& fog, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    const auto read = Field_chain::of(fog.fields).pictures;
    return every(within("fogs.colors", fog.colors, 1U, effect_cloud_most_textures, row),
        within("fogs.glow", fog.glow, 0U, effect_cloud_most_textures, row),
        within("fogs.pictures", fog.pictures, std::min(read, 1U), effect_cloud_most_textures, row),
        within("fogs.fields", read, 0U, effect_cloud_most_textures + 1U - std::max(fog.pictures, 1U), row),
        within("fogs.extinction", double{fog.extinction}, 0.0, greatest_finite, row),
        within("fogs.thickness", double{fog.thickness}, 0.1, unlimited, row),
        within("fogs.samples", fog.samples, 1.0, effect_sky_most_fog_samples, row),
        within("fogs.start", double{fog.start}, 0.0, unlimited, row),
        within("fogs.cutoff", double{fog.cutoff}, 0.0, unlimited, row));
}

auto drawable(const effect_sky_night& night) -> std::expected<void, scheduling_refusal> {
    return every(within("night.count", night.count, 0.0, effect_sky_most_stars),
        within("night.faintest", double{night.faintest}, -1.0, 10.9),
        within("night.spread", double{night.spread}, 1.0e-6, 0.05),
        within("night.shutter", double{night.shutter}, 0.0, 3600.0));
}

auto each_drawable(const auto& rows) -> std::expected<void, scheduling_refusal> {
    return each_row(rows, [](const auto& row, std::uint32_t number) static { return drawable(row, number); });
}

auto drawable(const effect_sky_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& lens = scene.view.camera.lens;
    return every(within("air.count", scene.air.count, 0.0, effect_sky_most_matter),
        within("count", scene.count, 0.0, effect_sky_most_bodies),
        within("town_count", scene.town_count, 0.0, effect_sky_most_towns),
        within("samples", scene.samples, 1.0, effect_sky_most_samples),
        within("air.elevation", double{scene.air.elevation}, 1.0 - double{scene.air.radius}, greatest_finite),
        within("air.top", double{scene.air.top}, double{scene.air.elevation} + 1.0, greatest_finite),
        within("exposure", double{scene.exposure}, 0.0, greatest_finite),
        within("most", double{scene.most}, least_normal, unlimited),
        within("view.camera.lens.width", lens.width, 1.0, greatest_finite),
        within("view.camera.lens.height", lens.height, 1.0, greatest_finite))
        .and_then([&] { return within("view.camera.view_to_world", double{eye(scene).y}, -greatest_finite, greatest_finite); })
        .and_then([&] { return each_drawable(kinds(scene.air)); })
        .and_then([&] { return each_drawable(bodies(scene)); })
        .and_then([&] { return each_drawable(towns(scene)); })
        .and_then([&] { return within("fog_count", scene.fog_count, 0.0, effect_sky_most_fogs); })
        .and_then([&] { return each_drawable(fogs(scene)); })
        .and_then([&] { return scene.night != nullptr ? drawable(*scene.night) : std::expected<void, scheduling_refusal>{}; });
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

auto starry(Plan& plan, const Cloud_sky& above, const effect_sky_night& night, const effect_sky_lens& lens, const Star_reads& reads, const scheduling_request& request) -> Resource {
    auto drawing = effect_sprites_standard;
    drawing.capacity = star_count(plan, night);
    drawing.order = effect_sprite_order_none;
    drawing.view = lens.view;
    const auto sprites = plan.run({.function = "effect_star_sprites", .grid = {drawing.capacity, 1U, 1U}, .cut = scheduling_axis_flags_x},
        buffer(std::uint64_t{drawing.capacity} * sizeof(effect_sprite)),
        {.resources = {stars_of(plan, night, drawing.capacity), reads.depths, reads.cover}, .records = {Record{night}, Record{above.medium}, Record{above.sight}, Record{lens}}});
    const auto target = plan.wants(effect_sky_role_sky) ? plan.result(effect_sky_role_sky, plan.picture(scheduling_format_any)) : Resource::none;
    return drawn(plan, drawing, request, {.sprites = sprites, .scene = reads.sky}, {.picture = target}).picture;
}

// --- [PASSES]

auto fogged(Plan& plan, effect_sky_fog fog, float time) -> Stage {
    const auto chain = Field_chain::of(fog.fields);
    const auto named = [&](std::uint32_t number) { return number > 0U ? plan.supplied(effect_sky_role_cloud_textures + number - 1U, plane(scheduling_format_any, 0U, 0U)) : Resource::none; };
    std::vector handles{
        Handle{.record = 0U, .offset = offsetof(effect_sky_fog, paint.colors), .texture = named(fog.colors)},
        Handle{.record = 0U, .offset = offsetof(effect_sky_fog, paint.glow), .texture = named(fog.glow)}
    };
    handles.append_range(chain.handles(plan, effect_sky_role_cloud_textures + std::max(fog.pictures, 1U) - 1U, 1U));
    fog.fields = nullptr;
    fog.time = time;
    return {
        .function = "effect_fog",
        .reads = {.resources = {Resource::none, plan.supplied(effect_sky_role_depth)}, .records = {Record{fog}, Record{chain.bytes}}, .handles = std::move(handles)},
        .before = 0U,
        .constant = chain.form
    };
}

auto reads_of(const Stage& stage, Resource before, const effect_sky_lens& lens) -> Reads {
    auto reads = stage.reads;
    std::ranges::for_each(stage.before, [&](std::size_t place) { reads.resources[place] = before; });
    reads.records.emplace_back(lens);
    return reads;
}

auto planned(const effect_sky_scene& scene, const Cloud_sky& above, const scheduling_request& request) -> Plan {
    Plan plan{request, effect_sky_role_picture};
    const auto& medium = above.medium;
    const auto& sight = above.sight;
    const Record matter{medium};
    const Record seen{sight};
    const auto whole = [&](const char* function, std::uint32_t steps = 1U) {
        return scheduling_pass{.function = function, .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(steps)};
    };
    const auto pass_of = [&](const Stage& stage) {
        auto pass = whole(stage.function);
        pass.constants = stage.constant ? &*stage.constant : nullptr;
        pass.constant_count = stage.constant ? 1U : 0U;
        return pass;
    };
    const auto standing = plan.supplied(effect_sky_role_scene);
    const auto depth = plan.supplied(effect_sky_role_depth);
    const auto cover = plan.supplied(effect_sky_role_cover);
    const auto depths = depths_of(plan, medium);
    const auto scattering = scattering_of(plan, medium);
    const auto finished = lens_of(scene, request);
    const bool read = plan.wants(effect_sky_role_sky);
    const bool given = plan.holds(effect_sky_role_sky);
    auto layer = finished;
    layer.encoding = {};
    layer.most = read ? scene.most : std::min(scene.most, greatest_half);

    const bool dark = scene.night != nullptr && is_dark(sight);
    const auto night = dark ? *scene.night : effect_sky_night{};
    const bool starred = dark && star_count(plan, night) > 0U;
    const bool bare = scene.air.count == 0U && scene.count == 0U && scene.town_count == 0U && !dark && !plan.holds(effect_sky_role_aurora);
    std::vector shining{depths, cover, light_of(plan, medium, sight), plan.supplied(effect_sky_role_aurora), plan.supplied(effect_sky_role_galaxy)};
    shining.append_range(std::views::indices(std::uint32_t{effect_sky_most_bodies}) | std::views::transform([&](std::uint32_t body) { return plan.supplied(effect_sky_role_faces + body); }));
    const Stage open{.function = "effect_sky", .reads = {.resources = shining, .records = {matter, seen, Record{night}}}};
    const auto clear = [&] {
        const auto target = starred ? plan.picture(read ? scheduling_format_rgba32_float : scheduling_format_rgba16_float)
                                    : as_role(effect_sky_role_sky, plan.picture(read ? scheduling_format_any : scheduling_format_rgba16_float));
        return plan.run(whole(open.function), target, reads_of(open, Resource::none, layer));
    };
    const auto behind = [&] { return starred ? starry(plan, above, night, layer, {.depths = depths, .cover = cover, .sky = clear()}, request) : clear(); };
    const auto sky = given ? plan.supplied(effect_sky_role_sky) : bare ? Resource::none : behind();

    const auto roles = Cloud_roles::from(effect_sky_role_clouds);
    const auto shadows = shaded(plan, above, roles);
    const auto clouds = drawn(plan, above, roles, shadows, 0U, {.depths = depths, .scattering = scattering, .surfaces = depth}, request);
    std::vector lighting{depth, depths, scattering};
    lighting.append_range(shadows.volumes);
    std::vector stated{matter, seen, Record{layer}};
    stated.append_range(shadows.records);
    const bool airy = !bare && standing != Resource::none && depth != Resource::none && plan.wants(effect_sky_role_picture);
    const auto output = [&](effect_sky_role role, scheduling_format format, bool joins) { return joins || plan.wants(role) ? as_role(role, plan.picture(format)) : scheduling_resource{}; };
    const auto air = plan.run(whole("effect_air", scene.samples * std::max(scene.count, 1U)),
        std::array{
            output(effect_sky_role_air, scheduling_format_rgba16_float, airy),
            output(effect_sky_role_transmission, scheduling_format_rgba16_float, airy),
            output(effect_sky_role_distances, scheduling_format_rg32_float, false),
            output(effect_sky_role_sunlight, scheduling_format_rgba16_float, false)
        },
        {.resources = lighting, .records = stated});

    const auto painted = fogs(scene);
    const bool layered = clouds != Resource::none || (standing != Resource::none && sky != Resource::none);
    const bool joins = layered || (painted.empty() && (standing != Resource::none || starred || given));
    const Stage joined{.function = "effect_sky_joined", .reads = {.resources = {standing, depth, Resource::none, air[0], air[1], clouds}}, .before = 2U};
    auto stages = joins ? std::vector{joined} : painted.empty() ? std::vector{open} : std::vector<Stage>{};
    std::ranges::transform(painted, std::back_inserter(stages), [&](const effect_sky_fog& fog) { return fogged(plan, fog, scene.time); });
    const auto before = std::ranges::fold_left(std::span{stages}.first(stages.size() - 1U), joins || sky != Resource::none ? sky : standing, [&](Resource held, const Stage& stage) {
        return plan.run(pass_of(stage), plan.picture(scheduling_format_rgba16_float), reads_of(stage, held, layer));
    });
    plan.update(pass_of(stages.back()), plan.result(effect_sky_role_picture, plan.picture(scheduling_format_any)), reads_of(stages.back(), before, finished), scheduling_access_written);
    return plan;
}

auto planned(const effect_sky_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene)
        .transform([&] {
            const auto medium = medium_of(scene.air);
            return clouds_of(scene, medium, sight_of(scene, medium), lens_of(scene, request));
        })
        .and_then([&](const Cloud_sky& above) {
            const auto accepted = scene.clouds != nullptr ? drawable(above, Cloud_roles::from(effect_sky_role_clouds), request) : std::expected<void, scheduling_refusal>{};
            return accepted.transform([&] { return planned(scene, above, request); });
        });
}

// --- [PLACES]

auto daylight(double elevation) -> double {
    struct Span {
        double least;
        std::array<double, 4> powers;
    };

    constexpr std::array spans{
        Span{.least = 20.0, .powers = {3.74, 3.97, -4.07, 1.47}},
        Span{.least = 5.0, .powers = {3.05, 13.28, -45.98, 64.33}},
        Span{.least = -0.8, .powers = {2.88, 22.26, -207.64, 1034.30}},
        Span{.least = -5.0, .powers = {2.88, 21.81, -258.11, -858.36}},
        Span{.least = -12.0, .powers = {2.70, 12.17, -431.69, -1899.83}},
        Span{.least = -18.0, .powers = {13.84, 262.72, 1447.42, 2797.93}}
    };
    const auto held = std::clamp(elevation, spans.back().least, 90.0);
    const auto span = std::ranges::find_if(spans, [held](const Span& row) { return held >= row.least; });
    return std::pow(10.0, std::ranges::fold_right(span->powers, 0.0, [share = held / 90.0](double next, double sum) { return std::fma(sum, share, next); }));
}

auto scene_over(const effect_sky_place& place, effect_sky_night* night) -> effect_sky_scene {
    constexpr auto shown = 1.6;
    constexpr auto starlight = 2.0e-3;
    const auto seen = effect_sky_bodies_read(&place);
    const auto lit = [](const effect_sky_body& body) static { return double{body.light.y} * daylight(std::asin(std::clamp(double{body.direction.y}, -1.0, 1.0)) * 180.0 / std::numbers::pi); };
    const auto turned = [&] {
        night->turn = seen.stars;
        return night;
    };
    effect_sky_scene scene{};
    scene.air = effect_sky_air_earth;
    scene.air.elevation = place.elevation;
    scene.bodies[0] = seen.sun;
    scene.bodies[1] = seen.moon;
    scene.count = 2U;
    scene.discs = 1U;
    scene.samples = 32U;
    scene.exposure = static_cast<float>(shown / (lit(seen.sun) + lit(seen.moon) + starlight));
    scene.most = greatest_half;
    scene.night = night != nullptr ? turned() : nullptr;
    return scene;
}

// --- [LAMPS]

auto lamp_of(const effect_sky_medium& medium, const effect_sky_body& body, double altitude, float exposure) -> metal_light {
    constexpr auto least_angle = 1.0e-4F;
    const auto source = source_of(body);
    const auto angle = std::max(source.angular_radius, least_angle);
    const auto spread = exposure / (std::numbers::pi_v<float> * std::sin(angle) * std::sin(angle));
    const auto seen = shading_air_seen(arriving(medium, source, altitude));
    return {.shape = metal_light_shape_distant, .center = source.direction, .angular_radius = angle, .radiance = {.x = seen.x * spread, .y = seen.y * spread, .z = seen.z * spread}};
}

auto lamps_of(const effect_sky_scene& scene, metal_light* lights) -> std::uint32_t {
    const auto lit = drawable(scene).transform([&] {
        const auto medium = medium_of(scene.air);
        std::ranges::transform(bodies(scene), lights, [&](const effect_sky_body& body) { return lamp_of(medium, body, double{altitude_of(scene)}, scene.exposure); });
        return scene.count;
    });
    return lit.value_or(0U);
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_sky_plan(const effect_sky_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*scene, *request); }, storage, size, refusal);
}

extern "C" auto effect_sky_lights_read(const effect_sky_scene* scene, metal_light* lights) noexcept -> std::uint32_t { return graphics::effects::lamps_of(*scene, lights); }

extern "C" auto effect_sky_scene_read(const effect_sky_place* place, effect_sky_night* night) noexcept -> effect_sky_scene { return graphics::effects::scene_over(*place, night); }
