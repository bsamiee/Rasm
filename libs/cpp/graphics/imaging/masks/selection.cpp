#include "selection.h"

#include <array>
#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/shading/fields/lowering.h"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::array key_members{field_member{.kind = field_member_kind_field, .offset = __builtin_offsetof(imaging_key, source), .size = 0U}};
constexpr field_type key_type{.name = "imaging_key", .size = sizeof(imaging_key), .derived = 1U, .members = key_members.data(), .member_count = key_members.size()};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_selection& selection, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto chain = scheduling::fields_of(selection.fields);
    return every(scheduling::sized(request), within_limits(selection), scheduling::finite("canvas", selection.canvas), chain.fits(imaging_selection_role_followed, "fields.pictures")).transform([&] {
        Plan plan{request, imaging_selection_role_matte};
        plan.output({.function = "imaging_selection_matte"},
            as_role(imaging_selection_role_matte, plan.picture(scheduling_format_r16_unorm)),
            {.resources = {plan.supplied(imaging_selection_role_picture)},
                .records = {Record{chain}, Record{selection.canvas}},
                .constants = {chain.kinds()},
                .handles = chain.handles(plan, imaging_selection_role_followed, 0U)});
        return plan;
    });
}

}

extern "C" auto imaging_key_type(void) noexcept -> const field_type* { return &key_type; }

#pragma clang assume_nonnull end

SCHEDULING_PLAN(imaging_selection, imaging_selection, selection)

}
