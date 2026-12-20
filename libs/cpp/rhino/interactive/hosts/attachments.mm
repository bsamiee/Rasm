#include "rhino/interactive/hosts/attachments.hpp"

#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <cstdint>
#include <expected>
#include <functional>
#include <list>
#include <memory>
#include <utility>

#include "rhino/interactive/hosts/attachments.h"
#include "rhino/interactive/hosts/grips.hpp"
#include "rhino/interactive/hosts/overlay.hpp"
#include "rhino/interactive/hosts/widgets.hpp"
#include "rhino/interactive/picks.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/displays.hpp"

namespace rhino::interactive {

// --- [SERVICES] ------------------------------------------------------------------------

State::State(const ON_UUID& product, std::shared_ptr<viewport::Displays> viewport, std::uint32_t first_pool)
    : widgets{std::make_shared<hosts::Widgets>(product)},
      grips{std::make_shared<hosts::Grips>(product)},
      scene{std::make_shared<scene::Scene>(std::move(viewport), first_pool, first_pool + 1U)},
      overlays{std::make_shared<hosts::Overlays>()},
      filters{std::make_unique<picks::Pick_filters>(first_pool + 2U)} {}

State::~State() = default;

auto State::release(rhino_handle handle) const noexcept -> std::expected<void, values::Rhino_error> {
    return scene::release(*scene, handle).or_else([&](values::Rhino_error error) -> std::expected<void, values::Rhino_error> {
        return error == values::Rhino_error::mismatched ? filters->release(handle) : std::unexpected{error};
    });
}

auto State::close() const noexcept -> void {
    grips->close();
    filters->close();
}

}

namespace rhino::interactive::hosts {

Idle_work::~Idle_work() = default;

namespace {

// --- [SERVICES] ------------------------------------------------------------------------

class Host_idle final : public CRhinoIsIdle {
public:
    explicit Host_idle(const ON_UUID& product)
        : CRhinoIsIdle{product, true, true} {
        Enable(false);
        Register();
    }

    auto add(std::unique_ptr<Idle_work> work) -> void {
        pending_.push_back(std::move(work));
        Enable(true);
    }

    auto Notify(const CParameters&) -> void override {
        const auto now = scene::Clock::now();
        values::contain([this, now] {
            const values::Protected_region region;
            auto ready = std::exchange(pending_, {});
            ready.remove_if([now](const std::unique_ptr<Idle_work>& work) { return values::contain(true, [&] { return work->perform(now); }); });
            pending_.splice(pending_.begin(), ready);
            Enable(!pending_.empty());
        });
    }

private:
    std::list<std::unique_ptr<Idle_work>> pending_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto when_idle(const ON_UUID& product, std::unique_ptr<Idle_work> work) -> void {
    const auto enqueue = [product](std::unique_ptr<Idle_work>& queued) {
        const auto slot = values::Process_slots<std::optional<Host_idle>>::slot_for(product);
        auto& idle = slot->has_value() ? **slot : slot->emplace(product);
        idle.add(std::move(queued));
    };
    values::on_main_thread() ? enqueue(work) : values::post(std::bind_front(enqueue, std::move(work)));
}

auto add(State& state, rhino_handle list, const rhino_host& host, scene::Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    const bool deletable = magic_enum::enum_flags_test(host.flags, rhino_host_flags_grips_deletable);
    return values::visit_enumerator(host.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_host_kind_overlay>) { return add_ui_object(*state.scene, *state.overlays, list, host.data.overlay, now); },
            [&](magic_enum::enum_constant<rhino_host_kind_widget>) { return add_object(*state.scene, *state.widgets, *state.grips, list, host.data.widget, deletable); },
            [&](magic_enum::enum_constant<rhino_host_kind_phantom>) { return add_phantom(*state.scene, *state.widgets, *state.grips, list, host.data.phantom, deletable); },
            [&](magic_enum::enum_constant<rhino_host_kind_grips>) { return attach_grips(*state.scene, *state.grips, list, host.data.grips, now, deletable); },
            [&](magic_enum::enum_constant<rhino_host_kind_conduit>) { return add_conduit(*state.scene, list, host.data.conduit); }
        });
}

auto rebind(const State& state, rhino_handle host, const ON_UUID& from, const ON_UUID& to) -> std::expected<void, values::Rhino_error> {
    return values::build_from([](const std::shared_ptr<scene::Host>& held, const CRhinoViewport& old_viewport, const CRhinoViewport& new_viewport) { return held->rebind(old_viewport, new_viewport); },
        state.scene->hosts.find(host),
        values::present(CRhinoViewport::FromViewportId(from), values::Rhino_error::missing),
        values::present(CRhinoViewport::FromViewportId(to), values::Rhino_error::missing));
}

}
