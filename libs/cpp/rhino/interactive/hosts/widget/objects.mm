#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cwctype>
#include <expected>
#include <format>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/slots.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/hosts.h"
#include "rhino/interactive/hosts/grips/state.hpp"
#include "rhino/interactive/hosts/widget/state.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::rhino::widgets {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Residence : std::uint8_t {
    attached,
    detached,
    removed,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Feedback {
    unsigned int getter;
    ON_Xform xform;

    auto operator==(const Feedback&) const -> bool = default;
};

struct Selection {
    int selected;
    std::optional<CRhinoCopyGripsHelper> grips;
};

struct Transform_event {
    ON_Xform xform;
    rasm_rhino_display_event_kind kind;
};

}

struct Object_binding {
    std::weak_ptr<scene::State> display;
    std::weak_ptr<State> widgets;
    std::vector<ON_UUID> associated;
    std::map<unsigned int, CRhinoObject*> residents{};
    std::vector<Transform_event> transforms{};
    std::optional<Feedback> feedback{};
    std::optional<Selection> selection{};
    ON_UUID grips;
    ON_UUID object;
    rasm_rhino_handle list;
    unsigned int document;
    Residence residence{Residence::attached};
    bool follows;
    bool hosted{true};
    bool editing{};
    bool removed_in_edit{};
    bool delivering_transforms{};

    template <std::invocable Work>
    auto edit(Work perform) -> std::invoke_result_t<Work> {
        const bool prior = std::exchange(editing, true);
        const auto restored = boost::scope::make_scope_exit([this, prior] noexcept { editing = prior; });
        return std::invoke(std::move(perform));
    }
};

namespace {

struct Pending_edit {
    std::weak_ptr<Object_binding> binding;
    std::uint64_t defined;
    std::uint32_t part;
};

struct Command_slot {
    std::optional<ON_wString> macro;
    std::map<unsigned int, Pending_edit> pending;
};

struct Pending_drop {
    ON_UUID source;
    input::Hold held;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [IDENTITIES]

auto uuid_of(const ON_UUID& product, std::string_view name) -> ON_UUID {
    ON_MD5 digest;
    digest.AccumulateBytes(&product, sizeof(product));
    digest.AccumulateBytes(name.data(), name.size());
    return std::bit_cast<ON_UUID>(digest.Hash());
}

auto class_of(const ON_UUID& product, const ON_ClassId& base) -> const ON_ClassId& {
    const ON_UUID id = uuid_of(product, base.ClassName());
    const auto register_class = [&] -> const ON_ClassId& {
        ON_String product_text;
        ON_String id_text;
        const std::string class_name = std::format("{} {}", base.ClassName(), ON_UuidToString(product, product_text));
        return Process_slots<std::optional<ON_ClassId>>::slot_for(id)->emplace(class_name.c_str(), base.ClassName(), nullptr, ON_UuidToString(id, id_text));
    };
    const auto* const registered = ON_ClassId::ClassId(id);
    return registered == nullptr ? register_class() : *registered;
}

// --- [EVENTS]

auto raise(Object_binding& binding, rasm_rhino_display_event_kind kind, const ON_Xform& xform) -> void {
    if (const auto shown = binding.hosted ? scene::access_of(binding.display, binding.list) : std::nullopt) {
        const auto send = [&] { input::notify(*shown->list, {.xform = xform, .object = {.document = binding.document, .id = std::bit_cast<rasm_rhino_uuid>(binding.object)}, .kind = kind}); };
        kind == rasm_rhino_display_event_kind_transformed ? binding.edit(send) : send();
    }
}

// --- [TRANSFORMS]

auto post_transforms(const std::shared_ptr<Object_binding>& binding) -> void;

auto publish_transforms(const std::shared_ptr<Object_binding>& binding) -> void {
    binding->delivering_transforms = true;
    const auto restored = boost::scope::make_scope_exit([&binding] noexcept { binding->delivering_transforms = false; });
    const auto pending = std::exchange(binding->transforms, {});
    std::ranges::for_each(pending, [&](const Transform_event& event) { raise(*binding, event.kind, event.xform); });
    if (!binding->transforms.empty()) {
        post_transforms(binding);
    }
}

auto post_transforms(const std::shared_ptr<Object_binding>& binding) -> void {
    post([held = std::weak_ptr{binding}] {
        if (const auto ready = held.lock(); ready && !ready->delivering_transforms) {
            publish_transforms(ready);
        }
    });
}

auto queue_transform(const std::shared_ptr<Object_binding>& binding, rasm_rhino_display_event_kind kind, const ON_Xform& xform) -> void {
    const bool first = binding->transforms.empty();
    const bool committed = kind == rasm_rhino_display_event_kind_transformed;
    binding->transforms.emplace_back(xform, kind);
    if (!binding->delivering_transforms && (committed || first)) {
        (committed ? publish_transforms : post_transforms)(binding);
    }
}

// --- [DOCUMENT]

auto active_object(const Object_binding& binding) -> std::optional<CRhinoObject&> {
    const auto* const object = CRhinoObject::FromId(binding.document, binding.object);
    const auto resident = object == nullptr ? binding.residents.end() : binding.residents.find(object->RuntimeSerialNumber());
    return resident != binding.residents.end() && resident->second == object ? borrowed(resident->second) : std::nullopt;
}

auto reconcile(const std::shared_ptr<Object_binding>& binding) -> void {
    post([held = std::weak_ptr{binding}] {
        const auto live = held.lock();
        if (!live || !live->hosted || live->residence == Residence::removed) {
            return;
        }
        const Residence next = active_object(*live) ? Residence::attached : live->residents.empty() || live->removed_in_edit ? Residence::removed : Residence::detached;
        const Residence previous = std::exchange(live->residence, next);
        live->removed_in_edit = false;
        if (next != Residence::attached && next != previous) {
            live->feedback.reset();
            raise(*live, next == Residence::removed ? rasm_rhino_display_event_kind_removed : rasm_rhino_display_event_kind_detached, ON_Xform::IdentityTransformation);
        }
    });
}

auto delete_object(unsigned int document, unsigned int serial) -> std::expected<void, Refusal> {
    return build_from([](CRhinoDoc& target, const CRhinoObject& object) { return require(!object.IsDeleted() && target.DeleteObject(CRhinoObjRef{&object}, true, true), Refusal::declined); },
        document_of(document),
        present(CRhinoObject::FromRuntimeSerialNumber(document, serial), Refusal::missing));
}

auto restore_added(const std::weak_ptr<Object_binding>& binding, unsigned int serial, bool enable_grips) -> void {
    const auto live = binding.lock();
    if (!live || !live->hosted) {
        return;
    }
    const auto active = active_object(*live);
    if (!active || active->RuntimeSerialNumber() != serial) {
        return;
    }
    auto saved = std::exchange(live->selection, std::nullopt);
    if (saved && saved->grips && active->GripsOn() == 0U) {
        saved->grips->RestoreGripStatus(&*active);
    }
    if (enable_grips && (!saved || saved->grips) && active->GripsOn() == 0U) {
        active->EnableGrips(true);
    }
    if (saved && saved->selected != 0 && active->IsSelected() == 0) {
        active->Select(true, true, saved->selected == 2);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

class Object_host final : public scene::Host {
public:
    explicit Object_host(std::shared_ptr<Object_binding> binding) noexcept
        : scene::Host{binding->list}, binding_{std::move(binding)} {}

    ~Object_host() override {
        contain([this] {
            binding_->hosted = false;
            const auto residents = std::exchange(binding_->residents, {});
            if (auto* const document = CRhinoDoc::FromRuntimeSerialNumber(binding_->document)) {
                const auto live = [&](const auto& resident) {
                    const auto* const object = CRhinoObject::FromRuntimeSerialNumber(binding_->document, resident.first);
                    return object != nullptr && object == resident.second;
                };
                std::ranges::for_each(residents | std::views::filter(live) | std::views::values, [&](CRhinoObject* object) { return document->PurgeObject(object); });
            }
        });
    }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return contain(false, [this, &viewport] {
            const auto object = viewport.DocumentRuntimeSerialNumber() == binding_->document ? active_object(*binding_) : std::nullopt;
            return object && object->IsVisible() && object->IsActiveInViewport(viewport);
        });
    }

private:
    std::shared_ptr<Object_binding> binding_;
};

template <std::derived_from<CRhinoObject> Base>
class Defined_object : public Base {
public:
    template <typename... Arguments>
    Defined_object(std::shared_ptr<Object_binding> binding, const ON_ClassId& identity, Arguments&&... arguments)
        : Base{std::forward<Arguments>(arguments)...}, binding_{std::move(binding)}, identity_{identity} {}

    Defined_object(const Defined_object& other)
        : Base{}, binding_{other.binding_}, identity_{other.identity_} {
        Base::operator=(other);
    }

    Defined_object(Defined_object&&) = delete("Rhino duplicates document objects through Internal_DeepCopy alone");
    auto operator=(const Defined_object&) -> Defined_object& = delete("document objects copy through CopyFrom, which tests the class identity first");
    auto operator=(Defined_object&&) -> Defined_object& = delete("document objects copy through CopyFrom, which tests the class identity first");

    ~Defined_object() override {
        contain([this] {
            if (resident_ != 0U) {
                binding_->residents.erase(resident_);
                if (binding_->hosted && binding_->residents.empty()) {
                    reconcile(binding_);
                }
            }
        });
    }

    // --- [IDENTITY]

    auto ClassId() const -> const ON_ClassId* override { return &identity_.get(); }

    auto CopyFrom(const ON_Object* source) -> bool override {
        return contain(false, [this, source] {
            return borrowed(source != nullptr && source->IsKindOf(&identity_.get()) ? static_cast<const Defined_object*>(source) : nullptr)
                .and_then([this](const Defined_object& other) { return borrowed(resident_ == 0U || binding_ == other.binding_ ? &other : nullptr); })
                .transform([this](const Defined_object& other) {
                    Base::operator=(other);
                    binding_ = other.binding_;
                    return true;
                })
                .value_or(false);
        });
    }

    auto ShortDescription(bool plural) const -> const wchar_t* override {
        const std::optional<std::reference_wrapper<const ON_wString>> interned =
            contain(std::optional<std::reference_wrapper<const ON_wString>>{}, [this, plural] -> std::optional<std::reference_wrapper<const ON_wString>> {
                const std::optional<scene::List_access> shown = access();
                const std::shared_ptr<State> widgets = binding_->widgets.lock();
                const rasm_rhino_range name = shown ? (plural ? shown->list->rows->plural : shown->list->rows->singular) : rasm_rhino_range{};
                return widgets != nullptr && name.count != 0U ? std::optional{std::cref(widgets->intern(scene::text_of(*shown->list->rows, name)))} : std::nullopt;
            });
        return interned ? static_cast<const wchar_t*>(interned->get()) : L"";
    }

    // --- [DISPLAY]

    auto Draw(CRhinoDisplayPipeline& pipeline) const -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            std::ranges::for_each(access(), [&](const scene::List_access& shown) {
                scene::List& list = *shown.list;
                const std::uint32_t inputs = inputs_of();
                const scene::Mark_state marked{.selected = this->IsSelected() != 0};
                std::ranges::for_each(scene::indices_of(list.rows->parts) | std::views::filter([&](std::uint32_t index) { return takes(list, inputs, index); }),
                    [&](std::uint32_t part) { scene::mark(list, part, marked); });
                shown.draw(pipeline, {.inputs = inputs}, now);
            });
        });
    }

    auto BoundingBox() const -> ON_BoundingBox override {
        const scene::Clock::time_point now = scene::Clock::now();
        return contain(ON_BoundingBox::EmptyBoundingBox, [this, now] {
            const std::optional<scene::List_access> shown = access();
            return shown ? scene::bounds_of(*shown->list, std::nullopt, now) : ON_BoundingBox::EmptyBoundingBox;
        });
    }

    auto BoundingBox(const CRhinoViewport* viewport) const -> ON_BoundingBox override {
        const scene::Clock::time_point now = scene::Clock::now();
        return contain(ON_BoundingBox::EmptyBoundingBox, [this, viewport, now] {
            const std::optional<scene::List_access> shown = access();
            const CRhinoDisplayPipeline* const pipeline = viewport == nullptr ? nullptr : viewport->DisplayPipeline();
            return shown == std::nullopt ? ON_BoundingBox::EmptyBoundingBox
                   : pipeline == nullptr ? scene::bounds_of(*shown->list, borrowed(viewport), now)
                                         : scene::bounds_of(*shown->list, *pipeline, now);
        });
    }

    // --- [SELECTION]

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override {
        const auto now = scene::Clock::now();
        return contain(0, [&] {
            const std::optional<scene::List_access> shown = access();
            return shown ? scene::pick(*this, *shown->list, context, {.inputs = inputs_of()}, picked, now) : 0;
        });
    }

    auto OnDoubleClick(const CRhinoDoubleClickContext& context) const -> ON_wString override {
        return contain(ON_wString{}, [&] {
            const std::optional<scene::List_access> shown = access();
            const std::shared_ptr<State> widgets = binding_->widgets.lock();
            const CRhinoPickContext* const pick = context.PickContext();
            const std::optional<scene::Hit> hit =
                shown && pick != nullptr ? scene::pick(*shown->list, *pick, {.inputs = input::hold_inputs | (1U << std::to_underlying(rasm_rhino_input_kind_choose))}) : std::nullopt;
            return hit && !shown->list->pending && widgets != nullptr ? widgets->edit(binding_, hit->part, shown->list->defined) : ON_wString{};
        });
    }

    auto SnapTo(const CRhinoSnapContext& context, CRhinoSnapEvent& event) const -> bool override {
        const auto now = scene::Clock::now();
        return contain(false, [&] {
            const std::optional<scene::List_access> shown = access();
            return shown && scene::snap(*shown->list, *this, context, event, {.inputs = inputs_of()}, now);
        });
    }

    // --- [GRIPS]

    auto EnableGrips(bool enabled) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            const auto dropped = [this](scene::List&, input::Hold held, scene::Clock::time_point) -> std::unique_ptr<CRhinoObject> {
                std::unique_ptr<ON_Object> copied{this->Duplicate()};
                return borrowed(copied && copied->IsKindOf(&identity_.get()) ? static_cast<Defined_object*>(copied.get()) : nullptr)
                    .transform([&](Defined_object& target) {
                        target.pending_drop_ = Pending_drop{.source = this->ModelObjectId(), .held = std::move(held)};
                        return std::unique_ptr<CRhinoObject>{static_cast<Defined_object*>(copied.release())};
                    })
                    .value_or(nullptr);
            };
            const bool custom = enabled && access() && grips::enable(*this, binding_->display, binding_->list, binding_->grips, input::hold_inputs, dropped, now).has_value();
            if (!custom) {
                Base::EnableGrips(enabled);
            }
        });
    }

protected:
    // --- [DOCUMENT]

    auto entered_document(bool enable_grips) -> void {
        const unsigned int document = this->DocumentRuntimeSerialNumber();
        const ON_UUID id = this->ModelObjectId();
        const bool owns = binding_->hosted && document == binding_->document && (ON_UuidIsNil(binding_->object) || binding_->object == id);
        if (owns) {
            binding_->object = id;
            const auto serial = this->RuntimeSerialNumber();
            binding_->residents.try_emplace(serial, this);
            resident_ = serial;
            reconcile(binding_);
            post(std::bind_front(restore_added, std::weak_ptr{binding_}, serial, enable_grips));
        }
    }

    auto leaving_document() -> void {
        if (binding_->hosted && resident_ != 0U) {
            auto& saved = binding_->selection.emplace(Selection{.selected = this->IsSelected(), .grips = std::nullopt});
            if (this->GripsOn() != 0U) {
                saved.grips.emplace().SaveGripStatus(this);
            }
            binding_->removed_in_edit = binding_->removed_in_edit || binding_->editing;
            reconcile(binding_);
        }
    }

    auto complete_drop(scene::Clock::time_point now) -> void {
        auto pending = std::exchange(pending_drop_, std::nullopt);
        if (!pending) {
            return;
        }
        const auto binding = binding_;
        const auto shown = scene::access_of(binding->display, binding->list);
        if (this->ModelObjectId() != pending->source) {
            const auto delete_duplicate = std::bind_front(delete_object, this->DocumentRuntimeSerialNumber(), this->RuntimeSerialNumber());
            if (shown) {
                input::cancel(*shown->list, std::move(pending->held), now);
            }
            post(delete_duplicate);
        } else if (shown && !binding->edit([&] { return input::drop(*shown->list, std::move(pending->held), now); })) {
            scene::redraw(*shown->list);
        }
    }

    // --- [RESIDENCE]

    auto InternalVirtual_IsSelectable(bool selection, bool grips, bool locking, bool visibility) const -> bool override {
        return contain(false, [this, selection, grips, locking, visibility] { return access().has_value() && Base::InternalVirtual_IsSelectable(selection, grips, locking, visibility); });
    }

    auto access() const -> std::optional<scene::List_access> {
        const unsigned int document = this->DocumentRuntimeSerialNumber();
        const bool owns = document == 0U || (document == binding_->document && (ON_UuidIsNil(binding_->object) || this->ModelObjectId() == binding_->object));
        return owns && binding_->hosted && binding_->residence != Residence::removed ? scene::access_of(binding_->display, binding_->list) : std::nullopt;
    }

    auto binding() const noexcept -> const std::shared_ptr<Object_binding>& { return binding_; }

private:
    std::shared_ptr<Object_binding> binding_;
    std::reference_wrapper<const ON_ClassId> identity_;
    std::optional<Pending_drop> pending_drop_;
    unsigned int resident_{};

    static auto takes(const scene::List& list, std::uint32_t inputs, std::uint32_t part) noexcept -> bool {
        return ((inputs >> static_cast<std::uint32_t>(list.rows->parts[part].input.kind)) & 1U) != 0U;
    }

    auto inputs_of() const -> std::uint32_t { return CRhinoObjectGrips::IsCustom(this->m_grips, binding_->grips) ? ~input::hold_inputs : ~0U; }
};

class Defined_widget_geometry final : public CRhinoWidgetGeometry {
public:
    explicit Defined_widget_geometry(const ON_ClassId& identity) noexcept
        : identity_{identity} {}

    Defined_widget_geometry(const Defined_widget_geometry& other) = default;

    Defined_widget_geometry(Defined_widget_geometry&&) = delete("Rhino duplicates widget geometry through Internal_DeepCopy alone");
    auto operator=(const Defined_widget_geometry&) -> Defined_widget_geometry& = delete("widget geometry copies through Internal_DeepCopy alone");
    auto operator=(Defined_widget_geometry&&) -> Defined_widget_geometry& = delete("widget geometry copies through Internal_DeepCopy alone");
    ~Defined_widget_geometry() override = default;

    auto ClassId() const -> const ON_ClassId* override { return &identity_.get(); }

    auto AddToDrawCache(IRhWidgetDrawCache&, const ON_Xform&, const UUID&) -> bool override { return true; }

private:
    std::reference_wrapper<const ON_ClassId> identity_;

    auto Internal_DeepCopy() const -> ON_Object* override {
        return contain(std::unique_ptr<ON_Object>{}, [this] -> std::unique_ptr<ON_Object> { return std::make_unique<Defined_widget_geometry>(*this); }).release();
    }
};

class Defined_widget final : public Defined_object<CRhinoWidget> {
public:
    Defined_widget(std::shared_ptr<Object_binding> binding, const ON_ClassId& identity, const ON_ClassId& geometry)
        : Defined_object{std::move(binding), identity}, geometry_{geometry} {}

    Defined_widget(const Defined_widget& other) = default;

    Defined_widget(Defined_widget&&) = delete("Rhino duplicates widgets through Internal_DeepCopy alone");
    auto operator=(const Defined_widget&) -> Defined_widget& = delete("widgets copy through CopyFrom, which tests the class identity first");
    auto operator=(Defined_widget&&) -> Defined_widget& = delete("widgets copy through CopyFrom, which tests the class identity first");
    ~Defined_widget() override = default;

    // --- [DOCUMENT]

    static auto insert(CRhinoDoc& document, const std::shared_ptr<Object_binding>& binding, const State& widgets, std::optional<const ON_3dmObjectAttributes&> attributes)
        -> std::expected<ON_UUID, Refusal> {
        const auto native = attributes.transform([](const ON_3dmObjectAttributes& attrs) { return CRhinoObjectAttributes{attrs}; });
        const ON_UUID id = RhCreateWidget(document, std::make_unique<Defined_widget>(binding, widgets.widget(), widgets.geometry()).release(), native ? &*native : nullptr);
        return present(CRhinoObject::FromId(document.RuntimeSerialNumber(), id), Refusal::declined).transform([&id](const CRhinoObject& widget) {
            widget.Select(false);
            return id;
        });
    }

    // --- [ASSOCIATION]

    auto IsAssociatedWithObject(const CRhinoObject& object) const -> bool override {
        return contain(false, [this, &object] { return std::ranges::contains(binding()->associated, object.ModelObjectId()); });
    }

    auto MovesWithAssociatedObjects() const -> bool override { return binding()->follows; }

    // --- [TRANSFORMS]

    auto VetoTransformObject(CRhinoDoc&, bool deletes, bool, bool) const -> bool override { return !deletes; }

    auto ApplyTransformation(const ON_Xform& xform) -> void override {
        contain([this, &xform] {
            const auto held = binding();
            held->feedback.reset();
            queue_transform(held, rasm_rhino_display_event_kind_transformed, xform);
        });
    }

    auto ComputeFeedback(const ON_Xform& xform) const -> void override {
        contain([&] {
            const auto held = binding();
            const auto* const document = CRhinoDoc::FromRuntimeSerialNumber(held->document);
            const auto* const getter = document == nullptr ? nullptr : document->InGetPoint();
            const Feedback feedback{.getter = getter == nullptr ? 0U : getter->SerialNumber(), .xform = xform};
            if (held->feedback != feedback) {
                held->feedback = feedback;
                queue_transform(held, rasm_rhino_display_event_kind_transforming, xform);
            }
        });
    }

    auto GetXformTrans(ON_Xform& frame) const -> bool override {
        frame = ON_Xform::IdentityTransformation;
        return true;
    }

    auto GumballHack(const CRhinoDoc&, CRhinoGumball& gumball, bool align) const -> bool override {
        const scene::Clock::time_point now = scene::Clock::now();
        return contain(false, [this, &gumball, align, now] {
            const std::optional<scene::List_access> shown = align ? access() : std::nullopt;
            const rasm_rhino_range frame = shown ? shown->list->rows->frame : rasm_rhino_range{};
            return borrowed(frame.count == scene::plane_components ? shown->list.get() : nullptr)
                .transform([&](scene::List& list) {
                    const std::span<const scene::Value> values = scene::slice(list.values, frame);
                    const ON_Plane plane = scene::plane_at([values](std::size_t index) { return values[index].current; });
                    ON_BoundingBox local = scene::bounds_of(list, std::nullopt, now);
                    ON_Xform to_plane;
                    return plane.IsValid() && to_plane.ChangeBasis(ON_Plane::World_xy, plane) && local.Transform(to_plane) && gumball.SetFromBoundingBox(plane, local);
                })
                .value_or(false);
        });
    }

    // --- [GEOMETRY]

    auto NewGeometry() const -> CRhinoWidgetGeometry* override {
        return contain(std::unique_ptr<CRhinoWidgetGeometry>{}, [this] -> std::unique_ptr<CRhinoWidgetGeometry> { return std::make_unique<Defined_widget_geometry>(geometry_); }).release();
    }

    auto NewGeometryForMovedGrip(const CRhinoWidgetGrip&) const -> CRhinoWidgetGeometry* override { return nullptr; }

    auto SetGeometryWhenGripDropped(CRhinoWidgetGeometry&, bool) -> void override {}

    auto GetGripPoints(ON_3dPointArray&) const -> void override {}

    auto AddToDrawCache(CRhinoWidgetGeometry&) -> void override {}

    auto DrawFeedback(const ON_Xform&, CRhinoDisplayPipeline&) const -> void override {}

    auto UpdateFeedbackManager(const CRhinoWidgetGeometry&, const ON_Xform&) const -> void override {}

protected:
    // --- [NOTIFICATIONS]

    auto AddToDocNotification() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([this] { entered_document(true); });
        contain([this, now] {
            CRhinoWidget::AddToDocNotification();
            complete_drop(now);
        });
    }

    auto DeleteFromDocNotification() -> void override {
        contain([this] { leaving_document(); });
        contain([this] { CRhinoWidget::DeleteFromDocNotification(); });
    }

private:
    std::reference_wrapper<const ON_ClassId> geometry_;

    auto Internal_DeepCopy() const -> ON_Object* override {
        return contain(std::unique_ptr<ON_Object>{}, [this] -> std::unique_ptr<ON_Object> { return std::make_unique<Defined_widget>(*this); }).release();
    }
};

class Defined_phantom_object final : public Defined_object<CRhinoPhantomObject> {
public:
    using Defined_object::Defined_object;

    Defined_phantom_object(const Defined_phantom_object& other) = default;
    Defined_phantom_object(Defined_phantom_object&&) = delete("Rhino duplicates phantoms through Internal_DeepCopy alone");
    auto operator=(const Defined_phantom_object&) -> Defined_phantom_object& = delete("phantoms copy through CopyFrom, which tests the class identity first");
    auto operator=(Defined_phantom_object&&) -> Defined_phantom_object& = delete("phantoms copy through CopyFrom, which tests the class identity first");
    ~Defined_phantom_object() override = default;

    // --- [DOCUMENT]

    static auto insert(CRhinoDoc& document, const std::shared_ptr<Object_binding>& binding, const State& widgets, std::optional<const ON_3dmObjectAttributes&> attributes)
        -> std::expected<ON_UUID, Refusal> {
        auto made = std::make_unique<Defined_phantom_object>(binding, widgets.phantom(), attributes ? *attributes : document.DefaultObjectAttributes());
        return require(document.AddObject(made.get()), Refusal::declined).transform([&] { return made.release()->ModelObjectId(); });
    }

    // --- [NOTIFICATIONS]

    auto AddToDocNotification() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([this] { entered_document(false); });
        contain([this, now] {
            CRhinoPhantomObject::AddToDocNotification();
            complete_drop(now);
        });
    }

    auto DeleteFromDocNotification() -> void override {
        contain([this] { leaving_document(); });
        contain([this] { CRhinoPhantomObject::DeleteFromDocNotification(); });
    }

private:
    auto Internal_DeepCopy() const -> ON_Object* override {
        return contain(std::unique_ptr<ON_Object>{}, [this] -> std::unique_ptr<ON_Object> { return std::make_unique<Defined_phantom_object>(*this); }).release();
    }
};

class Edit_command final : public CRhinoCommand {
public:
    Edit_command(const CRhinoPlugIn& plugin, const ON_UUID& id, ON_wString name, std::shared_ptr<Command_slot> slot)
        : CRhinoCommand{false, true, &plugin}, id_{id}, name_{std::move(name)}, slot_{std::move(slot)} {}

    auto CommandUUID() -> UUID override { return id_; }

    auto EnglishCommandName() -> const wchar_t* override { return static_cast<const wchar_t*>(name_); }

    auto RunCommand(const CRhinoCommandContext& context) -> CRhinoCommand::result override {
        const scene::Clock::time_point now = scene::Clock::now();
        const Protected_region region;
        return contain(
            CRhinoCommand::failure, [&] { return borrowed(context.Document()).transform([&](const CRhinoDoc& document) { return execute(document, now); }).value_or(CRhinoCommand::nothing); });
    }

private:
    auto execute(const CRhinoDoc& document, scene::Clock::time_point now) -> CRhinoCommand::result {
        auto pending = slot_->pending.extract(document.RuntimeSerialNumber());
        const std::shared_ptr<Object_binding> binding = pending.empty() ? nullptr : pending.mapped().binding.lock();
        const auto target = binding && binding->hosted && active_object(*binding) ? scene::access_of(binding->display, binding->list) : std::nullopt;
        const auto eligible = [&] {
            const auto& parts = target->list->rows->parts;
            const auto part = pending.mapped().part;
            return part < parts.size() && (parts[part].input.kind == rasm_rhino_input_kind_hold || parts[part].input.kind == rasm_rhino_input_kind_choose);
        };
        const bool ready = target && target->list->current(pending.mapped().defined) && eligible();
        return borrowed(ready ? &*target : nullptr)
            .transform([&](const scene::List_access& shown) {
                scene::List& list = *shown.list;
                const std::uint32_t at = pending.mapped().part;
                const std::shared_ptr<const scene::Rows> rows = list.rows;
                const rasm_rhino_part& part = rows->parts[at];
                std::expected<input::Hold, Refusal> pressed = part.input.kind == rasm_rhino_input_kind_hold
                                                                  ? input::press(shown.list, at, scene::viewless(list, now).placements[at].origin, document.RuntimeSerialNumber(), now)
                                                                  : input::press(shown.list, std::span{&part.input.component, 1U}, document.RuntimeSerialNumber());
                return std::move(pressed)
                    .transform([&](input::Hold held) {
                        const rasm_rhino_range named = part.tooltip.count != 0U ? part.tooltip : rows->singular;
                        const ON_wString prompt = named.count != 0U ? scene::text_of(*rows, named) : ON_wString{};
                        return run_prompt(list, *binding, document, prompt, std::move(held), now);
                    })
                    .value_or(CRhinoCommand::failure);
            })
            .value_or(CRhinoCommand::nothing);
    }

    static auto run_prompt(scene::List& list, Object_binding& binding, const CRhinoDoc& document, const ON_wString& prompt, input::Hold held, scene::Clock::time_point now) -> CRhinoCommand::result {
        const auto apply_number = [&](std::uint32_t component) -> std::expected<void, CRhinoCommand::result> {
            const std::shared_ptr<const scene::Rows> rows = list.rows;
            const rasm_rhino_format& format = rows->formats[rows->components[component].format];
            ON_wString text = scene::format(*rows, format, list.values[component].current, document);
            const auto read = RhinoGetString(static_cast<const wchar_t*>(prompt), FALSE, text);
            const auto parsed = read == CRhinoCommand::success ? scene::parse(*rows, format, text, document) : std::unexpected{scene::Parse_error::invalid};
            return parsed && binding.edit([&] { return input::apply_move(list, held, component, *parsed, now); }) ? std::expected<void, CRhinoCommand::result>{}
                                                                                                                  : std::unexpected{read == CRhinoCommand::success ? CRhinoCommand::failure : read};
        };
        const auto entered = std::ranges::fold_left(
            held.increments.keys(), std::expected<void, CRhinoCommand::result>{}, [&](auto prior, std::uint32_t component) { return prior.and_then([&] { return apply_number(component); }); });
        const auto cancel = [&](CRhinoCommand::result result) {
            input::cancel(list, std::move(held), now);
            return result;
        };
        return entered ? binding.edit([&] { return input::result_of(input::drop(list, std::move(held), now)); }) : cancel(entered.error());
    }

    ON_UUID id_;
    ON_wString name_;
    std::shared_ptr<Command_slot> slot_;
};

template <std::invocable<CRhinoDoc&, const std::shared_ptr<Object_binding>&, const State&, std::optional<const ON_3dmObjectAttributes&>> Insert>
auto attach(scene::State& scene_state, State& widgets, const grips::State& grips, rasm_rhino_handle list, const rasm_rhino_object_host& object_host, Insert insert)
    -> std::expected<rasm_rhino_handle, Refusal> {
    return build_from(
        [&](const std::shared_ptr<scene::List>&, CRhinoDoc& document, std::span<const rasm_rhino_uuid> associated) {
            return scene::add_host(scene_state, [&](rasm_rhino_handle) {
                const auto binding = std::make_shared<Object_binding>(Object_binding{
                    .display = scene_state.weak_from_this(),
                    .widgets = widgets.weak_from_this(),
                    .associated = associated | std::views::transform([](const rasm_rhino_uuid& id) { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>(),
                    .grips = grips.id(),
                    .object = ON_nil_uuid,
                    .list = list,
                    .document = document.RuntimeSerialNumber(),
                    .follows = object_host.follows,
                });
                auto host = std::make_unique<Object_host>(binding);
                const auto lent = borrowed(static_cast<const ON_3dmObjectAttributes*>(object_host.attributes));
                return std::invoke(insert, document, binding, widgets, lent).transform([&binding, &host](const ON_UUID& object) noexcept -> std::unique_ptr<scene::Host> {
                    binding->object = object;
                    return std::move(host);
                });
            });
        },
        scene_state.lists.find(list),
        document_of(object_host.document),
        elements_of(object_host.associated, object_host.associated_count));
}

}

State::State(const ON_UUID& product)
    : product_{product},
      widget_{class_of(product, ON_CLASS_RTTI(CRhinoWidget))},
      geometry_{class_of(product, ON_CLASS_RTTI(CRhinoWidgetGeometry))},
      phantom_{class_of(product, ON_CLASS_RTTI(CRhinoPhantomObject))} {}

auto State::edit(const std::shared_ptr<Object_binding>& binding, std::uint32_t part, std::uint64_t defined) -> ON_wString {
    const ON_UUID id = uuid_of(product_, "CRhinoCommand");
    const auto slot = Process_slots<Command_slot>::slot_for(id);
    const auto register_command = [&] -> std::optional<ON_wString> {
        const CRhinoPlugInRecord* const record = CRhinoPlugIn::GetLoadedPlugIn(product_);
        return borrowed(record == nullptr ? nullptr : record->PlugIn()).and_then([&](const CRhinoPlugIn& plugin) {
            const std::wstring letters =
                std::wstring_view{plugin.PlugInName()} | std::views::filter([](wchar_t letter) { return std::iswalnum(static_cast<wint_t>(letter)) != 0; }) | std::ranges::to<std::wstring>();
            auto made = std::make_unique<Edit_command>(plugin, id, ON_wString{letters.c_str()} + L"EditValue", slot);
            return RhinoApp().RegisterCommand(made.get()) != 0 ? std::optional{ON_wString{L"_-"} + made.release()->EnglishCommandName()} : std::nullopt;
        });
    };
    if (!slot->macro) {
        slot->macro = borrowed(RhinoApp().FindCommand(id)).transform([](CRhinoCommand& existing) { return ON_wString{L"_-"} + existing.EnglishCommandName(); }).or_else(register_command);
    }
    if (!slot->macro) {
        return {};
    }
    slot->pending.insert_or_assign(binding->document, Pending_edit{.binding = binding, .defined = defined, .part = part});
    return *slot->macro;
}

auto State::intern(const ON_wString& name) -> const ON_wString& {
    const auto found = std::ranges::find(names_, name);
    return found != names_.end() ? *found : names_.emplace_back(name);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add_object(scene::State& scene_state, State& widgets, const grips::State& grips, rasm_rhino_handle list, const rasm_rhino_object_host& object_host) -> std::expected<rasm_rhino_handle, Refusal> {
    return attach(scene_state, widgets, grips, list, object_host, Defined_widget::insert);
}

auto add_phantom(scene::State& scene_state, State& widgets, const grips::State& grips, rasm_rhino_handle list, std::uint32_t document) -> std::expected<rasm_rhino_handle, Refusal> {
    return attach(scene_state,
        widgets,
        grips,
        list,
        rasm_rhino_object_host{.associated = nullptr, .attributes = nullptr, .associated_count = 0U, .document = document, .follows = false, .reserved = {}},
        Defined_phantom_object::insert);
}

}
