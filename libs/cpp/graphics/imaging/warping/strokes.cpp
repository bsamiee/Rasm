#include "strokes.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/primitives.h"

namespace {

using graphics::scheduling::as_role;
using graphics::scheduling::listed;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Laid {
    Resource offsets;
    Resource frozen;
};

struct Moved {
    packed_float2 low;
    packed_float2 high;
    packed_float2 reach;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STROKES]

auto strokes_of(const Warp_brushing& brushing) -> std::span<const Warp_stroke> { return listed(brushing.strokes, brushing.work.count); }

auto freezes(const Warp_stroke& stroke) -> bool { return stroke.frozen != 0.0F; }

auto moves(const Warp_stroke& stroke) -> bool {
    const auto farthest = warp_stroke_farthest(stroke);
    return farthest.x > 0.0F || farthest.y > 0.0F || stroke.restored > 0.0F;
}

auto size_of(const Warp_brushwork& work, packed_float2 otherwise) -> packed_float2 {
    return work.width > 0U ? packed_float2{static_cast<float>(work.width), static_cast<float>(work.height)} : otherwise;
}

// --- [PASSES]

auto accepted(const Warp_brushing& brushing) -> std::expected<void, scheduling_refusal> {
    return within("work.count", brushing.work.count, 0, brushing.strokes != nullptr ? int{warp_most_strokes} : 0)
        .and_then([&] { return within("work.width", brushing.work.width, 0, 16384); })
        .and_then([&] { return within("work.height", brushing.work.height, brushing.work.width > 0U ? 1 : 0, 16384); });
}

auto brushed(const Warp_brushing& brushing, const scheduling_request& request) -> Plan {
    Plan plan{request, warp_strokes_role_offsets};
    const auto any = plane(scheduling_format_any, request.width, request.height);
    const auto way = plane(scheduling_format_rg32_float, request.width, request.height);
    const auto still = plane(scheduling_format_r16_float, request.width, request.height);
    const auto laid = [&](std::span<const Warp_stroke> strokes, float kept, bool freezing, const scheduling_resource& output, const Laid& before) {
        const scheduling_constant variant{.index = warp_constant_freezing, .value = freezing ? 1U : 0U, .type = scheduling_constant_type_bool};
        const Warp_brushwork work{.width = brushing.work.width, .height = brushing.work.height, .count = static_cast<std::uint32_t>(strokes.size()), .kept = kept};
        return plan.run({.function = "imaging_warp_strokes", .constants = &variant, .constant_count = 1U, .group = {8U, 8U, 1U}, .weight = static_cast<float>(std::max(strokes.size(), 1UZ))},
            output,
            {.resources = {freezing ? Resource::none : before.offsets, before.frozen}, .records = {Record{work}, strokes.empty() ? Record{Warp_stroke{}} : Record{strokes}}});
    };
    const auto strokes = strokes_of(brushing);
    const auto together = [](const Warp_stroke& before, const Warp_stroke& after) static { return !(freezes(before) && moves(after)); };
    const auto held = strokes | std::views::chunk_by(together) | std::views::transform([](const auto& epoch) static { return std::span{epoch}; }) | std::ranges::to<std::vector>();
    const auto epochs = held.empty() ? std::vector{strokes} : held;
    const Laid begun{.offsets = plan.supplied(warp_strokes_role_earlier, any), .frozen = plan.supplied(warp_strokes_role_shield, any)};
    static_cast<void>(std::ranges::fold_left(std::views::indices(epochs.size()), begun, [&](const Laid& before, std::size_t index) {
        const auto last = index + 1UZ == epochs.size();
        const auto epoch = epochs[index];
        const std::span holding{std::ranges::find_if(epoch, freezes), epoch.end()};
        return Laid{
            .offsets = laid(epoch, index == 0UZ ? brushing.work.kept : 1.0F, false, last ? as_role(warp_strokes_role_offsets, way) : way, before),
            .frozen = laid(holding, 1.0F, true, last ? as_role(warp_strokes_role_frozen, still) : still, before)
        };
    }));
    return plan;
}

// --- [REACH]

auto undone(const Moved& held, const Warp_stroke& stroke, packed_float2 shape) -> Moved {
    const packed_float2 middle{stroke.center.x * shape.x, stroke.center.y * shape.y};
    const packed_float2 around{(0.5F * std::abs(stroke.travel.x)) + stroke.radius, (0.5F * std::abs(stroke.travel.y)) + stroke.radius};
    const auto touched = middle.x + around.x > held.low.x && middle.x - around.x < held.high.x && middle.y + around.y > held.low.y && middle.y - around.y < held.high.y;
    const auto way = warp_stroke_farthest(stroke);
    return touched ? Moved{.low = {held.low.x - way.x, held.low.y - way.y}, .high = {held.high.x + way.x, held.high.y + way.y}, .reach = {held.reach.x + way.x, held.reach.y + way.y}} : held;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_warp_strokes_plan(const Warp_brushing* brushing, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) -> std::size_t {
    return stated([&] { return accepted(*brushing).transform([&] { return brushed(*brushing, *request); }); }, storage, size, refusal);
}

extern "C" auto imaging_warp_strokes_detail(const Warp_brushing* brushing) -> float {
    constexpr auto texels_a_radius = 8.0F;
    constexpr auto unknown = std::numeric_limits<float>::infinity();
    const auto size = size_of(brushing->work, {unknown, unknown});
    const auto side = std::min(size.x, size.y);
    const auto brushes =
        strokes_of(*brushing) | std::views::transform([](const Warp_stroke& stroke) static { return stroke.radius; }) | std::views::filter([](float radius) static { return radius > 0.0F; });
    return std::ranges::fold_left(brushes, std::min(side, 2.0F * texels_a_radius), [&](float held, float radius) { return std::max(held, std::min(texels_a_radius / radius, side)); });
}

extern "C" auto imaging_warp_strokes_farthest(const Warp_brushing* brushing, Warp_box part) -> packed_float2 {
    constexpr auto cuts = 8UZ;
    const auto size = size_of(brushing->work, part.high);
    const auto side = std::min(size.x, size.y);
    const packed_float2 cell{(part.high.x - part.low.x) / (side * cuts), (part.high.y - part.low.y) / (side * cuts)};
    const auto reached = [&](std::size_t index) {
        const packed_float2 low{(part.low.x / side) + (static_cast<float>(index % cuts) * cell.x), (part.low.y / side) + (static_cast<float>(index / cuts) * cell.y)};
        return std::ranges::fold_left(strokes_of(*brushing) | std::views::reverse,
            Moved{.low = low, .high = {low.x + cell.x, low.y + cell.y}, .reach = {0.0F, 0.0F}},
            [&](const Moved& held, const Warp_stroke& stroke) { return undone(held, stroke, {size.x / side, size.y / side}); })
            .reach;
    };
    return std::ranges::fold_left(std::views::indices(cuts * cuts) | std::views::transform(reached), packed_float2{0.0F, 0.0F}, [](packed_float2 held, packed_float2 next) static {
        return packed_float2{std::max(held.x, next.x), std::max(held.y, next.y)};
    });
}
