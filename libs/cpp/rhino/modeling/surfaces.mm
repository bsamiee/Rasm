#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <expected>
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

constexpr Correspondence fits{
    Row{
        .encoded = rasm_rhino_fit_kind_straighten,
        .decoded = +[](const ON_Geometry& geometry, double tolerance) static -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
            const auto* const brep = ON_Brep::Cast(&geometry);
            return brep != nullptr ? modify(std::unique_ptr<ON_Brep>{ON_Brep::New(*brep)}, [tolerance](ON_Brep& staged) { return RhinoStraightenBrep(staged, tolerance) > 0; })
                                   : cast<ON_Surface>(geometry).and_then([tolerance](const ON_Surface& surface) {
                                         return modify(std::unique_ptr<ON_Surface>{surface.DuplicateSurface()}, [tolerance](ON_Surface& staged) { return RhinoMakeG1Surface(staged, tolerance); });
                                     });
        },
    },
    Row{
        .encoded = rasm_rhino_fit_kind_linearize,
        .decoded = +[](const ON_Geometry& geometry, double tolerance) static -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
            return cast<ON_NurbsSurface>(geometry).and_then([&](const ON_NurbsSurface& surface) {
                return modify(std::make_unique<ON_NurbsSurface>(), [&](ON_NurbsSurface& fit) { return RhinoMakePiecewiseLinearSurface(surface, tolerance, fit); });
            });
        },
    },
    Row{
        .encoded = rasm_rhino_fit_kind_polyline,
        .decoded = +[](const ON_Geometry& geometry, double tolerance) static -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
            return cast<ON_NurbsCurve>(geometry).and_then(
                [&](const ON_NurbsCurve& curve) { return modify(std::make_unique<ON_NurbsCurve>(), [&](ON_NurbsCurve& fit) { return RhinoMakePiecewiseLinearCurve(curve, tolerance, fit); }); });
        },
    },
};

static_assert(fits.rows.size() == magic_enum::enum_count<rasm_rhino_fit_kind>());

constexpr Correspondence blends{
    Row{
        .encoded = rasm_rhino_multiblend_center_kind_automatic,
        .decoded = +[](const ON_SimpleArray<const ON_Curve*>& boundaries, const rasm_rhino_multiblend& options, ON_SimpleArray<ON_NurbsSurface*>& patches) static -> std::expected<bool, Refusal> {
            return RhinoMakeMultiBlend(boundaries, options.tolerance, options.spans, options.continuity, patches);
        },
    },
    Row{
        .encoded = rasm_rhino_multiblend_center_kind_center,
        .decoded = +[](const ON_SimpleArray<const ON_Curve*>& boundaries, const rasm_rhino_multiblend& options, ON_SimpleArray<ON_NurbsSurface*>& patches) static -> std::expected<bool, Refusal> {
            return point_of(options.center).transform([&](ON_3dPoint center) { return RhinoMakeMultiBlend(boundaries, center, options.tolerance, options.spans, options.continuity, patches); });
        },
    },
    Row{
        .encoded = rasm_rhino_multiblend_center_kind_center_and_normal,
        .decoded = +[](const ON_SimpleArray<const ON_Curve*>& boundaries, const rasm_rhino_multiblend& options, ON_SimpleArray<ON_NurbsSurface*>& patches) static -> std::expected<bool, Refusal> {
            const auto normal = std::bit_cast<ON_3dVector>(options.normal).UnitVector();
            return build_from(
                [&](ON_3dPoint center, ON_3dVector direction) { return RhinoMakeMultiBlend(boundaries, center, direction, options.tolerance, options.spans, options.continuity, patches); },
                point_of(options.center),
                require(normal.IsUnitVector(), Refusal::invalid).transform([&] { return normal; }));
        },
    },
};

static_assert(blends.rows.size() == magic_enum::enum_count<rasm_rhino_multiblend_center_kind>());

auto blend(const ON_SimpleArray<const ON_Curve*>& boundaries, const rasm_rhino_multiblend& options, ON_SimpleArray<ON_Geometry*>& result) -> std::expected<void, Refusal> {
    ON_SimpleArray<ON_NurbsSurface*> patches;
    const auto cleanup = boost::scope::scope_exit{[&] { std::ranges::for_each(patches, [](ON_NurbsSurface* surface) { const std::unique_ptr<ON_NurbsSurface> released{surface}; }); }};
    return require(boundaries.Count() >= 3 && ON_IsValidPositiveNumber(options.tolerance) && options.spans > 0 && options.continuity >= 0 && options.continuity <= 2, Refusal::out_of_range)
        .and_then([&] { return blends.decode(options.kind); })
        .and_then([&](auto make) { return make(boundaries, options, patches); })
        .and_then([](bool made) { return require(made, Refusal::declined); })
        .and_then([&] { return require(patches.Count() > 0 && std::ranges::all_of(patches, [](const ON_NurbsSurface* patch) { return patch && patch->IsValid(); }), Refusal::invalid); })
        .and_then([&] {
            ON_SimpleArray<ON_Geometry*> output;
            return assign_range(output, patches).transform([&] {
                result = std::move(output);
                patches.Empty();
            });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_modeling_geometry_fit(const void* geometry, rasm_rhino_fit_kind kind, double tolerance, void* _Nullable* _Nonnull fit) noexcept {
    return boundary(borrowed(fit), [=] {
        return build_from([](auto refit, const ON_Geometry& lent, double accuracy) { return refit(lent, accuracy); }, fits.decode(kind), geometry_of<ON_Geometry>(geometry), positive(tolerance));
    });
}

extern "C" rasm_rhino_status rasm_rhino_modeling_multi_blend_create(const void* boundaries, const rasm_rhino_multiblend* options, void* surfaces) noexcept {
    return boundary(blend, borrowed(static_cast<const ON_SimpleArray<const ON_Curve*>*>(boundaries)), borrowed(options), borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(surfaces)));
}

}
