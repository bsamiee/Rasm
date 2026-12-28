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

#include "foreground.hxx"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/imaging/filters/guided.h"
#include "graphics/imaging/filters/guided.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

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

auto shorter_side(const Plan& plan) -> float {
    const auto [width, height, _] = plan.picture(scheduling_format_any).extent;
    return static_cast<float>(std::min(width, height));
}

auto kept_share(const imaging_foreground& settings) -> float { return settings.half_life > 0.0F && settings.interval > 0.0F ? std::exp2(-settings.interval / settings.half_life) : 0.0F; }

auto coverage(Plan& plan, const imaging_foreground& settings, Resource picture, Resource matte) -> Resource {
    constexpr auto half_digits = 11.0;
    constexpr auto reaches = 2.4F;
    const auto role = imaging_foreground_role_coverage;
    const auto share = double{kept_share(settings)};
    const bool lasts = share > 0.0;
    const auto found = [&] {
        const auto content = as_role(role, plan.picture(lasts || !plan.wants(role) ? scheduling_format_r16_float : scheduling_format_any));
        const auto kept = lasts ? plan.kept(role, forgetting(content, until_faded(share, half_digits))) : Kept{.previous = Resource::none, .next = plan.result(role, content)};
        const auto motion = plan.supplied(imaging_foreground_role_motion, any_size(plan.picture(scheduling_format_any)));
        fit_coverage(plan, settings, reaches, {.picture = picture, .matte = matte, .before = kept.previous, .motion = motion}, kept.next);
        return kept.next;
    };
    return lasts || settings.reach > 0.0F || settings.behind != 0U || plan.wants(role) ? found() : matte;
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

auto compose(Plan& plan, const imaging_foreground& settings, Resource backdrop, Resource cutout) -> void {
    const auto light = plan.picture(scheduling_format_rgba16_float);
    const auto scene = plan.required(imaging_foreground_role_scene, any_size(plan.picture(scheduling_format_any)));
    const auto level = std::max(imaging_downsample_level(0.5F * settings.spread * shorter_side(plan)) - 1.0F, 0.0F);
    const auto exchanged = [&] {
        const auto change = plan.run({.function = "imaging_foreground_exchange"}, light, {.resources = {backdrop, cutout, scene}});
        return downsampled(plan, change, scheduling::halved(light), static_cast<std::uint32_t>(std::ceil(level)) + 1U);
    };
    plan.output({.function = "imaging_foreground_compose"},
        as_role(imaging_foreground_role_composed, plan.picture(scheduling_format_any)),
        {.resources = {cutout, scene, settings.spill > 0.0F ? exchanged() : Resource::none}, .records = {Record{settings}, Record{level}}});
}

auto planned(const imaging_foreground& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto fits = [&] { return settings.reach > 0.0F ? within_limits(settings, settings.tolerance, settings.subject, settings.backdrop) : std::expected<void, scheduling_refusal>{}; };
    return every(within_limits(settings, settings.smoothness, settings.edge_weight, settings.sweeps, settings.behind, settings.reach, settings.half_life, settings.spill, settings.spread),
        supplies(request, imaging_foreground_role_scene, "scene", includes(request.wanted, imaging_foreground_role_composed)))
        .and_then(fits)
        .transform([&] {
            Plan plan{request, imaging_foreground_role_cutout};
            const auto any = plan.picture(scheduling_format_any);
            const bool shown = plan.wants(imaging_foreground_role_cutout);
            const bool needed = shown || plan.wants(imaging_foreground_role_composed);
            const auto picture = plan.required(imaging_foreground_role_picture, any);
            const auto matte = coverage(plan, settings, picture, plan.required(imaging_foreground_role_matte, any));
            const auto cutout = needed ? as_role(imaging_foreground_role_cutout, shown ? any : plan.picture(scheduling_format_rgba16_float)) : scheduling_resource{};
            const auto parts = parted(plan, settings, request, picture, matte, cutout);
            compose(plan, settings, parts[1], parts[2]);
            return plan;
        });
}

}

auto fit_coverage(Plan& plan, const imaging_foreground& settings, float reaches, const Matte_pictures& pictures, Resource coverage) -> void {
    constexpr auto cells = 16.0F;
    const auto whole = plan.picture(scheduling_format_rg16_float);
    const auto reach = settings.reach * shorter_side(plan);
    const auto fitted = [&] {
        const auto window = std::max(reaches * reach, 1.0F);
        const auto reduction = static_cast<std::uint32_t>(std::max(window / cells, 1.0F));
        const auto step = std::clamp(static_cast<std::uint32_t>(reach), 1U, reduction);
        auto content = scheduling::plane(whole.format, 1U + (whole.extent[0] - 1U) / step, 1U + (whole.extent[1] - 1U) / step);
        content.step = step;
        const auto certainty = plan.run({.function = "imaging_matte_certainty"},
            content,
            {.resources = {pictures.picture, pictures.matte}, .records = {Record{reach}}, .reach = std::vector(2UZ, around(scheduling::texels(reach + static_cast<float>(step))))});
        const imaging_guided_filter filter{.guide = imaging_guide_measure_light_and_color, .tolerance = 0.0F, .radius = static_cast<std::uint32_t>(window), .reduction = reduction, .scalar = 1U};
        return std::array{certainty, guided_sums(plan, filter, {.picture = pictures.matte, .guide = pictures.picture, .weights = certainty})};
    };
    const auto [certainty, sums] = reach > 0.0F ? fitted() : std::array{Resource::none, Resource::none};
    plan.update({.function = "imaging_matte_coverage", .grid = {whole.extent[0], whole.extent[1], 1U}, .cut = scheduling_axis_flags_all},
        coverage,
        {.resources = {pictures.picture, pictures.matte, certainty, sums, pictures.before, pictures.motion},
            .records = {Record{settings}, Record{kept_share(settings)}},
            .reach = std::vector(pictures.before == Resource::none ? 6UZ : 0UZ, around(1U))},
        scheduling_access_written);
}

extern "C" auto imaging_foreground_plan(const imaging_foreground* foreground, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*foreground, *request); }, storage, size, refusal);
}

}
