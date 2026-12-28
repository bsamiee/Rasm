#include "history.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::reconstruction {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Smoothed {
    Resource light;
    Resource state;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto reaching_rounds(const Frame_history& history, const scheduling_request& request) -> std::uint32_t {
    return std::min(history.rounds, static_cast<std::uint32_t>(std::bit_width(std::max({request.width, request.height, 1U}) - 1U)));
}

auto carried(const Frame_history& history, std::uint32_t rounds) -> std::expected<void, scheduling_refusal> {
    return rounds == 0U ? std::expected<void, scheduling_refusal>{} : within("settled", double{history.settled}, double{std::numeric_limits<float>::min()}, std::numeric_limits<double>::max());
}

auto planned(const Frame_history& history, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto rounds = reaching_rounds(history, request);
    return carried(history, rounds).transform([&] {
        Plan plan{request, rounds != 0U ? history_role_picture : history_role_mean};
        const auto image = [&](scheduling_format format) { return plane(format, request.width, request.height); };
        const auto supplied = [&](history_role role) { return plan.supplied(role, image(scheduling_format_any)); };
        const auto kept = [&](history_role role, scheduling_format format) {
            auto content = image(format);
            content.role = role;
            return plan.kept(role, content);
        };

        // --- [GATHERING]

        const auto& gathering = history.gathering;
        const auto stored = std::isinf(gathering.accumulation.half_life) ? scheduling_format_rgba32_float : scheduling_format_rgba16_float;
        const auto mean = kept(history_role_mean, stored);
        const auto state = kept(history_role_state, stored);
        const auto surface = kept(history_role_surface, scheduling_format_rg32_uint);
        plan.update({.function = "history_accumulate", .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all},
            std::array{mean.next, state.next, surface.next},
            {.resources = {supplied(history_role_light), supplied(history_role_motion), supplied(history_role_depth), supplied(history_role_normal), mean.previous, state.previous, surface.previous},
                .records = {Record{gathering}}},
            scheduling_access_written);

        // --- [FILTERING]

        static_cast<void>(std::ranges::fold_left(std::views::indices(rounds), Smoothed{.light = mean.next, .state = state.next}, [&](Smoothed held, std::uint32_t round) {
            const auto between = image(scheduling_format_rgba16_float);
            const History_filter filter{.accumulation = gathering.accumulation, .settled = history.settled, .stride = 1U << round};
            const auto made = plan.run({.function = "history_filter"},
                std::array{round + 1U == rounds ? as_role(history_role_picture, image(scheduling_format_any)) : between, between},
                {.resources = {held.light, held.state, surface.next}, .records = {Record{filter}}});
            return Smoothed{.light = made.front(), .state = made.back()};
        }));
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto reconstruction_history_plan(const Frame_history* history, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::reconstruction::planned(*history, *request); }, storage, size, refusal);
}
