#include "rhino/modeling/surfaces/fits.h"

#include <magic_enum/magic_enum.hpp>

#include <expected>
#include <memory>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto refit(const ON_Geometry& geometry, rasm_rhino_fit_kind kind, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, values::Rhino_error> {
    return values::visit_enumerator(kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_fit_kind_straighten>) {
                const auto* const brep = ON_Brep::Cast(&geometry);
                return brep != nullptr ? values::modify(std::unique_ptr<ON_Brep>{ON_Brep::New(*brep)},
                                             [&](ON_Brep& staged) {
                                                 return values::require(RhinoStraightenBrep(staged, tolerance) > 0, values::Rhino_error::declined)
                                                     .transform([&] { staged.SetTolerancesBoxesAndFlags(false); })
                                                     .has_value();
                                             })
                                       : values::as<ON_Surface>(geometry).and_then([&](const ON_Surface& surface) {
                                             return values::modify(std::unique_ptr<ON_Surface>{surface.DuplicateSurface()}, [&](ON_Surface& staged) { return RhinoMakeG1Surface(staged, tolerance); });
                                         });
            },
            [&](magic_enum::enum_constant<rasm_rhino_fit_kind_linearize>) {
                return values::as<ON_NurbsSurface>(geometry).and_then([&](const ON_NurbsSurface& surface) {
                    return values::modify(std::make_unique<ON_NurbsSurface>(), [&](ON_NurbsSurface& made) { return RhinoMakePiecewiseLinearSurface(surface, tolerance, made); });
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_fit_kind_polyline>) {
                return values::as<ON_NurbsCurve>(geometry).and_then([&](const ON_NurbsCurve& curve) {
                    return values::modify(std::make_unique<ON_NurbsCurve>(), [&](ON_NurbsCurve& made) { return RhinoMakePiecewiseLinearCurve(curve, tolerance, made); });
                });
            }
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_fit_create(const void* geometry, rasm_rhino_fit_kind kind, double tolerance, void* _Nullable* _Nonnull fit) noexcept {
    return values::boundary(values::borrowed(fit),
        [=] { return values::build_from([&](const ON_Geometry& lent, double accuracy) { return refit(lent, kind, accuracy); }, values::as<ON_Geometry>(geometry), values::positive(tolerance)); });
}

}
