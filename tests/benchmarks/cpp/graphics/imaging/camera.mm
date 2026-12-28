#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <string>

#include "bench/runner.hpp"
#include "graphics/imaging/camera/flares.h"
#include "graphics/imaging/camera/glare.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/imaging/camera/sensors.h"
#include "graphics/scheduling/plan.hpp"
#include "plans.hpp"
#include "surfaces.hpp"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> glare_reaches{5, 100};
constexpr std::array<std::int64_t, 2> flare_copies{4, 32};
constexpr std::array<std::int64_t, 3> sensor_filters{imaging_sensor_filter_bayer, imaging_sensor_filter_x_trans, imaging_sensor_filter_layered};
constexpr auto card = [](std::uint32_t, std::uint32_t) static { return texel_of(0.18F, 0.18F, 0.18F); };

// --- [TYPES] ---------------------------------------------------------------------------

enum class Flare_part : std::uint8_t { elements, reflections, ghosts, shafts };

struct Flare_stage {
    imaging_lamp lamp;
    std::array<imaging_flare_element, 2> elements;
    imaging_ghost_copies ghosts;
    imaging_shafts shafts;
    Lens_prescription glass;
    imaging_flare_scene scene;
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto mean_of(std::span<const Texel> texels) -> double {
    return std::ranges::fold_left(texels, 0.0, [](double held, const Texel& texel) static { return held + static_cast<double>(texel.lanes[1]); }) / static_cast<double>(texels.size());
}

auto element_of(imaging_flare_shape shape, std::uint32_t copies, float size) -> imaging_flare_element {
    return {
        .shape = shape, .copies = copies, .light = {0.5F, 0.5F, 0.5F}, .first = 1.0F, .last = -1.4F, .spacing = 1.0F, .size = size, .softness = 0.02F, .falloff = 2.0F, .rays = 30.0F, .sharpness = 3.0F
    };
}

auto glass_of(std::uint32_t faces) -> Lens_prescription {
    const auto stop = faces / 4U * 2U;
    const auto face = [faces, stop](std::uint32_t row) -> Lens_face {
        const bool enters = (row < stop ? row : row - 1U) % 2U == 0U;
        const float thickness = row + 1U < faces ? 0.002F : 0.06F;
        return row == stop ? Lens_face{.thickness = thickness, .index = 1.0F, .extent = 0.01F, .coating = {.index = 1.0F}, .blades = 1U}
                           : Lens_face{.curvature = enters ? 2.0F : -2.0F, .thickness = thickness, .index = enters ? 1.6F : 1.0F, .extent = 0.02F, .coating = {.thickness = 0.1F, .index = 1.38F}};
    };
    Lens_prescription glass{.count = faces};
    std::ranges::copy(std::views::indices(faces) | std::views::transform(face), std::ranges::begin(glass.faces));
    return glass;
}

auto stage_of(Extent extent, Flare_part part, std::uint32_t copies) -> std::shared_ptr<const Flare_stage> {
    const imaging_lamp lamp{.anchor = {.position = {0.4F * static_cast<float>(extent.width), 0.3F * static_cast<float>(extent.height)}}, .light = {40.0F, 36.0F, 30.0F}, .radius = 0.01F};
    const auto staged = std::make_shared<Flare_stage>(Flare_stage{
        .lamp = lamp,
        .elements = {element_of(imaging_flare_shape_star, 1U, 0.5F), element_of(imaging_flare_shape_opening, copies, 0.08F)},
        .ghosts = {.count = copies, .sizes = {-1.0F, 0.5F}, .softness = {0.002F, 0.02F}, .modulation = 0.35F, .shift = 0.01F},
        .shafts = {.lamp = lamp, .reach = 0.65F, .density = 1.0F, .falloff = 1.0F, .jitter = 0.5F, .samples = 32U, .shade = 0.2F, .seed = default_seed(0U)},
        .glass = glass_of(11U)
    });
    staged->scene = {
        .flare =
            {.lens =
                    {.focus = {.focal_length = 0.1F, .f_number = 5.0F, .sensor_height = 0.05F, .distance = 100.0F},
                        .pupil = {.iris = {.blades = 7, .roundness = 0.3F, .squeeze = 1.0F, .circumradius = 1.0F}, .barrel = 0.35F}},
                .dust = default_noise(),
                .reflected = 1.0F,
                .elements = part == Flare_part::elements ? 2U : 0U},
        .lamps = &staged->lamp,
        .elements = staged->elements.data(),
        .glass = part == Flare_part::reflections ? &staged->glass : nullptr,
        .ghosts = part == Flare_part::ghosts ? &staged->ghosts : nullptr,
        .shafts = part == Flare_part::shafts ? &staged->shafts : nullptr,
        .lamp_count = part == Flare_part::elements || part == Flare_part::reflections ? 1U : 0U
    };
    return staged;
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto glowing(const benchmark::State& state) -> Work {
    const auto reach = 0.01F * static_cast<float>(state.range(2));
    return {
        .planner = graphics::scheduling::planner_of(imaging_glare_plan),
        .record = std::make_shared<const imaging_glare>(imaging_glare{
            .spread = imaging_glare_halo({0.12F, 0.1F, 0.08F}, {reach, reach, reach}, 0.001F, 0.25F, static_cast<float>(extent_of(state).height)),
            .air = {.distance = 1.0F, .asymmetry = 0.9F, .scale = 1.0F},
            .tint = {1.0F, 1.0F, 1.0F}
        }),
        .picture = imaging_glare_role_picture,
        .given = {{.role = imaging_glare_role_scene, .texel = card}},
        .holds = [](std::span<const Texel> texels) static { return std::abs(mean_of(texels) - 0.18) < 0.002; }
    };
}

auto flared(Flare_part part) {
    return [part](const benchmark::State& state) -> Work {
        const auto staged = stage_of(extent_of(state), part, part == Flare_part::elements || part == Flare_part::ghosts ? static_cast<std::uint32_t>(state.range(2)) : 1U);
        return {
            .planner = graphics::scheduling::planner_of(imaging_flare_plan),
            .record = std::shared_ptr<const void>{staged, &staged->scene},
            .picture = imaging_flare_role_light,
            .given = {{.role = imaging_flare_role_source, .texel = card}},
            .holds = [](std::span<const Texel> texels) static { return mean_of(texels) > 0.0; }
        };
    };
}

auto sensed(const benchmark::State& state) -> Work {
    return {
        .planner = graphics::scheduling::planner_of(imaging_sensor_plan),
        .record = std::make_shared<const imaging_sensor_capture>(imaging_sensor_capture{
            .sensor =
                {.response = {{0.2388F, 0.0844F, 0.0575F, 0.0F}, {0.0523F, 0.7338F, 0.2139F, 0.0F}, {0.0108F, 0.1294F, 0.5805F, 0.0F}},
                    .filter = static_cast<imaging_sensor_filter>(state.range(2)),
                    .pitch = 3.76F,
                    .efficiency = 0.38F,
                    .well = 50000.0F,
                    .speed = 100.0F,
                    .read = 1.2F,
                    .conversion = 3.5F,
                    .bits = 14.0F,
                    .excess = 1.0F,
                    .dark = 0.075F,
                    .doubling = 9.5F,
                    .warm = 0.00024F,
                    .leak = 5.0F,
                    .unequal = 0.0032F},
            .flicker = {.depth = {0.6F, 0.5F, 0.8F}, .frequency = 100.0F},
            .development = {.detail = 0.65F, .screen = {1.0F, 1.0F, 1.0F}},
            .exposure = {.shutter = {.seconds = 0.01F}, .sensitivity = 6400.0F, .transmission = 1.0F},
            .height = 0.024F,
            .temperature = 303.0F,
            .rows = extent_of(state).height,
            .seed = default_seed(0U),
            .working = rec709_gamut
        }),
        .picture = imaging_sensor_role_picture,
        .given = {{.role = imaging_sensor_role_scene, .texel = card}},
        .holds = [](std::span<const Texel> texels) static { return std::abs(mean_of(texels) - 0.18) < 0.01; }
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_camera(const std::expected<std::shared_ptr<Bench_context>, std::string>&) -> void {
    const Parameter copies{.name = "copies", .values = flare_copies};
    sized(register_plan("imaging/camera/glare", glowing), resolutions, Parameter{.name = "reach", .values = glare_reaches});
    sized(register_plan("imaging/camera/flare", flared(Flare_part::elements)), resolutions, copies);
    sized(register_plan("imaging/camera/reflections", flared(Flare_part::reflections)), resolutions);
    sized(register_plan("imaging/camera/ghosts", flared(Flare_part::ghosts)), resolutions, copies);
    sized(register_plan("imaging/camera/shafts", flared(Flare_part::shafts)), resolutions);
    sized(register_plan("imaging/camera/sensor", sensed), resolutions, Parameter{.name = "filter", .values = sensor_filters});
}

}
