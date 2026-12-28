#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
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
#include "plans.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/camera/defocus.h"
#include "graphics/imaging/camera/motion_plan.h"
#include "graphics/imaging/camera/point_spread.h"
}

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> blur_limits{2, 8};
constexpr std::array<std::int64_t, 2> exposure_taps{16, 64};
constexpr std::array star_sizes{Extent{.width = 129U, .height = 129U}, Extent{.width = 513U, .height = 513U}};

// --- [TYPES] ---------------------------------------------------------------------------

struct Exposure_stage {
    std::vector<metal_packed_float4x4> poses;
    imaging_motion_blur_scene scene;
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto unchanged = [](Texel wanted) static {
    return [wanted](std::span<const Texel> texels) {
        return std::ranges::all_of(texels, [&](const Texel& texel) {
            return std::ranges::equal(texel.lanes, wanted.lanes, [](_Float16 found, _Float16 stated) { return std::abs(float{found} - float{stated}) <= 0.02F * float{stated}; });
        });
    };
};

auto defocused(Extent extent, float limit, std::function<float(std::uint32_t, std::uint32_t)> distance) -> Work {
    const auto scene = texel_of(0.5F, 0.25F, 1.0F);
    return {
        .planner = graphics::scheduling::planner_of(imaging_defocus_plan),
        .record = std::make_shared<const imaging_defocus_shot>(imaging_defocus_shot{
            .fields = nullptr,
            .defocus =
                {.lens =
                        {.projection = default_projection(extent),
                            .focus = {.focal_length = 0.085F, .f_number = 1.4F, .sensor_height = 0.024F, .distance = 2.0F},
                            .pupil = {.iris = {.blades = 9, .roundness = 0.5F, .squeeze = 1.0F, .circumradius = 1.0F}, .barrel = 0.5F}},
                    .glass = {.closing = 1.0F},
                    .strength = {1.0F, 1.0F},
                    .channel_scale = {1.0F, 1.0F, 1.0F, 1.0F},
                    .limit = limit,
                    .detail = 8.0F,
                    .border = metal_wrap_mode_code_clamp}
        }),
        .picture = imaging_defocus_role_picture,
        .given =
            {{.role = imaging_defocus_role_scene, .texel = [scene](std::uint32_t, std::uint32_t) { return scene; }},
                {.role = imaging_defocus_role_depth, .texel = [distance = std::move(distance)](std::uint32_t x, std::uint32_t y) { return texel_of(distance(x, y), 0.0F, 0.0F); }}},
        .holds = unchanged(scene)
    };
}

auto hand_over_ground(const benchmark::State& state) -> Work {
    const Extent extent = extent_of(state);
    return defocused(extent, 0.01F * static_cast<float>(state.range(2)), [extent](std::uint32_t x, std::uint32_t y) {
        const auto across = 2.0F * static_cast<float>(x) / static_cast<float>(extent.width) - 1.0F;
        const auto down = 2.0F * static_cast<float>(y) / static_cast<float>(extent.height) - 1.0F;
        const bool hand = std::hypot(across, down - 0.5F) < 0.25F;
        return hand ? 0.5F : down > 0.01F ? 1.5F / down : 60000.0F;
    });
}

auto wall_in_focus(const benchmark::State& state) -> Work {
    return defocused(extent_of(state), 0.01F * static_cast<float>(state.range(2)), [](std::uint32_t, std::uint32_t) static { return 2.0F; });
}

auto starred(float dust) {
    return [dust](const benchmark::State&) -> Work {
        return {
            .planner = graphics::scheduling::planner_of(imaging_diffraction_plan),
            .record = std::make_shared<const imaging_diffraction>(imaging_diffraction{
                .iris = {.blades = 6, .rotation = 0.2F, .roundness = 0.25F, .squeeze = 1.0F, .circumradius = 1.0F},
                .glass = {.closing = 1.0F, .dust = dust, .speck = 0.05F, .seed = default_seed(0U)},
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
        .planner = graphics::scheduling::planner_of(imaging_motion_blur_plan),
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
        .planner = graphics::scheduling::planner_of(imaging_motion_blur_plan),
        .record = std::shared_ptr<const void>{stage, &stage->scene},
        .picture = imaging_motion_blur_role_picture,
        .given = {{.role = imaging_motion_blur_role_scene, .texel = [ground](std::uint32_t, std::uint32_t) { return ground; }}},
        .holds = unchanged(ground)
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_focus(const std::expected<std::shared_ptr<Bench_context>, std::string>&) -> void {
    describe("imaging", {{"gpu_peak_bytes", {.budget = Budget::ceiling, .unit = Unit::bytes}}});
    const Parameter limits{.name = "limit", .values = blur_limits};
    sized(register_plan("imaging/defocus/hand_over_ground", hand_over_ground), resolutions, limits);
    sized(register_plan("imaging/defocus/in_focus", wall_in_focus), resolutions, limits);
    const Parameter taps{.name = "taps", .values = exposure_taps};
    sized(register_plan("imaging/motion_blur/walkers", walkers), resolutions, taps);
    sized(register_plan("imaging/motion_blur/panned", panned), resolutions, taps);
    sized(register_plan("imaging/diffraction/blades", starred(0.0F)), star_sizes);
    sized(register_plan("imaging/diffraction/dusty", starred(0.1F)), star_sizes);
}

}
