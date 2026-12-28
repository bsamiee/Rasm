#include "blur.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "blur.hpp"
#include "downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/motion.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto widest_tents = 8.0;
constexpr auto separable_softness = 0.6F;
constexpr auto widened_texels = 0.7F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Weighing {
    float steadiness;
    float highlights;
};

struct Pictures {
    Resource scene;
    Resource share;
    Resource layer;
    scheduling_resource between;
    scheduling_resource finished;
    imaging_blur_pass pass;
    Weighing weighing;
};

struct Moving {
    Resource picture;
    motion_field field;
    float farthest;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICTURES]

auto pictures(Plan& plan, const scheduling_request& request, const imaging_blur_frame& frame, imaging_blur_edge edge, Weighing weighing) -> Pictures {
    const auto any = plane(scheduling_format_any, request.width, request.height);
    const auto between = plane(frame.exact != 0U ? scheduling_format_rgba32_float : scheduling_format_rgba16_float, request.width, request.height);
    const auto scene = plan.supplied(imaging_blur_role_scene, any);
    const imaging_blur_pass pass{
        .extent = {frame.pixel * static_cast<float>(request.width), frame.pixel * static_cast<float>(request.height)},
        .reads = std::clamp<std::uint32_t>(frame.reads, 1U, imaging_blur_most_reads),
        .edge = edge,
        .steadiness = 0.0F,
        .highlights = 0.0F
    };
    const auto weighed = [&] {
        auto entering = pass;
        entering.steadiness = weighing.steadiness;
        entering.highlights = weighing.highlights;
        return plan.run({.function = "imaging_blur_source"}, between, {.resources = {scene}, .records = {Record{entering}}});
    };
    return {
        .scene = weighing.steadiness > 0.0F || weighing.highlights > 0.0F ? weighed() : scene,
        .share = plan.supplied(imaging_blur_role_share, any),
        .layer = edge == imaging_blur_edge_layer ? scene : Resource::none,
        .between = between,
        .finished = as_role(imaging_blur_role_picture, any),
        .pass = pass,
        .weighing = weighing
    };
}

auto ending(const Pictures& held) -> imaging_blur_pass {
    auto pass = held.pass;
    pass.steadiness = held.weighing.steadiness;
    pass.highlights = held.weighing.highlights;
    return pass;
}

auto carried(const imaging_blur_frame& frame, double reach) -> std::expected<void, scheduling_refusal> {
    return within("frame.pixel", frame.pixel, std::numeric_limits<float>::min(), unbounded).and_then([&] { return within("blur", reach, 0.0, unbounded); });
}

auto leveled(Plan& plan, const Pictures& held, Resource picture, float octave) -> Resource {
    const auto levels = static_cast<std::uint32_t>(std::ceil(octave)) + 1U;
    return levels > 1U ? downsampled(plan, picture, held.between, levels) : picture;
}

// --- [LINES]

auto along(Plan& plan, const Pictures& held, const imaging_path_blur& path, const Moving& moving, Resource picture, const imaging_blur_pass& pass, const scheduling_resource& output, float pixel)
    -> Resource {
    const auto length = std::max(imaging_path_blur_length(path, moving.farthest) / pixel, 1.0F);
    const auto ratio = double{length} / static_cast<double>(pass.reads);
    const auto stages = ratio <= 1.0 ? 0U : ratio <= widest_tents ? 1U : 2U;
    const auto tents = std::max(std::ceil(std::pow(ratio, 1.0 / std::max(stages, 1U))), 1.0);
    const auto walk_of = [&](std::uint32_t stage) {
        return imaging_blur_walk{.gap = static_cast<float>(std::pow(tents, stage)) / length, .tents = static_cast<std::uint32_t>(tents), .stages = 0U, .reach = 1.0F};
    };
    const auto field = moving.picture != Resource::none ? Record{moving.field} : Record{};
    const auto filled = [&](Resource finer, std::uint32_t stage) {
        auto tent = path;
        tent.opening = 1.0F;
        tent.closing = 1.0F;
        tent.phase = 0.0F;
        tent.softness = 16.0F;
        tent.dispersion = 0.0F;
        auto walk = walk_of(stage);
        walk.reach = 2.0F * static_cast<float>(tents) * walk.gap;
        auto between = held.pass;
        between.edge = path.edge;
        between.reads = imaging_blur_most_reads;
        return plan.run({.function = "imaging_blur_along", .weight = 2.0F * static_cast<float>(tents)},
            held.between,
            {.resources = {finer, Resource::none, Resource::none, Resource::none, Resource::none, moving.picture}, .records = {Record{between}, Record{tent}, Record{walk}, field}});
    };
    const auto first = stages > 0U ? filled(picture, 0U) : Resource::none;
    const auto second = stages > 1U ? filled(first, 1U) : Resource::none;
    auto walk = walk_of(0U);
    walk.stages = stages;
    return plan.run({.function = "imaging_blur_along", .weight = static_cast<float>(pass.reads)},
        output,
        {.resources = {picture, first, second, held.share, held.layer, moving.picture}, .records = {Record{pass}, Record{path}, Record{walk}, field}});
}

auto in_lines(Plan& plan, const Pictures& held, const imaging_blur& blur, float pixel) -> void {
    const bool upright = std::abs(blur.radius.y) > std::abs(blur.radius.x);
    const auto longer = imaging_blur_line(blur, upright ? 1U : 0U);
    const auto shorter = imaging_blur_line(blur, upright ? 0U : 1U);
    const bool crossed = std::min(std::abs(blur.radius.x), std::abs(blur.radius.y)) > 0.0F;
    const auto line = [&](const imaging_path_blur& path, Resource picture, const imaging_blur_pass& pass, const scheduling_resource& output) {
        return along(plan, held, path, {}, picture, pass, output, pixel);
    };
    line(crossed ? shorter : longer, crossed ? line(longer, held.scene, held.pass, held.between) : held.scene, ending(held), held.finished);
}

// --- [AREAS]

auto deviation(float softness) -> double {
    const auto edge = 1.0 / double{softness};
    const auto density = std::exp(-0.5 * edge * edge) * std::numbers::inv_sqrtpi * std::numbers::sqrt2 * edge;
    return double{softness} * std::sqrt(std::max(1.0 - density / std::erf(edge / std::numbers::sqrt2), 0.0));
}

auto spread_of(double wide, double narrow, double angle) -> packed_float3 {
    const auto cosine = std::cos(angle);
    const auto sine = std::sin(angle);
    const auto greater = wide * wide;
    const auto lesser = narrow * narrow;
    return {
        static_cast<float>(greater * cosine * cosine + lesser * sine * sine),
        static_cast<float>(greater * sine * sine + lesser * cosine * cosine),
        static_cast<float>((greater - lesser) * cosine * sine)
    };
}

auto softened(Plan& plan, const Pictures& held, Resource levels, const packed_float3& spread) -> void {
    plan.run({.function = "imaging_blur_softened"}, held.finished, {.resources = {levels, held.share, held.layer}, .records = {Record{ending(held)}, Record{spread}}});
}

auto opened(Plan& plan, const Pictures& held, const imaging_blur& blur, float pixel) -> void {
    const auto opening = blur.opening == imaging_blur_opening_picture ? plan.supplied(imaging_blur_role_opening, held.finished) : Resource::none;
    const auto spread = blur.opening == imaging_blur_opening_lens ? lens_reach(blur.pupil) : blur.opening == imaging_blur_opening_picture ? std::numbers::sqrt2_v<float> : 1.0F;
    const auto texels = 1.2F * spread * spread * std::abs(blur.radius.x * blur.radius.y) / (pixel * pixel);
    const auto reads = static_cast<float>(held.pass.reads);
    const auto gathered = [&](Resource picture, const imaging_blur_pass& pass, const scheduling_resource& output, Resource share, Resource layer) {
        return plan.run({.function = "imaging_blur_opened", .weight = static_cast<float>(pass.reads)},
            output,
            {.resources = {leveled(plan, held, picture, imaging_blur_octave(0.0F, texels, static_cast<float>(pass.reads))), share, layer, opening}, .records = {Record{pass}, Record{blur}}});
    };
    const auto affords = [&](std::uint32_t level) {
        const auto fewer = std::exp2(2.0F * static_cast<float>(level));
        return texels / fewer <= std::min(reads * fewer, static_cast<float>(imaging_blur_most_reads));
    };
    const auto reduced = [&] {
        const auto levels = std::views::iota(1U, most_levels(held.between));
        const auto level = std::ranges::find_if(levels, affords);
        const auto output = level_of(held.between, level != levels.end() ? *level : most_levels(held.between) - 1U);
        auto pass = held.pass;
        pass.reads = imaging_blur_most_reads;
        const auto smaller = gathered(held.scene, pass, output, Resource::none, Resource::none);
        const auto across = double{widened_texels} * double{pass.extent.x} / output.extent[0];
        const auto down = double{widened_texels} * double{pass.extent.y} / output.extent[1];
        auto last = held;
        last.pass.edge = blur.edge == imaging_blur_edge_periodic || blur.edge == imaging_blur_edge_mirror ? blur.edge : imaging_blur_edge_clamp;
        softened(plan, last, smaller, spread_of(across, down, 0.0));
    };
    const bool whole = held.share != Resource::none || affords(0U);
    whole ? static_cast<void>(gathered(held.scene, ending(held), held.finished, held.share, held.layer)) : reduced();
}

// --- [PLANS]

auto planned(const imaging_blur_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [blur, frame] = work;
    Plan plan{request, imaging_blur_role_picture};
    const auto wide = std::abs(double{blur.radius.x});
    const auto narrow = std::abs(double{blur.radius.y});
    return carried(frame, std::hypot(wide, narrow)).transform([&] {
        const bool even = blur.opening == imaging_blur_opening_even;
        const auto held = pictures(plan, request, frame, blur.edge, {.steadiness = blur.steadiness, .highlights = even ? 0.0F : blur.highlights});
        const auto share = deviation(blur.softness) / double{frame.pixel};
        const auto longest = std::max(share * std::max(wide, narrow), 0.0);
        const auto shortest = share * std::min(wide, narrow);
        const auto reads = 13.5 * longest * std::max(shortest, 0.85);
        const bool repeats = blur.edge == imaging_blur_edge_periodic || blur.edge == imaging_blur_edge_mirror;
        const bool gathers = !repeats && shortest > 0.0 && reads <= static_cast<double>(held.pass.reads) * std::max(shortest * shortest / 0.7225, 1.0);
        const auto areas = [&] {
            const auto octave = imaging_blur_octave(static_cast<float>(shortest * shortest), static_cast<float>(13.5 * longest * std::max(shortest, 0.6)), static_cast<float>(held.pass.reads));
            const auto scale = share * double{frame.pixel};
            softened(plan, held, leveled(plan, held, held.scene, octave), spread_of(scale * wide, scale * narrow, double{blur.angle}));
        };
        const auto lines = [&] { in_lines(plan, held, blur, frame.pixel); };
        const auto separable = [&] { gathers || longest == 0.0 ? areas() : lines(); };
        const bool flat = even && blur.softness > separable_softness && narrow > 0.0 && wide > 0.0;
        !even || flat ? opened(plan, held, blur, frame.pixel) : separable();
        return std::move(plan);
    });
}

auto planned(const imaging_path_blur_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [blur, motion, frame] = work;
    Plan plan{request, imaging_blur_role_picture};
    const bool follows = blur.seconds > 0.0F && plan.holds(imaging_blur_role_motion);
    const auto diagonal = frame.pixel * std::hypot(static_cast<float>(request.width), static_cast<float>(request.height));
    const auto farthest = follows ? std::min(blur.reach, diagonal) : 0.0F;
    return carried(frame, imaging_path_blur_length(blur, farthest)).transform([&] {
        const auto held = pictures(plan, request, frame, blur.edge, {.steadiness = blur.steadiness, .highlights = 0.0F});
        auto path = blur;
        path.seconds = follows ? blur.seconds : 0.0F;
        path.reach = farthest;
        const Moving moving{.picture = follows ? plan.supplied(imaging_blur_role_motion, held.finished) : Resource::none, .field = motion, .farthest = farthest};
        along(plan, held, path, moving, held.scene, ending(held), held.finished, frame.pixel);
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_blur_plan(const imaging_blur_work* work, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*work, *request); }, storage, size, refusal);
}

extern "C" auto imaging_path_blur_plan(const imaging_path_blur_work* work, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*work, *request); }, storage, size, refusal);
}
