#include "objects.h"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/traversal.hpp"
#include "documents.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/identities.hpp"
#include "rhino/threads.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::traverse;

namespace rhino::document {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr int cage_control_variant{3};

// --- [TYPES] ---------------------------------------------------------------------------

struct Staged_captive {
    std::unique_ptr<CRhinoObject> replacement;
    std::unique_ptr<CRhinoObject> rollback;
    unsigned int original;
    unsigned int installed{};
};

struct Selected_object {
    ON_UUID id;
    unsigned int grip_serial;
    int selected;
    bool highlighted;
    ON_SimpleArray<ON_COMPONENT_INDEX> parts;
    ON_SimpleArray<ON_COMPONENT_INDEX> highlights;
};

struct Captive_grips {
    const CRhinoObjectGrips* _Nullable installed{};
    ON_UUID id;
    unsigned int serial;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto object_numbered(std::uint32_t document, std::uint32_t serial) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    return values::require_main_thread().and_then(
        [=] { return values::present(document == CRhinoDoc::NullRuntimeSerialNumber ? nullptr : CRhinoObject::FromRuntimeSerialNumber(document, serial), values::Rhino_error::missing); });
}

auto live_object(unsigned int document, ON_UUID id) -> std::optional<const CRhinoObject&> {
    return borrowed(CRhinoObject::FromId(document, id)).and_then([](const CRhinoObject& object) static { return borrowed(object.IsDeleted() ? nullptr : &object); });
}

// --- [DISPLAY]

namespace {

auto clipping_plane_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoClippingPlaneObject>, values::Rhino_error> {
    return object_at(object).and_then([](const CRhinoObject& found) static { return values::as<CRhinoClippingPlaneObject>(found); });
}

}

extern "C" rhino_status rhino_object_per_viewport_visible(uint32_t document, uint32_t serial, rhino_uuid viewport, bool* visible) noexcept {
    return values::boundary(
        borrowed(visible), [=] { return object_numbered(document, serial).transform([viewport](const CRhinoObject& found) { return found.PerViewportIsVisible(std::bit_cast<ON_UUID>(viewport)); }); });
}

extern "C" rhino_status rhino_clipping_dynamic_display_read(rhino_object object, bool* enabled) noexcept {
    return values::boundary(borrowed(enabled), [object] { return clipping_plane_at(object).transform(&CRhinoClippingPlaneObject::IsDynamicDisplayEnabled); });
}

extern "C" rhino_status rhino_clipping_dynamic_display_set(rhino_object object, bool enabled) noexcept {
    return values::boundary([object, enabled] {
        return clipping_plane_at(object).and_then([enabled](const CRhinoClippingPlaneObject& plane) {
            return values::require(!plane.IsReference(), values::Rhino_error::declined).transform([&] { const_cast<CRhinoClippingPlaneObject&>(plane).EnableDynamicDisplay(enabled); });
        });
    });
}

// --- [TABLE]

namespace {

auto with_grip_status(const CRhinoObject& original, bool keep, std::invocable auto replace) -> std::expected<rhino_uuid, values::Rhino_error> {
    auto grips = keep && original.GripsOn() != 0 ? std::optional<CRhinoCopyGripsHelper>{std::in_place} : std::nullopt;
    std::ranges::for_each(grips, [&original](CRhinoCopyGripsHelper& saved) { saved.SaveGripStatus(&original); });
    return values::present(std::invoke(replace), values::Rhino_error::declined).transform([&](const CRhinoObject& live) {
        const auto id = std::bit_cast<rhino_uuid>(live.ModelObjectId());
        const auto restored = [&live, id](CRhinoCopyGripsHelper& saved) {
            saved.RestoreGripStatus(const_cast<CRhinoObject*>(&live));
            return id;
        };
        return grips && live.GripsOn() == 0 ? restored(*grips) : id;
    });
}

}

extern "C" rhino_status rhino_object_replace(rhino_object object, const ON_Geometry* geometry, bool ignore_modes, bool keep_grips) noexcept {
    return values::boundary(
        [object, ignore_modes, keep_grips](const ON_Geometry& shape) {
            return object_at(object).and_then([&](const CRhinoObject& original) {
                const auto replace = [&] {
                    const auto* const installed = original.Document()->ReplaceObject(CRhinoObjRef{&original}, shape, ignore_modes);
                    const auto live = live_object(object.document, std::bit_cast<ON_UUID>(object.id));
                    return live.and_then([installed](const CRhinoObject& found) { return borrowed(&found == installed ? &found : nullptr); });
                };
                return values::all(
                    values::require(!original.IsReference(), values::Rhino_error::declined), values::require(!keep_grips || is_grip_replaceable(original), values::Rhino_error::unsupported))
                    .and_then([&] { return values::all(with_grip_status(original, keep_grips, replace)); });
            });
        },
        borrowed(geometry));
}

// --- [CAGES]

namespace {

auto install_object(const CRhinoObject& original, std::unique_ptr<CRhinoObject> staged, bool ignore_modes = false) -> std::optional<const CRhinoObject&> {
    const auto document = original.DocumentRuntimeSerialNumber();
    const auto serial = staged->RuntimeSerialNumber();
    staged->Attributes().m_uuid = original.ModelObjectId();
    const bool enable_history_copy = !original.CopyHistoryOnReplace() && original.HistoryRecord() != nullptr;
    const auto restore_history = boost::scope::make_scope_exit(
        [document, serials = std::array{original.RuntimeSerialNumber(), serial}] noexcept {
            values::contain([&] {
                const auto live = serials | std::views::transform([document](unsigned int runtime) { return borrowed(CRhinoObject::FromRuntimeSerialNumber(document, runtime)); });
                std::ranges::for_each(live | std::views::join, [](const CRhinoObject& object) static { object.SetCopyHistoryOnReplace(false); });
            });
        },
        [enable_history_copy] noexcept { return enable_history_copy; });
    original.SetCopyHistoryOnReplace(true);
    const auto installed = [&] -> std::optional<const CRhinoObject&> {
        const auto* const accepted = staged.release();
        const auto* const live = CRhinoObject::FromRuntimeSerialNumber(document, serial);
        return borrowed(live == accepted && !live->IsDeleted() ? live : nullptr);
    };
    return original.Document()->ReplaceObject(CRhinoObjRef{&original}, staged.get(), ignore_modes) ? installed() : std::nullopt;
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
                auto shape = replacement_control(control, previous);
                shape.m_sporh_bQuickPreview = previous.m_sporh_bQuickPreview;
                shape.m_sporh_bPreserveStructure = previous.m_sporh_bPreserveStructure;
                shape.m_sporh_tolerance = previous.m_sporh_tolerance;
                return shape;
            });
        })
        .and_then([&original](const ON_MorphControl& shape) { return staged_control(original, shape); })
        .and_then([&](std::unique_ptr<CRhinoMorphControl> staged) { return with_grip_status(original, true, [&] { return install_object(original, std::move(staged)); }); });
}

auto place_cage(CRhinoDoc& doc, const ON_NurbsCage& lattice, std::optional<const ON_3dmObjectAttributes&> attributes, std::optional<const CRhinoCageObject&> original = std::nullopt)
    -> std::expected<rhino_uuid, values::Rhino_error> {
    const auto effective =
        attributes.or_else([original] { return original.transform([](const CRhinoCageObject& existing) static -> const ON_3dmObjectAttributes& { return existing.Attributes(); }); });
    auto cage = std::make_unique<CRhinoCageObject>(effective ? *effective : doc.DefaultObjectAttributes());
    return values::require(cage->SetCage(lattice), values::Rhino_error::invalid).and_then([&] {
        const auto add = [&] {
            const auto serial = cage->RuntimeSerialNumber();
            const auto document = doc.RuntimeSerialNumber();
            return values::require(doc.AddObject(cage.get()), values::Rhino_error::declined).and_then([&] {
                const auto* const installed = cage.release();
                const auto* const live = CRhinoObject::FromRuntimeSerialNumber(document, serial);
                return values::present(live == installed && !live->IsDeleted() ? live : nullptr, values::Rhino_error::declined).transform([](const CRhinoObject& found) static {
                    return values::identity_of(found).id;
                });
            });
        };
        const auto replace = [&](const CRhinoCageObject& existing) {
            return values::require(is_grip_replaceable(existing), values::Rhino_error::unsupported).and_then([&] {
                return with_grip_status(existing, true, [&] { return install_object(existing, std::move(cage)); });
            });
        };
        return original ? replace(*original) : add();
    });
}

auto lattice_of(const ON_Geometry& shape) -> std::expected<std::reference_wrapper<const ON_NurbsCage>, values::Rhino_error> {
    const auto lattice = borrowed(ON_NurbsCage::Cast(&shape)).or_else([&] -> std::optional<const ON_NurbsCage&> {
        return borrowed(ON_MorphControl::Cast(&shape)).and_then([](const ON_MorphControl& control) static {
            return control.m_varient == cage_control_variant ? std::optional<const ON_NurbsCage&>{control.m_nurbs_cage} : std::nullopt;
        });
    });
    return values::present(lattice, values::Rhino_error::mismatched);
}

auto set_cage(const rhino_object& object, const ON_Geometry& shape, std::optional<const ON_3dmObjectAttributes&> attributes) -> std::expected<rhino_uuid, values::Rhino_error> {
    return document_at(object.document).and_then([&](CRhinoDoc& doc) {
        const auto place = [&](std::optional<const ON_3dmObjectAttributes&> stated, std::optional<const CRhinoCageObject&> cage) {
            return lattice_of(shape).and_then([&](const ON_NurbsCage& lattice) { return place_cage(doc, lattice, stated, cage); });
        };
        return ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id)) ? place(attributes, std::nullopt) : values::object_of(object).and_then([&](const CRhinoObject& found) {
            const auto* const control = CRhinoMorphControl::Cast(&found);
            return control != nullptr ? values::as<ON_MorphControl>(shape).and_then(std::bind_front(replace_volume, std::cref(*control)))
                                      : values::as<CRhinoCageObject>(found).and_then([&](const CRhinoCageObject& cage) { return place(std::nullopt, cage); });
        });
    });
}

}

extern "C" rhino_status rhino_cage_object_set(rhino_object object, const ON_Geometry* cage, const ON_3dmObjectAttributes* _Nullable attributes, rhino_uuid* id) noexcept {
    return values::boundary(borrowed(id), [&object, stated = borrowed(attributes)](const ON_Geometry& shape) { return set_cage(object, shape, stated); }, borrowed(cage));
}

// --- [CAPTIVES]

namespace {

auto captive_ids_of(const CRhinoMorphControl& control [[clang::lifetimebound]]) -> std::optional<const ON_UuidList&> {
    return borrowed(control.Control()).transform([](const ON_MorphControl& shape) static -> const ON_UuidList& { return shape.m_captive_id; });
}

auto in_controllers(unsigned int document, auto collect) {
    CRhinoObjectIterator objects{document, CRhinoObjectIterator::undeleted_and_idef_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.SetObjectFilter(ON::morph_control_object);
    return std::invoke(collect, values::objects_in(objects) | std::views::transform([](const CRhinoObject& row) static { return borrowed(CRhinoMorphControl::Cast(&row)); }) | std::views::join);
}

auto controller_of(const CRhinoObject& object) -> std::expected<std::reference_wrapper<const CRhinoMorphControl>, values::Rhino_error> {
    const auto find = [id = object.ModelObjectId(), document = object.DocumentRuntimeSerialNumber()] {
        return in_controllers(document, [id](auto controls) {
            const auto holds = [id](const CRhinoMorphControl& candidate) { return captive_ids_of(candidate).transform([id](const ON_UuidList& ids) { return ids.FindUuid(id); }).value_or(false); };
            auto matches = std::move(controls) | std::views::filter(holds);
            auto next = matches.begin();
            return values::present(next == matches.end() ? nullptr : &*next, values::Rhino_error::declined).and_then([&](const CRhinoMorphControl& owner) {
                return values::require(++next == matches.end(), values::Rhino_error::mismatched).transform([&] { return std::cref(owner); });
            });
        });
    };
    return values::as<CRhinoMorphControl>(object).or_else([&](values::Rhino_error) { return find(); });
}

auto captured_elsewhere(const CRhinoMorphControl& control) {
    return in_controllers(control.DocumentRuntimeSerialNumber(), [&control](auto controls) {
        return std::move(controls)
               | std::views::filter([&control](const CRhinoMorphControl& candidate) { return &candidate != &control; })
               | std::views::transform(captive_ids_of)
               | std::views::join
               | std::views::transform([](const ON_UuidList& held) static { return std::views::counted(held.Array(), held.Count()); })
               | std::views::join
               | std::ranges::to<std::vector>()
               | std::ranges::to<ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>>();
    });
}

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

auto replace_object(unsigned int document, unsigned int expected, std::unique_ptr<CRhinoObject> staged, bool ignore_modes = false) -> std::optional<const CRhinoObject&> {
    return live_object(document, staged->ModelObjectId()).and_then([&](const CRhinoObject& current) {
        return current.RuntimeSerialNumber() == expected ? install_object(current, std::move(staged), ignore_modes) : std::nullopt;
    });
}

auto install_captives(const CRhinoMorphControl& original, std::unique_ptr<CRhinoMorphControl> control, std::span<Staged_captive> captives, std::int32_t& refused)
    -> std::expected<void, values::Rhino_error> {
    const auto document = original.DocumentRuntimeSerialNumber();
    const auto serial = original.RuntimeSerialNumber();
    auto undo = boost::scope::make_scope_exit([&] noexcept {
        auto installed = captives | std::views::reverse | std::views::filter([](const Staged_captive& entry) static { return entry.installed != 0U; });
        std::ranges::for_each(installed, [&](Staged_captive& entry) { values::contain([&] { return replace_object(document, entry.installed, std::move(entry.rollback), true); }); });
    });
    const auto install = [document](Staged_captive& entry) {
        const auto replacement = entry.replacement->RuntimeSerialNumber();
        return values::present(replace_object(document, entry.original, std::move(entry.replacement)), values::Rhino_error::declined).transform([&](const CRhinoObject&) {
            entry.installed = replacement;
        });
    };
    return values::all(with_grip_status(original, true, [&] {
        const auto installed = each(captives, install, values::naming(refused)) ? replace_object(document, serial, std::move(control)) : std::nullopt;
        undo.set_active(!installed);
        return installed;
    }));
}

auto capture(const CRhinoMorphControl& original, const ON_MorphControl& resting, std::span<const ON_UUID> joining, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    const auto stage = [&original, elsewhere = captured_elsewhere(original)](const ON_UUID& id) {
        return values::require(id != original.ModelObjectId(), values::Rhino_error::invalid)
            .and_then([&] { return values::require(!elsewhere.contains(id), values::Rhino_error::declined); })
            .and_then([&] { return values::present(live_object(original.DocumentRuntimeSerialNumber(), id), values::Rhino_error::missing); })
            .and_then(stage_captive);
    };
    return values::require(is_editable(original) && is_grip_replaceable(original), values::Rhino_error::declined)
        .and_then([&] { return staged_control(original, resting); })
        .and_then([&](std::unique_ptr<CRhinoMorphControl> control) {
            const auto join = [&control](const Staged_captive& entry) { return values::require(RhinoCaptureObject(control.get(), entry.replacement.get()), values::Rhino_error::declined); };
            return traverse(joining, std::cref(stage), values::naming(refused)).and_then([&](std::vector<Staged_captive> staged) {
                return each(staged, join, values::naming(refused)).and_then([&] { return install_captives(original, std::move(control), staged, refused); });
            });
        });
}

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
    Selected_object row{
        .id = object.ModelObjectId(),
        .grip_serial = object.ObjectType() == ON::grip_object ? object.RuntimeSerialNumber() : 0U,
        .selected = object.IsSelected(),
        .highlighted = object.IsHighlighted() != 0,
        .parts = {},
        .highlights = {}
    };
    object.GetSelectedSubObjects(row.parts);
    object.GetHighlightedSubObjects(row.highlights);
    return row;
}

auto restore_selection(unsigned int document, std::span<const Selected_object> selection) -> void {
    std::ranges::for_each(borrowed(CRhinoDoc::FromRuntimeSerialNumber(document)), [](CRhinoDoc& doc) static { doc.UnselectAll(); });
    std::ranges::for_each(selection, [&](const Selected_object& row) {
        const auto current = [&] { return row.grip_serial == 0U ? live_object(document, row.id) : borrowed(CRhinoObject::FromRuntimeSerialNumber(document, row.grip_serial)); };
        std::ranges::for_each(current(), [&](const CRhinoObject& live) { live.Select(row.selected > 0, false, row.selected == 2, true, true, true); });
        std::ranges::for_each(current(), [&](const CRhinoObject& live) { live.Highlight(row.highlighted); });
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

auto live_captives(const CRhinoMorphControl& control, std::span<const ON_UUID> ids, std::int32_t& refused, auto project) {
    return values::present(captive_ids_of(control), values::Rhino_error::invalid).and_then([&](const ON_UuidList& held) {
        const auto find = [&, elsewhere = captured_elsewhere(control)](const ON_UUID& id) {
            return values::require(!elsewhere.contains(id), values::Rhino_error::mismatched)
                .and_then([&] { return values::present(live_object(control.DocumentRuntimeSerialNumber(), id), values::Rhino_error::missing); })
                .and_then([&](const CRhinoObject& captive) {
                    return values::require(&captive != &control && held.FindUuid(id), values::Rhino_error::declined).and_then([&] { return std::invoke(project, captive); });
                });
        };
        return traverse(ids, std::cref(find), values::naming(refused));
    });
}

auto show_captive_grips(const CRhinoMorphControl& control, std::span<const ON_UUID> ids, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    const auto owner = values::identity_of(control);
    const auto serial = control.RuntimeSerialNumber();
    return live_captives(control, ids, refused, [](const CRhinoObject& captive) static {
        return values::require(captive.GripsOn() == 0, values::Rhino_error::declined).transform([&] { return Captive_grips{.id = captive.ModelObjectId(), .serial = captive.RuntimeSerialNumber()}; });
    }).and_then([&](std::vector<Captive_grips> targets) {
        Captive_grips added_owner_grips{.id = std::bit_cast<ON_UUID>(owner.id), .serial = serial};
        const auto current = [document = owner.document](unsigned int runtime) {
            const auto* const object = CRhinoObject::FromRuntimeSerialNumber(document, runtime);
            return borrowed(object != nullptr && !object->IsDeleted() ? object : nullptr);
        };
        const auto remove_grips = [&current](const Captive_grips& added) {
            auto live = current(added.serial) | std::views::filter([&added](const CRhinoObject& object) { return added.installed != nullptr && object.m_grips == added.installed; });
            std::ranges::for_each(live, [](const CRhinoObject& object) static { const_cast<CRhinoObject&>(object).EnableGrips(false); });
        };
        auto undo = boost::scope::make_scope_exit([&] noexcept {
            std::ranges::for_each(targets | std::views::reverse, [&](const Captive_grips& target) { values::contain([&] { remove_grips(target); }); });
            values::contain([&] { remove_grips(added_owner_grips); });
        });
        const auto show = [&](Captive_grips& target) {
            return values::build_from(
                [&](const CRhinoMorphControl& live, const CRhinoObject& captive) {
                    return values::require(live.RuntimeSerialNumber() == serial && captive.RuntimeSerialNumber() == target.serial && captive.GripsOn() == 0
                                               && captive_ids_of(live).transform([&](const ON_UuidList& held) { return held.FindUuid(target.id); }).value_or(false),
                        values::Rhino_error::declined)
                        .and_then([&] {
                            const auto ungripped = std::array{std::ref(target), std::ref(added_owner_grips)}
                                                   | std::views::filter([&current](const Captive_grips& row) { return current(row.serial).transform(&CRhinoObject::GripsOn) == 0; })
                                                   | std::ranges::to<std::vector>();
                            const auto record = boost::scope::make_scope_exit([&] noexcept {
                                values::contain([&] {
                                    std::ranges::for_each(ungripped,
                                        [&current](Captive_grips& added) { std::ranges::for_each(current(added.serial), [&added](const CRhinoObject& held) { added.installed = held.m_grips; }); });
                                });
                            });
                            const auto* const installed = RhinoTurnOnCaptiveGrips(&live, &captive);
                            const auto target_now = current(target.serial);
                            return values::require(installed != nullptr && target_now && target_now->m_grips == installed, values::Rhino_error::declined);
                        });
                },
                control_of(owner),
                values::present(live_object(owner.document, target.id), values::Rhino_error::missing));
        };
        return each(targets, show, values::naming(refused)).transform([&] { undo.set_active(false); });
    });
}

auto release_selected(CRhinoDoc& doc, const CRhinoMorphControl& control, std::span<const ON_UUID> ids, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    const auto owner = values::identity_of(control);
    const auto document = owner.document;
    const auto serial = control.RuntimeSerialNumber();
    const auto release = [&](const ON_SimpleArray<const CRhinoObject*>& targets) {
        auto selection = selected_in(document, [](auto selected) static { return selected | std::views::transform(selection_of) | std::ranges::to<std::vector>(); });
        selection.append_range(targets | std::views::transform(borrowed<const CRhinoObject>) | std::views::join | std::views::filter([](const CRhinoObject& target) static {
            return target.IsSelected(true) == 0 && target.IsHighlighted(true) != 0;
        }) | std::views::transform(selection_of));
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
                const auto released = [&](const ON_UUID& id) {
                    return values::require(CRhinoObject::FromId(document, id) != nullptr, values::Rhino_error::missing).and_then([&] {
                        return values::require(!shape.m_captive_id.FindUuid(id), values::Rhino_error::declined);
                    });
                };
                return each(ids, released, values::naming(refused));
            });
    };
    return live_captives(control, ids, refused, [](const CRhinoObject& captive) static {
        return values::require(CRhinoMorphControl::Cast(&captive) == nullptr && is_editable(captive) && captive.IsSelectable(true, true), values::Rhino_error::declined).transform([&] {
            return std::cref(captive);
        });
    }).and_then([](const auto& targets) static {
          return values::simple_array_of(targets, [](const CRhinoObject& target) static { return &target; });
      }).and_then(release);
}

auto distinct_ids(std::span<const rhino_uuid> captives) -> std::expected<std::vector<ON_UUID>, values::Rhino_error> {
    auto ids = captives | std::views::transform([](const rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
    const bool unrepeated = (ids | std::ranges::to<ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>>()).size() == ids.size();
    return values::require(unrepeated, values::Rhino_error::invalid).transform([&ids] { return std::move(ids); });
}

auto change_captives(const CRhinoMorphControl& control, std::vector<ON_UUID> ids, rhino_captive_change kind, std::int32_t& refused) -> std::expected<std::vector<ON_UUID>, values::Rhino_error> {
    return values::visit_enumerator(kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_captive_change_capture>) {
                return values::present(control.Control(), values::Rhino_error::invalid).and_then([&](const ON_MorphControl& current) {
                    const auto asked = ids;
                    std::erase_if(ids, [&current](const ON_UUID& id) { return current.m_captive_id.FindUuid(id); });
                    const auto captured = ids.empty() ? std::expected<void, values::Rhino_error>{} : capture(control, current, ids, refused);
                    refused = refused < 0 ? refused : static_cast<std::int32_t>(std::ranges::distance(asked.begin(), std::ranges::find(asked, ids[static_cast<std::size_t>(refused)])));
                    return captured;
                });
            },
            [&](magic_enum::enum_constant<rhino_captive_change_release>) {
                return release_document(control.DocumentRuntimeSerialNumber()).and_then([&](CRhinoDoc& doc) {
                    return ids.empty() ? std::expected<void, values::Rhino_error>{} : release_selected(doc, control, ids, refused);
                });
            },
            [&](magic_enum::enum_constant<rhino_captive_change_show_grips>) { return show_captive_grips(control, ids, refused); }
        })
        .transform([&ids] { return std::move(ids); });
}

}

extern "C" rhino_status rhino_captives_read(rhino_object object, rhino_uuid* control, rhino_rows captives) noexcept {
    return values::boundary(
        borrowed(control),
        [&object](const rhino_rows& receiver) {
            return object_at(object).and_then(controller_of).and_then([&receiver](const CRhinoMorphControl& owner) {
                return values::present(captive_ids_of(owner), values::Rhino_error::declined).transform([&](const ON_UuidList& held) {
                    const auto address = values::identity_of(owner);
                    values::deliver(receiver, std::views::counted(held.Array(), held.Count()) | std::views::transform([document = address.document](ON_UUID id) {
                        return rhino_captive{.id = std::bit_cast<rhino_uuid>(id), .live = live_object(document, id).has_value(), .reserved = {}};
                    }) | std::ranges::to<std::vector>());
                    return address.id;
                });
            });
        },
        values::receiver_of(captives));
}

extern "C" rhino_status rhino_captives_change(rhino_object control, rhino_captive_change change, const rhino_uuid* _Nullable captives, size_t count, rhino_rows changed, int32_t* refused) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver, std::int32_t& named) {
            return values::build_from(std::bind_back(change_captives, change, std::ref(named)), control_of(control), values::elements_of(captives, count).and_then(distinct_ids))
                .transform([&receiver](const std::vector<ON_UUID>& acted) { values::deliver(receiver, acted); });
        },
        values::receiver_of(changed),
        values::cleared(refused, -1));
}

}
