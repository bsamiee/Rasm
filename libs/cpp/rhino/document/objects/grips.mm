#include "rhino/document/objects/grips.h"

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/objects.h"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/rows.h"

namespace rhino::document {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_grips_commit(uint32_t document, const rasm_rhino_uuid* objects, size_t count, bool copies, bool regroups, rasm_rhino_rows ids) noexcept {
    return values::boundary([=] {
        ON_2dexMap groups;
        auto* const remap = copies && regroups ? &groups : nullptr;
        return values::require(values::on_main_thread(), values::Rhino_error::declined)
            .and_then([&] { return values::elements_of(objects, count); })
            .and_then([&](std::span<const rasm_rhino_uuid> owners) {
                return values::traverse(owners, [&](const rasm_rhino_uuid& owner) {
                    return values::object_of({.document = document, .id = owner})
                        .and_then([&](const CRhinoObject& held) {
                            return values::present(held.m_grips == nullptr ? nullptr : RhinoUpdateGripOwner(const_cast<CRhinoObject*>(&held), copies, remap), values::Rhino_error::declined);
                        })
                        .transform([](const CRhinoObject& made) static { return std::bit_cast<rasm_rhino_uuid>(made.ModelObjectId()); });
                });
            })
            .transform([&ids](const std::vector<rasm_rhino_uuid>& made) { values::deliver(ids, made); });
    });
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
                    values::object_of(stated.owner).and_then([](const CRhinoObject& owner) static { return values::present(owner.m_grips, values::Rhino_error::declined); }),
                    values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(stated.viewport)), values::Rhino_error::missing),
                    values::line_of(stated.pointer),
                    values::check(std::bit_cast<ON_3dVector>(stated.delta)),
                    values::elements_of(stated.grips, stated.count));
            });
        },
        values::borrowed(drag));
}

extern "C" rasm_rhino_status rasm_rhino_cage_grip_read(rasm_rhino_object object, int32_t cv_i, int32_t cv_j, int32_t cv_k, int32_t* grip) noexcept {
    return values::boundary(values::borrowed(grip), [=] {
        return values::require(values::on_main_thread(), values::Rhino_error::declined)
            .and_then([&object] { return values::object_of(object); })
            .and_then([](const CRhinoObject& owner) static { return values::present(owner.m_grips, values::Rhino_error::declined); })
            .and_then([=](const CRhinoObjectGrips& grips) { return values::present(grips.NurbsCageGrip(cv_i, cv_j, cv_k), values::Rhino_error::missing); })
            .transform([](const CRhinoGripObject& found) static { return found.m_grip_index; });
    });
}

}
