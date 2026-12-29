#include "graphics/shading/camera.h"

#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "data/parameters/vectors.h"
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
constexpr std::array<std::int64_t, 3> highlight_details{0, 32, 64};
constexpr std::array<std::int64_t, 2> exposure_taps{16, 64};
constexpr std::array<std::int64_t, 2> glare_reaches{5, 100};
constexpr std::array<std::int64_t, 2> blur_limits{2, 8};
constexpr std::array<std::int64_t, 3> filters{imaging_sensor_filter_bayer, imaging_sensor_filter_x_trans, imaging_sensor_filter_layered};
constexpr shading_random_seed specks{.seed = 7, .draw = 1024U, .stream = 1U};
constexpr auto card = Texel::of(0.18F, 0.18F, 0.18F);
constexpr auto ground = Texel::of(0.5F, 0.25F, 1.0F);

// --- [TYPES] ---------------------------------------------------------------------------

enum class Flare_part : std::uint8_t { drawn, traced, copied, shafts };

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
    const imaging_defocus defocus{
        .lens =
            {.pupil = {.iris = {.blades = 9, .roundness = 0.3F, .squeeze = 1.0F, .circumradius = imaging_iris_circumradius(9, 0.3F)}, .barrel = 0.2F},
                .glass = {.rings = 9.0F, .ring_depth = 0.2F, .dust = 0.04F, .speck = 0.03F, .seed = specks}},
        .strength = {1.0F, 1.0F},
        .channel_scale = {1.0F, 1.0F, 1.0F, 1.0F},
        .limit = 0.1F,
        .detail = 6.0F,
        .highlight_detail = static_cast<float>(state.range(2)),
        .border = shading_texture_wrap_clamp
    };
    return {
        .plan = {imaging_defocus_plan, imaging_defocus_shot{.fields = nullptr, .defocus = defocus}},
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
    return {
        .plan =
            {imaging_defocus_plan,
                imaging_defocus_shot{
                    .fields = nullptr,
                    .defocus =
                        {.lens =
                                {.projection = {.kind = shading_camera_projection_rectilinear, .width = extent.width, .height = extent.height, .size = {2.0F, 2.0F}},
                                    .focus = {.focal_length = 0.085F, .f_number = 1.4F, .sensor_height = 0.024F, .distance = 2.0F},
                                    .pupil = {.iris = {.blades = 9, .roundness = 0.5F, .squeeze = 1.0F, .circumradius = 1.0F}, .barrel = 0.5F}},
                            .strength = {1.0F, 1.0F},
                            .channel_scale = {1.0F, 1.0F, 1.0F, 1.0F},
                            .limit = 0.01F * static_cast<float>(state.range(2)),
                            .detail = 8.0F,
                            .border = shading_texture_wrap_clamp}
                }},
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

auto walkers(const benchmark::State& state) -> Work {
    const auto [width, height] = extent_of(state);
    const auto walks = [width, height](std::uint32_t x, std::uint32_t y) { return y > height / 3U && 8U * x / width % 2U == 1U; };
    const auto pace = 0.04F * static_cast<float>(height);
    return {
        .plan =
            {imaging_motion_blur_plan,
                imaging_motion_blur_scene{
                    .blur =
                        {.shutter = {.seconds = 0.5F},
                            .motion = shading_motion_field_displacement(0.5F),
                            .depth = {.scale = 1.0F},
                            .light = {0.0F, 1.0F},
                            .discontinuity = 0.5F,
                            .reach = 0.1F,
                            .taps = static_cast<std::uint32_t>(state.range(2))}
                }},
        .given =
            {{.role = imaging_motion_blur_role_scene, .content = evenly(ground)},
                {.role = imaging_motion_blur_role_motion, .content = [walks, pace](std::uint32_t x, std::uint32_t y) { return Texel::of(walks(x, y) ? pace : 0.0F, 0.0F, 1.0F); }},
                {.role = imaging_motion_blur_role_depth, .content = [walks](std::uint32_t x, std::uint32_t y) { return Texel::of(walks(x, y) ? 3.0F : 10.0F, 0.0F, 0.0F); }}},
        .wanted = imaging_motion_blur_role_picture,
        .expected = unchanged(ground)
    };
}

auto panned(const benchmark::State& state) -> Work {
    struct Exposure {
        std::vector<packed_float4x4> poses;
        imaging_motion_blur_scene scene;
    };

    constexpr auto poses = 9U;
    const auto [width, height] = extent_of(state);
    const auto turned = [lens = shading_camera_lens{.kind = shading_camera_projection_rectilinear, .width = width, .height = height, .size = {2.0F, 2.0F}}](std::uint32_t pose) {
        const auto half = 0.01F * static_cast<float>(pose);
        return imaging_camera_turned(lens, packed_quaternion{0.0F, std::sin(half), 0.0F, std::cos(half)});
    };
    const auto exposure = std::make_shared<Exposure>(Exposure{.poses = std::views::indices(poses) | std::views::transform(turned) | std::ranges::to<std::vector>()});
    exposure->scene = {
        .blur = {.shutter = {.seconds = 0.5F}, .light = {0.0F, 1.0F}, .discontinuity = 0.5F, .reach = 0.1F, .taps = static_cast<std::uint32_t>(state.range(2)), .poses = poses},
        .poses = exposure->poses.data()
    };
    return {
        .plan = {imaging_motion_blur_plan, std::shared_ptr<const imaging_motion_blur_scene>{exposure, &exposure->scene}},
        .given = {{.role = imaging_motion_blur_role_scene, .content = evenly(ground)}},
        .wanted = imaging_motion_blur_role_picture,
        .expected = unchanged(ground)
    };
}

auto glowing(const benchmark::State& state) -> Work {
    struct Spread {
        imaging_glare_cause cause;
        imaging_glare_scene scene;
    };

    const auto reach = 0.01F * static_cast<float>(state.range(2));
    const auto spread = std::make_shared<Spread>(Spread{
        .cause = {.kind = imaging_glare_kind_halo, .halo = {.share = {.x = 0.12F, .y = 0.1F, .z = 0.08F}, .reach = {.x = reach, .y = reach, .z = reach}, .core = 0.001F, .falloff = 0.25F}},
        .scene = {.glare = {.tint = {.x = 1.0F, .y = 1.0F, .z = 1.0F}}, .strength = 1.0F, .size = 1.0F}
    });
    spread->scene.causes = {.first = &spread->cause, .count = 1U};
    return {
        .plan = {imaging_glare_plan, std::shared_ptr<const imaging_glare_scene>{spread, &spread->scene}},
        .given = {{.role = imaging_glare_role_scene, .content = evenly(card)}},
        .wanted = imaging_glare_role_picture,
        .expected = unchanged(card)
    };
}

auto flared(const benchmark::State& state, Flare_part part) -> Work {
    struct Lit {
        imaging_lamp lamp;
        imaging_flare_scene scene;
    };

    const auto [width, height] = extent_of(state);
    const auto lit = std::make_shared<Lit>(
        Lit{.lamp = {.anchor = {.position = {0.4F * static_cast<float>(width), 0.3F * static_cast<float>(height)}}, .light = {.x = 40.0F, .y = 36.0F, .z = 30.0F}, .radius = 0.01F},
            .scene = imaging_flare_scene_classic});
    lit->scene.lamps = {.first = &lit->lamp, .count = 1U};
    lit->scene.flare.lens.focus = {.focal_length = 0.0995F, .f_number = 5.0F, .sensor_height = 0.05F, .distance = 100.0F};
    lit->scene.elements = part == Flare_part::drawn ? imaging_flare_scene_classic.elements : imaging_flare_element_rows{};
    lit->scene.glass = part == Flare_part::traced ? imaging_lens_prescription_double_gauss : imaging_lens_prescription{};
    lit->scene.ghosts =
        part == Flare_part::copied ? imaging_ghost_copies{.count = 32U, .sizes = {-1.0F, 0.5F}, .softness = {0.002F, 0.02F}, .modulation = 0.35F, .shift = 0.01F} : imaging_ghost_copies{};
    lit->scene.shafts =
        part == Flare_part::shafts
            ? imaging_shafts{.lamp = lit->lamp, .light = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .reach = 0.65F, .density = 1.0F, .falloff = 1.0F, .jitter = 0.5F, .samples = 32U, .shade = 0.2F, .seed = specks}
            : imaging_shafts{};
    return {
        .plan = {imaging_flare_plan, std::shared_ptr<const imaging_flare_scene>{lit, &lit->scene}},
        .given = {{.role = imaging_flare_role_source, .content = evenly(card)}},
        .wanted = imaging_flare_role_light,
        .expected = [](std::span<const Texel> texels) static { return mean_of(texels) > 0.0; }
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
    const auto frame = std::span{frames}.first(1U);
    const Parameter details{.name = "highlight_detail", .values = highlight_details};
    const Parameter taps{.name = "taps", .values = exposure_taps};
    register_plan("imaging/defocus/hand_over_ground", hand_over_ground, frame, Parameter{.name = "limit", .values = blur_limits});
    register_plan("imaging/defocus/watchmaker", std::bind_back(watchmaker, 0.35F), frames, details);
    register_plan("imaging/defocus/in_focus", std::bind_back(watchmaker, 2.0F), std::span{frames}.last(1U), Parameter{.name = "highlight_detail", .values = std::span{highlight_details}.first(1U)});
    register_plan("imaging/motion_blur/walkers", walkers, frame, taps);
    register_plan("imaging/motion_blur/panned", panned, frame, taps);
    register_plan("imaging/diffraction/dusty", starred, star);
    register_plan("imaging/camera/glare", glowing, frame, Parameter{.name = "reach", .values = glare_reaches});
    register_plan("imaging/camera/flare", std::bind_back(flared, Flare_part::drawn), frame);
    register_plan("imaging/camera/reflections", std::bind_back(flared, Flare_part::traced), frame);
    register_plan("imaging/camera/ghosts", std::bind_back(flared, Flare_part::copied), frame);
    register_plan("imaging/camera/shafts", std::bind_back(flared, Flare_part::shafts), frame);
    register_plan("imaging/camera/sensor", sensed, frame, Parameter{.name = "filter", .values = filters});
}

}
