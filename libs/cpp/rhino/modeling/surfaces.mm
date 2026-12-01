#include <expected>
#include <memory>

#include "rhino/modeling/modeling.h"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto straighten(const ON_Surface& surface, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return positive(tolerance).and_then([&surface](double checked) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
        std::unique_ptr<ON_Surface> straightened{surface.DuplicateSurface()};
        if (straightened == nullptr) {
            return std::unexpected{Refusal::Declined};
        }
        RhinoMakeG1Surface(*straightened, checked);
        return straightened;
    });
}

auto linearize(const ON_NurbsSurface& surface, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    return positive(tolerance).and_then([&surface](double checked) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
        std::unique_ptr<ON_NurbsSurface> linear{ON_NurbsSurface::New()};
        if (!RhinoMakePiecewiseLinearSurface(surface, checked, *linear)) {
            return std::unexpected{Refusal::Declined};
        }
        return linear;
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_modeling_surface_straighten(const void* _Nonnull surface, double tolerance, void* _Nullable* _Nonnull straightened) noexcept {
    return status_of(cast<ON_Surface>(*static_cast<const ON_Geometry*>(surface)).and_then([tolerance](const ON_Surface& source) { return straighten(source, tolerance); }), *straightened);
}

extern "C" RasmRhinoStatus rasm_rhino_modeling_surface_linearize(const void* _Nonnull surface, double tolerance, void* _Nullable* _Nonnull linear) noexcept {
    return status_of(cast<ON_NurbsSurface>(*static_cast<const ON_Geometry*>(surface)).and_then([tolerance](const ON_NurbsSurface& source) { return linearize(source, tolerance); }), *linear);
}

}
