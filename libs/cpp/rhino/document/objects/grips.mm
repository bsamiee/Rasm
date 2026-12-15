#include "rhino/document/objects/grips.h"

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <span>
#include <utility>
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

auto grips_of(const rasm_rhino_object& object) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, values::Rhino_error> {
    return values::object_of(object).and_then([](const CRhinoObject& owner) static { return values::present(owner.m_grips, values::Rhino_error::declined); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_grips_commit(uint32_t document, const rasm_rhino_uuid* objects, size_t count, bool copies, bool regroups, rasm_rhino_rows ids) noexcept {
    return values::boundary(
        [=](const auto&) {
            ON_2dexMap groups;
            return values::require(values::on_main_thread(), values::Rhino_error::declined)
                .and_then([&] { return values::elements_of(objects, count); })
                .and_then([&, remap = copies && regroups ? &groups : nullptr](std::span<const rasm_rhino_uuid> owners) {
                    return values::traverse(owners, [&](const rasm_rhino_uuid& owner) {
                        return grips_of({.document = document, .id = owner})
                            .and_then([](const CRhinoObjectGrips& grips) static { return values::present(grips.m_owner_object, values::Rhino_error::declined); })
                            .and_then([&](CRhinoObject& held) { return values::present(RhinoUpdateGripOwner(&held, copies, remap), values::Rhino_error::declined); })
                            .transform([](const CRhinoObject& made) static { return std::bit_cast<rasm_rhino_uuid>(made.ModelObjectId()); });
                    });
                })
                .transform([&ids](const std::vector<rasm_rhino_uuid>& made) { values::deliver(ids, made); });
        },
        values::borrowed(ids.receive));
}

extern "C" rasm_rhino_status rasm_rhino_grips_drag(const rasm_rhino_grip_drag* drag) noexcept {
    return values::boundary(
        [](const rasm_rhino_grip_drag& stated) static {
            return values::require(values::on_main_thread(), values::Rhino_error::declined).and_then([&stated] {
                return values::build_from(
                    [](const CRhinoObjectGrips& grips, CRhinoViewport& viewport, const ON_Line& pointer, const ON_3dVector& delta, std::span<const std::int32_t> indices) static {
                        const std::span held{grips.m_grip_list};
                        return values::traverse(indices, [held](std::int32_t index) {
                            return values::require(index >= 0 && std::cmp_less(index, held.size()), values::Rhino_error::out_of_range).and_then([&] {
                                return values::present(held[static_cast<std::size_t>(index)], values::Rhino_error::missing);
                            });
                        }).transform([&](const std::vector<std::reference_wrapper<CRhinoGripObject>>& dragged) {
                            std::ranges::for_each(dragged, [&](CRhinoGripObject& grip) { grip.DragGrip(viewport, pointer, delta); });
                        });
                    },
                    grips_of(stated.owner),
                    values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(stated.viewport)), values::Rhino_error::missing),
                    values::line_of(stated.pointer),
                    values::check(std::bit_cast<ON_3dVector>(stated.delta)),
                    values::elements_of(stated.grips, stated.count));
            });
        },
        values::borrowed(drag));
}

extern "C" rasm_rhino_status rasm_rhino_cage_grip_read(rasm_rhino_object object, int32_t along_r, int32_t along_s, int32_t along_t, int32_t* grip) noexcept {
    return values::boundary(values::borrowed(grip), [=] {
        return values::require(values::on_main_thread(), values::Rhino_error::declined)
            .and_then([&object] { return grips_of(object); })
            .and_then([=](const CRhinoObjectGrips& grips) { return values::present(grips.NurbsCageGrip(along_r, along_s, along_t), values::Rhino_error::missing); })
            .transform([](const CRhinoGripObject& found) static { return found.m_grip_index; });
    });
}

}
