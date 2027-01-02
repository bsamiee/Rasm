#include "strokes.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"

namespace {

using data::outcomes::borrowed;
using graphics::scheduling::constant;
using graphics::scheduling::every;
using graphics::scheduling::listed;
using graphics::scheduling::Plan;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Laid {
    Resource offsets;
    Resource frozen;
    std::span<const imaging_warp_stroke> rest;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STROKES]

auto strokes_of(const imaging_warp_brushing& brushing) -> std::span<const imaging_warp_stroke> { return borrowed(brushing.strokes, brushing.work.count); }

auto freezes(const imaging_warp_stroke& stroke) -> bool { return stroke.frozen != 0.0F; }

auto moves(const imaging_warp_stroke& stroke) -> bool {
    const auto farthest = imaging_warp_stroke_farthest(stroke);
    return farthest.x > 0.0F || farthest.y > 0.0F || stroke.restored > 0.0F;
}

// --- [PASSES]

auto brushed(const imaging_warp_brushing& brushing, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_warp_strokes_role_offsets};
    const auto way = plan.picture(scheduling_format_rg32_float);
    const auto still = plan.picture(scheduling_format_r16_float);
    const auto laid = [&](std::span<const imaging_warp_stroke> strokes, float kept, bool freezing, const Laid& before) {
        const imaging_warp_brushwork work{.width = brushing.work.width, .height = brushing.work.height, .count = static_cast<std::uint32_t>(strokes.size()), .kept = kept};
        return plan.run({.function = "imaging_warp_strokes", .group = {8U, 8U, 1U}, .weight = static_cast<float>(std::max(strokes.size(), 1UZ))},
            freezing ? still : way,
            {.resources = {freezing ? Resource::none : before.offsets, before.frozen},
                .records = {Record{work}, listed(strokes, imaging_warp_stroke{})},
                .constants = {constant(imaging_warp_constant_freezing, freezing)}});
    };
    const auto strokes = strokes_of(brushing);
    const auto applied = [&](const Laid& before) {
        const std::span holding{before.rest | std::views::drop_while(std::not_fn(freezes))};
        const std::span rest{holding | std::views::drop(1) | std::views::drop_while(std::not_fn(moves))};
        const auto kept = before.rest.data() == strokes.data() ? brushing.work.kept : 1.0F;
        return Laid{
            .offsets = laid(before.rest.first(before.rest.size() - rest.size()), kept, false, before), .frozen = laid(holding.first(holding.size() - rest.size()), 1.0F, true, before), .rest = rest
        };
    };
    const auto begun = applied({.offsets = plan.supplied(imaging_warp_strokes_role_earlier), .frozen = plan.supplied(imaging_warp_strokes_role_shield), .rest = strokes});
    const auto finished = data::outcomes::iterate(begun, [&](const Laid& before) { return before.rest.empty() ? std::nullopt : std::optional{applied(before)}; });
    plan.deliver(imaging_warp_strokes_role_offsets, finished.offsets);
    plan.deliver(imaging_warp_strokes_role_frozen, finished.frozen);
    return plan;
}

auto planned(const imaging_warp_brushing& brushing, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& work = brushing.work;
    return every(graphics::scheduling::sized(request),
        graphics::scheduling::within_limits(work, work.kept),
        within("work.count", work.count, 0, brushing.strokes != nullptr ? int{imaging_warp_most_strokes} : 0),
        within("work.width", work.width, 0, shading_grid_longest_side),
        within("work.height", work.height, work.width > 0U ? 1 : 0, shading_grid_longest_side))
        .and_then([&] {
            return graphics::scheduling::each_row(strokes_of(brushing), [](const imaging_warp_stroke& stroke, std::uint32_t row) static {
                return graphics::scheduling::entry_within_limits<&imaging_warp_brushing::strokes>(stroke, row, stroke.radius, stroke.falloff);
            });
        })
        .transform([&] { return brushed(brushing, request); });
}

}

// --- [INTERFACE]

SCHEDULING_PLAN(imaging_warp_strokes, imaging_warp_brushing, brushing)

extern "C" auto imaging_warp_strokes_detail(const imaging_warp_brushing* brushing) noexcept -> float {
    constexpr auto texels_a_radius = 8.0F;
    const auto side = brushing->work.width > 0U ? static_cast<float>(std::min(brushing->work.width, brushing->work.height)) : std::numeric_limits<float>::infinity();
    return std::ranges::fold_left(strokes_of(*brushing), std::min(side, 2.0F * texels_a_radius), [&](float held, const imaging_warp_stroke& stroke) {
        return stroke.radius > 0.0F ? std::max(held, std::min(texels_a_radius / stroke.radius, side)) : held;
    });
}
