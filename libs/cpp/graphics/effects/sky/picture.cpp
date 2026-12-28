#include "picture.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <tuple>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/spectra.h"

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
constexpr auto depth_table = plane(scheduling_format_rgba32_float, 256U, 96U);
constexpr auto scattering_table = plane(scheduling_format_rgba32_float, 48U, 32U);
constexpr auto light_table = plane(scheduling_format_rgba32_float, 192U, 160U);

// --- [TYPES] ---------------------------------------------------------------------------

struct Lanes {
    std::array<float, 4> values{};

    auto packed() const -> packed_float4 { return {values[0], values[1], values[2], values[3]}; }

    auto times(const Lanes& other) const -> Lanes {
        Lanes product{};
        std::ranges::transform(values, other.values, product.values.begin(), std::multiplies{});
        return product;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WAVELENGTHS]

auto lanes(const packed_float4& row) -> Lanes { return {{row.x, row.y, row.z, row.w}}; }

auto shares_of(const packed_float3& color) -> Lanes {
    const auto [red, green, blue] = std::array{lanes(daylit_air.shares[0]), lanes(daylit_air.shares[1]), lanes(daylit_air.shares[2])};
    Lanes shares{};
    std::ranges::transform(std::views::zip(red.values, green.values, blue.values), shares.values.begin(), [&](const auto& row) {
        const auto& [first, second, third] = row;
        return std::max(first * color.x + second * color.y + third * color.z, 0.0F);
    });
    return shares;
}

auto light_of(const packed_float3& light) -> Lanes {
    const auto& white = daylit_air.illuminance;
    return lanes(daylit_air.irradiance).times(shares_of({light.x / white.x, light.y / white.y, light.z / white.z}));
}

auto lost_by(const effect_sky_matter& matter) -> Lanes {
    constexpr auto reference = 0.55F;
    const auto stated = lanes(matter.spectrum);
    const bool follows = std::ranges::all_of(stated.values, [](float share) static { return share == 0.0F; });
    Lanes lost{};
    std::ranges::transform(stated.values, lanes(daylit_air.wavelengths).values, lost.values.begin(), [&](float share, float wavelength) {
        return matter.extinction * (follows ? std::pow(wavelength / reference, -matter.power) : share);
    });
    return lost;
}

// --- [COEFFICIENTS]

auto coefficients_of(const effect_sky_matter& matter) -> effect_sky_coefficients {
    const auto lost = lost_by(matter);
    return {
        .scattering = lost.times(shares_of(matter.color)).packed(),
        .extinction = lost.packed(),
        .height = matter.height,
        .thickness = matter.thickness,
        .profile = matter.profile,
        .phase = matter.phase
    };
}

auto kinds(const effect_sky_air& air) -> std::span<const effect_sky_matter> { return std::span{air.matter}.first(air.count); }

auto bodies(const effect_sky_scene& scene) -> std::span<const effect_sky_body> { return std::span{scene.bodies}.first(scene.count); }

auto medium_of(const effect_sky_air& air) -> effect_sky_medium {
    effect_sky_medium medium{
        .count = air.count,
        .ground = shares_of(air.ground).packed(),
        .glow = light_of(air.glow).packed(),
        .radius = air.radius,
        .top = air.top,
        .finest = std::ranges::fold_left(kinds(air) | std::views::transform(&effect_sky_matter::thickness), air.top, [](float held, float next) static { return std::min(held, next); })
    };
    std::ranges::transform(kinds(air), std::begin(medium.matter), coefficients_of);
    return medium;
}

auto source_of(const effect_sky_body& body) -> effect_sky_source {
    const auto length = std::hypot(body.direction.x, body.direction.y, body.direction.z);
    return {
        .direction = {body.direction.x / length, body.direction.y / length, body.direction.z / length},
        .angular_radius = body.angular_radius,
        .irradiance = lanes(daylit_air.irradiance).times(shares_of(body.light)).packed(),
        .limb = body.limb
    };
}

auto sight_of(const effect_sky_scene& scene) -> effect_sky_sight {
    effect_sky_sight sight{.count = scene.count, .samples = scene.samples, .altitude = scene.altitude, .exposure = scene.exposure};
    std::ranges::transform(bodies(scene), std::begin(sight.bodies), source_of);
    return sight;
}

auto seen_alone(const effect_sky_sight& sight, std::uint32_t index) -> effect_sky_sight {
    auto body = std::span{sight.bodies}[index];
    body.direction = {0.0F, body.direction.y, std::sqrt(std::max(1.0F - body.direction.y * body.direction.y, 0.0F))};
    body.limb = 0.0F;
    return {.bodies = {body}, .count = 1U, .samples = sight.samples, .altitude = sight.altitude, .exposure = 1.0F};
}

auto without_glow(effect_sky_medium medium) -> effect_sky_medium {
    medium.glow = {};
    return medium;
}

auto without_ground(const effect_sky_medium& medium) -> effect_sky_medium {
    auto bare = without_glow(medium);
    bare.ground = {};
    return bare;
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
        .most = scene.most
    };
    std::span{placed.view.camera.view_to_world.rows}[3] = {0.0F, scene.altitude, 0.0F, 1.0F};
    return placed;
}

// --- [REFUSALS]

auto drawable(const effect_sky_matter& matter, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return within("air.matter.extinction", matter.extinction, 0.0, unbounded, row).and_then([&] {
        return within("air.matter.thickness", matter.thickness, 0.1, std::numeric_limits<double>::infinity(), row);
    });
}

auto drawable(const effect_sky_body& body, std::uint32_t row) -> std::expected<void, scheduling_refusal> {
    return within("bodies.direction", std::hypot(body.direction.x, body.direction.y, body.direction.z), std::numeric_limits<float>::min(), unbounded, row).and_then([&] {
        return within("bodies.angular_radius", body.angular_radius, 0.0, 0.8, row);
    });
}

auto each_drawable(const auto& rows) -> std::expected<void, scheduling_refusal> {
    return std::ranges::fold_left(std::views::zip(std::views::iota(1U), rows), std::expected<void, scheduling_refusal>{}, [](const auto& held, const auto& numbered) static {
        return held.and_then([&] { return drawable(std::get<1>(numbered), std::get<0>(numbered)); });
    });
}

auto drawable(const effect_sky_scene& scene) -> std::expected<void, scheduling_refusal> {
    return within("air.count", scene.air.count, 0.0, effect_sky_most_matter)
        .and_then([&] { return within("count", scene.count, 0.0, effect_sky_most_bodies); })
        .and_then([&] { return within("samples", scene.samples, 1.0, effect_sky_most_samples); })
        .and_then([&] { return within("air.radius", scene.air.radius, 1.0, unbounded); })
        .and_then([&] { return within("air.top", scene.air.top, 1.0, unbounded); })
        .and_then([&] { return within("altitude", scene.altitude, 0.0, unbounded); })
        .and_then([&] { return each_drawable(kinds(scene.air)); })
        .and_then([&] { return each_drawable(bodies(scene)); });
}

// --- [TABLES]

auto depths_of(Plan& plan, const effect_sky_medium& medium) -> Resource {
    return plan.prepared(effect_sky_role_air_depth, depth_table, [&](Plan& made) {
        return made.run({.function = "effect_air_depth"}, as_role(effect_sky_role_air_depth, depth_table), {.records = {Record{without_ground(medium)}}});
    });
}

auto scattering_of(Plan& plan, const effect_sky_medium& medium) -> Resource {
    return plan.prepared(effect_sky_role_air_scattering, scattering_table, [&](Plan& made) {
        return made.run(
            {.function = "effect_air_scattering"}, as_role(effect_sky_role_air_scattering, scattering_table), {.resources = {depths_of(made, medium)}, .records = {Record{without_glow(medium)}}});
    });
}

auto light_of_sky(Plan& plan, const effect_sky_medium& medium, const effect_sky_sight& sight, std::uint32_t body) -> Resource {
    const auto role = effect_sky_role_light + body;
    return plan.prepared(role, light_table, [&](Plan& made) {
        return made.run({.function = "effect_sky_light", .weight = static_cast<float>(sight.samples)},
            as_role(role, light_table),
            {.resources = {depths_of(made, medium), scattering_of(made, medium)}, .records = {Record{body == 0U ? medium : without_glow(medium)}, Record{seen_alone(sight, body)}}});
    });
}

// --- [PASSES]

auto planned(const effect_sky_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene).transform([&] {
        Plan plan{request, effect_sky_role_picture};
        const auto medium = medium_of(scene.air);
        const auto sight = sight_of(scene);
        const Record matter{medium};
        const Record seen{sight};
        const Record lens{lens_of(scene, request)};
        const auto light = plane(scheduling_format_rgba16_float, request.width, request.height);
        const auto supplied = [&](effect_sky_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
        const auto depths = depths_of(plan, medium);
        std::vector behind{depths, supplied(effect_sky_role_cover)};
        behind.append_range(std::views::indices(std::max(scene.count, 1U)) | std::views::transform([&](std::uint32_t body) { return light_of_sky(plan, medium, sight, body); }));
        const auto sky = plan.run({.function = "effect_sky"}, as_role(effect_sky_role_sky, light), {.resources = behind, .records = {matter, seen, lens}});
        const auto depth = supplied(effect_sky_role_depth);
        const auto air = plan.run({.function = "effect_air", .weight = static_cast<float>(scene.samples)},
            std::array{as_role(effect_sky_role_air, light), as_role(effect_sky_role_transmission, light), as_role(effect_sky_role_sunlight, light)},
            {.resources = {depth, depths, scattering_of(plan, medium)}, .records = {matter, seen, lens}});
        plan.run({.function = "effect_sky_joined"},
            as_role(effect_sky_role_picture, plane(scheduling_format_any, request.width, request.height)),
            {.resources = {supplied(effect_sky_role_scene), depth, sky, air[0], air[1]}, .records = {lens}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_sky_plan(const effect_sky_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*scene, *request); }, storage, size, refusal);
}
