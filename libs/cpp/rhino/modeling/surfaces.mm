#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <memory>

#include "rhino/modeling/modeling.h"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto straighten(const ON_Surface& surface, double tolerance) {
    return modify(std::unique_ptr<ON_Surface>{surface.DuplicateSurface()}, [tolerance](ON_Surface& straightened) { return RhinoMakeG1Surface(straightened, tolerance); });
}

auto linearize(const ON_NurbsSurface& surface, double tolerance) {
    return modify(std::unique_ptr<ON_NurbsSurface>{ON_NurbsSurface::New()}, [&surface, tolerance](ON_NurbsSurface& linear) { return RhinoMakePiecewiseLinearSurface(surface, tolerance, linear); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_surface_straighten(const void* surface, double tolerance, void* _Nullable* _Nonnull straightened) noexcept {
    return boundary(borrowed(straightened), [surface, tolerance] { return build_from(straighten, geometry_of<ON_Surface>(surface), positive(tolerance)); });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_surface_linearize(const void* surface, double tolerance, void* _Nullable* _Nonnull linear) noexcept {
    return boundary(borrowed(linear), [surface, tolerance] { return build_from(linearize, geometry_of<ON_NurbsSurface>(surface), positive(tolerance)); });
}

}
