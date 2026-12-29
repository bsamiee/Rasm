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

extern "C" auto vector_deposit_plan(const vector_deposit* deposit, const scheduling_request* request, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    const auto samples = data::outcomes::borrowed(deposit->samples, deposit->request.sample_count);
    return scheduling::stated(
        [&] {
            return scheduling::every(scheduling::sized(*request),
                scheduling::supplies(*request, vector_deposit_role_strokes, "strokes"),
                scheduling::within("samples", samples.size(), deposit->request.sample_count, deposit->request.sample_count))
                .transform([&] {
                    scheduling::Plan plan{*request, vector_deposit_role_picture};
                    const auto wanted = [&](vector_deposit_role role) { return plan.wants(role) ? scheduling::as_role(role, plan.picture(scheduling_format_any)) : scheduling_resource{}; };
                    const std::array results{wanted(vector_deposit_role_picture), wanted(vector_deposit_role_deposits), wanted(vector_deposit_role_contacts)};
                    plan.output({.function = "vector_deposit"},
                        results,
                        {.resources =
                                {plan.supplied(vector_deposit_role_strokes, scheduling::plane(scheduling_format_any, 0U, 0U)),
                                    plan.supplied(vector_deposit_role_places),
                                    plan.supplied(vector_deposit_role_earlier),
                                    plan.supplied(vector_deposit_role_heights, scheduling::plane(scheduling_format_any, 0U, 0U))},
                            .records = {
                                scheduling::Record{deposit->medium},
                                scheduling::Record{deposit->page},
                                scheduling::Record{deposit->request},
                                samples.empty() ? scheduling::Record{vector_pen_sample{}} : scheduling::Record{samples}
                            }});
                    return plan;
                });
        },
        storage,
        size,
        refusal);
}

}

#pragma clang assume_nonnull end
