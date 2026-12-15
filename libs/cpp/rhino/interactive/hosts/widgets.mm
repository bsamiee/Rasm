#include "rhino/interactive/hosts/widgets.hpp"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <cwctype>
#include <expected>
#include <flat_map>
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

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/hosts/dispatch.hpp"
#include "rhino/interactive/hosts/grips.hpp"
#include "rhino/interactive/hosts/hosts.h"
#include "rhino/interactive/lists/formats.h"
#include "rhino/interactive/lists/motions.h"
#include "rhino/interactive/lists/parts.h"
#include "rhino/interactive/lists/pools.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/values/retirement.hpp"

namespace rhino::interactive::hosts {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Residence : std::uint8_t { attached, detached, removed, released };

// --- [MODELS] --------------------------------------------------------------------------

struct Feedback {
    unsigned int getter;
    ON_Xform xform;

    auto operator==(const Feedback&) const -> bool = default;
};

struct Transform_event {
    ON_Xform xform;
    rasm_rhino_display_event_kind kind;
};

struct Transforms {
    std::vector<Transform_event> queued;
    std::optional<Feedback> feedback;
    bool delivering;
};

struct Departure {
    int selected;
    bool edited;
    std::optional<CRhinoCopyGripsHelper> grips{};
};

}

struct Object_binding {
    std::weak_ptr<scene::Scene> display;
    std::weak_ptr<Widgets> widgets;
    ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher> associated;
    std::flat_map<unsigned int, CRhinoObject*> residents{};
    Transforms transforms{};
    std::optional<Departure> departure{};
    ON_UUID grips;
    ON_UUID object;
    rasm_rhino_handle list;
    rasm_rhino_handle host;
    unsigned int document;
    Residence residence{Residence::attached};
    bool follows;
    bool editing{};

    auto hosted() const -> bool { return residence != Residence::released; }

    auto resides() const -> bool { return residence == Residence::attached || residence == Residence::detached; }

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
    gestures::Hold held;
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
        return values::Process_slots<std::optional<ON_ClassId>>::slot_for(id)->emplace(class_name.c_str(), base.ClassName(), nullptr, ON_UuidToString(id, id_text));
    };
    const auto* const registered = ON_ClassId::ClassId(id);
    return registered == nullptr ? register_class() : *registered;
}

// --- [EVENTS]

auto hosted_list(const Object_binding& binding) -> std::optional<scene::List_access> { return binding.hosted() ? scene::access_of(binding.display, binding.list) : std::nullopt; }

auto raise(Object_binding& binding, rasm_rhino_display_event_kind kind, const ON_Xform& xform) -> void {
    std::ranges::for_each(hosted_list(binding), [&](const scene::List_access& shown) {
        const auto send = [&] { gestures::notify(*shown.list, {.xform = xform, .object = {.document = binding.document, .id = std::bit_cast<rasm_rhino_uuid>(binding.object)}, .kind = kind}); };
        kind == rasm_rhino_display_event_kind_transformed ? binding.edit(send) : send();
    });
}

// --- [TRANSFORMS]

auto undelivered(const std::shared_ptr<Object_binding>& binding) -> std::optional<std::shared_ptr<Object_binding>> {
    return binding && !binding->transforms.delivering && !binding->transforms.queued.empty() ? std::optional{binding} : std::nullopt;
}

auto post_transforms(const std::shared_ptr<Object_binding>& binding) -> void;

auto publish_transforms(const std::shared_ptr<Object_binding>& binding) -> void {
    const auto deliver = [&binding, &transforms = binding->transforms] {
        transforms.delivering = true;
        const auto restored = boost::scope::make_scope_exit([&transforms] noexcept { transforms.delivering = false; });
        const auto pending = std::exchange(transforms.queued, {});
        std::ranges::for_each(pending, [&binding](const Transform_event& event) { raise(*binding, event.kind, event.xform); });
    };
    deliver();
    std::ranges::for_each(undelivered(binding), post_transforms);
}

auto post_transforms(const std::shared_ptr<Object_binding>& binding) -> void {
    values::post([held = std::weak_ptr{binding}] { std::ranges::for_each(undelivered(held.lock()), publish_transforms); });
}

auto queue_transform(const std::shared_ptr<Object_binding>& binding, rasm_rhino_display_event_kind kind, const ON_Xform& xform) -> void {
    std::vector<Transform_event>& queued = binding->transforms.queued;
    const bool first = queued.empty();
    const bool committed = kind == rasm_rhino_display_event_kind_transformed;
    const bool supersedes = !first && !committed && queued.back().kind == kind;
    queued.erase(queued.end() - (supersedes ? 1 : 0), queued.end());
    queued.emplace_back(xform, kind);
    const auto due = [&] { return committed || first ? undelivered(binding) : std::nullopt; };
    std::ranges::for_each(due(), committed ? publish_transforms : post_transforms);
}

// --- [DOCUMENT]

auto active_object(const Object_binding& binding) -> std::optional<CRhinoObject&> {
    const auto* const object = CRhinoObject::FromId(binding.document, binding.object);
    const auto resident = object == nullptr ? binding.residents.end() : binding.residents.find(object->RuntimeSerialNumber());
    return resident != binding.residents.end() && resident->second == object ? values::borrowed(resident->second) : std::nullopt;
}

constexpr values::Correspondence departures{
    values::Row{.encoded = rasm_rhino_display_event_kind_detached, .decoded = Residence::detached}, values::Row{.encoded = rasm_rhino_display_event_kind_removed, .decoded = Residence::removed}
};

auto vacated(const std::shared_ptr<Object_binding>& binding) -> std::optional<std::shared_ptr<Object_binding>> {
    return binding->hosted() && binding->residents.empty() ? std::optional{binding} : std::nullopt;
}

auto reconcile(const std::shared_ptr<Object_binding>& binding) -> void {
    values::post([held = std::weak_ptr{binding}] {
        const auto live = held.lock();
        const auto hosted = values::borrowed(live.get()).and_then([](Object_binding& bound) { return values::borrowed(bound.resides() ? &bound : nullptr); });
        std::ranges::for_each(hosted, [](Object_binding& bound) {
            const bool edited = bound.departure.transform([](Departure& left) { return std::exchange(left.edited, false); }).value_or(false);
            const Residence next = active_object(bound) ? Residence::attached : bound.residents.empty() || edited ? Residence::removed : Residence::detached;
            const Residence previous = std::exchange(bound.residence, next);
            const auto left = next == previous ? std::nullopt : departures.encode(next);
            std::ranges::for_each(left, [&bound](rasm_rhino_display_event_kind kind) {
                bound.transforms.feedback.reset();
                raise(bound, kind, ON_Xform::IdentityTransformation);
            });
        });
    });
}

template <std::derived_from<ON_Object> Object>
auto duplicate(const Object& object) noexcept -> std::unique_ptr<ON_Object> {
    return values::contain(std::unique_ptr<ON_Object>{}, [&object] -> std::unique_ptr<ON_Object> { return std::make_unique<Object>(object); });
}

auto delete_object(unsigned int document, unsigned int serial) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [](CRhinoDoc& target, const CRhinoObject& object) { return values::require(!object.IsDeleted() && target.DeleteObject(CRhinoObjRef{&object}, true, true), values::Rhino_error::declined); },
        values::document_of(document),
        values::present(CRhinoObject::FromRuntimeSerialNumber(document, serial), values::Rhino_error::missing));
}

auto restore_added(const std::weak_ptr<Object_binding>& binding, unsigned int serial, bool enable_grips) -> void {
    const auto live = binding.lock();
    const auto active = live && live->hosted() ? active_object(*live) : std::nullopt;
    const auto added = active.and_then([serial](CRhinoObject& object) { return values::borrowed(object.RuntimeSerialNumber() == serial ? &object : nullptr); });
    std::ranges::for_each(added, [&](CRhinoObject& object) {
        auto left = std::exchange(live->departure, std::nullopt);
        const bool bare = object.GripsOn() == 0U;
        const bool gripped = !left || left->grips;
        const auto saved = [&] { return bare && left && left->grips ? std::optional<CRhinoCopyGripsHelper&>{*left->grips} : std::nullopt; };
        const auto gripless = [&] { return values::borrowed(enable_grips && gripped && object.GripsOn() == 0U ? &object : nullptr); };
        const auto persistence = [&] { return left && left->selected != 0 && object.IsSelected() == 0 ? std::optional{left->selected == 2} : std::nullopt; };
        std::ranges::for_each(saved(), [&object](CRhinoCopyGripsHelper& grips) { grips.RestoreGripStatus(&object); });
        std::ranges::for_each(gripless(), [](CRhinoObject& plain) { plain.EnableGrips(true); });
        std::ranges::for_each(persistence(), [&object](bool persistent) { object.Select(true, true, persistent); });
    });
}

// --- [SERVICES] ------------------------------------------------------------------------

class Object_host final : public scene::Host {
public:
    explicit Object_host(std::shared_ptr<Object_binding> binding) noexcept
        : scene::Host{binding->list}, binding_{std::move(binding)} {}

    ~Object_host() override {
        values::contain([this] {
            binding_->residence = Residence::released;
            const auto residents = std::exchange(binding_->residents, {});
            std::ranges::for_each(values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(binding_->document)), [&](CRhinoDoc& document) {
                const auto live = [&](const auto& resident) {
                    const auto* const object = CRhinoObject::FromRuntimeSerialNumber(binding_->document, resident.first);
                    return object != nullptr && object == resident.second;
                };
                std::ranges::for_each(residents | std::views::filter(live) | std::views::values, [&document](CRhinoObject* object) { return document.PurgeObject(object); });
            });
        });
    }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return values::contain(false, [this, &viewport] { return active_object(*binding_).transform([&viewport](const CRhinoObject& object) { return covers(object, viewport); }).value_or(false); });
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
        values::contain([this] {
            std::ranges::for_each(resident_, [this](unsigned int serial) {
                binding_->residents.erase(serial);
                std::ranges::for_each(vacated(binding_), reconcile);
            });
        });
    }

    // --- [IDENTITY]

    auto ClassId() const -> const ON_ClassId* override { return &identity_.get(); }

    auto CopyFrom(const ON_Object* source) -> bool override {
        return values::contain(false, [this, source] {
            return values::borrowed(source != nullptr && source->IsKindOf(&identity_.get()) ? static_cast<const Defined_object*>(source) : nullptr)
                .and_then([this](const Defined_object& other) { return values::borrowed(!resident_ || binding_ == other.binding_ ? &other : nullptr); })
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
            values::contain(std::optional<std::reference_wrapper<const ON_wString>>{}, [this, plural] -> std::optional<std::reference_wrapper<const ON_wString>> {
                const std::optional<scene::List_access> shown = access();
                const std::shared_ptr<Widgets> widgets = binding_->widgets.lock();
                const rasm_rhino_range name = shown ? (plural ? shown->list->rows->plural : shown->list->rows->singular) : rasm_rhino_range{};
                return widgets != nullptr && name.count != 0U ? std::optional{std::cref(widgets->intern(scene::text_of(*shown->list->rows, name)))} : std::nullopt;
            });
        return interned ? static_cast<const wchar_t*>(interned->get()) : L"";
    }

    // --- [DISPLAY]

    auto Draw(CRhinoDisplayPipeline& pipeline) const -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        values::contain([&] {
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
        return values::contain(ON_BoundingBox::EmptyBoundingBox, [this, now] {
            const std::optional<scene::List_access> shown = access();
            return shown ? scene::bounds_of(*shown->list, std::nullopt, now) : ON_BoundingBox::EmptyBoundingBox;
        });
    }

    auto BoundingBox(const CRhinoViewport* viewport) const -> ON_BoundingBox override {
        const scene::Clock::time_point now = scene::Clock::now();
        return values::contain(ON_BoundingBox::EmptyBoundingBox, [this, viewport, now] {
            const std::optional<scene::List_access> shown = access();
            return shown ? scene::bounds_of(*shown->list, values::borrowed(viewport), now) : ON_BoundingBox::EmptyBoundingBox;
        });
    }

    // --- [SELECTION]

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override {
        const auto now = scene::Clock::now();
        return values::contain(0, [&] {
            const std::optional<scene::List_access> shown = access();
            return shown ? scene::pick(*this, *shown->list, context, {.inputs = inputs_of()}, picked, now) : 0;
        });
    }

    auto OnDoubleClick(const CRhinoDoubleClickContext& context) const -> ON_wString override {
        return values::contain(ON_wString{}, [&] {
            const std::optional<scene::List_access> shown = access();
            const std::shared_ptr<Widgets> widgets = binding_->widgets.lock();
            const CRhinoPickContext* const pick = context.PickContext();
            const std::optional<scene::Hit> hit =
                shown && pick != nullptr ? scene::pick(*shown->list, *pick, {.inputs = gestures::hold_inputs | (1U << std::to_underlying(rasm_rhino_input_kind_choose))}) : std::nullopt;
            return hit && !shown->list->pending && widgets != nullptr ? widgets->edit(binding_, hit->part, shown->list->defined) : ON_wString{};
        });
    }

    auto SnapTo(const CRhinoSnapContext& context, CRhinoSnapEvent& event) const -> bool override {
        const auto now = scene::Clock::now();
        return values::contain(false, [&] {
            const std::optional<scene::List_access> shown = access();
            return shown && scene::snap(*shown->list, *this, context, event, {.inputs = inputs_of()}, now);
        });
    }

    // --- [GRIPS]

    auto EnableGrips(bool enabled) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        values::contain([&] {
            const auto dropped = [this](gestures::Hold held, scene::Clock::time_point) -> std::unique_ptr<CRhinoObject> {
                std::unique_ptr<ON_Object> copied{this->Duplicate()};
                return values::borrowed(copied && copied->IsKindOf(&identity_.get()) ? static_cast<Defined_object*>(copied.get()) : nullptr)
                    .transform([&](Defined_object& target) {
                        target.pending_drop_ = Pending_drop{.source = this->ModelObjectId(), .held = std::move(held)};
                        return std::unique_ptr<CRhinoObject>{static_cast<Defined_object*>(copied.release())};
                    })
                    .value_or(nullptr);
            };
            return values::require(enabled && access(), values::Rhino_error::declined)
                .and_then([&] { return enable(*this, binding_->display, binding_->list, binding_->grips, gestures::hold_inputs, dropped, now); })
                .transform([](std::reference_wrapper<CRhinoObjectGrips>) {})
                .or_else([&](values::Rhino_error) {
                    Base::EnableGrips(enabled);
                    return std::expected<void, values::Rhino_error>{};
                });
        });
    }

protected:
    // --- [NOTIFICATIONS]

    auto enter_document(scene::Clock::time_point now) -> void {
        values::contain([this] {
            const ON_UUID id = this->ModelObjectId();
            const bool owns = binding_->hosted() && this->DocumentRuntimeSerialNumber() == binding_->document && (ON_UuidIsNil(binding_->object) || binding_->object == id);
            const auto claimed = [&] { return owns ? std::optional{this->RuntimeSerialNumber()} : std::nullopt; };
            std::ranges::for_each(claimed(), [&](unsigned int serial) {
                binding_->object = id;
                binding_->residents.try_emplace(serial, this);
                resident_ = serial;
                reconcile(binding_);
                values::post(std::bind_front(restore_added, std::weak_ptr{binding_}, serial, std::derived_from<Base, CRhinoWidget>));
            });
        });
        values::contain([this, now] {
            Base::AddToDocNotification();
            std::ranges::for_each(std::exchange(pending_drop_, std::nullopt), [this, now](Pending_drop& pending) {
                const std::shared_ptr<Object_binding> binding = binding_;
                const auto land = [&] {
                    const std::shared_ptr<scene::List> list = pending.held->list;
                    return binding->edit([&] { return gestures::drop(std::move(pending.held), now); }).or_else([&list](values::Rhino_error refusal) -> std::expected<void, values::Rhino_error> {
                        scene::redraw(*list);
                        return std::unexpected{refusal};
                    });
                };
                const auto remove = [this] {
                    values::post(std::bind_front(delete_object, this->DocumentRuntimeSerialNumber(), this->RuntimeSerialNumber()));
                    return std::expected<void, values::Rhino_error>{};
                };
                return this->ModelObjectId() == pending.source ? land() : remove();
            });
        });
    }

    auto leave_document() -> void {
        values::contain([this] {
            const auto leaving = [this] { return binding_->hosted() && resident_ ? std::optional{this->IsSelected()} : std::nullopt; };
            std::ranges::for_each(leaving(), [this](int selected) {
                const bool edited = binding_->editing || binding_->departure.transform([](const Departure& left) { return left.edited; }).value_or(false);
                auto& left = binding_->departure.emplace(Departure{.selected = selected, .edited = edited});
                const auto saving = [&] { return this->GripsOn() != 0U ? std::optional<CRhinoCopyGripsHelper&>{left.grips.emplace()} : std::nullopt; };
                std::ranges::for_each(saving(), [this](CRhinoCopyGripsHelper& grips) { grips.SaveGripStatus(this); });
                reconcile(binding_);
            });
        });
        values::contain([this] { Base::DeleteFromDocNotification(); });
    }

    // --- [RESIDENCE]

    auto InternalVirtual_IsSelectable(bool selection, bool grips, bool locking, bool visibility) const -> bool override {
        return values::contain(false, [this, selection, grips, locking, visibility] { return access().has_value() && Base::InternalVirtual_IsSelectable(selection, grips, locking, visibility); });
    }

    auto access() const -> std::optional<scene::List_access> {
        const unsigned int document = this->DocumentRuntimeSerialNumber();
        const bool owns = document == 0U || (document == binding_->document && (ON_UuidIsNil(binding_->object) || this->ModelObjectId() == binding_->object));
        return owns && binding_->resides() ? scene::access_of(binding_->display, binding_->list) : std::nullopt;
    }

    auto binding() const noexcept -> const std::shared_ptr<Object_binding>& { return binding_; }

private:
    std::shared_ptr<Object_binding> binding_;
    std::reference_wrapper<const ON_ClassId> identity_;
    std::optional<Pending_drop> pending_drop_;
    std::optional<unsigned int> resident_;

    static auto takes(const scene::List& list, std::uint32_t inputs, std::uint32_t part) noexcept -> bool {
        return ((inputs >> static_cast<std::uint32_t>(list.rows->parts[part].input.kind)) & 1U) != 0U;
    }

    auto inputs_of() const -> std::uint32_t { return CRhinoObjectGrips::IsCustom(this->m_grips, binding_->grips) ? ~gestures::hold_inputs : ~0U; }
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

    auto Internal_DeepCopy() const -> ON_Object* override { return duplicate(*this).release(); }
};

class Defined_widget final : public Defined_object<CRhinoWidget> {
public:
    Defined_widget(std::shared_ptr<Object_binding> binding, const ON_ClassId& identity, const ON_ClassId& geometry)
        : Defined_object{std::move(binding), identity}, geometry_{geometry} {}

    // --- [DOCUMENT]

    static auto insert(CRhinoDoc& document, const std::shared_ptr<Object_binding>& binding, const Widgets& widgets, std::optional<const ON_3dmObjectAttributes&> attributes)
        -> std::expected<ON_UUID, values::Rhino_error> {
        const auto native = attributes.transform([](const ON_3dmObjectAttributes& attrs) { return CRhinoObjectAttributes{attrs}; });
        const ON_UUID id = RhCreateWidget(document, std::make_unique<Defined_widget>(binding, widgets.widget(), widgets.geometry()).release(), native ? &*native : nullptr);
        return values::present(CRhinoObject::FromId(document.RuntimeSerialNumber(), id), values::Rhino_error::declined).transform([&id](const CRhinoObject& widget) {
            widget.Select(false);
            return id;
        });
    }

    // --- [ASSOCIATION]

    auto IsAssociatedWithObject(const CRhinoObject& object) const -> bool override { return binding()->associated.contains(object.ModelObjectId()); }

    auto host_in(const Widgets& widgets) const -> std::optional<rasm_rhino_handle> { return binding()->widgets.lock().get() == &widgets ? std::optional{binding()->host} : std::nullopt; }

    auto MovesWithAssociatedObjects() const -> bool override { return binding()->follows; }

    // --- [TRANSFORMS]

    auto VetoTransformObject(CRhinoDoc&, bool deletes, bool, bool) const -> bool override { return !deletes; }

    auto ApplyTransformation(const ON_Xform& xform) -> void override {
        values::contain([this, &xform] {
            const auto held = binding();
            held->transforms.feedback.reset();
            queue_transform(held, rasm_rhino_display_event_kind_transformed, xform);
        });
    }

    auto ComputeFeedback(const ON_Xform& xform) const -> void override {
        values::contain([&] {
            const auto held = binding();
            const auto* const document = CRhinoDoc::FromRuntimeSerialNumber(held->document);
            const auto* const getter = document == nullptr ? nullptr : document->InGetPoint();
            const Feedback feedback{.getter = getter == nullptr ? 0U : getter->SerialNumber(), .xform = xform};
            const auto changed_feedback = [&] { return held->transforms.feedback == feedback ? std::nullopt : std::optional{feedback}; };
            std::ranges::for_each(changed_feedback(), [&](const Feedback& changed) {
                held->transforms.feedback = changed;
                queue_transform(held, rasm_rhino_display_event_kind_transforming, xform);
            });
        });
    }

    auto GetXformTrans(ON_Xform& frame) const -> bool override {
        frame = ON_Xform::IdentityTransformation;
        return true;
    }

    auto GumballHack(const CRhinoDoc&, CRhinoGumball& gumball, bool align) const -> bool override {
        const scene::Clock::time_point now = scene::Clock::now();
        return values::contain(false, [this, &gumball, align, now] {
            const std::optional<scene::List_access> shown = align ? access() : std::nullopt;
            const rasm_rhino_range frame = shown ? shown->list->rows->frame : rasm_rhino_range{};
            return values::borrowed(frame.count == scene::plane_components ? shown->list.get() : nullptr)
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
        return values::contain(std::unique_ptr<CRhinoWidgetGeometry>{}, [this] -> std::unique_ptr<CRhinoWidgetGeometry> { return std::make_unique<Defined_widget_geometry>(geometry_); }).release();
    }

    auto NewGeometryForMovedGrip(const CRhinoWidgetGrip&) const -> CRhinoWidgetGeometry* override { return nullptr; }

    auto SetGeometryWhenGripDropped(CRhinoWidgetGeometry&, bool) -> void override {}

    auto GetGripPoints(ON_3dPointArray&) const -> void override {}

    auto AddToDrawCache(CRhinoWidgetGeometry&) -> void override {}

    auto DrawFeedback(const ON_Xform&, CRhinoDisplayPipeline&) const -> void override {}

    auto UpdateFeedbackManager(const CRhinoWidgetGeometry&, const ON_Xform&) const -> void override {}

protected:
    // --- [NOTIFICATIONS]

    auto AddToDocNotification() -> void override { enter_document(scene::Clock::now()); }

    auto DeleteFromDocNotification() -> void override { leave_document(); }

private:
    std::reference_wrapper<const ON_ClassId> geometry_;

    auto Internal_DeepCopy() const -> ON_Object* override { return duplicate(*this).release(); }
};

class Defined_phantom_object final : public Defined_object<CRhinoPhantomObject> {
public:
    using Defined_object::Defined_object;

    // --- [DOCUMENT]

    static auto insert(CRhinoDoc& document, const std::shared_ptr<Object_binding>& binding, const Widgets& widgets, std::optional<const ON_3dmObjectAttributes&> attributes)
        -> std::expected<ON_UUID, values::Rhino_error> {
        auto made = std::make_unique<Defined_phantom_object>(binding, widgets.phantom(), attributes ? *attributes : document.DefaultObjectAttributes());
        return values::require(document.AddObject(made.get()), values::Rhino_error::declined).transform([&] { return made.release()->ModelObjectId(); });
    }

    // --- [NOTIFICATIONS]

    auto AddToDocNotification() -> void override { enter_document(scene::Clock::now()); }

    auto DeleteFromDocNotification() -> void override { leave_document(); }

private:
    auto Internal_DeepCopy() const -> ON_Object* override { return duplicate(*this).release(); }
};

class Edit_command final : public CRhinoCommand {
public:
    Edit_command(const CRhinoPlugIn& plugin, const ON_UUID& id, ON_wString name, std::shared_ptr<Command_slot> slot)
        : CRhinoCommand{false, true, &plugin}, id_{id}, name_{std::move(name)}, slot_{std::move(slot)} {}

    auto CommandUUID() -> UUID override { return id_; }

    auto EnglishCommandName() -> const wchar_t* override { return static_cast<const wchar_t*>(name_); }

    auto RunCommand(const CRhinoCommandContext& context) -> CRhinoCommand::result override {
        const scene::Clock::time_point now = scene::Clock::now();
        const values::Protected_region region;
        return values::contain(
            CRhinoCommand::failure, [&] { return values::borrowed(context.Document()).transform([&](const CRhinoDoc& document) { return execute(document, now); }).value_or(CRhinoCommand::nothing); });
    }

private:
    auto execute(const CRhinoDoc& document, scene::Clock::time_point now) -> CRhinoCommand::result {
        auto pending = slot_->pending.extract(document.RuntimeSerialNumber());
        const std::shared_ptr<Object_binding> binding = pending.empty() ? nullptr : pending.mapped().binding.lock();
        const auto target = binding && binding->hosted() && active_object(*binding) ? scene::access_of(binding->display, binding->list) : std::nullopt;
        const auto eligible = [&] {
            const auto& parts = target->list->rows->parts;
            const auto part = pending.mapped().part;
            return part < parts.size() && (parts[part].input.kind == rasm_rhino_input_kind_hold || parts[part].input.kind == rasm_rhino_input_kind_choose);
        };
        const bool ready = target && target->list->current(pending.mapped().defined) && eligible();
        return values::borrowed(ready ? &*target : nullptr)
            .transform([&](const scene::List_access& shown) {
                scene::List& list = *shown.list;
                const std::uint32_t at = pending.mapped().part;
                const std::shared_ptr<const scene::Rows> rows = list.rows;
                const rasm_rhino_part& part = rows->parts[at];
                std::expected<gestures::Hold, values::Rhino_error> pressed =
                    part.input.kind == rasm_rhino_input_kind_hold ? gestures::press(shown.list, at, scene::viewless(list, now).placements[at].frame.origin, document.RuntimeSerialNumber(), now)
                                                                  : gestures::press(shown.list, std::span{&part.input.component, 1U}, document.RuntimeSerialNumber());
                return std::move(pressed)
                    .transform([&](gestures::Hold held) {
                        const rasm_rhino_range named = part.tooltip.count != 0U ? part.tooltip : rows->singular;
                        const ON_wString prompt = named.count != 0U ? scene::text_of(*rows, named) : ON_wString{};
                        return run_prompt(*binding, document, prompt, std::move(held), now);
                    })
                    .value_or(CRhinoCommand::failure);
            })
            .value_or(CRhinoCommand::nothing);
    }

    static auto run_prompt(Object_binding& binding, const CRhinoDoc& document, const ON_wString& prompt, gestures::Hold held, scene::Clock::time_point now) -> CRhinoCommand::result {
        const auto apply_number = [&](std::uint32_t component) -> std::expected<void, CRhinoCommand::result> {
            const scene::List& list = *held->list;
            const std::shared_ptr<const scene::Rows> rows = list.rows;
            const rasm_rhino_format& format = rows->formats[rows->components[component].format];
            ON_wString text = scene::format(*rows, format, list.values[component].current, document);
            const auto read = RhinoGetString(static_cast<const wchar_t*>(prompt), FALSE, text);
            const auto parsed = read == CRhinoCommand::success ? scene::parse(*rows, format, text, document) : std::unexpected{scene::Parse_error::invalid};
            return parsed && binding.edit([&] { return gestures::apply_move(*held, component, *parsed, now); }) ? std::expected<void, CRhinoCommand::result>{}
                                                                                                                : std::unexpected{read == CRhinoCommand::success ? CRhinoCommand::failure : read};
        };
        const auto entered = values::each(held->increments.keys(), apply_number);
        return entered ? binding.edit([&] { return gestures::result_of(gestures::drop(std::move(held), now)); }) : entered.error();
    }

    ON_UUID id_;
    ON_wString name_;
    std::shared_ptr<Command_slot> slot_;
};

template <std::invocable<CRhinoDoc&, const std::shared_ptr<Object_binding>&, const Widgets&, std::optional<const ON_3dmObjectAttributes&>> Insert>
auto attach(scene::Scene& display, Widgets& widgets, const Grips& grips, rasm_rhino_handle list, const rasm_rhino_object_host& object_host, Insert insert)
    -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return values::build_from(
        [&](const std::shared_ptr<scene::List>&, CRhinoDoc& document, std::span<const rasm_rhino_uuid> associated) {
            return scene::add_host(display, [&](rasm_rhino_handle host) {
                const auto binding = std::make_shared<Object_binding>(Object_binding{
                    .display = display.weak_from_this(),
                    .widgets = widgets.weak_from_this(),
                    .associated = associated | std::views::transform([](const rasm_rhino_uuid& id) {
                        return std::bit_cast<ON_UUID>(id);
                    }) | std::ranges::to<ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>>(),
                    .grips = grips.id(),
                    .object = ON_nil_uuid,
                    .list = list,
                    .host = host,
                    .document = document.RuntimeSerialNumber(),
                    .follows = object_host.follows
                });
                auto hosted = std::make_unique<Object_host>(binding);
                const auto lent = values::borrowed(static_cast<const ON_3dmObjectAttributes*>(object_host.attributes));
                return std::invoke(insert, document, binding, widgets, lent).transform([&binding, &hosted](const ON_UUID& object) noexcept -> std::unique_ptr<scene::Host> {
                    binding->object = object;
                    return std::move(hosted);
                });
            });
        },
        display.lists.find(list),
        values::document_of(object_host.document),
        values::elements_of(object_host.associated, object_host.associated_count));
}

}

Widgets::Widgets(const ON_UUID& product)
    : product_{product},
      widget_{class_of(product, ON_CLASS_RTTI(CRhinoWidget))},
      geometry_{class_of(product, ON_CLASS_RTTI(CRhinoWidgetGeometry))},
      phantom_{class_of(product, ON_CLASS_RTTI(CRhinoPhantomObject))} {}

auto Widgets::edit(const std::shared_ptr<Object_binding>& binding, std::uint32_t part, std::uint64_t defined) -> ON_wString {
    const ON_UUID id = uuid_of(product_, "CRhinoCommand");
    const auto slot = values::Process_slots<Command_slot>::slot_for(id);
    const auto register_command = [&] -> std::optional<ON_wString> {
        const CRhinoPlugInRecord* const record = CRhinoPlugIn::GetLoadedPlugIn(product_);
        return values::borrowed(record == nullptr ? nullptr : record->PlugIn()).and_then([&](const CRhinoPlugIn& plugin) {
            const std::wstring letters =
                std::wstring_view{plugin.PlugInName()} | std::views::filter([](wchar_t letter) { return std::iswalnum(static_cast<wint_t>(letter)) != 0; }) | std::ranges::to<std::wstring>();
            auto made = std::make_unique<Edit_command>(plugin, id, ON_wString{letters.c_str()} + L"EditValue", slot);
            return RhinoApp().RegisterCommand(made.get()) != 0 ? std::optional{ON_wString{L"_-"} + made.release()->EnglishCommandName()} : std::nullopt;
        });
    };
    slot->macro = slot->macro.or_else(
        [&] { return values::borrowed(RhinoApp().FindCommand(id)).transform([](CRhinoCommand& existing) { return ON_wString{L"_-"} + existing.EnglishCommandName(); }).or_else(register_command); });
    return slot->macro
        .transform([&](const ON_wString& macro) {
            slot->pending.insert_or_assign(binding->document, Pending_edit{.binding = binding, .defined = defined, .part = part});
            return macro;
        })
        .value_or(ON_wString{});
}

auto Widgets::intern(const ON_wString& name) -> const ON_wString& {
    const auto found = std::ranges::find(names_, name);
    return found != names_.end() ? *found : names_.emplace_back(name);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add_object(scene::Scene& display, Widgets& widgets, const Grips& grips, rasm_rhino_handle list, const rasm_rhino_object_host& object_host)
    -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return attach(display, widgets, grips, list, object_host, Defined_widget::insert);
}

auto widgets_of(State& state, const CRhinoObject& object) -> std::vector<rasm_rhino_handle> {
    ON_SimpleArray<CRhinoWidget*> found;
    RhFindWidgetsAssociatedWithObject(object, found);
    return found
           | std::views::transform([&widgets = *state.widgets](const CRhinoWidget* widget) {
                 return values::borrowed(widget != nullptr && widget->IsKindOf(&widgets.widget()) ? static_cast<const Defined_widget*>(widget) : nullptr)
                     .and_then([&widgets](const Defined_widget& defined) { return defined.host_in(widgets); });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto add_phantom(scene::Scene& display, Widgets& widgets, const Grips& grips, rasm_rhino_handle list, std::uint32_t document) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    return attach(display,
        widgets,
        grips,
        list,
        rasm_rhino_object_host{.associated = nullptr, .attributes = nullptr, .associated_count = 0U, .document = document, .follows = false, .reserved = {}},
        Defined_phantom_object::insert);
}

}
