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
    Defined_grip(Defined_grips& owner, int index, std::uint32_t part);
    Defined_grip(Defined_grip&&) = delete("owner's grip list holds each grip by address");
    auto operator=(Defined_grip&&) -> Defined_grip& = delete("owner's grip list holds each grip by address");
    ~Defined_grip() override = default;

    auto part() const noexcept -> std::uint32_t { return part_; }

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
};

class Defined_grips final : public CRhinoObjectGrips {
public:
    // --- [PARTS]

    static auto holds(const scene::Rows& rows, std::uint32_t part) -> bool { return part < rows.parts.size() && rows.parts[part].input.kind == rhino_input_kind_hold; }

    auto access() const -> std::optional<scene::List_access> { return scene::access_of(binding_.display, binding_.list); }

    auto UpdateMesh(ON::mesh_type) -> void override { UpdateWidgetGeometry(); }

    auto UpdateWidgetGeometry() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        values::contain([this, now] {
            const auto changed = [this](const scene::List_access& shown) { return m_bNewLocation || (held_.empty() && shown.list->revision != revision_); };
            std::ranges::for_each(access() | std::views::filter(changed), [&](const scene::List_access& shown) { m_bNewLocation ? follow(shown.list, now) : place(*shown.list, now); });
        });
    }

private:
    static auto holds_of(const std::shared_ptr<const scene::Rows>& rows) {
        return scene::indices_of(rows->parts) | std::views::filter([rows](std::uint32_t part) { return holds(*rows, part); });
    }

    auto live(this auto& self [[clang::lifetimebound]], const std::shared_ptr<const scene::Rows>& rows) {
        return self.grips_ | std::views::filter([rows](const Defined_grip& grip) { return holds(*rows, grip.part()); });
    }

    auto stale(const std::shared_ptr<const scene::Rows>& rows) const -> bool { return !std::ranges::equal(grips_ | std::views::transform(&Defined_grip::part), holds_of(rows)); }

    auto outdated(this auto& self [[clang::lifetimebound]], const std::shared_ptr<const scene::Rows>& rows) { return values::borrowed(self.stale(rows) ? &self : nullptr); }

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
        std::ranges::for_each(live(list.rows), [&](Defined_grip& grip) {
            grip.m_base_point = evaluation.placements[grip.part()].frame.origin;
            grip.SetPoint(grip.m_base_point);
            const scene::Reader reader{list, evaluation, grip.part()};
            const auto motions = scene::drag_motions(*list.rows, grip.part());
            auto frames = motions | std::views::transform([&](const rhino_motion& motion) { return axes_of(reader, motion); }) | std::views::join;
            const auto first = frames.begin();
            grip.axes(first == frames.end() ? ON_Plane::World_xy : *first);
        });
        revision_ = list.revision;
        std::ranges::for_each(outdated(list.rows), [now](const Defined_grips& grips) { values::post(std::bind_front(&Defined_grips::renew, std::weak_ptr{grips.self_}, now)); });
    }

    static auto renew(const std::weak_ptr<Defined_grips* const>& self, scene::Clock::time_point now) -> void {
        const auto alive = self.lock();
        const auto idle =
            values::borrowed(alive ? *alive : nullptr).and_then([](Defined_grips& grips) { return values::borrowed(grips.m_owner_object != nullptr && grips.held_.empty() ? &grips : nullptr); });
        const auto replaced = idle.and_then([](Defined_grips& grips) { return grips.access().and_then([&grips](const scene::List_access& shown) { return grips.outdated(shown.list->rows); }); });
        std::ranges::for_each(replaced, [now](Defined_grips& grips) {
            ON_SimpleArray<CRhinoGripStatus> saved;
            grips.GetGripStatus(saved);
            const auto parts = grips.grips_ | std::views::transform(&Defined_grip::part) | std::ranges::to<std::vector>();
            return install(*grips.m_owner_object, grips.m_grips_id, grips.binding_, now).transform([&](Defined_grips& replacement) { replacement.inherit(parts, saved); });
        });
    }

    auto inherit(std::span<const std::uint32_t> parts, const ON_SimpleArray<CRhinoGripStatus>& saved) -> void {
        ON_SimpleArray<CRhinoGripStatus> status;
        GetGripStatus(status);
        std::ranges::for_each(std::views::zip(grips_, status), [&](auto&& row) {
            auto&& [grip, current] = row;
            const auto prior = std::ranges::lower_bound(parts, grip.part());
            const auto before = values::borrowed(prior != parts.end() && *prior == grip.part() ? saved.At(static_cast<int>(prior - parts.begin())) : nullptr);
            std::ranges::for_each(before, [&](const CRhinoGripStatus& previous) { current = previous; });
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
    std::optional<unsigned int> drag_viewport_;
    std::uint64_t revision_{};
    std::shared_ptr<Defined_grips* const> self_{std::make_shared<Defined_grips* const>(this)};

public:
    Defined_grips(const ON_UUID& id, Grip_binding binding, scene::Clock::time_point now)
        : CRhinoObjectGrips{CRhinoGripObject::custom_nodragline_grip}, binding_{std::move(binding)} {
        m_grips_id = id;
        std::ranges::for_each(access(), [&](const scene::List_access& shown) {
            std::ranges::for_each(holds_of(shown.list->rows), [this](std::uint32_t part) { m_grip_list.Append(&grips_.emplace_back(*this, m_grip_list.Count(), part)); });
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
                std::ranges::for_each(live(shown.list->rows), [&](const Defined_grip& grip) {
                    const CRhinoGripStatus* const status = settings.m_grip_status.At(grip.m_grip_index);
                    const scene::Mark_state marked = status == nullptr ? scene::Mark_state{.hidden = grip.IsHidden()}
                                                                       : scene::Mark_state{
                                                                             .selected = status->m_bHighlighted,
                                                                             .locked = status->m_bLocked,
                                                                             .hidden = !status->IsVisible(),
                                                                             .tint = status->m_bAffectedBySoftTransform ? std::optional{settings.m_soft_transform_color} : std::nullopt
                                                                         };
                    scene::mark(*shown.list, grip.part(), marked);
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
                    return shown.list->pending || stale(shown.list->rows) || !std::ranges::all_of(deleted, valid) ? std::nullopt : std::optional{shown};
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
        cancel(now);
        const auto viewport = viewport_of(getter);
        const auto shown = access();
        return values::require(shown && viewport && holds(*shown->list->rows, grip.part()), values::Rhino_error::missing)
            .and_then([&] { return gestures::pointer_at(*viewport, grip.GripLocation(), getter, now); })
            .and_then([&](const gestures::Pointer& at) { return gestures::press(shown->list, grip.part(), at, viewport->DocumentRuntimeSerialNumber(), *viewport); })
            .and_then([&](gestures::Hold pressed) {
                const gestures::Settings& settings = pressed->drag->settings;
                return gestures::apply(settings, getter).transform([&] {
                    const auto excluded = settings.excluded.and_then([](const CRhinoObjRef& reference) { return values::borrowed(reference.Object()); }).or_else([&grip] {
                        return values::borrowed<const CRhinoObject>(grip.Owner());
                    });
                    std::ranges::for_each(excluded, [&getter](const CRhinoObject& object) { getter.ProhibitObjectSnap(&object); });
                    drag_viewport_ = viewport->RuntimeSerialNumber();
                    held_.try_emplace(grip.part(), std::move(pressed));
                });
            })
            .has_value();
    }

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
            const auto along = [&rows](const Defined_grip& grip) {
                const auto motions = scene::drag_motions(rows, grip.part());
                const auto found = std::ranges::find(motions, rhino_motion_kind_along, &rhino_motion::kind);
                return values::borrowed(found == motions.end() ? nullptr : &*found);
            };
            return along(grips_[slot]).and_then([&](const rhino_motion& motion)->std::optional<std::array<CRhinoGripObject*, sizeof...(directions)>> {
                const rhino_rail& rail = rows.rails[motion.rail];
                const auto position = [&](const Defined_grip& grip) -> std::optional<Rail_position> {
                    const auto next = along(grip);
                    return next && !grip.IsHidden() && scene::same(rows, rail, rows.rails[next->rail])
                               ? std::optional{Rail_position{.parameter = list.values[next->components.first].current, .grip = grip.m_grip_index}}
                               : std::nullopt;
                };
                auto ordered = live(list.rows) | std::views::transform(position) | std::views::join | std::ranges::to<std::vector>();
                std::ranges::sort(ordered, {}, [](const Rail_position& row) { return std::pair{row.parameter, row.grip}; });
                const auto at = std::ranges::find(ordered, index, &Rail_position::grip);
                const auto count = std::ssize(ordered);
                const auto neighbors = [&] {
                    const auto offset = at - ordered.begin();
                    const auto outside = [count](std::ptrdiff_t target) { return target < 0 || target >= count; };
                    const auto closed = [&] {
                        const auto curve = scene::curve_of(scene::Reader{list, scene::viewless(list, now), grips_[slot].part()}, rail);
                        return curve && curve->IsClosed();
                    };
                    const bool wraps = wrap && (outside(offset + directions) || ...) && closed();
                    const auto grip_at = [&](std::ptrdiff_t target) {
                        const auto position_index = wraps ? (target % count + count) % count : target;
                        return outside(position_index) ? nullptr : m_grip_list[ordered[static_cast<std::size_t>(position_index)].grip];
                    };
                    return std::array<CRhinoGripObject*, sizeof...(directions)>{grip_at(offset + directions)...};
                };
                return count <= 1 || at == ordered.end() ? std::nullopt : std::optional{neighbors()};
            });
        };
        return (shown && holds(*shown->list->rows, grips_[slot].part()) ? around(*shown) : std::nullopt).value_or(std::array<CRhinoGripObject*, sizeof...(directions)>{});
    }

    auto finish_new_object(scene::Clock::time_point now) -> std::unique_ptr<CRhinoObject> {
        const auto moved = m_bNewLocation ? access() : std::nullopt;
        std::ranges::for_each(moved, [&](const scene::List_access& shown) { follow(shown.list, now); });
        gestures::Hold ended = end(now);
        return ended && access() ? binding_.drop(std::move(ended), now) : nullptr;
    }

    auto end(scene::Clock::time_point now) -> gestures::Hold {
        drag_viewport_.reset();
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
            viewport_of(getter).and_then([&](const CRhinoViewport& candidate) { return drag_viewport_ == candidate.RuntimeSerialNumber() ? values::borrowed(&candidate) : std::nullopt; });
        m_bNewLocation = false;
        const auto dragged = [&] { return live(list->rows) | std::views::filter(&Defined_grip::GripMoved); };
        const auto held = [this](const Defined_grip& grip) { return held_.contains(grip.part()); };
        std::ranges::for_each(dragged() | std::views::filter(std::not_fn(held)), [&](const Defined_grip& grip) {
            auto point = viewport ? gestures::pointer_at(*viewport, grip.GripBasePoint(), getter, now).and_then([&](const gestures::Pointer& at) {
                return gestures::press(list, grip.part(), at, viewport->DocumentRuntimeSerialNumber(), *viewport);
            })
                         : doc    ? gestures::press(list, grip.part(), {.point = grip.GripBasePoint(), .at = now}, doc->RuntimeSerialNumber())
                                  : std::expected<gestures::Hold, values::Rhino_error>{std::unexpected{values::Rhino_error::missing}};
            return std::move(point).transform([&](gestures::Hold pressed) { held_.try_emplace(grip.part(), std::move(pressed)); });
        });
        std::ranges::for_each(dragged(), [&](const Defined_grip& grip) {
            const auto found = held_.find(grip.part());
            const auto step = [&](gestures::Holding& active) {
                const ON_Xform motion = grip.xform();
                return viewport && motion.IsTranslation()
                           ? gestures::pointer_at(*viewport, grip.GripLocation(), getter, now).and_then([&](const gestures::Pointer& pointer) { return gestures::move(active, *viewport, pointer); })
                           : gestures::apply_move(active, motion, now);
            };
            return found == held_.end() ? std::expected<void, values::Rhino_error>{} : step(*found->second);
        });
    }
};

Defined_grip::Defined_grip(Defined_grips& owner, int index, std::uint32_t part)
    : owner_{owner}, part_{part} {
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
                             return Defined_grips::holds(*shown.list->rows, part_)
                                        ? scene::pick(*this, *shown.list, context, {.inputs = gestures::hold_inputs, .parts = rhino_range{.first = part_, .count = 1U}}, picked, now)
                                        : 0;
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
            std::ranges::for_each(object(), [](const CRhinoObject& held) { const_cast<CRhinoObject&>(held).EnableGrips(false); });
            std::ranges::for_each(values::borrowed(owner_.binding.registration.lock().get()), [this](Grips& state) { state.release(owner_); });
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
            auto registrations = states | std::views::transform([&target](const Grips* state) { return state->find(target); }) | std::views::join;
            const auto newest = std::ranges::fold_left(registrations, std::optional<const Grip_owner&>{}, [](std::optional<const Grip_owner&> held, const Grip_owner& candidate) {
                return !held || held->binding.token < candidate.binding.token ? std::optional<const Grip_owner&>{candidate} : held;
            });
            return values::present(newest, values::Rhino_error::missing)
                .and_then([&](const Grip_owner& owner) { return enable(target, m_grips_id, owner.binding, now); })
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
    slot_->states.push_back(this);
}

Grips::~Grips() { std::erase(slot_->states, this); }

auto Grips::find(const CRhinoObject& object) const -> std::optional<const Grip_owner&> {
    const auto found = std::ranges::find_if(owners_, [document = object.DocumentRuntimeSerialNumber(), id = object.ModelObjectId()](const Grip_owner& owner) {
        return owner.document == document && owner.object == id && scene::access_of(owner.binding.display, owner.binding.list).has_value();
    });
    return found == owners_.end() ? std::nullopt : std::optional<const Grip_owner&>{*found};
}

auto Grips::add(Grip_owner owner) -> void {
    std::erase_if(owners_, [&owner](const Grip_owner& held) { return held.document == owner.document && held.object == owner.object; });
    owners_.push_back(std::move(owner));
}

auto Grips::release(const Grip_owner& owner) noexcept -> void {
    std::erase_if(owners_, [&owner](const Grip_owner& held) { return held.binding.token == owner.binding.token; });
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
