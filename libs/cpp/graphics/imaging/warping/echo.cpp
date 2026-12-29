#include "echo.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/requirements.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/primitives.h"
#include "maps.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Handle;
using scheduling::Plan;
using scheduling::Record;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto inverse_step(const imaging_echo& echo, const scheduling_request& request) -> imaging_warp_homography {
    const auto side = static_cast<float>(std::min(request.width, request.height));
    const auto x = echo.center.x * static_cast<float>(request.width);
    const auto y = echo.center.y * static_cast<float>(request.height);
    const auto right = x + (echo.shift.x * side);
    const auto down = y + (echo.shift.y * side);
    const auto cosine = std::cos(echo.rotation) / echo.scale;
    const auto sine = std::sin(echo.rotation) / echo.scale;
    return {
        .map = {.kind = imaging_warp_map_kind_homography, .share = 1.0F},
        .matrix = {
            .rows = {{cosine, -sine, 0.0F, 0.0F}, {sine, cosine, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {x - (cosine * right) - (sine * down), y + (sine * right) - (cosine * down), 0.0F, 1.0F}}
        }
    };
}

auto planned(const imaging_echo& echo, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto feedback = echo.delay > 0U && echo.count > 1U;
    const auto copies = feedback ? 1U : echo.count;
    const auto supplied = [&] {
        return scheduling::each_row(
            std::views::indices(copies), [&](std::uint32_t index, std::uint32_t row) { return scheduling::supplies(request, imaging_echo_role_picture + index, "picture", true, row); });
    };
    return scheduling::every(scheduling::sized(request), scheduling::within_limits(echo)).and_then(supplied).and_then([&] {
        Plan plan{request, imaging_echo_role_shown};
        const auto [format, stride] = [&] {
            switch (echo.format) {
            case imaging_echo_format_byte:
                return std::pair{scheduling_format_rgba8_unorm, 4U};
            case imaging_echo_format_half_float:
                return std::pair{scheduling_format_rgba16_float, 8U};
            case imaging_echo_format_float32:
                return std::pair{scheduling_format_rgba32_float, 16U};
            }
        }();
        const auto kept = scheduling::halved(plan.picture(format), echo.halvings);
        const auto pair_bytes = std::uint64_t{kept.extent[0]} * kept.extent[1] * stride * 2U;
        const auto budget = std::uint64_t{echo.memory} << 20U;
        const auto fits = data::outcomes::require(!feedback || pair_bytes * echo.delay <= budget, [&] { return scheduling::within("delay", echo.delay, 0U, budget / pair_bytes); });
        return fits.transform([&] {
            const auto pair = feedback ? std::optional{plan.kept(echo.frame % echo.delay, as_role(imaging_echo_role_returned, scheduling::standing_whole(kept)))} : std::nullopt;
            const auto past = pair ? static_cast<std::uint32_t>(pair->previous != scheduling::Resource::none) : copies - 1U;
            const auto picture = plan.supplied(imaging_echo_role_picture);
            const auto layer = [&](std::uint32_t index) {
                const auto texture = pair ? pair->previous : plan.supplied(imaging_echo_role_picture + index + 1U);
                return Handle{.record = 2U, .offset = index * sizeof(shading_texture_table), .texture = texture};
            };
            const auto shown = plan.run({.function = "imaging_echo_shown", .weight = static_cast<float>(past + 1U)},
                as_role(imaging_echo_role_shown, plan.picture(scheduling_format_any)),
                {.resources = {picture},
                    .records = {Record{echo}, Record{inverse_step(echo, request)}, Record{std::vector<shading_texture_table>(std::max(past, 1U))}, Record{past}},
                    .handles = std::views::indices(past) | std::views::transform(layer) | std::ranges::to<std::vector>()});
            std::ranges::for_each(pair, [&](scheduling::Kept turn) {
                plan.update({.function = "imaging_echo_returned", .grid = {kept.extent[0], kept.extent[1], 1U}, .cut = scheduling_axis_flags_all},
                    turn.next,
                    {.resources = {shown}, .records = {Record{echo}}},
                    scheduling_access_written);
            });
            return std::move(plan);
        });
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_echo_plan(const imaging_echo* echo, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*echo, *request); }, storage, size, refusal);
}

}
