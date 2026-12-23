#include "rhino/document/grips.h"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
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

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Grip_owner {
    rhino_uuid id;
    rhino_grip_owner revision;
};

struct Grip_position {
    std::uint32_t serial;
    ON_3dPoint original;
    ON_3dPoint current;
    ON_3dPoint target;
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

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto grips_of(const CRhinoObject& owner) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, values::Rhino_error> {
    return values::present(owner.IsDeleted() ? nullptr : owner.m_grips, values::Rhino_error::declined).and_then([&owner](CRhinoObjectGrips& grips) {
        return values::present(grips.m_owner_object == &owner ? &grips : nullptr, values::Rhino_error::mismatched);
    });
}

auto grip_at(const CRhinoObjectGrips& grips, std::int32_t index) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    return values::present(grips.m_grip_list.At(index), values::Rhino_error::out_of_range).and_then([](auto grip) static { return values::present(grip.get(), values::Rhino_error::missing); });
}

auto grip_at(const rhino_object& owner, std::int32_t index) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    return object_at(owner).and_then(grips_of).and_then([index](const CRhinoObjectGrips& grips) { return grip_at(grips, index); });
}

auto live_owner(std::uint32_t document, std::uint32_t serial) -> std::expected<std::reference_wrapper<const CRhinoObject>, values::Rhino_error> {
    const auto* const live = CRhinoObject::FromRuntimeSerialNumber(document, serial);
    return values::present(live != nullptr && !live->IsDeleted() && live->DocumentRuntimeSerialNumber() == document && CRhinoObject::FromId(document, live->ModelObjectId()) == live ? live : nullptr,
        values::Rhino_error::missing);
}

auto live_grip(std::uint32_t document, std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    const auto* const grip = CRhinoGripObject::Cast(CRhinoObject::FromRuntimeSerialNumber(document, serial));
    const auto* const owner = grip != nullptr && !grip->IsDeleted() ? grip->Owner() : nullptr;
    return values::present(owner != nullptr && !owner->IsDeleted() && owner->DocumentRuntimeSerialNumber() == document ? owner->m_grips : nullptr, values::Rhino_error::missing)
        .and_then([grip](const CRhinoObjectGrips& grips) {
            return grip_at(grips, grip->m_grip_index).and_then([grip](CRhinoGripObject& current) { return values::present(&current == grip ? &current : nullptr, values::Rhino_error::missing); });
        });
}

auto installed_grip(std::uint32_t document, std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoGripObject>, values::Rhino_error> {
    return values::require_main_thread().and_then([=] { return live_grip(document, serial); });
}

// --- [EDITING]

auto active_document(std::uint32_t document) -> std::expected<void, values::Rhino_error> {
    const auto* const active = RhinoApp().ActiveDoc();
    return values::require(active != nullptr && active->RuntimeSerialNumber() == document && !active->IsClosing(), values::Rhino_error::unsupported);
}

auto grip_revision(const CRhinoObject& owner, std::uint32_t grip = 0U) -> Grip_owner {
    return {.id = values::identity_of(owner).id, .revision = {.owner_serial = owner.RuntimeSerialNumber(), .grip_serial = grip}};
}

auto publishing_grips(std::uint32_t document, const Grip_owner& target) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, values::Rhino_error> {
    return live_owner(document, target.revision.owner_serial).and_then(grips_of).and_then([&](CRhinoObjectGrips& grips) {
        return target.revision.grip_serial == 0U ? values::present(&grips, values::Rhino_error::missing) : live_grip(document, target.revision.grip_serial).and_then([&](const CRhinoGripObject& grip) {
            return values::present(grip.Owner() == grips.m_owner_object ? &grips : nullptr, values::Rhino_error::mismatched);
        });
    });
}

auto publish_grips(std::uint32_t document, auto input, auto lookup, rhino_grip_commit commit, bool keep_stationary, const rhino_grip_prepare& prepare, std::vector<rhino_grip_update>& updates)
    -> std::expected<rhino_status, values::Rhino_error> {
    return values::all(values::enumerator_of(commit), values::require_main_thread())
        .and_then([&] { return active_document(document); })
        .and_then([&] { return input.and_then([&](auto rows) { return values::traverse(rows, std::bind_front(lookup, document)); }); })
        .transform([&](const std::vector<Grip_owner>& owners) {
            updates.reserve(owners.size());
            ON_2dexMap groups;
            ankerl::unordered_dense::map<std::uint32_t, std::size_t> installed;
            installed.reserve(owners.size());
            const auto update = [&](const Grip_owner& owner) {
                return publishing_grips(document, owner).and_then([&](const CRhinoObjectGrips& grips) -> std::expected<rhino_grip_update, values::Rhino_error> {
                    rhino_grip_update row{.owner = owner.id, .installed = {}, .owner_serial = owner.revision.owner_serial, .installed_serial = 0U};
                    return keep_stationary && !grips.m_bGripsMoved
                               ? std::expected<rhino_grip_update, values::Rhino_error>{row}
                               : values::require(grips.m_bGripsMoved, values::Rhino_error::declined)
                                     .and_then([&] {
                                         return values::present(
                                             RhinoUpdateGripOwner(grips.m_owner_object, commit != rhino_grip_commit_in_place, commit == rhino_grip_commit_grouped_copies ? &groups : nullptr),
                                             values::Rhino_error::declined);
                                     })
                                     .transform([&](const CRhinoObject& result) {
                                         row.installed = values::identity_of(result).id;
                                         row.installed_serial = result.RuntimeSerialNumber();
                                         return row;
                                     });
                });
            };
            return values::pooled_catch(std::identity{}, [&] {
                return values::status_of(values::each(owners, [&](const Grip_owner& owner) {
                    return (prepare.before_owner == nullptr ? std::expected<void, values::Rhino_error>{} : values::outcome_of(prepare.before_owner(prepare.context, owner.revision.owner_serial)))
                        .and_then([&] { return active_document(document); })
                        .and_then([&] {
                            const auto duplicate = installed.find(owner.revision.owner_serial);
                            return commit == rhino_grip_commit_in_place && duplicate != installed.end() ? std::expected<rhino_grip_update, values::Rhino_error>{updates[duplicate->second]}
                                                                                                        : update(owner);
                        })
                        .and_then([&](const rhino_grip_update& row) {
                            updates.push_back(row);
                            installed.try_emplace(owner.revision.owner_serial, updates.size() - 1UZ);
                            const bool copy = commit != rhino_grip_commit_in_place;
                            const bool same_id = std::bit_cast<ON_UUID>(row.installed) == std::bit_cast<ON_UUID>(row.owner);
                            return row.installed_serial == 0U ? std::expected<void, values::Rhino_error>{}
                                                              : values::all(live_owner(document, row.installed_serial),
                                                                    values::require(copy != same_id, values::Rhino_error::mismatched),
                                                                    copy ? values::all(live_owner(document, row.owner_serial)) : std::expected<void, values::Rhino_error>{});
                        });
                }));
            });
        });
}

auto edit_grips(auto&& targets, auto find, auto ready, auto edit) -> std::expected<void, values::Rhino_error> {
    return values::each(targets, [&](const auto& target) { return find(target).and_then([&](const CRhinoGripObject& grip) { return std::invoke(ready, grip, target); }); }).and_then([&] {
        return values::each(targets, [&](const auto& target) {
            return find(target).and_then([&](CRhinoGripObject& grip) { return std::invoke(ready, std::as_const(grip), target).and_then([&] { return std::invoke(edit, grip, target); }); });
        });
    });
}

auto with_indices(const rhino_object& owner, std::span<const std::int32_t> indices, auto use) -> std::expected<void, values::Rhino_error> {
    return object_at(owner).and_then(grips_of).and_then([&](const CRhinoObjectGrips& grips) {
        std::vector<std::uint32_t> serials;
        ankerl::unordered_dense::set<std::uint32_t> seen;
        serials.reserve(indices.size());
        seen.reserve(indices.size());
        return values::each(indices, [&](std::int32_t index) {
            return grip_at(grips, index).transform([&](const CRhinoGripObject& grip) {
                const auto serial = grip.RuntimeSerialNumber();
                serials.append_range(seen.insert(serial).second ? std::optional{serial} : std::nullopt);
            });
        }).and_then([&] { return std::invoke(use, serials); });
    });
}

auto drag_grips(std::uint32_t document, const rhino_uuid& viewport, const rhino_line& pointer, const rhino_vector& delta, std::span<const std::uint32_t> serials) {
    return values::build_from(
        [&](const CRhinoViewport& view, const ON_Line& ray, const ON_3dVector& displacement) {
            return edit_grips(
                serials,
                std::bind_front(live_grip, document),
                [](const CRhinoGripObject&, std::uint32_t) static -> std::expected<void, values::Rhino_error> { return {}; },
                [&, viewport_serial = view.RuntimeSerialNumber()](CRhinoGripObject& grip, std::uint32_t) {
                    return values::present(CRhinoViewport::FromRuntimeSerialNumber(viewport_serial), values::Rhino_error::missing).transform([&](CRhinoViewport& live) {
                        grip.DragGrip(live, ray, displacement);
                    });
                });
        },
        viewport_at(document, viewport),
        values::line_of(pointer),
        values::check(std::bit_cast<ON_3dVector>(delta)));
}

auto morph_grips(std::uint32_t document, std::span<const std::uint32_t> serials, const ON_SpaceMorph& morph) {
    return values::traverse(serials, [document](std::uint32_t serial) {
        return live_grip(document, serial).transform([serial](const CRhinoGripObject& grip) {
            return Grip_position{.serial = serial, .original = grip.GripBasePoint(), .current = grip.GripLocation(), .target = {}};
        });
    }).and_then([&](std::vector<Grip_position> positions) {
        return values::each(positions, [&morph](Grip_position& held) {
            return values::check(morph.MorphPoint(held.original)).transform([&held](const ON_3dPoint& location) { held.target = location; });
        }).and_then([&] {
            return edit_grips(
                positions,
                [document](const Grip_position& position) { return live_grip(document, position.serial); },
                [](const CRhinoGripObject& grip, const Grip_position& position) static {
                    return values::require(grip.GripBasePoint() == position.original && grip.GripLocation() == position.current, values::Rhino_error::mismatched);
                },
                [](CRhinoGripObject& grip, const Grip_position& position) static -> std::expected<void, values::Rhino_error> {
                    grip.MoveGrip(position.target);
                    return {};
                });
        });
    });
}

auto delete_grips(const CRhinoObject& owner, std::span<const std::int32_t> indices) -> std::expected<void, values::Rhino_error> {
    const auto replace = [&](CRhinoObjectGrips& held) {
        auto unique = indices | std::ranges::to<std::vector>();
        std::ranges::sort(unique);
        unique.erase(std::ranges::unique(unique).begin(), unique.end());
        const auto id = owner.ModelObjectId();
        const auto document = owner.DocumentRuntimeSerialNumber();
        const auto serial = owner.RuntimeSerialNumber();
        const auto* const enabler = owner.GripsEnabler();
        return values::each(unique, [&held](std::int32_t index) {
            return values::all(grip_at(held, index));
        }).and_then([&unique] {
              return values::simple_array_of(unique);
          }).and_then([&](ON_SimpleArray<int> deleting) {
            const CRhinoKeepKinkySurfaces keep_kinks;
            const auto anchor = grip_at(held, unique.front()).transform(&CRhinoObject::RuntimeSerialNumber);
            std::unique_ptr<CRhinoObject> staged{held.DeleteGrips(deleting)};
            const auto replace_if_current = [&](const CRhinoObject& live, const CRhinoGripObject& grip) {
                return values::require(staged && grip.Owner() == &live && is_editable(live) && is_grip_replaceable(live), values::Rhino_error::declined).and_then([&] {
                    const auto revision = staged->RuntimeSerialNumber();
                    staged->Attributes().m_uuid = id;
                    const bool copy_history = live.CopyHistoryOnReplace();
                    const auto restore = boost::scope::make_scope_exit([&] noexcept {
                        values::contain([&] {
                            std::ranges::for_each(
                                values::borrowed(CRhinoObject::FromRuntimeSerialNumber(document, serial)), [copy_history](const CRhinoObject& prior) { prior.SetCopyHistoryOnReplace(copy_history); });
                        });
                    });
                    live.SetCopyHistoryOnReplace(true);
                    return values::require(live.Document()->ReplaceObject(CRhinoObjRef{&live}, staged.get()), values::Rhino_error::declined).and_then([&] {
                        auto* const installed = staged.release();
                        return live_owner(document, revision)
                            .and_then([&](const CRhinoObject& current) {
                                return values::require(&current == installed && current.ModelObjectId() == id, values::Rhino_error::mismatched).transform([&] {
                                    std::ranges::for_each(values::borrowed(current.GripsOn() == 0 ? installed : nullptr),
                                        [enabler](CRhinoObject& bare) { enabler != nullptr ? enabler->TurnOnGrips(&bare) : bare.EnableGrips(true); });
                                });
                            })
                            .and_then([&] { return values::all(live_owner(document, revision)); });
                    });
                });
            };
            return values::build_from(replace_if_current, live_owner(document, serial), anchor.and_then(std::bind_front(live_grip, document)));
        });
    };
    return values::require(is_editable(owner), values::Rhino_error::declined)
        .and_then([&owner] { return values::require(is_grip_replaceable(owner), values::Rhino_error::unsupported); })
        .and_then([&owner] { return grips_of(owner); })
        .and_then([&](CRhinoObjectGrips& held) { return indices.empty() ? std::expected<void, values::Rhino_error>{} : replace(held); });
}

}

extern "C" rhino_status rhino_grips_commit(uint32_t document, const rhino_uuid* _Nullable objects, size_t count, rhino_grip_commit commit, rhino_rows installed) noexcept {
    return values::boundary(
        [objects, count, document, commit](const rhino_rows& receiver) {
            std::vector<rhino_grip_update> updates;
            std::vector<rhino_uuid> ids;
            const auto lookup = [](std::uint32_t serial, const rhino_uuid& id) static {
                return values::object_of({.document = serial, .id = id}).transform([](const CRhinoObject& owner) static { return grip_revision(owner); });
            };
            const auto input = values::elements_of(objects, count).transform([&](std::span<const rhino_uuid> rows) {
                ids.reserve(rows.size());
                return rows;
            });
            return publish_grips(document, input, lookup, commit, false, {}, updates).and_then(values::outcome_of).transform([&] {
                std::ranges::transform(updates, std::back_inserter(ids), &rhino_grip_update::installed);
                values::deliver(receiver, ids);
            });
        },
        values::receiver_of(installed));
}

extern "C" rhino_status rhino_grips_publish(uint32_t document,
    const rhino_grip_owner* _Nullable owners,
    size_t count,
    rhino_grip_commit commit,
    bool keep_stationary,
    rhino_grip_prepare prepare,
    rhino_status* stopped,
    rhino_rows updates) noexcept {
    return values::boundary(
        values::borrowed(stopped),
        [=](const rhino_rows& receiver) {
            std::vector<rhino_grip_update> changes;
            const auto lookup = [](std::uint32_t serial, const rhino_grip_owner& revision) static {
                return live_owner(serial, revision.owner_serial).transform([&](const CRhinoObject& owner) { return grip_revision(owner, revision.grip_serial); });
            };
            return publish_grips(document, values::elements_of(owners, count), lookup, commit, keep_stationary, prepare, changes).transform([&](rhino_status result) {
                values::deliver(receiver, changes);
                return result;
            });
        },
        values::receiver_of(updates));
}

extern "C" rhino_status rhino_grips_drag(const rhino_grip_drag* drag) noexcept {
    return values::boundary(
        [](const rhino_grip_drag& stated) static {
            return values::elements_of(stated.grips, stated.count).and_then([&](std::span<const std::int32_t> indices) {
                return with_indices(
                    stated.owner, indices, [&](std::span<const std::uint32_t> serials) { return drag_grips(stated.owner.document, stated.viewport, stated.pointer, stated.delta, serials); });
            });
        },
        values::borrowed(drag));
}

extern "C" rhino_status rhino_grips_drag_serials(uint32_t document, rhino_uuid viewport, rhino_line pointer, rhino_vector delta, const uint32_t* _Nullable grips, size_t count) noexcept {
    return values::boundary([=] { return values::elements_of(grips, count).and_then(std::bind_front(drag_grips, document, viewport, pointer, delta)); });
}

extern "C" rhino_status rhino_grips_morph(rhino_object owner, const int32_t* _Nullable grips, size_t count, const void* morph) noexcept {
    return values::boundary(
        [grips, count, owner](const ON_SpaceMorph& source) {
            return values::elements_of(grips, count).and_then([&](std::span<const std::int32_t> indices) {
                return with_indices(owner, indices, [&](std::span<const std::uint32_t> serials) { return morph_grips(owner.document, serials, source); });
            });
        },
        values::borrowed(static_cast<const ON_SpaceMorph*>(morph)));
}

extern "C" rhino_status rhino_grips_morph_callback(rhino_object owner, const int32_t* _Nullable grips, size_t count, const rhino_grip_morph* morph) noexcept {
    return values::boundary(
        [grips, count, owner](const rhino_grip_morph& stated) {
            return values::all(values::require(stated.morph_point != nullptr, values::Rhino_error::invalid), values::valid(stated.tolerance))
                .and_then([&] { return values::elements_of(grips, count); })
                .and_then([&](std::span<const std::int32_t> indices) {
                    return with_indices(owner, indices, [&](std::span<const std::uint32_t> serials) { return morph_grips(owner.document, serials, Callback_morph{stated}); });
                });
        },
        values::borrowed(morph));
}

extern "C" rhino_status rhino_grips_delete(rhino_object owner, const int32_t* _Nullable grips, size_t count) noexcept {
    return values::boundary([grips, count, owner] { return values::build_from(delete_grips, object_at(owner), values::elements_of(grips, count)); });
}

// --- [CONTROL_POINTS]

namespace {

auto cv_at(const rhino_object& owner, rhino_grip_cv kind, const rhino_cage_cv_index& index) -> std::expected<std::reference_wrapper<const CRhinoGripObject>, values::Rhino_error> {
    return object_at(owner).and_then(grips_of).and_then([&](const CRhinoObjectGrips& grips) {
        const auto present = [](const CRhinoGripObject* _Nullable grip) static { return values::present(grip, values::Rhino_error::declined); };
        switch (kind) {
        case rhino_grip_cv_curve:
            return present(grips.NurbsCurveGrip(index.i));
        case rhino_grip_cv_surface:
            return present(grips.NurbsSurfaceGrip(index.i, index.j));
        case rhino_grip_cv_cage:
            return present(grips.NurbsCageGrip(index.i, index.j, index.k));
        case rhino_grip_cv_mesh: {
            const auto vertex = static_cast<unsigned int>(index.i);
            auto matches = grips.m_grip_list | std::views::filter([vertex](const CRhinoGripObject* grip) { return grip != nullptr && grip->MeshVertexIndex() == vertex; });
            const auto found = matches.begin();
            return present(found == matches.end() ? nullptr : *found).and_then([&](const CRhinoGripObject& grip) {
                return values::require(std::next(found) == matches.end(), values::Rhino_error::mismatched).transform([&grip] { return std::cref(grip); });
            });
        }
        }
        std::unreachable();
    });
}

}

extern "C" rhino_status rhino_cage_grip_read(rhino_object object, int32_t r, int32_t s, int32_t t, int32_t* grip) noexcept {
    return values::boundary(
        values::borrowed(grip), [=] { return cv_at(object, rhino_grip_cv_cage, {.i = r, .j = s, .k = t}).transform([](const CRhinoGripObject& found) static { return found.m_grip_index; }); });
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

extern "C" rhino_status rhino_grip_cv_find(rhino_object owner, rhino_grip_cv kind, rhino_cage_cv_index index, uint32_t* serial) noexcept {
    return values::boundary(values::borrowed(serial), [=] {
        return values::all(values::enumerator_of(kind), values::require(index.i >= 0 && index.j >= 0 && index.k >= 0, values::Rhino_error::out_of_range))
            .and_then([&] { return cv_at(owner, kind, index); })
            .transform(&CRhinoObject::RuntimeSerialNumber);
    });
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

extern "C" rhino_status rhino_grip_transform_read(uint32_t document, uint32_t grip, rhino_grip_transform* transform) noexcept {
    return values::boundary(values::borrowed(transform), [=] {
        return installed_grip(document, grip).transform([](const CRhinoGripObject& live) static {
            ON_Xform value{ON_Xform::IdentityTransformation};
            const bool full = live.GetGripPointXform(value);
            return rhino_grip_transform{.value = std::bit_cast<rhino_xform>(value), .full = full};
        });
    });
}

extern "C" rhino_status rhino_grip_transform_watch(uint32_t document, uint32_t grip, bool enabled) noexcept {
    return values::boundary([=] { return installed_grip(document, grip).transform([&](CRhinoGripObject& live) { live.EnableGetGripPointXform(enabled); }); });
}

}
