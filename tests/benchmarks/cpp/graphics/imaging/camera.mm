#include "graphics/shading/camera.h"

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
#include "graphics/shading/random/hash.h"
#include "metal/runner.hxx"

#include "workloads.hxx"

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto card = gray(0.18F);
constexpr auto ground = Texel::of(0.5F, 0.25F, 1.0F);
constexpr shading_random_seed specks{.seed = 7, .draw = 1024U, .stream = 1U};
constexpr std::array star{Extent{.width = 513U, .height = 513U}};

// --- [FIXTURES] ------------------------------------------------------------------------

auto projection(Extent extent) -> shading_camera_lens { return {.kind = shading_camera_projection_rectilinear, .width = extent.width, .height = extent.height, .size = {2.0F, 2.0F}}; }

auto exposure(std::int64_t taps) -> imaging_motion_blur {
    return {.shutter = {.seconds = 0.5F}, .light = {0.0F, 1.0F}, .discontinuity = 0.5F, .reach = 0.1F, .taps = static_cast<std::uint32_t>(taps)};
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto hand_over_ground(Extent extent, std::int64_t limit) -> Work {
    const auto meters = [extent](std::uint32_t x, std::uint32_t y) {
        const auto across = 2.0F * static_cast<float>(x) / static_cast<float>(extent.width) - 1.0F;
        const auto down = 2.0F * static_cast<float>(y) / static_cast<float>(extent.height) - 1.0F;
        const bool hand = std::hypot(across, down - 0.5F) < 0.25F;
        return Texel::of(hand ? 0.5F : down > 0.01F ? 1.5F / down : 60000.0F, 0.0F, 0.0F);
    };
    auto defocus = imaging_defocus_portrait;
    defocus.lens = {
        .projection = projection(extent), .focus = imaging_defocus_portrait.lens.focus, .pupil = {.iris = {.blades = 9, .roundness = 0.5F, .squeeze = 1.0F, .circumradius = 1.0F}, .barrel = 0.5F}
    };
    defocus.limit = 0.01F * static_cast<float>(limit);
    defocus.highlight_detail = 0.0F;
    return preserved({imaging_defocus_plan, imaging_defocus_shot{.defocus = defocus}},
        imaging_defocus_role_scene,
        imaging_defocus_role_picture,
        ground,
        0.02F,
        Given{.role = imaging_defocus_role_depth, .content = meters});
}

auto watchmaker(Extent extent, std::int64_t detail, float sharp) -> Work {
    const auto [width, height] = extent;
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
    defocus.highlight_detail = static_cast<float>(detail);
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

auto walkers(Extent extent, std::int64_t taps) -> Work {
    const auto [width, height] = extent;
    const auto walks = [width, height](std::uint32_t x, std::uint32_t y) { return y > height / 3U && 8U * x / width % 2U == 1U; };
    const auto pace = 0.04F * static_cast<float>(height);
    auto blur = exposure(taps);
    blur.motion = shading_motion_field_displacement(blur.shutter.seconds);
    blur.depth.scale = 1.0F;
    return preserved({imaging_motion_blur_plan, imaging_motion_blur_scene{.blur = blur}},
        imaging_motion_blur_role_scene,
        imaging_motion_blur_role_picture,
        ground,
        0.02F,
        Given{.role = imaging_motion_blur_role_motion, .content = [walks, pace](std::uint32_t x, std::uint32_t y) { return Texel::of(walks(x, y) ? pace : 0.0F, 0.0F, 1.0F); }},
        Given{.role = imaging_motion_blur_role_depth, .content = [walks](std::uint32_t x, std::uint32_t y) { return Texel::of(walks(x, y) ? 3.0F : 10.0F, 0.0F, 0.0F); }});
}

auto panned(Extent extent, std::int64_t taps) -> Work {
    auto blur = exposure(taps);
    blur.poses = 9U;
    const auto turned = [lens = projection(extent)](std::uint32_t pose) {
        const auto half = 0.01F * static_cast<float>(pose);
        return imaging_camera_turned(lens, packed_quaternion{0.0F, std::sin(half), 0.0F, std::cos(half)});
    };
    return preserved({imaging_motion_blur_plan,
                         std::views::indices(blur.poses) | std::views::transform(turned) | std::ranges::to<std::vector>(),
                         [blur](const std::vector<packed_float4x4>& held) { return imaging_motion_blur_scene{.blur = blur, .poses = held.data()}; }},
        imaging_motion_blur_role_scene,
        imaging_motion_blur_role_picture,
        ground);
}

auto starred(Extent) -> Work {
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

auto glowing(Extent, std::int64_t percent) -> Work {
    const auto reach = 0.01F * static_cast<float>(percent);
    const imaging_glare_cause halo{
        .kind = imaging_glare_kind_halo, .halo = {.share = {.x = 0.12F, .y = 0.1F, .z = 0.08F}, .reach = {.x = reach, .y = reach, .z = reach}, .core = 0.001F, .falloff = 0.25F}
    };
    const auto lit = [](const imaging_glare_cause& cause) static {
        return imaging_glare_scene{.causes = {.first = &cause, .count = 1U}, .glare = {.tint = {.x = 1.0F, .y = 1.0F, .z = 1.0F}}, .strength = 1.0F, .size = 1.0F};
    };
    return preserved({imaging_glare_plan, halo, lit}, imaging_glare_role_scene, imaging_glare_role_picture, card);
}

auto flared(imaging_flare_scene scene) {
    scene.flare = imaging_flare_scene_classic.flare;
    scene.flare.lens.focus = {.focal_length = 0.0995F, .f_number = 5.0F, .sensor_height = 0.05F, .distance = 100.0F};
    scene.size = imaging_flare_scene_classic.size;
    scene.threshold = imaging_flare_scene_classic.threshold;
    scene.knee = imaging_flare_scene_classic.knee;
    return [scene](Extent extent) -> Work {
        const auto [width, height] = extent;
        const imaging_lamp lamp{.anchor = {.position = {0.4F * static_cast<float>(width), 0.3F * static_cast<float>(height)}}, .light = {.x = 40.0F, .y = 36.0F, .z = 30.0F}, .radius = 0.01F};
        return {
            .plan =
                {imaging_flare_plan,
                    lamp,
                    [scene](const imaging_lamp& held) {
                        auto lit = scene;
                        lit.lamps = {.first = &held, .count = 1U};
                        lit.shafts.lamp = held;
                        return lit;
                    }},
            .given = {{.role = imaging_flare_role_source, .content = evenly(card)}},
            .wanted = imaging_flare_role_light,
            .expected = [](std::span<const Texel> texels) static { return mean_of(texels) > 0.0; }
        };
    };
}

auto sensed(Extent extent, std::int64_t filter) -> Work {
    auto capture = imaging_sensor_capture_full_frame;
    capture.sensor.filter = static_cast<imaging_sensor_filter>(filter);
    capture.rows = extent.height;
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
    const Parameter details{.name = "highlight_detail", .values = {0, 32, imaging_defocus_detail_limit}};
    const Parameter taps{.name = "taps", .values = {16, 64}};
    register_plan("imaging/defocus/hand_over_ground", hand_over_ground, frame, Parameter{.name = "limit", .values = {2, 8}});
    register_plan("imaging/defocus/watchmaker", std::bind_back(watchmaker, 0.35F), frames, details);
    register_plan("imaging/defocus/in_focus", std::bind_back(watchmaker, 2.0F), delivery, Parameter{.name = details.name, .values = {details.values.front()}});
    register_plan("imaging/motion_blur/walkers", walkers, frame, taps);
    register_plan("imaging/motion_blur/panned", panned, frame, taps);
    register_plan("imaging/diffraction/dusty", starred, star);
    register_plan("imaging/camera/glare", glowing, frame, Parameter{.name = "reach", .values = {5, 100}});
    register_plan("imaging/camera/flare", flared({.elements = imaging_flare_scene_classic.elements}), frame);
    register_plan("imaging/camera/reflections", flared({.glass = imaging_lens_prescription_double_gauss}), frame);
    register_plan("imaging/camera/ghosts", flared({.ghosts = {.count = 32U, .sizes = {-1.0F, 0.5F}, .softness = {0.002F, 0.02F}, .modulation = 0.35F, .shift = 0.01F}}), frame);
    register_plan("imaging/camera/shafts",
        flared({.shafts = {.light = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .reach = 0.65F, .density = 1.0F, .falloff = 1.0F, .jitter = 0.5F, .samples = 32U, .shade = 0.2F, .seed = specks}}),
        frame);
    register_plan("imaging/camera/sensor", sensed, frame, Parameter{.name = "filter", .values = {imaging_sensor_filter_bayer, imaging_sensor_filter_x_trans, imaging_sensor_filter_layered}});
}

}
