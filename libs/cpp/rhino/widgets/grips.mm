#include <algorithm>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <variant>

#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/widgets/state.hpp"
#include "rhino/widgets/widgets.h"

namespace rasm::rhino::widgets {

// --- [SERVICES] ------------------------------------------------------------------------

// --- [LIFETIME]

DefinedWidgetGrip::DefinedWidgetGrip(std::shared_ptr<WidgetEngine> engine, int index)
    : engine_{std::move(engine)}, index_{index} {
    SetGripColor(grip_at(engine_->definition(), index_).transform([](const Grip& grip) { return grip.color; }).value_or(ON_Color::UnsetColor));
}

DefinedWidgetGrip::DefinedWidgetGrip(const DefinedWidgetGrip& other)
    : engine_{other.engine_}, index_{other.index_} {
    CRhinoGripObject::operator=(other);
    SetGripColor(other.GripColor());
}

DefinedWidgetGrip::~DefinedWidgetGrip() = default;

// --- [IDENTITY]

auto DefinedWidgetGrip::ClassId() const -> const ON_ClassId* { return &engine_->classes().grip.get(); }

auto DefinedWidgetGrip::CopyFrom(const ON_Object* source) -> bool {
    const std::optional<const DefinedWidgetGrip&> other = source == nullptr ? std::nullopt : kind_of<const DefinedWidgetGrip>(*source, engine_->classes().grip);
    if (!other) {
        return false;
    }
    CRhinoGripObject::operator=(*other);
    engine_ = other->engine_;
    index_ = other->index_;
    SetGripColor(other->GripColor());
    return true;
}

auto DefinedWidgetGrip::Internal_DeepCopy() const -> ON_Object* { return std::make_unique<DefinedWidgetGrip>(*this).release(); }

// --- [DRAGGING]

namespace {

struct Placement {
    ON_Xform xform;
    ON_Xform inverse;
};

auto placement_of(const CRhinoWidget& widget) -> std::optional<Placement> {
    ON_Xform local = ON_Xform::IdentityTransformation;
    ON_Xform trans = ON_Xform::IdentityTransformation;
    widget.GetXformLocal(local);
    if (!widget.GetXformTrans(trans)) {
        return std::nullopt;
    }
    const ON_Xform xform = local * trans;
    ON_Xform inverse = xform;
    return inverse.Invert() ? std::optional{Placement{.xform = xform, .inverse = inverse}} : std::nullopt;
}

auto closest(const ON_Curve& curve, const ON_3dPoint& point) -> ON_3dPoint {
    double parameter = 0.0;
    return curve.GetClosestPoint(point, &parameter) ? curve.PointAt(parameter) : point;
}

struct Nearest {
    ON_3dPoint point;

    auto operator()(std::monostate) const -> ON_3dPoint { return point; }
    auto operator()(const ON_Line& line) const -> ON_3dPoint { return line.ClosestPointTo(point); }
    auto operator()(const ON_Arc& arc) const -> ON_3dPoint { return arc.ClosestPointTo(point); }
    auto operator()(const ON_Circle& circle) const -> ON_3dPoint { return circle.ClosestPointTo(point); }
    auto operator()(const ON_Plane& plane) const -> ON_3dPoint { return plane.ClosestPointTo(point); }
    auto operator()(const ON_Sphere& sphere) const -> ON_3dPoint { return sphere.ClosestPointTo(point); }
    auto operator()(const ON_Cylinder& cylinder) const -> ON_3dPoint { return cylinder.ClosestPointTo(point); }
    auto operator()(const std::shared_ptr<const ON_Curve>& curve) const -> ON_3dPoint { return closest(*curve, point); }
};

struct Along {
    ON_Line ray;
    ON_3dPoint proposed;

    auto onto(const ON_Plane& plane) const -> ON_3dPoint {
        double parameter = 0.0;
        return ON_Intersect(ray, plane, &parameter) ? ray.PointAt(parameter) : plane.ClosestPointTo(proposed);
    }

    auto operator()(std::monostate) const -> ON_3dPoint { return proposed; }

    auto operator()(const ON_Line& line) const -> ON_3dPoint {
        double along_ray = 0.0;
        double along_line = 0.0;
        return ON_Intersect(ray, line, &along_ray, &along_line) ? line.PointAt(along_line) : line.ClosestPointTo(proposed);
    }

    auto operator()(const ON_Arc& arc) const -> ON_3dPoint { return arc.ClosestPointTo(onto(arc.plane)); }
    auto operator()(const ON_Circle& circle) const -> ON_3dPoint { return circle.ClosestPointTo(onto(circle.plane)); }
    auto operator()(const ON_Plane& plane) const -> ON_3dPoint { return onto(plane); }

    auto operator()(const ON_Sphere& sphere) const -> ON_3dPoint {
        ON_3dPoint first = ON_3dPoint::UnsetPoint;
        ON_3dPoint second = ON_3dPoint::UnsetPoint;
        const int hits = ON_Intersect(ray, sphere, first, second);
        return hits == 0 ? second : hits == 1 ? first : std::ranges::min({first, second}, {}, [this](const ON_3dPoint& point) { return ray.from.DistanceTo(point); });
    }

    auto operator()(const ON_Cylinder& cylinder) const -> ON_3dPoint {
        ON_3dPoint first = ON_3dPoint::UnsetPoint;
        ON_3dPoint second = ON_3dPoint::UnsetPoint;
        const int hits = ON_Intersect(ray, cylinder, first, second);
        return hits == 0   ? second
               : hits == 1 ? first
               : hits == 2 ? std::ranges::min({first, second}, {}, [this](const ON_3dPoint& point) { return ray.from.DistanceTo(point); })
                           : cylinder.ClosestPointTo(proposed);
    }

    auto operator()(const std::shared_ptr<const ON_Curve>& curve) const -> ON_3dPoint { return closest(*curve, proposed); }
};

auto find_snap(const CRhinoViewport& viewport, const ON_Line& line, const Placement& placement, std::span<const ON_3dPoint> targets, const CRhinoObject& grip) -> std::optional<ON_3dPoint> {
    const CRhinoView* const view = viewport.ParentView();
    const std::optional<ON_Xform> screen = [&viewport] {
        ON_Xform xform = ON_Xform::IdentityTransformation;
        return viewport.VP().GetXform(ON::world_cs, ON::screen_cs, xform) ? std::optional{xform} : std::nullopt;
    }();
    if (view == nullptr || targets.empty() || !screen) {
        return std::nullopt;
    }
    const ON_3dPoint mouse = *screen * line.from;
    CRhinoSnapContext context;
    if (!context.SetSnapXform(view, mouse.x, mouse.y)) {
        return std::nullopt;
    }
    return std::ranges::fold_left(targets | std::views::transform([&context, &grip, &placement](const ON_3dPoint& target) { return point_snap(context, grip, placement.xform * target); }),
                                  std::optional<CRhinoSnapEvent>{},
                                  [](std::optional<CRhinoSnapEvent> best, const std::optional<CRhinoSnapEvent>& candidate) {
                                      if (best && candidate) {
                                          best->CompareAndUpdate(*candidate);
                                      }
                                      return best ? best : candidate;
                                  })
        .transform([](const CRhinoSnapEvent& event) { return event.m_snap___point; });
}

}

auto DefinedWidgetGrip::DragGrip(CRhinoViewport& viewport, ON_Line line, ON_3dVector delta) -> void {
    const CRhinoWidget* const owner = CRhinoWidget::Cast(Owner());
    const std::optional<const Grip&> grip = grip_at(engine_->definition(), index_);
    const std::optional<Placement> placement = owner == nullptr ? std::nullopt : placement_of(*owner);
    if (!grip || !placement) {
        CRhinoWidgetGrip::DragGrip(viewport, line, delta);
        return;
    }
    const Grip& held = *grip;
    const Placement& placed = *placement;
    const ON_Line ray = [&line, &placed] {
        ON_Line local = line;
        local.Transform(placed.inverse);
        return local;
    }();
    const ON_3dPoint along = held.constraint.visit(Along{.ray = ray, .proposed = placed.inverse * (GripBasePoint() + delta)});
    const ON_3dPoint target = find_snap(viewport, line, placed, held.snaps, *this)
                                  .transform([&held, &placed](const ON_3dPoint& point) { return held.constraint.visit(Nearest{.point = placed.inverse * point}); })
                                  .value_or(along);
    MoveGrip(placed.xform * target);
}

}
