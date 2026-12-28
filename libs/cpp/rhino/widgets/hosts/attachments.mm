#include "attachments.hpp"

#include <RhinoSdkUiDockbarTab.h>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <list>
#include <memory>
#include <utility>

#include "attachments.h"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "grips.hpp"
#include "overlay.hpp"
#include "rhino/boundary.hpp"
#include "rhino/callbacks.hpp"
#include "rhino/document/documents.hpp"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/identities.h"
#include "rhino/registrations.hpp"
#include "rhino/threads.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/picks.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "widgets.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace rhino::widgets {

namespace {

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
        const auto now = Clock::now();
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

State::State(const ON_UUID& product, const std::shared_ptr<viewport::Displays>& viewport, std::uint32_t first_pool)
    : widgets{std::make_shared<Widgets>(product)},
      grips{std::make_shared<Grips>(product, viewport->closing)},
      scene{std::make_shared<Scene>(viewport, first_pool, first_pool + 1U)},
      overlays{std::make_shared<Overlays>()},
      filters{std::make_unique<viewport::Pick_filters>(first_pool + 2U, viewport->closing)} {}

State::~State() = default;

auto State::release(rhino_handle handle) const -> std::expected<void, values::Rhino_error> {
    return widgets::release(*scene, handle).or_else([&](values::Rhino_error error) -> std::expected<void, values::Rhino_error> {
        return error == values::Rhino_error::mismatched ? filters->release(handle) : std::unexpected{error};
    });
}

Idle_work::~Idle_work() = default;

auto when_idle(const ON_UUID& product, std::unique_ptr<Idle_work> work) -> void {
    const auto enqueue = [product](std::unique_ptr<Idle_work>& queued) {
        const auto slot = values::Process_slots<std::optional<Host_idle>>::slot_for(product);
        auto& idle = slot->has_value() ? **slot : slot->emplace(product);
        idle.add(std::move(queued));
    };
    values::on_main_thread() ? enqueue(work) : values::post(std::bind_front(enqueue, std::move(work)));
}

auto add(State& state, rhino_handle list, const rhino_host& host, Clock::time_point now) -> std::expected<rhino_handle, values::Rhino_error> {
    const bool deletable = magic_enum::enum_flags_test(host.flags, rhino_host_flags_grips_deletable);
    return values::visit_enumerator(host.kind,
        Overloaded{
            [&](magic_enum::enum_constant<rhino_host_kind_overlay>) { return add_ui_object(*state.scene, *state.overlays, list, host.data.overlay, now); },
            [&](magic_enum::enum_constant<rhino_host_kind_widget>) { return add_object(*state.scene, *state.widgets, *state.grips, list, host.data.widget, deletable); },
            [&](magic_enum::enum_constant<rhino_host_kind_phantom>) { return add_phantom(*state.scene, *state.widgets, *state.grips, list, host.data.phantom, deletable); },
            [&](magic_enum::enum_constant<rhino_host_kind_grips>) { return attach_grips(*state.scene, *state.grips, list, host.data.grips, now, deletable); },
            [&](magic_enum::enum_constant<rhino_host_kind_conduit>) { return add_conduit(*state.scene, list, host.data.conduit); }
        });
}

// --- [PANELS]

extern "C" rhino_status rhino_panel_visible(uint32_t document, rhino_uuid panel, bool selected, bool* visible) noexcept {
    return values::boundary(
        borrowed(visible), [=] { return document::document_at(document).transform([=](const CRhinoDoc& doc) { return RhinoUiIsTabVisible(doc, std::bit_cast<ON_UUID>(panel), selected); }); });
}

extern "C" rhino_status rhino_panel_open(uint32_t document, rhino_uuid panel, bool selected) noexcept {
    return values::boundary([=] { return document::document_at(document).transform([=](const CRhinoDoc& doc) { RhinoUiShowDockbarTab(doc, std::bit_cast<ON_UUID>(panel), true, selected); }); });
}

}
