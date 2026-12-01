#include <concepts>
#include <functional>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

#include "scripting/handles.hpp"
#include "widgets/engines.hpp"
#include "widgets/widgets.h"

// --- [SERVICES] ------------------------------------------------------------------------

namespace rasm::rhino::widgets {

// --- [LIFETIME]

DefinedWidgetGeometry::DefinedWidgetGeometry(std::shared_ptr<WidgetEngine> engine, const ON_Xform& frame, std::optional<const CRhinoDoc&> document)
    : engine_{std::move(engine)}, frame_{frame} {
    SetTextureTransparency(engine_->definition().transparency);
    if (document) {
        SetDocument(*document);
    }
}

DefinedWidgetGeometry::DefinedWidgetGeometry(const DefinedWidgetGeometry& other)
    : CRhinoWidgetGeometry{other}, engine_{other.engine_}, frame_{other.frame_} {}

DefinedWidgetGeometry::~DefinedWidgetGeometry() = default;

// --- [IDENTITY]

auto DefinedWidgetGeometry::ClassId() const -> const ON_ClassId* { return &engine_->classes().geometry.get(); }

auto DefinedWidgetGeometry::CopyFrom(const ON_Object* source) -> bool {
    const std::optional<const DefinedWidgetGeometry&> other = source == nullptr ? std::nullopt : kind_of<const DefinedWidgetGeometry>(*source, engine_->classes().geometry);
    if (!other) {
        return false;
    }
    CRhinoWidgetGeometry::operator=(*other);
    engine_ = other->engine_;
    frame_ = other->frame_;
    return true;
}

auto DefinedWidgetGeometry::Internal_DeepCopy() const -> ON_Object* { return std::make_unique<DefinedWidgetGeometry>(*this).release(); }

// --- [GEOMETRY]

namespace {

auto stretch_of(const ON_Xform& xform, const ON_3dVector& axis) -> double { return (xform * axis).Length(); }

auto scale(const ON_Interval& interval, double factor) -> ON_Interval { return {interval[0] * factor, interval[1] * factor}; }

auto place(const ON_Xform& xform, ON_Plane plane) -> std::optional<ON_Plane> { return plane.Transform(xform) ? std::optional{plane} : std::nullopt; }

auto place(const ON_Xform& xform, ON_Circle circle) -> std::optional<ON_Circle> { return circle.Transform(xform) ? std::optional{circle} : std::nullopt; }

auto place(const ON_Xform& xform, ON_Arc arc) -> std::optional<ON_Arc> { return arc.Transform(xform) ? std::optional{arc} : std::nullopt; }

auto place(const ON_Xform& xform, ON_Sphere sphere) -> std::optional<ON_Sphere> { return sphere.Transform(xform) ? std::optional{sphere} : std::nullopt; }

auto place(const ON_Xform& xform, const ON_Ellipse& ellipse) -> std::optional<ON_Ellipse> {
    const auto [first, second] = ellipse.radius;
    return place(xform, ellipse.plane).transform([&xform, &ellipse, first, second](const ON_Plane& plane) {
        return ON_Ellipse{plane, first * stretch_of(xform, ellipse.plane.xaxis), second * stretch_of(xform, ellipse.plane.yaxis)};
    });
}

auto place(const ON_Xform& xform, const ON_Cylinder& cylinder) -> std::optional<ON_Cylinder> {
    const auto [low, high] = cylinder.height;
    const double stretch = stretch_of(xform, cylinder.circle.plane.zaxis);
    return place(xform, cylinder.circle).transform([low, high, stretch](const ON_Circle& circle) {
        ON_Cylinder moved{circle};
        auto& [bottom, top] = moved.height;
        bottom = low * stretch;
        top = high * stretch;
        return moved;
    });
}

struct Emitter {
    std::reference_wrapper<DefinedWidgetGeometry> geometry;
    std::reference_wrapper<IRhWidgetDrawCache> cache;
    std::optional<IRhWidgetDrawCacheEx3&> extended;
    std::reference_wrapper<const ON_Font> font;
    ON_Xform placement;
    ON_UUID object;

    template <std::invocable Draw>
    auto textured(const std::vector<ON_Texture>& textures, Draw draw) const -> void {
        geometry.get().SetTexturesForDrawCache(textures);
        std::invoke(draw);
        geometry.get().SetTexturesForDrawCache({});
    }

    auto operator()(const ON_Line& line) const -> void { cache.get().AddLine(placement * line.from, placement * line.to, object); }

    auto operator()(const Arrow& arrow) const -> void { cache.get().AddArrow(placement * arrow.line.from, placement * arrow.line.to, object); }

    auto operator()(const DottedLine& line) const -> void { cache.get().AddDottedLine(placement * line.line.from, placement * line.line.to, object); }

    auto operator()(const ON_Arc& arc) const -> void {
        if (const std::optional<ON_Arc> moved = place(placement, arc)) {
            cache.get().AddArc(*moved, object);
        }
    }

    auto operator()(const ON_Circle& circle) const -> void {
        if (const std::optional<ON_Circle> moved = place(placement, circle)) {
            cache.get().AddCircle(*moved, object);
        }
    }

    auto operator()(const ON_Ellipse& ellipse) const -> void {
        if (const std::optional<ON_Ellipse> moved = place(placement, ellipse)) {
            cache.get().AddEllipse(*moved, object);
        }
    }

    auto operator()(const ClippingPlane& plane) const -> void {
        cache.get().AddClippingPlane(placement * plane.corner_a, placement * plane.corner_b, placement * plane.corner_c, placement * plane.corner_d, object);
    }

    auto operator()(const Text& text) const -> void {
        const std::optional<ON_Plane> plane = place(placement, text.plane);
        if (extended && plane) {
            extended->AddText(static_cast<const wchar_t*>(text.text), *plane, text.height * stretch_of(placement, text.plane.yaxis), &font.get(), object);
        }
    }

    auto operator()(const PlaneTexture& texture) const -> void {
        const std::optional<ON_Plane> plane = place(placement, texture.plane);
        if (extended && plane) {
            extended->AddTexture(
                *plane, scale(texture.x, stretch_of(placement, texture.plane.xaxis)), scale(texture.y, stretch_of(placement, texture.plane.yaxis)), texture.texture, object, texture.transparency);
        }
    }

    auto operator()(const SphereTexture& texture) const -> void {
        const std::optional<ON_Sphere> sphere = place(placement, texture.sphere);
        if (extended && sphere) {
            extended->AddTexture(*sphere, texture.horizontal[0], texture.horizontal[1], texture.vertical[0], texture.vertical[1], texture.texture, object, texture.transparency);
        }
    }

    auto operator()(const CylinderTexture& texture) const -> void {
        const std::optional<ON_Cylinder> cylinder = place(placement, texture.cylinder);
        if (extended && cylinder) {
            extended->AddTexture(*cylinder, texture.horizontal[0], texture.horizontal[1], texture.texture, object, texture.transparency);
        }
    }

    auto operator()(const CylinderCapTexture& texture) const -> void {
        const std::optional<ON_Cylinder> cylinder = place(placement, texture.cylinder);
        if (extended && cylinder) {
            extended->AddTextureCap(*cylinder, texture.top, texture.texture, object, texture.transparency);
        }
    }

    auto operator()(const Box& box) const -> void {
        textured(box.textures, [this, &box] { geometry.get().AddBoxToDrawCache(cache, placement * box.xform, object); });
    }

    auto operator()(const Plane& plane) const -> void {
        textured(plane.textures, [this, &plane] { geometry.get().AddPlaneToDrawCache(cache, placement * plane.xform, object, plane.capped, plane.normal); });
    }

    auto operator()(const Cylinder& cylinder) const -> void {
        textured(cylinder.textures,
                 [this, &cylinder] { geometry.get().AddCylinderToDrawCache(cache, placement * cylinder.xform, object, cylinder.capped, cylinder.sweep ? &*cylinder.sweep : nullptr); });
    }

    auto operator()(const Ellipsoid& ellipsoid) const -> void {
        textured(ellipsoid.textures, [this, &ellipsoid] { geometry.get().AddEllipsoidToDrawCache(cache, placement * ellipsoid.xform, object, ellipsoid.sweep ? &*ellipsoid.sweep : nullptr); });
    }

    auto operator()(const Axes& axes) const -> void { geometry.get().AddAxesToDrawCache(cache, placement * axes.xform, object); }
};

}

auto DefinedWidgetGeometry::Transform(const ON_Xform& xform) -> bool {
    frame_ = xform * frame_;
    return CRhinoWidgetGeometry::Transform(xform);
}

auto DefinedWidgetGeometry::AddToDrawCache(IRhWidgetDrawCache& cache, const ON_Xform& local, const UUID& object) -> bool {
    const ON_Xform placement = local * frame_;
    IRhWidgetDrawCacheEx3* const extended = dynamic_cast<IRhWidgetDrawCacheEx3*>(&cache);
    const CRhinoDoc* const document = Document();
    const ON_Font& font = document == nullptr ? ON_Font::Default : document->m_dimstyle_table.CurrentDimStyle().Font();
    for (const Primitive& primitive : engine_->definition().primitives) {
        const ON_UUID owner = ON_UuidIsNil(primitive.object) ? object : primitive.object;
        const std::optional<CRhWidgetDrawAttr> previous = primitive.style.transform([&cache, &owner](CRhWidgetDrawAttr style) {
            style.m_uuid_object = owner;
            return cache.SetDrawAttr(style);
        });
        primitive.shape.visit(Emitter{
            .geometry = *this,
            .cache = cache,
            .extended = extended == nullptr ? std::nullopt : std::optional<IRhWidgetDrawCacheEx3&>{*extended},
            .font = font,
            .placement = placement,
            .object = owner,
        });
        if (previous) {
            cache.SetDrawAttr(*previous);
        }
    }
    return true;
}

// --- [FRAME]

auto DefinedWidgetGeometry::frame() const noexcept [[clang::lifetimebound]] -> const ON_Xform& { return frame_; }

auto DefinedWidgetGeometry::place(const ON_Xform& frame) noexcept -> void { frame_ = frame; }

}
