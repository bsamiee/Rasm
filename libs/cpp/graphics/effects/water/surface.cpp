#include "surface.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/parameters/vectors.h"
#include "graphics/effects/seen_scene.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/sources.h"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::every;
using scheduling::everywhere;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFUSALS]

auto drawable(const effect_water_scene& scene, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& ripples = scene.ripples;
    const auto least = scheduling::includes(request.held, effect_water_role_ripples) ? scheduling::least_normal : 0.0;
    const auto foam = scheduling::includes(request.held, effect_water_role_foam);
    return every(accepted(scene.view),
        within("bands.count", scene.bands.count, 0.0, effect_water_most_bands),
        within_limits(scene, scene.window.center, scene.steps, scene.samples, scene.gathering.cells, scene.gathering.depths, scene.gathering.dispersion),
        within("gathering.depths", scene.gathering.depths, scene.gathering.cells > 0U ? 1U : 0U, +effect_water_most_depths),
        scheduling::direct_lamps("lamp_count", scene, scene.lamp_count, effect_water_most_lamps),
        within("ripples.highest", double{ripples.highest}, 0.0, greatest_finite),
        within("ripples.size.x", std::abs(ripples.size.x), least, greatest_finite),
        within("ripples.size.y", std::abs(ripples.size.y), least, greatest_finite),
        within("window.rings", scene.window.rings, foam ? 1U : 0U, effect_water_most_rings),
        within("window.size", scene.window.size, foam ? scheduling::least_normal : 0.0, greatest_finite));
}

// --- [GATHERED_LIGHT]

auto over_bed(const effect_water_scene& scene, const shading_camera_view& whole, const shading_light& sun) -> effect_water_gathering {
    const auto& [place, lens] = whole.camera;
    const auto column = [&](std::size_t axis) {
        const auto& vector = std::span{place.rows}[axis];
        return simd_make_float3(vector.x, vector.y, vector.z);
    };
    const auto eye = column(3U);
    const auto depth = scene.look.depth;
    const auto index = scene.look.ior;
    const auto bent = [index](float rise) { return std::sqrt((index - 1.0F) * (index + 1.0F) + rise * rise); };
    const auto toward = simd_normalize(simd_make_float3(sun.center.x, sun.center.y, sun.center.z));
    const simd_float2 slope = toward.xz / std::max(bent(toward.y), 0.1F * index);
    const auto cells = static_cast<float>(scene.gathering.cells);
    const bool parallel = lens.kind == shading_camera_projection_orthographic;
    const auto pixel = std::max(lens.size.x / static_cast<float>(lens.width), lens.size.y / static_cast<float>(lens.height));
    constexpr auto samples = 9U;

    struct Sight {
        simd_float2 at;
        simd_float2 along;
        float distance;
        float height;

        auto bed(float cell) const -> simd_float2 { return at + along * std::min(distance, std::sqrt(cell * height)); }
    };

    constexpr auto far = std::numeric_limits<float>::infinity();
    const auto ray = [&](std::uint32_t sample) {
        const auto along = [](std::uint32_t step, std::uint32_t pixels) static { return static_cast<float>(step) * static_cast<float>(pixels) / static_cast<float>(samples - 1U); };
        const auto point = shading_camera_unprojected(lens, packed_float2{along(sample % samples, lens.width), along(sample / samples, lens.height)});
        const auto heading = shading_camera_unit_heading(lens, point);
        const simd_float3 origin = parallel ? column(0U) * point.x + column(1U) * point.y : simd_float3{};
        const simd_float3 way = column(0U) * heading.x + column(1U) * heading.y + column(2U) * heading.z;
        const auto above = (eye.y - scene.level) + origin.y;
        const auto height = above < 0.0F ? depth + above : above;
        const auto under = above < 0.0F ? 0.0F : depth / std::max(bent(way.y), 0.01F * index);
        return Sight{.at = origin.xz + way.xz * under, .along = way.xz, .distance = way.y < 0.0F && height >= 0.0F ? height / -way.y : -far, .height = parallel ? far : height / pixel};
    };
    const auto rays =
        std::views::indices(samples * samples) | std::views::transform(ray) | std::views::filter([](const Sight& sight) static { return sight.distance >= 0.0F; }) | std::ranges::to<std::vector>();

    struct Bounds {
        simd_float2 low;
        simd_float2 high;

        auto side() const -> float { return simd_reduce_max(high - low) / 0.75F; }
    };

    const auto window = [&](float side) {
        const auto cell = side / cells;
        return std::ranges::fold_left(rays, Bounds{.low = {far, far}, .high = {-far, -far}}, [&](Bounds held, const Sight& sight) {
            const auto point = sight.bed(cell);
            return Bounds{.low = simd_min(held.low, point), .high = simd_max(held.high, point)};
        });
    };
    const auto scale = parallel ? 1.0F : std::abs(eye.y - scene.level) + depth;
    const auto initial = scale * std::max(lens.size.x, lens.size.y);
    const auto bounds = std::ranges::fold_left(std::views::indices(6U), window(initial), [&](Bounds held, auto) { return window(held.side() > 0.0F ? held.side() : initial); });
    auto net = scene.gathering;
    constexpr auto steps_per_octave = 4.0F;
    const auto side = bounds.side() > 0.0F ? bounds.side() : initial;
    net.size = std::exp2(std::ceil(steps_per_octave * std::log2(side)) / steps_per_octave);
    const auto cell = net.size / cells;
    const simd_float2 middle = eye.xz + (bounds.side() > 0.0F ? slope * depth + (bounds.low + bounds.high) * 0.5F : slope * std::clamp(scene.level - eye.y, 0.0F, depth));
    const auto snapped = [cell](float position) { return std::round(position / cell) * cell; };
    net.center = {snapped(middle.x), snapped(middle.y)};
    return net;
}

auto gathered(Plan& plan, const effect_water_scene& scene, const Record& lamps, effect_water_beam beam, Resource waves, Resource ripples) -> Resource {
    const auto& [center, size, deepest, cells, depths, dispersion] = scene.gathering;
    const auto content = standing_whole({.kind = scheduling_resource_kind_planes, .format = scheduling_format_rgba16_float, .extent = {cells, cells, depths}});
    const auto made = [&] {
        const auto planes = beam.colors * depths;
        const auto light = plan.scratch(scheduling::buffer<std::uint32_t>(std::uint64_t{cells} * cells * planes, true));
        plan.update({.function = "effect_water_gather",
                        .grid = {effect_water_gathered_points * cells, effect_water_gathered_points * cells, 1U},
                        .cut = scheduling_axis_flags_all,
                        .weight = static_cast<float>(scene.bands.count + planes)},
            light,
            {.resources = {waves, size > 0.0F ? ripples : Resource::none}, .records = {Record{scene}, lamps, Record{beam}}});
        const auto softened = [&](Resource across, const scheduling_resource& target) {
            return plan.run({.function = "effect_water_soften", .grid = {cells, cells, depths}, .cut = scheduling_axis_flags_all, .weight = 16.0F},
                target,
                {.resources = {across, waves, light}, .records = {Record{scene}, lamps, Record{beam}}});
        };
        return softened(softened(Resource::none, content), as_role(effect_water_role_gathered, content));
    };
    return beam.lamp == 0U ? Resource::none : plan.holds(effect_water_role_gathered) ? plan.supplied(effect_water_role_gathered, content) : made();
}

// --- [PASSES]

auto planned(const effect_water_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return drawable(scene, request).transform([&] {
        Plan plan{request, effect_water_role_picture};
        const auto layered = [&](effect_water_role role, std::uint32_t planes) { return plan.supplied(role, standing_whole({.kind = scheduling_resource_kind_planes, .extent = {1U, 1U, planes}})); };
        const auto seen = seen_scene(plan,
            scene,
            request,
            {.scene = effect_water_role_scene, .depth = effect_water_role_depth, .whole = effect_water_role_whole, .whole_depth = effect_water_role_whole_depth},
            plan.holds(effect_water_role_scene));
        auto shown = scene;
        shown.view = seen.view;
        shown.whole = seen.seen;
        shown.lamps = nullptr;
        shown.backdrop = nullptr;
        const auto waves = layered(effect_water_role_waves, effect_water_band_planes * scene.bands.count);
        const auto ripples = plan.supplied(effect_water_role_ripples, {.kind = scheduling_resource_kind_volume});
        const auto lights = borrowed(scene.lamps, scene.lamp_count);
        const auto sun = std::ranges::find_if(lights, [](const shading_light& light) static { return light.shape == shading_light_shape_distant && light.center.y > 0.0F; });
        const bool moves = plan.holds(effect_water_role_gathered) || waves != Resource::none || (ripples != Resource::none && (scene.gathering.size > 0.0F || scene.bands.tile <= 0.0F));
        const bool lit = moves && scene.gathering.cells > 0U && sun != lights.end();
        const auto bands = std::views::zip(scene.bands.heights, scene.bands.slopes) | std::views::take(scene.bands.count);
        const auto variance = std::ranges::fold_left(bands, simd_float2{}, [](simd_float2 held, auto band) static {
            const auto& [height, slope] = band;
            return simd_make_float2(held.x + (height * height), held.y + slope.x + slope.y);
        });
        const effect_water_beam beam{
            .lamp = lit ? static_cast<std::uint32_t>(std::ranges::distance(lights.begin(), sun)) + 1U : 0U,
            .colors = scene.gathering.dispersion > 0.0F ? 3U : 1U,
            .tallest = 0.001F + scene.ripples.highest + (4.5F * std::sqrt(variance.x)),
            .steepness = std::sqrt(variance.y)
        };
        shown.gathering = lit && std::max(scene.gathering.size, scene.bands.tile) <= 0.0F ? over_bed(scene, seen.whole, *sun) : scene.gathering;
        const auto lamps = scheduling::listed(lights, shading_light{});
        const auto net = gathered(plan, shown, lamps, beam, waves, ripples);
        plan.output({.function = "effect_water_drawn", .weight = static_cast<float>(scene.steps * scene.bands.count + 1U)},
            as_role(effect_water_role_picture, plan.picture()),
            {.resources = {seen.picture, seen.depth, seen.light, seen.beyond, waves, layered(effect_water_role_foam, scene.window.rings), ripples, plan.supplied(effect_water_role_sunlight), net},
                .records = {Record{shown}, lamps, Record{beam}, Record{scene.backdrop != nullptr ? *scene.backdrop : shading_light_studio_photographic}},
                .handles = {surroundings<effect_water_scene>(plan, effect_water_role_surroundings)},
                .reach = {Reach{}, Reach{}, everywhere, everywhere}});
        return plan;
    });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(effect_water, effect_water_scene, scene)

}
