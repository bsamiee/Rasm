#include "diffraction.h"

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
#include <numeric>
#include <ranges>
#include <span>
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

struct Edge {
    packed_float2 segment;
    packed_float2 middle;
};

struct Ray {
    float angle;
    float share;
    std::uint32_t edge;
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

auto opening_of(const imaging_diffraction& diffraction) -> imaging_iris_boundary {
    auto iris = diffraction.iris;
    iris.circumradius = imaging_iris_circumradius(iris.blades, iris.roundness);
    iris.squeeze = 1.0F;
    return imaging_iris_bounds(iris);
}

auto edges_of(const imaging_iris_boundary& boundary, std::uint32_t count) -> std::vector<Edge> {
    return std::views::indices(count) | std::views::transform([&](std::uint32_t index) {
        const auto from = imaging_iris_corner(boundary, index, count);
        const auto to = imaging_iris_corner(boundary, index + 1U, count);
        return Edge{.segment = {to.x - from.x, to.y - from.y}, .middle = {0.5F * (from.x + to.x), 0.5F * (from.y + to.y)}};
    }) | std::ranges::to<std::vector>();
}

auto rays_of(const imaging_iris_boundary& boundary) -> std::vector<Ray> {
    const bool round = boundary.sector == 0.0F;
    const auto count = round ? std::uint32_t{imaging_diffraction_ray_limit} : static_cast<std::uint32_t>(imaging_iris_blades(boundary.iris));
    const auto ways = round || (boundary.nearby == 0 && count % 2U == 0U) ? count : 2U * count;
    const auto most = std::min(ways, std::uint32_t{imaging_diffraction_ray_limit});
    const auto edges = edges_of(boundary, count);
    auto rays = std::views::indices(most) | std::views::transform([&](std::uint32_t index) {
        const auto way = index * ways / most;
        const auto edge = way % count;
        const auto facing = round ? 2.0F * std::numbers::pi_v<float> * (static_cast<float>(edge) + 0.5F) / static_cast<float>(count) : imaging_iris_facing(boundary, static_cast<std::int32_t>(edge));
        const auto& side = edges[edge].segment;
        return Ray{.angle = facing + (way < count ? 0.0F : std::numbers::pi_v<float>), .share = std::hypot(side.x, side.y), .edge = boundary.nearby > 0 ? edge : 0U};
    }) | std::ranges::to<std::vector>();
    const auto whole = std::ranges::fold_left(rays, 0.0F, [](float held, const Ray& ray) static { return held + ray.share; });
    std::ranges::for_each(rays, [whole](Ray& ray) { ray.share /= whole; });
    return rays;
}

auto profiled(const std::vector<Ray>& rays) -> std::vector<std::uint32_t> {
    auto edges = rays | std::views::transform(&Ray::edge) | std::ranges::to<std::vector>();
    std::ranges::sort(edges);
    const auto repeated = std::ranges::unique(edges);
    edges.erase(repeated.begin(), repeated.end());
    return edges;
}

auto power_along(const std::vector<Edge>& edges, const packed_float2& way, float obstruction, float frequency) -> float {
    const auto sum = [&](float turned) {
        return std::ranges::fold_left(edges, packed_float2{}, [&](packed_float2 held, const Edge& edge) {
            const auto phase = turned * (way.x * edge.middle.x + way.y * edge.middle.y);
            const auto half = 0.5F * turned * (way.x * edge.segment.x + way.y * edge.segment.y);
            const auto light = (way.x * edge.segment.y - way.y * edge.segment.x) * (half == 0.0F ? 1.0F : std::sin(half) / half);
            return packed_float2{held.x + light * std::cos(phase), held.y - light * std::sin(phase)};
        });
    };
    const auto open = sum(frequency);
    const auto hidden = obstruction > 0.0F ? sum(obstruction * frequency) : packed_float2{};
    const auto real = (open.x - obstruction * hidden.x) / frequency;
    const auto imaginary = (open.y - obstruction * hidden.y) / frequency;
    return real * real + imaginary * imaginary;
}

auto profile_along(const imaging_diffraction& diffraction, const std::vector<Edge>& edges, float angle, float step, std::uint32_t taps) -> std::vector<packed_float4> {
    constexpr packed_float3 daylight{.x = 0.65628F, .y = 0.54607F, .z = 0.48613F};
    const auto& bands = diffraction.bands.x > 0.0F ? diffraction.bands : daylight;
    const packed_float2 way{std::cos(angle), std::sin(angle)};
    const auto landed = [&](float length) {
        const auto ring = diffraction.radius * diffraction.scale * (1.0F + diffraction.dispersion * (length / imaging_airy_wavelength - 1.0F));
        auto light = std::views::indices(taps) | std::views::transform([&](std::uint32_t index) {
            return power_along(edges, way, diffraction.iris.obstruction, imaging_airy_zero / ring * step * (static_cast<float>(index) + 0.5F));
        }) | std::ranges::to<std::vector>();
        const auto whole = std::max(std::ranges::fold_left(light, 0.0F, std::plus{}), std::numeric_limits<float>::min());
        std::ranges::for_each(light, [whole](float& energy) { energy /= whole; });
        return light;
    };
    const std::array colors{landed(bands.x), landed(bands.y), landed(bands.z)};
    return std::views::indices(taps)
           | std::views::transform([&](std::uint32_t index) { return packed_float4{colors[0][index], colors[1][index], colors[2][index], step * (static_cast<float>(index) + 0.5F)}; })
           | std::ranges::to<std::vector>();
}

auto rows_of(const imaging_diffraction& diffraction, float reach, std::uint32_t taps, float share) -> std::vector<packed_float4> {
    const auto boundary = opening_of(diffraction);
    const auto rays = rays_of(boundary);
    const auto profiles = profiled(rays);
    const auto edges = edges_of(boundary, imaging_iris_parts(boundary, imaging_airy_zero * boundary.iris.circumradius * reach / imaging_diffraction_narrowest(diffraction)));
    const auto step = reach / static_cast<float>(std::max(taps, 1U));
    auto rows = profiles
                | std::views::transform([&](std::uint32_t edge) { return profile_along(diffraction, edges, imaging_iris_facing(boundary, static_cast<std::int32_t>(edge)), step, taps); })
                | std::views::join
                | std::ranges::to<std::vector>();
    std::ranges::transform(rays, std::back_inserter(rows), [&](const Ray& ray) {
        const auto profile = std::ranges::distance(profiles.begin(), std::ranges::lower_bound(profiles, ray.edge));
        return packed_float4{std::cos(ray.angle) * diffraction.iris.squeeze, std::sin(ray.angle), share * ray.share, static_cast<float>(profile)};
    });
    return rows;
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
            std::ranges::for_each(std::views::repeat(star, plan.wants(imaging_diffraction_role_reach) ? 1 : 0), [&](Resource light) {
                const auto brightest = plan.run({.function = "imaging_diffraction_rings", .weight = static_cast<float>(longest)}, rings(scheduling_format_r32_float), {.resources = {light}});
                plan.output({.function = "imaging_diffraction_reach", .weight = static_cast<float>(longest)},
                    as_role(imaging_diffraction_role_reach, rings(scheduling_format_any)),
                    {.resources = {brightest}});
            });
            return plan;
        });
}

}

extern "C" auto imaging_diffraction_viewed(const imaging_diffraction* diffraction) noexcept -> imaging_diffraction_view {
    const auto rays = rays_of(opening_of(*diffraction));
    return {.rays = static_cast<std::uint32_t>(rays.size()), .profiles = static_cast<std::uint32_t>(profiled(rays).size()), .taps = 0U, .threshold = 0.0F};
}

extern "C" auto imaging_diffraction_rows_write(const imaging_diffraction* diffraction, const imaging_diffraction_view* view, float reach, float share, packed_float4* rows, std::size_t count) noexcept
    -> std::size_t {
    const auto written = rows_of(*diffraction, reach, view->taps, share);
    const auto room = data::outcomes::borrowed(rows, count);
    std::ranges::copy(std::span{written}.first(std::min(room.size(), written.size())), room.begin());
    return written.size();
}

extern "C" auto imaging_diffraction_plan(const imaging_diffraction* diffraction, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*diffraction, *request); }, storage, size, refusal);
}

}
