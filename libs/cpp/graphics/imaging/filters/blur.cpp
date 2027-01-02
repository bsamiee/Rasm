#include "blur.h"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <expected>
#include <limits>
#include <numbers>
#include <ranges>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/imaging/motion.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/motion.h"
#include "graphics/shading/textures.h"

#include "blur.hxx"
#include "downsampling.hxx"

namespace graphics::imaging {

namespace {

using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::Resource;
using scheduling::texels;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto between_texels = 2.0;
constexpr auto widest_tents = 8.0;
constexpr auto widened_texels = 0.7;
constexpr auto normal_reach = 3.0;
constexpr auto reads_per_deviations = 13.5;
constexpr auto narrowest_deviation = 0.6;
constexpr auto narrowest_variance = 3.1;

// --- [TYPES] ---------------------------------------------------------------------------

struct Pictures {
    Resource scene;
    Resource share;
    Resource layer;
    scheduling_resource between;
    scheduling_resource finished;
    Blur_pass pass;

    auto before(std::uint32_t reads) const -> Pictures {
        return {
            .scene = scene,
            .share = share,
            .layer = Resource::none,
            .between = between,
            .finished = between,
            .pass = {.extent = pass.extent, .reads = reads, .edge = pass.edge, .primaries = pass.primaries}
        };
    }
};

struct Moving {
    Resource picture{};
    shading_motion_field field{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICTURES]

auto repeats(imaging_blur_edge edge) -> bool { return sample_wrap(edge) != shading_texture_wrap_clamp; }

auto pictures(Plan& plan, const scheduling_request& request, const imaging_blur_frame& frame, imaging_blur_edge edge, float steadiness, float highlights) -> Pictures {
    const auto any = plan.picture();
    const auto between = plan.picture(frame.exact != 0U ? scheduling_format_rgba32_float : scheduling_format_rgba16_float);
    const auto scene = plan.supplied(imaging_blur_role_scene, any);
    const Blur_pass pass{
        .extent = {frame.pixel * static_cast<float>(request.width), frame.pixel * static_cast<float>(request.height)},
        .reads = frame.reads,
        .edge = edge,
        .steadiness = steadiness,
        .highlights = highlights,
        .primaries = frame.primaries,
        .reserved = 0U
    };
    const auto weighed = [&] { return plan.run({.function = "imaging_blur_source"}, between, {.resources = {scene}, .records = {Record{pass}}, .reach = {Reach{}}}); };
    return {
        .scene = steadiness > 0.0F || highlights > 0.0F ? weighed() : scene,
        .share = plan.supplied(imaging_blur_role_share, scheduling::any_size(any)),
        .layer = edge == imaging_blur_edge_layer ? scene : Resource::none,
        .between = between,
        .finished = any,
        .pass = pass
    };
}

auto carried(const auto& work, const scheduling_request& request, scheduling::Control_name control, double reach) -> std::expected<void, scheduling_refusal> {
    return every(scheduling::sized(request),
        scheduling::supplies(request, imaging_blur_role_scene, "scene"),
        scheduling::within_limits(work, work.frame, work.blur.softness, work.blur.steadiness),
        within("frame.pixel", work.frame.pixel, least_normal, greatest_finite),
        within("blur.edge", work.blur.edge, imaging_blur_edge_transparent, imaging_blur_edge_mirror),
        within(control, reach, 0.0, greatest_finite));
}

auto leveled(Plan& plan, const Pictures& held, float octave) -> Resource {
    const auto levels = static_cast<std::uint32_t>(std::ceil(octave)) + 1U;
    const auto wrap = sample_wrap(held.pass.edge);
    return levels > 1U ? downsampled(plan, held.scene, held.between, levels, {.across = wrap, .down = wrap}) : held.scene;
}

// --- [LINES]

auto along(Plan& plan, const Pictures& held, const imaging_path_blur& path, float pixel, const Moving& moving = {}) -> Resource {
    const auto length = std::max(imaging_path_blur_length(path, path.reach) / pixel, 1.0F);
    const auto ratio = double{length} / static_cast<double>(held.pass.reads);
    const auto stages = static_cast<std::uint32_t>(ratio > 1.0) + static_cast<std::uint32_t>(ratio > widest_tents);
    const auto width = std::ceil(stages > 1U ? std::sqrt(ratio) : ratio);
    const auto tents = static_cast<std::uint32_t>(std::min(width, double{std::numeric_limits<std::uint32_t>::max()}));
    const auto& readout = path.shutter.readout;
    const bool placed = std::abs(path.zoom) + std::abs(path.spin) + std::abs(readout.x) + std::abs(readout.y) > 0.0F;
    const auto reached = [&](double exposures, double gap) {
        const auto along_axis = [&](float travel) { return texels(exposures * (2.0 * std::abs(double{travel}) + double{path.reach}) / double{pixel} + gap + between_texels); };
        const Reach reach{.across = along_axis(path.travel.x), .down = along_axis(path.travel.y)};
        return placed || repeats(path.edge) ? std::vector<Reach>{} : std::vector{reach, reach, reach, Reach{}, Reach{}, reach};
    };
    const auto filled = [&](Resource finer, std::uint32_t wider) {
        auto tent = path;
        tent.shutter = {.seconds = path.shutter.seconds, .opening = 1.0F, .closing = 1.0F, .phase = 0.0F, .readout = {}};
        tent.softness = 16.0F;
        tent.dispersion = 0.0F;
        const auto pass = held.before(imaging_blur_most_reads).pass;
        const auto gap = static_cast<float>(wider) / length;
        const auto across = 2.0F * static_cast<float>(tents);
        return plan.run({.function = "imaging_blur_along", .weight = across},
            held.between,
            {.resources = {finer, Resource::none, Resource::none, Resource::none, Resource::none, moving.picture},
                .records = {Record{pass}, Record{tent}, Record{imaging_blur_walk{.gap = gap, .tents = 1U, .stages = 0U, .reach = across * gap}}, Record{moving.field}},
                .reach = reached(double{across} * double{gap}, wider)});
    };
    const auto first = stages > 0U ? filled(held.scene, 1U) : Resource::none;
    const auto second = stages > 1U ? filled(first, tents) : Resource::none;
    return plan.run({.function = "imaging_blur_along", .weight = static_cast<float>(held.pass.reads)},
        held.finished,
        {.resources = {held.scene, first, second, held.share, held.layer, moving.picture},
            .records = {Record{held.pass}, Record{path}, Record{imaging_blur_walk{.gap = 1.0F / length, .tents = tents, .stages = stages, .reach = 1.0F}}, Record{moving.field}},
            .reach = reached(0.5 + std::abs(double{path.shutter.phase}), stages > 1U ? width * width : width)});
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
        .x = static_cast<float>(greater * cosine * cosine + lesser * sine * sine),
        .y = static_cast<float>(greater * sine * sine + lesser * cosine * cosine),
        .z = static_cast<float>((greater - lesser) * cosine * sine)
    };
}

auto reach_of(const packed_float3& spread, float octave, double scale, double texel) -> Reach {
    const auto along_axis = [&](float variance) { return texels(scale * std::sqrt(double{variance}) / texel + std::exp2(1.0 + double{std::ceil(octave)}) + between_texels); };
    return {.across = along_axis(spread.x), .down = along_axis(spread.y)};
}

auto softened(Plan& plan, const Pictures& held, float octave, const packed_float3& spread, double texel) -> Resource {
    return plan.run({.function = "imaging_blur_softened"},
        held.finished,
        {.resources = {leveled(plan, held, octave), held.share, held.layer},
            .records = {Record{held.pass}, Record{spread}},
            .reach = repeats(held.pass.edge) ? std::vector<Reach>{} : std::vector{reach_of(spread, octave, normal_reach, texel)}});
}

auto opened(Plan& plan, const Pictures& held, const imaging_blur& blur, float pixel) -> Resource {
    const auto opening = blur.opening == imaging_blur_opening_picture ? plan.supplied(imaging_blur_role_opening, scheduling::standing_whole(scheduling::any_size(held.finished))) : Resource::none;
    const auto spread = imaging_blur_spread(blur);
    const auto covered = 1.2F * spread * spread * std::abs(blur.radius.x * blur.radius.y) / (pixel * pixel);
    const auto window = spread_of(double{spread * blur.radius.x / pixel}, double{spread * blur.radius.y / pixel}, double{blur.angle});
    const bool placed = blur.opening == imaging_blur_opening_lens && std::abs(blur.pupil.barrel) + std::abs(blur.pupil.swirl) + std::abs(blur.pupil.coma) + std::abs(blur.pupil.astigmatism) > 0.0F;
    const auto reads = static_cast<float>(held.pass.reads);
    const auto gathered = [&](const Pictures& ending) {
        const auto most = static_cast<float>(ending.pass.reads);
        const auto octave = imaging_blur_octave(0.0F, covered, most);
        return plan.run({.function = "imaging_blur_opened", .weight = most},
            ending.finished,
            {.resources = {leveled(plan, ending, octave), ending.share, ending.layer, opening},
                .records = {Record{ending.pass}, Record{blur}},
                .reach = placed || repeats(blur.edge) ? std::vector<Reach>{} : std::vector{reach_of(window, octave, 1.0, 1.0)}});
    };
    const auto affords = [&](std::uint32_t level) {
        const auto fewer = std::exp2(2.0F * static_cast<float>(level));
        return covered / fewer <= std::min(reads * fewer, static_cast<float>(imaging_blur_most_reads));
    };
    const auto widened_result = [&] {
        const auto levels = std::views::indices(most_levels(held.between)) | std::views::drop(1U);
        const auto level = std::ranges::find_if(levels, affords);
        auto reduced = held.before(imaging_blur_most_reads);
        reduced.finished = level_of(held.between, level != levels.end() ? *level : most_levels(held.between) - 1U);
        auto widened = held;
        widened.scene = gathered(reduced);
        widened.pass.edge = repeats(blur.edge) ? blur.edge : imaging_blur_edge_clamp;
        const auto across = widened_texels * double{held.pass.extent.x} / reduced.finished.extent[0];
        const auto down = widened_texels * double{held.pass.extent.y} / reduced.finished.extent[1];
        return softened(plan, widened, 0.0F, spread_of(across, down, 0.0), std::min(across, down) / widened_texels);
    };
    return held.share != Resource::none || affords(0U) ? gathered(held) : widened_result();
}

// --- [PLANS]

auto planned(const imaging_blur_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [blur, frame] = work;
    const auto wide = std::abs(double{blur.radius.x});
    const auto narrow = std::abs(double{blur.radius.y});
    return every(carried(work, request, "blur.radius", std::hypot(wide, narrow)),
        scheduling::within_limits(work, blur.radius, blur.highlights),
        scheduling::finite("blur.angle", blur.angle),
        within("blur.opening", blur.opening, imaging_blur_opening_even, imaging_blur_opening_picture),
        scheduling::supplies(request, imaging_blur_role_opening, "opening", blur.opening == imaging_blur_opening_picture))
        .transform([&] {
            Plan plan{request, imaging_blur_role_picture};
            const auto held = pictures(plan, request, frame, blur.edge, blur.steadiness, blur.highlights);
            const auto lines = imaging_blur_lines(blur);
            const auto separable = [&] {
                auto final = held;
                final.scene = lines > 1U ? along(plan, held.before(held.pass.reads), imaging_blur_line(blur, 0U), frame.pixel) : held.scene;
                return along(plan, final, imaging_blur_line(blur, lines - 1U), frame.pixel);
            };
            const auto even = [&] {
                const auto share = deviation(blur.softness);
                const auto [shortest, longest] = std::minmax({share * wide / double{frame.pixel}, share * narrow / double{frame.pixel}});
                const auto reads = reads_per_deviations * longest * std::max(shortest, narrowest_deviation);
                const auto most = static_cast<double>(held.pass.reads);
                const auto variance = shortest * shortest;
                const bool at_once = shortest > 0.0 && reads <= most * std::max(variance / narrowest_variance, 1.0);
                return at_once ? softened(plan,
                                     held,
                                     imaging_blur_octave(static_cast<float>(variance), static_cast<float>(reads), static_cast<float>(most)),
                                     spread_of(share * wide, share * narrow, double{blur.angle}),
                                     double{frame.pixel})
                               : separable();
            };
            const auto linear = [&] { return lines == 1U || repeats(blur.edge) ? separable() : even(); };
            plan.deliver(imaging_blur_role_picture, lines == 0U ? opened(plan, held, blur, frame.pixel) : linear());
            return plan;
        });
}

auto planned(const imaging_path_blur_work& work, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& [blur, motion, frame] = work;
    const bool follows = blur.shutter.seconds > 0.0F && scheduling::includes(request.held, imaging_blur_role_motion);
    const auto diagonal = frame.pixel * std::hypot(static_cast<float>(request.width), static_cast<float>(request.height));
    const auto farthest = follows ? std::min(blur.reach, diagonal) : 0.0F;
    return every(carried(work, request, "blur.travel", double{imaging_path_blur_length(blur, farthest)}),
        scheduling::within_limits(work, blur.order, blur.roundness, blur.shutter, blur.dispersion),
        scheduling::finite("blur.center", blur.center),
        within("blur.reach", blur.reach, 0.0, std::numeric_limits<double>::infinity()),
        motion_span(motion, follows))
        .transform([&] {
            Plan plan{request, imaging_blur_role_picture};
            const auto held = pictures(plan, request, frame, blur.edge, blur.steadiness, 0.0F);
            auto path = blur;
            path.shutter.seconds = follows ? blur.shutter.seconds : 0.0F;
            path.reach = farthest;
            const Moving moving{.picture = follows ? plan.supplied(imaging_blur_role_motion, scheduling::any_size(plan.picture())) : Resource::none, .field = motion};
            plan.deliver(imaging_blur_role_picture, along(plan, held, path, frame.pixel, moving));
            return plan;
        });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_blur, imaging_blur_work, work)
SCHEDULING_PLAN(imaging_path_blur, imaging_path_blur_work, work)

}
