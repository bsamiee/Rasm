#include "grips.h"

#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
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
#include "rhino/threads.hpp"
#include "rhino/viewport/displays.hpp"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::each;
using data::outcomes::require;

namespace rhino::document {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto grips_of(const CRhinoObject& owner) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, values::Rhino_error> {
    return data::outcomes::present(owner.IsDeleted() ? nullptr : owner.m_grips, values::Rhino_error::declined).and_then([&owner](CRhinoObjectGrips& grips) {
        return data::outcomes::present(grips.m_owner_object == &owner ? &grips : nullptr, values::Rhino_error::mismatched);
    });
}

auto grip_at(const CRhinoObjectGrips& grips, std::int32_t index) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    return data::outcomes::present(grips.m_grip_list.At(index), values::Rhino_error::out_of_range).and_then([](auto grip) static {
        return data::outcomes::present(grip.get(), values::Rhino_error::missing);
    });
}

auto live_grip(std::uint32_t document, std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    const auto* const grip = CRhinoGripObject::Cast(CRhinoObject::FromRuntimeSerialNumber(document, serial));
    const auto* const owner = grip != nullptr && !grip->IsDeleted() ? grip->Owner() : nullptr;
    return data::outcomes::present(owner != nullptr && !owner->IsDeleted() && owner->DocumentRuntimeSerialNumber() == document ? owner->m_grips : nullptr, values::Rhino_error::missing)
        .and_then([grip](const CRhinoObjectGrips& grips) {
            return grip_at(grips, grip->m_grip_index).and_then([grip](CRhinoGripObject& current) {
                return data::outcomes::present(&current == grip ? &current : nullptr, values::Rhino_error::missing);
            });
        });
}

auto installed_grip(std::uint32_t document, std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    return values::require_main_thread().and_then([=] { return live_grip(document, serial); });
}

auto subd_component_of(const CRhinoGripObject& grip) -> unsigned int { return grip.SubDComponentPtr().ComponentId(); }

// --- [EDITING]

auto drag_grips(std::uint32_t document, const rhino_uuid& viewport, const rhino_line& pointer, const rhino_vector& delta, std::span<const std::uint32_t> serials, std::int32_t& refused) {
    return build_from(
        [&](const CRhinoViewport& view, const ON_Line& ray, const ON_3dVector& displacement) {
            const auto drag = [&, viewport_serial = view.RuntimeSerialNumber()](std::uint32_t serial) {
                return build_from([&](CRhinoGripObject& grip, CRhinoViewport& live) { grip.DragGrip(live, ray, displacement); },
                    live_grip(document, serial),
                    data::outcomes::present(CRhinoViewport::FromRuntimeSerialNumber(viewport_serial), values::Rhino_error::missing));
            };
            return each(
                serials, [document](std::uint32_t serial) { return all(live_grip(document, serial)); }, values::naming(refused))
                .and_then([&] { return each(serials, drag, values::naming(refused)); });
        },
        viewport::viewport_at(document, viewport),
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

// --- [CONTROL_POINTS]

namespace {

auto cv_at(const CRhinoObjectGrips& grips, const rhino_grip_cv& cv) -> std::expected<std::reference_wrapper<const CRhinoGripObject>, values::Rhino_error> {
    const auto present = [](const CRhinoGripObject* _Nullable grip) static { return data::outcomes::present(grip, values::Rhino_error::declined); };
    const auto only = [&](auto identify) {
        auto matches =
            grips.m_grip_list | std::views::filter([&, id = static_cast<unsigned int>(cv.i)](const CRhinoGripObject* grip) { return grip != nullptr && std::invoke(identify, *grip) == id; });
        const auto found = matches.begin();
        return present(found == matches.end() ? nullptr : *found).and_then([&](const CRhinoGripObject& grip) {
            return require(std::next(found) == matches.end(), values::Rhino_error::mismatched).transform([&grip] { return std::cref(grip); });
        });
    };
    switch (cv.kind) {
    case rhino_grip_cv_kind_curve:
        return present(grips.NurbsCurveGrip(cv.i));
    case rhino_grip_cv_kind_surface:
        return present(grips.NurbsSurfaceGrip(cv.i, cv.j));
    case rhino_grip_cv_kind_cage:
        return present(grips.NurbsCageGrip(cv.i, cv.j, cv.k));
    case rhino_grip_cv_kind_mesh:
        return only(&CRhinoGripObject::MeshVertexIndex);
    case rhino_grip_cv_kind_subd:
        return cv.i == 0 ? present(nullptr) : only(subd_component_of);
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
            .and_then([&] { return object_at(owner); })
            .and_then(grips_of)
            .and_then([&cv](const CRhinoObjectGrips& grips) { return cv_at(grips, cv); })
            .transform(&CRhinoObject::RuntimeSerialNumber);
    });
}

extern "C" rhino_status rhino_grip_cvs_read(uint32_t document, uint32_t grip, rhino_rows cvs) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) { return installed_grip(document, grip).transform([&receiver](const CRhinoGripObject& live) { values::deliver(receiver, cvs_of(live)); }); },
        values::receiver_of(cvs));
}

extern "C" rhino_status rhino_grip_neighbors_read(uint32_t document, uint32_t grip, bool wrap, rhino_rows neighbors) noexcept {
    return values::boundary(
        [=](const rhino_rows& receiver) {
            return installed_grip(document, grip).transform([&](const CRhinoGripObject& live) {
                ON_SimpleArray<CRhinoGripObject*> adjacent;
                live.GetNeighborGrips(adjacent, wrap);
                values::deliver(receiver, adjacent | std::views::filter([](const CRhinoGripObject* item) static {
                    return item != nullptr && !item->IsDeleted();
                }) | std::views::transform([](const CRhinoGripObject* item) static {
                    return item->RuntimeSerialNumber();
                }) | std::ranges::to<std::vector>());
            });
        },
        values::receiver_of(neighbors));
}

// --- [TRANSFORMS]

extern "C" rhino_status rhino_grip_xform_read(uint32_t document, uint32_t grip, rhino_grip_xform* xform) noexcept {
    return values::boundary(borrowed(xform), [=] {
        return installed_grip(document, grip).transform([](const CRhinoGripObject& live) static {
            ON_Xform value{ON_Xform::IdentityTransformation};
            const bool full = live.GetGripPointXform(value);
            return rhino_grip_xform{.value = std::bit_cast<rhino_xform>(value), .full = full, .reserved = {}};
        });
    });
}

extern "C" rhino_status rhino_grip_xform_enable(uint32_t document, uint32_t grip, bool enabled) noexcept {
    return values::boundary([=] { return installed_grip(document, grip).transform([&](CRhinoGripObject& live) { live.EnableGetGripPointXform(enabled); }); });
}

}
