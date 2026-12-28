#include "blur.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <utility>

#include "downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto restrained_levels = 2U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Pictures {
    Resource scene;
    Resource share;
    scheduling_resource light;
    scheduling_resource finished;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto pictures(Plan& plan, const scheduling_request& request) -> Pictures {
    const auto any = plane(scheduling_format_any, request.width, request.height);
    return {
        .scene = plan.supplied(imaging_blur_role_scene, any),
        .share = plan.supplied(imaging_blur_role_share, any),
        .light = plane(scheduling_format_rgba16_float, request.width, request.height),
        .finished = as_role(imaging_blur_role_picture, any)
    };
}

auto carried(const Imaging_blur_frame& frame, double reach) -> std::expected<void, scheduling_refusal> {
    return within("frame.pixel", frame.pixel, std::numeric_limits<float>::min(), unbounded).and_then([&] { return within("radius", reach, 0.0, unbounded); });
}

// --- [LEVELS]

auto levels_across(double gap) -> std::uint32_t { return gap > 1.0 ? static_cast<std::uint32_t>(std::min(std::ceil(std::log2(gap)), 31.0)) + 1U : 1U; }

auto softened(Plan& plan, const Pictures& held, Resource picture, double gap, float restraint) -> Resource {
    const auto levels = levels_across(gap);
    return levels > 1U ? downsampled(plan, picture, held.light, levels, restrained_levels, restraint) : picture;
}

auto widest_gap(const Imaging_blur& blur, const Imaging_blur_frame& frame) -> double {
    const auto wide = std::abs(double{blur.radius.x}) / double{frame.pixel};
    const auto narrow = std::abs(double{blur.radius.y}) / double{frame.pixel};
    const auto reads = static_cast<double>(frame.reads);
    return imaging_blur_round(blur) ? double{blur.softness} * wide / double{imaging_blur_least_rest}
           : narrow == 0.0          ? wide / std::max(std::floor((reads - 1.0) / 2.0), 1.0)
                                    : std::sqrt(std::numbers::pi * wide * narrow / std::max(reads, 1.0));
}

// --- [PLANS]

auto line(Imaging_blur blur, float radius, float turn) -> Imaging_blur {
    blur.radius = {radius, 0.0F};
    blur.angle += turn;
    return blur;
}

auto planned(const Imaging_blur& blur, const Imaging_blur_frame& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_blur_role_picture};
    const auto wide = std::abs(blur.radius.x);
    const auto narrow = std::abs(blur.radius.y);
    return carried(frame, std::hypot(double{wide}, double{narrow})).transform([&] {
        const auto held = pictures(plan, request);
        const auto opening = blur.opening == imaging_blur_opening_picture ? plan.supplied(imaging_blur_role_opening, plane(scheduling_format_any, request.width, request.height)) : Resource::none;
        const auto blurred = [&](const Imaging_blur& pass, Resource picture, const scheduling_resource& output) {
            return plan.run({.function = "imaging_blur"},
                output,
                {.resources = {softened(plan, held, picture, widest_gap(pass, frame), pass.steadiness), held.share, opening}, .records = {Record{frame}, Record{pass}}});
        };
        const auto in_lines = [&] { return blurred(line(blur, narrow, std::numbers::pi_v<float> / 2.0F), blurred(line(blur, wide, 0.0F), held.scene, held.light), held.finished); };
        const auto separable = blur.opening == imaging_blur_opening_even && blur.softness <= imaging_blur_separable_softness && !imaging_blur_round(blur);
        separable&& narrow > 0.0F ? in_lines() : blurred(blur, held.scene, held.finished);
        return std::move(plan);
    });
}

auto planned(const Imaging_path_blur& blur, const motion_field* motion, const Imaging_blur_frame& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_blur_role_picture};
    const auto stated = std::hypot(double{blur.travel.x}, double{blur.travel.y}) + std::abs(double{blur.zoom}) + std::abs(double{blur.spin});
    return carried(frame, stated).transform([&] {
        const auto held = pictures(plan, request);
        const auto follows = motion != nullptr && blur.seconds > 0.0F;
        const auto followed = follows ? std::hypot(static_cast<double>(request.width), static_cast<double>(request.height)) : 0.0;
        const auto gap = (2.0 * stated / double{frame.pixel} + followed) / std::max(static_cast<double>(frame.reads), 1.0);
        const auto moved = follows ? plan.supplied(imaging_blur_role_motion, plane(scheduling_format_any, request.width, request.height)) : Resource::none;
        plan.run({.function = "imaging_path_blur"},
            held.finished,
            {.resources = {softened(plan, held, held.scene, gap, 0.0F), held.share, moved}, .records = {Record{frame}, Record{blur}, follows ? Record{*motion} : Record{}}});
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_blur_plan(const Imaging_blur* blur, const Imaging_blur_frame* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal)
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*blur, *frame, *request); }, storage, size, refusal);
}

extern "C" auto imaging_path_blur_plan(
    const Imaging_path_blur* blur, const motion_field* motion, const Imaging_blur_frame* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal)
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*blur, motion, *frame, *request); }, storage, size, refusal);
}
