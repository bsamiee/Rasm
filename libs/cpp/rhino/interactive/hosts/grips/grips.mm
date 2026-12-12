#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <deque>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/slots.hpp"
#include "rhino/core/status.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/hosts.h"
#include "rhino/interactive/hosts/grips/state.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/rulers.hpp"

namespace rasm::rhino::grips {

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

    static auto holds(const scene::Rows& rows, std::uint32_t part) -> bool { return part < rows.parts.size() && rows.parts[part].input.kind == rasm_rhino_input_kind_hold; }

    auto access() const -> std::optional<scene::List_access> { return scene::access_of(display_, list_); }

    auto UpdateMesh(ON::mesh_type) -> void override { UpdateWidgetGeometry(); }

    auto UpdateWidgetGeometry() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([this, now] { update(now); });
    }

private:
    static auto holds_of(const std::shared_ptr<const scene::Rows>& rows) {
        return scene::indices_of(rows->parts) | std::views::filter([rows](std::uint32_t part) { return holds(*rows, part); });
    }

    auto live(this auto& self [[clang::lifetimebound]], const std::shared_ptr<const scene::Rows>& rows) {
        return self.grips_ | std::views::filter([rows](const Defined_grip& grip) { return holds(*rows, grip.part()); });
    }

    auto stale(const std::shared_ptr<const scene::Rows>& rows) const -> bool { return !std::ranges::equal(grips_ | std::views::transform(&Defined_grip::part), holds_of(rows)); }

    static auto axes_of(const scene::Reader& reader, const rasm_rhino_motion& motion) -> std::optional<ON_Plane> {
        auto plane = scene::moves_plane(motion) ? scene::plane_at([&](std::size_t at) { return reader.value(motion.components.first + static_cast<std::uint32_t>(at)); })
                                                : scene::frame_at(reader, motion.plane, motion.origin);
        const auto align = [&] {
            std::array<ON_3dPoint, 1> points{};
            std::array<ON_3dVector, 1> tangents{};
            scene::sample(reader, reader.rows().rails[motion.rail], std::array{reader.value(motion.components.first)}, points, tangents);
            ON_Xform adapted;
            adapted.Rotation(plane.xaxis, tangents.front(), plane.origin);
            return tangents.front().IsNotZero() && plane.Transform(adapted);
        };
        return plane.IsValid() && (motion.kind != rasm_rhino_motion_kind_along || align()) ? std::optional{plane} : std::nullopt;
    }

    auto place(scene::List& list, scene::Clock::time_point now) -> void {
        scene::Evaluation& evaluation = scene::viewless(list, now);
        std::ranges::for_each(live(list.rows), [&](Defined_grip& grip) {
            grip.m_base_point = evaluation.placements[grip.part()].origin;
            grip.SetPoint(grip.m_base_point);
            const scene::Reader reader{list, evaluation, grip.part()};
            const auto motions = scene::drag_slice(*list.rows, grip.part(), list.rows->motions, &rasm_rhino_drag::motions);
            auto frames = motions | std::views::transform([&](const rasm_rhino_motion& motion) { return axes_of(reader, motion); }) | std::views::join;
            const auto first = frames.begin();
            grip.axes(first == frames.end() ? ON_Plane::World_xy : *first);
        });
        revision_ = list.revision;
    }

    static auto renew(const std::weak_ptr<Defined_grips* const>& self, scene::Clock::time_point now) -> void {
        const auto alive = self.lock();
        const auto grips = alive ? borrowed(*alive) : std::nullopt;
        if (!grips || grips->m_owner_object == nullptr || !grips->held_.empty()) {
            return;
        }
        const auto shown = grips->access();
        if (!shown || !grips->stale(shown->list->rows)) {
            return;
        }
        ON_SimpleArray<CRhinoGripStatus> saved;
        grips->GetGripStatus(saved);
        const auto parts = grips->grips_ | std::views::transform(&Defined_grip::part) | std::ranges::to<std::vector>();
        const auto replaced =
            install(*grips->m_owner_object, std::make_unique<Defined_grips>(grips->display_, grips->list_, grips->m_grips_id, grips->inputs_, grips->drop_, now, grips->registration_, grips->token_));
        std::ranges::for_each(replaced ? borrowed(&replaced->get()) : std::nullopt, [&](Defined_grips& replacement) {
            ON_SimpleArray<CRhinoGripStatus> status;
            replacement.GetGripStatus(status);
            std::ranges::for_each(replacement.grips_, [&](const Defined_grip& grip) {
                const auto prior = std::ranges::lower_bound(parts, grip.part());
                const auto* const before = prior == parts.end() || *prior != grip.part() ? nullptr : saved.At(static_cast<int>(prior - parts.begin()));
                const auto next = borrowed(status.At(grip.m_grip_index));
                std::ranges::for_each(before == nullptr ? std::nullopt : next, [&](CRhinoGripStatus& current) { current = *before; });
            });
            replacement.SetGripStatus(status);
            scene::redraw(*shown->list);
        });
    }

    auto update(scene::Clock::time_point now) -> void {
        const auto shown = access();
        const bool moved = m_bNewLocation;
        std::ranges::for_each(moved ? shown : std::nullopt, [&](const scene::List_access& moving) { follow(moving.list, now); });
        const bool changed = !moved && held_.empty() && shown && shown->list->revision != revision_;
        std::ranges::for_each(changed ? shown : std::nullopt, [&](const scene::List_access& changed_list) {
            place(*changed_list.list, now);
            std::ranges::for_each(borrowed(stale(changed_list.list->rows) ? this : nullptr), [&](Defined_grips&) { post(std::bind_front(&Defined_grips::renew, std::weak_ptr{self_}, now)); });
        });
    }

    // --- [LIFETIME]

    std::weak_ptr<scene::State> display_;
    rasm_rhino_handle list_;
    std::optional<std::uint32_t> inputs_;
    std::function<std::unique_ptr<CRhinoObject>(scene::List&, input::Hold, scene::Clock::time_point)> drop_;
    std::deque<Defined_grip> grips_;
    std::vector<input::Hold> held_;
    std::optional<unsigned int> drag_viewport_;
    std::uint64_t revision_{};
    std::weak_ptr<State> registration_;
    std::uint64_t token_{};
    std::shared_ptr<Defined_grips* const> self_{std::make_shared<Defined_grips* const>(this)};

public:
    Defined_grips(std::weak_ptr<scene::State> display,
        rasm_rhino_handle list,
        const ON_UUID& id,
        std::optional<std::uint32_t> inputs,
        std::function<std::unique_ptr<CRhinoObject>(scene::List&, input::Hold, scene::Clock::time_point)> drop,
        scene::Clock::time_point now,
        std::weak_ptr<State> registration,
        std::uint64_t token)
        : CRhinoObjectGrips{CRhinoGripObject::custom_nodragline_grip},
          display_{std::move(display)},
          list_{list},
          inputs_{inputs},
          drop_{std::move(drop)},
          registration_{std::move(registration)},
          token_{token} {
        m_grips_id = id;
        std::ranges::for_each(access(), [&](const scene::List_access& shown) {
            std::ranges::for_each(holds_of(shown.list->rows), [this](std::uint32_t part) { m_grip_list.Append(&grips_.emplace_back(*this, m_grip_list.Count(), part)); });
            place(*shown.list, now);
        });
        const auto state = registration_.lock();
        std::ranges::for_each(borrowed(state.get()), [&](State& registered) { registered.register_grips(*this, token_); });
    }

    ~Defined_grips() override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            const auto state = registration_.lock();
            std::ranges::for_each(borrowed(state.get()), [&](State& registered) { registered.unregister_grips(*this); });
            cancel(now);
        });
    }

    static auto install(const CRhinoObject& object, std::unique_ptr<Defined_grips> grips) -> std::expected<std::reference_wrapper<Defined_grips>, Refusal> {
        return require(const_cast<CRhinoObject&>(object).EnableCustomGrips(grips.get()), Refusal::declined).transform([&grips] { return std::ref(*grips.release()); });
    }

    static auto enable(const CRhinoObject& object, const Grip_owner& owner, const ON_UUID& id, scene::Clock::time_point now) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, Refusal> {
        return grips::enable(
            object,
            owner.display,
            owner.list,
            id,
            std::nullopt,
            [](scene::List& list, input::Hold held, scene::Clock::time_point at) {
                void* replacement = nullptr;
                return input::drop(list, std::move(held), at, replacement) ? std::unique_ptr<CRhinoObject>{static_cast<CRhinoObject*>(replacement)} : nullptr;
            },
            now,
            owner.grips,
            owner.token);
    }

    // --- [DRAWING]

    auto Draw(CRhinoDrawGripsSettings& settings) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            const bool moving = !held_.empty() || m_bNewLocation;
            const bool drawing = moving ? settings.m_bDrawDynamicStuff : settings.m_bDrawStaticStuff;
            std::ranges::for_each(drawing ? access() : std::nullopt, [&](const scene::List_access& shown) {
                std::ranges::for_each(live(shown.list->rows), [&](const Defined_grip& grip) {
                    const CRhinoGripStatus* const status = settings.m_grip_status.At(grip.m_grip_index);
                    const scene::Mark_state marked = status == nullptr ? scene::Mark_state{.hidden = grip.IsHidden()}
                                                                       : scene::Mark_state{
                                                                             .selected = status->m_bHighlighted,
                                                                             .locked = status->m_bLocked,
                                                                             .hidden = !status->IsVisible(),
                                                                             .tint = status->m_bAffectedBySoftTransform ? std::optional{settings.m_soft_transform_color} : std::nullopt,
                                                                         };
                    scene::mark(*shown.list, grip.part(), marked);
                });
                shown.draw(settings.m_dp, {.inputs = inputs_}, now);
            });
        });
    }

    auto NeighborGrip(int index, int dr, int ds, int dt, bool wrap) const -> CRhinoGripObject* override {
        const auto now = scene::Clock::now();
        const auto adjacent = contain(std::optional<std::reference_wrapper<CRhinoGripObject>>{},
            [&] { return index >= 0 && ds == 0 && dt == 0 && dr != 0 ? neighbor(static_cast<std::size_t>(index), dr, wrap, now) : std::nullopt; });
        return adjacent ? &adjacent->get() : nullptr;
    }

    auto GetNeighborGrips(int index, ON_SimpleArray<CRhinoGripObject*>& neighbors, bool wrap) const -> int override {
        return contain(0, [&] {
            const int first = neighbors.Count();
            const auto adjacent = std::array{NeighborGrip(index, -1, 0, 0, wrap), NeighborGrip(index, 1, 0, 0, wrap)};
            std::ranges::for_each(adjacent, [&](CRhinoGripObject* grip) {
                std::ranges::for_each(borrowed(grip != nullptr && neighbors.Search(grip) < 0 ? grip : nullptr), [&](CRhinoGripObject& next) { neighbors.Append(&next); });
            });
            return neighbors.Count() - first;
        });
    }

    auto DeleteGrips(ON_SimpleArray<int>& deleted) -> CRhinoObject* override {
        return contain(std::unique_ptr<CRhinoObject>{}, [&] {
            const Protected_region region;
            return access()
                .transform([&](const scene::List_access& shown) {
                    const auto parts = deleted | std::views::filter([&](int index) { return index >= 0 && static_cast<std::size_t>(index) < grips_.size(); }) | std::views::transform([&](int index) {
                        return grips_[static_cast<std::size_t>(index)].part();
                    }) | std::ranges::to<std::vector>();
                    void* replacement = nullptr;
                    const auto accepted = !parts.empty() && m_owner_object != nullptr
                                          && shown.list->registration.ask(rasm_rhino_display_event{
                                              .values = nullptr,
                                              .text = nullptr,
                                              .replacement = &replacement,
                                              .value_count = 0U,
                                              .text_count = 0U,
                                              .xform = {},
                                              .point = {},
                                              .object = identity_of(*m_owner_object),
                                              .edit = 0U,
                                              .kind = rasm_rhino_display_event_kind_grips_deleted,
                                              .reserved = 0U,
                                              .parts = parts.data(),
                                              .part_count = parts.size(),
                                          });
                    return std::unique_ptr<CRhinoObject>{accepted ? static_cast<CRhinoObject*>(replacement) : nullptr};
                })
                .value_or(nullptr);
        }).release();
    }

    // --- [DRAGGING]

    auto begin(const Defined_grip& grip, CRhinoGetPoint& getter, scene::Clock::time_point now) -> bool {
        cancel(now);
        const auto viewport = viewport_of(getter);
        const auto shown = access();
        return require(shown && viewport && holds(*shown->list->rows, grip.part()), Refusal::missing)
            .and_then([&] { return input::pointer_at(*viewport, grip.GripLocation(), getter, now); })
            .and_then([&](const input::Pointer& at) { return input::press(shown->list, grip.part(), *viewport, at, viewport->DocumentRuntimeSerialNumber()); })
            .and_then([&](input::Hold pressed) {
                const input::Settings& settings = pressed.drag->settings;
                return input::apply(settings, getter)
                    .transform([&] {
                        std::ranges::for_each(borrowed(settings.excluded ? nullptr : grip.Owner()), [&](const CRhinoObject& owner) { getter.ProhibitObjectSnap(&owner); });
                        drag_viewport_ = viewport->RuntimeSerialNumber();
                        held_.push_back(std::move(pressed));
                    })
                    .or_else([&](Refusal refusal) -> std::expected<void, Refusal> {
                        input::cancel(*shown->list, std::move(pressed), now);
                        return std::unexpected{refusal};
                    });
            })
            .has_value();
    }

    auto Reset() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([this, now] {
            cancel(now);
            CRhinoObjectGrips::Reset();
        });
    }

    auto ResetMeshes() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([this, now] {
            cancel(now);
            CRhinoObjectGrips::ResetMeshes();
        });
    }

    auto NewObject() -> CRhinoObject* override {
        const scene::Clock::time_point now = scene::Clock::now();
        return contain(std::unique_ptr<CRhinoObject>{}, [this, now] {
            const Protected_region region;
            return finish_new_object(now);
        }).release();
    }

private:
    auto neighbor(std::size_t index, int direction, bool wrap, scene::Clock::time_point now) const -> std::optional<std::reference_wrapper<CRhinoGripObject>> {
        const auto shown = access();
        if (!shown || index >= grips_.size()) {
            return std::nullopt;
        }
        const scene::Rows& rows = *shown->list->rows;
        const auto along = [&rows](const Defined_grip& grip) {
            const auto motions = scene::drag_slice(rows, grip.part(), rows.motions, &rasm_rhino_drag::motions);
            const auto found = std::ranges::find(motions, rasm_rhino_motion_kind_along, &rasm_rhino_motion::kind);
            return borrowed(found == motions.end() ? nullptr : &*found);
        };
        const auto origin = along(grips_[index]);
        if (!origin) {
            return std::nullopt;
        }
        const rasm_rhino_rail& rail = rows.rails[origin->rail];
        const auto position = [&](const Defined_grip& grip) -> std::optional<std::pair<double, int>> {
            const auto motion = along(grip);
            return motion && !grip.IsHidden() && scene::same(rows, rail, rows.rails[motion->rail]) ? std::optional{std::pair{shown->list->values[motion->components.first].current, grip.m_grip_index}}
                                                                                                   : std::nullopt;
        };
        auto ordered = live(shown->list->rows) | std::views::transform(position) | std::views::join | std::ranges::to<std::vector>();
        std::ranges::sort(ordered);
        const auto at = std::ranges::find(ordered, static_cast<int>(index), [](const std::pair<double, int>& item) { return item.second; });
        const auto count = std::ssize(ordered);
        const auto target = [&] -> std::optional<std::ptrdiff_t> {
            const auto offset = (at - ordered.begin()) + direction;
            const auto wrapped = [&] -> std::optional<std::ptrdiff_t> {
                const auto curve = input::rail_of(scene::Reader{*shown->list, scene::viewless(*shown->list, now), grips_[index].part()}, rail);
                return curve && curve->IsClosed() ? std::optional{(offset % count + count) % count} : std::nullopt;
            };
            return offset >= 0 && offset < count ? std::optional{offset} : wrap ? wrapped() : std::nullopt;
        };
        return (count > 1 && at != ordered.end() ? target() : std::nullopt).and_then([&](std::ptrdiff_t offset) {
            return borrowed(m_grip_list[ordered[static_cast<std::size_t>(offset)].second]).transform([](CRhinoGripObject& grip) { return std::ref(grip); });
        });
    }

    auto finish_new_object(scene::Clock::time_point now) -> std::unique_ptr<CRhinoObject> {
        return access()
            .transform([this, now](const scene::List_access& shown) -> std::unique_ptr<CRhinoObject> {
                std::ranges::for_each(borrowed(m_bNewLocation ? &shown : nullptr), [&](const scene::List_access& moving) { follow(moving.list, now); });
                drag_viewport_.reset();
                std::vector<input::Hold> ended = std::exchange(held_, {});
                const auto merge = [](input::Hold primary, input::Hold& extra) {
                    extra.lowering.stop();
                    primary.increments.insert_range(std::sorted_unique, extra.increments);
                    return primary;
                };
                return ended.empty() ? nullptr : drop_(*shown.list, std::ranges::fold_left(ended | std::views::drop(1), std::move(ended.front()), merge), now);
            })
            .value_or(nullptr);
    }

    auto document() const -> std::optional<const CRhinoDoc&> {
        return borrowed(m_owner_object).and_then([](const CRhinoObject& object) { return borrowed<const CRhinoDoc>(object.Document()); });
    }

    static auto viewport_of(std::optional<const CRhinoGetPoint&> getter) -> std::optional<const CRhinoViewport&> {
        return getter.and_then([](const CRhinoGetPoint& point) { return borrowed<const CRhinoView>(point.View()); }).and_then([](const CRhinoView& view) {
            return std::optional<const CRhinoViewport&>{view.ActiveViewport()};
        });
    }

    auto follow(const std::shared_ptr<scene::List>& list, scene::Clock::time_point now) -> void {
        const auto doc = document();
        const auto getter = doc.and_then([](const CRhinoDoc& found) { return borrowed<const CRhinoGetPoint>(found.InGetPoint()); });
        const auto viewport = viewport_of(getter).and_then([&](const CRhinoViewport& candidate) { return drag_viewport_ == candidate.RuntimeSerialNumber() ? borrowed(&candidate) : std::nullopt; });
        m_bNewLocation = false;
        auto moved = live(list->rows) | std::views::filter(&Defined_grip::GripMoved);
        const auto find = [&](const Defined_grip& grip) { return std::ranges::find(held_, std::optional{grip.part()}, &input::Hold::part); };
        const auto adding = held_.size();
        auto unheld = moved | std::views::filter([&](const Defined_grip& grip) { return find(grip) == held_.end(); });
        std::ranges::for_each(unheld, [&](const Defined_grip& grip) {
            auto point = viewport ? input::pointer_at(*viewport, grip.GripBasePoint(), getter, now).and_then([&](const input::Pointer& at) {
                return input::press(list, grip.part(), *viewport, at, viewport->DocumentRuntimeSerialNumber());
            })
                         : doc    ? input::press(list, grip.part(), grip.GripBasePoint(), doc->RuntimeSerialNumber(), now)
                                  : std::expected<input::Hold, Refusal>{std::unexpected{Refusal::missing}};
            const auto _ = std::move(point).transform([&](input::Hold pressed) { held_.push_back(std::move(pressed)); });
        });
        if (held_.size() != adding) {
            auto drags = held_ | std::views::transform(&input::Hold::drag) | std::views::join;
            std::ranges::for_each(drags, [&](input::Drag& drag) {
                drag.carried.assign_range(held_
                                          | std::views::filter([&drag](const input::Hold& other) { return !other.drag || &*other.drag != &drag; })
                                          | std::views::transform([](const input::Hold& other) -> const std::vector<std::uint32_t>& { return other.increments.keys(); })
                                          | std::views::join);
            });
        }
        std::ranges::for_each(moved, [&](const Defined_grip& grip) {
            const auto found = find(grip);
            std::ranges::for_each(borrowed(found == held_.end() ? nullptr : &*found), [&](input::Hold& held) {
                const ON_Xform motion = grip.xform();
                const auto _ = viewport && motion.IsTranslation()
                                   ? input::pointer_at(*viewport, grip.GripLocation(), getter, now).transform([&](const input::Pointer& pointer) { input::move(*list, held, *viewport, pointer); })
                                   : input::apply_move(*list, held, motion, now);
            });
        });
    }

    auto cancel(scene::Clock::time_point now) -> void {
        drag_viewport_.reset();
        std::vector<input::Hold> ended = std::exchange(held_, {});
        std::ranges::for_each(ended, [](input::Hold& hold) { hold.lowering.stop(); });
        std::ranges::for_each(ended.empty() ? std::nullopt : access(), [&](const scene::List_access& shown) {
            std::ranges::for_each(ended.front().drag, [&](const input::Drag& drag) {
                std::ranges::for_each(std::views::zip(shown.list->values, drag.base.snapshot.values), [](auto&& row) {
                    auto&& [value, initial] = row;
                    value.initial = initial.initial;
                });
            });
            input::cancel(*shown.list, std::move(ended.front()), now);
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
    return contain(false, [this, &getter, now] {
        const Protected_region region;
        return owner_.begin(*this, getter, now);
    });
}

auto Defined_grip::Pick(const CRhinoPickContext& context, CRhinoObjRefArray& picked) const -> int {
    const auto now = scene::Clock::now();
    return contain(0, [this, &context, &picked, now] {
        return !IsHidden() && context.m_pick_style != CRhinoPickContext::no_pick
                   ? owner_.access()
                         .transform([&](const scene::List_access& shown) {
                             return Defined_grips::holds(*shown.list->rows, part_)
                                        ? scene::pick(*this, *shown.list, context, {.inputs = input::hold_inputs, .parts = rasm_rhino_range{.first = part_, .count = 1U}}, picked, now)
                                        : 0;
                         })
                         .value_or(0)
                   : 0;
    });
}

class Grips_host final : public scene::Host {
public:
    Grips_host(Grip_owner owner, std::weak_ptr<State> grips) noexcept
        : scene::Host{owner.list}, owner_{std::move(owner)}, grips_{std::move(grips)} {}

    ~Grips_host() override {
        contain([this] {
            const auto grips = grips_.lock();
            std::ranges::for_each(borrowed(grips.get()), [&](State& state) {
                const CRhinoObject* const object = CRhinoObject::FromId(owner_.document, owner_.object);
                const bool owns = object != nullptr && object->m_grips != nullptr && state.owns_grips(*object->m_grips, owner_.token);
                if (owns) {
                    const_cast<CRhinoObject&>(*object).EnableGrips(false);
                }
                state.release(owner_);
            });
        });
    }

    auto shows(const CRhinoViewport& viewport) const -> bool override {
        return contain(false, [this, &viewport] {
            const CRhinoObject* const object = viewport.DocumentRuntimeSerialNumber() == owner_.document ? CRhinoObject::FromId(owner_.document, owner_.object) : nullptr;
            return object != nullptr && object->GripsOn() != 0 && object->IsActiveInViewport(viewport);
        });
    }

private:
    Grip_owner owner_;
    std::weak_ptr<State> grips_;
};

class Enabler final : public CRhinoGripsEnabler {
public:
    Enabler(const ON_UUID& id, std::shared_ptr<Enabler_slot> slot)
        : slot_{std::move(slot)} {
        m_grips_id = id;
    }

    Enabler(Enabler&&) = delete("Rhino's grips enabler list holds each enabler by address");
    auto operator=(Enabler&&) -> Enabler& = delete("Rhino's grips enabler list holds each enabler by address");
    ~Enabler() override = default;

    auto TurnOnGrips(CRhinoObject* object) const -> void override;

private:
    std::shared_ptr<Enabler_slot> slot_;
};

auto Enabler::TurnOnGrips(CRhinoObject* object) const -> void {
    const scene::Clock::time_point now = scene::Clock::now();
    contain([&] {
        std::ranges::for_each(borrowed(object), [&](CRhinoObject& turned) {
            auto registrations = slot_->states | std::views::transform([&turned](const State* state) { return state->find(turned); }) | std::views::join;
            const auto owner = std::ranges::fold_left(registrations, std::optional<Grip_owner>{}, [](std::optional<Grip_owner> current, const Grip_owner& candidate) {
                return !current || current->token < candidate.token ? std::optional{candidate} : current;
            });
            const bool custom = owner && Defined_grips::enable(turned, *owner, m_grips_id, now).has_value();
            std::ranges::for_each(borrowed(custom ? nullptr : &turned), [](CRhinoObject& fallback) { fallback.EnableGrips(true); });
        });
    });
}

}

State::State(const ON_UUID& product)
    : id_{product}, slot_{Process_slots<Enabler_slot>::slot_for(product)} {
    std::ranges::for_each(borrowed(RhinoApp().FindGripsEnabler(id_) == nullptr ? slot_.get() : nullptr), [&](Enabler_slot& slot) {
        auto made = std::make_unique<Enabler>(id_, slot_);
        slot.enabler = RhinoApp().RegisterGripsEnabler(made.get()) ? std::move(made) : nullptr;
    });
    slot_->states.push_back(this);
}

State::~State() { std::erase(slot_->states, this); }

auto State::find(const CRhinoObject& object) const -> std::optional<const Grip_owner&> {
    const auto found = std::ranges::find_if(owners_, [document = object.DocumentRuntimeSerialNumber(), id = object.ModelObjectId()](const Grip_owner& owner) {
        return owner.document == document && owner.object == id && scene::access_of(owner.display, owner.list).has_value();
    });
    return found == owners_.end() ? std::nullopt : std::optional<const Grip_owner&>{*found};
}

auto State::add(Grip_owner owner) -> void {
    std::erase_if(owners_, [&owner](const Grip_owner& held) { return held.document == owner.document && held.object == owner.object; });
    owners_.push_back(std::move(owner));
}

auto State::release(const Grip_owner& owner) noexcept -> void {
    std::erase_if(owners_, [&owner](const Grip_owner& held) { return held.token == owner.token; });
}

auto State::register_grips(const CRhinoObjectGrips& grips, std::uint64_t token) -> void {
    unregister_grips(grips);
    active_.push_back({.address = std::bit_cast<std::uintptr_t>(&grips), .token = token});
}

auto State::unregister_grips(const CRhinoObjectGrips& grips) noexcept -> void {
    const auto address = std::bit_cast<std::uintptr_t>(&grips);
    std::erase_if(active_, [address](const Active_grips& held) { return held.address == address; });
}

auto State::owns_grips(const CRhinoObjectGrips& grips, std::uint64_t token) const noexcept -> bool {
    const auto address = std::bit_cast<std::uintptr_t>(&grips);
    return std::ranges::any_of(active_, [address, token](const Active_grips& held) { return held.address == address && held.token == token; });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enable(const CRhinoObject& object,
    std::weak_ptr<scene::State> display,
    rasm_rhino_handle list,
    const ON_UUID& id,
    std::optional<std::uint32_t> inputs,
    std::function<std::unique_ptr<CRhinoObject>(scene::List&, input::Hold, scene::Clock::time_point)> drop,
    scene::Clock::time_point now,
    std::weak_ptr<State> registration,
    std::uint64_t token) -> std::expected<std::reference_wrapper<CRhinoObjectGrips>, Refusal> {
    return Defined_grips::install(object, std::make_unique<Defined_grips>(std::move(display), list, id, inputs, std::move(drop), now, std::move(registration), token))
        .transform([](CRhinoObjectGrips& installed) { return std::ref(installed); });
}

namespace {

auto attach_grips(scene::State& scene_state, State& grips, rasm_rhino_handle list, const CRhinoObject& found, scene::Clock::time_point now) -> std::expected<rasm_rhino_handle, Refusal> {
    const Grip_owner owner{
        .display = scene_state.weak_from_this(),
        .grips = grips.weak_from_this(),
        .list = list,
        .document = found.DocumentRuntimeSerialNumber(),
        .object = found.ModelObjectId(),
        .token = grips.allocate_token(),
    };
    return add_host(scene_state, [&](rasm_rhino_handle) {
        grips.reserve_owner();
        auto grips_host = std::make_unique<Grips_host>(owner, grips.weak_from_this());
        return Defined_grips::enable(found, owner, grips.id(), now).transform([&](CRhinoObjectGrips&) {
            grips.add(owner);
            return std::unique_ptr<scene::Host>{std::move(grips_host)};
        });
    });
}

}

auto attach_grips(scene::State& scene_state, State& grips, rasm_rhino_handle list, rasm_rhino_object object, scene::Clock::time_point now) -> std::expected<rasm_rhino_handle, Refusal> {
    return build_from(
        [&](const std::shared_ptr<scene::List>&, const CRhinoObject& found) { return attach_grips(scene_state, grips, list, found, now); }, scene_state.lists.find(list), object_of(object));
}

}
