#include "rhino/interactive/hosts/grips.hpp"

#include <ankerl/unordered_dense.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/interactive/gestures/constraints.hpp"
#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/hosts/attachments.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::hosts {

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

class Defined_grips;

class Defined_grip final : public CRhinoGripObject {
public:
    Defined_grip(Defined_grips& owner, int index, std::uint32_t part, std::uint64_t id);
    Defined_grip(Defined_grip&&) = delete("owner's grip list holds each grip by address");
    auto operator=(Defined_grip&&) -> Defined_grip& = delete("owner's grip list holds each grip by address");
    ~Defined_grip() override = default;

    auto part() const noexcept -> std::uint32_t { return part_; }

    auto id() const noexcept -> std::uint64_t { return id_; }

    auto xform() const -> ON_Xform {
        ON_Xform moved = ON_Xform::IdentityTransformation;
        GetGripPointXform(moved);
        return moved;
    }

    auto axes(const ON_Plane& plane) -> void { SetGripDirections(CRhinoGripDirections{.m_X = plane.xaxis, .m_Y = plane.yaxis, .m_Z = plane.zaxis}); }

    auto AddDragConstraints(CRhinoGetPoint& getter) const -> bool override;

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override;

private:
    Defined_grips& owner_;
    std::uint32_t part_;
    std::uint64_t id_;
};

class Defined_grips final : public CRhinoObjectGrips {
public:
    // --- [PARTS]

    static auto holds(const scene::Rows& rows, std::uint32_t part) -> bool { return part < rows.parts.size() && rows.parts[part].input.kind == rhino_input_kind_hold; }

    auto access() const -> std::optional<scene::List_access> { return scene::access_of(binding_.display, binding_.list); }

    auto part_of(const scene::List& list, const Defined_grip& grip) const -> std::optional<std::uint32_t> {
        const auto part = list.defined == defined_ ? std::optional{grip.part()} : list.rows->part_index(grip.id());
        return part && holds(*list.rows, *part) ? part : std::nullopt;
    }

    auto UpdateMesh(ON::mesh_type) -> void override { UpdateWidgetGeometry(); }

    auto UpdateWidgetGeometry() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        values::contain([this, now] {
            const auto changed = [this](const scene::List_access& shown) { return m_bNewLocation || (held_.empty() && shown.list->revision != revision_); };
            std::ranges::for_each(access() | std::views::filter(changed), [&](const scene::List_access& shown) { m_bNewLocation ? follow(shown.list, now) : place(*shown.list, now); });
        });
    }

private:
    static auto holds_of(const scene::Rows& rows) {
        return scene::indices_of(rows.parts) | std::views::filter([&rows](std::uint32_t part) { return holds(rows, part); });
    }

    auto live(this auto& self [[clang::lifetimebound]], const scene::List& list) {
        return self.grips_
               | std::views::transform([&self, &list](auto& grip) { return self.part_of(list, grip).transform([&](std::uint32_t part) { return std::pair{std::ref(grip), part}; }); })
               | std::views::join;
    }

    auto stale(const scene::List& list) const -> bool {
        return list.defined != defined_ && !std::ranges::equal(grips_, holds_of(*list.rows), [&](const Defined_grip& grip, std::uint32_t part) { return part_of(list, grip) == part; });
    }

    static auto axes_of(const scene::Reader& reader, const rhino_motion& motion) -> std::optional<ON_Plane> {
        auto plane = scene::moves_plane(motion) && motion.kind != rhino_motion_kind_scale
                         ? scene::plane_at([&](std::size_t at) { return reader.value(motion.components.first + static_cast<std::uint32_t>(at)); })
                     : motion.kind == rhino_motion_kind_outward ? scene::station_of(reader, motion)
                                                                : scene::frame_at(reader, motion.plane, motion.origin);
        const auto align = [&] {
            std::array<ON_3dPoint, 1> points{};
            std::array<ON_3dVector, 1> tangents{};
            scene::sample(reader, motion.rail, std::array{reader.value(motion.components.first)}, points, tangents);
            const auto rotate = [&] {
                ON_Xform adapted;
                adapted.Rotation(plane.xaxis, tangents.front(), plane.origin);
                return plane.Transform(adapted);
            };
            return tangents.front().IsNotZero() && rotate();
        };
        return plane.IsValid() && (motion.kind != rhino_motion_kind_along || align()) ? std::optional{plane} : std::nullopt;
    }

    auto place(scene::List& list, scene::Clock::time_point now) -> void {
        scene::Evaluation& evaluation = scene::viewless(list, now);
        std::ranges::for_each(live(list), [&](const auto& bound) {
            auto [target, part] = bound;
            auto& grip = target.get();
            grip.m_base_point = evaluation.placements[part].frame.origin;
            grip.SetPoint(grip.m_base_point);
            const scene::Reader reader{list, evaluation, part};
            const auto motions = scene::drag_motions(*list.rows, part);
            auto frames = motions | std::views::transform([&](const rhino_motion& motion) { return axes_of(reader, motion); }) | std::views::join;
            const auto first = frames.begin();
            grip.axes(first == frames.end() ? ON_Plane::World_xy : *first);
        });
        revision_ = list.revision;
        const auto rebuild = values::borrowed(stale(list) ? this : nullptr);
        std::ranges::for_each(rebuild, [now](const Defined_grips& grips) { values::post(std::bind_front(&Defined_grips::renew, std::weak_ptr{grips.self_}, now)); });
    }

    static auto renew(const std::weak_ptr<Defined_grips* const>& self, scene::Clock::time_point now) -> void {
        const auto alive = self.lock();
        const auto idle =
            values::borrowed(alive ? *alive : nullptr).and_then([](Defined_grips& grips) { return values::borrowed(grips.m_owner_object != nullptr && grips.held_.empty() ? &grips : nullptr); });
        const auto replaced = idle.and_then(
            [](Defined_grips& grips) { return grips.access().and_then([&grips](const scene::List_access& shown) { return values::borrowed(grips.stale(*shown.list) ? &grips : nullptr); }); });
        std::ranges::for_each(replaced, [now](Defined_grips& grips) {
            ON_SimpleArray<CRhinoGripStatus> saved;
            grips.GetGripStatus(saved);
            auto states = std::views::zip_transform([](const Defined_grip& grip, const CRhinoGripStatus& status) { return std::pair{grip.id(), status}; }, grips.grips_, saved)
                          | std::views::filter([](const auto& row) { return row.first != 0U; })
                          | std::ranges::to<ankerl::unordered_dense::map<std::uint64_t, CRhinoGripStatus>>();
            return install(*grips.m_owner_object, grips.m_grips_id, grips.binding_, now).transform([&](Defined_grips& replacement) { replacement.inherit(states); });
        });
    }

    auto inherit(const ankerl::unordered_dense::map<std::uint64_t, CRhinoGripStatus>& saved) -> void {
        ON_SimpleArray<CRhinoGripStatus> status;
        GetGripStatus(status);
        std::ranges::for_each(std::views::zip(grips_, status), [&](auto&& row) {
            auto&& [grip, current] = row;
            const auto prior = saved.find(grip.id());
            std::ranges::for_each(values::borrowed(prior == saved.end() ? nullptr : &prior->second), [&](const CRhinoGripStatus& previous) { current = previous; });
        });
        SetGripStatus(status);
        std::ranges::for_each(access(), [](const scene::List_access& shown) { scene::redraw(*shown.list); });
    }

    auto drawn(const CRhinoDrawGripsSettings& settings) const -> std::optional<scene::List_access> {
        const bool moving = !held_.empty() || m_bNewLocation;
        return (moving ? settings.m_bDrawDynamicStuff : settings.m_bDrawStaticStuff) ? access() : std::nullopt;
    }

    // --- [LIFETIME]

    Grip_binding binding_;
    std::deque<Defined_grip> grips_;
    ankerl::unordered_dense::map<std::uint32_t, gestures::Hold> held_;
    std::optional<std::pair<unsigned int, unsigned int>> drag_;
    std::uint64_t defined_{};
    std::uint64_t revision_{};
    std::shared_ptr<Defined_grips* const> self_{std::make_shared<Defined_grips* const>(this)};

public:
    Defined_grips(const ON_UUID& id, Grip_binding binding, scene::Clock::time_point now)
        : CRhinoObjectGrips{CRhinoGripObject::custom_nodragline_grip}, binding_{std::move(binding)} {
        m_grips_id = id;
        std::ranges::for_each(access(), [&](const scene::List_access& shown) {
            const auto& rows = *shown.list->rows;
            defined_ = shown.list->defined;
            std::ranges::for_each(holds_of(rows), [&](std::uint32_t part) { m_grip_list.Append(&grips_.emplace_back(*this, m_grip_list.Count(), part, rows.parts[part].id)); });
            place(*shown.list, now);
        });
        std::ranges::for_each(values::borrowed(binding_.registration.lock().get()), [this](Grips& state) { state.register_grips(*this, binding_.token); });
    }

    ~Defined_grips() override {
        const scene::Clock::time_point now = scene::Clock::now();
        values::contain([&] {
            std::ranges::for_each(values::borrowed(binding_.registration.lock().get()), [this](Grips& state) { state.unregister_grips(*this); });
            cancel(now);
        });
    }

    static auto install(const CRhinoObject& object, const ON_UUID& id, Grip_binding binding, scene::Clock::time_point now)
        -> std::expected<std::reference_wrapper<Defined_grips>, values::Rhino_error> {
        auto grips = std::make_unique<Defined_grips>(id, std::move(binding), now);
        return values::require(const_cast<CRhinoObject&>(object).EnableCustomGrips(grips.get()), values::Rhino_error::declined).transform([&grips] { return std::ref(*grips.release()); });
    }

    // --- [DRAWING]

    auto Draw(CRhinoDrawGripsSettings& settings) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        values::contain([&] {
            std::ranges::for_each(drawn(settings), [&](const scene::List_access& shown) {
                auto& list = *shown.list;
                std::ranges::for_each(values::borrowed(held_.empty() && !m_bNewLocation && list.revision != revision_ ? &list : nullptr), [&](scene::List& changed) { place(changed, now); });
                std::ranges::for_each(live(list), [&](const auto& bound) {
                    const auto [target, part] = bound;
                    const auto& grip = target.get();
                    const CRhinoGripStatus* const status = settings.m_grip_status.At(grip.m_grip_index);
                    const scene::Mark_state marked = status == nullptr ? scene::Mark_state{.hidden = grip.IsHidden()}
                                                                       : scene::Mark_state{
                                                                             .selected = status->m_bHighlighted,
                                                                             .locked = status->m_bLocked,
                                                                             .hidden = !status->IsVisible(),
                                                                             .tint = status->m_bAffectedBySoftTransform ? std::optional{settings.m_soft_transform_color} : std::nullopt
                                                                         };
                    scene::mark(list, part, marked);
                });
                shown.draw(settings.m_dp, {.inputs = binding_.inputs}, now);
            });
        });
    }

    auto NeighborGrip(int index, int dr, int ds, int dt, bool wrap) const -> CRhinoGripObject* override {
        const auto now = scene::Clock::now();
        return ds == 0 && dt == 0 && dr != 0 ? values::contain(std::array<CRhinoGripObject*, 1>{}, [&] { return adjacent_to(index, wrap, now, dr); }).front() : nullptr;
    }

    auto GetNeighborGrips(int index, ON_SimpleArray<CRhinoGripObject*>& neighbors, bool wrap) const -> int override {
        const auto now = scene::Clock::now();
        return values::contain(0, [&] {
            const int first = neighbors.Count();
            const auto adjacent = adjacent_to(index, wrap, now, -1, 1);
            std::ranges::for_each(adjacent | std::views::filter([&neighbors](CRhinoGripObject* grip) { return grip != nullptr && neighbors.Search(grip) < 0; }),
                [&neighbors](CRhinoGripObject* grip) { neighbors.Append(grip); });
            return neighbors.Count() - first;
        });
    }

    auto DeleteGrips(ON_SimpleArray<int>& deleted) -> CRhinoObject* override {
        return values::contain(std::unique_ptr<CRhinoObject>{}, [&] {
            const values::Protected_region region;
            return access()
                .and_then([&](const scene::List_access& shown) {
                    const auto valid = [&](int index) { return index >= 0 && std::cmp_less(index, grips_.size()); };
                    return shown.list->pending || stale(*shown.list) || !std::ranges::all_of(deleted, valid) ? std::nullopt : std::optional{shown};
                })
                .transform([&](const scene::List_access& shown) {
                    const auto parts = deleted | std::views::transform([&](int index) { return grips_[static_cast<std::size_t>(index)].part(); }) | std::ranges::to<std::vector>();
                    std::unique_ptr<CRhinoObject> replacement;
                    const auto accepted = !parts.empty() && m_owner_object != nullptr
                                          && shown.list->registration.ask(rhino_display_event{
                                              .values = nullptr,
                                              .text = {},
                                              .replacement = std::out_ptr<void*>(replacement),
                                              .value_count = 0U,
                                              .xform = {},
                                              .point = {},
                                              .object = values::identity_of(*m_owner_object),
                                              .component = {},
                                              .edit = 0U,
                                              .kind = rhino_display_event_kind_grips_deleted,
                                              .held = std::numeric_limits<std::uint32_t>::max(),
                                              .parts = parts.data(),
                                              .part_count = parts.size(),
                                              .scrubbed = nullptr
                                          });
                    return accepted ? std::move(replacement) : nullptr;
                })
                .value_or(nullptr);
        }).release();
    }

    // --- [DRAGGING]

    auto begin(const Defined_grip& grip, CRhinoGetPoint& getter, scene::Clock::time_point now) -> bool {
        const bool continuing = drag_ && drag_->first == getter.SerialNumber();
        return continuing || begin_drag(grip, getter, now);
    }

private:
    auto begin_drag(const Defined_grip& grip, CRhinoGetPoint& getter, scene::Clock::time_point now) -> bool {
        cancel(now);
        const auto viewport = viewport_of(getter);
        const auto shown = access();
        const auto part = shown ? part_of(*shown->list, grip) : std::nullopt;
        return values::require(part && viewport && !shown->list->pending, values::Rhino_error::missing)
            .and_then([&] { return gestures::pointer_at(*viewport, grip.GripLocation(), getter, now); })
            .and_then([&](const gestures::Pointer& at) { return gestures::press(shown->list, *part, at, viewport->DocumentRuntimeSerialNumber(), *viewport); })
            .and_then([&](gestures::Hold pressed) {
                const gestures::Settings& settings = pressed->drag->settings;
                return gestures::apply(settings, getter).transform([&] {
                    const auto excluded = settings.excluded.and_then([](const CRhinoObjRef& reference) { return values::borrowed(reference.Object()); }).or_else([&grip] {
                        return values::borrowed<const CRhinoObject>(grip.Owner());
                    });
                    std::ranges::for_each(excluded, [&getter](const CRhinoObject& object) { getter.ProhibitObjectSnap(&object); });
                    drag_ = std::pair{getter.SerialNumber(), viewport->RuntimeSerialNumber()};
                    held_.try_emplace(*part, std::move(pressed));
                });
            })
            .has_value();
    }

public:
    auto Reset() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        values::contain([this, now] {
            cancel(now);
            CRhinoObjectGrips::Reset();
        });
    }

    auto ResetMeshes() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        values::contain([this, now] {
            cancel(now);
            CRhinoObjectGrips::ResetMeshes();
        });
    }

    auto NewObject() -> CRhinoObject* override {
        const scene::Clock::time_point now = scene::Clock::now();
        return values::contain(std::unique_ptr<CRhinoObject>{}, [this, now] {
            const values::Protected_region region;
            return finish_new_object(now);
        }).release();
    }

private:
    auto adjacent_to(int index, bool wrap, scene::Clock::time_point now, std::same_as<int> auto... directions) const -> std::array<CRhinoGripObject*, sizeof...(directions)> {
        struct Rail_position {
            double parameter;
            int grip;
        };

        const auto slot = static_cast<std::size_t>(index);
        const auto shown = index >= 0 && std::cmp_less(index, grips_.size()) ? access() : std::nullopt;
        const auto around = [&](const scene::List_access& held) {
            scene::List& list = *held.list;
            const scene::Rows& rows = *list.rows;
            const auto along = [&rows](std::uint32_t part) {
                const auto motions = scene::drag_motions(rows, part);
                const auto found = std::ranges::find(motions, rhino_motion_kind_along, &rhino_motion::kind);
                return values::borrowed(found == motions.end() ? nullptr : &*found);
            };
            const auto target = part_of(list, grips_[slot]);
            return target.and_then(along).and_then([&](const rhino_motion& motion)->std::optional<std::array<CRhinoGripObject*, sizeof...(directions)>> {
                const rhino_rail& rail = rows.rails[motion.rail];
                const auto position = [&](const auto& bound) -> std::optional<Rail_position> {
                    const auto [grip, part] = bound;
                    const auto next = along(part);
                    return next && !grip.get().IsHidden() && scene::same(rows, rail, rows.rails[next->rail])
                               ? std::optional{Rail_position{.parameter = list.values[next->components.first].current, .grip = grip.get().m_grip_index}}
                               : std::nullopt;
                };
                auto ordered = live(list) | std::views::transform(position) | std::views::join | std::ranges::to<std::vector>();
                std::ranges::sort(ordered, {}, [](const Rail_position& row) { return std::pair{row.parameter, row.grip}; });
                const auto at = std::ranges::find(ordered, index, &Rail_position::grip);
                const auto count = std::ssize(ordered);
                const auto neighbors = [&] {
                    const auto offset = at - ordered.begin();
                    const auto outside = [count](std::ptrdiff_t neighbor) { return neighbor < 0 || neighbor >= count; };
                    const auto closed = [&] {
                        const auto curve = scene::curve_of(scene::Reader{list, scene::viewless(list, now), *target}, rail);
                        return curve && curve->IsClosed();
                    };
                    const bool wraps = wrap && (outside(offset + directions) || ...) && closed();
                    const auto grip_at = [&](std::ptrdiff_t neighbor) {
                        const auto position_index = wraps ? (neighbor % count + count) % count : neighbor;
                        return outside(position_index) ? nullptr : m_grip_list[ordered[static_cast<std::size_t>(position_index)].grip];
                    };
                    return std::array<CRhinoGripObject*, sizeof...(directions)>{grip_at(offset + directions)...};
                };
                return count <= 1 || at == ordered.end() ? std::nullopt : std::optional{neighbors()};
            });
        };
        return shown.and_then(around).value_or(std::array<CRhinoGripObject*, sizeof...(directions)>{});
    }

    auto finish_new_object(scene::Clock::time_point now) -> std::unique_ptr<CRhinoObject> {
        const auto moved = m_bNewLocation ? access() : std::nullopt;
        std::ranges::for_each(moved, [&](const scene::List_access& shown) { follow(shown.list, now); });
        gestures::Hold ended = end(now);
        return ended && access() ? binding_.drop(std::move(ended), now) : nullptr;
    }

    auto end(scene::Clock::time_point now) -> gestures::Hold {
        drag_.reset();
        auto ended = std::exchange(held_, {});
        std::ranges::for_each(ended | std::views::values | std::views::drop(1), [now](gestures::Hold& hold) { gestures::dismiss(std::move(hold), now); });
        return ended.empty() ? gestures::Hold{} : std::move(ended.begin()->second);
    }

    auto cancel(scene::Clock::time_point now) -> void { end(now).reset(); }

    auto document() const -> std::optional<const CRhinoDoc&> {
        return values::borrowed(m_owner_object).and_then([](const CRhinoObject& object) { return values::borrowed<const CRhinoDoc>(object.Document()); });
    }

    static auto viewport_of(std::optional<const CRhinoGetPoint&> getter) -> std::optional<const CRhinoViewport&> {
        return getter.and_then([](const CRhinoGetPoint& point) { return values::borrowed<const CRhinoView>(point.View()); }).and_then([](const CRhinoView& view) {
            return std::optional<const CRhinoViewport&>{view.ActiveViewport()};
        });
    }

    auto follow(const std::shared_ptr<scene::List>& list, scene::Clock::time_point now) -> void {
        const auto doc = document();
        const auto getter = doc.and_then([](const CRhinoDoc& found) { return values::borrowed<const CRhinoGetPoint>(found.InGetPoint()); });
        const auto viewport =
            getter && drag_ && drag_->first == getter->SerialNumber()
                ? viewport_of(getter).and_then([&](const CRhinoViewport& candidate) { return values::borrowed(drag_->second == candidate.RuntimeSerialNumber() ? &candidate : nullptr); })
                : std::nullopt;
        m_bNewLocation = false;
        const auto dragged = [&] { return live(*list) | std::views::filter([](const auto& row) { return row.first.get().GripMoved(); }); };
        const auto unopened = [&](const auto& bound) { return !held_.contains(bound.second); };
        std::ranges::for_each(dragged() | std::views::filter(unopened), [&](const auto& bound) {
            const auto [target, part] = bound;
            const auto& grip = target.get();
            const auto point = [&](const CRhinoDoc&) {
                return viewport ? gestures::pointer_at(*viewport, grip.GripBasePoint(), getter, now)
                                : std::expected<gestures::Pointer, values::Rhino_error>{gestures::Pointer{.point = grip.GripBasePoint(), .at = now}};
            };
            return values::present(doc, values::Rhino_error::missing)
                .and_then(point)
                .and_then([&](const gestures::Pointer& at) { return gestures::press(list, part, at, doc->RuntimeSerialNumber(), viewport); })
                .transform([&](gestures::Hold pressed) { held_.try_emplace(part, std::move(pressed)); });
        });
        std::ranges::for_each(dragged(), [&](const auto& bound) {
            const auto [target, part] = bound;
            const auto& grip = target.get();
            const auto found = held_.find(part);
            const auto held = values::borrowed(found == held_.end() ? nullptr : found->second.get());
            std::ranges::for_each(held, [&](gestures::Holding& active) {
                const ON_Xform motion = grip.xform();
                return viewport && motion.IsTranslation()
                           ? gestures::pointer_at(*viewport, grip.GripLocation(), getter, now).and_then([&](const gestures::Pointer& pointer) { return gestures::move(active, *viewport, pointer); })
                           : gestures::apply_move(active, motion, now);
            });
        });
    }
};

Defined_grip::Defined_grip(Defined_grips& owner, int index, std::uint32_t part, std::uint64_t id)
    : owner_{owner}, part_{part}, id_{id} {
    m_grip_owner = &owner;
    m_grip_index = index;
    EnableGetGripPointXform(true);
}

auto Defined_grip::AddDragConstraints(CRhinoGetPoint& getter) const -> bool {
    const scene::Clock::time_point now = scene::Clock::now();
    return values::contain(false, [this, &getter, now] {
        const values::Protected_region region;
        return owner_.begin(*this, getter, now);
    });
}

auto Defined_grip::Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int {
    const auto now = scene::Clock::now();
    return values::contain(0, [this, &context, &picked, now] {
        return !IsHidden() && context.m_pick_style != CRhinoPickContext::no_pick
                   ? owner_.access()
                         .transform([&](const scene::List_access& shown) {
                             return owner_.part_of(*shown.list, *this)
                                 .transform([&](std::uint32_t part) {
                                     return scene::pick(*this, *shown.list, context, {.inputs = gestures::hold_inputs, .parts = rhino_range{.first = part, .count = 1U}}, picked, now);
                                 })
                                 .value_or(0);
                         })
                         .value_or(0)
                   : 0;
    });
}

class Grips_host final : public scene::Host {
public:
    explicit Grips_host(Grip_owner owner) noexcept
        : scene::Host{owner.binding.list}, owner_{std::move(owner)} {}

    ~Grips_host() override {
        values::contain([this] {
            const auto owned = object();
            const auto registration = owner_.binding.registration.lock();
            std::ranges::for_each(values::borrowed(registration.get()), [this](Grips& state) { state.release(owner_); });
            std::ranges::for_each(owned, [](const CRhinoObject& held) { const_cast<CRhinoObject&>(held).EnableGrips(false); });
        });
    }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return values::contain(
            false, [this, &viewport] { return object().transform([&viewport](const CRhinoObject& held) { return held.GripsOn() != 0 && covers(held, viewport); }).value_or(false); });
    }

private:
    auto object() const -> std::optional<const CRhinoObject&> {
        const auto state = owner_.binding.registration.lock();
        const auto* const held = CRhinoObject::FromId(owner_.document, owner_.object);
        return values::borrowed(state && held != nullptr && held->m_grips != nullptr && state->owns_grips(*held->m_grips, owner_.binding.token) ? held : nullptr);
    }

    Grip_owner owner_;
};

}

auto Enabler_slot::TurnOnGrips(CRhinoObject* object) const -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    values::contain([&] {
        return values::present(object, values::Rhino_error::missing).and_then([&](CRhinoObject& target) {
            const auto newest = std::ranges::find_last_if(owners, [&](const Grip_owner& owner) {
                return owner.document == target.DocumentRuntimeSerialNumber() && owner.object == target.ModelObjectId() && scene::access_of(owner.binding.display, owner.binding.list).has_value();
            });
            return values::require(!newest.empty(), values::Rhino_error::missing)
                .and_then([&] { return enable(target, m_grips_id, newest.front().binding, now); })
                .or_else([&](values::Rhino_error) -> std::expected<void, values::Rhino_error> {
                    target.EnableGrips(true);
                    return {};
                });
        });
    });
}

Grips::Grips(const ON_UUID& product)
    : slot_{values::Process_slots<Enabler_slot>::slot_for(product)} {
    std::call_once(slot_->registration, [&] {
        slot_->m_grips_id = product;
        return RhinoApp().RegisterGripsEnabler(slot_.get());
    });
}

auto Grips::add(Grip_owner owner) -> void {
    auto& registrations = slot_->owners;
    std::erase_if(registrations, [&](const Grip_owner& held) { return held.document == owner.document && held.object == owner.object && held.binding.registration.lock().get() == this; });
    registrations.push_back(std::move(owner));
}

auto Grips::release(const Grip_owner& owner) noexcept -> void {
    std::erase_if(slot_->owners, [&owner](const Grip_owner& held) { return held.binding.token == owner.binding.token; });
}

auto Grips::register_grips(const CRhinoObjectGrips& grips, std::uint64_t token) -> void { active_.insert_or_assign(&grips, token); }

auto Grips::unregister_grips(const CRhinoObjectGrips& grips) -> void { active_.erase(&grips); }

auto Grips::owns_grips(const CRhinoObjectGrips& grips, std::uint64_t token) const noexcept -> bool {
    const auto found = active_.find(&grips);
    return found != active_.end() && found->second == token;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enable(const CRhinoObject& object, const ON_UUID& id, Grip_binding binding, scene::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return Defined_grips::install(object, id, std::move(binding), now).transform([](Defined_grips&) {});
}

namespace {

auto attach_grips(scene::Scene& display, Grips& grips, rhino_handle list, const CRhinoObject& found, scene::Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    constexpr auto drop = [](gestures::Hold held, scene::Clock::time_point at) static {
        std::unique_ptr<CRhinoObject> replacement;
        const auto accepted = gestures::drop(std::move(held), at, *std::out_ptr<void*>(replacement));
        return accepted ? std::move(replacement) : nullptr;
    };
    const Grip_owner owner{
        .binding = {.display = display.weak_from_this(), .list = list, .drop = drop, .registration = grips.weak_from_this(), .token = grips.allocate_token()},
        .document = found.DocumentRuntimeSerialNumber(),
        .object = found.ModelObjectId()
    };
    return scene::add_host(display, [&](rhino_handle) {
        grips.reserve_owner();
        auto grips_host = std::make_unique<Grips_host>(owner);
        return enable(found, grips.id(), owner.binding, now).transform([&] {
            grips.add(owner);
            return std::unique_ptr<scene::Host>{std::move(grips_host)};
        });
    });
}

}

auto attach_grips(scene::Scene& display, Grips& grips, rhino_handle list, rhino_object object, scene::Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::build_from(
        [&](const std::shared_ptr<scene::List>&, const CRhinoObject& found) { return attach_grips(display, grips, list, found, now); }, display.lists.find(list), values::object_of(object));
}

}
