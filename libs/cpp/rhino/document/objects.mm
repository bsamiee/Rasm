#include "rhino/document/objects.h"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/document/editing.hpp"
#include "rhino/document/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int cage_control_variant{3};

static_assert(std::to_underlying(rhino_iterator_flags_normal) == CRhinoObjectIterator::normal_objects && std::to_underlying(rhino_iterator_flags_locked) == CRhinoObjectIterator::locked_objects
              && std::to_underlying(rhino_iterator_flags_hidden) == CRhinoObjectIterator::hidden_objects && std::to_underlying(rhino_iterator_flags_idef) == CRhinoObjectIterator::idef_objects
              && std::to_underlying(rhino_iterator_flags_deleted) == CRhinoObjectIterator::deleted_objects);

// --- [MODELS] --------------------------------------------------------------------------

struct Staged_captive {
    std::unique_ptr<CRhinoObject> replacement;
    std::unique_ptr<CRhinoObject> rollback;
    unsigned int original;
    unsigned int installed{};
};

struct Selected_object {
    ON_UUID id;
    int selected;
    bool highlighted;
    ON_SimpleArray<ON_COMPONENT_INDEX> parts;
    ON_SimpleArray<ON_COMPONENT_INDEX> highlights;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKUPS]

constexpr auto has_flag(rhino_iterator_flags flags, rhino_iterator_flags bit) noexcept -> bool { return (std::to_underlying(flags) & std::to_underlying(bit)) != 0U; }

auto object_numbered(std::uint32_t document, std::uint32_t serial) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require_main_thread().and_then(
        [=] { return values::present(document == CRhinoDoc::NullRuntimeSerialNumber ? nullptr : CRhinoObject::FromRuntimeSerialNumber(document, serial), values::Rhino_error::missing); });
}

auto clipping_plane_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoClippingPlaneObject>, values::Rhino_error> {
    return object_at(object).and_then([](const CRhinoObject& found) static { return values::as<CRhinoClippingPlaneObject>(found); });
}

// --- [ATTRIBUTES]

auto is_display_mode(const ON_DisplayMaterialRef& ref) -> bool { return ref.m_display_material_id != ON_DisplayMaterialRef::m_invisible_in_detail_id; }

auto display_modes_of(const ON_3dmObjectAttributes& attributes [[clang::lifetimebound]]) {
    return attributes.m_dmref | std::views::filter(is_display_mode) | std::views::transform([](const ON_DisplayMaterialRef& ref) static {
        return rhino_display_mode_entry{.viewport = std::bit_cast<rhino_uuid>(ref.m_viewport_id), .mode = std::bit_cast<rhino_uuid>(ref.m_display_material_id)};
    });
}

auto erase_display_modes(ON_3dmObjectAttributes& attributes, std::optional<ON_UUID> viewport) -> std::expected<void, values::Rhino_error> {
    auto& refs = attributes.m_dmref;
    const auto removed = std::ranges::remove_if(refs, [&viewport](const ON_DisplayMaterialRef& ref) { return is_display_mode(ref) && (!viewport || ref.m_viewport_id == *viewport); });
    refs.SetCount(refs.Count() - static_cast<int>(removed.size()));
    return {};
}

auto add_display_mode(ON_3dmObjectAttributes& attributes, const ON_UUID& viewport, const ON_UUID& mode) -> std::expected<void, values::Rhino_error> {
    return values::require(mode != ON_DisplayMaterialRef::m_invisible_in_detail_id, values::Rhino_error::invalid).and_then([&] {
        ON_DisplayMaterialRef entry;
        entry.m_viewport_id = viewport;
        entry.m_display_material_id = mode;
        return values::require(attributes.AddDisplayMaterialRef(entry) || std::ranges::contains(attributes.m_dmref, entry), values::Rhino_error::declined);
    });
}

auto move_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, std::int32_t position) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_DECAL_CRC> order;
    decals.GetDecalCRCs(order);
    const auto held = static_cast<std::int32_t>(std::ranges::distance(order.begin(), std::ranges::find(order, crc)));
    return values::require(held < order.Count(), values::Rhino_error::missing)
        .and_then([&] { return values::require(std::ranges::count(order, crc) == 1, values::Rhino_error::mismatched); })
        .and_then([&] { return values::require(position >= 0 && position < order.Count(), values::Rhino_error::out_of_range); })
        .and_then([&] {
            return values::require(position == held || decals.MoveDecalAfter(crc, position == 0 ? ON_NIL_DECAL_CRC : order[position > held ? position : position - 1]), values::Rhino_error::declined);
        });
}

auto store_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, const ON_Decal& decal) -> std::expected<std::uint32_t, values::Rhino_error> {
    const auto next = static_cast<std::uint32_t>(decal.DecalCRC());
    return values::require(decals.UpdateDecal(crc, decal), values::Rhino_error::declined).transform([next] { return next; });
}

auto modify_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, std::invocable<ON_Decal&> auto modify) -> std::expected<std::uint32_t, values::Rhino_error> {
    const std::unique_ptr<ON_Decal> current{decals.NewDecalForWrite(crc)};
    return values::present(current.get(), values::Rhino_error::missing).transform([&modify](ON_Decal& held) {
        std::invoke(modify, held);
        return static_cast<std::uint32_t>(held.DecalCRC());
    });
}

auto edit_decals(ON_3dmObjectAttributes& attributes, const rhino_decal_edit& edit) -> std::expected<std::uint32_t, values::Rhino_error> {
    ON_DecalObjectAttributesWrapper decals{attributes};
    const auto edited = values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_update>) {
                return values::present(static_cast<const ON_Decal*>(edit.data.decal), values::Rhino_error::invalid).and_then([&](const ON_Decal& decal) {
                    return store_decal(decals, edit.crc, decal);
                });
            },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_transform>) {
                return values::check(std::bit_cast<ON_Xform>(edit.data.transform)).and_then([&](const ON_Xform& by) {
                    return modify_decal(decals, edit.crc, [&by](ON_Decal& decal) { decal.ApplyTransformation(by); });
                });
            },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_show>) { return modify_decal(decals, edit.crc, [&edit](ON_Decal& decal) { decal.SetIsVisible(edit.data.visible); }); },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_order>) { return move_decal(decals, edit.crc, edit.data.position).transform([&] { return edit.crc; }); },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_cull>) {
                return values::require(decals.CullIdenticalDecals(), values::Rhino_error::declined).transform([] static { return ON_NIL_DECAL_CRC; });
            }
        });
    return edited.transform([&attributes](std::uint32_t crc) {
        attributes.UserDataChanged(ON_3dmObjectAttributes::UserDataType::Decals);
        return crc;
    });
}

auto restaged(const rhino_archive& staged, const rhino_rows& edited, std::invocable<ON_3dmObjectAttributes&> auto edit) {
    return values::archived<ON_3dmObjectAttributes>(staged).and_then([&](const std::unique_ptr<ON_3dmObjectAttributes>& attributes) {
        return std::invoke(edit, *attributes).and_then([&](const auto&... answer) {
            return values::written(*attributes, staged, [&edited](const rhino_archive& archive) { values::deliver(edited, std::views::single(archive)); }).transform([&] { return (answer, ...); });
        });
    });
}

auto overrides_of(const CRhinoDoc& found, std::span<const rhino_uuid> objects) -> std::vector<rhino_override> {
    return objects
           | std::views::transform([serial = found.RuntimeSerialNumber()](rhino_uuid id) { return values::borrowed(CRhinoObject::FromId(serial, std::bit_cast<ON_UUID>(id))); })
           | std::views::join
           | std::views::transform([](const CRhinoObject& object) static {
                 return display_modes_of(object.Attributes()) | std::views::transform([id = values::identity_of(object).id](const rhino_display_mode_entry& entry) {
                     return rhino_override{.object_id = id, .viewport = entry.viewport, .material = entry.mode};
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

// --- [CONTROLS]

auto with_grip_status(const CRhinoObject& original, bool keep, std::invocable auto replace) -> std::expected<rhino_uuid, values::Rhino_error> {
    const auto owner = values::identity_of(original);
    auto grips = keep && original.GripsOn() != 0 ? std::optional<CRhinoCopyGripsHelper>{std::in_place} : std::nullopt;
    std::ranges::for_each(grips, [&original](CRhinoCopyGripsHelper& saved) { saved.SaveGripStatus(&original); });
    return values::require(std::invoke(replace), values::Rhino_error::declined).and_then([&owner] { return values::object_of(owner); }).transform([&](const CRhinoObject& live) {
        std::ranges::for_each(grips, [&live](CRhinoCopyGripsHelper& saved) { saved.RestoreGripStatus(const_cast<CRhinoObject*>(&live)); });
        return owner.id;
    });
}

auto install_object(const CRhinoObject& original, std::unique_ptr<CRhinoObject> staged, bool ignore_modes = false) -> bool {
    const auto document = original.DocumentRuntimeSerialNumber();
    const auto id = original.ModelObjectId();
    staged->Attributes().m_uuid = id;
    return original.Document()->ReplaceObject(CRhinoObjRef{&original}, staged.get(), ignore_modes) && staged.release() == CRhinoObject::FromId(document, id);
}

auto control_of(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoMorphControl>, values::Rhino_error> {
    return object_at(object).and_then([](const CRhinoObject& found) static { return values::as<CRhinoMorphControl>(found); });
}

auto staged_control(const CRhinoMorphControl& original, const ON_MorphControl& shape) -> std::expected<std::unique_ptr<CRhinoMorphControl>, values::Rhino_error> {
    return values::filled(std::make_unique<CRhinoMorphControl>(original.Attributes()), values::Rhino_error::invalid, [&](const std::unique_ptr<CRhinoMorphControl>& staged) {
        staged->Attributes().m_uuid = original.ModelObjectId();
        return staged->SetControl(shape);
    });
}

auto replace_volume(const CRhinoMorphControl& original, const ON_MorphControl& control) -> std::expected<rhino_uuid, values::Rhino_error> {
    return values::require(is_grip_replaceable(original), values::Rhino_error::unsupported)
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
        .and_then([&](std::unique_ptr<CRhinoMorphControl> staged) { return with_grip_status(original, true, [&] { return install_object(original, std::move(staged)); }); });
}

auto place_cage(CRhinoDoc& doc, const ON_MorphControl& control, std::optional<const CRhinoCageObject&> original) -> std::expected<rhino_uuid, values::Rhino_error> {
    return values::require(control.m_varient == cage_control_variant, values::Rhino_error::mismatched).and_then([&] {
        auto cage = original ? std::make_unique<CRhinoCageObject>(original->Attributes()) : std::make_unique<CRhinoCageObject>(doc.DefaultObjectAttributes());
        return values::require(cage->SetCage(control.m_nurbs_cage), values::Rhino_error::invalid).and_then([&] {
            const auto add = [&] {
                const auto document = doc.RuntimeSerialNumber();
                const auto serial = cage->RuntimeSerialNumber();
                return values::require(doc.AddObject(cage.get()), values::Rhino_error::declined).and_then([&] {
                    const auto* const installed = cage.release();
                    const auto* const live = CRhinoObject::FromRuntimeSerialNumber(document, serial);
                    return values::require(installed == live && !live->IsDeleted(), values::Rhino_error::declined).transform([live] { return values::identity_of(*live).id; });
                });
            };
            return original ? with_grip_status(*original, is_grip_replaceable(*original), [&] { return install_object(*original, std::move(cage)); }) : add();
        });
    });
}

auto set_cage(const rhino_object& object, const ON_MorphControl& control) -> std::expected<rhino_uuid, values::Rhino_error> {
    const auto replace = [&control](CRhinoDoc& doc, const CRhinoObject& found) {
        const auto* const held = CRhinoMorphControl::Cast(&found);
        return held != nullptr ? replace_volume(*held, control) : values::as<CRhinoCageObject>(found).and_then([&](const CRhinoCageObject& original) { return place_cage(doc, control, original); });
    };
    return document_at(object.document).and_then([&](CRhinoDoc& doc) {
        return ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id)) ? place_cage(doc, control, std::nullopt) : values::object_of(object).and_then(std::bind_front(replace, std::ref(doc)));
    });
}

// --- [CAPTURES]

auto stage_captive(const CRhinoObject& source) -> std::expected<Staged_captive, values::Rhino_error> {
    return values::require(is_editable(source) && source.GripsOn() == 0, values::Rhino_error::declined).and_then([&] {
        std::unique_ptr<CRhinoObject> replacement{source.DuplicateRhinoObject()};
        std::unique_ptr<CRhinoObject> rollback{source.DuplicateRhinoObject()};
        return values::require(replacement && rollback, values::Rhino_error::declined).transform([&] {
            const auto id = source.ModelObjectId();
            replacement->Attributes().m_uuid = id;
            rollback->Attributes().m_uuid = id;
            return Staged_captive{.replacement = std::move(replacement), .rollback = std::move(rollback), .original = source.RuntimeSerialNumber()};
        });
    });
}

auto replace_object(unsigned int document, unsigned int expected, std::unique_ptr<CRhinoObject> staged, bool ignore_modes = false) -> bool {
    const auto* const live = CRhinoObject::FromId(document, staged->ModelObjectId());
    const auto replace = [&](const CRhinoObject& previous) {
        const bool copy_history = previous.CopyHistoryOnReplace();
        const auto restore_history = [&] {
            std::ranges::for_each(values::borrowed(CRhinoObject::FromRuntimeSerialNumber(document, expected)), [&](const CRhinoObject& prior) { prior.SetCopyHistoryOnReplace(copy_history); });
        };
        const auto restore = boost::scope::make_scope_exit([&] noexcept { values::contain(restore_history); });
        previous.SetCopyHistoryOnReplace(true);
        return install_object(previous, std::move(staged), ignore_modes);
    };
    return live != nullptr && live->RuntimeSerialNumber() == expected && replace(*live);
}

auto install_captives(const CRhinoMorphControl& original, std::unique_ptr<CRhinoMorphControl> control, std::span<Staged_captive> captives) -> std::expected<void, values::Rhino_error> {
    const auto document = original.DocumentRuntimeSerialNumber();
    const auto serial = original.RuntimeSerialNumber();
    auto undo = boost::scope::make_scope_exit([&] noexcept {
        auto installed = captives | std::views::reverse | std::views::filter([](const Staged_captive& entry) static { return entry.installed != 0U; });
        std::ranges::for_each(installed, [&](Staged_captive& entry) { values::contain([&] { return replace_object(document, entry.installed, std::move(entry.rollback), true); }); });
    });
    const auto install = [document](Staged_captive& entry) {
        const auto replacement = entry.replacement->RuntimeSerialNumber();
        return values::require(replace_object(document, entry.original, std::move(entry.replacement)), values::Rhino_error::declined).transform([&] { entry.installed = replacement; });
    };
    return values::all(with_grip_status(original, true, [&] {
        const bool installed = values::each(captives, install) && replace_object(document, serial, std::move(control));
        undo.set_active(!installed);
        return installed;
    }));
}

auto capture(const CRhinoMorphControl& original, const ON_MorphControl& resting, std::span<const ON_UUID> joining) -> std::expected<void, values::Rhino_error> {
    const auto document = original.DocumentRuntimeSerialNumber();
    return values::require(is_editable(original) && is_grip_replaceable(original), values::Rhino_error::declined)
        .and_then([&] { return values::require(!std::ranges::contains(joining, original.ModelObjectId()), values::Rhino_error::invalid); })
        .and_then([&] {
            return values::build_from(
                [&original](std::unique_ptr<CRhinoMorphControl> control, std::vector<Staged_captive> staged) {
                    return values::each(staged, [&control](const Staged_captive& entry) {
                        return values::require(RhinoCaptureObject(control.get(), entry.replacement.get()), values::Rhino_error::declined);
                    }).and_then([&] { return install_captives(original, std::move(control), staged); });
                },
                staged_control(original, resting),
                values::traverse(joining, [&](const ON_UUID& captive) {
                    return values::present(CRhinoObject::FromId(document, captive), values::Rhino_error::missing).and_then([&](const CRhinoObject& source) {
                        return values::require(RhinoControlObject(&source) == nullptr, values::Rhino_error::declined).and_then([&source] { return stage_captive(source); });
                    });
                }));
        });
}

// --- [RELEASES]

auto selected_in(unsigned int serial, const auto& collect) {
    CRhinoObjectIterator objects{serial, CRhinoObjectIterator::undeleted_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.IncludeLights();
    objects.IncludeGrips();
    objects.IncludePhantoms();
    objects.IncludeMarkups();
    objects.EnableSelectedFilter(BOOL32{1}, BOOL32{1});
    return std::invoke(collect, values::objects_in(objects));
}

auto selection_of(const CRhinoObject& object) -> Selected_object {
    Selected_object row{.id = object.ModelObjectId(), .selected = object.IsSelected(), .highlighted = object.IsHighlighted() != 0, .parts = {}, .highlights = {}};
    object.GetSelectedSubObjects(row.parts);
    object.GetHighlightedSubObjects(row.highlights);
    return row;
}

auto restore_selection(unsigned int document, std::span<const Selected_object> selection) -> void {
    std::ranges::for_each(values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document)), [](CRhinoDoc& doc) static { doc.UnselectAll(); });
    std::ranges::for_each(selection, [&](const Selected_object& row) {
        const auto current = [&] { return values::borrowed(CRhinoObject::FromId(document, row.id)); };
        std::ranges::for_each(current(), [&](const CRhinoObject& live) { live.Select(row.selected > 0, row.highlighted, row.selected == 2, true, true, true); });
        std::ranges::for_each(row.parts, [&](ON_COMPONENT_INDEX part) { std::ranges::for_each(current(), [&](const CRhinoObject& live) { live.SelectSubObject(part, true, false); }); });
        std::ranges::for_each(row.highlights, [&](ON_COMPONENT_INDEX part) { std::ranges::for_each(current(), [part](const CRhinoObject& live) { live.HighlightSubObject(part); }); });
    });
}

auto release_document(unsigned int document) -> std::expected<std::reference_wrapper<CRhinoDoc>, values::Rhino_error> {
    return document_at(document).and_then([document](CRhinoDoc& doc) {
        return values::require(
            !doc.IsClosing() && !doc.IsHeadless() && doc.InCommand() == 0 && document == CRhinoDoc::ModelessUserInterfaceDocSerialNumber() && document == CRhinoDoc::TargetDocSerialNumber(),
            values::Rhino_error::unsupported)
            .transform([&doc] { return std::ref(doc); });
    });
}

auto release_selected(CRhinoDoc& doc, const CRhinoMorphControl& control, std::span<const ON_UUID> ids) -> std::expected<void, values::Rhino_error> {
    const auto owner = values::identity_of(control);
    const auto document = owner.document;
    const auto serial = control.RuntimeSerialNumber();
    const auto eligible = [serial](std::optional<const CRhinoObject&> target) {
        return values::present(target, values::Rhino_error::missing).and_then([serial](const CRhinoObject& captive) {
            const auto* const holder = RhinoControlObject(&captive);
            return values::require(
                holder != nullptr && holder->RuntimeSerialNumber() == serial && CRhinoMorphControl::Cast(&captive) == nullptr && is_editable(captive) && captive.IsSelectable(true, true),
                values::Rhino_error::declined);
        });
    };
    const auto release = [&](const ON_SimpleArray<const CRhinoObject*>& targets) {
        const auto selection = selected_in(document, [](auto selected) static { return selected | std::views::transform(selection_of) | std::ranges::to<std::vector>(); });
        const auto restore = boost::scope::make_scope_exit([&] noexcept { values::contain([&] { restore_selection(document, selection); }); });
        doc.SetSelectedObjects(targets, true, false, true, false, false);
        const auto selected_count = selected_in(document, std::ranges::distance);
        return control_of(owner)
            .and_then([&](const CRhinoMorphControl& live) {
                const auto* const shape = live.Control();
                return values::require(live.RuntimeSerialNumber() == serial && is_editable(live) && shape != nullptr && std::cmp_equal(selected_count, ids.size())
                                           && std::ranges::all_of(std::views::zip(ids, targets),
                                               [&](const auto& row) {
                                                   const auto& [id, target] = row;
                                                   const auto* const selected = CRhinoObject::FromId(document, id);
                                                   return selected != nullptr && selected == target && selected->IsSelected() != 0 && shape->m_captive_id.FindUuid(id);
                                               }),
                    values::Rhino_error::declined);
            })
            .and_then([document] { return release_document(document); })
            .and_then([](CRhinoDoc& live) static { return values::require(live.ExecuteCommand(L"_-ReleaseFromCage") == CRhinoCommand::success, values::Rhino_error::declined); })
            .and_then([&owner] { return control_of(owner); })
            .and_then([](const CRhinoMorphControl& remaining) static { return values::present(remaining.Control(), values::Rhino_error::invalid); })
            .and_then([&](const ON_MorphControl& shape) {
                return values::each(ids, [&](const ON_UUID& id) {
                    return values::require(CRhinoObject::FromId(document, id) != nullptr, values::Rhino_error::missing).and_then([&] {
                        return values::require(!shape.m_captive_id.FindUuid(id), values::Rhino_error::declined);
                    });
                });
            });
    };
    return values::simple_array_of(ids, std::bind_front(CRhinoObject::FromId, document)).and_then([&](const ON_SimpleArray<const CRhinoObject*>& targets) {
        return values::each(targets | std::views::transform(values::borrowed<const CRhinoObject>), eligible).and_then([&] { return release(targets); });
    });
}

// --- [CHANGES]

auto distinct_ids(std::span<const rhino_uuid> captives) -> std::expected<std::vector<ON_UUID>, values::Rhino_error> {
    auto ids = captives | std::views::transform([](const rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
    const bool unrepeated = (ids | std::ranges::to<ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>>()).size() == ids.size();
    return values::require(unrepeated, values::Rhino_error::invalid).transform([&ids] { return std::move(ids); });
}

auto change_captives(const CRhinoMorphControl& control, std::vector<ON_UUID> ids, rhino_captive_change_kind kind) -> std::expected<std::vector<ON_UUID>, values::Rhino_error> {
    return values::visit_enumerator(kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_captive_change_kind_capture>) {
                return values::present(control.Control(), values::Rhino_error::invalid).and_then([&](const ON_MorphControl& current) {
                    std::erase_if(ids, [&current](const ON_UUID& id) { return current.m_captive_id.FindUuid(id); });
                    return ids.empty() ? std::expected<void, values::Rhino_error>{} : capture(control, current, ids);
                });
            },
            [&](magic_enum::enum_constant<rhino_captive_change_kind_release>) {
                return release_document(control.DocumentRuntimeSerialNumber()).and_then([&](CRhinoDoc& doc) {
                    return ids.empty() ? std::expected<void, values::Rhino_error>{} : release_selected(doc, control, ids);
                });
            },
            [&](magic_enum::enum_constant<rhino_captive_change_kind_show_grips>) {
                return values::each(ids, [owner = values::identity_of(control)](const ON_UUID& id) {
                    return values::build_from([](const CRhinoMorphControl& live,
                                                  const CRhinoObject& captive) static { return values::require(RhinoTurnOnCaptiveGrips(&live, &captive) != nullptr, values::Rhino_error::declined); },
                        control_of(owner),
                        values::present(CRhinoObject::FromId(owner.document, id), values::Rhino_error::missing));
                });
            }
        })
        .transform([&ids] { return std::move(ids); });
}

// --- [ITERATION]

auto serials_in(const CRhinoDoc& doc, const rhino_object_filter& filter, std::span<const std::int32_t> layers, std::optional<std::reference_wrapper<CRhinoViewport>> viewport)
    -> std::vector<std::uint32_t> {
    constexpr std::uint32_t states{std::uint32_t{CRhinoObjectIterator::undeleted_objects} | std::uint32_t{CRhinoObjectIterator::idef_objects} | std::uint32_t{CRhinoObjectIterator::deleted_objects}};
    const auto enabled = std::bind_front(has_flag, filter.flags);
    const auto state = std::to_underlying(filter.flags) & states;
    const bool active = !enabled(rhino_iterator_flags_exclude_active);
    const bool reference = enabled(rhino_iterator_flags_reference);
    const auto collect = [&] {
        const auto category = !active ? CRhinoObjectIterator::reference_objects : reference ? CRhinoObjectIterator::active_and_reference_objects : CRhinoObjectIterator::active_objects;
        const auto allowed = layers.size() > 1UZ ? std::optional<ankerl::unordered_dense::set<int>>{std::in_place, layers.begin(), layers.end()} : std::nullopt;
        CRhinoObjectIterator objects{doc, static_cast<CRhinoObjectIterator::object_state>(state), category};
        objects.IncludeLights(static_cast<BOOL32>(enabled(rhino_iterator_flags_lights)));
        objects.IncludeGrips(enabled(rhino_iterator_flags_grips));
        objects.IncludePhantoms(enabled(rhino_iterator_flags_phantoms));
        objects.IncludeMarkups(enabled(rhino_iterator_flags_markups));
        objects.SetMarkupFilter(std::bit_cast<ON_UUID>(filter.markup));
        objects.EnableVisibleFilter(static_cast<BOOL32>(enabled(rhino_iterator_flags_visible)));
        objects.EnableSelectedFilter(static_cast<BOOL32>(enabled(rhino_iterator_flags_selected)), static_cast<BOOL32>(enabled(rhino_iterator_flags_subobjects)));
        objects.EnableFastSelection(enabled(rhino_iterator_flags_fast_selection));
        objects.SetObjectFilter(filter.types);
        objects.SetMaterialFilter(enabled(rhino_iterator_flags_material) ? filter.material : ON_UNSET_INT_INDEX);
        objects.SetLayerFilter(layers.size() == 1UZ ? layers.front() : -1);
        objects.SetSpaceFilter(filter.space != ON::no_space, ON::ActiveSpace(filter.space), true);
        std::ranges::for_each(
            viewport, [&](const CRhinoViewport& view) { enabled(rhino_iterator_flags_active_in_viewport) ? objects.SetActiveInViewportFilter(true, view, true) : objects.SetViewportFilter(view); });
        return values::objects_in(objects)
               | std::views::filter([&allowed](const CRhinoObject& object) { return !allowed || allowed->contains(object.Attributes().m_layer_index); })
               | std::views::transform([](const CRhinoObject& object) static { return static_cast<std::uint32_t>(object.RuntimeSerialNumber()); })
               | std::ranges::to<std::vector>();
    };
    return state != 0U && (active || reference) ? collect() : std::vector<std::uint32_t>{};
}

// --- [PAGE_VIEWS]

auto sort_groups(CRhinoDoc& doc, std::span<const std::int32_t> order) -> std::expected<void, values::Rhino_error> {
    auto& table = doc.PageViewGroupTable();
    auto ranks = std::views::indices(order.size())
                 | std::views::transform([order](std::size_t position) { return std::pair{order[position], position}; })
                 | std::ranges::to<ankerl::unordered_dense::map<std::int32_t, std::size_t>>();
    return values::require(ranks.size() == order.size(), values::Rhino_error::invalid)
        .and_then([&] { return values::each(order, [&table](std::int32_t index) { return values::require(table.PageViewGroupFromIndex(index, false) != nullptr, values::Rhino_error::missing); }); })
        .transform([&] {
            const auto compare = [](const CRhinoPageViewGroup* left, const CRhinoPageViewGroup* right, void* context) static -> int {
                const auto key_of = [&held = *static_cast<const ankerl::unordered_dense::map<std::int32_t, std::size_t>*>(context)](const CRhinoPageViewGroup* group) {
                    const int index = group != nullptr ? group->Index() : -1;
                    const auto found = held.find(index);
                    return std::tuple{
                        found != held.end() ? found->second : held.size(),
                        group != nullptr && group->m_sort_index >= 0 ? std::int64_t{group->m_sort_index} : std::numeric_limits<std::int64_t>::max(),
                        index
                    };
                };
                const auto ordering = key_of(left) <=> key_of(right);
                return static_cast<int>(std::is_gt(ordering)) - static_cast<int>(std::is_lt(ordering));
            };
            table.Sort(compare, [](const CRhinoPageViewGroup* group, void*) static -> int { return group == nullptr || group->IsDeleted() ? 1 : 0; }, &ranks);
        });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_object_attributes_crc(uint32_t document, uint32_t serial, uint32_t seed, uint32_t* crc) noexcept {
    return values::boundary(values::borrowed(crc), [=] { return object_numbered(document, serial).transform([seed](const CRhinoObject& found) { return attributes_crc(found.Attributes(), seed); }); });
}

extern "C" rhino_status rhino_overrides_read(uint32_t document, const rhino_uuid* _Nullable ids, size_t count, rhino_rows overrides) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return values::build_from(overrides_of, document_at(document), values::elements_of(ids, count)).transform([&receiver](const std::vector<rhino_override>& rows) {
                values::deliver(receiver, rows);
            });
        },
        values::receiver_of(overrides));
}

extern "C" rhino_status rhino_default_override_remove(rhino_archive staged, rhino_rows edited) noexcept {
    return values::boundary(
        [staged](const rhino_rows& receiver) { return restaged(staged, receiver, [](ON_3dmObjectAttributes& attributes) static { return erase_display_modes(attributes, ON_nil_uuid); }); },
        values::receiver_of(edited));
}

extern "C" rhino_status rhino_decal_edit_apply(rhino_archive staged, const rhino_decal_edit* edit, uint32_t* crc, rhino_rows edited) noexcept {
    return values::boundary(
        values::borrowed(crc),
        [staged](const rhino_rows& receiver, const rhino_decal_edit& change) {
            return restaged(staged, receiver, [&change](ON_3dmObjectAttributes& attributes) { return edit_decals(attributes, change); });
        },
        values::receiver_of(edited),
        values::borrowed(edit));
}

extern "C" rhino_status rhino_attributes_decal_edit(void* attributes, const rhino_decal_edit* edit, uint32_t* crc) noexcept {
    return values::boundary(
        values::borrowed(crc),
        [attributes](
            const rhino_decal_edit& change) { return as_mutable<ON_3dmObjectAttributes>(attributes).and_then([&change](ON_3dmObjectAttributes& target) { return edit_decals(target, change); }); },
        values::borrowed(edit));
}

extern "C" rhino_status rhino_attributes_display_modes_read(const void* attributes, rhino_rows entries) noexcept {
    return values::boundary(
        [attributes](const rhino_rows& receiver) {
            return values::as<ON_3dmObjectAttributes>(attributes).transform([&receiver](const ON_3dmObjectAttributes& held) {
                values::deliver(receiver, display_modes_of(held) | std::ranges::to<std::vector>());
            });
        },
        values::receiver_of(entries));
}

extern "C" rhino_status rhino_attributes_display_mode_set(void* attributes, rhino_uuid viewport, rhino_uuid mode, bool remove_default) noexcept {
    return values::boundary([=] {
        return as_mutable<ON_3dmObjectAttributes>(attributes).and_then([=](ON_3dmObjectAttributes& target) {
            const auto view = std::bit_cast<ON_UUID>(viewport);
            const auto material = std::bit_cast<ON_UUID>(mode);
            return remove_default           ? erase_display_modes(target, ON_nil_uuid)
                   : ON_UuidIsNil(material) ? erase_display_modes(target, ON_UuidIsNil(view) ? std::nullopt : std::optional{view})
                                            : add_display_mode(target, view, material);
        });
    });
}

extern "C" rhino_status rhino_attributes_apply_parental_control(void* attributes, const void* parent_attributes, const void* parent_layer, uint32_t control_limits) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [control_limits](ON_3dmObjectAttributes& target, const ON_3dmObjectAttributes& parent, const ON_Layer& layer) { target.ApplyParentalControl(parent, layer, control_limits); },
            as_mutable<ON_3dmObjectAttributes>(attributes),
            values::as<ON_3dmObjectAttributes>(parent_attributes),
            values::as<ON_Layer>(parent_layer));
    });
}

extern "C" rhino_status rhino_attributes_markup_id_set(void* attributes, rhino_uuid markup_id) noexcept {
    return values::boundary([attributes, markup_id] {
        return as_mutable<ON_3dmObjectAttributes>(attributes).transform([markup_id](ON_3dmObjectAttributes& target) { target.SetMarkupId(std::bit_cast<ON_UUID>(markup_id)); });
    });
}

extern "C" rhino_status rhino_page_view_groups_sort(uint32_t document, const int32_t* _Nullable indices, size_t count) noexcept {
    return values::boundary([document, indices, count] { return values::build_from(sort_groups, document_at(document), values::elements_of(indices, count)); });
}

extern "C" rhino_status rhino_object_per_viewport_visible(uint32_t document, uint32_t serial, rhino_uuid viewport, bool* visible) noexcept {
    return values::boundary(values::borrowed(visible),
        [=] { return object_numbered(document, serial).transform([viewport](const CRhinoObject& found) { return found.PerViewportIsVisible(std::bit_cast<ON_UUID>(viewport)); }); });
}

extern "C" rhino_status rhino_object_replace_keep_grips(uint32_t document, rhino_uuid id, const void* geometry, bool ignore_modes, bool keep_grips) noexcept {
    return values::boundary([=] {
        return object_at({.document = document, .id = id}).and_then([&](const CRhinoObject& original) {
            const auto replace = [&](const ON_Geometry& shape) {
                return values::all(with_grip_status(original, keep_grips, [&] {
                    const auto* const installed = original.Document()->ReplaceObject(CRhinoObjRef{&original}, shape, ignore_modes);
                    return installed != nullptr && installed == CRhinoObject::FromId(document, std::bit_cast<ON_UUID>(id));
                }));
            };
            return values::all(values::require(!original.IsReference(), values::Rhino_error::declined), values::require(!keep_grips || is_grip_replaceable(original), values::Rhino_error::unsupported))
                .and_then([&] { return values::as<ON_Geometry>(geometry); })
                .and_then(replace);
        });
    });
}

extern "C" rhino_status rhino_object_iterator_read(uint32_t document, const rhino_object_filter* filter, rhino_rows serials) noexcept {
    return values::boundary(
        [document](const rhino_object_filter& query, const rhino_rows& receiver) {
            const auto viewport = ON_UuidIsNil(std::bit_cast<ON_UUID>(query.viewport)) ? std::nullopt : std::optional<const rhino_uuid&>{query.viewport};
            return values::all(values::require_main_thread(),
                values::require(query.flags == rhino_iterator_flags_none || values::flag_set_of(query.flags), values::Rhino_error::invalid),
                values::require(!has_flag(query.flags, rhino_iterator_flags_fast_selection) || has_flag(query.flags, rhino_iterator_flags_selected), values::Rhino_error::invalid),
                values::require(ON::ActiveSpace(query.space) == query.space, values::Rhino_error::invalid))
                .and_then([&] {
                    return values::build_from(
                        [&](const CRhinoDoc& doc, std::span<const std::int32_t> layers, std::optional<std::reference_wrapper<CRhinoViewport>> view) {
                            return values::require(std::ranges::all_of(layers, [](std::int32_t layer) static { return layer >= 0; }), values::Rhino_error::out_of_range).transform([&] {
                                values::deliver(receiver, serials_in(doc, query, layers, view));
                            });
                        },
                        values::document_of(document),
                        values::elements_of(query.layers, query.layer_count),
                        values::decode_optional(viewport, [document](const rhino_uuid& held) { return viewport_at(document, held); }));
                });
        },
        values::borrowed(filter),
        values::receiver_of(serials));
}

extern "C" rhino_status rhino_clipping_dynamic_display_read(rhino_object object, bool* enabled) noexcept {
    return values::boundary(values::borrowed(enabled), [object] { return clipping_plane_at(object).transform(&CRhinoClippingPlaneObject::IsDynamicDisplayEnabled); });
}

extern "C" rhino_status rhino_clipping_dynamic_display_set(rhino_object object, bool enabled) noexcept {
    return values::boundary([object, enabled] {
        return clipping_plane_at(object).and_then([enabled](const CRhinoClippingPlaneObject& plane) {
            return values::require(!plane.IsReference(), values::Rhino_error::declined).transform([&] { const_cast<CRhinoClippingPlaneObject&>(plane).EnableDynamicDisplay(enabled); });
        });
    });
}

extern "C" rhino_status rhino_control_set(rhino_object object, const void* control, rhino_uuid* id) noexcept {
    return values::boundary(
        values::borrowed(id), [object, control] { return values::as<ON_MorphControl>(control).and_then([&object](const ON_MorphControl& shape) { return set_cage(object, shape); }); });
}

extern "C" rhino_status rhino_captives_read(rhino_object object, rhino_uuid* control, rhino_rows captives) noexcept {
    return values::boundary(
        values::borrowed(control),
        [object](const rhino_rows& receiver) {
            return object_at(object).and_then([&receiver](const CRhinoObject& found) {
                const auto holder = values::borrowed(CRhinoMorphControl::Cast(&found)).or_else([&found] { return values::borrowed<const CRhinoMorphControl>(RhinoControlObject(&found)); });
                return values::present(holder, values::Rhino_error::declined).and_then([&receiver](const CRhinoMorphControl& owner) {
                    return values::require(owner.Control() != nullptr, values::Rhino_error::declined).transform([&] {
                        const auto id = values::identity_of(owner).id;
                        ON_SimpleArray<const CRhinoObject*> found_captives;
                        RhinoGetCaptiveObjects(&owner, found_captives);
                        const auto ids = found_captives
                                         | std::views::filter([](const CRhinoObject* captive) static { return captive != nullptr && !captive->IsDeleted(); })
                                         | std::views::transform([](const CRhinoObject* captive) static { return values::identity_of(*captive).id; })
                                         | std::ranges::to<std::vector>();
                        values::deliver(receiver, ids);
                        return id;
                    });
                });
            });
        },
        values::receiver_of(captives));
}

extern "C" rhino_status rhino_captive_change_apply(const rhino_captive_change* change, rhino_rows changed) noexcept {
    return values::boundary(
        [](const rhino_rows& receiver, const rhino_captive_change& stated) static {
            return values::build_from(std::bind_back(change_captives, stated.kind), control_of(stated.control), values::elements_of(stated.captives, stated.count).and_then(distinct_ids))
                .transform([&receiver](const std::vector<ON_UUID>& acted) { values::deliver(receiver, acted); });
        },
        values::receiver_of(changed),
        values::borrowed(change));
}

}
