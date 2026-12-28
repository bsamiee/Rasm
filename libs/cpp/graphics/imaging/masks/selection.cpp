#include "selection.h"

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <ranges>
#include <utility>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/chain.h"
#include "graphics/shading/fields/lowering.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array key_members{field_member{.kind = field_member_kind_field, .offset = __builtin_offsetof(imaging_key, source), .size = 0U}};

constexpr field_type key_type{
    .name = "imaging_key",
    .size = sizeof(imaging_key),
    .derived = 1U,
    .members = key_members.data(),
    .member_count = key_members.size(),
    .constant = nullptr,
    .moving = nullptr,
    .reach = nullptr,
    .made = nullptr
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_selection& selection, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto greatest = double{std::numeric_limits<float>::max()};
    constexpr auto roles = 64U;
    const auto chain = scheduling::Field_chain::of(selection.fields);
    return within("canvas.shutter", selection.canvas.shutter, 0.0, greatest)
        .and_then([&] { return within("fields.pictures", chain.pictures, 0.0, roles - imaging_selection_role_followed); })
        .transform([&] {
            Plan plan{request, imaging_selection_role_matte};
            auto handles = chain.handles(plan, imaging_selection_role_followed, 0U);
            const auto picture = plan.supplied(imaging_selection_role_picture, plane(scheduling_format_any, request.width, request.height));
            plan.output({.function = "imaging_selection_matte"},
                as_role(imaging_selection_role_matte, plane(scheduling_format_r16_unorm, request.width, request.height)),
                {.resources = {picture}, .records = {Record{chain.bytes}, Record{selection.canvas}}, .handles = std::move(handles)});
            return plan;
        });
}

}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

extern "C" auto imaging_key_type(void) noexcept -> const field_type* { return &graphics::imaging::key_type; }

extern "C" auto imaging_selection_plan(const imaging_selection* selection, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*selection, *request); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
