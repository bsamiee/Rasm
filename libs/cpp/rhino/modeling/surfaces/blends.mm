#include "rhino/modeling/surfaces/blends.h"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <expected>
#include <memory>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"

namespace rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto make_patches(const ON_SimpleArray<const ON_Curve*>& boundaries, const rasm_rhino_multi_blend& options, ON_SimpleArray<ON_NurbsSurface*>& patches) -> std::expected<void, values::Rhino_error> {
    const auto make = [&](const auto&... center) {
        return values::require(RhinoMakeMultiBlend(boundaries, center..., options.tolerance, options.spans, options.continuity, patches), values::Rhino_error::declined);
    };
    return values::visit_enumerator(options.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_multi_blend_center_kind_automatic>) { return make(); },
            [&](magic_enum::enum_constant<rasm_rhino_multi_blend_center_kind_center>) { return values::point_of(options.center).and_then(make); },
            [&](magic_enum::enum_constant<rasm_rhino_multi_blend_center_kind_center_and_normal>) {
                const auto normal = std::bit_cast<ON_3dVector>(options.normal).UnitVector();
                return values::build_from(make, values::point_of(options.center), values::require(normal.IsUnitVector(), values::Rhino_error::invalid).transform([&] { return normal; }));
            }
        });
}

auto blend(const ON_SimpleArray<const ON_Curve*>& boundaries, const rasm_rhino_multi_blend& options, ON_SimpleArray<ON_Geometry*>& result) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_NurbsSurface*> patches;
    const auto cleanup = boost::scope::scope_exit{[&] { std::ranges::for_each(patches, [](ON_NurbsSurface* surface) { const std::unique_ptr<ON_NurbsSurface> released{surface}; }); }};
    return values::require(
        boundaries.Count() >= 3 && ON_IsValidPositiveNumber(options.tolerance) && options.spans > 0 && options.continuity >= 0 && options.continuity <= 2, values::Rhino_error::out_of_range)
        .and_then([&] { return make_patches(boundaries, options, patches); })
        .and_then(
            [&] { return values::require(patches.Count() > 0 && std::ranges::all_of(patches, [](const ON_NurbsSurface* patch) { return patch && patch->IsValid(); }), values::Rhino_error::invalid); })
        .and_then([&] {
            ON_SimpleArray<ON_Geometry*> output;
            return values::assign_range(output, patches).transform([&] {
                result = std::move(output);
                patches.Empty();
            });
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_multi_blend_create(const void* boundaries, const rasm_rhino_multi_blend* blend, void* surfaces) noexcept {
    return values::boundary(modeling::blend,
        values::borrowed(static_cast<const ON_SimpleArray<const ON_Curve*>*>(boundaries)),
        values::borrowed(blend),
        values::borrowed(static_cast<ON_SimpleArray<ON_Geometry*>*>(surfaces)));
}

}
