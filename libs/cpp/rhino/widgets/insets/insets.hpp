#pragma once

#import <Metal/Metal.h>

#include <array>
#include <expected>
#include <optional>

#include "rhino/errors.hpp"
#include "rhino/widgets/drawing/uniforms.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/text/candidates.hpp"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Candidate;
struct Capture;
class Reader;
struct Resolved_style;
struct Scene;
struct View;

struct Lens {
    ON_2dPoint at;
    double radius;
    std::optional<const ON_Curve&> clip;

    auto local(const ON_2dPoint& point) const -> ON_3dPoint { return ON_3dPoint{0.5, 0.5, 0.0} + ON_3dVector{(point - at) / (2.0 * radius)}; }

    auto includes(const ON_2dPoint& point) const -> bool { return clip ? RhinoPointInPlanarClosedCurve(local(point), *clip, ON_xy_plane, ON_ZERO_TOLERANCE) > 0 : point.DistanceTo(at) <= radius; }

    auto rim_toward(const ON_2dPoint& origin) const -> std::optional<ON_2dPoint> {
        const auto on_curve = [&](const ON_Curve& curve) {
            const ON_3dPoint point = local(origin);
            double parameter{};
            const bool outside = RhinoPointInPlanarClosedCurve(point, curve, ON_xy_plane, ON_ZERO_TOLERANCE) == 0 && curve.GetClosestPoint(point, &parameter);
            const auto located = [&] {
                const ON_3dPoint nearest = curve.PointAt(parameter);
                return at + 2.0 * radius * ON_2dVector{nearest.x - 0.5, nearest.y - 0.5};
            };
            return outside ? std::optional{located()} : std::nullopt;
        };
        const auto on_circle = [&] {
            const ON_2dVector away = origin - at;
            return away.Length() > radius ? std::optional{at + radius * away.UnitVector()} : std::nullopt;
        };
        return clip ? on_curve(*clip) : on_circle();
    }

    auto holds(const ON_BoundingBox& box, double margin) const -> bool {
        const ON_2dVector padding{margin, margin};
        const ON_2dPoint low = ON_2dPoint{box.m_min} - padding;
        const ON_2dPoint high = ON_2dPoint{box.m_max} + padding;
        const auto on_curve = [&](const ON_Curve& curve) {
            const ON_3dPoint start = local(low);
            const ON_3dPoint end = local(high);
            const std::array boundary{start, ON_3dPoint{end.x, start.y, 0.0}, end, ON_3dPoint{start.x, end.y, 0.0}, start};
            ON_3dPointArray points;
            points.Append(static_cast<int>(boundary.size()), boundary.data());
            return RhinoPlanarClosedCurveContainmentTest(ON_PolylineCurve{points}, curve, ON_xy_plane, ON_ZERO_TOLERANCE) == 2;
        };
        return box.IsValid() && (clip ? on_curve(*clip) : ON_BoundingBox{low, high}.MaximumDistanceTo(ON_3dPoint{at}) <= radius);
    }
};

struct Inset_image {
    id<MTLTexture> texture{};
    id<MTLTexture> overlay{};
    id<MTLBuffer> outline{};
    std::optional<double> scale{};
    rhino_widget_inset_annotations annotations{rhino_widget_inset_annotations_none};
    bool bottom_up{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto lens_of(const Rows& rows [[clang::lifetimebound]], const rhino_inset& inset, const Candidate& candidate) -> Lens {
    return {.at = candidate.anchor.at, .radius = 0.5 * candidate.anchor.box.Diagonal().x, .clip = inset_clip(rows, inset)};
}

auto capture_of(const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Lens& lens, CRhinoDisplayPipeline& pipeline) -> std::optional<Inset_image>;

auto draw_effect(Scene& state, const Reader& reader, const rhino_inset& inset, const Candidate& candidate, const Resolved_style& style, const View& view, CRhinoDisplayPipeline& pipeline)
    -> std::expected<void, values::Rhino_error>;

}
