#include "foreground.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "foreground.hpp"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/imaging/filters/guided.h"
#include "graphics/imaging/filters/guided.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/color/spaces.h"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::around;
using scheduling::as_role;
using scheduling::every;
using scheduling::forgetting;
using scheduling::includes;
using scheduling::Kept;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::supplies;
using scheduling::until_faded;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto coverage(Plan& plan, const imaging_foreground& settings, float side, Resource picture, Resource matte) -> Resource {
    constexpr auto half_digits = 11.0;
    constexpr auto windows = 2.4F;
    const bool lasts = settings.half_life > 0.0F;
    const auto share = lasts ? std::exp2(-settings.interval / settings.half_life) : 0.0F;
    const auto reach = settings.reach * side;
    const auto found = [&] {
        const auto content = as_role(imaging_foreground_role_coverage, plan.picture(lasts || !plan.wants(imaging_foreground_role_coverage) ? scheduling_format_r16_float : scheduling_format_any));
        const auto kept = lasts ? plan.kept(imaging_foreground_role_coverage, forgetting(content, until_faded(double{share}, half_digits)))
                                : Kept{.previous = Resource::none, .next = plan.result(imaging_foreground_role_coverage, content)};
        const Matte_fit fit{
            .guide = {},
            .reach = reach,
            .window = windows * reach,
            .tolerance = settings.tolerance,
            .subject = settings.subject,
            .backdrop = settings.backdrop,
            .behind = settings.behind,
            .kept = share,
            .interval = settings.interval,
            .motion = settings.motion
        };
        fit_coverage(plan,
            fit,
            {.picture = picture, .matte = matte, .before = kept.previous, .motion = plan.supplied(imaging_foreground_role_motion, any_size(plan.picture(scheduling_format_any)))},
            kept.next);
        return kept.next;
    };
    return lasts || settings.reach > 0.0F || settings.behind != 0U || plan.wants(imaging_foreground_role_coverage) ? found() : matte;
}

auto parted(Plan& plan, const imaging_foreground& settings, const scheduling_request& request, Resource picture, Resource matte, const scheduling_resource& cutout) -> std::vector<Resource> {
    constexpr auto coarse_level = 5U;
    constexpr scheduling_pass estimate{.function = "imaging_foreground_estimate"};
    const auto light = plan.picture(scheduling_format_rgba32_float);
    const auto sweeps = std::views::indices(static_cast<std::uint32_t>(std::bit_width(std::max(request.width, request.height))))
                        | std::views::reverse
                        | std::views::transform([&](std::uint32_t level) { return std::views::repeat(level, level > coarse_level ? 3U * settings.sweeps : settings.sweeps); })
                        | std::views::join
                        | std::ranges::to<std::vector>();
    const auto reads = [&](const std::vector<Resource>& held) { return Reads{.resources = {picture, matte, held[0], held[1]}, .records = {Record{settings}}}; };
    const auto last = std::ranges::fold_left(sweeps | std::views::take(sweeps.size() - 1U), std::vector(2UZ, Resource::none), [&](const std::vector<Resource>& held, std::uint32_t level) {
        const auto smaller = level_of(light, level);
        return plan.run(estimate, std::array{smaller, smaller, scheduling_resource{}}, reads(held));
    });
    return plan.run(estimate, std::array{as_role(imaging_foreground_role_subject, light), as_role(imaging_foreground_role_backdrop, light), cutout}, reads(last));
}

auto compose(Plan& plan, const imaging_foreground& settings, float side, Resource backdrop, Resource cutout) -> void {
    const auto light = plan.picture(scheduling_format_rgba16_float);
    const auto scene = plan.required(imaging_foreground_role_scene, any_size(plan.picture(scheduling_format_any)));
    const auto level = std::max(imaging_downsample_level(0.5F * settings.spread * side) - 1.0F, 0.0F);
    const auto exchanged = [&] {
        const auto change = plan.run({.function = "imaging_foreground_exchange"}, light, {.resources = {backdrop, cutout, scene}});
        return downsampled(plan, change, scheduling::halved(light), static_cast<std::uint32_t>(std::ceil(level)) + 1U);
    };
    plan.output({.function = "imaging_foreground_compose"},
        as_role(imaging_foreground_role_composed, plan.picture(scheduling_format_any)),
        {.resources = {cutout, scene, settings.spill > 0.0F ? exchanged() : Resource::none}, .records = {Record{Scene_light{.spill = settings.spill, .level = level}}}});
}

auto planned(const imaging_foreground& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto fits = [&] { return settings.reach > 0.0F ? within_limits(settings, settings.tolerance, settings.subject, settings.backdrop) : std::expected<void, scheduling_refusal>{}; };
    return every(within_limits(settings, settings.smoothness, settings.edge_weight, settings.sweeps, settings.reach, settings.half_life, settings.interval, settings.spill, settings.spread),
        supplies(request, imaging_foreground_role_scene, "scene", includes(request.wanted, imaging_foreground_role_composed)))
        .and_then(fits)
        .transform([&] {
            Plan plan{request, imaging_foreground_role_cutout};
            const auto side = static_cast<float>(std::min(request.width, request.height));
            const auto any = plan.picture(scheduling_format_any);
            const bool shown = plan.wants(imaging_foreground_role_cutout);
            const bool needed = shown || plan.wants(imaging_foreground_role_composed);
            const auto picture = plan.required(imaging_foreground_role_picture, any);
            const auto matte = coverage(plan, settings, side, picture, plan.required(imaging_foreground_role_matte, any));
            const auto cutout = needed ? as_role(imaging_foreground_role_cutout, shown ? any : plan.picture(scheduling_format_rgba16_float)) : scheduling_resource{};
            const auto parts = parted(plan, settings, request, picture, matte, cutout);
            compose(plan, settings, side, parts[1], parts[2]);
            return plan;
        });
}

}

auto fit_coverage(Plan& plan, Matte_fit fit, const Matte_pictures& pictures, Resource coverage) -> void {
    constexpr auto cells = 16U;
    fit.guide = {.light = {.rgb = {rec709_gamut.to_xyz.c0.y, rec709_gamut.to_xyz.c1.y, rec709_gamut.to_xyz.c2.y}}, .color = 1.0F, .black = 0.0F};
    const auto window = static_cast<std::uint32_t>(std::max(fit.window, 1.0F));
    const auto reduction = std::max(window / cells, 1U);
    const auto whole = plan.picture(scheduling_format_rg16_float);
    const auto fitted = [&] {
        const auto step = std::clamp(static_cast<std::uint32_t>(fit.reach), 1U, reduction);
        auto content = scheduling::plane(whole.format, 1U + (whole.extent[0] - 1U) / step, 1U + (whole.extent[1] - 1U) / step);
        content.step = step;
        const auto certainty = plan.run({.function = "imaging_matte_certainty"},
            content,
            {.resources = {pictures.picture, pictures.matte}, .records = {Record{fit}}, .reach = std::vector(2UZ, around(scheduling::texels(fit.reach + static_cast<float>(step))))});
        const imaging_guided_filter filter{.guide = fit.guide, .tolerance = 0.0F, .radius = window, .reduction = reduction, .scalar = 1U};
        return std::array{certainty, guided_sums(plan, filter, {.picture = pictures.matte, .guide = pictures.picture, .weights = certainty})};
    };
    const auto [certainty, sums] = fit.reach > 0.0F ? fitted() : std::array{Resource::none, Resource::none};
    plan.update({.function = "imaging_matte_coverage", .grid = {whole.extent[0], whole.extent[1], 1U}, .cut = scheduling_axis_flags_all},
        coverage,
        {.resources = {pictures.picture, pictures.matte, certainty, sums, pictures.before, pictures.motion},
            .records = {Record{fit}},
            .reach = std::vector(pictures.before == Resource::none ? 6UZ : 0UZ, around(1U))},
        scheduling_access_written);
}

extern "C" auto imaging_foreground_plan(const imaging_foreground* foreground, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*foreground, *request); }, storage, size, refusal);
}

}
