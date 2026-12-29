#include "graphics/shading/camera.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/imaging/camera/defocus.h"
#include "graphics/imaging/camera/diffraction.h"
#include "graphics/imaging/camera/flares.h"
#include "graphics/imaging/camera/glare.h"
#include "graphics/imaging/camera/lens.h"
#include "graphics/imaging/camera/motion_blur.h"
#include "graphics/imaging/camera/sensors.h"
#include "graphics/imaging/presets.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/motion.h"
#include "metal/runner.hxx"
#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array star{Extent{.width = 513U, .height = 513U}};
constexpr std::array<std::int64_t, 3> highlight_details{0, 32, imaging_defocus_detail_limit};
constexpr std::array<std::int64_t, 2> exposure_taps{16, 64};
constexpr std::array<std::int64_t, 2> glare_reaches{5, 100};
constexpr std::array<std::int64_t, 2> blur_limits{2, 8};
constexpr std::array<std::int64_t, 3> filters{imaging_sensor_filter_bayer, imaging_sensor_filter_x_trans, imaging_sensor_filter_layered};
constexpr shading_random_seed specks{.seed = 7, .draw = 1024U, .stream = 1U};
constexpr auto card = gray(0.18F);
constexpr auto ground = Texel::of(0.5F, 0.25F, 1.0F);

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto watchmaker(const benchmark::State& state, float sharp) -> Work {
    const auto [width, height] = extent_of(state);
    const auto place = [width, height](std::uint32_t x, std::uint32_t y) {
        return std::array{(static_cast<float>(x) - 0.5F * static_cast<float>(width)) / static_cast<float>(height), static_cast<float>(y) / static_cast<float>(height) - 0.5F};
    };
    const auto lit = [place](std::uint32_t x, std::uint32_t y) {
        const auto [across, down] = place(x, y);
        return std::hypot(across - 0.55F, down + 0.3F) < 0.002F ? Texel::of(512.0F, 400.0F, 300.0F) : card;
    };
    const auto radius = [place, height, sharp](std::uint32_t x, std::uint32_t y) {
        const auto [across, down] = place(x, y);
        const bool tweezers = std::abs(across + 0.4F * down) < 0.03F;
        const bool dial = std::hypot(across, down) < sharp;
        return Texel::of(tweezers ? -40.0F : dial ? 0.0F : 0.08F * static_cast<float>(height), 0.0F, 0.0F);
    };
    auto defocus = imaging_defocus_macro;
    defocus.lens = {.pupil = imaging_defocus_macro.lens.pupil, .glass = imaging_defocus_macro.lens.glass};
    auto& iris = defocus.lens.pupil.iris;
    iris.circumradius = imaging_iris_circumradius(iris.blades, iris.roundness);
    defocus.lens.glass.seed = specks;
    defocus.detail = 6.0F;
    defocus.highlight_detail = static_cast<float>(state.range(2));
    return {
        .plan = {imaging_defocus_plan, imaging_defocus_shot{.defocus = defocus}},
        .given = {{.role = imaging_defocus_role_scene, .content = lit}, {.role = imaging_defocus_role_radius, .content = radius}},
        .wanted = imaging_defocus_role_picture,
        .expected = [](std::span<const Texel> texels) static {
            return std::ranges::all_of(texels, [](const Texel& texel) static { return std::isfinite(float{texel.lanes[1]}) && texel.lanes[1] >= _Float16{0}; })
                   && float{texels[texels.size() / 2U].lanes[1]} > 0.1F;
        }
    };
}

auto hand_over_ground(const benchmark::State& state) -> Work {
    const auto extent = extent_of(state);
    const auto meters = [extent](std::uint32_t x, std::uint32_t y) {
        const auto across = 2.0F * static_cast<float>(x) / static_cast<float>(extent.width) - 1.0F;
        const auto down = 2.0F * static_cast<float>(y) / static_cast<float>(extent.height) - 1.0F;
        const bool hand = std::hypot(across, down - 0.5F) < 0.25F;
        return Texel::of(hand ? 0.5F : down > 0.01F ? 1.5F / down : 60000.0F, 0.0F, 0.0F);
    };
    auto defocus = imaging_defocus_portrait;
    defocus.lens = {
        .projection = {.kind = shading_camera_projection_rectilinear, .width = extent.width, .height = extent.height, .size = {2.0F, 2.0F}},
        .focus = imaging_defocus_portrait.lens.focus,
        .pupil = {.iris = {.blades = 9, .roundness = 0.5F, .squeeze = 1.0F, .circumradius = 1.0F}, .barrel = 0.5F}
    };
    defocus.limit = 0.01F * static_cast<float>(state.range(2));
    defocus.highlight_detail = 0.0F;
    return {
        .plan = {imaging_defocus_plan, imaging_defocus_shot{.defocus = defocus}},
        .given = {{.role = imaging_defocus_role_scene, .content = evenly(ground)}, {.role = imaging_defocus_role_depth, .content = meters}},
        .wanted = imaging_defocus_role_picture,
        .expected = unchanged(ground)
    };
}

auto starred(const benchmark::State&) -> Work {
    return {
        .plan =
            {imaging_diffraction_plan,
                imaging_diffraction{
                    .iris = {.blades = 6, .rotation = 0.2F, .roundness = 0.25F, .squeeze = 1.0F, .circumradius = 1.0F},
                    .glass = {.dust = 0.1F, .speck = 0.05F, .seed = specks},
                    .radius = 0.003F,
                    .scale = 1000.0F,
                    .dispersion = 1.0F,
                    .gamut = shading_color_gamut_rec709
                }},
        .given = {},
        .wanted = imaging_diffraction_role_picture,
        .expected = [](std::span<const Texel> texels) static {
            const auto light = mean_of(texels) * static_cast<double>(texels.size());
            return light > 0.9 && light < 1.03;
        }
    };
}

auto exposure(const benchmark::State& state) -> imaging_motion_blur {
    return {.shutter = {.seconds = 0.5F}, .light = {0.0F, 1.0F}, .discontinuity = 0.5F, .reach = 0.1F, .taps = static_cast<std::uint32_t>(state.range(2))};
}

auto walkers(const benchmark::State& state) -> Work {
    const auto [width, height] = extent_of(state);
    const auto walks = [width, height](std::uint32_t x, std::uint32_t y) { return y > height / 3U && 8U * x / width % 2U == 1U; };
    const auto pace = 0.04F * static_cast<float>(height);
    auto blur = exposure(state);
    blur.motion = shading_motion_field_displacement(blur.shutter.seconds);
    blur.depth.scale = 1.0F;
    return {
        .plan = {imaging_motion_blur_plan, imaging_motion_blur_scene{.blur = blur}},
        .given =
            {{.role = imaging_motion_blur_role_scene, .content = evenly(ground)},
                {.role = imaging_motion_blur_role_motion, .content = [walks, pace](std::uint32_t x, std::uint32_t y) { return Texel::of(walks(x, y) ? pace : 0.0F, 0.0F, 1.0F); }},
                {.role = imaging_motion_blur_role_depth, .content = [walks](std::uint32_t x, std::uint32_t y) { return Texel::of(walks(x, y) ? 3.0F : 10.0F, 0.0F, 0.0F); }}},
        .wanted = imaging_motion_blur_role_picture,
        .expected = unchanged(ground)
    };
}

auto panned(const benchmark::State& state) -> Work {
    auto blur = exposure(state);
    blur.poses = 9U;
    const auto [width, height] = extent_of(state);
    const auto turned = [lens = shading_camera_lens{.kind = shading_camera_projection_rectilinear, .width = width, .height = height, .size = {2.0F, 2.0F}}](std::uint32_t pose) {
        const auto half = 0.01F * static_cast<float>(pose);
        return imaging_camera_turned(lens, packed_quaternion{0.0F, std::sin(half), 0.0F, std::cos(half)});
    };
    return {
        .plan =
            {imaging_motion_blur_plan,
                std::views::indices(blur.poses) | std::views::transform(turned) | std::ranges::to<std::vector>(),
                [blur](const std::vector<packed_float4x4>& held) { return imaging_motion_blur_scene{.blur = blur, .poses = held.data()}; }},
        .given = {{.role = imaging_motion_blur_role_scene, .content = evenly(ground)}},
        .wanted = imaging_motion_blur_role_picture,
        .expected = unchanged(ground)
    };
}

auto glowing(const benchmark::State& state) -> Work {
    const auto reach = 0.01F * static_cast<float>(state.range(2));
    return {
        .plan =
            {imaging_glare_plan,
                imaging_glare_cause{
                    .kind = imaging_glare_kind_halo, .halo = {.share = {.x = 0.12F, .y = 0.1F, .z = 0.08F}, .reach = {.x = reach, .y = reach, .z = reach}, .core = 0.001F, .falloff = 0.25F}
                },
                [](const imaging_glare_cause& cause) static {
                    return imaging_glare_scene{.causes = {.first = &cause, .count = 1U}, .glare = {.tint = {.x = 1.0F, .y = 1.0F, .z = 1.0F}}, .strength = 1.0F, .size = 1.0F};
                }},
        .given = {{.role = imaging_glare_role_scene, .content = evenly(card)}},
        .wanted = imaging_glare_role_picture,
        .expected = unchanged(card)
    };
}

auto flared(auto configure) {
    return [configure](const benchmark::State& state) -> Work {
        const auto [width, height] = extent_of(state);
        return {
            .plan =
                {imaging_flare_plan,
                    imaging_lamp{.anchor = {.position = {0.4F * static_cast<float>(width), 0.3F * static_cast<float>(height)}}, .light = {.x = 40.0F, .y = 36.0F, .z = 30.0F}, .radius = 0.01F},
                    [configure](const imaging_lamp& lamp) -> imaging_flare_scene {
                        auto flare = imaging_flare_scene_classic.flare;
                        flare.lens.focus = {.focal_length = 0.0995F, .f_number = 5.0F, .sensor_height = 0.05F, .distance = 100.0F};
                        imaging_flare_scene scene{
                            .flare = flare,
                            .lamps = {.first = &lamp, .count = 1U},
                            .size = imaging_flare_scene_classic.size,
                            .threshold = imaging_flare_scene_classic.threshold,
                            .knee = imaging_flare_scene_classic.knee
                        };
                        configure(scene, lamp);
                        return scene;
                    }},
            .given = {{.role = imaging_flare_role_source, .content = evenly(card)}},
            .wanted = imaging_flare_role_light,
            .expected = [](std::span<const Texel> texels) static { return mean_of(texels) > 0.0; }
        };
    };
}

auto sensed(const benchmark::State& state) -> Work {
    auto capture = imaging_sensor_capture_full_frame;
    capture.sensor.filter = static_cast<imaging_sensor_filter>(state.range(2));
    capture.rows = extent_of(state).height;
    capture.working = shading_color_gamut_rec709;
    return {
        .plan = {imaging_sensor_plan, capture},
        .given = {{.role = imaging_sensor_role_scene, .content = evenly(card)}},
        .wanted = imaging_sensor_role_picture,
        .expected = [](std::span<const Texel> texels) static { return std::abs(mean_of(texels) - 0.18) < 0.01; }
    };
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_camera() -> void {
    const Parameter details{.name = "highlight_detail", .values = highlight_details};
    const Parameter taps{.name = "taps", .values = exposure_taps};
    register_plan("imaging/defocus/hand_over_ground", hand_over_ground, frame, Parameter{.name = "limit", .values = blur_limits});
    register_plan("imaging/defocus/watchmaker", std::bind_back(watchmaker, 0.35F), frames, details);
    register_plan("imaging/defocus/in_focus", std::bind_back(watchmaker, 2.0F), delivery, Parameter{.name = "highlight_detail", .values = std::span{highlight_details}.first(1U)});
    register_plan("imaging/motion_blur/walkers", walkers, frame, taps);
    register_plan("imaging/motion_blur/panned", panned, frame, taps);
    register_plan("imaging/diffraction/dusty", starred, star);
    register_plan("imaging/camera/glare", glowing, frame, Parameter{.name = "reach", .values = glare_reaches});
    register_plan("imaging/camera/flare", flared([](imaging_flare_scene& scene, const imaging_lamp&) static { scene.elements = imaging_flare_scene_classic.elements; }), frame);
    register_plan("imaging/camera/reflections", flared([](imaging_flare_scene& scene, const imaging_lamp&) static { scene.glass = imaging_lens_prescription_double_gauss; }), frame);
    register_plan("imaging/camera/ghosts",
        flared([](imaging_flare_scene& scene, const imaging_lamp&) static { scene.ghosts = {.count = 32U, .sizes = {-1.0F, 0.5F}, .softness = {0.002F, 0.02F}, .modulation = 0.35F, .shift = 0.01F}; }),
        frame);
    register_plan("imaging/camera/shafts",
        flared([](imaging_flare_scene& scene, const imaging_lamp& lamp) static {
            scene.shafts = {.lamp = lamp, .light = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .reach = 0.65F, .density = 1.0F, .falloff = 1.0F, .jitter = 0.5F, .samples = 32U, .shade = 0.2F, .seed = specks};
        }),
        frame);
    register_plan("imaging/camera/sensor", sensed, frame, Parameter{.name = "filter", .values = filters});
}

}
