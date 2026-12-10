#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <expected>
#include <memory>
#include <span>
#include <utility>

#include "rhino/modeling/modeling.h"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::modeling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto offset_normal(const ON_Surface& surface, const ON_NurbsCurve& curve, std::span<const rasm_rhino_radius_spline_data> heights) -> std::expected<std::unique_ptr<ON_Geometry>, Refusal> {
    if (heights.empty() || !std::in_range<int>(heights.size())) {
        return std::unexpected{Refusal::out_of_range};
    }
    if (!std::ranges::all_of(heights, [](const rasm_rhino_radius_spline_data& height) { return ON_IsValid(height.t) && ON_IsValid(height.distance); })
        || std::ranges::adjacent_find(heights, std::ranges::greater_equal{}, &rasm_rhino_radius_spline_data::t) != heights.end()) {
        return std::unexpected{Refusal::invalid};
    }
    return simple_array_of(heights, [](const rasm_rhino_radius_spline_data& height) { return MakeRadiusSplineData{.m_t = height.t, .m_distance = height.distance}; })
        .and_then([&surface, &curve](const ON_SimpleArray<MakeRadiusSplineData>& data) {
            const std::unique_ptr<const ON_NurbsCurve> spline{RhinoMakeRadiusSpline(curve.Domain(), data, curve.IsClosed())};
            return spline == nullptr                                              ? std::unexpected{Refusal::declined}
                   : curve.Dimension() != 3 || spline->Domain() != curve.Domain() ? std::unexpected{Refusal::mismatched}
                                                                                  : adopt(std::unique_ptr<ON_Geometry>{RhinoOffsetCurveNormal(&surface, &curve, spline.get())});
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status
rasm_rhino_modeling_curve_offset_normal(const void* surface, const void* curve, const rasm_rhino_radius_spline_data* _Nullable heights, size_t count, void* _Nullable* _Nonnull offset) noexcept {
    return boundary(borrowed(offset),
                    [surface, curve, heights, count] { return build_from(offset_normal, geometry_of<ON_Surface>(surface), geometry_of<ON_NurbsCurve>(curve), elements_of(heights, count)); });
}

}
