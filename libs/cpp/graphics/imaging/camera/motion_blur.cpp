#include "motion_blur.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "exposure.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "motion_blur.hpp"

namespace graphics::imaging {

namespace {

using data::outcomes::borrowed;
using scheduling::any_size;
using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::texels;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal_packed_float4x4 still_camera{.rows = {{1.0F, 0.0F, 0.0F, 0.0F}, {0.0F, 1.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto whole_of(const imaging_motion_blur_scene& scene, const scheduling_request& request) -> metal_grid_origin {
    return scene.whole.x > 0U && scene.whole.y > 0U ? scene.whole : metal_grid_origin{.x = request.width, .y = request.height};
}

auto accepted(const imaging_motion_blur_scene& scene, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    const auto& blur = scene.blur;
    const auto whole = whole_of(scene, request);
    return every(within_limits(scene, blur.taps, blur.reach, blur.shutter.seconds),
        within("origin.x", scene.origin.x, 0.0, static_cast<double>(whole.x) - request.width),
        within("origin.y", scene.origin.y, 0.0, static_cast<double>(whole.y) - request.height),
        within("blur.light", blur.light.x, 0.0, blur.light.y),
        within("blur.poses", blur.poses, 0.0, scene.poses != nullptr ? greatest_finite : 0.0));
}

auto turned_away(const metal_packed_float4x4& pose, const imaging_motion_tiles& tiles) -> float {
    constexpr auto places = 5U;
    const auto& [right, down, forward, corner] = pose.rows;
    const auto moved = [&](std::uint32_t index) {
        const auto x = static_cast<float>(tiles.origin.x) + static_cast<float>(tiles.width * (index % places)) / static_cast<float>(places - 1U);
        const auto y = static_cast<float>(tiles.origin.y) + static_cast<float>(tiles.height * (index / places)) / static_cast<float>(places - 1U);
        const auto depth = x * right.w + y * down.w + corner.w;
        const auto away = std::hypot((x * right.x + y * down.x + corner.x) / depth - x, (x * right.y + y * down.y + corner.y) / depth - y);
        return depth > 0.0F ? away : std::numeric_limits<float>::infinity();
    };
    return std::ranges::max(std::views::indices(places * places) | std::views::transform(moved));
}

auto read_around(const imaging_motion_blur_scene& scene, const imaging_motion_tiles& tiles) -> std::vector<Reach> {
    constexpr float filter = 2.0F;
    const auto away =
        std::ranges::fold_left(borrowed(scene.poses, scene.blur.poses) | std::views::transform([&](const metal_packed_float4x4& pose) { return turned_away(pose, tiles); }), 0.0F, std::ranges::max);
    const auto around = [](float pixels) static { return Reach{.across = texels(pixels), .down = texels(pixels)}; };
    const auto followed = around(away + tiles.reach + filter);
    return scene.blur.motion.moment == 0.0F ? std::vector{followed, followed, around(away + static_cast<float>(tiles.tile)), followed} : std::vector<Reach>{};
}

auto planned(const imaging_motion_blur_scene& scene, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return accepted(scene, request).transform([&] {
        Plan plan{request, imaging_motion_blur_role_picture};
        const auto any = plan.picture(scheduling_format_any);
        const auto whole = whole_of(scene, request);
        auto tiles = imaging_motion_tiled(imaging_shutter_span(scene.blur.shutter, scene.blur.light), scene.blur.reach * static_cast<float>(std::min(whole.x, whole.y)), request.width, request.height);
        tiles.origin = scene.origin;
        tiles.whole = whole;
        const auto motion = plan.supplied(imaging_motion_blur_role_motion, any_size(any));
        const auto choices = motion != Resource::none ? motion_choices(plan, scene.blur.motion, tiles, motion) : Resource::none;
        plan.output({.function = "imaging_motion_blur_expose", .weight = static_cast<float>(scene.blur.taps)},
            as_role(imaging_motion_blur_role_picture, any),
            {.resources =
                    {plan.required(imaging_motion_blur_role_scene, any),
                        motion,
                        choices,
                        plan.supplied(imaging_motion_blur_role_depth),
                        plan.supplied(imaging_motion_blur_role_behind),
                        plan.supplied(imaging_motion_blur_role_exposed)},
                .records = {Record{scene.blur}, scene.blur.poses > 0U ? Record{tiles, borrowed(scene.poses, scene.blur.poses)} : Record{tiles, still_camera}},
                .reach = read_around(scene, tiles)});
        return plan;
    });
}

}

extern "C" auto imaging_motion_blur_plan(const imaging_motion_blur_scene* scene, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*scene, *request); }, storage, size, refusal);
}

}
