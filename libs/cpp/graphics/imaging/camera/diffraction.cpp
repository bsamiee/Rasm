#include "diffraction.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/vectors.hxx"

#include "aperture.h"
#include "lens.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::sized;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Rays {
    imaging_iris_boundary boundary;
    std::uint32_t blades;
    std::uint32_t directions;
    imaging_diffraction_view view;

    auto direction(std::uint32_t index) const -> std::uint32_t { return index * directions / view.rays; }

    auto size() const -> std::size_t { return std::size_t{view.profiles} * view.taps + view.rays; }
};

struct Edge_projection {
    float cross;
    float span;
    float middle;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WAVES]

auto waves(Plan& plan, const imaging_diffraction& diffraction, const scheduling_request& request, Resource picture) -> Resource {
    constexpr float margin = 1.5F;
    constexpr float least = 256.0F;
    constexpr float samples_per_wave = 12.0F;
    constexpr float finest = 8.0F;
    const auto narrowest = imaging_diffraction_narrowest(diffraction);
    const auto turns = imaging_airy_zero * diffraction.iris.circumradius / (std::numbers::pi_v<float> * narrowest);
    const auto width = static_cast<float>(request.width) / diffraction.iris.squeeze;
    const auto height = static_cast<float>(request.height);
    const auto side = std::max(static_cast<float>(request.width), height);
    const auto pupil = static_cast<std::uint32_t>(std::clamp(std::ceil(margin * std::max(width, height) * turns), least, float{imaging_diffraction_pupil_limit}));
    const auto finer = std::clamp(
        std::ceil(0.5F * samples_per_wave * turns / std::min(diffraction.iris.squeeze, 1.0F)), 1.0F, std::clamp(std::floor(static_cast<float>(shading_grid_longest_side) / side), 1.0F, finest));
    const auto content = plane(scheduling_format_rgba16_float, pupil, pupil);
    const auto drawn = [&](Plan& made) {
        return made.run({.function = "imaging_diffraction_pupil"}, as_role(imaging_diffraction_role_pupil, content), {.resources = {picture}, .records = {Record{diffraction}}});
    };
    const auto opening = picture != Resource::none ? drawn(plan) : plan.prepared(imaging_diffraction_role_pupil, content, drawn);
    const auto transform = [&](Resource source, scheduling_format format, std::uint32_t columns, std::uint32_t pixels, float squeeze) {
        const auto rows = static_cast<std::uint32_t>(finer) * pixels;
        const imaging_diffraction_axis axis{.spacing = 1.0F / finer, .middle = finer * (static_cast<float>(std::midpoint(0U, pixels)) + 0.5F) - 0.5F, .squeeze = squeeze};
        return plan.run({.function = "imaging_diffraction_transform", .grid = {rows, columns, 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(pupil)},
            plane(format, columns, rows),
            {.resources = {source}, .records = {Record{diffraction}, Record{axis}}});
    };
    const auto across = transform(opening, scheduling_format_rgba32_float, pupil, request.width, diffraction.iris.squeeze);
    return transform(across, scheduling_format_rgba16_float, static_cast<std::uint32_t>(finer) * request.width, request.height, 1.0F);
}

// --- [ROWS]

auto rays_of(const imaging_diffraction& diffraction, std::uint32_t taps = 0U) -> Rays {
    auto iris = diffraction.iris;
    iris.circumradius = imaging_iris_circumradius(iris.blades, iris.roundness);
    iris.squeeze = 1.0F;
    const auto boundary = imaging_iris_bounds(iris);
    const bool round = boundary.sector == 0.0F;
    const auto blades = round ? std::uint32_t{imaging_diffraction_ray_limit} : static_cast<std::uint32_t>(imaging_iris_blades(boundary.iris));
    const auto directions = round || (boundary.nearby == 0 && blades % 2U == 0U) ? blades : 2U * blades;
    const auto rays = std::min(directions, std::uint32_t{imaging_diffraction_ray_limit});
    return {.boundary = boundary, .blades = blades, .directions = directions, .view = {.rays = rays, .profiles = boundary.nearby > 0 ? rays / 2U : 1U, .taps = taps}};
}

auto power_along(std::span<const Edge_projection> edges, float obstruction, float frequency) -> float {
    const auto sum = [&](float turned) {
        return std::ranges::fold_left(edges, packed_float2{}, [&](packed_float2 held, const Edge_projection& edge) {
            const auto phase = turned * edge.middle;
            const auto half = turned * edge.span;
            const auto light = edge.cross * (half == 0.0F ? 1.0F : std::sin(half) / half);
            return held + light * packed_float2{std::cos(phase), -std::sin(phase)};
        });
    };
    const auto hidden = obstruction > 0.0F ? sum(obstruction * frequency) : packed_float2{};
    return simd_length_squared((sum(frequency) - obstruction * hidden) / frequency);
}

auto rows_of(const imaging_diffraction& diffraction, const Rays& rays, float reach, float share, std::span<packed_float4> room) -> std::size_t {
    constexpr packed_float3 daylight{.x = 0.65628F, .y = 0.54607F, .z = 0.48613F};
    const auto& bands = diffraction.bands.x > 0.0F ? diffraction.bands : daylight;
    const auto& boundary = rays.boundary;
    const auto taps = rays.view.taps;
    const auto write = [&](std::size_t offset, std::uint32_t count, const auto& sample, const auto& normalize) {
        const auto rows = room.subspan(offset, std::min<std::size_t>(room.size() - offset, count));
        const auto written = static_cast<std::uint32_t>(rows.size());
        std::ranges::transform(std::views::indices(written), rows.begin(), sample);
        const auto rest = std::views::iota(written, count) | std::views::transform(sample);
        const auto whole = std::ranges::fold_left(rest, std::ranges::fold_left(rows, packed_float4{}, std::plus{}), std::plus{});
        std::ranges::for_each(rows, normalize(whole));
    };
    const auto parts = imaging_iris_parts(boundary, imaging_airy_zero * boundary.iris.circumradius * reach / imaging_diffraction_narrowest(diffraction));
    std::array<packed_float2, std::size_t{imaging_iris_most_blades} + 1UZ> corner_storage{};
    const auto corners = std::span{corner_storage}.first(parts + 1U);
    std::ranges::transform(std::views::indices(parts + 1U), corners.begin(), [&](std::uint32_t at) { return imaging_iris_corner(boundary, at, parts); });
    const auto step = reach / static_cast<float>(std::max(taps, 1U));
    const auto ring = diffraction.radius * diffraction.scale * (1.0F + diffraction.dispersion * (shading::unpacked(bands) / imaging_airy_wavelength - 1.0F));
    const auto frequency = imaging_airy_zero / ring * step;
    std::array<Edge_projection, std::size_t{imaging_iris_most_blades}> projected_storage{};
    const auto projected = std::span{projected_storage}.first(parts);
    const auto visible = [&](std::uint32_t profile) { return taps != 0U && std::size_t{profile} * taps < room.size(); };
    std::ranges::for_each(std::views::indices(rays.view.profiles) | std::views::take_while(visible), [&](std::uint32_t profile) {
        const auto angle = imaging_iris_facing(boundary, static_cast<std::int32_t>(rays.direction(profile)));
        const packed_float2 way{std::cos(angle), std::sin(angle)};
        std::ranges::transform(std::views::indices(parts), projected.begin(), [&](std::uint32_t part) {
            const auto span = corners[part + 1U] - corners[part];
            return Edge_projection{.cross = way.x * span.y - way.y * span.x, .span = 0.5F * simd_dot(way, span), .middle = 0.5F * simd_dot(way, corners[part] + corners[part + 1U])};
        });
        const auto energy = [&](std::uint32_t index) {
            const auto at = static_cast<float>(index) + 0.5F;
            const auto power = [&](float turned) { return power_along(projected, diffraction.iris.obstruction, turned * at); };
            const auto red = power(frequency.x);
            const auto green = std::islessgreater(frequency.y, frequency.x) ? power(frequency.y) : red;
            const auto blue = !std::islessgreater(frequency.z, frequency.x) ? red : !std::islessgreater(frequency.z, frequency.y) ? green : power(frequency.z);
            return packed_float4{red, green, blue, step * at};
        };
        write(std::size_t{profile} * taps, taps, energy, [](packed_float4 whole) static {
            const auto scale = simd_max(whole.xyz, simd_float3(std::numeric_limits<float>::min()));
            return [scale](packed_float4& row) { row.xyz /= scale; };
        });
    });
    const auto side_length = [&](std::uint32_t blade) {
        const auto each = std::size_t{parts} / rays.blades;
        const auto span = rays.blades <= imaging_iris_most_blades ? corners[(blade + 1U) * each] - corners[blade * each] : imaging_iris_edge(boundary, blade, rays.blades).xy;
        return std::hypot(span.x, span.y);
    };
    const auto direction = [&](std::uint32_t index) {
        const auto way = rays.direction(index);
        const auto blade = way % rays.blades;
        const auto facing = boundary.sector == 0.0F ? 2.0F * std::numbers::pi_v<float> * (static_cast<float>(blade) + 0.5F) / static_cast<float>(rays.blades)
                                                    : imaging_iris_facing(boundary, static_cast<std::int32_t>(blade));
        const auto angle = facing + (way < rays.blades ? 0.0F : std::numbers::pi_v<float>);
        return packed_float4{std::cos(angle) * diffraction.iris.squeeze, std::sin(angle), boundary.nearby > 0 ? side_length(blade) : 1.0F, static_cast<float>(index % rays.view.profiles)};
    };
    write(std::min(room.size(), rays.size() - rays.view.rays), rays.view.rays, direction, [share](packed_float4 whole) {
        return [share, whole](packed_float4& ray) { ray.z = share * (ray.z / whole.z); };
    });
    return rays.size();
}

// --- [PLANS]

auto planned(imaging_diffraction diffraction, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    diffraction.iris.circumradius = imaging_iris_circumradius(diffraction.iris.blades, diffraction.iris.roundness);
    const auto& bands = diffraction.bands;
    auto beside = diffraction.glass;
    beside.vanes = 0U;
    return every(sized(request),
        within("radius", diffraction.radius, least_normal, greatest_finite),
        within("scale", diffraction.scale, least_normal, greatest_finite),
        within("dispersion", diffraction.dispersion, 0.0, 1.0),
        within("bands", std::min({bands.x, bands.y, bands.z}), std::max({bands.x, bands.y, bands.z}) > 0.0F ? least_normal : 0.0, greatest_finite),
        within("iris.squeeze", diffraction.iris.squeeze, least_normal, greatest_finite))
        .transform([&] {
            Plan plan{request, imaging_diffraction_role_picture};
            const auto picture = plan.supplied(imaging_diffraction_role_aperture, plane(scheduling_format_any, 0U, 0U));
            const bool drawn = picture != Resource::none || plan.holds(imaging_diffraction_role_pupil) || plan.wants(imaging_diffraction_role_pupil) || !imaging_lens_glass_bare(beside);
            const auto shown = plan.picture(plan.wants(imaging_diffraction_role_picture) ? scheduling_format_any : scheduling_format_rgba32_float);
            const auto star = plan.run({.function = "imaging_diffraction_star"},
                as_role(imaging_diffraction_role_picture, shown),
                {.resources = {drawn ? waves(plan, diffraction, request, picture) : Resource::none}, .records = {Record{diffraction}}});
            const auto measured = [&] {
                const auto longest = std::max(request.width, request.height);
                const auto rings = [longest](scheduling_format format) { return plane(format, (longest / 2U) + 1U, 1U); };
                const auto brightest = plan.run({.function = "imaging_diffraction_rings", .weight = static_cast<float>(longest)}, rings(scheduling_format_r32_float), {.resources = {star}});
                plan.output({.function = "imaging_diffraction_reach", .weight = static_cast<float>(longest)},
                    as_role(imaging_diffraction_role_reach, rings(scheduling_format_any)),
                    {.resources = {brightest}});
                return std::move(plan);
            };
            return plan.wants(imaging_diffraction_role_reach) ? measured() : std::move(plan);
        });
}

}

// --- [INTERFACE]

extern "C" auto imaging_diffraction_viewed(const imaging_diffraction* diffraction) noexcept -> imaging_diffraction_view { return rays_of(*diffraction).view; }

extern "C" auto imaging_diffraction_rows_write(
    const imaging_diffraction* diffraction, const imaging_diffraction_view* view, float reach, float share, packed_float4* rows __attribute__((noescape)), std::size_t count) noexcept -> std::size_t {
    const auto rays = rays_of(*diffraction, view->taps);
    const auto room = data::outcomes::borrowed(rows, count);
    return room.empty() ? rays.size() : rows_of(*diffraction, rays, reach, share, room);
}

SCHEDULING_PLAN(imaging_diffraction, imaging_diffraction, diffraction)

}
