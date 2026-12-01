#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "runtime/handles.hpp"
#include "runtime/interop.hpp"
#include "runtime/session.hpp"
#include "widgets/state.hpp"
#include "widgets/widgets.h"

namespace rasm::rhino::widgets {

// --- [SERVICES] ------------------------------------------------------------------------

// --- [LIFETIME]

DefinedPhantomObject::DefinedPhantomObject(std::shared_ptr<PhantomEngine> engine, const ON_3dmObjectAttributes& attributes)
    : CRhinoPhantomObject{attributes}, engine_{std::move(engine)} {
    UpdateBoundingBox();
}

DefinedPhantomObject::DefinedPhantomObject(const DefinedPhantomObject& other)
    : CRhinoPhantomObject{other}, engine_{other.engine_} {}

DefinedPhantomObject::~DefinedPhantomObject() { engine_->detach(*this); }

// --- [IDENTITY]

auto DefinedPhantomObject::ClassId() const -> const ON_ClassId* { return &engine_->classes().phantom.get(); }

auto DefinedPhantomObject::CopyFrom(const ON_Object* source) -> bool {
    const std::optional<const DefinedPhantomObject&> other = source == nullptr ? std::nullopt : kind_of<const DefinedPhantomObject>(*source, engine_->classes().phantom);
    if (!other) {
        return false;
    }
    CRhinoPhantomObject::operator=(*other);
    const bool attached = engine_->attached(*this);
    engine_->detach(*this);
    engine_ = other->engine_;
    if (attached) {
        engine_->attach(*this);
    }
    return true;
}

auto DefinedPhantomObject::Internal_DeepCopy() const -> ON_Object* { return std::make_unique<DefinedPhantomObject>(*this).release(); }

auto DefinedPhantomObject::ShortDescription(bool plural) const -> const wchar_t* {
    if (const std::optional<Description>& description = engine_->definition().description) {
        return static_cast<const wchar_t*>(plural ? description->plural : description->singular);
    }
    return CRhinoPhantomObject::ShortDescription(plural);
}

// --- [DISPLAY]

auto DefinedPhantomObject::Draw(CRhinoDisplayPipeline& pipeline) const -> void {
    const PhantomDefinition& definition = engine_->definition();
    for (const ON_NurbsCurve& curve : definition.curves) {
        pipeline.DrawCurve(curve);
    }
    for (const ON_3dPoint& point : definition.points) {
        pipeline.DrawPoint(point);
    }
}

auto DefinedPhantomObject::BoundingBox() const -> ON_BoundingBox { return engine_->definition().box; }

auto DefinedPhantomObject::BoundingBox(const CRhinoViewport*) const -> ON_BoundingBox { return engine_->definition().box; }

// --- [SELECTION]

namespace {

struct Hit {
    ON_3dPoint point;
    double depth;
    double distance;
};

auto curve_hit(const CRhinoPickContext& context, const ON_NurbsCurve& curve) -> std::optional<Hit> {
    double parameter = 0.0;
    double depth = 0.0;
    double distance = 0.0;
    return context.PickNurbsCurve(curve, &parameter, &depth, &distance) ? std::optional{Hit{.point = curve.PointAt(parameter), .depth = depth, .distance = distance}} : std::nullopt;
}

auto point_hit(const CRhinoPickContext& context, const ON_3dPoint& point) -> std::optional<Hit> {
    double depth = 0.0;
    double distance = 0.0;
    return context.PickPoint(point, &depth, &distance) ? std::optional{Hit{.point = point, .depth = depth, .distance = distance}} : std::nullopt;
}

auto nearest_hit(const CRhinoPickContext& context, const PhantomDefinition& definition) -> std::optional<Hit> {
    const auto nearer = [](std::optional<Hit> best, std::optional<Hit> candidate) {
        return candidate && (!best || candidate->distance < best->distance || (!(best->distance < candidate->distance) && candidate->depth > best->depth)) ? candidate : best;
    };
    const std::optional<Hit> curved = std::ranges::fold_left(definition.curves | std::views::transform(std::bind_front(curve_hit, std::cref(context))), std::optional<Hit>{}, nearer);
    return std::ranges::fold_left(definition.points | std::views::transform(std::bind_front(point_hit, std::cref(context))), curved, nearer);
}

}

auto DefinedPhantomObject::Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int {
    const PhantomDefinition& definition = engine_->definition();
    bool inside = false;
    if (!context.PickBox(definition.box, &inside)) {
        return 0;
    }
    const std::optional<CRhinoObjRef> reference = [this, &context, &definition, inside]() -> std::optional<CRhinoObjRef> {
        switch (context.m_pick_style) {
        case CRhinoPickContext::no_pick:
            return std::nullopt;
        case CRhinoPickContext::point_pick:
            return nearest_hit(context, definition).transform([this, &context](const Hit& hit) {
                CRhinoObjRef selection{this, context};
                selection.SetSelectionPoint(hit.point);
                selection.SetSelectionDepth(hit.depth);
                selection.SetSelectionDistance(hit.distance);
                return selection;
            });
        case CRhinoPickContext::window_pick:
            return inside ? std::optional{CRhinoObjRef{this, context}} : std::nullopt;
        case CRhinoPickContext::crossing_pick:
            return inside || nearest_hit(context, definition) ? std::optional{CRhinoObjRef{this, context}} : std::nullopt;
        }
        std::unreachable();
    }();
    if (!reference) {
        return 0;
    }
    picked.Append(*reference);
    return 1;
}

auto DefinedPhantomObject::SnapTo(const CRhinoSnapContext& context, CRhinoSnapEvent& event) const -> bool {
    const PhantomDefinition& definition = engine_->definition();
    if (!context.SnapToBBox(definition.box)) {
        return false;
    }
    bool snapped = false;
    for (const ON_NurbsCurve& curve : definition.curves) {
        if (RhinoSnapToNurbsCurve(this, curve, context, event)) {
            snapped = true;
        }
    }
    if ((context.m_snap_mode & static_cast<unsigned int>(CRhinoAppSettings::os_point)) != 0U) {
        for (const ON_3dPoint& point : definition.points) {
            if (point_snap(context, *this, point).transform([&event](const CRhinoSnapEvent& candidate) { return event.CompareAndUpdate(candidate); }).value_or(false)) {
                snapped = true;
            }
        }
    }
    return snapped;
}

// --- [DOCUMENT]

auto DefinedPhantomObject::AddToDocNotification() -> void {
    CRhinoPhantomObject::AddToDocNotification();
    engine_->attach(*this);
}

auto DefinedPhantomObject::DeleteFromDocNotification() -> void {
    engine_->detach(*this);
    CRhinoPhantomObject::DeleteFromDocNotification();
}

// --- [DEFINITION]

auto DefinedPhantomObject::redefine() -> void { UpdateBoundingBox(); }

// --- [OPERATIONS] ----------------------------------------------------------------------

auto point_snap(const CRhinoSnapContext& context, const CRhinoObject& object, const ON_3dPoint& point) -> std::optional<CRhinoSnapEvent> {
    if (!context.SnapToPoint(point, context.m_bCheckVisibility)) {
        return std::nullopt;
    }
    CRhinoSnapEvent event;
    event.m_objref = CRhinoObjRef{&object};
    event.m_snap_mode = CRhinoAppSettings::os_point;
    event.m_near_point = point;
    event.m_snap___point = point;
    context.GetSnapDepth(point, &event.m_near_depth, &event.m_near_distance);
    event.m_snap_depth = event.m_near_depth;
    event.m_snap_distance = event.m_near_distance;
    return event;
}

namespace {

auto insert_phantom(CRhinoDoc& document, const std::shared_ptr<PhantomEngine>& engine) -> std::expected<ON_UUID, Refusal> {
    auto phantom = std::make_unique<DefinedPhantomObject>(engine, document.DefaultObjectAttributes());
    if (!document.AddObject(phantom.get())) {
        return std::unexpected{Refusal::Declined};
    }
    return phantom.release()->ModelObjectId();
}

auto add_phantom(const std::shared_ptr<State>& state, std::uint32_t document, const RasmRhinoPhantomDefinition& face, const RasmRhinoPhantomCallbacks& callbacks) -> std::expected<Created, Refusal> {
    return phantom_definition_of(face).and_then([&state, document, &callbacks](PhantomDefinition definition) {
        return document_of(document).and_then(
            [&state, &callbacks, &definition](CRhinoDoc& target) { return add<PhantomEngine>(state, std::move(definition), callbacks, std::bind_front(insert_phantom, std::ref(target))); });
    });
}

auto define_phantom(State& state, RasmRhinoHandle handle, const RasmRhinoPhantomDefinition& face) -> std::expected<void, Refusal> {
    return phantom_definition_of(face).and_then([&state, handle](PhantomDefinition definition) {
        return find<PhantomEngine>(state, handle).transform([&definition](const std::shared_ptr<PhantomEngine>& engine) {
            engine->define(std::move(definition));
            for (const unsigned int serial : engine->live()) {
                if (const std::optional<DefinedPhantomObject&> phantom = engine->object(serial)) {
                    phantom->redefine();
                }
            }
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_widgets_phantom_object_add(RasmRhinoSession* _Nonnull session,
                                                                 uint32_t document,
                                                                 const RasmRhinoPhantomDefinition* _Nonnull definition,
                                                                 RasmRhinoPhantomCallbacks callbacks,
                                                                 RasmRhinoPhantomObjectHandle* _Nonnull phantom,
                                                                 RasmRhinoUuid* _Nonnull id) noexcept {
    return status_of(add_phantom(session->widgets, document, *definition, callbacks).transform([phantom, id](const Created& created) noexcept {
        *phantom = {.handle = created.handle};
        *id = std::bit_cast<RasmRhinoUuid>(created.id);
    }));
}

extern "C" RasmRhinoStatus
rasm_rhino_widgets_phantom_object_define(RasmRhinoSession* _Nonnull session, RasmRhinoPhantomObjectHandle phantom, const RasmRhinoPhantomDefinition* _Nonnull definition) noexcept {
    return status_of(define_phantom(*session->widgets, phantom.handle, *definition));
}

extern "C" RasmRhinoStatus rasm_rhino_widgets_phantom_object_delete(RasmRhinoSession* _Nonnull session, RasmRhinoPhantomObjectHandle phantom) noexcept {
    return status_of(remove<PhantomEngine>(session->widgets, phantom.handle));
}

}
