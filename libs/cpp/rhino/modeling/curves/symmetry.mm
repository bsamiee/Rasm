#include "rhino/modeling/curves/symmetry.h"

#include <expected>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto reflection_planes(const ON_NurbsCurve& curve, double tolerance, double angle, ON_SimpleArray<ON_Plane>& planes) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_PlaneEquation> equations;
    const int found = ON_Symmetry::FindNurbsCurveReflectionSymmetries(curve, tolerance, angle, equations);
    return values::require(found == equations.Count(), values::Rhino_error::failed).and_then([&] {
        return values::assign_range(planes, equations, [](const ON_PlaneEquation& equation) { return ON_Plane{equation}; });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_curve_symmetry_read(const void* curve, double tolerance, double angle_tolerance, rasm_rhino_rows planes) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [&](const ON_NurbsCurve& source, double accuracy, double angle) {
                ON_SimpleArray<ON_Plane> mirrors;
                return reflection_planes(source, accuracy, angle, mirrors).transform([&] { values::deliver(planes, mirrors); });
            },
            values::as<ON_NurbsCurve>(curve),
            values::positive(tolerance),
            values::positive(angle_tolerance));
    });
}

}
