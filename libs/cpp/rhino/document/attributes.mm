#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/document.h"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto move_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, std::int32_t position) -> std::expected<void, Refusal> {
    ON_SimpleArray<ON_DECAL_CRC> order;
    decals.GetDecalCRCs(order);
    const auto held = static_cast<std::int32_t>(std::ranges::distance(order.begin(), std::ranges::find(order, crc)));
    return require(held < order.Count(), Refusal::missing)
        .and_then([&] { return require(std::ranges::count(order, crc) == 1, Refusal::mismatched); })
        .and_then([&] { return require(position >= 0 && position < order.Count(), Refusal::out_of_range); })
        .and_then([&] { return require(decals.MoveDecalAfter(crc, position == 0 ? ON_NIL_DECAL_CRC : order[position > held ? position : position - 1]), Refusal::declined); });
}

auto update_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, const ON_Decal& decal) -> std::expected<std::uint32_t, Refusal> {
    const auto next = static_cast<std::uint32_t>(decal.DecalCRC());
    return require(decals.UpdateDecal(crc, decal), Refusal::declined).transform([next] { return next; });
}

auto restage_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, std::invocable<ON_Decal&> auto restage) -> std::expected<std::uint32_t, Refusal> {
    const std::unique_ptr<const ON_Decal> current{decals.NewDecalForRead(crc)};
    return present(current.get(), Refusal::missing).and_then([&](const ON_Decal& held) {
        ON_Decal staged{held};
        std::invoke(restage, staged);
        return update_decal(decals, crc, staged);
    });
}

constexpr Correspondence decal_edits{
    Row{
        .encoded = rasm_rhino_decal_operation_update,
        .decoded = +[](ON_DecalObjectAttributesWrapper& decals, const rasm_rhino_decal_edit& edit) static -> std::expected<std::uint32_t, Refusal> {
            return present(static_cast<const ON_Decal*>(edit.decal), Refusal::invalid).and_then([&](const ON_Decal& decal) { return update_decal(decals, edit.crc, decal); });
        },
    },
    Row{
        .encoded = rasm_rhino_decal_operation_transform,
        .decoded = +[](ON_DecalObjectAttributesWrapper& decals, const rasm_rhino_decal_edit& edit) static -> std::expected<std::uint32_t, Refusal> {
            return check(std::bit_cast<ON_Xform>(edit.transform)).and_then([&](const ON_Xform& by) {
                return restage_decal(decals, edit.crc, [&](ON_Decal& staged) { staged.ApplyTransformation(by); });
            });
        },
    },
    Row{
        .encoded = rasm_rhino_decal_operation_show,
        .decoded = +[](ON_DecalObjectAttributesWrapper& decals, const rasm_rhino_decal_edit& edit) static -> std::expected<std::uint32_t, Refusal> {
            return restage_decal(decals, edit.crc, [&](ON_Decal& staged) { staged.SetIsVisible(edit.visible != 0U); });
        },
    },
    Row{
        .encoded = rasm_rhino_decal_operation_order,
        .decoded = +[](ON_DecalObjectAttributesWrapper& decals, const rasm_rhino_decal_edit& edit) static -> std::expected<std::uint32_t, Refusal> {
            return move_decal(decals, edit.crc, edit.position).transform([&] { return edit.crc; });
        },
    },
    Row{
        .encoded = rasm_rhino_decal_operation_remove,
        .decoded = +[](ON_DecalObjectAttributesWrapper& decals, const rasm_rhino_decal_edit& edit) static -> std::expected<std::uint32_t, Refusal> {
            return require(decals.RemoveDecal(edit.crc), Refusal::missing).transform([] static { return 0U; });
        },
    },
    Row{
        .encoded = rasm_rhino_decal_operation_cull,
        .decoded = +[](ON_DecalObjectAttributesWrapper& decals, const rasm_rhino_decal_edit&) static -> std::expected<std::uint32_t, Refusal> {
            return require(decals.CullIdenticalDecals(), Refusal::declined).transform([] static { return 0U; });
        },
    },
};

static_assert(decal_edits.rows.size() == magic_enum::enum_count<rasm_rhino_decal_operation>());

auto remove_override(ON_3dmObjectAttributes& attributes, const ON_UUID& viewport) -> std::expected<void, Refusal> {
    auto& refs = attributes.m_dmref;
    refs.SetCount(static_cast<int>(std::ranges::distance(refs.begin(), std::ranges::remove(refs, viewport, &ON_DisplayMaterialRef::m_viewport_id).begin())));
    return {};
}

auto add_override(ON_3dmObjectAttributes& attributes, const ON_UUID& viewport, const ON_UUID& mode) -> std::expected<void, Refusal> {
    ON_DisplayMaterialRef reference;
    reference.m_viewport_id = viewport;
    reference.m_display_material_id = mode;
    return require(attributes.AddDisplayMaterialRef(reference), Refusal::declined);
}

auto with_attributes(void* const staged) -> std::expected<std::reference_wrapper<ON_3dmObjectAttributes>, Refusal> {
    return present(ON_3dmObjectAttributes::Cast(static_cast<ON_Object*>(staged)), Refusal::mismatched);
}

auto overrides_of(const CRhinoDoc& found, std::span<const rasm_rhino_uuid> objects) -> std::vector<rasm_rhino_override> {
    const auto serial = found.RuntimeSerialNumber();
    std::vector<rasm_rhino_override> rows;
    rows.reserve(objects.size());
    std::ranges::for_each(objects | std::views::transform([serial](rasm_rhino_uuid id) { return borrowed(CRhinoObject::FromId(serial, std::bit_cast<ON_UUID>(id))); }) | std::views::join,
        [&rows](const CRhinoObject& object) {
            rows.append_range(object.Attributes().m_dmref | std::views::transform([id = std::bit_cast<rasm_rhino_uuid>(object.ModelObjectId())](const ON_DisplayMaterialRef& ref) {
                return rasm_rhino_override{.object_id = id, .viewport = std::bit_cast<rasm_rhino_uuid>(ref.m_viewport_id), .material = std::bit_cast<rasm_rhino_uuid>(ref.m_display_material_id)};
            }));
        });
    return rows;
}

auto decal_states(const ON_3dmObjectAttributes& held) -> std::expected<std::vector<rasm_rhino_decal_state>, Refusal> {
    const ON_DecalObjectAttributesWrapper decals{held};
    ON_SimpleArray<ON_DECAL_CRC> ids;
    decals.GetDecalCRCs(ids);
    return decode_each(std::span{ids}, [&decals](ON_DECAL_CRC id) {
        const std::unique_ptr<const ON_Decal> decal{decals.NewDecalForRead(id)};
        return present(decal.get(), Refusal::missing).transform([id](const ON_Decal& row) {
            return rasm_rhino_decal_state{
                .crc = static_cast<std::uint32_t>(id),
                .asset = std::bit_cast<rasm_rhino_uuid>(row.AssetInstanceId()),
                .visible = static_cast<std::uint8_t>(row.IsVisible()),
                .reserved = {},
            };
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_overrides_read(
    uint32_t document, const rasm_rhino_uuid* _Nullable ids, size_t count, void* context, void (*receive)(void*, const rasm_rhino_override* _Nullable, size_t)) noexcept {
    return boundary(
        [=](auto& deliver) { return build_from(overrides_of, document_of(document), elements_of(ids, count)).transform([&](const auto& rows) { deliver(context, rows.data(), rows.size()); }); },
        borrowed(receive));
}

extern "C" rasm_rhino_status rasm_rhino_document_override_write(void* staged, rasm_rhino_uuid viewport, rasm_rhino_uuid mode) noexcept {
    return boundary([=] {
        return with_attributes(staged).and_then([id = std::bit_cast<ON_UUID>(viewport), value = std::bit_cast<ON_UUID>(mode)](
                                                    ON_3dmObjectAttributes& attributes) { return ON_UuidIsNil(value) ? remove_override(attributes, id) : add_override(attributes, id, value); });
    });
}

extern "C" rasm_rhino_status rasm_rhino_document_attributes_edit(void* staged, const rasm_rhino_decal_edit* edit, uint32_t* crc) noexcept {
    return boundary(
        borrowed(crc),
        [staged](const rasm_rhino_decal_edit& change) {
            return build_from(
                [&change](ON_3dmObjectAttributes& attributes, auto apply) {
                    ON_DecalObjectAttributesWrapper decals{attributes};
                    return apply(decals, change);
                },
                with_attributes(staged),
                decal_edits.decode(change.operation));
        },
        borrowed(edit));
}

extern "C" rasm_rhino_status rasm_rhino_document_decals_read(const void* attributes, void* context, void (*receive)(void*, const rasm_rhino_decal_state* _Nullable, size_t)) noexcept {
    return boundary(
        [=](auto& deliver, const ON_Object& object) {
            return present(ON_3dmObjectAttributes::Cast(&object), Refusal::mismatched).and_then(decal_states).transform([&](const auto& rows) { deliver(context, rows.data(), rows.size()); });
        },
        borrowed(receive),
        borrowed(static_cast<const ON_Object*>(attributes)));
}

}
