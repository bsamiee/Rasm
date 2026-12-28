#include "grips.hpp"

#include <ankerl/unordered_dense.h>
#include <boost/scope/scope_exit.hpp>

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
#include <limits>
#include <map>
#include <memory>
#include <mutex>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <stop_token>
#include <utility>
#include <vector>

#include "attachments.hpp"
#include "interactions.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/identities.hpp"
#include "rhino/values/registrations.hpp"
#include "rhino/values/threads.hpp"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/drawing/rulers.hpp"
#include "rhino/widgets/interaction/constraints.hpp"
#include "rhino/widgets/interaction/solvers.hpp"
#include "rhino/widgets/interaction/transforms.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets::hosts {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Grip_input {
    unsigned int getter;
    unsigned int viewport;
    int index;
};

struct Grip_gesture {
    std::map<int, interaction::Hold> holds;
    std::optional<Grip_input> input{};

    auto primary() const -> std::optional<const interaction::Holding&> {
        const auto pressed = input ? holds.find(input->index) : holds.end();
        const auto first = pressed == holds.end() ? holds.begin() : pressed;
        return values::borrowed<const interaction::Holding>(first == holds.end() ? nullptr : first->second.get());
    }

    auto finish(drawing::Clock::time_point now, std::optional<bool> installed = {}) -> void {
        const auto first = primary();
        auto released = std::exchange(holds, {});
        input.reset();
        std::ranges::for_each(installed, [first](bool accepted) { accepted ? drawing::hold(*first->list) : drawing::restore(*first->list); });
        const auto dismissed = [first, silently = installed.has_value()](const auto& row) { return silently || (!first || row.second.get() != &*first); };
        std::ranges::for_each(released | std::views::filter(dismissed) | std::views::values, [now](interaction::Hold& hold) { interaction::dismiss(std::move(hold), now); });
    }
};

enum class Grip_phase : std::uint8_t { ready, interrupted, submitted };

struct Grip_edit {
    Grip_gesture gesture{};
    Grip_phase phase{Grip_phase::ready};
};

struct Grip_status {
    int selected{};
    bool highlighted{};
    ON::object_mode mode{ON::normal_object};

    static auto mode_of(const CRhinoGripObject& grip) -> ON::object_mode { return grip.IsHidden() ? ON::hidden_object : grip.IsLocked() ? ON::locked_object : ON::normal_object; }

    static auto of(const CRhinoGripObject& grip) -> Grip_status { return {.selected = grip.IsSelected(), .highlighted = grip.IsHighlighted() != 0, .mode = mode_of(grip)}; }

    auto restore(const CRhinoGripObject& grip, CRhinoDoc& doc) const -> void {
        constexpr auto changed = [](auto previous, auto next) static { return previous == next ? std::nullopt : std::optional{next}; };
        const auto previous = mode_of(grip);
        const auto clear = previous == ON::normal_object ? std::nullopt : changed(mode, previous);
        const auto apply = mode == ON::normal_object ? std::nullopt : changed(previous, mode);
        std::ranges::for_each(clear, [&](ON::object_mode from) { std::invoke(from == ON::hidden_object ? &CRhinoDoc::ShowObject : &CRhinoDoc::UnlockObject, doc, CRhinoObjRef{&grip}, true); });
        std::ranges::for_each(changed(grip.IsSelected(), selected), [&grip](int selection) { grip.Select(selection != 0, false, selection == 2); });
        std::ranges::for_each(changed(grip.IsHighlighted() != 0, highlighted), [&grip](bool highlight) { grip.Highlight(highlight); });
        std::ranges::for_each(apply, [&](ON::object_mode to) { std::invoke(to == ON::hidden_object ? &CRhinoDoc::HideObject : &CRhinoDoc::LockObject, doc, CRhinoObjRef{&grip}, true); });
    }
};

struct Saved_grip {
    Part_reference part;
    Grip_status status;
};

struct Grip_shell final : ON_UserData {
    std::shared_ptr<const ON_UUID> lifetime;

    Grip_shell(const ON_UUID& marker, const ON_UUID& product)
        : ON_UserData{marker, product, 0U}, lifetime{std::make_shared<const ON_UUID>(marker)} {}

    Grip_shell(const Grip_shell&) = delete;
    auto operator=(const Grip_shell&) -> Grip_shell& = delete;
};

struct Grip_replacement {
    std::shared_ptr<drawing::List> list;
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
        return values::require(ON_CreateUuid(marker), values::Rhino_error::failed).and_then([&] {
            auto held = std::make_unique<Grip_shell>(marker, product);
            return values::require(candidate.AttachUserData(held.get()), values::Rhino_error::declined).transform([&] { shell = held.release()->lifetime; });
        });
    }

    auto complete(drawing::Clock::time_point now) noexcept -> void {
        values::contain([&] { gesture.finish(now, gesture.primary() ? std::optional{result.status == rhino_status_done} : std::nullopt); });
        values::contain([this] {
            interaction::notify(*list, {.object = source, .kind = rhino_display_event_kind_grip_replacement_finished, .viewport = viewport, .grip_replacement = result, .contact = contact});
        });
    }

    auto installed(bool copy, std::invocable<const CRhinoObject&> auto restore) -> std::optional<rhino_status> {
        const auto document = values::document_of(source.document);
        return document && !document->get().IsClosing() ? installed(document->get(), copy, restore) : std::optional{rhino_status_missing};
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
            const auto adopted = values::borrowed(status == rhino_status_done ? candidate : nullptr);
            std::ranges::for_each(adopted, [&](const CRhinoObject& object) {
                result.installed = values::identity_of(object);
                values::contain(std::bind_front(restore, std::cref(object)));
            });
            return retire && !purged ? rhino_status_failed : status;
        });
    }
};

class Defined_grips;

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

    auto drag_state() noexcept -> std::optional<std::optional<Grip_ray>&> { return values::borrowed(values::on_main_thread() ? &drag_ : nullptr); }

    Defined_grips& owner_;
    Part_reference part_;
    std::optional<Grip_ray> drag_{};
};

class Defined_grips final : public CRhinoObjectGrips {
    static inline constinit std::atomic<std::uint64_t> issued{};

    static auto next_token() noexcept -> std::uint64_t { return issued.fetch_add(1U, std::memory_order_relaxed) + 1U; }

    static auto holds_of(const drawing::Rows& rows) {
        return drawing::indices_of(rows.parts) | std::views::filter([&rows](std::uint32_t part) { return holds(rows, part); });
    }

    auto live(this auto& self [[clang::lifetimebound]], const drawing::List& list) {
        return self.grips_
               | std::views::transform([&list](auto& grip) { return part_of(list, grip).transform([&](std::uint32_t part) { return std::pair{std::ref(grip), part}; }); })
               | std::views::join;
    }

    Grip_binding binding_;
    std::weak_ptr<drawing::List> receipt_list_;
    std::deque<Defined_grip> grips_;
    const std::shared_ptr<Grip_edit> edit_{std::make_shared<Grip_edit>()};
    rhino_object owner_;
    unsigned int serial_;
    std::uint64_t generation_{next_token()};
    std::uint64_t defined_{};
    std::uint64_t revision_{};
    bool renewing_{};

public:
    Defined_grips(const CRhinoObject& object, const ON_UUID& id, Grip_binding binding, drawing::Clock::time_point now)
        : CRhinoObjectGrips{CRhinoGripObject::custom_nodragline_grip}, binding_{std::move(binding)}, owner_{values::identity_of(object)}, serial_{object.RuntimeSerialNumber()} {
        auto detached = boost::scope::make_scope_exit([this] noexcept { m_grip_list.SetCount(0); });
        m_grips_id = id;
        std::ranges::for_each(access(), [&](const drawing::List_access& shown) {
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
        const auto now = drawing::Clock::now();
        m_grip_list.SetCount(0);
        values::contain([&] {
            const auto registration = binding_.registration.lock();
            std::ranges::for_each(values::borrowed(registration.get()), [this](Grips& state) { state.unregister_grips(*this); });
            cancel(now);
        });
    }

    static auto install(const CRhinoObject& object, const ON_UUID& id, Grip_binding binding, drawing::Clock::time_point now)
        -> std::expected<std::reference_wrapper<Defined_grips>, values::Rhino_error> {
        auto grips = std::make_unique<Defined_grips>(object, id, std::move(binding), now);
        const auto registration = grips->binding_.registration.lock();
        std::ranges::for_each(values::borrowed(registration.get()), [&](Grips& state) { state.register_grips(*grips, grips->binding_.token); });
        std::ranges::for_each(values::borrowed(object.m_grips), [&object](const CRhinoObjectGrips&) { const_cast<CRhinoObject&>(object).EnableGrips(false); });
        return values::require(object.m_grips == nullptr && const_cast<CRhinoObject&>(object).EnableCustomGrips(grips.get()), values::Rhino_error::declined).transform([&grips] {
            return std::ref(*grips.release());
        });
    }

    // --- [PARTS]

    static auto holds(const drawing::Rows& rows, std::uint32_t part) -> bool { return part < rows.parts.size() && rows.parts[part].input.kind == rhino_input_kind_hold; }

    auto access() const -> std::optional<drawing::List_access> { return binding_.access(); }

    auto deletable() const noexcept -> bool { return binding_.deletable; }

    static auto part_of(const drawing::List& list, const Defined_grip& grip) -> std::optional<std::uint32_t> {
        return grip.part().index_in(list).and_then([&list](std::uint32_t part) { return holds(*list.rows, part) ? std::optional{part} : std::nullopt; });
    }

private:
    auto stale(const drawing::List& list) const -> bool {
        return list.defined != defined_ && (std::ranges::distance(holds_of(*list.rows)) != std::ranges::ssize(grips_) || !std::ranges::all_of(grips_, [&](const Defined_grip& grip) {
            return part_of(list, grip).has_value();
        }));
    }

    static auto installed(const CRhinoObject& object, const std::weak_ptr<Grips>& registration, std::uint64_t token) -> std::optional<Defined_grips&> {
        const auto registry = registration.lock();
        auto* const grips = object.m_grips;
        return values::borrowed(
            registry && grips != nullptr && CRhinoObjectGrips::IsCustom(grips, registry->id()) && registry->owns_grips(*grips, token) ? static_cast<Defined_grips*>(grips) : nullptr);
    }

    static auto renew(rhino_object owner, unsigned int serial, std::uint64_t generation, const std::weak_ptr<Grips>& registration, std::uint64_t token, drawing::Clock::time_point now) -> bool {
        const auto* const object = CRhinoObject::FromId(owner.document, std::bit_cast<ON_UUID>(owner.id));
        const auto grips = object != nullptr && object->RuntimeSerialNumber() == serial ? installed(*object, registration, token) : std::nullopt;
        const auto retained = grips.and_then([generation](Defined_grips& held) { return values::borrowed(held.generation_ == generation ? &held : nullptr); });
        return retained
            .transform([object, now](Defined_grips& prior) {
                const auto shown = prior.access();
                prior.renewing_ = shown && prior.stale(*shown->list);
                const auto reconfigure = [&] {
                    const auto saved = prior.status();
                    return install(*object, prior.m_grips_id, prior.binding_, now).transform([&saved](Defined_grips& replacement) { replacement.inherit(saved); }).has_value();
                };
                return !prior.renewing_ || (prior.edit_->gesture.holds.empty() && prior.edit_->phase != Grip_phase::submitted && !CRhinoObjectGrips::Dragging(object->Document()) && reconfigure());
            })
            .value_or(true);
    }

    auto status() const -> std::vector<Saved_grip> {
        return grips_ | std::views::transform([](const Defined_grip& grip) static { return Saved_grip{.part = grip.part(), .status = Grip_status::of(grip)}; }) | std::ranges::to<std::vector>();
    }

    auto inherit(std::span<const Saved_grip> saved) -> void {
        std::ranges::for_each(access(), [&](const drawing::List_access& shown) {
            const auto rebind = [&](const Saved_grip& prior) { return prior.part.index_in(*shown.list).transform([&](std::uint32_t part) { return std::pair{part, prior.status}; }); };
            const auto by_part = saved | std::views::transform(rebind) | std::views::join | std::ranges::to<std::flat_map<std::uint32_t, Grip_status>>();
            std::ranges::for_each(live(std::as_const(*shown.list)), [&](const auto& bound) {
                const auto& [grip, part] = bound;
                const auto prior = by_part.find(part);
                (prior == by_part.end() ? Grip_status{} : prior->second).restore(grip.get(), *m_owner_object->Document());
            });
            drawing::redraw(*shown.list);
        });
    }

    // --- [PLACEMENT]

public:
    auto UpdateMesh(ON::mesh_type) -> void override { UpdateWidgetGeometry(); }

    auto UpdateWidgetGeometry() -> void override {
        const auto now = drawing::Clock::now();
        values::contain([this, now] {
            const values::Protected_region region;
            const auto shown = values::on_main_thread() ? access() : std::nullopt;
            std::ranges::for_each(shown, [this, now](const drawing::List_access& current) { return update(current.list, now); });
        });
    }

private:
    auto update(const std::shared_ptr<drawing::List>& list, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
        const auto move = [&] {
            return values::require(!list->pending && !stale(*list), values::Rhino_error::mismatched)
                .and_then([&] { return follow(list, now); })
                .or_else([&](values::Rhino_error error) -> std::expected<void, values::Rhino_error> {
                    edit_->phase = Grip_phase::interrupted;
                    edit_->gesture.finish(now);
                    return std::unexpected{error};
                });
        };
        const auto rebase = [&] {
            const auto revised = values::borrowed(edit_->gesture.holds.empty() && list->revision != revision_ ? list.get() : nullptr);
            std::ranges::for_each(revised, [this, now](drawing::List& current) { place(current, now); });
            return values::all();
        };
        return values::require(edit_->phase == Grip_phase::ready, values::Rhino_error::declined).and_then([&] { return std::exchange(m_bNewLocation, false) ? move() : rebase(); });
    }

    static auto axes_of(const drawing::Reader& reader, const rhino_motion& motion) -> std::optional<ON_Plane> {
        auto plane = drawing::moves_plane(motion) && motion.kind != rhino_motion_kind_scale
                         ? drawing::plane_at([&](std::size_t at) { return reader.value(motion.components.first + static_cast<std::uint32_t>(at)); })
                     : motion.kind == rhino_motion_kind_outward ? drawing::station_of(reader, motion)
                                                                : drawing::frame_at(reader, motion.plane, motion.origin);
        const auto align = [&] {
            std::array<ON_3dPoint, 1> points{};
            std::array<ON_3dVector, 1> tangents{};
            drawing::sample(reader, motion.rail, std::array{reader.value(motion.components.first)}, points, tangents);
            const auto rotate = [&] {
                ON_Xform adapted;
                adapted.Rotation(plane.xaxis, tangents.front(), plane.origin);
                return plane.Transform(adapted);
            };
            return tangents.front().IsNotZero() && rotate();
        };
        return plane.IsValid() && (motion.kind != rhino_motion_kind_along || align()) ? std::optional{plane} : std::nullopt;
    }

    auto place(drawing::List& list, drawing::Clock::time_point now) -> void {
        drawing::Evaluation& evaluation = drawing::viewless(list, now);
        std::ranges::for_each(live(list), [&](const auto& bound) {
            auto [target, part] = bound;
            auto& grip = target.get();
            grip.m_base_point = evaluation.placements[part].frame.origin;
            grip.SetPoint(grip.m_base_point);
            const drawing::Reader reader{list, evaluation, part};
            const auto motions = drawing::drag_motions(*list.rows, part);
            auto frames = motions | std::views::transform([&](const rhino_motion& motion) { return axes_of(reader, motion); }) | std::views::join;
            const auto first = frames.begin();
            grip.axes(first == frames.end() ? ON_Plane::World_xy : *first);
        });
        revision_ = list.revision;
        const auto renewal = stale(list) && !renewing_ ? std::optional{std::bind_front(&Defined_grips::renew, owner_, serial_, generation_, binding_.registration, binding_.token)} : std::nullopt;
        std::ranges::for_each(renewal, [this](const auto& work) {
            renewing_ = true;
            when_idle(m_grips_id, work);
        });
    }

    // --- [DRAWING]

public:
    auto Draw(CRhinoDrawGripsSettings& settings) -> void override {
        const drawing::Clock::time_point now = drawing::Clock::now();
        values::contain([&] {
            const values::Protected_region region;
            const auto refresh = [&](const drawing::List_access& current) {
                const auto updated = update(current.list, now);
                return updated || updated.error() != values::Rhino_error::mismatched ? std::optional{current} : std::nullopt;
            };
            std::ranges::for_each(drawn(settings).and_then(refresh), [&](const drawing::List_access& shown) {
                auto& list = *shown.list;
                const auto apply_status = [&](const auto& bound) {
                    const auto [target, part] = bound;
                    const auto& grip = target.get();
                    const CRhinoGripStatus* const status = settings.m_grip_status.At(grip.m_grip_index);
                    const drawing::Mark_state marked = status == nullptr ? drawing::Mark_state{.hidden = grip.IsHidden()}
                                                                         : drawing::Mark_state{
                                                                               .selected = status->m_bHighlighted,
                                                                               .locked = status->m_bLocked,
                                                                               .hidden = !status->m_bVisible,
                                                                               .tint = status->m_bAffectedBySoftTransform ? std::optional{settings.m_soft_transform_color} : std::nullopt
                                                                           };
                    drawing::mark(list, part, marked);
                    return status != nullptr && status->m_bCulled ? std::optional{part} : std::nullopt;
                };
                auto culled = live(list) | std::views::transform(apply_status) | std::views::join | std::ranges::to<std::vector>();
                std::ranges::sort(culled);
                shown.draw(settings.m_dp, {.inputs = binding_.inputs, .culled = culled}, now);
            });
        });
    }

private:
    auto drawn(const CRhinoDrawGripsSettings& settings) const -> std::optional<drawing::List_access> {
        const bool moving = !edit_->gesture.holds.empty() || edit_->phase == Grip_phase::submitted || m_bNewLocation;
        return (moving ? settings.m_bDrawDynamicStuff : settings.m_bDrawStaticStuff) ? access() : std::nullopt;
    }

    // --- [NEIGHBORS]

public:
    auto NeighborGrip(int index, int dr, int ds, int dt, bool wrap) const -> CRhinoGripObject* override {
        const auto now = drawing::Clock::now();
        return ds == 0 && dt == 0 && dr != 0 ? values::contain(std::array<CRhinoGripObject*, 1>{}, [&] { return adjacent_to(index, wrap, now, dr); }).front() : nullptr;
    }

    auto GetNeighborGrips(int index, ON_SimpleArray<CRhinoGripObject*>& neighbors, bool wrap) const -> int override {
        const auto now = drawing::Clock::now();
        return values::contain(0, [&] {
            const int first = neighbors.Count();
            const auto adjacent = adjacent_to(index, wrap, now, -1, 1);
            std::ranges::for_each(adjacent | std::views::filter([&neighbors](CRhinoGripObject* grip) { return grip != nullptr && neighbors.Search(grip) < 0; }),
                [&neighbors](CRhinoGripObject* grip) { neighbors.Append(grip); });
            return neighbors.Count() - first;
        });
    }

private:
    auto adjacent_to(int index, bool wrap, drawing::Clock::time_point now, std::same_as<int> auto... directions) const -> std::array<CRhinoGripObject*, sizeof...(directions)> {
        struct Rail_position {
            double parameter;
            int grip;
        };

        const auto slot = static_cast<std::size_t>(index);
        const auto shown = index >= 0 && std::cmp_less(index, grips_.size()) ? access() : std::nullopt;
        const auto around = [&](const drawing::List_access& held) {
            drawing::List& list = *held.list;
            const drawing::Rows& rows = *list.rows;
            const auto along = [&rows](std::uint32_t part) {
                const auto motions = drawing::drag_motions(rows, part);
                const auto found = std::ranges::find(motions, rhino_motion_kind_along, &rhino_motion::kind);
                return values::borrowed(found == motions.end() ? nullptr : &*found);
            };
            const auto target = part_of(list, grips_[slot]);
            return target.and_then(along).and_then([&](const rhino_motion& motion)->std::optional<std::array<CRhinoGripObject*, sizeof...(directions)>> {
                const rhino_rail& rail = rows.rails[motion.rail];
                const auto position = [&](const auto& bound) -> std::optional<Rail_position> {
                    const auto [grip, part] = bound;
                    const auto next = along(part);
                    return next && !grip.get().IsHidden() && drawing::same(rows, rail, rows.rails[next->rail])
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
                        const auto curve = drawing::curve_of(drawing::Reader{list, drawing::viewless(list, now), *target}, rail);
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
    auto begin(const Defined_grip& grip, CRhinoGetPoint& getter, drawing::Clock::time_point now) -> bool {
        const auto& active = edit_->gesture.input;
        return edit_->phase == Grip_phase::ready && ((active && active->getter == getter.SerialNumber()) || begin_drag(grip, getter, now));
    }

    auto Reset() -> void override {
        const auto now = drawing::Clock::now();
        values::contain([this, now] {
            cancel(now);
            CRhinoObjectGrips::Reset();
        });
    }

    auto ResetMeshes() -> void override {
        const auto now = drawing::Clock::now();
        values::contain([this, now] {
            cancel(now);
            CRhinoObjectGrips::ResetMeshes();
        });
    }

private:
    auto begin_drag(const Defined_grip& grip, CRhinoGetPoint& getter, drawing::Clock::time_point now) -> bool {
        edit_->gesture.finish(now);
        const auto viewport = viewport_of(getter);
        const auto shown = live_edit();
        const auto part = shown.and_then([&](const drawing::List_access& list) { return part_of(*list.list, grip); });
        return values::require(part && viewport && viewport->DocumentRuntimeSerialNumber() == owner_.document, values::Rhino_error::missing)
            .and_then([&] { return press(shown->list, grip, *part, viewport, getter, now); })
            .and_then([&](interaction::Hold pressed) {
                const auto authority = pressed->authority;
                const interaction::Settings& settings = pressed->drag->settings;
                return interaction::apply(settings, getter).and_then([&] {
                    const auto excluded = settings.excluded.and_then([](const CRhinoObjRef& reference) { return values::borrowed(reference.Object()); }).or_else([&grip] {
                        return values::borrowed<const CRhinoObject>(grip.Owner());
                    });
                    std::ranges::for_each(excluded, [&getter](const CRhinoObject& object) { getter.ProhibitObjectSnap(&object); });
                    edit_->gesture.input = Grip_input{.getter = getter.SerialNumber(), .viewport = viewport->RuntimeSerialNumber(), .index = grip.m_grip_index};
                    edit_->gesture.holds.try_emplace(grip.m_grip_index, std::move(pressed));
                    authority->announce();
                    return values::require(authority->active(), values::Rhino_error::declined);
                });
            })
            .has_value();
    }

    auto cancel(drawing::Clock::time_point now) const -> void {
        const auto release = [state = edit_, now] {
            state->phase = state->phase == Grip_phase::submitted ? Grip_phase::submitted : Grip_phase::ready;
            state->gesture.finish(now);
        };
        values::on_main_thread() ? release() : values::post(release);
    }

    auto document() const -> std::optional<const CRhinoDoc&> {
        return values::borrowed(m_owner_object).and_then([](const CRhinoObject& object) { return values::borrowed<const CRhinoDoc>(object.Document()); });
    }

    static auto viewport_of(std::optional<const CRhinoGetPoint&> getter) -> std::optional<const CRhinoViewport&> {
        return getter.and_then([](const CRhinoGetPoint& point) { return values::borrowed<const CRhinoView>(point.View()); }).and_then([](const CRhinoView& view) {
            return std::optional<const CRhinoViewport&>{view.ActiveViewport()};
        });
    }

    auto viewport_of(const Grip_input& input) const -> std::optional<const CRhinoViewport&> {
        const auto* const captured = CRhinoViewport::FromRuntimeSerialNumber(input.viewport);
        return values::borrowed<const CRhinoViewport>(captured != nullptr && captured->DocumentRuntimeSerialNumber() == owner_.document ? captured : nullptr);
    }

    auto press(const std::shared_ptr<drawing::List>& list,
        const Defined_grip& grip,
        std::uint32_t part,
        std::optional<const CRhinoViewport&> viewport,
        std::optional<const CRhinoGetPoint&> getter,
        drawing::Clock::time_point now) const -> std::expected<interaction::Hold, values::Rhino_error> {
        const ON_3dPoint point = grip.GripBasePoint();
        return viewport
                   ? interaction::pointer_at(*viewport, point, getter, now).and_then([&](const interaction::Pointer& at) { return interaction::press(list, part, at, owner_.document, *viewport); })
                   : interaction::press(list, part, {.point = point, .at = now}, owner_.document);
    }

    auto follow(const std::shared_ptr<drawing::List>& list, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
        const auto doc = document();
        const auto getter = doc.and_then([](const CRhinoDoc& found) { return values::borrowed<const CRhinoGetPoint>(found.InGetPoint()); });
        auto& gesture = edit_->gesture;
        const auto viewport = gesture.input.and_then([this](const Grip_input& captured) { return viewport_of(captured); });
        auto moved = live(*list) | std::views::filter([](const auto& row) static { return row.first.get().GripMoved(); });
        const auto begin = [&](const auto& bound) {
            const auto& grip = bound.first.get();
            const auto start = [&] {
                return press(list, grip, bound.second, viewport, getter, now).and_then([&](interaction::Hold held) {
                    const auto authority = held->authority;
                    gesture.holds.try_emplace(grip.m_grip_index, std::move(held));
                    authority->announce();
                    return values::require(authority->active(), values::Rhino_error::declined);
                });
            };
            const auto existing = gesture.holds.find(grip.m_grip_index);
            return existing == gesture.holds.end() ? start() : values::require(existing->second->authority->active(), values::Rhino_error::declined);
        };
        const auto drag = [&](const auto& bound) {
            const auto& grip = bound.first.get();
            const auto captured = gesture.holds.find(grip.m_grip_index);
            const auto move = [&](interaction::Holding& held) {
                const auto motion = grip.xform();
                const auto sample = [&] {
                    const auto ray = grip.ray(viewport->RuntimeSerialNumber());
                    return interaction::pointer_at(*viewport, ray ? ray->from : grip.GripLocation(), getter, now).and_then([&](interaction::Pointer pointer) {
                        pointer.point = grip.GripLocation();
                        pointer.ray = ray.value_or(pointer.ray);
                        return interaction::move(held, *viewport, pointer);
                    });
                };
                return viewport && motion.IsTranslation() ? sample() : interaction::apply_move(held, motion, now);
            };
            return values::present(captured == gesture.holds.end() ? nullptr : captured->second.get(), values::Rhino_error::missing).and_then(move);
        };
        const auto sample_all = [&] {
            const auto displaced = gesture.primary().and_then([&list](const interaction::Holding& primary) {
                const auto& authority = *primary.authority;
                return values::borrowed(authority.active() && list->interaction.held(authority.contact.hold) != primary.part() ? &primary : nullptr);
            });
            std::ranges::for_each(displaced, [&](const interaction::Holding& primary) {
                const auto pressed = primary.part().transform([hold = primary.authority->contact.hold](std::uint32_t at) { return drawing::Press{.part = at, .faulted = false, .hold = hold}; });
                interaction::interact(*list, now, [&pressed](drawing::Interaction& next) { next.pressed = pressed; });
            });
            return values::each(moved, drag);
        };
        const auto active = viewport_of(getter);
        const bool current = doc && (!gesture.input || (viewport && (!getter || (gesture.input->getter == getter->SerialNumber() && active && &*active == &*viewport))));
        return values::require(current, values::Rhino_error::missing).and_then([&] { return values::each(moved, begin); }).and_then(sample_all);
    }

    // --- [REPLACEMENT]

public:
    auto DeleteGrips(ON_SimpleArray<int>& deleted) -> CRhinoObject* override { return deleted.Count() == 0 ? nullptr : replace(std::span{std::as_const(deleted)}, drawing::Clock::now()).release(); }

    auto NewObject() -> CRhinoObject* override { return replace({}, drawing::Clock::now()).release(); }

private:
    auto live_edit() const -> std::optional<drawing::List_access> {
        const auto* const owner = CRhinoObject::FromId(owner_.document, std::bit_cast<ON_UUID>(owner_.id));
        const auto& input = edit_->gesture.input;
        const bool present = owner != nullptr && owner->RuntimeSerialNumber() == serial_ && owner->m_grips == this && (!input || viewport_of(*input));
        const auto candidate = present && edit_->phase == Grip_phase::ready ? binding_.hosted() : std::nullopt;
        return candidate.and_then([this](const drawing::List_access& shown) { return !shown.list->pending && !stale(*shown.list) ? std::optional{shown} : std::nullopt; });
    }

    auto replace(std::span<const int> deleted, drawing::Clock::time_point now) -> std::unique_ptr<CRhinoObject> {
        return values::contain(std::unique_ptr<CRhinoObject>{}, [this, deleted, now] -> std::unique_ptr<CRhinoObject> {
            const values::Protected_region region;
            const auto refuse = [&] {
                std::ranges::for_each(refusal(), [now](Grip_replacement& refused) { values::post(std::bind_front(&Grip_replacement::complete, std::move(refused), now)); });
                return std::unique_ptr<CRhinoObject>{};
            };
            const auto perform = [&] {
                const auto accept = [&](const drawing::List_access& shown) {
                    const auto valid = [&](int index) { return index >= 0 && std::cmp_less(index, grips_.size()) && part_of(*shown.list, grips_[static_cast<std::size_t>(index)]).has_value(); };
                    const bool usable = deleted.empty() ? update(shown.list, now) && edit_->gesture.primary() : std::ranges::all_of(deleted, valid);
                    const auto primary = edit_->gesture.primary();
                    return usable && (!primary || primary->authority->active()) ? std::optional{shown} : std::nullopt;
                };
                const auto send = [&](const drawing::List_access& shown) {
                    const auto part = [&](int index) { return *part_of(*shown.list, grips_[static_cast<std::size_t>(index)]); };
                    const auto parts = std::flat_set<std::uint32_t>{std::from_range, deleted | std::views::transform(part)}.extract();
                    return request(shown.list, parts);
                };
                const auto withdraw = [&] {
                    cancel(now);
                    return std::unique_ptr<CRhinoObject>{};
                };
                const auto shown = live_edit().and_then(accept);
                return shown ? send(*shown) : withdraw();
            };
            return !values::on_main_thread() ? refuse() : !deleted.empty() && !edit_->gesture.holds.empty() ? nullptr : perform();
        });
    }

    auto request(const std::shared_ptr<drawing::List>& list, std::span<const std::uint32_t> deleted) -> std::unique_ptr<CRhinoObject> {
        const auto binding = binding_;
        const auto generation = generation_;
        const auto product = m_grips_id;
        const bool external = !deleted.empty() || !binding.shell;
        const auto held = edit_->gesture.primary();
        const auto contact = held.and_then(interaction::contact_of);
        const auto pending = std::make_shared<Grip_replacement>(Grip_replacement{
            .list = list,
            .registration = binding.registration.lock(),
            .result = {.request = next_token(), .source_serial = serial_, .replacement_serial = {}, .installed = {}, .status = rhino_status_declined},
            .gesture = std::exchange(edit_->gesture, {}),
            .contact = contact,
            .viewport = deleted.empty() ? held.transform(&interaction::Holding::viewport).value_or(ON_nil_uuid) : ON_nil_uuid,
            .source = owner_
        });
        when_idle(product, [state = edit_, pending, prior = status(), token = binding.token, host = binding.host, copy = !binding.shell](drawing::Clock::time_point now) {
            const auto restore = [&](const CRhinoObject& object) {
                const auto current = installed(object, pending->registration, token).and_then([&](Defined_grips& grips) { return values::borrowed(grips.binding_.host == host ? &grips : nullptr); });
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
        std::unique_ptr<CRhinoObject> candidate;
        const auto prepare = [&] -> std::expected<void, values::Rhino_error> {
            void* supplied = nullptr;
            const auto slot = external ? std::optional<void*&>{supplied} : std::nullopt;
            const auto event = interaction::Event{
                .point = held ? held->drag->sampled : ON_3dPoint::Origin,
                .replacement = slot,
                .object = pending->source,
                .kind = rhino_display_event_kind_dropped,
                .viewport = pending->viewport,
                .grip_replacement = pending->result,
                .part = held.and_then(&interaction::Holding::part),
                .contact = pending->contact
            };
            const auto edit = [&] {
                const auto sample = held.and_then([](const interaction::Holding& pressing) static -> std::optional<const interaction::Edit_sample&> { return pressing.accepted; });
                return deleted.empty() ? interaction::raise(*list, event, sample)
                                       : list->registration.ask(rhino_display_event{
                                             .values = nullptr,
                                             .text = {},
                                             .replacement = &supplied,
                                             .value_count = {},
                                             .xform = {},
                                             .point = {},
                                             .object = pending->source,
                                             .component = {},
                                             .edit = {},
                                             .kind = rhino_display_event_kind_grips_deleted,
                                             .held = std::numeric_limits<std::uint32_t>::max(),
                                             .parts = deleted.data(),
                                             .part_count = deleted.size(),
                                             .scrubbed = nullptr,
                                             .grip_replacement = &pending->result
                                         });
            };
            auto native = external ? nullptr : binding.shell(*m_owner_object);
            const auto prepared = values::require(external || native, values::Rhino_error::declined).and_then(edit);
            auto* const received = static_cast<CRhinoObject*>(supplied);
            candidate = received != nullptr && received->DocumentRuntimeSerialNumber() == CRhinoDoc::NullRuntimeSerialNumber ? std::unique_ptr<CRhinoObject>{received} : std::move(native);
            const auto handoff = [&] {
                return values::object_of(pending->source).and_then([&](const CRhinoObject& owner) {
                    const auto grips = installed(owner, binding.registration, binding.token);
                    const bool current = owner.RuntimeSerialNumber() == pending->result.source_serial && grips && grips->generation_ == generation;
                    const auto acquired = pending->gesture.primary();
                    return binding.hosted() && (!acquired || acquired->authority->active()) ? values::require(current, values::Rhino_error::mismatched) : std::unexpected{values::Rhino_error::missing};
                });
            };
            return prepared.and_then([&] { return values::require(candidate != nullptr, values::Rhino_error::declined); }).and_then(handoff).and_then([&] {
                return pending->track(*candidate, product);
            });
        };
        pending->result.status = values::pooled_catch(std::identity{},
            [&] { return values::status_of(values::require(!deleted.empty() || RhinoApp().ActiveDoc() == m_owner_object->Document(), values::Rhino_error::unsupported).and_then(prepare)); });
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
                          .result = {.request = next_token(), .source_serial = serial_, .replacement_serial = {}, .installed = {}, .status = rhino_status_unsupported},
                          .viewport = ON_nil_uuid,
                          .source = owner_
                      }}
                    : std::nullopt;
    }
};

Defined_grip::Defined_grip(Defined_grips& owner, int index, Part_reference part)
    : owner_{owner}, part_{part} {
    m_grip_owner = &owner;
    m_grip_index = index;
    EnableGetGripPointXform(true);
}

auto Defined_grip::AddDragConstraints(CRhinoGetPoint& getter) const -> bool {
    const drawing::Clock::time_point now = drawing::Clock::now();
    return values::contain(false, [this, &getter, now] {
        const values::Protected_region region;
        return values::on_main_thread() && owner_.begin(*this, getter, now);
    });
}

auto Defined_grip::IsDeletable() const -> bool { return owner_.deletable(); }

auto Defined_grip::Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int {
    const auto now = drawing::Clock::now();
    return values::contain(0, [this, &context, &picked, now] {
        const auto visible = [&] {
            const auto& port = context.m_view->ActiveViewport();
            return IsActiveInViewport(port) && (!RhinoCullControlPolygon() || IsVisibleInViewport(port));
        };
        return !IsHidden() && context.m_pick_style != CRhinoPickContext::no_pick && (context.m_view == nullptr || visible())
                   ? owner_.access()
                         .transform([&](const drawing::List_access& shown) {
                             return Defined_grips::part_of(*shown.list, *this)
                                 .transform([&](std::uint32_t part) {
                                     return drawing::pick(*this, *shown.list, context, {.inputs = interaction::hold_inputs, .parts = rhino_range{.first = part, .count = 1U}}, picked, now);
                                 })
                                 .value_or(0);
                         })
                         .value_or(0)
                   : 0;
    });
}

class Grips_host final : public drawing::Host {
public:
    explicit Grips_host(Grip_owner owner) noexcept
        : drawing::Host{owner.binding.list}, owner_{std::move(owner)} {}

    ~Grips_host() override {
        values::contain([this] {
            const auto registration = owner_.binding.registration.lock();
            std::ranges::for_each(values::borrowed(registration.get()), [&](Grips& state) {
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
                const auto retry = detached ? std::nullopt : std::optional{[detach](drawing::Clock::time_point) { return detach(); }};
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
        return values::borrowed(held != nullptr && held->m_grips != nullptr && state.owns_grips(*held->m_grips, owner.binding.token) ? held : nullptr);
    }

    Grip_owner owner_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Grip_binding::access() const -> std::optional<drawing::List_access> {
    const auto registry = registration.lock();
    const bool live = (!attached || *attached) && (registry ? !registry->closed() : host == rhino_handle{});
    return live ? drawing::access_of(display, list) : std::nullopt;
}

auto Grip_binding::hosted() const -> std::optional<drawing::List_access> {
    return access().and_then([this](const drawing::List_access& shown) { return host == rhino_handle{} || shown.state->hosts.find(host) ? std::optional{shown} : std::nullopt; });
}

auto Enabler_slot::TurnOnGrips(CRhinoObject* object) const -> void {
    const drawing::Clock::time_point now = drawing::Clock::now();
    values::contain([&] {
        return values::present(object, values::Rhino_error::missing).and_then([&](CRhinoObject& target) {
            const auto newest = std::ranges::find_last_if(owners,
                [&](const Grip_owner& owner) { return owner.document == target.DocumentRuntimeSerialNumber() && owner.object == target.ModelObjectId() && owner.binding.access().has_value(); });
            return values::require(!newest.empty(), values::Rhino_error::missing)
                .and_then([&] { return enable(target, m_grips_id, newest.front().binding, now); })
                .or_else([&](values::Rhino_error) -> std::expected<void, values::Rhino_error> {
                    target.EnableGrips(true);
                    return {};
                });
        });
    });
}

Grips::Grips(const ON_UUID& product, std::stop_token closing)
    : slot_{values::Process_slots<Enabler_slot>::slot_for(product)}, closing_{std::move(closing)} {
    std::call_once(slot_->registration, [&] {
        slot_->m_grips_id = product;
        slot_->registered = RhinoApp().FindGripsEnabler(product) == slot_.get() || RhinoApp().RegisterGripsEnabler(slot_.get());
    });
}

auto Grips::reserve_owner() -> void {
    auto& owners = slot_->owners;
    const auto needed = owners.size() + 1UZ;
    owners.reserve(needed <= owners.capacity() ? needed : std::max(needed, std::min(owners.max_size(), std::saturating_mul(owners.capacity(), 2UZ))));
}

auto Grips::add(Grip_owner owner) -> void {
    auto& registrations = slot_->owners;
    const auto replaced = [&](const Grip_owner& held) { return held.document == owner.document && held.object == owner.object && held.binding.registration.lock().get() == this; };
    std::ranges::for_each(registrations | std::views::filter(replaced), [](const Grip_owner& held) static { *held.binding.attached = false; });
    std::erase_if(registrations, replaced);
    registrations.push_back(std::move(owner));
}

auto Grips::release(const Grip_owner& owner) noexcept -> void {
    std::erase_if(slot_->owners, [&owner](const Grip_owner& held) { return held.binding.token == owner.binding.token; });
}

auto Grips::register_grips(const CRhinoObjectGrips& grips, std::uint64_t token) -> void {
    active_gate_.run([&] { active_.insert_or_assign(&grips, token); });
}

auto Grips::unregister_grips(const CRhinoObjectGrips& grips) -> void {
    active_gate_.run([&] { active_.erase(&grips); });
}

auto Grips::owns_grips(const CRhinoObjectGrips& grips, std::uint64_t token) const noexcept -> bool {
    return active_gate_.run([&] noexcept {
        const auto found = active_.find(&grips);
        return found != active_.end() && found->second == token;
    });
}

auto enable(const CRhinoObject& object, const ON_UUID& id, Grip_binding binding, drawing::Clock::time_point now) -> std::expected<void, values::Rhino_error> {
    return Defined_grips::install(object, id, std::move(binding), now).transform([](Defined_grips&) {});
}

namespace {

auto attach_grips(drawing::Scene& display, Grips& grips, rhino_handle list, const CRhinoObject& found, drawing::Clock::time_point now, bool deletable)
    -> std::expected<rhino_handle, values::Rhino_error> {
    return drawing::add_host(display, [&](rhino_handle host) {
        const Grip_owner owner{
            .binding =
                {.display = display.weak_from_this(),
                    .list = list,
                    .registration = grips.weak_from_this(),
                    .token = grips.allocate_token(),
                    .attached = std::make_shared<bool>(true),
                    .host = host,
                    .deletable = deletable},
            .document = found.DocumentRuntimeSerialNumber(),
            .object = found.ModelObjectId()
        };
        grips.reserve_owner();
        auto grips_host = std::make_unique<Grips_host>(owner);
        return enable(found, grips.id(), owner.binding, now).transform([&] {
            grips.add(owner);
            return std::unique_ptr<drawing::Host>{std::move(grips_host)};
        });
    });
}

}

auto attach_grips(drawing::Scene& display, Grips& grips, rhino_handle list, rhino_object object, drawing::Clock::time_point now, bool deletable) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto registered = values::require(grips.registered(), values::Rhino_error::declined);
    const auto mounted = [&] { return display.lists.find(list); };
    return values::build_from([&](const std::shared_ptr<drawing::List>&, const CRhinoObject& found) { return attach_grips(display, grips, list, found, now, deletable); },
        registered.and_then(mounted),
        values::object_of(object));
}

}
