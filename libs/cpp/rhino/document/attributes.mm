#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <bit>
#include <expected>
#include <memory>
#include <ranges>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/document.h"

namespace rasm::rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto move_decal(ON_DecalObjectAttributesWrapper& decals, ON_DECAL_CRC crc, std::int32_t position) -> std::expected<void, Refusal> {
    ON_SimpleArray<ON_DECAL_CRC> all_crcs;
    decals.GetDecalCRCs(all_crcs);
    const auto count = static_cast<std::size_t>(all_crcs.Count());
    const auto others = all_crcs | std::views::filter([crc](ON_DECAL_CRC held) { return crc != held; }) | std::ranges::to<std::vector>();
    return all(require(others.size() < count, Refusal::missing), require(others.size() + 1U == count, Refusal::mismatched))
        .and_then([&] { return require(position >= 0 && static_cast<std::size_t>(position) <= others.size(), Refusal::out_of_range); })
        .and_then([&] { return require(decals.MoveDecalAfter(crc, position == 0 ? ON_NIL_DECAL_CRC : others[static_cast<std::size_t>(position - 1)]), Refusal::declined); });
}

auto apply_decal_edit(ON_Decal& staged, const rasm_rhino_decal_edit& edit) -> std::expected<void, Refusal> {
    const auto transform = std::bit_cast<ON_Xform>(edit.transform);
    return require(edit.operation != rasm_rhino_decal_operation_transform || transform.IsValid(), Refusal::invalid).transform([&] {
        edit.operation == rasm_rhino_decal_operation_show ? staged.SetIsVisible(edit.visible != 0U) : staged.ApplyTransformation(transform);
    });
}

auto decal_edit(ON_DecalObjectAttributesWrapper& decals, const rasm_rhino_decal_edit& edit) -> std::expected<std::uint32_t, Refusal> {
    const auto crc = static_cast<ON_DECAL_CRC>(edit.crc);
    const auto update = [&](const ON_Decal& held) {
        const auto next = static_cast<std::uint32_t>(held.DecalCRC());
        return require(decals.UpdateDecal(crc, held), Refusal::declined).transform([next] { return next; });
    };
    const auto stage = [&](const ON_Decal& held) {
        ON_Decal staged{held};
        return apply_decal_edit(staged, edit).and_then([&] { return update(staged); });
    };
    switch (edit.operation) {
    case rasm_rhino_decal_operation_update:
        return present(static_cast<const ON_Decal*>(edit.decal), Refusal::invalid).and_then(update);
    case rasm_rhino_decal_operation_transform:
    case rasm_rhino_decal_operation_show: {
        const std::unique_ptr<const ON_Decal> current{decals.NewDecalForRead(crc)};
        return present(current.get(), Refusal::missing).and_then(stage);
    }
    case rasm_rhino_decal_operation_order:
        return move_decal(decals, crc, edit.position).transform([&] { return edit.crc; });
    case rasm_rhino_decal_operation_remove:
        return require(decals.RemoveDecal(crc), Refusal::missing).transform([] static { return 0U; });
    case rasm_rhino_decal_operation_cull:
        return require(decals.CullIdenticalDecals(), Refusal::declined).transform([] static { return 0U; });
    }
    return std::unexpected{Refusal::invalid};
}

auto with_attributes(void* const staged) -> std::expected<std::reference_wrapper<ON_3dmObjectAttributes>, Refusal> {
    return present(ON_3dmObjectAttributes::Cast(static_cast<ON_Object*>(staged)), Refusal::mismatched);
}

auto overrides_of(const CRhinoDoc& found, std::span<const rasm_rhino_uuid> objects) -> std::vector<rasm_rhino_override> {
    const auto serial = found.RuntimeSerialNumber();
    return objects
           | std::views::transform([serial](rasm_rhino_uuid id) { return borrowed(CRhinoObject::FromId(serial, std::bit_cast<ON_UUID>(id))); })
           | std::views::join
           | std::views::transform([](const CRhinoObject& object) static {
                 const auto id = std::bit_cast<rasm_rhino_uuid>(object.ModelObjectId());
                 return object.Attributes().m_dmref | std::views::transform([id](const ON_DisplayMaterialRef& ref) {
                     return rasm_rhino_override{.object_id = id, .viewport = std::bit_cast<rasm_rhino_uuid>(ref.m_viewport_id), .material = std::bit_cast<rasm_rhino_uuid>(ref.m_display_material_id)};
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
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
    return boundary([=] { return build_from(overrides_of, document_of(document), elements_of(ids, count)).transform([=](const auto& values) { receive(context, values.data(), values.size()); }); });
}

extern "C" rasm_rhino_status rasm_rhino_document_override_write(void* staged, rasm_rhino_uuid viewport, rasm_rhino_uuid mode) noexcept {
    return boundary([=] {
        return with_attributes(staged).and_then([id = std::bit_cast<ON_UUID>(viewport), value = std::bit_cast<ON_UUID>(mode)](ON_3dmObjectAttributes& attributes) {
            auto& refs = attributes.m_dmref;
            return ON_UuidIsNil(value) ? [&] {
                auto* const retained = std::ranges::remove(refs, id, &ON_DisplayMaterialRef::m_viewport_id).begin();
                refs.SetCount(static_cast<int>(std::ranges::distance(refs.begin(), retained)));
                return std::expected<void, Refusal>{};
            }()
                                       : [&] {
                                             ON_DisplayMaterialRef reference;
                                             reference.m_viewport_id = id;
                                             reference.m_display_material_id = value;
                                             static_cast<void>(attributes.AddDisplayMaterialRef(reference));
                                             return require(std::ranges::any_of(refs, [&](const ON_DisplayMaterialRef& row) { return row.m_viewport_id == id && row.m_display_material_id == value; }),
                                                 Refusal::declined);
                                         }();
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_document_attributes_edit(void* staged, const rasm_rhino_decal_edit* edit, uint32_t* crc) noexcept {
    return boundary(
        borrowed(crc),
        [staged](const rasm_rhino_decal_edit& change) {
            return with_attributes(staged).and_then([&change](ON_3dmObjectAttributes& attributes) {
                ON_DecalObjectAttributesWrapper decals{attributes};
                return decal_edit(decals, change);
            });
        },
        borrowed(edit));
}

extern "C" rasm_rhino_status rasm_rhino_document_decals_read(const void* attributes, void* context, void (*receive)(void*, const rasm_rhino_decal_state* _Nullable, size_t)) noexcept {
    return boundary([=] {
        return present(ON_3dmObjectAttributes::Cast(static_cast<const ON_Object*>(attributes)), Refusal::mismatched).and_then(decal_states).transform([=](const auto& rows) {
            receive(context, rows.data(), rows.size());
        });
    });
}

}
