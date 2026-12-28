#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "bench/metric.hpp"
#include "bench/runner.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "plans.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/camera/defocus.h"
#include "graphics/imaging/camera/diffraction.h"
#include "graphics/imaging/camera/flares.h"
#include "graphics/imaging/camera/glare.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/imaging/camera/motion_blur.h"
#include "graphics/imaging/camera/sensors.h"
#include "graphics/imaging/camera/vignetting.h"
}

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array watch_sizes{Extent{.width = 3840U, .height = 2160U}, Extent{.width = 7680U, .height = 4320U}};
constexpr std::array star_sizes{Extent{.width = 129U, .height = 129U}, Extent{.width = 513U, .height = 513U}};
constexpr std::array<std::int64_t, 2> blur_limits{2, 8};
constexpr std::array<std::int64_t, 3> highlight_details{0, 32, 64};
constexpr std::array<std::int64_t, 2> exposure_taps{16, 64};
constexpr std::array<std::int64_t, 2> glare_reaches{5, 100};
constexpr std::array<std::int64_t, 2> flare_copies{4, 32};
constexpr std::array<std::int64_t, 3> sensor_filters{imaging_sensor_filter_bayer, imaging_sensor_filter_x_trans, imaging_sensor_filter_layered};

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

struct Exposure_stage {
    std::vector<metal_packed_float4x4> poses;
    imaging_motion_blur_scene scene;
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto card = [](std::uint32_t, std::uint32_t) static { return texel_of(0.18F, 0.18F, 0.18F); };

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
        .shafts = {.lamp = lamp, .light = {1.0F, 1.0F, 1.0F}, .reach = 0.65F, .density = 1.0F, .falloff = 1.0F, .jitter = 0.5F, .samples = 32U, .shade = 0.2F, .seed = default_seed(0U)},
        .glass = glass_of(11U)
    });
    staged->scene = {
        .flare =
            {.lens =
                    {.focus = {.focal_length = 0.1F, .f_number = 5.0F, .sensor_height = 0.05F, .distance = 100.0F},
                        .pupil = {.iris = {.blades = 7, .roundness = 0.3F, .squeeze = 1.0F, .circumradius = 1.0F}, .barrel = 0.35F}},
                .dust = default_noise(),
                .reflected = 1.0F},
        .lamps = {.first = &staged->lamp, .count = part == Flare_part::elements || part == Flare_part::reflections ? 1U : 0U},
        .elements = {.first = staged->elements.data(), .count = part == Flare_part::elements ? 2U : 0U},
        .glass = part == Flare_part::reflections ? staged->glass : Lens_prescription{},
        .ghosts = part == Flare_part::ghosts ? staged->ghosts : imaging_ghost_copies{},
        .shafts = part == Flare_part::shafts ? staged->shafts : imaging_shafts{}
    };
    return staged;
}

constexpr auto unchanged = [](Texel wanted) static {
    return [wanted](std::span<const Texel> texels) {
        return std::ranges::all_of(texels, [&](const Texel& texel) {
            return std::ranges::equal(texel.lanes, wanted.lanes, [](_Float16 found, _Float16 stated) { return std::abs(float{found} - float{stated}) <= 0.02F * float{stated}; });
        });
    };
};

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto defocused(imaging_defocus defocus, std::vector<Given> given, std::function<bool(std::span<const Texel>)> holds) -> Work {
    defocus.strength = {1.0F, 1.0F};
    defocus.channel_scale = {1.0F, 1.0F, 1.0F, 1.0F};
    defocus.border = metal_wrap_mode_code_clamp;
    return {
        .planner = graphics::scheduling::planner_of<imaging_defocus_plan>,
        .record = std::make_shared<const imaging_defocus_shot>(imaging_defocus_shot{.fields = nullptr, .defocus = defocus}),
        .picture = imaging_defocus_role_picture,
        .given = std::move(given),
        .holds = std::move(holds)
    };
}

auto by_distance(const benchmark::State& state, std::function<float(std::uint32_t, std::uint32_t)> distance) -> Work {
    const auto scene = texel_of(0.5F, 0.25F, 1.0F);
    return defocused({.lens =
                             {.projection = default_projection(extent_of(state)),
                                 .focus = {.focal_length = 0.085F, .f_number = 1.4F, .sensor_height = 0.024F, .distance = 2.0F},
                                 .pupil = {.iris = {.blades = 9, .roundness = 0.5F, .squeeze = 1.0F, .circumradius = 1.0F}, .barrel = 0.5F}},
                         .limit = 0.01F * static_cast<float>(state.range(2)),
                         .detail = 8.0F},
        {{.role = imaging_defocus_role_scene, .texel = [scene](std::uint32_t, std::uint32_t) { return scene; }},
            {.role = imaging_defocus_role_depth, .texel = [distance = std::move(distance)](std::uint32_t x, std::uint32_t y) { return texel_of(distance(x, y), 0.0F, 0.0F); }}},
        unchanged(scene));
}

auto hand_over_ground(const benchmark::State& state) -> Work {
    const Extent extent = extent_of(state);
    return by_distance(state, [extent](std::uint32_t x, std::uint32_t y) {
        const auto across = 2.0F * static_cast<float>(x) / static_cast<float>(extent.width) - 1.0F;
        const auto down = 2.0F * static_cast<float>(y) / static_cast<float>(extent.height) - 1.0F;
        const bool hand = std::hypot(across, down - 0.5F) < 0.25F;
        return hand ? 0.5F : down > 0.01F ? 1.5F / down : 60000.0F;
    });
}

auto wall_in_focus(const benchmark::State& state) -> Work {
    return by_distance(state, [](std::uint32_t, std::uint32_t) static { return 2.0F; });
}

auto watchmaker(const benchmark::State& state) -> Work {
    const Extent extent = extent_of(state);
    const auto place = [extent](std::uint32_t x, std::uint32_t y) {
        return std::array{(static_cast<float>(x) - 0.5F * static_cast<float>(extent.width)) / static_cast<float>(extent.height), static_cast<float>(y) / static_cast<float>(extent.height) - 0.5F};
    };
    const auto lit = [place](std::uint32_t x, std::uint32_t y) {
        const auto [across, down] = place(x, y);
        return std::hypot(across - 0.55F, down + 0.3F) < 0.002F ? texel_of(512.0F, 400.0F, 300.0F) : texel_of(0.18F, 0.18F, 0.18F);
    };
    const auto radius = [place, extent](std::uint32_t x, std::uint32_t y) {
        const auto [across, down] = place(x, y);
        const bool tweezers = std::abs(across + 0.4F * down) < 0.03F;
        const bool dial = std::hypot(across, down) < 0.35F;
        return texel_of(tweezers ? -40.0F : dial ? 0.0F : 0.08F * static_cast<float>(extent.height), 0.0F, 0.0F);
    };
    return defocused({.lens =
                             {.pupil = {.iris = {.blades = 9, .roundness = 0.3F, .squeeze = 1.0F, .circumradius = imaging_iris_circumradius(9, 0.3F)}, .barrel = 0.2F},
                                 .glass = {.rings = 9.0F, .ring_depth = 0.2F, .dust = 0.04F, .speck = 0.03F, .seed = default_seed(0U)}},
                         .limit = 0.1F,
                         .detail = 6.0F,
                         .highlight_detail = static_cast<float>(state.range(2))},
        {{.role = imaging_defocus_role_scene, .texel = lit}, {.role = imaging_defocus_role_radius, .texel = radius}},
        [](std::span<const Texel> texels) static {
            return std::ranges::all_of(texels, [](const Texel& texel) static { return std::isfinite(static_cast<float>(texel.lanes[1])) && texel.lanes[1] >= _Float16{0}; });
        });
}

auto starred(float dust) {
    return [dust](const benchmark::State&) -> Work {
        return {
            .planner = graphics::scheduling::planner_of<imaging_diffraction_plan>,
            .record = std::make_shared<const imaging_diffraction>(imaging_diffraction{
                .iris = {.blades = 6, .rotation = 0.2F, .roundness = 0.25F, .squeeze = 1.0F, .circumradius = 1.0F},
                .glass = {.dust = dust, .speck = 0.05F, .seed = default_seed(0U)},
                .radius = 3.0F,
                .dispersion = 1.0F,
                .gamut = rec709_gamut
            }),
            .picture = imaging_diffraction_role_picture,
            .given = {},
            .holds = [](std::span<const Texel> texels) static {
                const auto light = std::ranges::fold_left(texels, 0.0, [](double held, const Texel& texel) static { return held + static_cast<double>(texel.lanes[1]); });
                return light > 0.9 && light < 1.03;
            }
        };
    };
}

auto walkers(const benchmark::State& state) -> Work {
    const Extent extent = extent_of(state);
    const auto ground = texel_of(0.5F, 0.25F, 1.0F);
    const auto walks = [extent](std::uint32_t x, std::uint32_t y) { return y > extent.height / 3U && 8U * x / extent.width % 2U == 1U; };
    const auto pace = 0.04F * static_cast<float>(extent.height);
    return {
        .planner = graphics::scheduling::planner_of<imaging_motion_blur_plan>,
        .record = std::make_shared<const imaging_motion_blur_scene>(imaging_motion_blur_scene{
            .blur =
                {.shutter = {.seconds = 0.5F},
                    .motion = motion_field_displacement(0.5F),
                    .depth = {.scale = 1.0F},
                    .light = {0.0F, 1.0F},
                    .discontinuity = 0.5F,
                    .reach = 0.1F,
                    .taps = static_cast<std::uint32_t>(state.range(2))}
        }),
        .picture = imaging_motion_blur_role_picture,
        .given =
            {{.role = imaging_motion_blur_role_scene, .texel = [ground](std::uint32_t, std::uint32_t) { return ground; }},
                {.role = imaging_motion_blur_role_motion, .texel = [walks, pace](std::uint32_t x, std::uint32_t y) { return texel_of(walks(x, y) ? pace : 0.0F, 0.0F, 1.0F); }},
                {.role = imaging_motion_blur_role_depth, .texel = [walks](std::uint32_t x, std::uint32_t y) { return texel_of(walks(x, y) ? 3.0F : 10.0F, 0.0F, 0.0F); }}},
        .holds = unchanged(ground)
    };
}

auto panned(const benchmark::State& state) -> Work {
    constexpr auto poses = 9U;
    const Extent extent = extent_of(state);
    const auto ground = texel_of(0.5F, 0.25F, 1.0F);
    const auto turned = [lens = default_projection(extent)](std::uint32_t pose) {
        const auto half = 0.01F * static_cast<float>(pose);
        return imaging_camera_turned(lens, {0.0F, std::sin(half), 0.0F, std::cos(half)});
    };
    const auto stage = std::make_shared<Exposure_stage>(Exposure_stage{.poses = std::views::indices(poses) | std::views::transform(turned) | std::ranges::to<std::vector>()});
    stage->scene = {
        .blur = {.shutter = {.seconds = 0.5F}, .light = {0.0F, 1.0F}, .discontinuity = 0.5F, .reach = 0.1F, .taps = static_cast<std::uint32_t>(state.range(2)), .poses = poses},
        .poses = stage->poses.data()
    };
    return {
        .planner = graphics::scheduling::planner_of<imaging_motion_blur_plan>,
        .record = std::shared_ptr<const void>{stage, &stage->scene},
        .picture = imaging_motion_blur_role_picture,
        .given = {{.role = imaging_motion_blur_role_scene, .texel = [ground](std::uint32_t, std::uint32_t) { return ground; }}},
        .holds = unchanged(ground)
    };
}

auto glowing(const benchmark::State& state) -> Work {
    struct Spread {
        imaging_glare_cause cause;
        imaging_glare_scene scene;
    };

    const auto reach = 0.01F * static_cast<float>(state.range(2));
    const auto spread = std::make_shared<Spread>(Spread{
        .cause = {.kind = imaging_glare_kind_halo, .halo = {.share = {0.12F, 0.1F, 0.08F}, .reach = {reach, reach, reach}, .core = 0.001F, .falloff = 0.25F}},
        .scene = {.glare = {.tint = {1.0F, 1.0F, 1.0F}}}
    });
    spread->scene.causes = {.first = &spread->cause, .count = 1U};
    return {
        .planner = graphics::scheduling::planner_of<imaging_glare_plan>,
        .record = std::shared_ptr<const void>{spread, &spread->scene},
        .picture = imaging_glare_role_picture,
        .given = {{.role = imaging_glare_role_scene, .texel = card}},
        .holds = [](std::span<const Texel> texels) static { return std::abs(mean_of(texels) - 0.18) < 0.002; }
    };
}

auto flared(Flare_part part) {
    return [part](const benchmark::State& state) -> Work {
        const auto staged = stage_of(extent_of(state), part, part == Flare_part::elements || part == Flare_part::ghosts ? static_cast<std::uint32_t>(state.range(2)) : 1U);
        return {
            .planner = graphics::scheduling::planner_of<imaging_flare_plan>,
            .record = std::shared_ptr<const void>{staged, &staged->scene},
            .picture = imaging_flare_role_light,
            .given = {{.role = imaging_flare_role_source, .texel = card}},
            .holds = [](std::span<const Texel> texels) static { return mean_of(texels) > 0.0; }
        };
    };
}

auto sensed(const benchmark::State& state) -> Work {
    return {
        .planner = graphics::scheduling::planner_of<imaging_sensor_plan>,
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

auto vignettes(const test::metal::Compute_harness& harness, const benchmark::State& state) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const Extent extent = extent_of(state);
    const Field_program coverage = field_program_of(3U);
    return lift(
        [&](id<MTLTexture> shade) {
            return stitched_of(harness,
                extent,
                std::array{
                    step("unpremultiply"),
                    step("lens_vignette",
                        Lens_vignette{
                            .color = table_handle(shade),
                            .lens = {.projection = default_projection(extent), .focus = {}, .pupil = {}, .exposure = {}},
                            .opacity = 0.35F,
                            .strength = 1.0F,
                            .highlights = 0.0F
                        },
                        {shade}),
                    Program_step{
                        .function = "shape_vignette",
                        .record = record_bytes(
                            Shape_vignette{.color = table_handle(shade), .program = coverage.layout, .opacity = 0.3F, .falloff = 12.0F, .highlights = 0.0F, .reserved = 0U}, coverage.steps),
                        .reads = {shade}
                    },
                    step("premultiply")
                },
                {.alpha = metal_pixel_alpha_premultiplied});
        },
        texel_of(harness, {0.02F, 0.02F, 0.03F, 1.0F}));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_camera(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    describe("imaging", {{"gpu_peak_bytes", {.budget = Budget::ceiling, .unit = Unit::bytes}}});
    const Parameter limits{.name = "limit", .values = blur_limits};
    sized(register_plan("imaging/defocus/hand_over_ground", hand_over_ground), resolutions, limits);
    sized(register_plan("imaging/defocus/in_focus", wall_in_focus), resolutions, limits);
    sized(register_plan("imaging/defocus/watchmaker", watchmaker), watch_sizes, Parameter{.name = "highlight_detail", .values = highlight_details});
    const Parameter taps{.name = "taps", .values = exposure_taps};
    sized(register_plan("imaging/motion_blur/walkers", walkers), resolutions, taps);
    sized(register_plan("imaging/motion_blur/panned", panned), resolutions, taps);
    sized(register_plan("imaging/diffraction/blades", starred(0.0F)), star_sizes);
    sized(register_plan("imaging/diffraction/dusty", starred(0.1F)), star_sizes);
    const Parameter copies{.name = "copies", .values = flare_copies};
    sized(register_plan("imaging/camera/glare", glowing), resolutions, Parameter{.name = "reach", .values = glare_reaches});
    sized(register_plan("imaging/camera/flare", flared(Flare_part::elements)), resolutions, copies);
    sized(register_plan("imaging/camera/reflections", flared(Flare_part::reflections)), resolutions);
    sized(register_plan("imaging/camera/ghosts", flared(Flare_part::ghosts)), resolutions, copies);
    sized(register_plan("imaging/camera/shafts", flared(Flare_part::shafts)), resolutions);
    sized(register_plan("imaging/camera/sensor", sensed), resolutions, Parameter{.name = "filter", .values = sensor_filters});
    register_workload(context, "imaging/camera/vignettes", vignettes);
}

}
