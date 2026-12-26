#include "rhino/document/objects.h"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <compare>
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
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/document/documents.hpp"
#include "rhino/document/editing.hpp"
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
#include "rhino/viewport/views.hpp"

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
    return values::borrowed(CRhinoObject::FromId(document, id)).and_then([](const CRhinoObject& object) static { return values::borrowed(object.IsDeleted() ? nullptr : &object); });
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
    const auto found = std::ranges::find(order, crc);
    return values::require(found != order.end(), values::Rhino_error::missing)
        .and_then([&] { return values::require(std::ranges::find(std::next(found), order.end(), crc) == order.end(), values::Rhino_error::mismatched); })
        .and_then([&] { return values::require(position >= 0 && position < order.Count(), values::Rhino_error::out_of_range); })
        .and_then([&] {
            const auto held = std::ranges::distance(order.begin(), found);
            const auto anchor = position == 0 || position == held ? ON_NIL_DECAL_CRC : order[position > held ? position : position - 1];
            return values::require(anchor == ON_NIL_DECAL_CRC || std::ranges::count(order, anchor) == 1, values::Rhino_error::mismatched).and_then([&] {
                return values::require(position == held || decals.MoveDecalAfter(crc, anchor), values::Rhino_error::declined);
            });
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
                     return rhino_override{.object_id = id, .viewport = entry.viewport, .mode = entry.mode};
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

}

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

// --- [DISPLAY]

namespace {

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

auto clipping_plane_at(const rhino_object& object) -> std::expected<std::reference_wrapper<const CRhinoClippingPlaneObject>, values::Rhino_error> {
    return object_at(object).and_then([](const CRhinoObject& found) static { return values::as<CRhinoClippingPlaneObject>(found); });
}

}

extern "C" rhino_status rhino_page_view_groups_sort(uint32_t document, const int32_t* _Nullable indices, size_t count) noexcept {
    return values::boundary([document, indices, count] { return values::build_from(sort_groups, document_at(document), values::elements_of(indices, count)); });
}

extern "C" rhino_status rhino_object_per_viewport_visible(uint32_t document, uint32_t serial, rhino_uuid viewport, bool* visible) noexcept {
    return values::boundary(values::borrowed(visible),
        [=] { return object_numbered(document, serial).transform([viewport](const CRhinoObject& found) { return found.PerViewportIsVisible(std::bit_cast<ON_UUID>(viewport)); }); });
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

// --- [TABLE]

namespace {

static_assert(std::to_underlying(rhino_iterator_flags_normal) == CRhinoObjectIterator::normal_objects && std::to_underlying(rhino_iterator_flags_locked) == CRhinoObjectIterator::locked_objects
              && std::to_underlying(rhino_iterator_flags_hidden) == CRhinoObjectIterator::hidden_objects && std::to_underlying(rhino_iterator_flags_idef) == CRhinoObjectIterator::idef_objects
              && std::to_underlying(rhino_iterator_flags_deleted) == CRhinoObjectIterator::deleted_objects);

auto scan_objects(const CRhinoDoc& doc,
    const rhino_object_filter& filter,
    std::span<const std::int32_t> layers,
    std::optional<std::reference_wrapper<const CRhinoViewport>> viewport,
    std::optional<bool> activity,
    const auto& project) {
    constexpr std::uint32_t states{std::uint32_t{CRhinoObjectIterator::undeleted_objects} | std::uint32_t{CRhinoObjectIterator::idef_objects} | std::uint32_t{CRhinoObjectIterator::deleted_objects}};
    const auto enabled = [flags = filter.flags](rhino_iterator_flags bit) { return magic_enum::enum_flags_test(flags, bit); };
    const auto state = std::to_underlying(filter.flags) & states;
    const bool active = !enabled(rhino_iterator_flags_exclude_active);
    const bool reference = enabled(rhino_iterator_flags_reference);
    const auto scan = [&] {
        const auto category = !active ? CRhinoObjectIterator::reference_objects : reference ? CRhinoObjectIterator::active_and_reference_objects : CRhinoObjectIterator::active_objects;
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
        std::ranges::for_each(viewport, [&](const CRhinoViewport& view) { activity ? objects.SetActiveInViewportFilter(true, view, *activity) : objects.SetViewportFilter(view); });
        const auto space = filter.space != ON::no_space ? std::optional{ON::ActiveSpace(filter.space)} : std::nullopt;
        std::ranges::for_each(space, [&](ON::active_space selected) { objects.SetSpaceFilter(true, selected, true); });
        const auto listed = layers.size() > 1UZ ? layers : std::span<const std::int32_t>{};
        const ankerl::unordered_dense::set<int> allowed{listed.begin(), listed.end()};
        return std::invoke(
            project, values::objects_in(objects) | std::views::filter([&allowed](const CRhinoObject& object) { return allowed.empty() || allowed.contains(object.Attributes().m_layer_index); }));
    };
    return state != 0U && (active || reference) ? scan() : std::invoke(project, std::views::empty<const CRhinoObject>);
}

auto query_objects(std::uint32_t document, const rhino_object_filter& query, const auto& project) {
    const auto viewport = ON_UuidIsNil(std::bit_cast<ON_UUID>(query.viewport)) ? std::nullopt : std::optional<const rhino_uuid&>{query.viewport};
    const auto enabled = [flags = query.flags](rhino_iterator_flags bit) { return magic_enum::enum_flags_test(flags, bit); };
    const bool active = enabled(rhino_iterator_flags_active_in_viewport);
    const bool inactive = enabled(rhino_iterator_flags_inactive_in_viewport);
    const auto activity = active || inactive ? std::optional{active} : std::nullopt;
    return values::all(values::require(query.flags == rhino_iterator_flags_none || values::flag_set_of(query.flags), values::Rhino_error::invalid),
        values::require(!enabled(rhino_iterator_flags_fast_selection) || enabled(rhino_iterator_flags_selected), values::Rhino_error::invalid),
        values::require(!(active && inactive) && (viewport || !activity), values::Rhino_error::invalid),
        values::require(ON::ActiveSpace(query.space) == query.space, values::Rhino_error::invalid))
        .and_then([&] {
            return values::build_from(
                [&](const CRhinoDoc& doc, std::span<const std::int32_t> layers) {
                    return values::require(std::ranges::all_of(layers, [](std::int32_t layer) static { return layer >= 0; }), values::Rhino_error::out_of_range)
                        .and_then([&] { return values::decode_optional(viewport, std::bind_front(viewport::viewport_in, std::cref(doc))); })
                        .transform([&](const auto& view) { return scan_objects(doc, query, layers, view, activity, project); });
                },
                document_at(document),
                values::elements_of(query.layers, query.layer_count));
        });
}

auto read_object_rows(std::uint32_t document, std::optional<const rhino_object_filter&> filter, const rhino_rows& rows, auto project) noexcept -> rhino_status {
    return values::boundary(
        [&](const rhino_object_filter& query, const rhino_rows& receiver) {
            return query_objects(document, query, [&](auto matches) {
                return std::move(matches) | std::views::transform(project) | std::ranges::to<std::vector>();
            }).transform([&receiver](const auto& found) { values::deliver(receiver, found); });
        },
        filter,
        values::receiver_of(rows));
}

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

extern "C" rhino_status rhino_object_replace_keep_grips(uint32_t document, rhino_uuid id, const void* geometry, bool ignore_modes, bool keep_grips) noexcept {
    return values::boundary([=] {
        return object_at({.document = document, .id = id}).and_then([&](const CRhinoObject& original) {
            const auto replace = [&](const ON_Geometry& shape) {
                return values::all(with_grip_status(original, keep_grips, [&] {
                    const auto* const installed = original.Document()->ReplaceObject(CRhinoObjRef{&original}, shape, ignore_modes);
                    const auto live = live_object(document, std::bit_cast<ON_UUID>(id));
                    return live.and_then([installed](const CRhinoObject& found) { return values::borrowed(&found == installed ? &found : nullptr); });
                }));
            };
            return values::all(values::require(!original.IsReference(), values::Rhino_error::declined), values::require(!keep_grips || is_grip_replaceable(original), values::Rhino_error::unsupported))
                .and_then([&] { return values::as<ON_Geometry>(geometry); })
                .and_then(replace);
        });
    });
}

extern "C" rhino_status rhino_object_iterator_read(uint32_t document, const rhino_object_filter* filter, rhino_rows serials) noexcept {
    return read_object_rows(document, values::borrowed(filter), serials, &CRhinoObject::RuntimeSerialNumber);
}

extern "C" rhino_status rhino_object_ids_read(uint32_t document, const rhino_object_filter* filter, rhino_rows ids) noexcept {
    return read_object_rows(document, values::borrowed(filter), ids, [](const CRhinoObject& found) static { return std::bit_cast<rhino_uuid>(found.ModelObjectId()); });
}

extern "C" rhino_status rhino_object_count_read(uint32_t document, const rhino_object_filter* filter, size_t* count) noexcept {
    return values::boundary(
        values::borrowed(count),
        [document](const rhino_object_filter& query) { return query_objects(document, query, [](auto matches) static { return static_cast<std::size_t>(std::ranges::distance(matches)); }); },
        values::borrowed(filter));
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
                const auto live = serials | std::views::transform([document](unsigned int runtime) { return values::borrowed(CRhinoObject::FromRuntimeSerialNumber(document, runtime)); });
                std::ranges::for_each(live | std::views::join, [](const CRhinoObject& object) static { object.SetCopyHistoryOnReplace(false); });
            });
        },
        [enable_history_copy] noexcept { return enable_history_copy; });
    original.SetCopyHistoryOnReplace(true);
    const auto installed = [&] -> std::optional<const CRhinoObject&> {
        const auto* const accepted = staged.release();
        const auto* const live = CRhinoObject::FromRuntimeSerialNumber(document, serial);
        return values::borrowed(live == accepted && !live->IsDeleted() ? live : nullptr);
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
    const auto lattice = values::borrowed(ON_NurbsCage::Cast(&shape)).or_else([&] -> std::optional<const ON_NurbsCage&> {
        return values::borrowed(ON_MorphControl::Cast(&shape)).and_then([](const ON_MorphControl& control) static {
            return control.m_varient == cage_control_variant ? std::optional<const ON_NurbsCage&>{control.m_nurbs_cage} : std::nullopt;
        });
    });
    return values::present(lattice, values::Rhino_error::mismatched);
}

auto set_cage(const rhino_object& object, const ON_Geometry& shape) -> std::expected<rhino_uuid, values::Rhino_error> {
    return document_at(object.document).and_then([&](CRhinoDoc& doc) {
        const auto place = [&](std::optional<const CRhinoCageObject&> cage) {
            return lattice_of(shape).and_then([&](const ON_NurbsCage& lattice) { return place_cage(doc, lattice, std::nullopt, cage); });
        };
        return ON_UuidIsNil(std::bit_cast<ON_UUID>(object.id)) ? place(std::nullopt) : values::object_of(object).and_then([&](const CRhinoObject& found) {
            const auto* const control = CRhinoMorphControl::Cast(&found);
            return control != nullptr ? values::as<ON_MorphControl>(shape).and_then(std::bind_front(replace_volume, std::cref(*control)))
                                      : values::as<CRhinoCageObject>(found).and_then([&](const CRhinoCageObject& cage) { return place(cage); });
        });
    });
}

}

extern "C" rhino_status rhino_control_set(rhino_object object, const void* control, rhino_uuid* id) noexcept {
    return values::boundary(values::borrowed(id), [object, control] { return values::as<ON_Geometry>(control).and_then(std::bind_front(set_cage, std::cref(object))); });
}

extern "C" rhino_status rhino_cage_add(uint32_t document, const void* cage, const void* _Nullable attributes, rhino_uuid* id) noexcept {
    return values::boundary(values::borrowed(id), [=] {
        return values::build_from(
            [](CRhinoDoc& doc, const ON_NurbsCage& lattice, const std::optional<std::reference_wrapper<const ON_3dmObjectAttributes>>& stated) static {
                return place_cage(doc, lattice, stated.transform(&std::reference_wrapper<const ON_3dmObjectAttributes>::get));
            },
            document_at(document),
            values::as<ON_NurbsCage>(cage),
            values::decode_optional(values::borrowed(static_cast<const ON_Object*>(attributes)), [](const ON_Object& row) static { return values::as<ON_3dmObjectAttributes>(row); }));
    });
}

// --- [CAPTIVES]

namespace {

auto captive_ids_of(const CRhinoMorphControl& control [[clang::lifetimebound]]) -> std::optional<const ON_UuidList&> {
    return values::borrowed(control.Control()).transform([](const ON_MorphControl& shape) static -> const ON_UuidList& { return shape.m_captive_id; });
}

auto in_controllers(unsigned int document, auto collect) {
    CRhinoObjectIterator objects{document, CRhinoObjectIterator::undeleted_and_idef_objects, CRhinoObjectIterator::active_and_reference_objects};
    objects.SetObjectFilter(ON::morph_control_object);
    return std::invoke(
        collect, values::objects_in(objects) | std::views::transform([](const CRhinoObject& row) static { return values::borrowed(CRhinoMorphControl::Cast(&row)); }) | std::views::join);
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

auto has_other_controller(const CRhinoMorphControl& original, std::span<const ON_UUID> targets) -> bool {
    return !targets.empty() && in_controllers(original.DocumentRuntimeSerialNumber(), [&](auto controls) {
        return std::ranges::any_of(controls, [&](const CRhinoMorphControl& candidate) {
            return &candidate != &original
                   && captive_ids_of(candidate)
                          .transform([&](const ON_UuidList& ids) { return std::ranges::any_of(targets, std::bind_front(&ON_UuidList::FindUuid, std::cref(ids))); })
                          .value_or(false);
        });
    });
}

auto read_captive_links(rhino_object object, std::optional<rhino_uuid&> control, rhino_rows rows, auto project) noexcept -> rhino_status {
    return values::boundary(
        control,
        [&](const rhino_rows& receiver) {
            return object_at(object).and_then(controller_of).and_then([&](const CRhinoMorphControl& owner) {
                return values::present(captive_ids_of(owner), values::Rhino_error::declined).transform([&](const ON_UuidList& held) {
                    const auto address = values::identity_of(owner);
                    const auto links = std::views::counted(held.Array(), held.Count()) | std::views::transform([document = address.document](ON_UUID id) {
                        return rhino_captive_link{.id = std::bit_cast<rhino_uuid>(id), .live = live_object(document, id).has_value(), .reserved = {}};
                    });
                    values::deliver(receiver, std::invoke(project, links) | std::ranges::to<std::vector>());
                    return address.id;
                });
            });
        },
        values::receiver_of(rows));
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

auto install_captives(const CRhinoMorphControl& original, std::unique_ptr<CRhinoMorphControl> control, std::span<Staged_captive> captives) -> std::expected<void, values::Rhino_error> {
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
        const auto installed = values::each(captives, install) ? replace_object(document, serial, std::move(control)) : std::nullopt;
        undo.set_active(!installed);
        return installed;
    }));
}

auto capture(const CRhinoMorphControl& original, const ON_MorphControl& resting, std::span<const ON_UUID> joining) -> std::expected<void, values::Rhino_error> {
    const auto document = original.DocumentRuntimeSerialNumber();
    return values::require(is_editable(original) && is_grip_replaceable(original), values::Rhino_error::declined)
        .and_then([&] { return values::require(!std::ranges::contains(joining, original.ModelObjectId()), values::Rhino_error::invalid); })
        .and_then([&] { return values::require(!has_other_controller(original, joining), values::Rhino_error::declined); })
        .and_then([&] {
            return values::build_from(
                [&original](std::unique_ptr<CRhinoMorphControl> control, std::vector<Staged_captive> staged) {
                    return values::each(staged, [&control](const Staged_captive& entry) {
                        return values::require(RhinoCaptureObject(control.get(), entry.replacement.get()), values::Rhino_error::declined);
                    }).and_then([&] { return install_captives(original, std::move(control), staged); });
                },
                staged_control(original, resting),
                values::traverse(joining, [document](ON_UUID id) { return values::present(live_object(document, id), values::Rhino_error::missing).and_then(stage_captive); }));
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
    std::ranges::for_each(values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(document)), [](CRhinoDoc& doc) static { doc.UnselectAll(); });
    std::ranges::for_each(selection, [&](const Selected_object& row) {
        const auto current = [&] { return row.grip_serial == 0U ? live_object(document, row.id) : values::borrowed(CRhinoObject::FromRuntimeSerialNumber(document, row.grip_serial)); };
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

auto live_captives(const CRhinoMorphControl& control, std::span<const ON_UUID> ids, auto project) {
    return values::present(captive_ids_of(control), values::Rhino_error::invalid).and_then([&](const ON_UuidList& held) {
        return values::require(!has_other_controller(control, ids), values::Rhino_error::mismatched).and_then([&] {
            return values::traverse(ids, [&](ON_UUID id) {
                return values::present(live_object(control.DocumentRuntimeSerialNumber(), id), values::Rhino_error::missing).and_then([&](const CRhinoObject& captive) {
                    return values::require(&captive != &control && held.FindUuid(id), values::Rhino_error::declined).and_then([&] { return std::invoke(project, captive); });
                });
            });
        });
    });
}

auto show_captive_grips(const CRhinoMorphControl& control, std::span<const ON_UUID> ids) -> std::expected<void, values::Rhino_error> {
    const auto owner = values::identity_of(control);
    const auto serial = control.RuntimeSerialNumber();
    return live_captives(control, ids, [](const CRhinoObject& captive) static {
        return values::require(captive.GripsOn() == 0, values::Rhino_error::declined).transform([&] { return Captive_grips{.id = captive.ModelObjectId(), .serial = captive.RuntimeSerialNumber()}; });
    }).and_then([&](std::vector<Captive_grips> targets) {
        Captive_grips added_owner_grips{.id = std::bit_cast<ON_UUID>(owner.id), .serial = serial};
        const auto current = [document = owner.document](unsigned int runtime) {
            const auto* const object = CRhinoObject::FromRuntimeSerialNumber(document, runtime);
            return values::borrowed(object != nullptr && !object->IsDeleted() ? object : nullptr);
        };
        const auto remove_grips = [&current](const Captive_grips& added) {
            auto live = current(added.serial) | std::views::filter([&added](const CRhinoObject& object) { return added.installed != nullptr && object.m_grips == added.installed; });
            std::ranges::for_each(live, [](const CRhinoObject& object) static { const_cast<CRhinoObject&>(object).EnableGrips(false); });
        };
        auto undo = boost::scope::make_scope_exit([&] noexcept {
            std::ranges::for_each(targets | std::views::reverse, [&](const Captive_grips& target) { values::contain([&] { remove_grips(target); }); });
            values::contain([&] { remove_grips(added_owner_grips); });
        });
        return values::each(targets, [&](Captive_grips& target) {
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
        }).transform([&] { undo.set_active(false); });
    });
}

auto release_selected(CRhinoDoc& doc, const CRhinoMorphControl& control, std::span<const ON_UUID> ids) -> std::expected<void, values::Rhino_error> {
    const auto owner = values::identity_of(control);
    const auto document = owner.document;
    const auto serial = control.RuntimeSerialNumber();
    const auto release = [&](const ON_SimpleArray<const CRhinoObject*>& targets) {
        auto selection = selected_in(document, [](auto selected) static { return selected | std::views::transform(selection_of) | std::ranges::to<std::vector>(); });
        selection.append_range(targets | std::views::transform(values::borrowed<const CRhinoObject>) | std::views::join | std::views::filter([](const CRhinoObject& target) static {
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
                return values::each(ids, [&](const ON_UUID& id) {
                    return values::require(CRhinoObject::FromId(document, id) != nullptr, values::Rhino_error::missing).and_then([&] {
                        return values::require(!shape.m_captive_id.FindUuid(id), values::Rhino_error::declined);
                    });
                });
            });
    };
    return live_captives(control, ids, [](const CRhinoObject& captive) static {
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
            [&](magic_enum::enum_constant<rhino_captive_change_kind_show_grips>) { return show_captive_grips(control, ids); }
        })
        .transform([&ids] { return std::move(ids); });
}

}

extern "C" rhino_status rhino_captives_read(rhino_object object, rhino_uuid* control, rhino_rows captives) noexcept {
    return read_captive_links(object, values::borrowed(control), captives, [](auto links) static {
        return std::move(links) | std::views::filter(&rhino_captive_link::live) | std::views::transform(&rhino_captive_link::id);
    });
}

extern "C" rhino_status rhino_captive_links_read(rhino_object object, rhino_uuid* control, rhino_rows links) noexcept {
    return read_captive_links(object, values::borrowed(control), links, std::identity{});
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
