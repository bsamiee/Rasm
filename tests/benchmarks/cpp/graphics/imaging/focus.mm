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

#include "bench/metric.hpp"
#include "bench/runner.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "plans.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/camera/defocus.h"
#include "graphics/imaging/camera/point_spread.h"
}

namespace bench::imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array<std::int64_t, 2> blur_limits{2, 8};
constexpr std::array star_sizes{Extent{.width = 129U, .height = 129U}, Extent{.width = 513U, .height = 513U}};

// --- [FIXTURES] ------------------------------------------------------------------------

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
        .holds = [scene](std::span<const Texel> texels) {
            return std::ranges::all_of(texels, [&](const Texel& texel) {
                return std::ranges::equal(texel.lanes, scene.lanes, [](_Float16 found, _Float16 wanted) { return std::abs(float{found} - float{wanted}) <= 0.02F * float{wanted}; });
            });
        }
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

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_focus(const std::expected<std::shared_ptr<Bench_context>, std::string>&) -> void {
    describe("imaging", {{"gpu_peak_bytes", {.budget = Budget::ceiling, .unit = Unit::bytes}}});
    const Parameter limits{.name = "limit", .values = blur_limits};
    sized(register_plan("imaging/defocus/hand_over_ground", hand_over_ground), resolutions, limits);
    sized(register_plan("imaging/defocus/in_focus", wall_in_focus), resolutions, limits);
    sized(register_plan("imaging/diffraction/blades", starred(0.0F)), star_sizes);
    sized(register_plan("imaging/diffraction/dusty", starred(0.1F)), star_sizes);
}

}
