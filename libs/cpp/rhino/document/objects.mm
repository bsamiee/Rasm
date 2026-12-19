#include "rhino/document/objects.h"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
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

struct Adapted_morph final : CRhinoSpaceMorph {
    std::reference_wrapper<const ON_SpaceMorph> source;

    explicit Adapted_morph(const ON_SpaceMorph& morph [[clang::lifetimebound]])
        : source{morph} {
        SetTolerance(morph.Tolerance());
        SetPreserveStructure(morph.PreserveStructure());
        SetQuickPreview(morph.QuickPreview());
    }

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override { return source.get().MorphPoint(point); }

    auto Morph4dPoint(ON_4dPoint point) const -> ON_4dPoint override { return source.get().Morph4dPoint(point); }

    auto MorphVector(ON_3dPoint tail, ON_3dVector vector) const -> ON_3dVector override { return source.get().MorphVector(tail, vector); }

    auto Ev1Der(ON_3dPoint at, ON_3dPoint& point, ON_3dVector& dr, ON_3dVector& ds, ON_3dVector& dt) const -> bool override { return source.get().Ev1Der(at, point, dr, ds, dt); }

    auto IsIdentity(const ON_BoundingBox& box) const -> bool override { return source.get().IsIdentity(box); }
};

struct Callback_morph final : CRhinoSpaceMorph {
    rhino_grip_morph stated;

    explicit Callback_morph(rhino_grip_morph morph)
        : stated{morph} {
        SetTolerance(morph.tolerance);
        SetPreserveStructure(morph.preserve_structure);
        SetQuickPreview(morph.quick_preview);
    }

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override {
        return stated.morph_point != nullptr ? std::bit_cast<ON_3dPoint>(stated.morph_point(stated.context, std::bit_cast<rhino_point>(point))) : ON_3dPoint::UnsetPoint;
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHECKS]

auto is_editable(const CRhinoObject& object) -> bool { return !object.IsReference() && object.IsNormal(); }

auto is_grip_replaceable(const CRhinoObject& object) -> bool { return object.GripsOn() == 0 || object.DocumentRuntimeSerialNumber() == CRhinoDoc::ModelessUserInterfaceDocSerialNumber(); }

template <std::derived_from<ON_Object> Derived>
auto as_mutable(void* _Nullable lent [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<Derived>, values::Rhino_error> {
    return values::present(static_cast<ON_Object*>(lent), values::Rhino_error::invalid).and_then([](ON_Object& object) static {
        return values::present(Derived::Cast(&object), values::Rhino_error::mismatched);
    });
}

constexpr auto has_flag(rhino_iterator_flags flags, rhino_iterator_flags bit) noexcept -> bool { return (std::to_underlying(flags) & std::to_underlying(bit)) != 0U; }

// --- [ATTRIBUTES]

auto erase_display_modes(ON_3dmObjectAttributes& attributes, std::optional<ON_UUID> viewport) -> void {
    auto& refs = attributes.m_dmref;
    const auto removed = std::ranges::remove_if(refs, [&viewport](const ON_DisplayMaterialRef& ref) {
        return ref.m_display_material_id != ON_DisplayMaterialRef::m_invisible_in_detail_id && (!viewport || ref.m_viewport_id == *viewport);
    });
    refs.SetCount(refs.Count() - static_cast<int>(removed.size()));
}

auto set_display_mode(ON_3dmObjectAttributes& attributes, const ON_UUID& viewport, const ON_UUID& mode, bool remove_default) -> std::expected<void, values::Rhino_error> {
    const auto apply_add = [&] {
        return values::require(mode != ON_DisplayMaterialRef::m_invisible_in_detail_id, values::Rhino_error::invalid).and_then([&] {
            ON_DisplayMaterialRef entry;
            entry.m_viewport_id = viewport;
            entry.m_display_material_id = mode;
            const bool added = attributes.AddDisplayMaterialRef(entry);
            const bool stored = added || std::ranges::any_of(attributes.m_dmref, [&](const ON_DisplayMaterialRef& ref) {
                return ref.m_viewport_id == viewport && ref.m_display_material_id == mode;
            });
            return values::require(stored, values::Rhino_error::declined);
        });
    };
    const auto apply_remove = [&]() -> std::expected<void, values::Rhino_error> {
        erase_display_modes(attributes, ON_UuidIsNil(viewport) ? std::nullopt : std::optional{viewport});
        return {};
    };
    const auto apply_remove_default = [&]() -> std::expected<void, values::Rhino_error> {
        erase_display_modes(attributes, ON_nil_uuid);
        return {};
    };
    return remove_default ? apply_remove_default() : (!ON_UuidIsNil(mode) ? apply_add() : apply_remove());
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

auto restage_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, std::invocable<ON_Decal&> auto restage) -> std::expected<std::uint32_t, values::Rhino_error> {
    const std::unique_ptr<const ON_Decal> current{decals.NewDecalForRead(crc)};
    return values::present(current.get(), values::Rhino_error::missing).and_then([&](const ON_Decal& held) {
        ON_Decal staged{held};
        std::invoke(restage, staged);
        return store_decal(decals, crc, staged);
    });
}

auto edit_decals(ON_3dmObjectAttributes& attributes, const rhino_decal_edit& edit) -> std::expected<std::uint32_t, values::Rhino_error> {
    ON_DecalObjectAttributesWrapper decals{attributes};
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_update>) {
                return values::present(static_cast<const ON_Decal*>(edit.data.decal), values::Rhino_error::invalid).and_then([&](const ON_Decal& decal) {
                    return store_decal(decals, edit.crc, decal);
                });
            },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_transform>) {
                return values::check(std::bit_cast<ON_Xform>(edit.data.transform)).and_then([&](const ON_Xform& by) {
                    return restage_decal(decals, edit.crc, [&](ON_Decal& staged) { staged.ApplyTransformation(by); });
                });
            },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_show>) { return restage_decal(decals, edit.crc, [&](ON_Decal& staged) { staged.SetIsVisible(edit.data.visible); }); },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_order>) { return move_decal(decals, edit.crc, edit.data.position).transform([&] { return edit.crc; }); },
            [&](magic_enum::enum_constant<rhino_decal_edit_kind_cull>) { return values::require(decals.CullIdenticalDecals(), values::Rhino_error::declined).transform([] static { return 0U; }); }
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
                 return object.Attributes().m_dmref | std::views::transform([id = std::bit_cast<rhino_uuid>(object.ModelObjectId())](const ON_DisplayMaterialRef& ref) {
                     return rhino_override{.object_id = id, .viewport = std::bit_cast<rhino_uuid>(ref.m_viewport_id), .material = std::bit_cast<rhino_uuid>(ref.m_display_material_id)};
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

// --- [CONTROLS]

auto control_of(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoMorphControl>, values::Rhino_error> {
    return object_at(object).and_then([](const CRhinoObject& found) static { return values::as<CRhinoMorphControl>(found); });
}

auto staged_control(const CRhinoMorphControl& original, const ON_MorphControl& shape) -> std::expected<std::unique_ptr<CRhinoMorphControl>, values::Rhino_error> {
    return values::filled(std::make_unique<CRhinoMorphControl>(original.Attributes()), values::Rhino_error::invalid, [&](const std::unique_ptr<CRhinoMorphControl>& staged) {
        staged->Attributes().m_uuid = original.ModelObjectId();
        return staged->SetControl(shape);
    });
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

auto replace_volume(CRhinoDoc& doc, const CRhinoMorphControl& original, const ON_MorphControl& control) -> std::expected<rhino_uuid, values::Rhino_error> {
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
        .and_then([&](std::unique_ptr<CRhinoMorphControl> staged) {
            return install_control(original, std::move(staged), [&](CRhinoMorphControl& placed) { return doc.ReplaceObject(CRhinoObjRef{&original}, &placed); });
        })
        .transform([](const CRhinoMorphControl& installed) static { return std::bit_cast<rhino_uuid>(installed.ModelObjectId()); });
}

auto place_cage(const ON_3dmObjectAttributes& attributes, const ON_MorphControl& control, std::predicate<CRhinoCageObject&> auto place) -> std::expected<rhino_uuid, values::Rhino_error> {
    auto placed = std::make_unique<CRhinoCageObject>(attributes);
    return values::require(control.m_varient == cage_control_variant, values::Rhino_error::mismatched)
        .and_then([&] { return values::require(placed->SetCage(control.m_nurbs_cage), values::Rhino_error::invalid); })
        .and_then([&] { return values::require(std::invoke(place, *placed), values::Rhino_error::declined); })
        .transform([&placed] { return std::bit_cast<rhino_uuid>(placed.release()->ModelObjectId()); });
}

auto set_cage(const rhino_object& object, const ON_MorphControl& control) -> std::expected<rhino_uuid, values::Rhino_error> {
    const auto replace = [&control](CRhinoDoc& doc, const CRhinoObject& found) {
        const auto* const held = CRhinoMorphControl::Cast(&found);
        return held != nullptr ? replace_volume(doc, *held, control) : values::as<CRhinoCageObject>(found).and_then([&](const CRhinoCageObject& original) {
            return place_cage(original.Attributes(), control, [&](CRhinoCageObject& cage) { return doc.ReplaceObject(CRhinoObjRef{&original}, &cage); });
        });
    };
    return document_at(object.document).and_then([&](CRhinoDoc& doc) {
        return ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id)) ? place_cage(doc.DefaultObjectAttributes(), control, [&doc](CRhinoCageObject& cage) { return doc.AddObject(&cage); })
                                                               : values::object_of(object).and_then(std::bind_front(replace, std::ref(doc)));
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
            return Staged_captive{.replacement = std::move(replacement), .rollback = std::move(rollback), .id = id, .original = source.RuntimeSerialNumber()};
        });
    });
}

auto replace_object(CRhinoDoc& doc, const ON_UUID& target, unsigned int expected, CRhinoObject& staged, bool ignore_modes) -> bool {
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

auto replace_captive(CRhinoDoc& doc, const ON_UUID& target, unsigned int expected, std::unique_ptr<CRhinoObject>& staged, bool ignore_modes) -> std::optional<CRhinoObject&> {
    return replace_object(doc, target, expected, *staged, ignore_modes) ? values::borrowed(staged.release()) : std::nullopt;
}

auto install_captives(CRhinoDoc& doc, const CRhinoMorphControl& original, std::unique_ptr<CRhinoMorphControl> control, std::span<Staged_captive> captives) -> std::expected<void, values::Rhino_error> {
    const auto id = original.ModelObjectId();
    const auto serial = original.RuntimeSerialNumber();
    const auto swap = std::bind_front(replace_captive, std::ref(doc));
    auto undo = boost::scope::make_scope_exit([&] noexcept {
        auto installed = captives | std::views::reverse | std::views::filter([](const Staged_captive& entry) static { return entry.installed != 0U; });
        std::ranges::for_each(installed, [&](Staged_captive& entry) { values::contain([&] { return swap(entry.id, entry.installed, entry.rollback, true); }); });
    });
    const auto install = [&](Staged_captive& entry) {
        return values::present(swap(entry.id, entry.original, entry.replacement, false), values::Rhino_error::declined).transform([&entry](const CRhinoObject& installed) {
            entry.installed = installed.RuntimeSerialNumber();
        });
    };
    return install_control(original, std::move(control), [&](CRhinoMorphControl& staged) {
        return values::each(captives, install).and_then([&] { return values::require(replace_object(doc, id, serial, staged, false), values::Rhino_error::declined); }).has_value();
    }).transform([&undo](const CRhinoMorphControl&) { undo.set_active(false); });
}

auto capture(const CRhinoMorphControl& original, const ON_MorphControl& resting, std::span<const ON_UUID> joining) -> std::expected<void, values::Rhino_error> {
    const auto document = original.DocumentRuntimeSerialNumber();
    return values::require(is_editable(original) && is_grip_replaceable(original), values::Rhino_error::declined)
        .and_then([&] { return values::require(!std::ranges::contains(joining, original.ModelObjectId()), values::Rhino_error::invalid); })
        .and_then([&] {
            return values::build_from(
                [&original](std::unique_ptr<CRhinoMorphControl> control, std::vector<Staged_captive> staged, CRhinoDoc& doc) {
                    return values::each(staged, [&control](const Staged_captive& entry) {
                        return values::require(RhinoCaptureObject(control.get(), entry.replacement.get()), values::Rhino_error::declined);
                    }).and_then([&] { return install_captives(doc, original, std::move(control), staged); });
                },
                staged_control(original, resting),
                values::traverse(joining,
                    [&](const ON_UUID& captive) {
                        return values::present(CRhinoObject::FromId(document, captive), values::Rhino_error::missing).and_then([&](const CRhinoObject& source) {
                            return values::require(RhinoControlObject(&source) == nullptr, values::Rhino_error::declined).and_then([&source] { return stage_captive(source); });
                        });
                    }),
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
    return document_at(document).and_then([document](const CRhinoDoc& doc) {
        return values::require(
            !doc.IsHeadless() && RhinoApp().InCommand() == 0 && document == CRhinoDoc::ModelessUserInterfaceDocSerialNumber() && document == CRhinoDoc::TargetDocSerialNumber(),
            values::Rhino_error::unsupported);
    });
}

auto release_selected(const CRhinoObject& captive, const CRhinoMorphControl& control) -> std::expected<void, values::Rhino_error> {
    const auto control_id = values::identity_of(control);
    const auto target = values::identity_of(captive);
    const auto document = target.document;
    const auto captive_id = captive.ModelObjectId();
    const auto captive_serial = captive.RuntimeSerialNumber();
    const auto control_serial = control.RuntimeSerialNumber();
    const auto selection = selection_in(document);
    const auto live_control = [&control_id] { return control_of(control_id); };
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
            return values::require(
                control.ModelObjectId() == holder && is_editable(control) && CRhinoMorphControl::Cast(&captive) == nullptr && is_editable(captive) && captive.IsSelectable(true, true),
                values::Rhino_error::declined)
                .transform([&control] { return std::cref(control); });
        })
        .and_then([&captive](const CRhinoMorphControl& control) { return release_selected(captive, control); });
}

// --- [CHANGES]

auto distinct_ids(std::span<const rhino_uuid> captives) -> std::expected<std::vector<ON_UUID>, values::Rhino_error> {
    auto ids = captives | std::views::transform([](const rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
    const bool unrepeated = (ids | std::ranges::to<ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>>()).size() == ids.size();
    return values::require(unrepeated, values::Rhino_error::invalid).transform([&ids] { return std::move(ids); });
}

auto change_captives(const CRhinoMorphControl& control, const std::vector<ON_UUID>& ids, rhino_captive_change_kind kind) -> std::expected<std::vector<ON_UUID>, values::Rhino_error> {
    const auto each_captive = [&ids, document = control.DocumentRuntimeSerialNumber()](std::invocable<const CRhinoObject&> auto act) {
        return values::each(ids, [&](const ON_UUID& id) { return values::present(CRhinoObject::FromId(document, id), values::Rhino_error::missing).and_then(act); }).transform([&ids] { return ids; });
    };
    return values::visit_enumerator(kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_captive_change_kind_capture>) { return capture_pending(control, ids); },
            [&](magic_enum::enum_constant<rhino_captive_change_kind_release>) {
                return require_release_context(control.DocumentRuntimeSerialNumber()).and_then([&] {
                    return each_captive([holder = control.ModelObjectId()](const CRhinoObject& captive) { return release(captive, holder); });
                });
            },
            [&](magic_enum::enum_constant<rhino_captive_change_kind_show_grips>) {
                return each_captive([&control](const CRhinoObject& captive) { return values::require(RhinoTurnOnCaptiveGrips(&control, &captive) != nullptr, values::Rhino_error::declined); });
            }
        });
}

// --- [GRIPS]

auto grips_of(const rhino_object& object) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, values::Rhino_error> {
    return values::object_of(object).and_then([](const CRhinoObject& owner) static { return values::present(owner.m_grips, values::Rhino_error::declined); });
}

auto grip_at(const CRhinoObjectGrips& grips, std::int32_t index) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    const std::span held{grips.m_grip_list};
    return values::require(index >= 0 && std::cmp_less(index, held.size()), values::Rhino_error::out_of_range)
        .and_then([held, index] { return values::present(held[static_cast<std::size_t>(index)], values::Rhino_error::missing); });
}

auto morph_grips(const CRhinoObjectGrips& held, std::span<const std::int32_t> indices, const CRhinoSpaceMorph& morph) -> std::expected<void, values::Rhino_error> {
    return values::traverse(indices, [&held](std::int32_t index) { return grip_at(held, index); })
        .transform([&morph](const std::vector<std::reference_wrapper<CRhinoGripObject>>& targets) {
            std::ranges::for_each(targets, [&morph](CRhinoGripObject& grip) { grip.MoveGrip(morph); });
        });
}

auto iterate_serials(std::uint32_t document, rhino_iterator_flags flags, std::span<const std::int32_t> layers, std::optional<std::reference_wrapper<const CRhinoViewport>> viewport)
    -> std::vector<std::uint32_t> {
    const unsigned int state = (has_flag(flags, rhino_iterator_flags_normal) ? static_cast<unsigned int>(CRhinoObjectIterator::normal_objects) : 0U)
                               | (has_flag(flags, rhino_iterator_flags_locked) ? static_cast<unsigned int>(CRhinoObjectIterator::locked_objects) : 0U)
                               | (has_flag(flags, rhino_iterator_flags_hidden) ? static_cast<unsigned int>(CRhinoObjectIterator::hidden_objects) : 0U)
                               | (has_flag(flags, rhino_iterator_flags_idef) ? static_cast<unsigned int>(CRhinoObjectIterator::idef_objects) : 0U);
    const auto collect = [&] {
        const auto category = has_flag(flags, rhino_iterator_flags_reference) ? CRhinoObjectIterator::active_and_reference_objects : CRhinoObjectIterator::active_objects;
        CRhinoObjectIterator objects{document, static_cast<CRhinoObjectIterator::object_state>(state), category};
        objects.IncludeLights(has_flag(flags, rhino_iterator_flags_lights) ? BOOL32{1} : BOOL32{0});
        objects.IncludeMarkups(has_flag(flags, rhino_iterator_flags_markups));
        const BOOL32 selected = has_flag(flags, rhino_iterator_flags_selected) ? BOOL32{1} : BOOL32{0};
        objects.EnableSelectedFilter(selected, selected);
        objects.EnableFastSelection(has_flag(flags, rhino_iterator_flags_fast_selection));
        objects.SetLayerFilter(layers.size() == 1UZ ? layers.front() : -1);
        std::ranges::for_each(viewport, [&objects](const CRhinoViewport& view) { objects.SetViewportFilter(view); });
        const auto allowed = layers.size() > 1UZ ? std::optional<ankerl::unordered_dense::set<int>>{std::in_place, layers.begin(), layers.end()} : std::nullopt;
        return values::objects_in(objects)
               | std::views::filter([&allowed](const CRhinoObject& object) { return !allowed || allowed->contains(object.Attributes().m_layer_index); })
               | std::views::transform([](const CRhinoObject& object) static { return static_cast<std::uint32_t>(object.RuntimeSerialNumber()); })
               | std::ranges::to<std::vector>();
    };
    return state == 0U ? std::vector<std::uint32_t>{} : collect();
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_object_attributes_crc(uint32_t document, uint32_t serial, uint32_t seed, uint32_t* crc) noexcept {
    return values::boundary(values::borrowed(crc), [=] {
        return values::require_main_thread()
            .and_then([=] { return values::present(CRhinoObject::FromRuntimeSerialNumber(document, serial), values::Rhino_error::missing); })
            .transform([seed](const CRhinoObject& found) { return attributes_crc(found.Attributes(), seed); });
    });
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
        [staged](const rhino_rows& receiver) {
            return restaged(staged, receiver, [](ON_3dmObjectAttributes& attributes) static -> std::expected<void, values::Rhino_error> {
                erase_display_modes(attributes, ON_nil_uuid);
                return {};
            });
        },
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
        [attributes](const rhino_decal_edit& change) {
            return as_mutable<ON_3dmObjectAttributes>(attributes).and_then([&change](ON_3dmObjectAttributes& target) { return edit_decals(target, change); });
        },
        values::borrowed(edit));
}

extern "C" rhino_status rhino_attributes_display_modes_read(const void* attributes, rhino_rows entries) noexcept {
    return values::boundary(
        [attributes](const rhino_rows& receiver) {
            return values::as<ON_3dmObjectAttributes>(attributes).transform([&receiver](const ON_3dmObjectAttributes& held) {
                const auto rows = held.m_dmref
                                  | std::views::filter([](const ON_DisplayMaterialRef& ref) static { return ref.m_display_material_id != ON_DisplayMaterialRef::m_invisible_in_detail_id; })
                                  | std::views::transform([](const ON_DisplayMaterialRef& ref) static {
                                        return rhino_display_mode_entry{.viewport = std::bit_cast<rhino_uuid>(ref.m_viewport_id), .mode = std::bit_cast<rhino_uuid>(ref.m_display_material_id)};
                                    })
                                  | std::ranges::to<std::vector>();
                values::deliver(receiver, rows);
            });
        },
        values::receiver_of(entries));
}

extern "C" rhino_status rhino_attributes_display_mode_set(void* attributes, rhino_uuid viewport, rhino_uuid mode, bool remove_default) noexcept {
    return values::boundary([=] {
        return as_mutable<ON_3dmObjectAttributes>(attributes).and_then([=](ON_3dmObjectAttributes& target) {
            return set_display_mode(target, std::bit_cast<ON_UUID>(viewport), std::bit_cast<ON_UUID>(mode), remove_default);
        });
    });
}

extern "C" rhino_status rhino_attributes_apply_parental_control(void* attributes, const void* parent_attributes, const void* parent_layer, uint32_t control_limits) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [control_limits](ON_3dmObjectAttributes& target, const ON_3dmObjectAttributes& parent, const ON_Layer& layer) {
                target.ApplyParentalControl(parent, layer, control_limits);
            },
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
    return values::boundary([document, indices, count] {
        return values::build_from(
            [](CRhinoDoc& doc, std::span<const std::int32_t> order) static -> std::expected<void, values::Rhino_error> {
                auto& table = doc.PageViewGroupTable();
                const bool unique = (order | std::ranges::to<ankerl::unordered_dense::set<std::int32_t>>()).size() == order.size();
                return values::require(unique, values::Rhino_error::invalid)
                    .and_then([&] {
                        return values::each(order, [&table](std::int32_t index) {
                            return values::present(table.PageViewGroupFromIndex(index, false), values::Rhino_error::missing).transform([](const CRhinoPageViewGroup&) static {});
                        });
                    })
                    .transform([&] {
                        ankerl::unordered_dense::map<int, std::size_t> rank;
                        rank.reserve(order.size());
                        std::ranges::for_each(std::views::indices(order.size()), [&rank, order](std::size_t pos) { rank[order[pos]] = pos; });
                        const auto compare = [](const CRhinoPageViewGroup* left, const CRhinoPageViewGroup* right, void* context) static -> int {
                            const auto key_of = [ranks = static_cast<const ankerl::unordered_dense::map<int, std::size_t>*>(context)](const CRhinoPageViewGroup* group) {
                                const int index = group != nullptr ? group->Index() : -1;
                                const auto position = values::borrowed(ranks).and_then([index](const auto& map) {
                                    const auto found = map.find(index);
                                    return found != map.end() ? std::optional{found->second} : std::nullopt;
                                });
                                const std::size_t primary = position.value_or(ranks != nullptr ? ranks->size() : 0UZ);
                                const std::int64_t secondary =
                                    group != nullptr && group->m_sort_index >= 0 ? static_cast<std::int64_t>(group->m_sort_index) : std::numeric_limits<std::int64_t>::max();
                                return std::array<std::int64_t, 3>{static_cast<std::int64_t>(primary), secondary, static_cast<std::int64_t>(index)};
                            };
                            const auto lhs = key_of(left);
                            const auto rhs = key_of(right);
                            return lhs < rhs ? -1 : (lhs > rhs ? 1 : 0);
                        };
                        const auto cull = [](const CRhinoPageViewGroup* group, void*) static -> int { return group == nullptr || group->IsDeleted() ? 1 : 0; };
                        table.Sort(compare, cull, &rank);
                    });
            },
            document_at(document),
            values::elements_of(indices, count));
    });
}

extern "C" rhino_status rhino_object_per_viewport_visible(uint32_t document, uint32_t serial, rhino_uuid viewport, bool* visible) noexcept {
    return values::boundary(values::borrowed(visible), [=] {
        return values::require_main_thread()
            .and_then([=] { return values::present(CRhinoObject::FromRuntimeSerialNumber(document, serial), values::Rhino_error::missing); })
            .transform([viewport](const CRhinoObject& found) { return found.PerViewportIsVisible(std::bit_cast<ON_UUID>(viewport)); });
    });
}

extern "C" rhino_status rhino_object_replace_keep_grips(uint32_t document, rhino_uuid id, const void* geometry, bool ignore_modes, bool keep_grips) noexcept {
    return values::boundary([=] {
        return values::require_main_thread().and_then([=] {
            return values::build_from(
                [ignore_modes, keep_grips](CRhinoDoc& doc, const CRhinoObject& original, const ON_Geometry& shape) {
                    return values::require(!original.IsReference(), values::Rhino_error::declined)
                        .and_then([&original, keep_grips] { return values::require(!keep_grips || is_grip_replaceable(original), values::Rhino_error::unsupported); })
                        .and_then([&] {
                            auto grips = keep_grips && original.GripsOn() != 0 ? std::optional<CRhinoCopyGripsHelper>{std::in_place} : std::nullopt;
                            std::ranges::for_each(grips, [&original](CRhinoCopyGripsHelper& saved) { saved.SaveGripStatus(&original); });
                            return values::present(doc.ReplaceObject(CRhinoObjRef{&original}, shape, ignore_modes), values::Rhino_error::declined).transform([&grips](const CRhinoObject& replaced) {
                                std::ranges::for_each(grips, [&replaced](CRhinoCopyGripsHelper& saved) { saved.RestoreGripStatus(const_cast<CRhinoObject*>(&replaced)); });
                            });
                        });
                },
                document_at(document),
                object_at({.document = document, .id = id}),
                values::as<ON_Geometry>(geometry));
        });
    });
}

extern "C" rhino_status rhino_object_iterator_read(
    uint32_t document, rhino_iterator_flags flags, const int32_t* _Nullable layers, size_t layer_count, rhino_uuid viewport, rhino_rows serials) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            const auto viewport_id = std::bit_cast<ON_UUID>(viewport);
            const auto resolve_viewport = [&]() -> std::expected<std::optional<std::reference_wrapper<const CRhinoViewport>>, values::Rhino_error> {
                return ON_UuidIsNil(viewport_id)
                           ? std::expected<std::optional<std::reference_wrapper<const CRhinoViewport>>, values::Rhino_error>{std::nullopt}
                           : values::present(CRhinoViewport::FromViewportId(viewport_id), values::Rhino_error::missing).and_then([document](const CRhinoViewport& view) {
                                 return values::require(view.DocumentRuntimeSerialNumber() == document, values::Rhino_error::mismatched)
                                     .transform([&view] { return std::optional<std::reference_wrapper<const CRhinoViewport>>{view}; });
                             });
            };
            return values::require_main_thread()
                .and_then([flags] { return values::flag_set_of(flags); })
                .and_then([](rhino_iterator_flags valid) static {
                    return values::require(!has_flag(valid, rhino_iterator_flags_fast_selection) || has_flag(valid, rhino_iterator_flags_selected), values::Rhino_error::invalid)
                        .transform([valid] { return valid; });
                })
                .and_then([&](rhino_iterator_flags valid) {
                    return values::build_from(
                        [valid, &receiver](const CRhinoDoc& doc, std::span<const std::int32_t> layer_span, std::optional<std::reference_wrapper<const CRhinoViewport>> view_filter) {
                            const auto collected = iterate_serials(doc.RuntimeSerialNumber(), valid, layer_span, view_filter);
                            values::deliver(receiver, collected);
                        },
                        document_at(document),
                        values::elements_of(layers, layer_count).and_then([](std::span<const std::int32_t> span) static {
                            return values::require(std::ranges::all_of(span, [](std::int32_t layer) static { return layer >= 0; }), values::Rhino_error::out_of_range)
                                .transform([span] { return span; });
                        }),
                        resolve_viewport());
                });
        },
        values::receiver_of(serials));
}

extern "C" rhino_status rhino_clipping_dynamic_display_read(rhino_object object, bool* enabled) noexcept {
    return values::boundary(values::borrowed(enabled), [object] {
        return object_at(object)
            .and_then([](const CRhinoObject& found) static { return values::as<CRhinoClippingPlaneObject>(found); })
            .transform([](const CRhinoClippingPlaneObject& plane) static { return plane.IsDynamicDisplayEnabled(); });
    });
}

extern "C" rhino_status rhino_clipping_dynamic_display_set(rhino_object object, bool enabled) noexcept {
    return values::boundary([object, enabled] {
        return object_at(object)
            .and_then([](const CRhinoObject& found) static { return values::as<CRhinoClippingPlaneObject>(found); })
            .and_then([](const CRhinoClippingPlaneObject& plane) static {
                return values::require(!plane.IsReference(), values::Rhino_error::declined).transform([&plane] { return std::cref(plane); });
            })
            .transform([enabled](const CRhinoClippingPlaneObject& plane) { const_cast<CRhinoClippingPlaneObject&>(plane).EnableDynamicDisplay(enabled); });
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
                    return values::present(owner.Control(), values::Rhino_error::declined).and_then([&receiver, &owner](const ON_MorphControl& shape) {
                        const auto id = std::bit_cast<rhino_uuid>(owner.ModelObjectId());
                        const auto document = owner.DocumentRuntimeSerialNumber();
                        return values::elements_of(shape.m_captive_id.Array(), static_cast<std::size_t>(std::max(0, shape.m_captive_id.Count())))
                            .transform([&receiver, id, document](std::span<const ON_UUID> listed) {
                                const auto ids = listed
                                                 | std::views::filter([document](const ON_UUID& captive) { return CRhinoObject::FromId(document, captive) != nullptr; })
                                                 | std::ranges::to<std::vector>();
                                values::deliver(receiver, ids);
                                return id;
                            });
                    });
                });
            });
        },
        values::receiver_of(captives));
}

extern "C" rhino_status rhino_captive_change_apply(const rhino_captive_change* change, rhino_rows changed) noexcept {
    return values::boundary(
        [](const rhino_rows& receiver, const rhino_captive_change& stated) static {
            return values::require_main_thread()
                .and_then([&stated] {
                    return values::build_from(std::bind_back(change_captives, stated.kind), control_of(stated.control), values::elements_of(stated.captives, stated.count).and_then(distinct_ids));
                })
                .transform([&receiver](const std::vector<ON_UUID>& acted) { values::deliver(receiver, acted); });
        },
        values::receiver_of(changed),
        values::borrowed(change));
}

extern "C" rhino_status rhino_grips_commit(uint32_t document, const rhino_uuid* _Nullable objects, size_t count, rhino_grip_commit commit, rhino_rows ids) noexcept {
    return values::boundary(
        [objects, count, document, commit](const rhino_rows& receiver) {
            ON_2dexMap groups;
            return values::require_main_thread()
                .and_then([commit] { return values::enumerator_of(commit); })
                .and_then([&](rhino_grip_commit) { return values::elements_of(objects, count); })
                .and_then([document](std::span<const rhino_uuid> owners) {
                    return document_at(document).and_then([document, owners](const CRhinoDoc&) {
                        return values::require(document == CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), values::Rhino_error::unsupported).and_then([document, owners] {
                            return values::traverse(owners, [document](const rhino_uuid& owner) {
                                return grips_of({.document = document, .id = owner}).and_then([](const CRhinoObjectGrips& grips) static {
                                    return values::present(grips.m_owner_object, values::Rhino_error::declined).transform(&CRhinoObject::RuntimeSerialNumber);
                                });
                            });
                        });
                    });
                })
                .and_then([&](const std::vector<unsigned int>& owners) {
                    return values::traverse(owners, [&](unsigned int serial) {
                        const auto live = values::borrowed(CRhinoObject::FromRuntimeSerialNumber(document, serial));
                        return values::present(live && !live->IsDeleted() && live->m_grips != nullptr ? live->m_grips->m_owner_object : nullptr, values::Rhino_error::declined)
                            .and_then([&](CRhinoObject& held) {
                                return values::present(
                                    RhinoUpdateGripOwner(&held, commit != rhino_grip_commit_in_place, commit == rhino_grip_commit_grouped_copies ? &groups : nullptr), values::Rhino_error::declined);
                            })
                            .transform([](const CRhinoObject& made) static { return std::bit_cast<rhino_uuid>(made.ModelObjectId()); });
                    });
                })
                .transform([&receiver](const std::vector<rhino_uuid>& made) { values::deliver(receiver, made); });
        },
        values::receiver_of(ids));
}

extern "C" rhino_status rhino_grips_drag(const rhino_grip_drag* drag) noexcept {
    return values::boundary(
        [](const rhino_grip_drag& stated) static {
            return values::require_main_thread().and_then([&stated] {
                return values::build_from(
                    [](const CRhinoObjectGrips& grips, CRhinoViewport& viewport, const ON_Line& pointer, const ON_3dVector& delta, std::span<const std::int32_t> indices) static {
                        return values::traverse(indices, [&grips](std::int32_t index) { return grip_at(grips, index); })
                            .transform([&](const std::vector<std::reference_wrapper<CRhinoGripObject>>& dragged) {
                                std::ranges::for_each(dragged, [&](CRhinoGripObject& grip) { grip.DragGrip(viewport, pointer, delta); });
                            });
                    },
                    grips_of(stated.owner),
                    values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(stated.viewport)), values::Rhino_error::missing).and_then([&](CRhinoViewport& view) {
                        return values::require(view.DocumentRuntimeSerialNumber() == stated.owner.document, values::Rhino_error::mismatched).transform([&view] { return std::ref(view); });
                    }),
                    values::line_of(stated.pointer),
                    values::check(std::bit_cast<ON_3dVector>(stated.delta)),
                    values::elements_of(stated.grips, stated.count));
            });
        },
        values::borrowed(drag));
}

extern "C" rhino_status rhino_grips_morph(rhino_object owner, const int32_t* _Nullable grips, size_t count, const void* morph) noexcept {
    return values::boundary([owner, grips, count, morph] {
        return values::require_main_thread().and_then([owner, grips, count, morph] {
            return values::build_from(
                [](const CRhinoObjectGrips& held, std::span<const std::int32_t> indices, const ON_SpaceMorph& source) static {
                    const Adapted_morph adapted{source};
                    return morph_grips(held, indices, adapted);
                },
                grips_of(owner),
                values::elements_of(grips, count),
                values::present(static_cast<const ON_SpaceMorph*>(morph), values::Rhino_error::invalid));
        });
    });
}

extern "C" rhino_status rhino_grips_morph_callback(rhino_object owner, const int32_t* _Nullable grips, size_t count, const rhino_grip_morph* morph) noexcept {
    return values::boundary(
        [owner, grips, count](const rhino_grip_morph& stated) {
            return values::require_main_thread()
                .and_then([&stated] { return values::all(values::require(stated.morph_point != nullptr, values::Rhino_error::invalid), values::valid(stated.tolerance)); })
                .and_then([owner, grips, count, &stated] {
                    return values::build_from(
                        [&stated](const CRhinoObjectGrips& held, std::span<const std::int32_t> indices) {
                            const Callback_morph adapted{stated};
                            return morph_grips(held, indices, adapted);
                        },
                        grips_of(owner),
                        values::elements_of(grips, count));
                });
        },
        values::borrowed(morph));
}

extern "C" rhino_status rhino_grips_delete(rhino_object owner, const int32_t* _Nullable grips, size_t count) noexcept {
    return values::boundary([owner, grips, count] {
        return values::require_main_thread().and_then([&] {
            return values::build_from(
                [](CRhinoDoc& doc, const CRhinoObject& found, std::span<const std::int32_t> indices) static -> std::expected<void, values::Rhino_error> {
                    return values::require(!found.IsReference() && is_editable(found), values::Rhino_error::declined)
                        .and_then([&found] { return values::require(is_grip_replaceable(found), values::Rhino_error::unsupported); })
                        .and_then([&found] { return values::present(found.m_grips, values::Rhino_error::declined); })
                        .and_then([&](CRhinoObjectGrips& held) -> std::expected<void, values::Rhino_error> {
                            const auto enabler = values::borrowed(found.GripsEnabler());
                            const auto unique = indices | std::ranges::to<ankerl::unordered_dense::set<std::int32_t>>();
                            return unique.empty()
                                       ? std::expected<void, values::Rhino_error>{}
                                       : values::each(unique, [&held](std::int32_t index) { return grip_at(held, index).transform([](CRhinoGripObject&) static {}); })
                                             .and_then([&unique] { return values::simple_array_of(unique); })
                                             .and_then([&](ON_SimpleArray<int> deleting) {
                                                 std::unique_ptr<CRhinoObject> replacement{held.DeleteGrips(deleting)};
                                                 return values::present(replacement.get(), values::Rhino_error::declined).and_then([&](CRhinoObject& staged) {
                                                     staged.Attributes().m_uuid = found.ModelObjectId();
                                                     return values::require(doc.ReplaceObject(CRhinoObjRef{&found}, &staged), values::Rhino_error::declined).transform([&] {
                                                         auto& installed = *replacement.release();
                                                         enabler ? enabler->TurnOnGrips(&installed) : installed.EnableGrips(true);
                                                     });
                                                 });
                                             });
                        });
                },
                document_at(owner.document),
                object_at(owner),
                values::elements_of(grips, count));
        });
    });
}

extern "C" rhino_status rhino_cage_grip_read(rhino_object object, int32_t r, int32_t s, int32_t t, int32_t* grip) noexcept {
    return values::boundary(values::borrowed(grip), [=] {
        return values::require_main_thread()
            .and_then([&object] { return grips_of(object); })
            .and_then([=](const CRhinoObjectGrips& grips) { return values::present(grips.NurbsCageGrip(r, s, t), values::Rhino_error::missing); })
            .transform([](const CRhinoGripObject& found) static { return found.m_grip_index; });
    });
}

extern "C" rhino_status rhino_grip_cage_cv_indices_read(rhino_object owner, int32_t grip, rhino_rows indices) noexcept {
    return values::boundary(
        [owner, grip](const rhino_rows& receiver) {
            return values::require_main_thread()
                .and_then([&owner] { return grips_of(owner); })
                .and_then([grip](const CRhinoObjectGrips& held) { return grip_at(held, grip); })
                .transform([&receiver](const CRhinoGripObject& target) {
                    ON_SimpleArray<ON_3dex> found;
                    target.GetCageCVIndices(found);
                    const auto rows = found
                                      | std::views::transform([](const ON_3dex& index) static { return rhino_cage_cv_index{.i = index.i, .j = index.j, .k = index.k}; })
                                      | std::ranges::to<std::vector>();
                    values::deliver(receiver, rows);
                });
        },
        values::receiver_of(indices));
}

extern "C" rhino_status rhino_grip_mesh_vertex_read(rhino_object owner, int32_t grip, uint32_t* vertex) noexcept {
    return values::boundary(values::borrowed(vertex), [owner, grip] {
        return values::require_main_thread()
            .and_then([&owner] { return grips_of(owner); })
            .and_then([grip](const CRhinoObjectGrips& held) { return grip_at(held, grip); })
            .and_then([](const CRhinoGripObject& target) static {
                const unsigned int index = target.MeshVertexIndex();
                return values::require(index != ON_UNSET_UINT_INDEX, values::Rhino_error::declined).transform([index] { return static_cast<std::uint32_t>(index); });
            });
    });
}

}
