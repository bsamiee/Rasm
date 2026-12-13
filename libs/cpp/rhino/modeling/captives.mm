#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/status.hpp"
#include "rhino/modeling/cages.h"

namespace rasm::rhino::modeling {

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

auto control_in(unsigned int document, std::predicate<const CRhinoMorphControl&, const ON_MorphControl&> auto matches) -> std::optional<const CRhinoMorphControl&> {
    CRhinoObjectIterator objects{document, CRhinoObjectIterator::undeleted_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.SetObjectFilter(ON::morph_control_object);
    const CRhinoMorphControl* located{};
    const auto _ = std::ranges::find_if(std::views::iota(0U), [&](unsigned int index) {
        const auto* const candidate = index == 0U ? objects.First() : objects.Next();
        located = CRhinoMorphControl::Cast(candidate);
        const auto* const control = located != nullptr ? located->Control() : nullptr;
        return candidate == nullptr || (control != nullptr && std::invoke(matches, *located, *control));
    });
    return borrowed(located);
}

auto control_of(const CRhinoObject& object) -> std::expected<std::reference_wrapper<const CRhinoMorphControl>, Refusal> {
    const auto id = object.ModelObjectId();
    const auto found = borrowed(CRhinoMorphControl::Cast(&object)).or_else([&] {
        return control_in(object.DocumentRuntimeSerialNumber(), [&](const CRhinoMorphControl&, const ON_MorphControl& shape) { return shape.m_captive_id.FindUuid(id); });
    });
    return found ? std::expected<std::reference_wrapper<const CRhinoMorphControl>, Refusal>{std::cref(*found)} : std::unexpected{Refusal::declined};
}

auto captive_ids(const CRhinoMorphControl& control, unsigned int document, ON_SimpleArray<ON_UUID>& out) -> std::expected<rasm_rhino_uuid, Refusal> {
    return present(control.Control(), Refusal::invalid).and_then([&](const ON_MorphControl& shape) {
        ON_SimpleArray<ON_UUID> ids;
        const auto count = shape.m_captive_id.Count();
        return require(count == 0 || (ids.Reserve(static_cast<std::size_t>(count)) != nullptr && shape.m_captive_id.GetUuids(ids) == count), Refusal::out_of_memory).transform([&] {
            auto* const end = std::ranges::remove_if(ids, [document](const ON_UUID& id) { return CRhinoObject::FromId(document, id) == nullptr; }).begin();
            ids.SetCount(static_cast<int>(std::ranges::distance(ids.begin(), end)));
            out = std::move(ids);
            return std::bit_cast<rasm_rhino_uuid>(control.ModelObjectId());
        });
    });
}

auto stage_captive(const CRhinoObject& source) -> std::expected<Staged_captive, Refusal> {
    return require(!source.IsReference() && source.IsNormal() && source.GripsOn() == 0, Refusal::declined).and_then([&] {
        std::unique_ptr<CRhinoObject> replacement{source.DuplicateRhinoObject()};
        std::unique_ptr<CRhinoObject> rollback{source.DuplicateRhinoObject()};
        return require(replacement && rollback, Refusal::declined).transform([&] {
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
            std::ranges::for_each(borrowed(CRhinoObject::FromRuntimeSerialNumber(document, expected)), [&](const CRhinoObject& prior) { prior.SetCopyHistoryOnReplace(copy_history); });
        };
        const auto restore = boost::scope::make_scope_exit([&] noexcept { contain(restore_history); });
        previous.SetCopyHistoryOnReplace(true);
        return doc.ReplaceObject(CRhinoObjRef{&previous}, &staged, ignore_modes);
    };
    return live != nullptr && live->RuntimeSerialNumber() == expected && replace(*live);
}

auto install_captives(CRhinoDoc& doc, const CRhinoMorphControl& original, std::unique_ptr<CRhinoMorphControl> control, std::span<Staged_captive> captives) -> std::expected<rasm_rhino_uuid, Refusal> {
    const auto id = original.ModelObjectId();
    const auto serial = original.RuntimeSerialNumber();
    auto selections = original.GripsOn() != 0 ? std::optional<CRhinoCopyGripsHelper>{std::in_place} : std::nullopt;
    std::ranges::for_each(selections, [&](CRhinoCopyGripsHelper& saved) { saved.SaveGripStatus(&original); });
    const auto replace = std::bind_front(replace_captive, std::ref(doc));
    auto undo = boost::scope::make_scope_exit([&] noexcept {
        auto installed = captives | std::views::reverse | std::views::filter([](const Staged_captive& entry) static { return entry.installed != 0U; });
        std::ranges::for_each(
            installed, [&](Staged_captive& entry) { contain([&] { const auto* const _ = replace(entry.id, entry.installed, *entry.rollback, true) ? entry.rollback.release() : nullptr; }); });
    });
    const auto install = [&](Staged_captive& entry) {
        const auto replacement = entry.replacement->RuntimeSerialNumber();
        const bool accepted = replace(entry.id, entry.original, *entry.replacement, false);
        const auto* const _ = accepted ? entry.replacement.release() : nullptr;
        entry.installed = accepted ? replacement : 0U;
        return accepted;
    };
    const bool prepared = std::ranges::fold_left(captives, true, [&](bool ready, Staged_captive& entry) { return ready && install(entry); });
    return require(prepared && replace(id, serial, *control, false), Refusal::declined).transform([&] {
        auto* const installed = control.release();
        undo.set_active(false);
        std::ranges::for_each(selections, [&](CRhinoCopyGripsHelper& saved) { saved.RestoreGripStatus(installed); });
        return std::bit_cast<rasm_rhino_uuid>(id);
    });
}

auto capture(const CRhinoMorphControl& original, const ON_MorphControl& resting, std::span<const ON_UUID> joining, ON_SimpleArray<ON_UUID>& out) -> std::expected<rasm_rhino_uuid, Refusal> {
    const auto document = original.DocumentRuntimeSerialNumber();
    const auto id = original.ModelObjectId();
    const auto unique_and_distinct = [&] {
        auto ordered = joining | std::ranges::to<std::vector>();
        std::ranges::sort(ordered, [](const ON_UUID& left, const ON_UUID& right) { return ON_UuidCompare(left, right) < 0; });
        return std::ranges::adjacent_find(ordered) == ordered.end() && !std::ranges::contains(ordered, id);
    };
    const auto has_owner = [&](const CRhinoMorphControl&, const ON_MorphControl& shape) {
        return std::ranges::any_of(joining, [&](const ON_UUID& candidate) { return shape.m_captive_id.FindUuid(candidate); });
    };
    auto control = std::make_unique<CRhinoMorphControl>(original.Attributes());
    return require(!original.IsReference() && original.IsNormal() && (original.GripsOn() == 0 || document == CRhinoDoc::ModelessUserInterfaceDocSerialNumber()), Refusal::declined)
        .and_then([&] { return require(unique_and_distinct(), Refusal::invalid); })
        .and_then([&] { return require(!control_in(document, has_owner), Refusal::declined); })
        .and_then([&] { return require(control->SetControl(resting), Refusal::invalid); })
        .and_then([&] {
            control->Attributes().m_uuid = id;
            return decode_each(joining, [&](const ON_UUID& captive_id) { return present(CRhinoObject::FromId(document, captive_id), Refusal::missing).and_then(stage_captive); });
        })
        .and_then([&](std::vector<Staged_captive> staged) {
            ON_SimpleArray<ON_UUID> prepared;
            const bool captured = std::ranges::all_of(staged, [&](const Staged_captive& entry) { return RhinoCaptureObject(control.get(), entry.replacement.get()); });
            return require(captured, Refusal::declined)
                .and_then([&] { return captive_ids(*control, document, prepared); })
                .and_then([&](rasm_rhino_uuid) { return document_of(document); })
                .and_then([&](CRhinoDoc& doc) { return install_captives(doc, original, std::move(control), staged); })
                .transform([&](rasm_rhino_uuid installed) {
                    out = std::move(prepared);
                    return installed;
                });
        });
}

auto selection_in(unsigned int document) -> std::vector<Selected_object> {
    CRhinoObjectIterator objects{document, CRhinoObjectIterator::undeleted_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.EnableSelectedFilter(BOOL32{1}, BOOL32{1});
    std::vector<Selected_object> selection;
    auto* selected = objects.First();
    std::ranges::for_each(std::views::iota(0U) | std::views::take_while([&](unsigned int) { return selected != nullptr; }), [&](unsigned int) {
        Selected_object row{.id = selected->ModelObjectId(), .selected = selected->IsSelected(), .parts = {}};
        selected->GetSelectedSubObjects(row.parts);
        selection.push_back(std::move(row));
        selected = objects.Next();
    });
    return selection;
}

auto select_objects(std::span<const Selected_object> selection, unsigned int document, bool restore) -> void {
    std::ranges::for_each(selection, [&](const Selected_object& row) {
        std::ranges::for_each(borrowed(CRhinoObject::FromId(document, row.id)), [&](const CRhinoObject& live) {
            live.Select(restore && row.selected > 0, true, !restore || row.selected == 2, restore);
            std::ranges::for_each(row.parts, [&](ON_COMPONENT_INDEX part) { live.SelectSubObject(part, restore, true); });
        });
    });
}

auto require_release_context(unsigned int document) -> std::expected<void, Refusal> {
    return require(RhinoApp().InCommand() == 0 && document == CRhinoDoc::ModelessUserInterfaceDocSerialNumber() && document == CRhinoDoc::TargetDocSerialNumber(), Refusal::unsupported);
}

auto release_selected(const CRhinoObject& captive, const CRhinoMorphControl& control) -> std::expected<void, Refusal> {
    const auto control_id = identity_of(control);
    const auto target = identity_of(captive);
    const auto document = target.document;
    const auto captive_id = captive.ModelObjectId();
    const auto captive_serial = captive.RuntimeSerialNumber();
    const auto control_serial = control.RuntimeSerialNumber();
    const auto owner_id = control.ModelObjectId();
    const auto other_owner = [&](const CRhinoMorphControl& candidate, const ON_MorphControl& shape) { return candidate.ModelObjectId() != owner_id && shape.m_captive_id.FindUuid(captive_id); };
    const auto selection = selection_in(document);
    const auto restore = boost::scope::make_scope_exit([&] noexcept {
        contain([&] {
            std::ranges::for_each(borrowed(CRhinoObject::FromId(document, captive_id)), [](const CRhinoObject& live) static { live.Select(false); });
            select_objects(selection, document, true);
        });
    });
    select_objects(selection, document, false);
    return object_of(target)
        .and_then([&](const CRhinoObject& live) { return require(live.RuntimeSerialNumber() == captive_serial && live.Select(true, true, false, true) != 0, Refusal::declined); })
        .and_then([&] { return require_release_context(document); })
        .and_then([&] { return object_of(control_id).and_then(cast<CRhinoMorphControl>); })
        .and_then([&](const CRhinoMorphControl& live) {
            const auto* const shape = live.Control();
            return require(live.RuntimeSerialNumber() == control_serial && shape != nullptr && shape->m_captive_id.FindUuid(captive_id) && !control_in(document, other_owner), Refusal::declined);
        })
        .and_then([&] { return require(RhinoApp().ExecuteCommand(document, L"_-ReleaseFromCage") == CRhinoCommand::success, Refusal::declined); })
        .and_then([&] { return object_of(target); })
        .and_then([&](const CRhinoObject&) { return object_of(control_id).and_then(cast<CRhinoMorphControl>); })
        .and_then([](const CRhinoMorphControl& remaining) static { return present(remaining.Control(), Refusal::invalid); })
        .and_then([&](const ON_MorphControl& shape) { return require(!shape.m_captive_id.FindUuid(captive_id), Refusal::declined); });
}

auto release(const CRhinoObject& captive) -> std::expected<void, Refusal> {
    const auto document = captive.DocumentRuntimeSerialNumber();
    return require_release_context(document)
        .and_then([&] { return require(CRhinoMorphControl::Cast(&captive) == nullptr && !captive.IsReference() && captive.IsNormal() && captive.IsSelectable(true, true), Refusal::declined); })
        .and_then([&] { return control_of(captive); })
        .and_then(
            [&](const CRhinoMorphControl& control) { return require(!control.IsReference() && control.IsNormal(), Refusal::declined).and_then([&] { return release_selected(captive, control); }); });
}

auto capture_pending(const CRhinoMorphControl& control, std::span<const ON_UUID> ids, ON_SimpleArray<ON_UUID>& out) -> std::expected<rasm_rhino_uuid, Refusal> {
    return present(control.Control(), Refusal::invalid).and_then([&](const ON_MorphControl& current) {
        const auto pending = ids | std::views::filter([&](const ON_UUID& id) { return !current.m_captive_id.FindUuid(id); }) | std::ranges::to<std::vector>();
        return pending.empty() ? captive_ids(control, control.DocumentRuntimeSerialNumber(), out) : capture(control, current, pending, out);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_cages_captives_read(rasm_rhino_object object, void* captives, rasm_rhino_uuid* control) noexcept {
    return boundary(
        borrowed(control),
        [object](ON_SimpleArray<ON_UUID>& out) { return object_of(object).and_then(control_of).and_then([&](const CRhinoMorphControl& found) { return captive_ids(found, object.document, out); }); },
        borrowed(static_cast<ON_SimpleArray<ON_UUID>*>(captives)));
}

extern "C" rasm_rhino_status rasm_rhino_cages_captives_capture(rasm_rhino_object object, const void* joining, void* captives, rasm_rhino_uuid* control) noexcept {
    return boundary(
        borrowed(control),
        [object](const ON_SimpleArray<ON_UUID>& joining_ids, ON_SimpleArray<ON_UUID>& out) {
            return build_from([&](const CRhinoMorphControl& found, std::span<const ON_UUID> ids) { return capture_pending(found, ids, out); },
                object_of(object).and_then(cast<CRhinoMorphControl>),
                elements_of(joining_ids.Array(), joining_ids.UnsignedCount()));
        },
        borrowed(static_cast<const ON_SimpleArray<ON_UUID>*>(joining)),
        borrowed(static_cast<ON_SimpleArray<ON_UUID>*>(captives)));
}

extern "C" rasm_rhino_status rasm_rhino_cages_captive_release(rasm_rhino_object object) noexcept {
    return boundary([object] { return object_of(object).and_then(release); });
}

}
