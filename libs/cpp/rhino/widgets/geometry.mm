#include <cmath>
#include <concepts>
#include <functional>
#include <memory>
#include <optional>
#include <utility>
#include <vector>

#include "rhino/widgets/state.hpp"
#include "rhino/widgets/widgets.h"

namespace rasm::rhino::widgets {

// --- [SERVICES] ------------------------------------------------------------------------

// --- [LIFETIME]

DefinedWidgetGeometry::DefinedWidgetGeometry(std::shared_ptr<WidgetEngine> engine, const ON_Xform& frame, int moved_grip, std::optional<const CRhinoDoc&> document)
    : engine_{std::move(engine)}, frame_{frame}, moved_grip_{moved_grip} {
    SetTextureTransparency(engine_->definition().transparency);
    if (document) {
        SetDocument(*document);
    }
}

DefinedWidgetGeometry::DefinedWidgetGeometry(const DefinedWidgetGeometry& other)
    : CRhinoWidgetGeometry{other}, engine_{other.engine_}, frame_{other.frame_}, moved_grip_{other.moved_grip_} {
    CRhinoWidgetGeometry::operator=(other);
}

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
    moved_grip_ = other->moved_grip_;
    return true;
}

auto DefinedWidgetGeometry::Internal_DeepCopy() const -> ON_Object* { return std::make_unique<DefinedWidgetGeometry>(*this).release(); }

// --- [GEOMETRY]

namespace {

auto stretch_of(const ON_Xform& xform, const ON_3dVector& axis) -> double { return (xform * axis).Length(); }

auto scale(const ON_Interval& interval, double factor) -> ON_Interval { return {interval[0] * factor, interval[1] * factor}; }

template <typename Shape>
    requires requires(Shape shape, const ON_Xform& xform) {
        { shape.Transform(xform) } -> std::convertible_to<bool>;
    }
auto place(const ON_Xform& xform, Shape shape) -> std::optional<Shape> {
    return shape.Transform(xform) ? std::optional{shape} : std::nullopt;
}

auto place(const ON_Xform& xform, const ON_Ellipse& ellipse) -> std::optional<ON_Ellipse> {
    if (!xform.IsAffine()) {
        return std::nullopt;
    }
    const auto [first, second] = ellipse.radius;
    const ON_3dVector conjugate_a = xform * (first * ellipse.plane.xaxis);
    const ON_3dVector conjugate_b = xform * (second * ellipse.plane.yaxis);
    const double angle = 0.5 * std::atan2(2.0 * (conjugate_a * conjugate_b), (conjugate_a * conjugate_a) - (conjugate_b * conjugate_b));
    const ON_3dVector major = (std::cos(angle) * conjugate_a) + (std::sin(angle) * conjugate_b);
    const ON_3dVector minor = (std::cos(angle) * conjugate_b) - (std::sin(angle) * conjugate_a);
    const ON_Ellipse placed{ON_Plane{xform * ellipse.plane.origin, major, minor}, major.Length(), minor.Length()};
    return placed.IsValid() ? std::optional{placed} : std::nullopt;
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
    std::optional<IRhWidgetDrawCacheEx&> text_cache;
    std::optional<IRhWidgetDrawCacheEx2&> texture_cache;
    std::optional<IRhWidgetDrawCacheEx3&> cap_cache;
    std::reference_wrapper<const ON_Font> font;
    ON_Xform placement;
    ON_UUID object;

    template <std::invocable Draw>
    auto with_textures(const std::vector<ON_Texture>& textures, Draw draw) const -> void {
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
        if (const std::optional<ON_Ellipse> moved = place(placement, ON_Ellipse{circle})) {
            if (const auto& [radius, _] = moved->radius; moved->IsCircle()) {
                cache.get().AddCircle(ON_Circle{moved->plane, radius}, object);
            } else {
                cache.get().AddEllipse(*moved, object);
            }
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
        if (text_cache && plane) {
            text_cache->AddText(static_cast<const wchar_t*>(text.text), *plane, text.height * stretch_of(placement, text.plane.yaxis), &font.get(), object);
        }
    }

    auto operator()(const SurfaceTexture<ON_Plane>& texture) const -> void {
        const std::optional<ON_Plane> plane = place(placement, texture.surface);
        if (texture_cache && plane) {
            texture_cache->AddTexture(*plane,
                                      scale(texture.horizontal, stretch_of(placement, texture.surface.xaxis)),
                                      scale(texture.vertical, stretch_of(placement, texture.surface.yaxis)),
                                      texture.texture,
                                      object,
                                      texture.transparency);
        }
    }

    auto operator()(const SurfaceTexture<ON_Sphere>& texture) const -> void {
        const std::optional<ON_Sphere> sphere = place(placement, texture.surface);
        if (texture_cache && sphere) {
            texture_cache->AddTexture(*sphere, texture.horizontal[0], texture.horizontal[1], texture.vertical[0], texture.vertical[1], texture.texture, object, texture.transparency);
        }
    }

    auto operator()(const CylinderTexture& texture) const -> void {
        const std::optional<ON_Cylinder> cylinder = place(placement, texture.cylinder);
        if (texture_cache && cylinder) {
            texture_cache->AddTexture(*cylinder, texture.horizontal[0], texture.horizontal[1], texture.texture, object, texture.transparency);
        }
    }

    auto operator()(const CylinderCapTexture& texture) const -> void {
        const std::optional<ON_Cylinder> cylinder = place(placement, texture.cylinder);
        if (cap_cache && cylinder) {
            cap_cache->AddTextureCap(*cylinder, texture.top, texture.texture, object, texture.transparency);
        }
    }

    auto operator()(const Box& box) const -> void {
        with_textures(box.unit.textures, [this, &box] { geometry.get().AddBoxToDrawCache(cache, placement * box.unit.xform, object); });
    }

    auto operator()(const Plane& plane) const -> void {
        with_textures(plane.unit.textures, [this, &plane] { geometry.get().AddPlaneToDrawCache(cache, placement * plane.unit.xform, object, plane.capped, plane.normal); });
    }

    auto operator()(const Cylinder& cylinder) const -> void {
        with_textures(cylinder.unit.textures,
                      [this, &cylinder] { geometry.get().AddCylinderToDrawCache(cache, placement * cylinder.unit.xform, object, cylinder.capped, cylinder.sweep ? &*cylinder.sweep : nullptr); });
    }

    auto operator()(const Ellipsoid& ellipsoid) const -> void {
        with_textures(ellipsoid.unit.textures,
                      [this, &ellipsoid] { geometry.get().AddEllipsoidToDrawCache(cache, placement * ellipsoid.unit.xform, object, ellipsoid.sweep ? &*ellipsoid.sweep : nullptr); });
    }

    auto operator()(const Axes& axes) const -> void { geometry.get().AddAxesToDrawCache(cache, placement * axes.xform, object); }
};

}

auto DefinedWidgetGeometry::Transform(const ON_Xform& xform) -> bool {
    const bool transformed = CRhinoWidgetGeometry::Transform(xform);
    if (transformed) {
        frame_ = xform * frame_;
    }
    return transformed;
}

auto DefinedWidgetGeometry::AddToDrawCache(IRhWidgetDrawCache& cache, const ON_Xform& local, const UUID& object) -> bool {
    const ON_Xform placement = local * frame_;
    auto* const text_cache = dynamic_cast<IRhWidgetDrawCacheEx*>(&cache);
    auto* const texture_cache = dynamic_cast<IRhWidgetDrawCacheEx2*>(&cache);
    auto* const cap_cache = dynamic_cast<IRhWidgetDrawCacheEx3*>(&cache);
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
            .text_cache = text_cache == nullptr ? std::nullopt : std::optional<IRhWidgetDrawCacheEx&>{*text_cache},
            .texture_cache = texture_cache == nullptr ? std::nullopt : std::optional<IRhWidgetDrawCacheEx2&>{*texture_cache},
            .cap_cache = cap_cache == nullptr ? std::nullopt : std::optional<IRhWidgetDrawCacheEx3&>{*cap_cache},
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

auto DefinedWidgetGeometry::moved_grip() const noexcept -> int { return moved_grip_; }

}
