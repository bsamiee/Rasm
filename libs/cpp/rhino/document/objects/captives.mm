#include "rhino/document/objects/captives.h"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/modeling/deformation/cages.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::document {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Staged_captive {
    std::unique_ptr<CRhinoObject> replacement;
    std::unique_ptr<CRhinoObject> rollback;
    ON_UUID id;
    unsigned int original;
    unsigned int installed{};
};

struct Selected_object {
    ON_UUID id;
    int selected;
    ON_SimpleArray<ON_COMPONENT_INDEX> parts;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTROLS]

auto staged_control(const CRhinoMorphControl& original, const ON_MorphControl& shape) -> std::expected<std::unique_ptr<CRhinoMorphControl>, values::Rhino_error> {
    auto staged = std::make_unique<CRhinoMorphControl>(original.Attributes());
    staged->Attributes().m_uuid = original.ModelObjectId();
    return values::require(staged->SetControl(shape), values::Rhino_error::invalid).transform([&staged] { return std::move(staged); });
}

auto install_control(const CRhinoMorphControl& original, std::unique_ptr<CRhinoMorphControl> control, std::predicate<CRhinoMorphControl&> auto replace)
    -> std::expected<std::reference_wrapper<CRhinoMorphControl>, values::Rhino_error> {
    auto grips = original.GripsOn() != 0 ? std::optional<CRhinoCopyGripsHelper>{std::in_place} : std::nullopt;
    std::ranges::for_each(grips, [&original](CRhinoCopyGripsHelper& saved) { saved.SaveGripStatus(&original); });
    return values::require(std::invoke(replace, *control), values::Rhino_error::declined).transform([&] {
        auto& installed = *control.release();
        std::ranges::for_each(grips, [&installed](CRhinoCopyGripsHelper& saved) { saved.RestoreGripStatus(&installed); });
        return std::ref(installed);
    });
}

auto replace_volume(CRhinoDoc& doc, const CRhinoMorphControl& original, const ON_MorphControl& control) -> std::expected<rasm_rhino_uuid, values::Rhino_error> {
    return values::require(original.GripsOn() == 0 || doc.RuntimeSerialNumber() == CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), values::Rhino_error::unsupported)
        .and_then([&original] { return values::present(original.Control(), values::Rhino_error::invalid); })
        .and_then([&control](const ON_MorphControl& previous) {
            return values::require(control.m_varient == previous.m_varient, values::Rhino_error::mismatched).transform([&] {
                ON_MorphControl shape{control};
                shape.m_captive_id = previous.m_captive_id;
                shape.m_sporh_bQuickPreview = previous.m_sporh_bQuickPreview;
                shape.m_sporh_bPreserveStructure = previous.m_sporh_bPreserveStructure;
                shape.m_sporh_tolerance = previous.m_sporh_tolerance;
                return shape;
            });
        })
        .and_then([&original](const ON_MorphControl& shape) { return staged_control(original, shape); })
        .and_then([&](std::unique_ptr<CRhinoMorphControl> staged) {
            return install_control(original, std::move(staged), [&](CRhinoMorphControl& placed) { return doc.ReplaceObject(CRhinoObjRef{&original}, &placed); });
        })
        .transform([](const CRhinoMorphControl& installed) static { return std::bit_cast<rasm_rhino_uuid>(installed.ModelObjectId()); });
}

auto place_cage(const ON_3dmObjectAttributes& attributes, const ON_MorphControl& control, std::predicate<CRhinoCageObject&> auto place) -> std::expected<rasm_rhino_uuid, values::Rhino_error> {
    auto placed = std::make_unique<CRhinoCageObject>(attributes);
    return values::require(std::cmp_equal(control.m_varient, std::to_underlying(modeling::Control_kind::cage)), values::Rhino_error::mismatched)
        .and_then([&] { return values::require(placed->SetCage(control.m_nurbs_cage), values::Rhino_error::invalid); })
        .and_then([&] { return values::require(std::invoke(place, *placed), values::Rhino_error::declined); })
        .transform([&placed] { return std::bit_cast<rasm_rhino_uuid>(placed.release()->ModelObjectId()); });
}

auto set_cage(const rasm_rhino_object& object, const ON_MorphControl& control) -> std::expected<rasm_rhino_uuid, values::Rhino_error> {
    const auto replace = [&control](CRhinoDoc& doc, const CRhinoObject& found) {
        const auto* const held = CRhinoMorphControl::Cast(&found);
        return held != nullptr ? replace_volume(doc, *held, control) : values::as<CRhinoCageObject>(found).and_then([&](const CRhinoCageObject& original) {
            return place_cage(original.Attributes(), control, [&](CRhinoCageObject& cage) { return doc.ReplaceObject(CRhinoObjRef{&original}, &cage); });
        });
    };
    return values::document_of(object.document).and_then([&](CRhinoDoc& doc) {
        return ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id)) ? place_cage(doc.DefaultObjectAttributes(), control, [&doc](CRhinoCageObject& cage) { return doc.AddObject(&cage); })
                                                               : values::object_of(object).and_then(std::bind_front(replace, std::ref(doc)));
    });
}

// --- [CAPTURES]

auto stage_captive(const CRhinoObject& source) -> std::expected<Staged_captive, values::Rhino_error> {
    return values::require(!source.IsReference() && source.IsNormal() && source.GripsOn() == 0 && RhinoControlObject(&source) == nullptr, values::Rhino_error::declined).and_then([&] {
        std::unique_ptr<CRhinoObject> replacement{source.DuplicateRhinoObject()};
        std::unique_ptr<CRhinoObject> rollback{source.DuplicateRhinoObject()};
        return values::require(replacement && rollback, values::Rhino_error::declined).transform([&] {
            const auto id = source.ModelObjectId();
            replacement->Attributes().m_uuid = id;
            rollback->Attributes().m_uuid = id;
            return Staged_captive{.replacement = std::move(replacement), .rollback = std::move(rollback), .id = id, .original = source.RuntimeSerialNumber()};
        });
    });
}

auto replace_captive(CRhinoDoc& doc, const ON_UUID& target, unsigned int expected, CRhinoObject& staged, bool ignore_modes) -> bool {
    const auto document = doc.RuntimeSerialNumber();
    const auto* const live = CRhinoObject::FromId(document, target);
    const auto replace = [&](const CRhinoObject& previous) {
        const bool copy_history = previous.CopyHistoryOnReplace();
        const auto restore_history = [&] {
            std::ranges::for_each(values::borrowed(CRhinoObject::FromRuntimeSerialNumber(document, expected)), [&](const CRhinoObject& prior) { prior.SetCopyHistoryOnReplace(copy_history); });
        };
        const auto restore = boost::scope::make_scope_exit([&] noexcept { values::contain(restore_history); });
        previous.SetCopyHistoryOnReplace(true);
        return doc.ReplaceObject(CRhinoObjRef{&previous}, &staged, ignore_modes);
    };
    return live != nullptr && live->RuntimeSerialNumber() == expected && replace(*live);
}

auto install_captives(CRhinoDoc& doc, const CRhinoMorphControl& original, std::unique_ptr<CRhinoMorphControl> control, std::span<Staged_captive> captives) -> std::expected<void, values::Rhino_error> {
    const auto id = original.ModelObjectId();
    const auto serial = original.RuntimeSerialNumber();
    const auto replace = std::bind_front(replace_captive, std::ref(doc));
    auto undo = boost::scope::make_scope_exit([&] noexcept {
        auto installed = captives | std::views::reverse | std::views::filter([](const Staged_captive& entry) static { return entry.installed != 0U; });
        std::ranges::for_each(
            installed, [&](Staged_captive& entry) { values::contain([&] { const auto* const _ = replace(entry.id, entry.installed, *entry.rollback, true) ? entry.rollback.release() : nullptr; }); });
    });
    const auto install = [&](Staged_captive& entry) {
        const auto replacement = entry.replacement->RuntimeSerialNumber();
        const bool accepted = replace(entry.id, entry.original, *entry.replacement, false);
        const auto* const _ = accepted ? entry.replacement.release() : nullptr;
        entry.installed = accepted ? replacement : 0U;
        return accepted;
    };
    return install_control(original, std::move(control), [&](CRhinoMorphControl& staged) {
        return std::ranges::all_of(captives, install) && replace(id, serial, staged, false);
    }).transform([&undo](const CRhinoMorphControl&) { undo.set_active(false); });
}

auto capture(const CRhinoMorphControl& original, const ON_MorphControl& resting, std::span<const ON_UUID> joining) -> std::expected<void, values::Rhino_error> {
    const auto document = original.DocumentRuntimeSerialNumber();
    return values::require(!original.IsReference() && original.IsNormal() && (original.GripsOn() == 0 || document == CRhinoDoc::ModelessUserInterfaceDocSerialNumber()), values::Rhino_error::declined)
        .and_then([&] { return values::require(!std::ranges::contains(joining, original.ModelObjectId()), values::Rhino_error::invalid); })
        .and_then([&] {
            return values::build_from(
                [&original](std::unique_ptr<CRhinoMorphControl> control, std::vector<Staged_captive> staged, CRhinoDoc& doc) {
                    const bool captured = std::ranges::all_of(staged, [&control](const Staged_captive& entry) { return RhinoCaptureObject(control.get(), entry.replacement.get()); });
                    return values::require(captured, values::Rhino_error::declined).and_then([&] { return install_captives(doc, original, std::move(control), staged); });
                },
                staged_control(original, resting),
                values::traverse(
                    joining, [document](const ON_UUID& captive) { return values::present(CRhinoObject::FromId(document, captive), values::Rhino_error::missing).and_then(stage_captive); }),
                values::document_of(document));
        });
}

auto capture_pending(const CRhinoMorphControl& control, std::span<const ON_UUID> ids) -> std::expected<std::vector<ON_UUID>, values::Rhino_error> {
    return values::present(control.Control(), values::Rhino_error::invalid).and_then([&](const ON_MorphControl& current) {
        auto pending = ids | std::views::filter([&](const ON_UUID& id) { return !current.m_captive_id.FindUuid(id); }) | std::ranges::to<std::vector>();
        return pending.empty() ? std::expected<std::vector<ON_UUID>, values::Rhino_error>{} : capture(control, current, pending).transform([&] { return std::move(pending); });
    });
}

// --- [RELEASES]

auto selection_in(unsigned int serial) -> std::vector<Selected_object> {
    CRhinoObjectIterator objects{serial, CRhinoObjectIterator::undeleted_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.EnableSelectedFilter(BOOL32{1}, BOOL32{1});
    return values::objects_in(objects) | std::views::transform([](const CRhinoObject& object) static {
        Selected_object row{.id = object.ModelObjectId(), .selected = object.IsSelected(), .parts = {}};
        object.GetSelectedSubObjects(row.parts);
        return row;
    }) | std::ranges::to<std::vector>();
}

auto select_objects(std::span<const Selected_object> selection, unsigned int document, bool restore) -> void {
    std::ranges::for_each(selection, [&](const Selected_object& row) {
        std::ranges::for_each(values::borrowed(CRhinoObject::FromId(document, row.id)), [&](const CRhinoObject& live) {
            live.Select(restore && row.selected > 0, true, !restore || row.selected == 2, restore);
            std::ranges::for_each(row.parts, [&](ON_COMPONENT_INDEX part) { live.SelectSubObject(part, restore, true); });
        });
    });
}

auto require_release_context(unsigned int document) -> std::expected<void, values::Rhino_error> {
    return values::require(
        RhinoApp().InCommand() == 0 && document == CRhinoDoc::ModelessUserInterfaceDocSerialNumber() && document == CRhinoDoc::TargetDocSerialNumber(), values::Rhino_error::unsupported);
}

auto release_selected(const CRhinoObject& captive, const CRhinoMorphControl& control) -> std::expected<void, values::Rhino_error> {
    const auto control_id = values::identity_of(control);
    const auto target = values::identity_of(captive);
    const auto document = target.document;
    const auto captive_id = captive.ModelObjectId();
    const auto captive_serial = captive.RuntimeSerialNumber();
    const auto control_serial = control.RuntimeSerialNumber();
    const auto selection = selection_in(document);
    const auto live_control = [&control_id] { return values::object_of(control_id).and_then([](const CRhinoObject& found) static { return values::as<CRhinoMorphControl>(found); }); };
    const auto restore = boost::scope::make_scope_exit([&] noexcept {
        values::contain([&] {
            std::ranges::for_each(values::borrowed(CRhinoObject::FromId(document, captive_id)), [](const CRhinoObject& live) static { live.Select(false); });
            select_objects(selection, document, true);
        });
    });
    select_objects(selection, document, false);
    return values::object_of(target)
        .and_then([&](const CRhinoObject& live) { return values::require(live.RuntimeSerialNumber() == captive_serial && live.Select(true, true, false, true) != 0, values::Rhino_error::declined); })
        .and_then([&] { return require_release_context(document); })
        .and_then(live_control)
        .and_then([&](const CRhinoMorphControl& live) {
            const auto* const shape = live.Control();
            return values::require(live.RuntimeSerialNumber() == control_serial && shape != nullptr && shape->m_captive_id.FindUuid(captive_id), values::Rhino_error::declined);
        })
        .and_then([&] { return values::require(RhinoApp().ExecuteCommand(document, L"_-ReleaseFromCage") == CRhinoCommand::success, values::Rhino_error::declined); })
        .and_then([&] { return values::object_of(target); })
        .and_then([&](const CRhinoObject&) { return live_control(); })
        .and_then([](const CRhinoMorphControl& remaining) static { return values::present(remaining.Control(), values::Rhino_error::invalid); })
        .and_then([&](const ON_MorphControl& shape) { return values::require(!shape.m_captive_id.FindUuid(captive_id), values::Rhino_error::declined); });
}

auto release(const CRhinoObject& captive, const ON_UUID& holder) -> std::expected<void, values::Rhino_error> {
    return require_release_context(captive.DocumentRuntimeSerialNumber())
        .and_then([&captive] { return values::present(RhinoControlObject(&captive), values::Rhino_error::declined); })
        .and_then([&](const CRhinoMorphControl& control) {
            return values::require(control.ModelObjectId() == holder && !control.IsReference() && control.IsNormal() && CRhinoMorphControl::Cast(&captive) == nullptr && !captive.IsReference()
                                       && captive.IsNormal() && captive.IsSelectable(true, true),
                values::Rhino_error::declined)
                .transform([&control] { return std::cref(control); });
        })
        .and_then([&captive](const CRhinoMorphControl& control) { return release_selected(captive, control); });
}

// --- [CHANGES]

auto distinct_ids(std::span<const rasm_rhino_uuid> captives) -> std::expected<std::vector<ON_UUID>, values::Rhino_error> {
    auto ids = captives | std::views::transform([](const rasm_rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
    const bool unrepeated = (ids | std::ranges::to<ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>>()).size() == ids.size();
    return values::require(unrepeated, values::Rhino_error::invalid).transform([&ids] { return std::move(ids); });
}

auto change_captives(const CRhinoMorphControl& control, const std::vector<ON_UUID>& ids, rasm_rhino_captive_change_kind kind) -> std::expected<std::vector<ON_UUID>, values::Rhino_error> {
    const auto each_captive = [&ids, document = control.DocumentRuntimeSerialNumber()](std::invocable<const CRhinoObject&> auto act) {
        return values::each(ids, [&](const ON_UUID& id) { return values::present(CRhinoObject::FromId(document, id), values::Rhino_error::missing).and_then(act); }).transform([&ids] { return ids; });
    };
    return values::visit_enumerator(kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_captive_change_kind_capture>) { return capture_pending(control, ids); },
            [&](magic_enum::enum_constant<rasm_rhino_captive_change_kind_release>) {
                return each_captive([holder = control.ModelObjectId()](const CRhinoObject& captive) { return release(captive, holder); });
            },
            [&](magic_enum::enum_constant<rasm_rhino_captive_change_kind_show_grips>) {
                return each_captive([&control](const CRhinoObject& captive) { return values::require(RhinoTurnOnCaptiveGrips(&control, &captive) != nullptr, values::Rhino_error::declined); });
            }
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_control_set(rasm_rhino_object object, const void* control, rasm_rhino_uuid* id) noexcept {
    return values::boundary(
        values::borrowed(id), [object, control] { return values::as<ON_MorphControl>(control).and_then([&object](const ON_MorphControl& shape) { return set_cage(object, shape); }); });
}

extern "C" rasm_rhino_status rasm_rhino_captives_read(rasm_rhino_object object, rasm_rhino_uuid* control, rasm_rhino_rows captives) noexcept {
    return values::boundary(
        values::borrowed(control),
        [object, captives](const auto&) {
            return values::object_of(object)
                .and_then([](const CRhinoObject& found) static {
                    const auto* const own = CRhinoMorphControl::Cast(&found);
                    return values::present(own == nullptr ? RhinoControlObject(&found) : own, values::Rhino_error::declined);
                })
                .transform([&captives](const CRhinoMorphControl& holder) {
                    ON_SimpleArray<const CRhinoObject*> held;
                    RhinoGetCaptiveObjects(&holder, held);
                    const auto ids = held
                                     | std::views::transform([](const CRhinoObject* captive) static { return values::borrowed(captive); })
                                     | std::views::join
                                     | std::views::transform([](const CRhinoObject& captive) static { return captive.ModelObjectId(); })
                                     | std::ranges::to<std::vector>();
                    values::deliver(captives, ids);
                    return std::bit_cast<rasm_rhino_uuid>(holder.ModelObjectId());
                });
        },
        values::borrowed(captives.receive));
}

extern "C" rasm_rhino_status rasm_rhino_captive_change_apply(const rasm_rhino_captive_change* change, rasm_rhino_rows changed) noexcept {
    return values::boundary(
        [changed](const auto&, const rasm_rhino_captive_change& stated) {
            return values::require(values::on_main_thread(), values::Rhino_error::declined)
                .and_then([&stated] {
                    return values::build_from(std::bind_back(change_captives, stated.kind),
                        values::object_of(stated.control).and_then([](const CRhinoObject& found) static { return values::as<CRhinoMorphControl>(found); }),
                        values::elements_of(stated.captives, stated.count).and_then(distinct_ids));
                })
                .transform([&changed](const std::vector<ON_UUID>& acted) { values::deliver(changed, acted); });
        },
        values::borrowed(changed.receive),
        values::borrowed(change));
}

}
