#include "strokes.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/kernel.h"

namespace {

using data::outcomes::borrowed;
using graphics::scheduling::as_role;
using graphics::scheduling::constant;
using graphics::scheduling::every;
using graphics::scheduling::listed;
using graphics::scheduling::Plan;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Laid {
    Resource offsets;
    Resource frozen;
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

auto accepted(const imaging_warp_brushing& brushing) -> std::expected<void, scheduling_refusal> {
    return every(within("work.count", brushing.work.count, 0, brushing.strokes != nullptr ? int{imaging_warp_most_strokes} : 0),
        within("work.width", brushing.work.width, 0, shading_grid_longest_side),
        within("work.height", brushing.work.height, brushing.work.width > 0U ? 1 : 0, shading_grid_longest_side));
}

auto brushed(const imaging_warp_brushing& brushing, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_warp_strokes_role_offsets};
    const auto any = plan.picture(scheduling_format_any);
    const auto way = plan.picture(scheduling_format_rg32_float);
    const auto still = plan.picture(scheduling_format_r16_float);
    const auto laid = [&](std::span<const imaging_warp_stroke> strokes, float kept, bool freezing, const scheduling_resource& output, const Laid& before) {
        const imaging_warp_brushwork work{.width = brushing.work.width, .height = brushing.work.height, .count = static_cast<std::uint32_t>(strokes.size()), .kept = kept};
        return plan.run({.function = "imaging_warp_strokes", .group = {8U, 8U, 1U}, .weight = static_cast<float>(std::max(strokes.size(), 1UZ))},
            output,
            {.resources = {freezing ? Resource::none : before.offsets, before.frozen},
                .records = {Record{work}, listed(strokes, imaging_warp_stroke{})},
                .constants = {constant(imaging_warp_constant_freezing, freezing)}});
    };
    const auto strokes = strokes_of(brushing);
    const auto together = [](const imaging_warp_stroke& before, const imaging_warp_stroke& after) static { return !(freezes(before) && moves(after)); };
    const auto held = strokes | std::views::chunk_by(together) | std::views::transform([](const auto& epoch) static { return std::span{epoch}; }) | std::ranges::to<std::vector>();
    const auto epochs = held.empty() ? std::vector{strokes} : held;
    const Laid begun{.offsets = plan.supplied(imaging_warp_strokes_role_earlier, any), .frozen = plan.supplied(imaging_warp_strokes_role_shield, any)};
    static_cast<void>(std::ranges::fold_left(std::views::indices(epochs.size()), begun, [&](const Laid& before, std::size_t index) {
        const auto last = index + 1UZ == epochs.size();
        const auto epoch = epochs[index];
        const auto holding = epoch.subspan(static_cast<std::size_t>(std::ranges::find_if(epoch, freezes) - epoch.begin()));
        return Laid{
            .offsets = laid(epoch, index == 0UZ ? brushing.work.kept : 1.0F, false, last ? as_role(imaging_warp_strokes_role_offsets, way) : way, before),
            .frozen = laid(holding, 1.0F, true, last ? as_role(imaging_warp_strokes_role_frozen, still) : still, before)
        };
    }));
    return plan;
}

}

// --- [INTERFACE]

extern "C" auto imaging_warp_strokes_plan(const imaging_warp_brushing* brushing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return stated([&] { return accepted(*brushing).transform([&] { return brushed(*brushing, *request); }); }, storage, size, refusal);
}

extern "C" auto imaging_warp_strokes_detail(const imaging_warp_brushing* brushing) noexcept -> float {
    constexpr auto texels_a_radius = 8.0F;
    const auto side = brushing->work.width > 0U ? static_cast<float>(std::min(brushing->work.width, brushing->work.height)) : std::numeric_limits<float>::infinity();
    return std::ranges::fold_left(strokes_of(*brushing), std::min(side, 2.0F * texels_a_radius), [&](float held, const imaging_warp_stroke& stroke) {
        return stroke.radius > 0.0F ? std::max(held, std::min(texels_a_radius / stroke.radius, side)) : held;
    });
}
