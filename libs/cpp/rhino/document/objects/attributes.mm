#include "rhino/document/objects/attributes.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto move_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, std::int32_t position) -> std::expected<void, values::Rhino_error> {
    ON_SimpleArray<ON_DECAL_CRC> order;
    decals.GetDecalCRCs(order);
    const auto held = static_cast<std::int32_t>(std::ranges::distance(order.begin(), std::ranges::find(order, crc)));
    return values::require(held < order.Count(), values::Rhino_error::missing)
        .and_then([&] { return values::require(std::ranges::count(order, crc) == 1, values::Rhino_error::mismatched); })
        .and_then([&] { return values::require(position >= 0 && position < order.Count(), values::Rhino_error::out_of_range); })
        .and_then([&] { return values::require(decals.MoveDecalAfter(crc, position == 0 ? ON_NIL_DECAL_CRC : order[position > held ? position : position - 1]), values::Rhino_error::declined); });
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

auto edit_decals(ON_3dmObjectAttributes& attributes, const rasm_rhino_decal_edit& edit) -> std::expected<std::uint32_t, values::Rhino_error> {
    ON_DecalObjectAttributesWrapper decals{attributes};
    return values::visit_enumerator(edit.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_decal_edit_kind_update>) {
                return values::present(static_cast<const ON_Decal*>(edit.data.decal), values::Rhino_error::invalid).and_then([&](const ON_Decal& decal) {
                    return store_decal(decals, edit.crc, decal);
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_decal_edit_kind_transform>) {
                return values::check(std::bit_cast<ON_Xform>(edit.data.transform)).and_then([&](const ON_Xform& by) {
                    return restage_decal(decals, edit.crc, [&](ON_Decal& staged) { staged.ApplyTransformation(by); });
                });
            },
            [&](magic_enum::enum_constant<rasm_rhino_decal_edit_kind_show>) { return restage_decal(decals, edit.crc, [&](ON_Decal& staged) { staged.SetIsVisible(edit.data.visible); }); },
            [&](magic_enum::enum_constant<rasm_rhino_decal_edit_kind_order>) { return move_decal(decals, edit.crc, edit.data.position).transform([&] { return edit.crc; }); },
            [&](magic_enum::enum_constant<rasm_rhino_decal_edit_kind_cull>) { return values::require(decals.CullIdenticalDecals(), values::Rhino_error::declined).transform([] static { return 0U; }); }
        });
}

auto remove_override(ON_3dmObjectAttributes& attributes, const ON_UUID& viewport) -> void {
    auto& refs = attributes.m_dmref;
    refs.SetCount(static_cast<int>(std::ranges::distance(refs.begin(), std::ranges::remove(refs, viewport, &ON_DisplayMaterialRef::m_viewport_id).begin())));
}

auto with_attributes(void* const staged) -> std::expected<std::reference_wrapper<ON_3dmObjectAttributes>, values::Rhino_error> {
    return values::present(ON_3dmObjectAttributes::Cast(static_cast<ON_Object*>(staged)), values::Rhino_error::mismatched);
}

auto overrides_of(const CRhinoDoc& found, std::span<const rasm_rhino_uuid> objects) -> std::vector<rasm_rhino_override> {
    return objects
           | std::views::transform([serial = found.RuntimeSerialNumber()](rasm_rhino_uuid id) { return values::borrowed(CRhinoObject::FromId(serial, std::bit_cast<ON_UUID>(id))); })
           | std::views::join
           | std::views::transform([](const CRhinoObject& object) static {
                 return object.Attributes().m_dmref | std::views::transform([id = std::bit_cast<rasm_rhino_uuid>(object.ModelObjectId())](const ON_DisplayMaterialRef& ref) {
                     return rasm_rhino_override{.object_id = id, .viewport = std::bit_cast<rasm_rhino_uuid>(ref.m_viewport_id), .material = std::bit_cast<rasm_rhino_uuid>(ref.m_display_material_id)};
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_overrides_read(uint32_t document, const rasm_rhino_uuid* _Nullable ids, size_t count, rasm_rhino_rows overrides) noexcept {
    return values::boundary(
        [=](const auto&) {
            return values::build_from(overrides_of, values::document_of(document), values::elements_of(ids, count)).transform([&overrides](const std::vector<rasm_rhino_override>& rows) {
                values::deliver(overrides, rows);
            });
        },
        values::borrowed(overrides.receive));
}

extern "C" rasm_rhino_status rasm_rhino_default_override_remove(void* staged) noexcept {
    return values::boundary([staged] { return with_attributes(staged).transform([](ON_3dmObjectAttributes& attributes) static { remove_override(attributes, ON_nil_uuid); }); });
}

extern "C" rasm_rhino_status rasm_rhino_decal_edit_apply(void* staged, const rasm_rhino_decal_edit* edit, uint32_t* crc) noexcept {
    return values::boundary(
        values::borrowed(crc),
        [staged](const rasm_rhino_decal_edit& change) { return with_attributes(staged).and_then([&change](ON_3dmObjectAttributes& attributes) { return edit_decals(attributes, change); }); },
        values::borrowed(edit));
}

}
