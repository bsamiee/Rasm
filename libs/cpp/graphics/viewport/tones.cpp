#include "tones.h"

#include <cstddef>
#include <expected>
#include <limits>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "view.hpp"

namespace graphics::viewport {

namespace {

using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

constexpr auto endless = std::numeric_limits<double>::infinity();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const viewport_toning& toning, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& table = toning.table;
    return within("table.across.tone", table.across.tone, viewport_tone_right, viewport_tone_measure)
        .and_then([&] { return within("table.down.tone", table.down.tone, viewport_tone_right, viewport_tone_measure); })
        .and_then([&] { return within("table.material", double{table.material}, 0.0, 1.0); })
        .and_then([&] { return within("table.highlight", double{table.highlight}, 0.0, endless); })
        .and_then([&] { return within("table.shininess", double{table.shininess}, 1.0, endless); })
        .and_then([&] { return within("table.colors", table.colors, 0.0, toning.colors != nullptr ? 0xFFFFFFF : 0.0); })
        .transform([&] {
            Plan plan{request, viewport_tone_role_picture};
            const auto picture = plane(scheduling_format_any, request.width, request.height);
            const auto supplied = [&](viewport_tone_role role) { return plan.supplied(role, picture); };
            const auto [positions, normals, identities, depths] = surfaces(plan, request);
            plan.output({.function = "viewport_toned"},
                as_role(viewport_tone_role_picture, picture),
                {.resources = {positions, normals, supplied(viewport_tone_role_table), supplied(viewport_tone_role_color), supplied(viewport_tone_role_measure), identities, depths},
                    .records = {Record{table}, table.colors > 0U ? Record{listed(toning.colors, table.colors)} : Record{packed_float4{1.0F, 1.0F, 1.0F, 1.0F}}}});
            return plan;
        });
}

auto planned(const viewport_relief& relief, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto widest = 128.0;
    constexpr auto around = 8.0F;
    const auto rings = relief.near_radius == relief.far_radius || relief.far_share <= 0.0F || relief.far_share >= 1.0F ? 1.0F : 2.0F;
    return within("ridge", double{relief.ridge}, 0.0, endless)
        .and_then([&] { return within("valley", double{relief.valley}, 0.0, endless); })
        .and_then([&] { return within("edge", double{relief.edge}, 0.0, endless); })
        .and_then([&] { return within("reach", double{relief.reach}, 0.0, endless); })
        .and_then([&] { return within("near_radius", relief.near_radius, 1.0, widest); })
        .and_then([&] { return within("far_radius", relief.far_radius, 1.0, widest); })
        .and_then([&] { return within("far_share", double{relief.far_share}, 0.0, 1.0); })
        .transform([&] {
            Plan plan{request, viewport_relief_role_picture};
            const auto picture = plane(scheduling_format_any, request.width, request.height);
            const auto surface = surfaces(plan, request);
            plan.output({.function = "viewport_relieved", .weight = 1.0F + (around * rings)},
                as_role(viewport_relief_role_picture, picture),
                {.resources = {plan.required(viewport_relief_role_color, picture), surface.positions, surface.normals, surface.depths}, .records = {Record{relief}}});
            return plan;
        });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto viewport_tone_plan(const viewport_toning* toning, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*toning, *request); }, storage, size, refusal);
}

extern "C" auto viewport_relief_plan(const viewport_relief* relief, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*relief, *request); }, storage, size, refusal);
}
