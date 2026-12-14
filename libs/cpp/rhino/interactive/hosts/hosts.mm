#include "rhino/interactive/hosts/state.hpp"

#include <magic_enum/magic_enum_switch.hpp>

#include <expected>

#include "rhino/core/decoding.hpp"

namespace rasm::rhino::hosts {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto add(
    scene::State& scene, ui::State& ui, widgets::State& widgets, grips::State& grips, rasm_rhino_handle list, const rasm_rhino_host& spec, scene::Clock::time_point now, scene::Clock::time_point boot)
    -> std::expected<rasm_rhino_handle, Refusal> {
    return magic_enum::enum_switch<std::expected<rasm_rhino_handle, Refusal>>(
        Overloaded{
            [&](magic_enum::enum_constant<rasm_rhino_host_kind_overlay>) { return ui::add_ui_object(scene, ui, list, spec.data.overlay, now, boot); },
            [&](magic_enum::enum_constant<rasm_rhino_host_kind_widget>) { return widgets::add_object(scene, widgets, grips, list, spec.data.widget); },
            [&](magic_enum::enum_constant<rasm_rhino_host_kind_phantom>) { return widgets::add_phantom(scene, widgets, grips, list, spec.data.phantom); },
            [&](magic_enum::enum_constant<rasm_rhino_host_kind_grips>) { return grips::attach_grips(scene, grips, list, spec.data.grips, now); },
            [&](magic_enum::enum_constant<rasm_rhino_host_kind_conduit>) { return scene::add_conduit(scene, list, spec.data.conduit); },
        },
        spec.kind,
        std::unexpected{Refusal::invalid});
}

}
