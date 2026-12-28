#include "blur.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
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
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto unbounded = std::numeric_limits<double>::max();
constexpr auto widest_tents = 8.0;
constexpr auto widened_texels = 0.7;
constexpr auto normal_reach = 3.0;
constexpr auto reads_per_deviations = 13.5;
constexpr auto narrowest_deviation = 0.6;
constexpr auto narrowest_variance = 3.1;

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
    Resource picture{};
    motion_field field{};
    float farthest{};
};

struct Ending {
    imaging_blur_pass pass;
    scheduling_resource output;
    Resource layer;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICTURES]

auto repeats(imaging_blur_edge edge) -> bool { return edge == imaging_blur_edge_periodic || edge == imaging_blur_edge_mirror; }

auto pictures(Plan& plan, const scheduling_request& request, const imaging_blur_frame& frame, imaging_blur_edge edge, Weighing weighing) -> Pictures {
    const auto any = plane(scheduling_format_any, request.width, request.height);
    const auto between = plane(frame.exact != 0U ? scheduling_format_rgba32_float : scheduling_format_rgba16_float, request.width, request.height);
    const auto scene = plan.supplied(imaging_blur_role_scene, any);
    const imaging_blur_pass pass{
        .extent = {frame.pixel * static_cast<float>(request.width), frame.pixel * static_cast<float>(request.height)},
        .reads = std::clamp<std::uint32_t>(frame.reads, 1U, imaging_blur_most_reads),
        .edge = edge,
        .steadiness = 0.0F,
        .highlights = 0.0F,
        .primaries = frame.primaries,
        .reserved = 0U
    };
    const auto weighed = [&] {
        auto entering = pass;
        entering.steadiness = weighing.steadiness;
        entering.highlights = weighing.highlights;
        return plan.run({.function = "imaging_blur_source"}, between, {.resources = {scene}, .records = {Record{entering}}, .reach = {Reach{}}});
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

auto last(const Pictures& held) -> Ending {
    auto pass = held.pass;
    pass.steadiness = held.weighing.steadiness;
    pass.highlights = held.weighing.highlights;
    return {.pass = pass, .output = held.finished, .layer = held.layer};
}

auto carried(const imaging_blur_frame& frame, float softness, const char* control, double reach) -> std::expected<void, scheduling_refusal> {
    constexpr auto least = double{std::numeric_limits<float>::min()};
    return within("frame.pixel", frame.pixel, least, unbounded).and_then([&] { return within("blur.softness", softness, least, unbounded); }).and_then([&] {
        return within(control, reach, 0.0, unbounded);
    });
}

auto texels(double reach) -> std::uint16_t { return static_cast<std::uint16_t>(std::min(std::ceil(reach) + 2.0, 65534.0)); }

auto leveled(Plan& plan, const Pictures& held, Resource picture, float octave) -> Resource {
    const auto levels = static_cast<std::uint32_t>(std::ceil(octave)) + 1U;
    return levels > 1U ? downsampled(plan, picture, held.between, levels, 0U, 0.0F, held.pass.edge == imaging_blur_edge_periodic) : picture;
}

// --- [LINES]

auto along(Plan& plan, const Pictures& held, const imaging_path_blur& path, const Moving& moving, Resource picture, const Ending& ending, float pixel) -> Resource {
    const auto length = std::max(imaging_path_blur_length(path, moving.farthest) / pixel, 1.0F);
    const auto ratio = double{length} / static_cast<double>(ending.pass.reads);
    const auto stages = ratio <= 1.0 ? 0U : ratio <= widest_tents ? 1U : 2U;
    const auto tents = static_cast<std::uint32_t>(std::max(std::ceil(std::pow(ratio, 1.0 / std::max(stages, 1U))), 1.0));
    const auto& readout = path.shutter.readout;
    const bool placed = std::abs(path.zoom) + std::abs(path.spin) + std::abs(readout.x) + std::abs(readout.y) > 0.0F;
    const auto reached = [&](double exposures, double gap) {
        const auto along_axis = [&](float travel) { return texels(exposures * (2.0 * std::abs(double{travel}) + double{moving.farthest}) / double{pixel} + gap); };
        const Reach reach{.across = along_axis(path.travel.x), .down = along_axis(path.travel.y)};
        return placed || repeats(path.edge) ? std::vector<Reach>{} : std::vector{reach, reach, reach, Reach{}, Reach{}, reach};
    };
    const auto filled = [&](Resource finer, std::uint32_t wider) {
        auto tent = path;
        tent.shutter = {.seconds = path.shutter.seconds, .opening = 1.0F, .closing = 1.0F, .phase = 0.0F, .readout = {}};
        tent.softness = 16.0F;
        tent.dispersion = 0.0F;
        auto pass = held.pass;
        pass.reads = imaging_blur_most_reads;
        const auto gap = static_cast<float>(wider) / length;
        const auto across = 2.0F * static_cast<float>(tents);
        return plan.run({.function = "imaging_blur_along", .weight = across},
            held.between,
            {.resources = {finer, Resource::none, Resource::none, Resource::none, Resource::none, moving.picture},
                .records = {Record{pass}, Record{tent}, Record{imaging_blur_walk{.gap = gap, .tents = 1U, .stages = 0U, .reach = across * gap}}, Record{moving.field}},
                .reach = reached(double{across} * double{gap}, wider)});
    };
    const auto first = stages > 0U ? filled(picture, 1U) : Resource::none;
    const auto second = stages > 1U ? filled(first, tents) : Resource::none;
    return plan.run({.function = "imaging_blur_along", .weight = static_cast<float>(ending.pass.reads)},
        ending.output,
        {.resources = {picture, first, second, held.share, ending.layer, moving.picture},
            .records = {Record{ending.pass}, Record{path}, Record{imaging_blur_walk{.gap = 1.0F / length, .tents = tents, .stages = stages, .reach = 1.0F}}, Record{moving.field}},
            .reach = reached(0.5 + std::abs(double{path.shutter.phase}), std::pow(tents, stages))});
}

auto in_lines(Plan& plan, const Pictures& held, const imaging_blur& blur, float pixel) -> void {
    const bool crossed = imaging_blur_lines(blur) > 1U;
    const auto line = [&](std::uint32_t index, Resource picture, const Ending& ending) { return along(plan, held, imaging_blur_line(blur, index), {}, picture, ending, pixel); };
    line(crossed ? 1U : 0U, crossed ? line(0U, held.scene, {.pass = held.pass, .output = held.between, .layer = Resource::none}) : held.scene, last(held));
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

auto softened(Plan& plan, Resource levels, float octave, Resource share, const Ending& ending, const packed_float3& spread, double texel) -> void {
    const auto along_axis = [&](float variance) { return texels(normal_reach * std::sqrt(double{variance}) / texel + std::exp2(1.0 + double{std::ceil(octave)})); };
    const Reach reach{.across = along_axis(spread.x), .down = along_axis(spread.y)};
    plan.output({.function = "imaging_blur_softened"},
        ending.output,
        {.resources = {levels, share, ending.layer},
            .records = {Record{ending.pass}, Record{spread}},
            .reach = repeats(ending.pass.edge) ? std::vector<Reach>{} : std::vector{reach, Reach{}, Reach{}}});
}

auto opened(Plan& plan, const Pictures& held, const imaging_blur& blur, float pixel) -> void {
    const auto opening = blur.opening == imaging_blur_opening_picture ? plan.supplied(imaging_blur_role_opening, held.finished) : Resource::none;
    const auto spread = blur.opening == imaging_blur_opening_lens ? lens_reach(blur.pupil) : blur.opening == imaging_blur_opening_picture ? std::numbers::sqrt2_v<float> : 1.0F;
    const auto covered = 1.2F * spread * spread * std::abs(blur.radius.x * blur.radius.y) / (pixel * pixel);
    const auto window = spread_of(double{spread * blur.radius.x / pixel}, double{spread * blur.radius.y / pixel}, double{blur.angle});
    const bool placed = blur.opening == imaging_blur_opening_lens && std::abs(blur.pupil.barrel) + std::abs(blur.pupil.swirl) + std::abs(blur.pupil.coma) + std::abs(blur.pupil.astigmatism) > 0.0F;
    const auto reads = static_cast<float>(held.pass.reads);
    const auto gathered = [&](Resource share, const Ending& ending) {
        const auto most = static_cast<float>(ending.pass.reads);
        const auto octave = imaging_blur_octave(0.0F, covered, most);
        const auto along_axis = [&](float squared) { return texels(std::sqrt(double{squared}) + std::exp2(1.0 + double{std::ceil(octave)})); };
        const Reach reach{.across = along_axis(window.x), .down = along_axis(window.y)};
        return plan.run({.function = "imaging_blur_opened", .weight = most},
            ending.output,
            {.resources = {leveled(plan, held, held.scene, octave), share, ending.layer, opening},
                .records = {Record{ending.pass}, Record{blur}},
                .reach = placed || repeats(blur.edge) ? std::vector<Reach>{} : std::vector{reach, Reach{}, Reach{}, Reach{}}});
    };
    const auto affords = [&](std::uint32_t level) {
        const auto fewer = std::exp2(2.0F * static_cast<float>(level));
        return covered / fewer <= std::min(reads * fewer, static_cast<float>(imaging_blur_most_reads));
    };
    const auto reduced = [&] {
        const auto levels = std::views::indices(most_levels(held.between)) | std::views::drop(1U);
        const auto level = std::ranges::find_if(levels, affords);
        auto pass = held.pass;
        pass.reads = imaging_blur_most_reads;
        const auto output = level_of(held.between, level != levels.end() ? *level : most_levels(held.between) - 1U);
        const auto smaller = gathered(Resource::none, {.pass = pass, .output = output, .layer = Resource::none});
        auto widened = last(held);
        widened.pass.edge = repeats(blur.edge) ? blur.edge : imaging_blur_edge_clamp;
        const auto across = widened_texels * double{pass.extent.x} / output.extent[0];
        const auto down = widened_texels * double{pass.extent.y} / output.extent[1];
        softened(plan, smaller, 0.0F, Resource::none, widened, spread_of(across, down, 0.0), std::min(across, down) / widened_texels);
    };
    const auto whole = [&] { gathered(held.share, last(held)); };
    held.share != Resource::none || affords(0U) ? whole() : reduced();
}

// --- [PLANS]

auto planned(const imaging_blur_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [blur, frame] = work;
    Plan plan{request, imaging_blur_role_picture};
    const auto wide = std::abs(double{blur.radius.x});
    const auto narrow = std::abs(double{blur.radius.y});
    return carried(frame, blur.softness, "blur.radius", std::hypot(wide, narrow)).transform([&] {
        const bool even = blur.opening == imaging_blur_opening_even;
        const auto held = pictures(plan, request, frame, blur.edge, {.steadiness = blur.steadiness, .highlights = even ? 0.0F : blur.highlights});
        const auto share = deviation(blur.softness);
        const auto longest = share * std::max(wide, narrow) / double{frame.pixel};
        const auto shortest = share * std::min(wide, narrow) / double{frame.pixel};
        const auto reads = reads_per_deviations * longest * std::max(shortest, narrowest_deviation);
        const auto most = static_cast<double>(held.pass.reads);
        const bool at_once = !repeats(blur.edge) && shortest > 0.0 && reads <= most * std::max(shortest * shortest / narrowest_variance, 1.0);
        const auto around = [&] {
            const auto octave = imaging_blur_octave(static_cast<float>(shortest * shortest), static_cast<float>(reads), static_cast<float>(most));
            softened(plan, leveled(plan, held, held.scene, octave), octave, held.share, last(held), spread_of(share * wide, share * narrow, double{blur.angle}), double{frame.pixel});
        };
        const auto separable = [&] { at_once ? around() : in_lines(plan, held, blur, frame.pixel); };
        imaging_blur_lines(blur) == 0U ? opened(plan, held, blur, frame.pixel) : separable();
        return std::move(plan);
    });
}

auto planned(const imaging_path_blur_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [blur, motion, frame] = work;
    Plan plan{request, imaging_blur_role_picture};
    const bool follows = blur.shutter.seconds > 0.0F && plan.holds(imaging_blur_role_motion);
    const auto diagonal = frame.pixel * std::hypot(static_cast<float>(request.width), static_cast<float>(request.height));
    const auto farthest = follows ? std::min(blur.reach, diagonal) : 0.0F;
    return carried(frame, blur.softness, "blur.travel", double{imaging_path_blur_length(blur, farthest)}).transform([&] {
        const auto held = pictures(plan, request, frame, blur.edge, {.steadiness = blur.steadiness, .highlights = 0.0F});
        auto path = blur;
        path.shutter.seconds = follows ? blur.shutter.seconds : 0.0F;
        path.reach = farthest;
        const Moving moving{.picture = follows ? plan.supplied(imaging_blur_role_motion, held.finished) : Resource::none, .field = motion, .farthest = farthest};
        along(plan, held, path, moving, held.scene, last(held), frame.pixel);
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_blur_deviation(float softness) noexcept -> float { return static_cast<float>(graphics::imaging::deviation(softness)); }

extern "C" auto imaging_blur_plan(const imaging_blur_work* work, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*work, *request); }, storage, size, refusal);
}

extern "C" auto imaging_path_blur_plan(const imaging_path_blur_work* work, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*work, *request); }, storage, size, refusal);
}
