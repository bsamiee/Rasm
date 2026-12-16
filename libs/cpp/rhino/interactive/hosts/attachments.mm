#include "rhino/interactive/hosts/attachments.hpp"

#include <magic_enum/magic_enum.hpp>

#include <cstdint>
#include <expected>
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
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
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

auto State::close() const noexcept -> void { filters->close(); }

}

namespace rhino::interactive::hosts {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add(State& state, rhino_handle list, const rhino_host& host, scene::Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::visit_enumerator(host.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_host_kind_overlay>) { return add_ui_object(*state.scene, *state.overlays, list, host.data.overlay, now); },
            [&](magic_enum::enum_constant<rhino_host_kind_widget>) { return add_object(*state.scene, *state.widgets, *state.grips, list, host.data.widget); },
            [&](magic_enum::enum_constant<rhino_host_kind_phantom>) { return add_phantom(*state.scene, *state.widgets, *state.grips, list, host.data.phantom); },
            [&](magic_enum::enum_constant<rhino_host_kind_grips>) { return attach_grips(*state.scene, *state.grips, list, host.data.grips, now); },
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
