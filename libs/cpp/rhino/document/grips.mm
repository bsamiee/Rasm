#include "rhino/document/grips.h"

#include <ankerl/unordered_dense.h>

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

// --- [MODELS] --------------------------------------------------------------------------

struct Grip_target {
    std::int32_t index;
    unsigned int serial;
    ON_3dPoint point;
};

struct Callback_morph final : ON_SpaceMorph {
    rhino_grip_morph stated;

    explicit Callback_morph(rhino_grip_morph morph)
        : stated{morph} {
        SetTolerance(morph.tolerance);
        SetPreserveStructure(morph.preserve_structure);
        SetQuickPreview(morph.quick_preview);
    }

    auto MorphPoint(ON_3dPoint point) const -> ON_3dPoint override { return std::bit_cast<ON_3dPoint>(stated.morph_point(stated.context, std::bit_cast<rhino_point>(point))); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto grips_of(const rhino_object& object) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, values::Rhino_error> {
    return object_at(object).and_then([](const CRhinoObject& owner) static { return values::present(owner.m_grips, values::Rhino_error::declined); });
}

auto grip_at(const CRhinoObjectGrips& grips, std::int32_t index) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    return values::present(grips.m_grip_list.At(index), values::Rhino_error::out_of_range).and_then([](auto grip) static { return values::present(grip.get(), values::Rhino_error::missing); });
}

auto grip_at(const rhino_object& owner, std::int32_t index) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    return grips_of(owner).and_then([index](const CRhinoObjectGrips& grips) { return grip_at(grips, index); });
}

auto targets_of(const CRhinoObjectGrips& grips, std::span<const std::int32_t> indices) -> std::expected<std::vector<Grip_target>, values::Rhino_error> {
    return values::traverse(indices, [&grips](std::int32_t index) {
        return grip_at(grips, index).transform([index](const CRhinoGripObject& grip) { return Grip_target{.index = index, .serial = grip.RuntimeSerialNumber(), .point = grip.GripBasePoint()}; });
    });
}

auto each_grip(const rhino_object& owner, std::span<const Grip_target> targets, std::invocable<CRhinoGripObject&, const ON_3dPoint&> auto act) -> std::expected<void, values::Rhino_error> {
    return values::each(targets, [&](const Grip_target& target) {
        return grip_at(owner, target.index).and_then([&](CRhinoGripObject& grip) {
            return values::require(grip.RuntimeSerialNumber() == target.serial, values::Rhino_error::missing).and_then([&] { return std::invoke(act, grip, target.point); });
        });
    });
}

auto morph_grips(const rhino_object& owner, std::span<const std::int32_t> indices, const ON_SpaceMorph& morph) -> std::expected<void, values::Rhino_error> {
    return grips_of(owner).and_then(std::bind_back(targets_of, indices)).and_then([&](std::vector<Grip_target> targets) {
        return values::each(targets, [&morph](Grip_target& target) {
            return values::check(morph.MorphPoint(target.point)).transform([&target](const ON_3dPoint& point) { target.point = point; });
        }).and_then([&] {
            return each_grip(owner, targets, [](CRhinoGripObject& grip, const ON_3dPoint& point) static -> std::expected<void, values::Rhino_error> {
                grip.MoveGrip(point);
                return {};
            });
        });
    });
}

auto commit_grips(rhino_grip_commit commit, std::span<const rhino_uuid> objects, const CRhinoDoc& doc) -> std::expected<std::vector<rhino_uuid>, values::Rhino_error> {
    const auto document = doc.RuntimeSerialNumber();
    ON_2dexMap groups;
    const auto serial_of = [document](const rhino_uuid& id) {
        return grips_of({.document = document, .id = id}).and_then([](const CRhinoObjectGrips& grips) static {
            return values::present(grips.m_owner_object, values::Rhino_error::declined).transform(&CRhinoObject::RuntimeSerialNumber);
        });
    };
    const auto update = [&](unsigned int serial) {
        const auto* const live = CRhinoObject::FromRuntimeSerialNumber(document, serial);
        return values::present(live != nullptr && !live->IsDeleted() && live->m_grips != nullptr ? live->m_grips->m_owner_object : nullptr, values::Rhino_error::declined)
            .and_then([&](CRhinoObject& owner) {
                return values::present(
                    RhinoUpdateGripOwner(&owner, commit != rhino_grip_commit_in_place, commit == rhino_grip_commit_grouped_copies ? &groups : nullptr), values::Rhino_error::declined);
            })
            .transform([](const CRhinoObject& made) static { return values::identity_of(made).id; });
    };
    const auto in_place = [&update](const std::vector<unsigned int>& serials) {
        ankerl::unordered_dense::map<unsigned int, rhino_uuid> installed;
        installed.reserve(serials.size());
        return values::traverse(serials, [&](unsigned int serial) {
            const auto prior = installed.find(serial);
            return prior != installed.end() ? std::expected<rhino_uuid, values::Rhino_error>{prior->second}
                                            : update(serial).transform([&](rhino_uuid id) { return installed.emplace(serial, id).first->second; });
        });
    };
    return values::require(document == CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), values::Rhino_error::unsupported)
        .and_then([&] { return values::traverse(objects, serial_of); })
        .and_then([&](const std::vector<unsigned int>& serials) { return commit == rhino_grip_commit_in_place ? in_place(serials) : values::traverse(serials, update); });
}

auto delete_grips(const CRhinoObject& owner, std::span<const std::int32_t> indices) -> std::expected<void, values::Rhino_error> {
    const auto replace = [&](CRhinoObjectGrips& held) {
        const auto unique = indices | std::ranges::to<ankerl::unordered_dense::set<std::int32_t>>();
        const auto id = owner.ModelObjectId();
        const auto document = owner.DocumentRuntimeSerialNumber();
        const auto serial = owner.RuntimeSerialNumber();
        const auto enabler = values::borrowed(owner.GripsEnabler());
        return values::each(unique, [&held](std::int32_t index) {
            return values::all(grip_at(held, index));
        }).and_then([&unique] {
              return values::simple_array_of(unique);
          }).and_then([&](ON_SimpleArray<int> deleting) {
            std::unique_ptr<CRhinoObject> staged{held.DeleteGrips(deleting)};
            const auto* const live = CRhinoObject::FromId(document, id);
            return values::require(staged && live != nullptr && live->RuntimeSerialNumber() == serial, values::Rhino_error::declined).and_then([&] {
                staged->Attributes().m_uuid = id;
                return values::require(live->Document()->ReplaceObject(CRhinoObjRef{live}, staged.get()), values::Rhino_error::declined).and_then([&] {
                    auto* const installed = staged.release();
                    return values::require(CRhinoObject::FromId(document, id) == installed, values::Rhino_error::declined).transform([&] {
                        enabler ? enabler->TurnOnGrips(installed) : installed->EnableGrips(true);
                    });
                });
            });
        });
    };
    return values::require(is_editable(owner), values::Rhino_error::declined)
        .and_then([&owner] { return values::require(is_grip_replaceable(owner), values::Rhino_error::unsupported); })
        .and_then([&owner] { return values::present(owner.m_grips, values::Rhino_error::declined); })
        .and_then([&](CRhinoObjectGrips& held) { return indices.empty() ? std::expected<void, values::Rhino_error>{} : replace(held); });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_grips_commit(uint32_t document, const rhino_uuid* _Nullable objects, size_t count, rhino_grip_commit commit, rhino_rows ids) noexcept {
    return values::boundary(
        [objects, count, document, commit](const rhino_rows& receiver) {
            return values::require_main_thread()
                .and_then([&] { return values::build_from(commit_grips, values::enumerator_of(commit), values::elements_of(objects, count), values::document_of(document)); })
                .transform([&receiver](const std::vector<rhino_uuid>& made) { values::deliver(receiver, made); });
        },
        values::receiver_of(ids));
}

extern "C" rhino_status rhino_grips_drag(const rhino_grip_drag* drag) noexcept {
    return values::boundary(
        [](const rhino_grip_drag& stated) static {
            return values::build_from(
                [owner = stated.owner](const CRhinoObjectGrips& grips, const CRhinoViewport& viewport, const ON_Line& pointer, const ON_3dVector& delta, std::span<const std::int32_t> indices) {
                    return targets_of(grips, indices).and_then([&, serial = viewport.RuntimeSerialNumber()](const std::vector<Grip_target>& targets) {
                        return each_grip(owner, targets, [&](CRhinoGripObject& grip, const ON_3dPoint&) {
                            return values::present(CRhinoViewport::FromRuntimeSerialNumber(serial), values::Rhino_error::missing).transform([&](CRhinoViewport& view) {
                                grip.DragGrip(view, pointer, delta);
                            });
                        });
                    });
                },
                grips_of(stated.owner),
                viewport_at(stated.owner.document, stated.viewport),
                values::line_of(stated.pointer),
                values::check(std::bit_cast<ON_3dVector>(stated.delta)),
                values::elements_of(stated.grips, stated.count));
        },
        values::borrowed(drag));
}

extern "C" rhino_status rhino_grips_morph(rhino_object owner, const int32_t* _Nullable grips, size_t count, const void* morph) noexcept {
    return values::boundary(
        [grips, count, owner](
            const ON_SpaceMorph& source) { return values::elements_of(grips, count).and_then([&](std::span<const std::int32_t> indices) { return morph_grips(owner, indices, source); }); },
        values::borrowed(static_cast<const ON_SpaceMorph*>(morph)));
}

extern "C" rhino_status rhino_grips_morph_callback(rhino_object owner, const int32_t* _Nullable grips, size_t count, const rhino_grip_morph* morph) noexcept {
    return values::boundary(
        [grips, count, owner](const rhino_grip_morph& stated) {
            return values::all(values::require_main_thread(), values::require(stated.morph_point != nullptr, values::Rhino_error::invalid), values::valid(stated.tolerance))
                .and_then([&] { return values::elements_of(grips, count); })
                .and_then([&](std::span<const std::int32_t> indices) { return morph_grips(owner, indices, Callback_morph{stated}); });
        },
        values::borrowed(morph));
}

extern "C" rhino_status rhino_grips_delete(rhino_object owner, const int32_t* _Nullable grips, size_t count) noexcept {
    return values::boundary([grips, count, owner] { return values::build_from(delete_grips, object_at(owner), values::elements_of(grips, count)); });
}

extern "C" rhino_status rhino_cage_grip_read(rhino_object object, int32_t r, int32_t s, int32_t t, int32_t* grip) noexcept {
    return values::boundary(values::borrowed(grip), [=] {
        return grips_of(object)
            .and_then([=](const CRhinoObjectGrips& grips) { return values::present(grips.NurbsCageGrip(r, s, t), values::Rhino_error::declined); })
            .transform([](const CRhinoGripObject& found) static { return found.m_grip_index; });
    });
}

extern "C" rhino_status rhino_grip_cage_cv_indices_read(rhino_object owner, int32_t grip, rhino_rows indices) noexcept {
    return values::boundary(
        [owner, grip](const rhino_rows& receiver) {
            return grip_at(owner, grip).transform([&receiver](const CRhinoGripObject& target) {
                static_assert(
                    values::Same_layout<rhino_cage_cv_index, ON_3dex> && offsetof(rhino_cage_cv_index, j) == offsetof(ON_3dex, j) && offsetof(rhino_cage_cv_index, k) == offsetof(ON_3dex, k));
                ON_SimpleArray<ON_3dex> found;
                target.GetCageCVIndices(found);
                values::deliver(receiver, found);
            });
        },
        values::receiver_of(indices));
}

extern "C" rhino_status rhino_grip_mesh_vertex_read(rhino_object owner, int32_t grip, uint32_t* vertex) noexcept {
    return values::boundary(values::borrowed(vertex), [owner, grip] {
        return grip_at(owner, grip).and_then([](const CRhinoGripObject& target) static {
            const unsigned int index = target.MeshVertexIndex();
            return values::require(index != ON_UNSET_UINT_INDEX, values::Rhino_error::declined).transform([index] { return static_cast<std::uint32_t>(index); });
        });
    });
}

}
