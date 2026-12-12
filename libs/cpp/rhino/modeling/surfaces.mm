#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>

#include <bit>
#include <memory>
#include <ranges>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/modeling/modeling.h"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto straighten(const ON_Geometry& geometry, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    const auto* const brep = ON_Brep::Cast(&geometry);
    const auto smooth_surface = [tolerance](const ON_Surface& surface) {
        return modify(std::unique_ptr<ON_Surface>{surface.DuplicateSurface()}, [tolerance](ON_Surface& staged) { return RhinoMakeG1Surface(staged, tolerance); });
    };
    return brep != nullptr ? modify(std::unique_ptr<ON_Brep>{ON_Brep::New(*brep)}, [tolerance](ON_Brep& staged) { return RhinoStraightenBrep(staged, tolerance) > 0; })
                           : cast<ON_Surface>(geometry).and_then(smooth_surface);
}

auto fit_geometry(const ON_Geometry& geometry, rasm_rhino_fit_kind kind, double tolerance) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    switch (kind) {
    case rasm_rhino_fit_kind_straighten:
        return straighten(geometry, tolerance);
    case rasm_rhino_fit_kind_linearize:
        return cast<ON_NurbsSurface>(geometry).and_then([&](const ON_NurbsSurface& surface) {
            return modify(std::unique_ptr<ON_NurbsSurface>{ON_NurbsSurface::New()}, [&](ON_NurbsSurface& fit) { return RhinoMakePiecewiseLinearSurface(surface, tolerance, fit); });
        });
    case rasm_rhino_fit_kind_polyline:
        return cast<ON_NurbsCurve>(geometry).and_then([&](const ON_NurbsCurve& curve) {
            return modify(std::unique_ptr<ON_NurbsCurve>{ON_NurbsCurve::New()}, [&](ON_NurbsCurve& fit) { return RhinoMakePiecewiseLinearCurve(curve, tolerance, fit); });
        });
    }
    return std::unexpected{Refusal::invalid};
}

auto blend_patches(const ON_SimpleArray<const ON_Curve*>& boundaries, const rasm_rhino_multiblend& options, ON_SimpleArray<ON_NurbsSurface*>& patches) -> std::expected<void, Refusal> {
    const auto tolerance = options.tolerance;
    switch (options.kind) {
    case rasm_rhino_multiblend_center_kind_automatic:
        return require(RhinoMakeMultiBlend(boundaries, tolerance, options.spans, options.continuity, patches), Refusal::declined);
    case rasm_rhino_multiblend_center_kind_center:
        return point_of(options.center).and_then([&](ON_3dPoint center) {
            return require(RhinoMakeMultiBlend(boundaries, center, tolerance, options.spans, options.continuity, patches), Refusal::declined);
        });
    case rasm_rhino_multiblend_center_kind_center_and_normal: {
        auto normal = std::bit_cast<ON_3dVector>(options.normal);
        return build_from([&](ON_3dPoint center,
                              ON_3dVector direction) { return require(RhinoMakeMultiBlend(boundaries, center, direction, tolerance, options.spans, options.continuity, patches), Refusal::declined); },
            point_of(options.center),
            require(normal.IsValid() && normal.Unitize(), Refusal::invalid).transform([&] { return normal; }));
    }
    }
    return std::unexpected{Refusal::invalid};
}

auto blend(const ON_SimpleArray<const ON_Curve*>& boundaries, const rasm_rhino_multiblend& options, ON_SimpleArray<ON_Geometry*>& result) -> std::expected<void, Refusal> {
    ON_SimpleArray<ON_NurbsSurface*> patches;
    const auto cleanup = boost::scope::scope_exit{[&] { std::ranges::for_each(patches, [](ON_NurbsSurface* surface) { const std::unique_ptr<ON_NurbsSurface> released{surface}; }); }};
    return require(boundaries.Count() >= 3 && ON_IsValidPositiveNumber(options.tolerance) && options.spans > 0 && options.continuity >= 0 && options.continuity <= 2, Refusal::out_of_range)
        .and_then([&] { return blend_patches(boundaries, options, patches); })
        .and_then([&] { return require(patches.Count() > 0 && std::ranges::all_of(patches, [](const ON_NurbsSurface* patch) { return patch && patch->IsValid(); }), Refusal::invalid); })
        .and_then([&] {
            ON_SimpleArray<ON_Geometry*> output;
            return require(assign_range(output, patches), Refusal::out_of_memory).transform([&] {
                result = std::move(output);
                patches.Empty();
            });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_geometry_fit(const void* geometry, rasm_rhino_fit_kind kind, double tolerance, void* _Nullable* _Nonnull fit) noexcept {
    return boundary(borrowed(fit),
        [=] { return build_from([&](const ON_Geometry& lent, double accuracy) { return fit_geometry(lent, kind, accuracy); }, geometry_of<ON_Geometry>(geometry), positive(tolerance)); });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_multi_blend_create(const void* boundaries, const rasm_rhino_multiblend* options, void* surfaces) noexcept {
    return boundary(blend, borrowed(static_cast<const ON_SimpleArray<const ON_Curve*>*>(boundaries)), borrowed(options), borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(surfaces)));
}

}
