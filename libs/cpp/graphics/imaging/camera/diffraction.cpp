#include "diffraction.h"

#include <algorithm>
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
#include <vector>

#include "aperture.h"
#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"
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

struct Sampling {
    std::uint32_t pupil;
    std::uint32_t finer;
};

struct Rays {
    imaging_iris_boundary boundary;
    std::uint32_t blades;
    std::uint32_t directions;
    imaging_diffraction_view view;

    auto direction(std::uint32_t index) const -> std::uint32_t { return index * directions / view.rays; }

    auto size() const -> std::size_t { return std::size_t{view.profiles} * view.taps + view.rays; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SAMPLING]

auto sampled(const imaging_diffraction& diffraction, const scheduling_request& request) -> Sampling {
    constexpr float margin = 1.5F;
    constexpr float least = 256.0F;
    constexpr float samples_per_wave = 12.0F;
    constexpr float finest = 8.0F;
    const auto narrowest = imaging_diffraction_narrowest(diffraction);
    const auto turns = imaging_airy_zero * diffraction.iris.circumradius / (std::numbers::pi_v<float> * narrowest);
    const auto width = static_cast<float>(request.width) / diffraction.iris.squeeze;
    const auto height = static_cast<float>(request.height);
    const auto side = std::max(static_cast<float>(request.width), height);
    return {
        .pupil = static_cast<std::uint32_t>(std::clamp(std::ceil(margin * std::max(width, height) * turns), least, float{imaging_diffraction_pupil_limit})),
        .finer = static_cast<std::uint32_t>(std::clamp(
            std::ceil(0.5F * samples_per_wave * turns / std::min(diffraction.iris.squeeze, 1.0F)), 1.0F, std::clamp(std::floor(static_cast<float>(shading_grid_longest_side) / side), 1.0F, finest)))
    };
}

auto axis(const Sampling& sampling, std::uint32_t pixels, float squeeze) -> imaging_diffraction_axis {
    const auto finer = static_cast<float>(sampling.finer);
    return {.spacing = 1.0F / finer, .middle = finer * (static_cast<float>(std::midpoint(0U, pixels)) + 0.5F) - 0.5F, .squeeze = squeeze};
}

// --- [WAVES]

auto prepared_pupil(Plan& plan, const imaging_diffraction& diffraction, const Sampling& sampling, Resource picture) -> Resource {
    const auto content = plane(scheduling_format_rgba16_float, sampling.pupil, sampling.pupil);
    const auto drawn = [&](Plan& made, Resource shape) {
        return made.run({.function = "imaging_diffraction_pupil"}, as_role(imaging_diffraction_role_pupil, content), {.resources = {shape}, .records = {Record{diffraction}}});
    };
    return picture != Resource::none ? drawn(plan, picture) : plan.prepared(imaging_diffraction_role_pupil, content, [&](Plan& made) { return drawn(made, Resource::none); });
}

auto transformed(Plan& plan, const imaging_diffraction& diffraction, Resource waves, std::uint32_t summed, const imaging_diffraction_axis& along, const scheduling_resource& turned) -> Resource {
    return plan.run({.function = "imaging_diffraction_transform", .grid = {turned.extent[1], turned.extent[0], 1U}, .cut = scheduling_axis_flags_all, .weight = static_cast<float>(summed)},
        turned,
        {.resources = {waves}, .records = {Record{diffraction}, Record{along}}});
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

auto power_along(std::span<const packed_float4> edges, const packed_float2& way, float obstruction, float frequency) -> float {
    const auto sum = [&](float turned) {
        return std::ranges::fold_left(edges, packed_float2{}, [&](packed_float2 held, const packed_float4& edge) {
            const auto phase = turned * simd_dot(way, edge.zw);
            const auto half = 0.5F * turned * simd_dot(way, edge.xy);
            const auto light = (way.x * edge.y - way.y * edge.x) * (half == 0.0F ? 1.0F : std::sin(half) / half);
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
    const auto size = rays.size();
    std::vector<packed_float4> partial(room.size() < size ? size : 0UZ);
    const auto rows = partial.empty() ? room.first(size) : std::span{partial};
    const auto parts = imaging_iris_parts(boundary, imaging_airy_zero * boundary.iris.circumradius * reach / imaging_diffraction_narrowest(diffraction));
    const auto edges = std::views::indices(parts) | std::views::transform([&](std::uint32_t part) { return imaging_iris_edge(boundary, part, parts); }) | std::ranges::to<std::vector>();
    const auto step = reach / static_cast<float>(std::max(taps, 1U));
    const auto ring = diffraction.radius * diffraction.scale * (1.0F + diffraction.dispersion * (simd_make_float3(bands.x, bands.y, bands.z) / imaging_airy_wavelength - 1.0F));
    const auto frequency = imaging_airy_zero / ring * step;
    std::ranges::for_each(std::views::indices(rays.view.profiles), [&](std::uint32_t profile) {
        const auto angle = imaging_iris_facing(boundary, static_cast<std::int32_t>(rays.direction(profile)));
        const packed_float2 way{std::cos(angle), std::sin(angle)};
        const auto light = rows.subspan(std::size_t{profile} * taps, taps);
        std::ranges::transform(std::views::indices(taps), light.begin(), [&](std::uint32_t index) {
            const auto at = static_cast<float>(index) + 0.5F;
            const auto power = [&](float turned) { return power_along(edges, way, diffraction.iris.obstruction, turned * at); };
            const auto red = power(frequency.x);
            const auto energy = [&](float band) { return std::islessgreater(band, frequency.x) ? power(band) : red; };
            return packed_float4{red, energy(frequency.y), energy(frequency.z), step * at};
        });
        const auto whole = std::ranges::fold_left(light, packed_float4{}, std::plus{});
        const auto scale = simd_max(whole.xyz, simd_float3(std::numeric_limits<float>::min()));
        std::ranges::for_each(light, [scale](packed_float4& energy) { energy.xyz /= scale; });
    });
    const auto tails = rows.last(rays.view.rays);
    const auto sides = std::views::indices(rays.view.rays / (rays.directions / rays.blades)) | std::views::transform([&](std::uint32_t index) {
        const auto edge = imaging_iris_edge(boundary, rays.direction(index), rays.blades);
        return std::hypot(edge.x, edge.y);
    }) | std::ranges::to<std::vector>();
    std::ranges::transform(std::views::indices(rays.view.rays), tails.begin(), [&](std::uint32_t index) {
        const auto way = rays.direction(index);
        const auto blade = way % rays.blades;
        const auto facing = boundary.sector == 0.0F ? 2.0F * std::numbers::pi_v<float> * (static_cast<float>(blade) + 0.5F) / static_cast<float>(rays.blades)
                                                    : imaging_iris_facing(boundary, static_cast<std::int32_t>(blade));
        const auto angle = facing + (way < rays.blades ? 0.0F : std::numbers::pi_v<float>);
        return packed_float4{std::cos(angle) * diffraction.iris.squeeze, std::sin(angle), sides[index % sides.size()], static_cast<float>(index % rays.view.profiles)};
    });
    const auto whole = std::ranges::fold_left(tails, 0.0F, [](float held, const packed_float4& ray) static { return held + ray.z; });
    std::ranges::for_each(tails, [share, whole](packed_float4& ray) { ray.z = share * (ray.z / whole); });
    std::ranges::copy(std::span{partial}.first(std::min(room.size(), partial.size())), room.begin());
    return size;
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
            const auto sampling = sampled(diffraction, request);
            const auto pupil = drawn ? prepared_pupil(plan, diffraction, sampling, picture) : Resource::none;
            const auto waves = [&] {
                const auto columns = sampling.finer * request.width;
                const auto rows = sampling.finer * request.height;
                const auto across =
                    transformed(plan, diffraction, pupil, sampling.pupil, axis(sampling, request.width, diffraction.iris.squeeze), plane(scheduling_format_rgba32_float, sampling.pupil, columns));
                return transformed(plan, diffraction, across, sampling.pupil, axis(sampling, request.height, 1.0F), plane(scheduling_format_rgba16_float, columns, rows));
            };
            const auto shown = plan.picture(plan.wants(imaging_diffraction_role_picture) ? scheduling_format_any : scheduling_format_rgba32_float);
            const auto star = plan.run(
                {.function = "imaging_diffraction_star"}, as_role(imaging_diffraction_role_picture, shown), {.resources = {drawn ? waves() : Resource::none}, .records = {Record{diffraction}}});
            const auto longest = std::max(request.width, request.height);
            const auto rings = [longest](scheduling_format format) { return plane(format, (longest / 2U) + 1U, 1U); };
            const auto measured = [&] {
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

extern "C" auto imaging_diffraction_viewed(const imaging_diffraction* diffraction) noexcept -> imaging_diffraction_view { return rays_of(*diffraction).view; }

extern "C" auto imaging_diffraction_rows_write(const imaging_diffraction* diffraction, const imaging_diffraction_view* view, float reach, float share, packed_float4* rows, std::size_t count) noexcept
    -> std::size_t {
    const auto rays = rays_of(*diffraction, view->taps);
    const auto room = data::outcomes::borrowed(rows, count);
    return room.empty() ? rays.size() : rows_of(*diffraction, rays, reach, share, room);
}

SCHEDULING_PLAN(imaging_diffraction, imaging_diffraction, diffraction)

}
