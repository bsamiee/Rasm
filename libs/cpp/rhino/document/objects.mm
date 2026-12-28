#include "objects.h"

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
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "data/outcomes/requirements.hpp"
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
#include "rhino/modeling/morphs.h"
#include "rhino/threads.hpp"
#include "rhino/viewport/displays.hpp"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::document {

namespace {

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

// --- [STAGING]

namespace {

constexpr auto set_dimension = [](auto& object, const auto& source, std::optional<const CRhinoObject&>) static {
    object.SetDimension(&source);
    return object.GetDimension() != nullptr;
};

template <typename Object, std::derived_from<ON_Geometry> Geometry, auto Set>
    requires std::predicate<decltype(Set), Object&, const Geometry&, std::optional<const CRhinoObject&>>
auto replacement_of(const ON_Geometry& geometry, std::optional<const CRhinoObject&> original, std::optional<const ON_3dmObjectAttributes&> attributes)
    -> std::optional<std::expected<std::unique_ptr<CRhinoObject>, values::Rhino_error>> {
    return borrowed(Geometry::Cast(&geometry)).transform([&](const Geometry& source) {
        auto object = attributes ? std::make_unique<Object>(*attributes) : std::make_unique<Object>();
        return require(std::invoke(Set, *object, source, original), values::Rhino_error::invalid).transform([&object] { return std::unique_ptr<CRhinoObject>{std::move(object)}; });
    });
}

constexpr std::array replacements{
    &replacement_of<CRhinoClippingPlaneObject,
        ON_ClippingPlaneSurface,
        [](CRhinoClippingPlaneObject& object, const ON_ClippingPlaneSurface& source, std::optional<const CRhinoObject&>) static { return object.SetClippingPlaneSurface(source); }>,
    &replacement_of<CRhinoDetailViewObject,
        ON_DetailView,
        [](CRhinoDetailViewObject& object, const ON_DetailView& source, std::optional<const CRhinoObject&>) static { return object.SetDetailView(source); }>,
    &replacement_of<CRhinoMorphControl,
        ON_MorphControl,
        [](CRhinoMorphControl& object, const ON_MorphControl& source, std::optional<const CRhinoObject&> original) static {
            const auto held = original.and_then([](const CRhinoObject& prior) static { return borrowed(CRhinoMorphControl::Cast(&prior)); }).and_then([](const CRhinoMorphControl& control) static {
                return borrowed(control.Control());
            });
            ON_MorphControl next{source};
            next.m_captive_id = held ? held->m_captive_id : ON_UuidList{};
            return object.SetControl(next);
        }>,
    &replacement_of<CRhinoCageObject, ON_NurbsCage, [](CRhinoCageObject& object, const ON_NurbsCage& source, std::optional<const CRhinoObject&>) static { return object.SetCage(source); }>,
    &replacement_of<CRhinoCentermark, ON_Centermark, set_dimension>,
    &replacement_of<CRhinoDimOrdinate, ON_DimOrdinate, set_dimension>
};

}

auto object_from(const ON_Geometry& geometry, std::optional<const CRhinoObject&> original, std::optional<const ON_3dmObjectAttributes&> attributes)
    -> std::expected<std::unique_ptr<CRhinoObject>, values::Rhino_error> {
    const auto effective = attributes.or_else([original] { return original.transform([](const CRhinoObject& source) static -> const ON_3dmObjectAttributes& { return source.Attributes(); }); });
    auto staged = replacements | std::views::transform([&](auto replace) { return replace(geometry, original, effective); }) | std::views::join;
    const auto first = staged.begin();
    return first == staged.end() ? std::unexpected{ON_Light::Cast(&geometry) != nullptr ? values::Rhino_error::unsupported : values::Rhino_error::mismatched} : std::move(*first);
}

namespace {

auto live_object(unsigned int document, ON_UUID id) -> std::optional<const CRhinoObject&> {
    return borrowed(CRhinoObject::FromId(document, id)).and_then([](const CRhinoObject& object) static { return borrowed(object.IsDeleted() ? nullptr : &object); });
}

auto is_editable(const CRhinoObject& object) -> bool { return !object.IsReference() && object.IsNormal(); }

auto is_grip_replaceable(const CRhinoObject& object) -> bool { return object.GripsOn() == 0 || object.DocumentRuntimeSerialNumber() == CRhinoDoc::ModelessUserInterfaceDocSerialNumber(); }

auto taken_over(unsigned int document, unsigned int serial, std::unique_ptr<CRhinoObject> accepted) -> std::optional<const CRhinoObject&> {
    const auto* const owned = accepted.release();
    const auto* const live = CRhinoObject::FromRuntimeSerialNumber(document, serial);
    return borrowed(live == owned && !live->IsDeleted() ? live : nullptr);
}

auto with_grip_status(const CRhinoObject& original, bool keep, std::invocable auto replace) -> std::expected<rhino_uuid, values::Rhino_error> {
    auto grips = keep && original.GripsOn() != 0 ? std::optional<CRhinoCopyGripsHelper>{std::in_place} : std::nullopt;
    std::ranges::for_each(grips, [&original](CRhinoCopyGripsHelper& saved) { saved.SaveGripStatus(&original); });
    return present(std::invoke(replace), values::Rhino_error::declined).transform([&](const CRhinoObject& live) {
        const auto id = std::bit_cast<rhino_uuid>(live.ModelObjectId());
        const auto restored = [&live, id](CRhinoCopyGripsHelper& saved) {
            saved.RestoreGripStatus(const_cast<CRhinoObject*>(&live));
            return id;
        };
        return grips && live.GripsOn() == 0 ? restored(*grips) : id;
    });
}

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
    return original.Document()->ReplaceObject(CRhinoObjRef{&original}, staged.get(), ignore_modes) ? taken_over(document, serial, std::move(staged)) : std::nullopt;
}

}

// --- [TABLE]

namespace {

auto lattice_of(const ON_Geometry& shape) -> std::optional<const ON_NurbsCage&> {
    return borrowed(ON_NurbsCage::Cast(&shape)).or_else([&] {
        return borrowed(ON_MorphControl::Cast(&shape)).and_then([](const ON_MorphControl& control) static {
            return borrowed(std::cmp_equal(control.m_varient, std::to_underlying(rhino_control_kind_cage)) ? &control.m_nurbs_cage : nullptr);
        });
    });
}

auto staged_replacement(const CRhinoObject& original, const ON_Geometry& shape) -> std::optional<std::expected<std::unique_ptr<CRhinoObject>, values::Rhino_error>> {
    const auto volume = [&](const CRhinoMorphControl& control) {
        return build_from(
            [&original](const ON_MorphControl& stated, const ON_MorphControl& previous) {
                ON_MorphControl next{stated};
                next.m_sporh_bQuickPreview = previous.m_sporh_bQuickPreview;
                next.m_sporh_bPreserveStructure = previous.m_sporh_bPreserveStructure;
                next.m_sporh_tolerance = previous.m_sporh_tolerance;
                return require(stated.m_varient == previous.m_varient, values::Rhino_error::mismatched).and_then([&] { return object_from(next, original, std::nullopt); });
            },
            values::as<ON_MorphControl>(shape),
            present(control.Control(), values::Rhino_error::invalid));
    };
    const auto cage = [&](const CRhinoCageObject&) {
        return present(lattice_of(shape), values::Rhino_error::mismatched).and_then([&original](const ON_NurbsCage& lattice) { return object_from(lattice, original, std::nullopt); });
    };
    return borrowed(CRhinoMorphControl::Cast(&original)).transform(volume).or_else([&] { return borrowed(CRhinoCageObject::Cast(&original)).transform(cage); });
}

auto replace_geometry(const CRhinoObject& original, const ON_Geometry& shape, bool ignore_modes, bool keep_grips) -> std::expected<rhino_uuid, values::Rhino_error> {
    const auto replace = [&, document = original.DocumentRuntimeSerialNumber(), id = original.ModelObjectId()] {
        const auto* const installed = original.Document()->ReplaceObject(CRhinoObjRef{&original}, shape, ignore_modes);
        const auto live = live_object(document, id);
        return live.and_then([installed](const CRhinoObject& found) { return borrowed(&found == installed ? &found : nullptr); });
    };
    return all(require(!original.IsReference(), values::Rhino_error::declined), require(!keep_grips || is_grip_replaceable(original), values::Rhino_error::unsupported)).and_then([&] {
        auto staged = staged_replacement(original, shape);
        return !staged ? with_grip_status(original, keep_grips, replace) : std::move(*staged).and_then([&](std::unique_ptr<CRhinoObject> next) {
            return with_grip_status(original, keep_grips, [&] { return install_object(original, std::move(next), ignore_modes); });
        });
    });
}

auto add_geometry(CRhinoDoc& doc, const ON_Geometry& shape, std::optional<const ON_3dmObjectAttributes&> attributes) -> std::expected<rhino_uuid, values::Rhino_error> {
    const ON_3dmObjectAttributes stated{attributes ? *attributes : doc.DefaultObjectAttributes()};
    const auto lattice = lattice_of(shape);
    return object_from(lattice ? *lattice : shape, std::nullopt, stated).and_then([&doc, document = doc.RuntimeSerialNumber()](std::unique_ptr<CRhinoObject> staged) {
        const auto serial = staged->RuntimeSerialNumber();
        const auto added = doc.AddObject(staged.get()) ? taken_over(document, serial, std::move(staged)) : std::nullopt;
        return present(added, values::Rhino_error::declined).transform([](const CRhinoObject& live) static { return values::identity_of(live).id; });
    });
}

}

extern "C" rhino_status rhino_object_geometry_set(
    rhino_object object, const ON_Geometry* geometry, const ON_3dmObjectAttributes* _Nullable attributes, bool ignore_modes, bool keep_grips, rhino_uuid* id) noexcept {
    return values::boundary(
        borrowed(id),
        [=, &object, stated = borrowed(attributes)](const ON_Geometry& shape) {
            const auto replace = [&] {
                return require(!stated, values::Rhino_error::invalid).and_then([&object] { return values::object_of(object); }).and_then([&](const CRhinoObject& original) {
                    return replace_geometry(original, shape, ignore_modes, keep_grips);
                });
            };
            return ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id)) ? values::document_of(object.document).and_then([&](CRhinoDoc& doc) { return add_geometry(doc, shape, stated); }) : replace();
        },
        borrowed(geometry));
}

// --- [DISPLAY]

extern "C" rhino_status rhino_clipping_dynamic_display_set(rhino_object object, const bool* _Nullable enabled, bool* held) noexcept {
    return values::boundary(borrowed(held), [&object, stated = borrowed(enabled)] {
        return values::object_of(object)
            .and_then([](const CRhinoObject& found) static { return values::as<CRhinoClippingPlaneObject>(found); })
            .and_then([stated](const CRhinoClippingPlaneObject& plane) {
                return require(!stated || !plane.IsReference(), values::Rhino_error::declined).transform([&] {
                    std::ranges::for_each(stated, [&plane](bool next) { const_cast<CRhinoClippingPlaneObject&>(plane).EnableDynamicDisplay(next); });
                    return plane.IsDynamicDisplayEnabled();
                });
            });
    });
}

// --- [CAPTIVES]

namespace {

auto control_of(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoMorphControl>, values::Rhino_error> {
    return values::object_of(object).and_then([](const CRhinoObject& found) static { return values::as<CRhinoMorphControl>(found); });
}

auto captive_ids_of(const CRhinoMorphControl& control [[clang::lifetimebound]]) -> std::optional<const ON_UuidList&> {
    return borrowed(control.Control()).transform([](const ON_MorphControl& shape) static -> const ON_UuidList& { return shape.m_captive_id; });
}

auto in_controllers(unsigned int document, auto collect) {
    CRhinoObjectIterator objects{document, CRhinoObjectIterator::undeleted_and_idef_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.SetObjectFilter(ON::morph_control_object);
    return std::invoke(collect, values::objects_in(objects) | std::views::transform([](const CRhinoObject& row) static { return borrowed(CRhinoMorphControl::Cast(&row)); }) | std::views::join);
}

template <std::ranges::input_range Matches, typename Match = std::remove_reference_t<std::ranges::range_reference_t<Matches>>>
auto only_in(Matches matches) -> std::expected<std::reference_wrapper<Match>, values::Rhino_error> {
    auto next = std::ranges::begin(matches);
    return present(next == std::ranges::end(matches) ? nullptr : &*next, values::Rhino_error::declined).and_then([&](Match& found) {
        return require(++next == std::ranges::end(matches), values::Rhino_error::mismatched).transform([&found] { return std::ref(found); });
    });
}

auto controller_of(const CRhinoObject& object) -> std::expected<std::reference_wrapper<const CRhinoMorphControl>, values::Rhino_error> {
    const auto find = [id = object.ModelObjectId(), document = object.DocumentRuntimeSerialNumber()] {
        return in_controllers(document, [id](auto controls) {
            const auto holds = [id](const CRhinoMorphControl& candidate) { return captive_ids_of(candidate).transform([id](const ON_UuidList& ids) { return ids.FindUuid(id); }).value_or(false); };
            return only_in(std::move(controls) | std::views::filter(holds));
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
    return require(is_editable(source) && source.GripsOn() == 0, values::Rhino_error::declined).and_then([&] {
        std::unique_ptr<CRhinoObject> replacement{source.DuplicateRhinoObject()};
        std::unique_ptr<CRhinoObject> rollback{source.DuplicateRhinoObject()};
        return require(replacement && rollback, values::Rhino_error::declined).transform([&] {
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

auto install_captives(const CRhinoMorphControl& original, std::unique_ptr<CRhinoObject> control, std::span<Staged_captive> captives, std::int32_t& refused)
    -> std::expected<void, values::Rhino_error> {
    const auto document = original.DocumentRuntimeSerialNumber();
    const auto serial = original.RuntimeSerialNumber();
    auto undo = boost::scope::make_scope_exit([&] noexcept {
        auto installed = captives | std::views::reverse | std::views::filter([](const Staged_captive& entry) static { return entry.installed != 0U; });
        std::ranges::for_each(installed, [&](Staged_captive& entry) { values::contain([&] { return replace_object(document, entry.installed, std::move(entry.rollback), true); }); });
    });
    const auto install = [document](Staged_captive& entry) {
        const auto replacement = entry.replacement->RuntimeSerialNumber();
        return present(replace_object(document, entry.original, std::move(entry.replacement)), values::Rhino_error::declined).transform([&](const CRhinoObject&) { entry.installed = replacement; });
    };
    return all(with_grip_status(original, true, [&] {
        const auto installed = each(captives, install, values::naming(refused)) ? replace_object(document, serial, std::move(control)) : std::nullopt;
        undo.set_active(!installed);
        return installed;
    }));
}

auto capture(const CRhinoMorphControl& original, const ON_MorphControl& resting, std::span<const ON_UUID> joining, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    const auto stage = [&original, elsewhere = captured_elsewhere(original)](const ON_UUID& id) {
        return require(id != original.ModelObjectId(), values::Rhino_error::invalid)
            .and_then([&] { return require(!elsewhere.contains(id), values::Rhino_error::declined); })
            .and_then([&] { return present(live_object(original.DocumentRuntimeSerialNumber(), id), values::Rhino_error::missing); })
            .and_then(stage_captive);
    };
    return require(is_editable(original) && is_grip_replaceable(original), values::Rhino_error::declined)
        .and_then([&] { return object_from(resting, original, std::nullopt); })
        .and_then([&](std::unique_ptr<CRhinoObject> control) {
            const auto join = [holder = CRhinoMorphControl::Cast(control.get())](
                                  const Staged_captive& entry) { return require(RhinoCaptureObject(holder, entry.replacement.get()), values::Rhino_error::declined); };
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
    return values::document_of(document).and_then([document](CRhinoDoc& doc) {
        return require(!doc.IsClosing() && !doc.IsHeadless() && doc.InCommand() == 0 && document == CRhinoDoc::ModelessUserInterfaceDocSerialNumber() && document == CRhinoDoc::TargetDocSerialNumber(),
            values::Rhino_error::unsupported)
            .transform([&doc] { return std::ref(doc); });
    });
}

auto live_captives(const CRhinoMorphControl& control, std::span<const ON_UUID> ids, std::int32_t& refused, auto project) {
    return present(captive_ids_of(control), values::Rhino_error::invalid).and_then([&](const ON_UuidList& held) {
        const auto find = [&, elsewhere = captured_elsewhere(control)](const ON_UUID& id) {
            return require(!elsewhere.contains(id), values::Rhino_error::mismatched)
                .and_then([&] { return present(live_object(control.DocumentRuntimeSerialNumber(), id), values::Rhino_error::missing); })
                .and_then([&](const CRhinoObject& captive) {
                    return require(&captive != &control && held.FindUuid(id), values::Rhino_error::declined).and_then([&] { return std::invoke(project, captive); });
                });
        };
        return traverse(ids, std::cref(find), values::naming(refused));
    });
}

auto show_captive_grips(const CRhinoMorphControl& control, std::span<const ON_UUID> ids, std::int32_t& refused) -> std::expected<void, values::Rhino_error> {
    const auto owner = values::identity_of(control);
    const auto serial = control.RuntimeSerialNumber();
    return live_captives(control, ids, refused, [](const CRhinoObject& captive) static {
        return require(captive.GripsOn() == 0, values::Rhino_error::declined).transform([&] { return Captive_grips{.id = captive.ModelObjectId(), .serial = captive.RuntimeSerialNumber()}; });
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
            return build_from(
                [&](const CRhinoMorphControl& live, const CRhinoObject& captive) {
                    return require(live.RuntimeSerialNumber() == serial && captive.RuntimeSerialNumber() == target.serial && captive.GripsOn() == 0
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
                            return require(installed != nullptr && target_now && target_now->m_grips == installed, values::Rhino_error::declined);
                        });
                },
                control_of(owner),
                present(live_object(owner.document, target.id), values::Rhino_error::missing));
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
        selection.append_range(targets | values::present_objects | std::views::filter([](const CRhinoObject& target) static {
            return target.IsSelected(true) == 0 && target.IsHighlighted(true) != 0;
        }) | std::views::transform(selection_of));
        const auto restore = boost::scope::make_scope_exit([&] noexcept { values::contain([&] { restore_selection(document, selection); }); });
        doc.SetSelectedObjects(targets, true, false, true, false, false);
        const auto selected_count = selected_in(document, std::ranges::distance);
        return control_of(owner)
            .and_then([&](const CRhinoMorphControl& live) {
                const auto* const shape = live.Control();
                return require(live.RuntimeSerialNumber() == serial && is_editable(live) && shape != nullptr && std::cmp_equal(selected_count, ids.size())
                                   && std::ranges::all_of(std::views::zip(ids, targets),
                                       [&](const auto& row) {
                                           const auto& [id, target] = row;
                                           const auto* const selected = CRhinoObject::FromId(document, id);
                                           return selected != nullptr && selected == target && selected->IsSelected() != 0 && shape->m_captive_id.FindUuid(id);
                                       }),
                    values::Rhino_error::declined);
            })
            .and_then([document] { return release_document(document); })
            .and_then([](CRhinoDoc& live) static { return require(live.ExecuteCommand(L"_-ReleaseFromCage") == CRhinoCommand::success, values::Rhino_error::declined); })
            .and_then([&owner] { return control_of(owner); })
            .and_then([](const CRhinoMorphControl& remaining) static { return present(remaining.Control(), values::Rhino_error::invalid); })
            .and_then([&](const ON_MorphControl& shape) {
                const auto released = [&](const ON_UUID& id) {
                    return require(CRhinoObject::FromId(document, id) != nullptr, values::Rhino_error::missing).and_then([&] {
                        return require(!shape.m_captive_id.FindUuid(id), values::Rhino_error::declined);
                    });
                };
                return each(ids, released, values::naming(refused));
            });
    };
    return live_captives(control, ids, refused, [](const CRhinoObject& captive) static {
        return require(CRhinoMorphControl::Cast(&captive) == nullptr && is_editable(captive) && captive.IsSelectable(true, true), values::Rhino_error::declined).transform([&] {
            return std::cref(captive);
        });
    }).and_then([](const auto& targets) static {
          return values::simple_array_of(targets, [](const CRhinoObject& target) static { return &target; });
      }).and_then(release);
}

auto distinct_ids(std::span<const rhino_uuid> captives) -> std::expected<std::vector<ON_UUID>, values::Rhino_error> {
    auto ids = captives | std::views::transform([](const rhino_uuid& id) static { return std::bit_cast<ON_UUID>(id); }) | std::ranges::to<std::vector>();
    const bool unrepeated = (ids | std::ranges::to<ankerl::unordered_dense::set<ON_UUID, ON_UuidHasher>>()).size() == ids.size();
    return require(unrepeated, values::Rhino_error::invalid).transform([&ids] { return std::move(ids); });
}

auto change_captives(const CRhinoMorphControl& control, std::vector<ON_UUID> ids, rhino_captive_change kind, std::int32_t& refused) -> std::expected<std::vector<ON_UUID>, values::Rhino_error> {
    return values::visit_enumerator(kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_captive_change_capture>) {
                return present(control.Control(), values::Rhino_error::invalid).and_then([&](const ON_MorphControl& current) {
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
            return values::object_of(object).and_then(controller_of).and_then([&receiver](const CRhinoMorphControl& owner) {
                return present(captive_ids_of(owner), values::Rhino_error::declined).and_then([&](const ON_UuidList& held) {
                    const auto address = values::identity_of(owner);
                    const auto rows = std::views::counted(held.Array(), held.Count()) | std::views::transform([document = address.document](ON_UUID id) {
                        return rhino_captive{.id = std::bit_cast<rhino_uuid>(id), .live = live_object(document, id).has_value(), .reserved = {}};
                    }) | std::ranges::to<std::vector>();
                    return values::answer(receiver, rows).transform([&address] { return address.id; });
                });
            });
        },
        values::receiver_of(captives));
}

extern "C" rhino_status rhino_captives_change(rhino_object control, rhino_captive_change change, const rhino_uuid* _Nullable captives, size_t count, rhino_rows changed, int32_t* refused) noexcept {
    return values::boundary(
        changed,
        [=](std::int32_t& named) { return build_from(std::bind_back(change_captives, change, std::ref(named)), control_of(control), values::elements_of(captives, count).and_then(distinct_ids)); },
        values::cleared(refused, -1));
}

// --- [GRIPS]

namespace {

auto grips_of(const CRhinoObject& owner) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, values::Rhino_error> {
    return present(owner.IsDeleted() ? nullptr : owner.m_grips, values::Rhino_error::declined).and_then([&owner](CRhinoObjectGrips& grips) {
        return present(grips.m_owner_object == &owner ? &grips : nullptr, values::Rhino_error::mismatched);
    });
}

auto grip_at(const CRhinoObjectGrips& grips, std::int32_t index) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    return present(grips.m_grip_list.At(index), values::Rhino_error::out_of_range).and_then([](auto grip) static { return present(grip.get(), values::Rhino_error::missing); });
}

auto live_grip(std::uint32_t document, std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    const auto* const grip = CRhinoGripObject::Cast(CRhinoObject::FromRuntimeSerialNumber(document, serial));
    const auto* const owner = grip != nullptr && !grip->IsDeleted() ? grip->Owner() : nullptr;
    return present(owner != nullptr && !owner->IsDeleted() && owner->DocumentRuntimeSerialNumber() == document ? owner->m_grips : nullptr, values::Rhino_error::missing)
        .and_then([grip](const CRhinoObjectGrips& grips) {
            return grip_at(grips, grip->m_grip_index).and_then([grip](CRhinoGripObject& current) { return present(&current == grip ? &current : nullptr, values::Rhino_error::missing); });
        });
}

auto installed_grip(std::uint32_t document, std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    return values::require_main_thread().and_then([=] { return live_grip(document, serial); });
}

auto subd_component_of(const CRhinoGripObject& grip) -> unsigned int { return grip.SubDComponentPtr().ComponentId(); }

auto drag_grips(std::uint32_t document, const rhino_uuid& viewport, const rhino_line& pointer, const rhino_vector& delta, std::span<const std::uint32_t> serials, std::int32_t& refused) {
    return build_from(
        [&](const CRhinoViewport& view, const ON_Line& ray, const ON_3dVector& displacement) {
            const auto drag = [&, viewport_serial = view.RuntimeSerialNumber()](std::uint32_t serial) {
                return build_from([&](CRhinoGripObject& grip, CRhinoViewport& live) { grip.DragGrip(live, ray, displacement); },
                    live_grip(document, serial),
                    present(CRhinoViewport::FromRuntimeSerialNumber(viewport_serial), values::Rhino_error::missing));
            };
            return each(
                serials, [document](std::uint32_t serial) { return all(live_grip(document, serial)); }, values::naming(refused))
                .and_then([&] { return each(serials, drag, values::naming(refused)); });
        },
        viewport::viewport_in(document, viewport),
        values::line_of(pointer),
        values::check(std::bit_cast<ON_3dVector>(delta)));
}

}

extern "C" rhino_status rhino_grips_drag(uint32_t document, rhino_uuid viewport, rhino_line pointer, rhino_vector delta, const uint32_t* _Nullable grips, size_t count, int32_t* refused) noexcept {
    return values::boundary(
        [=](std::int32_t& named) {
            return values::elements_of(grips, count).and_then([&](std::span<const std::uint32_t> serials) { return drag_grips(document, viewport, pointer, delta, serials, named); });
        },
        values::cleared(refused, -1));
}

namespace {

auto cv_at(const CRhinoObjectGrips& grips, const rhino_grip_cv& cv) -> std::expected<std::reference_wrapper<const CRhinoGripObject>, values::Rhino_error> {
    const auto grip_of = [](const CRhinoGripObject* _Nullable grip) static { return present(grip, values::Rhino_error::declined); };
    const auto only = [&](auto identify) {
        return only_in(grips.m_grip_list
                       | std::views::transform([](const CRhinoGripObject* grip) static { return borrowed(grip); })
                       | std::views::join
                       | std::views::filter([&identify, id = static_cast<unsigned int>(cv.i)](const CRhinoGripObject& grip) { return std::invoke(identify, grip) == id; }));
    };
    switch (cv.kind) {
    case rhino_grip_cv_kind_curve:
        return grip_of(grips.NurbsCurveGrip(cv.i));
    case rhino_grip_cv_kind_surface:
        return grip_of(grips.NurbsSurfaceGrip(cv.i, cv.j));
    case rhino_grip_cv_kind_cage:
        return grip_of(grips.NurbsCageGrip(cv.i, cv.j, cv.k));
    case rhino_grip_cv_kind_mesh:
        return only(&CRhinoGripObject::MeshVertexIndex);
    case rhino_grip_cv_kind_subd:
        return cv.i == 0 ? grip_of(nullptr) : only(subd_component_of);
    }
    std::unreachable();
}

auto cvs_of(const CRhinoGripObject& grip) -> std::vector<rhino_grip_cv> {
    ON_SimpleArray<int> curve;
    ON_SimpleArray<ON_2dex> surface;
    ON_SimpleArray<ON_3dex> cage;
    grip.GetCurveCVIndices(curve);
    grip.GetSurfaceCVIndices(surface);
    grip.GetCageCVIndices(cage);
    const auto identified = [](rhino_grip_cv_kind kind, unsigned int id, unsigned int absent) static {
        return id == absent ? std::nullopt : std::optional{rhino_grip_cv{.kind = kind, .i = static_cast<std::int32_t>(id), .j = 0, .k = 0}};
    };
    std::vector<rhino_grip_cv> cvs;
    cvs.append_range(curve | std::views::transform([](int i) static { return rhino_grip_cv{.kind = rhino_grip_cv_kind_curve, .i = i, .j = 0, .k = 0}; }));
    cvs.append_range(surface | std::views::transform([](const ON_2dex& at) static { return rhino_grip_cv{.kind = rhino_grip_cv_kind_surface, .i = at.i, .j = at.j, .k = 0}; }));
    cvs.append_range(cage | std::views::transform([](const ON_3dex& at) static { return rhino_grip_cv{.kind = rhino_grip_cv_kind_cage, .i = at.i, .j = at.j, .k = at.k}; }));
    cvs.append_range(identified(rhino_grip_cv_kind_mesh, grip.MeshVertexIndex(), ON_UNSET_UINT_INDEX));
    cvs.append_range(identified(rhino_grip_cv_kind_subd, subd_component_of(grip), 0U));
    return cvs;
}

}

extern "C" rhino_status rhino_grip_find(rhino_object owner, rhino_grip_cv cv, uint32_t* grip) noexcept {
    return values::boundary(borrowed(grip), [&owner, &cv] {
        return all(values::enumerator_of(cv.kind), require(cv.i >= 0 && cv.j >= 0 && cv.k >= 0, values::Rhino_error::out_of_range))
            .and_then([&] { return values::object_of(owner); })
            .and_then(grips_of)
            .and_then([&cv](const CRhinoObjectGrips& grips) { return cv_at(grips, cv); })
            .transform(&CRhinoObject::RuntimeSerialNumber);
    });
}

extern "C" rhino_status rhino_grip_read(uint32_t document, uint32_t grip, bool wrap, rhino_rows cvs, rhino_rows neighbors) noexcept {
    return values::boundary([=] {
        return installed_grip(document, grip).and_then([&](const CRhinoGripObject& live) {
            ON_SimpleArray<CRhinoGripObject*> adjacent;
            live.GetNeighborGrips(adjacent, wrap);
            const auto serials = adjacent
                                 | std::views::filter([](const CRhinoGripObject* item) static { return item != nullptr && !item->IsDeleted(); })
                                 | std::views::transform([](const CRhinoGripObject* item) static { return item->RuntimeSerialNumber(); })
                                 | std::ranges::to<std::vector>();
            return values::answer(cvs, cvs_of(live)).and_then([&] { return values::answer(neighbors, serials); });
        });
    });
}

extern "C" rhino_status rhino_grip_xform_set(uint32_t document, uint32_t grip, const bool* _Nullable enabled, rhino_grip_xform* xform) noexcept {
    return values::boundary(borrowed(xform), [document, grip, stated = borrowed(enabled)] {
        return installed_grip(document, grip).transform([stated](CRhinoGripObject& live) {
            std::ranges::for_each(stated, [&live](bool next) { live.EnableGetGripPointXform(next); });
            ON_Xform value{ON_Xform::IdentityTransformation};
            const bool full = live.GetGripPointXform(value);
            return rhino_grip_xform{.value = std::bit_cast<rhino_xform>(value), .full = full, .reserved = {}};
        });
    });
}

}
