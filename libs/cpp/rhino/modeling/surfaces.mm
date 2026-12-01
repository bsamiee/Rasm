#include <functional>
#include <memory>

#include "rhino/modeling/geometry.hpp"
#include "rhino/modeling/modeling.h"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto straighten(const ON_Surface& surface, double tolerance) {
    return modify(std::unique_ptr<ON_Surface>{surface.DuplicateSurface()}, [tolerance](ON_Surface& straightened) {
        RhinoMakeG1Surface(straightened, tolerance);
        return true;
    });
}

auto linearize(const ON_NurbsSurface& surface, double tolerance) {
    return modify(std::unique_ptr<ON_NurbsSurface>{ON_NurbsSurface::New()}, [&surface, tolerance](ON_NurbsSurface& linear) { return RhinoMakePiecewiseLinearSurface(surface, tolerance, linear); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_modeling_surface_straighten(const void* _Nonnull surface, double tolerance, void* _Nullable* _Nonnull straightened) noexcept {
    return status_of(build_from(straighten, cast<ON_Surface>(*static_cast<const ON_Geometry*>(surface)), positive(tolerance)).and_then(std::identity{}), *straightened);
}

extern "C" RasmRhinoStatus rasm_rhino_modeling_surface_linearize(const void* _Nonnull surface, double tolerance, void* _Nullable* _Nonnull linear) noexcept {
    return status_of(build_from(linearize, cast<ON_NurbsSurface>(*static_cast<const ON_Geometry*>(surface)), positive(tolerance)).and_then(std::identity{}), *linear);
}

}
