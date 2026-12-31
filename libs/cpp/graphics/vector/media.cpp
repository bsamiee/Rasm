#include "media.h"

#include <array>
#include <cstddef>
#include <expected>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/limits.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "outlines.h"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const vector_deposit& deposit, const scheduling_request& request) -> std::expected<scheduling::Plan, scheduling_refusal> {
    const auto samples = data::outcomes::borrowed(deposit.samples, deposit.request.sample_count);
    return scheduling::every(scheduling::sized(request),
        scheduling::supplies(request, vector_deposit_role_strokes, "strokes"),
        scheduling::within("samples", samples.size(), deposit.request.sample_count, deposit.request.sample_count))
        .transform([&] {
            scheduling::Plan plan{request, vector_deposit_role_picture};
            const auto picture = plan.picture(scheduling_format_any);
            const auto any = scheduling::plane(scheduling_format_any, 0U, 0U);
            const auto wanted = [&](vector_deposit_role role) { return plan.wants(role) ? scheduling::as_role(role, picture) : scheduling_resource{}; };
            plan.output({.function = "vector_deposit"},
                std::array{wanted(vector_deposit_role_picture), wanted(vector_deposit_role_deposits), wanted(vector_deposit_role_contacts)},
                {.resources =
                        {plan.supplied(vector_deposit_role_strokes, any),
                            plan.supplied(vector_deposit_role_places),
                            plan.supplied(vector_deposit_role_earlier),
                            plan.supplied(vector_deposit_role_heights, any)},
                    .records = {scheduling::Record{deposit.medium}, scheduling::Record{deposit.page}, scheduling::Record{deposit.request}, scheduling::listed(samples, vector_pen_sample{})}});
            return plan;
        });
}

}

SCHEDULING_PLAN(vector_deposit, vector_deposit, deposit)

}

#pragma clang assume_nonnull end
