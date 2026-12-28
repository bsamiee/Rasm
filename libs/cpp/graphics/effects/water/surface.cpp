#include "surface.h"

#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <numeric>
#include <ranges>
#include <span>

#include "data/outcomes/borrowed.hpp"
#include "graphics/effects/scene.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::effects {

namespace {

using data::outcomes::borrowed;
using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto tallest(const effect_water_bands& bands) -> float {
    constexpr auto deviations = 4.5F;
    constexpr auto least = 0.001F;
    const auto heights = std::span{bands.heights}.first(bands.count);
    return least + deviations * std::sqrt(std::transform_reduce(heights.begin(), heights.end(), 0.0F, std::plus{}, [](float height) static { return height * height; }));
}

auto frame_of(const effect_water_scene& scene, const Seen_scene& seen) -> effect_water_frame {
    return {
        .surroundings = scene.surroundings,
        .view = seen.view,
        .seen = seen.seen,
        .look = scene.look,
        .bands = scene.bands,
        .window = scene.window,
        .level = scene.level,
        .tallest = tallest(scene.bands),
        .steps = scene.steps,
        .samples = scene.samples,
        .lamps = scene.lamp_count,
        .encoding = scene.encoding
    };
}

auto planned(const effect_water_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(scene.view)
        .and_then([&] { return within("bands.count", scene.bands.count, 0.0, effect_water_most_bands); })
        .and_then([&] { return within("window.rings", scene.window.rings, 0.0, effect_water_most_rings); })
        .and_then([&] { return within("lamp_count", scene.lamp_count, 0.0, effect_water_most_lamps); })
        .and_then([&] { return within("steps", scene.steps, 1.0, 128.0); })
        .and_then([&] { return within("samples", scene.samples, 1.0, 32.0); })
        .transform([&] {
            Plan plan{request, effect_water_role_picture};
            const auto supplied = [&](effect_water_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
            const auto layered = [&](effect_water_role role, std::uint32_t planes) { return plan.supplied(role, {.kind = scheduling_resource_kind_planes, .extent = {1U, 1U, planes}}); };
            const auto seen = seen_scene(plan,
                scene.view,
                scene.whole,
                request,
                {.scene = effect_water_role_scene, .depth = effect_water_role_depth, .whole = effect_water_role_whole, .whole_depth = effect_water_role_whole_depth},
                plan.holds(effect_water_role_scene));
            plan.output({.function = "effect_water_drawn", .weight = static_cast<float>(scene.steps * scene.bands.count + 1U)},
                as_role(effect_water_role_picture, plane(scheduling_format_any, request.width, request.height)),
                {.resources =
                        {seen.picture,
                            seen.depth,
                            seen.light,
                            seen.beyond,
                            layered(effect_water_role_waves, effect_water_band_planes * scene.bands.count),
                            layered(effect_water_role_foam, scene.window.rings),
                            supplied(effect_water_role_sunlight)},
                    .records = {Record{frame_of(scene, seen)}, Record{borrowed(scene.lamps, scene.lamp_count)}},
                    .handles = {{.record = 0U, .offset = offsetof(effect_water_frame, surroundings) + offsetof(metal_environment, radiance), .texture = supplied(effect_water_role_surroundings)}}});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto effect_water_plan(const effect_water_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::effects::planned(*scene, *request); }, storage, size, refusal);
}
