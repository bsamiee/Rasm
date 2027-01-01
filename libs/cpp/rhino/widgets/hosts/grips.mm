#include "grips.hxx"

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <flat_map>
#include <flat_set>
#include <functional>
#include <iterator>
#include <list>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <stop_token>
#include <utility>
#include <vector>

#include <boost/scope/scope_exit.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/boundary.hxx"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/registrations.hxx"
#include "rhino/threads.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/interaction/drags.hxx"
#include "rhino/widgets/interaction/events.hxx"
#include "rhino/widgets/interaction/guides.hxx"
#include "rhino/widgets/interaction/holds.hxx"
#include "rhino/widgets/interaction/pointers.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/motions.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/primitives/picking.hxx"

#include "overlay.hxx"
#include "scenes.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::each;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Grip_input {
    unsigned int getter;
    unsigned int viewport;
};

struct Grip_gesture {
    std::map<int, Hold> holds;
    std::optional<Grip_input> input{};
    std::optional<const Holding&> primary{};

    auto capture(int index, Hold held) -> std::expected<void, values::Rhino_error> {
        const auto& added = holds.try_emplace(index, std::move(held)).first->second;
        const auto authority = added->authority;
        primary = primary.or_else([&] { return borrowed<const Holding>(added.get()); });
        const auto first = primary->authority;
        authority->primary = authority == first ? nullptr : first;
        first->announce();
        return require(authority->active(), values::Rhino_error::declined);
    }

    auto active() const -> bool {
        return primary && std::ranges::all_of(holds | std::views::values, [](const Hold& held) static { return held->authority->active(); });
    }

    auto sample() const -> std::shared_ptr<const Edit_sample> {
        const auto combined = [&](const Holding& first) {
            auto sample = std::make_shared<Edit_sample>();
            sample->contact = first.contact();
            const auto accepted = [](const Hold& held) static { return borrowed(held->accepted.get()); };
            std::ranges::for_each(holds | std::views::values | std::views::transform(accepted) | std::views::join, [&](const Edit_sample& move) {
                sample->components.append_range(move.components);
                sample->requested.append_range(move.requested);
                sample->values.append_range(move.values);
            });
            return sample;
        };
        return primary.transform([&](const Holding& first) { return holds.size() == 1UZ ? first.accepted : combined(first); }).value_or(nullptr);
    }

    auto finish(Clock::time_point now, std::optional<bool> installed = {}) -> void {
        auto released = std::exchange(*this, {});
        const auto dismissed = [&](const Hold& held) { return installed || held.get() != &*released.primary; };
        auto ending = released.holds | std::views::values | std::views::filter(dismissed);
        const auto columns = ending | std::views::transform(&Holding::writable_columns) | std::views::join | std::ranges::to<std::vector>();
        const auto changed = borrowed(columns.empty() ? nullptr : released.primary->list.get());
        const auto rest = installed.value_or(false) ? freeze : restore;
        std::ranges::for_each(changed, [&](List& list) { rest(list, columns); });
        std::ranges::for_each(ending, [now](Hold& hold) { dismiss(std::move(hold), now); });
    }
};

class Defined_grips;

enum class Grip_phase : std::uint8_t { ready, sampling, reset, interrupted, submitted };

struct Grip_edit {
    rhino_object owner;
    unsigned int serial;
    std::weak_ptr<Grips> registration;
    std::uint64_t token;
    Grip_gesture gesture{};
    Grip_phase phase{Grip_phase::ready};

    auto object() const -> std::optional<const CRhinoObject&> {
        const auto* const found = CRhinoObject::FromId(owner.document, std::bit_cast<ON_UUID>(owner.id));
        return borrowed(found != nullptr && found->RuntimeSerialNumber() == serial ? found : nullptr);
    }

    auto current() const -> std::optional<Defined_grips&>;

    static auto cancel(std::shared_ptr<Grip_edit> pending, Clock::time_point now) -> void {
        const auto release = [state = std::move(pending), now] {
            const bool sampling = state->phase == Grip_phase::sampling || state->phase == Grip_phase::reset;
            state->phase = sampling ? Grip_phase::reset : state->phase == Grip_phase::submitted ? Grip_phase::submitted : Grip_phase::ready;
            const auto finishing = borrowed(sampling ? nullptr : &state->gesture);
            std::ranges::for_each(finishing, [now](Grip_gesture& active) { active.finish(now); });
        };
        values::on_main_thread() ? release() : values::post(release);
    }
};

struct Grip_status {
    Part_reference part{};
    int selected{};
    bool highlighted{};
    ON::object_mode mode{ON::normal_object};

    static auto mode_of(const CRhinoGripObject& grip) -> ON::object_mode { return grip.IsHidden() ? ON::hidden_object : grip.IsLocked() ? ON::locked_object : ON::normal_object; }

    auto restore(std::invocable auto resolve) const -> void {
        const auto change = [&](auto needed, auto apply) {
            const auto target = resolve().and_then([&](const CRhinoGripObject& grip) { return borrowed(needed(grip) ? &grip : nullptr); });
            std::ranges::for_each(target, apply);
        };
        const auto set_mode = [&](bool clear) {
            const auto choose = [&](const CRhinoGripObject& grip) { return clear ? mode_of(grip) : mode; };
            change([&](const CRhinoGripObject& grip) { return mode_of(grip) != mode && choose(grip) != ON::normal_object; },
                [&](const CRhinoGripObject& grip) {
                    const bool hide = choose(grip) == ON::hidden_object;
                    const auto action = clear ? (hide ? &CRhinoDoc::ShowObject : &CRhinoDoc::UnlockObject) : (hide ? &CRhinoDoc::HideObject : &CRhinoDoc::LockObject);
                    std::invoke(action, *grip.Owner()->Document(), CRhinoObjRef{&grip}, true);
                });
        };
        set_mode(true);
        change([&](const CRhinoGripObject& grip) { return grip.IsSelected() != selected; }, [&](const CRhinoGripObject& grip) { grip.Select(selected != 0, false, selected == 2); });
        change([&](const CRhinoGripObject& grip) { return (grip.IsHighlighted() != 0) != highlighted; }, [&](const CRhinoGripObject& grip) { grip.Highlight(highlighted); });
        set_mode(false);
    }
};

struct Grip_shell final : ON_UserData {
    std::shared_ptr<const ON_UUID> lifetime;

    Grip_shell(const ON_UUID& marker, const ON_UUID& product)
        : ON_UserData{marker, product, 0U}, lifetime{std::make_shared<const ON_UUID>(marker)} {}

    Grip_shell(const Grip_shell&) = delete;
    auto operator=(const Grip_shell&) -> Grip_shell& = delete;
};

struct Grip_replacement {
    std::shared_ptr<List> list;
    std::shared_ptr<Grips> registration{};
    std::weak_ptr<const ON_UUID> shell{};
    rhino_grip_replacement result;
    Grip_gesture gesture{};
    std::optional<rhino_display_contact> contact{};
    ON_UUID viewport;
    rhino_object source;
    std::optional<bool> offered{};

    auto track(CRhinoObject& candidate, const ON_UUID& product) -> std::expected<void, values::Rhino_error> {
        ON_UUID marker{};
        return require(ON_CreateUuid(marker), values::Rhino_error::failed).and_then([&] {
            auto held = std::make_unique<Grip_shell>(marker, product);
            return require(candidate.AttachUserData(held.get()), values::Rhino_error::declined).transform([&] { shell = held.release()->lifetime; });
        });
    }

    auto complete(Clock::time_point now) noexcept -> void {
        values::contain([&] { gesture.finish(now, result.status == rhino_status_done); });
        values::contain([this] {
            notify(*list, {.object = source, .kind = rhino_display_event_kind_grip_replacement_finished, .viewport = viewport, .grip_replacement = result, .held = no_part, .contact = contact});
        });
    }

    auto installed(bool copy, std::invocable<const CRhinoObject&> auto restore) -> std::optional<rhino_status> {
        return values::open_document(source.document).transform([&](CRhinoDoc& document) { return installed(document, copy, restore); }).value_or(std::optional{rhino_status_missing});
    }

private:
    auto installed(CRhinoDoc& document, bool copy, std::invocable<const CRhinoObject&> auto restore) -> std::optional<rhino_status> {
        const auto id = std::bit_cast<ON_UUID>(source.id);
        const auto* const candidate = CRhinoObject::FromRuntimeSerialNumber(source.document, result.replacement_serial);
        const auto* const owner = CRhinoObject::FromId(source.document, id);
        const bool published = candidate != nullptr && candidate->DocumentRuntimeSerialNumber() == source.document && !candidate->IsDeleted()
                               && CRhinoObject::FromId(source.document, candidate->ModelObjectId()) == candidate;
        const bool copied = published && candidate->ModelObjectId() != id;
        const bool current = owner != nullptr && owner->RuntimeSerialNumber() == result.source_serial;
        const bool awaiting = !published && !shell.expired() && (candidate == nullptr || !candidate->IsDeleted());
        const auto outcome = awaiting                                      ? std::nullopt
                             : copied && !copy                             ? std::optional{rhino_status_unsupported}
                             : published && (!copied || current)           ? std::optional{rhino_status_done}
                             : published || (owner != nullptr && !current) ? std::optional{rhino_status_mismatched}
                             : owner == nullptr                            ? std::optional{rhino_status_missing}
                                                                           : std::optional{rhino_status_declined};
        return outcome.transform([&](rhino_status status) {
            const auto marker = shell.lock();
            auto* const tag = candidate != nullptr && marker ? candidate->GetUserData(*marker) : nullptr;
            auto* owned = tag != nullptr ? CRhinoObject::Cast(tag->Owner()) : nullptr;
            const bool retire = status == rhino_status_unsupported && owned == candidate;
            const bool purged = retire && document.PurgeObject(owned);
            std::unique_ptr<ON_UserData>{purged ? nullptr : tag}.reset();
            const auto adopted = borrowed(status == rhino_status_done ? candidate : nullptr);
            std::ranges::for_each(adopted, [&](const CRhinoObject& object) {
                result.installed = values::identity_of(object);
                values::contain(std::bind_front(restore, std::cref(object)));
            });
            return retire && !purged ? rhino_status_failed : status;
        });
    }
};

class Defined_grip final : public CRhinoGripObject {
public:
    Defined_grip(Defined_grips& owner, int index, Part_reference part);
    Defined_grip(Defined_grip&&) = delete("owner's grip list holds each grip by address");
    auto operator=(Defined_grip&&) -> Defined_grip& = delete("owner's grip list holds each grip by address");
    ~Defined_grip() override = default;

    auto part() const noexcept -> const Part_reference& { return part_; }

    auto xform() const -> ON_Xform {
        ON_Xform moved = ON_Xform::IdentityTransformation;
        GetGripPointXform(moved);
        return moved;
    }

    auto axes(const ON_Plane& plane) -> void { SetGripDirections(CRhinoGripDirections{.m_X = plane.xaxis, .m_Y = plane.yaxis, .m_Z = plane.zaxis}); }

    auto AddDragConstraints(CRhinoGetPoint& getter) const -> bool override;

    auto IsDeletable() const -> bool override;

    auto DragGrip(CRhinoViewport& viewport, ON_Line ray, ON_3dVector delta) -> void override {
        std::ranges::for_each(drag_state(), [&](auto& state) { state = Grip_ray{.viewport = viewport.RuntimeSerialNumber(), .ray = ray}; });
        CRhinoGripObject::DragGrip(viewport, ray, delta);
    }

    auto UndoMoveGrip() -> void override {
        std::ranges::for_each(drag_state(), [](auto& state) static { state.reset(); });
        CRhinoGripObject::UndoMoveGrip();
    }

    auto Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int override;

    auto ray(unsigned int viewport) const -> std::optional<ON_Line> {
        return drag_.and_then([viewport](const Grip_ray& sampled) { return sampled.viewport == viewport && sampled.ray.IsValid() ? std::optional{sampled.ray} : std::nullopt; });
    }

private:
    struct Grip_ray {
        unsigned int viewport;
        ON_Line ray;
    };

    auto drag_state() noexcept -> std::optional<std::optional<Grip_ray>&> { return borrowed(values::on_main_thread() ? &drag_ : nullptr); }

    Defined_grips& owner_;
    Part_reference part_;
    std::optional<Grip_ray> drag_{};
};

class Defined_grips final : public CRhinoObjectGrips {
    friend struct Grip_edit;

    static inline constinit std::atomic<std::uint64_t> issued{};

    static auto next_token() noexcept -> std::uint64_t { return issued.fetch_add(1U, std::memory_order_relaxed) + 1U; }

    static auto holds_of(const Rows& rows) {
        return indices_of(rows.parts) | std::views::filter([&rows](std::uint32_t part) { return holds(rows, part); });
    }

    auto live(this auto& self [[clang::lifetimebound]], const List& list) {
        return self.grips_
               | std::views::transform([&list](auto& grip) { return part_of(list, grip).transform([&](std::uint32_t part) { return std::pair{std::ref(grip), part}; }); })
               | std::views::join;
    }

    Grip_binding binding_;
    std::weak_ptr<List> receipt_list_;
    std::deque<Defined_grip> grips_;
    const std::shared_ptr<Grip_edit> edit_;
    std::uint64_t defined_{};
    std::uint64_t revision_{};
    bool renewing_{};

public:
    Defined_grips(const CRhinoObject& object, const ON_UUID& id, Grip_binding binding, Clock::time_point now)
        : CRhinoObjectGrips{CRhinoGripObject::custom_nodragline_grip},
          binding_{std::move(binding)},
          edit_{std::make_shared<Grip_edit>(values::identity_of(object), object.RuntimeSerialNumber(), binding_.registration, binding_.token)} {
        auto detached = boost::scope::make_scope_exit([this] noexcept { m_grip_list.SetCount(0); });
        m_grips_id = id;
        std::ranges::for_each(access(), [&](const List_access& shown) {
            receipt_list_ = shown.list;
            const auto& rows = *shown.list->rows;
            defined_ = shown.list->defined;
            std::ranges::for_each(holds_of(rows), [&](std::uint32_t part) {
                m_grip_list.Append(&grips_.emplace_back(*this, m_grip_list.Count(), Part_reference{.at = {.list = binding_.list, .part = part}, .defined = defined_, .id = rows.parts[part].id}));
            });
            place(*shown.list, now);
        });
        detached.set_active(false);
    }

    ~Defined_grips() override {
        const auto now = Clock::now();
        m_grip_list.SetCount(0);
        values::contain([&] {
            const auto registration = binding_.registration.lock();
            std::ranges::for_each(borrowed(registration.get()), [this](Grips& state) { state.unregister_grips(*this); });
            Grip_edit::cancel(edit_, now);
        });
    }

    static auto install(const CRhinoObject& object, const ON_UUID& id, Grip_binding binding, Clock::time_point now) -> std::expected<std::reference_wrapper<Defined_grips>, values::Rhino_error> {
        auto grips = std::make_unique<Defined_grips>(object, id, std::move(binding), now);
        const auto edit = grips->edit_;
        const auto registration = edit->registration.lock();
        return present(registration && grips->access() ? edit->object() : std::nullopt, values::Rhino_error::missing).and_then([&](const CRhinoObject& owner) {
            registration->register_grips(*grips, edit->token);
            const auto* const previous = owner.m_grips;
            auto saved = owner.GripsOn() != 0 ? std::optional<CRhinoCopyGripsHelper>{std::in_place} : std::nullopt;
            std::ranges::for_each(saved, [&owner](CRhinoCopyGripsHelper& prior) { prior.SaveGripStatus(&owner); });
            const auto occupied = edit->object().and_then([previous](const CRhinoObject& current) { return borrowed(previous && current.m_grips == previous ? &current : nullptr); });
            auto rollback = boost::scope::make_scope_exit([&] noexcept {
                values::contain([&] {
                    const auto vacant = edit->object().and_then([](const CRhinoObject& current) static { return borrowed(!current.m_grips && current.GripsOn() == 0 ? &current : nullptr); });
                    std::ranges::for_each(vacant, [&](const CRhinoObject& current) { saved->RestoreGripStatus(const_cast<CRhinoObject*>(&current)); });
                });
            });
            rollback.set_active(occupied && saved);
            std::ranges::for_each(occupied, [](const CRhinoObject& current) static { const_cast<CRhinoObject&>(current).EnableGrips(false); });
            return present(edit->object(), values::Rhino_error::missing).and_then([&](const CRhinoObject& current) {
                const bool accepted = current.m_grips == nullptr && grips->access() && const_cast<CRhinoObject&>(current).EnableCustomGrips(grips.get());
                return require(accepted, values::Rhino_error::declined).and_then([&] {
                    const auto _ = grips.release();
                    rollback.set_active(false);
                    return present(edit->current(), values::Rhino_error::missing);
                });
            });
        });
    }

    // --- [PARTS]

    static auto holds(const Rows& rows, std::uint32_t part) -> bool { return part < rows.parts.size() && rows.parts[part].input.kind == rhino_input_kind_hold; }

    auto access() const -> std::optional<List_access> { return binding_.access(); }

    auto deletable() const noexcept -> bool { return binding_.deletable; }

    static auto part_of(const List& list, const Defined_grip& grip) -> std::optional<std::uint32_t> {
        return grip.part().index_in(list).and_then([&list](std::uint32_t part) { return holds(*list.rows, part) ? std::optional{part} : std::nullopt; });
    }

private:
    auto stale(const List& list) const -> bool {
        return list.defined != defined_ && (std::ranges::distance(holds_of(*list.rows)) != std::ranges::ssize(grips_) || !std::ranges::all_of(grips_, [&](const Defined_grip& grip) {
            return part_of(list, grip).has_value();
        }));
    }

    static auto installed(const CRhinoObject& object, const std::weak_ptr<Grips>& registration, std::uint64_t token) -> std::optional<Defined_grips&> {
        const auto registry = registration.lock();
        auto* const grips = object.m_grips;
        return borrowed(registry && grips != nullptr && CRhinoObjectGrips::IsCustom(grips, registry->id()) && registry->owns_grips(*grips, token) ? static_cast<Defined_grips*>(grips) : nullptr);
    }

    static auto renew(const std::weak_ptr<Grip_edit>& edit, Clock::time_point now) -> bool {
        const auto state = edit.lock();
        return borrowed(state.get())
            .and_then(&Grip_edit::current)
            .transform([now](Defined_grips& prior) {
                const auto shown = prior.access();
                prior.renewing_ = shown && prior.stale(*shown->list);
                const auto& object = *prior.m_owner_object;
                const auto reconfigure = [&] {
                    const auto saved = prior.status();
                    return install(object, prior.m_grips_id, prior.binding_, now).transform([&saved](Defined_grips& replacement) { replacement.inherit(saved); }).has_value();
                };
                return !prior.renewing_ || (prior.edit_->gesture.holds.empty() && prior.edit_->phase != Grip_phase::submitted && !CRhinoObjectGrips::Dragging(object.Document()) && reconfigure());
            })
            .value_or(true);
    }

    auto status() const -> std::vector<Grip_status> {
        const auto save = [](const Defined_grip& grip) static {
            return Grip_status{.part = grip.part(), .selected = grip.IsSelected(), .highlighted = grip.IsHighlighted() != 0, .mode = Grip_status::mode_of(grip)};
        };
        return grips_ | std::views::transform(save) | std::ranges::to<std::vector>();
    }

    auto inherit(std::span<const Grip_status> saved) -> void {
        std::ranges::for_each(access(), [&](const List_access& shown) {
            const auto rebind = [&](const Grip_status& prior) { return prior.part.index_in(*shown.list).transform([&](std::uint32_t part) { return std::pair{part, prior}; }); };
            const auto by_part = saved | std::views::transform(rebind) | std::views::join | std::ranges::to<std::flat_map<std::uint32_t, Grip_status>>();
            const auto state = edit_;
            const auto index = [](const auto& bound) static { return std::pair{bound.first.get().m_grip_index, bound.second}; };
            const auto indices = live(*shown.list) | std::views::transform(index) | std::ranges::to<std::vector>();
            std::ranges::for_each(indices, [&](const auto& bound) {
                const auto [at, part] = bound;
                data::outcomes::find(by_part, part).value_or(Grip_status{}).restore([&] { return state->current().and_then([at](Defined_grips& held) { return borrowed(held.m_grip_list[at]); }); });
            });
            redraw(*shown.list);
        });
    }

    // --- [PLACEMENT]

public:
    auto UpdateMesh(ON::mesh_type) -> void override { UpdateWidgetGeometry(); }

    auto UpdateWidgetGeometry() -> void override {
        const auto now = Clock::now();
        values::contain([this, now] {
            const values::Protected_region region;
            const auto shown = values::on_main_thread() ? access() : std::nullopt;
            std::ranges::for_each(shown, [this, now](const List_access& current) { return update(current.list, now); });
        });
    }

private:
    auto update(const std::shared_ptr<List>& list, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
        const auto move = [&] {
            const auto state = edit_;
            state->phase = Grip_phase::sampling;
            auto interrupted = boost::scope::make_scope_exit([&] noexcept {
                state->phase = state->phase == Grip_phase::reset ? Grip_phase::ready : Grip_phase::interrupted;
                values::contain([&] { state->gesture.finish(now); });
            });
            return require(!list->pending && !stale(*list), values::Rhino_error::mismatched).and_then([&] { return follow(list, now); }).transform([&] {
                state->phase = Grip_phase::ready;
                interrupted.set_active(false);
            });
        };
        const auto rebase = [&] {
            const auto revised = borrowed(edit_->gesture.holds.empty() && list->revision != revision_ ? list.get() : nullptr);
            std::ranges::for_each(revised, [this, now](List& current) { place(current, now); });
            return all<values::Rhino_error>();
        };
        return require(edit_->phase == Grip_phase::ready, values::Rhino_error::declined).and_then([&] { return std::exchange(m_bNewLocation, false) ? move() : rebase(); });
    }

    static auto axes_of(const Reader& reader, const rhino_motion& motion) -> std::optional<ON_Plane> {
        auto plane = moves_plane(motion) && motion.kind != rhino_motion_kind_scale ? plane_at([&](std::size_t at) { return reader.value(motion.components.first + static_cast<std::uint32_t>(at)); })
                     : motion.kind == rhino_motion_kind_outward                    ? station_of(reader, motion)
                                                                                   : frame_at(reader, motion);
        const auto align = [&] {
            return along_track(reader.in_world(), motion, plane, reader.value(motion.components.first), true)
                .transform([&](const ON_Xform& transform) { return plane.Transform(transform); })
                .value_or(false);
        };
        return plane.IsValid() && (motion.kind != rhino_motion_kind_along || align()) ? std::optional{plane} : std::nullopt;
    }

    auto place(List& list, Clock::time_point now) -> void {
        Evaluation& evaluation = viewless(list, now);
        std::ranges::for_each(live(list), [&](const auto& bound) {
            auto [target, part] = bound;
            auto& grip = target.get();
            grip.m_base_point = evaluation.placements[part].frame.origin;
            grip.SetPoint(grip.m_base_point);
            const Reader reader{list, evaluation, part};
            const auto motions = drag_motions(*list.rows, part);
            auto frames = motions | std::views::transform([&](const rhino_motion& motion) { return axes_of(reader, motion); }) | std::views::join;
            const auto first = frames.begin();
            grip.axes(first == frames.end() ? ON_Plane::World_xy : *first);
        });
        revision_ = list.revision;
        const auto renewal = stale(list) && !renewing_ ? std::optional{std::bind_front(&Defined_grips::renew, std::weak_ptr{edit_})} : std::nullopt;
        std::ranges::for_each(renewal, [this](const auto& work) {
            renewing_ = true;
            when_idle(m_grips_id, work);
        });
    }

    // --- [DRAWING]

public:
    auto Draw(CRhinoDrawGripsSettings& settings) -> void override {
        const Clock::time_point now = Clock::now();
        values::contain([&] {
            const values::Protected_region region;
            const auto refresh = [&, state = edit_](const List_access& current) {
                const auto updated = update(current.list, now);
                return (updated || updated.error() != values::Rhino_error::mismatched) ? state->current().and_then(&Defined_grips::access) : std::nullopt;
            };
            std::ranges::for_each(drawn(settings).and_then(refresh), [&](const List_access& shown) {
                auto& list = *shown.list;
                const auto apply_status = [&](const auto& bound) {
                    const auto [target, part] = bound;
                    const auto& grip = target.get();
                    const CRhinoGripStatus* const status = settings.m_grip_status.At(grip.m_grip_index);
                    const Mark_state marked = status == nullptr ? Mark_state{.hidden = grip.IsHidden()}
                                                                : Mark_state{
                                                                      .selected = status->m_bHighlighted,
                                                                      .locked = status->m_bLocked,
                                                                      .hidden = !status->m_bVisible,
                                                                      .tint = status->m_bAffectedBySoftTransform ? std::optional{settings.m_soft_transform_color} : std::nullopt
                                                                  };
                    mark(list, part, marked);
                    return status != nullptr && status->m_bCulled ? std::optional{part} : std::nullopt;
                };
                auto culled = live(list) | std::views::transform(apply_status) | std::views::join | std::ranges::to<std::vector>();
                std::ranges::sort(culled);
                shown.draw(settings.m_dp, {.inputs = binding_.inputs, .culled = culled}, now);
            });
        });
    }

private:
    auto drawn(const CRhinoDrawGripsSettings& settings) const -> std::optional<List_access> {
        const bool moving = !edit_->gesture.holds.empty() || edit_->phase == Grip_phase::submitted || m_bNewLocation;
        return (moving ? settings.m_bDrawDynamicStuff : settings.m_bDrawStaticStuff) ? access() : std::nullopt;
    }

    // --- [NEIGHBORS]

public:
    auto NeighborGrip(int index, int dr, int ds, int dt, bool wrap) const -> CRhinoGripObject* override {
        const auto now = Clock::now();
        return ds == 0 && dt == 0 && dr != 0 ? values::contain(std::array<CRhinoGripObject*, 1>{}, [&] { return adjacent_to(index, wrap, now, dr); }).front() : nullptr;
    }

    auto GetNeighborGrips(int index, ON_SimpleArray<CRhinoGripObject*>& neighbors, bool wrap) const -> int override {
        const auto now = Clock::now();
        return values::contain(0, [&] {
            const int first = neighbors.Count();
            const auto adjacent = adjacent_to(index, wrap, now, -1, 1);
            std::ranges::for_each(adjacent | std::views::filter([&neighbors](CRhinoGripObject* grip) { return grip != nullptr && neighbors.Search(grip) < 0; }),
                [&neighbors](CRhinoGripObject* grip) { neighbors.Append(grip); });
            return neighbors.Count() - first;
        });
    }

private:
    auto adjacent_to(int index, bool wrap, Clock::time_point now, std::same_as<int> auto... directions) const -> std::array<CRhinoGripObject*, sizeof...(directions)> {
        struct Placed_grip {
            double parameter;
            int grip;
        };

        const auto slot = static_cast<std::size_t>(index);
        const auto shown = index >= 0 && std::cmp_less(index, grips_.size()) ? access() : std::nullopt;
        const auto around = [&](const List_access& held) {
            List& list = *held.list;
            const Rows& rows = *list.rows;
            const auto along = [&rows](std::uint32_t part) {
                const auto motions = drag_motions(rows, part);
                const auto found = std::ranges::find(motions, rhino_motion_kind_along, &rhino_motion::kind);
                return borrowed(found == motions.end() ? nullptr : &*found);
            };
            const auto target = part_of(list, grips_[slot]);
            return target.and_then(along).and_then([&](const rhino_motion& motion)->std::optional<std::array<CRhinoGripObject*, sizeof...(directions)>> {
                const rhino_track& track = rows.tracks[motion.track];
                const auto position = [&](const auto& bound) -> std::optional<Placed_grip> {
                    const auto [grip, part] = bound;
                    const auto next = along(part);
                    return next && !grip.get().IsHidden() && same(rows, track, rows.tracks[next->track])
                               ? std::optional{Placed_grip{.parameter = list.values[next->components.first].current, .grip = grip.get().m_grip_index}}
                               : std::nullopt;
                };
                auto ordered = live(list) | std::views::transform(position) | std::views::join | std::ranges::to<std::vector>();
                std::ranges::sort(ordered, {}, [](const Placed_grip& row) { return std::pair{row.parameter, row.grip}; });
                const auto at = std::ranges::find(ordered, index, &Placed_grip::grip);
                const auto count = std::ssize(ordered);
                const auto neighbors = [&] {
                    const auto offset = at - ordered.begin();
                    const auto outside = [count](std::ptrdiff_t neighbor) { return neighbor < 0 || neighbor >= count; };
                    const auto closed = [&] {
                        const auto curve = curve_of(Reader{list, viewless(list, now), *target}, track);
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

    // --- [DRAGGING]

public:
    auto begin(const Defined_grip& grip, CRhinoGetPoint& getter, Clock::time_point now) -> bool {
        const auto& active = edit_->gesture.input;
        return edit_->phase == Grip_phase::ready && ((active && active->getter == getter.SerialNumber()) || begin_drag(grip, getter, now));
    }

    auto Reset() -> void override {
        values::contain([this, state = edit_] {
            CRhinoObjectGrips::Reset();
            Grip_edit::cancel(state, Clock::now());
        });
    }

    auto ResetMeshes() -> void override {
        values::contain([this, state = edit_] {
            CRhinoObjectGrips::ResetMeshes();
            Grip_edit::cancel(state, Clock::now());
        });
    }

private:
    auto begin_drag(const Defined_grip& grip, CRhinoGetPoint& getter, Clock::time_point now) -> bool {
        const auto state = edit_;
        const int index = grip.m_grip_index;
        state->gesture.finish(now);
        const auto shown = live_edit(state);
        const auto viewport = viewport_of(getter);
        const auto part = shown.and_then([&](const List_access& list) { return part_of(*list.list, grip); });
        const Grip_input input{.getter = getter.SerialNumber(), .viewport = viewport.transform(serial_of).value_or(0U)};
        return require(part && viewport && viewport->DocumentRuntimeSerialNumber() == state->owner.document && !state->gesture.input, values::Rhino_error::missing)
            .and_then([&] { return press(shown->list, grip, *part, viewport, getter, now); })
            .and_then([&](Hold pressed) {
                const Guide& guide = pressed->drag->guide;
                return require(live_edit(state) && !state->gesture.input && viewport::viewport_of(input.viewport, state->owner.document), values::Rhino_error::missing)
                    .and_then([&] { return apply(guide, getter); })
                    .and_then([&] {
                        const auto excluded = guide.excluded.and_then([](const CRhinoObjRef& reference) { return borrowed(reference.Object()); }).or_else([&] { return state->object(); });
                        std::ranges::for_each(excluded, [&getter](const CRhinoObject& object) { getter.ProhibitObjectSnap(&object); });
                        state->gesture.input = input;
                        return state->gesture.capture(index, std::move(pressed));
                    });
            })
            .has_value();
    }

    static auto viewport_of(std::optional<const CRhinoGetPoint&> getter) -> std::optional<const CRhinoViewport&> {
        return getter.and_then([](const CRhinoGetPoint& point) { return borrowed<const CRhinoView>(point.View()); }).and_then([](const CRhinoView& view) {
            return std::optional<const CRhinoViewport&>{view.ActiveViewport()};
        });
    }

    auto press(const std::shared_ptr<List>& list,
        const Defined_grip& grip,
        std::uint32_t part,
        std::optional<const CRhinoViewport&> viewport,
        std::optional<const CRhinoGetPoint&> getter,
        Clock::time_point now) const -> std::expected<Hold, values::Rhino_error> {
        const ON_3dPoint point = grip.GripBasePoint();
        const auto document = edit_->owner.document;
        return viewport ? pointer_at(*viewport, point, getter, now).and_then([&](const Pointer& at) { return widgets::press(list, part, at, document, *viewport); })
                        : widgets::press(list, part, {.point = point, .at = now}, document);
    }

    auto follow(const std::shared_ptr<List>& list, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
        const auto state = edit_;
        auto& gesture = state->gesture;
        const auto moved = live(*list) | std::views::filter([](const auto& row) { return row.first.get().GripMoved(); }) | std::views::transform([](const auto& row) {
            return row.first.get().m_grip_index;
        }) | std::ranges::to<std::vector>();
        const auto current = [&] { return state->phase == Grip_phase::sampling && state->current() && binding_.hosted() && !list->pending && !stale(*list); };
        const auto visit = [&](auto work) {
            return each(moved, [&](int index) {
                return require(current(), values::Rhino_error::missing).and_then([&] {
                    const auto& grip = grips_[static_cast<std::size_t>(index)];
                    const auto& input = gesture.input;
                    const auto viewport = input.and_then([&](const Grip_input& held) { return viewport::viewport_of(held.viewport, state->owner.document); });
                    const auto getter = borrowed<const CRhinoGetPoint>(m_owner_object->Document()->InGetPoint());
                    const bool ready = !input || (viewport && (!getter || (getter->SerialNumber() == input->getter && viewport_of(getter).transform(serial_of) == input->viewport)));
                    return require(ready, values::Rhino_error::missing).and_then([&] { return work(grip, viewport, getter); });
                });
            });
        };
        const auto begin = [&](const Defined_grip& grip, auto viewport, auto getter) {
            const int index = grip.m_grip_index;
            const auto existing = data::outcomes::find(gesture.holds, index);
            const auto capture = [&](std::uint32_t part) {
                return press(list, grip, part, viewport, getter, now).and_then([&](Hold held) {
                    return require(current(), values::Rhino_error::missing).and_then([&] { return gesture.capture(index, std::move(held)); });
                });
            };
            return existing ? require((*existing)->authority->active(), values::Rhino_error::declined) : present(part_of(*list, grip), values::Rhino_error::missing).and_then(capture);
        };
        const auto drag = [&](const Defined_grip& grip, auto viewport, auto getter) {
            return present(data::outcomes::find(gesture.holds, grip.m_grip_index), values::Rhino_error::missing).and_then([&](const Hold& held) {
                const auto motion = grip.xform();
                const auto sample = [&] {
                    const auto ray = grip.ray(viewport->RuntimeSerialNumber());
                    const auto location = grip.GripLocation();
                    return pointer_at(*viewport, ray ? ray->from : location, getter, now).and_then([&](Pointer pointer) {
                        pointer.point = location;
                        pointer.ray = ray.value_or(pointer.ray);
                        return widgets::move(*held, *viewport, pointer);
                    });
                };
                return viewport && motion.IsTranslation() ? sample() : apply_move(*held, motion, now);
            });
        };
        const auto sample_all = [&] {
            const auto displaced = gesture.primary.and_then([&list](const Holding& primary) {
                const auto& authority = *primary.authority;
                return borrowed(authority.active() && list->interaction.held(authority.contact.hold) != primary.part() ? &primary : nullptr);
            });
            std::ranges::for_each(displaced, [&](const Holding& primary) {
                const auto pressed = primary.part().transform([hold = primary.authority->contact.hold](std::uint32_t at) { return Press{.part = at, .faulted = false, .hold = hold}; });
                interact(*list, now, [&pressed](Interaction& next) { next.pressed = pressed; });
            });
            return visit(drag);
        };
        const auto retained = [&] { return require(current(), values::Rhino_error::missing); };
        return visit(begin).and_then(retained).and_then(sample_all).and_then(retained);
    }

    // --- [REPLACEMENT]

public:
    auto DeleteGrips(ON_SimpleArray<int>& deleted) -> CRhinoObject* override { return deleted.Count() == 0 ? nullptr : replace(std::span{std::as_const(deleted)}, Clock::now()).release(); }

    auto NewObject() -> CRhinoObject* override { return replace({}, Clock::now()).release(); }

private:
    static auto live_edit(const std::shared_ptr<Grip_edit>& state) -> std::optional<List_access> {
        const auto& input = state->gesture.input;
        const bool ready = state->phase == Grip_phase::ready && (!input || viewport::viewport_of(input->viewport, state->owner.document));
        return ready ? state->current().and_then([](const Defined_grips& grips) {
            return grips.binding_.hosted().and_then([&](List_access shown) { return !shown.list->pending && !grips.stale(*shown.list) ? std::optional{std::move(shown)} : std::nullopt; });
        })
                     : std::nullopt;
    }

    auto replace(std::span<const int> deleted, Clock::time_point now) -> std::unique_ptr<CRhinoObject> {
        return values::contain(std::unique_ptr<CRhinoObject>{}, [this, deleted, now] -> std::unique_ptr<CRhinoObject> {
            const values::Protected_region region;
            const auto refuse = [&] {
                std::ranges::for_each(refusal(), [now](Grip_replacement& refused) { values::post(std::bind_front(&Grip_replacement::complete, std::move(refused), now)); });
                return std::unique_ptr<CRhinoObject>{};
            };
            const auto perform = [&] {
                const auto state = edit_;
                const auto accept = [&](const List_access& shown) {
                    const auto valid = [&](int index) { return index >= 0 && std::cmp_less(index, grips_.size()) && part_of(*shown.list, grips_[static_cast<std::size_t>(index)]).has_value(); };
                    const bool usable = deleted.empty() ? update(shown.list, now) && state->gesture.active() : std::ranges::all_of(deleted, valid);
                    return usable ? std::optional{shown} : std::nullopt;
                };
                const auto send = [&](const List_access& shown) {
                    const auto part = [&](int index) { return *part_of(*shown.list, grips_[static_cast<std::size_t>(index)]); };
                    const auto parts = std::flat_set<std::uint32_t>{std::from_range, deleted | std::views::transform(part)}.extract();
                    return request(shown.list, parts);
                };
                const auto withdraw = [&] {
                    Grip_edit::cancel(state, now);
                    return std::unique_ptr<CRhinoObject>{};
                };
                const auto shown = live_edit(state).and_then(accept);
                return shown ? send(*shown) : withdraw();
            };
            return !values::on_main_thread() ? refuse() : !deleted.empty() && !edit_->gesture.holds.empty() ? nullptr : perform();
        });
    }

    auto request(const std::shared_ptr<List>& list, std::span<const std::uint32_t> deleted) -> std::unique_ptr<CRhinoObject> {
        const auto binding = binding_;
        const auto state = edit_;
        const auto product = m_grips_id;
        const bool external = !deleted.empty() || !binding.shell;
        const auto held = edit_->gesture.primary;
        const auto contact = held.transform(&Holding::contact);
        const auto pending = std::make_shared<Grip_replacement>(Grip_replacement{
            .list = list,
            .registration = binding.registration.lock(),
            .result = {.request = next_token(), .source_serial = state->serial, .replacement_serial = {}, .installed = {}, .status = rhino_status_declined},
            .gesture = std::exchange(edit_->gesture, {}),
            .contact = contact,
            .viewport = deleted.empty() ? held.transform(&Holding::viewport).value_or(ON_nil_uuid) : ON_nil_uuid,
            .source = state->owner
        });
        when_idle(product, [state, pending, prior = status(), token = binding.token, host = binding.host, copy = !binding.shell](Clock::time_point now) {
            const auto restore = [&](const CRhinoObject& object) {
                const auto current = installed(object, pending->registration, token).and_then([&](Defined_grips& grips) { return borrowed(grips.binding_.host == host ? &grips : nullptr); });
                std::ranges::for_each(current, [&prior](Defined_grips& grips) { grips.inherit(prior); });
            };
            const auto failed = [](rhino_status failure) static { return std::optional{failure}; };
            const auto outcome = pending->offered.and_then(
                [&](bool handed) { return handed ? values::pooled_catch(failed, [&] { return pending->installed(copy, restore); }) : std::optional{pending->result.status}; });
            std::ranges::for_each(outcome, [&](rhino_status status) {
                pending->result.status = status;
                state->phase = Grip_phase::ready;
                pending->complete(now);
            });
            return outcome.has_value();
        });
        edit_->phase = Grip_phase::submitted;
        std::ranges::for_each(pending->gesture.holds | std::views::values, [](const Hold& moving) static { ++moving->authority->sample_version; });
        std::unique_ptr<CRhinoObject> candidate;
        const auto prepare = [&] -> std::expected<void, values::Rhino_error> {
            CRhinoObject* supplied = nullptr;
            const auto slot = external ? std::optional<CRhinoObject*&>{supplied} : std::nullopt;
            const auto event = Event{
                .point = held ? held->drag->sampled : ON_3dPoint::Origin,
                .replacement = slot,
                .object = pending->source,
                .kind = rhino_display_event_kind_dropped,
                .viewport = pending->viewport,
                .grip_replacement = pending->result,
                .contact = pending->contact
            };
            const auto edit = [&] {
                const auto sample = pending->gesture.sample();
                return deleted.empty() ? raise(*list, event, borrowed(sample.get()))
                                       : list->registration.ask(rhino_display_event{
                                             .replacement = &supplied,
                                             .object = pending->source,
                                             .kind = rhino_display_event_kind_grips_deleted,
                                             .held = no_part,
                                             .parts = deleted.data(),
                                             .part_count = deleted.size(),
                                             .grip_replacement = &pending->result
                                         });
            };
            auto native = external ? nullptr : binding.shell(*m_owner_object);
            const auto prepared = require(external || native, values::Rhino_error::declined).and_then(edit);
            auto* const received = supplied;
            candidate = received != nullptr && received->DocumentRuntimeSerialNumber() == CRhinoDoc::NullRuntimeSerialNumber ? std::unique_ptr<CRhinoObject>{received} : std::move(native);
            const auto handoff = [&] {
                return require(binding.hosted() && (!deleted.empty() || pending->gesture.active()), values::Rhino_error::missing)
                    .and_then([&] { return values::object_of(pending->source); })
                    .and_then([&](const CRhinoObject&) { return require(state->current().has_value(), values::Rhino_error::mismatched); });
            };
            return prepared.and_then([&] { return require(candidate != nullptr, values::Rhino_error::declined); }).and_then(handoff).and_then([&] { return pending->track(*candidate, product); });
        };
        pending->result.status = values::pooled_catch(
            std::identity{}, [&] { return values::status_of(require(!deleted.empty() || RhinoApp().ActiveDoc() == m_owner_object->Document(), values::Rhino_error::unsupported).and_then(prepare)); });
        const bool offered = pending->result.status == rhino_status_done;
        pending->result.replacement_serial = offered ? candidate->RuntimeSerialNumber() : 0U;
        pending->offered = offered;
        return offered ? std::move(candidate) : nullptr;
    }

    auto refusal() const -> std::optional<Grip_replacement> {
        auto list = receipt_list_.lock();
        return list ? std::optional{Grip_replacement{
                          .list = std::move(list),
                          .registration = binding_.registration.lock(),
                          .result = {.request = next_token(), .source_serial = edit_->serial, .replacement_serial = {}, .installed = {}, .status = rhino_status_unsupported},
                          .viewport = ON_nil_uuid,
                          .source = edit_->owner
                      }}
                    : std::nullopt;
    }
};

auto Grip_edit::current() const -> std::optional<Defined_grips&> {
    return object().and_then([this](const CRhinoObject& found) { return Defined_grips::installed(found, registration, token); }).and_then([this](Defined_grips& held) {
        return borrowed(held.edit_.get() == this ? &held : nullptr);
    });
}

Defined_grip::Defined_grip(Defined_grips& owner, int index, Part_reference part)
    : owner_{owner}, part_{part} {
    m_grip_owner = &owner;
    m_grip_index = index;
    EnableGetGripPointXform(true);
}

auto Defined_grip::AddDragConstraints(CRhinoGetPoint& getter) const -> bool {
    const Clock::time_point now = Clock::now();
    return values::contain(false, [this, &getter, now] {
        const values::Protected_region region;
        return values::on_main_thread() && owner_.begin(*this, getter, now);
    });
}

auto Defined_grip::IsDeletable() const -> bool { return owner_.deletable(); }

auto Defined_grip::Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int {
    const auto now = Clock::now();
    return values::contain(0, [this, &context, &picked, now] {
        const auto visible = [&] {
            const auto& port = context.m_view->ActiveViewport();
            return IsActiveInViewport(port) && (!RhinoCullControlPolygon() || IsVisibleInViewport(port));
        };
        return !IsHidden() && context.m_pick_style != CRhinoPickContext::no_pick && (context.m_view == nullptr || visible())
                   ? owner_.access()
                         .transform([&](const List_access& shown) {
                             return Defined_grips::part_of(*shown.list, *this)
                                 .transform(
                                     [&](std::uint32_t part) { return pick(*this, *shown.list, context, {.inputs = hold_inputs, .parts = rhino_range{.first = part, .count = 1U}}, picked, now); })
                                 .value_or(0);
                         })
                         .value_or(0)
                   : 0;
    });
}

class Grips_host final : public Host {
public:
    explicit Grips_host(Grip_owner owner)
        : Host{std::vector{owner.binding.list}}, owner_{std::move(owner)} {}

    ~Grips_host() override {
        values::contain([this] {
            const auto registration = owner_.binding.registration.lock();
            std::ranges::for_each(borrowed(registration.get()), [&](Grips& state) {
                *owner_.binding.attached = false;
                state.release(owner_);
                const auto detach = [registration, owner = owner_] -> bool {
                    return object(*registration, owner)
                        .transform([&](const CRhinoObject& found) {
                            const_cast<CRhinoObject&>(found).EnableGrips(false);
                            return !object(*registration, owner);
                        })
                        .value_or(true);
                };
                const bool detached = detach();
                const auto retry = detached ? std::nullopt : std::optional{[detach](Clock::time_point) { return detach(); }};
                std::ranges::for_each(retry, [&state](const auto& work) { when_idle(state.id(), work); });
            });
        });
    }

    auto attached(const CRhinoViewport& viewport) const -> bool override {
        const auto state = owner_.binding.registration.lock();
        return state && !state->closed() && *owner_.binding.attached && covers(owner_.document, viewport);
    }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return values::contain(false, [this, &viewport] {
            const auto state = owner_.binding.registration.lock();
            const auto installed = state && attached(viewport) ? object(*state, owner_) : std::nullopt;
            return installed.transform([&viewport](const CRhinoObject& held) { return held.GripsOn() != 0 && covers(held, viewport); }).value_or(false);
        });
    }

private:
    static auto object(const Grips& state, const Grip_owner& owner) -> std::optional<const CRhinoObject&> {
        const auto* const held = CRhinoObject::FromId(owner.document, owner.object);
        return borrowed(held != nullptr && held->m_grips != nullptr && state.owns_grips(*held->m_grips, owner.binding.token) ? held : nullptr);
    }

    Grip_owner owner_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Grip_binding::access() const -> std::optional<List_access> {
    const auto registry = registration.lock();
    const bool live = (!attached || *attached) && (registry ? !registry->closed() : host == rhino_handle{});
    return live ? access_of(display, list) : std::nullopt;
}

auto Grip_binding::hosted() const -> std::optional<List_access> {
    return access().and_then([this](const List_access& shown) { return host == rhino_handle{} || shown.state->hosts.find(host) ? std::optional{shown} : std::nullopt; });
}

auto Enabler_slot::TurnOnGrips(CRhinoObject* object) const -> void {
    const Clock::time_point now = Clock::now();
    values::contain([&] {
        return present(object, values::Rhino_error::missing).and_then([&](CRhinoObject& target) {
            const auto document = target.DocumentRuntimeSerialNumber();
            const auto serial = target.RuntimeSerialNumber();
            const auto newest =
                std::ranges::find_last_if(owners, [&](const Grip_owner& owner) { return owner.document == document && owner.object == target.ModelObjectId() && owner.binding.hosted(); });
            return require(!newest.empty(), values::Rhino_error::missing)
                .and_then([&] {
                    const auto& binding = newest.front().binding;
                    const auto registry = binding.registration.lock();
                    const bool retained = target.m_grips && registry && registry->owns_grips(*target.m_grips, binding.token);
                    return retained ? all<values::Rhino_error>() : enable(target, m_grips_id, binding, now);
                })
                .or_else([&](values::Rhino_error) -> std::expected<void, values::Rhino_error> {
                    const auto* const found = CRhinoObject::FromRuntimeSerialNumber(document, serial);
                    const auto fallback = borrowed(found != nullptr && !found->IsDeleted() && !found->m_grips ? found : nullptr);
                    std::ranges::for_each(fallback, [](const CRhinoObject& current) { const_cast<CRhinoObject&>(current).EnableGrips(true); });
                    return {};
                });
        });
    });
}

Grips::Grips(const ON_UUID& product, std::stop_token closing)
    : slot_{values::process_slot<Enabler_slot>(product)}, closing_{std::move(closing)} {
    std::call_once(slot_.registration, [&] {
        slot_.m_grips_id = product;
        slot_.registered = RhinoApp().FindGripsEnabler(product) == &slot_ || RhinoApp().RegisterGripsEnabler(&slot_);
    });
}

auto Grips::attach(const CRhinoObject& object, Grip_owner owner, Clock::time_point now) -> std::expected<std::shared_ptr<Host>, values::Rhino_error> {
    std::list<Grip_owner> pending;
    const auto& added = pending.emplace_back(std::move(owner));
    std::shared_ptr<Host> host = std::make_shared<Grips_host>(added);
    return enable(object, id(), added.binding, now).transform([&] {
        const auto replaced = [&](const Grip_owner& held) { return held.document == added.document && held.object == added.object && held.binding.registration.lock().get() == this; };
        std::ranges::for_each(slot_.owners | std::views::filter(replaced), [](const Grip_owner& held) static { *held.binding.attached = false; });
        slot_.owners.remove_if(replaced);
        slot_.owners.splice(slot_.owners.end(), pending);
        return std::move(host);
    });
}

auto Grips::release(const Grip_owner& owner) noexcept -> void {
    std::erase_if(slot_.owners, [&owner](const Grip_owner& held) { return held.binding.token == owner.binding.token; });
}

auto Grips::register_grips(const CRhinoObjectGrips& grips, std::uint64_t token) -> void {
    active_gate_.run([&] { active_.insert_or_assign(&grips, token); });
}

auto Grips::unregister_grips(const CRhinoObjectGrips& grips) -> void {
    active_gate_.run([&] { active_.erase(&grips); });
}

auto Grips::owns_grips(const CRhinoObjectGrips& grips, std::uint64_t token) const noexcept -> bool {
    return active_gate_.run([&] noexcept { return data::outcomes::find(active_, &grips) == token; });
}

auto enable(const CRhinoObject& object, const ON_UUID& id, Grip_binding binding, Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return Defined_grips::install(object, id, std::move(binding), now).transform([](Defined_grips&) {});
}

auto attach_grips(const State& state, rhino_handle list, const rhino_host& host, Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    Grips& grips = *state.grips;
    const auto attach = [&](const std::shared_ptr<List>&, const CRhinoObject& found) {
        return add_host(*state.scene, [&](rhino_handle added) {
            return grips.attach(found,
                Grip_owner{
                    .binding =
                        {.display = state.scene,
                            .list = list,
                            .registration = state.grips,
                            .token = grips.allocate_token(),
                            .attached = std::make_shared<bool>(true),
                            .host = added,
                            .deletable = host.grips_deletable},
                    .document = found.DocumentRuntimeSerialNumber(),
                    .object = found.ModelObjectId()
                },
                now);
        });
    };
    const auto registered = require(grips.registered(), values::Rhino_error::declined);
    return build_from(attach, registered.and_then([&] { return state.scene->lists.find(list); }), values::object_of(host.data.grips));
}

}
