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
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "air.h"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"

namespace graphics::effects {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto infinite = std::numeric_limits<double>::infinity();
constexpr auto greatest_half = 65504.0F;
constexpr auto depth_table = plane(scheduling_format_rgba32_float, 256U, 96U);
constexpr auto scattering_table = plane(scheduling_format_rgba32_float, 48U, 32U);
constexpr auto light_table = plane(scheduling_format_rgba32_float, 384U, 160U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WAVELENGTHS]

auto each_wavelength(auto value, const auto&... rows) -> packed_float4 { return {value(rows.x...), value(rows.y...), value(rows.z...), value(rows.w...)}; }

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
        .limb = body.limb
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
    auto sources = bodies(scene) | std::views::transform([&](const effect_sky_body& body) {
        auto source = source_of(body);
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
    const auto& lens = scene.view.camera.lens;
    const bool whole = scene.part.z <= 0.0F || scene.part.w <= 0.0F;
    const packed_float2 size{whole ? static_cast<float>(lens.width) : scene.part.z, whole ? static_cast<float>(lens.height) : scene.part.w};
    effect_sky_lens placed{
        .view = scene.view,
        .corner = {whole ? 0.0F : scene.part.x, whole ? 0.0F : scene.part.y},
        .pitch = {size.x / static_cast<float>(request.width), size.y / static_cast<float>(request.height)},
        .encoding = scene.encoding,
        .most = scene.most,
        .discs = scene.discs
    };
    placed.view.camera.view_to_world.rows[3] = {0.0F, eye(scene).y, 0.0F, 1.0F};
    return placed;
}

// --- [REFUSALS]

auto summed(const packed_float3& light) -> double { return double{light.x} + double{light.y} + double{light.z}; }

auto drawable(const effect_sky_matter& matter, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return within("air.matter.extinction", double{matter.extinction}, 0.0, unbounded, row)
        .and_then([&] { return within("air.matter.thickness", double{matter.thickness}, 0.1, infinite, row); })
        .and_then([&] { return within("air.matter.height", double{matter.height}, -unbounded, matter.profile == effect_sky_profile_layer ? unbounded : infinite, row); });
}

auto drawable(const effect_sky_body& body, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return within("bodies.direction", double{std::hypot(body.direction.x, body.direction.y, body.direction.z)}, double{std::numeric_limits<float>::min()}, unbounded, row)
        .and_then([&] { return within("bodies.angular_radius", double{body.angular_radius}, 0.0, 0.8, row); })
        .and_then([&] { return within("bodies.light", summed(body.light), 0.0, unbounded, row); });
}

auto drawable(const effect_sky_town& town, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return within("towns.radius", double{town.radius}, 1.0, infinite, row).and_then([&] { return within("towns.light", summed(town.light), 0.0, unbounded, row); });
}

auto each_drawable(const auto& rows) -> std::expected<void, scheduling_refusal> {
    return data::outcomes::each(std::views::zip(std::views::iota(1U), rows), [](const auto& numbered) static { return drawable(std::get<1>(numbered), std::get<0>(numbered)); });
}

auto drawable(const effect_sky_scene& scene) -> std::expected<void, scheduling_refusal> {
    const auto& lens = scene.view.camera.lens;
    return within("air.count", scene.air.count, 0.0, effect_sky_most_matter)
        .and_then([&] { return within("count", scene.count, 0.0, effect_sky_most_bodies); })
        .and_then([&] { return within("town_count", scene.town_count, 0.0, effect_sky_most_towns); })
        .and_then([&] { return within("samples", scene.samples, 1.0, effect_sky_most_samples); })
        .and_then([&] { return within("air.elevation", double{scene.air.elevation}, 1.0 - double{scene.air.radius}, unbounded); })
        .and_then([&] { return within("air.top", double{scene.air.top}, double{scene.air.elevation} + 1.0, unbounded); })
        .and_then([&] { return within("exposure", double{scene.exposure}, 0.0, unbounded); })
        .and_then([&] { return within("most", double{scene.most}, double{std::numeric_limits<float>::min()}, infinite); })
        .and_then([&] { return within("view.camera.lens.width", lens.width, 1.0, unbounded); })
        .and_then([&] { return within("view.camera.lens.height", lens.height, 1.0, unbounded); })
        .and_then([&] { return within("view.camera.view_to_world", double{eye(scene).y}, -unbounded, unbounded); })
        .and_then([&] { return each_drawable(kinds(scene.air)); })
        .and_then([&] { return each_drawable(bodies(scene)); })
        .and_then([&] { return each_drawable(towns(scene)); });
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
    return plan.prepared(effect_sky_role_light, light_table, [&](Plan& made) {
        return made.run({.function = "effect_sky_light", .weight = static_cast<float>(sight.samples * std::max(sight.count, 1U))},
            as_role(effect_sky_role_light, light_table),
            {.resources = {depths_of(made, medium), scattering_of(made, medium)}, .records = {Record{medium}, Record{sight}}});
    });
}

// --- [PASSES]

auto planned(const effect_sky_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene).transform([&] {
        Plan plan{request, effect_sky_role_picture};
        const auto medium = medium_of(scene.air);
        const auto sight = sight_of(scene, medium);
        const Record matter{medium};
        const Record seen{sight};
        const auto picture = [&](scheduling_format format) { return plane(format, request.width, request.height); };
        const auto supplied = [&](effect_sky_role role) { return plan.supplied(role, picture(scheduling_format_any)); };
        const auto standing = supplied(effect_sky_role_scene);
        const auto depth = supplied(effect_sky_role_depth);
        const auto cover = supplied(effect_sky_role_cover);
        const auto depths = depths_of(plan, medium);
        const auto clear = light_of(plan, medium, sight);
        const auto behind = [&](const effect_sky_lens& lens) { return Reads{.resources = {depths, cover, clear}, .records = {matter, seen, Record{lens}}}; };
        const auto whole = [&](const char* function, std::uint32_t steps = 1U) {
            return scheduling_pass{.function = function, .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(steps)};
        };

        const auto finished = lens_of(scene, request);
        const bool read = plan.wants(effect_sky_role_sky);
        auto layer = finished;
        layer.encoding = {};
        layer.most = read ? scene.most : std::min(scene.most, greatest_half);
        const auto sky = plan.run(whole("effect_sky"), as_role(effect_sky_role_sky, picture(read ? scheduling_format_any : scheduling_format_rgba16_float)), behind(layer));

        const bool airy = standing != Resource::none && depth != Resource::none && plan.wants(effect_sky_role_picture);
        const auto output = [&](effect_sky_role role, scheduling_format format, bool joins) { return joins || plan.wants(role) ? as_role(role, picture(format)) : scheduling_resource{}; };
        const auto air = plan.run(whole("effect_air", scene.samples * std::max(scene.count, 1U)),
            std::array{
                output(effect_sky_role_air, scheduling_format_rgba16_float, airy),
                output(effect_sky_role_transmission, scheduling_format_rgba16_float, airy),
                output(effect_sky_role_distances, scheduling_format_rg32_float, false),
                output(effect_sky_role_sunlight, scheduling_format_rgba16_float, false)
            },
            {.resources = {depth, depths, scattering_of(plan, medium)}, .records = {matter, seen, Record{layer}}});

        const auto finish = [&](const char* function, const Reads& reads) {
            plan.update(whole(function), plan.result(effect_sky_role_picture, picture(scheduling_format_any)), reads, scheduling_access_written);
        };
        standing != Resource::none ? finish("effect_sky_joined", {.resources = {standing, depth, sky, air[0], air[1]}, .records = {Record{finished}}}) : finish("effect_sky", behind(finished));
        return plan;
    });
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

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_sky_plan(const effect_sky_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*scene, *request); }, storage, size, refusal);
}

extern "C" auto effect_sky_lights_read(const effect_sky_scene* scene, metal_light* lights) noexcept -> std::uint32_t {
    const auto lit = graphics::effects::drawable(*scene).transform([&] {
        const auto medium = graphics::effects::medium_of(scene->air);
        std::ranges::transform(graphics::effects::bodies(*scene), lights, [&](const effect_sky_body& body) {
            return graphics::effects::lamp_of(medium, body, double{graphics::effects::altitude_of(*scene)}, scene->exposure);
        });
        return scene->count;
    });
    return lit.value_or(0U);
}
