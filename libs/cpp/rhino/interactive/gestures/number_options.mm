#include "rhino/interactive/gestures/number_options.h"

#include <cstdint>
#include <expected>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::interactive::gestures {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_number_option_add(void* getter, const rasm_rhino_number_option* option, int32_t* index) noexcept {
    return values::boundary(
        values::borrowed(index),
        [](CRhinoGet& held, const rasm_rhino_number_option& stated) {
            return values::build_from(
                [&](const ON_wString& english, const ON_wString& localized, double& value, rasm_rhino_number_format format) {
                    const int added =
                        held.AddCommandOptionNumber(CRhinoCommandOptionName{english.Array(), localized.Array()}, &value, nullptr, false, stated.range.t0, stated.range.t1, static_cast<int>(format));
                    return values::require(added > 0, values::Rhino_error::declined).transform([added] { return added; });
                },
                values::wide_text(stated.english),
                values::wide_text(stated.localized),
                values::present(stated.value, values::Rhino_error::invalid),
                values::enumerator_of(stated.format));
        },
        values::borrowed(static_cast<CRhinoGet*>(getter)),
        values::borrowed(option));
}

}
