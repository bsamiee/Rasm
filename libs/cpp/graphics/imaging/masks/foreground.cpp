#include "foreground.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <tuple>
#include <vector>

#include "foreground.hxx"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/imaging/filters/guided.h"
#include "graphics/imaging/filters/guided.hxx"
#include "graphics/imaging/motion.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::around;
using scheduling::as_role;
using scheduling::every;
using scheduling::forgetting;
using scheduling::halved;
using scheduling::includes;
using scheduling::Kept;
using scheduling::Plan;
using scheduling::Reads;
using scheduling::Record;
using scheduling::Resource;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::until_faded;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shorter_side(const Plan& plan, const imaging_foreground& settings) -> float {
    const auto& [width, height, _] = plan.picture(scheduling_format_any).extent;
    return static_cast<float>(settings.whole.x > 0U && settings.whole.y > 0U ? std::min(settings.whole.x, settings.whole.y) : std::min(width, height));
}

auto kept_share(const imaging_foreground& settings) -> float { return settings.half_life > 0.0F && settings.interval > 0.0F ? std::exp2(-settings.interval / settings.half_life) : 0.0F; }

auto coverage(Plan& plan, const imaging_foreground& settings, Resource picture, Resource matte) -> Resource {
    constexpr auto half_digits = 11.0;
    constexpr auto reaches = 2.4F;
    const auto role = imaging_foreground_role_coverage;
    const auto share = double{kept_share(settings)};
    const bool lasts = share > 0.0 && settings.halvings == 0U && !plan.holds(imaging_foreground_role_previous);
    const auto found = [&] {
        const auto content = as_role(role, plan.picture(lasts || settings.halvings > 0U || !plan.wants(role) ? scheduling_format_r16_float : scheduling_format_any));
        const auto kept = lasts
                              ? plan.kept(role, forgetting(content, until_faded(share, half_digits)))
                              : Kept{.previous = share > 0.0 ? plan.supplied(imaging_foreground_role_previous, standing_whole(any_size(content))) : Resource::none, .next = plan.result(role, content)};
        const auto motion = kept.previous == Resource::none ? Resource::none : plan.supplied(imaging_foreground_role_motion, any_size(plan.picture(scheduling_format_any)));
        fit_coverage(plan, settings, reaches, {.picture = picture, .matte = matte, .before = kept.previous, .motion = motion}, kept.next);
        return kept.next;
    };
    return plan.holds(role) ? plan.required(role, plan.picture(scheduling_format_any)) : share > 0.0 || settings.reach > 0.0F || settings.behind != 0U || plan.wants(role) ? found() : matte;
}

auto padded(scheduling_resource content, std::uint32_t step) -> scheduling_resource {
    const auto rounded = [step](std::uint32_t side) { return (1U + (side - 1U) / step) * step; };
    return scheduling::plane(content.format, rounded(content.extent[0]), rounded(content.extent[1]));
}

auto parted(Plan& plan, const imaging_foreground& settings, Resource picture, Resource matte, const scheduling_resource& cutout) -> std::vector<Resource> {
    constexpr auto coarse_level = 5U;
    constexpr scheduling_pass estimate{.function = "imaging_foreground_estimate"};
    const auto light = plan.picture(scheduling_format_rgba32_float);
    const auto split = settings.halvings;
    const bool resumed = plan.holds(imaging_foreground_role_front);
    const bool coarse = plan.holds(imaging_foreground_role_light);
    const auto base = coarse ? halved(light, split) : light;
    {
        const auto reach = around(scheduling::texels(static_cast<float>(1U << split)));
        plan.output({.function = "imaging_foreground_sample"},
            std::array{as_role(imaging_foreground_role_light, halved(light, split)), as_role(imaging_foreground_role_mask, halved(plan.picture(scheduling_format_r16_float), split))},
            {.resources = {picture, matte}, .records = {Record{split}}, .reach = {reach, reach}});
    }
    const auto source = coarse ? std::vector{plan.required(imaging_foreground_role_light, base), plan.required(imaging_foreground_role_mask, halved(plan.picture(scheduling_format_r16_float), split))}
                               : std::vector{picture, matte};
    const auto shared = standing_whole(halved(scheduling::plane(light.format, settings.whole.x, settings.whole.y), split));
    const std::vector first{plan.supplied(imaging_foreground_role_front, shared), plan.supplied(imaging_foreground_role_back, shared)};
    const auto sweeps = std::views::indices(resumed ? split : most_levels(base))
                        | std::views::reverse
                        | std::views::transform([&](std::uint32_t level) { return std::views::repeat(level, level + (coarse ? split : 0U) > coarse_level ? 3U * settings.sweeps : settings.sweeps); })
                        | std::views::join
                        | std::ranges::to<std::vector>();
    const auto reads = [&](const std::vector<Resource>& held, std::size_t index) {
        const auto scale = resumed ? 1U << sweeps[index] : 0U;
        const auto prior = resumed ? 1U << (index > 0U ? sweeps[index - 1U] : split) : 0U;
        const auto span = around(scheduling::texels(static_cast<float>(2U * scale)));
        const auto offset = resumed && index == 0U ? settings.origin : shading_kernel_origin{};
        return Reads{
            .resources = {source.front(), source.back(), held.front(), held.back()},
            .records = {Record{settings}, Record{scale}, Record{prior}, Record{offset}},
            .reach = resumed ? std::vector{span, span, around(2U), around(2U)} : std::vector<scheduling::Reach>{}
        };
    };
    const auto last = std::ranges::fold_left(std::views::indices(sweeps.size() - 1U), first, [&](const std::vector<Resource>& held, std::size_t index) {
        const auto level = sweeps[index];
        const auto smaller = resumed ? halved(base, level) : level_of(base, level);
        return plan.run(estimate, std::array{smaller, smaller, scheduling_resource{}}, reads(held, index));
    });
    return plan.run(estimate,
        std::array{
            as_role(coarse ? imaging_foreground_role_front : imaging_foreground_role_subject, base), as_role(coarse ? imaging_foreground_role_back : imaging_foreground_role_backdrop, base), cutout
        },
        reads(last, sweeps.size() - 1U));
}

auto compose(Plan& plan, const imaging_foreground& settings, Resource backdrop, Resource cutout) -> void {
    const auto light = plan.picture(scheduling_format_rgba16_float);
    const auto scene = plan.required(imaging_foreground_role_scene, any_size(plan.picture(scheduling_format_any)));
    const auto level = std::max(imaging_downsample_level(0.5F * settings.spread * shorter_side(plan, settings)) - 1.0F, 0.0F);
    const auto levels = std::min(static_cast<std::uint32_t>(std::ceil(level)) + 1U, static_cast<std::uint32_t>(std::bit_width(static_cast<std::uint32_t>(shading_grid_longest_side)) - 1));
    const auto exchanged = [&] {
        const auto area = settings.halvings > 0U ? padded(light, 1U << levels) : light;
        const auto change = plan.run({.function = "imaging_foreground_exchange"}, area, {.resources = {backdrop, cutout, scene}, .reach = {around(1U), around(1U), around(1U)}});
        return downsampled(plan, change, halved(area), levels);
    };
    plan.output({.function = "imaging_foreground_compose"},
        as_role(imaging_foreground_role_composed, plan.picture(scheduling_format_any)),
        {.resources = {cutout, scene, settings.spill > 0.0F ? exchanged() : Resource::none},
            .records = {Record{settings}, Record{level}},
            .reach = {around(1U), around(1U), around(scheduling::texels(std::exp2(std::ceil(level))))}});
}

auto planned(const imaging_foreground& settings, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto fits = [&] { return settings.reach > 0.0F ? within_limits(settings, settings.tolerance, settings.subject, settings.backdrop) : std::expected<void, scheduling_refusal>{}; };
    const bool resumes = includes(request.held, imaging_foreground_role_front) || includes(request.held, imaging_foreground_role_back);
    const bool coarse = includes(request.held, imaging_foreground_role_light) || includes(request.held, imaging_foreground_role_mask);
    const bool gathers = includes(request.wanted, imaging_foreground_role_light) || includes(request.wanted, imaging_foreground_role_mask);
    return every(scheduling::sized(request, settings.halvings == 0U ? double{shading_grid_longest_side} : double{shading_grid_longest_side} * double{shading_grid_longest_side}),
        scheduling::inside_whole(settings, request),
        motion_span(settings.motion,
            includes(request.held, imaging_foreground_role_motion) && !includes(request.held, imaging_foreground_role_coverage) && kept_share(settings) > 0.0F
                && (settings.halvings == 0U || includes(request.held, imaging_foreground_role_previous))),
        scheduling::within("halvings", settings.halvings, resumes || coarse || gathers ? 1.0 : 0.0, std::bit_width(static_cast<std::uint32_t>(shading_grid_longest_side)) - 1U),
        supplies(request, imaging_foreground_role_front, "front", resumes),
        supplies(request, imaging_foreground_role_back, "back", resumes),
        supplies(request, imaging_foreground_role_light, "light", coarse),
        supplies(request, imaging_foreground_role_mask, "mask", coarse),
        within_limits(settings, settings.smoothness, settings.edge_weight, settings.sweeps, settings.behind, settings.reach, settings.half_life, settings.spill, settings.spread),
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
            auto window = settings;
            window.whole = scheduling::whole_of(settings, request);
            const auto parts = parted(plan, window, picture, matte, cutout);
            compose(plan, settings, parts[1], parts[2]);
            return plan;
        });
}

}

auto fit_coverage(Plan& plan, const imaging_foreground& settings, float reaches, const Matte_pictures& pictures, Resource coverage) -> void {
    constexpr auto cells = 16.0F;
    const auto whole = plan.picture(scheduling_format_rg16_float);
    const auto reach = settings.reach * shorter_side(plan, settings);
    const auto fitted = [&] {
        const auto window = std::max(reaches * reach, 1.0F);
        const auto stride = static_cast<std::uint32_t>(std::max(window / cells, 1.0F));
        const auto reduction = settings.halvings > 0U ? std::bit_floor(stride) : stride;
        const auto step = std::max(1U, settings.halvings > 0U ? reduction : std::min(static_cast<std::uint32_t>(reach), reduction));
        auto content = scheduling::plane(whole.format, 1U + (whole.extent[0] - 1U) / step, 1U + (whole.extent[1] - 1U) / step);
        content.step = step;
        const auto area = padded(whole, reduction);
        const bool extends = settings.halvings > 0U && (area.extent[0] != whole.extent[0] || area.extent[1] != whole.extent[1]);
        const auto extended = [&] {
            return plan.run({.function = "imaging_foreground_extend"},
                std::array{padded(plan.picture(scheduling_format_rgba32_float), reduction), padded(plan.picture(scheduling_format_r16_float), reduction)},
                {.resources = {pictures.picture, pictures.matte}, .reach = {around(1U), around(1U)}});
        };
        const auto source = extends ? extended() : std::vector{pictures.picture, pictures.matte};
        const auto certainty = plan.run({.function = "imaging_matte_certainty"},
            content,
            {.resources = source, .records = {Record{reach}}, .reach = std::vector(2UZ, around(scheduling::texels(reach + static_cast<float>(step))))});
        const imaging_guided_filter filter{.guide = imaging_guide_measure_light_and_color, .tolerance = 0.0F, .radius = static_cast<std::uint32_t>(window), .reduction = reduction, .scalar = 1U};
        return std::tuple{
            certainty,
            guided_sums(plan, filter, {.picture = source.back(), .guide = source.front(), .weights = certainty}),
            extends ? shading_kernel_origin{.x = area.extent[0], .y = area.extent[1]} : shading_kernel_origin{.x = whole.extent[0], .y = whole.extent[1]}
        };
    };
    const auto [certainty, sums, extent] = reach > 0.0F ? fitted() : std::tuple{Resource::none, Resource::none, shading_kernel_origin{}};
    plan.update({.function = "imaging_matte_coverage", .grid = {whole.extent[0], whole.extent[1], 1U}, .cut = scheduling_axis_flags_all},
        coverage,
        {.resources = {pictures.picture, pictures.matte, certainty, sums, pictures.before, pictures.motion},
            .records = {Record{settings}, Record{kept_share(settings)}, Record{extent}},
            .reach = std::vector(pictures.before == Resource::none || settings.halvings > 0U ? 6UZ : 0UZ, around(1U))},
        scheduling_access_written);
}

extern "C" auto imaging_foreground_plan(const imaging_foreground* foreground, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*foreground, *request); }, storage, size, refusal);
}

}
